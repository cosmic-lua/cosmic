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

--- The most bytes that one WebSocket message has when it is sent, and when it is received. Another program can send
--- longer ones than cosmic does.
local PIECE <const>, MOST <const> = 1 << 20, 1 << 24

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

  function close(self): (true) | (nil, Failure)
    return self.socket:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.socket.conn:abort()
  end
end

--- A client's end.
local class Client is ninep.Wire
  socket: WebSocket.Socket
  fd: integer

  --- Returns bytes that have come, "" if there are none yet, or false at the end.
  function take(self): string | false
    local socket = self.socket
    -- Another task reads, and waits to answer a ping.
    if socket.reading then return "" end
    local got, _ = socket:receive(0)
    if got ~= nil then return if got.kind == "close" then false else got.data end end
    return if socket.ended ~= nil then false else "" end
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

--- Connects to `url`, a `ws://` or `wss://` URL. In a web page the browser does this ([`Pages.connect`]).
function ninep_websocket.connect(url: string): (Client) | (nil, Failure)
  local socket, why = WebSocket.connect(url, { max_message_bytes = MOST, timeout_ns = WITHIN })
  if socket == nil then return nil, why end
  return { socket = socket, fd = assert(Connection.descriptor(socket.conn)) }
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
        socket.heard_at = Clock.monotonic_ns()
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
