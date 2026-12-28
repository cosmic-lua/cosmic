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

local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local raw = require("internal.cosmic.hash")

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
    --- The packet parsed, whole.
    packet: string
    --- The index in `packet` of the transport's first byte, the
    --- payload's. [`Packet.payload`] copies the payload out; reading it
    --- in place copies nothing.
    first: integer
    --- The index of the payload's last byte: padding past the length
    --- the header gives is left out.
    last: integer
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

--- The ones' complement sum of `data`'s 16-bit words, from `from` (1 by
--- default) to `to` (its end by default), added to `sum` (0 by default):
--- a running sum, which [`Packet.checksum`] complements. Chain calls to sum
--- pieces, each but the last of an even length. Raises on a negative
--- `sum`, or a range not within `data` (`from` past `to` + 1).
function Packet.sum(data: string, sum?: integer, from?: integer, to?: integer): integer
  return raw.ones_sum(data, sum, from, to)
end

--- The Internet checksum of `data` with `sum` (0 by default) added
--- first: the complement of their ones' complement sum, as a header
--- carries it. A packet whose checksum field holds its checksum sums to
--- 0xffff, so `Packet.checksum(whole) == 0` checks it.
function Packet.checksum(data: string, sum?: integer): integer
  return (~raw.ones_sum(data, sum)) & 0xffff
end

--- The sum of a transport's pseudo-header (RFC 768, RFC 8200 8.1) for a
--- segment of `length` bytes of `protocol` from `source` to
--- `destination` (each an address's bytes), to give [`Packet.checksum`] as
--- its `sum`.
function Packet.pseudo(source: string, destination: string, protocol: integer, length: integer): integer
  local sum = raw.ones_sum(source) + protocol + (length >> 16) + (length & 0xffff)
  return raw.ones_sum(destination, sum)
end

--- The Internet checksum of a transport `protocol`'s `head`, its checksum
--- field zero, and then bytes `first` to `last` of `data`, sent from
--- `source` to `destination` (each an address's bytes): what goes in that
--- field. `head` is of an even length. ICMP's takes no pseudo-header (RFC
--- 792); UDP's is 0xffff where the sum gives 0, which would say none
--- (RFC 768). Raises for a range not within `data`, as [`Packet.sum`].
function Packet.transport(source: string, destination: string, protocol: integer, head: string, data: string,
                          first: integer, last: integer): integer
  local sum = 0
  if protocol ~= Packet.ICMP then
    sum = Packet.pseudo(source, destination, protocol, #head + last - first + 1)
  end
  local check = (~raw.ones_sum(data, raw.ones_sum(head, sum), first, last)) & 0xffff
  if check == 0 and protocol == Packet.UDP then return 0xffff end
  return check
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
  if #bytes ~= 16 then
    error("packet: address must be 4 or 16 bytes, not " .. tostring(#bytes), 2)
  end
  return Ip.ipv6_text({ string.byte(bytes, 1, 16) })
end

--- The IPv4 header of `packet`, nil and why where it is none: too short,
--- a header length or total length that does not fit, a bad header
--- checksum, a fragment (one with more to come or an offset), which
--- nothing here reassembles, a malformed option, or a source route.
local function parse4(packet: string): (Packet.Header) | (nil, Failure)
  local n = #packet
  if n < 20 then return nil, Failure.new("shorter than an IPv4 header") end
  local first, total, flags, ttl, protocol = string.unpack(">BxI2xxI2BB", packet)
  local ihl = (first & 0x0f) * 4
  if ihl < 20 or ihl > n then return nil, Failure.new("an IPv4 header length that does not fit") end
  if total < ihl or total > n then
    return nil, Failure.new("an IPv4 total length that does not fit")
  end
  if raw.ones_sum(packet, 0, 1, ihl) ~= 0xffff then
    return nil, Failure.new("a bad IPv4 header checksum")
  end
  if (flags & 0x3fff) ~= 0 then return nil, Failure.new("an IPv4 fragment") end
  -- A source route (LSRR 131, SSRR 137) names hops past this end, which
  -- routes nothing: it is dropped, as Linux drops one by default.
  local at = 21
  while at <= ihl do
    local kind = string.byte(packet, at)!
    if kind == 0 then break end
    if kind == 1 then
      at = at + 1
    else
      if kind == 131 or kind == 137 then return nil, Failure.new("an IPv4 source route") end
      -- An option that runs past the header hides what follows it, a
      -- source route too: it is dropped, as Linux's ip_options_compile
      -- drops one.
      if at + 1 > ihl then return nil, Failure.new("a malformed IPv4 option") end
      local len = string.byte(packet, at + 1)!
      if len < 2 or at + len - 1 > ihl then return nil, Failure.new("a malformed IPv4 option") end
      at = at + len
    end
  end
  return {
    version = 4, source = packet:sub(13, 16), destination = packet:sub(17, 20), protocol = protocol,
    hops = ttl, packet = packet, first = ihl + 1, last = total,
  }
end

--- The IPv6 header of `packet`, its extension headers stepped over, nil
--- and why where it is none: too short, a payload length past the
--- packet, an extension header that runs past it, a hop-by-hop header
--- not first, a routing header with segments left, or a fragment.
local function parse6(packet: string): (Packet.Header) | (nil, Failure)
  local n = #packet
  if n < 40 then return nil, Failure.new("shorter than an IPv6 header") end
  local length, next_header, hops = string.unpack(">I2BB", packet, 5)
  local stop = 40 + length
  if stop > n then return nil, Failure.new("an IPv6 payload length past the packet") end
  local at = 41
  while SKIPPED[next_header] == true do
    if at + 1 > stop then return nil, Failure.new("an IPv6 extension header past the packet") end
    local following, size = string.unpack("BB", packet, at)
    -- Hop-by-hop options come first or not at all (RFC 8200 4.1).
    if next_header == HOP_BY_HOP and at ~= 41 then
      return nil, Failure.new("an IPv6 hop-by-hop header not first")
    end
    if next_header == ROUTING then
      -- Segments left: this end is not the last of the route, and
      -- routes nothing (RFC 8200 4.4).
      if at + 3 > stop then return nil, Failure.new("an IPv6 extension header past the packet") end
      if string.byte(packet, at + 3)! ~= 0 then
        return nil, Failure.new("an IPv6 routing header with segments left")
      end
    end
    next_header = following
    at = at + (size + 1) * 8
    if at > stop + 1 then return nil, Failure.new("an IPv6 extension header past the packet") end
  end
  if next_header == FRAGMENT then return nil, Failure.new("an IPv6 fragment") end
  return {
    version = 6, source = packet:sub(9, 24), destination = packet:sub(25, 40), protocol = next_header,
    hops = hops, packet = packet, first = at, last = stop,
  }
end

--- The source and destination addresses' bytes of the IP packet
--- `packet`, and the length its header gives it, for a layer that routes
--- by address alone: nothing else of it is checked, and it may be cut
--- short after its fixed header. Nil where it is shorter than that, of
--- another version, or gives a length less than its header's.
function Packet.addresses(packet: string): (string, string, integer) | (nil)
  local version = (string.byte(packet, 1) or 0) >> 4
  if version == 4 and #packet >= 20 then
    local length = string.unpack(">I2", packet, 3)
    if length < 20 then return nil end
    return packet:sub(13, 16), packet:sub(17, 20), length
  elseif version == 6 and #packet >= 40 then
    return packet:sub(9, 24), packet:sub(25, 40), 40 + string.unpack(">I2", packet, 5)
  end
  return nil
end

--- The header of the IP packet `packet`, as [`Packet.Header`] says; nil
--- and why where it is no packet this module reads: of another version,
--- cut short, with lengths that disagree, an IPv4 header whose checksum
--- is wrong, a fragment, or a source route. A transport's own checksum is the
--- transport's to check.
function Packet.parse(packet: string): (Packet.Header) | (nil, Failure)
  if #packet < 1 then return nil, Failure.new("an empty packet") end
  local version = string.byte(packet, 1)! >> 4
  if version == 4 then return parse4(packet) end
  if version == 6 then return parse6(packet) end
  return nil, Failure.new("IP version " .. tostring(version))
end

--- The transport's bytes of `header`, copied out of its packet.
function Packet.payload(header: Packet.Header): string
  return header.packet:sub(header.first, header.last)
end

--- An IPv4 packet of `payload` from `source` to `destination` (4 bytes
--- each) carrying `protocol`, its TTL `hops` (64 by default) and the
--- header's checksum filled in; nothing in the payload is changed, so a
--- transport's checksum is its own to fill in. Raises for a payload
--- past what one packet holds.
function Packet.ipv4(source: string, destination: string, protocol: integer, payload: string,
                     hops?: integer): string
  if 20 + #payload > 0xffff then
    error("packet: an IPv4 packet holds at most 65515 bytes of payload", 2)
  end
  return Packet.header(source, destination, protocol, #payload, hops) .. payload
end

--- The IP header of a packet of `length` bytes of payload from `source`
--- to `destination`, IPv4 or IPv6 by the length of the addresses, as
--- [`Packet.ip`] writes it: what goes before a payload sent in pieces,
--- joined in one concatenation. Raises for a `length` past what one
--- packet holds.
function Packet.header(source: string, destination: string, protocol: integer, length: integer,
                       hops?: integer): string
  if #source == 4 then
    if 20 + length > 0xffff then
      error("packet: an IPv4 packet holds at most 65515 bytes of payload", 2)
    end
    local first = string.pack(">BBI2I2I2BB", 0x45, 0, 20 + length, 0, 0x4000, hops or 64, protocol)
    local sum = raw.ones_sum(destination, raw.ones_sum(source, raw.ones_sum(first)))
    return first .. string.pack(">I2", (~sum) & 0xffff) .. source .. destination
  end
  if length > 0xffff then
    error("packet: an IPv6 packet holds at most 65535 bytes of payload", 2)
  end
  return string.pack(">I4I2BB", 0x60000000, length, protocol, hops or 64) .. source .. destination
end

--- A packet of `payload` from `source` to `destination`, IPv4 or IPv6 by
--- the length of the addresses (4 or 16 bytes each), its protocol or
--- next header `protocol` and hop limit `hops` (64 by default). Raises
--- for a payload past what one packet holds: 65515 bytes for IPv4, 65535
--- for IPv6.
function Packet.ip(source: string, destination: string, protocol: integer, payload: string, hops?: integer): string
  if #source == 4 then return Packet.ipv4(source, destination, protocol, payload, hops) end
  if #payload > 0xffff then
    error("packet: an IPv6 packet holds at most 65535 bytes of payload", 2)
  end
  return Packet.header(source, destination, protocol, #payload, hops) .. payload
end

--- Whether `source`, an address's bytes, is none a peer could send
--- from: unspecified, "this network" (0/8), the loopback, multicast or
--- broadcast (224/4 and past), IPv6's ::/96 (unspecified, loopback,
--- IPv4-compatible) or IPv4-mapped ::ffff:0:0/96, or IPv6 multicast.
function Packet.martian(source: string): boolean
  local first = string.byte(source, 1)!
  if #source == 4 then return first == 0 or first == 127 or first >= 224 end
  if first == 0xff then return true end
  local prefix = source:sub(1, 10)
  if prefix ~= string.rep("\0", 10) then return false end
  local mark = source:sub(11, 12)
  return mark == "\0\0" or mark == "\xff\xff"
end

return Packet
