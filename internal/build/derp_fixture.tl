--- A DERP server and a STUN server on loopback, for the tests of
--- [`cosmic.tailnet.derp`], [`cosmic.tailnet.magicsock`] and
--- [`cosmic.tailnet`]. Test support.

local Cipher = require("cosmic.cipher")
local DerpWire = require("internal.cosmic.derp_wire")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Stun = require("cosmic.tailnet.stun")

--- Options for [`derp_fixture.server`] and [`derp_fixture.start_derp`].
local record Options
  --- The ServerInfo JSON the server sends. Defaults to `{"version":2}`.
  info?: string
  --- Whether the server pings each client after login and sends peer-gone notices: to the sender of a packet
  --- addressed to an absent key, and to every client when another leaves.
  notices?: boolean
end

--- A DERP server in the clear: one region, no mesh. It relays
--- SendPacket frames between its clients.
local class FakeDerp
  secret: Key.Secret
  --- The listening port, set when [`derp_fixture.start_derp`] starts the server.
  mut port: integer
  info: string
  notices: boolean
  --- Each client's connection by its key.
  clients: mut {string: Net.Conn}
  --- Whether the server leaves each ping unanswered, like a server whose network is gone.
  mut deaf: boolean
  --- Whether it hangs up on each new connection.
  mut refusing: boolean
  --- What each client sent besides packets, by key: "ping", "pong ...",
  --- "preferred 1".
  heard: mut {string: {string}}
  --- Whether a request asked for a fast start.
  mut fast: boolean
  --- The head of the last request.
  mut head: string
  --- SendPacket frames it read, relayed or not.
  mut sent: integer
  --- SendPacket frames relayed.
  mut relayed: integer

  --- Serves one connection until it ends.
  function serve(self, conn: Net.Conn)
    if self.refusing then return end
    local buffer = ""
    while not buffer:find("\r\n\r\n", 1, true) do
      local chunk, _ = conn:read()
      if chunk == nil or chunk == false then return end
      buffer = buffer .. chunk
    end
    local head_end = buffer:find("\r\n\r\n", 1, true)!
    local head = buffer:sub(1, head_end)
    self.head = head
    assert(head:find("\r\nUpgrade: DERP\r", 1, true) ~= nil, head)
    if head:find("\r\nDerp-Fast-Start: 1\r", 1, true) ~= nil then
      self.fast = true
    elseif not conn:write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: DERP\r\nConnection: Upgrade\r\n\r\n") then
      return
    end
    if not conn:write(DerpWire.frame(DerpWire.SERVER_KEY, DerpWire.MAGIC .. self.secret.public.bytes)) then
      return
    end
    local frames = DerpWire.frames(conn, buffer:sub(head_end + 4))
    local login, _ = frames:next()
    if not (login is DerpWire.Frame) then return end
    assert(login.type == DerpWire.CLIENT_INFO)
    local key = login.payload:sub(1, 32)
    local box = assert(Cipher.box_key(self.secret, assert(Key.public("x25519", key))))
    local json, _ = Cipher.open("xsalsa20-poly1305", box, login.payload:sub(33, 56), login.payload:sub(57))
    -- A login sealed to another key: the server hangs up.
    if json == nil then return end
    local info = Json.decode_object(json)!
    assert(info["version"] == 2 and info["CanAckPings"] == true, json)
    self.clients[key] = conn
    self:talk(conn, key, box, frames)
    if self.clients[key] == conn then self.clients[key] = nil end
    if self.notices then
      for _, other in pairs(self.clients) do
        local _, _ = other:write(DerpWire.frame(DerpWire.PEER_GONE, key .. "\0"))
      end
    end
  end

  --- Internal: serves the client of `key`, logged in, until it leaves.
  function talk(self, conn: Net.Conn, key: string, box: string, frames: DerpWire.Frames)
    local heard: mut {string} = {}
    self.heard[key] = heard
    local nonce = string.rep("\7", 24)
    local sealed = Cipher.seal("xsalsa20-poly1305", box, nonce, self.info)
    if not conn:write(DerpWire.frame(DerpWire.SERVER_INFO, nonce .. sealed)) then return end
    if self.notices and not conn:write(DerpWire.frame(DerpWire.PING, "pingpong")) then return end
    while true do
      local frame = frames:next()
      if frame == nil or frame == false then return end
      if frame.type == DerpWire.SEND_PACKET then
        self.sent = self.sent + 1
        local dst = frame.payload:sub(1, 32)
        local to = self.clients[dst]
        if to ~= nil then
          self.relayed = self.relayed + 1
          local _, _ = to:write(DerpWire.frame(DerpWire.RECV_PACKET, key .. frame.payload:sub(33)))
        elseif self.notices and not conn:write(DerpWire.frame(DerpWire.PEER_GONE, dst .. "\1")) then
          return
        end
      elseif frame.type == DerpWire.PONG then
        heard[#heard + 1] = "pong " .. frame.payload
      elseif frame.type == DerpWire.NOTE_PREFERRED then
        local note = "preferred " .. tostring(frame.payload:byte()!)
        heard[#heard + 1] = note
      elseif frame.type == DerpWire.PING then
        heard[#heard + 1] = "ping"
        if not self.deaf and not conn:write(DerpWire.frame(DerpWire.PONG, frame.payload)) then
          return
        end
      end
    end
  end
end

local record derp_fixture
  type FakeDerp = FakeDerp
  type Options = Options
end

--- Returns a new DERP server with a fresh key, for a test that accepts connections itself and passes each to
--- [`FakeDerp.serve`].
function derp_fixture.server(opts?: Options): FakeDerp
  local o: Options = opts or {}
  return {
    port = 0, secret = Key.generate("x25519"), info = o.info or '{"version":2}', notices = o.notices == true, clients = {},
    heard = {}, fast = false, deaf = false, refusing = false, head = "", sent = 0, relayed = 0,
  }
end

--- Starts a DERP server on loopback, spawning each of its tasks with `spawn`, and listens until the first task is
--- cancelled.
function derp_fixture.start_derp(spawn: function(f: function()), opts?: Options): FakeDerp
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local server = derp_fixture.server(opts)
  server.port = listener.address.port!
  spawn(function()
    local _l <close> = listener
    while true do
      local conn = listener:accept()
      if conn == nil then return end
      spawn(function()
        local c <close> = conn
        server:serve(c)
      end)
    end
  end)
  return server
end

--- Starts a STUN server on loopback using `spawn` and returns its listening port.
function derp_fixture.start_stun(spawn: function(f: function())): integer
  local socket = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  spawn(function()
    local _s <close> = socket
    while true do
      local packet = socket:receive()
      if packet == nil then return end
      local tx = Stun.parse_request(packet.data)
      if tx ~= nil then
        local _, _ = socket:send(Stun.response(tx, packet.address.host!, packet.address.port!), packet.address)
      end
    end
  end)
  return socket.address.port!
end

--- Returns a region with one node on loopback, in the format control writes. `code` defaults to `r<id>`.
function derp_fixture.region(id: integer, derp_port: integer, stun_port: integer, code?: string): Json.Value
  return { RegionID = id, RegionCode = code or ("r" .. tostring(id)), RegionName = "R", Nodes = { {
    Name = tostring(id) .. "a", RegionID = id, HostName = "127.0.0.1", IPv4 = "127.0.0.1", IPv6 = "none",
    DERPPort = derp_port, STUNPort = stun_port,
  } } }
end

return derp_fixture
