--- A policy's `connect` targets that name nodes of the machine's tailnet
--- (`tag:db:5432`, `user:will@example.com:*`, read by [`Grant.tailnet`]),
--- turned into the addresses the relay grants. [`Child.start`] asks the
--- client it is given (`tailscale`, a [`cosmic.tailscale`] client) for the
--- node's status once, as it starts, and grants each address of every peer
--- the target names: a tag's peers, or the untagged peers a user owns. This node itself is
--- never among them, as the relay never connects to the host's own
--- addresses.
---
---     local status = assert(assert(Tailscale.connect()):status())
---     local connect = tailnet.resolved({ "tag:db:5432" }, status)
---     -- { "100.64.0.3:5432", "[fd7a:115c:a1e0::3]:5432" }
--- @public

local Address = require("cosmic.relay.address")
local Failure = require("cosmic.failure")
local Grant = require("cosmic.relay.grant")
local Ip = require("internal.cosmic.ip")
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

--- The canonical text of `address` where it is a tailnet address, with
--- `port` after it, else nil: an IPv4 address of 100.64.0.0/10 or an IPv6
--- one of fd7a:115c:a1e0::/48, the ranges Tailscale gives its nodes. The
--- daemon's word is checked, not trusted: an address of the host's
--- loopback, a metadata service, a name or `*` would be granted
--- literally, past every refusal the relay makes.
local function tailnet_target(address: string, port: string): string?
  local bytes = Ip.address(address)
  if bytes == nil then return nil end
  if #bytes == 4 then
    local a, b, c, d = bytes[1], bytes[2], bytes[3], bytes[4]
    if a ~= 100 or b < 64 or b > 127 then return nil end
    return table.concat({ tostring(a), tostring(b), tostring(c), tostring(d) }, ".") .. ":" .. port
  end
  local prefix <const>: {integer} = { 0xfd, 0x7a, 0x11, 0x5c, 0xa1, 0xe0 }
  for i, byte in ipairs(prefix) do
    if bytes[i] ~= byte then return nil end
  end
  return "[" .. Ip.ipv6_text(bytes) .. "]:" .. port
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
--- @param connect {string} A policy's `connect` targets
--- @param status TsStatus.Status The node's status
--- @return {string} The targets the relay is given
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

--- The node's status, asked of `source`. Nil and a Failure where it
--- cannot be asked, or this node is not running.
local function status_of(source: TsStatus.Source): (TsStatus.Status) | (nil, Failure)
  local status, trouble = source:status()
  if status == nil then return nil, trouble end
  if status.backend_state ~= "Running" then
    return nil, Failure.new("tailscale: the node is " .. status.backend_state .. ", so it knows no peers")
  end
  return status
end

--- The merged policy `merged` as the sandbox runs it: unchanged where
--- its `connect` names nothing of the tailnet, and else with those
--- targets resolved ([`tailnet.resolved`]) against the status `source`
--- reports (a [`cosmic.tailscale`] client). Nil and why, naming the
--- target, where there is no source, where the status cannot be asked,
--- or where one names no peer (a typo, or a tag no node carries yet,
--- which would start the program with less than it was meant to reach).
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

--- The targets of `connect` (a merged policy's, its tailnet targets
--- resolved by [`tailnet.policy`]) that a tailnet node the start is given
--- connects to, rather than the relay: each whose host is an address of a
--- peer in `status` (the node's), or a peer's MagicDNS name
--- (`db.tail1234.ts.net:5432`), one under the node's MagicDNS suffix.
--- A peer's name outside that suffix, an address
--- outside Tailscale's ranges and a bare name (`db:5432`, a DNS name of
--- the host's network) go through the relay as any target does, and so
--- does `*`, for whatever host is asked for by it.
--- An address of Tailscale's ranges, or a name under the suffix, that is
--- no peer's is [`tailnet.stray`]'s.
--- @param connect {string} The targets
--- @param status TsStatus.Status The node's status
--- @return {string} The targets routed, in canonical text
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

--- Whether `name` ([`plain_name`]'s) is beneath the MagicDNS suffix of
--- `status`. Control names every peer, and could name one `api.github.com`:
--- a name outside the suffix is taken for the public DNS's, not a peer's.
--- The suffix is control's word too, so this holds a control server that
--- names its peers wrongly; one that claims `github.com` as its suffix is
--- held by a start that pins its suffix ([`Child.Options.tailnet_suffix`]).
local function under_suffix(name: string, status: TsStatus.Status): boolean
  local suffix = plain_name(status.magic_dns_suffix)
  local ending = "." .. suffix
  return suffix ~= "" and #name > #ending and name:sub(-#ending) == ending
end

--- The address to connect to for `host` among the peers of `status`: a
--- numeric `host` that is one of a peer's addresses, itself; a peer's
--- MagicDNS name (in any case, with a final dot or not) under the status's
--- MagicDNS suffix, the peer's first address of Tailscale's ranges, IPv4
--- first. Nil for this node's own, for a name outside the suffix, whatever
--- peer has it (a node shared from another tailnet is reached by its
--- address), and for any other.
--- @param status TsStatus.Status The node's status
--- @param host string A numeric address or a name
--- @return string|nil The address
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

--- The targets of `connect` that name the node's tailnet, but no peer in
--- `status` now: an address of Tailscale's ranges (100.64.0.0/10,
--- fd7a:115c:a1e0::/48), or a name beneath the status's MagicDNS suffix.
--- It is the node's own, or one of a peer that has left, or that control
--- does not show. A start given a node refuses them, rather than have the
--- relay send them to the host's network, where that range may be a
--- carrier's, and whatever answers the name is no peer.
--- @param connect {string} The targets
--- @param status TsStatus.Status The node's status
--- @return {string} The targets no peer has, in canonical text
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

--- Whether `routed` ([`tailnet.routed`]'s) holds `host` at `port`, `host`
--- as the relay asks for it: a numeric address, which a target names
--- literally, or a name, in any case, with a final dot or not.
--- @param routed {string} The routed targets
--- @param host string The host asked for
--- @param port integer The port asked for
--- @return boolean Whether the target is routed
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

--- `policy` with the `connect` of `merged`, the policy [`tailnet.policy`]
--- returned: what macOS's start compiles its profile from.
function tailnet.applied(policy: rules.Policy, merged: rules.Policy): rules.Policy
  local given, held = rules.connects(policy), rules.connects(merged)
  if table.concat(given, "\0") == table.concat(held, "\0") then return policy end
  return rules.with_connect(policy, held)
end

return tailnet
