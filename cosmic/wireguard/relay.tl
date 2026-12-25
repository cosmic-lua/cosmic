--- A relay that carries WireGuard's datagrams between a WebSocket and UDP,
--- for a client that has no UDP, such as a web page. doc/decisions/0007-wireguard-relay.md
--- has the rules it keeps, and why.
---
--- A client opens `ws://relay/?endpoint=host:port`, an endpoint that the
--- relay's owner named, and offers two subprotocols: [`Relay.PROTOCOL`] and
--- `token.` followed by the owner's token. The relay answers with the first. A token in
--- a subprotocol is what a browser can send besides the URL, and servers in
--- front log URLs.
---
--- Both ways, the binary messages are one run of bytes: each datagram after
--- its length in two bytes, the higher first. Where a message ends says
--- nothing, so an end that reads a WebSocket as a stream of bytes works too.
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

--- The most bytes of a datagram, more than a network's largest packet (9,000 bytes) holds. What is not whole yet is
--- copied with each message that comes, so this bounds that too.
local DATAGRAM_MOST <const> = 16 * 1024

--- What reads the datagrams back from the bytes that [`Relay.framed`] made, however they are cut.
local class Frames
  --- Internal: the bytes of a datagram whose rest has not come.
  mut rest: string

  --- Takes the next bytes, and gives `each` every datagram that is whole. False, and nothing more to be fed, where a
  --- length is past [`Relay.DATAGRAM_MOST`].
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
  --- The most bytes of a datagram.
  DATAGRAM_MOST: integer
  --- The fewest characters of a token.
  TOKEN_LEAST: integer

  --- What [`Relay.new`] takes.
  record Options
    --- The endpoints served, `host:port` each, as [`Relay.endpoint`] gives them.
    endpoints: {string}
    --- What a client gives to be served ([`Relay.is_token`]).
    token: string
    --- The most clients served at once.
    clients: integer
    --- The origins whose pages may connect, as a browser sends them (`https://app.example.com`).
    origins?: {string}
    --- Takes a line on a client that was refused or cut off, and one as a client comes and goes. No
    --- line holds a token; one may quote what a client who gave the token sent.
    log: function(line: string)
  end
end

Relay.PROTOCOL = "wireguard-relay.cosmic"
Relay.DATAGRAM_MOST = DATAGRAM_MOST
Relay.TOKEN_LEAST = 32

--- What stands before the token in the subprotocol that carries it.
local TOKEN_MARK <const> = "token."
--- How long a client may take no byte before it is cut off, and may be silent before it is asked for a sign of life.
local SOCKET_NS <const> = Clock.seconds(30)
--- How long the lookup of an endpoint's name may take.
local LOOKUP_NS <const> = Clock.seconds(10)
--- The most bytes of one WebSocket message.
local MESSAGE_MOST <const> = 128 * 1024
--- How long the relay is quiet after a line about a client without the token, so that strangers cannot fill the log.
local STRANGER_NS <const> = Clock.seconds(10)
--- The size of each message of WireGuard's handshake, by its type.
local SIZES <const>: {integer: integer} = { [1] = 148, [2] = 92, [3] = 64 }
--- The type of a message that carries a packet, and the least it holds: a header and an authentication tag.
local TRANSPORT <const>, TRANSPORT_LEAST <const> = 4, 32

--- Whether `data` has the form of a WireGuard message.
function Relay.is_message(data: string): boolean
  -- The type is one byte, and three zero bytes follow it.
  if #data < 4 then return false end
  local kind = string.unpack("<I4", data)
  if kind == TRANSPORT then return #data >= TRANSPORT_LEAST end
  return SIZES[kind] == #data
end

--- Whether `text` may be a token: at least [`Relay.TOKEN_LEAST`] letters, digits, `-` and `_`, as `cosmic rand token`
--- prints, all of which a subprotocol's name may hold.
function Relay.is_token(text: string): boolean
  return #text >= Relay.TOKEN_LEAST and #text <= 255 and text:find("^[%w_-]+$") ~= nil
end

--- `text`, `host:port`, in the one form that an endpoint is compared in; nil where it is none.
function Relay.endpoint(text: string): string?
  local read = WireguardConfig.endpoint(text)
  return if read ~= nil then read:lower() else nil end
end

--- The subprotocols that a client who has `token` offers.
function Relay.protocols(token: string): {string}
  return { Relay.PROTOCOL, TOKEN_MARK .. token }
end

--- `datagram` as it goes over the WebSocket.
function Relay.framed(datagram: string): string
  return string.pack(">s2", datagram)
end

--- A reader of datagrams, one for each direction of a WebSocket.
function Relay.frames(): Frames
  return { rest = "" }
end

--- The token among the subprotocols that `req` offers; nil where there is none.
local function token_of(req: Server.Request): string?
  for offered in (req.headers["sec-websocket-protocol"] or ""):gmatch("[^,%s]+") do
    if offered:sub(1, #TOKEN_MARK) == TOKEN_MARK then return offered:sub(#TOKEN_MARK + 1) end
  end
  return nil
end

--- A reply that refuses a client.
local function refusal(status: integer, why: string): Server.Reply
  return { status = status, headers = { ["Content-Type"] = "text/plain; charset=utf-8" }, body = why .. "\n" }
end

--- The numeric `ip:port` of `endpoint`, looked up now where it is a name; nil and why where it has none.
local function located(endpoint: string): string?, string
  local host = UdpPair.split(endpoint)
  if host ~= nil then return endpoint, "" end
  local name, port = endpoint:match("^(.+):(%d+)$")
  local found, why = Net.resolve(name!, { timeout_ns = LOOKUP_NS })
  if found == nil then return nil, tostring(why) end
  return UdpPair.key(found[1]!.address, math.tointeger(tonumber(port!))!), ""
end

--- Carries datagrams between `ws` and `at`, a numeric `ip:port`, until the client goes: why it was cut off, or nil where it left.
local function carry(ws: WebSocket.Socket, at: string): string?
  local host = UdpPair.split(at)
  local udp, unbound = UdpPair.bind(0, if host!:find(":", 1, true) ~= nil then "::" else "0.0.0.0" end)
  if udp == nil then
    local _, _ = ws:close(1011, "no UDP socket")
    return tostring(unbound)
  end
  local open = true
  local socket = udp[1]!
  -- While a client is slow to take one datagram, those that follow wait in the UDP socket's own buffer, which drops
  -- what is past its size.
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
      if why.kind == "timeout" then return "it gave no sign of life" end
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
      return "it sent what is no WireGuard message"
    end
  end
end

--- What answers each request of the relay's server: a WebSocket for a client that gives the token and asks for an
--- endpoint of the list, 401 without the token, 403 for another endpoint or a page of an origin not listed, 502 for
--- an endpoint whose name has no address, and 503 past `clients`.
--- Raises for a token that [`Relay.is_token`] refuses, or an endpoint that is none.
function Relay.new(opts: Relay.Options): function(req: Server.Request): Server.Reply
  if not Relay.is_token(opts.token) then
    error("wireguard: the relay's token has fewer than " .. tostring(Relay.TOKEN_LEAST) ..
        " characters, or one that is not a letter, a digit, - or _", 2)
  end
  local served: mut {string: boolean} = {}
  for _, given in ipairs(opts.endpoints) do
    local endpoint = Relay.endpoint(given)
    if endpoint == nil then error("wireguard: " .. given .. " is no host:port", 2) end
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
    -- [`WebSocket.accept`] would let a page of the relay's own host in unlisted.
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
    -- Last: the lookup may wait while others come.
    if clients >= opts.clients then
      log("refused a client of " .. endpoint .. ": " .. tostring(clients) .. " are served, the most at once")
      return refusal(503, "this relay serves all the clients it takes")
    end
    local reply = WebSocket.accept(req, function(ws: WebSocket.Socket)
      clients = clients + 1
      local _ <close> = Defer.new(function() clients = clients - 1 end)
      log("a client of " .. endpoint .. " came")
      local why = carry(ws, at)
      log("a client of " .. endpoint .. " " .. (if why ~= nil then "was cut off: " .. why else "went" end))
    end, { protocols = { Relay.PROTOCOL }, origins = opts.origins, timeout_ns = SOCKET_NS, max_message_bytes = MESSAGE_MOST })
    if reply.status ~= 101 then
      log("refused a client of " .. endpoint .. ": it asked for no WebSocket")
    end
    return reply
  end
end

return Relay
