--- Tests of cosmic.tailnet.derp_map: what control's JSON reads as, and a
--- map merged over the last.
local DerpMap = require("cosmic.tailnet.derp_map")
local Json = require("cosmic.json")

-- Tailscale's DERP map in the shape the control server sends, cut to two
-- regions, with the fields a node of a tailnet's own server uses.
local MAP_JSON <const> = [[{
  "HomeParams": {"RegionScore": {"1": 0.5, "900": 2}},
  "Regions": {
    "1": {"RegionID": 1, "RegionCode": "nyc", "RegionName": "New York City",
      "Latitude": 40.7, "Longitude": -74.0, "Nodes": [
        {"Name": "1f", "RegionID": 1, "HostName": "derp1f.tailscale.com", "IPv4": "199.38.181.104",
         "IPv6": "2607:f740:f::bc", "CanPort80": true},
        {"Name": "1g", "RegionID": 1, "HostName": "derp1g.tailscale.com", "STUNOnly": true}]},
    "900": {"RegionID": 900, "RegionCode": "home", "RegionName": "Home", "Avoid": true,
      "NoMeasureNoHome": true, "Nodes": [
        {"Name": "900a", "RegionID": 900, "HostName": "10.0.0.5", "CertName": "sha256-raw:ABCD",
         "DERPPort": 8443, "STUNPort": -1, "InsecureForTests": true, "STUNTestIP": "10.0.0.6",
         "SomeFieldOfTomorrow": 1}]}
  },
  "omitDefaultRegions": true
}]]

local function test_map_reads_tailcfg()
  local m = assert(DerpMap.decode(MAP_JSON))
  assert(m.omit_default_regions)
  local scores = assert(assert(m.home_params).region_score)
  assert(scores[1] == 0.5 and scores[900] == 2)
  local regions = assert(m.regions)
  local nyc = assert(regions[1])
  assert(nyc.region_code == "nyc" and nyc.region_name == "New York City" and nyc.latitude == 40.7)
  assert(not nyc.avoid and #nyc.nodes == 2)
  local f = nyc.nodes[1]
  assert(f.name == "1f" and f.host_name == "derp1f.tailscale.com" and f.ipv4 == "199.38.181.104")
  assert(f.ipv6 == "2607:f740:f::bc" and f.can_port80 and f.derp_port == 0 and f.stun_port == 0)
  assert(nyc.nodes[2].stun_only and not f.stun_only)
  local home = assert(regions[900])
  assert(home.avoid and home.no_measure_no_home and home.longitude == 0)
  local a = home.nodes[1]
  assert(a!.cert_name == "sha256-raw:ABCD" and a.derp_port == 8443 and a.stun_port == -1)
  assert(a.insecure_for_tests and a.stun_test_ip == "10.0.0.6")
end

local function test_map_reads_a_decoded_value_and_an_update()
  local value = Json.decode_object('{"DERPMap": {"Regions": {"2": {"RegionID": 2, "RegionCode": "sfo", ' ..
      '"RegionName": "San Francisco", "Nodes": null}}}}')!
  local m = assert(DerpMap.decode(value["DERPMap"]!))
  assert(m.home_params == nil and not m.omit_default_regions)
  assert(#assert(m.regions)[2]!.nodes == 0)
  local update = assert(DerpMap.decode('{"HomeParams": {"RegionScore": {}}}'))
  assert(update.regions == nil and next(assert(assert(update.home_params).region_score)) == nil)
end

local function test_map_refuses_what_does_not_fit()
  local m, why = DerpMap.decode('{"Regions": {"one": {"RegionID": 1, "RegionCode": "x", "RegionName": "x"}}}')
  assert(m == nil and why.message ~= "")
  m, why = DerpMap.decode('{"Regions": {"1": {"RegionID": 1, "Nodes": 7}}}')
  assert(m == nil and why!.message ~= "")
  m, why = DerpMap.decode('{"HomeParams": {"RegionScore": {"x": 1}}}')
  assert(m == nil and why!.message ~= "")
  m, why = DerpMap.decode("[")
  assert(m == nil and why!.message ~= "")
end

--- A region sent as null is left out; one with no names has "".
local function test_a_null_region_is_left_out()
  local m = assert(DerpMap.decode('{"Regions": {"1": {"RegionID": 1}, "9": null}}'))
  local regions = m.regions!
  assert(regions[9] == nil and regions[1]!.region_code == "" and regions[1]!.region_name == "")
end

--- A map a person wrote for their own server may leave out what Go never
--- does, or get a region's id wrong: the key is the id, as Go goes by it.
local function test_a_region_is_the_one_its_key_names()
  local m = assert(DerpMap.decode('{"Regions": {"900": {"RegionID": 9, "Nodes": [{"HostName": "derp.example"}]}}}'))
  local region = m.regions![900]!
  assert(region.region_id == 900 and region.nodes[1]!.host_name == "derp.example")
  assert(region.nodes[1]!.region_id == 900 and region.nodes[1]!.name == "")
end

local function test_equal_compares_what_the_maps_hold()
  local function map(text: string): DerpMap.Map return assert(DerpMap.decode(text)) end
  local first = map(MAP_JSON)
  assert(DerpMap.equal(first, map(MAP_JSON)) and DerpMap.equal(map("{}"), map("{}")))
  assert(not DerpMap.equal(first, map("{}")) and not DerpMap.equal(map("{}"), first))
  local other = { [ [["STUNTestIP": "10.0.0.6"]] ] = [["STUNTestIP": "10.0.0.7"]], [ [["900": 2]] ] = [["900": 3]],
    [ [["omitDefaultRegions": true]] ] = [["omitDefaultRegions": false]] }
  for from, to in pairs(other) do
    local at, stop = MAP_JSON:find(from, 1, true)
    assert(at ~= nil and stop ~= nil, from)
    assert(not DerpMap.equal(first, map(MAP_JSON:sub(1, at - 1) .. to .. MAP_JSON:sub(stop + 1))), from)
  end
  -- A merge that changes nothing is equal, and one that does is not.
  for _, text in ipairs({ "{}", MAP_JSON, '{"HomeParams": {}}' }) do
    assert(DerpMap.equal(first, DerpMap.merge(map(text), first)), text)
  end
  for _, text in ipairs({ '{"Regions": {}}', '{"HomeParams": {"RegionScore": {}}}' }) do
    assert(not DerpMap.equal(first, DerpMap.merge(map(text), first)), text)
  end
end

--- As Go merges: only what the new map gives replaces the last.
local function test_a_later_map_keeps_what_it_does_not_give()
  local last = assert(DerpMap.decode(MAP_JSON))
  local scores = last.home_params!.region_score
  local function after(text: string): DerpMap.Map
    return DerpMap.merge(assert(DerpMap.decode(text)), last)
  end
  local none = after("{}")
  assert(none.regions == last.regions and none.omit_default_regions and none.home_params == last.home_params)
  local params = after('{"HomeParams": {}}')
  assert(params.regions == last.regions and params.home_params!.region_score == scores)
  local empty = after('{"HomeParams": {"RegionScore": {}}}')
  assert(next(empty.home_params!.region_score!) == nil, "an empty score takes the last one's place")
  local regions = after('{"Regions": {"2": {"RegionID": 2}}}')
  assert(regions.regions![1] == nil and regions.regions![2] ~= nil and not regions.omit_default_regions)
  assert(regions.home_params!.region_score == scores)
  -- The last is as it was, and the first map is itself.
  assert(last.regions![1] ~= nil and last.omit_default_regions and DerpMap.merge(last, nil) == last)
end
