--- A DERP map: the relay servers of a tailnet, by region, as its
--- control server sends them (tailcfg.DERPMap). [`DerpMap.decode`]
--- reads one, which [`cosmic.tailnet.magicsock`] picks a home from and
--- [`cosmic.tailnet.derp`] dials the nodes of; [`DerpMap.merge`] puts a
--- later one, which gives only what changed, over the last.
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
    --- A name unique across regions ("1b"); no host name.
    name: string
    --- The id of its region.
    region_id: integer
    --- Its host name, to dial and to verify its certificate against.
    host_name: string
    --- The name its certificate holds, where it is not `host_name`; or
    --- `sha256-raw:` and the hex SHA-256 of a self-signed certificate.
    cert_name?: string
    --- An IPv4 address to dial in place of resolving `host_name` for
    --- one; nil or "" to resolve it; "none", or any other text that is
    --- no IPv4 address, to dial no IPv4.
    ipv4?: string
    --- An IPv6 address, as `ipv4` is for IPv4.
    ipv6?: string
    --- Its STUN port: 0 for 3478, -1 for none.
    stun_port: integer
    --- Whether it serves STUN alone, and no DERP.
    stun_only: boolean
    --- Its HTTPS port: 0 for 443.
    derp_port: integer
    --- Whether its certificate goes unverified: for tests alone.
    insecure_for_tests: boolean
    --- The address STUN is asked at in tests, where not the node's own.
    stun_test_ip?: string
    --- Whether it answers plain HTTP at port 80, for captive portal
    --- checks.
    can_port80: boolean
  end

  --- A region of DERP servers, meshed together, as a [`Map`] holds it
  --- (tailcfg.DERPRegion).
  record Region
    --- Its id: from 1; 900 to 999 are for servers of a tailnet's own.
    region_id: integer
    --- A short code: "nyc".
    region_code: string
    --- A long name: "New York City".
    region_name: string
    --- Where it is, roughly; 0 where not given.
    latitude: number
    --- Where it is, roughly; 0 where not given.
    longitude: number
    --- Whether a client keeps off it as a home, while connections there
    --- stay.
    avoid: boolean
    --- Whether a client neither measures its latency nor takes it as a
    --- home, but still reaches peers whose home it is.
    no_measure_no_home: boolean
    --- Its servers, the first the one to try first.
    nodes: {Node}
    --- Internal: the JSON of `nodes`, which tells a region given other
    --- servers.
    nodes_text: string
  end

  --- Changes to how a client picks its home region.
  record HomeParams
    --- By region id, what that region's latency is multiplied by when
    --- a home is picked: under 1 favours it, over 1 penalizes it.
    --- Nil for no change; empty sets every score back to 1.
    region_score?: {integer: number}
  end

  --- The DERP map (tailcfg.DERPMap). In a map response after the first,
  --- each field that is nil, `regions` too, is unchanged.
  record Map
    --- Changes to how a home is picked; nil for none.
    home_params?: HomeParams
    --- The regions by id. Ids need not be contiguous.
    regions?: {integer: Region}
    --- Whether Tailscale's own servers are left out, for only those of
    --- `regions`.
    omit_default_regions: boolean
    --- Internal: the JSON of `regions` and of the region score, which
    --- [`DerpMap.equal`] compares.
    regions_text: string
    --- Internal: as `regions_text`.
    score_text: string
  end
end

-- The DERP map as the control server writes it, Go's field names and
-- all, which [`Shape.record_of`] checks; [`DerpMap.decode`] builds the public
-- records from it.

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

--- A region id written as a JSON object's key, or nil where it is none.
local function region_id(text: string): integer?
  if not text:match("^-?%d+$") or #text > 16 then return nil end
  return math.tointeger(tonumber(text))
end

--- `o`, a DERP map's JSON, with no region of its `Regions` null: Go
--- drops those ("against the control server accidentally sending null").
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

--- The JSON of `o`'s `name`, "" where it is missing.
local function text_at(o: {string: Json.Value}, name: string): string
  local value = o[name]
  return if value ~= nil then assert(Json.encode(value)) else "" end
end

--- The DERP map `value` holds: a tailcfg.DERPMap as JSON text, or
--- already decoded (the `DERPMap` of a map response that
--- [`cosmic.json`] read). A region's id is its key in `Regions`,
--- whatever its RegionID says: a tailnet's own map may leave that out,
--- and Go files it by the key. Fields the map does not give are their zero
--- values, as Go reads them, and a region sent as `null` is left out.
--- Nil and a [`Failure`] naming the field where one that is read is of
--- the wrong type, or a key is no number.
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

--- `new`, a map control sent after `last`, over it, as Go merges them: a
--- map with no `regions` keeps the last one's, and whether Tailscale's
--- own are left out with them; one with no `home_params` keeps the last
--- one's, and `home_params` with no `region_score` the last score.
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

--- Whether two maps say the same: a control server sends its map again,
--- unchanged, on each new connection and with other changes.
function DerpMap.equal(a: DerpMap.Map, b: DerpMap.Map): boolean
  return a.regions_text == b.regions_text and a.score_text == b.score_text and
    a.omit_default_regions == b.omit_default_regions
end

return DerpMap
