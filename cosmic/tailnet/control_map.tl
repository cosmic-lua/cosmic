--- A node's view of its tailnet, built from the map responses its
--- control server streams: [`ControlMap.session`] takes each response,
--- decoded from its JSON, in turn and returns the
--- [`ControlMap.NetMap`] it leaves, the self node, the peers, the users
--- and the DERP map, as Go's
--- `tailscale.com/control/controlclient` mapSession builds its
--- `netmap.NetworkMap`.
---
---     local session = ControlMap.session(node.public.bytes)
---     local response = assert(Json.decode_object(json_text, { null_value = Json.null }))
---     local netmap = assert(session:apply(response))
---     if netmap ~= false then
---       for _, peer in ipairs(netmap.peers) do print(peer.name, peer.addresses[1]) end
---     end
---
--- The first response holds the whole map; each one after holds what
--- changed: peers added or changed whole (`PeersChanged`), removed
--- (`PeersRemoved`), changed in part (`PeersChangedPatch`,
--- `OnlineChange`, `PeerSeenChange`), and the self node, the DERP map,
--- the domain, the user profiles, the packet filter and the DNS
--- configuration, each where it is sent, kept where it is not. A
--- response that lists `Peers` replaces them all, and Go then reads none
--- of the partial changes beside it; neither does this. A keep-alive
--- changes nothing.
---
--- Nothing here does I/O: [`cosmic.tailnet.control`] reads the
--- responses off the wire and hands each to a session. The control
--- server is trusted to describe the tailnet, but a value of the wrong
--- type, a key that does not parse, or a node with no ID fails the
--- response rather than raise. A peer with no node key is kept, as Go
--- keeps it, but left out of [`ControlMap.NetMap`]'s `peers` until a
--- change gives it one: WireGuard has no way to reach it.
--- @public

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local TailKey = require("cosmic.tailnet.key")
local Time = require("cosmic.time")

--- The address a node's legacy `DERP` field names its home region by:
--- `127.3.3.40:<region>`.
local DERP_MAGIC_IP <const> = "127.3.3.40"

local record ControlMap
  --- A user, as control describes them.
  record UserProfile
    --- The user's ID in the tailnet.
    id: integer
    --- The name they log in as, `alice@example.com`.
    login_name: string
    --- The name to show for them.
    display_name: string
    --- Where their picture is; "" for none.
    profile_pic_url: string
  end

  --- A node of the tailnet: the self node or a peer. Keys are their 32
  --- raw bytes, as [`cosmic.key`]'s `Key.public("x25519", bytes)` and
  --- the WireGuard and DERP modules take them; [`TailKey.public_text`]
  --- writes their text. A node is not changed once a NetMap holds it: a
  --- later change makes a new one, so a NetMap stays as it was.
  record Node
    --- The node's ID, which control numbers its changes by.
    id: integer
    --- Its stable ID, a string that never names another node.
    stable_id: string
    --- Its MagicDNS name, a FQDN with its final dot
    --- (`host.tailnet.ts.net.`), as control sends it.
    name: string
    --- The ID of the user that owns it.
    user: integer
    --- The ID of the user that shared it into this tailnet, 0 for none.
    sharer: integer
    --- Its node key, which WireGuard knows it by: 32 bytes ("" only for a
    --- peer control sent with none, which no NetMap lists).
    mut key: string
    --- When its key expires, RFC 3339; "" for never.
    mut key_expiry: string
    --- Its machine key, 32 bytes; "" where control did not send one.
    machine: string
    --- Its disco key, 32 bytes; "" where it has none.
    mut disco_key: string
    --- Its tailnet addresses, as prefixes: `100.64.0.1/32`, `fd7a:115c:a1e0::1/128`.
    addresses: {string}
    --- The prefixes it may send from and be sent to: its addresses and
    --- any routes it serves. Where control sends none, its addresses,
    --- as Go reads it.
    allowed_ips: {string}
    --- Where it may be reached directly, `ip:port`, IPv6 in brackets.
    mut endpoints: {string}
    --- The DERP region it is reached through, 0 for none: `HomeDERP`,
    --- or the legacy `DERP` address `127.3.3.40:<region>`.
    mut home_derp: integer
    --- Its host name, from its Hostinfo; "" where it has none.
    hostname: string
    --- The rest of its Hostinfo, as JSON.
    hostinfo: {string: Json.Value}
    --- Whether it is connected to control; nil where control does not say.
    mut online?: boolean
    --- When it was last connected, RFC 3339; "" where control does not say.
    mut last_seen: string
    --- Its ACL tags, `tag:server`.
    tags: {string}
    --- The subnet routes it is the primary router of.
    primary_routes: {string}
    --- Its capability version, 0 where control does not say.
    mut cap: integer
    --- Its capabilities, name to arguments (each a JSON array, or
    --- [`Json.null`]); `Capabilities` of an older server are read in as
    --- names with [`Json.null`].
    mut cap_map: {string: Json.Value}
    --- Whether it is authorized to join.
    machine_authorized: boolean
    --- Whether its key has expired: reach it no more.
    expired: boolean
    --- Whether it speaks WireGuard alone, with no disco.
    is_wireguard_only: boolean
  end

  --- The tailnet as a node sees it after a map response.
  record NetMap
    --- This node.
    self: ControlMap.Node
    --- This node's key, 32 bytes, as the session was made with.
    node_key: string
    --- This machine's key, 32 bytes, or "".
    machine_key: string
    --- The peers, by ID; where two share a node key, the one of the
    --- highest ID alone, as Go keeps.
    peers: {ControlMap.Node}
    --- The profiles of the users the self node and the peers name, by ID.
    user_profiles: {integer: ControlMap.UserProfile}
    --- The DERP map, as control sends it in JSON (`Regions`, `HomeParams`,
    --- `OmitDefaultRegions`): nil until control sends one.
    derp_map?: {string: Json.Value}
    --- The tailnet's domain, `example.ts.net`; "" until sent.
    domain: string
    --- The DNS configuration, as control sends it in JSON; nil until sent.
    dns?: {string: Json.Value}
    --- The packet filter's rules, as JSON (`SrcIPs`, `DstPorts`, ...):
    --- `PacketFilter`, or the named `PacketFilters` in the order of their
    --- names, as Go joins them.
    packet_filter: {Json.Value}
    --- The response's `ControlTime` (RFC 3339), control's clock as it
    --- sent it; "" where the response gave none.
    control_time: string
  end

  --- What a node's state is kept in: [`ControlMap.session`] makes one.
  record Session
    --- Applies one map response, its JSON decoded with `null_value =
    --- Json.null`: the NetMap it leaves, `false` for a keep-alive, which
    --- changes nothing, or nil and a [`Failure`] for an object that is
    --- not a map response, or a first response with no self node. A
    --- failed response changes nothing.
    apply: function(Session, response: {string: Json.Value}): (ControlMap.NetMap | false) | (nil, Failure)
  end
end

-- The records below are parts of a map response as control writes them,
-- Go's field names and all, which [`Shape.record_of`] checks. A field
-- that holds any JSON (`Hostinfo`, `CapMap`, `DNSConfig`...) has no
-- shape, and is read from the response itself.

--- A tailcfg.Node.
local record WireNode
  ID: integer
  StableID?: string
  Name?: string
  User?: integer
  Sharer?: integer
  Key?: string
  KeyExpiry?: string
  Machine?: string
  DiscoKey?: string
  Addresses?: {string}
  AllowedIPs?: {string}
  Endpoints?: {string}
  DERP?: string
  HomeDERP?: integer
  Cap?: integer
  Tags?: {string}
  PrimaryRoutes?: {string}
  LastSeen?: string
  Online?: boolean
  MachineAuthorized?: boolean
  Capabilities?: {string}
  UnsignedPeerAPIOnly?: boolean
  Expired?: boolean
  IsWireGuardOnly?: boolean
end

--- A tailcfg.PeerChange.
local record WirePatch
  NodeID: integer
  DERPRegion?: integer
  Cap?: integer
  Endpoints?: {string}
  Key?: string
  KeyExpiry?: string
  DiscoKey?: string
  Online?: boolean
  LastSeen?: string
end

--- A tailcfg.UserProfile.
local record WireProfile
  ID: integer
  LoginName?: string
  DisplayName?: string
  ProfilePicURL?: string
end

--- The fields of a tailcfg.MapResponse that have a shape, but for its nodes.
local record WireResponse
  KeepAlive?: boolean
  PeersRemoved?: {integer}
  UserProfiles?: {WireProfile}
  Domain?: string
  ControlTime?: string
end

local NODE <const> = Shape.record_of("WireNode")
local PATCH <const> = Shape.record_of("WirePatch")
local RESPONSE <const> = Shape.record_of("WireResponse")

--- A decode or shape error, as a response's refusal.
local function refuse(message: string): Failure
  return Failure.new("tailnet.control_map: " .. message)
end

--- The raw bytes of the key text `text` of `kind`; "" where it is
--- missing or all zero, as Go's zero key is no key.
local function key_of(kind: TailKey.Kind, text?: string, where: string): (string) | (nil, Failure)
  if text == nil then return "" end
  local public, why = TailKey.parse_public(kind, text)
  if public == nil then return nil, refuse(where .. ": " .. why.message) end
  if public.bytes == string.rep("\0", 32) then return "" end
  return public.bytes
end

--- The JSON object `v`, {} where it is missing or null.
local function object_at(v?: Json.Value, where: string): ({string: Json.Value}) | (nil, Failure)
  if v == nil or v == Json.null then return {} end
  local o = Json.object_of(v)
  if o == nil then return nil, refuse(where .. " is not an object") end
  return o
end

--- The JSON array `v`, {} where it is missing or null.
local function array_at(v?: Json.Value, where: string): ({Json.Value}) | (nil, Failure)
  if v == nil or v == Json.null then return {} end
  local list = Json.array_of(v)
  if list == nil then return nil, refuse(where .. " is not an array") end
  return list
end

--- A copy of `t`, one level deep.
local function shallow<K is Key, V>(t: {K: V}): mut {K: V}
  local out: mut {K: V} = {}
  for k, v in pairs(t) do
    out[k] = v
  end
  return out
end

--- Whether two lists of strings are the same, in order.
local function same_list(a: {string}, b: {string}): boolean
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

--- The home region a legacy `DERP` address names, or 0.
local function legacy_derp(text: string): integer
  local host, port = text:match("^([%d.]+):(%d+)$")
  if host ~= DERP_MAGIC_IP or port == nil then return 0 end
  return math.tointeger(tonumber(port)) or 0
end

--- The Node of a JSON object, with Go's upgradeNode applied: the home
--- DERP region read from the legacy field, and AllowedIPs its addresses
--- where none is sent (or where the node is UnsignedPeerAPIOnly). A
--- node with no Key fails unless `keyless` allows it (a peer), when its
--- key is "".
local function node_of(v: Json.Value, where: string, keyless: boolean): (ControlMap.Node) | (nil, Failure)
  local o, why = object_at(v, where)
  if o == nil then return nil, why end
  local w, bad = NODE:into(o)
  if w == nil then return nil, refuse(where .. ": " .. tostring(bad)) end
  local key, why2 = key_of("node", w.Key, where .. ".Key")
  if key == nil then return nil, why2 end
  if key == "" and not keyless then return nil, refuse(where .. " has no Key") end
  local machine, why3 = key_of("machine", w.Machine, where .. ".Machine")
  if machine == nil then return nil, why3 end
  local disco, why4 = key_of("disco", w.DiscoKey, where .. ".DiscoKey")
  if disco == nil then return nil, why4 end
  local hostinfo, why5 = object_at(o["Hostinfo"], where .. ".Hostinfo")
  if hostinfo == nil then return nil, why5 end
  local cap_map, why6 = object_at(o["CapMap"], where .. ".CapMap")
  if cap_map == nil then return nil, why6 end
  local capabilities = w.Capabilities or {}
  if #capabilities > 0 then
    local merged = shallow(cap_map)
    for _, name in ipairs(capabilities) do
      if merged[name] == nil then merged[name] = Json.null end
    end
    cap_map = merged
  end
  local addresses = w.Addresses or {}
  local allowed = w.AllowedIPs or addresses
  if w.UnsignedPeerAPIOnly == true and not same_list(allowed, addresses) then
    allowed = addresses
  end
  local home = w.HomeDERP or 0
  if home == 0 then home = legacy_derp(w.DERP or "") end
  return {
    id = w.ID, stable_id = w.StableID or "", name = w.Name or "", user = w.User or 0, sharer = w.Sharer or 0, key = key,
    key_expiry = w.KeyExpiry or "", machine = machine, disco_key = disco, addresses = addresses, allowed_ips = allowed,
    endpoints = w.Endpoints or {}, home_derp = home, hostname = Json.string_of(hostinfo["Hostname"]) or "",
    hostinfo = hostinfo, online = w.Online, last_seen = w.LastSeen or "", tags = w.Tags or {},
    primary_routes = w.PrimaryRoutes or {}, cap = w.Cap or 0, cap_map = cap_map,
    machine_authorized = w.MachineAuthorized == true, expired = w.Expired == true,
    is_wireguard_only = w.IsWireGuardOnly == true,
  }
end

--- A copy of `n` to patch: a node a NetMap holds is never changed.
local function copy(n: ControlMap.Node): ControlMap.Node
  return {
    id = n.id, stable_id = n.stable_id, name = n.name, user = n.user, sharer = n.sharer, key = n.key,
    key_expiry = n.key_expiry, machine = n.machine, disco_key = n.disco_key, addresses = n.addresses,
    allowed_ips = n.allowed_ips, endpoints = n.endpoints, home_derp = n.home_derp, hostname = n.hostname,
    hostinfo = n.hostinfo, online = n.online, last_seen = n.last_seen, tags = n.tags,
    primary_routes = n.primary_routes, cap = n.cap, cap_map = n.cap_map, machine_authorized = n.machine_authorized,
    expired = n.expired, is_wireguard_only = n.is_wireguard_only,
  }
end

--- The nodes of a JSON array of node objects.
local function nodes_of(v?: Json.Value, where: string): ({ControlMap.Node}) | (nil, Failure)
  local list, why = array_at(v, where)
  if list == nil then return nil, why end
  local out: mut {ControlMap.Node} = {}
  for i, item in ipairs(list) do
    local node, why2 = node_of(item, ("%s[%d]"):format(where, i), true)
    if node == nil then return nil, why2 end
    out[#out + 1] = node
  end
  return out
end

--- One peer's partial change `w` (`PeersChangedPatch`), of the JSON
--- object `o`, applied to `n`: a new node.
local function patched(n: ControlMap.Node, w: WirePatch, o: {string: Json.Value},
                       where: string): (ControlMap.Node) | (nil, Failure)
  local out = copy(n)
  if (w.DERPRegion or 0) ~= 0 then out.home_derp = w.DERPRegion! end
  if (w.Cap or 0) ~= 0 then out.cap = w.Cap! end
  out.endpoints = w.Endpoints or n.endpoints
  if w.Key ~= nil then
    local key, why = key_of("node", w.Key, where .. ".Key")
    if key == nil then return nil, why end
    if key == "" then return nil, refuse(where .. ".Key is the zero key") end
    out.key = key
  end
  if w.DiscoKey ~= nil then
    local disco, why = key_of("disco", w.DiscoKey, where .. ".DiscoKey")
    if disco == nil then return nil, why end
    out.disco_key = disco
  end
  if w.Online ~= nil then out.online = w.Online end
  out.last_seen = w.LastSeen or n.last_seen
  out.key_expiry = w.KeyExpiry or n.key_expiry
  local caps = o["CapMap"]
  if caps ~= nil and caps ~= Json.null then
    local cap_map, why = object_at(caps, where .. ".CapMap")
    if cap_map == nil then return nil, why end
    out.cap_map = cap_map
  end
  return out
end

--- The integer of a node ID written as an object's key, decimal as Go's
--- strconv.ParseInt reads it, or nil.
local function id_of_key(k: string): integer?
  if k:match("^[+-]?%d+$") == nil then return nil end
  return math.tointeger(tonumber(k))
end

--- The node IDs and booleans of a `{"<id>": bool}` object (`OnlineChange`,
--- `PeerSeenChange`), a null as false, as Go's JSON decoding reads them.
local function flags_of(v?: Json.Value, where: string): ({integer: boolean}) | (nil, Failure)
  local o, why = object_at(v, where)
  if o == nil then return nil, why end
  local out: mut {integer: boolean} = {}
  for k, flag in pairs(o) do
    local id = id_of_key(k)
    if id == nil then return nil, refuse(("%s has the key %q, not a node ID"):format(where, k)) end
    if flag == Json.null then
      out[id] = false
    elseif flag is boolean then
      out[id] = flag
    else
      return nil, refuse(("%s[%q] is not a boolean"):format(where, k))
    end
  end
  return out
end

--- The state a session keeps between responses.
local record State
  node_key: string
  machine_key: string
  mut self?: ControlMap.Node
  mut peers: {integer: ControlMap.Node}
  mut profiles: {integer: ControlMap.UserProfile}
  mut derp_map?: {string: Json.Value}
  mut domain: string
  mut dns?: {string: Json.Value}
  mut filters: {string: {Json.Value}}
end

--- The DERP map `dm` merged over the last, as Go merges it: a map with no
--- `Regions` keeps the last one's regions (and `OmitDefaultRegions`),
--- one with no `HomeParams` keeps the last one's, and `HomeParams` with
--- no `RegionScore` keeps the last score. A region sent as null is
--- dropped, as Go drops it.
local function merged_derp(dm: {string: Json.Value}, last?: {string: Json.Value}): {string: Json.Value}
  local out = shallow(dm)
  local regions = Json.object_of(out["Regions"])
  if regions ~= nil then
    local kept: mut {string: Json.Value} = {}
    for id, region in pairs(regions) do
      if region ~= Json.null then kept[id] = region end
    end
    out["Regions"] = kept
  end
  if last ~= nil then
    if regions == nil then
      for _, name in ipairs({ "Regions", "OmitDefaultRegions" }) do
        local kept = last[name]
        if kept ~= nil then out[name] = kept end
      end
    end
    local params = Json.object_of(out["HomeParams"])
    local old_params = last["HomeParams"]
    if params == nil then
      if old_params ~= nil then out["HomeParams"] = old_params end
    else
      local old = Json.object_of(old_params)
      local score = if old ~= nil then old["RegionScore"] else nil end
      if score ~= nil and Json.object_of(params["RegionScore"]) == nil then
        local both = shallow(params)
        both["RegionScore"] = score
        out["HomeParams"] = both
      end
    end
  end
  return out
end

--- The NetMap `s` holds now.
local function netmap_of(s: State, control_time: string): ControlMap.NetMap
  local ids: mut {integer} = {}
  for id in pairs(s.peers) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  -- Where two peers share a node key, the last by ID wins, as in Go. A
  -- peer with no key is left out.
  local winner: mut {string: integer} = {}
  for _, id in ipairs(ids) do
    winner[s.peers[id]!.key] = id
  end
  local peers: mut {ControlMap.Node} = {}
  for _, id in ipairs(ids) do
    local peer = s.peers[id]!
    if peer.key ~= "" and winner[peer.key] == id then peers[#peers + 1] = peer end
  end
  local self = assert(s.self)
  local profiles: mut {integer: ControlMap.UserProfile} = {}
  local function add(user: integer)
    local p = s.profiles[user]
    if p ~= nil then profiles[user] = p end
  end
  add(self.user)
  for _, peer in ipairs(peers) do
    add(peer.sharer)
    add(peer.user)
  end
  local names: mut {string} = {}
  for name in pairs(s.filters) do
    names[#names + 1] = name
  end
  table.sort(names)
  local rules: mut {Json.Value} = {}
  for _, name in ipairs(names) do
    for _, rule in ipairs(s.filters[name]!) do
      rules[#rules + 1] = rule
    end
  end
  return {
    self = self, node_key = s.node_key, machine_key = s.machine_key, peers = peers, user_profiles = profiles,
    derp_map = s.derp_map, domain = s.domain, dns = s.dns, packet_filter = rules,
    control_time = control_time,
  }
end

--- What one response changes, worked out whole before any of it is
--- kept, so a response that fails part way changes nothing.
local function apply(s: State, r: {string: Json.Value}): (ControlMap.NetMap | false) | (nil, Failure)
  local w, bad = RESPONSE:into(r)
  if w == nil then return nil, refuse(tostring(bad)) end
  if w.KeepAlive == true then return false end
  local self = s.self
  local node_value = r["Node"]
  if node_value ~= nil and node_value ~= Json.null then
    local node, why = node_of(node_value, "Node", false)
    if node == nil then return nil, why end
    self = node
  end
  if self == nil then return nil, refuse("the first map response holds no Node") end

  local peers = s.peers
  local full, why1 = nodes_of(r["Peers"], "Peers")
  if full == nil then return nil, why1 end
  if #full > 0 then
    local all: mut {integer: ControlMap.Node} = {}
    for _, n in ipairs(full) do
      all[n.id] = n
    end
    peers = all
  else
    local next_peers: mut {integer: ControlMap.Node} = shallow(peers)
    for _, id in ipairs(w.PeersRemoved or {}) do
      next_peers[id] = nil
    end
    local changed, why2 = nodes_of(r["PeersChanged"], "PeersChanged")
    if changed == nil then return nil, why2 end
    for _, n in ipairs(changed) do
      next_peers[n.id] = n
    end
    local seen, why3 = flags_of(r["PeerSeenChange"], "PeerSeenChange")
    if seen == nil then return nil, why3 end
    for id, v in pairs(seen) do
      local peer = next_peers[id]
      if peer ~= nil then
        local out = copy(peer)
        out.last_seen = if v then Time.format_rfc3339(Clock.now_ns()) else "" end
        next_peers[id] = out
      end
    end
    local online, why4 = flags_of(r["OnlineChange"], "OnlineChange")
    if online == nil then return nil, why4 end
    for id, v in pairs(online) do
      local peer = next_peers[id]
      if peer ~= nil then
        local out = copy(peer)
        out.online = v
        next_peers[id] = out
      end
    end
    local patches, why5 = array_at(r["PeersChangedPatch"], "PeersChangedPatch")
    if patches == nil then return nil, why5 end
    for i, v in ipairs(patches) do
      local where = ("PeersChangedPatch[%d]"):format(i)
      local o, why6 = object_at(v, where)
      if o == nil then return nil, why6 end
      local patch, bad2 = PATCH:into(o)
      if patch == nil then return nil, refuse(where .. ": " .. tostring(bad2)) end
      local peer = next_peers[patch.NodeID]
      if peer ~= nil then
        local out, why7 = patched(peer, patch, o, where)
        if out == nil then return nil, why7 end
        next_peers[patch.NodeID] = out
      end
    end
    peers = next_peers
  end

  local profiles = s.profiles
  local listed = w.UserProfiles
  if listed ~= nil then
    local next_profiles: mut {integer: ControlMap.UserProfile} = shallow(profiles)
    for _, p in ipairs(listed) do
      next_profiles[p.ID] = {
        id = p.ID, login_name = p.LoginName or "", display_name = p.DisplayName or "", profile_pic_url = p.ProfilePicURL or "",
      }
    end
    profiles = next_profiles
  end

  -- TODO: decode the DERP map into the DERP client's own types once it
  -- has them, so the two read one shape; it stays control's JSON here.
  local derp_map = s.derp_map
  local dm = r["DERPMap"]
  if dm ~= nil and dm ~= Json.null then
    local o = Json.object_of(dm)
    if o == nil then return nil, refuse("DERPMap is not an object") end
    derp_map = merged_derp(o, derp_map)
  end

  local filters = s.filters
  local base = r["PacketFilter"]
  if base ~= nil and base ~= Json.null then
    local list = Json.array_of(base)
    if list == nil then return nil, refuse("PacketFilter is not an array") end
    local next_filters = shallow(filters)
    next_filters["base"] = list
    filters = next_filters
  end
  local named = r["PacketFilters"]
  if named ~= nil and named ~= Json.null then
    local o = Json.object_of(named)
    if o == nil then return nil, refuse("PacketFilters is not an object") end
    local next_filters: mut {string: {Json.Value}} = if o["*"] == Json.null then {} else shallow(filters) end
    for name, v in pairs(o) do
      if name ~= "*" then
        if v == Json.null then
          next_filters[name] = nil
        else
          local list = Json.array_of(v)
          if list == nil then return nil, refuse("PacketFilters." .. name .. " is not an array") end
          next_filters[name] = list
        end
      end
    end
    filters = next_filters
  end

  local dns = s.dns
  local dns_value = r["DNSConfig"]
  if dns_value ~= nil and dns_value ~= Json.null then
    local o = Json.object_of(dns_value)
    if o == nil then return nil, refuse("DNSConfig is not an object") end
    dns = o
  end
  s.self = self
  s.peers = peers
  s.profiles = profiles
  s.derp_map = derp_map
  s.filters = filters
  s.dns = dns
  if (w.Domain or "") ~= "" then s.domain = w.Domain! end
  return netmap_of(s, w.ControlTime or "")
end

--- The session of the node whose key is `node_key` (32 bytes), on the
--- machine whose key is `machine_key` (32 bytes, or nil), before its first
--- map response.
function ControlMap.session(node_key: string, machine_key?: string): ControlMap.Session
  local s: State = {
    node_key = node_key, machine_key = machine_key or "", peers = {}, profiles = {}, domain = "", filters = {},
  }
  local session: ControlMap.Session = {
    apply = function(_: ControlMap.Session, response: {string: Json.Value}):
      (ControlMap.NetMap | false) | (nil, Failure)
      return apply(s, response)
    end,
  }
  return session
end

return ControlMap
