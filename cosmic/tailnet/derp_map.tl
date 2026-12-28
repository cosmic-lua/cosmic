--- A DERP map lists a tailnet's relay servers by region, as sent by its control server (tailcfg.DERPMap).
--- [`DerpMap.decode`] parses a map for [`cosmic.tailnet.magicsock`] to pick a home region and [`cosmic.tailnet.derp`]
--- to dial its nodes. [`DerpMap.merge`] applies a partial update over a previous map.
---
--- Nothing here does I/O.
--- @public
--- @computes

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")

local record DerpMap
  --- One DERP server, as a [`Region`] lists it (tailcfg.DERPNode).
  record Node
    --- A name unique across regions (such as "1b"); not a host name.
    name: string
    --- The id of its region.
    region_id: integer
    --- Its host name, to dial and to verify its certificate against.
    host_name: string
    --- The name in its certificate when it differs from `host_name`, or `sha256-raw:` followed by the hex SHA-256 of
    --- a self-signed certificate.
    cert_name?: string
    --- An IPv4 address to dial instead of resolving `host_name`. Nil or "" means resolve `host_name`. "none", or any
    --- text that is not an IPv4 address, means dial no IPv4.
    ipv4?: string
    --- An IPv6 address, as `ipv4` is for IPv4.
    ipv6?: string
    --- Its STUN port: 0 for 3478, -1 for none.
    stun_port: integer
    --- Whether it serves STUN alone, and no DERP.
    stun_only: boolean
    --- Its HTTPS port: 0 for 443.
    derp_port: integer
    --- Whether to skip certificate verification. For tests only.
    insecure_for_tests: boolean
    --- The address to use for STUN in tests, if different from the node's own address.
    stun_test_ip?: string
    --- Whether it answers plain HTTP at port 80, for captive portal
    --- checks.
    can_port80: boolean
  end

  --- A region of DERP servers, meshed together, as a [`Map`] holds it
  --- (tailcfg.DERPRegion).
  record Region
    --- Its id, starting at 1. Ids 900 to 999 are for a tailnet's own servers.
    region_id: integer
    --- A short code: "nyc".
    region_code: string
    --- A long name: "New York City".
    region_name: string
    --- Approximate latitude; 0 if not given.
    latitude: number
    --- Approximate longitude; 0 if not given.
    longitude: number
    --- Whether a client avoids picking this region as its home, while keeping existing connections to it.
    avoid: boolean
    --- Whether a client neither measures its latency nor takes it as a
    --- home, but still reaches peers whose home it is.
    no_measure_no_home: boolean
    --- Its servers, in the order to try them.
    nodes: {Node}
    --- Internal: the JSON of `nodes`, used to detect changes to a region's servers.
    nodes_text: string
  end

  --- Changes to how a client picks its home region.
  record HomeParams
    --- Latency multipliers by region id when picking a home: under 1 favors the region, over 1 penalizes it. Nil
    --- means no change; an empty table resets every score to 1.
    region_score?: {integer: number}
  end

  --- The DERP map (tailcfg.DERPMap). After the first map response, any nil field (including `regions`) is unchanged.
  record Map
    --- Changes to how a home is picked; nil for none.
    home_params?: HomeParams
    --- The regions by id. Ids need not be contiguous.
    regions?: {integer: Region}
    --- Whether to omit Tailscale's default servers and use only `regions`.
    omit_default_regions: boolean
    --- Internal: the JSON of `regions` and of the region score, which
    --- [`DerpMap.equal`] compares.
    regions_text: string
    --- Internal: as `regions_text`.
    score_text: string
  end
end

-- The DERP map in the control server's wire format with Go field names. [`Shape.record_of`] validates it and
-- [`DerpMap.decode`] builds the public records from it.

local record WireNode
  Name?: string
  RegionID?: integer
  HostName?: string
  CertName?: string
  IPv4?: string
  IPv6?: string
  STUNPort?: integer
  STUNOnly?: boolean
  DERPPort?: integer
  InsecureForTests?: boolean
  STUNTestIP?: string
  CanPort80?: boolean
end

local record WireRegion
  RegionCode?: string
  RegionName?: string
  Latitude?: number
  Longitude?: number
  Avoid?: boolean
  NoMeasureNoHome?: boolean
  Nodes?: {WireNode}
end

local record WireHomeParams
  RegionScore?: {string: number}
end

local record WireMap
  HomeParams?: WireHomeParams
  Regions?: {string: WireRegion}
  omitDefaultRegions?: boolean
end

local MAP_SHAPE <const> = Shape.record_of("WireMap")

--- Parses a region id from a JSON object key, or returns nil if it is not a valid integer.
local function region_id(text: string): integer?
  if not text:match("^-?%d+$") or #text > 16 then return nil end
  return math.tointeger(tonumber(text))
end

--- Returns `o` with null entries removed from `Regions`. Go drops null regions against the control server
--- accidentally sending null.
local function without_null_regions(o: {string: Json.Value}): {string: Json.Value}
  local regions = Json.object_of(o["Regions"])
  if regions == nil then return o end
  local kept: mut {string: Json.Value} = {}
  for id, region in pairs(regions) do
    if region ~= Json.null then kept[id] = region end
  end
  local out: mut {string: Json.Value} = {}
  for name, v in pairs(o) do
    out[name] = v
  end
  out["Regions"] = kept
  return out
end

--- Returns field `name` of `o` as JSON, or "" if it is missing.
local function text_at(o: {string: Json.Value}, name: string): string
  local value = o[name]
  return if value ~= nil then assert(Json.encode(value)) else "" end
end

--- Decodes a DERP map from `value`. `value` is a tailcfg.DERPMap as JSON text, or an already decoded value such as
--- the `DERPMap` of a map response that [`cosmic.json`] read. A region's id is its key in `Regions`, regardless of
--- RegionID. A tailnet's own map may omit RegionID, and Go indexes it by the key. Omitted fields take their zero
--- values, as Go reads them, and a region sent as `null` is left out. Returns nil and a [`Failure`] naming the field
--- if a read field has the wrong type or a key is not a number.
---
---     local derp_map = assert(DerpMap.decode(text))
---     for id, region in pairs(derp_map.regions or {}) do print(id, region.region_code, #region.nodes) end
function DerpMap.decode(value: string | Json.Value): (DerpMap.Map) | (nil, Failure)
  local given = value
  if value is string then
    local decoded, why = Json.decode(value)
    if decoded == nil then
      return nil, Failure.new("derp_map: the DERP map is not JSON: " .. why.message)
    end
    given = decoded
  end
  local o = Json.object_of(given)
  if o == nil then return nil, Failure.new("derp_map: the DERP map is not an object") end
  local read = without_null_regions(o)
  local wire, bad = MAP_SHAPE:into(read)
  if wire == nil then return nil, Failure.within(bad, "derp_map: the DERP map does not fit") end
  local home_params: DerpMap.HomeParams? = nil
  local home = wire.HomeParams
  if home ~= nil then
    local region_score: {integer: number}? = nil
    local scores = home.RegionScore
    if scores ~= nil then
      local by_id: mut {integer: number} = {}
      for key, score in pairs(scores) do
        local id = region_id(key)
        if id == nil then
          return nil, Failure.new("derp_map: a RegionScore key is not a region id: " .. key)
        end
        by_id[id] = score
      end
      region_score = by_id
    end
    home_params = { region_score = region_score }
  end
  local regions: {integer: DerpMap.Region}? = nil
  local wire_regions = wire.Regions
  if wire_regions ~= nil then
    local texts = Json.object_of(read["Regions"]) or {}
    local by_id: mut {integer: DerpMap.Region} = {}
    for key, r in pairs(wire_regions) do
      local id = region_id(key)
      if id == nil then
        return nil, Failure.new("derp_map: a key of Regions is not a region id: " .. key)
      end
      local nodes: mut {DerpMap.Node} = {}
      for _, n in ipairs(r.Nodes or {}) do
        nodes[#nodes + 1] = {
          name = n.Name or "", region_id = n.RegionID or id, host_name = n.HostName or "", cert_name = n.CertName, ipv4 = n.IPv4,
          ipv6 = n.IPv6, stun_port = n.STUNPort or 0, stun_only = n.STUNOnly == true, derp_port = n.DERPPort or 0,
          insecure_for_tests = n.InsecureForTests == true, stun_test_ip = n.STUNTestIP,
          can_port80 = n.CanPort80 == true,
        }
      end
      by_id[id] = {
        region_id = id, region_code = r.RegionCode or "", region_name = r.RegionName or "", latitude = r.Latitude or 0,
        longitude = r.Longitude or 0, avoid = r.Avoid == true, no_measure_no_home = r.NoMeasureNoHome == true,
        nodes = nodes, nodes_text = text_at(Json.object_of(texts[key]) or {}, "Nodes"),
      }
    end
    regions = by_id
  end
  return {
    home_params = home_params, regions = regions, omit_default_regions = wire.omitDefaultRegions == true,
    regions_text = text_at(read, "Regions"), score_text = text_at(Json.object_of(read["HomeParams"]) or {}, "RegionScore"),
  }
end

--- Merges a newer map `new` over `last`, matching Go's merge rules. If `new` has no `regions`, it keeps `last`'s
--- `regions` and `omit_default_regions`. If `new` has no `home_params`, it keeps `last`'s `home_params`; if
--- `home_params` has no `region_score`, it keeps `last`'s score.
function DerpMap.merge(new: DerpMap.Map, last?: DerpMap.Map): DerpMap.Map
  if last == nil then return new end
  local params, old = new.home_params, last.home_params
  if params == nil or (params.region_score == nil and old ~= nil) then params = old end
  local own = new.regions ~= nil
  return {
    regions = if own then new.regions else last.regions end,
    omit_default_regions = if own then new.omit_default_regions else last.omit_default_regions end,
    home_params = params,
    regions_text = if own then new.regions_text else last.regions_text end,
    score_text = if params == old then last.score_text else new.score_text end,
  }
end

--- Returns whether `a` and `b` represent the same map. A control server resends its map unchanged on each new
--- connection and alongside other updates.
function DerpMap.equal(a: DerpMap.Map, b: DerpMap.Map): boolean
  return a.regions_text == b.regions_text and a.score_text == b.score_text and
    a.omit_default_regions == b.omit_default_regions
end

return DerpMap
