--- Internal: the files of a disk that another program serves at a socket (doc/guides/disk.md), for
--- [`./internal/cosmic/volume_calls.tl`]. [`./internal/cosmic/disk_server.tl`] is the other end.
---
--- Each process has one session with the server, made at its first question. A question waits for its answer and lets
--- nothing else run meanwhile, as a call of a volume does: so SQLite can ask from within its own calls. Where the server
--- goes, a question fails, and the next one connects again; what the session had open is gone.

local Env = require("cosmic.env")
local MountedFiles = require("internal.cosmic.mounted_files")
local Net = require("cosmic.net")
local Packed = require("internal.cosmic.packed")
local disk_wire = require("internal.cosmic.disk_wire")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

local type Node = MountedFiles.Node
local type Files = MountedFiles.Files
local type Holder = MountedFiles.Holder

--- An errno that cosmic.sys does not name, the same on Linux and macOS.
local EIO <const> = 5

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- Why a question has no answer.
local GONE <const> = "the program that serves these files has ended"

--- Waits until `fd` can be read, or written where `out`.
local function wait(fd: integer, out: boolean): boolean
  local ready, _, errno = sys.poll({ fd }, { if out then sys.POLLOUT else sys.POLLIN end }, -1)
  return ready ~= nil or errno == sys.EINTR
end

--- Writes all of `data` to `fd`.
local function put(fd: integer, data: string): boolean
  local at = 1
  while at <= #data do
    local wrote, _, errno = sys.write(fd, data, at)
    if wrote ~= nil then
      at = at + wrote
    elseif errno == sys.EAGAIN then
      if not wait(fd, true) then return false end
    elseif errno ~= sys.EINTR then
      return false
    end
  end
  return true
end

--- Reads `count` bytes from `fd`, or nil at its end.
local function take(fd: integer, count: integer): string?
  local parts: mut {string} = {}
  local left = count
  while left > 0 do
    local got, _, errno = sys.read(fd, math.min(left, 1 << 20))
    if got == "" then return nil end
    if got ~= nil then
      parts[#parts + 1] = got
      left = left - #got
    elseif errno == sys.EAGAIN then
      if not wait(fd, false) then return nil end
    elseif errno ~= sys.EINTR then
      return nil
    end
  end
  return table.concat(parts)
end

--- Sends `request`, the first message of a new connection `fd`, and takes its reply. Closes `fd` if it is refused.
local function begin(fd: integer, request: {string}): (true) | (false, string, integer)
  local reply: {string}? = nil
  if put(fd, disk_wire.frame(request)) then
    local head = take(fd, 8)
    local size = if head ~= nil then disk_wire.size(head) else nil end
    local body = if size ~= nil and size > 0 then take(fd, size) else nil end
    if body ~= nil then reply = Packed.unpack(body) end
  end
  if reply ~= nil and reply[2] == "ok" then return true end
  local _, _ = sys.close(fd)
  if reply == nil then return false, GONE, 0 end
  return false, reply[3] or "refused", disk_wire.errno_of(reply[4])
end

--- The address in `served`, as [`remote_files.served`] made it.
local function address_of(served: string): Net.Address
  local fields = Packed.unpack(served)
  if fields[1] == "tcp" then
    return Net.tcp("127.0.0.1", math.tointeger(tonumber(fields[2] or "")) or 0)
  end
  return Net.unix(fields[2] or "")
end

--- A number for the files at `served`, the same in every program.
local function device_of(served: string): integer
  local number = 1
  for i = 1, #served do
    number = (number * 257 + served:byte(i)!) % 0x1fffffffffffff
  end
  return (3 << 60) | number
end

local class RemoteFiles is Files
  device: integer
  address: Net.Address
  --- The session: its descriptor and the process that made it.
  mut fd: integer
  mut pid: integer
  mut tag: integer
  --- A number for each holder of a lock, which the server knows it by.
  holders: mut {Holder: integer}
  mut last_holder: integer
  --- The variables whose values the server wants, as its hello said.
  mut variables: mut {string}

  function close_session(self)
    if self.fd >= 0 and self.pid == sys.getpid() then local _, _ = sys.close(self.fd) end
    self.fd, self.pid = -1, 0
  end

  --- One exchange on the session's descriptor: the reply, without its tag.
  function trade(self, fields: {string}): {string}?
    self.tag = self.tag + 1
    local tag = tostring(self.tag)
    local sent: mut {string} = { tag }
    for _, field in ipairs(fields) do
      sent[#sent + 1] = field
    end
    if not put(self.fd, disk_wire.frame(sent)) then return nil end
    local head = take(self.fd, 8)
    local size = if head ~= nil then disk_wire.size(head) else nil end
    if size == nil then return nil end
    local body = if size > 0 then take(self.fd, size) else "" end
    if body == nil then return nil end
    local reply = Packed.unpack(body)
    if reply[1] ~= tag then return nil end
    return table.move(reply, 2, #reply, 1, {})
  end

  --- The descriptor of a new connection, which waits for each read and write.
  function dial(self): (integer) | (nil, string, integer)
    local conn, why = Net.connect(self.address)
    if conn == nil then
      if why.kind == "cancelled" then return nil, refused(sys.EINTR) end
      return nil, GONE, 0
    end
    local fd, dup_why, dup_errno = sys.dup(conn.fd)
    local _, _ = conn:close()
    if fd == nil then return nil, dup_why, dup_errno end
    if not Wasm.here then local _, _, _ = sys.set_nonblocking(fd, false) end
    return fd
  end

  --- Makes the session of this process, where there is none.
  function session(self): (true) | (nil, string, integer)
    if self.fd >= 0 and self.pid == sys.getpid() then return true end
    self.fd, self.pid = -1, 0
    local fd, why, errno = self:dial()
    if fd == nil then return nil, why, errno end
    -- Another question of this process made one while this one waited for its connection.
    if self.fd >= 0 then
      local _, _ = sys.close(fd)
      return true
    end
    self.fd, self.pid = fd, sys.getpid()
    local hello = self:trade({ "hello", disk_wire.VERSION })
    if hello == nil or hello[1] ~= "ok" then
      self:close_session()
      return nil, if hello ~= nil then hello[2] or GONE else GONE end, 0
    end
    self.whole = hello[3] == "whole"
    self.variables = {}
    for i = 4, #hello do
      self.variables[#self.variables + 1] = hello[i]!
    end
    if #self.variables > 0 then
      local env: mut {string} = { "env" }
      for _, name in ipairs(self.variables) do
        env[#env + 1] = name
        env[#env + 1] = Env.get(name) or ""
      end
      local told = self:trade(env)
      if told == nil or told[1] ~= "ok" then
        self:close_session()
        return nil, GONE, 0
      end
    end
    return true
  end

  --- What the server says, without the "ok".
  function ask(self, ...: string): ({string}) | (nil, string, integer)
    local made, why, errno = self:session()
    if made == nil then return nil, why, errno end
    local reply = self:trade({ ... })
    if reply == nil then
      self:close_session()
      return nil, GONE, 0
    end
    if reply[1] == "ok" then return table.move(reply, 2, #reply, 1, {}) end
    return nil, reply[2] or "refused", disk_wire.errno_of(reply[3])
  end

  function done(self, ...: string): (true) | (false, string, integer)
    local said, why, errno = self:ask(...)
    if said == nil then return false, why, errno end
    return true
  end

  function node(self, ...: string): (Node) | (nil, string, integer)
    local said, why, errno = self:ask(...)
    if said == nil then return nil, why, errno end
    return disk_wire.node(said, 1)
  end

  function find(self, path: string): (Node) | (nil, string, integer)
    return self:node("find", path)
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    return self:node("held", tostring(id))
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then 0x4000 elseif node.kind == "fifo" then 0x1000
      elseif node.kind == "link" then 0xa000 else 0x8000 end
    local modified, changed = node.modified, node.changed
    return {
      size = node.size,
      mode = kind_bits | node.mode,
      kind = node.kind,
      mtime = modified // 1000000000,
      mtime_ns = modified % 1000000000,
      atime = modified // 1000000000,
      atime_ns = modified % 1000000000,
      ctime = changed // 1000000000,
      ctime_ns = changed % 1000000000,
      ino = node.id,
      dev = self.device,
      nlink = if node.path == nil then 0 else 1 end,
      uid = sys.geteuid(),
      gid = sys.getegid(),
    }
  end

  function list(self, path: string): (mut {string: sys.Kind}) | (nil, string, integer)
    local said, why, errno = self:ask("list", path)
    if said == nil then return nil, why, errno end
    local names: mut {string: sys.Kind} = {}
    for i = 1, #said - 1, 2 do
      names[said[i]!] = disk_wire.kind(said[i + 1])
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, mode: integer, target?: string): (Node) | (nil, string, integer)
    return self:node("make", path, kind, tostring(mode), target or "")
  end

  function make_temporary(self, path: string, mode: integer): (Node) | (nil, string, integer)
    return self:node("temp", path, tostring(mode))
  end

  function open(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    local said, why, errno = self:ask("open", node.path or "/", disk_wire.opening(how))
    if said == nil then return nil, why, errno end
    return disk_wire.integer(said[1])
  end

  function connect(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    if how.writes then return nil, refused(sys.EACCES) end
    local fd, why, errno = self:dial()
    if fd == nil then return nil, why, errno end
    local request: mut {string} = { "0", "attach", node.path or "/", disk_wire.opening(how) }
    -- The session says which variables the server wants.
    local _, _, _ = self:session()
    for _, name in ipairs(self.variables) do
      request[#request + 1] = name
      request[#request + 1] = Env.get(name) or ""
    end
    local begun, why_not, errno_not = begin(fd, request)
    if not begun then return nil, why_not, errno_not end
    -- The descriptor alone goes on, as one of a named pipe would: its reads wait, unless it was opened not to.
    if not how.waits then local _, _, _ = sys.set_nonblocking(fd, true) end
    return fd
  end

  function changes(self): (integer) | (nil, string, integer)
    local fd, why, errno = self:dial()
    if fd == nil then return nil, why, errno end
    local begun, why_not, errno_not = begin(fd, { "0", "watch" })
    if not begun then return nil, why_not, errno_not end
    local _, _, _ = sys.set_nonblocking(fd, true)
    return fd
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    return self:done("count", tostring(id), tostring(by))
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    return self:done("settle", tostring(id))
  end

  function unlink(self, path: string): (true) | (false, string, integer)
    return self:done("unlink", path)
  end

  function rmdir(self, path: string): (true) | (false, string, integer)
    return self:done("rmdir", path)
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    return self:done("rmtree", path)
  end

  function rename(self, from: string, to: string, new: boolean, also?: MountedFiles.Move): (true) | (false, string, integer)
    local fresh = if new then "new" else "" end
    if also ~= nil then return self:done("rename", from, to, fresh, also.from, also.to) end
    return self:done("rename", from, to, fresh)
  end

  function set(self, id: integer, mode: integer?, modified: integer?): (true) | (false, string, integer)
    return self:done("set", tostring(id), if mode ~= nil then tostring(mode) else "" end,
      if modified ~= nil then tostring(modified) else "" end)
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local parts: mut {string} = {}
    local from, left = at, count
    while left > 0 do
      local said, why, errno = self:ask("read", tostring(id), tostring(from), tostring(math.min(left, disk_wire.PIECE)))
      if said == nil then return nil, why, errno end
      local got = said[1] or ""
      parts[#parts + 1] = got
      if got == "" then break end
      from, left = from + #got, left - #got
    end
    return table.concat(parts)
  end

  function copy(self, id: integer, to: integer): (true) | (nil, string, integer)
    local at = 0
    while true do
      local got, why, errno = self:read(id, at, disk_wire.PIECE)
      if got == nil then return nil, why, errno end
      if got == "" then return true end
      if not put(to, got) then return nil, refused(EIO) end
      at = at + #got
    end
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local ends = at or -1
    local from = 1
    repeat
      local piece = data:sub(from, from + disk_wire.PIECE - 1)
      local where = if at ~= nil then tostring(at + from - 1) else "" end
      local said, why, errno = self:ask("write", tostring(id), where, piece)
      if said == nil then return nil, why, errno end
      ends = disk_wire.integer(said[1])
      from = from + #piece
    until from > #data
    return ends
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    return self:done("resize", tostring(id), tostring(size))
  end

  function marks(self, ids: {integer: boolean}): ({integer: MountedFiles.Mark}) | (nil, string, integer)
    local asked: mut {string} = { "marks" }
    for id, whole in pairs(ids) do
      asked[#asked + 1] = tostring(id)
      asked[#asked + 1] = if whole then "1" else "0" end
    end
    local said, why, errno = self:ask(table.unpack(asked))
    if said == nil then return nil, why, errno end
    local marks: mut {integer: MountedFiles.Mark} = {}
    for i = 1, #said - 2, 3 do
      marks[disk_wire.integer(said[i])] = { name = said[i + 1]!, state = said[i + 2]! }
    end
    return marks
  end

  function lock(self, id: integer, owner: Holder, how: string): boolean
    local number = self.holders[owner]
    if number == nil then
      if how == "unlock" then return true end
      self.last_holder = self.last_holder + 1
      number = self.last_holder
      self.holders[owner] = number
    end
    local said, _, _ = self:ask("lock", tostring(id), tostring(number), how)
    return said ~= nil and said[1] == "1"
  end

  function lock_database(self, id: integer, fd: integer, level: integer): boolean
    local said, _, _ = self:ask("dblock", tostring(id), tostring(fd), tostring(level))
    return said ~= nil and said[1] == "1"
  end

  --- Whether a session holds a lock of SQLite above SHARED on the database `id`.
  function reserved(self, id: integer): boolean
    local said, _, _ = self:ask("reserved", tostring(id))
    return said ~= nil and said[1] == "1"
  end
end

local record remote_files
  type RemoteFiles = RemoteFiles
  device_of: function(served: string): integer
end

--- What names the disk at `address` for another process: [`remote_files.at`] takes it.
function remote_files.served(address: Net.Address): string
  if address.kind == "tcp" then return Packed.pack({ "tcp", tostring(address.port or 0) }) end
  return Packed.pack({ "unix", address.path or "" })
end

--- The files of the disk that `served` names.
function remote_files.at(served: string): RemoteFiles
  local holders: mut {Holder: integer} = setmetatable({}, { __mode = "k" })
  return {
    device = device_of(served), address = address_of(served), fd = -1, pid = 0, tag = 0, holders = holders,
    last_holder = 0, variables = {}, whole = false, served = served, locks = nil, log = nil, source = nil, snapshot = nil, key = nil,
    locked = false, placeholder = false, database_locks = {}, told = nil,
  }
end

remote_files.device_of = device_of

return remote_files
