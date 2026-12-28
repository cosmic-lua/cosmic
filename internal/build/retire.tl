--- Removes paths unused for thirty days from caches shared across checkouts, at most once a day per directory.
--- Defines the retention age, pass scheduling, and safe removal.
---
---     cosmic --standalone internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]
---
--- [`internal/build/zig.tl`] runs [`retire.main`] over the pinned zigs, the patched libraries beside each zig, and
--- the patched vendor trees. That runs on the bootstrap binary's standard library, so this file requires only
--- `cosmic.*` modules. [`internal.build.cache_lifetime`] uses it to prune build directories,
--- [`internal.build.standalone`] to prune kept compiles, and [`internal.build.launcher_cores`] to prune launcher
--- cores. Paths held by a live process are kept when the caller queries [`internal.build.host_holders`], which this
--- file cannot import because it relies only on a release's library. Rows in the shared databases use their own copy
--- of the same retention period because the test harness writes some of them and cannot reach this file.
--- [`cosmic.child.hold`], part of the standard library, retires its core copies using its own age.
---
--- A path is renamed aside before removal and restored if a run updates its date in the meantime
--- ([`retire.set_aside`]). A run that updates a path's date before reading it will find it, except during the brief
--- window between the rename and the restore, which only affects paths unused for thirty days. Nothing here fails a
--- run: paths that cannot be removed stay.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Log = require("cosmic.log")
local sys = require("cosmic.sys")

local record retire
  --- The number of seconds a path is kept after its last use.
  KEPT_S: integer
  --- The minimum interval between passes over a directory, in seconds.
  DAY_S: integer
  --- Suffix inserted between a path's name and the process ID when setting it aside for removal.
  ASIDE: string
  --- The name of the file in a directory whose modification time dates the last pass over it.
  PASS: string

  --- Parsed fields from the name of a path set aside by [`retire.set_aside`].
  record Aside
    --- The original name of the path.
    name: string
    --- The ID of the process that set the path aside.
    pid: integer
  end
end

retire.KEPT_S = 30 * 24 * 3600
retire.DAY_S = 24 * 3600
retire.ASIDE = ".pruning-"
retire.PASS = ".retired"

local KEPT_S <const>, DAY_S <const> = retire.KEPT_S, retire.DAY_S
local ASIDE <const> = retire.ASIDE

--- Returns the current time in seconds.
local function present(): integer
  return Clock.now_ns() // Clock.seconds(1)
end

--- Returns the age of the regular file at `path` relative to `now`, in seconds. Returns nil if `path` does not exist
--- or is not a regular file (for example, a symlink).
function retire.age_of(path: string, now: integer): integer?
  local st, _ = sys.lstat(path)
  if st == nil or st.kind ~= "file" then return nil end
  return now - st.mtime
end

--- Sets the modification time of `path` to `now`, creating an empty file if it is missing. Returns true and "" on
--- success, or false and an error message on failure.
function retire.date(path: string, now: integer): boolean, string
  local fd, why = sys.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return false, path .. ": " .. why end
  local _, _ = sys.close(fd)
  local dated, date_why = sys.utimensat(path, nil, nil, now, 0)
  if not dated then return false, path .. ": " .. date_why end
  return true, ""
end

--- Returns true if a pass tracked by the file `pass` is due at `now`, and false if a pass ran within the last day. A
--- modification time after `now` (such as after a clock step backward) does not prevent a pass.
function retire.due(pass: string, now: integer): boolean
  local age = retire.age_of(pass, now)
  return age == nil or age < 0 or age >= DAY_S
end

--- Begins a pass at `now` by updating the date of `pass`. Returns false if no pass is due or if `pass` cannot be
--- dated (which would otherwise cause every run to start a pass).
function retire.begin(pass: string, now: integer): boolean
  if not retire.due(pass, now) then return false end
  local dated, _ = retire.date(pass, now)
  return dated
end

--- Parses the name `name` of a path set aside for removal, or returns nil if `name` does not match. Also accepts
--- `.retiring-`, which tools from before this file wrote in place of [`retire.ASIDE`].
function retire.aside_of(name: string): retire.Aside?
  local base, word, pid = name:match("^(.+)%.(%l+)%-(%d+)$")
  if base == nil or (word ~= "pruning" and word ~= "retiring") then return nil end
  return { name = base, pid = math.tointeger(tonumber(pid)) or 0 }
end

--- Renames `path` aside and calls `unused` on the new path; if `unused` returns false, puts it back. Returns the
--- aside path and "" for the caller to remove, nil and "" if it was put back, or nil and an error message if it could
--- not be moved. If something recreates `path` while restoring, returns the aside path and "" for the caller to
--- remove regardless.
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

--- Removes `path`, a file or an entire directory tree, if `unused` still returns true after `path` is set aside
--- ([`retire.set_aside`]). Returns true if `path` was removed, false if not, or nil and an error message if it could
--- not be removed.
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

--- Calls [`retire.remove`] on `path` if `unused` returns true for it, for a pass that leaves paths it cannot remove.
--- Returns true if `path` was removed.
function retire.went(path: string, unused: function(at: string): boolean): boolean
  if not unused(path) then return false end
  local gone, _ = retire.remove(path, unused)
  return gone == true
end

--- Returns the set-aside entry for `name` in `dir` if a dead pass left it behind, or nil if `name` is not a set-aside
--- entry or may still belong to a running pass. A pass in another pid namespace that shares the cache also looks
--- dead, so another pass removes an aside only after it is more than an hour old, well past the moment a pass holds
--- it between its rename and its recheck.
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

--- Lua patterns for the entries [`retire.unused`] may remove from a directory. "" matches nothing.
local record Rule
  --- Pattern for directories. A directory's last use is recorded by a sibling file named with a `.used` suffix,
  --- leaving the directory's own bytes unchanged.
  dirs: string
  --- Pattern for files. A file's last use is its own modification time.
  files: string
end

--- Removes from `dir` each directory and file matching `rule`, except those listed in `keep`, that has not been used
--- for thirty days before `now`. Removing a directory also removes its stamp. A directory without a stamp is stamped
--- with `now`, so it lives thirty days from the first pass that sees it. An entry set aside by a dead pass is removed
--- once that pass's process is gone, and a stamp whose directory is gone is removed once the stamp is thirty days
--- old. A pass runs only if one is due ([`retire.due`], tracked by `dir/.retired`). Returns the names removed.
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
        -- Another run may stamp this file concurrently. If so, its directory is left without a stamp and is stamped
        -- by the next pass.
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

--- Runs a retirement pass from `argv`: the directory, the [`Rule`] patterns, and any names to keep. Produces no
--- output on success.
function retire.main(argv: {string}): integer
  local dir, dirs, files = argv[1], argv[2], argv[3]
  if dir == nil or dirs == nil or files == nil then
    Log.new("usage"):complain(
      "internal/build/retire.tl <directory> <directories' pattern> <files' pattern> [kept name...]")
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
