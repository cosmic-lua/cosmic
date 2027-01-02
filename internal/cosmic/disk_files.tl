--- Internal: the files of a disk that another program serves ([`FileTree.Disk`]), for
--- [`./internal/cosmic/volume_calls.tl`]. They do all that a volume's own files do
--- ([`./internal/cosmic/volume_files.tl`]). Nothing of a file is kept here: others change it too. The server keeps the
--- locks, and tells of changes. A disk can have files of a service among its own, such as those that a program of [`cosmic.fs.srv`] has
--- mounted.

local drafts = require("internal.cosmic.drafts")
local FileTree = require("internal.cosmic.file_tree")
local MountedFiles = require("internal.cosmic.mounted_files")
local Socket = require("internal.cosmic.socket")
local ninep_client = require("internal.cosmic.ninep_client")
local sys = require("cosmic.sys")

local type Node = MountedFiles.Node
local type Opening = MountedFiles.Opening

--- The maximum number of bytes in the target of a link, as [`./internal/cosmic/volume_files.tl`] has it.
local LONGEST <const> = 4095

--- How much of a program is read at once to start it.
local CHUNK <const> = 1 << 20

--- The most that is read of a database before it is asked for.
local AHEAD <const> = 1 << 18

--- Its number is the same on each system that cosmic runs on.
local EBUSY <const> = 16

local READS <const>: Opening = { reads = true, writes = false, appends = false, empties = false }

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- An open file.
local record Handle
  --- Its path as it was opened, or as the directory that this program starts in was last found.
  mut path: string
  --- nil for the directory that this program starts in until something asks for it, as a start does not wait, and again
  --- once its connection is lost.
  mut open?: FileTree.Open
  --- Whether it is the directory that this program starts in, which outlives a connection.
  starts: boolean
  reads: boolean
  mut users: integer
  --- Whether it has a lock, and the level of SQLite's.
  mut locked: boolean
  mut level: integer
  --- Which locks of its write-ahead log it has, as bits.
  mut log_locks: integer
  --- Whether nobody else changes the bytes of a database that are read now, by a lock of SQLite's.
  mut steady: boolean
  --- What was read of a database last, and where it begins. It is right for as long as the file is steady; "" if it is not.
  mut ahead: string
  mut ahead_at: integer
  --- Whether what was written is only a part.
  mut cut: boolean
end

local function node_of(path: string, look: FileTree.Look): Node
  local modified = look.modified or 0
  return {
    id = look.id or FileTree.number_of(path), path = if look.nameless == true then nil else path end, kind = look.kind, mode = look.mode,
    size = look.size, modified = modified, changed = look.changed or modified, target = look.target or "",
    on_disk = look.on_disk == true,
  }
end

--- Whether `handle` can be opened again after `errno`, as its connection is lost. It then has nothing open.
local function lost(handle: Handle, errno: integer): boolean
  if not handle.starts or (errno ~= sys.ECONNRESET and errno ~= sys.ECONNREFUSED) then
    return false
  end
  handle.open = nil
  return true
end

local class DiskFiles is MountedFiles.Files
  --- The number every [`sys.Stat`] of a file here has as its device.
  device: integer
  disk: FileTree.Disk
  --- The open files. Their numbers are below 0, and so differ from those of the files themselves.
  handles: mut {integer: Handle}
  mut last: integer
  --- The new files in a directory of a service, by path.
  drafts: mut {string: drafts.Draft}

  function find(self, path: string): (Node) | (nil, string, integer, boolean?)
    local draft = self.drafts[path]
    if draft ~= nil then
      local its, draft_why, draft_errno = draft:look()
      if its == nil then return nil, draft_why, draft_errno, nil end
      return node_of(path, its)
    end
    local look, why, errno, in_dir = self.disk:look(path)
    if look ~= nil then return node_of(path, look) end
    -- Nothing has a path through a link. Who asks then follows it.
    if errno == sys.ELOOP then return nil, sys.errno_message(sys.ENOENT), sys.ENOENT, nil end
    return nil, why, errno, in_dir
  end

  function is_file(self): boolean
    return ninep_client.is_file(self.disk)
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.ENOENT) end
    local open, open_why, open_errno = self:reached(id, handle)
    if open == nil then return nil, open_why, open_errno end
    local look, why, errno = open:look()
    if look == nil then
      if lost(handle, errno) then return self:held(id) end
      return nil, why, errno
    end
    return node_of(handle.path, look)
  end

  function where(self, id: integer): (string) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.ENOENT) end
    local open, open_why, open_errno = self:reached(id, handle)
    if open == nil then return nil, open_why, open_errno end
    if open.where == nil then return handle.path end
    local path, why, errno = open:where()
    if path == nil then
      if lost(handle, errno) then return self:where(id) end
      return nil, why, errno
    end
    if handle.starts then handle.path = path end
    return path
  end

  --- What is open at `handle`, which this opens if it is the directory that this program starts in.
  function reached(self, id: integer, handle: Handle): (FileTree.Open) | (nil, string, integer)
    if handle.open ~= nil then return handle.open! end
    local start, why, errno = self.disk:open(handle.path, READS)
    if start == nil then return nil, why, errno end
    -- Another task can have opened or left it meanwhile.
    local other = handle.open
    if other ~= nil or self.handles[id] ~= handle then
      local _, _ = start:close(true)
      if other == nil then return nil, refused(sys.ENOENT) end
      return other
    end
    handle.open = start
    return start
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then 0x4000 elseif node.kind == "link" then 0xa000 else 0x8000 end
    local modified, modified_ns = node.modified // 1000000000, node.modified % 1000000000
    return {
      size = node.size, mode = kind_bits | node.mode, kind = node.kind, mtime = modified, mtime_ns = modified_ns,
      atime = modified, atime_ns = modified_ns, ctime = node.changed // 1000000000, ctime_ns = node.changed % 1000000000,
      ino = node.id, dev = self.device, nlink = if node.path == nil then 0 else 1 end, uid = sys.geteuid(), gid = sys.getegid(),
    }
  end

  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local found, why, errno = self.disk:list(path)
    if found == nil then return nil, why, errno end
    local names: mut {string: sys.Kind} = {}
    for name, kind in pairs(found) do
      names[name] = kind
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
    if path == "/" then return nil, refused(sys.EEXIST) end
    local done, why, errno: boolean, string?, integer? = true, nil, nil
    if kind == "dir" then
      done, why, errno = self.disk:make_directory(path, mode)
    else
      if #(target or "") > LONGEST then return nil, refused(Socket.ENAMETOOLONG) end
      done, why, errno = self.disk:link(path, target or "")
    end
    if not done then return nil, why!, errno! end
    local node, find_why, find_errno = self:find(path)
    if node == nil then return nil, find_why, find_errno end
    return node
  end

  function open_new(self, path: string, how: Opening, mode: integer, draft: boolean): (integer) | (nil, string, integer)
    if path == "/" or self.drafts[path] ~= nil then return nil, refused(sys.EEXIST) end
    local open, why, errno = self.disk:create(path, how, mode, true)
    if open ~= nil then return self:hold(path, open, how.reads) end
    -- A service says which files there are. If the directory itself is not there, the rename tells that.
    if (errno ~= sys.ENOENT and errno ~= sys.EOPNOTSUPP) or not draft then
      return nil, why, errno
    end
    local held = drafts.new(mode)
    self.drafts[path] = held
    return self:hold(path, held, how.reads)
  end

  --- Counts `open`, the file at `path`, as a new open file.
  function hold(self, path: string, open: FileTree.Open?, reads: boolean): integer
    self.last = self.last - 1
    self.handles[self.last] = { path = path, open = open, starts = open == nil, reads = reads, users = 0, locked = false, level = 0, log_locks = 0, steady = false, ahead = "", ahead_at = 0, cut = false }
    return self.last
  end

  function open(self, node: Node, how: Opening): (integer) | (nil, string, integer)
    local id, why, errno = self:open_path(node.path or "/", how)
    if id == nil then return nil, why, errno end
    return id
  end

  function open_path(self, path: string, how: Opening, makes?: integer): (integer, boolean) | (nil, string, integer)
    local open, why, errno: FileTree.Open?, string?, integer? = nil, nil, nil
    if makes ~= nil and path == "/" then return nil, refused(sys.EISDIR) end
    if self.drafts[path] ~= nil then
      open = self.drafts[path]
    elseif makes ~= nil then
      open, why, errno = self.disk:create(path, how, makes, false)
      -- A service makes no file, but one that it has can be written.
      if open == nil and errno == sys.EOPNOTSUPP then
        open, why, errno = self.disk:open(path, how)
      end
    else
      open, why, errno = self.disk:open(path, how)
    end
    if open == nil then return nil, why!, errno! end
    return self:hold(path, open, how.reads), open.is_dir
  end

  function whole(self, path: string, most: integer): (string) | (nil, string, integer)
    if self.disk.whole == nil then return nil, refused(sys.EOPNOTSUPP) end
    return self.disk:whole(path, most)
  end

  function store(self, path: string, mode: integer, data: string, kept: boolean): (true) | (false, string, integer)
    if path == "/" then return false, refused(sys.EISDIR) end
    return self.disk:store(path, mode, data, kept)
  end

  function begin_in(self, path: string): integer
    return self:hold(path, nil, false)
  end

  function given(self, id: integer): FileTree.Open?
    local handle = self.handles[id]
    return if handle ~= nil then handle.open else nil end
  end

  function cut(self, id: integer)
    local handle = self.handles[id]
    if handle ~= nil then handle.cut = true end
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil or handle.open == nil then return true end
    return handle.open!:sync()
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return true end
    handle.users = handle.users + by
    if handle.users > 0 then return true end
    self.handles[id] = nil
    if handle.open == nil then return true end
    return handle.open!:close(not handle.cut)
  end

  --- The open file `id`, to read or change it.
  function opened(self, id: integer): (FileTree.Open) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil or handle.open == nil then return nil, refused(sys.EBADF) end
    return handle.open!
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local open, why, errno = self:opened(id)
    if open == nil then return nil, why, errno end
    local handle = self.handles[id]!
    if not handle.steady then return open:read(at, count) end
    local from, ends = at - handle.ahead_at, handle.ahead_at + #handle.ahead
    if from >= 0 and at + count <= ends then return handle.ahead:sub(from + 1, from + count) end
    -- Who reads on from where the last read ended gets twice as much as that, so that a long scan takes few waits.
    local more = if at == ends then math.min(2 * #handle.ahead, AHEAD) else 0 end
    local data, read_why, read_errno = open:read(at, math.max(count, more))
    if data == nil then return nil, read_why, read_errno end
    handle.ahead, handle.ahead_at = data, at
    return if #data <= count then data else data:sub(1, count) end
  end

  function copy(self, node: Node, to: integer): (true) | (nil, string, integer)
    local open, why, errno = self.disk:open(node.path or "/", READS)
    if open == nil then return nil, why, errno end
    local at = 0
    while true do
      local data, read_why, read_errno = open:read(at, CHUNK)
      local written = 0
      while data ~= nil and written < #data do
        local count, write_why, write_errno = sys.write(to, data, written + 1)
        if count == nil then
          data, read_why, read_errno = nil, write_why, write_errno
        else
          written = written + count
        end
      end
      if data == nil or data == "" then
        local _, _ = open:close(true)
        if data == nil then return nil, read_why!, read_errno! end
        return true
      end
      at = at + #data
    end
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local open, why, errno = self:opened(id)
    if open == nil then return nil, why, errno end
    local reads = self.handles[id]!.reads
    self.handles[id]!.ahead = ""
    local done, write_why, write_errno = open:write(at or 0, data)
    if not done then return nil, write_why, write_errno end
    if at == nil and reads then
      -- The next read goes on from the end. The write is done, even if a cancel ends this question.
      local look, _, _ = open:look()
      if look ~= nil then return look.size end
    end
    return (at or 0) + #data
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    local open, why, errno = self:opened(id)
    if open == nil then return false, why, errno end
    self.handles[id]!.ahead = ""
    return open:resize(size)
  end

  function marks(self, ids: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    return self.disk:marks(ids)
  end

  function listen(self): (FileTree.News) | (nil, string, integer)
    if self.disk.listen == nil then return nil, refused(sys.EOPNOTSUPP) end
    return self.disk:listen()
  end

  function unlink(self, path: string): (true) | (false, string, integer)
    if path == "/" then return false, refused(sys.EISDIR) end
    if self.drafts[path] ~= nil then
      self.drafts[path] = nil
      return true
    end
    return self.disk:take_away(path, "file")
  end

  function rmdir(self, path: string): (true) | (false, string, integer)
    if path == "/" then return false, refused(EBUSY) end
    return self.disk:take_away(path, "dir")
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    if path == "/" then return false, refused(EBUSY) end
    local done, why, errno = self.disk:take_away(path, "tree")
    if done or errno == sys.ENOENT then return true end
    return false, why, errno
  end

  function rename(self, from: string, to: string, new: boolean): (true) | (false, string, integer)
    if from == "/" or to == "/" then return false, refused(EBUSY) end
    local draft = self.drafts[from]
    if draft ~= nil then
      local given, give_why, give_errno = drafts.give(draft, self.disk, to)
      if not given then return false, give_why, give_errno end
      self.drafts[from] = nil
      return true
    end
    if new then return self.disk:rename_new(from, to) end
    local done, why, errno = self.disk:rename(from, to)
    if not done then return false, why, errno end
    return true
  end

  function set(self, id: integer, mode: integer?, modified: integer?, path?: string): (true) | (false, string, integer)
    if path ~= nil then return self.disk:set(path, mode, modified) end
    local open, why, errno = self:opened(id)
    if open == nil then return false, why, errno end
    -- The mode of a new file goes with its name.
    if open == self.drafts[self.handles[id]!.path] then return true end
    if open.set == nil then return false, refused(sys.EPERM) end
    return open:set(mode, modified)
  end

  function number_of(self, id: integer): integer
    local handle = self.handles[id]
    local open = if handle ~= nil then handle.open else nil end
    return if open ~= nil and open.locks ~= nil then open.locks!.number else id end
  end

  --- The locks of the open file `id`.
  function locks_of(self, id: integer): (FileTree.Lockable) | (nil, string, integer)
    local open, why, errno = self:opened(id)
    if open == nil then return nil, why, errno end
    local locks = open.locks
    if locks == nil then return nil, refused(sys.EOPNOTSUPP) end
    return locks
  end

  --- Each open file has one lock there, whatever `owner` is: the descriptors that share it share the lock.
  function lock(self, id: integer, _: MountedFiles.Holder, how: string): (boolean) | (nil, string, integer)
    local handle = self.handles[id]
    if how == "unlock" and (handle == nil or not handle.locked) then return true end
    local locks, why, errno = self:locks_of(id)
    if locks == nil then return nil, why, errno end
    local got, lock_why, lock_errno = locks:lock(how)
    if got == nil then return nil, lock_why, lock_errno end
    if got then handle!.locked = how ~= "unlock" end
    return got
  end

  function lock_database(self, id: integer, _: integer, level: integer): (boolean) | (nil, string, integer)
    local handle = self.handles[id]
    if level == 0 and (handle == nil or handle.level == 0) then return true end
    local locks, why, errno = self:locks_of(id)
    if locks == nil then return nil, why, errno end
    local got, lock_why, lock_errno = locks:lock_database(level)
    if got == nil then return nil, lock_why, lock_errno end
    if got then
      handle!.level = level
    elseif level > 1 then
      -- The server can have put this one before those who come to read, until it goes to another level.
      handle!.level = math.max(handle!.level, 1)
    end
    if self.beside == "" then self:steady(id, level > 0) end
    return got
  end

  function steady(self, id: integer, steady: boolean)
    local handle = self.handles[id]
    if handle == nil then return end
    handle.steady = steady
    handle.ahead = ""
  end

  function lock_log(self, id: integer, _: integer, part: integer, takes: boolean): (boolean) | (nil, string, integer)
    local handle = self.handles[id]
    local bit = 1 << part
    if not takes and (handle == nil or (handle.log_locks & bit) == 0) then return true end
    local locks, why, errno = self:locks_of(id)
    if locks == nil then return nil, why, errno end
    local got, lock_why, lock_errno = locks:lock_log(part, takes)
    if got == nil then return nil, lock_why, lock_errno end
    if got then
      handle!.log_locks = if takes then handle!.log_locks | bit else handle!.log_locks & ~bit end
    end
    return got
  end

  function reserved(self, id: integer): (boolean) | (nil, string, integer)
    local locks, why, errno = self:locks_of(id)
    if locks == nil then return nil, why, errno end
    return locks:reserved()
  end
end

local record disk_files
end

--- Returns the files of `disk`, which the text `served` names for another process. `here` says that functions of this process
--- answer for them. `beside` is as [`MountedFiles.Files`] has it.
function disk_files.new(disk: FileTree.Disk, served: string, here: boolean, beside: string): MountedFiles.Files
  local made: DiskFiles = {
    disk = disk, served = served, here = here, takes_locks = true, device = (3 << 60) | FileTree.number_of(served), locks = nil,
    log = nil, beside = beside, source = nil, snapshot = nil, key = nil, locked = false, placeholder = false, told = {},
    handles = {}, last = 0, drafts = {},
  }
  return made
end

return disk_files
