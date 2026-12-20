--- The STUN binding request and response (RFC 5389) as Tailscale speaks
--- them (net/stun in its tree): what a node sends a DERP server's STUN
--- port to learn the address and port its UDP socket has on the
--- internet, past any NAT.
---
---     local tx = assert(Rand.entropy(12))
---     assert(socket:send(Stun.request(tx), Net.udp("192.0.2.1", 3478)))
---     local packet = assert(socket:receive(Clock.seconds(1)))
---     local answer = assert(Stun.parse_response(packet.data))
---     print(answer.tx_id == tx, answer.host, answer.port)
---
--- A request carries the software name "tailnode" and a fingerprint, as
--- Tailscale's DERP servers want; a response is read from its
--- XOR-MAPPED-ADDRESS, or its MAPPED-ADDRESS where it has none.
--- [`Stun.response`] and [`Stun.parse_request`] are the server's side,
--- for a test.
--- @public

local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local sums = require("internal.cosmic.compress")

local HEADER_BYTES <const> = 20
local COOKIE <const> = "\x21\x12\xa4\x42"
local SOFTWARE <const> = "tailnode"
local ATTR_SOFTWARE <const> = 0x8022
local ATTR_FINGERPRINT <const> = 0x8028
local ATTR_MAPPED <const> = 0x0001
local ATTR_XOR_MAPPED <const> = 0x0020
local ATTR_XOR_MAPPED_ALT <const> = 0x8020
local FINGERPRINT_BYTES <const> = 8
local FINGERPRINT_XOR <const> = 0x5354554e

--- A binding response read by [`Stun.parse_response`].
local record Response
  --- The 12-byte transaction id it answers.
  tx_id: string
  --- The address the server saw the request come from, numeric, an
  --- IPv4-mapped one as IPv4.
  host: string
  --- The port it saw.
  port: integer
end

local record Stun
  --- A binding response read by [`Stun.parse_response`].
  type Response = Response
  --- How many bytes a transaction id has.
  TX_ID_BYTES: integer
end

Stun.TX_ID_BYTES = 12

local function fingerprint(bytes: string): integer
  return sums.crc32(bytes) ~ FINGERPRINT_XOR
end

local function checked_tx_id(tx_id: string)
  if #tx_id ~= 12 then error("stun: a transaction id is 12 bytes", 3) end
end

--- The binding request of transaction `tx_id`, 12 bytes: Go's
--- `stun.Request`, byte for byte. Other lengths raise.
function Stun.request(tx_id: string): string
  checked_tx_id(tx_id)
  local attrs_bytes = 4 + #SOFTWARE + FINGERPRINT_BYTES
  local head = "\0\1" .. string.pack(">I2", attrs_bytes) .. COOKIE .. tx_id ..
    string.pack(">I2I2", ATTR_SOFTWARE, #SOFTWARE) .. SOFTWARE
  return head .. string.pack(">I2I2I4", ATTR_FINGERPRINT, 4, fingerprint(head))
end

--- Whether `packet` looks like STUN: 20 bytes or more, the top two bits
--- of its first byte clear, and the magic cookie at bytes 5 to 8.
function Stun.is(packet: string): boolean
  return #packet >= HEADER_BYTES and packet:byte(1)! & 0xc0 == 0 and packet:sub(5, 8) == COOKIE
end

--- Whether `packet` looks like a STUN binding message, request or
--- response: what Tailscale's magicsock takes for STUN, and so for no
--- WireGuard or disco packet.
function Stun.is_binding(packet: string): boolean
  return Stun.is(packet) and packet:byte(2) == 0x01
end

--- Calls `each` with the type and value of every attribute of `attrs`, or
--- returns false where one runs past the end.
local function each_attr(attrs: string, each: function(kind: integer, value: string)): boolean
  local at = 1
  while at <= #attrs do
    if #attrs - at + 1 < 4 then return false end
    local kind, length = string.unpack(">I2I2", attrs, at)
    local padded = (length + 3) & ~3
    at = at + 4
    if padded > #attrs - at + 1 then return false end
    each(kind, attrs:sub(at, at + length - 1))
    at = at + padded
  end
  return true
end

--- The address of `bytes`, 4 or 16 of them, as text, IPv4-mapped as IPv4.
local function address_text(bytes: string): string
  local list: mut {integer} = {}
  for i = 1, #bytes do
    list[i] = bytes:byte(i)!
  end
  local four = Ip.unmapped(list)
  if #four == 4 then return table.concat(four, ".") end
  return Ip.ipv6_text(four)
end

local function family_bytes(family: integer): integer
  if family == 1 then return 4 elseif family == 2 then return 16 end
  return 0
end

--- The response `packet` holds, or nil and a [`Failure`]: for a packet
--- that is no STUN, no success response, or whose attributes do not
--- read or hold no address.
function Stun.parse_response(packet: string): (Response) | (nil, Failure)
  if not Stun.is(packet) then return nil, Failure.new("stun: not a STUN packet") end
  if packet:sub(1, 2) ~= "\1\1" then return nil, Failure.new("stun: not a success response") end
  local tx_id = packet:sub(9, 20)
  local attrs_bytes: integer = string.unpack(">I2", packet, 3)
  if attrs_bytes > #packet - HEADER_BYTES then
    return nil, Failure.new("stun: malformed attributes")
  end
  local attrs = packet:sub(HEADER_BYTES + 1, HEADER_BYTES + attrs_bytes)
  local host, port, fallback_host, fallback_port: string?, integer?, string?, integer?
  local bad = false
  local ok = each_attr(attrs, function(kind: integer, value: string)
    if kind == ATTR_XOR_MAPPED or kind == ATTR_XOR_MAPPED_ALT then
      local length = family_bytes(value:byte(2) or 0)
      if #value < 4 or length == 0 or #value < 4 + length then
        bad = true
        return
      end
      local mask = COOKIE .. tx_id
      local bytes: mut {string} = {}
      for i = 1, length do
        bytes[i] = string.char(value:byte(4 + i)! ~ mask:byte(i)!)
      end
      host = address_text(table.concat(bytes))
      port = (string.unpack(">I2", value, 3)) ~ 0x2112
    elseif kind == ATTR_MAPPED then
      local length = family_bytes(value:byte(2) or 0)
      if #value < 4 or length == 0 or #value < 4 + length then
        bad = true
        return
      end
      fallback_host = address_text(value:sub(5, 4 + length))
      fallback_port = string.unpack(">I2", value, 3)
    end
  end)
  if not ok or bad then return nil, Failure.new("stun: malformed attributes") end
  if host ~= nil and port ~= nil then return { tx_id = tx_id, host = host!, port = port! } end
  if fallback_host ~= nil and fallback_port ~= nil then
    return { tx_id = tx_id, host = fallback_host!, port = fallback_port! }
  end
  return nil, Failure.new("stun: the response holds no address")
end

--- The success response to transaction `tx_id` saying the request came
--- from `host` (numeric) and `port`: Go's `stun.Response`, byte for
--- byte, for a server of a test. Raises on a `tx_id` not 12 bytes and on
--- a host that is no numeric address.
function Stun.response(tx_id: string, host: string, port: integer): string
  checked_tx_id(tx_id)
  local parsed = Ip.address(host)
  if parsed == nil then error("stun: " .. tostring(host) .. " is no numeric address", 2) end
  local bytes = Ip.unmapped(parsed)
  local family = if #bytes == 4 then 1 else 2 end
  local mask = COOKIE .. tx_id
  local xored: mut {string} = {}
  for i, b in ipairs(bytes) do
    xored[i] = string.char(b ~ mask:byte(i)!)
  end
  local attr = string.pack(">I2I2BBI2", ATTR_XOR_MAPPED, 4 + #bytes, 0, family, port ~ 0x2112) ..
    table.concat(xored)
  return "\1\1" .. string.pack(">I2", #attr) .. COOKIE .. tx_id .. attr
end

--- The transaction id of the binding request `packet`, or nil and a
--- [`Failure`] for one that is not Tailscale's: no STUN, no binding
--- request, no "tailnode" software, or no good fingerprint last. For a
--- server of a test.
function Stun.parse_request(packet: string): (string) | (nil, Failure)
  if not Stun.is(packet) then return nil, Failure.new("stun: not a STUN packet") end
  if packet:sub(1, 2) ~= "\0\1" then return nil, Failure.new("stun: not a binding request") end
  local software_ok, last, got = false, 0, -1
  local ok = each_attr(packet:sub(HEADER_BYTES + 1), function(kind: integer, value: string)
    last = kind
    if kind == ATTR_SOFTWARE and value == SOFTWARE then software_ok = true end
    if kind == ATTR_FINGERPRINT and #value == 4 then got = string.unpack(">I4", value) end
  end)
  if not ok then return nil, Failure.new("stun: malformed attributes") end
  if not software_ok then
    return nil, Failure.new("stun: the request is not from Tailscale's software")
  end
  if last ~= ATTR_FINGERPRINT then
    return nil, Failure.new("stun: the request does not end in a fingerprint")
  end
  if got ~= fingerprint(packet:sub(1, #packet - FINGERPRINT_BYTES)) then
    return nil, Failure.new("stun: the request's fingerprint is wrong")
  end
  return packet:sub(9, 20)
end

return Stun
