--- Packet filter for incoming packets on a [`cosmic.tailnet`] node, matching Go's `wgengine/filter`. Control sends
--- the rules in the netmap (`PacketFilter`, [`ControlMap.NetMap.packet_filter`]). Each rule lists sources (`SrcIPs`),
--- destinations with ports (`DstPorts`), and protocols (`IPProto`). The filter drops any packet that opens something
--- no rule allows.
---
---     local filter = NodeFilter.new(netmap.packet_filter)
---     local header = assert(Packet.parse(packet))
---     if NodeFilter.allows_in(filter, header) then stack:input(packet) end
---
--- As in Go, incoming packets pass under these rules:
---
--- - A non-SYN TCP segment always passes (only a SYN opens a connection).
--- - An ICMP echo reply or error passes, as does any ICMP to an address where a rule opens a port.
--- - A UDP datagram passes if it replies to one of the 512 most recently used outbound flows
---   ([`NodeFilter.note_out`]) or if a rule allows it.
--- - Any other protocol passes if a rule lists it and opens every port.
---
--- [`NodeFilter.caps`] reads each rule's `CapGrant`s to find what the policy grants a peer at an address of this node
--- or of a Service it hosts. [`cosmic.tailnet.Node.whois`] reports those capabilities.
---
--- A source or destination is `*`, an address, a prefix, or a range `a-b` of one address family. Names that control
--- resolves itself (`autogroup:`) match nothing here.
--- @public

-- TODO: the rules' SrcCaps (a source named by a capability its node
-- has, not an address); waits on a tailnet whose policy sends them.

local Json = require("cosmic.json")
local Packet = require("cosmic.netstack.packet")
local Ip = require("cosmic.net.ip")
local PrefixTable = require("internal.cosmic.prefix_table")

--- The default protocols for a rule that lists none, matching Go's filter: TCP, UDP, ICMP, and ICMPv6.
local DEFAULT_PROTOCOLS <const>: {integer: boolean} = { [6] = true, [17] = true, [1] = true, [58] = true }

--- Maximum number of outbound UDP flows tracked for incoming replies, matching Go's 512-entry LRU.
local FLOWS_MOST <const> = 512

local type Prefix = Ip.Prefix

--- A range of addresses, first to last.
local record Range
  --- The first address's bytes.
  low: string
  --- The last address's bytes, of the same family.
  high: string
end

--- A set of addresses: prefixes and ranges.
local record Set
  --- Its prefixes.
  prefixes: PrefixTable.Table<boolean>
  --- Its ranges.
  ranges: mut {Range}
end

--- Returns an empty set.
local function new_set(): Set
  return { prefixes = PrefixTable.new(), ranges = {} }
end

--- A destination of a rule: its addresses and its ports.
local record Destination
  --- Its addresses.
  set: Set
  --- The first port it opens.
  first: integer
  --- The last port it opens.
  last: integer
end

--- A grant of capabilities: where it applies, and what it gives.
local record Grant
  --- The node addresses it applies at.
  destinations: Set
  --- Each capability's name to its values.
  caps: {string: {Json.Value}}
end

--- A rule read from its JSON.
local record Rule
  --- Where a packet it allows comes from.
  sources: Set
  --- Where such a packet may go.
  destinations: {Destination}
  --- The protocol numbers it allows.
  protocols: {integer: boolean}
  --- Its grants of capabilities.
  grants: {Grant}
end

--- Returns the prefix parsed from `text` (a bare address is a full-length prefix), or nil. Rejects prefixes with bits
--- set past their length, matching Go.
local STRICT <const>: Ip.PrefixOptions = { strict = true }
local function prefix_of(text: string): Prefix?
  return Ip.prefix(text, STRICT)
end

--- Adds what `text` names to `set`: `*`, an address, a prefix, or a range.
local function add(set: Set, text: string)
  if text == "*" then
    PrefixTable.put(set.prefixes, assert(prefix_of("0.0.0.0/0")), true)
    PrefixTable.put(set.prefixes, assert(prefix_of("::/0")), true)
    return
  end
  local a, b = text:match("^([^-]+)-([^-]+)$")
  if a ~= nil and b ~= nil then
    local low, high = Packet.address(a), Packet.address(b)
    if low ~= nil and high ~= nil and #low == #high and low <= high then
      set.ranges[#set.ranges + 1] = { low = low, high = high }
    end
    return
  end
  local prefix = prefix_of(text)
  if prefix ~= nil then PrefixTable.put(set.prefixes, prefix, true) end
end

--- Returns whether `set` contains `address` (raw address bytes).
local function holds(set: Set, address: string): boolean
  if PrefixTable.lookup(set.prefixes, address) ~= nil then return true end
  for _, r in ipairs(set.ranges) do
    if #r.low == #address and address >= r.low and address <= r.high then return true end
  end
  return false
end

--- Returns the strings from JSON array `v`, or an empty list if `v` is not an array.
local function strings(v?: Json.Value): {string}
  local out: mut {string} = {}
  local list, _ = Json.to_array(v)
  for _, each in ipairs(list or {}) do
    if each is string then out[#out + 1] = each end
  end
  return out
end

local function set_of(v?: Json.Value): Set
  local set = new_set()
  for _, text in ipairs(strings(v)) do
    add(set, text)
  end
  return set
end

--- Parses a rule from JSON value `v`. Values of the wrong shape match nothing.
local function rule_of(v: Json.Value): Rule
  local o = Json.object_of(v) or {}
  local destinations: mut {Destination} = {}
  local list, _ = Json.to_array(o["DstPorts"])
  for _, each in ipairs(list or {}) do
    local d = Json.object_of(each) or {}
    local ip = d["IP"]
    local set = new_set()
    if ip is string then add(set, ip) end
    local ports = Json.object_of(d["Ports"]) or {}
    local first = Json.integer_of(ports["First"]) or 0
    local last = Json.integer_of(ports["Last"]) or 0
    destinations[#destinations + 1] = { set = set, first = first, last = last }
  end
  local protocols: mut {integer: boolean} = {}
  -- A non-empty `IPProto` list overrides the defaults even if none of its entries is a valid protocol (0 to 255).
  -- Matching Go, a rule with no valid protocols allows nothing.
  local protos, _ = Json.to_array(o["IPProto"])
  local named = protos ~= nil and #protos > 0
  for _, each in ipairs(protos or {}) do
    local n = Json.integer_of(each)
    if n ~= nil and n >= 0 and n <= 0xff then protocols[n] = true end
  end
  local grants: mut {Grant} = {}
  local caps_list, _ = Json.to_array(o["CapGrant"])
  for _, each in ipairs(caps_list or {}) do
    local g = Json.object_of(each) or {}
    local caps: mut {string: {Json.Value}} = {}
    for name, values in pairs(Json.object_of(g["CapMap"]) or {}) do
      local array, _ = Json.to_array(values)
      caps[name] = array or {}
    end
    -- An older server lists capabilities with no values.
    for _, name in ipairs(strings(g["Caps"])) do
      if caps[name] == nil then caps[name] = {} end
    end
    grants[#grants + 1] = { destinations = set_of(g["Dsts"]), caps = caps }
  end
  return {
    sources = set_of(o["SrcIPs"]), destinations = destinations,
    protocols = if named then protocols else DEFAULT_PROTOCOLS end, grants = grants,
  }
end

--- An outbound UDP flow, linked in order of last use.
local record Flow
  --- Its key ([`flow_key`]).
  key: string
  --- The flow used next after it; nil for the newest.
  mut newer?: Flow
  --- The flow used last before it; nil for the oldest.
  mut older?: Flow
end

--- The [`FLOWS_MOST`] most recently used UDP flows the node sent, kept in a list and map like Go's flowtrack.Cache.
--- Using a list makes updating a flow and dropping the oldest cost the same regardless of packet count, since a peer
--- replies on a flow as often as it likes.
local record Flows
  --- Each flow by its key.
  by_key: mut {string: Flow}
  --- The flow used longest ago.
  mut oldest?: Flow
  --- The flow used last.
  mut newest?: Flow
  --- How many flows `by_key` holds.
  mut count: integer
end

local record NodeFilter
  --- A prefix of addresses: internal.
  type Prefix = Prefix
  --- A range of addresses: internal.
  type Range = Range
  --- A set of addresses: internal.
  type Set = Set
  --- A destination of a rule: internal.
  type Destination = Destination
  --- A grant of capabilities: internal.
  type Grant = Grant
  --- A rule: internal.
  type Rule = Rule
  --- A UDP flow the node sent: internal.
  type Flow = Flow
  --- The UDP flows the node sent, those last used: internal.
  type Flows = Flows
  --- The filter of a node: see the module's description.
  record Filter
    --- Internal: the rules, in order.
    rules: {Rule}
    --- Internal: the UDP flows sent.
    flows: Flows
  end
end

local type Filter = NodeFilter.Filter

--- The key of a UDP flow from `source`:`sport` to `destination`:`dport`.
local function flow_key(source: string, sport: integer, destination: string, dport: integer): string
  return source .. string.pack(">I2", sport) .. destination .. string.pack(">I2", dport)
end

--- Returns the ports of a TCP or UDP payload, or nil if it is too short.
local function ports(header: Packet.Header): integer?, integer?
  if header.last - header.first + 1 < 4 then return nil, nil end
  local sport, dport = string.unpack(">I2I2", header.packet, header.first)
  return math.tointeger(sport)!, math.tointeger(dport)!
end

--- Returns whether a rule of `f` allows `header` at `port`. When `port` is nil, the destination must open every port
--- (Go's matchProtoAndIPsOnlyIfAllPorts, for protocols without ports).
local function matched(f: Filter, header: Packet.Header, port?: integer): boolean
  -- Check protocol, port and destination first because rules list few of them. Check sources, which may number in the
  -- thousands, only if those match.
  for _, rule in ipairs(f.rules) do
    if rule.protocols[header.protocol] == true then
      for _, d in ipairs(rule.destinations) do
        local opens = if port == nil then d.first == 0 and d.last == 65535
          else port >= d.first and port <= d.last end
        if opens and holds(d.set, header.destination) then
          if holds(rule.sources, header.source) then return true end
          break
        end
      end
    end
  end
  return false
end

--- Returns whether a rule of `f` allows `header` to reach its destination at any port, ignoring the rule's protocols
--- (Go's matchIPsOnly, for ICMP).
local function matched_ips(f: Filter, header: Packet.Header): boolean
  for _, rule in ipairs(f.rules) do
    for _, d in ipairs(rule.destinations) do
      if holds(d.set, header.destination) then
        if holds(rule.sources, header.source) then return true end
        break
      end
    end
  end
  return false
end

--- Takes `flow` out of the list of `flows`.
local function unlink(flows: Flows, flow: Flow)
  local older, newer = flow.older, flow.newer
  if older ~= nil then older.newer = newer else flows.oldest = newer end
  if newer ~= nil then newer.older = older else flows.newest = older end
end

--- Adds `flow`, which must not be in any list, to `flows` as the newest.
local function link(flows: Flows, flow: Flow)
  local last = flows.newest
  flow.older, flow.newer = last, nil
  if last ~= nil then last.newer = flow else flows.oldest = flow end
  flows.newest = flow
end

--- Makes `flow` in `flows` the most recently used.
local function touch(flows: Flows, flow: Flow)
  if flows.newest == flow then return end
  unlink(flows, flow)
  link(flows, flow)
end

--- Returns whether `header`, a packet from a peer, may pass to the node's stack.
function NodeFilter.allows_in(f: Filter, header: Packet.Header): boolean
  local protocol = header.protocol
  -- The payload is read in place, never copied.
  local packet, first = header.packet, header.first
  local length = header.last - first + 1
  if protocol == Packet.TCP then
    if length < 14 then return false end
    local flags = packet:byte(first + 13)!
    -- SYN without ACK opens a connection; anything else rides on one.
    if (flags & 0x12) ~= 0x02 then return true end
    local _, dport = ports(header)
    return matched(f, header, dport)
  elseif protocol == Packet.UDP then
    local sport, dport = ports(header)
    if sport == nil or dport == nil then return false end
    local key = flow_key(header.destination, dport, header.source, sport)
    local flow = f.flows.by_key[key]
    if flow ~= nil then
      touch(f.flows, flow)
      return true
    end
    return matched(f, header, dport)
  elseif protocol == Packet.ICMP or protocol == Packet.ICMPV6 then
    -- Go reads an ICMP message's type only when its full 8-byte header is present.
    if length >= 8 then
      local kind, code = packet:byte(first)!, packet:byte(first + 1)!
      if protocol == Packet.ICMP then
        -- An echo reply; unreachable, time exceeded, parameter problem.
        if (kind == 0 and code == 0) or kind == 3 or kind == 11 or kind == 12 then return true end
      else
        -- An echo reply; unreachable, too big, time exceeded, parameter problem.
        if (kind == 129 and code == 0) or (kind >= 1 and kind <= 4) then return true end
      end
    end
    -- Any open port to the address allows ICMP to it.
    return matched_ips(f, header)
  end
  return matched(f, header, nil)
end

--- Records an outgoing `packet` from the node's stack so UDP replies to it are allowed in. The stack writes no
--- extension headers, so one byte identifies non-UDP packets without parsing.
function NodeFilter.note_out(f: Filter, packet: string)
  local at = if ((string.byte(packet, 1) or 0) >> 4) == 6 then 7 else 10 end
  if string.byte(packet, at) ~= Packet.UDP then return end
  local header = Packet.parse(packet)
  if header == nil then return end
  local sport, dport = ports(header)
  if sport == nil or dport == nil then return end
  local key = flow_key(header.source, sport, header.destination, dport)
  local flows = f.flows
  local known = flows.by_key[key]
  if known ~= nil then
    touch(flows, known)
    return
  end
  local flow: Flow = { key = key, newer = nil, older = nil }
  flows.by_key[key] = flow
  link(flows, flow)
  flows.count = flows.count + 1
  local oldest = flows.oldest
  if flows.count > FLOWS_MOST and oldest ~= nil then
    unlink(flows, oldest)
    flows.by_key[oldest.key] = nil
    flows.count = flows.count - 1
  end
end

--- Returns the capabilities that the rules' grants give the peer at `source` on this node at `destination` (each as
--- raw address bytes). Maps each capability name to its values, combining values across grants.
function NodeFilter.caps(f: Filter, source: string, destination: string): {string: {Json.Value}}
  local out: mut {string: mut {Json.Value}} = {}
  for _, rule in ipairs(f.rules) do
    if #rule.grants > 0 and holds(rule.sources, source) then
      for _, g in ipairs(rule.grants) do
        if holds(g.destinations, destination) then
          for name, values in pairs(g.caps) do
            local list: mut {Json.Value} = out[name] or {}
            out[name] = list
            for _, v in ipairs(values) do
              list[#list + 1] = v
            end
          end
        end
      end
    end
  end
  return out
end

--- Returns a filter built from the packet filter's JSON `rules`. With no rules, it allows only replies, matching Go
--- before control sends any.
function NodeFilter.new(rules: {Json.Value}): Filter
  local read: mut {Rule} = {}
  for _, v in ipairs(rules) do
    read[#read + 1] = rule_of(v)
  end
  return { rules = read, flows = { by_key = {}, oldest = nil, newest = nil, count = 0 } }
end

--- Returns a filter with `rules` replacing those of `f`, keeping the recorded outgoing UDP flows.
function NodeFilter.renew(f: Filter, rules: {Json.Value}): Filter
  return { rules = NodeFilter.new(rules).rules, flows = f.flows }
end

return NodeFilter
