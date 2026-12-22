--- Which connections of a sandboxed program its starter makes, and by
--- what: the plan [`Child.start`] draws of `routes` and `tailnet`
--- ([`Child.Options`]) before anything runs, and the dial that answers the
--- relay by it ([`internal.cosmic.relay_route`]). The dial takes no word of
--- the relay's: it makes a connection only to a target of the plan.
---
---     local plan, why = RoutePlan.of({ "db:5432", "api.example.com:443" }, { routes = { ["db:5432"] = dial } })
---     -- plan.routed is { "db:5432" }: the other goes through the relay
---     Route.serve(channel, plan.dial)

local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local type RelayRoute = require("internal.cosmic.relay_route")
local type Stream = require("cosmic.stream")
local Tailnet = require("cosmic.sandbox.tailnet")
local type TsStatus = require("cosmic.tailscale.node")

local record RoutePlan
  --- What a start gives of where its connections go.
  record Given
    --- The dial of each target the caller routes, by the target.
    routes?: {string: RelayRoute.Dial}
    --- The tailnet node its peers' targets go through.
    node?: TsStatus.Dialer
    --- The node's status as the start read it, needed with `node`.
    status?: TsStatus.Status
    --- The MagicDNS suffix the node must keep; nil for any.
    suffix?: string
  end

  --- What is routed, and by what.
  record Plan
    --- The targets routed, in canonical text: the caller's own first,
    --- by key, then the node's.
    routed: {string}
    --- How many of `routed` are the caller's own.
    own: integer
    --- Makes a connection to a target of `routed`, and refuses any other:
    --- by the caller's own route where it has one, else through the node, at
    --- the address its status gives the peer as the dial is made.
    dial: RelayRoute.Dial
  end
end

--- How much of a suffix a node has is quoted: a DNS name's most.
local MOST_SHOWN <const> = 253

--- A target the caller routes, in canonical text, and its dial.
local record OwnRoute
  target: string
  --- The key `routes` gave it by.
  key: string
  dial: RelayRoute.Dial
end

--- The targets of `connect` that `routes` names, in canonical text, each
--- with its dial; nil and why where a key is no such target, or names no
--- host and port.
local function own_routes(connect: {string}, routes: {string: RelayRoute.Dial}?): ({OwnRoute}) | (nil, string)
  local out: mut {OwnRoute} = {}
  if routes == nil then return out end
  local granted: mut {string: boolean} = {}
  for _, text in ipairs(connect) do
    local parsed, _ = Grant.parse(text)
    if parsed ~= nil then granted[parsed.text] = true end
  end
  local keys: mut {string} = {}
  for key in pairs(routes) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for _, key in ipairs(keys) do
    if key:find("^tag:") or key:find("^user:") then
      return nil, "routes \"" .. key .. "\" names tailnet nodes, which the tailnet option routes: route a host and port"
    end
    local parsed, why = Grant.parse(key)
    if parsed == nil then return nil, "routes \"" .. key .. "\": " .. tostring(why) end
    if parsed.kind == "any" or parsed.port == 0 then
      return nil, "routes \"" .. key .. "\" names no single host and port: route each target by its own"
    end
    if granted[parsed.text] == nil then
      return nil, "routes \"" .. key .. "\" is no connect target of the policy: grant it, or drop the route"
    end
    for _, before in ipairs(out) do
      if before.target == parsed.text then
        return nil, "routes \"" .. before.key .. "\" and \"" .. key .. "\" name one target: give it one route"
      end
    end
    out[#out + 1] = { target = parsed.text, key = key, dial = routes[key]! }
  end
  return out
end

--- `name` as names are compared: in lower case, with no final dot.
local function plain_name(name: string): string
  return (name:lower():gsub("%.$", ""))
end

--- `text`, a node's word or its control server's, to quote: it may be of
--- any length, and hold what a terminal acts on.
local function shown(text: string): string
  local printable = text:sub(1, MOST_SHOWN):gsub("[^\33-\126]", "?")
  return if #text > MOST_SHOWN then printable .. "..." else printable end
end

--- Why a start does not take the node of `status`, which is not running:
--- it lists no peer and has no suffix yet, so its peers' names would pass
--- for the host network's. "" where it is running.
--- @param status TsStatus.Status The node's status
--- @return string Why the node is not taken, "" where it is
function RoutePlan.unready(status: TsStatus.Status): string
  if status.backend_state == "Running" then return "" end
  return "the tailnet node is not running (its state is " .. shown(status.backend_state) .. "): bring it up first"
end

--- Why a start that pins the MagicDNS suffix `pinned`
--- ([`Child.Options.tailnet_suffix`]) does not take the node of `status`: it
--- has another suffix, or none. "" where it has the pinned one (in any
--- case, with a final dot or not), or where `pinned` is nil.
--- @param status TsStatus.Status The node's status
--- @param pinned string|nil The suffix the start pins
--- @return string Why the node is not taken, "" where it is
function RoutePlan.unpinned(status: TsStatus.Status, pinned: string?): string
  if pinned == nil then return "" end
  local wanted, had = plain_name(pinned), plain_name(status.magic_dns_suffix)
  if had == "" then
    return "the tailnet node has no MagicDNS suffix, and tailnet_suffix pins \"" .. wanted .. "\""
  end
  if had == wanted then return "" end
  return "the tailnet node's MagicDNS suffix is \"" .. shown(had) .. "\", not the \"" .. wanted .. "\" that tailnet_suffix pins"
end

--- A status already read, as a source of it.
local class Read is TsStatus.Source
  held: TsStatus.Status

  function status(self): (TsStatus.Status) | (nil, Failure)
    return self.held
  end
end

--- `status` as a source that gives it each time it is asked, for a start
--- that reads its node once.
--- @param status TsStatus.Status The status read
--- @return TsStatus.Source The source
function RoutePlan.read(status: TsStatus.Status): TsStatus.Source
  local source: Read = { held = status }
  return source
end

--- Connects to `host` at `port` through `node`, which must still have the
--- suffix `suffix` pins ([`RoutePlan.unpinned`]): at the address
--- the node's map gives the peer now, never at what a name might resolve
--- to otherwise.
local function through_node(node: TsStatus.Dialer, suffix: string?, host: string, port: integer,
                            timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
  local current, trouble = node:status()
  if current == nil then return nil, Failure.within(trouble, "the tailnet node's status") end
  local strange = RoutePlan.unpinned(current, suffix)
  if strange ~= "" then return nil, Failure.new(strange) end
  local address = Tailnet.peer_address(current, host)
  if address == nil then
    return nil, Failure.new("tailnet: " .. host .. " is no peer of the tailnet now")
  end
  return node:dial_duplex(address, port, timeout_ns)
end

--- The plan of `connect`, a merged policy's targets with its tailnet
--- targets resolved ([`cosmic.sandbox.tailnet`]'s `policy`). A target the
--- caller routes is no tailnet node's, whatever its address. Nil and why
--- where a route names no target of `connect`, or a target is an address or
--- a name of the tailnet's that no peer has.
--- @param connect {string} The policy's targets
--- @param given RoutePlan.Given Where connections go
--- @return RoutePlan.Plan|nil The plan
--- @return string Why there is none, "" otherwise
function RoutePlan.of(connect: {string}, given: RoutePlan.Given): RoutePlan.Plan?, string
  local own_list, own_trouble = own_routes(connect, given.routes)
  if own_list == nil then return nil, own_trouble end
  local routed: mut {string} = {}
  local listed: mut {string: boolean} = {}
  for _, own in ipairs(own_list) do
    routed[#routed + 1] = own.target
    listed[own.target] = true
  end
  local node = given.node
  local through: {string} = {}
  if node ~= nil then
    local status = assert(given.status, "a plan with a node is given its status")
    local others: mut {string} = {}
    for _, text in ipairs(connect) do
      local parsed, _ = Grant.parse(text)
      if parsed == nil or listed[parsed.text] == nil then others[#others + 1] = text end
    end
    local stray = Tailnet.stray(others, status)
    if #stray > 0 then
      return nil, "connect \"" .. stray[1]! .. "\" is of the tailnet, but no peer of the node has it now, " ..
        "which the relay would otherwise send to the host's network: name a node that is there, give the target a route of its own (routes), or drop it"
    end
    through = Tailnet.routed(others, status)
    for _, text in ipairs(through) do
      if listed[text] == nil then
        routed[#routed + 1] = text
        listed[text] = true
      end
    end
  end
  local function dial(host: string, port: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    for _, own in ipairs(own_list) do
      if Tailnet.routes({ own.target }, host, port) then return own.dial(host, port, timeout_ns) end
    end
    if node == nil or not Tailnet.routes(through, host, port) then
      return nil, Failure.new("not routed: " .. host .. " port " .. tostring(port) .. " is no routed target of the policy")
    end
    return through_node(node, given.suffix, host, port, timeout_ns)
  end
  return { routed = routed, own = #own_list, dial = dial }, ""
end

return RoutePlan
