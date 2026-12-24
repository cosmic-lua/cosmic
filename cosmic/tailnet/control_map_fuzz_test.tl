--- Fuzz properties for the maps a control server sends
--- ([`cosmic.tailnet.control_map`], [`cosmic.tailnet.derp_map`]): no JSON
--- raises, and a map response refused leaves the session as it was.
--- `FUZZ_SEED` and `FUZZ_ITERS` pick the inputs (cosmic/fuzz.tl).

local Codec = require("cosmic.codec")
local Fuzz = require("cosmic.fuzz")
local Json = require("cosmic.json")
local ControlMap = require("cosmic.tailnet.control_map")
local DerpMap = require("cosmic.tailnet.derp_map")
local TailKey = require("cosmic.tailnet.key")
local Test = require("cosmic.test")

Test.policy{}

local function raw(n: integer): string
  return string.rep(string.char(n), 32)
end

local function public(kind: TailKey.Kind, n: integer): string
  return '"' .. TailKey.public_text(kind, raw(n)) .. '"'
end

--- Values of the wrong shape for most fields, or of an edge of it.
local ODD <const> = {
  "null", "7", "-1", "1e300", '"x"', '""', "[]", "{}", "[null]", '{"x":null}', "true", "[[]]", '{"1":{}}', '["*"]',
  "9223372036854775807", '{"99999999999999999999":true}',
}

--- What `value` draws, or once in a while an odd one.
local function drawn(src: Fuzz.Source, value: function(): string): string
  if src:int(0, 24) == 24 then return Fuzz.pick(src, ODD) end
  return value()
end

--- An object of the fields given, each a name and what draws its value,
--- some left out.
local function gen_object(src: Fuzz.Source, always: string, fields: {string: function(): string},
                          names: {string}): string
  local out: mut {string} = {}
  if always ~= "" then out[1] = always end
  for _, name in ipairs(names) do
    if src:int(0, 2) == 2 then
      out[#out + 1] = ('"%s":%s'):format(name, drawn(src, fields[name]!))
    end
  end
  return "{" .. table.concat(out, ",") .. "}"
end

--- An array of what `item` draws.
local function gen_array(src: Fuzz.Source, max: integer, item: function(): string): string
  local out: mut {string} = {}
  while Fuzz.more(src, #out, max) do
    out[#out + 1] = drawn(src, item)
  end
  return "[" .. table.concat(out, ",") .. "]"
end

--- An object from node IDs, in order, each to what `item` draws.
local function gen_by_id(src: Fuzz.Source, item: function(): string): string
  local out: mut {string} = {}
  for id = 1, 5 do
    if src:int(0, 2) == 2 then out[#out + 1] = ('"%d":%s'):format(id, drawn(src, item)) end
  end
  return "{" .. table.concat(out, ",") .. "}"
end

local function gen_node(src: Fuzz.Source): string
  local id = src:int(1, 5)
  local function address(): string return ('["100.64.0.%d/32","fd7a::%d/128"]'):format(id, id) end
  local fields: {string: function(): string} = {
    Addresses = address, AllowedIPs = address,
    Capabilities = function(): string return '["funnel"]' end,
    CapMap = function(): string return '{"ssh":[1],"funnel":null}' end,
    DERP = function(): string return '"127.3.3.40:4"' end,
    DiscoKey = function(): string return public("disco", id + 100) end,
    Endpoints = function(): string return '["192.0.2.1:41641"]' end,
    HomeDERP = function(): string return tostring(src:int(0, 3)) end,
    Hostinfo = function(): string return '{"Hostname":"h"}' end,
    Machine = function(): string return public("machine", id + 200) end,
    Online = function(): string return "true" end,
    Sharer = function(): string return "2" end,
    UnsignedPeerAPIOnly = function(): string return "true" end,
  }
  local always = ('"ID":%d,"User":%d,"Key":%s'):format(id, id, drawn(src, function(): string
    return public("node", src:int(1, 5))
  end))
  return gen_object(src, always, fields, {
    "Addresses", "AllowedIPs", "Capabilities", "CapMap", "DERP", "DiscoKey", "Endpoints", "HomeDERP", "Hostinfo",
    "Machine", "Online", "Sharer", "UnsignedPeerAPIOnly",
  })
end

local function gen_derp_map(src: Fuzz.Source): string
  local function node(): string
    return ('{"Name":"%da","RegionID":%d,"HostName":"derp.example","STUNPort":%d,"DERPPort":%d}'):format(
      src:int(1, 3), src:int(1, 3), src:int(-1, 9), src:int(0, 9))
  end
  local function region(): string
    return ('{"RegionID":1,"RegionCode":"r","Latitude":%d.5,"Nodes":%s}'):format(src:int(-9, 9),
      drawn(src, function(): string return gen_array(src, 3, node) end))
  end
  return gen_object(src, "", {
    HomeParams = function(): string
      return '{"RegionScore":' .. gen_by_id(src, function(): string return "0.5" end) .. "}"
    end,
    Regions = function(): string return gen_by_id(src, region) end,
    omitDefaultRegions = function(): string return "true" end,
  }, { "HomeParams", "Regions", "omitDefaultRegions" })
end

local function gen_response(src: Fuzz.Source, first: boolean): string
  local function node(): string return gen_node(src) end
  local function nodes(): string return gen_array(src, 4, node) end
  local function flags(): string
    return gen_by_id(src, function(): string return Fuzz.pick(src, { "true", "false" }) end)
  end
  local function patch(): string
    local id = src:int(1, 5)
    return gen_object(src, ('"NodeID":%d'):format(id), {
      Cap = function(): string return "9" end,
      CapMap = function(): string return '{"new":[2]}' end,
      DERPRegion = function(): string return "2" end,
      DiscoKey = function(): string return public("disco", 90) end,
      Endpoints = function(): string return '["192.0.2.9:1"]' end,
      Key = function(): string return public("node", src:int(1, 5)) end,
      Online = function(): string return "false" end,
    }, { "Cap", "CapMap", "DERPRegion", "DiscoKey", "Endpoints", "Key", "Online" })
  end
  local function rules(): string return '[{"SrcIPs":["*"]}]' end
  local always = if first then '"Node":' .. gen_node(src) else "" end
  return gen_object(src, always, {
    DERPMap = function(): string return gen_derp_map(src) end,
    DNSConfig = function(): string
      return Fuzz.pick(src, { '{"Domains":["a.test"]}', '{"Proxied":true}' })
    end,
    Domain = function(): string return Fuzz.pick(src, { '"a.test"', '"b.test"' }) end,
    KeepAlive = function(): string return Fuzz.pick(src, { "false", "false", "true" }) end,
    OnlineChange = flags,
    PacketFilter = rules,
    PacketFilters = function(): string
      return Fuzz.pick(src, { '{"*":null}', '{"a":[{"SrcIPs":["b"]}]}', '{"a":null}', '{"*":null,"b":[]}' })
    end,
    PeerSeenChange = flags, Peers = nodes, PeersChanged = nodes,
    PeersChangedPatch = function(): string return gen_array(src, 3, patch) end,
    PeersRemoved = function(): string
      return gen_array(src, 2, function(): string return tostring(src:int(1, 5)) end)
    end,
    UserProfiles = function(): string
      return gen_array(src, 3, function(): string
        return ('{"ID":%d,"LoginName":"u%d"}'):format(src:int(1, 5), src:int(1, 9))
      end)
    end,
  }, {
    "DERPMap", "DNSConfig", "Domain", "KeepAlive", "OnlineChange", "PacketFilter", "PacketFilters", "PeerSeenChange", "Peers",
    "PeersChanged", "PeersChangedPatch", "PeersRemoved", "UserProfiles",
  })
end

local function gen_responses(src: Fuzz.Source): string
  local fields: mut {string} = {}
  while Fuzz.more(src, #fields, 8) do
    local response = gen_response(src, #fields == 0)
    fields[#fields + 1] = response
  end
  return Fuzz.pack(fields)
end

--- What `map` says that a response drawn here may change, as text; `seen` for
--- when each peer was last seen too, which a `PeerSeenChange` sets to the
--- time now.
local function told(map: ControlMap.NetMap, seen: boolean): string
  local dns = map.dns
  local out: mut {string} = {
    map.domain, assert(Json.encode(map.packet_filter)), if dns ~= nil then assert(Json.encode(dns)) else "" end,
  }
  for _, node in ipairs({ map.self, table.unpack(map.peers) }) do
    out[#out + 1] = ("%d %s %d %d %s %s"):format(node.id, node.name, node.user, node.sharer, node.key_expiry,
      if seen then node.last_seen else "" end)
    out[#out + 1] = table.concat({ Codec.hex(node.key), Codec.hex(node.machine), Codec.hex(node.disco_key) }, " ")
    out[#out + 1] = ("%s %d %d %s %s"):format(tostring(node.online), node.home_derp, node.cap,
      assert(Json.encode(node.cap_map)), assert(Json.encode(node.hostinfo)))
    out[#out + 1] = table.concat(node.endpoints, " ") .. ";" .. table.concat(node.ips, " ") .. ";" ..
      table.concat(node.allowed_ips, " ")
  end
  for id = 1, 5 do
    local profile = map.user_profiles[id]
    out[#out + 1] = if profile ~= nil then profile.login_name else "-" end
  end
  local derp = map.derp_map
  if derp ~= nil then
    out[#out + 1] = ("%s %s %s"):format(derp.regions_text, derp.score_text, tostring(derp.omit_default_regions))
  end
  return table.concat(out, "\n")
end

-- A session that heard refused responses among the rest holds what one
-- that never heard them does; a NetMap handed out is never changed after.
local function fuzz_a_refused_response_changes_nothing(): Fuzz.Target
  return Fuzz.target({
    name = "tailnet map responses",
    gen = gen_responses,
    requires = { "taken", "refused", "keep-alive" },
    check = function(input: string): boolean, string
      local all, clean = ControlMap.session(raw(9)), ControlMap.session(raw(9))
      local kept: ControlMap.NetMap? = nil
      local kept_text = ""
      for i, text in ipairs(Fuzz.unpack(input)) do
        local response, bad = Json.decode_object(text, { null_value = Json.null })
        if response == nil then return false, "the generator wrote no JSON: " .. tostring(bad) end
        local map, why = all:apply(response)
        if map == nil then
          Fuzz.label("refused")
          if tostring(why) == "" then return false, "a refusal with no reason" end
        elseif map == false then
          Fuzz.label("keep-alive")
        else
          Fuzz.label("taken")
          local same, trouble = clean:apply(response)
          if not (same is ControlMap.NetMap) then
            return false, ("response %d is taken only after refused ones: %s"):format(i, tostring(trouble))
          end
          if told(map, false) ~= told(same, false) then
            return false, ("response %d: a refused one before it left a mark"):format(i)
          end
          for at, peer in ipairs(map.peers) do
            local last = map.peers[at - 1]
            if last ~= nil and last.id >= peer.id then
              return false, "the peers are not in the order of their IDs"
            end
            if #peer.key ~= 32 then return false, "a peer with no key" end
          end
          if kept ~= nil and told(kept, true) ~= kept_text then
            return false, "a NetMap handed out was changed"
          end
          kept, kept_text = map, told(map, true)
        end
      end
      return true, ""
    end,
  })
end

local function fuzz_a_derp_map_reads_without_raising(): Fuzz.Target
  return Fuzz.target({
    name = "derp map total",
    gen = function(src: Fuzz.Source): string return Fuzz.mutate(src, gen_derp_map(src), 2) end,
    requires = { "read", "refused" },
    check = function(input: string): boolean, string
      local map, why = DerpMap.decode(input)
      Fuzz.label(if map ~= nil then "read" else "refused" end)
      if map == nil then return tostring(why) ~= "", "a refusal with no reason" end
      for id, region in pairs(map.regions or {}) do
        if region.region_id ~= id then return false, "a region under another's key" end
      end
      if not DerpMap.equal(DerpMap.merge(map), map) then
        return false, "merged over nothing, another map"
      end
      -- One that says nothing leaves the last as it was.
      local empty = assert(DerpMap.decode("{}"))
      local merged = DerpMap.merge(empty, map)
      return merged.regions == map.regions and merged.home_params == map.home_params, "an empty map changed the last"
    end,
  })
end
