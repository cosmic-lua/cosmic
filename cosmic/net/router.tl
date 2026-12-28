--- The way to a host for a program with private networks of its own: a
--- tailnet ([`cosmic.tailnet`]), a WireGuard tunnel
--- ([`cosmic.wireguard`]), or both, each reached by this process and not
--- by the machine. A [`Router`] says which network takes a host
--- ([`Router.way`]), and connects by it ([`Router.dial`]).
---
---     local router = Router.new({ Router.tailnet{ node = node }, Router.wireguard{ config = config, tunnel = tunnel } })
---     local conn = assert(router:dial("db.example.ts.net", 5432, Clock.seconds(10)))
---
--- The first of these that holds decides:
---
--- 1. A loopback, link-local or unspecified address, and `localhost`, are
---    outside: this machine and its link have them, and no network does.
--- 2. The first network that claims the host ([`Network.claims`]), a name
---    under its domain or an address of its ranges, takes it, or the first
---    that knows an address for the name and asks no server for it.
--- 3. The first network whose servers have an address for the name takes it
---    ([`Network.lookup`]). No answer from them is as none.
--- 4. A private address, a name of one label, and one under `local` are
---    outside.
--- 5. A network that carries the rest takes it
---    ([`Network.carries_rest`]): an exit node, or a tunnel whose
---    `AllowedIPs` hold most addresses.
--- 6. All else is outside.
---
--- By rules 2 and 3 an address found for a name goes on as if it had been
--- asked for itself, where the network that found it does not take it. By rule 5
--- the last in the list takes the host: a tunnel for everything, listed after
--- a tailnet, leaves it its own hosts, and goes before its exit node. A network
--- that is down still takes what is its own, and the connection fails:
--- nothing goes another way meanwhile. A host that is outside fails with [`NetProxy.outside`], and
--- the caller decides what that means: a proxy refuses it, and
--- [`NetProxy.or_direct`] dials it by the machine's own network.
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
  --- What it is called where a host is of no network: "the tailnet".
  name: string
  --- Whether finding an address asks a server, which then hears the name.
  asks: boolean
  --- Whether `host`, a name or a numeric address, is its own, known there
  --- or not and up or not. It asks no one.
  claims: function(Network, host: string): boolean
  --- The numeric address it has for the name `host`; nil for none.
  lookup: function(Network, host: string): string?
  --- Whether it takes every public host.
  carries_rest: function(Network): boolean
  --- Connects to `host`; nil and why where it is down.
  dial: function(Network, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
end

--- What takes a host.
local record Way
  --- The network; nil where the host is outside.
  network?: Network
  --- What the network is to dial: the host, or the address it has for it.
  host: string
  --- Whether a network claims the host or has an address for it (rules 2
  --- and 3), one that no network reaches too: it is no host of the
  --- public's, nor of the machine's own network.
  own: boolean
end

--- What [`Router.way`] takes.
local record WayOptions
  --- Whether no server is to hear the name: the tunnel's DNS is not
  --- asked then, and a name that only it knows is outside.
  quiet?: boolean
end

--- What [`Router.tailnet`] takes of a node: a [`cosmic.tailnet.Node`], or a test's.
local interface Node
  --- The address of a name of the tailnet, as [`cosmic.tailnet.Node.lookup`].
  lookup: function(Node, name: string): string?
  --- Connects over the tailnet, as [`cosmic.tailnet.Node.dial`].
  dial: function(Node, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  --- The tailnet's MagicDNS suffix, as [`cosmic.tailnet.Node.suffix`].
  suffix: function(Node): string
  --- Whose an address of the tailnet is, false for no one's, as
  --- [`cosmic.tailnet.Node.whois`].
  whois: function(Node, address: string, at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
end

--- What [`Router.wireguard`] takes of a tunnel: a [`cosmic.wireguard.Tunnel`], or a
--- test's.
local interface Tunnel
  --- What it was made of.
  config: Wireguard.Config
  --- Whether a peer takes the address, as [`cosmic.wireguard.Tunnel.takes`].
  takes: function(Tunnel, address: string): boolean
  --- The addresses of a name, as [`cosmic.wireguard.Tunnel.resolve`].
  resolve: function(Tunnel, name: string, timeout_ns?: integer): ({string}) | (nil, Failure)
  --- Connects through the tunnel, as [`cosmic.wireguard.Tunnel.dial`].
  dial: function(Tunnel, host: string, port: integer, opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
  --- How its peers stand, as [`cosmic.wireguard.Tunnel.status`].
  status: function(Tunnel): {Wireguard.PeerStatus}
end

--- What [`Router.tailnet`] takes.
local record TailnetOptions
  --- The node; nil while there is none.
  node?: Node
  --- What the tailnet's names end in, for while there is no node to say.
  suffix?: string
  --- Why there is no node.
  away?: Failure
  --- Whether the node has an exit node ([`cosmic.tailnet.Node.use_exit_node`]),
  --- there now or not. False when nil.
  exit?: boolean
end

--- What [`Router.wireguard`] takes.
local record WireguardOptions
  --- Its config; nil for one that cannot be read, which may be for every host.
  config?: Wireguard.Config
  --- The tunnel; nil while it is not up.
  tunnel?: Tunnel
  --- Why it is not up.
  away?: Failure
end

--- Of Tailscale's addresses, 4via6: a subnet router's way to the hosts of
--- its routes, which the node does not take (see the TODO below).
local VIA6 <const> = assert(Ip.prefix("fd7a:115c:a1e0:b1a::/64"))

--- How long a name's address may be waited for.
local LOOKUP_NS <const> = Clock.seconds(5)
--- How long a tunnel's DNS is not asked about names that may be anyone's, after it answered nothing.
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
    -- A suffix of one label would be a whole part of the public's names, such as com.
    if suffix:find(".", 1, true) ~= nil and HostName.under(host, suffix) then return true end
    if node ~= nil and suffix ~= "" then return false end
    -- It may be a machine's name, which only a node that is up can tell.
    return HostName.under(host, "ts.net") or HostName.bare(host):find(".", 1, true) == nil
  end

  function lookup(self, host: string): string?
    local node = self.node
    return if node ~= nil then node:lookup(host) else nil end
  end

  function carries_rest(self): boolean
    return self.exit
  end

  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local node = self.node
    if node == nil then return nil, self.away or Failure.new("the tailnet's node is not up") end
    -- The tailnet's own to name, so never looked for elsewhere.
    if HostName.under(host, node:suffix()) and node:lookup(host) == nil then
      return nil, Failure.new("no node or service of the tailnet is named " .. host)
    end
    return node:dial(host, port, { timeout_ns = timeout_ns })
  end
end

--- Which part of `whole` the `prefixes` take: 0 to 1.
local function share(prefixes: {Ip.Prefix}, whole: Ip.Prefix): number
  local function covers(outer: Ip.Prefix, inner: Ip.Prefix): boolean
    return outer.bits <= inner.bits and Ip.contains(outer, inner.bytes)
  end
  -- Of two prefixes, one holds the other or they share nothing, and in this order one stands before all that it holds.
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

--- The prefixes that the peers of `config` take.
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

--- Whether `prefixes` are of a tunnel for the internet: they take most of the addresses of a family, as `0.0.0.0/0`
--- does, and `0.0.0.0/1, 128.0.0.0/1`, and all but the private ranges. IPv6's public addresses start with 001.
local function takes_most(prefixes: {Ip.Prefix}): boolean
  return share(prefixes, Ip.prefix("0.0.0.0/0")!) > 0.5 or share(prefixes, Ip.prefix("2000::/3")!) > 0.5
end

--- How many bytes the peers of `tunnel` have sent.
local function received(tunnel: Tunnel): integer
  local bytes = 0
  for _, peer in ipairs(tunnel:status()) do
    bytes = bytes + peer.received_bytes
  end
  return bytes
end

--- A WireGuard tunnel, as a [`Network`].
local class TunnelNetwork is Network
  prefixes: {Ip.Prefix}
  --- The domains of the config's `DNS`.
  domains: {string}
  --- Whether it carries the rest.
  most: boolean
  tunnel?: Tunnel
  away?: Failure
  --- Until when its DNS is not asked about names that may be anyone's.
  mut quiet_until: integer

  function claims(self, host: string): boolean
    local bytes = Packet.address(host)
    if bytes ~= nil then
      -- For a tunnel that carries the rest, all but the addresses of private networks is of the rest.
      if self.most and not Address.is_local(host) and not Ip.tailscale(bytes) then return false end
      for _, prefix in ipairs(self.prefixes) do
        if Ip.contains(prefix, bytes) then return true end
      end
      return false
    end
    for _, domain in ipairs(self.domains) do
      if HostName.under(host, domain) then return true end
    end
    -- Its DNS would be asked for a name of one label, and no one else is to hear it meanwhile.
    return self.most and self.tunnel == nil and HostName.is_local(host)
  end

  function lookup(self, host: string): string?
    local tunnel = self.tunnel
    if tunnel == nil or #tunnel.config.dns == 0 or Clock.monotonic_ns() < self.quiet_until then
      return nil
    end
    -- What it takes anyway, it looks up as it dials.
    if self:claims(host) or (self.most and not HostName.is_local(host)) then return nil end
    local before = received(tunnel)
    local found, why = tunnel:resolve(host, LOOKUP_NS)
    if found == nil then
      -- A peer that sent something meanwhile is there: only the name's own servers are not.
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

  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    local tunnel = self.tunnel
    if tunnel == nil then return nil, self.away or Failure.new("the WireGuard tunnel is not up") end
    return tunnel:dial(host, port, { timeout_ns = timeout_ns })
  end
end

--- The first network that claims `host`; nil for none.
local function owner_of(networks: {Network}, host: string): Network?
  for _, network in ipairs(networks) do
    if network:claims(host) then return network end
  end
  return nil
end

--- The last network that carries the rest; nil for none.
local function rest_of(networks: {Network}): Network?
  for i = #networks, 1, -1 do
    local network = networks[i]!
    if network:carries_rest() then return network end
  end
  return nil
end

--- What takes the numeric address `address`.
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
  --- The networks, the one asked first at the front.
  networks: {Network}

  --- Which network takes `host`, a name or a numeric address, by the
  --- module's rules. It connects to nothing, but may ask a tunnel's DNS
  --- for a name, and wait for it; with `opts.quiet` it asks no one.
  function way(self, host: string, opts?: WayOptions): Way
    -- An address in one spelling: a final dot, or IPv6's form of an IPv4 one, is no other host.
    local plain = Ip.unmap_text(HostName.bare(host))
    if Packet.address(plain) ~= nil then return way_to(self.networks, plain) end
    -- Nor is an address with a zone (`fe80::1%eth0`) or half of one a name to ask for.
    if plain == "" or plain:find(":", 1, true) ~= nil or HostName.under(host, "localhost") then
      return { host = host, own = false }
    end
    local quiet = opts ~= nil and opts.quiet == true
    -- No server hears a name that a network has.
    for _, asks in ipairs(if quiet then { false } else { false, true } end) do
      for _, network in ipairs(self.networks) do
        local address = if network.asks == asks then network:lookup(host) else nil end
        if address ~= nil then
          -- An address of its own is its to reach, whoever else has one like it.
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

  --- Connects to `host` at `port` by the network that takes it ([`way`]),
  --- waiting at most `timeout_ns` once the way is known. Nil and a [`Failure`]
  --- where that network is down or the connection fails, and one that
  --- [`NetProxy.is_outside`] holds of where no network takes the host.
  function dial(self, host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
    -- What [`NetProxy.carries_out`] asks for is dialed by no network, nor waited for.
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

  --- [`dial`] as a function, for [`NetProxy.serve`].
  function dialer(self): NetProxy.Dial
    return function(host: string, port: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      return self:dial(host, port, timeout_ns)
    end
  end
end

--- A router over `networks`, in the order that the module's rules go by.
function Router.new(networks: {Network}): Router
  return { networks = networks }
end

--- The tailnet of a node: it claims the names under its own suffix and
--- Tailscale's addresses, but 4via6. While no node says the suffix, it claims
--- each name under `ts.net` and each of one label too.
function Router.tailnet(opts: TailnetOptions): Network
  local network: TailnetNetwork = { name = "the tailnet", asks = false, node = opts.node, kept = opts.suffix or "", away = opts.away,
    exit = opts.exit == true }
  return network
end

--- A WireGuard tunnel: it claims the addresses that its peers'
--- `AllowedIPs` hold (of one that carries the rest, the private ones), and the names under the domains of its `DNS`. Any other name is
--- asked of its `DNS` servers, which so hear it.
function Router.wireguard(opts: WireguardOptions): Network
  local config = opts.config
  local prefixes: {Ip.Prefix} = if config ~= nil then taken(config) else {} end
  local network: TunnelNetwork = { name = "the WireGuard tunnel", asks = true, prefixes = prefixes, domains = if config ~= nil then config.search else {} end,
    most = config == nil or takes_most(prefixes), tunnel = opts.tunnel, away = opts.away, quiet_until = 0 }
  return network
end

return Router
