--- Internal: puts the files of a [`cosmic.volume`], or those that a program serves ([`cosmic.directory`]), under a
--- directory of this process. While one is mounted, the functions
--- of [`cosmic.sys`] that take a path or a descriptor are these: a path within a mounted volume, and a descriptor of a
--- file there, is answered from its database, and any other goes to the system. So [`cosmic.fs`], and all that stands on
--- it, needs no word of a volume. SQLite, which calls the system from C, is given its own file calls (core/volume_vfs.c), so
--- that a database can be a file of a volume. Where none is mounted, nothing is replaced.
---
--- A descriptor of a volume's file is a number that the system gave for its root directory, so no other file takes it.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local FileTree = require("internal.cosmic.file_tree")
local layout = require("internal.cosmic.artifact_layout")
local MountedFiles = require("internal.cosmic.mounted_files")
local Mounts = require("internal.cosmic.mounts")
local ninep_client = require("internal.cosmic.ninep_client")
local Packed = require("internal.cosmic.packed")
local process = require("internal.cosmic.process")
local Raw = require("internal.cosmic.sqlite")
local Poll = require("cosmic.poll")
local Socket = require("internal.cosmic.socket")
local sys = require("cosmic.sys")
local volume_files = require("internal.cosmic.volume_files")
local watch_also = require("internal.cosmic.watch_also")
local Fs = require("cosmic.fs")
local Wasm = require("internal.cosmic.wasm")

local type Node = MountedFiles.Node
local type Files = MountedFiles.Files

--- A volume, or a directory of the system, at a directory.
local record Mount
  --- The directory, absolute, with no slash at its end. "/" for a new root ([`VolumeCalls.bind`]).
  directory: string
  --- The same with no link on it. A mount whose `directory` leads through a link is in the list under both names.
  resolved: string
  --- Nil for a directory of the system.
  files: Files?
  --- The path in `files`, or the system's, of what is at `directory`.
  base: string
  --- Whether it only stands for a directory that leads to another mount.
  mut way: boolean
  --- Its place in the order of the calls of `mount`: a volume's database may lie in one that was mounted before. The mounts
  --- at one directory are a union: a name there is that of the first one that has it.
  turn: integer
  --- Whether a new name in a union can be made in it.
  creates: boolean
end

--- The names of the directories of a list of mounts, so that a path does not ask each mount.
local record Index
  --- The list that it is of.
  of: {Mount}
  --- The place in the list of the first mount at each directory.
  first: mut {string: integer}
  --- The directories above a mount.
  above: mut {string: boolean}
end

--- What a program, or a part of a shell, finds by its paths.
local record Space
  --- The mounts, the longest directory first, and those of one directory by their turn.
  mut mounts: mut {Mount}
  --- What a path of it begins with, for the functions of [`cosmic.sys`]; "" for that of the program itself.
  before: string
  --- Whether a directory had a second name here, so that a link of the system can lead to a mount.
  mut bound: boolean
  --- What [`whole_of`] asked the unions for the path that is opened next.
  mut asked?: {path: string, known: mut {string: Mount}}
  --- What [`Index.now`] made. Who changes the list `mounts` in place takes it away.
  mut index?: Index
end

--- The longest time between two tries to get a lock that another program has.
local LONGEST_PAUSE <const> = Clock.ms(20)

--- How often a volume was mounted.
local turns = 0

--- A file of a volume that a queue of [`cosmic.watch`] tells of.
local record Watched
  files: Files
  --- Its number in the volume.
  id: integer
  --- Whether each change is told, or only that it went from its name.
  mut whole: boolean
  mut mark: MountedFiles.Mark
end

--- The volumes in one of the system's queues of changes.
local record Queue
  --- What is watched, by the number that says so: above every one of the system's.
  watched: mut {integer: Watched}
  mut last: integer
  --- The volumes whose last commits are in a file that the queue tells of, by its number there.
  mut logs: mut {integer: mut {Files: boolean}}
  --- The disks that other programs serve, each with the connection that tells of its changes.
  news: mut {Files: FileTree.News}
  --- The volumes that are heard, and of them those that changed since they were looked at. One that cannot say what changed is false.
  heard: mut {Files: boolean}
  woken: mut {Files: boolean}
  --- The volume that is looked at, which a task that is ended meanwhile leaves for the next.
  mut asked: Files?
  --- The numbers that were not read yet.
  mut came: mut {integer}
end

--- The numbers past which no descriptor and no watch of the system is.
local WATCHED_FROM <const> = 1 << 32

--- The queues that have a volume, by descriptor.
local queues: mut {integer: Queue} = {}

--- What a descriptor of a volume is open to. Descriptors that `dup` made share one.
local class Open
  files: Files
  id: integer
  --- Whether it is a directory's.
  directory: boolean
  reads: boolean
  writes: boolean
  appends: boolean
  --- Where the next read or write is.
  mut at: integer
  --- How many descriptors it has.
  mut users: integer
  holder: MountedFiles.Holder
end

--- Where a path leads.
local record Place
  --- The volume it is in; nil where the system has it.
  files: Files?
  --- The path in the volume, or the one to give to the system.
  path: string
  --- What is there, in a volume.
  node: Node?
  --- Whether the path ends in a slash, and so names a directory.
  slashed: boolean
  --- The errno a call that removes or moves the name gives where that name is "." or "..".
  mut dotted?: integer
  --- The path as a program would write it, with no link: that of a file in a volume.
  whole: string
  --- The mount that it is in; nil where the system has it by the same path.
  mount: Mount?
  space: Space
  --- Whether a mount was on the way there.
  passed?: boolean
end

--- What this program finds now.
local present: Space = { mounts = {}, before = "", bound = false }

--- What it found before the first [`VolumeCalls.bind`] or [`VolumeCalls.unmount_at`], with each later mount at a name of its
--- own. It is `present` itself until then. The database of a volume, and one that SQLite has open in a volume, have their
--- names here: these stay, whatever the program does to its own.
local first = present

--- What a path of another space than `present` begins with. Its number in `others` follows, 0 for that of [`first`].
local OTHERS <const> = "/.cosmic-names/"

--- The spaces of [`VolumeCalls.copy_names`], each for as long as something holds it.
local others: mut {integer: Space} = setmetatable({}, { __mode = "v" })
local last_other = 0

--- What each descriptor of a volume is open to.
local opened: mut {integer: Open} = {}

--- A directory of a volume, held as the system holds a current directory: by itself, whatever its name becomes.
local record Within
  mount: Mount
  files: Files
  id: integer
end

--- The current directory where it is in a volume.
local inside: Within? = nil

--- The system's own current directory, for a relative path that leads into a volume.
local outside = "/"

--- The mount of a directory of the system that the current directory is in.
local rooted: Mount? = nil

--- The most links on one path.
local MOST_LINKS <const> = 40

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- The system's own functions.
local real = {
  open = sys.open,
  open_temporary = sys.open_temporary,
  close = sys.close,
  read = sys.read,
  pread = sys.pread,
  write = sys.write,
  copy_file_range = sys.copy_file_range,
  lseek = sys.lseek,
  fstat = sys.fstat,
  stat = sys.stat,
  lstat = sys.lstat,
  mkdir = sys.mkdir,
  rmdir = sys.rmdir,
  unlink = sys.unlink,
  remove_tree = sys.remove_tree,
  rename = sys.rename,
  rename_new = sys.rename_new,
  open_dir = sys.open_dir,
  open_dir_at = sys.open_dir_at,
  openat = sys.openat,
  fstatat = sys.fstatat,
  mkdirat = sys.mkdirat,
  renameat = sys.renameat,
  unlinkat = sys.unlinkat,
  rmdirat = sys.rmdirat,
  remove_held = sys.remove_held,
  symlinkat = sys.symlinkat,
  readlinkat = sys.readlinkat,
  chmodat = sys.chmodat,
  chmod = sys.chmod,
  fchmod = sys.fchmod,
  chown = sys.chown,
  lchown = sys.lchown,
  linked_names = sys.linked_names,
  readdir = sys.readdir,
  getcwd = sys.getcwd,
  chdir = sys.chdir,
  realpath = sys.realpath,
  mkdtemp = sys.mkdtemp,
  symlink = sys.symlink,
  link = sys.link,
  readlink = sys.readlink,
  utimensat = sys.utimensat,
  futimens = sys.futimens,
  fsync = sys.fsync,
  full_fsync = sys.full_fsync,
  ftruncate = sys.ftruncate,
  flock = sys.flock,
  lock_holder = sys.lock_holder,
  flock_kind = sys.flock_kind,
  access = sys.access,
  mkfifo = sys.mkfifo,
  dup = sys.dup,
  dup2 = sys.dup2,
  watch_add = sys.watch_add,
  watch_remove = sys.watch_remove,
  watch_read = sys.watch_read,
  umask = sys.umask,
}

local function system_directory(): string
  local here, _, _ = real.getcwd()
  return here or "/"
end

--- Checks that the clean absolute `path` is `directory` or beneath it.
local function is_in(path: string, directory: string): boolean
  if directory == "/" or path == directory then return true end
  return path:byte(#directory + 1) == 47 and path:sub(1, #directory) == directory
end

--- Returns the path from `directory` on of `path`, which is in it: "/" for the directory itself.
local function rest_of(directory: string, path: string): string
  if directory == "/" then return path end
  local rest = path:sub(#directory + 1)
  return if rest == "" then "/" else rest end
end

--- Returns the path in `directory` of `rest`, which [`rest_of`] gave.
local function joined(directory: string, rest: string): string
  if rest == "/" then return directory end
  return if directory == "/" then rest else directory .. rest end
end

--- The path in the files of `mount`, or the system's, of `path`.
local function within(mount: Mount, path: string): string
  return joined(mount.base, rest_of(mount.directory, path))
end

--- Of the union that begins at `from` in the mounts of `space`, returns the mount that has the name that `path` begins with
--- there, or for the directory itself the first that is there. If none has it, returns the one where it is made. One that cannot be asked does not have it.
--- `known` has the answers so far, by the path of the name.
local function one_of(space: Space, from: integer, path: string, known: mut {string: Mount}): Mount
  local head = space.mounts[from]!
  local name = rest_of(head.directory, path):match("^/[^/]+") or "/"
  local whole = joined(head.directory, name)
  local found, makes: Mount?, Mount? = known[whole], nil
  local at = from
  while found == nil do
    local mount = space.mounts[at]
    if mount == nil or mount.directory ~= head.directory then
      found = makes or head
    else
      local inner = joined(mount.base, name)
      if mount.files ~= nil then
        local node, _, _ = mount.files!:find(inner)
        if node ~= nil then found = mount end
      else
        local st, _, _ = real.lstat(inner)
        if st ~= nil then found = mount end
      end
      if makes == nil and mount.creates then makes = mount end
      at = at + 1
    end
  end
  known[whole] = found
  return found
end

local function parent(path: string): string
  return path:match("^(.+)/[^/]*$") or "/"
end

--- Returns the names of the mounts of `space` as they are now.
function Index.now(space: Space): Index
  local mounts = space.mounts
  local made = space.index
  if made ~= nil and made.of == mounts then return made end
  local index: Index = { of = mounts, first = {}, above = {} }
  for i, mount in ipairs(mounts) do
    if index.first[mount.directory] == nil then index.first[mount.directory] = i end
    local outer = mount.directory
    while outer ~= "/" do
      outer = parent(outer)
      if index.above[outer] == true then break end
      index.above[outer] = true
    end
  end
  space.index = index
  return index
end

--- Whether several mounts are at the directory `path`.
function Index.is_union(space: Space, path: string): boolean
  local at = Index.now(space).first[path]
  if at == nil then return false end
  local other = space.mounts[at + 1]
  return other ~= nil and other.directory == path
end

--- The mount that the clean absolute path `path` is in. `known` has what one walk knows of the unions on its way.
local function mount_of(space: Space, path: string, known?: mut {string: Mount}): Mount?
  if #space.mounts == 0 then return nil end
  local index = Index.now(space)
  local directory = path
  while true do
    local at = index.first[directory]
    if at ~= nil then
      return if Index.is_union(space, directory) then one_of(space, at, path, known or {}) else space.mounts[at] end
    end
    if directory == "/" then return nil end
    directory = parent(directory)
  end
end

--- The clean path `path` of a file in a volume, with no link on the way to the volume either.
local function resolved(space: Space, path: string): string
  local mount = mount_of(space, path)
  if mount == nil or mount.directory == mount.resolved then return path end
  return joined(mount.resolved, rest_of(mount.directory, path))
end

--- The parts of `path` between its slashes, less the empty ones.
local function parts_of(path: string): mut {string}
  local parts: mut {string} = {}
  for part in path:gmatch("[^/]+") do
    parts[#parts + 1] = part
  end
  return parts
end

--- `path` with no ".." left, taking none of its parts for a link.
local function tidy(path: string): string
  local kept: mut {string} = {}
  for _, part in ipairs(parts_of(path)) do
    if part == ".." then
      kept[#kept] = nil
    elseif part ~= "." then
      kept[#kept + 1] = part
    end
  end
  return "/" .. table.concat(kept, "/")
end

--- Whether the absolute `path` is as [`tidy`] would leave it.
local function is_tidy(path: string): boolean
  return path:find("//", 1, true) == nil and path:find("/%.%.?/") == nil and path:find("/%.%.?$") == nil and
    (path:sub(-1) ~= "/" or path == "/")
end

--- Whether a volume is mounted beneath the clean path `path`, so that no part of it is a link that matters.
function Index.is_above(space: Space, path: string): boolean
  return (path == "/" and #space.mounts > 0) or Index.now(space).above[path] == true
end

--- Follows the absolute `path` a part at a time, in volumes and in what the system has. Where `straight`, a link is refused. `known` is that of [`one_of`].
local function walk(space: Space, path: string, follow: boolean, slashed: boolean, straight: boolean, known: mut {string: Mount}): (Place) | (nil, string, integer)
  local parts = parts_of(path)
  local at = 1
  local links = 0
  local whole = "/"
  local passed = false
  -- Each question to a served disk is a trip, so the file where `whole` ends is not asked for twice.
  local last_of: Files? = nil
  local last_at = ""
  local last_node: Node? = nil
  while at <= #parts do
    local part = parts[at]!
    if part == ".." then
      whole = parent(whole)
    elseif part ~= "." then
      whole = (if whole == "/" then "" else whole end) .. "/" .. part
    end
    local last = at == #parts
    -- One of the directories of a union has the next name, and no link is at its place.
    if not last and Index.is_union(space, whole) then
      passed = true
      at = at + 1
      continue
    end
    local mount = mount_of(space, whole, known)
    local files = if mount ~= nil then mount.files else nil end
    local kind: sys.Kind = "dir"
    local target = ""
    passed = passed or mount ~= nil
    if mount ~= nil and files ~= nil then
      local inner = within(mount, whole)
      local found, why, errno = files:find(inner)
      last_of, last_at, last_node = files, inner, found
      if found ~= nil then
        kind, target = found.kind, found.target
      elseif errno ~= sys.ENOENT or not last then
        return nil, why, errno
      end
    elseif space.bound or not Index.is_above(space, whole) then
      local named = if mount ~= nil then within(mount, whole) else whole end
      local st, why, errno = real.lstat(named)
      -- A directory leads to a mount beneath it, whatever the system has there, but for a link: the mount has that name too.
      local leads = space.bound and Index.is_above(space, whole) and (st == nil or st.kind ~= "link")
      if st ~= nil and not leads then
        kind = st.kind
      elseif not last and not leads then
        return nil, why or "", errno or 0
      end
      -- What such a link says is not a path to follow: the system knows the file itself.
      if kind == "link" and not straight and named:find("^/proc/[^/]+/.") ~= nil then
        kind = if last then "file" else "dir" end
      end
      if kind == "link" and (not last or follow) then
        local read, read_why, read_errno = real.readlink(named)
        if read == nil then return nil, read_why, read_errno end
        target = read
      end
    end
    if kind == "link" and straight then return nil, refused(sys.ELOOP) end
    if kind == "link" and (not last or follow) then
      links = links + 1
      if links > MOST_LINKS then return nil, refused(sys.ELOOP) end
      local rest = parts_of(target)
      for later = at + 1, #parts do
        rest[#rest + 1] = parts[later]!
      end
      whole = if target:sub(1, 1) == "/" then "/" else parent(whole) end
      parts = rest
      at = 1
    else
      if kind ~= "dir" and not last then return nil, refused(sys.ENOTDIR) end
      at = at + 1
    end
  end
  local mount = mount_of(space, whole, known)
  local inner = if mount ~= nil then within(mount, whole) else whole end
  local files = if mount ~= nil then mount.files else nil end
  if files == nil then
    -- A name that must be a directory's is left to the system to judge.
    local ended = if slashed and inner ~= "/" then inner .. "/" else inner end
    return { files = nil, path = ended, node = nil, slashed = slashed, whole = whole, mount = mount, space = space, passed = passed }
  end
  local node = last_node
  if last_of ~= files or last_at ~= inner then
    local found, why, errno = files:find(inner)
    if found == nil and errno ~= sys.ENOENT then return nil, why, errno end
    node = found
  end
  return { files = files, path = inner, node = node, slashed = slashed, whole = whole, mount = mount, space = space, passed = passed }
end

--- The path that the open file `id` of `files` has now; ENOENT once it has none.
local function path_now(files: Files, id: integer): (string) | (nil, string, integer)
  if files.where ~= nil then return files:where(id) end
  local node, why, errno = files:held(id)
  if node == nil then return nil, why, errno end
  local path = node.path
  if path == nil then return nil, refused(sys.ENOENT) end
  return path
end

--- The path of the current directory.
local function here(): (string) | (nil, string, integer)
  local at = inside
  local mount = if at ~= nil then at.mount else rooted end
  if mount == nil then return outside end
  local path: string? = nil
  if at ~= nil then
    local now, why, errno = path_now(at.files, at.id)
    if now == nil then return nil, why, errno end
    path = now
  else
    local current, why, errno = real.getcwd()
    if current == nil then return nil, why, errno end
    path = current
  end
  if not is_in(path, mount.base) then return nil, refused(sys.ENOENT) end
  return joined(mount.resolved, rest_of(mount.base, path))
end

--- Makes `to` the current directory, or one of the system's where that is nil.
local function enter(to: Within?)
  local before = inside
  if to ~= nil then local _, _ = to.files:count(to.id, 1) end
  inside, rooted = to, nil
  if before ~= nil then local _, _ = before.files:count(before.id, -1) end
end

--- What becomes of a link at the end of a path: "follow" it; "keep" it, but where a slash after it asks for the directory
--- it leads to; take it for the "name" that a call makes or removes. With "straight", a link anywhere is refused.
local enum Links
  "follow"
  "keep"
  "name"
  "straight"
end

--- Whether a name in `path`, or all of it, is longer than a disk takes (Linux's limits).
local function too_long(path: string): boolean
  if #path <= 255 then return false end
  if #path > 4095 then return true end
  for name in path:gmatch("[^/]+") do
    if #name > 255 then return true end
  end
  return false
end

--- Returns the path that the absolute `path` has in its space, and that space: nil for one that is gone.
local function space_of(path: string): (string, Space?)
  -- Each path comes by here.
  if path:byte(2) ~= 46 or path:sub(1, #OTHERS) ~= OTHERS then return path, present end
  local number, rest = path:match("^([0-9]+)(.*)$", #OTHERS + 1)
  if number == nil or rest == nil or (rest ~= "" and rest:byte(1) ~= 47) then
    return path, present
  end
  local space = if number == "0" then first else others[math.tointeger(tonumber(number)) or 0] end
  return if rest == "" then "/" else rest end, space
end

--- Returns the path by which this program finds `path` of `space`.
local function shown(space: Space, path: string): string
  return if space.before == "" then path else joined(space.before, path) end
end

--- Returns `at`, where [`walk`] ended for the path `whole`, if the end of that path allows it.
local function arrived(at: Place, whole: string, links: Links): (Place) | (nil, string, integer)
  local node = at.node
  if whole:sub(-1) == "/" and links ~= "name" and node ~= nil and node.kind ~= "dir" then
    return nil, refused(sys.ENOTDIR)
  end
  local dots = whole:match("/(%.%.?)/*$")
  if dots ~= nil then at.dotted = if dots == "." then sys.EINVAL else sys.ENOTEMPTY end end
  return at
end

--- Where `path` leads.
local function place(path: string, links: Links, asked?: mut {string: Mount}): (Place) | (nil, string, integer)
  local known: mut {string: Mount} = asked or {}
  local whole = path
  local space = present
  local moves = false
  if path:byte(1) ~= 47 then
    if path == "" then return nil, refused(sys.ENOENT) end
    local current, why, errno = here()
    if current == nil then return nil, why, errno end
    whole = current .. "/" .. path
    moves = inside ~= nil or rooted ~= nil
  else
    local inner, its = space_of(path)
    if its == nil then return nil, refused(sys.ENOENT) end
    whole, space, moves = inner, its, its ~= present
  end
  local clean = is_tidy(whole)
  local direct = if clean then whole else tidy(whole) end
  local mount = mount_of(space, direct, known)
  if mount == nil and (clean or mount_of(space, whole, known) == nil) then
    if space.bound and links ~= "straight" then
      local follows = links == "follow" or (links == "keep" and whole:sub(-1) == "/")
      local led, _, _ = walk(space, whole, follows, whole:sub(-1) == "/", false, known)
      if led ~= nil and led.passed == true then return arrived(led, whole, links) end
    end
    -- The system reads its own path, but for one that starts in a volume.
    return { files = nil, path = if moves then whole else path end, node = nil, slashed = false, whole = direct, mount = nil, space = space }
  end
  if path:find("\0", 1, true) ~= nil then return nil, refused(sys.EINVAL) end
  if too_long(path) then return nil, refused(Socket.ENAMETOOLONG) end
  local slashed = whole:sub(-1) == "/"
  local files = if mount ~= nil then mount.files else nil end
  if mount ~= nil and files ~= nil and clean then
    -- A row for the whole path is there only where no part above it is a link.
    local inner = within(mount, whole)
    local node, why, errno, in_dir = files:find(inner)
    if node ~= nil then
      if node.kind ~= "link" or links ~= "follow" then
        return { files = files, path = inner, node = node, slashed = false, whole = whole, mount = mount, space = space }
      end
    elseif errno ~= sys.ENOENT or in_dir == false then
      return nil, why, errno
    else
      if in_dir == nil then
        local above, _, _ = files:find(parent(inner))
        in_dir = above ~= nil and above.kind == "dir"
      end
      if in_dir == true then
        return { files = files, path = inner, node = nil, slashed = false, whole = whole, mount = mount, space = space }
      end
    end
  end
  local at, why, errno = walk(space, whole, links == "follow" or (links == "keep" and slashed), slashed, links == "straight", known)
  if at == nil then return nil, why, errno end
  return arrived(at, whole, links)
end

--- The mounts of the union at `at`; nil if that is another directory.
local function union_at(at: Place): {Mount}?
  local mount = at.mount
  if mount == nil or at.whole ~= mount.directory then return nil end
  local those: mut {Mount} = {}
  for _, one in ipairs(at.space.mounts) do
    if one.directory == mount.directory then those[#those + 1] = one end
  end
  return if #those > 1 then those else nil end
end

--- Whether nothing is at `at`.
local function is_missing(at: Place): boolean
  if at.files ~= nil then return at.node == nil end
  local st, _, _ = real.lstat(at.path)
  return st == nil
end

local function kind_at(at: Place): sys.Kind?
  if at.files ~= nil then return if at.node ~= nil then at.node!.kind else nil end end
  local st, _, _ = real.lstat(at.path)
  return if st ~= nil then st.kind else nil end
end

--- Whether the directory at `at` holds nothing.
local function is_empty(at: Place): boolean
  local names: {string: sys.Kind}? = nil
  if at.files ~= nil then
    local listed, _, _ = at.files!:list(at.path)
    names = listed
  else
    local listed, _, _ = real.readdir(at.path)
    names = listed
  end
  return names ~= nil and next(names) == nil
end

--- Whether `at` is a name in the directory itself of its mount.
local function is_child(at: Place): boolean
  local mount = at.mount
  return mount ~= nil and at.whole ~= mount.directory and parent(at.whole) == mount.directory
end

--- Returns the place to move `from` to for the name at `to`, or only to a `new` name. Within a union, a name stays in the
--- directory that it is in, and hides there the same name of a later one.
local function target_of(from: Place, to: Place, new: boolean): (Place) | (nil, string, integer)
  local mount, other = from.mount, to.mount
  if mount == nil or other == nil or mount == other or from.space ~= to.space or mount.directory ~= other.directory or
      not is_child(from) or not is_child(to) or to.dotted ~= nil or is_missing(from) then
    return to
  end
  if not is_missing(to) then
    if new then return nil, refused(sys.EEXIST) end
    if mount.turn > other.turn then return to end
    -- What a rename refuses of two names in one directory.
    local was, is = kind_at(from), kind_at(to)
    if was ~= "dir" and is == "dir" then return nil, refused(sys.EISDIR) end
    if was == "dir" and is ~= "dir" then return nil, refused(sys.ENOTDIR) end
    if was == "dir" and not is_empty(to) then return nil, refused(sys.ENOTEMPTY) end
  end
  local path = within(mount, to.whole) .. (if mount.files == nil and to.slashed then "/" else "" end)
  return { ...to, files = mount.files, path = path, node = nil, mount = mount }
end

--- A number for a new descriptor, which the system gives to nothing else.
local function reserve(): (integer) | (nil, string, integer)
  -- On Linux it can only be named: whatever reads or writes it past these functions fails, and loses nothing.
  local fd, _, _ = real.open_dir("/")
  if fd ~= nil then return fd end
  return real.open("/dev/null", sys.O_RDONLY)
end

--- Gives a descriptor to the open file `id` of `files`.
local function attach(files: Files, id: integer, how: MountedFiles.Opening, directory: boolean): (integer) | (nil, string, integer)
  local open: Open = {
    files = files, id = id, directory = directory, reads = how.reads, writes = how.writes, appends = how.appends, at = 0, users = 1,
    holder = { lock = -1 },
  }
  local fd, why, errno = reserve()
  local _, _ = open.files:count(open.id, 1)
  if fd == nil then
    -- What was opened for it is closed again.
    local _, _ = open.files:count(open.id, -1)
    return nil, why, errno
  end
  opened[fd] = open
  return fd
end

--- Counts a descriptor of `open` less, and lets its lock go with the last.
local function release(open: Open): (true) | (false, string, integer)
  open.users = open.users - 1
  if open.users > 0 then return true end
  if open.holder.lock >= 0 then local _, _ = real.close(open.holder.lock) end
  open.holder.lock = -1
  local _, _, _ = open.files:lock(open.id, open.holder, "unlock")
  return open.files:count(open.id, -1)
end

--- The permission bits that a new file is given of `mode`.
local function masked(mode: integer): integer
  local mask = real.umask(0)
  local _ = real.umask(mask)
  return mode & ~mask & 0xfff
end

--- Opens what is at `path` of `files`, `node` or nothing.
local function open_node(files: Files, path: string, node: Node?, flags: integer, mode: integer?, names?: boolean): (integer) |
    (nil, string, integer)
  local access = flags & (sys.O_WRONLY | sys.O_RDWR)
  local writes = access ~= sys.O_RDONLY
  local how: MountedFiles.Opening = {
    reads = access ~= sys.O_WRONLY and names ~= true,
    writes = writes,
    appends = (flags & sys.O_APPEND) ~= 0,
    empties = (flags & sys.O_TRUNC) ~= 0 and writes,
  }
  local there = node
  if there == nil then
    if (flags & sys.O_CREAT) == 0 then return nil, refused(sys.ENOENT) end
    local id, why, errno = files:open_new(path, how, masked(mode or 0x1a4), false)
    if id ~= nil then return attach(files, id, how, false) end
    -- Another program made it first.
    if errno ~= sys.EEXIST or (flags & sys.O_EXCL) ~= 0 then return nil, why, errno end
    local again, again_why, again_errno = files:find(path)
    if again == nil then return nil, again_why, again_errno end
    there = again
  elseif (flags & sys.O_CREAT) ~= 0 and (flags & sys.O_EXCL) ~= 0 then
    return nil, refused(sys.EEXIST)
  end
  if there.kind == "link" then return nil, refused(sys.ELOOP) end
  if there.kind == "dir" and (writes or (flags & sys.O_CREAT) ~= 0) then
    return nil, refused(sys.EISDIR)
  end
  local id, open_why, open_errno = files:open(there, how)
  if id == nil then return nil, open_why, open_errno end
  return attach(files, id, how, there.kind == "dir")
end

--- Whether `name` is the name of one file, and no way to another directory.
local function is_name(name: string): boolean
  return name ~= "" and name ~= "." and name ~= ".." and name:find("[/\0]") == nil
end

--- Where `name` in the directory that `open` holds is, as [`cosmic.sys.openat`] and the others take one.
local function beside(open: Open, name: string): (string) | (nil, string, integer)
  if not is_name(name) then return nil, refused(sys.EINVAL) end
  if not open.directory then return nil, refused(sys.ENOTDIR) end
  if #name > 255 then return nil, refused(Socket.ENAMETOOLONG) end
  local path, why, errno = path_now(open.files, open.id)
  if path == nil then return nil, why, errno end
  return if path == "/" then "/" .. name else path .. "/" .. name end
end

--- The time that a call gives, in nanoseconds; nil where it leaves the time as it is.
local function given_time(seconds: integer?, ns: integer?): integer?
  if ns ~= nil and (seconds == nil or ns < 0 or ns > 999999999) then
    error("nanoseconds must be 0 to 999999999 and require seconds", 3)
  end
  if seconds == nil then return nil end
  return FileTree.time(seconds, ns or 0)
end

--- Checks that `at` is the name that a bind gave a directory. As in Plan 9, it is neither removed nor moved: that would be
--- done to the directory that is there by its other name.
local function is_bound(at: Place): boolean
  local mount = at.mount
  if mount == nil then return false end
  if mount.files ~= nil and mount.base == "/" then return union_at(at) ~= nil end
  return at.whole == mount.directory or at.whole == mount.resolved
end

--- How many temporary files `open_temporary` named.
local temporaries = 0

local function moved(from: string, to: string, new: boolean): (true) | (false, string, integer)
  local old, why, errno = place(from, "name")
  if old == nil then return false, why, errno end
  local named, to_why, to_errno = place(to, "name")
  if named == nil then return false, to_why, to_errno end
  if is_bound(old) or is_bound(named) then return false, refused(volume_files.EBUSY) end
  local target, shut_why, shut_errno = target_of(old, named, new)
  if target == nil then return false, shut_why, shut_errno end
  local files = old.files
  if files == nil and target.files == nil and old.dotted == nil and target.dotted == nil then
    if new then return real.rename_new(old.path, target.path) end
    return real.rename(old.path, target.path)
  end
  if files ~= target.files then return false, refused(sys.EXDEV) end
  if old.dotted == nil and target.dotted ~= nil and new then return false, refused(sys.EEXIST) end
  if old.dotted ~= nil or target.dotted ~= nil then return false, refused(volume_files.EBUSY) end
  local node, there = old.node, target.node
  if files == nil or node == nil then return false, refused(sys.ENOENT) end
  if there ~= nil and new then return false, refused(sys.EEXIST) end
  if node.kind ~= "dir" and (old.slashed or target.slashed) then
    return false, refused(sys.ENOTDIR)
  end
  return files:rename(old.path, target.path, new)
end

--- Every file of a volume is the user's that runs the program.
local function owned(node: Node?, uid: integer, gid: integer): (true) | (false, string, integer)
  if node == nil then return false, refused(sys.ENOENT) end
  if (uid ~= -1 and uid ~= sys.geteuid()) or (gid ~= -1 and gid ~= sys.getegid()) then
    return false, refused(sys.EPERM)
  end
  return true
end

--- Has the disk keep what the volume of `open` holds, by `flush` of the file its commits are in.
local function synced(open: Open, flush: function(integer): (true) | (false, string, integer)): (true) | (false, string, integer)
  local settled, settle_why, settle_errno = open.files:settle(open.id)
  if not settled then return false, settle_why, settle_errno end
  local log = open.files.log
  if log == nil then return true end
  local fd, why, errno = real.open(log, sys.O_RDONLY)
  if fd == nil then return false, why, errno end
  local done, flush_why, flush_errno = flush(fd)
  local _, _ = real.close(fd)
  if not done then return false, flush_why, flush_errno end
  return true
end

--- The files that have no links and hold `path`, its place in them, the whole path and the space that has it; nil where the
--- path must be followed or refused by [`place`]. Nil too for a volume that this program has itself, unless `own`.
local function straight_to(path: string, known?: mut {string: Mount}, own?: boolean): (Files, string, string, Space) | (nil)
  local whole = path
  if path:byte(1) ~= 47 then
    local current, _, _ = here()
    if current == nil then return nil end
    whole = current .. "/" .. path
  end
  local inner, space = space_of(whole)
  if space == nil then return nil end
  whole = inner
  local mount = mount_of(space, whole, known)
  local files = if mount ~= nil then mount.files else nil end
  if mount == nil or files == nil or (files.open_path == nil and own ~= true) then return nil end
  -- The directory of a union has the names of each of them.
  for _, other in ipairs(space.mounts) do
    if whole == mount.directory and other ~= mount and other.directory == whole then return nil end
  end
  if not is_tidy(whole) or too_long(path) or path:find("\0", 1, true) ~= nil then return nil end
  return files, within(mount, whole), whole, space
end

--- Opens `path` in `files` with the one call that asks the least of the program that serves them.
local function open_straight(files: Files, path: string, flags: integer, mode: integer?): (integer) | (nil, string, integer)
  local access = flags & (sys.O_WRONLY | sys.O_RDWR)
  local writes = access ~= sys.O_RDONLY
  local how: MountedFiles.Opening = {
    reads = access ~= sys.O_WRONLY,
    writes = writes,
    appends = (flags & sys.O_APPEND) ~= 0,
    empties = (flags & sys.O_TRUNC) ~= 0 and writes,
  }
  local makes = if (flags & sys.O_CREAT) ~= 0 then masked(mode or 0x1a4) else nil end
  if files.open_path == nil then error("volume_calls: files that have no open_path") end
  local id, is_dir, errno = files:open_path(path, how, makes)
  if id == nil then return nil, is_dir, errno end
  local fd, why, attach_errno = attach(files, id, how, is_dir)
  if fd == nil then return nil, why, attach_errno end
  return fd
end

local function calls_open(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  local exclusive = (flags & sys.O_CREAT) ~= 0 and (flags & sys.O_EXCL) ~= 0
  local makes_directory = (flags & sys.O_CREAT) ~= 0 and path:sub(-1) == "/"
  -- [`whole_of`] has just asked for the same file.
  local before = present.asked
  present.asked = nil
  local known: mut {string: Mount} = if before ~= nil and before.path == path and (flags & sys.O_CREAT) == 0 then before.known else {} end
  if not exclusive then
    local direct, inner, _ = straight_to(path, known)
    if direct ~= nil then
      local fd, straight_why, straight_errno = open_straight(direct, inner, flags, mode)
      if fd ~= nil then return fd end
      -- A link is on the way, or at the end.
      if straight_errno ~= sys.ELOOP then return nil, straight_why, straight_errno end
    end
  end
  local at, why, errno = place(path, if exclusive or makes_directory then "name" elseif (flags & sys.O_NOFOLLOW) ~= 0 then "keep" else "follow" end, known)
  if at == nil then return nil, why, errno end
  local files = at.files
  if files == nil then return real.open(at.path, flags, mode) end
  if makes_directory then
    return nil, refused(if exclusive and at.dotted ~= nil then sys.EEXIST else sys.EISDIR end)
  end
  return open_node(files, at.path, at.node, flags, mode)
end

--- Returns what [`Mounts.Mounted`] says of `whole`: nil and "" for a file of the system or of a service, or that a link leads to. With `opens`, the caller then opens `path` at once to read it, which takes the answers of the unions from here.
local function whole_of(path: string, most: integer, opens?: boolean): (string) | (nil, string, integer)
  local known: mut {string: Mount} = {}
  local files, inner, _ = straight_to(path, known, true)
  if files ~= nil and files.whole ~= nil then
    local data, why, errno = files:whole(inner, most)
    if data ~= nil then return data end
    -- A link is on the way, or at the end.
    if errno ~= sys.ELOOP then return nil, why, errno end
  end
  present.asked = if opens == true then { path = path, known = known } else nil end
  return nil, "", 0
end

local function calls_open_temporary(given: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer)
  -- No name can go beside these.
  local last = given:match("[^/]*$") or ""
  local path = if last == "" or last == "." or last == ".." then given:sub(1, #given - #last) .. "-" else given end
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files = at.files
  if files == nil then
    local made, make_why, make_errno = real.open_temporary(at.path, mode)
    if made == nil then return nil, make_why, make_errno end
    if at.mount == nil and at.space.before == "" then return made end
    -- The caller moves the file by a name that it can use.
    return { fd = made.fd, path = joined(shown(at.space, parent(at.whole)), "/" .. made.path:match("[^/]*$")!) }
  end
  while true do
    temporaries = temporaries + 1
    local ending = (".writing.%d.%d"):format(sys.getpid(), temporaries)
    -- One beside a name with no room for more takes the place of its last bytes.
    local dropped = if too_long(path .. ending) then math.min(#ending, #(path:match("[^/]*$") or "")) else 0 end
    local kept = -dropped - 1
    local how: MountedFiles.Opening = { reads = true, writes = true, appends = false, empties = false }
    local id, make_why, make_errno = files:open_new(at.path:sub(1, kept) .. ending, how, masked(mode or 0x1a4), true)
    if id ~= nil then
      local fd, open_why, open_errno = attach(files, id, how, false)
      if fd == nil then return nil, open_why, open_errno end
      return { fd = fd, path = path:sub(1, kept) .. ending }
    end
    if make_errno ~= sys.EEXIST then return nil, make_why, make_errno end
  end
end

local function calls_close(fd: integer): (true) | (false, string, integer)
  local open = opened[fd]
  local queue = queues[fd]
  if queue ~= nil then
    local logs = queue.logs
    queue.logs = {}
    for id in pairs(logs) do
      local _, _ = sys.watch_remove(fd, id)
    end
    queues[fd] = nil
    watch_also.fds[fd] = nil
    for _, news in pairs(queue.news) do
      news:close()
    end
  end
  if open == nil then return real.close(fd) end
  opened[fd] = nil
  local _, _ = real.close(fd)
  return release(open)
end

local function calls_read(fd: integer, count: integer): (string) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return real.read(fd, count) end
  if not open.reads then return nil, refused(sys.EBADF) end
  if open.directory then return nil, refused(sys.EISDIR) end
  local data, why, errno = open.files:read(open.id, open.at, count)
  if data == nil then return nil, why, errno end
  open.at = open.at + #data
  return data
end

local function calls_pread(fd: integer, count: integer, offset: integer): (string) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return real.pread(fd, count, offset) end
  if not open.reads then return nil, refused(sys.EBADF) end
  if open.directory then return nil, refused(sys.EISDIR) end
  if offset < 0 then return nil, refused(sys.EINVAL) end
  return open.files:read(open.id, offset, count)
end

local function calls_write(fd: integer, data: string, from?: integer, count?: integer): (integer) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return real.write(fd, data, from, count) end
  if not open.writes then return nil, refused(sys.EBADF) end
  local start = from or 1
  local bytes = if start == 1 and count == nil then data else data:sub(start, start - 1 + (count or #data)) end
  if bytes == "" then return 0 end
  local ends, why, errno = open.files:write(open.id, if open.appends then nil else open.at end, bytes)
  if ends == nil then return nil, why, errno end
  open.at = ends
  return #bytes
end

local function calls_copy_file_range(from: integer, to: integer, count: integer): (integer) | (nil, string, integer)
  if opened[from] == nil and opened[to] == nil then return real.copy_file_range(from, to, count) end
  -- The caller then reads and writes.
  return nil, refused(sys.EXDEV)
end

local function calls_lseek(fd: integer, offset: integer, whence: integer): (integer) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return real.lseek(fd, offset, whence) end
  if not open.reads and not open.writes then return nil, refused(sys.EBADF) end
  local base = 0
  if whence == sys.SEEK_CUR then
    base = open.at
  elseif whence == sys.SEEK_END then
    local node, why, errno = open.files:held(open.id)
    if node == nil then return nil, why, errno end
    base = node.size
  end
  if offset > math.maxinteger - base or base + offset < 0 then return nil, refused(sys.EINVAL) end
  open.at = base + offset
  return open.at
end

local function calls_fstat(fd: integer): (sys.Stat) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return real.fstat(fd) end
  local node, why, errno = open.files:held(open.id)
  if node == nil then return nil, why, errno end
  return open.files:stat(node)
end

local function calls_stat(path: string): (sys.Stat) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.stat(at.path) end
  if node == nil then return nil, refused(sys.ENOENT) end
  return files:stat(node)
end

local function calls_lstat(path: string): (sys.Stat) | (nil, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.lstat(at.path) end
  if node == nil then return nil, refused(sys.ENOENT) end
  return files:stat(node)
end

local function calls_mkdir(path: string, mode?: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "name")
  if at == nil then return false, why, errno end
  local files = at.files
  if files == nil then return real.mkdir(at.path, mode) end
  local made, make_why, make_errno = files:make(at.path, "dir", masked(mode or 0x1ed))
  if made == nil then return false, make_why, make_errno end
  return true
end

local function calls_rmdir(path: string): (true) | (false, string, integer)
  local at, why, errno = place(path, "name")
  if at == nil then return false, why, errno end
  local files, dotted = at.files, at.dotted
  if dotted ~= nil then return false, refused(dotted) end
  if is_bound(at) then return false, refused(volume_files.EBUSY) end
  if files == nil then return real.rmdir(at.path) end
  local node = at.node
  if at.slashed and node ~= nil and node.kind ~= "dir" then return false, refused(sys.ENOTDIR) end
  return files:rmdir(at.path)
end

local function calls_unlink(path: string): (true) | (false, string, integer)
  local at, why, errno = place(path, "name")
  if at == nil then return false, why, errno end
  local files = at.files
  if files == nil then return real.unlink(at.path) end
  local node = at.node
  if at.slashed and node ~= nil and node.kind ~= "dir" then return false, refused(sys.ENOTDIR) end
  return files:unlink(at.path)
end

local function calls_remove_tree(path: string): (true) | (false, string, integer)
  if path == "" then return real.remove_tree(path) end
  -- The root goes for nobody.
  if path:find("[^/]") == nil then return false, refused(sys.EINVAL) end
  local at, why, errno = place(path:match("^(.-)/*$") or path, "name")
  if at == nil then
    if errno == sys.ENOENT or errno == sys.ENOTDIR then return true end
    return false, why, errno
  end
  if at.dotted ~= nil then return false, refused(sys.EINVAL) end
  if is_bound(at) then return false, refused(volume_files.EBUSY) end
  local files = at.files
  if files == nil then return real.remove_tree(at.path) end
  return files:remove_tree(at.path)
end

local function calls_rename(from: string, to: string): (true) | (false, string, integer)
  return moved(from, to, false)
end

local function calls_rename_new(from: string, to: string): (true) | (false, string, integer)
  return moved(from, to, true)
end

local function calls_open_dir(path: string): (integer) | (nil, string, integer)
  local at, why, errno = place(path, "straight")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  -- A descriptor is of one directory.
  if union_at(at) ~= nil then return nil, "several directories are bound here", sys.EOPNOTSUPP end
  if files == nil then return real.open_dir(at.path) end
  if node ~= nil and node.kind == "link" then return nil, refused(sys.ELOOP) end
  if node ~= nil and node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
  return open_node(files, at.path, node, sys.O_RDONLY, nil, true)
end

local function calls_open_dir_at(dir: integer, name: string): (integer) | (nil, string, integer)
  local open = opened[dir]
  if open == nil then return real.open_dir_at(dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return nil, why, errno end
  local node, find_why, find_errno = open.files:find(path)
  if node == nil then return nil, find_why, find_errno end
  if node.kind == "file" then return nil, refused(sys.ENOTDIR) end
  return open_node(open.files, path, node, sys.O_RDONLY, nil, true)
end

local function calls_openat(dir: integer, name: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  local open = opened[dir]
  if open == nil then return real.openat(dir, name, flags, mode) end
  local path, why, errno = beside(open, name)
  if path == nil then return nil, why, errno end
  local node, find_why, find_errno = open.files:find(path)
  if node == nil and find_errno ~= sys.ENOENT then return nil, find_why, find_errno end
  return open_node(open.files, path, node, flags, mode)
end

local function calls_fstatat(dir: integer, name: string): (sys.Stat) | (nil, string, integer)
  local open = opened[dir]
  if open == nil then return real.fstatat(dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return nil, why, errno end
  local node, find_why, find_errno = open.files:find(path)
  if node == nil then return nil, find_why, find_errno end
  return open.files:stat(node)
end

local function calls_mkdirat(dir: integer, name: string, mode?: integer): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.mkdirat(dir, name, mode) end
  local path, why, errno = beside(open, name)
  if path == nil then return false, why, errno end
  local made, make_why, make_errno = open.files:make(path, "dir", masked(mode or 0x1ed))
  if made == nil then return false, make_why, make_errno end
  return true
end

local function calls_renameat(dir: integer, from: string, to: string): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.renameat(dir, from, to) end
  if not is_name(to) then return false, refused(sys.EINVAL) end
  local old, why, errno = beside(open, from)
  if old == nil then return false, why, errno end
  local new, new_why, new_errno = beside(open, to)
  if new == nil then return false, new_why, new_errno end
  return open.files:rename(old, new, false)
end

local function calls_unlinkat(dir: integer, name: string): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.unlinkat(dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return false, why, errno end
  return open.files:unlink(path)
end

local function calls_rmdirat(dir: integer, name: string): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.rmdirat(dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return false, why, errno end
  return open.files:rmdir(path)
end

local function calls_remove_held(fd: integer, path: string): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.remove_held(fd, path) end
  local named, why, errno = path_now(open.files, open.id)
  if named == nil then return false, why, errno end
  if open.directory then return open.files:rmdir(named) end
  return open.files:unlink(named)
end

local function calls_symlinkat(target: string, dir: integer, name: string): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.symlinkat(target, dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return false, why, errno end
  local made, make_why, make_errno = open.files:make(path, "link", 0x1ff, target)
  if made == nil then return false, make_why, make_errno end
  return true
end

local function calls_readlinkat(dir: integer, name: string): (string) | (nil, string, integer)
  local open = opened[dir]
  if open == nil then return real.readlinkat(dir, name) end
  local path, why, errno = beside(open, name)
  if path == nil then return nil, why, errno end
  local node, find_why, find_errno = open.files:find(path)
  if node == nil then return nil, find_why, find_errno end
  if node.kind ~= "link" then return nil, refused(sys.EINVAL) end
  return node.target
end

local function calls_chmodat(dir: integer, name: string, mode: integer): (true) | (false, string, integer)
  local open = opened[dir]
  if open == nil then return real.chmodat(dir, name, mode) end
  local path, why, errno = beside(open, name)
  if path == nil then return false, why, errno end
  local node, find_why, find_errno = open.files:find(path)
  if node == nil then return false, find_why, find_errno end
  if node.kind == "link" then return false, refused(sys.ELOOP) end
  if node.kind == "dir" then return false, refused(sys.EISDIR) end
  return open.files:set(node.id, mode & 0xfff, nil, path)
end

local function calls_chmod(path: string, mode: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return false, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.chmod(at.path, mode) end
  if node == nil then return false, refused(sys.ENOENT) end
  return files:set(node.id, mode & 0xfff, nil, node.path)
end

local function calls_fchmod(fd: integer, mode: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.fchmod(fd, mode) end
  return open.files:set(open.id, mode & 0xfff, nil)
end

local function calls_chown(path: string, uid: integer, gid: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return false, why, errno end
  if at.files == nil then return real.chown(at.path, uid, gid) end
  return owned(at.node, uid, gid)
end

local function calls_lchown(path: string, uid: integer, gid: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return false, why, errno end
  if at.files == nil then return real.lchown(at.path, uid, gid) end
  return owned(at.node, uid, gid)
end

--- Calls `lists` with the files and the path of each directory at `at`: more than one for a union. Fails as the first does, if
--- each one fails.
local function each_directory(at: Place, lists: function(Files?, string, Node?): (true) | (nil, string, integer)): (true) | (nil, string, integer)
  local those = union_at(at)
  if those == nil then return lists(at.files, at.path, at.node) end
  local any = false
  local first_why, first_errno = "", 0
  for i, mount in ipairs(those) do
    local node: Node? = nil
    if mount.files ~= nil then
      local found, _, _ = mount.files!:find(mount.base)
      node = found
    end
    local done, why, errno = lists(mount.files, mount.base, node)
    if done ~= nil then
      any = true
    elseif i == 1 then
      first_why, first_errno = why, errno
    end
  end
  if not any then return nil, first_why, first_errno end
  return true
end

local function calls_linked_names(path: string, skip?: {string: boolean}): (sys.LinkedNames) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local dirs: mut {string} = {}
  local linked: mut {sys.LinkedName} = {}
  local untold = 0
  -- The names of the directories of a union that came first.
  local hidden: mut {string: boolean} = {}
  for name, skips in pairs(skip or {}) do
    hidden[name] = skips
  end
  local joins = union_at(at) ~= nil
  local done, list_why, list_errno = each_directory(at, function(files: Files?, inner: string, node: Node?): (true) | (nil, string, integer)
    if files == nil then
      local found, found_why, found_errno = real.linked_names(inner, if joins then hidden else skip end)
      if found == nil then return nil, found_why, found_errno end
      table.move(found.dirs, 1, #found.dirs, #dirs + 1, dirs)
      if joins then
        local listed, _, _ = real.readdir(inner)
        for name in pairs(listed or {}) do
          hidden[name] = true
        end
      end
      table.move(found.files, 1, #found.files, #linked + 1, linked)
      untold = if untold == 0 then found.untold else untold end
      return true
    end
    if node == nil then return nil, refused(sys.ENOENT) end
    if node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
    local names, names_why, names_errno = files:list(inner)
    if names == nil then return nil, names_why, names_errno end
    for name, kind in pairs(names) do
      if kind == "dir" and hidden[name] ~= true then dirs[#dirs + 1] = name end
    end
    for name in pairs(names) do
      hidden[name] = true
    end
    return true
  end)
  if done == nil then return nil, list_why, list_errno end
  return { dirs = dirs, files = linked, untold = untold }
end

--- Adds the volumes in the directory `whole` to its `names`, whether the system has a directory of that name or not. To ask who
--- serves one what it is could take for ever, so one that is not known counts as a directory.
local function with_mounts(space: Space, names: mut {string: sys.Kind}, whole: string): {string: sys.Kind}
  for _, mount in ipairs(space.mounts) do
    if mount.directory ~= "/" and parent(mount.directory) == whole then
      local files = mount.files
      local alone = mount.base == "/" and files ~= nil and files.is_file ~= nil and files:is_file()
      names[mount.directory:match("[^/]+$") or ""] = if alone then "file" else "dir" end
    end
  end
  return names
end

local function calls_readdir(path: string): ({string: sys.Kind}) | (nil, string, integer)
  local names: mut {string: sys.Kind} = {}
  local direct, within_it, whole = straight_to(path)
  if direct ~= nil then
    local listed, list_why, list_errno = direct:list(within_it)
    if listed ~= nil then return with_mounts(present, listed, whole) end
    -- Below, a part of the path that is a file is told from one that is not there, and a link is followed.
    if list_errno ~= sys.ENOENT and list_errno ~= sys.ELOOP then
      return nil, list_why, list_errno
    end
  end
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local function add(listed: {string: sys.Kind})
    for name, kind in pairs(listed) do
      names[name] = names[name] or kind
    end
  end
  local done, list_why, list_errno = each_directory(at, function(files: Files?, inner: string, node: Node?): (true) | (nil, string, integer)
    if files == nil then
      local listed, one_why, one_errno = real.readdir(inner)
      if listed == nil then return nil, one_why, one_errno end
      add(listed)
      return true
    end
    if node == nil then return nil, refused(sys.ENOENT) end
    if node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
    local listed, one_why, one_errno = files:list(inner)
    if listed == nil then return nil, one_why, one_errno end
    add(listed)
    return true
  end)
  if done == nil then return nil, list_why, list_errno end
  return with_mounts(at.space, names, at.whole)
end

local function calls_getcwd(): (string) | (nil, string, integer)
  if inside == nil and rooted == nil then return real.getcwd() end
  return here()
end

local function calls_chdir(path: string): (true) | (false, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return false, why, errno end
  local node = at.node
  if at.files == nil then
    local done, chdir_why, chdir_errno = real.chdir(at.path)
    if not done then return false, chdir_why, chdir_errno end
    enter(nil)
    rooted = at.mount
    outside = system_directory()
    return true
  end
  if node == nil then return false, refused(sys.ENOENT) end
  if node.kind ~= "dir" then return false, refused(sys.ENOTDIR) end
  local mount = at.mount
  if mount == nil then return false, refused(sys.ENOENT) end
  local files = at.files
  if files.begin_in ~= nil and files.takes_locks then
    -- It is asked for again by its path once its connection was lost, as the one that a program starts in.
    local id = files:begin_in(at.path)
    enter({ mount = mount, files = files, id = id })
    -- This opens it, so that it stays the current one if it gets another name.
    local _, _, _ = path_now(files, id)
    return true
  end
  local id, open_why, open_errno = files:open(node, { reads = false, writes = false, appends = false, empties = false })
  if id == nil then return false, open_why, open_errno end
  enter({ mount = mount, files = files, id = id })
  return true
end

local function calls_realpath(path: string): (string) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  if at.files == nil and at.mount == nil then
    local found, real_why, real_errno = real.realpath(at.path)
    if found == nil then return nil, real_why, real_errno end
    return shown(at.space, found)
  elseif at.files == nil then
    -- [`place`] followed each link.
    local st, stat_why, stat_errno = real.stat(at.path)
    if st == nil then return nil, stat_why, stat_errno end
  elseif at.node == nil then
    return nil, refused(sys.ENOENT)
  end
  return shown(at.space, resolved(at.space, at.whole))
end

local function calls_mkdtemp(template: string): (string) | (nil, string, integer)
  local stem = template:match("^(.*)XXXXXX$")
  if stem == nil then return real.mkdtemp(template) end
  local at, why, errno = place(template, "name")
  if at == nil then return nil, why, errno end
  local files = at.files
  if files == nil then
    local made, make_why, make_errno = real.mkdtemp(at.path)
    if made == nil then return nil, make_why, make_errno end
    return stem .. made:sub(-6)
  end
  while true do
    local ending = Codec.hex((assert(sys.entropy(3))))
    local made, make_why, make_errno = files:make(at.path:sub(1, -7) .. ending, "dir", 0x1c0)
    if made ~= nil then return stem .. ending end
    if make_errno ~= sys.EEXIST then return nil, make_why, make_errno end
  end
end

local function calls_symlink(target: string, path: string): (true) | (false, string, integer)
  local at, why, errno = place(path, "name")
  if at == nil then return false, why, errno end
  local files = at.files
  if files == nil then return real.symlink(target, at.path) end
  if target == "" then return false, refused(sys.ENOENT) end
  if target:find("\0", 1, true) ~= nil then return false, refused(sys.EINVAL) end
  if at.slashed and at.node == nil then return false, refused(sys.ENOENT) end
  local made, make_why, make_errno = files:make(at.path, "link", 0x1ff, target)
  if made == nil then return false, make_why, make_errno end
  return true
end

local function calls_link(existing: string, path: string): (true) | (false, string, integer)
  local from, why, errno = place(existing, "name")
  if from == nil then return false, why, errno end
  local to, to_why, to_errno = place(path, "keep")
  if to == nil then return false, to_why, to_errno end
  if from.files == nil and to.files == nil then return real.link(from.path, to.path) end
  if from.files ~= to.files then return false, refused(sys.EXDEV) end
  -- A file of a volume has one name: this is what a file system with no hard links says.
  return false, refused(sys.EPERM)
end

local function calls_readlink(path: string): (string) | (nil, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  if at.files == nil then return real.readlink(at.path) end
  local node = at.node
  if node == nil then return nil, refused(sys.ENOENT) end
  if node.kind ~= "link" then return nil, refused(sys.EINVAL) end
  return node.target
end

local function calls_utimensat(path: string, atime_s?: integer, atime_ns?: integer, mtime_s?: integer, mtime_ns?: integer): (true) |
    (false, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return false, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.utimensat(at.path, atime_s, atime_ns, mtime_s, mtime_ns) end
  if node == nil then return false, refused(sys.ENOENT) end
  local _ = given_time(atime_s, atime_ns)
  return files:set(node.id, nil, given_time(mtime_s, mtime_ns), node.path)
end

local function calls_futimens(fd: integer, atime_s?: integer, atime_ns?: integer, mtime_s?: integer, mtime_ns?: integer): (true) |
    (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.futimens(fd, atime_s, atime_ns, mtime_s, mtime_ns) end
  local _ = given_time(atime_s, atime_ns)
  return open.files:set(open.id, nil, given_time(mtime_s, mtime_ns))
end

local function calls_fsync(fd: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.fsync(fd) end
  return synced(open, real.fsync)
end

local function calls_full_fsync(fd: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.full_fsync(fd) end
  return synced(open, real.full_fsync)
end

local function calls_ftruncate(fd: integer, length: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.ftruncate(fd, length) end
  if not open.reads and not open.writes then return false, refused(sys.EBADF) end
  if not open.writes or length < 0 then return false, refused(sys.EINVAL) end
  return open.files:resize(open.id, length)
end

--- Takes the lock `how` of `open`, or lets go of it, where no file beside a database stands for the lock. Waits
--- `timeout_ms` for it, -1 for as long as it takes.
local function locked_there(open: Open, how: string, timeout_ms: integer): (true) | (false, string, integer)
  local ends = Clock.monotonic_ns() + Clock.ms(timeout_ms)
  local pause = Clock.ms(1)
  while true do
    local got, why, errno = open.files:lock(open.id, open.holder, how)
    if got == nil then return false, why, errno end
    if got then return true end
    local left = if timeout_ms < 0 then pause else ends - Clock.monotonic_ns() end
    -- A program that has the only hold of a volume cannot let go of a lock while it waits for one. One that serves the volume
    -- must let its tasks run for that.
    local alone = open.files.here and (open.files.served == nil or not ninep_client.parks())
    if left <= 0 or alone then return false, refused(sys.ETIMEDOUT) end
    if Clock.sleep(math.min(pause, left)) == nil then return false, refused(sys.EINTR) end
    pause = math.min(pause * 2, LONGEST_PAUSE)
  end
end

local function calls_flock(fd: integer, how: string, timeout_ms?: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.flock(fd, how, timeout_ms) end
  if not open.files.takes_locks then return false, refused(sys.EOPNOTSUPP) end
  local locks = open.files.locks
  if locks == nil then
    return locked_there(open, how, timeout_ms or 0)
  end
  if open.holder.lock < 0 then
    if how == "unlock" then return true end
    local file, why, errno = real.open(locks .. tostring(open.id), sys.O_RDWR | sys.O_CREAT, 0x180)
    if file == nil then return false, why, errno end
    open.holder.lock = file
  end
  return real.flock(open.holder.lock, how, timeout_ms)
end

local function calls_lock_holder(fd: integer, start: integer, length: integer): (integer) | (nil, string, integer)
  if opened[fd] == nil then return real.lock_holder(fd, start, length) end
  return 0
end

local function calls_flock_kind(fd: integer): (string) | (nil, string, integer)
  if opened[fd] == nil then return real.flock_kind(fd) end
  return "apart"
end

local function calls_access(path: string, mode: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return false, why, errno end
  if at.files == nil then return real.access(at.path, mode) end
  local node = at.node
  if node == nil then return false, refused(sys.ENOENT) end
  if (mode & sys.X_OK) ~= 0 and node.kind ~= "dir" and (node.mode & 0x49) == 0 then
    return false, refused(sys.EACCES)
  end
  return true
end

local function calls_mkfifo(path: string, mode?: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "name")
  if at == nil then return false, why, errno end
  if at.files == nil then return real.mkfifo(at.path, mode) end
  return false, refused(sys.EPERM)
end

local function calls_dup(fd: integer): (integer) | (nil, string, integer)
  local copy, why, errno = real.dup(fd)
  if copy == nil then return nil, why, errno end
  local open = opened[fd]
  if open ~= nil then
    opened[copy] = open
    open.users = open.users + 1
  end
  return copy
end

local function calls_dup2(fd: integer, to: integer): (true) | (false, string, integer)
  local done, why, errno = real.dup2(fd, to)
  if not done then return false, why, errno end
  if fd == to then return true end
  local open, before = opened[fd], opened[to]
  opened[to] = nil
  if open ~= nil then
    open.users = open.users + 1
    opened[to] = open
  end
  if before ~= nil then local _, _ = release(before) end
  return true
end

--- The volumes that nobody but this process has, and that wake the queues here.
local hearing: mut {Files: boolean} = setmetatable({}, { __mode = "k" })

--- Has `queue`, at `fd`, wake as `files` change.
local function hear(fd: integer, queue: Queue, files: Files): (true) | (nil, string, integer)
  -- What a snapshot holds never changes.
  if queue.heard[files] == true or files.snapshot ~= nil then return true end
  if queue.heard[files] == false then return nil, refused(sys.EOPNOTSUPP) end
  local log = files.log
  if log ~= nil then
    local id, why, errno = sys.watch_add(fd, shown(first, log), true)
    if id == nil then
      -- Who watches would take ENOENT for a change of the path that is watched.
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return nil, refused(volume_files.EIO) end
      return nil, why, errno
    end
    local those = queue.logs[id] or {}
    those[files] = true
    queue.logs[id] = those
  elseif files.listen ~= nil then
    local news, why, errno = files:listen()
    if news == nil then return nil, why, errno end
    -- Another task can have done this meanwhile, or closed the queue.
    if queue.heard[files] ~= nil or queues[fd] ~= queue then
      news:close()
      if queue.heard[files] == true then return true end
      if queue.heard[files] == false then return nil, refused(sys.EOPNOTSUPP) end
      return nil, refused(sys.EBADF)
    end
    queue.news[files] = news
    local also = watch_also.fds[fd] or {}
    also[#also + 1] = news.fd
    watch_also.fds[fd] = also
    -- Who waits for the queue now waits for the connection too.
    Poll.answer(fd, sys.POLLIN)
  elseif hearing[files] == nil then
    hearing[files] = true
    files.told[#files.told + 1] = function()
      for one, other in pairs(queues) do
        if other.heard[files] == true then
          other.woken[files] = true
          Poll.answer(one, sys.POLLIN)
        end
      end
    end
  end
  queue.heard[files] = true
  return true
end

--- Has `queue`, at `fd`, wake no more as `files` change, and the next read tell that what it watches there is gone.
--- Returns whether it did.
local function unhear(fd: integer, queue: Queue, files: Files): boolean
  local heard = queue.heard[files] == true
  queue.heard[files], queue.woken[files] = nil, nil
  local gone: mut {integer} = {}
  for number, one in pairs(queue.watched) do
    if one.files == files then gone[#gone + 1] = number end
  end
  for _, number in ipairs(gone) do
    queue.watched[number] = nil
    queue.came[#queue.came + 1] = -number
  end
  local news = queue.news[files]
  if news == nil then return heard or #gone > 0 end
  queue.news[files] = nil
  for i, also in ipairs(watch_also.fds[fd] or {}) do
    if also == news.fd then
      table.remove(watch_also.fds[fd]!, i)
      break
    end
  end
  news:close()
  return true
end

local function calls_watch_add(fd: integer, path: string, whole: boolean): (integer) | (nil, string, integer)
  -- Made first: `place` can wait, and the queue can be closed meanwhile.
  local queue: Queue = queues[fd] or { watched = {}, last = WATCHED_FROM, logs = {}, news = {}, heard = {}, woken = {}, asked = nil, came = {} }
  queues[fd] = queue
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.watch_add(fd, at.path, whole) end
  if node == nil then return nil, refused(sys.ENOENT) end
  if queues[fd] ~= queue then return nil, refused(sys.EBADF) end
  -- Heard before the mark is taken, so that no change comes in between.
  local heard, hear_why, hear_errno = hear(fd, queue, files)
  if not heard then return nil, hear_why, hear_errno end
  local function number_of(): integer?
    for number, one in pairs(queue.watched) do
      if one.files == files and one.id == node.id then return number end
    end
    return nil
  end
  local first_number = number_of()
  if first_number ~= nil and (queue.watched[first_number]!.whole or not whole) then
    return first_number
  end
  local marks, mark_why, mark_errno = files:marks({ [node.id] = whole })
  if marks == nil then
    if mark_errno == sys.EOPNOTSUPP then
      -- Each change would wake the queue for nothing. This can be a disk of this program itself, whose changes the queue then makes.
      local _ = unhear(fd, queue, files)
      queue.heard[files] = false
    end
    return nil, mark_why, mark_errno
  end
  local mark = marks[node.id]!
  if mark.name == "" then return nil, refused(sys.ENOENT) end
  -- Another task can have added it meanwhile.
  local number = number_of()
  if number ~= nil then
    local before = queue.watched[number]!
    -- Its name stays the one that was told of.
    if whole and not before.whole then
      before.whole, before.mark = true, { name = before.mark.name, state = mark.state }
    end
    return number
  end
  queue.last = queue.last + 1
  queue.watched[queue.last] = { files = files, id = node.id, whole = whole, mark = mark }
  return queue.last
end

local function calls_watch_remove(fd: integer, id: integer): (true) | (false, string, integer)
  local queue = queues[fd]
  -- The file of a volume's commits is told of until the queue is closed.
  if queue ~= nil and queue.logs[id] ~= nil then return true end
  if id <= WATCHED_FROM then return real.watch_remove(fd, id) end
  if queue ~= nil then queue.watched[id] = nil end
  return true
end

--- Adds to `ids` what changed of `files` since their marks were taken.
local function compare(queue: Queue, files: Files, ids: mut {integer}): (true) | (nil, string, integer)
  local asked: mut {integer: boolean} = {}
  local numbers: mut {integer: integer} = {}
  for number, one in pairs(queue.watched) do
    if one.files == files then
      asked[one.id] = one.whole
      numbers[one.id] = number
    end
  end
  local marks, why, errno = files:marks(asked)
  if marks == nil then return nil, why, errno end
  for id, number in pairs(numbers) do
    local mark, one = marks[id]!, queue.watched[number]
    if one == nil then continue end
    if mark.name ~= one.mark.name then
      ids[#ids + 1] = -number
    elseif one.whole and mark.state ~= one.mark.state then
      ids[#ids + 1] = number
    end
    one.mark = mark
  end
  return true
end

local function calls_watch_read(fd: integer): ({integer}) | (nil, string, integer)
  local got, why, errno = real.watch_read(fd)
  local queue = queues[fd]
  if got == nil then return nil, why, errno end
  if queue == nil then return got end
  -- They stay for the next read where this one fails.
  local ids = queue.came
  for _, id in ipairs(got) do
    ids[#ids + 1] = id
  end
  for files, news in pairs(queue.news) do
    local changed, _, _ = news:take()
    if changed == nil then
      -- Who serves them has ended. The next look at a path there says so, and the rest is told of as before.
      local _ = unhear(fd, queue, files)
    elseif changed then
      queue.woken[files] = true
    end
  end
  local asked = queue.asked
  if asked ~= nil and queue.heard[asked] == true then queue.woken[asked] = true end
  local at = 1
  while true do
    while at <= #ids do
      local id = math.abs(ids[at]!)
      for files in pairs(if id == 0 then queue.heard else queue.logs[id] or {} end) do
        if queue.heard[files] == true then queue.woken[files] = true end
      end
      at = at + 1
    end
    -- A volume can lie in another, whose change is then one of its log.
    local files = next(queue.woken)
    if files == nil then
      queue.came = {}
      return ids
    end
    queue.woken[files] = nil
    queue.asked = files
    local compared, compare_why, compare_errno = compare(queue, files, ids)
    if not compared then return nil, compare_why, compare_errno end
    queue.asked = nil
  end
end

--- Puts these in place of the system's functions.
--- SQLite's flags for how it opens a file.
local SQLITE_WRITES <const> = 2
local SQLITE_MAKES <const> = 4
local SQLITE_ONLY_MAKES <const> = 16
--- What a call for SQLite answers for a file that is in no volume.
local ELSEWHERE <const> = -1
--- And for one that is to be made in a volume of then.
local NOWHERE <const> = -2

--- The file that SQLite closed last, by its number in [`Node`], where nothing was opened since. It closes a journal or a log and then deletes it by name,
--- which may by then be the name of another file.
local closed: {files: Files, id: integer, path: string}? = nil
--- The path by which SQLite opened each descriptor that it has.
local names: mut {integer: string} = {}

--- Returns the path in [`first`] of `at`, a place in a volume.
local function first_name(at: Place): string
  if at.space ~= first then
    for _, mount in ipairs(first.mounts) do
      if mount.files == at.files and is_in(at.path, mount.base) then
        return joined(mount.directory, rest_of(mount.base, at.path))
      end
    end
  end
  return at.whole
end

local record VolumeCalls
  --- What [`VolumeCalls.look`] gives for a directory above a mount that is not there.
  mut way?: Files
  type Names = Space
  --- Where a bind puts a directory among those that are at the same name.
  enum Order
    "before"
    "after"
  end
end

--- Removes the files that took SQLite's locks in `folder`, which nobody uses now, and the folder if nothing else is there.
function VolumeCalls.remove_locks(folder: string)
  local st, _, _ = real.lstat(folder)
  if st == nil or st.kind ~= "dir" then return end
  local there, _, _ = real.readdir(folder)
  for name in pairs(there or {}) do
    if name:find("^%d+%-db$") ~= nil or name:find("^%d+%-db%-shm$") ~= nil then
      local _, _ = real.unlink(folder .. "/" .. name)
    end
  end
  local _, _ = real.rmdir(folder)
end

--- Makes the folder for the locks of a volume whose log is `log`, beside its file: what cleans the directory for temporary
--- files would take the locks of a program that runs. Returns nil if this program cannot have a folder of its own there.
function VolumeCalls.make_locks(log: string): string?
  local at, _, _ = place(Mounts.first(log:sub(1, -#"-wal" - 1)) .. "-locks", "keep")
  -- SQLite opens the files itself, and does not find them in a volume.
  if at == nil or at.files ~= nil then return nil end
  -- A program that was killed can have left some.
  VolumeCalls.remove_locks(at.path)
  local made, _, _ = real.mkdir(at.path, 0x1c0)
  if made then return at.path end
  local st, _, _ = real.lstat(at.path)
  local own = st ~= nil and st.kind == "dir" and st.uid == sys.geteuid() and (st.mode & 0x12) == 0
  return if own then at.path else nil end
end

--- Returns what the names begin with of the files that take SQLite's locks for `files` ([`MountedFiles.Files`]), which can be
--- "". The first call for a volume that no other program opens makes a folder for them. A volume in memory has no file, and
--- needs the folder only if this process `serves` it. All programs must lock in the same way, so the answer stays as it is.
function VolumeCalls.beside(files: Files, serves: boolean): string
  local known = files.beside
  if known ~= nil then return known end
  local folder: string? = nil
  local log = files.log
  -- The programs of a page have no memory in common, and no locks.
  if not Wasm.here and (serves or log ~= nil) then
    if log ~= nil then folder = VolumeCalls.make_locks(log) end
    if folder == nil then
      local at, _, _ = place(Fs.temp_dir(), "follow")
      if at ~= nil and at.files == nil then
        local made, _, _ = real.mkdtemp(at.path .. "/cosmic-locks-XXXXXX")
        folder = made
      end
    end
  end
  local prefix = if folder ~= nil then folder .. "/" else "" end
  files.beside = prefix
  return prefix
end

--- The file calls of SQLite, for a database that is a file of a volume. `path` is given what the program says, and the others
--- what `path` answered.
local databases: Raw.FileCalls = {
  open = function(_: integer, flags: integer, _: integer, path: string): integer?
    local _ <close> = ninep_client.apart()
    local at, _, _ = place(shown(first, path), "follow")
    if at == nil then return nil end
    local files = at.files
    if files == nil then return ELSEWHERE end
    -- A database is written in place, and a file of a service whole.
    if not files.takes_locks then return nil end
    local still = files.snapshot ~= nil
    if at.node == nil and (flags & SQLITE_MAKES) ~= 0 and still then
      return NOWHERE
    end
    local wanted = if (flags & SQLITE_WRITES) ~= 0 and not still then sys.O_RDWR else sys.O_RDONLY end
    if not still and (flags & SQLITE_MAKES) ~= 0 then wanted = wanted | sys.O_CREAT end
    if not still and (flags & SQLITE_ONLY_MAKES) ~= 0 then wanted = wanted | sys.O_EXCL end
    local fd, _, _ = open_node(files, at.path, at.node, wanted, nil)
    if fd == nil then return nil end
    closed = nil
    names[fd] = at.path
    return fd
  end,
  beside = function(fd: integer): string?
    local open = opened[fd]
    if open == nil then return nil end
    local files = open.files
    if files.snapshot ~= nil then return "r" end
    if files.locks ~= nil then return "s" .. files.locks! .. tostring(open.id) .. "-db" end
    local at = VolumeCalls.beside(files, false)
    return if at == "" then "m" else "b" .. at .. tostring(files:number_of(open.id)) .. "-db" end
  end,
  close = function(fd: integer): boolean
    local open = opened[fd]
    if open ~= nil then
      for part = 0, 1 do
        local _, _, _ = open.files:lock_log(open.id, fd, part, false)
      end
      local _, _, _ = open.files:lock_database(open.id, fd, 0)
    end
    local name = names[fd]
    closed = if open ~= nil and name ~= nil then { files = open.files, id = open.files:number_of(open.id), path = name } else nil end
    names[fd] = nil
    local done, _, _ = calls_close(fd)
    return done
  end,
  read = function(fd: integer, count: integer, at: integer): string?
    local got, _, _ = calls_pread(fd, count, at)
    return got
  end,
  write = function(fd: integer, _: integer, at: integer, data: string): boolean
    local open = opened[fd]
    if open == nil then return false end
    local put, _, _ = open.files:write(open.id, at, data)
    return put ~= nil
  end,
  truncate = function(fd: integer, size: integer): boolean
    local done, _, _ = calls_ftruncate(fd, size)
    return done
  end,
  sync = function(fd: integer): boolean
    local done, _, _ = calls_fsync(fd)
    return done
  end,
  size = function(fd: integer): integer?
    local st, _, _ = calls_fstat(fd)
    return if st ~= nil then st.size else nil end
  end,
  lock = function(fd: integer, level: integer): integer?
    local open = opened[fd]
    if open == nil then return nil end
    -- What a snapshot holds changes for nobody.
    if open.files.snapshot ~= nil then return 1 end
    local got, _, _ = open.files:lock_database(open.id, fd, level)
    return if got == nil then nil elseif got then 1 else 0 end
  end,
  log_lock = function(fd: integer, part: integer, takes: integer): integer?
    local open = opened[fd]
    if open == nil then return nil end
    local got, _, _ = open.files:lock_log(open.id, fd, part, takes == 1)
    return if got == nil then nil elseif got then 1 else 0 end
  end,
  steady = function(fd: integer, steady: integer): boolean
    local open = opened[fd]
    if open ~= nil and open.files.steady ~= nil then open.files:steady(open.id, steady == 1) end
    return true
  end,
  reserved = function(fd: integer): integer?
    local open = opened[fd]
    if open == nil then return nil end
    local reserved, _, _ = open.files:reserved(open.id)
    return if reserved == nil then nil elseif reserved then 1 else 0 end
  end,
  moved = function(fd: integer, _: integer, _: integer, path: string): integer?
    local _ <close> = ninep_client.apart()
    local open = opened[fd]
    if open == nil then return nil end
    local at, _, _ = place(shown(first, path), "follow")
    local node = if at ~= nil then at.node else nil end
    return if at ~= nil and at.files == open.files and node ~= nil and node.id == open.files:number_of(open.id) then 0 else 1 end
  end,
  delete = function(_: integer, _: integer, _: integer, path: string): integer?
    local _ <close> = ninep_client.apart()
    local at, _, _ = place(shown(first, path), "follow")
    if at == nil then return nil end
    local files = at.files
    if files == nil then return ELSEWHERE end
    local last, node = closed, at.node
    closed = nil
    if last ~= nil and last.path == at.path and last.files == files and node ~= nil and node.id ~= last.id then
      return 1
    end
    local gone, _, errno = files:unlink(at.path)
    if gone then return 1 end
    return if errno == sys.ENOENT then 0 else nil end
  end,
  access = function(_: integer, _: integer, _: integer, path: string): integer?
    local _ <close> = ninep_client.apart()
    local at, _, errno = place(shown(first, path), "follow")
    if at == nil then return if errno == sys.ENOENT then 0 else nil end end
    if at.files == nil then return ELSEWHERE end
    -- SQLite takes an empty journal for none.
    local node = at.node
    return if node ~= nil and (node.kind ~= "file" or node.size > 0) then 1 else 0 end
  end,
  path = function(_: integer, _: integer, _: integer, path: string): string?
    local _ <close> = ninep_client.apart()
    local at, _, _ = place(path, "follow")
    if at == nil then return nil end
    return if at.files == nil then "s" .. at.path else "v" .. first_name(at) end
  end,
}

local function install()
  Raw.files(databases)
  sys.open = calls_open -- checked: field_fixed
  sys.open_temporary = calls_open_temporary -- checked: field_fixed
  sys.close = calls_close -- checked: field_fixed
  sys.read = calls_read -- checked: field_fixed
  sys.pread = calls_pread -- checked: field_fixed
  sys.write = calls_write -- checked: field_fixed
  sys.copy_file_range = calls_copy_file_range -- checked: field_fixed
  sys.lseek = calls_lseek -- checked: field_fixed
  sys.fstat = calls_fstat -- checked: field_fixed
  sys.stat = calls_stat -- checked: field_fixed
  sys.lstat = calls_lstat -- checked: field_fixed
  sys.mkdir = calls_mkdir -- checked: field_fixed
  sys.rmdir = calls_rmdir -- checked: field_fixed
  sys.unlink = calls_unlink -- checked: field_fixed
  sys.remove_tree = calls_remove_tree -- checked: field_fixed
  sys.rename = calls_rename -- checked: field_fixed
  sys.rename_new = calls_rename_new -- checked: field_fixed
  sys.open_dir = calls_open_dir -- checked: field_fixed
  sys.open_dir_at = calls_open_dir_at -- checked: field_fixed
  sys.openat = calls_openat -- checked: field_fixed
  sys.fstatat = calls_fstatat -- checked: field_fixed
  sys.mkdirat = calls_mkdirat -- checked: field_fixed
  sys.renameat = calls_renameat -- checked: field_fixed
  sys.unlinkat = calls_unlinkat -- checked: field_fixed
  sys.rmdirat = calls_rmdirat -- checked: field_fixed
  sys.remove_held = calls_remove_held -- checked: field_fixed
  sys.symlinkat = calls_symlinkat -- checked: field_fixed
  sys.readlinkat = calls_readlinkat -- checked: field_fixed
  sys.chmodat = calls_chmodat -- checked: field_fixed
  sys.chmod = calls_chmod -- checked: field_fixed
  sys.fchmod = calls_fchmod -- checked: field_fixed
  sys.chown = calls_chown -- checked: field_fixed
  sys.lchown = calls_lchown -- checked: field_fixed
  sys.linked_names = calls_linked_names -- checked: field_fixed
  sys.readdir = calls_readdir -- checked: field_fixed
  sys.getcwd = calls_getcwd -- checked: field_fixed
  sys.chdir = calls_chdir -- checked: field_fixed
  sys.realpath = calls_realpath -- checked: field_fixed
  sys.mkdtemp = calls_mkdtemp -- checked: field_fixed
  sys.symlink = calls_symlink -- checked: field_fixed
  sys.link = calls_link -- checked: field_fixed
  sys.readlink = calls_readlink -- checked: field_fixed
  sys.utimensat = calls_utimensat -- checked: field_fixed
  sys.futimens = calls_futimens -- checked: field_fixed
  sys.fsync = calls_fsync -- checked: field_fixed
  sys.full_fsync = calls_full_fsync -- checked: field_fixed
  sys.ftruncate = calls_ftruncate -- checked: field_fixed
  sys.flock = calls_flock -- checked: field_fixed
  sys.lock_holder = calls_lock_holder -- checked: field_fixed
  sys.flock_kind = calls_flock_kind -- checked: field_fixed
  sys.access = calls_access -- checked: field_fixed
  sys.mkfifo = calls_mkfifo -- checked: field_fixed
  sys.dup = calls_dup -- checked: field_fixed
  sys.dup2 = calls_dup2 -- checked: field_fixed
  sys.watch_add = calls_watch_add -- checked: field_fixed
  sys.watch_remove = calls_watch_remove -- checked: field_fixed
  sys.watch_read = calls_watch_read -- checked: field_fixed
end

local function uninstall()
  Raw.files()
  sys.open = real.open -- checked: field_fixed
  sys.open_temporary = real.open_temporary -- checked: field_fixed
  sys.close = real.close -- checked: field_fixed
  sys.read = real.read -- checked: field_fixed
  sys.pread = real.pread -- checked: field_fixed
  sys.write = real.write -- checked: field_fixed
  sys.copy_file_range = real.copy_file_range -- checked: field_fixed
  sys.lseek = real.lseek -- checked: field_fixed
  sys.fstat = real.fstat -- checked: field_fixed
  sys.stat = real.stat -- checked: field_fixed
  sys.lstat = real.lstat -- checked: field_fixed
  sys.mkdir = real.mkdir -- checked: field_fixed
  sys.rmdir = real.rmdir -- checked: field_fixed
  sys.unlink = real.unlink -- checked: field_fixed
  sys.remove_tree = real.remove_tree -- checked: field_fixed
  sys.rename = real.rename -- checked: field_fixed
  sys.rename_new = real.rename_new -- checked: field_fixed
  sys.open_dir = real.open_dir -- checked: field_fixed
  sys.open_dir_at = real.open_dir_at -- checked: field_fixed
  sys.openat = real.openat -- checked: field_fixed
  sys.fstatat = real.fstatat -- checked: field_fixed
  sys.mkdirat = real.mkdirat -- checked: field_fixed
  sys.renameat = real.renameat -- checked: field_fixed
  sys.unlinkat = real.unlinkat -- checked: field_fixed
  sys.rmdirat = real.rmdirat -- checked: field_fixed
  sys.remove_held = real.remove_held -- checked: field_fixed
  sys.symlinkat = real.symlinkat -- checked: field_fixed
  sys.readlinkat = real.readlinkat -- checked: field_fixed
  sys.chmodat = real.chmodat -- checked: field_fixed
  sys.chmod = real.chmod -- checked: field_fixed
  sys.fchmod = real.fchmod -- checked: field_fixed
  sys.chown = real.chown -- checked: field_fixed
  sys.lchown = real.lchown -- checked: field_fixed
  sys.linked_names = real.linked_names -- checked: field_fixed
  sys.readdir = real.readdir -- checked: field_fixed
  sys.getcwd = real.getcwd -- checked: field_fixed
  sys.chdir = real.chdir -- checked: field_fixed
  sys.realpath = real.realpath -- checked: field_fixed
  sys.mkdtemp = real.mkdtemp -- checked: field_fixed
  sys.symlink = real.symlink -- checked: field_fixed
  sys.link = real.link -- checked: field_fixed
  sys.readlink = real.readlink -- checked: field_fixed
  sys.utimensat = real.utimensat -- checked: field_fixed
  sys.futimens = real.futimens -- checked: field_fixed
  sys.fsync = real.fsync -- checked: field_fixed
  sys.full_fsync = real.full_fsync -- checked: field_fixed
  sys.ftruncate = real.ftruncate -- checked: field_fixed
  sys.flock = real.flock -- checked: field_fixed
  sys.lock_holder = real.lock_holder -- checked: field_fixed
  sys.flock_kind = real.flock_kind -- checked: field_fixed
  sys.access = real.access -- checked: field_fixed
  sys.mkfifo = real.mkfifo -- checked: field_fixed
  sys.dup = real.dup -- checked: field_fixed
  sys.dup2 = real.dup2 -- checked: field_fixed
  sys.watch_add = real.watch_add -- checked: field_fixed
  sys.watch_remove = real.watch_remove -- checked: field_fixed
  sys.watch_read = real.watch_read -- checked: field_fixed
end

--- Whether `fd` is a file of a volume.
local function held(fd: integer): boolean
  return opened[fd] ~= nil
end

local function same(one: integer, other: integer): boolean
  return opened[one] ~= nil and opened[one] == opened[other]
end

local function rest(fd: integer): (string) | (nil, string)
  local at, why, _ = calls_lseek(fd, 0, sys.SEEK_CUR)
  if at == nil then return nil, why end
  local parts: mut {string} = {}
  local from = at
  while true do
    local data, read_why, _ = calls_pread(fd, 1 << 20, from)
    if data == nil then return nil, read_why end
    if data == "" then break end
    parts[#parts + 1] = data
    from = from + #data
  end
  return table.concat(parts)
end

--- Whether the directory `cwd`, or the current one where that is nil, is in a volume or is served.
local function lies_within(cwd?: string): boolean
  if cwd == nil then return inside ~= nil end
  local at, _, _ = place(cwd, "follow")
  return at ~= nil and at.files ~= nil
end

--- Whether the files are ones that another program can open.
local function lasts(files: Files): boolean
  return files.source ~= nil or files.served ~= nil
end

--- The words by which a program that is started finds `mount` ([`./cosmic/volume.tl`] reads them), and the key among
--- them; nil for one that is this process's own.
local function told_of(mount: Mount): ({string}, string?) | (nil)
  local files = mount.files
  local creates = if mount.creates then "c" else "" end
  if files == nil then
    return { mount.directory, mount.resolved, mount.base, "", "system", "/", creates }, nil
  end
  local served, source = files.served, files.source
  if served ~= nil then
    return { mount.directory, mount.resolved, served, "", "served", mount.base, creates }, nil
  end
  if source ~= nil then
    local key = files.key
    local kind = if key ~= nil then "key" elseif files.locked then "locked" else "" end
    local snapshot = if files.snapshot ~= nil then tostring(files.snapshot) else "" end
    return { mount.directory, mount.resolved, source, snapshot, kind, mount.base, creates }, key
  end
  -- Without a root, it would find all that the system has.
  if mount.directory == "/" or (files.placeholder and not mount.way) then
    return { mount.directory, mount.resolved, "", "", "empty", "/", creates }, nil
  end
  return nil
end

--- The path of the socket, or of the folder of sockets, by which another program serves `files`; nil if it has none.
local function socket_of(files: Files): string?
  local fields = Packed.unpack(files.served or "")
  if fields[1] == "volume" then fields = Packed.unpack(fields[2] or "") end
  return if fields[1] == "unix" or fields[1] == "services" then fields[2] else nil end
end

--- Whether `path` of [`first`] is in a volume.
local function is_in_volume(path: string): boolean
  local mount = mount_of(first, path)
  return mount ~= nil and mount.files ~= nil
end

--- Returns the mounts of [`first`] that the databases of the volumes in `mounts` lie in, each after the one that its own lies in. With
--- `sockets`, those that the sockets of served files lie in too.
local function ways_to(mounts: {Mount}, sockets: boolean): {Mount}
  local ways: mut {Mount} = {}
  local seen: mut {Mount: boolean} = {}
  local function visit(mount: Mount)
    local files = mount.files
    local source = if files ~= nil then files.source else nil end
    if source == nil and files ~= nil and sockets then source = socket_of(files) end
    local outer = if source ~= nil then mount_of(first, source) else nil end
    if outer == nil or seen[outer] == true then return end
    seen[outer] = true
    visit(outer)
    ways[#ways + 1] = outer
  end
  for _, mount in ipairs(mounts) do
    visit(mount)
  end
  return ways
end

--- Returns what a program that has `mounts`, which are of `space`, is to reach. `programs` is what it starts as, which it can start again.
--- The path of each mount was real as it was mounted, and is given as it is: a program that was started before can have put a
--- link there.
local function reach_of(space: Space, mounts: {Mount}, programs: {string}): Mounts.Reach
  local Reach = require("internal.cosmic.reach")
  local reach: Mounts.Reach = { paths = {}, mounts = {} }
  -- One at a name that leads through a link is in the list by its plain name too, which a walk comes to.
  local system: mut {Mount} = {}
  for _, mount in ipairs(space.mounts) do
    if mount.files == nil and mount.directory == mount.resolved then system[#system + 1] = mount end
  end
  for _, program in ipairs(programs) do
    local path, _, _ = real.realpath(program)
    if path ~= nil then reach.paths[#reach.paths + 1] = { path = path, letters = "rx" } end
  end
  for _, mount in ipairs(mounts) do
    local files = mount.files
    if files == nil then
      reach.paths[#reach.paths + 1] = { path = mount.base, letters = "rwxc" }
    elseif files.served ~= nil then
      local socket = socket_of(files)
      -- One in a volume has a name that the system may have for something else.
      if socket == nil or not is_in_volume(socket) then
        Reach.served(reach, files.served!, mount.base)
      end
    elseif files.source ~= nil then
      -- TODO: this gives the whole of the volume, also where a directory of it is mounted. A program that serves the
      -- volume's files could give a part.
      if not is_in_volume(files.source!) then
        reach.paths[#reach.paths + 1] = { path = files.source!, letters = "d" }
      end
    end
  end
  --- Whether `path` of the system has a name in the space.
  local function is_named(path: string): boolean
    for _, mount in ipairs(system) do
      if is_in(path, mount.base) then
        local name = joined(mount.directory, rest_of(mount.base, path))
        for _, other in ipairs(space.mounts) do
          -- The longest is first.
          if is_in(name, other.directory) then
            if #other.directory <= #mount.directory then return true end
            break
          end
        end
      end
    end
    return false
  end
  -- What is mounted over a directory of the system hides it.
  for _, mount in ipairs(system) do
    for _, other in ipairs(space.mounts) do
      if other.directory ~= mount.directory and is_in(other.directory, mount.directory) then
        local hidden = joined(mount.base, rest_of(mount.directory, other.directory))
        if not is_named(hidden) then
          reach.paths[#reach.paths + 1] = { path = hidden, letters = "" }
        end
      end
    end
  end
  return reach
end

local function handed(cwd?: string): Mounts.Handed
  local directory: string? = nil
  local system: string? = nil
  local space = present
  -- Whether the program finds the directory by its name there.
  local lasting = false
  if cwd ~= nil then
    local at, why, _ = place(cwd, "follow")
    -- The system may have another directory of that name beneath the volume.
    if at == nil then return { text = "", refused = why } end
    space = at.space
    local files = at.files
    if files ~= nil then
      if files.begin_in ~= nil then
        -- The program that starts there does not look.
        local node = at.node
        if node == nil then return { text = "", refused = sys.errno_message(sys.ENOENT) } end
        if node.kind ~= "dir" then
          return { text = "", refused = sys.errno_message(sys.ENOTDIR) }
        end
      end
      directory, lasting = at.whole, lasts(files)
    else
      system = at.path
      if at.mount ~= nil then directory, lasting = at.whole, true end
    end
  elseif inside ~= nil then
    local current, why, errno = here()
    -- The program must not begin in the system's directory instead, which its person did not choose.
    if current == nil and errno ~= sys.ENOENT then return { text = "", refused = why } end
    directory = current
    local at, _, _ = place(".", "follow")
    lasting = at ~= nil and at.files ~= nil and lasts(at.files!)
  elseif rooted ~= nil then
    -- The program has the system's directory of this one.
    local current, _, _ = here()
    directory, lasting = current, current ~= nil
  end
  -- The directory is the volume's, and the system has another beneath its name, or none. A program that knows of no volume
  -- finds itself in one where nothing can be made, rather than in one that it was not to touch.
  if system == nil and (cwd ~= nil or inside ~= nil) then
    local empty, _, _ = real.stat("/dev/fd/.")
    system = if empty ~= nil then "/dev/fd" else "/" end
  end
  local fields: mut {string} = { if lasting then directory or "" else "" end }
  local keys: mut {string} = {}
  local function tell(mount: Mount)
    local words, key = told_of(mount)
    if words == nil then return end
    for _, word in ipairs(words) do
      fields[#fields + 1] = word
    end
    if key ~= nil then keys[#keys + 1] = key end
  end
  -- A mount at a name that leads through a link has two names, and is told once, by both.
  local linked: mut {string: boolean} = {}
  for _, mount in ipairs(space.mounts) do
    if mount.directory ~= mount.resolved then linked[mount.resolved] = true end
  end
  local ordered: mut {Mount} = {}
  for _, mount in ipairs(space.mounts) do
    if linked[mount.directory] ~= true then ordered[#ordered + 1] = mount end
  end
  table.sort(ordered, function(a: Mount, b: Mount): boolean return a.turn < b.turn end)
  -- A directory of the names from before the new root does not take it away.
  local beneath = if space == first then present else space end
  local reached: {Mount} = if beneath == space then ordered else beneath.mounts end
  if first ~= space then
    for _, mount in ipairs(ways_to(ordered, Wasm.here and mount_of(beneath, "/") == nil)) do
      tell(mount)
    end
    for _, word in ipairs({ "", "", "", "", "first", "", "" }) do
      fields[#fields + 1] = word
    end
  end
  for _, mount in ipairs(ordered) do
    tell(mount)
  end
  return { text = Packed.pack(fields), cwd = system, keys = if #keys > 0 then table.concat(keys) else nil end,
    reach = if mount_of(beneath, "/") ~= nil then function(programs: {string}): Mounts.Reach
      -- With the volumes in which the databases of others lie.
      local all: mut {Mount} = { table.unpack(reached) }
      for _, mount in ipairs(ways_to(reached, false)) do
        if mount.files ~= nil then all[#all + 1] = mount end
      end
      return reach_of(beneath, all, programs)
    end else nil end }
end

--- The permission bits of a directory that holds a copy and is locked: another user can reach the copy, as the program may
--- run as one. One that is made and not locked yet has 0700, so nobody takes it for a dead one's.
local LOCKED <const> = 0x1c9

--- Removes the copies in the directory `temporary` that no process holds any more: their parent was killed.
local function sweep(temporary: string)
  local found, _, _ = real.readdir(temporary)
  for name in pairs(found or {}) do
    if name:match("^cosmic%-program%-%w%w%w%w%w%w$") ~= nil then
      local path = temporary .. "/" .. name
      local st, _, _ = real.lstat(path)
      if st ~= nil and st.kind == "dir" and st.uid == sys.geteuid() and (st.mode & 0x1ff) == LOCKED then
        local lock, _, _ = real.open(path, sys.O_RDONLY | sys.O_NOFOLLOW)
        if lock ~= nil then
          local dead, _, _ = real.flock(lock, "exclusive", 0)
          if dead then
            local _, _ = real.remove_tree(path)
          end
          local _, _ = real.close(lock)
        end
      end
    end
  end
end

--- Copies the file `node` of `files` to a new file at `path`.
local function copied(files: Files, node: Node, path: string): (true) | (nil, string, integer)
  local to, why, errno = real.open(path, sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x1c0)
  if to == nil then return nil, why, errno end
  local put, put_why, put_errno = files:copy(node, to)
  local shut, close_why, close_errno = real.close(to)
  if not put then return nil, put_why, put_errno end
  if not shut then return nil, close_why, close_errno end
  local set, set_why, set_errno = real.chmod(path, node.mode & 0x1ed)
  if not set then return nil, set_why, set_errno end
  return true
end

--- The manifest of the portable program that `fd` is open on; nil where it is another file.
local function manifest_of(fd: integer): string?
  local st, _, _ = real.fstat(fd)
  if st == nil or st.size < layout.trailer_length then return nil end
  local trailer, _, _ = real.pread(fd, layout.trailer_length, st.size - layout.trailer_length)
  if trailer == nil or #trailer ~= layout.trailer_length or trailer:sub(1, #layout.trailer_magic) ~= layout.trailer_magic then
    return nil
  end
  local version, _, offset = string.unpack(">I4I4I8", trailer, #layout.trailer_magic + 1)
  if version ~= layout.version or offset < 0 then return nil end
  local manifest, _, _ = real.pread(fd, layout.manifest_length, offset)
  return if manifest ~= nil and #manifest == layout.manifest_length then manifest else nil end
end

--- How this process's core starts the portable program at `path`, a file outside every volume; nil where the file is
--- another program, or one whose launcher may choose another core. No launcher then looks for a core, so what the
--- program's environment says of a cache of cores does not matter.
local function by_core(path: string): Mounts.Start?
  local fd, _, _ = real.open(path, sys.O_RDONLY)
  if fd == nil then return nil end
  local manifest = manifest_of(fd)
  local _, _ = real.close(fd)
  if manifest == nil then return nil end
  local own, _, _ = process.relaunch(254, 255)
  if own == nil then return nil end
  -- The core opens itself: a descriptor that stayed open here would be the caller's to explain.
  local core_fd = own.core_fd
  if core_fd ~= nil then
    local _, _ = real.close(core_fd)
  end
  local env = own.environment
  if env == nil then return nil end
  local start: Mounts.Start? = nil
  for at = layout.manifest_header_length + 1, #manifest - layout.entry_length + 1, layout.entry_length do
    local target, configuration, kind, _, offset = string.unpack(">I4I4I4I4I8", manifest, at)
    local length, digest = string.unpack(">I8c32", manifest, at + 64)
    if kind == layout.kind_core and tostring(target) == env["COSMIC_PORTABLE_TARGET_ID"] then
      -- A checked program holds a release core too, and its launcher chooses.
      if start ~= nil or tostring(configuration) ~= env["COSMIC_PORTABLE_CONFIGURATION_ID"] or
          tostring(length) ~= env["COSMIC_PORTABLE_CORE_LENGTH"] or
          Codec.hex(digest) ~= env["COSMIC_PORTABLE_CORE_SHA256"] then
        return nil
      end
      start = { path = own.path, words = { "--artifact", path }, env = {
        COSMIC_PORTABLE_TARGET_ID = tostring(target),
        COSMIC_PORTABLE_CONFIGURATION_ID = tostring(configuration),
        COSMIC_PORTABLE_CORE_OFFSET = tostring(offset),
        COSMIC_PORTABLE_CORE_LENGTH = tostring(length),
        COSMIC_PORTABLE_CORE_SHA256 = Codec.hex(digest),
      } }
    end
  end
  return start
end

--- Checks that `path` is the system's name of the program that this process runs, or of its core.
local function is_own(path: string): boolean
  local artifact, _, _ = sys.executable()
  if path == artifact then return true end
  local own, _, _ = process.relaunch(254, 255)
  if own == nil then return false end
  local core_fd = own.core_fd
  if core_fd ~= nil then local _, _ = real.close(core_fd) end
  return path == own.path
end

local function program(path: string, cwd?: string): (Mounts.Copied) | (nil, string, integer)
  -- It is named as the program that starts there will see it.
  local space: Space = present
  if cwd ~= nil and cwd:byte(1) == 47 then
    local _, its = space_of(cwd)
    space = its or present
  end
  local whole = if path:byte(1) == 47 then shown(space, path) elseif cwd ~= nil then cwd .. "/" .. path else path end
  local root = mount_of(space, "/")
  local at, why_not, not_errno = place(whole, "follow")
  if root ~= nil then
    -- A program can start itself, whatever its root has. What else is not there, the system may have by that name.
    if is_own(path) then return nil, "", 0 end
    if at == nil then return nil, why_not, not_errno end
    if at.files ~= nil and at.node == nil then return nil, refused(sys.ENOENT) end
  end
  -- What is not there is for the start to refuse, but a volume that is locked can hide a file of the system.
  if at == nil and not_errno == sys.EACCES then return nil, why_not, not_errno end
  if at == nil then return nil, "", 0 end
  local files, node = at.files, at.node
  if files == nil then
    -- The way there may lead through a volume, which the system cannot follow, or finds something else by.
    local seen, _, _ = real.stat(whole)
    local meant, _, _ = real.stat(at.path)
    local same_file = seen ~= nil and meant ~= nil and seen.ino == meant.ino and seen.dev == meant.dev
    if not same_file or (path:byte(1) ~= 47 and lies_within(cwd)) then
      return { path = at.path, remove = nil }
    end
    return nil, "", 0
  end
  if node == nil then return nil, "", 0 end
  local st = files:stat(node)
  if st.kind ~= "file" or (st.mode & 0x49) == 0 then return nil, refused(sys.EACCES) end
  local temporary = Fs.temp_dir()
  local above, _, _ = place(temporary, "follow")
  temporary = if above == nil or above.files ~= nil then "/tmp" else above.path end
  sweep(temporary)
  local directory, why, errno = real.mkdtemp(temporary .. "/cosmic-program-XXXXXX")
  if directory == nil then return nil, "a copy in " .. temporary .. ": " .. why, errno end
  -- Where the file system has no such lock, no sweep can take it either.
  local lock, _, _ = real.open(directory, sys.O_RDONLY)
  if lock ~= nil then
    local _, _ = real.flock(lock, "exclusive", 0)
  end
  local _, _ = real.chmod(directory, LOCKED)
  local remove = function(): (true) | (nil, string)
    local removed, remove_why, _ = real.remove_tree(directory)
    if lock ~= nil then
      local _, _ = real.close(lock)
    end
    if not removed then return nil, remove_why end
    return true
  end
  local copy = directory .. "/" .. whole:match("([^/]+)/*$")!
  local made, copy_why, copy_errno = copied(files, node, copy)
  if made == nil then
    local _, _ = remove()
    return nil, copy_why, copy_errno
  end
  -- The core only reads the program, so whether its owner may run it is asked here.
  local core = if (st.mode & 0x40) ~= 0 then by_core(copy) else nil end
  return { path = copy, lock = lock, remove = remove, core = core }
end

local function put(space: Space, mount: Mount)
  space.mounts[#space.mounts + 1] = mount
  if space == present then Mounts.tell() end
  if mount.files == nil or mount.base ~= "/" then space.bound = true end
  table.sort(space.mounts, function(a: Mount, b: Mount): boolean
    if #a.directory ~= #b.directory then return #a.directory > #b.directory end
    if a.directory ~= b.directory then return a.directory < b.directory end
    return a.turn < b.turn
  end)
  space.index = nil
end

--- Returns what [`cosmic.sys.readdir`] does for the absolute `path`, and a directory for each name there that leads to a mount, so that
--- each name that `look` has on the way to one is listed. Fails as readdir does, if no mount is beneath `path`.
function VolumeCalls.list(path: string): ({string: sys.Kind}) | (nil, string, integer)
  local listed, why, errno = calls_readdir(path)
  local at, _, _ = place(path, "follow")
  if at == nil or (listed == nil and (errno ~= sys.ENOENT or not Index.is_above(at.space, at.whole))) then
    if listed == nil then return nil, why, errno end
    return listed
  end
  local found: mut {string: sys.Kind} = {}
  for name, kind in pairs(listed or {}) do
    found[name] = kind
  end
  local above = if at.whole == "/" then "/" else at.whole .. "/" end
  for _, mount in ipairs(at.space.mounts) do
    if mount.directory:sub(1, #above) == above then
      local name = mount.directory:sub(#above + 1):match("^[^/]+")
      if name ~= nil and found[name] == nil then found[name] = "dir" end
    end
  end
  return found
end

--- Returns what [`cosmic.sys.lstat`] says of `path`, what a link there leads to ("" if it is no link), and if it is a disk's: false
--- for a file of a service. Fails as lstat does.
function VolumeCalls.look(path: string): (sys.Stat, string, boolean) | (nil, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files ~= nil and node ~= nil then
    return files:stat(node), node.target, node.on_disk ~= false
  end
  local st, stat_why, stat_errno: sys.Stat?, string?, integer? = nil, sys.errno_message(sys.ENOENT), sys.ENOENT
  if files == nil then st, stat_why, stat_errno = real.lstat(at.path) end
  if st == nil and stat_errno == sys.ENOENT and Index.is_above(at.space, at.whole) then
    -- A mount needs no directory above it. Who walks to it a name at a time finds one.
    local way = VolumeCalls.way or volume_files.placeholder()
    VolumeCalls.way = way
    local root, root_why, root_errno = way:find("/")
    if root == nil then return nil, root_why, root_errno end
    return way:stat(root), "", true
  end
  if st == nil then return nil, stat_why!, stat_errno! end
  local target = ""
  if st.kind == "link" then
    local read, read_why, read_errno = real.readlink(at.path)
    if read == nil then return nil, read_why, read_errno end
    target = read
  end
  return st, target, true
end

--- Returns what the descriptor `fd` is open to, as the program that serves it gives it. Returns nil if no other program or function gives it.
function VolumeCalls.given(fd: integer): FileTree.Open?
  local open = opened[fd]
  if open == nil or open.files.given == nil then return nil end
  return open.files:given(open.id)
end

--- Has the close of `fd` tell the program that serves it that what was written is a part.
function VolumeCalls.cut(fd: integer)
  local open = opened[fd]
  if open ~= nil and open.files.cut ~= nil then open.files:cut(open.id) end
end

--- Whether the file `fd` is in a volume that no other program opens. This process then has SQLite's locks for it too, by
--- [`VolumeCalls.lock_own`].
function VolumeCalls.is_own(fd: integer): boolean
  local open = opened[fd]
  return open ~= nil and open.files.here and open.files.locks == nil and open.files.takes_locks
end

--- Goes to SQLite's lock level `level` for `fd`, a file as [`VolumeCalls.is_own`] has it, among those that this process gave. Returns
--- false if another has a lock in the way.
function VolumeCalls.lock_own(fd: integer, level: integer): (boolean) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return nil, refused(sys.EBADF) end
  return open.files:lock_database(open.id, fd, level)
end

--- Whether somebody has SQLite's level RESERVED or a higher one for `fd`, a file as [`VolumeCalls.is_own`] has it.
function VolumeCalls.reserved_own(fd: integer): (boolean) | (nil, string, integer)
  local open = opened[fd]
  if open == nil then return nil, refused(sys.EBADF) end
  return open.files:reserved(open.id)
end

--- Returns the path, for `first` of [`Mounts.Mounted`], of the file that has SQLite's locks for the database `fd`, which is in a
--- volume. Returns nil for a volume that only this process has if no file can be made for its locks, for a file of no volume, and where only the program that
--- serves the file has its locks.
function VolumeCalls.database_lock(fd: integer): string?
  local open = opened[fd]
  if open == nil then return nil end
  local files = open.files
  if files.locks ~= nil then return files.locks! .. tostring(open.id) .. "-db" end
  -- A program here that opens the database later takes its locks there too.
  local prefix = if VolumeCalls.is_own(fd) then VolumeCalls.beside(files, true) else files.beside end
  return if prefix ~= nil and prefix ~= "" then prefix .. tostring(files:number_of(open.id)) .. "-db" else nil end
end

--- Puts these functions in place of the system's, if they are not.
local function begin()
  if Mounts.now ~= nil then return end
  outside = system_directory()
  install()
  Mounts.now = {
    holds = held, same = same, rest = rest, handed = handed, within = lies_within, program = program, whole = whole_of,
    store = function(path: string, data: string, mode: integer, kept: boolean): (true) | (false, string, integer)
      local files, inner, whole, space = straight_to(path, nil, true)
      if files == nil or files.store == nil then return false, "", 0 end
      local mount = mount_of(space, whole)
      -- What a bind gave a name is not replaced, and within a union a new file can hide the one that has its name.
      if mount == nil or Index.is_above(space, whole) then return false, "", 0 end
      for _, other in ipairs(space.mounts) do
        if other.directory == whole or (other ~= mount and other.directory == mount.directory) then
          return false, "", 0
        end
      end
      local done, why, errno = files:store(inner, masked(mode), data, kept)
      if done then return true end
      -- A link is on the way or at the end, or the other program does not do this.
      if errno == sys.ELOOP or errno == sys.EOPNOTSUPP then return false, "", 0 end
      -- The connection was lost before this was sent, as where the other program started again. The single calls make a new one.
      if errno == sys.ECONNREFUSED then return false, "", 0 end
      return false, why, errno
    end,
    first = function(path: string): string return shown(first, path) end,
    elsewhere = function(path: string): boolean
      -- This asks the other program nothing.
      local files, _, _ = straight_to(path)
      if files == nil then
        local at, _, _ = place(path, "follow")
        if at ~= nil then files = at.files end
      end
      return files ~= nil and not files.here
    end,
    first_name = function(path: string): string
      local at, _, _ = place(path, "follow")
      if at == nil then return path end
      return if at.files == nil then at.path else first_name(at) end
    end,
    union = function(path: string): {string}?
      local at, _, _ = place(path, "follow")
      local those = if at ~= nil then union_at(at) else nil end
      if at == nil or those == nil then return nil end
      local names_there: mut {string} = {}
      for _, mount in ipairs(those) do
        local inner: Place = { ...at, files = mount.files, path = mount.base, mount = mount }
        names_there[#names_there + 1] = shown(first, if mount.files == nil then mount.base else first_name(inner) end)
      end
      return names_there
    end,
  }
end

--- Gives the system its functions back, if nothing is mounted or open.
local function finish()
  if #present.mounts > 0 or next(others) ~= nil or next(opened) ~= nil or next(queues) ~= nil or Mounts.now == nil then
    return
  end
  uninstall()
  first = present
  Mounts.now = nil
end

--- Mounts what is at `base` of `files`, or of the system where that is nil, in `space`: at the clean path `directory`, and at
--- `direct`, the same with no link on the way. It is the last of a union there.
local function adopt(space: Space, files: Files?, directory: string, direct: string, base: string, creates: boolean)
  begin()
  turns = turns + 1
  put(space, { directory = direct, resolved = direct, files = files, base = base, turn = turns, way = false, creates = creates })
  if directory ~= direct then
    put(space, { directory = directory, resolved = direct, files = files, base = base, turn = turns, way = false, creates = creates })
  end
  -- No database can be in a placeholder.
  if first == space or files == nil or files.placeholder then return end
  for _, mount in ipairs(first.mounts) do
    if mount.files == files then return end
  end
  -- The name goes to programs that this one starts, which have others of their own.
  local name = ("/.cosmic-mount/%d-%d"):format(sys.getpid(), turns)
  put(first, { directory = name, resolved = name, files = files, base = "/", turn = turns, way = false, creates = true })
end

--- Mounts what is at `base` of `files`, or of the system where that is nil, as the program that started this one had it: at
--- the clean path `directory`, and at `direct`, the same with no link on the way. Neither is looked up, as what leads there
--- may have been that program's alone. `creates` is as in [`Mount`].
function VolumeCalls.adopt(files: Files?, directory: string, direct: string, base?: string, creates?: boolean)
  adopt(present, files, directory, direct, base or "/", creates ~= false)
end

--- Keeps the names that there are for the databases that are open ([`first`]). Those of `present` can then change.
local function part()
  if first ~= present then return end
  first = { mounts = present.mounts, before = OTHERS .. "0", bound = present.bound }
  present.mounts = table.move(first.mounts, 1, #first.mounts, 1, {})
end

--- Takes what was adopted until now for the names of [`first`] alone.
function VolumeCalls.begin_anew()
  begin()
  part()
  present.mounts = {}
  present.bound = true
end

--- Checks that a program serves what is at `path`, so that each question about it can be a wait.
function VolumeCalls.serves(path: string): boolean
  -- With no mounts here, only a path of another space, which begins with a dot, can lead to one.
  return (#present.mounts > 0 or path:byte(2) == 46) and straight_to(path) ~= nil
end

--- Makes the clean path `directory` the current directory as this program starts; "" for the root, if it is a mount.
function VolumeCalls.begin_in(directory: string): (true) | (false, string, integer)
  local whole = if directory == "" then "/" else directory end
  local mount = mount_of(present, whole)
  if mount == nil and directory == "" then return true end
  local files = if mount ~= nil then mount.files else nil end
  if mount ~= nil and files ~= nil and files.begin_in ~= nil then
    enter({ mount = mount, files = files, id = files:begin_in(within(mount, whole)) })
    return true
  end
  return calls_chdir(whole)
end

--- Returns the clean path of `directory`, an absolute path whose parent is there, but where it `leads`: then no part of the path need
--- be there. Returns after it the same with no link on the way.
local function named(space: Space, directory: string, leads: boolean): (string, string) | (nil, string, integer)
  local clean = tidy(directory)
  if directory:byte(1) ~= 47 or clean == "/" then return nil, refused(sys.EINVAL) end
  local base = parent(clean)
  local there, why, errno = sys.stat(shown(space, base))
  while there == nil and errno == sys.ENOENT and leads and base ~= "/" do
    base = parent(base)
    there, why, errno = sys.stat(shown(space, base))
  end
  if there == nil then return nil, why, errno end
  if there.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
  local found, above_why, above_errno = sys.realpath(shown(space, base))
  if found == nil then return nil, above_why, above_errno end
  local above, _ = space_of(found)
  return clean, (if above == "/" then "" else above end) .. "/" .. clean:sub(if base == "/" then 2 else #base + 2 end)
end

--- Takes the mounts of `space` that `goes` names. A new root stays, with nothing in it: without it, the program would find all
--- that the system has.
local function take(space: Space, goes: function(Mount): boolean): boolean
  local kept: mut {Mount} = {}
  local found = false
  local root: Mount? = nil
  for _, mount in ipairs(space.mounts) do
    if goes(mount) then
      found = true
      if mount.directory == "/" then root = mount end
    else
      kept[#kept + 1] = mount
    end
  end
  local last = kept[#kept]
  if root ~= nil and (last == nil or last.directory ~= "/") then
    kept[#kept + 1] = { ...root, files = volume_files.placeholder(), base = "/" }
  end
  space.mounts = kept
  if found and space == present then Mounts.tell() end
  return found
end

--- Puts the root of `files` at `directory`, an absolute path as [`named`] takes it. It takes the place of a volume there that
--- is locked, and of a directory of [`VolumeCalls.lead`].
local function mount_in(space: Space, files: Files, directory: string, leads: boolean): (true) | (nil, string, integer)
  local clean, whole, errno = named(space, directory, leads)
  if clean == nil then return nil, whole, errno end
  local before = space.mounts
  local locked: Files? = nil
  for _, mount in ipairs(before) do
    if mount.directory == clean and mount.files ~= nil and mount.files!.locked then
      locked = mount.files
    end
  end
  for _, mount in ipairs(before) do
    local here_too = mount.directory == clean or mount.resolved == clean or
      mount.directory == whole or mount.resolved == whole
    local other = mount.files
    if here_too and (other == nil or (other ~= locked and not other.placeholder)) then
      return nil, refused(volume_files.EBUSY)
    end
  end
  -- Who is in the one that goes is then in the new one.
  local entered = false
  for _, mount in ipairs(before) do
    local other = mount.files
    if other ~= nil and (mount.directory == clean or mount.directory == whole) then
      entered = entered or (space == present and inside ~= nil and inside!.files == other)
      local gone = mount.resolved
      local _ = take(space, function(one: Mount): boolean
        return one.files == other and one.resolved == gone
      end)
    end
  end
  adopt(space, files, clean, whole, "/", true)
  if entered then local _, _, _ = calls_chdir(whole) end
  return true
end

--- As [`mount_in`], for the program itself.
function VolumeCalls.mount(files: Files, directory: string, leads?: boolean): (true) | (nil, string, integer)
  return mount_in(present, files, directory, leads == true)
end

--- Has a directory at `path` and at each place above it: a new one is empty. Where the path is `straight`, no part of it was a
--- link for the program that mounted a volume beneath it, so one that the disk has is hidden.
local function lead_to(space: Space, path: string, straight: boolean)
  if path == "/" then return end
  local mount = mount_of(space, path)
  -- That is a directory, and to ask the program that serves it would be a wait.
  if mount ~= nil and mount.directory == path then return end
  if not straight then
    local st, _, _ = calls_stat(shown(space, path))
    if st ~= nil and st.kind == "dir" then return end
  end
  -- One that is locked tells nothing of what it holds.
  if mount ~= nil and mount.files ~= nil and mount.files!.locked then return end
  lead_to(space, parent(path), straight)
  if straight then
    local st, _, _ = calls_lstat(shown(space, path))
    if st ~= nil and st.kind == "dir" then return end
  end
  local files = volume_files.placeholder()
  local mounted, _, _ = mount_in(space, files, path, false)
  -- What a link leads to may be a volume that was not at this name.
  if mounted == nil then adopt(space, files, path, path, "/", true) end
  for _, one in ipairs(space.mounts) do
    if one.files == files then one.way = true end
  end
end

--- Has a directory at each place above a mount where there is none: one that holds nothing but the way to that mount.
local function lead(space: Space)
  -- What is added is among the mounts at once.
  local given = table.move(space.mounts, 1, #space.mounts, 1, {})
  for _, mount in ipairs(given) do
    lead_to(space, parent(mount.directory), mount.directory == mount.resolved)
  end
end

--- As [`lead`], for the program itself.
function VolumeCalls.lead()
  lead(present)
end

--- Takes the directories of [`VolumeCalls.lead`] that lead to no mount any more.
local function drop_ways(space: Space)
  local mounts = space.mounts
  local _ = take(space, function(way: Mount): boolean
    if not way.way then return false end
    for _, mount in ipairs(mounts) do
      if not mount.way and is_in(mount.resolved, way.resolved) then return false end
    end
    return true
  end)
end

--- Takes `files` from `directory`, or from every directory where that is nil. Its descriptors stay open.
function VolumeCalls.unmount(files: Files, directory?: string): boolean
  local clean = if directory ~= nil then tidy(directory) else nil end
  local at: string? = nil
  for _, mount in ipairs(present.mounts) do
    if mount.files == files and mount.directory == clean then at = mount.resolved end
  end
  local function goes(mount: Mount): boolean
    return mount.files == files and (clean == nil or mount.resolved == at)
  end
  local found = take(present, goes)
  if found and first ~= present then drop_ways(present) end
  if clean == nil then
    if first ~= present then found = take(first, goes) or found end
    for _, space in pairs(others) do
      if take(space, goes) then drop_ways(space) end
    end
  end
  local at_present = inside
  if at_present ~= nil then
    local stays = false
    for _, mount in ipairs(present.mounts) do
      if mount == at_present.mount then stays = true end
    end
    if not stays then
      enter(nil)
      if mount_of(present, "/") ~= nil then local _, _ = calls_chdir("/") end
    end
  end
  finish()
  return found
end

--- Does `change`, which changes the mounts of `space`. The current directory then is the one that has its name, or the root
--- if there is none: a shell sees to its own.
local function changing(space: Space, change: function())
  if space ~= present then
    change()
    drop_ways(space)
    lead(space)
    return
  end
  local name, _, _ = here()
  local function its_mount(): Mount?
    return if name ~= nil then mount_of(present, name) else nil end
  end
  local before = its_mount()
  part()
  change()
  drop_ways(space)
  lead(space)
  if name ~= nil and its_mount() == before then return end
  local entered, _, _ = calls_chdir(name or "/")
  if not entered then local _, _ = calls_chdir("/") end
end

--- Returns what [`named`] does for a path that may be "/", the new root, and need not be there.
local function new_name(space: Space, directory: string): (string, string) | (nil, string, integer)
  if tidy(directory) == "/" then return "/", "/" end
  return named(space, directory, true)
end

--- A directory of a union, as [`adopt`] takes it.
local record Part
  files: Files?
  base: string
  mut creates: boolean
end

--- Mounts `those` directories as [`adopt`] does, in place of what was mounted at `whole` and in it, or of the `hidden` ones alone.
local function replace(space: Space, those: {Part}, clean: string, whole: string, hidden?: {Mount: boolean})
  local _ = take(space, function(mount: Mount): boolean
    return if hidden ~= nil then hidden[mount] == true else is_in(mount.resolved, whole) end
  end)
  -- The new root takes the place of the one before.
  local last = space.mounts[#space.mounts]
  if whole == "/" and hidden == nil then
    space.mounts = {}
  elseif whole == "/" and last ~= nil and last.directory == "/" then
    -- This is what [`take`] left of it.
    space.mounts[#space.mounts] = nil
    space.index = nil
  end
  space.bound = true
  for _, one in ipairs(those) do
    adopt(space, one.files, clean, whole, one.base, one.creates)
  end
end

--- Returns a copy of `those` names, or of those of the program: a part of a shell can then change its own. A path of it begins with
--- its `before`, for the functions of [`cosmic.sys`], and a program that is started in such a directory has the names.
function VolumeCalls.copy_names(those?: Space): Space
  local from = those or present
  begin()
  last_other = last_other + 1
  local copy: Space = { mounts = table.move(from.mounts, 1, #from.mounts, 1, {}), before = OTHERS .. tostring(last_other), bound = from.bound }
  others[last_other] = copy
  return copy
end

--- Mounts the root of `files` at `directory`, an absolute path of `into` or of the program, no part of which need be there.
--- What was mounted there and in it goes. If `directory` is "/", `files` are the root from then on, and nothing else is left.
function VolumeCalls.mount_over(files: Files, directory: string, into?: Space): (true) | (nil, string, integer)
  if directory:byte(1) ~= 47 then return nil, refused(sys.EINVAL) end
  local space = into or present
  begin()
  local _ <close> = Defer.new(finish)
  lead(space)
  local clean, whole, errno = new_name(space, directory)
  if clean == nil then return nil, whole, errno end
  changing(space, function()
    replace(space, { { files = files, base = "/", creates = true } }, clean, whole)
  end)
  return true
end

--- A directory that a bind takes.
local record Bound
  --- What is there: more than one for a union.
  those: {Part}
  --- Its path in `space`, with no link.
  path: string
  space: Space
  --- Whether it only stands for a directory that leads to a mount.
  way: boolean
end

--- Returns what is at the directory `path`.
local function bound_at(path: string): (Bound) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local files, base, from = at.files, at.path, at.whole
  if files ~= nil then
    local node = at.node
    if node == nil then return nil, refused(sys.ENOENT) end
    if node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
  else
    local st, stat_why, stat_errno = real.stat(at.path)
    if st == nil then return nil, stat_why, stat_errno end
    if st.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
    local straight, real_why, real_errno = real.realpath(at.path)
    if straight == nil then return nil, real_why, real_errno end
    base = straight
    if at.mount == nil then from = straight end
  end
  local those: mut {Part} = {}
  for _, mount in ipairs(union_at(at) or {}) do
    those[#those + 1] = { files = mount.files, base = mount.base, creates = mount.creates }
  end
  if #those == 0 then those[1] = { files = files, base = base, creates = true } end
  local way = at.mount ~= nil and at.mount!.way and at.whole == at.mount!.directory
  return { those = those, path = resolved(at.space, from), space = at.space, way = way }
end

--- Whether the directory `directory` of `space` has the name that `beyond` begins with.
local function has_name(space: Space, directory: string, beyond: string): boolean
  local st, _, _ = calls_lstat(shown(space, joined(directory, beyond:match("^/[^/]+") or "/")))
  return st ~= nil
end

--- Has the directory `old` at `new` too, with the mounts in it: both are absolute paths, and no part of `new` need be there.
--- `new` is a name of `into`, or of the program where that is nil, and `old` can be of any names.
---
--- If `order` is nil, what was mounted at `new` and in it goes. If `new` is "/", `old` is the root from then on, and nothing else
--- is left. With "before" or "after", `new` has the names of both, those of `old` before or after those that are there. A new name
--- is made in the first of them that `creates`. The directory that is there already does, and `old` only if this says so.
function VolumeCalls.bind(old: string, new: string, into?: Space, order?: VolumeCalls.Order, creates?: boolean): (true) | (nil, string, integer)
  if old:byte(1) ~= 47 or new:byte(1) ~= 47 then return nil, refused(sys.EINVAL) end
  local space = into or present
  begin()
  local _ <close> = Defer.new(finish)
  lead(space)
  local from, why, errno = bound_at(old)
  if from == nil then return nil, why, errno end
  local there: Bound? = nil
  local at = tidy(new)
  if order ~= nil then
    local found, there_why, there_errno = bound_at(shown(space, at))
    if found == nil and there_errno ~= sys.ENOENT then return nil, there_why, there_errno end
    if found ~= nil then
      -- The union is at what a link leads to, where the mounts in it are.
      at = found.path
      if not found.way then there = found end
    end
  end
  local clean, whole, named_errno = new_name(space, at)
  if clean == nil then return nil, whole, named_errno end
  local below: mut {Mount} = {}
  for _, mount in ipairs(from.space.mounts) do
    local direct = mount.directory == mount.resolved and not mount.way
    if direct and mount.directory ~= from.path and is_in(mount.directory, from.path) then
      -- A name that is there before hides it.
      if order ~= "after" or not has_name(space, clean, rest_of(from.path, mount.directory)) then
        below[#below + 1] = mount
      end
    end
  end
  table.sort(below, function(a: Mount, b: Mount): boolean return a.turn < b.turn end)
  local hidden: (mut {Mount: boolean})? = nil
  if order ~= nil then
    local those: mut {Mount: boolean} = {}
    for _, mount in ipairs(space.mounts) do
      if is_in(mount.resolved, whole) then
        those[mount] = mount.resolved == whole or
          (order == "before" and has_name(from.space, from.path, rest_of(whole, mount.resolved)))
      end
    end
    hidden = those
  end
  local all: mut {Part} = {}
  local function add(those: {Part}, makes: boolean?)
    for _, one in ipairs(those) do
      local creates_there = if makes ~= nil then makes else one.creates end
      local same_one: Part? = nil
      for _, other in ipairs(all) do
        if other.files == one.files and other.base == one.base then same_one = other end
      end
      -- One that is there twice gives no more names.
      if same_one == nil then
        all[#all + 1] = { files = one.files, base = one.base, creates = creates_there }
      elseif creates_there then
        same_one.creates = true
      end
    end
  end
  if order ~= "before" and there ~= nil then add(there.those, nil) end
  add(from.those, if order ~= nil and there ~= nil then creates == true else nil end)
  if order == "before" and there ~= nil then add(there.those, nil) end
  changing(space, function()
    replace(space, all, clean, whole, hidden)
    for _, mount in ipairs(below) do
      local beyond = rest_of(from.path, mount.directory)
      adopt(space, mount.files, joined(clean, beyond), joined(whole, beyond), mount.base, mount.creates)
    end
  end)
  return true
end

--- Takes what is mounted at `directory`, an absolute path of `into` or of the program, and in it.
function VolumeCalls.unmount_at(directory: string, into?: Space): (true) | (nil, string, integer)
  local space = into or present
  local clean = tidy(directory)
  if directory:byte(1) ~= 47 then return nil, refused(sys.EINVAL) end
  if clean == "/" then return nil, "the root stays", 0 end
  local whole: string? = nil
  local above, _, _ = sys.realpath(shown(space, parent(clean)))
  local direct, _ = space_of(above or parent(clean))
  local straight = joined(direct, "/" .. clean:match("[^/]*$")!)
  for _, mount in ipairs(space.mounts) do
    if not mount.way and (mount.directory == clean or mount.directory == straight) then
      whole = mount.resolved
    end
  end
  if whole == nil then
    -- A bind with an order is at what a link leads to.
    local led, _, _ = sys.realpath(shown(space, clean))
    local target, _ = space_of(led or clean)
    for _, mount in ipairs(space.mounts) do
      if not mount.way and mount.directory == target then whole = mount.resolved end
    end
  end
  local at = whole
  if at == nil then return nil, "nothing is mounted there", 0 end
  changing(space, function()
    local _ = take(space, function(mount: Mount): boolean return is_in(mount.resolved, at) end)
  end)
  finish()
  return true
end

--- Returns the files that are mounted at `directory`, and nil if that is no root of a mount.
function VolumeCalls.mounted(directory: string): Files?
  local at, _, _ = place(directory, "follow")
  return if at ~= nil and at.path == "/" then at.files else nil end
end

--- Ends every descriptor of `files`. What was written by one and not taken yet is a part. The number stays taken until its holder closes it, so none is given out twice.
function VolumeCalls.close(files: Files)
  local open: mut {integer} = {}
  for fd, one in pairs(opened) do
    if one.files == files then open[#open + 1] = fd end
  end
  for _, fd in ipairs(open) do
    local one = opened[fd]
    opened[fd] = nil
    if one ~= nil then
      if files.cut ~= nil then files:cut(one.id) end
      local _, _, _ = release(one)
    end
  end
  local prefix = files.beside
  if files.here and prefix ~= nil and prefix ~= "" then
    VolumeCalls.remove_locks(prefix:sub(1, -2))
  end
  -- Who watches is told that they are gone.
  for fd, queue in pairs(queues) do
    if not unhear(fd, queue, files) then continue end
    local ended: mut {integer} = {}
    for id, those in pairs(queue.logs) do
      those[files] = nil
      if next(those) == nil then ended[#ended + 1] = id end
    end
    for _, id in ipairs(ended) do
      if queue.logs[id] ~= nil then
        queue.logs[id] = nil
        local _, _ = sys.watch_remove(fd, id)
      end
    end
    Poll.answer(fd, sys.POLLIN)
  end
end

return VolumeCalls
