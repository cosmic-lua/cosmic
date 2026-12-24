--- An exit node of a tailnet, as a node that sends through it sees it: a
--- peer whose AllowedIPs hold every address, which carries packets to
--- the internet. [`cosmic.tailnet.Node.use_exit_node`] chooses one.
---
--- WireGuard gives it [`Exit.PREFIXES`] but [`Exit.closed`], so that no
--- packet to or from a private address, or one of the tailnet's, passes
--- between it and this node by that choice.
---
--- Names are looked up there too, as Tailscale's clients do: by DNS over
--- HTTPS (RFC 8484) at `/dns-query` of its peerapi, an HTTP server each
--- Tailscale client runs on its tailnet addresses, reached through the
--- tunnel.

local type ControlMap = require("cosmic.tailnet.control_map")
local Address = require("cosmic.relay.address")
local Dns = require("cosmic.dns")
local Exchange = require("cosmic.tailnet.exchange")
local Failure = require("cosmic.failure")
local Ip = require("internal.cosmic.ip")
local Json = require("cosmic.json")
local Message = require("cosmic.http.message")
local type Net = require("cosmic.net")
local Resolver = require("internal.cosmic.resolver")

--- The most addresses of a name that are tried.
local ADDRESSES_MOST <const> = 4

local record Exit
  --- The prefixes WireGuard routes to the exit node: IPv4 whole, and
  --- IPv6's global unicast range.
  PREFIXES: {string}
end

Exit.PREFIXES = { "0.0.0.0/0", "2000::/3" }

--- The prefixes kept from the exit node though [`Exit.PREFIXES`] hold
--- them: each that is no public address ([`Address.prefixes`]).
function Exit.closed(): {Ip.Prefix}
  return Address.prefixes()
end

--- Whether control lets `n` carry this node's traffic to the internet:
--- it holds every address of both families, as Go's ContainsExitRoutes
--- asks. A machine that offers to and is not approved does not.
function Exit.offers(n: ControlMap.Node): boolean
  local four, six = false, false
  for _, prefix in ipairs(n.allowed_ips) do
    if prefix == "0.0.0.0/0" then four = true elseif prefix == "::/0" then six = true end
  end
  return four and six
end

--- Where `n` answers its peers' requests, its peerapi: an address of the
--- family of `bytes` bytes (4 or 16) and a port. Nil where its Hostinfo
--- names none.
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

--- Asks the peerapi at `host` and `port`, over `conn`, for the addresses
--- of `name` of the type `record_type` ([`Dns.A`] or [`Dns.AAAA`]): none
--- where the name has none or is not there. Nil and a [`Failure`] where
--- the answer is not one.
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

--- The public addresses among `found`, those of `name`, at most
--- [`ADDRESSES_MOST`]. Nil and a [`Failure`] where none is: a name that
--- leads to a private address, or to one of the tailnet's, leads nowhere.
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
