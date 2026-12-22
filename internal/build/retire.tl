--- Removes what no run has used for thirty days from the caches every checkout shares, at most once a day for each
--- directory: that age, the date of a pass, the way an unused path goes, and what holds one.
---
---     cosmic --standalone internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]
---
--- [`internal/build/zig.tl`] runs it so ([`retire.main`]) over the pinned zigs, the patched libraries beside one, and the
--- patched vendor trees. That is on the bootstrap binary's own standard library, so this file requires `cosmic.*`
--- modules only. [`internal.build.cache_lifetime`] prunes the build directories by it, [`internal.build.standalone`] its
--- kept compiles, and `cosmic test` the launcher's cores ([`retire.cores`]). The rows of the shared databases live as
--- long by a figure of their own, since the test harness, which writes some of them, cannot reach this file; and
--- [`cosmic.child.hold`], which is the standard library's, retires its copies of a core by rules of its own.
---
--- A path is renamed aside before it is removed, and put back if a run dated it in the meantime ([`retire.set_aside`]). So a
--- run that dates its use before it reads the path finds it, unless it reads in the moment between that rename and
--- the putting back, which only a path unused for thirty days can see. Nothing here fails a run: what
--- cannot be removed stays.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record retire
  --- How long a path lives after its last use, in seconds.
  KEPT_S: integer
  --- How long a pass over a directory spares it after the one before, in seconds.
  DAY_S: integer
  --- What the name of a path set aside to be removed has after its own, before the process's id.
  ASIDE: string

  --- A path set aside ([`retire.set_aside`]), by its name.
  record Aside
    --- The name it had.
    name: string
    --- The process that set it aside.
    pid: integer
  end

  --- A file or directory a live process holds ([`retire.holders`]).
  record Holder
    pid: integer
    --- Its canonical path, "" where only the file is known.
    path: string
    --- The file, by its device and inode.
    dev?: integer
    ino?: integer
  end

  --- A question of what live processes hold, asked of the system once, when a pass first has something to remove
  --- ([`retire.held`]).
  record Asker
    --- The `/proc` to ask in, where it is not this system's own.
    procs?: string
    --- How long the asking took, in nanoseconds.
    mut took_ns: integer
    mut asked: boolean
    mut holders?: {Holder}
  end
end

retire.KEPT_S = 30 * 24 * 3600
retire.DAY_S = 24 * 3600
retire.ASIDE = ".pruning-"

local KEPT_S <const>, DAY_S <const> = retire.KEPT_S, retire.DAY_S
local ASIDE <const> = retire.ASIDE

--- The file in a directory whose modification time dates the last pass over it.
local PASS <const> = ".retired"

--- The present, in seconds.
local function present(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- How old the regular file at `path` is on `now`, in seconds; nil where there is none, or it is a link or another kind.
local function age_of(path: string, now: integer): integer?
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "file" then return nil end
  return now - st.mtime
end

--- Dates the file at `path` at `now`, made empty where it is missing. False and why where it could not.
function retire.date(path: string, now: integer): boolean, string
  local fd, why = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return false, path .. ": " .. why end
  local _, _ = sys.close(fd)
  local dated, date_why = sys.utimensat(path, nil, nil, now, 0)
  if not dated then return false, path .. ": " .. date_why end
  return true, ""
end

--- Whether a pass dated by the file at `pass` is due at `now`: not where one ran in the day before. A date after `now`,
--- as a clock set back leaves, spares nothing.
function retire.due(pass: string, now: integer): boolean
  local age = age_of(pass, now)
  return age == nil or age < 0 or age >= DAY_S
end

--- Begins a pass at `now`, dated by the file at `pass`: false where none is due, or where it cannot be dated, as each
--- run would then make one.
function retire.begin(pass: string, now: integer): boolean
  if not retire.due(pass, now) then return false end
  local dated, _ = retire.date(pass, now)
  return dated
end

--- What the name `name` of a path set aside says of it; nil for another name. A tool from before this file wrote
--- `.retiring-` for [`retire.ASIDE`].
function retire.aside_of(name: string): retire.Aside?
  local base, word, pid = name:match("^(.+)%.(%l+)%-(%d+)$")
  if base == nil or (word ~= "pruning" and word ~= "retiring") then return nil end
  return { name = base, pid = math.tointeger(tonumber(pid)) or 0 }
end

--- Renames `path` aside, then asks `unused` of it there: where a run has used it since, it is put back. Where it is now,
--- for the caller to remove; nil and "" where it was put back, nil and why where it could not be moved. One that
--- something made again at `path` meanwhile is the caller's to remove, whoever used it.
function retire.set_aside(path: string, unused: function(at: string): boolean): string?, string
  local aside = path .. ASIDE .. tostring(sys.getpid())
  local moved, move_why = Fs.rename(path, aside)
  if not moved then return nil, tostring(move_why) end
  if unused(aside) then return aside, "" end
  local back, back_why = Fs.rename(aside, path)
  if back then return nil, "" end
  local made, _ = sys.lstat(path)
  if made ~= nil then return aside, "" end
  return nil, tostring(back_why)
end

--- Removes `path`, a file or a directory's whole tree, where `unused` still says so of it once it is set aside
--- ([`retire.set_aside`]). Whether it went; nil and why where it could not.
function retire.remove(path: string, unused: function(at: string): boolean): boolean?, string
  local aside, why = retire.set_aside(path, unused)
  if aside == nil then
    if why == "" then return false, "" end
    return nil, why
  end
  local gone, gone_why = Fs.remove_tree(aside)
  if not gone then return nil, tostring(gone_why) end
  return true, ""
end

--- [`retire.remove`] of `path` where it is unused as it is, for a pass that leaves what it cannot remove. Whether it went.
local function went(path: string, unused: function(at: string): boolean): boolean
  if not unused(path) then return false end
  local gone, _ = retire.remove(path, unused)
  return gone == true
end

--- Whether the path at `path`, set aside by process `pid`, is one a pass that died left. A pass in another pid namespace
--- that shares the cache looks gone too: only an aside an hour old, far past the moment a pass holds one between
--- its rename and its recheck, is another's to remove.
local function abandoned(path: string, pid: integer, now: integer): boolean
  local st, _ = sys.lstat(path)
  if st == nil or pid <= 0 or pid > 0x7fffffff or pid == sys.getpid() or now - st.ctime <= 3600 then
    return false
  end
  local alive, _, errno = sys.kill(pid, 0)
  return not alive and errno == sys.ESRCH
end

--- What the process `pid`, whose directory of `/proc` is `process`, holds, added to `into`.
local function add_held(process: string, pid: integer, into: mut {retire.Holder})
  local function add(link: string)
    local to, _ = Fs.readlink(link)
    if to ~= nil and to:sub(1, 1) == "/" then into[#into + 1] = { pid = pid, path = to } end
  end
  -- The program by its file too: a process in a mount namespace of its own may have it under another name.
  local exe, _ = sys.stat(process .. "/exe")
  if exe ~= nil then into[#into + 1] = { pid = pid, path = "", dev = exe.dev, ino = exe.ino } end
  add(process .. "/exe")
  add(process .. "/cwd")
  local fds, _ = Fs.list(process .. "/fd")
  for _, fd in ipairs(fds or {}) do
    add(process .. "/fd/" .. fd)
  end
end

--- A name as lsof(8) prints it, back as it is but for its control bytes ([`retire.of_lsof`]): another byte it takes for
--- unprintable is `\x` and two hex digits, or a letter after a backslash, and a backslash is two.
local function unescaped(name: string): string
  local letters: {string:string} = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
  local out: mut {string} = {}
  local at = 1
  while at <= #name do
    local plain = name:match("^[^\\]+", at)
    local hex = name:match("^\\x(%x%x)", at)
    if plain ~= nil then
      out[#out + 1] = plain
      at = at + #plain
    elseif hex ~= nil then
      out[#out + 1] = string.char(math.tointeger(tonumber(hex, 16)) or 0)
      at = at + 4
    else
      local letter = name:sub(at + 1, at + 1)
      out[#out + 1] = letters[letter] or letter
      at = at + 2
    end
  end
  return table.concat(out)
end

--- What `text`, printed by `lsof -F pnDi`, says processes but `own` hold: a line for each field, its letter first, the
--- process's `p`, then for each file `f`, `D`, `i` and `n`. Nil where it names no file at all.
function retire.of_lsof(text: string, own: integer): {retire.Holder}?
  local out: mut {retire.Holder} = {}
  local seen = false
  local pid = 0
  local dev: integer? = nil
  local ino: integer? = nil
  for line in text:gmatch("[^\n]+") do
    local kind, value = line:sub(1, 1), line:sub(2)
    if kind == "p" then
      pid = math.tointeger(tonumber(value)) or 0
    end
    if kind == "p" or kind == "f" then
      dev, ino = nil, nil
    elseif kind == "D" then
      dev = math.tointeger(tonumber(value))
    elseif kind == "i" then
      ino = math.tointeger(tonumber(value))
    elseif kind == "n" and value:sub(1, 1) == "/" then
      seen = true
      if pid ~= own then
        local path = unescaped(value)
        out[#out + 1] = { pid = pid, path = path, dev = dev, ino = ino }
        -- A control byte is printed as `^` and the character 64 past it, the same as those two characters: held by both.
        local control = path:gsub("%^([@-_])", function(letter: string): string
          return string.char((letter:byte() or 0) ~ 64)
        end)
        if control ~= path then out[#out + 1] = { pid = pid, path = control } end
      end
    end
  end
  if not seen then return nil end
  return out
end

--- What the live processes but this one run, stand in and have open: a tool left running for weeks reads its modules
--- from its build directory, and starts its children from its core. Nil where that cannot be told. Linux tells by
--- `procs` (default `/proc`), which shows neither a process of another pid namespace, nor what one of another user, or
--- one that may not be traced, has; macOS by lsof(8), of this user's processes.
function retire.holders(procs?: string): {retire.Holder}?
  local own = sys.getpid()
  local host, _ = sys.uname()
  if procs == nil and host ~= nil and host.sysname == "Darwin" then
    -- It exits 1 where it could not tell of any one file, so its status says nothing. Started in `/`, so that it is
    -- itself no holder of the directory this process stands in.
    local asked, _ = Child.run({ "/usr/sbin/lsof", "-w", "-n", "-P", "-u", tostring(sys.getuid()), "-F", "pnDi" },
      { cwd = "/", stdin = "null", stdout = "capture", stderr = "null", timeout_ns = Clock.seconds(10),
        capture_limit = 64 * 1024 * 1024 })
    if asked == nil or asked.signal ~= nil or asked.timed_out or asked.truncated then return nil end
    return retire.of_lsof(asked.stdout or "", own)
  end
  local out: mut {retire.Holder} = {}
  local seen = false
  local base = procs or "/proc"
  local names, _ = Fs.list(base)
  for _, name in ipairs(names or {}) do
    local pid = if name:find("^%d+$") ~= nil then math.tointeger(tonumber(name)) else nil end
    if pid ~= nil then
      seen = true
      if pid ~= own then add_held(base .. "/" .. name, pid, out) end
    end
  end
  if not seen then return nil end
  return out
end

--- One pass's question of what processes hold, not asked yet.
function retire.asker(procs?: string): retire.Asker
  return { procs = procs, took_ns = 0, asked = false }
end

--- The answer to `asker` ([`retire.holders`]), asked for the first time or as it was then.
function retire.held(asker: retire.Asker): {retire.Holder}?
  if not asker.asked then
    local started = Clock.monotonic_ns()
    asker.asked = true
    asker.holders = retire.holders(asker.procs)
    asker.took_ns = Clock.monotonic_ns() - started
  end
  return asker.holders
end

--- The process of `holders` that runs the file at `path`, by any name, or has it, or a file under it, for its program,
--- open, or for its working directory; nil where none does.
function retire.holder_of(path: string, holders: {retire.Holder}): integer?
  local real, _ = sys.realpath(path)
  local st, _ = sys.stat(path)
  if real == nil or st == nil then return nil end
  local under = real .. "/"
  for _, one in ipairs(holders) do
    if one.path == real or one.path:sub(1, #under) == under or (one.ino == st.ino and one.dev == st.dev) then
      return one.pid
    end
  end
  return nil
end

--- The names [`retire.unused`] may remove from a directory, each a Lua pattern; "" names none.
local record Rule
  --- Directories, whose use is dated by a file beside each, its name and `.used`, so the directory's own bytes are
  --- left as made.
  dirs: string
  --- Files, whose use is their own modification time.
  files: string
end

--- Removes from `dir` each directory and file that `rule` names, but those named in `keep`, that no run dated for thirty
--- days before `now`, with a directory's stamp. A directory with no stamp is dated now, so one from before stamps
--- lives thirty days from the first pass that sees it. One a pass that died left aside goes once that pass's process
--- is gone, and a stamp whose directory is gone once it is thirty days old. A pass runs only where one is due
--- ([`retire.due`], by `dir/.retired`). Returns the names it removed.
function retire.unused(dir: string, rule: Rule, keep: {string}, now: integer): {string}
  local removed: mut {string} = {}
  if not retire.begin(dir .. "/" .. PASS, now) then return removed end
  local kept: mut {string:boolean} = {}
  for _, name in ipairs(keep) do
    kept[name] = true
  end
  local function named(name: string, pattern: string): boolean
    return pattern ~= "" and kept[name] ~= true and name:find(pattern) ~= nil
  end
  local names, _ = Fs.list(dir)
  for _, name in ipairs(names or {}) do
    local path = dir .. "/" .. name
    local st, _ = sys.lstat(path)
    local aside = retire.aside_of(name)
    local of = name:match("^(.+)%.used$")
    if aside ~= nil then
      local base = aside.name
      if ((rule.dirs ~= "" and base:find(rule.dirs) ~= nil) or (rule.files ~= "" and base:find(rule.files) ~= nil)) and
          abandoned(path, aside.pid, now) then
        local _, _ = Fs.remove_tree(path)
      end
    elseif of ~= nil and named(of, rule.dirs) then
      local age = age_of(path, now)
      if age ~= nil and age > KEPT_S then
        -- A run may date and write it meanwhile; its directory, then with no stamp, is dated by the next pass.
        local there, _, errno = sys.lstat(dir .. "/" .. of)
        if there == nil and errno == sys.ENOENT then
          local _, _ = Fs.remove(path)
        end
      end
    elseif st ~= nil and st.kind == "dir" and named(name, rule.dirs) then
      local stamp = path .. ".used"
      local function unused(_at: string): boolean
        local age = age_of(stamp, now)
        return age ~= nil and age > KEPT_S
      end
      if age_of(stamp, now) == nil then
        local _, _ = retire.date(stamp, now)
      elseif went(path, unused) then
        local _, _ = Fs.remove(stamp)
        removed[#removed + 1] = name
      end
    elseif st ~= nil and st.kind == "file" and named(name, rule.files) then
      local function unused(at: string): boolean
        local age = age_of(at, now)
        return age ~= nil and age > KEPT_S
      end
      if went(path, unused) then removed[#removed + 1] = name end
    end
  end
  return removed
end

--- A core's name in the launcher's cache ([`internal.build.launcher`]'s `cosmic_key`).
local CORE <const> = "^core%-%d+%-%d+%-%d+%-" .. ("%x"):rep(64) .. "$"

--- What a start writes in that cache under a name of mktemp's, and removes: one left is a killed start's.
local STAGED <const>: {string} = { "^%.core%.%w+$", "^%.stub%.%w+$", "^%.verified%.%w+$", "^%.repair%-owner%.%w+$" }

--- Removes from `leaf`, the launcher's cache of cores, each core but `keep` that no start used for thirty days before
--- `now` and that no live process holds ([`retire.holders`], by `procs`), with its stamp, and what killed starts left as
--- old. A core is used at the date of its stamp, which core/startup.c sets once a day (`stamp_date`), or at its own
--- where that is later. A release from before that leaves the date the stamp was made at, and a start by another user
--- (root) dates nothing and cannot be seen here: such a program goes on, as its core's file stays while it runs, and
--- the next start extracts the core again. Where what is held cannot be told, every core stays. Only a leaf that is
--- this user's, and that no one else can write, is looked at, and only where a pass is due. Returns the names it
--- removed.
function retire.cores(leaf: string, keep: string, now: integer, procs?: string): {string}
  local removed: mut {string} = {}
  local own, _ = sys.lstat(leaf)
  if own == nil or own.kind ~= "dir" or own.uid ~= sys.getuid() or own.mode & 0x12 ~= 0 then
    return removed
  end
  if not retire.begin(leaf .. "/" .. PASS, now) then return removed end
  local asker = retire.asker(procs)
  --- Whether no live process holds `path`, as far as can be told.
  local function free(path: string): boolean
    local holders = retire.held(asker)
    return holders ~= nil and retire.holder_of(path, holders) == nil
  end
  local names, _ = Fs.list(leaf)
  for _, name in ipairs(names or {}) do
    local path = leaf .. "/" .. name
    local aside = retire.aside_of(name)
    local age = age_of(path, now)
    local old = age ~= nil and age > KEPT_S
    if aside ~= nil then
      if aside.name:find(CORE) ~= nil and abandoned(path, aside.pid, now) and free(path) then
        local _, _ = Fs.remove(path)
      end
    elseif old and name ~= keep and name:find(CORE) ~= nil then
      local stamp = leaf .. "/.verified-" .. name
      -- Asked again once the core is aside: a start since dated the stamp, and one by a release that dates none goes on
      -- without its file.
      local function unused(_at: string): boolean
        local stamped = age_of(stamp, now)
        return stamped == nil or stamped > KEPT_S
      end
      if unused(path) and free(path) and went(path, unused) then
        local _, _ = Fs.remove(stamp)
        removed[#removed + 1] = name
      end
    elseif old then
      local of = name:match("^%.verified%-(.+)$")
      local left = false
      if of ~= nil and of:find(CORE) ~= nil then
        local there, _, errno = sys.lstat(leaf .. "/" .. of)
        left = there == nil and errno == sys.ENOENT
      end
      for _, pattern in ipairs(STAGED) do
        left = left or name:find(pattern) ~= nil
      end
      if left then
        local _, _ = Fs.remove(path)
      end
    end
  end
  return removed
end

--- The whole entry point: the directory, the patterns of [`Rule`], and the names to keep. It says nothing.
function retire.main(argv: {string}): integer
  local dir, dirs, files = argv[1], argv[2], argv[3]
  if dir == nil or dirs == nil or files == nil then
    local _, _ = Fs.put(Fs.stderr,
      "usage: internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]\n")
    return 2
  end
  local keep: mut {string} = {}
  for i = 4, #argv do
    keep[#keep + 1] = assert(argv[i])
  end
  local _ = retire.unused(dir, { dirs = dirs, files = files }, keep, present())
  return 0
end

return retire
