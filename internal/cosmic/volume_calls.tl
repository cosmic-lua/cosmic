--- Internal: puts the files of a [`cosmic.volume`], or those that a program serves ([`cosmic.directory`]), under a
--- directory of this process. While one is mounted, the functions
--- of [`cosmic.sys`] that take a path or a descriptor are these: a path within a mounted volume, and a descriptor of a
--- file there, is answered from its database, and any other goes to the system. So [`cosmic.fs`], and all that stands on
--- it, needs no word of a volume. SQLite, which calls the system from C, is given its own file calls (core/volume_vfs.c), so
--- that a database can be a file of a volume. Where none is mounted, nothing is replaced.
---
--- A descriptor of a volume's file is a number that the system gave for its root directory, so no other file takes it.

local Codec = require("cosmic.codec")
local layout = require("internal.cosmic.artifact_layout")
local MountedFiles = require("internal.cosmic.mounted_files")
local Mounts = require("internal.cosmic.mounts")
local Packed = require("internal.cosmic.packed")
local process = require("internal.cosmic.process")
local Raw = require("internal.cosmic.sqlite")
local Poll = require("cosmic.poll")
local Socket = require("internal.cosmic.socket")
local sys = require("cosmic.sys")
local volume_files = require("internal.cosmic.volume_files")
local Fs = require("cosmic.fs")
local Failure = require("cosmic.failure")

local type Node = MountedFiles.Node
local type Files = MountedFiles.Files

--- A volume at a directory.
local record Mount
  --- The directory, absolute, with no slash at its end.
  directory: string
  --- The same with no link on it. A mount whose `directory` leads through a link is in `mounts` under both names.
  resolved: string
  files: Files
  --- Its place in the order of the calls of `mount`: a volume's database may lie in one that was mounted before.
  turn: integer
end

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
  --- The volumes that are heard, and of them those that changed since they were looked at.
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
end

--- The mounts, the longest directory first.
local mounts: mut {Mount} = {}

--- What each descriptor of a volume is open to.
local opened: mut {integer: Open} = {}

--- A directory of a volume, held as the system holds a current directory: by itself, whatever its name becomes.
local record Within
  mount: Mount
  id: integer
end

--- The current directory where it is in a volume.
local inside: Within? = nil

--- The system's own current directory, for a relative path that leads into a volume.
local outside = "/"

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

--- The volume that the clean absolute path `path` is in.
local function mount_of(path: string): Mount?
  for _, mount in ipairs(mounts) do
    local directory = mount.directory
    if path:sub(1, #directory) == directory then
      local after = path:byte(#directory + 1)
      if after == nil or after == 47 then return mount end
    end
  end
  return nil
end

--- The path in `mount` of `path`.
local function within(mount: Mount, path: string): string
  local rest = path:sub(#mount.directory + 1)
  return if rest == "" then "/" else rest end
end

--- The clean path `path` of a file in a volume, with no link on the way to the volume either.
local function resolved(path: string): string
  local mount = mount_of(path)
  if mount == nil or mount.directory == mount.resolved then return path end
  local inner = within(mount, path)
  return if inner == "/" then mount.resolved else mount.resolved .. inner end
end

local function parent(path: string): string
  return path:match("^(.+)/[^/]*$") or "/"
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
local function is_above_mount(path: string): boolean
  for _, mount in ipairs(mounts) do
    if path == "/" or mount.directory:sub(1, #path + 1) == path .. "/" then return true end
  end
  return false
end

--- Follows the absolute `path` a part at a time, in volumes and in what the system has. Where `straight`, a link is refused.
local function walk(path: string, follow: boolean, slashed: boolean, straight: boolean): (Place) | (nil, string, integer)
  local parts = parts_of(path)
  local at = 1
  local links = 0
  local whole = "/"
  while at <= #parts do
    local part = parts[at]!
    if part == ".." then
      whole = parent(whole)
    elseif part ~= "." then
      whole = (if whole == "/" then "" else whole end) .. "/" .. part
    end
    local last = at == #parts
    local mount = mount_of(whole)
    local kind: sys.Kind = "dir"
    local target = ""
    if mount ~= nil then
      local found, why, errno = mount.files:find(within(mount, whole))
      if found ~= nil then
        kind, target = found.kind, found.target
      elseif errno ~= sys.ENOENT or not last then
        return nil, why, errno
      end
    elseif not is_above_mount(whole) then
      local st, why, errno = real.lstat(whole)
      if st ~= nil then
        kind = st.kind
      elseif not last then
        return nil, why, errno
      end
      if kind == "link" and (not last or follow) then
        local read, read_why, read_errno = real.readlink(whole)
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
  local mount = mount_of(whole)
  if mount == nil then
    -- A name that must be a directory's is left to the system to judge.
    local ended = if slashed and whole ~= "/" then whole .. "/" else whole end
    return { files = nil, path = ended, node = nil, slashed = slashed, whole = whole }
  end
  local inner = within(mount, whole)
  local node, why, errno = mount.files:find(inner)
  if node == nil and errno ~= sys.ENOENT then return nil, why, errno end
  return { files = mount.files, path = inner, node = node, slashed = slashed, whole = whole }
end

--- The path of the current directory.
local function here(): (string) | (nil, string, integer)
  local at = inside
  if at == nil then return outside end
  local node, why, errno = at.mount.files:held(at.id)
  if node == nil then return nil, why, errno end
  local path = node.path
  if path == nil then return nil, refused(sys.ENOENT) end
  return if path == "/" then at.mount.resolved else at.mount.resolved .. path end
end

--- Makes `to` the current directory, or one of the system's where that is nil.
local function enter(to: Within?)
  local before = inside
  if to ~= nil then local _, _ = to.mount.files:count(to.id, 1) end
  inside = to
  if before ~= nil then local _, _ = before.mount.files:count(before.id, -1) end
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

--- Where `path` leads.
local function place(path: string, links: Links): (Place) | (nil, string, integer)
  local whole = path
  if path:byte(1) ~= 47 then
    if path == "" then return nil, refused(sys.ENOENT) end
    local current, why, errno = here()
    if current == nil then return nil, why, errno end
    whole = current .. "/" .. path
  end
  local clean = is_tidy(whole)
  local direct = if clean then whole else tidy(whole) end
  local mount = mount_of(direct)
  if mount == nil and (clean or mount_of(whole) == nil) then
    -- The system reads its own path, but for one that starts in a volume.
    return { files = nil, path = if inside ~= nil then whole else path end, node = nil, slashed = false, whole = direct }
  end
  if path:find("\0", 1, true) ~= nil then return nil, refused(sys.EINVAL) end
  if too_long(path) then return nil, refused(Socket.ENAMETOOLONG) end
  local slashed = whole:sub(-1) == "/"
  if mount ~= nil and clean then
    -- A row for the whole path is there only where no part above it is a link.
    local inner = within(mount, whole)
    local node, why, errno = mount.files:find(inner)
    if node ~= nil then
      if node.kind ~= "link" or links ~= "follow" then
        return { files = mount.files, path = inner, node = node, slashed = false, whole = whole }
      end
    elseif errno ~= sys.ENOENT then
      return nil, why, errno
    else
      local above, _, _ = mount.files:find(parent(inner))
      if above ~= nil and above.kind == "dir" then
        return { files = mount.files, path = inner, node = nil, slashed = false, whole = whole }
      end
    end
  end
  local at, why, errno = walk(whole, links == "follow" or (links == "keep" and slashed), slashed, links == "straight")
  if at == nil then return nil, why, errno end
  local node = at.node
  if slashed and links ~= "name" and node ~= nil and node.kind ~= "dir" then
    return nil, refused(sys.ENOTDIR)
  end
  local dots = whole:match("/(%.%.?)/*$")
  if dots ~= nil then at.dotted = if dots == "." then sys.EINVAL else sys.ENOTEMPTY end end
  return at
end

--- A number for a new descriptor, which the system gives to nothing else.
local function reserve(): (integer) | (nil, string, integer)
  -- On Linux it can only be named: whatever reads or writes it past these functions fails, and loses nothing.
  local fd, _, _ = real.open_dir("/")
  if fd ~= nil then return fd end
  return real.open("/dev/null", sys.O_RDONLY)
end

local function attach(open: Open): (integer) | (nil, string, integer)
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
  local _ = open.files:lock(open.id, open.holder, "unlock")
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
  local there = node
  if there == nil then
    if (flags & sys.O_CREAT) == 0 then return nil, refused(sys.ENOENT) end
    local made, why, errno = files:make(path, "file", masked(mode or 0x1a4))
    if made == nil then
      -- Another program made it first.
      if errno ~= sys.EEXIST or (flags & sys.O_EXCL) ~= 0 then return nil, why, errno end
      local again, again_why, again_errno = files:find(path)
      if again == nil then return nil, again_why, again_errno end
      there = again
    else
      there = made
    end
  elseif (flags & sys.O_CREAT) ~= 0 and (flags & sys.O_EXCL) ~= 0 then
    return nil, refused(sys.EEXIST)
  end
  if there.kind == "link" then return nil, refused(sys.ELOOP) end
  local how: MountedFiles.Opening = {
    reads = access ~= sys.O_WRONLY and names ~= true,
    writes = writes,
    appends = (flags & sys.O_APPEND) ~= 0,
    empties = (flags & sys.O_TRUNC) ~= 0 and writes and node ~= nil,
  }
  if there.kind == "dir" and (writes or (flags & sys.O_CREAT) ~= 0) then
    return nil, refused(sys.EISDIR)
  end
  local id, open_why, open_errno = files:open(there, how)
  if id == nil then return nil, open_why, open_errno end
  return attach({
    files = files,
    id = id,
    directory = there.kind == "dir",
    reads = how.reads,
    writes = writes,
    appends = how.appends,
    at = 0,
    users = 1,
    holder = { lock = -1 },
  })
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
  local node, why, errno = open.files:held(open.id)
  if node == nil then return nil, why, errno end
  local path = node.path
  if path == nil then return nil, refused(sys.ENOENT) end
  return if path == "/" then "/" .. name else path .. "/" .. name end
end

--- The time that a call gives, in nanoseconds; nil where it leaves the time as it is. One before 1677 or after 2262, which
--- they do not count, is the nearest that they do, as on a disk of macOS.
local function given_time(seconds: integer?, ns: integer?): integer?
  if ns ~= nil and (seconds == nil or ns < 0 or ns > 999999999) then
    error("nanoseconds must be 0 to 999999999 and require seconds", 3)
  end
  if seconds == nil then return nil end
  if seconds >= math.maxinteger // 1000000000 then return math.maxinteger end
  if seconds <= math.mininteger // 1000000000 + 1 then return math.mininteger end
  return seconds * 1000000000 + (ns or 0)
end

--- How many temporary files `open_temporary` named.
local temporaries = 0

local function moved(from: string, to: string, new: boolean): (true) | (false, string, integer)
  local old, why, errno = place(from, "name")
  if old == nil then return false, why, errno end
  local target, to_why, to_errno = place(to, "name")
  if target == nil then return false, to_why, to_errno end
  local files = old.files
  if files == nil and target.files == nil then
    if new then return real.rename_new(old.path, target.path) end
    return real.rename(old.path, target.path)
  end
  if files == nil or files ~= target.files then return false, refused(sys.EXDEV) end
  if old.dotted == nil and target.dotted ~= nil and new then return false, refused(sys.EEXIST) end
  if old.dotted ~= nil or target.dotted ~= nil then return false, refused(volume_files.EBUSY) end
  local node, there = old.node, target.node
  if node == nil then return false, refused(sys.ENOENT) end
  if there ~= nil and new then return false, refused(sys.EEXIST) end
  if node.kind ~= "dir" and (old.slashed or target.slashed) then
    return false, refused(sys.ENOTDIR)
  end
  return files:rename(old.path, target.path, new)
end

--- Does what [`Mounts.Mounted.rename_both`] says.
local function rename_both(from: string, to: string, with: string, with_to: string): (true) | (false, string, integer)
  local places: mut {Place} = {}
  for i, path in ipairs({ from, to, with, with_to }) do
    local at, why, errno = place(path, "name")
    if at == nil then return false, why, errno end
    places[i] = at
  end
  local old, new, other, other_new = places[1]!, places[2]!, places[3]!, places[4]!
  local files = old.files
  if files == nil or files.served ~= nil then return false, refused(sys.EXDEV) end
  for _, at in ipairs(places) do
    if at.files ~= files then return false, refused(sys.EXDEV) end
    if at.dotted ~= nil then return false, refused(volume_files.EBUSY) end
  end
  local node = old.node
  if node ~= nil and node.kind ~= "dir" and (old.slashed or new.slashed) then
    return false, refused(sys.ENOTDIR)
  end
  return files:rename(old.path, new.path, false, { from = other.path, to = other_new.path })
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

--- The files that have no links and hold `path`, its place in them, and the whole path; nil where the path must be
--- followed or refused by [`place`].
local function straight_to(path: string): (Files, string, string) | (nil)
  local whole = path
  if path:byte(1) ~= 47 then
    local current, _, _ = here()
    if current == nil then return nil end
    whole = current .. "/" .. path
  end
  local mount = mount_of(whole)
  if mount == nil or mount.files.open_path == nil then return nil end
  if not is_tidy(whole) or too_long(path) or path:find("\0", 1, true) ~= nil then return nil end
  return mount.files, within(mount, whole), whole
end

--- Opens `path` in `files` with the one call that asks the least of the program that serves them.
local function open_straight(files: Files, path: string, flags: integer): (integer) | (nil, string, integer)
  local access = flags & (sys.O_WRONLY | sys.O_RDWR)
  local writes = access ~= sys.O_RDONLY
  local how: MountedFiles.Opening = {
    reads = access ~= sys.O_WRONLY,
    writes = writes,
    appends = (flags & sys.O_APPEND) ~= 0,
    empties = (flags & sys.O_TRUNC) ~= 0 and writes,
  }
  if files.open_path == nil then error("volume_calls: files that have no open_path") end
  local id, is_dir, errno = files:open_path(path, how)
  if id == nil then return nil, is_dir, errno end
  local fd, why, attach_errno = attach({
    files = files, id = id, directory = is_dir, reads = how.reads, writes = writes, appends = how.appends, at = 0, users = 1,
    holder = { lock = -1 },
  })
  if fd == nil then return nil, why, attach_errno end
  return fd
end

local function calls_open(path: string, flags: integer, mode?: integer): (integer) | (nil, string, integer)
  local exclusive = (flags & sys.O_CREAT) ~= 0 and (flags & sys.O_EXCL) ~= 0
  local makes_directory = (flags & sys.O_CREAT) ~= 0 and path:sub(-1) == "/"
  if not exclusive then
    local direct, inner, _ = straight_to(path)
    if direct ~= nil then return open_straight(direct, inner, flags) end
  end
  local at, why, errno = place(path, if exclusive or makes_directory then "name" elseif (flags & sys.O_NOFOLLOW) ~= 0 then "keep" else "follow" end)
  if at == nil then return nil, why, errno end
  local files = at.files
  if files == nil then return real.open(at.path, flags, mode) end
  if makes_directory then
    return nil, refused(if exclusive and at.dotted ~= nil then sys.EEXIST else sys.EISDIR end)
  end
  return open_node(files, at.path, at.node, flags, mode)
end

local function calls_open_temporary(path: string, mode?: integer): (sys.TemporaryFile) | (nil, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files = at.files
  if files == nil then return real.open_temporary(at.path, mode) end
  while true do
    temporaries = temporaries + 1
    local ending = (".writing.%d.%d"):format(sys.getpid(), temporaries)
    -- One beside a name with no room for more takes the place of its last bytes.
    local dropped = if too_long(path .. ending) then math.min(#ending, #(path:match("[^/]*$") or "")) else 0 end
    local kept = -dropped - 1
    local made, make_why, make_errno = files:make_temporary(at.path:sub(1, kept) .. ending, masked(mode or 0x1a4))
    if made ~= nil then
      local fd, open_why, open_errno = open_node(files, at.path:sub(1, kept) .. ending, made, sys.O_RDWR, nil)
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
  local first = from or 1
  local bytes = if first == 1 and count == nil then data else data:sub(first, first - 1 + (count or #data)) end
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
  if base + offset < 0 then return nil, refused(sys.EINVAL) end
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
  local files = at.files
  if files == nil then return real.rmdir(at.path) end
  local dotted = at.dotted
  if dotted ~= nil then return false, refused(dotted) end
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
  local files = at.files
  if files == nil then
    return real.remove_tree(at.path)
  end
  if at.dotted ~= nil then return false, refused(sys.EINVAL) end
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
  local node, why, errno = open.files:held(open.id)
  if node == nil then return false, why, errno end
  local named = node.path
  if named == nil then return false, refused(sys.ENOENT) end
  if node.kind == "dir" then return open.files:rmdir(named) end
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
  return open.files:set(node.id, mode & 0xfff, nil)
end

local function calls_chmod(path: string, mode: integer): (true) | (false, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return false, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.chmod(at.path, mode) end
  if node == nil then return false, refused(sys.ENOENT) end
  return files:set(node.id, mode & 0xfff, nil)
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

local function calls_linked_names(path: string, skip?: {string: boolean}): (sys.LinkedNames) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.linked_names(at.path, skip) end
  if node == nil then return nil, refused(sys.ENOENT) end
  if node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
  local names, list_why, list_errno = files:list(at.path)
  if names == nil then return nil, list_why, list_errno end
  local dirs: mut {string} = {}
  for name, kind in pairs(names) do
    if kind == "dir" and (skip == nil or skip[name] ~= true) then dirs[#dirs + 1] = name end
  end
  return { dirs = dirs, files = {}, untold = 0 }
end

--- Adds the volumes in the directory `whole` to its `names`, whether the system has a directory of that name or not.
local function with_mounts(names: mut {string: sys.Kind}, whole: string): {string: sys.Kind}
  for _, mount in ipairs(mounts) do
    if parent(mount.directory) == whole then
      names[mount.directory:match("[^/]+$") or ""] = "dir"
    end
  end
  return names
end

local function calls_readdir(path: string): ({string: sys.Kind}) | (nil, string, integer)
  local names: mut {string: sys.Kind} = {}
  local direct, inner, whole = straight_to(path)
  if direct ~= nil then
    local listed, list_why, list_errno = direct:list(inner)
    if listed ~= nil then return with_mounts(listed, whole) end
    -- Below, a part of the path that is a file is told from one that is not there.
    if list_errno ~= sys.ENOENT then return nil, list_why, list_errno end
  end
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then
    local listed, list_why, list_errno = real.readdir(at.path)
    if listed == nil then return nil, list_why, list_errno end
    for name, kind in pairs(listed) do
      names[name] = kind
    end
  else
    if node == nil then return nil, refused(sys.ENOENT) end
    if node.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
    local listed, list_why, list_errno = files:list(at.path)
    if listed == nil then return nil, list_why, list_errno end
    names = listed
  end
  return with_mounts(names, at.whole)
end

local function calls_getcwd(): (string) | (nil, string, integer)
  if inside == nil then return real.getcwd() end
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
    outside = system_directory()
    return true
  end
  if node == nil then return false, refused(sys.ENOENT) end
  if node.kind ~= "dir" then return false, refused(sys.ENOTDIR) end
  local mount = mount_of(at.whole)
  if mount == nil then return false, refused(sys.ENOENT) end
  local id, open_why, open_errno = at.files:open(node, { reads = false, writes = false, appends = false, empties = false })
  if id == nil then return false, open_why, open_errno end
  enter({ mount = mount, id = id })
  return true
end

local function calls_realpath(path: string): (string) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  if at.files == nil then return real.realpath(at.path) end
  if at.node == nil then return nil, refused(sys.ENOENT) end
  return resolved(at.whole)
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
  return files:set(node.id, nil, given_time(mtime_s, mtime_ns))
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

local function calls_flock(fd: integer, how: string, timeout_ms?: integer): (true) | (false, string, integer)
  local open = opened[fd]
  if open == nil then return real.flock(fd, how, timeout_ms) end
  if open.files.served ~= nil then return false, refused(sys.EOPNOTSUPP) end
  local locks = open.files.locks
  if locks == nil then
    -- Nobody but this process has the volume, and it cannot let go of a lock while it waits for one.
    if open.files:lock(open.id, open.holder, how) then return true end
    return false, refused(sys.ETIMEDOUT)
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

--- Has `queue`, at `fd`, wake as `files` change.
local function hear(fd: integer, queue: Queue, files: Files): (true) | (nil, string, integer)
  -- What a snapshot holds never changes.
  if queue.heard[files] == true or files.snapshot ~= nil then return true end
  local log = files.log
  if log ~= nil then
    local id, why, errno = sys.watch_add(fd, log, true)
    if id == nil then
      -- Who watches would take ENOENT for a change of the path that is watched.
      if errno == sys.ENOENT or errno == sys.ENOTDIR then return nil, refused(volume_files.EIO) end
      return nil, why, errno
    end
    local those = queue.logs[id] or {}
    those[files] = true
    queue.logs[id] = those
  elseif files.told == nil then
    files.told = function()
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

local function calls_watch_add(fd: integer, path: string, whole: boolean): (integer) | (nil, string, integer)
  local at, why, errno = place(path, "keep")
  if at == nil then return nil, why, errno end
  local files, node = at.files, at.node
  if files == nil then return real.watch_add(fd, at.path, whole) end
  if node == nil then return nil, refused(sys.ENOENT) end
  local queue: Queue = queues[fd] or { watched = {}, last = WATCHED_FROM, logs = {}, heard = {}, woken = {}, asked = nil, came = {} }
  queues[fd] = queue
  -- Heard before the mark is taken, so that no change comes in between.
  local heard, hear_why, hear_errno = hear(fd, queue, files)
  if not heard then return nil, hear_why, hear_errno end
  local number: integer? = nil
  for id, one in pairs(queue.watched) do
    if one.files == files and one.id == node.id then number = id end
  end
  local before = if number ~= nil then queue.watched[number] else nil end
  if number ~= nil and (before!.whole or not whole) then return number end
  local marks, mark_why, mark_errno = files:marks({ [node.id] = whole })
  if marks == nil then return nil, mark_why, mark_errno end
  local mark = marks[node.id]!
  if mark.name == "" then return nil, refused(sys.ENOENT) end
  if number ~= nil then
    -- Its name stays the one that was told of.
    before!.whole, before!.mark = true, { name = before!.mark.name, state = mark.state }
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
  local asked = queue.asked
  if asked ~= nil and queue.heard[asked] == true then queue.woken[asked] = true end
  local at = 1
  while true do
    while at <= #ids do
      local id = math.abs(ids[at]!)
      for files in pairs(if id == 0 then queue.heard else queue.logs[id] or {} end) do
        queue.woken[files] = true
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

--- The file that SQLite closed last, where nothing was opened since. It closes a journal or a log and then deletes it by name,
--- which may by then be the name of another file.
local closed: {files: Files, id: integer, path: string}? = nil
--- The path by which SQLite opened each descriptor that it has.
local names: mut {integer: string} = {}

--- The file calls of SQLite, for a database that is a file of a volume.
local databases: Raw.FileCalls = {
  open = function(_: integer, flags: integer, _: integer, path: string): integer?
    local at, _, _ = place(path, "follow")
    if at == nil then return nil end
    local files = at.files
    if files == nil then return ELSEWHERE end
    -- A database is written in place, and a served file whole.
    if files.served ~= nil then return nil end
    local still = files.snapshot ~= nil
    if still and at.node == nil and (flags & SQLITE_MAKES) ~= 0 then return NOWHERE end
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
    local locks = open.files.locks
    if open.files.snapshot ~= nil then return "r" end
    return if locks == nil then "m" else "s" .. locks .. tostring(open.id) .. "-db" end
  end,
  close = function(fd: integer): boolean
    local open = opened[fd]
    if open ~= nil then local _ = open.files:lock_database(open.id, fd, 0) end
    local name = names[fd]
    closed = if open ~= nil and name ~= nil then { files = open.files, id = open.id, path = name } else nil end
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
    return if open.files.snapshot ~= nil or open.files:lock_database(open.id, fd, level) then 1 else 0 end
  end,
  reserved = function(fd: integer): integer?
    local open = opened[fd]
    if open == nil then return nil end
    for _, level in pairs(open.files.database_locks[open.id] or {}) do
      if level > 1 then return 1 end
    end
    return 0
  end,
  moved = function(fd: integer, _: integer, _: integer, path: string): integer?
    local open = opened[fd]
    if open == nil then return nil end
    local at, _, _ = place(path, "follow")
    local node = if at ~= nil then at.node else nil end
    return if at ~= nil and at.files == open.files and node ~= nil and node.id == open.id then 0 else 1 end
  end,
  delete = function(_: integer, _: integer, _: integer, path: string): integer?
    local at, _, _ = place(path, "follow")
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
    local at, _, errno = place(path, "follow")
    if at == nil then return if errno == sys.ENOENT then 0 else nil end end
    if at.files == nil then return ELSEWHERE end
    -- SQLite takes an empty journal for none.
    local node = at.node
    return if node ~= nil and (node.kind ~= "file" or node.size > 0) then 1 else 0 end
  end,
  path = function(_: integer, _: integer, _: integer, path: string): string?
    local at, _, _ = place(path, "follow")
    if at == nil then return nil end
    return if at.files == nil then "s" .. at.path else "v" .. at.whole end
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

local record VolumeCalls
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

--- Whether the directory `cwd`, or the current one where that is nil, is in a volume.
local function lies_within(cwd?: string): boolean
  if cwd == nil then return inside ~= nil end
  local at, _, _ = place(cwd, "follow")
  return at ~= nil and at.files ~= nil
end

--- Whether the files are ones that another program can open.
local function lasts(files: Files): boolean
  return files.source ~= nil or files.served ~= nil
end

local function handed(cwd?: string): Mounts.Handed
  local directory: string? = nil
  local system: string? = nil
  -- Whether the directory's volume is one that another program can open.
  local lasting = false
  if cwd ~= nil then
    local at, why, _ = place(cwd, "follow")
    -- The system may have another directory of that name beneath the volume.
    if at == nil then return { text = "", refused = why } end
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
    end
  elseif inside ~= nil then
    local current, _, _ = here()
    directory = current
    local at, _, _ = place(".", "follow")
    lasting = at ~= nil and at.files ~= nil and lasts(at.files!)
  end
  -- The directory is the volume's, and the system has another beneath its name, or none. A program that knows of no volume
  -- finds itself in one where nothing can be made, rather than in one that it was not to touch.
  if directory ~= nil then
    local empty, _, _ = real.stat("/dev/fd/.")
    system = if empty ~= nil then "/dev/fd" else "/" end
  end
  local fields: mut {string} = { if lasting then directory or "" else "" end }
  local keys: mut {string} = {}
  -- A mount at a name that leads through a link has two names, and is told once, by both.
  local linked: mut {string: boolean} = {}
  for _, mount in ipairs(mounts) do
    if mount.directory ~= mount.resolved then linked[mount.resolved] = true end
  end
  local ordered: mut {Mount} = {}
  for i, mount in ipairs(mounts) do
    ordered[i] = mount
  end
  table.sort(ordered, function(a: Mount, b: Mount): boolean return a.turn < b.turn end)
  for _, mount in ipairs(ordered) do
    if linked[mount.directory] == true then continue end
    local source, served = mount.files.source, mount.files.served
    if served ~= nil then
      fields[#fields + 1] = mount.directory
      fields[#fields + 1] = mount.resolved
      fields[#fields + 1] = served
      fields[#fields + 1] = ""
      fields[#fields + 1] = "served"
    end
    -- One in memory is this process's own.
    if source ~= nil then
      fields[#fields + 1] = mount.directory
      fields[#fields + 1] = mount.resolved
      fields[#fields + 1] = source
      fields[#fields + 1] = (if mount.files.snapshot ~= nil then tostring(mount.files.snapshot) else "" end)
      local key = mount.files.key
      fields[#fields + 1] = (if key ~= nil then "key" elseif mount.files.locked then "locked" else "" end)
      if key ~= nil then keys[#keys + 1] = key end
    end
  end
  return { text = Packed.pack(fields), cwd = system, keys = if #keys > 0 then table.concat(keys) else nil end }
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
  local put, put_why, put_errno = files:copy(node.id, to)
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

local function program(path: string, cwd?: string): (Mounts.Copied) | (nil, string, integer)
  local whole = if cwd ~= nil and path:byte(1) ~= 47 then cwd .. "/" .. path else path end
  local at, why_not, not_errno = place(whole, "follow")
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

--- Mounts `files` as the program that started this one had it: at the clean path `directory`, and at `direct`, the same
--- with no link on the way. Neither is looked up, as what leads there may have been that program's alone.
function VolumeCalls.adopt(files: Files, directory: string, direct: string)
  if #mounts == 0 then
    outside = system_directory()
    install()
  end
  turns = turns + 1
  mounts[#mounts + 1] = { directory = direct, resolved = direct, files = files, turn = turns }
  if directory ~= direct then
    mounts[#mounts + 1] = { directory = directory, resolved = direct, files = files, turn = turns }
  end
  table.sort(mounts, function(a: Mount, b: Mount): boolean return #a.directory > #b.directory end)
  Mounts.now = { holds = held, same = same, rest = rest, handed = handed, within = lies_within, program = program, rename_both = rename_both }
end

--- Makes the clean path `directory` the current directory as this program starts.
function VolumeCalls.begin_in(directory: string): (true) | (false, string, integer)
  local mount = mount_of(directory)
  if mount ~= nil then
    local files = mount.files
    if files.begin_in ~= nil then
      enter({ mount = mount, id = files:begin_in(within(mount, directory)) })
      return true
    end
  end
  return calls_chdir(directory)
end

--- Puts the root of `files` at `directory`, an absolute path whose parent is there, but where it `leads`: then no part of
--- the path need be there. It takes the place of a volume there that is locked, and of a directory of [`VolumeCalls.lead`].
function VolumeCalls.mount(files: Files, directory: string, leads?: boolean): (true) | (nil, string, integer)
  local clean = tidy(directory)
  if directory:byte(1) ~= 47 or clean == "/" then return nil, refused(sys.EINVAL) end
  local base = parent(clean)
  local there, why, errno = sys.stat(base)
  while there == nil and errno == sys.ENOENT and leads == true and base ~= "/" do
    base = parent(base)
    there, why, errno = sys.stat(base)
  end
  if there == nil then return nil, why, errno end
  if there.kind ~= "dir" then return nil, refused(sys.ENOTDIR) end
  local above, above_why, above_errno = sys.realpath(base)
  if above == nil then return nil, above_why, above_errno end
  local whole = (if above == "/" then "" else above end) .. "/" .. clean:sub(if base == "/" then 2 else #base + 2 end)
  local before = mounts
  local locked: Files? = nil
  for _, mount in ipairs(before) do
    if mount.directory == clean and mount.files.locked then locked = mount.files end
  end
  for _, mount in ipairs(before) do
    local here_too = mount.directory == clean or mount.resolved == clean or
      mount.directory == whole or mount.resolved == whole
    if here_too and mount.files ~= locked and not mount.files.placeholder then
      return nil, refused(volume_files.EBUSY)
    end
  end
  -- Who is in the one that goes is then in the new one.
  local entered = false
  for _, mount in ipairs(before) do
    if mount.directory == clean or mount.directory == whole then
      entered = entered or (inside ~= nil and inside!.mount.files == mount.files)
      local _ = VolumeCalls.unmount(mount.files, mount.directory)
    end
  end
  VolumeCalls.adopt(files, clean, whole)
  if entered then local _, _, _ = calls_chdir(whole) end
  return true
end

--- Has a directory at `path` and at each place above it. A new one is a volume that `empty` gives. Where the path is
--- `straight`, no part of it was a link for the program that mounted a volume beneath it, so one that the disk has is hidden.
local function lead_to(path: string, straight: boolean, empty: function(): Files)
  if path == "/" then return end
  local mount = mount_of(path)
  -- That is a directory, and to ask the program that serves it would be a wait.
  if mount ~= nil and mount.directory == path then return end
  if not straight then
    local st, _, _ = calls_stat(path)
    if st ~= nil and st.kind == "dir" then return end
  end
  -- One that is locked tells nothing of what it holds.
  if mount ~= nil and mount.files.locked then return end
  lead_to(parent(path), straight, empty)
  if straight then
    local st, _, _ = calls_lstat(path)
    if st ~= nil and st.kind == "dir" then return end
  end
  local files = empty()
  local mounted, _, _ = VolumeCalls.mount(files, path)
  -- What a link leads to may be a volume that was not at this name.
  if mounted == nil then VolumeCalls.adopt(files, path, path) end
end

--- Has a directory at each place above a mount where there is none: one that `empty` gives, which holds nothing but the way
--- to that mount.
function VolumeCalls.lead(empty: function(): Files)
  -- What is added is among the mounts at once.
  local given: mut {Mount} = {}
  for i, mount in ipairs(mounts) do
    given[i] = mount
  end
  for _, mount in ipairs(given) do
    lead_to(parent(mount.directory), mount.directory == mount.resolved, empty)
  end
end

--- Takes `files` from `directory`, or from every directory where that is nil. Its descriptors stay open.
function VolumeCalls.unmount(files: Files, directory?: string): boolean
  local clean = if directory ~= nil then tidy(directory) else nil end
  local at: string? = nil
  for _, mount in ipairs(mounts) do
    if mount.files == files and mount.directory == clean then at = mount.resolved end
  end
  local kept: mut {Mount} = {}
  for _, mount in ipairs(mounts) do
    if mount.files ~= files or (clean ~= nil and mount.resolved ~= at) then
      kept[#kept + 1] = mount
    end
  end
  local found = #kept < #mounts
  mounts = kept
  local at_present = inside
  if at_present ~= nil then
    local stays = false
    for _, mount in ipairs(mounts) do
      if mount == inside!.mount then stays = true end
    end
    if not stays then enter(nil) end
  end
  if #mounts == 0 and next(opened) == nil and next(queues) == nil then
    uninstall()
    Mounts.now = nil
  end
  return found
end

--- How many bytes one transaction of [`VolumeCalls.write_files`] writes before it ends, and what a file counts beside its own.
--- In a page the journal of a transaction needs free space on the disk.
local WRITTEN_AT_ONCE <const>, FILE_COUNTS <const> = 256 << 10, 1 << 10

--- Returns the place of `path`. Returns nil, why and EXDEV if it is not in `files`.
local function place_in(files: Files, path: string): (Place) | (nil, string, integer)
  local at, why, errno = place(path, "follow")
  if at == nil then return nil, why, errno end
  if at.files ~= files then return nil, refused(sys.EXDEV) end
  return at
end

--- Makes the directory `path` in `files`, and those above it. Returns why and an errno if it cannot.
local function make_directories(files: Files, path: string): (string, integer) | (nil)
  local at, why, errno = place_in(files, path)
  if at == nil then
    if errno ~= sys.ENOENT then return why, errno end
    local lost, lost_errno = make_directories(files, parent(path))
    if lost ~= nil then return lost, lost_errno end
    at, why, errno = place_in(files, path)
    if at == nil then return why, errno end
  end
  local node = at.node
  if node ~= nil then
    if node.kind ~= "dir" then return refused(sys.ENOTDIR) end
    return nil
  end
  local made, made_why, made_errno = files:make(at.path, "dir", masked(0x1ed))
  if made == nil then return made_why, made_errno end
  return nil
end

--- Writes `text` as the whole file `path` in `files`. Returns why and an errno if it cannot.
local function write_whole(files: Files, path: string, text: string): (string, integer) | (nil)
  local at, why, errno = place_in(files, path)
  if at == nil then return why, errno end
  local node = at.node
  if node == nil then
    local made, made_why, made_errno = files:make(at.path, "file", masked(0x1a4))
    if made == nil then return made_why, made_errno end
    node = made
  elseif node.kind == "dir" then
    return refused(sys.EISDIR)
  else
    -- A new file, as Fs.write makes one: a program that has the old one open keeps its bytes.
    local gone, gone_why, gone_errno = files:unlink(at.path)
    if not gone then return gone_why, gone_errno end
    local made, made_why, made_errno = files:make(at.path, "file", masked(0x1a4))
    if made == nil then return made_why, made_errno end
    node = made
  end
  if text == "" then return nil end
  local ends, write_why, write_errno = files:write(node!.id, 0, text)
  if ends == nil then return write_why, write_errno end
  return nil
end

--- Writes `texts` beneath `directory`, many in each transaction ([`Volume.write_files`]).
function VolumeCalls.write_files(directory: string, texts: {string: string}): (true) | (nil, Failure)
  local top, why, errno = place(directory, "follow")
  if top == nil then return nil, Failure.of_errno(errno, why, directory) end
  local files = top.files
  if files == nil or files.batch == nil then
    return nil, Failure.new("no volume is mounted here", directory)
  end
  local paths: mut {string} = {}
  for name in pairs(texts) do
    paths[#paths + 1] = name
  end
  table.sort(paths)
  local first = 1
  while first <= #paths do
    local last, path = first, directory
    -- Whether a link or a mount leads to files that are not in this transaction.
    local elsewhere = false
    local done, said, code = files:batch(function(): (string, integer) | (nil)
      local bytes = 0
      local made: mut {string: boolean} = {}
      while true do
        local name = paths[last]!
        local text = texts[name]!
        path = directory .. "/" .. name
        local above = parent(path)
        if made[above] ~= true then
          local lost, lost_errno = make_directories(files, above)
          elsewhere = lost_errno == sys.EXDEV
          if elsewhere then return nil end
          if lost ~= nil then return lost, lost_errno end
          made[above] = true
        end
        local lost, lost_errno = write_whole(files, path, text)
        elsewhere = lost_errno == sys.EXDEV
        if elsewhere then return nil end
        if lost ~= nil then return lost, lost_errno end
        bytes = bytes + #text + FILE_COUNTS
        if last == #paths or bytes >= WRITTEN_AT_ONCE then return nil end
        last = last + 1
      end
    end)
    if not done then return nil, Failure.of_errno(code, said, path) end
    if elsewhere then
      local there, there_why = Fs.mkdirs(parent(path))
      if not there then return nil, there_why end
      local wrote, wrote_why = Fs.write(path, texts[paths[last]!]!)
      if not wrote then return nil, wrote_why end
    end
    first = last + 1
  end
  return true
end

--- Ends every descriptor of `files`. The number stays taken until its holder closes it, so none is given out twice.
function VolumeCalls.close(files: Files)
  local open: mut {integer} = {}
  for fd, one in pairs(opened) do
    if one.files == files then open[#open + 1] = fd end
  end
  for _, fd in ipairs(open) do
    local one = opened[fd]
    opened[fd] = nil
    if one ~= nil then local _, _, _ = release(one) end
  end
  -- Who watches is told that they are gone.
  for fd, queue in pairs(queues) do
    local ended: mut {integer} = {}
    for number, one in pairs(queue.watched) do
      if one.files == files then ended[#ended + 1] = number end
    end
    if #ended == 0 and queue.heard[files] ~= true then continue end
    queue.heard[files], queue.woken[files] = nil, nil
    for _, number in ipairs(ended) do
      queue.watched[number] = nil
      queue.came[#queue.came + 1] = -number
    end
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
