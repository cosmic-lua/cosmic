--- [`cosmic.tailnet.node_filter`]: incoming packets held to control's
--- rules as Go's wgengine/filter holds them, and the capabilities the
--- rules' grants give a peer.
local Bench = require("cosmic.bench")
local Clock = require("cosmic.clock")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local NodeFilter = require("cosmic.tailnet.node_filter")
local Packet = require("cosmic.netstack.packet")
local Test = require("cosmic.test")

Test.policy{}

local SELF <const> = "100.64.0.1"
local SYN <const> = 0x02
local ACK <const> = 0x10

local function rules(text: string): {Json.Value}
  return Json.decode_array(text)!
end

--- The header of a packet from `source` to `destination` carrying `payload`.
local function header(source: string, destination: string, protocol: integer, payload: string): Packet.Header
  local packet = Packet.ip(assert(Packet.address(source)), assert(Packet.address(destination)), protocol, payload)
  local parsed, why = Packet.parse(packet)
  assert(parsed ~= nil, why)
  return parsed
end

local function tcp(source: string, sport: integer, destination: string, dport: integer, flags: integer): Packet.Header
  return header(source, destination, Packet.TCP,
    string.pack(">I2I2I4I4BBI2I2I2", sport, dport, 0, 0, 0x50, flags, 65535, 0, 0))
end

local function udp(source: string, sport: integer, destination: string, dport: integer): Packet.Header
  return header(source, destination, Packet.UDP, string.pack(">I2I2I2I2", sport, dport, 8, 0))
end

--- A SYN opens only what a rule names, by source, port and protocol;
--- a segment that is no SYN rides on a connection and passes.
local function test_a_syn_needs_a_rule_and_the_rest_of_tcp_passes()
  local f = NodeFilter.new(rules('[{"SrcIPs":["100.64.0.2","100.64.0.10-100.64.0.20"],' ..
      '"DstPorts":[{"IP":"' .. SELF .. '","Ports":{"First":80,"Last":81}}],"IPProto":[6]}]'))
  assert(NodeFilter.allows_in(f, tcp("100.64.0.2", 5000, SELF, 80, SYN)))
  assert(NodeFilter.allows_in(f, tcp("100.64.0.15", 5000, SELF, 81, SYN)))
  assert(not NodeFilter.allows_in(f, tcp("100.64.0.2", 5000, SELF, 22, SYN)))
  assert(not NodeFilter.allows_in(f, tcp("100.64.0.3", 5000, SELF, 80, SYN)))
  assert(not NodeFilter.allows_in(f, tcp("100.64.0.21", 5000, SELF, 80, SYN)))
  assert(NodeFilter.allows_in(f, tcp("100.64.0.3", 22, SELF, 5000, SYN | ACK)))
  assert(NodeFilter.allows_in(f, tcp("100.64.0.3", 22, SELF, 5000, ACK)))
  -- The rule names TCP alone.
  assert(not NodeFilter.allows_in(f, udp("100.64.0.2", 5000, SELF, 80)))
end

--- UDP passes where a rule allows it, or where it answers a datagram the
--- node sent; no rules at all let in nothing else.
local function test_udp_replies_pass_and_no_rules_allow_nothing_new()
  local f = NodeFilter.new({})
  assert(not NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 40000)))
  assert(not NodeFilter.allows_in(f, tcp("100.64.0.2", 5000, SELF, 80, SYN)))
  NodeFilter.note_out(f, udp(SELF, 40000, "100.64.0.2", 53).packet)
  assert(NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 40000)))
  assert(not NodeFilter.allows_in(f, udp("100.64.0.2", 54, SELF, 40000)))
  assert(not NodeFilter.allows_in(f, udp("fd7a:115c:a1e0::2", 53, "fd7a:115c:a1e0::1", 40000)))
  NodeFilter.note_out(f, udp("fd7a:115c:a1e0::1", 40000, "fd7a:115c:a1e0::2", 53).packet)
  assert(NodeFilter.allows_in(f, udp("fd7a:115c:a1e0::2", 53, "fd7a:115c:a1e0::1", 40000)))
  -- New rules keep the flows sent.
  local renewed = NodeFilter.renew(f, rules('[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]}]'))
  assert(NodeFilter.allows_in(renewed, udp("100.64.0.2", 53, SELF, 40000)))
  assert(NodeFilter.allows_in(renewed, udp("fd7a:115c:a1e0::2", 1, "fd7a:115c:a1e0::1", 2)))
end

--- An echo request needs a rule that opens some port to the address; an
--- echo reply always passes.
local function test_icmp_echo()
  local f = NodeFilter.new(rules('[{"SrcIPs":["100.64.0.0/16"],"DstPorts":[{"IP":"*","Ports":{"First":22,"Last":22}}]}]'))
  local request = string.pack(">BBI2I2I2", 8, 0, 0, 1, 1)
  local reply = string.pack(">BBI2I2I2", 0, 0, 0, 1, 1)
  assert(NodeFilter.allows_in(f, header("100.64.0.2", SELF, Packet.ICMP, request)))
  assert(not NodeFilter.allows_in(f, header("100.65.0.2", SELF, Packet.ICMP, request)))
  assert(NodeFilter.allows_in(f, header("100.65.0.2", SELF, Packet.ICMP, reply)))
end

--- A grant's capabilities go to a source its rule names, at a
--- destination the grant names; values of two grants join.
local function test_caps_of_grants()
  local f = NodeFilter.new(rules('[{"SrcIPs":["100.64.0.2"],"CapGrant":[' ..
      '{"Dsts":["100.64.0.1/32"],"CapMap":{"example.com/cap/admin":[{"level":"all"}]}},' ..
      '{"Dsts":["100.64.0.0/10"],"CapMap":{"example.com/cap/admin":[{"level":"some"}]},"Caps":["old"]},' ..
      '{"Dsts":["100.64.0.9/32"],"CapMap":{"example.com/cap/other":[]}}]}]'))
  local caps = NodeFilter.caps(f, assert(Packet.address("100.64.0.2")), assert(Packet.address(SELF)))
  local admin = assert(caps["example.com/cap/admin"])
  assert(#admin == 2 and Json.encode(admin)! == '[{"level":"all"},{"level":"some"}]')
  assert(caps["old"] ~= nil and #caps["old"]! == 0)
  assert(caps["example.com/cap/other"] == nil)
  local none = NodeFilter.caps(f, assert(Packet.address("100.64.0.3")), assert(Packet.address(SELF)))
  assert(next(none) == nil)
end

--- ICMP errors pass as Go's IsError takes them (IPv4 3, 11, 12; IPv6 1
--- to 4), others only where a rule opens a port of the address, of
--- any protocol; a message cut short of its header is no reply.
local function test_icmp_errors_are_those_go_takes()
  local f = NodeFilter.new(rules('[{"SrcIPs":["100.64.0.2"],"DstPorts":[{"IP":"' .. SELF ..
      '","Ports":{"First":22,"Last":22}}],"IPProto":[6]}]'))
  local function icmp(source: string, kind: integer): Packet.Header
    return header(source, SELF, Packet.ICMP, string.pack(">BBI2I4", kind, 0, 0, 0))
  end
  local function icmp6(kind: integer): Packet.Header
    return header("fd7a:115c:a1e0::9", "fd7a:115c:a1e0::1", Packet.ICMPV6, string.pack(">BBI2I4", kind, 0, 0, 0))
  end
  for _, kind in ipairs({ 3, 11, 12 }) do
    assert(NodeFilter.allows_in(f, icmp("100.64.0.9", kind)), tostring(kind))
  end
  for _, kind in ipairs({ 4, 5, 8 }) do
    assert(not NodeFilter.allows_in(f, icmp("100.64.0.9", kind)), tostring(kind))
  end
  -- A rule of TCP alone opens ICMP to its address, as Go's matchIPsOnly.
  assert(NodeFilter.allows_in(f, icmp("100.64.0.2", 8)))
  for _, kind in ipairs({ 1, 2, 3, 4, 129 }) do
    assert(NodeFilter.allows_in(f, icmp6(kind)), tostring(kind))
  end
  for _, kind in ipairs({ 0, 5, 100, 128, 135 }) do
    assert(not NodeFilter.allows_in(f, icmp6(kind)), tostring(kind))
  end
  assert(not NodeFilter.allows_in(f, header("100.64.0.9", SELF, Packet.ICMP, string.pack(">BB", 0, 0))))
end

--- A protocol with no ports passes only a rule that names it and opens
--- every port, as Go's matchProtoAndIPsOnlyIfAllPorts.
local function test_a_portless_protocol_needs_every_port_open()
  local gre = 47
  local some = NodeFilter.new(rules('[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":1,"Last":65535}}],' ..
      '"IPProto":[47]}]'))
  assert(not NodeFilter.allows_in(some, header("100.64.0.2", SELF, gre, "data")))
  local all = NodeFilter.new(rules('[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}],' ..
      '"IPProto":[47]}]'))
  assert(NodeFilter.allows_in(all, header("100.64.0.2", SELF, gre, "data")))
end

--- A prefix with bits set past its length names nothing, as Go refuses
--- it; an IPProto list of no protocol allows none, not the default.
local function test_bad_prefixes_and_protocols_open_nothing()
  local f = NodeFilter.new(rules('[{"SrcIPs":["100.64.0.2/16"],"DstPorts":[{"IP":"*","Ports":{"First":0,' ..
      '"Last":65535}}]},{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}],' ..
      '"IPProto":["tcp",300]}]'))
  assert(not NodeFilter.allows_in(f, tcp("100.64.0.3", 5000, SELF, 80, SYN)))
  assert(not NodeFilter.allows_in(f, udp("100.64.9.9", 5000, SELF, 80)))
end

--- The UDP flows are kept as an LRU: a reply refreshes its flow, so 512
--- newer flows push out the one not answered, not the one answered.
local function test_udp_flows_are_least_recently_used()
  local f = NodeFilter.new({})
  NodeFilter.note_out(f, udp(SELF, 1000, "100.64.0.2", 53).packet)
  NodeFilter.note_out(f, udp(SELF, 1001, "100.64.0.2", 53).packet)
  assert(NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 1000)))
  for port = 2000, 2000 + 510 do
    NodeFilter.note_out(f, udp(SELF, port, "100.64.0.3", 53).packet)
  end
  assert(NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 1000)))
  assert(not NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 1001)))
  assert(NodeFilter.allows_in(f, udp("100.64.0.3", 53, SELF, 2000)))
end

--- A new flow past the 512 costs the same whatever a peer sent before
--- it: 100,000 replies to two flows leave nothing to walk when those two
--- are the oldest and go. Counted in VM instructions, not time.
local function test_a_new_flow_costs_no_walk_of_the_replies_before_it()
  local f = NodeFilter.new({})
  local function send(port: integer)
    NodeFilter.note_out(f, udp(SELF, port, "100.64.0.2", 53).packet)
  end
  send(1000)
  send(1001)
  local first, second = udp("100.64.0.2", 53, SELF, 1000), udp("100.64.0.2", 53, SELF, 1001)
  for _ = 1, 50000 do
    assert(NodeFilter.allows_in(f, first) and NodeFilter.allows_in(f, second))
  end
  for port = 2000, 2509 do
    send(port)
  end
  local fresh = { udp(SELF, 3000, "100.64.0.2", 53).packet, udp(SELF, 3001, "100.64.0.2", 53).packet }
  local held, why = Fuzz.replay({
    name = "a new flow", budget = 2000, gen = function(_: Fuzz.Source): string return "" end,
    check = function(_: string): boolean, string
      for _, packet in ipairs(fresh) do
        NodeFilter.note_out(f, packet)
      end
      return true, ""
    end,
  }, "")
  assert(held, why)
  assert(not NodeFilter.allows_in(f, first) and not NodeFilter.allows_in(f, second), "the oldest two went")
  assert(NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 2000)))
  assert(NodeFilter.allows_in(f, udp("100.64.0.2", 53, SELF, 3001)))
end

--- The rules of a big tailnet: four rules to SELF, each naming `n`
--- peers by address (control expands a group so), none of them 100.127.255.254.
local function many_sources(n: integer): {Json.Value}
  local out: mut {Json.Value} = {}
  for r = 1, 4 do
    local sources: mut {Json.Value} = {}
    for i = 1, n do
      sources[#sources + 1] = ("100.%d.%d.%d"):format(64 + r, i // 256, i % 256)
    end
    sources[#sources + 1] = "10.0.0.0/8"
    sources[#sources + 1] = "fd7a:115c:a1e0::/48"
    out[#out + 1] = { SrcIPs = sources, DstPorts = { { IP = SELF, Ports = { First = 0, Last = 65535 } } } }
  end
  return out
end

--- Nanoseconds the fastest of 5 rounds of `count` denied packets took.
local function denied_ns(f: NodeFilter.Filter, count: integer): integer
  local stranger = udp("100.127.255.254", 5000, SELF, 80)
  local best = math.maxinteger
  for _ = 1, 5 do
    local start = Clock.monotonic_ns()
    for _ = 1, count do
      assert(not NodeFilter.allows_in(f, stranger))
    end
    best = math.min(best, Clock.monotonic_ns() - start)
  end
  return best
end

--- A packet from a peer no rule names costs about the same whatever the
--- number of sources the rules name: a lookup per prefix length, not a
--- scan (a scan of 4 x 20000 took about 8 ms a packet).
local function test_a_denied_packet_costs_no_scan_of_the_sources()
  local small = NodeFilter.new(many_sources(10))
  local big = NodeFilter.new(many_sources(20000))
  assert(NodeFilter.allows_in(big, udp("100.65.78.32", 5000, SELF, 80)))
  assert(NodeFilter.allows_in(big, udp("10.9.9.9", 5000, SELF, 80)))
  local few, lots = denied_ns(small, 2000), denied_ns(big, 2000)
  -- A scan would be some 2000 times slower; the bound leaves room for noise.
  assert(lots < few * 10 + Clock.ms(5), ("10 sources: %d ns, 20000 sources: %d ns"):format(few, lots))
end

--- A reply to one of two UDP flows the node sent, in turn, so that each moves to the end of the order.
local function bench_udp_reply(b: Bench.B)
  local f = NodeFilter.new({})
  local replies: mut {Packet.Header} = {}
  for i = 1, 2 do
    NodeFilter.note_out(f, udp(SELF, 1000 + i, "100.64.0.2", 53).packet)
    replies[i] = udp("100.64.0.2", 53, SELF, 1000 + i)
  end
  b.reset()
  for i = 1, b.n do
    local _ = NodeFilter.allows_in(f, replies[1 + i % 2]!)
  end
end

--- A denied UDP datagram against four rules of 2000 sources each: each call makes the filter again, and with 20000
--- that alone took a run past its time.
local function bench_denied_udp_many_sources(b: Bench.B)
  local f = NodeFilter.new(many_sources(2000))
  local stranger = udp("100.127.255.254", 5000, SELF, 80)
  b.reset()
  for _ = 1, b.n do
    local _ = NodeFilter.allows_in(f, stranger)
  end
end
