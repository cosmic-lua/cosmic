--- Internal: the files that a program serves ([`cosmic.directory`]), as another program has them, for
--- [`./internal/cosmic/volume_calls.tl`].
---
--- Each question is a connection of its own to the program that serves: a request and a reply, each a length of 8 bytes and
--- as many bytes that [`Packed.pack`] made. The request is what to do, the path, the data, and then the names and values of
--- the variables that the server asked for. The reply is "ok" and what was asked for, or "no", why and an errno. After the
--- reply to "follow" the connection is the stream.
---
--- A file is read whole as it is opened, so that all its reads are of one moment, and written whole once its last
--- descriptor is closed.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local MountedFiles = require("internal.cosmic.mounted_files")
local type Net = require("cosmic.net")
local Packed = require("internal.cosmic.packed")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")
local Wasm = require("internal.cosmic.wasm")

local type Node = MountedFiles.Node

--- What to ask: "find" what is at a path, "list" a directory, "read", "write" or "append" to a file, "follow" a stream.
local enum Verb
  "find"
  "list"
  "read"
  "write"
  "append"
  "follow"
end

local EIO <const> = 5
local EXDEV <const> = 18

--- The bits of a mode that let anybody read, and write.
local READS <const>, WRITES <const> = 0x124, 0x92

local function refused(errno: integer): string, integer
  return sys.errno_message(errno), errno
end

--- A failure as [`cosmic.sys`] has one: the words count where the errno is 0.
local function broken(why: Failure): string, integer
  if why.kind == "cancelled" then return refused(sys.EINTR) end
  return why.message, why.errno
end

--- Whether a refused connect says only that the queue of the process `server` is full, as macOS has it. Elsewhere it says
--- that nobody listens.
local function is_busy(server: integer): boolean
  if Wasm.here or not require("cosmic.sandbox").on_macos() then return false end
  local alive, _, errno = sys.kill(server, 0)
  return alive or errno ~= sys.ESRCH
end

--- Connects to the process `server`, and waits while more programs ask than its queue holds.
local function connected(address: Net.Address, server: integer): (Net.Conn) | (nil, string, integer)
  -- Loaded at the first question: a program that starts another may never ask one.
  local Connects = require("cosmic.net")
  while true do
    local conn, why = Connects.connect(address)
    if conn ~= nil then return conn end
    if why.errno ~= sys.EAGAIN and (why.errno ~= sys.ECONNREFUSED or not is_busy(server)) then
      if why.kind == "cancelled" or why.errno == sys.EMFILE then return nil, broken(why) end
      return nil, "the program that serves these files has ended", 0
    end
    local slept, stopped = Clock.sleep(Clock.ms(10))
    if slept == nil then return nil, broken(stopped) end
  end
end

--- A new file that has no place among the served ones until a rename gives its bytes to one of them.
local record Draft
  path: string
  mode: integer
  mut text: string
end

--- An open file or directory.
local class Handle
  node: Node
  draft?: Draft
  reads: boolean
  --- Whether each write goes to the server at once, to be appended.
  live: boolean
  --- Why such a write was refused. The close fails too, as who wrote may not have looked: the pump of a program's output
  --- does not.
  mut lost?: {why: string, errno: integer}
  mut text: string
  --- What was written after `text`, not yet put with it.
  mut more: mut {string}
  mut size: integer
  --- Whether the server is still to have what was written.
  mut unsent: boolean
  mut users: integer

  function whole(self): string
    if #self.more > 0 then
      self.text = self.text .. table.concat(self.more)
      self.more = {}
    end
    return self.text
  end
end

--- A number for the file at `path`, the same in every program.
local function number_of(path: string): integer
  local number = 1
  for i = 1, #path do
    number = (number * 257 + path:byte(i)!) % 0x1fffffffffffff
  end
  return number
end

--- Writes one request or reply.
local function send(conn: Net.Conn, fields: {string}): (true) | (nil, Failure)
  local body = Packed.pack(fields)
  return conn:write(string.pack("<I8", #body) .. body)
end

--- Reads one.
local function receive(conn: Net.Conn): ({string}) | (nil, Failure)
  local head, why = Stream.read_exact(conn, 8)
  if head == nil then return nil, why end
  local size = string.unpack("<I8", head)
  if size == 0 then return {} end
  local body, body_why = Stream.read_exact(conn, size)
  if body == nil then return nil, body_why end
  return Packed.unpack(body)
end

local class ServedFiles is MountedFiles.Files
  --- The number every [`sys.Stat`] of a file here has as its device.
  device: integer
  address: Net.Address
  --- The process that serves.
  server: integer
  --- The variables whose values each question tells.
  variables: {string}
  --- What answers in the program that serves, which cannot wait for itself.
  answer?: function({string}): {string}
  drafts: mut {string: Draft}
  handles: mut {integer: Handle}
  mut last: integer

  function request(self, verb: Verb, path: string, data: string): {string}
    local fields: mut {string} = { verb, path, data }
    for _, name in ipairs(self.variables) do
      fields[#fields + 1] = name
      fields[#fields + 1] = Env.get(name) or ""
    end
    return fields
  end

  --- Asks on a new connection: the reply, and the connection.
  function asked(self, request: {string}): ({string}, Net.Conn) | (nil, string, integer)
    local conn, why, errno = connected(self.address, self.server)
    if conn == nil then return nil, why, errno end
    local reply: {string}? = nil
    local sent, trouble = send(conn, request)
    -- A server that refuses may not read it all.
    local got, unread = receive(conn)
    if got ~= nil then reply = got end
    if reply == nil or reply[1] == nil then
      local _, _ = conn:close()
      local cause = if sent == nil then trouble else unread end
      if cause ~= nil and cause.kind == "cancelled" then return nil, broken(cause) end
      return nil, "the program that serves these files gave no answer", 0
    end
    return reply, conn
  end

  --- What the server says, without the "ok". A change goes there from a cancelled task too, as one to a disk does.
  function ask(self, verb: Verb, path: string, data?: string): ({string}) | (nil, string, integer)
    local request = self:request(verb, path, data or "")
    local reply: {string} = {}
    local answer = self.answer
    if answer ~= nil then
      reply = answer(request)
    else
      local why, number = "", 0
      local function exchange()
        local got, conn, errno = self:asked(request)
        if got == nil then
          why, number = conn, errno
          return
        end
        local _, _ = conn:close()
        reply = got
      end
      local parks = Waits.parks
      if (verb == "write" or verb == "append") and parks ~= nil and parks() then
        Poll.shielded(exchange)
      else
        exchange()
      end
      if #reply == 0 then return nil, why, number end
    end
    if reply[1] == "ok" then return table.move(reply, 2, #reply, 1, {}) end
    return nil, reply[2] or "refused", math.tointeger(tonumber(reply[3])) or EIO
  end

  function find(self, path: string): (Node) | (nil, string, integer)
    local at = (assert(sys.clock_gettime(sys.CLOCK_REALTIME)))
    local draft = self.drafts[path]
    if draft ~= nil then
      return { id = number_of(path), path = path, kind = "file", mode = draft.mode, size = #draft.text, modified = at, changed = at, target = "" }
    end
    local said, why, errno = self:ask("find", path)
    if said == nil then return nil, why, errno end
    local kind = said[1]
    return {
      id = number_of(path),
      path = path,
      kind = if kind == "dir" then "dir" elseif kind == "fifo" then "fifo" else "file" end,
      mode = math.tointeger(tonumber(said[2])) or 0,
      size = 0,
      modified = at,
      changed = at,
      target = "",
      live = said[3] == "live",
    }
  end

  function held(self, id: integer): (Node) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.ENOENT) end
    return { ...handle.node, size = handle.size }
  end

  function stat(self, node: Node): sys.Stat
    local kind_bits = if node.kind == "dir" then 0x4000 elseif node.kind == "fifo" then 0x1000 else 0x8000 end
    local seconds, ns = node.modified // 1000000000, node.modified % 1000000000
    return {
      size = node.size,
      mode = kind_bits | node.mode,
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
    local said, why, errno = self:ask("list", path)
    if said == nil then return nil, why, errno end
    local names: mut {string: sys.Kind} = {}
    for i = 1, #said - 1, 2 do
      local name, kind = said[i]!, said[i + 1]
      names[name] = if kind == "dir" then "dir" elseif kind == "fifo" then "fifo" else "file" end
    end
    return names
  end

  function make(self, path: string, kind: sys.Kind, _: integer, _?: string): (Node) | (nil, string, integer)
    local there, why, errno = self:find(path)
    if there ~= nil then return nil, refused(sys.EEXIST) end
    if errno ~= sys.ENOENT then return nil, why, errno end
    -- The server says which files there are.
    return nil, refused(if kind == "file" then sys.ENOENT else sys.EPERM end)
  end

  function make_temporary(self, path: string, mode: integer): (Node) | (nil, string, integer)
    if self.drafts[path] ~= nil then return nil, refused(sys.EEXIST) end
    self.drafts[path] = { path = path, mode = mode, text = "" }
    return self:find(path)
  end

  function open(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    local path = node.path or "/"
    local draft = self.drafts[path]
    local text = if draft ~= nil then draft.text else "" end
    local live = false
    if node.kind == "file" and draft == nil then
      if (how.reads and (node.mode & READS) == 0) or (how.writes and (node.mode & WRITES) == 0) then
        return nil, refused(sys.EACCES)
      end
      live = node.live == true and how.writes and how.appends and not how.empties
      if not how.empties and (node.mode & READS) ~= 0 and (how.reads or (how.writes and not live)) then
        local said, why, errno = self:ask("read", path)
        if said == nil then return nil, why, errno end
        text = said[1] or ""
      end
    end
    if how.empties then text = "" end
    self.last = self.last + 1
    self.handles[self.last] = {
      node = node,
      draft = draft,
      reads = how.reads,
      live = live,
      lost = nil,
      text = text,
      more = {},
      size = #text,
      unsent = how.empties and how.writes,
      users = 0,
    }
    return self.last
  end

  function connect(self, node: Node, how: MountedFiles.Opening): (integer) | (nil, string, integer)
    if how.writes then return nil, refused(sys.EACCES) end
    if self.answer ~= nil and how.waits then
      return nil, "this program serves the stream, and cannot stand still to read it: open it with sys.O_NONBLOCK", 0
    end
    local reply, conn, errno = self:asked(self:request("follow", node.path or "/", ""))
    if reply == nil then return nil, conn, errno end
    if reply[1] ~= "ok" then
      local _, _ = conn:close()
      return nil, reply[2] or "refused", math.tointeger(tonumber(reply[3])) or EIO
    end
    -- The descriptor alone goes on, as one of a named pipe would: its reads wait, but in a page, where none does.
    local fd, why, dup_errno = sys.dup(conn.fd)
    local _, _ = conn:close()
    if fd == nil then return nil, why, dup_errno end
    if how.waits and not Wasm.here then
      local set, set_why, set_errno = sys.set_nonblocking(fd, false)
      if not set then
        local _, _ = sys.close(fd)
        return nil, set_why, set_errno
      end
    end
    return fd
  end

  function settle(self, id: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil or not handle.unsent then return true end
    handle.unsent = false
    local draft = handle.draft
    if draft ~= nil then
      draft.text = handle:whole()
      return true
    end
    local said, why, errno = self:ask("write", handle.node.path or "/", handle:whole())
    if said == nil then return false, why, errno end
    return true
  end

  function count(self, id: integer, by: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return true end
    handle.users = handle.users + by
    if handle.users > 0 then return true end
    local done, why, errno = self:settle(id)
    self.handles[id] = nil
    if not done then return false, why, errno end
    local lost = handle.lost
    if lost ~= nil then return false, lost.why, lost.errno end
    return true
  end

  function read(self, id: integer, at: integer, count: integer): (string) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    return handle:whole():sub(at + 1, at + count)
  end

  function copy(self, _: integer, _: integer): (true) | (nil, string, integer)
    -- No file here is a program.
    return nil, refused(sys.EACCES)
  end

  function write(self, id: integer, at: integer?, data: string): (integer) | (nil, string, integer)
    local handle = self.handles[id]
    if handle == nil then return nil, refused(sys.EBADF) end
    if handle.live then
      local said, why, errno = self:ask("append", handle.node.path or "/", data)
      if said == nil then
        handle.lost = { why = why, errno = errno }
        return nil, why, errno
      end
      if handle.reads then handle.more[#handle.more + 1] = data end
      handle.size = handle.size + #data
      return handle.size
    end
    local start = at or handle.size
    handle.unsent = true
    if start == handle.size then
      handle.more[#handle.more + 1] = data
      handle.size = start + #data
      return handle.size
    end
    local text = handle:whole()
    handle.text = text:sub(1, start) .. ("\0"):rep(start - #text) .. data .. text:sub(start + #data + 1)
    handle.size = #handle.text
    return start + #data
  end

  function resize(self, id: integer, size: integer): (true) | (false, string, integer)
    local handle = self.handles[id]
    if handle == nil then return false, refused(sys.EBADF) end
    if handle.live then return false, refused(sys.EINVAL) end
    local text = handle:whole()
    handle.text = text:sub(1, size) .. ("\0"):rep(size - #text)
    handle.size = size
    handle.unsent = true
    return true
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
    return false, refused(sys.EPERM)
  end

  function remove_tree(self, path: string): (true) | (false, string, integer)
    local done, why, errno = self:unlink(path)
    if not done and errno ~= sys.ENOENT then return false, why, errno end
    return true
  end

  --- Gives the bytes of a new file to the one at `to`. No other file has another name; EXDEV, as between two file systems.
  function rename(self, from: string, to: string, _: boolean, _?: MountedFiles.Move): (true) | (false, string, integer)
    local draft = self.drafts[from]
    if draft == nil then return false, refused(EXDEV) end
    local said, why, errno = self:ask("write", to, draft.text)
    if said == nil then return false, why, errno end
    self.drafts[from] = nil
    return true
  end

  function set(self, id: integer, _: integer?, _: integer?): (true) | (false, string, integer)
    -- The mode of a new file goes with its name.
    local handle = self.handles[id]
    if handle ~= nil and handle.draft ~= nil then return true end
    return false, refused(sys.EPERM)
  end

  function lock(self, _: integer, _: MountedFiles.Holder, _: string): boolean
    return false
  end

  function lock_database(self, _: integer, _: integer, _: integer): boolean
    return false
  end
end

local record Module
  type ServedFiles = ServedFiles
  send: function(conn: Net.Conn, fields: {string}): (true) | (nil, Failure)
  receive: function(conn: Net.Conn): ({string}) | (nil, Failure)
end

Module.send = send
Module.receive = receive

--- The files that the process `server` serves at `address`, which is told the values of `variables`. `answer` is for that program
--- itself.
function Module.new(address: Net.Address, server: integer, variables: {string}, answer?: function({string}): {string}): ServedFiles
  local named = if address.kind == "unix" then address.path or "" else tostring(address.port or 0) end
  local served = Packed.pack({ address.kind, named, Packed.pack(variables), tostring(server) })
  return {
    address = address,
    server = server,
    variables = variables,
    answer = answer,
    served = served,
    device = (3 << 60) | number_of(served),
    locks = nil,
    log = nil,
    source = nil,
    snapshot = nil,
    key = nil,
    locked = false,
    placeholder = false,
    told = nil,
    database_locks = {},
    drafts = {},
    handles = {},
    last = 0,
  }
end

--- The files that `served` of another process's names.
function Module.at(served: string): ServedFiles
  local fields = Packed.unpack(served)
  local address: Net.Address = if fields[1] == "unix" then { kind = "unix", path = fields[2] }
    else { kind = "tcp", host = "127.0.0.1", port = math.tointeger(tonumber(fields[2])) or 0 } end
  return Module.new(address, math.tointeger(tonumber(fields[4])) or 0, Packed.unpack(fields[3] or ""))
end

return Module
