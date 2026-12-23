--- [`cosmic.tailnet.control_map`]: map responses applied in turn, each
--- kind of change as Go's controlclient mapSession applies it.
--- testdata/tailnet/control/headscale_map.jsonl holds the map messages a
--- local headscale sent, decompressed, one per line, with a tailscaled
--- peer that went down and up again; the peer's Hostinfo is cut short.
local ControlMap = require("cosmic.tailnet.control_map")
local type Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local TailKey = require("cosmic.tailnet.key")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "testdata/tailnet/control/headscale_map.jsonl", letters = "r" } } }

--- A key's text and bytes, the same for every run: byte `n` repeated.
local function node_key(n: integer): string
  return TailKey.public_text("node", string.rep(string.char(n), 32))
end

local function raw(n: integer): string
  return string.rep(string.char(n), 32)
end

--- A peer's JSON, its key byte `n` and ID `id`, with `more` fields.
local function peer(id: integer, n: integer, more?: string): string
  return ('{"ID":%d,"StableID":"n%d","Name":"peer%d.example.ts.net.","User":%d,"Key":"%s",' ..
    '"DiscoKey":"%s","Addresses":["100.64.0.%d/32"]%s}'):format(id, id, id, id, node_key(n),
      TailKey.public_text("disco", raw(n + 100)), id, if more ~= nil then "," .. more else "" end)
end

local SELF <const> = ('{"ID":1,"StableID":"self","Name":"me.example.ts.net.","User":1,"Key":"%s",' ..
  '"Machine":"%s","Addresses":["100.64.0.1/32","fd7a:115c:a1e0::1/128"],"HomeDERP":1,' ..
  '"Hostinfo":{"Hostname":"me","OS":"linux"}}'):format(node_key(1), TailKey.public_text("machine", raw(200)))

local FIRST <const> = ('{"Node":%s,"Peers":[%s,%s],"Domain":"example.ts.net",' ..
  '"DERPMap":{"Regions":{"1":{"RegionID":1,"RegionCode":"one","Nodes":[]},"9":null},' ..
  '"HomeParams":{"RegionScore":{"1":0.5}}},' ..
  '"UserProfiles":[{"ID":1,"LoginName":"me@example.com","DisplayName":"Me"},' ..
  '{"ID":2,"LoginName":"two@example.com","DisplayName":"Two",' ..
  '"ProfilePicURL":"https://example.com/two.png"},{"ID":3,"LoginName":"three@example.com",' ..
  '"DisplayName":"Three"},{"ID":5,"LoginName":"five@example.com","DisplayName":"Five"}],' ..
  '"PacketFilter":[{"SrcIPs":["*"],"DstPorts":[{"IP":"*","Ports":{"First":0,"Last":65535}}]}],' ..
  '"DNSConfig":{"Domains":["example.ts.net"]}}'):format(SELF, peer(5, 5, '"DERP":"127.3.3.40:5"'),
    peer(2, 2, '"HomeDERP":2,"AllowedIPs":["100.64.0.2/32","10.0.0.0/8"],"Online":false'))

local function session(): ControlMap.Session
  return ControlMap.session(raw(1), raw(200))
end

--- `text` applied to `s`, as the control client decodes a message.
local function apply(s: ControlMap.Session, text: string): (ControlMap.NetMap | false) | (nil, Failure)
  return s:apply(assert(Json.decode_object(text, { null_value = Json.null })))
end

local function netmap(s: ControlMap.Session, text: string): ControlMap.NetMap
  local got, why = apply(s, text)
  if got == nil then error(tostring(why)) end
  assert(got ~= false, "a keep-alive where a map was wanted")
  return got
end

local function ids(m: ControlMap.NetMap): string
  local out: mut {string} = {}
  for _, p in ipairs(m.peers) do
    out[#out + 1] = tostring(p.id)
  end
  return table.concat(out, ",")
end

local function test_keep_alive_and_a_first_response_with_no_node()
  local s = session()
  assert(apply(s, '{"KeepAlive":true}') == false)
  local got, why = apply(s, '{"Peers":[' .. peer(2, 2) .. "]}")
  assert(got == nil and tostring(why):find("no Node") ~= nil, tostring(why))
  -- Go skips a keep-alive whatever else it holds.
  assert(apply(s, '{"KeepAlive":true,"Node":' .. SELF .. "}") == false)
end

local function test_the_first_response_is_the_whole_map()
  local m = netmap(session(), FIRST)
  assert(m.self.id == 1 and m.self.name == "me.example.ts.net." and m.self.hostname == "me")
  assert(m.self.key == raw(1) and m.self.machine == raw(200) and m.self.home_derp == 1)
  assert(m.node_key == raw(1) and m.machine_key == raw(200))
  assert(table.concat(m.self.ips, ",") == "100.64.0.1,fd7a:115c:a1e0::1")
  assert(m.self.ip_bytes[1] == "\100\64\0\1" and #m.self.ip_bytes == 2 and #m.self.ip_bytes[2]! == 16)
  assert(#m.self.addresses == 2 and m.self.allowed_ips[2] == "fd7a:115c:a1e0::1/128")
  assert(ids(m) == "2,5", ids(m))
  local two, five = m.peers[1]!, m.peers[2]!
  assert(two.home_derp == 2 and two.online == false and #two.allowed_ips == 2 and two.allowed_ips[2] == "10.0.0.0/8")
  assert(two.disco_key == raw(102))
  -- The legacy DERP address names the home region; no AllowedIPs means the addresses.
  assert(five.home_derp == 5 and five.online == nil)
  assert(#five.allowed_ips == 1 and five.allowed_ips[1] == "100.64.0.5/32")
  assert(m.domain == "example.ts.net")
  -- Only the profiles the self node and the peers name are kept.
  assert(m.user_profiles[1]!.login_name == "me@example.com" and m.user_profiles[2] ~= nil)
  assert(m.user_profiles[1]!.picture_url == nil and m.user_profiles[2]!.picture_url == "https://example.com/two.png")
  assert(m.user_profiles[5]!.display_name == "Five" and m.user_profiles[3] == nil)
  local regions = assert(m.derp_map!.regions)
  assert(regions[1] ~= nil and regions[9] == nil, "a null region is dropped")
  assert(#m.packet_filter == 1)
  assert(Json.array_of(m.dns!["Domains"])![1] == "example.ts.net")
  assert(m.control_time == "")
end

--- A response's ControlTime is its own: the next that gives none says "".
local function test_control_time_is_the_responses_own()
  local s = session()
  local _ = netmap(s, FIRST)
  local timed = netmap(s, '{"ControlTime":"2026-12-20T10:00:00Z"}')
  assert(timed.control_time == "2026-12-20T10:00:00Z", timed.control_time)
  assert(netmap(s, '{"Domain":"example.ts.net"}').control_time == "")
end

local function test_deltas_change_peers_and_keep_the_rest()
  local s = session()
  local first = netmap(s, FIRST)
  local delta = ('{"PeersChanged":[%s,%s],"PeersRemoved":[2],"OnlineChange":{"5":true,"77":true},' ..
    '"PeersChangedPatch":[{"NodeID":7,"DERPRegion":4,"Endpoints":["192.0.2.1:41641","[2001:db8::1]:41641"],' ..
    '"DiscoKey":"%s","Cap":130},{"NodeID":99,"DERPRegion":3}],' ..
    '"DERPMap":{"HomeParams":{}}}'):format(peer(7, 7), (peer(5, 5):gsub("peer5%.example", "renamed.example")),
      TailKey.public_text("disco", raw(250)))
  local m = netmap(s, delta)
  assert(ids(m) == "5,7", ids(m))
  local five, seven = m.peers[1]!, m.peers[2]!
  assert(five.name == "renamed.example.ts.net.")
  -- OnlineChange is applied after PeersChanged.
  assert(five.online == true)
  assert(seven.home_derp == 4 and seven.cap == 130 and seven.disco_key == raw(250))
  assert(#seven.endpoints == 2 and seven.endpoints[2] == "[2001:db8::1]:41641")
  -- A DERP map with no regions keeps the last ones, and the score of HomeParams.
  local regions = assert(m.derp_map!.regions)
  assert(regions[1] ~= nil)
  assert(m.derp_map!.home_params!.region_score![1] == 0.5)
  -- What was not sent is kept.
  assert(m.domain == "example.ts.net" and m.self.id == 1 and #m.packet_filter == 1)
  assert(m.user_profiles[2] == nil, "a profile no node names any more is left out")
  -- The first NetMap is as it was.
  assert(ids(first) == "2,5" and first.peers[2]!.name == "peer5.example.ts.net." and first.peers[2]!.online == nil)
  -- A patch's partial change: online, last seen.
  local m2 = netmap(s, '{"PeersChangedPatch":[{"NodeID":5,"Online":false,"LastSeen":"2026-01-02T03:04:05Z"}],' ..
      '"PeerSeenChange":{"7":true}}')
  assert(m2.peers[1]!.online == false and m2.peers[1]!.last_seen == "2026-01-02T03:04:05Z")
  assert(m2.peers[2]!.last_seen ~= "")
  assert(m.peers[1]!.online == true)
end

local function test_peers_replace_all_and_shadow_the_partial_changes()
  local s = session()
  local _ = netmap(s, FIRST)
  local m = netmap(s, ('{"Peers":[%s],"PeersRemoved":[3],"OnlineChange":{"3":true}}'):format(peer(3, 3)))
  assert(ids(m) == "3", ids(m))
  assert(m.peers[1]!.online == nil, "Go reads no partial change beside Peers")
  -- An empty Peers is no replacement: Go tests for a list that holds some.
  local m2 = netmap(s, '{"Peers":[]}')
  assert(ids(m2) == "3")
end

local function test_two_peers_of_one_key_keep_the_highest_id()
  local m = netmap(session(), ('{"Node":%s,"Peers":[%s,%s,%s]}'):format(SELF, peer(4, 9), peer(8, 9), peer(6, 6)))
  assert(ids(m) == "6,8", ids(m))
end

local function test_named_packet_filters()
  local s = session()
  local _ = netmap(s, FIRST)
  local m = netmap(s, '{"PacketFilters":{"b":[{"SrcIPs":["b"]}],"a":[{"SrcIPs":["a"]},{"SrcIPs":["a2"]}]}}')
  -- "a", "b" and "base" (PacketFilter): in the order of their names.
  assert(#m.packet_filter == 4)
  local second = assert(Json.object_of(m.packet_filter[2]))
  assert(Json.array_of(second["SrcIPs"])![1] == "a2")
  local last = assert(Json.object_of(m.packet_filter[4]))
  assert(Json.array_of(last["SrcIPs"])![1] == "*")
  local m2 = netmap(s, '{"PacketFilters":{"*":null,"c":[{"SrcIPs":["c"]}]}}')
  assert(#m2.packet_filter == 1)
  local m3 = netmap(s, '{"PacketFilters":{"c":null}}')
  assert(#m3.packet_filter == 0)
end

local function test_old_capabilities_and_unsigned_peers()
  local m = netmap(session(), ('{"Node":%s,"Peers":[%s]}'):format(
    SELF:gsub("}$", ',"Capabilities":["https://tailscale.com/cap/is-admin"],"CapMap":{"x":[1]}}'),
    peer(2, 2, '"UnsignedPeerAPIOnly":true,"AllowedIPs":["0.0.0.0/0"]')))
  assert(m.self.cap_map["https://tailscale.com/cap/is-admin"] == Json.null)
  assert(Json.array_of(m.self.cap_map["x"]) ~= nil)
  local two = m.peers[1]!
  assert(#two.allowed_ips == 1 and two.allowed_ips[1] == "100.64.0.2/32", "an unsigned peer routes nothing")
end

local function test_a_bad_response_changes_nothing()
  local s = session()
  local _ = netmap(s, FIRST)
  local cases: {string} = {
    '{"PeersChanged":[{"ID":9,"Key":"mkey:00"}],"PeersRemoved":[2]}',
    '{"PeersChanged":[{"Key":"' .. node_key(9) .. '"}],"PeersRemoved":[2]}',
    '{"PeersRemoved":["two"]}',
    '{"PeersChangedPatch":[{"NodeID":2,"Endpoints":"x"}],"PeersRemoved":[5]}',
    '{"Node":{"ID":1}}',
    '{"PeersChanged":[' .. peer(9, 9):gsub("100%.64%.0%.9/32", "100.64.0/32") .. '],"PeersRemoved":[2]}',
    '{"DERPMap":{"Regions":{"one":{"RegionID":1}}},"PeersRemoved":[2]}',
    '{"Domain":7}',
    '{"ControlTime":7}',
    '{"OnlineChange":{"2":"yes"}}',
    '{"PeerSeenChange":{"5":1}}',
    '{"OnlineChange":{"0x2":true}}',
    '{"OnlineChange":{"2.0":true}}',
    '{"PeerSeenChange":{" 2":true}}',
  }
  for _, text in ipairs(cases) do
    local got, why = apply(s, text)
    assert(got == nil, text)
    assert(why.message:find("control_map") ~= nil, why.message)
  end
  local m = netmap(s, "{}")
  assert(ids(m) == "2,5", ids(m))
end

--- A peer control sends with no key keeps the response, as Go keeps it,
--- but no NetMap lists it until a change gives it a key.
local function test_a_peer_with_no_key_is_kept_out_of_the_netmap()
  local s = session()
  local keyless = '{"ID":3,"Name":"nokey.example.ts.net.","Addresses":["100.64.0.3/32"]}'
  local m = netmap(s, ('{"Node":%s,"Peers":[%s,%s]}'):format(SELF, peer(2, 2), keyless))
  assert(ids(m) == "2", ids(m))
  local m2 = netmap(s, ('{"PeersChangedPatch":[{"NodeID":3,"Key":"%s"}],"OnlineChange":{"3":null,"2":true}}'):format(
    node_key(3)))
  assert(ids(m2) == "2,3", ids(m2))
  assert(m2.peers[2]!.key == raw(3) and m2.peers[2]!.online == false and m2.peers[1]!.online == true)
end

local function test_a_map_headscale_sent()
  local text = assert(Fs.read("testdata/tailnet/control/headscale_map.jsonl"))
  local own = assert(TailKey.parse_public("node",
    "nodekey:86e63d9768240bdbd83119dc53384257ffea84c09bf0ee914d3c64303ce05155"))
  local s = ControlMap.session(own.bytes)
  local maps: mut {ControlMap.NetMap} = {}
  for line in text:gmatch("[^\n]+") do
    maps[#maps + 1] = netmap(s, line)
  end
  assert(#maps == 3, tostring(#maps))
  local m = maps[1]!
  assert(m.self.id == 1 and m.self.name == "cosmic-node.tailnet.test." and m.self.key == own.bytes)
  assert(table.concat(m.self.addresses, ",") == "100.64.0.1/32,fd7a:115c:a1e0::1/128")
  assert(m.self.cap_map["https://tailscale.com/cap/ssh"] ~= nil and m.domain == "127.0.0.1")
  assert(m.user_profiles[1]!.login_name == "alice" and #m.packet_filter == 1)
  local regions = assert(m.derp_map!.regions)
  assert(regions[999] ~= nil)
  assert(#m.peers == 1)
  local p = m.peers[1]!
  local go_key = assert(TailKey.parse_public("node",
    "nodekey:278d062315957dc3de2a9a6f8181e0f05c02f5819eb2cd0eb128df493eb0e525"))
  assert(p.id == 2 and p.key == go_key.bytes and p.home_derp == 999 and p.online == true)
  assert(table.concat(p.endpoints, ",") == "127.0.0.1:41700,192.0.2.2:41700")
  assert(p.hostname == "go-peer" and #p.disco_key == 32 and #p.machine == 32)
  -- The later messages carry only the time and a peer coming online.
  assert(maps[3]!.peers[1]!.online == true and #maps[3]!.peers == 1)
  assert(maps[3]!.peers[1]!.key == go_key.bytes)
end
