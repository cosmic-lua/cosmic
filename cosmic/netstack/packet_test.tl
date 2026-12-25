--- The Internet checksum against RFC 1071's example and an IPv4 header
--- of known checksum; packets Linux wrote (a TCP SYN and a UDP datagram
--- its TUN device handed out, checksums the kernel's) read back; and a
--- stack's answers to them: a SYN-ACK, a reset, an echo reply.

local Codec = require("cosmic.codec")
local NetstackFixture = require("internal.build.netstack_fixture")
local Packet = require("cosmic.netstack.packet")
local tcp = require("cosmic.netstack.tcp")

--- A SYN Linux sent from 100.64.0.1:36014 to 100.64.0.5:8080: MSS 1460,
--- SACK permitted, timestamps, window scale 10.
local LINUX_SYN <const> = "4500003c8ab840004006e77d64400001644000058cae1f90364435ca00000000a002faf0dd120000" ..
  "020405b40402080a1c5b72cb000000000103030a"
--- A UDP datagram Linux sent from 100.64.0.1:52204 to 100.64.0.5:5353: "hello".
local LINUX_UDP <const> = "45000021af0640004011c33f6440000164400005cbec14e9000d12a668656c6c6f"

local function bytes(hex: string): string
  return assert(Codec.unhex(hex))
end

--- A transport's checksum over its header and its data in place checks
--- in the whole, under a pseudo-header but for ICMP over IPv4, and UDP's
--- is never 0.
local function test_a_transport_checksum_checks()
  local hosts = {
    { "100.64.0.1", "100.64.0.2" }, { "fd7a:115c:a1e0::1", "fd7a:115c:a1e0::2" },
  }
  for _, pair in ipairs(hosts) do
    local source, destination = Packet.address(pair[1]!)!, Packet.address(pair[2]!)!
    for _, size in ipairs({ 0, 1, 2, 101 }) do
      local data = ("x"):rep(size)
      local check = Packet.transport(source, destination, Packet.TCP, "head\0\0", "ab" .. data .. "c", 3, 2 + size)
      local whole = "head" .. string.pack(">I2", check) .. data
      assert(Packet.checksum(whole, Packet.pseudo(source, destination, Packet.TCP, #whole)) == 0, tostring(size))
    end
  end
  -- ICMP over IPv4 sums no pseudo-header.
  local source, destination = Packet.address("100.64.0.1")!, Packet.address("100.64.0.2")!
  local echo = Packet.transport(source, destination, Packet.ICMP, "\0\0\0\0", "ping", 1, 4)
  assert(Packet.checksum("\0\0" .. string.pack(">I2", echo) .. "ping") == 0)
  -- Data that brings the sum to 0xffff: 0 would say there is none.
  local head = "\0\0"
  local left = Packet.checksum(head, Packet.pseudo(source, destination, Packet.UDP, 4))
  local data = string.pack(">I2", left)
  assert(Packet.transport(source, destination, Packet.UDP, head, data, 1, 2) == 0xffff)
  assert(Packet.transport(source, destination, Packet.TCP, head, string.pack(">I2", left + Packet.UDP - Packet.TCP), 1, 2) == 0)
end

local function test_the_checksum_matches_rfc_1071s_example()
  -- RFC 1071 3: the words 0001 f203 f4f5 f6f7 sum to ddf2.
  local data = bytes("0001f203f4f5f6f7")
  assert(Packet.sum(data) == 0xddf2, ("%x"):format(Packet.sum(data)))
  assert(Packet.checksum(data) == 0x220d)
  -- An odd length counts its last byte as a word's high byte.
  assert(Packet.sum(bytes("0001f203f4f5f6f7aa")) == Packet.sum(bytes("0001f203f4f5f6f7aa00")))
  -- A sum taken in pieces of even length is the sum of the whole.
  local long = string.rep("\x12\x34\xab\xcd\xff", 40)
  assert(Packet.sum(long:sub(51), Packet.sum(long:sub(1, 50))) == Packet.sum(long))
end

local function test_an_ipv4_header_of_known_checksum()
  -- The header of an example packet whose checksum is b861.
  local header = bytes("450000730000400040110000c0a80001c0a800c7")
  assert(Packet.checksum(header) == 0xb861)
  local built = Packet.ipv4(bytes("c0a80001"), bytes("c0a800c7"), 17, string.rep("\0", 95))
  assert(built:sub(1, 20) == bytes("450000730000400040110000c0a80001c0a800c7"):sub(1, 10) .. "\xb8\x61" ..
      bytes("c0a80001c0a800c7"))
  assert(Packet.checksum(built:sub(1, 20)) == 0)
end

local function test_packets_linux_wrote_read_back()
  local syn = assert(Packet.parse(bytes(LINUX_SYN)))
  assert(syn.version == 4 and syn.protocol == Packet.TCP and syn.hops == 64)
  assert(Packet.text(syn.source) == "100.64.0.1" and Packet.text(syn.destination) == "100.64.0.5")
  assert(Packet.checksum(Packet.payload(syn), Packet.pseudo(syn.source, syn.destination, Packet.TCP, #Packet.payload(syn))) == 0)
  local segment = assert(tcp.parse(Packet.payload(syn)))
  assert(segment.source_port == 36014 and segment.destination_port == 8080)
  assert(segment.flags == tcp.SYN and segment.mss == 1460 and segment.scale == 10 and tcp.data(segment) == "")
  local udp = assert(Packet.parse(bytes(LINUX_UDP)))
  assert(udp.protocol == Packet.UDP and Packet.payload(udp):sub(9) == "hello")
  assert(Packet.checksum(Packet.payload(udp), Packet.pseudo(udp.source, udp.destination, Packet.UDP, #Packet.payload(udp))) == 0)
end

local function test_a_stack_answers_linuxs_syn()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.5" }, seed = 1 })
  -- No listener: a reset that acks the SYN.
  stack:input(bytes(LINUX_SYN))
  local out = NetstackFixture.sent(stack)
  assert(#out == 1)
  local reply = assert(Packet.parse(out[1]!))
  assert(Packet.text(reply.destination) == "100.64.0.1")
  assert(Packet.checksum(Packet.payload(reply), Packet.pseudo(reply.source, reply.destination, Packet.TCP, #Packet.payload(reply))) ==
      0)
  local rst = assert(tcp.parse(Packet.payload(reply)))
  assert(rst.flags == (tcp.RST | tcp.ACK) and rst.ack == 0x364435cb and rst.destination_port == 36014)
  -- A listener: a SYN-ACK with this end's MSS and window scale.
  assert(stack:listen(8080))
  stack:input(bytes(LINUX_SYN))
  out = NetstackFixture.sent(stack)
  assert(#out == 1)
  local answer = assert(tcp.parse(Packet.payload(assert(Packet.parse(out[1]!)))))
  assert(answer.flags == (tcp.SYN | tcp.ACK) and answer.ack == 0x364435cb, tostring(answer.flags))
  assert(answer.mss == 1240 and answer.scale ~= nil)
  -- The same SYN again (the SYN-ACK was lost): the SYN-ACK again.
  stack:input(bytes(LINUX_SYN))
  local again = assert(tcp.parse(Packet.payload(assert(Packet.parse(NetstackFixture.sent(stack)[1]!)))))
  assert(again.flags == (tcp.SYN | tcp.ACK) and again.seq == answer.seq)
end

--- An echo request of `kind` from `source` to `destination` (bytes),
--- its checksum filled in.
local function echo(source: string, destination: string, kind: integer, rest: string): string
  local protocol = if #source == 4 then Packet.ICMP else Packet.ICMPV6 end
  local pseudo = if #source == 4 then 0 else Packet.pseudo(source, destination, protocol, 4 + #rest) end
  local check = Packet.checksum(string.pack("BBI2", kind, 0, 0) .. rest, pseudo)
  return Packet.ip(source, destination, protocol, string.pack(">BBI2", kind, 0, check) .. rest)
end

--- A ping: from and to, and the types of its request and reply.
local record Ping
  from: string
  to: string
  request: integer
  reply: integer
end

local function test_a_stack_answers_a_ping_over_both_families()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.5", "fd7a:115c:a1e0::5" } })
  local pings: {Ping} = {
    { from = "100.64.0.1", to = "100.64.0.5", request = 8, reply = 0 },
    { from = "fd7a:115c:a1e0::1", to = "fd7a:115c:a1e0::5", request = 128, reply = 129 },
  }
  for _, case in ipairs(pings) do
    local source = assert(Packet.address(case.from))
    local destination = assert(Packet.address(case.to))
    local rest = string.pack(">I2I2", 0x1234, 7) .. "ping data"
    stack:input(echo(source, destination, case.request, rest))
    local out = NetstackFixture.sent(stack)
    assert(#out == 1, case.from)
    local reply = assert(Packet.parse(out[1]!))
    assert(reply.source == destination and reply.destination == source)
    local pseudo = if #source == 4 then 0 else
      Packet.pseudo(reply.source, reply.destination, reply.protocol, #Packet.payload(reply)) end
    assert(Packet.checksum(Packet.payload(reply), pseudo) == 0, "the reply's checksum holds")
    assert(string.byte(Packet.payload(reply), 1) == case.reply and Packet.payload(reply):sub(5) == rest)
  end
  -- A request with a bad checksum is dropped.
  local bad = echo(assert(Packet.address("100.64.0.1")), assert(Packet.address("100.64.0.5")), 8, "abcd")
  bad = bad:sub(1, -2) .. "e"
  stack:input(bad)
  assert(#NetstackFixture.sent(stack) == 0 and stack.counts.why == "a bad ICMP checksum", stack.counts.why)
end

local function test_malformed_packets_are_dropped_and_said_why()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.5" } })
  local syn = bytes(LINUX_SYN)
  local cases: {{string}} = {
    { "", "an empty packet" },
    { "\x45" .. string.rep("\0", 10), "shorter than an IPv4 header" },
    { syn:sub(1, 30), "an IPv4 total length that does not fit" },
    { syn:sub(1, 11) .. "\0" .. syn:sub(13), "a bad IPv4 header checksum" },
    { syn:sub(1, -2) .. "\xff", "a bad TCP checksum" },
    { "\x75" .. syn:sub(2), "IP version 7" },
  }
  for _, case in ipairs(cases) do
    stack:input(case[1]!)
    assert(stack.counts.why == case[2], case[2]! .. ": " .. stack.counts.why)
  end
  assert(stack.counts.dropped == #cases and #NetstackFixture.sent(stack) == 0)
  -- To another address.
  local other = Packet.ipv4(assert(Packet.address("100.64.0.1")), assert(Packet.address("100.64.0.9")), 6, "")
  stack:input(other)
  assert(stack.counts.why == "not to this stack")
end

local function test_a_source_route_or_a_misplaced_header_is_refused()
  local a4, b4 = assert(Packet.address("100.64.0.1")), assert(Packet.address("100.64.0.5"))
  -- An IPv4 header with a loose source route (LSRR, 131) among its options.
  local options = string.pack("BBBI4B", 131, 7, 4, 0x0a000001, 0)
  local head = string.pack(">BBI2I2I2BBI2", 0x47, 0, 28, 0, 0x4000, 64, 6, 0) .. a4 .. b4 .. options
  head = head:sub(1, 10) .. string.pack(">I2", Packet.checksum(head)) .. head:sub(13)
  local _, why = Packet.parse(head)
  assert(tostring(why) == "an IPv4 source route", tostring(why))
  -- The same source route behind an option whose length is 0, which once
  -- ended the walk before it: the bad option drops the packet.
  local hidden = string.pack("BBBB", 7, 0, 0, 0) .. options
  local behind = string.pack(">BBI2I2I2BBI2", 0x48, 0, 32, 0, 0x4000, 64, 6, 0) .. a4 .. b4 .. hidden
  behind = behind:sub(1, 10) .. string.pack(">I2", Packet.checksum(behind)) .. behind:sub(13)
  local _, malformed = Packet.parse(behind)
  assert(tostring(malformed) == "a malformed IPv4 option", tostring(malformed))
  --- `options` (a multiple of 4 bytes) in an IPv4 header, its checksum filled.
  local function with(opts: string): string
    local h = string.pack(">BBI2I2I2BBI2", 0x40 | (5 + #opts // 4), 0, 20 + #opts, 0, 0x4000, 64, 6, 0) .. a4 .. b4 .. opts
    return h:sub(1, 10) .. string.pack(">I2", Packet.checksum(h)) .. h:sub(13)
  end
  -- An option past the header's end, and a kind with no length byte left.
  for _, bad in ipairs({ string.pack("BBBB", 7, 9, 0, 0), string.pack("BBBB", 1, 1, 1, 7) }) do
    local _, past = Packet.parse(with(bad))
    assert(tostring(past) == "a malformed IPv4 option", tostring(past))
  end
  -- NOPs, an end and padding, and an option that fills the header, read.
  for _, good in ipairs({ string.pack("BBBB", 1, 1, 0, 0), string.pack("BBBBBBBB", 7, 8, 4, 0, 0, 0, 0, 0) }) do
    assert(Packet.parse(with(good)))
  end
  local a6, b6 = assert(Packet.address("fd7a:115c:a1e0::1")), assert(Packet.address("fd7a:115c:a1e0::5"))
  --- An IPv6 packet whose extension headers are `ext`, the first `first`.
  local function v6(first: integer, ext: string): string
    return string.pack(">I4I2BB", 0x60000000, #ext, first, 64) .. a6 .. b6 .. ext
  end
  -- A routing header (type 4) with one segment left, then no next header.
  local routing = string.pack("BBBB", 59, 0, 4, 1) .. string.rep("\0", 4)
  local _, routed = Packet.parse(v6(43, routing))
  assert(tostring(routed) == "an IPv6 routing header with segments left", tostring(routed))
  -- None left: this end is the last, and it reads on.
  local done = assert(Packet.parse(v6(43, string.pack("BBBB", 59, 0, 4, 0) .. string.rep("\0", 4))))
  assert(done.protocol == 59)
  -- Hop-by-hop options after a destination options header.
  local late = string.pack("BB", 0, 0) .. string.rep("\0", 6) .. string.pack("BB", 59, 0) .. string.rep("\0", 6)
  local _, misplaced = Packet.parse(v6(60, late))
  assert(tostring(misplaced) == "an IPv6 hop-by-hop header not first", tostring(misplaced))
end

local function test_a_ping_whose_reply_is_past_the_mtu_is_dropped()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.5" } })
  local source, destination = assert(Packet.address("100.64.0.1")), assert(Packet.address("100.64.0.5"))
  stack:input(echo(source, destination, 8, string.rep("p", 1280)))
  assert(#NetstackFixture.sent(stack) == 0 and stack.counts.why == "an echo request whose reply is past the MTU",
    stack.counts.why)
  stack:input(echo(source, destination, 8, string.rep("p", 1280 - 28)))
  assert(#NetstackFixture.sent(stack) == 1)
end

--- Packet.header is the header Packet.ip writes before a payload of that
--- length, for both versions.
local function test_a_header_alone_is_the_one_ip_writes()
  local payload = string.rep("x", 1001)
  for _, pair in ipairs({ { "100.64.0.1", "100.64.0.2" }, { "fd7a:115c:a1e0::1", "fd7a:115c:a1e0::2" } }) do
    local source, destination = assert(Packet.address(pair[1]!)), assert(Packet.address(pair[2]!))
    local whole = Packet.ip(source, destination, Packet.TCP, payload, 9)
    local head = Packet.header(source, destination, Packet.TCP, #payload, 9)
    assert(head .. payload == whole, pair[1])
    local parsed = assert(Packet.parse(whole))
    assert(parsed.packet == whole and parsed.first == #head + 1 and parsed.last == #whole)
    assert(Packet.payload(parsed) == payload)
  end
end

--- A TCP segment read in place out of a padded packet takes its header
--- and data from the payload's bytes alone, not the padding.
local function test_a_segment_is_parsed_in_place_without_its_padding()
  local source, destination = assert(Packet.address("100.64.0.1")), assert(Packet.address("100.64.0.2"))
  local head = string.pack(">I2I2I4I4BBI2I2I2", 1000, 80, 7, 9, 6 << 4, 0x18, 512, 0, 0) ..
    string.pack(">BBI2", 2, 4, 1200)
  local packet = Packet.ip(source, destination, Packet.TCP, head .. "data") .. "pad!"
  local header = assert(Packet.parse(packet))
  assert(header.last == #packet - 4)
  local s = assert(tcp.parse(header.packet, header.first, header.last))
  assert(s.source_port == 1000 and s.destination_port == 80 and s.seq == 7 and s.ack == 9)
  assert(s.mss == 1200 and tcp.data(s) == "data", tcp.data(s))
  local _, why = tcp.parse(header.packet, header.first, header.first + 18)
  assert(why == "shorter than a TCP header")
end

--- A TCP packet with padding past its IP length is checked and read
--- over its own bytes alone: the stack answers it as it answers the
--- packet unpadded.
local function test_a_padded_syn_is_answered_as_the_bare_one()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.5" }, seed = 1 })
  stack:input(bytes(LINUX_SYN) .. "\1\2\3")
  local out = NetstackFixture.sent(stack)
  assert(#out == 1, "the padded SYN is answered")
  local rst = assert(tcp.parse(Packet.payload(assert(Packet.parse(out[1]!)))))
  assert(rst.flags == (tcp.RST | tcp.ACK) and rst.ack == 0x364435cb)
end

--- [`Packet.addresses`] gives what [`Packet.parse`] does of a packet's
--- addresses, and nil for one too short for them.
local function test_addresses_are_those_of_the_header()
  local v4 = Packet.header("\1\2\3\4", "\5\6\7\8", Packet.UDP, 5) .. "12345"
  local source, destination, length = Packet.addresses(v4)
  assert(source == "\1\2\3\4" and destination == "\5\6\7\8" and length == 25)
  local a, b = string.rep("a", 16), string.rep("b", 16)
  local v6 = Packet.header(a, b, Packet.UDP, 5) .. "12345"
  source, destination, length = Packet.addresses(v6)
  assert(source == a and destination == b and length == 45)
  -- The head alone will do.
  source, destination, length = Packet.addresses(v6:sub(1, 40))
  assert(source == a and destination == b and length == 45)
  for _, bad in ipairs({ "", "\x45", v4:sub(1, 19), v6:sub(1, 39), "\x55" .. v4:sub(2), "\x45\0\0\x13" .. v4:sub(5) }) do
    assert(Packet.addresses(bad) == nil, "taken: " .. bad)
  end
end

--- The queue holds nothing once a call is done, and keeps a few entries to
--- fill again, whatever went through it.
local function test_the_packet_queue_holds_only_what_waits()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.1" } })
  local request = echo("\100\64\0\2", "\100\64\0\1", 8, "\0\1\0\1hi")
  for _ = 1, 1000 do
    stack:input(request)
  end
  assert(#NetstackFixture.sent(stack) == 1000 and next(stack.out) == nil and #stack.spare == 1)
  -- A queue that never empties holds what waits alone.
  stack:send("\100\64\0\2", "head")
  for _ = 1, 1000 do
    stack:send("\100\64\0\2", "head")
    assert(stack:pop() == "head")
  end
  local held = 0
  for _ in pairs(stack.out) do
    held = held + 1
  end
  assert(held == 1, tostring(held) .. " held")
  assert(stack:pop() == "head" and next(stack.out) == nil)
  for _ = 1, 200 do
    stack:send("\100\64\0\2", "head")
  end
  stack:tick()
  assert(#NetstackFixture.sent(stack) == 200 and next(stack.out) == nil)
  assert(#stack.spare == 64, tostring(#stack.spare) .. " spare")
end

--- A queue entry filled again for a packet with no rest has none of the
--- one before, which may be another connection's data.
local function test_a_queue_entry_filled_again_keeps_nothing()
  local stack = NetstackFixture.held({ addresses = { "100.64.0.1" } })
  stack:send("\100\64\0\2", "head", "a secret", 3, 8)
  local head, rest, first, last = stack:pop()
  assert(head .. rest:sub(first, last) == "headsecret" and #stack.spare == 1)
  assert(stack.spare[1]!.head == "" and stack.spare[1]!.rest == "")
  stack:send("\100\64\0\3", "whole")
  assert(#stack.spare == 0)
  head, rest, first, last = stack:pop()
  assert(head == "whole" and rest == "" and first == 1 and last == 0)
end
