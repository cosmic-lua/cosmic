--- Carries WireGuard datagrams between a WebSocket and UDP for a client without UDP, such as a web page.
--- doc/decisions/0007-wireguard-relay.md states the rules and why they hold.
---
--- A client opens `ws://relay/?endpoint=host:port` for an endpoint that the relay's owner named. It offers two
--- subprotocols: [`Relay.PROTOCOL`] and `token.` followed by the owner's token. The relay selects the first. The
--- token goes in a subprotocol because a browser can send that outside the URL, and servers in front log URLs.
---
--- In both directions, binary messages form one byte stream: each datagram follows its two-byte length, high byte
--- first. Message boundaries have no meaning, so a side that reads a WebSocket as a byte stream works too.
--- @tree

local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local type Server = require("cosmic.http.server")
local UdpPair = require("internal.cosmic.udp_pair")
local Url = require("cosmic.url")
local WebSocket = require("cosmic.http.websocket")
local WireguardConfig = require("cosmic.wireguard.config")

--- Maximum datagram size in bytes, larger than a network's largest packet (9,000 bytes). Incomplete datagrams are
--- copied as each message arrives, so this also bounds that copy.
local DATAGRAM_MOST <const> = 16 * 1024

--- Reads datagrams back from bytes produced by [`Relay.framed`], regardless of how messages are split.
local class Frames
  --- Internal: buffered bytes of an incomplete datagram.
  mut rest: string

  --- Feeds `bytes` into the reader and calls `each` for every complete datagram. Returns false if a length exceeds
  --- [`Relay.DATAGRAM_MOST`]. Do not call `feed` again after it returns false.
  function feed(self, bytes: string, each: function(datagram: string)): boolean
    local held = self.rest .. bytes
    local at = 1
    while #held - at + 1 >= 2 do
      local size = string.unpack(">I2", held, at)
      if size > DATAGRAM_MOST then return false end
      if #held - at - 1 < size then break end
      each(held:sub(at + 2, at + 1 + size))
      at = at + 2 + size
    end
    self.rest = held:sub(at)
    return true
  end
end

local record Relay
  type Frames = Frames
  --- The subprotocol of the relay's WebSocket.
  PROTOCOL: string
  --- Maximum datagram size in bytes.
  DATAGRAM_MOST: integer
  --- Minimum length of a token in characters.
  TOKEN_LEAST: integer

  --- Options for [`Relay.new`].
  record Options
    --- Allowed endpoints as `host:port` strings, in the form [`Relay.endpoint`] returns.
    endpoints: {string}
    --- Token that clients must present ([`Relay.is_token`]).
    token: string
    --- Maximum number of concurrent clients.
    clients: integer
    --- The origins whose pages may connect, as a browser sends them (`https://app.example.com`).
    origins?: {string}
    --- Receives log lines when a client connects, disconnects, is refused, or is cut off. No line contains a token.
    --- Lines may quote data sent by an authenticated client.
    log: function(line: string)
  end
end

Relay.PROTOCOL = "wireguard-relay.cosmic"
Relay.DATAGRAM_MOST = DATAGRAM_MOST
Relay.TOKEN_LEAST = 32

--- Prefix before the token in the token subprotocol.
local TOKEN_MARK <const> = "token."
--- Timeout before a client that stops reading is cut off, and before an idle client is pinged.
local SOCKET_NS <const> = Clock.seconds(30)
--- Timeout for resolving an endpoint hostname.
local LOOKUP_NS <const> = Clock.seconds(10)
--- Maximum size of one WebSocket message in bytes.
local MESSAGE_MOST <const> = 128 * 1024
--- Minimum interval between log lines for unauthenticated clients, to prevent log flooding.
local STRANGER_NS <const> = Clock.seconds(10)
--- Size in bytes of each WireGuard handshake message, keyed by message type.
local SIZES <const>: {integer: integer} = { [1] = 148, [2] = 92, [3] = 64 }
--- Message type for transport packets, and its minimum size in bytes (header plus authentication tag).
local TRANSPORT <const>, TRANSPORT_LEAST <const> = 4, 32

--- Returns true if `data` has the form of a WireGuard message.
function Relay.is_message(data: string): boolean
  -- The type is one byte, and three zero bytes follow it.
  if #data < 4 then return false end
  local kind = string.unpack("<I4", data)
  if kind == TRANSPORT then return #data >= TRANSPORT_LEAST end
  return SIZES[kind] == #data
end

--- Returns true if `text` is a valid token: at least [`Relay.TOKEN_LEAST`] characters from base64url (letters,
--- digits, `-`, and `_`), all valid in a subprotocol name.
function Relay.is_token(text: string): boolean
  return #text >= Relay.TOKEN_LEAST and #text <= 255 and text:find("^[%w_-]+$") ~= nil
end

--- Normalizes a `host:port` endpoint string for comparison. Returns nil if `text` is not a valid endpoint.
function Relay.endpoint(text: string): string?
  local read = WireguardConfig.endpoint(text)
  return if read ~= nil then read:lower() else nil end
end

--- Returns the WebSocket subprotocols a client offers for `token`.
function Relay.protocols(token: string): {string}
  return { Relay.PROTOCOL, TOKEN_MARK .. token }
end

--- Frames `datagram` for sending over the WebSocket.
function Relay.framed(datagram: string): string
  return string.pack(">s2", datagram)
end

--- Returns a new datagram reader. Use one for each direction of a WebSocket.
function Relay.frames(): Frames
  return { rest = "" }
end

--- Returns the token from the subprotocols offered in `req`, or nil if none is present.
local function token_of(req: Server.Request): string?
  for offered in (req.headers["sec-websocket-protocol"] or ""):gmatch("[^,%s]+") do
    if offered:sub(1, #TOKEN_MARK) == TOKEN_MARK then return offered:sub(#TOKEN_MARK + 1) end
  end
  return nil
end

--- Returns a reply that refuses a client.
local function refusal(status: integer, why: string): Server.Reply
  return { status = status, headers = { ["Content-Type"] = "text/plain; charset=utf-8" }, body = why .. "\n" }
end

--- Returns the numeric `ip:port` for `endpoint`, resolving hostnames if needed. Returns nil and an error message if
--- resolution fails.
local function located(endpoint: string): string?, string
  local host = UdpPair.split(endpoint)
  if host ~= nil then return endpoint, "" end
  local name, port = endpoint:match("^(.+):(%d+)$")
  local found, why = Net.resolve(name!, { timeout_ns = LOOKUP_NS })
  if found == nil then return nil, tostring(why) end
  return UdpPair.key(found[1]!.address, math.tointeger(tonumber(port!))!), ""
end

--- Forwards datagrams between `ws` and the numeric `ip:port` `at` until the client disconnects. Returns the reason if
--- the client was cut off, or nil if it left normally.
local function carry(ws: WebSocket.Socket, at: string): string?
  local host = UdpPair.split(at)
  local udp, unbound = UdpPair.bind(0, if host!:find(":", 1, true) ~= nil then "::" else "0.0.0.0" end)
  if udp == nil then
    local _, _ = ws:close(1011, "no UDP socket")
    return tostring(unbound)
  end
  local open = true
  local socket = udp[1]!
  -- If a client reads slowly, incoming datagrams queue in the UDP socket's buffer, which drops any that overflow it.
  local back = Poll.spawn(function()
    UdpPair.read(socket, function(): boolean return open end, function(datagram: string, key: string)
      if key == at and #datagram <= DATAGRAM_MOST and Relay.is_message(datagram) then
        local _, _ = ws:send(Relay.framed(datagram), "binary")
      end
    end)
  end)
  local _ <close> = Defer.new(function()
    open = false
    back:cancel()
    local _, _ = socket.socket:close()
  end)
  local frames = Relay.frames()
  while true do
    local message, why = ws:receive()
    if message == nil then
      if why.kind == "timeout" then return "it timed out" end
      return nil
    end
    if message.kind == "close" then return nil end
    local strange = message.kind ~= "binary"
    if not strange then
      local read = frames:feed(message.data, function(datagram: string)
        strange = strange or not Relay.is_message(datagram)
        if not strange then local _ = UdpPair.send(udp, at, datagram) end
      end)
      strange = strange or not read
    end
    if strange then
      local _, _ = ws:close(1008, "not a WireGuard message")
      return "it sent something that is not a WireGuard message"
    end
  end
end

--- Returns a request handler for the relay server:
---
--- - Upgrades to a WebSocket when the client presents the token and asks for a listed endpoint.
--- - Returns 401 without the token.
--- - Returns 403 for an unlisted endpoint or a page from an unlisted origin.
--- - Returns 502 if the endpoint's hostname does not resolve.
--- - Returns 503 when `clients` are already connected.
---
--- Raises if [`Relay.is_token`] rejects the token or any endpoint is invalid.
function Relay.new(opts: Relay.Options): function(req: Server.Request): Server.Reply
  if not Relay.is_token(opts.token) then
    error("wireguard: the relay's token has fewer than " .. tostring(Relay.TOKEN_LEAST) ..
        " characters, or one that is not a letter, a digit, - or _", 2)
  end
  local served: mut {string: boolean} = {}
  for _, given in ipairs(opts.endpoints) do
    local endpoint = Relay.endpoint(given)
    if endpoint == nil then error("wireguard: " .. given .. " is not host:port", 2) end
    served[endpoint] = true
  end
  local token, log = opts.token, opts.log
  local quiet_until = 0
  local clients = 0
  local origins: mut {string: boolean} = {}
  for _, origin in ipairs(opts.origins or {}) do
    origins[origin:lower()] = true
  end
  return function(req: Server.Request): Server.Reply
    local given = token_of(req)
    if given == nil or not Hash.equal(token, given) then
      local now = Clock.monotonic_ns()
      if now >= quiet_until then
        quiet_until = now + STRANGER_NS
        log("refused a client " .. (if given == nil then "that gave no token" else "whose token is wrong" end))
      end
      return refusal(401, "this relay needs its token")
    end
    local query = Url.decode_query(req.query)
    local asked = if query ~= nil then Url.query_first(query, "endpoint") else nil end
    local endpoint = if asked ~= nil then Relay.endpoint(asked) else nil end
    if asked == nil then
      log("refused a client that named no endpoint")
      return refusal(400, "name an endpoint: /?endpoint=host:port")
    end
    if endpoint == nil or served[endpoint] ~= true then
      log("refused a client that asked for " .. asked:sub(1, 100) .. ", which is not on the command line")
      return refusal(403, "this relay does not serve that endpoint")
    end
    -- [`WebSocket.accept`] allows same-host pages even when unlisted.
    local origin = req.headers["origin"]
    if origin ~= nil and origins[origin:lower()] ~= true then
      log("refused a client of " .. endpoint .. ": give --origin " .. origin:sub(1, 200) .. " to let that site's pages connect")
      return refusal(403, "this relay does not serve pages of that site")
    end
    local at, lost = located(endpoint)
    if at == nil then
      log("refused a client of " .. endpoint .. ": " .. lost)
      return refusal(502, "the endpoint has no address")
    end
    -- Check the client limit last: the lookup may wait while other clients connect.
    if clients >= opts.clients then
      log("refused a client of " .. endpoint .. ": " .. tostring(clients) .. " are served, the most at once")
      return refusal(503, "this relay is at its client limit")
    end
    local reply = WebSocket.accept(req, function(ws: WebSocket.Socket)
      clients = clients + 1
      local _ <close> = Defer.new(function() clients = clients - 1 end)
      log("a client of " .. endpoint .. " came")
      local why = carry(ws, at)
      log("a client of " .. endpoint .. " " .. (if why ~= nil then "was cut off: " .. why else "went" end))
    end, { protocols = { Relay.PROTOCOL }, origins = opts.origins, timeout_ns = SOCKET_NS, max_message_bytes = MESSAGE_MOST })
    if reply.status ~= 101 then
      log("refused a client of " .. endpoint .. ": it did not request a WebSocket")
    end
    return reply
  end
end

return Relay
