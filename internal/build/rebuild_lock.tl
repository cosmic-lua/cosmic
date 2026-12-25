--- A project's rebuild lock, `rebuild.lock` in its build directory
--- ([`internal.build.paths`]): what makes one run at a time rebuild or boot the
--- tool, run the tree's tests, write a projection there, `cosmic.db`, or
--- remove a working database of another schema and make it again
--- ([`internal.build.work`]).
---
--- `cosmic test` holds it for its whole run ([`internal.build.test`]), so a second
--- run in the checkout waits for the first: one run's closure stores,
--- its sweep of them ([`internal.build.test_key`]'s `sweep_stores`) and its projection
--- are never another's to remove or write under it. A run that finds
--- the tool stale holds it from then until it re-enters the command on
--- the tool it wrote (internal/build/reboot.tl's `serialize`), a `bin/zig build
--- boot` from before its build to its end (internal/build/zig.tl), and a write
--- of the projection while it writes ([`internal.build.writer`]'s `write_result`).
--- Without it, two runs in one checkout that both find the tool stale
--- (an editor, a watcher and a terminal, say) would rebuild it at once:
--- each writes cosmic.db and carried.db aside through the same
--- fixed `.building` name ([`writer.write_result`], [`writer.carried`]),
--- which the other removes and writes into under it.
---
--- A verb that only reads ([`cmd/cosmic/verb_spec.tl`]'s `reads`: `docs`, `uses`,
--- `todos`, `bom`, `help`, `cosmic lsp`) never waits for it. Where
--- another run holds it, such a verb rebuilds no stale tool and writes
--- no projection ([`rebuild_lock.try_hold`]): it says so once and goes on
--- with its own code, reading what is there. `sql` never takes it.
---
--- It is a `flock` of `rebuild.lock` and, on Linux, an SQLite write
--- lock on the same file as an empty database, a transaction nothing
--- writes. A tool from before the flock takes only SQLite's, which is an
--- fcntl lock. Linux keeps the two kinds of lock apart, so a run holding
--- only one would not exclude a run holding only the other: there this
--- tool takes both, the flock first and SQLite's second. No run then
--- holds SQLite's while it waits for the flock, so two runs taking both
--- cannot wait on each other, and one that holds the flock waits only on
--- a run holding SQLite's alone, which waits on nothing. macOS and the
--- BSDs keep the two in one list, where a whole-file flock conflicts
--- with any fcntl lock of another owner, this process's own SQLite
--- handle included: there the flock alone excludes both kinds of tool,
--- and taking SQLite's as well would find it always busy. So does a
--- checkout Linux reaches over NFS or SMB, which make a flock a
--- whole-file fcntl lock: [`sys.flock_kind`] says which the lock's file
--- is.
---
--- The system drops the lock with its descriptors, so a holder that dies
--- or execs (each is opened close-on-exec) never leaves it held. Closing
--- any descriptor of the file drops every fcntl lock the process holds
--- on it, so a holder opens and closes no other while it holds the lock.
--- A sandboxed test worker never takes it, since only the tree's own
--- tool ([`tree.own_tool`]) rebuilds.
-- The SQLite half stays: any checkout can build a commit from before
-- the flock (a bisect, an older branch), and that tool takes only
-- SQLite's.
---
--- A child of a holder that must take the lock itself -- the `bin/zig
--- build boot` a stale tool starts, and the boot bridge that boot starts
--- -- is handed it instead (`handed_variable`), since a lock its parent
--- holds keeps it out.

local build_paths = require("internal.build.paths")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local file_time = require("internal.build.file_time")
local log = require("internal.build.logger").log

--- The lock's descriptor and SQLite handle, each nil once let go or
--- never taken; closing it lets both go.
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

  --- The lock's descriptor and SQLite handle, each nil once let go or
  --- never taken.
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

--- Set by a holder in the environment of a child that would take the
--- lock itself, to the lock's path: a boot (internal/build/zig.tl), or a write of
--- the projection or a remake of the working database (`hold` as "write"
--- or "remake"), that finds the lock busy and this naming it goes on
--- under its parent's hold rather than wait for it.
--- One that finds the lock free takes it, so a variable left in an
--- environment it no longer describes holds nothing up; a `cosmic test`
--- run never goes on under it, and gives none to its workers
--- ([`internal.build.test_key`]'s `worker_environment`).
local handed_variable <const>: Env.Name = "COSMIC_REBUILD_LOCK_HANDED"

--- How long a waiting run waits in one go before it says it still is.
local reminder_ns <const> = Clock.seconds(15)

--- How long a run has waited, or a holder held its lock, as a waiting
--- run says it: seconds up to two minutes, whole minutes ("3 min") after.
function rebuild_lock.elapsed(waited_ns: integer): string
  if waited_ns < Clock.minutes(2) then
    return tostring(waited_ns // Clock.seconds(1)) .. " s"
  end
  return tostring(waited_ns // Clock.minutes(1)) .. " min"
end
local elapsed = rebuild_lock.elapsed

--- How long the holder that wrote the file `path` has held its lock, as
--- [`rebuild_lock.elapsed`] says it: the file's age, since a holder
--- writes it the moment it takes the lock, as every tool that writes one
--- does. Nil where the file cannot be read or is dated ahead of the clock.
--- The age, not a time written in it, is what a reader goes by, so a
--- file of the two lines `pid` and role an older tool writes says it too,
--- and that tool still reads this one's.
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

--- Takes SQLite's half of the lock on `path` into `lock`, waiting up to
--- `wait_ns`. Returns "held", "busy", or nil and why.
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

--- What [`acquire`] answers.
local type Asked = Lock | Missed

--- Takes both halves of the lock on the file `path`, making it where it
--- is missing, waiting up to `wait_ns` in all. The lock, or which of
--- [`Missed`] it met, or nil and why where it could not be asked for at
--- all. A half taken is let go again whenever the other is not. The
--- directory may be gone once a wait ends, since a build directory is set
--- aside under its lock ([`internal.build.cache_places`]).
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
  -- From here on the file stays at `path`: only a holder of this lock moves it. Over NFS, this may still be told of a
  -- file another host has just moved.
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

--- Takes the rebuild lock of `root` as `role` ("rebuild" unless
--- given), waiting up to `wait_ns` (0 to [`Poll.MOST_NS`], which [`sys.flock`]'s
--- C int of milliseconds holds; another raises)
--- in all for a run that holds it. Returns "held" once this process
--- holds it -- at once when it already does -- "busy" when another run
--- held it past the wait, or nil and why when the lock could not be
--- asked for at all (its file cannot be opened for writing, a
--- [`Signal.guard`] caught a signal during the wait, this process holds
--- another checkout's). A half taken is let go again whenever the
--- other is not. A build directory that is gone, before the wait or at its end,
--- is made again ([`internal.build.paths`]' `prepare`), and its lock is asked for with what is left of the wait.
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
      " and cannot take another checkout's too"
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
  -- Written aside and moved into place, so a waiting run reads a whole
  -- one or the one before.
  local aside = layout.holder .. "." .. tostring(sys.getpid())
  local written, _ = Fs.write(aside, tostring(sys.getpid()) .. "\n" .. (role or "rebuild") .. "\n")
  if written then
    local _, _ = Fs.rename(aside, layout.holder)
  end
  return "held", ""
end

--- Takes the rebuild lock of the build directory `directory` without
--- waiting, for a pass over other checkouts' directories
--- ([`internal.build.cache_lifetime`]) rather than a run in one of them: it is
--- the very lock [`take`] takes, so a run that holds it keeps the
--- directory from this one. The lock, held until it is closed; nil and
--- "" where another run holds it; nil and why where it cannot be asked
--- for. It names no holder, and leaves this process's own hold of
--- another directory as it is.
function rebuild_lock.claim(directory: string): rebuild_lock.Claim?, string
  local path = build_paths.under(directory).lock
  local got, trouble = acquire(path, 0)
  if got == nil then return nil, trouble end
  if got == "busy" then return nil, "" end
  if got == "gone" then return nil, path .. ": its directory is gone" end
  return got, ""
end

--- Whether another run holds the rebuild lock of the build directory
--- `directory` now: the lock is taken without waiting and let go again at
--- once, naming no holder, as [`rebuild_lock.claim`] takes it. False where
--- this process holds it; nil and why where it cannot be asked for.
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

--- Whether this process holds the rebuild lock of `root`.
function rebuild_lock.holds(root: string): boolean
  return held.lock ~= nil and held.path == build_paths.resolve(root).lock
end

--- Lets go of the rebuild lock this process holds, if it holds it.
function rebuild_lock.release()
  local lock = held.lock
  held.lock, held.path = nil, nil
  if lock ~= nil then
    local _letting <close> = lock
  end
end

--- The run holding the lock under `root`, and what it is doing, as a
--- waiting run names them -- "another cosmic run (pid 12) in this
--- checkout is running its tests" -- read once this run has failed to
--- take it. The file may still name the run before, which a new holder
--- has not yet written over: a pid no live process has, or this one's
--- own (a holder that re-entered this process), is left unnamed. One a
--- holder in another pid namespace wrote -- a container sharing the
--- checkout -- names what that namespace called it, not a process here.
--- A holder that names no role, as a tool from before roles did, is
--- taken to be rebuilding. A holder named by its pid is said to have held
--- the lock as long as its file is old ([`held_for`]): "...
--- is running its tests (it has held the lock for 4 min)", which tells a
--- long run from one that has stopped.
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
  return who .. " in this checkout " .. assert(doing[role], "a role held is one with what it is doing") .. since
end

--- What a waiting run's line ends with: the lock it waits for.
function rebuild_lock.suffix(root: string): string
  return " (one run at a time holds " .. build_paths.resolve(root).lock .. ")"
end

--- `environment` with the lock of `root`, which this process holds,
--- handed on to a child that would take it (`handed_variable`).
function rebuild_lock.hand(environment: {string:string}, root: string): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  out[handed_variable] = build_paths.resolve(root).lock
  return out
end

--- `environment` with no lock handed on in it (`handed_variable`), for
--- what a `cosmic test` run starts: none of it holds this run's lock.
function rebuild_lock.unhanded(environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    out[name] = value
  end
  out[handed_variable] = nil
  return out
end

--- Whether a parent holding the rebuild lock of `root` handed it to this
--- process (`handed_variable`): the variable names the lock's file, by
--- a path that may be spelled otherwise than this process spells it (a
--- boot's bridge is given its root as `<root>/.`), so it is told by the
--- file it names.
local function handed(root: string): boolean
  local named = Env.read(handed_variable)
  if named == nil or named == "" then
    return false
  end
  local given, _ = sys.stat(named)
  local own, _ = sys.stat(build_paths.resolve(root).lock)
  return given ~= nil and own ~= nil and given.dev == own.dev and given.ino == own.ino
end

--- Waits for the rebuild lock of `root`, which another run holds, to
--- take it as `role`, having said `line`; says it still waits every
--- `interval_ns` (15 seconds unless given, which a test shortens), for as
--- long as it takes; each reminder goes to `say` (the logger's complaint
--- unless given, which a test takes in its place). Returns nil and why
--- when it cannot.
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

--- The lock of `root` taken as `role` without waiting, as
--- [`rebuild_lock.hold`] returns: true when this call took it, false
--- when this process held it already or a parent handed it on for a
--- write or a remake; nil and "" where another run holds it, nil and why
--- where it cannot be asked for.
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

--- Holds the rebuild lock of `root` as `role` before this run goes on,
--- for `what` (a verb, which names itself in what it says). Returns
--- true when this call took it -- the caller releases it
--- ([`rebuild_lock.release`]) when done, or leaves it to its exit -- and
--- false when this process held it already, or, for a write or a remake,
--- a parent that holds it handed it on (`handed_variable`). A run that finds
--- another holding it says so, naming that run and what it is doing,
--- and waits for it (`wait`): the other may be a whole `cosmic test`
--- run. Returns nil and why when it cannot take the lock.
---
--- It must be called holding nothing that run may wait for: the working
--- database's transaction above all ([`internal.build.work`]).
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

--- Says once a process, on stderr, that `verb`, one that only reads,
--- does not wait for the run holding the rebuild lock of `root`, which
--- may be a whole `cosmic test` run, and reads what is there: once for
--- each lock, as [`work.tell_busy`] says once of a working database.
function rebuild_lock.tell_not_waiting(verb: string, root: string)
  local path = build_paths.resolve(root).lock
  if held.told == path then return end
  held.told = path
  log:complain(verb .. ": " .. rebuild_lock.holder(root) ..
      "; not waiting for it, reading what is there" .. rebuild_lock.suffix(root))
end

--- Holds the rebuild lock of `root` as `role` as [`rebuild_lock.hold`]
--- does, but waits for no other run: what a verb that only reads
--- ([`cmd/cosmic/verb_spec.tl`]'s `reads`) asks before a write its lookup would
--- make under the lock, which it leaves unmade rather than wait. Returns
--- as `hold` does where this process holds the lock, and nil and ""
--- where another run holds it, having said so for `what`
--- ([`rebuild_lock.tell_not_waiting`]).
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
