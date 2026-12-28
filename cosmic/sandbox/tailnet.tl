--- Resolves tailnet `connect` targets (`tag:db:5432`, `user:will@example.com:*`, read by [`Grant.tailnet`]) into
--- addresses the relay grants. [`Child.start`] queries the given `tailscale` client ([`cosmic.tailscale`]) once at
--- startup for the node's status. For each target, it grants every address of each matching peer: a tag's peers, or a
--- user's untagged peers. This node itself is excluded because the relay never connects to the host's own addresses.
---
---     local status = assert(assert(Tailscale.connect()):status())
---     local connect = tailnet.resolved({ "tag:db:5432" }, status)
---     -- { "100.64.0.3:5432", "[fd7a:115c:a1e0::3]:5432" }
--- @tree

local Address = require("cosmic.relay.address")
local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local Ip = require("cosmic.net.ip")
local rules = require("cosmic.sandbox.policy")
local type TsStatus = require("cosmic.tailscale.node")

local record tailnet
end

--- Whether any of `connect` is a tailnet target.
function tailnet.named(connect: {string}): boolean
  for _, target in ipairs(connect) do
    local read, _ = Grant.tailnet(target)
    if read ~= nil and read ~= false then return true end
  end
  return false
end

--- Returns the canonical text of `address` with `port` appended if `address` is a tailnet address, or nil otherwise.
--- Tailnet addresses are IPv4 in 100.64.0.0/10 or IPv6 in fd7a:115c:a1e0::/48, the ranges Tailscale gives its nodes.
--- The daemon's output is checked, not trusted. Without this check, a loopback address, a metadata service, a name or
--- `*` would be granted literally, bypassing the relay's refusals.
local function tailnet_target(address: string, port: string): string?
  local bytes = Ip.address(address)
  if bytes == nil or not Ip.tailscale(string.char(table.unpack(bytes))) then return nil end
  return Ip.authority(Ip.text(bytes)) .. ":" .. port
end

--- Whether `peer` is one of the nodes `target` names.
local function names(target: Grant.Tailnet, peer: TsStatus.Peer, status: TsStatus.Status): boolean
  if target.kind == "tag" then
    for _, tag in ipairs(peer.tags) do
      if tag == target.name then return true end
    end
    return false
  end
  if #peer.tags > 0 then return false end
  local user = status.users[peer.user_id]
  return user ~= nil and user.login_name:lower() == target.name
end

--- `connect` with each tailnet target replaced by a target of each
--- address of the peers it names, at its port, in the order of
--- [`Status.peers`]: the other targets first, as given, then those, each
--- once. Only addresses of Tailscale's ranges are granted
--- (100.64.0.0/10, fd7a:115c:a1e0::/48), whatever else the status holds.
--- A target that names no peer grants nothing here; [`tailnet.policy`]
--- refuses it.
function tailnet.resolved(connect: {string}, status: TsStatus.Status): {string}
  local out: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local function add(text: string)
    if seen[text] == true then return end
    seen[text] = true
    out[#out + 1] = text
  end
  local wanted: mut {Grant.Tailnet} = {}
  for _, target in ipairs(connect) do
    local read, _ = Grant.tailnet(target)
    if read ~= nil and read ~= false then wanted[#wanted + 1] = read else add(target) end
  end
  for _, target in ipairs(wanted) do
    local port = if target.port == 0 then "*" else tostring(target.port) end
    for _, peer in ipairs(status.peers) do
      if names(target, peer, status) then
        for _, address in ipairs(peer.addresses) do
          local granted = tailnet_target(address, port)
          if granted ~= nil then add(granted) end
        end
      end
    end
  end
  return out
end

--- Returns the node's status from `source`. Returns nil and a Failure if `source` fails or if this node is not
--- running.
local function status_of(source: TsStatus.Source): (TsStatus.Status) | (nil, Failure)
  local status, trouble = source:status()
  if status == nil then return nil, trouble end
  if status.backend_state ~= "Running" then
    return nil, Failure.new("tailscale: the node is " .. status.backend_state .. ", so it knows no peers")
  end
  return status
end

--- Returns `merged` ready for the sandbox. If `connect` has no tailnet targets, returns `merged` unchanged.
--- Otherwise, resolves tailnet targets with [`tailnet.resolved`] using the status from `source` (a
--- [`cosmic.tailscale`] client). Returns nil and a Failure, naming the target, if `source` is missing, if status
--- cannot be read, or if a target matches no peer. Matching no peer (for example, a typo or an unused tag) is refused
--- so the program does not start with less than it was meant to reach.
function tailnet.policy(merged: rules.Policy, source?: TsStatus.Source): (rules.Policy) | (nil, Failure)
  local connect = rules.connects(merged)
  if not tailnet.named(connect) then return merged end
  for _, target in ipairs(connect) do
    local read, _ = Grant.tailnet(target)
    if read ~= nil and read ~= false and source == nil then
      return nil, Failure.new("sandbox: connect \"" .. target ..
          "\" names nodes of the tailnet, so the start needs tailscale = a client (Tailscale.connect())")
    end
  end
  local status, why = status_of(assert(source))
  for _, target in ipairs(connect) do
    local read, _ = Grant.tailnet(target)
    if read ~= nil and read ~= false then
      if status == nil then
        return nil, Failure.within(why, "sandbox: connect \"" .. target ..
            "\" names nodes of the tailnet, which tailscaled was asked for")
      end
      if #tailnet.resolved({ target }, status) == 0 then
        return nil, Failure.new("sandbox: connect \"" .. target .. "\" names no peer of the tailnet that tailscaled lists")
      end
    end
  end
  return rules.with_connect(merged, tailnet.resolved(connect, assert(status)))
end

--- Returns the targets of `connect` (from a merged policy resolved by [`tailnet.policy`]) that the given tailnet node
--- connects to instead of the relay, in canonical text. A target is routed through the tailnet if its host is a
--- peer's address in `status`, or a peer's MagicDNS name (`db.tail1234.ts.net:5432`) under the node's MagicDNS
--- suffix. Other targets go through the relay: a peer's name outside that suffix, an address outside Tailscale's
--- ranges, a bare name (`db:5432`, a host-network DNS name), and `*` for any host it matches. Tailscale-range
--- addresses and names under the MagicDNS suffix that match no peer belong to [`tailnet.stray`].
function tailnet.routed(connect: {string}, status: TsStatus.Status): {string}
  local out: mut {string} = {}
  for _, text in ipairs(connect) do
    local parsed, _ = Grant.parse(text)
    if parsed ~= nil and parsed.kind ~= "any" then
      local port = if parsed.port == 0 then 1 else parsed.port end
      local found = tailnet.peer_address(status, parsed.host)
      if found ~= nil and tailnet_target(found, tostring(port)) ~= nil then
        out[#out + 1] = parsed.text
      end
    end
  end
  return out
end

--- `name` as names are compared: in lower case, with no final dot.
local function plain_name(name: string): string
  return (name:lower():gsub("%.$", ""))
end

--- Whether `name` (normalized by [`plain_name`]) is under the MagicDNS suffix of `status`. Control names every peer
--- and could name one `api.github.com`, so a name outside the suffix is treated as public DNS, not a peer. This stops
--- a control server that misnames its peers. Because control also provides the suffix, a server that claims
--- `github.com` as its suffix is stopped by pinning the suffix ([`Child.Options.tailnet_suffix`]).
local function under_suffix(name: string, status: TsStatus.Status): boolean
  local suffix = plain_name(status.magic_dns_suffix)
  local ending = "." .. suffix
  return suffix ~= "" and #name > #ending and name:sub(-#ending) == ending
end

--- Returns the address to connect to for `host` among the peers of `status`. If `host` is a numeric peer address,
--- returns `host`. If `host` is a peer's MagicDNS name (case-insensitive, optional trailing dot) under the MagicDNS
--- suffix of `status`, returns that peer's first Tailscale-range address, preferring IPv4. Returns nil for this
--- node's own addresses, for any name outside the suffix (a node shared from another tailnet must be reached by its
--- address), and for any other host.
function tailnet.peer_address(status: TsStatus.Status, host: string): string?
  local bytes = Address.parse(host)
  local wanted = plain_name(host)
  if bytes == nil and not under_suffix(wanted, status) then return nil end
  for _, peer in ipairs(status.peers) do
    if bytes ~= nil then
      for _, address in ipairs(peer.addresses) do
        local theirs = Address.parse(address)
        if theirs ~= nil and table.concat(theirs, ".") == table.concat(bytes, ".") then
          return if tailnet_target(address, "1") ~= nil then host else nil end
        end
      end
    elseif plain_name(peer.dns_name) == wanted then
      local fallback: string? = nil
      for _, address in ipairs(peer.addresses) do
        if tailnet_target(address, "1") ~= nil then
          if not address:find(":", 1, true) then return address end
          fallback = fallback or address
        end
      end
      return fallback
    end
  end
  return nil
end

--- Returns the targets of `connect` that belong to the node's tailnet but match no current peer in `status`. These
--- are addresses in Tailscale's ranges (100.64.0.0/10, fd7a:115c:a1e0::/48) and names under the MagicDNS suffix of
--- `status`. Such a target is this node's own, a peer that has left, or a peer that control does not show. A start
--- given a tailnet node refuses them instead of letting the relay send them to the host's network. On the host's
--- network, that range may belong to a carrier and whatever responds to the name is not a peer.
function tailnet.stray(connect: {string}, status: TsStatus.Status): {string}
  local out: mut {string} = {}
  for _, text in ipairs(connect) do
    local parsed, _ = Grant.parse(text)
    if parsed ~= nil and tailnet.peer_address(status, parsed.host) == nil then
      local ours = if Address.parse(parsed.host) ~= nil then tailnet_target(parsed.host, "1") ~= nil else
        under_suffix(plain_name(parsed.host), status) end
      if ours then out[#out + 1] = parsed.text end
    end
  end
  return out
end

--- Whether `routed` (from [`tailnet.routed`]) allows `host` at `port`. `host` is as the relay requests it: a literal
--- numeric address, or a name in any case with an optional final dot.
function tailnet.routes(routed: {string}, host: string, port: integer): boolean
  if Address.parse(host) ~= nil then return Address.granted(host, port, routed) end
  local name = plain_name(host)
  for _, text in ipairs(routed) do
    local parsed, _ = Grant.parse(text)
    if parsed ~= nil and parsed.kind == "name" and parsed.host == name and (parsed.port == 0 or parsed.port == port) then
      return true
    end
  end
  return false
end

--- Returns `policy` with the `connect` targets from `merged` (the policy returned by [`tailnet.policy`]). macOS start
--- compiles its profile from this result.
function tailnet.applied(policy: rules.Policy, merged: rules.Policy): rules.Policy
  local given, held = rules.connects(policy), rules.connects(merged)
  if table.concat(given, "\0") == table.concat(held, "\0") then return policy end
  return rules.with_connect(policy, held)
end

return tailnet
