--- A project's rebuild lock (`rebuild.lock` in its build directory, [`internal.build.paths`]) serializes runs that
--- rebuild or boot the tool, run the tree's tests, write a projection (`cosmic.db`), or remove and recreate a working
--- database with a different schema ([`internal.build.work`]).
---
--- `cosmic test` holds the lock for its whole run ([`internal.build.test`]), so a second run in the checkout waits
--- for the first. No run can then remove the closure stores of another, as its sweep of them would
--- ([`internal.build.test_key`]'s `sweep_stores`), or write another's projection under it. A run that finds the tool
--- stale holds the lock until it re-enters the command on the tool it wrote (internal/build/reboot.tl's `serialize`).
--- `bin/zig build boot` holds it from before its build until its end (internal/build/zig.tl). A projection write
--- holds it while writing ([`internal.build.writer`]'s `write_result`). Without the lock, two runs in one checkout
--- that both find the tool stale (for example, an editor, a watcher, and a terminal) would rebuild it at the same
--- time. Each writes cosmic.db and carried.db through the same fixed `.building` name ([`writer.write_result`],
--- [`writer.carried`]), so one would remove and overwrite the other's files.
---
--- A verb that only reads ([`cmd/cosmic/verb_spec.tl`]'s `reads`: `docs`, `uses`, `todos`, `bom`, `help`,
--- `cosmic lsp`) never waits for the lock. If another run holds the lock, a read-only verb does not rebuild a stale
--- tool or write a projection ([`rebuild_lock.try_hold`]). Instead, it reports this once and continues with its own
--- code, reading what is there. `sql` never takes the lock.
---
--- The lock is a `flock` on `rebuild.lock` and, on Linux, an SQLite write lock on the same file as an empty database
--- (a transaction that writes nothing). An older tool without `flock` takes only SQLite's lock, which is an fcntl
--- lock. Linux keeps the two lock types separate, so a run holding only one would not exclude a run holding only the
--- other. On Linux, this tool takes both locks: the `flock` first and SQLite's lock second. Because no run holds
--- SQLite's lock while waiting for `flock`, two runs taking both cannot wait on each other, and a run holding `flock`
--- waits only on a run holding SQLite's lock alone, which waits on nothing. macOS and the BSDs keep both lock types
--- in one list, where a whole-file `flock` conflicts with any fcntl lock of another owner, including this process's
--- own SQLite handle. There, `flock` alone excludes both kinds of tool, and taking SQLite's lock as well would always
--- find it busy. The same holds for a checkout that Linux accesses over NFS or SMB, which turn `flock` into a
--- whole-file fcntl lock. [`sys.flock_kind`] reports which behavior the lock file has.
---
--- The system drops the lock with its descriptors, so a holder that dies or execs (each descriptor is opened
--- close-on-exec) never leaves the lock held. Closing any descriptor of the file drops every fcntl lock the process
--- holds on it, so a holder does not open and close another descriptor for the file while holding the lock. A
--- sandboxed test worker never takes the lock, because only the tree's own tool ([`tree.own_tool`]) rebuilds.
-- The SQLite half stays: any checkout can build a commit from before
-- the flock (a bisect, an older branch), and that tool takes only
-- SQLite's.
---
--- A child of a holder that must take the lock itself (the `bin/zig build boot` a stale tool starts, and the boot
--- bridge that boot starts) is handed the lock instead (`handed_variable`), because a lock its parent holds keeps it
--- out.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local file_time = require("internal.build.file_time")
local log = require("internal.build.logger").log

--- The lock's descriptor and SQLite handle, each nil if released or never taken. Closing the claim releases both.
local class Claim
  mut fd: integer?
  mut db?: Sqlite.Handle

  function __close(self)
    local db, fd = self.db, self.fd
    self.db, self.fd = nil, nil
    if db ~= nil then
      local _, _ = db:close()
    end
    if fd ~= nil then
      local _, _ = sys.close(fd)
    end
  end
end

local record rebuild_lock

  --- What the run holding the lock is doing, as a waiting run names it.
  enum Role
    "test"
    "rebuild"
    "write"
    "remake"
  end

  --- What `take` found of the lock: this process holds it, or another
  --- run held it past the wait.
  enum Taken
    "held"
    "busy"
  end

  --- The lock's descriptor and SQLite handle, each nil if released or never taken.
  type Claim = Claim
end

--- One millisecond, which [`sys.flock`] and SQLite count their waits in.
local MS <const> = Clock.ms(1)

--- What a role's holder is doing, as a waiting run says it. internal/build/zig.tl
--- keeps a copy (internal/build/zig_test.tl holds the two alike).
local doing: {string:string} = {
  test = "is running its tests",
  rebuild = "is rebuilding the tool",
  write = "is writing its projection",
  remake = "is making its working database again",
}

--- Environment variable set by a lock holder to the lock's path for a child that would take the lock itself. If a
--- boot (internal/build/zig.tl), a projection write (`hold` as "write"), or a working-database remake (`hold` as
--- "remake") finds the lock busy and this variable set to that lock's path, it continues under its parent's hold
--- instead of waiting. If it finds the lock free, it takes the lock, so a leftover variable in the environment holds
--- nothing up. A `cosmic test` run never continues under this variable and does not pass it to its workers
--- ([`internal.build.test_key`]'s `worker_environment`).
local handed_variable <const>: Env.Name = "COSMIC_REBUILD_LOCK_HANDED"

--- How long a waiting run waits between reminders that it is still waiting.
local reminder_ns <const> = Clock.seconds(15)

--- Formats `waited_ns` (how long a run has waited or a holder has held its lock) for a waiting run's message: whole
--- seconds under two minutes, and whole minutes ("3 min") from two minutes on.
function rebuild_lock.elapsed(waited_ns: integer): string
  if waited_ns < Clock.minutes(2) then
    return tostring(waited_ns // Clock.seconds(1)) .. " s"
  end
  return tostring(waited_ns // Clock.minutes(1)) .. " min"
end
local elapsed = rebuild_lock.elapsed

--- Returns how long the holder that wrote `path` has held its lock, formatted with [`rebuild_lock.elapsed`], or nil
--- if the file cannot be read or has a modification time ahead of the clock. Uses the file's age rather than a
--- timestamp inside the file, because every holder writes the file as soon as it takes the lock. This keeps the
--- two-line `pid` and role format compatible with older tools in both directions.
local function held_for(path: string): string?
  local st, _ = sys.stat(path)
  if st == nil then return nil end
  local held_ns = Clock.now_ns() - file_time.ns(st.mtime, st.mtime_ns)
  if held_ns < 0 then return nil end
  return elapsed(held_ns)
end

local type Lock = rebuild_lock.Claim

--- The lock this process holds, kept here so it lives as long as the
--- process does, or until the exec that replaces it.
local record Hold
  mut lock?: Lock
  --- The path of the lock, as [`internal.build.paths`] names it, so two spellings
  --- of a root that resolve to one build directory hold one lock.
  mut path?: string
  --- The lock whose holder this process has said it does not wait for
  --- ([`rebuild_lock.tell_not_waiting`]).
  mut told?: string
end

local held: Hold = {}

--- Takes SQLite's half of the lock on `path` into `lock`, waiting up to `wait_ns`. Returns "held", "busy", or nil and
--- an error message on failure.
local function take_sqlite(lock: Lock, path: string,
                           wait_ns: integer): rebuild_lock.Taken?, string
  local db, db_trouble = Sqlite.open(path, { writable = true })
  if db == nil then
    return nil, tostring(db_trouble)
  end
  lock.db = db
  db:busy_timeout(wait_ns)
  local begun, why = db:exec("BEGIN IMMEDIATE")
  if begun then return "held", "" end
  if why.kind == "cancelled" then return nil, "interrupted while waiting for " .. path end
  if why.code == Sqlite.BUSY then return "busy", "" end
  return nil, path .. ": " .. why.message
end

--- Why there is no lock to have: another run held it past the wait, or its directory is gone.
local enum Missed
  "busy"
  "gone"
end

--- What [`acquire`] returns.
local type Asked = Lock | Missed

--- Takes both halves of the lock on `path`, creating the file if it is missing and waiting up to `wait_ns` in total.
--- Returns the lock, a [`Missed`] reason, or nil and an error message if the lock could not be requested. If one half
--- is taken and the other is not, the first half is released. The directory may be gone once a wait ends, because a
--- build directory is set aside under its lock ([`internal.build.cache_places`]).
local function acquire(path: string, wait_ns: integer): Asked?, string
  local started_ns = Clock.monotonic_ns()
  -- For writing, which an exclusive flock over NFS or SMB needs.
  local fd, open_trouble, open_errno = sys.open(path, sys.O_RDWR | sys.O_CREAT, 0x1a4)
  if fd == nil then
    if open_errno == sys.ENOENT then return "gone", "" end
    return nil, path .. ": " .. open_trouble
  end
  local taking <close>: Lock = { fd = fd, db = nil }
  local flocked, flock_trouble, errno = sys.flock(fd, "exclusive", Clock.ceil(wait_ns, MS))
  if not flocked then
    local name = sys.errno_name(errno)
    if name == "ETIMEDOUT" then
      return "busy", ""
    elseif name == "EINTR" then
      return nil, "interrupted while waiting for " .. path
    end
    return nil, path .. ": " .. flock_trouble
  end
  -- From here on the file stays at `path`: only a holder of this lock moves it. Over NFS, this check may still see a
  -- file that another host has just moved.
  local own, _ = sys.fstat(fd)
  local st, _ = sys.stat(path)
  if own == nil or st == nil or own.dev ~= st.dev or own.ino ~= st.ino then
    return "gone", ""
  end
  local kind, kind_trouble = sys.flock_kind(fd)
  if kind == nil then
    return nil, path .. ": " .. kind_trouble
  end
  if kind == "apart" then
    local left_ns = wait_ns - (Clock.monotonic_ns() - started_ns)
    local taken, trouble = take_sqlite(taking, path, math.max(left_ns, 0))
    if taken == nil then
      return nil, trouble
    elseif taken == "busy" then
      return "busy", ""
    end
  end
  local holding: Lock = { fd = taking.fd, db = taking.db }
  taking.fd, taking.db = nil, nil
  return holding, ""
end

--- Takes the rebuild lock for `root` as `role` (defaults to "rebuild"), waiting up to `wait_ns` in total for a
--- holding run. `wait_ns` must be between 0 and [`Poll.MOST_NS`] (the maximum [`sys.flock`]'s C int of milliseconds
--- holds); any other value raises. Returns "held" once this process holds the lock (immediately if it already does),
--- "busy" if another run held it past the wait, or nil and an error message if the lock could not be requested (the
--- file cannot be opened for writing, a [`Signal.guard`] caught a signal during the wait, or this process holds
--- another checkout's lock). If one half is taken and the other is not, the first half is released. If the build
--- directory is gone before or after the wait, it is recreated ([`internal.build.paths`]' `prepare`) and its lock is
--- requested with the remaining wait time.
function rebuild_lock.take(root: string, wait_ns: integer,
                           role?: rebuild_lock.Role): rebuild_lock.Taken?, string
  if wait_ns < 0 or wait_ns > Poll.MOST_NS then
    error("rebuild_lock.take: the wait is out of range", 2)
  end
  local directory, directory_trouble = build_paths.directory(root)
  if directory == nil then return nil, directory_trouble end
  local layout = build_paths.under(directory)
  local path = layout.lock
  if held.lock ~= nil then
    local held_path = held.path
    if held_path == path then
      return "held", ""
    end
    return nil, "this process holds " .. tostring(held_path) ..
      " and cannot take another checkout's lock"
  end
  local started_ns = Clock.monotonic_ns()
  local got, trouble = acquire(path, wait_ns)
  local tries = 1
  while got == "gone" and tries < 3 do
    local made, made_trouble = build_paths.prepare(root)
    if made == nil then return nil, made_trouble end
    got, trouble = acquire(path, math.max(0, wait_ns - (Clock.monotonic_ns() - started_ns)))
    tries = tries + 1
  end
  if got == nil then return nil, trouble end
  if got == "busy" then return "busy", "" end
  if got == "gone" then return nil, path .. ": its directory is gone" end
  local holding: Lock = got
  held.lock, held.path = holding, path
  -- Written to a temporary file and renamed into place, so a waiting run reads either the complete new file or the
  -- old file.
  local aside = layout.holder .. "." .. tostring(sys.getpid())
  local written, _ = Fs.write(aside, tostring(sys.getpid()) .. "\n" .. (role or "rebuild") .. "\n")
  if written then
    local _, _ = Fs.rename(aside, layout.holder)
  end
  return "held", ""
end

--- Takes the rebuild lock of `directory` without waiting, for a pass over other checkouts' directories
--- ([`internal.build.cache_lifetime`]) rather than a run in one of them. It is the same lock [`take`] takes, so a run
--- that holds it blocks this call. Returns the lock, held until closed; nil and "" if another run holds it; or nil
--- and an error message if it cannot be acquired. Records no holder and leaves this process's own hold of another
--- directory unchanged.
function rebuild_lock.claim(directory: string): rebuild_lock.Claim?, string
  local path = build_paths.under(directory).lock
  local got, trouble = acquire(path, 0)
  if got == nil then return nil, trouble end
  if got == "busy" then return nil, "" end
  if got == "gone" then return nil, path .. ": its directory is gone" end
  return got, ""
end

--- Returns true if another run holds the rebuild lock of `directory` now. Takes the lock without waiting and releases
--- it at once, recording no holder, as [`rebuild_lock.claim`] does. Returns false if this process holds it, or nil
--- and an error message if it cannot be acquired.
function rebuild_lock.held_elsewhere(directory: string): boolean?, string
  local path = build_paths.under(directory).lock
  if held.lock ~= nil and held.path == path then
    return false, ""
  end
  local lock, trouble = rebuild_lock.claim(directory)
  if lock == nil then
    if trouble == "" then return true, "" end
    return nil, trouble
  end
  do
    local _closing <close> = lock
  end
  return false, ""
end

--- Returns true if this process holds the rebuild lock of `root`.
function rebuild_lock.holds(root: string): boolean
  return held.lock ~= nil and held.path == build_paths.resolve(root).lock
end

--- Releases the rebuild lock if this process holds it.
function rebuild_lock.release()
  local lock = held.lock
  held.lock, held.path = nil, nil
  if lock ~= nil then
    local _letting <close> = lock
  end
end

--- Returns a description of the run holding the lock under `root` and what it is doing, such as "another cosmic run
--- (pid 12) in this checkout is running its tests". Called after this run fails to take the lock.
---
--- The holder file may still name the previous holder before a new holder overwrites it, so a pid with no live
--- process, or this process's own pid (a holder that re-entered this process), is omitted. A pid written from another
--- pid namespace (such as a container sharing the checkout) names the pid in that namespace, not a process here. A
--- holder that names no role is treated as rebuilding. A holder named by its pid includes the file's age as the hold
--- duration ([`held_for`]): "... is running its tests (it has held the lock for 4 min)", to tell a long run from a
--- stopped one.
function rebuild_lock.holder(root: string): string
  local file = build_paths.resolve(root).holder
  local text, _ = Fs.read(file)
  local pid: integer? = nil
  local role = "rebuild"
  if text ~= nil then
    local number, named = text:match("^(%d+)\n(%l*)\n?$")
    pid = math.tointeger(tonumber(number))
    if named ~= nil and doing[named] ~= nil then
      role = named
    end
  end
  local who = "another cosmic run"
  local since = ""
  if pid ~= nil and pid ~= sys.getpid() then
    local alive, _ = sys.kill(pid, 0)
    if alive then
      who = "another cosmic run (pid " .. tostring(pid) .. ")"
      local age = held_for(file)
      if age ~= nil then since = " (it has held the lock for " .. age .. ")" end
    end
  end
  return who .. " in this checkout " .. assert(doing[role], "unknown lock role") .. since
end

--- Returns the suffix appended to a waiting run's message, naming the lock of `root` that it waits for.
function rebuild_lock.suffix(root: string): string
  return " (one run at a time holds " .. build_paths.resolve(root).lock .. ")"
end

--- Returns a copy of `environment` with `handed_variable` set to the lock of `root` held by this process, handing the
--- lock on to a child that would take it.
function rebuild_lock.hand(environment: {string:string}, root: string): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  out[handed_variable] = build_paths.resolve(root).lock
  return out
end

--- Returns a copy of `environment` with `handed_variable` removed, for processes started by a `cosmic test` run,
--- which do not hold this run's lock.
function rebuild_lock.unhanded(environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  out[handed_variable] = nil
  return out
end

--- Returns true if a parent holding the rebuild lock of `root` handed it to this process through `handed_variable`.
--- Compares the file itself rather than its path, because the variable may spell the path differently (a boot's
--- bridge is given its root as `<root>/.`).
local function handed(root: string): boolean
  local named = Env.read(handed_variable)
  if named == nil or named == "" then
    return false
  end
  local given, _ = sys.stat(named)
  local own, _ = sys.stat(build_paths.resolve(root).lock)
  return given ~= nil and own ~= nil and given.dev == own.dev and given.ino == own.ino
end

--- Waits for the rebuild lock of `root` held by another run and takes it as `role`. Logs `line` first, then emits a
--- reminder every `interval_ns` (defaults to 15 seconds; tests shorten this) for as long as it takes. Each reminder
--- goes to `say` (defaults to the logger's complaint; tests override this). Returns false and an error message if it
--- cannot take the lock.
function rebuild_lock.wait(root: string, role: rebuild_lock.Role,
                           line: string, interval_ns?: integer,
                           say?: function(string)): boolean, string
  local step = interval_ns or reminder_ns
  log:complain(line)
  local waited_ns, since_ns = 0, Clock.monotonic_ns()
  while true do
    local taken, trouble = rebuild_lock.take(root, math.max(0, step - (Clock.monotonic_ns() - since_ns)), role)
    if taken == nil then
      return false, trouble
    end
    if taken == "held" then
      return true, ""
    end
    if Clock.monotonic_ns() - since_ns < step then
      -- In a page the lock is refused at once: its holder runs only while this program sleeps.
      local slept, sleep_trouble = Clock.sleep(math.min(step, Clock.ms(100)))
      if not slept then return false, tostring(sleep_trouble) end
    else
      since_ns = Clock.monotonic_ns()
      waited_ns = waited_ns + step
      local reminder = "still waiting, " .. elapsed(waited_ns) ..
        " on: " .. rebuild_lock.holder(root) .. rebuild_lock.suffix(root)
      if say ~= nil then
        say(reminder)
      else
        log:complain(reminder)
      end
    end
  end
end

--- Takes the rebuild lock of `root` as `role` without waiting, with the same return convention as
--- [`rebuild_lock.hold`]: true if this call took it, false if this process already held it or a parent handed it on
--- for a write or a remake, nil and "" if another run holds it, or nil and an error message if it cannot be acquired.
local function at_once(root: string, role: rebuild_lock.Role): boolean?, string
  if rebuild_lock.holds(root) then
    return false, ""
  end
  local directory, made_trouble = build_paths.prepare(root)
  if directory == nil then
    return nil, made_trouble
  end
  local taken, trouble = rebuild_lock.take(root, 0, role)
  if taken == nil then
    return nil, trouble
  end
  if taken == "held" then
    return true, ""
  end
  if (role == "write" or role == "remake") and handed(root) then
    return false, ""
  end
  return nil, ""
end

--- Acquires the rebuild lock of `root` as `role` for `what` (a verb name used in log messages). Returns true if this
--- call took the lock; the caller releases it with [`rebuild_lock.release`] when done or lets process exit release
--- it. Returns false if this process already held the lock, or, for a write or a remake, a parent that holds it
--- handed it on (`handed_variable`). If another run holds the lock, logs that run and what it is doing and waits for
--- it (`wait`), which may be a whole `cosmic test` run. Returns nil and an error message if taking the lock fails.
---
--- Must be called without holding anything the other run may wait for, especially a transaction on the working
--- database ([`internal.build.work`]).
function rebuild_lock.hold(root: string, role: rebuild_lock.Role,
                           what: string): boolean?, string
  local took, trouble = at_once(root, role)
  if took ~= nil then
    return took, ""
  end
  if trouble ~= "" then
    return nil, trouble
  end
  local waited, wait_trouble = rebuild_lock.wait(root, role, what .. ": " ..
      rebuild_lock.holder(root) .. "; waiting for it" .. rebuild_lock.suffix(root))
  if not waited then
    return nil, wait_trouble
  end
  return true, ""
end

--- Logs once per lock in this process, on stderr, that the read-only `verb` is not waiting for the run holding the
--- rebuild lock of `root` (which may be a whole `cosmic test` run) and is reading what is there. Matches how
--- [`work.tell_busy`] logs once for a working database.
function rebuild_lock.tell_not_waiting(verb: string, root: string)
  local path = build_paths.resolve(root).lock
  if held.told == path then return end
  held.told = path
  log:complain(verb .. ": " .. rebuild_lock.holder(root) ..
      "; not waiting for it, reading what is there" .. rebuild_lock.suffix(root))
end

--- Tries to acquire the rebuild lock of `root` as `role` without waiting, like [`rebuild_lock.hold`] but
--- non-blocking. A read-only verb ([`cmd/cosmic/verb_spec.tl`]'s `reads`) calls this before a write its lookup would
--- make under the lock, skipping the write rather than waiting. Returns the same values as `hold` if this process
--- holds or takes the lock, or if acquiring it fails. If another run holds the lock, logs that for `what`
--- ([`rebuild_lock.tell_not_waiting`]) and returns nil and "".
function rebuild_lock.try_hold(root: string, role: rebuild_lock.Role,
                               what: string): boolean?, string
  local took, trouble = at_once(root, role)
  if took ~= nil then
    return took, ""
  end
  if trouble == "" then
    rebuild_lock.tell_not_waiting(what, root)
  end
  return nil, trouble
end

return rebuild_lock
