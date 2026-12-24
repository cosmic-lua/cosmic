--- Removes what no run has used for thirty days from the caches every checkout shares, at most once a day for each
--- directory: that age, the date of a pass, and the way an unused path goes.
---
---     cosmic --standalone internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]
---
--- [`internal/build/zig.tl`] runs it so ([`retire.main`]) over the pinned zigs, the patched libraries beside one, and the
--- patched vendor trees. That is on the bootstrap binary's own standard library, so this file requires `cosmic.*`
--- modules only. [`internal.build.cache_lifetime`] prunes the build directories by it, [`internal.build.standalone`] its
--- kept compiles, and [`internal.build.launcher_cores`] the launcher's cores. What a live process holds stays where the
--- caller asks [`internal.build.host_holders`], which this file, on a release's library alone, cannot. The rows of the
--- shared databases live as long by a figure of their own, since the test harness, which writes some of them, cannot
--- reach this file; and [`cosmic.child.hold`], which is the standard library's, retires its copies of a core by an age
--- of its own.
---
--- A path is renamed aside before it is removed, and put back if a run dated it in the meantime ([`retire.set_aside`]). So a
--- run that dates its use before it reads the path finds it, unless it reads in the moment between that rename and
--- the putting back, which only a path unused for thirty days can see. Nothing here fails a run: what
--- cannot be removed stays.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local sys = require("cosmic.sys")

local record retire
  --- How long a path lives after its last use, in seconds.
  KEPT_S: integer
  --- How long a pass over a directory spares it after the one before, in seconds.
  DAY_S: integer
  --- What the name of a path set aside to be removed has after its own, before the process's id.
  ASIDE: string
  --- The name of the file in a directory whose modification time dates the last pass over it.
  PASS: string

  --- A path set aside ([`retire.set_aside`]), by its name.
  record Aside
    --- The name it had.
    name: string
    --- The process that set it aside.
    pid: integer
  end
end

retire.KEPT_S = 30 * 24 * 3600
retire.DAY_S = 24 * 3600
retire.ASIDE = ".pruning-"
retire.PASS = ".retired"

local KEPT_S <const>, DAY_S <const> = retire.KEPT_S, retire.DAY_S
local ASIDE <const> = retire.ASIDE

--- The present, in seconds.
local function present(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- How old the regular file at `path` is on `now`, in seconds; nil where there is none, or it is a link or another kind.
function retire.age_of(path: string, now: integer): integer?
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
  local age = retire.age_of(pass, now)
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
function retire.went(path: string, unused: function(at: string): boolean): boolean
  if not unused(path) then return false end
  local gone, _ = retire.remove(path, unused)
  return gone == true
end

--- The path set aside that `name` is in `dir`, where a pass that died left it; nil where it is none, or may still be a
--- pass's. A pass in another pid namespace that shares the cache looks gone too: only an aside an hour old, far past
--- the moment a pass holds one between its rename and its recheck, is another's to remove.
function retire.abandoned(dir: string, name: string, now: integer): retire.Aside?
  local aside = retire.aside_of(name)
  if aside == nil then return nil end
  local pid = aside.pid
  local st, _ = sys.lstat(dir .. "/" .. name)
  if st == nil or pid <= 0 or pid > 0x7fffffff or pid == sys.getpid() or now - st.ctime <= 3600 then
    return nil
  end
  local alive, _, errno = sys.kill(pid, 0)
  if alive or errno ~= sys.ESRCH then return nil end
  return aside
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
  if not retire.begin(dir .. "/" .. retire.PASS, now) then return removed end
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
          retire.abandoned(dir, name, now) ~= nil then
        local _, _ = Fs.remove_tree(path)
      end
    elseif of ~= nil and named(of, rule.dirs) then
      local age = retire.age_of(path, now)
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
        local age = retire.age_of(stamp, now)
        return age ~= nil and age > KEPT_S
      end
      if retire.age_of(stamp, now) == nil then
        local _, _ = retire.date(stamp, now)
      elseif retire.went(path, unused) then
        local _, _ = Fs.remove(stamp)
        removed[#removed + 1] = name
      end
    elseif st ~= nil and st.kind == "file" and named(name, rule.files) then
      local function unused(at: string): boolean
        local age = retire.age_of(at, now)
        return age ~= nil and age > KEPT_S
      end
      if retire.went(path, unused) then removed[#removed + 1] = name end
    end
  end
  return removed
end

--- The whole entry point: the directory, the patterns of [`Rule`], and the names to keep. It says nothing.
function retire.main(argv: {string}): integer
  local dir, dirs, files = argv[1], argv[2], argv[3]
  if dir == nil or dirs == nil or files == nil then
    Log.new("internal/build/retire.tl"):complain(
      "usage: internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]")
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
