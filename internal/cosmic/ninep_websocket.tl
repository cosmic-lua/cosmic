--- Internal: 9P over a WebSocket, for [`./internal/cosmic/ninep_client.tl`] and [`./internal/cosmic/ninep_server.tl`].
--- Each end sends the bytes of its messages in binary WebSocket messages. How the bytes are cut into those has no meaning.

local Clock = require("cosmic.clock")
local Connection = require("internal.cosmic.connection")
local Defer = require("cosmic.defer")
local type Failure = require("cosmic.failure")
local ninep = require("internal.cosmic.ninep")
local type ninep_server = require("internal.cosmic.ninep_server")
local Poll = require("cosmic.poll")
local type Server = require("cosmic.http.server")
local WebSocket = require("cosmic.http.websocket")

--- The most bytes that one WebSocket message has when it is sent, and when a server receives it. Each message has its own
--- time to go out, so on a slow connection small ones do not run out of it. Another program can send longer ones.
local PIECE <const>, MOST <const> = 1 << 16, 1 << 24

--- How long a connection to a server, and one write, may take if nothing else is asked for.
local WITHIN <const> = Clock.seconds(30)

--- How often a server sends a ping, or twice in its `timeout_ns` if that is more often. Some networks drop a connection
--- that is silent for a minute or more.
local BEAT <const> = Clock.seconds(20)

local function send(socket: WebSocket.Socket, data: string): (true) | (nil, Failure)
  for at = 1, #data, PIECE do
    local ok, why = socket:send(data:sub(at, at + PIECE - 1), "binary")
    if ok == nil then return nil, why end
  end
  return true
end

--- The bytes of a WebSocket.
local class Bytes is ninep_server.Both
  socket: WebSocket.Socket

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while true do
      local got, why = self.socket:receive()
      if got == nil then return nil, why end
      if got.kind == "close" then return false end
      if got.data ~= "" then return got.data end
    end
  end

  function write(self, data: string): (true) | (nil, Failure)
    return send(self.socket, data)
  end

  --- Closes the connection at once. A close frame would have to wait.
  function close(self): (true) | (nil, Failure)
    return self:abort()
  end

  function abort(self): (true) | (nil, Failure)
    return self.socket.conn:abort()
  end
end

--- What a frame that a server sends begins with (RFC 6455 5.2).
local BINARY <const>, CLOSE <const>, PING <const> = 0x2, 0x8, 0x9

--- A client's end. It takes the bytes out of the frames itself: the task that reads may be killed, or may not wait, and
--- [`WebSocket.Socket.receive`] waits for its turn and writes.
local class Client is ninep.Wire
  socket: WebSocket.Socket
  fd: integer
  carried: boolean
  --- Bytes that came and are not taken apart yet.
  mut rest: string
  --- How many bytes of the current frame are still to come.
  mut left: integer
  mut ended: boolean

  --- Returns the bytes of files in `rest`, "" if there are none.
  function unwrapped(self): string
    local rest, at = self.rest, 1
    local found: mut {string} = {}
    while not self.ended do
      if self.left > 0 then
        local piece = rest:sub(at, at + self.left - 1)
        if piece == "" then break end
        found[#found + 1] = piece
        at, self.left = at + #piece, self.left - #piece
        continue
      end
      if #rest < at + 1 then break end
      local first, size = rest:byte(at, at + 1)
      local opcode = first! & 0x0F
      local length = size!
      -- The server masks nothing, and no extension was agreed on.
      if (first! & 0x70) ~= 0 or length > 127 or (opcode > BINARY and opcode < CLOSE) then
        self.ended = true
        break
      end
      local head = if length == 127 then 10 elseif length == 126 then 4 else 2 end
      if #rest < at + head - 1 then break end
      if length == 126 then
        length = string.unpack(">I2", rest, at + 2)
      elseif length == 127 then
        length = string.unpack(">i8", rest, at + 2)
      end
      if opcode < CLOSE then
        at, self.left = at + head, length
        self.ended = length < 0
      else
        if #rest < at + head + length - 1 then break end
        -- The next message that goes out answers a ping.
        if opcode == PING then
          self.socket.unanswered = rest:sub(at + head, at + head + length - 1)
        end
        self.ended = opcode == CLOSE
        at = at + head + length
      end
    end
    self.rest = rest:sub(at)
    return table.concat(found)
  end

  --- Returns bytes that have come, "" if there are none yet, or false at the end.
  function take(self): string | false
    while true do
      local found = self:unwrapped()
      if found ~= "" then return found end
      if self.ended then return false end
      local data = Connection.take(self.socket.conn)
      if data == false or data == "" then return data end
      self.rest = self.rest .. data
    end
  end

  function write(self, data: string): (true) | (nil, Failure)
    return send(self.socket, data)
  end

  --- Closes the connection at once. A close frame would have to wait.
  function close(self)
    local _, _ = self.socket.conn:abort()
  end
end

local record ninep_websocket
  type Client = Client
end

--- Returns the client's end of `socket` if it has a descriptor and no message in `socket` is compressed or came in part.
--- Returns nil otherwise: then [`ninep_websocket.bytes`] reads it.
function ninep_websocket.client(socket: WebSocket.Socket): Client?
  local fd = Connection.descriptor(socket.conn)
  if fd == nil or not socket.client or socket.codec ~= nil or socket.kind ~= nil then return nil end
  local rest = socket.buf:sub(socket.at) .. table.concat(socket.more)
  return { socket = socket, fd = fd, carried = false, rest = rest, left = 0, ended = false }
end

--- Returns the bytes of `socket`, read by [`WebSocket.Socket.receive`].
function ninep_websocket.bytes(socket: WebSocket.Socket): ninep_server.Both
  local bytes: Bytes = { socket = socket, skip = nil }
  return bytes
end

--- Connects to `url`, a `ws://` or `wss://` URL. In a web page the browser does this ([`Pages.connect`]).
function ninep_websocket.connect(url: string): (Client) | (nil, Failure)
  -- The files that this connection is for can be those of `/net`.
  local socket, why = WebSocket.connect(url, { timeout_ns = WITHIN, direct = true })
  if socket == nil then return nil, why end
  return assert(ninep_websocket.client(socket))
end

--- Accepts the WebSocket that `request` asks for, and calls `serve` with its bytes. The connection ends when `serve` returns.
function ninep_websocket.accept(request: Server.Request, serve: function(ninep_server.Both), options?: WebSocket.AcceptOptions): Server.Reply
  local given: WebSocket.AcceptOptions = options or {}
  local timeout_ns = given.timeout_ns or WITHIN
  local handed: Server.Upgraded? = nil
  local reply = WebSocket.accept(request, function(socket: WebSocket.Socket)
    -- A client that waits for nothing does not read, so it answers no ping and no close. A stop of the server does not wait for it.
    local function stop()
      local _, _ = socket:write_close(string.pack(">I2", 1001))
      socket:shut()
    end
    local its = handed!
    its.on_stop = stop
    if its.stopped then stop() end
    local beats = Poll.spawn(function()
      while Clock.sleep(math.min(BEAT, timeout_ns // 2)) ~= nil and socket:ping() ~= nil do
        -- The system finds out if the client is gone, because a ping is then not acknowledged.
        socket.asked, socket.heard_at = false, Clock.monotonic_ns()
      end
    end)
    local _ <close> = Defer.new(function() beats:cancel() end)
    local bytes: Bytes = { socket = socket, skip = nil }
    serve(bytes)
  end, { ...given, max_message_bytes = given.max_message_bytes or MOST, timeout_ns = timeout_ns })
  local upgrade = reply.upgrade
  if upgrade ~= nil then
    reply.upgrade = function(upgraded: Server.Upgraded)
      handed = upgraded
      upgrade(upgraded)
    end
  end
  return reply
end

return ninep_websocket
