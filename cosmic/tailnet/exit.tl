--- An exit node of a tailnet, from the view of a node sending through it: a peer whose AllowedIPs hold every address
--- and that carries packets to the internet. [`cosmic.tailnet.Node.use_exit_node`] chooses one.
---
--- WireGuard gives the exit node [`Exit.PREFIXES`] except [`Exit.closed`]. That keeps packets to or from a private
--- address or a tailnet address from passing between it and this node through that choice.
---
--- DNS lookups also go to the exit node, as in Tailscale's clients. They use DNS over HTTPS (RFC 8484) at
--- `/dns-query` on its peerapi, an HTTP server each Tailscale client runs on its tailnet addresses and that is
--- reached through the tunnel.

local type ControlMap = require("cosmic.tailnet.control_map")
local Address = require("cosmic.relay.address")
local Dns = require("cosmic.dns")
local Exchange = require("cosmic.tailnet.exchange")
local Failure = require("cosmic.failure")
local Ip = require("cosmic.net.ip")
local Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local type Net = require("cosmic.net")
local Resolver = require("internal.cosmic.resolver")

--- Maximum number of addresses tried for a name.
local ADDRESSES_MOST <const> = 4

local record Exit
  --- The prefixes WireGuard routes to the exit node: all of IPv4 and IPv6's global unicast range.
  PREFIXES: {string}
end

Exit.PREFIXES = { "0.0.0.0/0", "2000::/3" }

--- Returns the prefixes excluded from the exit node even though [`Exit.PREFIXES`] includes them: all non-public
--- addresses ([`Address.prefixes`]).
function Exit.closed(): {Ip.Prefix}
  return Address.prefixes()
end

--- Returns whether control lets `n` carry this node's traffic to the internet. True when `n` holds every address of
--- both families, as Go's ContainsExitRoutes checks. A machine that offers to but is not approved does not.
function Exit.offers(n: ControlMap.Node): boolean
  local four, six = false, false
  for _, prefix in ipairs(n.allowed_ips) do
    if prefix == "0.0.0.0/0" then four = true elseif prefix == "::/0" then six = true end
  end
  return four and six
end

--- Returns the peerapi address and port where `n` serves its peers' requests, for the address family of `bytes` bytes
--- (4 or 16). Returns nil if its Hostinfo has none.
function Exit.peerapi(n: ControlMap.Node, bytes: integer): (string, integer) | (nil)
  local proto = if bytes == 4 then "peerapi4" else "peerapi6" end
  for _, v in ipairs(Json.array_of(n.hostinfo["Services"]) or {}) do
    local service = Json.object_of(v) or {}
    local port = Json.integer_of(service["Port"])
    if service["Proto"] == proto and port ~= nil and port >= 1 and port <= 65535 then
      for at, own in ipairs(n.ip_bytes) do
        if #own == bytes then return n.ips[at]!, port end
      end
    end
  end
  return nil
end

--- Asks the peerapi at `host` and `port` over `conn` for the addresses of `name` of type `record_type` ([`Dns.A`] or
--- [`Dns.AAAA`]). Returns an empty list if `name` has none or does not exist, or nil and a [`Failure`] if the
--- response is not a valid answer.
function Exit.ask(conn: Net.Conn, host: string, port: integer, name: string, record_type: integer,
                  timeout_ns: integer): ({string}) | (nil, Failure)
  -- RFC 8484 section 4.1 has an id of 0: the connection tells the answer from a forged one.
  local query, unwritten = Dns.encode(Dns.query(name, record_type, 0))
  if query == nil then return nil, unwritten end
  local request = assert(Message.format_request({
    method = "POST", target = "/dns-query",
    headers = {
      Host = Exchange.authority(host, port, false), Connection = "close", Accept = "application/dns-message",
      ["Content-Type"] = "application/dns-message",
    },
    body = query,
  }))
  local got, why = Exchange.run(conn, conn, request, 200, timeout_ns)
  if got == nil then return nil, why end
  local message, unread = Dns.decode(got.body)
  if message == nil then return nil, unread end
  if not message.response or message.truncated then
    return nil, Failure.new("the DNS answer is not whole")
  end
  if message.rcode ~= 0 and message.rcode ~= 3 then
    return nil, Failure.new(("the DNS answer is an error (rcode %d)"):format(message.rcode))
  end
  return Resolver.addresses_of(message, name, record_type)
end

--- Returns up to [`ADDRESSES_MOST`] public addresses for `name` from `found`. Returns nil and a [`Failure`] if none
--- are public, so a name that resolves to a private or tailnet address fails.
function Exit.public(name: string, found: {string}): ({string}) | (nil, Failure)
  local out: mut {string} = {}
  local kept_out: string? = nil
  for _, address in ipairs(found) do
    local kind = Address.refused(address, {})
    if kind ~= "" then
      kept_out = kept_out or (address .. ", " .. kind)
    elseif #out < ADDRESSES_MOST then
      out[#out + 1] = address
    end
  end
  if #out > 0 then return out end
  if kept_out ~= nil then
    return nil, Failure.new(name .. " leads to " .. kept_out .. ", which is not reached through an exit node")
  end
  return nil, Failure.new("the exit node finds no address of " .. name)
end

return Exit
