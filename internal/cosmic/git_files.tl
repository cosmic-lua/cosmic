--- The files of a worktree, for [`cosmic.git`]: each is read, listed and written beneath the top, never through a link.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Mounts = require("internal.cosmic.mounts")

local record GitFiles
  --- The modes git uses for a writable file and for a directory or executable, before umask (so under 002 a group
  --- shares them).
  FILE_MODE: integer
  DIR_MODE: integer
  --- A path and what is recorded for it: the mode and raw oid.
  record Recorded
    mode: integer
    oid: string
  end

  --- What is at a worktree path.
  record Seen
    --- Its lstat; nil when nothing is there.
    st?: sys.Stat
    --- Its bytes as a blob (a link's target); nil unless a file or link.
    blob?: string
    --- What `add` would record for it; nil unless a file or link.
    recorded?: Recorded
  end

  --- Caches which worktree directories are real, checking each once.
  record RealDirs
    top: string
    mut known: mut {string:boolean}
  end

  --- A worktree file `checkout_tree` has written beside its path, to be
  --- renamed into place once nothing can refuse.
  record StagedWrite
    path: string
    temporary: string
    leaf: string
    --- For a file of the tree: its path in the tree, and its stat data once staged.
    of?: string
    st?: sys.Stat
  end
end

GitFiles.FILE_MODE = 0x1b6
GitFiles.DIR_MODE = 0x1ff

--- Returns the directory holding `path` (beneath worktree `top`) and its last name. Each directory on the way is
--- opened from its parent ([`Fs.Dir`]). That way, a link swapped in after a check fails, and reads by that name stay
--- inside the tree. A process serving a sandboxed one uses this to read what the sandboxed process may change.
local function open_beneath(top: string, path: string): (Fs.Dir, string) | (nil, Failure)
  local real, why = sys.realpath(top)
  if real == nil then return nil, Failure.new(why, top) end
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  local at, trouble = Fs.dir(real)
  if at == nil then return nil, trouble end
  for i = 1, #parts - 1 do
    local inner, next_trouble = at:dir(parts[i]!)
    at:close()
    if inner == nil then return nil, next_trouble end
    at = inner
  end
  return at, parts[#parts]!
end

--- Reads the file at `path` beneath worktree `top` ([`open_beneath`]). With `limit`, reads at most `limit` bytes.
function GitFiles.read_beneath(top: string, path: string, limit?: integer): (string) | (nil, Failure)
  local mounted = Mounts.now
  if mounted ~= nil then
    -- A program that serves a disk follows no link, so this reads the file only if the whole path is free of links. Each
    -- refusal is left to the calls below.
    local whole, _ = mounted.whole(top .. "/" .. path, limit or math.maxinteger)
    if whole ~= nil then return whole end
  end
  local dir, name = open_beneath(top, path)
  if dir == nil then return nil, name end
  local data, trouble = dir:read(name, limit)
  dir:close()
  if data == nil then return nil, trouble end
  return data
end

--- Returns the target and stat of the link at `path` beneath worktree `top` ([`open_beneath`]).
function GitFiles.link_beneath(top: string, path: string): (string, sys.Stat) | (nil, Failure)
  local dir, name = open_beneath(top, path)
  if dir == nil then return nil, name end
  local target, trouble = dir:readlink(name)
  local st, why, errno = sys.fstatat(dir.fd, name)
  dir:close()
  if target == nil then return nil, trouble end
  if st == nil then return nil, Failure.of_errno(errno, why, path) end
  return target, st
end

--- Returns true if `path` is a directory and not a link to one.
local function is_real_dir(path: string): boolean
  local st, _ = sys.lstat(path)
  return st ~= nil and st.kind == "dir"
end

--- Returns whether every parent directory of `path` beneath the worktree top is a real directory and not a link. Only
--- then does git treat `path` as part of the worktree.
function GitFiles.in_real_dirs(dirs: GitFiles.RealDirs, path: string): boolean
  local dir = path:match("^(.*)/[^/]*$")
  if dir == nil then return true end
  local known = dirs.known[dir]
  if known == nil then
    known = false
    if GitFiles.in_real_dirs(dirs, dir) then
      known = is_real_dir(dirs.top .. "/" .. dir)
    end
    dirs.known[dir] = known
  end
  return known
end

--- How many links `place` has made, so each temporary name is new.
local links_placed = 0

--- Writes `data` as a new entry `name` in `d`: a regular file for `mode` `100644` or `100755` (less the umask), or a
--- symlink with target `data` for `120000`. Leaves nothing on failure.
function GitFiles.write_entry(d: Fs.Dir, name: string, mode: string, data: string): (true) | (nil, Failure)
  if mode ~= "120000" then
    local fd, _, errno = sys.openat(d.fd, name, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL,
      if mode == "100755" then GitFiles.DIR_MODE else GitFiles.FILE_MODE end)
    if fd == nil then return nil, Failure.system(errno, d.path .. "/" .. name) end
    local file = Fs.from_fd(fd)
    local wrote, wtrouble = file:write(data)
    local closed, ctrouble = file:close()
    if wrote and closed then return true end
    local _, _ = d:remove(name)
    return nil, Failure.within(if not wrote then wtrouble else ctrouble! end, d.path .. "/" .. name)
  end
  links_placed = links_placed + 1
  local temporary = ".linking." .. tostring(sys.getpid()) .. "." .. tostring(links_placed)
  local made, mtrouble = d:symlink(data, temporary)
  if made == nil then return nil, mtrouble end
  local moved, _, errno = sys.renameat(d.fd, temporary, name)
  if not moved then
    local _, _ = d:remove(temporary)
    return nil, Failure.system(errno, d.path .. "/" .. name)
  end
  return true
end

--- Removes `path` and its empty subdirectories. Fails if any directory contains a file.
function GitFiles.remove_empty(path: string): (true) | (nil, Failure)
  local names, trouble = Fs.list(path)
  if names == nil then return nil, trouble end
  for _, name in ipairs(names) do
    local st, _ = sys.lstat(path .. "/" .. name)
    if st ~= nil and st.kind == "dir" then
      local gone, why = GitFiles.remove_empty(path .. "/" .. name)
      if not gone then return nil, why end
    end
  end
  local gone, _, errno = sys.rmdir(path)
  if not gone then return nil, Failure.system(errno, path) end
  return true
end

return GitFiles
