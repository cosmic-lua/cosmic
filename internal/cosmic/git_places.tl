--- Where a repository keeps its files, for [`cosmic.git`]: what a `.git` file names, the common directory of a linked
--- worktree, and the commit a submodule is at.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local GitNames = require("internal.cosmic.git_names")
local GitObjects = require("internal.cosmic.git_objects")
local GitConfig = require("internal.cosmic.git_config")

--- Returns nil and a Failure with `why` under the module's name when a function refuses what it read or was asked. A
--- failure from a read or write passes through unchanged.
local refuse <const> = Failure.refuser("git")

local record GitPlaces

end

--- Reads at most `most` bytes from `path`, following symlinks. Returns nil if `path` is not a regular file or cannot
--- be read. A worktree holds what others put there, so this does not block on a FIFO as [`Fs.read`] would.
local function file_text(path: string, most: integer): string?
  local real, _ = sys.realpath(path)
  if real == nil then return nil end
  local dir, _ = Fs.dir(Fs.dirname(real))
  if dir == nil then return nil end
  local text, _ = dir:read(Fs.basename(real), most)
  dir:close()
  return text
end

--- Reads a small single-line repository file at `path`, stripping trailing whitespace. Returns nil if the file cannot
--- be read, is empty, or is longer than a path or a ref with its words can be.
local function small_line(path: string): string?
  local text = file_text(path, 8193)
  if text == nil or #text > 8192 then return nil end
  return text:match("^.*%S")
end

--- The git directory the file `.git` in `dir` names, or nil where it names none.
local function gitfile_names(dir: string): string?
  local line = small_line(dir .. "/.git")
  if line == nil or line:find("\n", 1, true) ~= nil then return nil end
  local named = line:match("^gitdir: *([^ ].*)$")
  if named == nil then return nil end
  return if named:sub(1, 1) == "/" then named else dir .. "/" .. named end
end

--- Returns the common directory holding the objects and branches for `gitdir`, which differs from `gitdir` in a
--- linked worktree.
local function common_of(gitdir: string): string
  local named = small_line(gitdir .. "/commondir")
  if named == nil then return gitdir end
  return if named:sub(1, 1) == "/" then named else gitdir .. "/" .. named end
end

--- Returns the oid for `ref` from `packed` (a packed-refs file's text), or nil.
function GitPlaces.packed_oid(packed: string, ref: string): string?
  for line in packed:gmatch("[^\n]+") do
    local oid, name = line:match("^(%x+) (.+)$")
    if name == ref and oid ~= nil and GitNames.is_oid(oid) then return oid end
  end
  return nil
end

--- Returns the kind of the file at `path`, or nil if there is none or it cannot be read. Follows a link, unless `itself`
--- is true.
local function kind_at(path: string, itself?: boolean): string?
  local read = if itself == true then sys.lstat else sys.stat end
  local st, _ = read(path)
  return if st ~= nil then st.kind else nil end
end

--- Whether `dir` is the worktree of its own repository, as in git's is_nonbare_repository_dir. True when `dir/.git`
--- is a directory, or a file naming one (`gitdir: path`), that holds HEAD, objects, and refs.
function GitPlaces.holds_repository(dir: string): boolean
  local dotgit = dir .. "/.git"
  local kind = kind_at(dotgit, true)
  if kind == "file" then
    local named = gitfile_names(dir)
    if named == nil then return false end
    dotgit = named
  elseif kind ~= "dir" then
    return false
  end
  local common = common_of(dotgit)
  return kind_at(dotgit .. "/HEAD") == "file" and kind_at(common .. "/objects") == "dir" and
    kind_at(common .. "/refs") == "dir"
end

--- Returns the commit that HEAD names in the repository checked out at `dir`, or nil if it cannot be determined (no
--- HEAD, an unborn branch, or an unreadable ref). Reads the files directly without opening a repository, so it works
--- for an absorbed submodule (whose gitdir is under the superproject's with `core.worktree` set). It also ignores
--- GIT_DIR and similar variables, which git clears for submodules.
function GitPlaces.submodule_head(dir: string): string?
  local gitdir = dir .. "/.git"
  local st, _ = sys.lstat(gitdir)
  if st ~= nil and st.kind == "file" then
    local named = gitfile_names(dir)
    if named == nil then return nil end
    gitdir = named
  end
  local common = common_of(gitdir)
  local value = small_line(gitdir .. "/HEAD")
  -- As git, a ref that names another is followed five times.
  for _ = 0, 5 do
    if value == nil then return nil end
    local ref = value:match("^ref: *(.+)$")
    if ref == nil then return if GitNames.is_oid(value:lower()) then value:lower() else nil end end
    if not GitNames.valid_ref(ref) then return nil end
    local loose, _ = sys.lstat(common .. "/" .. ref)
    -- An unreadable loose ref still takes precedence over a packed ref.
    if loose ~= nil and loose.kind ~= "dir" then
      value = small_line(common .. "/" .. ref)
    else
      local packed = file_text(common .. "/packed-refs", GitObjects.MAX_OBJECT + 1)
      value = if packed ~= nil and #packed <= GitObjects.MAX_OBJECT then GitPlaces.packed_oid(packed, ref) else nil end
    end
  end
  return nil
end

--- Returns `path` resolved under `dir` if it is relative.
function GitPlaces.from_dir(dir: string, path: string): string
  return if path:sub(1, 1) == "/" then path else dir .. "/" .. path end
end

--- Returns the gitdir for a `.git` path: the path itself if it is a directory, or the directory a `gitdir: ` file
--- points to.
function GitPlaces.gitdir_of(dot_git: string): (string | false) | (nil, Failure)
  local st, _, errno = sys.stat(dot_git)
  if st == nil then
    if errno == sys.ENOENT or errno == sys.ENOTDIR then return false end
    return nil, Failure.system(errno, dot_git)
  end
  if st.kind == "dir" then
    -- A directory without HEAD is not a repository, as in git. A sandbox creates an empty `.git` directory to guard
    -- the path.
    local head, _, herrno = sys.stat(dot_git .. "/HEAD")
    if head == nil and (herrno == sys.ENOENT or herrno == sys.ENOTDIR) then return false end
    return dot_git
  end
  if st.kind ~= "file" then return refuse("neither a directory nor a file", dot_git) end
  local text, trouble = GitConfig.opening_text(dot_git)
  if text == nil then return nil, trouble end
  local target = text:match("^gitdir: (.-)%s*$")
  if target == nil then return refuse("a .git file without a gitdir line", dot_git) end
  if target:sub(1, 1) ~= "/" then target = Fs.dirname(dot_git) .. "/" .. target end
  return target
end

--- Returns the resolved shared directory named by `gitdir`'s commondir, or nil if `gitdir` is not a linked worktree.
function GitPlaces.shared_dir(gitdir: string): string?
  local text, _ = GitConfig.opening_text(gitdir .. "/commondir")
  if text == nil then return nil end
  local named = GitPlaces.from_dir(gitdir, (text:gsub("%s+$", "")))
  local real, _ = Fs.absolute(named)
  return real or named
end

return GitPlaces
