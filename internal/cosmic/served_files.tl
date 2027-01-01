--- Internal: the files that a program serves ([`cosmic.directory`]), for [`./internal/cosmic/volume_calls.tl`]: in that
--- program its functions answer, and in the programs that it starts a connection to it does
--- ([`./internal/cosmic/ninep_client.tl`]).

local disk_files = require("internal.cosmic.disk_files")
local FileTree = require("internal.cosmic.file_tree")
local MountedFiles = require("internal.cosmic.mounted_files")
local type Net = require("cosmic.net")
local ninep_client = require("internal.cosmic.ninep_client")
local Packed = require("internal.cosmic.packed")
local service_tree = require("internal.cosmic.service_tree")
local sys = require("cosmic.sys")

local type Node = MountedFiles.Node
local type Opening = MountedFiles.Opening

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- A new file that has no place among the served ones until a rename gives its bytes to one of them. It is open as any
--- other is, but nobody else sees it.
local class Draft is FileTree.Open
  is_dir: boolean
  mode: integer
  bytes: FileTree.Bytes

  function look(self): (FileTree.Look) | (nil, string, integer)
    return { kind = "file", mode = self.mode, size = self.bytes.size, steady = true }
  end

  function read(self, at: integer, count: integer): (string) | (nil, string, integer)
    return self.bytes:read(at, count)
  end

  function write(self, at: integer, data: string): (true) | (false, string, integer)
    return self.bytes:write(at, data)
  end

  function resize(self, size: integer): (true) | (false, string, integer)
    return self.bytes:resize(size)
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, _: boolean): (true) | (false, string, integer)
    return true
  end
end

--- The directory that a program starts in, as the program that started this one had it.
local class Start is FileTree.Open
  is_dir: boolean

  function look(self): (FileTree.Look) | (nil, string, integer)
    return { kind = "dir", mode = 0x16d, size = 0, steady = false }
  end

  function read(self, _: integer, _: integer): (string) | (nil, string, integer)
    return nil, refused(sys.EISDIR)
  end

  function write(self, _: integer, _: string): (true) | (false, string, integer)
    return false, refused(sys.EISDIR)
  end

  function resize(self, _: integer): (true) | (false, string, integer)
    return false, refused(sys.EISDIR)
  end

  function sync(self): (true) | (false, string, integer)
    return true
  end

  function close(self, _: boolean): (true) | (false, string, integer)
    return true
  end
end

--- An open file, and what a path had to say of it.
local record Handle
  path: string
  open: FileTree.Open
  reads: boolean
  mut users: integer
  --- Why a write was refused. The close fails too, as who wrote may not have looked: the pump of a program's output does
  --- not.
  mut lost?: {why: string, errno: integer}
end

local class ServedFiles is MountedFiles.Files
  --- The number every [`sys.Stat`] of a file here has as its device.
  device: integer
  tree: FileTree.Tree
  drafts: mut {string: Draft}
  handles: mut {integer: Handle}
  mut last: integer
  --- Whether the directory closes, before the programs closed its files.
  mut ended: boolean

  function node_of(self, path: string, look: FileTree.Look): Node
    local now = look.modified or (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
    return {
      id = FileTree.number_of(path), path = path, kind = look.kind, mode = look.mode, size = look.size, modified = now,
      changed = now, target = look.target or "",
    }
  end

  function find(self, path: string): (Node) | (nil, string, integer, boolean?)
    local draft = self.drafts[path]
    local look, why, errno, in_dir: FileTree.Look?, string?, integer?, boolean? = nil, nil, nil, nil
    if draft ~= nil then
      look, why, errno = draft:look()
    else
      look, why, errno, in_dir = self.tree:look(path)
    end
    if look == nil then return nil, why!, errno!, in_dir end
    return self:node_of(path, look)
  end

  --- What is at `path`, which was made.
  function found(self, path: string): (Node) | (nil, string, integer)
    local node, why, errno = self:find(path)
    if node == nil then return nil, why, errno end
    return node
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.ENOENT) end
    local look, why, errno = handle.open:look()
    if look == nil then return nil, why, errno end
    return self:node_of(handle.path, look)
  end

  function stat(self, node: Node): sys.Stat
    local seconds, ns = node.modified // 1000000000, node.modified % 1000000000
    return {
      size = node.size,
      mode = (if node.kind == "dir" then 0x4000 elseif node.kind == "link" then 0xa000 else 0x8000 end) | node.mode,
      kind = node.kind,
      mtime = seconds,
      mtime_ns = ns,
      atime = seconds,
      atime_ns = ns,
      ctime = seconds,
      ctime_ns = ns,
      ino = node.id,
      dev = self.device,
      nlink = 1,
      uid = sys.geteuid(),
      gid = sys.getegid(),
    }
  end

  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local found, why, errno = self.tree:list(path)
    if found == nil then return nil, why, errno end
    local names: mut {string: sys.Kind} = {}
    for name, kind in pairs(found) do
      names[name] = kind
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, _: integer, _?: string): (Node) | (nil, string, integer)
    -- The server says which files there are, and who makes one has just asked.
    if kind == "file" then return nil, refused(sys.ENOENT) end
    local there, why, errno = self:find(path)
    if there ~= nil then return nil, refused(sys.EEXIST) end
    if errno ~= sys.ENOENT then return nil, why, errno end
    if kind ~= "dir" then return nil, refused(sys.EPERM) end
    local made, make_why, make_errno = self.tree:make(path)
    if not made then return nil, make_why, make_errno end
    return self:found(path)
  end

  function make_temporary(self, path: string, mode: integer): (Node) | (nil, string, integer)
    if self.drafts[path] ~= nil then return nil, refused(sys.EEXIST) end
    self.drafts[path] = { is_dir = false, mode = mode, bytes = FileTree.bytes(""), set = nil, where = nil, locks = nil }
    return self:found(path)
  end

  function open(self, node: Node, how: Opening): (integer) | (nil, string, integer)
    local id, why, errno = self:open_path(node.path or "/", how)
    if id == nil then return nil, why, errno end
    return id
  end

  function open_path(self, path: string, how: Opening, _?: integer): (integer, boolean) | (nil, string, integer)
    local open: FileTree.Open? = self.drafts[path]
    if open == nil then
      local opened, why, errno = self.tree:open(path, how)
      if opened == nil then return nil, why, errno end
      open = opened
    end
    self.last = self.last + 1
    self.handles[self.last] = { path = path, open = open, reads = how.reads, users = 0, lost = nil }
    return self.last, open.is_dir
  end

  function begin_in(self, path: string): integer
    local start: Start = { is_dir = true, set = nil, where = nil, locks = nil }
    self.last = self.last + 1
    self.handles[self.last] = { path = path, open = start, reads = false, users = 0, lost = nil }
    return self.last
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return true end
    return handle.open:sync()
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return true end
    handle.users = handle.users + by
    if handle.users > 0 then return true end
    self.handles[id] = nil
    local lost = handle.lost
    local done, why, errno = handle.open:close(lost == nil and not self.ended)
    if not done then return false, why, errno end
    if lost ~= nil then return false, lost.why, lost.errno end
    return true
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    return handle.open:read(at, count)
  end

  function copy(self, _: Node, _: integer): (true) | (nil, string, integer)
    -- No file here is a program.
    return nil, refused(sys.EACCES)
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    local draft = self.drafts[handle.path]
    local start = at or (if draft ~= nil and handle.open == draft then draft.bytes.size else 0 end)
    local done, why, errno = handle.open:write(start, data)
    if not done then
      handle.lost = { why = why, errno = errno }
      return nil, why, errno
    end
    if at == nil and handle.reads then
      -- The next read goes on from the end. The write is done, even if a cancel ends this question.
      local look, _, _ = handle.open:look()
      if look ~= nil and look.steady then return look.size end
    end
    return start + #data
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return false, refused(sys.EBADF) end
    return handle.open:resize(size)
  end

  function marks(self, _: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function unlink(self, path: string): (true) | (false, string, integer)
    if self.drafts[path] ~= nil then
      self.drafts[path] = nil
      return true
    end
    return self:rmdir(path)
  end

  function rmdir(self, path: string): (true) | (false, string, integer)
    local there, why, errno = self:find(path)
    if there == nil then return false, why, errno end
    return self.tree:remove(path)
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    local done, why, errno = self:unlink(path)
    if not done and errno ~= sys.ENOENT then return false, why, errno end
    return true
  end

  --- Gives the bytes of a new file to the one at `to`. Any other file goes there itself, if the server lets it.
  function rename(self, from: string, to: string, _: boolean): (true) | (false, string, integer)
    local draft = self.drafts[from]
    if draft == nil then return self.tree:rename(from, to) end
    local done, why, errno: boolean, string?, integer? = false, nil, nil
    -- The file is emptied by the open, so a cancel must not come between that and the close.
    ninep_client.wholly(function()
      local open, open_why, open_errno = self.tree:open(to, { reads = false, writes = true, appends = false, empties = true })
      if open == nil then
        why, errno = open_why, open_errno
        return
      end
      local text = draft.bytes:whole()
      local wrote, write_why, write_errno: boolean, string?, integer? = true, nil, nil
      if text ~= "" then wrote, write_why, write_errno = open:write(0, text) end
      done, why, errno = open:close(wrote)
      if not wrote then done, why, errno = false, write_why, write_errno end
    end)
    if not done then return false, why!, errno! end
    self.drafts[from] = nil
    return true
  end

  function set(self, id: integer, mode: integer?, _: integer?, _?: string): (true) | (false, string, integer)
    -- The mode of a new file goes with its name.
    local handle = self.handles[id]
    if handle ~= nil and handle.open == self.drafts[handle.path] then return true end
    -- `touch` makes a file by its name. Every time is now.
    if mode == nil and self.served == nil then return true end
    return false, refused(sys.EPERM)
  end

  function number_of(self, id: integer): integer
    return id
  end

  function lock(self, _: integer, _: MountedFiles.Holder, _: string): (boolean) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function lock_database(self, _: integer, _: integer, _: integer): (boolean) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function lock_log(self, _: integer, _: integer, _: integer, _: boolean): (boolean) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end

  function reserved(self, _: integer): (boolean) | (nil, string, integer)
    return nil, refused(sys.EOPNOTSUPP)
  end
end

local record Module
  type ServedFiles = ServedFiles
end

--- The files of `tree`, which the text `served` names for another process. `here` says that this process serves them.
local function made(tree: FileTree.Tree, served: string?, here: boolean): ServedFiles
  return {
    tree = tree,
    served = served,
    here = here, beside = "", steady = nil,
    takes_locks = false,
    device = (3 << 60) | FileTree.number_of(served or ""),
    whole = nil, store = nil, locks = nil,
    log = nil,
    source = nil,
    snapshot = nil,
    key = nil,
    locked = false,
    placeholder = false,
    told = {},
    listen = nil,
    drafts = {},
    handles = {},
    ended = false,
    where = nil,
    last = 0,
  }
end

--- What [`ServedFiles`] has as `served` for the process `server` at `address`.
local function named(address: Net.Address | string, server: integer, part?: string): string
  local kind, place, port = "url", "", 0
  if address is string then
    place = address
  else
    kind, place, port = address.kind, address.path or address.host or "", address.port or 0
  end
  return Packed.pack({ kind, place, tostring(port), tostring(server), part or "" })
end

--- Returns the address and the process that the first four of `fields` name.
local function address_of(fields: {string}): (Net.Address | string, integer)
  local address: Net.Address | string = if fields[1] == "url" then fields[2]!
    elseif fields[1] == "unix" then { kind = "unix", path = fields[2] }
    else { kind = "tcp", host = fields[2], port = math.tointeger(tonumber(fields[3])) or 0 } end
  return address, math.tointeger(tonumber(fields[4])) or 0
end

--- What names the disk that the process `server` serves at `address`, for other processes. `beside` is as
--- [`MountedFiles.Files`] has it. The first word was "disk" for programs that knew only the server's locks: one of those finds
--- no files here, and cannot write a database while others read it.
function Module.of_disk(address: Net.Address, server: integer, beside: string): string
  return Packed.pack({ "volume", named(address, server), beside })
end

--- The files of `tree`, which this process, whose number is `server`, serves at `address` to others.
function Module.new(tree: FileTree.Tree, address: Net.Address, server: integer): ServedFiles
  return made(tree, named(address, server), true)
end

--- The files of `tree`, which this process keeps to itself: no program that it starts has them.
function Module.own(tree: FileTree.Tree): ServedFiles
  return made(tree, nil, true)
end

--- The files of all services whose sockets are in `folder`, each in a directory with the name of its service.
function Module.services(folder: string): ServedFiles
  return made(service_tree.new(folder), Packed.pack({ "services", folder }), false)
end

--- The files that another process serves at `address`: the process `server`, 0 for one that is not known, or the
--- `part` of them, "" for the whole. An address that is a string is a URL ([`./internal/cosmic/ninep_address.tl`]).
function Module.away(address: Net.Address | string, server: integer, part?: string): ServedFiles
  return made(ninep_client.new(address, server, part), named(address, server, part), false)
end

--- The files that `served` of another process's names.
function Module.at(served: string): MountedFiles.Files
  local fields = Packed.unpack(served)
  if fields[1] == "services" then return Module.services(fields[2]!) end
  if fields[1] == "volume" then
    local address, server = address_of(Packed.unpack(fields[2]!))
    return disk_files.new(ninep_client.disk(address, server), served, fields[3] or "")
  end
  local address, server = address_of(fields)
  return Module.away(address, server, fields[5])
end

return Module
