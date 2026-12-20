--- Tailscale's discovery messages ("disco", disco/disco.go in its
--- tree): the pings, pongs and call-me-maybes that nodes send each other,
--- over UDP and over DERP, to find a direct path between them.
---
--- A message on the wire is the magic "TS💬" (6 bytes), the sender's
--- 32-byte disco public key, a 24-byte nonce, and the message sealed
--- with NaCl box (xsalsa20-poly1305) under the key the two disco keys
--- share ([`Cipher.box_key`]):
---
---     local key = assert(Cipher.box_key(mine, assert(Key.public("x25519", theirs))))
---     local packet = Disco.seal(key, mine.public.bytes, { kind = "ping", tx_id = tx, node_key = node })
---     local message = assert(Disco.open(key, packet))
---
--- Inside the box a message is a type byte, a version byte (0) and its
--- fields; bytes past them are ignored, as Go ignores them, for messages
--- of a later version. The UDP relay messages (types 4 to 9) are not
--- read: [`Disco.open`] fails on them, and a caller drops them as Go
--- drops a type it does not know.
--- @public

local Cipher = require("cosmic.cipher")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Rand = require("cosmic.rand")

local MAGIC <const> = "TS\xf0\x9f\x92\xac"
local KEY_BYTES <const> = 32
local TX_ID_BYTES <const> = 12
local PING <const> = 0x01
local PONG <const> = 0x02
local CALL_ME_MAYBE <const> = 0x03
local ZERO_KEY <const> = string.rep("\0", KEY_BYTES)

--- The kinds of message read and written.
local enum Kind
  "ping"
  "pong"
  "call_me_maybe"
end

--- One discovery message. `kind` says which fields are set.
local record Message
  --- What the message is.
  kind: Kind
  --- Of a `ping` and a `pong`: the 12-byte transaction id, which a pong
  --- returns.
  tx_id?: string
  --- Of a `ping`: the sender's 32-byte node (WireGuard) public key,
  --- where it gives one.
  node_key?: string
  --- Of a `ping`: how many zero bytes pad it, to probe a path's MTU.
  padding?: integer
  --- Of a `pong`: where the ping came from, as the one who answers saw
  --- it: `ip:port`, an IPv6 address in brackets.
  source?: string
  --- Of a `call_me_maybe`: where the sender may be reached, each
  --- `ip:port`, an IPv6 address in brackets.
  endpoints?: {string}
end

local record Disco
  --- The kinds of message read and written.
  type Kind = Kind
  --- One discovery message.
  type Message = Message
  --- "TS💬", the 6 bytes a message begins with.
  MAGIC: string
  --- The bytes of the magic and the sender's key, before the nonce.
  HEADER_BYTES: integer
end

Disco.MAGIC = MAGIC
Disco.HEADER_BYTES = #MAGIC + KEY_BYTES

--- The 16 bytes and the port of `text`, `ip:port` or `[ip]:port`, an
--- IPv4 address mapped into IPv6; nil where it is neither.
local function address_bytes(text: string): (string, integer) | (nil)
  local host, port_text = text:match("^%[([^%]]+)%]:(%d+)$")
  if host == nil then host, port_text = text:match("^([^:]+):(%d+)$") end
  if host == nil or port_text == nil then return nil end
  local port = math.tointeger(tonumber(port_text))
  local bytes = Ip.address(host)
  if bytes == nil or port == nil or port > 65535 then return nil end
  if #bytes == 4 then
    return string.rep("\0", 10) .. "\xff\xff" .. string.char(bytes[1]!, bytes[2]!, bytes[3]!, bytes[4]!), port
  end
  local chars: mut {string} = {}
  for i, b in ipairs(bytes) do
    chars[i] = string.char(b)
  end
  return table.concat(chars), port
end

--- `ip:port` of 16 address bytes and a port: an IPv4-mapped address as
--- IPv4, any other IPv6 one in brackets.
local function address_text(bytes: string, port: integer): string
  local list: mut {integer} = {}
  for i = 1, #bytes do
    list[i] = bytes:byte(i)!
  end
  local four = Ip.unmapped(list)
  if #four == 4 then return table.concat(four, ".") .. ":" .. tostring(port) end
  return "[" .. Ip.ipv6_text(four) .. "]:" .. tostring(port)
end

--- The bytes of `message` inside the box: its type, version 0 and
--- fields, as Go's `AppendMarshal` writes them. Raises on a message
--- whose fields do not fit its kind: a transaction id not 12 bytes, a
--- node key not 32, an address that is not `ip:port`.
function Disco.encode(message: Message): string
  local kind = message.kind
  if kind == "ping" or kind == "pong" then
    local tx = message.tx_id
    if tx == nil or #tx ~= TX_ID_BYTES then
      error("disco: a " .. kind .. "'s tx_id must be 12 bytes", 2)
    end
    if kind == "ping" then
      local node = message.node_key or ""
      if node ~= "" and #node ~= KEY_BYTES then
        error("disco: a ping's node_key must be 32 bytes", 2)
      end
      if node == ZERO_KEY then node = "" end
      return string.char(PING, 0) .. tx .. node .. string.rep("\0", message.padding or 0)
    end
    local source = message.source
    local bytes, port: string?, integer? = nil, nil
    if source ~= nil then bytes, port = address_bytes(source) end
    if bytes == nil or port == nil then error("disco: a pong's source must be ip:port", 2) end
    return string.char(PONG, 0) .. tx .. bytes .. string.pack(">I2", port)
  end
  local parts: mut {string} = { string.char(CALL_ME_MAYBE, 0) }
  for _, endpoint in ipairs(message.endpoints or {}) do
    local bytes, port = address_bytes(endpoint)
    if bytes == nil then error("disco: an endpoint must be ip:port, not " .. endpoint, 2) end
    parts[#parts + 1] = bytes .. string.pack(">I2", port)
  end
  return table.concat(parts)
end

--- The message of `plain`, the bytes inside a box, as Go's `Parse`
--- reads them: nil and a [`Failure`] for one too short for its type, or
--- of a type not read here. A call-me-maybe whose endpoints do not
--- divide into 18-byte entries, or of a version past 0, has none.
function Disco.decode(plain: string): (Message) | (nil, Failure)
  if #plain < 2 then return nil, Failure.new("disco: a message shorter than its header") end
  local kind, version = plain:byte(1)!, plain:byte(2)!
  local body = plain:sub(3)
  if kind == PING then
    if #body < TX_ID_BYTES then return nil, Failure.new("disco: a ping too short") end
    local padding = #body - TX_ID_BYTES
    local node: string? = nil
    -- Zero bytes where the key goes are padding, as Go's AppendMarshal
    -- leaves a zero key out.
    if padding >= KEY_BYTES then
      local key = body:sub(TX_ID_BYTES + 1, TX_ID_BYTES + KEY_BYTES)
      if key ~= ZERO_KEY then
        node = key
        padding = padding - KEY_BYTES
      end
    end
    return { kind = "ping", tx_id = body:sub(1, TX_ID_BYTES), node_key = node, padding = padding }
  elseif kind == PONG then
    if #body < TX_ID_BYTES + 18 then return nil, Failure.new("disco: a pong too short") end
    local port: integer = string.unpack(">I2", body, TX_ID_BYTES + 17)
    return {
      kind = "pong", tx_id = body:sub(1, TX_ID_BYTES),
      source = address_text(body:sub(TX_ID_BYTES + 1, TX_ID_BYTES + 16), port),
    }
  elseif kind == CALL_ME_MAYBE then
    local endpoints: mut {string} = {}
    if #body % 18 == 0 and version == 0 then
      for at = 1, #body, 18 do
        local port: integer = string.unpack(">I2", body, at + 16)
        endpoints[#endpoints + 1] = address_text(body:sub(at, at + 15), port)
      end
    end
    return { kind = "call_me_maybe", endpoints = endpoints }
  end
  return nil, Failure.new(("disco: a message of type 0x%02x is not read"):format(kind))
end

--- Whether `packet` looks like a disco message, as Tailscale's
--- magicsock tells one from a WireGuard packet: at least the magic and
--- a key long, and beginning with the magic.
function Disco.looks_like(packet: string): boolean
  return #packet >= Disco.HEADER_BYTES and packet:sub(1, #MAGIC) == MAGIC
end

--- The sender's 32-byte disco public key of `packet`, which
--- [`Disco.looks_like`].
function Disco.sender(packet: string): string
  return packet:sub(#MAGIC + 1, #MAGIC + KEY_BYTES)
end

--- The packet that carries `message` from the holder of the disco key
--- whose public bytes are `sender`, sealed under `key`, the box key it
--- shares with the recipient ([`Cipher.box_key`]). `nonce`, 24 bytes,
--- is for a test: by default one is drawn from entropy, as Go does.
function Disco.seal(key: string, sender: string, message: Message, nonce?: string): string
  if #sender ~= KEY_BYTES then error("disco: the sender must be a 32-byte public key", 2) end
  local n = nonce or assert(Rand.entropy(Cipher.extended_nonce_length))
  if #n ~= Cipher.extended_nonce_length then error("disco: a nonce is 24 bytes", 2) end
  return MAGIC .. sender .. n .. Cipher.seal("xsalsa20-poly1305", key, n, Disco.encode(message))
end

--- The message `packet` carries, opened under `key`, the box key shared
--- with its sender (whose key [`Disco.sender`] reads): nil and a
--- [`Failure`] for a packet that is no disco message, that does not
--- open (another recipient's, a forgery), or whose message does not
--- read ([`Disco.decode`]).
function Disco.open(key: string, packet: string): (Message) | (nil, Failure)
  if not Disco.looks_like(packet) or #packet < Disco.HEADER_BYTES + Cipher.extended_nonce_length then
    return nil, Failure.new("disco: not a disco message")
  end
  local at = Disco.HEADER_BYTES
  local plain, why = Cipher.open("xsalsa20-poly1305", key, packet:sub(at + 1, at + Cipher.extended_nonce_length),
    packet:sub(at + Cipher.extended_nonce_length + 1))
  if plain == nil then return nil, Failure.within(why, "disco: the message does not open") end
  return Disco.decode(plain)
end

return Disco
