--- @public
--- Parses and builds IPv4 and IPv6 packet headers and computes Internet checksums (RFC 1071), including transport
--- pseudo-headers. [`cosmic.netstack`] reads and writes every packet through this module, and lower layers (such as
--- WireGuard choosing a peer by destination) read packets here too.
---
---     local Packet = require("cosmic.netstack.packet")
---     local header = assert(Packet.parse(bytes))
---     print(header.version, Packet.text(header.destination), header.protocol)
---
--- Addresses are stored as raw bytes: 4 for IPv4 and 16 for IPv6. [`Packet.address`] parses text into bytes and
--- [`Packet.text`] formats bytes back to text.

local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local raw = require("internal.cosmic.hash")

local record Packet
  --- Header fields parsed from an IP packet by [`Packet.parse`].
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
    --- The full packet that was parsed.
    packet: string
    --- Index in `packet` of the first byte of the transport payload. [`Packet.payload`] copies the payload out;
    --- reading it in place copies nothing.
    first: integer
    --- The index of the payload's last byte, excluding padding past the length the header gives.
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
--- IPv6 fragment header. Fragments are refused because this module does not reassemble them.
local FRAGMENT <const> = 44

--- Returns the ones' complement sum of the 16-bit words in `data` from `from` (default 1) to `to` (default end of
--- `data`), added to `sum` (default 0). [`Packet.checksum`] complements this running sum. Chain calls to sum pieces;
--- every piece except the last must have an even length. Raises if `sum` is negative or the range is outside `data`
--- (`from` past `to` + 1).
function Packet.sum(data: string, sum?: integer, from?: integer, to?: integer): integer
  return raw.ones_sum(data, sum, from, to)
end

--- Returns the Internet checksum of `data` with `sum` (default 0) added first: the complement of their ones'
--- complement sum, as carried in a header. A packet with a valid checksum sums to 0xffff, so
--- `Packet.checksum(whole) == 0` verifies it.
function Packet.checksum(data: string, sum?: integer): integer
  return (~raw.ones_sum(data, sum)) & 0xffff
end

--- Returns the ones' complement sum of a transport pseudo-header (RFC 768, RFC 8200 8.1) for a segment of `length`
--- bytes of `protocol` from `source` to `destination` (each as address bytes). Pass the result as `sum` to
--- [`Packet.checksum`].
function Packet.pseudo(source: string, destination: string, protocol: integer, length: integer): integer
  local sum = raw.ones_sum(source) + protocol + (length >> 16) + (length & 0xffff)
  return raw.ones_sum(destination, sum)
end

--- Returns the Internet checksum for a transport `protocol` segment from `source` to `destination` (each as address
--- bytes), covering `head` (with its checksum field zeroed) followed by bytes `first` to `last` of `data`. `head`
--- must have an even length. ICMP uses no pseudo-header (RFC 792). For UDP, a result of 0 becomes 0xffff because 0
--- means no checksum (RFC 768). Raises if the range is outside `data`, as [`Packet.sum`] does.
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

--- Returns the raw bytes of the numeric address `text` (4 for IPv4, 16 for IPv6), or nil if `text` is not a valid
--- address ([`Net.tcp`] accepts the same format).
function Packet.address(text: string): string?
  local bytes = Ip.address(text)
  if bytes == nil then return nil end
  return string.char(table.unpack(bytes))
end

--- Returns `bytes` formatted as an address: four decimal octets, or IPv6 in RFC 5952 form. Raises for a length other
--- than 4 or 16.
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

--- Returns the IPv4 header of `packet`, or nil and a failure if it is invalid: too short, a header or total length
--- that does not fit, a bad header checksum, a fragment (more-fragments flag or non-zero offset, since this module
--- does not reassemble fragments), a malformed option, or a source route.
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
  -- Drop a packet with a source route (LSRR 131, SSRR 137): the route names hops past this host, which does not route
  -- packets. Linux does the same by default.
  local at = 21
  while at <= ihl do
    local kind = string.byte(packet, at)!
    if kind == 0 then break end
    if kind == 1 then
      at = at + 1
    else
      if kind == 131 or kind == 137 then return nil, Failure.new("an IPv4 source route") end
      -- Drop a packet with an option that extends past the header, as Linux's ip_options_compile does: the option
      -- hides what follows it, which may be a source route.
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

--- Returns the IPv6 header of `packet` with extension headers skipped, or nil and a failure if it is invalid: too
--- short, a payload length past the packet, an extension header past the packet, a hop-by-hop header not first, a
--- routing header with segments left, or a fragment.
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
      -- Non-zero segments left means this host is not the final destination, and it does not route packets (RFC 8200
      -- 4.4).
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

--- Returns the source address bytes, destination address bytes, and header-declared length of `packet`, for layers
--- that route by address alone. Nothing else is validated, and `packet` may be truncated after its fixed header.
--- Returns nil if `packet` is shorter than the fixed header, has an unknown IP version, or declares a length smaller
--- than its header.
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

--- Returns the [`Packet.Header`] of `packet`, or nil and a failure if this module refuses it: unsupported IP version,
--- truncated packet, inconsistent lengths, bad IPv4 header checksum, fragment, or source route. Transport checksums
--- are left to the transport layer.
function Packet.parse(packet: string): (Packet.Header) | (nil, Failure)
  if #packet < 1 then return nil, Failure.new("an empty packet") end
  local version = string.byte(packet, 1)! >> 4
  if version == 4 then return parse4(packet) end
  if version == 6 then return parse6(packet) end
  return nil, Failure.new("IP version " .. tostring(version))
end

--- Returns a copy of the transport payload bytes from `header`.
function Packet.payload(header: Packet.Header): string
  return header.packet:sub(header.first, header.last)
end

--- Returns an IPv4 packet carrying `payload` from `source` to `destination` (4 bytes each) with `protocol`, TTL
--- `hops` (default 64), and the header checksum filled in. `payload` is unchanged, so the caller fills in any
--- transport checksum. Raises if `payload` exceeds what one packet holds.
function Packet.ipv4(source: string, destination: string, protocol: integer, payload: string,
                     hops?: integer): string
  if 20 + #payload > 0xffff then
    error("packet: an IPv4 packet holds at most 65515 bytes of payload", 2)
  end
  return Packet.header(source, destination, protocol, #payload, hops) .. payload
end

--- Returns the IP header for a packet with `length` bytes of payload from `source` to `destination`, using IPv4 or
--- IPv6 based on address length, as [`Packet.ip`] writes it. Use this before a payload sent in pieces. Raises if
--- `length` exceeds what one packet holds.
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

--- Returns an IPv4 or IPv6 packet (chosen by address length, 4 or 16 bytes each) carrying `payload` from `source` to
--- `destination` with `protocol` and hop limit `hops` (default 64). Raises if `payload` exceeds one packet's limit:
--- 65515 bytes for IPv4, 65535 for IPv6.
function Packet.ip(source: string, destination: string, protocol: integer, payload: string, hops?: integer): string
  if #source == 4 then return Packet.ipv4(source, destination, protocol, payload, hops) end
  if #payload > 0xffff then
    error("packet: an IPv6 packet holds at most 65535 bytes of payload", 2)
  end
  return Packet.header(source, destination, protocol, #payload, hops) .. payload
end

--- Returns true if `source` (address bytes) is a martian address that no peer can send from: unspecified, "this
--- network" (0/8), loopback, multicast or broadcast (224/4 and above), IPv6 ::/96 (unspecified, loopback,
--- IPv4-compatible), IPv4-mapped ::ffff:0:0/96, or IPv6 multicast.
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
