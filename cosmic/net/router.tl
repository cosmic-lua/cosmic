--- Routes connections for a program with its own private networks, such as a tailnet ([`cosmic.tailnet`]), a
--- WireGuard tunnel ([`cosmic.wireguard`]), or both, reached by this process rather than the machine. A [`Router`]
--- picks which network handles a host ([`Router.way`]) and dials through it ([`Router.dial`]).
---
---     local router = Router.new({ Router.tailnet{ node = node }, Router.wireguard{ config = config, tunnel = tunnel } })
---     local conn = assert(router:dial("db.example.ts.net", 5432, Clock.seconds(10)))
---
--- The first matching rule decides:
---
--- 1. A loopback, link-local, or unspecified address, or `localhost`, is outside. This machine and its link own
---    those, not any network.
--- 2. The first network that claims the host ([`Network.claims`]) by its domain or address ranges, or that knows an
---    address for the name without querying a server, takes it.
--- 3. The first network whose servers return an address for the name takes it ([`Network.lookup`]). No response
---    counts as no address.
--- 4. A private address, a single-label name, or a name under `local` is outside.
--- 5. A network that carries the rest ([`Network.carries_rest`]) takes it, such as an exit node or a tunnel whose
---    `AllowedIPs` cover most addresses.
--- 6. Everything else is outside.
---
--- In rules 2 and 3, if a network finds an address for a name but does not take that address, routing continues as if
--- the address had been requested directly. In rule 5, the last matching network in the list wins. A catch-all tunnel
--- listed after a tailnet leaves the tailnet its own hosts while taking precedence over the tailnet's exit node. A
--- network that is down still takes its own hosts and the connection fails, rather than falling back to another
--- network. A host that is outside fails with [`NetProxy.outside`]. The caller decides what to do: a proxy refuses
--- it, and [`NetProxy.or_direct`] dials it on the machine's own network.
--- @public

local Address = require("cosmic.relay.address")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local HostName = require("cosmic.net.host_name")
local Ip = require("cosmic.net.ip")
local type Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local type Netstack = require("cosmic.netstack")
local Packet = require("cosmic.netstack.packet")
local type Tailscale = require("cosmic.tailscale")
local type Wireguard = require("cosmic.wireguard")

--- A network that takes some hosts.
local interface Network
  --- What the network is called in the message for a host that no network takes, such as "the tailnet".
  name: string
  --- Whether finding an address asks a server, which then hears the name.
  asks: boolean
  --- Returns whether `host` (a name or numeric address) belongs to this network, even if it is unknown or down. Asks
  --- no server.
  claims: function(Network, host: string): boolean
  --- Returns the numeric address for `host`, or nil if none.
  lookup: function(Network, host: string): string?
  --- Returns whether this network takes every public host.
  carries_rest: function(Network): boolean
  --- Returns the address ranges that it claims, such as "100.64.0.0/10", and then the domains, such as
  --- "*.example.ts.net". Asks no server.
  ranges: function(Network): {string}
  --- Connects to `host`, or returns nil and a Failure when it is down.
  dial: function(Network, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
end

--- What takes a host.
local record Way
  --- The network, or nil if the host is outside.
  network?: Network
  --- The host to dial, or the address the network has for that host.
  host: string
  --- Whether a network claims the host or has an address for it (rules 2 and 3), even if no network reaches it. Such
  --- a host is neither public nor on the machine's own network.
  own: boolean
end

--- Options for [`Router.way`].
local record WayOptions
  --- When true, no server is queried for the name. The tunnel's DNS is not queried, and a name known only to it is
  --- outside.
  quiet?: boolean
end

--- The node interface [`Router.tailnet`] uses: a [`cosmic.tailnet.Node`] or a test implementation.
local interface Node
  --- Returns the address of a tailnet name, like [`cosmic.tailnet.Node.lookup`].
  lookup: function(Node, name: string): string?
  --- Connects over the tailnet, as [`cosmic.tailnet.Node.dial`].
  dial: function(Node, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  --- Returns the tailnet's MagicDNS suffix, like [`cosmic.tailnet.Node.suffix`].
  suffix: function(Node): string
  --- Returns who owns a tailnet address, or false if no one does, like [`cosmic.tailnet.Node.whois`].
  whois: function(Node, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
end

--- The tunnel interface [`Router.wireguard`] uses: a [`cosmic.wireguard.Tunnel`] or a test implementation.
local interface Tunnel
  --- The tunnel's configuration.
  config: Wireguard.Config
  --- Returns whether a peer takes the address, like [`cosmic.wireguard.Tunnel.takes`].
  takes: function(Tunnel, address: string): boolean
  --- Returns the addresses for a name, like [`cosmic.wireguard.Tunnel.resolve`].
  resolve: function(Tunnel, name: string, timeout_ns?: integer): ({string}) | (nil, Failure)
  --- Connects through the tunnel, as [`cosmic.wireguard.Tunnel.dial`].
  dial: function(Tunnel, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  --- Returns the status of the tunnel's peers, like [`cosmic.wireguard.Tunnel.status`].
  status: function(Tunnel): {Wireguard.PeerStatus}
end

--- Options for [`Router.tailnet`].
local record TailnetOptions
  --- The node, or nil if there is none.
  node?: Node
  --- The tailnet's name suffix, used when no node is present.
  suffix?: string
  --- Why there is no node.
  away?: Failure
  --- Whether the node uses an exit node ([`cosmic.tailnet.Node.use_exit_node`]), whether the node is present or not.
  --- Defaults to false.
  exit?: boolean
end

--- Options for [`Router.wireguard`].
local record WireguardOptions
  --- The tunnel's config, or nil if it cannot be read. A tunnel with no readable config may be for every host.
  config?: Wireguard.Config
  --- The tunnel, or nil while it is down.
  tunnel?: Tunnel
  --- Why it is not up.
  away?: Failure
end

--- Tailscale's 4via6 prefix for subnet router hosts, which the node does not take (see the TODO below).
local VIA6 <const> = assert(Ip.prefix("fd7a:115c:a1e0:b1a::/64"))

--- Maximum time to wait for a name lookup.
local LOOKUP_NS <const> = Clock.seconds(5)
--- How long to skip querying a tunnel's DNS for unclaimed names after it gives no response.
local QUIET_NS <const> = Clock.seconds(30)

-- TODO: subnet routes (a peer's advertised ranges, and their 4via6
-- addresses) and names the tailnet's own DNS servers answer (split DNS)
-- are refused; waits on [`cosmic.tailnet`] taking subnet routes and
-- resolving through those servers (its own TODOs).

--- The tailnet, as a [`Network`].
local class TailnetNetwork is Network
  node?: Node
  kept: string
  away?: Failure
  exit: boolean

  function claims(self, host: string): boolean
    local bytes = Packet.address(host)
    local node = self.node
    if bytes ~= nil then
      if Ip.tailscale(bytes) then return not Ip.contains(VIA6, bytes) end
      -- A control server may give its machines addresses of other ranges.
      return node ~= nil and node:whois(host) ~= false
    end
    local suffix = if node ~= nil then node:suffix() else self.kept end
    -- A single-label suffix would match a whole public top-level domain, such as com.
    if suffix:find(".", 1, true) ~= nil and HostName.under(host, suffix) then return true end
    if node ~= nil and suffix ~= "" then return false end
    -- This may be a tailnet machine name, which only a running node can confirm.
    return HostName.under(host, "ts.net") or HostName.bare(host):find(".", 1, true) == nil
  end

  function lookup(self, host: string): string?
    local node = self.node
    return if node ~= nil then node:lookup(host) else nil end
  end

  function carries_rest(self): boolean
    return self.exit
  end

  function ranges(self): {string}
    local node = self.node
    local suffix = if node ~= nil then node:suffix() else self.kept end
    if suffix == "" then return { "100.64.0.0/10", "fd7a:115c:a1e0::/48" } end
    return { "100.64.0.0/10", "fd7a:115c:a1e0::/48", "*." .. suffix }
  end

  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local node = self.node
    if node == nil then return nil, self.away or Failure.new("the tailnet's node is not up") end
    -- Names under the tailnet suffix belong to the tailnet, so never look them up elsewhere.
    if HostName.under(host, node:suffix()) and node:lookup(host) == nil then
      return nil, Failure.new("no node or service of the tailnet is named " .. host)
    end
    return node:dial(host, port, { timeout_ns = timeout_ns })
  end
end

--- Returns the fraction of `whole` covered by `prefixes`, from 0 to 1.
local function share(prefixes: {Ip.Prefix}, whole: Ip.Prefix): number
  local function covers(outer: Ip.Prefix, inner: Ip.Prefix): boolean
    return outer.bits <= inner.bits and Ip.contains(outer, inner.bytes)
  end
  -- Two prefixes either do not overlap or one contains the other; sorting puts each prefix before any it contains.
  local sorted = table.move(prefixes, 1, #prefixes, 1, {})
  table.sort(sorted, function(a: Ip.Prefix, b: Ip.Prefix): boolean
    return if a.bytes == b.bytes then a.bits < b.bits else a.bytes < b.bytes end
  end)
  local part, last: number, Ip.Prefix? = 0.0, nil
  for _, prefix in ipairs(sorted) do
    if covers(prefix, whole) then return 1 end
    if covers(whole, prefix) and not (last ~= nil and covers(last, prefix)) then
      part = part + 2.0 ^ (whole.bits - prefix.bits)
      last = prefix
    end
  end
  return part
end

--- Returns the prefixes that the peers of `config` take.
local function taken(config: Wireguard.Config): {Ip.Prefix}
  local out: mut {Ip.Prefix} = {}
  for _, peer in ipairs(config.peers) do
    for _, text in ipairs(peer.allowed_ips) do
      local prefix = Ip.prefix(text)
      if prefix ~= nil then out[#out + 1] = prefix end
    end
  end
  return out
end

--- Returns whether `prefixes` cover most of an address family, indicating an internet tunnel. Examples include
--- `0.0.0.0/0`, `0.0.0.0/1, 128.0.0.0/1`, and all except private ranges. Public IPv6 addresses start with 001.
local function takes_most(prefixes: {Ip.Prefix}): boolean
  return share(prefixes, Ip.prefix("0.0.0.0/0")!) > 0.5 or share(prefixes, Ip.prefix("2000::/3")!) > 0.5
end

--- Returns the total bytes received from the peers of `tunnel`.
local function received(tunnel: Tunnel): integer
  local bytes = 0
  for _, peer in ipairs(tunnel:status()) do
    bytes = bytes + peer.received_bytes
  end
  return bytes
end

--- A WireGuard tunnel, as a [`Network`].
local class TunnelNetwork is Network
  config?: Wireguard.Config
  prefixes: {Ip.Prefix}
  --- The domains of the config's `DNS`.
  domains: {string}
  --- Whether it carries the rest.
  most: boolean
  tunnel?: Tunnel
  away?: Failure
  --- Time until which the tunnel's DNS is not queried for unclaimed names.
  mut quiet_until: integer

  function claims(self, host: string): boolean
    local bytes = Packet.address(host)
    if bytes ~= nil then
      -- For a tunnel that carries the rest, every non-private address belongs to the rest.
      if self.most and not Address.is_local(host) and not Ip.tailscale(bytes) then return false end
      for _, prefix in ipairs(self.prefixes) do
        if Ip.contains(prefix, bytes) then return true end
      end
      return false
    end
    for _, domain in ipairs(self.domains) do
      if HostName.under(host, domain) then return true end
    end
    -- The tunnel's DNS handles single-label names when up; claim them while down so no other server sees them.
    return self.most and self.tunnel == nil and HostName.is_local(host)
  end

  function lookup(self, host: string): string?
    local tunnel = self.tunnel
    if tunnel == nil or #tunnel.config.dns == 0 or Clock.monotonic_ns() < self.quiet_until then
      return nil
    end
    -- Hosts this tunnel takes anyway are resolved during dial.
    if self:claims(host) or (self.most and not HostName.is_local(host)) then return nil end
    local before = received(tunnel)
    local found, why = tunnel:resolve(host, LOOKUP_NS)
    if found == nil then
      -- If a peer sent bytes during the lookup, the tunnel is up and only the name's servers timed out.
      if why.kind == "timeout" and received(tunnel) == before then
        self.quiet_until = Clock.monotonic_ns() + QUIET_NS
      end
      return nil
    end
    for _, address in ipairs(found) do
      if tunnel:takes(address) then return address end
    end
    return nil
  end

  function carries_rest(self): boolean
    return self.most
  end

  function ranges(self): {string}
    local out: mut {string} = {}
    local config = self.config
    local peers: {Wireguard.Peer} = if config ~= nil then config.peers else {} end
    for _, peer in ipairs(peers) do
      for _, text in ipairs(peer.allowed_ips) do
        local prefix = Ip.prefix(text)
        -- A range that holds every address is the rest, which a more exact line can take a part of.
        if prefix ~= nil and not (self.most and prefix.bits == 0) then out[#out + 1] = text end
      end
    end
    for _, domain in ipairs(self.domains) do
      out[#out + 1] = "*." .. domain
    end
    return out
  end

  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local tunnel = self.tunnel
    if tunnel == nil then return nil, self.away or Failure.new("the WireGuard tunnel is not up") end
    return tunnel:dial(host, port, { timeout_ns = timeout_ns })
  end
end

--- Returns the first network that claims `host`, or nil if none.
local function owner_of(networks: {Network}, host: string): Network?
  for _, network in ipairs(networks) do
    if network:claims(host) then return network end
  end
  return nil
end

--- Returns the last network that carries the rest, or nil if none.
local function rest_of(networks: {Network}): Network?
  for i = #networks, 1, -1 do
    local network = networks[i]!
    if network:carries_rest() then return network end
  end
  return nil
end

--- Returns which network takes the numeric address `address`.
local function way_to(networks: {Network}, address: string): Way
  if Address.is_here(address) then return { host = address, own = false } end
  local owner = owner_of(networks, address)
  if owner ~= nil then return { network = owner, host = address, own = true } end
  return { network = if Address.is_local(address) then nil else rest_of(networks) end, host = address, own = false }
end

--- The networks of a program, and which one takes a host: see the module's header.
local class Router
  type Network = Network
  type Node = Node
  type Tunnel = Tunnel
  type TailnetOptions = TailnetOptions
  type Way = Way
  type WayOptions = WayOptions
  type WireguardOptions = WireguardOptions
  --- The networks, with the first queried at the front.
  networks: {Network}

  --- Returns which network takes `host` (a name or numeric address) under the module's rules. Connects to nothing,
  --- but may query a tunnel's DNS and wait for a response. When `opts.quiet` is true, queries no server.
  function way(self, host: string, opts?: WayOptions): Way
    -- Normalize the spelling: a trailing dot or IPv4-mapped IPv6 form refers to the same host.
    local plain = Ip.unmap_text(HostName.bare(host))
    if Packet.address(plain) ~= nil then return way_to(self.networks, plain) end
    -- Do not query an address with a zone (`fe80::1%eth0`) or a partial address as a hostname.
    if plain == "" or plain:find(":", 1, true) ~= nil or HostName.under(host, "localhost") then
      return { host = host, own = false }
    end
    local quiet = opts ~= nil and opts.quiet == true
    -- First try every network without querying a server, so no server sees a name that a network already has.
    for _, asks in ipairs(if quiet then { false } else { false, true } end) do
      for _, network in ipairs(self.networks) do
        local address = if network.asks == asks then network:lookup(host) else nil end
        if address ~= nil then
          -- If the network claims the resolved address, use that network even if another also claims it.
          if network:claims(address) and not Address.is_here(address) then
            return { network = network, host = address, own = true }
          end
          local led = way_to(self.networks, address)
          return { network = led.network, host = address, own = led.own or led.network == nil }
        end
        if not asks and network:claims(host) then
          return { network = network, host = host, own = true }
        end
      end
    end
    return { network = if HostName.is_local(host) then nil else rest_of(self.networks) end, host = host, own = false }
  end

  --- Connects to `host` at `port` through the network that takes it ([`way`]), waiting at most `timeout_ns` once the
  --- route is known. Returns nil and a [`Failure`] if that network is down or the connection fails. If no network
  --- takes the host, the returned [`Failure`] satisfies [`NetProxy.is_outside`].
  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    -- A [`NetProxy.carries_out`] probe is neither dialed by any network nor waited for.
    local asked = host == NetProxy.NO_HOST
    local way = if asked then { network = rest_of(self.networks), host = host, own = false } else self:way(host) end
    local network = way.network
    if network == nil then
      local numeric = Packet.address(way.host) ~= nil
      local names: mut {string} = {}
      for i, one in ipairs(self.networks) do
        names[i] = one.name
      end
      local all = if names[1] == nil then "a network" else table.concat(names, " or ") end
      return nil, NetProxy.outside(way.host .. " is no " .. (if numeric then "address" else "name" end) .. " of " .. all ..
          ", and nothing else is reached here")
    end
    if asked then
      return nil, NetProxy.not_carried(host .. " is not a host and cannot be dialed")
    end
    return network:dial(way.host, port, timeout_ns)
  end

  --- Returns [`dial`] wrapped as a function for [`NetProxy.serve`].
  function dialer(self): NetProxy.Dial
    return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      return self:dial(host, port, timeout_ns)
    end
  end
end

--- Returns a router over `networks`, in the order used by the module's rules.
function Router.new(networks: {Network}): Router
  return { networks = networks }
end

--- Returns a tailnet network for a node. It claims names under the tailnet's suffix and Tailscale addresses except
--- 4via6. While no node provides a suffix, it also claims names under `ts.net` and single-label names.
function Router.tailnet(opts: TailnetOptions): Network
  local network: TailnetNetwork = { name = "the tailnet", asks = false, node = opts.node, kept = opts.suffix or "", away = opts.away,
    exit = opts.exit == true }
  return network
end

--- Returns a WireGuard tunnel network. It claims addresses in its peers' `AllowedIPs` (only private addresses if the
--- tunnel carries the rest) and names under its `DNS` domains. Any other name is queried from its `DNS` servers,
--- which then see the name.
function Router.wireguard(opts: WireguardOptions): Network
  local config = opts.config
  local prefixes: {Ip.Prefix} = if config ~= nil then taken(config) else {} end
  local network: TunnelNetwork = { name = "the WireGuard tunnel", asks = true, config = config, prefixes = prefixes, domains = if config ~= nil then config.search else {} end,
    most = config == nil or takes_most(prefixes), tunnel = opts.tunnel, away = opts.away, quiet_until = 0 }
  return network
end

return Router
