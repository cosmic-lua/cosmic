--- @public
--- IP packets as bytes: an IPv4 or IPv6 header read off a whole packet or
--- written before a payload, and the Internet checksum (RFC 1071) over
--- them, a transport's pseudo-header included. [`cosmic.netstack`] reads
--- and writes every packet through this module, and a layer beneath it
--- (WireGuard choosing a peer by a packet's destination) reads them here
--- too.
---
---     local Packet = require("cosmic.netstack.packet")
---     local header = assert(Packet.parse(bytes))
---     print(header.version, Packet.text(header.destination), header.protocol)
---
--- An address is held as its bytes, 4 for IPv4 and 16 for IPv6, which
--- [`Packet.address`] reads from text and [`Packet.text`] writes back.

local Ip = require("internal.cosmic.ip")

local record Packet
  --- What [`Packet.parse`] reads off a packet.
  record Header
    --- 4 or 6.
    version: integer
    --- The source address's bytes: 4 for IPv4, 16 for IPv6.
    source: string
    --- The destination address's bytes.
    destination: string
    --- The transport protocol: IPv4's protocol field, or for IPv6 the
    --- next header after any extension headers this module skips
    --- (hop-by-hop, routing, destination options). 1 is ICMP, 6 TCP,
    --- 17 UDP, 58 ICMPv6.
    protocol: integer
    --- The TTL (IPv4) or hop limit (IPv6) it arrived with.
    hops: integer
    --- The transport's bytes, the payload alone: the packet cut to the
    --- length its header gives, padding past it dropped.
    payload: string
  end

  --- ICMP's protocol number.
  ICMP: integer
  --- TCP's protocol number.
  TCP: integer
  --- UDP's protocol number.
  UDP: integer
  --- ICMPv6's next header number.
  ICMPV6: integer
end

Packet.ICMP = 1
Packet.TCP = 6
Packet.UDP = 17
Packet.ICMPV6 = 58

--- IPv6's extension headers that [`Packet.parse`] steps over:
--- hop-by-hop options, routing, destination options.
local SKIPPED: {integer: boolean} = { [0] = true, [43] = true, [60] = true }
--- IPv6's hop-by-hop options and routing headers.
local HOP_BY_HOP <const> = 0
local ROUTING <const> = 43
--- IPv6's fragment header: a fragment is refused, since nothing here
--- reassembles one.
local FRAGMENT <const> = 44

--- Eight big-endian 32-bit words at once: what [`Packet.sum`] reads a
--- step at a time.
local WORDS8 <const> = ">I4I4I4I4I4I4I4I4"

--- Adds the big-endian 16-bit words of `data` from `from` to `to`, both
--- byte positions from 1, to `acc`, unfolded. A last odd byte counts as
--- the high byte of a word whose low byte is zero. Each 32-bit word read
--- counts as its two halves, since 2^16 is 1 modulo 0xffff.
local function add(data: string, from: integer, to: integer, acc: integer): integer
  local i = from
  while i + 31 <= to do
    local a, b, c, d, e, f, g, h = string.unpack(WORDS8, data, i)
    acc = acc + a + b + c + d + e + f + g + h
    i = i + 32
  end
  while i + 3 <= to do
    acc = acc + string.unpack(">I4", data, i)
    i = i + 4
  end
  if i + 1 <= to then
    acc = acc + string.unpack(">I2", data, i)
    i = i + 2
  end
  if i == to then acc = acc + (string.byte(data, i)! << 8) end
  return acc
end

--- `acc` folded to 16 bits, end-around carry included.
local function fold(acc: integer): integer
  while acc > 0xffff do
    acc = (acc & 0xffff) + (acc >> 16)
  end
  return acc
end

--- The ones' complement sum of `data`'s 16-bit words, from `from` (1 by
--- default) to `to` (its end by default), added to `sum` (0 by default):
--- a running sum, which [`Packet.checksum`] complements. Chain calls to sum
--- pieces, each but the last of an even length.
function Packet.sum(data: string, sum?: integer, from?: integer, to?: integer): integer
  return fold(add(data, from or 1, to or #data, sum or 0))
end

--- The Internet checksum of `data` with `sum` (0 by default) added
--- first: the complement of their ones' complement sum, as a header
--- carries it. A packet whose checksum field holds its checksum sums to
--- 0xffff, so `Packet.checksum(whole) == 0` checks it.
function Packet.checksum(data: string, sum?: integer): integer
  return (~fold(add(data, 1, #data, sum or 0))) & 0xffff
end

--- The sum of a transport's pseudo-header (RFC 768, RFC 8200 8.1) for a
--- segment of `length` bytes of `protocol` from `source` to
--- `destination` (each an address's bytes), to give [`Packet.checksum`] as
--- its `sum`.
function Packet.pseudo(source: string, destination: string, protocol: integer, length: integer): integer
  local acc = add(source, 1, #source, 0)
  acc = add(destination, 1, #destination, acc)
  return fold(acc + protocol + (length >> 16) + (length & 0xffff))
end

--- The bytes of the numeric address `text`, 4 for IPv4 and 16 for IPv6,
--- or nil where it is no address ([`Net.tcp`] takes the same text).
function Packet.address(text: string): string?
  local bytes = Ip.address(text)
  if bytes == nil then return nil end
  return string.char(table.unpack(bytes))
end

--- The text of the address whose bytes `bytes` are: four decimal octets,
--- or IPv6 in RFC 5952's form. Raises for a length other than 4 or 16.
function Packet.text(bytes: string): string
  if #bytes == 4 then
    local a, b, c, d = string.unpack("BBBB", bytes)
    return ("%d.%d.%d.%d"):format(a, b, c, d)
  end
  if #bytes ~= 16 then error("packet: an address is 4 or 16 bytes, not " .. tostring(#bytes), 2) end
  return Ip.ipv6_text({ string.byte(bytes, 1, 16) })
end

--- The IPv4 header of `packet`, nil and why where it is none: too short,
--- a header length or total length that does not fit, a bad header
--- checksum, a fragment (one with more to come or an offset), which
--- nothing here reassembles, a malformed option, or a source route.
local function parse4(packet: string): (Packet.Header) | (nil, string)
  local n = #packet
  if n < 20 then return nil, "shorter than an IPv4 header" end
  local first, total, flags, ttl, protocol = string.unpack(">BxI2xxI2BB", packet)
  local ihl = (first & 0x0f) * 4
  if ihl < 20 or ihl > n then return nil, "an IPv4 header length that does not fit" end
  if total < ihl or total > n then return nil, "an IPv4 total length that does not fit" end
  if fold(add(packet, 1, ihl, 0)) ~= 0xffff then return nil, "a bad IPv4 header checksum" end
  if flags & 0x3fff ~= 0 then return nil, "an IPv4 fragment" end
  -- A source route (LSRR 131, SSRR 137) names hops past this end, which
  -- routes nothing: it is dropped, as Linux drops one by default.
  local at = 21
  while at <= ihl do
    local kind = string.byte(packet, at)!
    if kind == 0 then break end
    if kind == 1 then
      at = at + 1
    else
      if kind == 131 or kind == 137 then return nil, "an IPv4 source route" end
      -- An option that runs past the header hides what follows it, a
      -- source route too: it is dropped, as Linux's ip_options_compile
      -- drops one.
      if at + 1 > ihl then return nil, "a malformed IPv4 option" end
      local len = string.byte(packet, at + 1)!
      if len < 2 or at + len - 1 > ihl then return nil, "a malformed IPv4 option" end
      at = at + len
    end
  end
  return {
    version = 4, source = packet:sub(13, 16), destination = packet:sub(17, 20), protocol = protocol,
    hops = ttl, payload = packet:sub(ihl + 1, total),
  }
end

--- The IPv6 header of `packet`, its extension headers stepped over, nil
--- and why where it is none: too short, a payload length past the
--- packet, an extension header that runs past it, a hop-by-hop header
--- not first, a routing header with segments left, or a fragment.
local function parse6(packet: string): (Packet.Header) | (nil, string)
  local n = #packet
  if n < 40 then return nil, "shorter than an IPv6 header" end
  local length, next_header, hops = string.unpack(">I2BB", packet, 5)
  local stop = 40 + length
  if stop > n then return nil, "an IPv6 payload length past the packet" end
  local at = 41
  while SKIPPED[next_header] == true do
    if at + 1 > stop then return nil, "an IPv6 extension header past the packet" end
    local following, size = string.unpack("BB", packet, at)
    -- Hop-by-hop options come first or not at all (RFC 8200 4.1).
    if next_header == HOP_BY_HOP and at ~= 41 then
      return nil, "an IPv6 hop-by-hop header not first"
    end
    if next_header == ROUTING then
      -- Segments left: this end is not the last of the route, and
      -- routes nothing (RFC 8200 4.4).
      if at + 3 > stop then return nil, "an IPv6 extension header past the packet" end
      if string.byte(packet, at + 3)! ~= 0 then
        return nil, "an IPv6 routing header with segments left"
      end
    end
    next_header = following
    at = at + (size + 1) * 8
    if at > stop + 1 then return nil, "an IPv6 extension header past the packet" end
  end
  if next_header == FRAGMENT then return nil, "an IPv6 fragment" end
  return {
    version = 6, source = packet:sub(9, 24), destination = packet:sub(25, 40), protocol = next_header,
    hops = hops, payload = packet:sub(at, stop),
  }
end

--- The header of the IP packet `packet`, as [`Packet.Header`] says; nil
--- and why where it is no packet this module reads: of another version,
--- cut short, with lengths that disagree, an IPv4 header whose checksum
--- is wrong, a fragment, or a source route. A transport's own checksum is the
--- transport's to check.
function Packet.parse(packet: string): (Packet.Header) | (nil, string)
  if #packet < 1 then return nil, "an empty packet" end
  local version = string.byte(packet, 1)! >> 4
  if version == 4 then return parse4(packet) end
  if version == 6 then return parse6(packet) end
  return nil, "IP version " .. tostring(version)
end

--- An IPv4 packet of `payload` from `source` to `destination` (4 bytes
--- each) carrying `protocol`, its TTL `hops` (64 by default) and the
--- header's checksum filled in; nothing in the payload is changed, so a
--- transport's checksum is its own to fill in. Raises for a payload
--- past what one packet holds.
function Packet.ipv4(source: string, destination: string, protocol: integer, payload: string,
                     hops?: integer): string
  local total = 20 + #payload
  if total > 0xffff then error("packet: an IPv4 packet holds at most 65515 bytes of payload", 2) end
  local head = string.pack(">BBI2I2I2BBI2", 0x45, 0, total, 0, 0x4000, hops or 64, protocol, 0) ..
    source .. destination
  local sum = Packet.checksum(head)
  return head:sub(1, 10) .. string.pack(">I2", sum) .. head:sub(13) .. payload
end

--- An IPv6 packet of `payload` from `source` to `destination` (16 bytes
--- each), its next header `protocol` and hop limit `hops` (64 by
--- default). Raises for a payload past 65535 bytes.
function Packet.ipv6(source: string, destination: string, protocol: integer, payload: string,
                     hops?: integer): string
  if #payload > 0xffff then
    error("packet: an IPv6 packet holds at most 65535 bytes of payload", 2)
  end
  return string.pack(">I4I2BB", 0x60000000, #payload, protocol, hops or 64) .. source .. destination .. payload
end

--- A packet of `payload` from `source` to `destination`, IPv4 or IPv6 by
--- the length of the addresses, as [`Packet.ipv4`] and [`Packet.ipv6`]
--- write one.
function Packet.ip(source: string, destination: string, protocol: integer, payload: string, hops?: integer): string
  if #source == 4 then return Packet.ipv4(source, destination, protocol, payload, hops) end
  return Packet.ipv6(source, destination, protocol, payload, hops)
end

return Packet
