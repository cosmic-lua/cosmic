--- Holds [`cosmic.net.router`]: which network takes which host, one table for each set of networks.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Key = require("cosmic.key")
local type Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local type Netstack = require("cosmic.netstack")
local Router = require("cosmic.net.router")
local type Tailscale = require("cosmic.tailscale")
local type Wireguard = require("cosmic.wireguard")

--- How long a dial here may take.
local WAIT <const> = Clock.seconds(20)

--- A node with a few names, which reaches nothing and says what it was asked for.
local class Node is Router.Node
  --- What the names of its tailnet end in, "" for example.ts.net.
  ends?: string

  function lookup(self, name: string): string?
    local _ = self
    local names: {string: string} = { wiki = "100.101.102.103", ["wiki.example.ts.net"] = "100.101.102.103",
      public = "8.8.8.8", near = "192.168.1.1", site = "10.77.0.9", v6 = "fd7a:115c:a1e0::1", this = "127.0.0.1", ["known.home.test"] = "100.101.102.103" }
    return names[name:lower():gsub("%.$", "")]
  end

  function dial(self, host: string, port: integer, _opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local _ = self
    return nil, Failure.new("node " .. host .. ":" .. tostring(port))
  end

  function suffix(self): string
    return self.ends or "example.ts.net"
  end

  function whois(self, address: string, _at?: string): (Tailscale.WhoIs | false) | (nil, Failure)
    local _ = self
    -- Of a control server with ranges of its own.
    if address == "10.9.9.9" then return nil, Failure.new("no profile") end
    return false
  end
end

local NODE <const>: Node = { ends = nil }

--- A tunnel whose DNS has a few names, which reaches nothing and says what it was asked for.
local class Tunnel is Router.Tunnel
  config: Wireguard.Config
  --- The names its DNS was asked for.
  asked: mut {string}
  --- What its peers take, as a Lua pattern.
  taken: string
  --- Whether its DNS answers nothing.
  silent: boolean

  function takes(self, address: string): boolean
    return address:find(self.taken) ~= nil
  end

  function resolve(self, name: string, _timeout_ns?: integer): ({string}) | (nil, Failure)
    self.asked[#self.asked + 1] = name
    if self.silent then return nil, Failure.timeout("no answer") end
    local names: {string: {string}} = { nas = { "192.168.7.7", "10.77.0.5" }, wiki = { "10.77.0.6" }, ["db.corp"] = { "10.77.0.7" },
      ["nas.local"] = { "10.77.0.8" }, loop = { "127.0.0.1" }, ["example.com"] = { "93.184.215.14" } }
    local found = names[name]
    if found == nil then return nil, Failure.new("no such name") end
    return found
  end

  function dial(self, host: string, port: integer, _opts?: Netstack.DialOptions): (Net.Conn) | (nil, Failure)
    local _ = self
    return nil, Failure.new("tunnel " .. host .. ":" .. tostring(port))
  end

  function status(self): {Wireguard.PeerStatus}
    local _ = self
    return {}
  end
end

--- A config whose one peer takes `allowed`, with names under `home.test`.
local function config(allowed: {string}): Wireguard.Config
  return { secret = Key.generate("x25519"), addresses = { "10.77.0.2/32" }, dns = { "10.77.0.1" }, search = { "home.test" },
    peers = { { public = "", allowed_ips = allowed, keepalive_seconds = 0 } } }
end

local SOME <const> = config({ "10.77.0.0/16", "203.0.113.0/24", "fd77::/64" })
local ALL <const> = config({ "0.0.0.0/0" })

--- A tunnel of `of`.
local function tunnel(of: Wireguard.Config, silent?: boolean): Tunnel
  return { config = of, asked = {}, taken = if of == ALL then "^[%d.]+$" else "^10%.77%." end, silent = silent == true }
end

--- What a dial of `host` came to.
local function outcome(router: Router, host: string): string
  local conn, why = router:dial(host, 80, WAIT)
  assert(conn == nil)
  if NetProxy.is_outside(why) then return "outside" end
  return (why.message:gsub(":80$", ""))
end

--- Holds that each host of `want` comes to what it says.
local function holds(networks: {Router.Network}, want: {string: string})
  local router = Router.new(networks)
  for host, expected in pairs(want) do
    local got = outcome(router, host)
    assert(got == expected, ("%s: %s, not %s"):format(host, got, expected))
  end
end

--- This machine's, whatever networks there are.
local HERE <const>: {string: string} = { localhost = "outside", ["app.localhost."] = "outside", ["127.0.0.1"] = "outside", ["::1"] = "outside",
  ["0.0.0.0"] = "outside", ["fe80::1%eth0"] = "outside", ["169.254.169.254"] = "outside", ["::ffff:127.0.0.1"] = "outside", [""] = "outside" }

local function test_a_tailnet_alone()
  local networks: {Router.Network} = { Router.tailnet{ node = NODE } }
  holds(networks, HERE)
  holds(networks, {
    wiki = "node 100.101.102.103", ["Wiki.example.ts.net."] = "node 100.101.102.103", v6 = "node fd7a:115c:a1e0::1",
    ["100.64.0.1"] = "node 100.64.0.1", ["100.64.0.1."] = "node 100.64.0.1", ["::ffff:100.64.0.1"] = "node 100.64.0.1",
    ["10.9.9.9"] = "node 10.9.9.9", ["fd7a:115c:a1e0:b1a::1"] = "outside",
    ["Hubb.example.ts.net."] = "no node or service of the tailnet is named Hubb.example.ts.net.",
    ["badexample.ts.net"] = "outside", nowhere = "outside", public = "outside", near = "outside", this = "outside",
    ["example.com"] = "outside", ["8.8.8.8"] = "outside", ["10.0.0.1"] = "outside", ["134744072"] = "outside",
  })
end

local function test_an_exit_node_takes_public_hosts_alone()
  local networks: {Router.Network} = { Router.tailnet{ node = NODE, exit = true } }
  holds(networks, HERE)
  holds(networks, {
    wiki = "node 100.101.102.103", ["example.com"] = "node example.com", public = "node 8.8.8.8", ["8.8.8.8"] = "node 8.8.8.8",
    ["::ffff:8.8.8.8"] = "node 8.8.8.8", ["gone.example.ts.net"] = "no node or service of the tailnet is named gone.example.ts.net",
    -- A resolver reads 8.8.8.8 in it.
    ["134744072"] = "node 134744072", ["64:ff9b::808:808"] = "node 64:ff9b::808:808", near = "outside", nowhere = "outside", ["printer.local"] = "outside",
    ["10.1.2.3"] = "outside", ["10.1.2.3."] = "outside", ["::ffff:10.1.2.3"] = "outside", ["fd00::1"] = "outside",
  })
end

local function test_a_tunnel_for_some_addresses()
  local networks: {Router.Network} = { Router.wireguard{ config = SOME, tunnel = tunnel(SOME) } }
  holds(networks, HERE)
  holds(networks, {
    ["10.77.3.4"] = "tunnel 10.77.3.4", ["203.0.113.9"] = "tunnel 203.0.113.9", ["fd77::1"] = "tunnel fd77::1",
    ["NAS.Home.Test."] = "tunnel NAS.Home.Test.", ["home.test"] = "tunnel home.test", nas = "tunnel 10.77.0.5",
    ["nas.local"] = "tunnel 10.77.0.8", ["db.corp"] = "tunnel 10.77.0.7",
    ["10.78.0.1"] = "outside", ["fd78::1"] = "outside", ["example.com"] = "outside", loop = "outside", ["nashome.test"] = "outside",
  })
end

local function test_a_tunnel_goes_before_an_exit_node_and_after_the_tailnets_hosts()
  local all: {Router.Network} = { Router.tailnet{ node = NODE, exit = true }, Router.wireguard{ config = ALL, tunnel = tunnel(ALL) } }
  holds(all, HERE)
  holds(all, {
    wiki = "node 100.101.102.103", ["known.home.test"] = "node 100.101.102.103", ["100.64.0.1"] = "node 100.64.0.1", site = "tunnel 10.77.0.9", near = "tunnel 192.168.1.1",
    ["example.com"] = "tunnel example.com", ["8.8.8.8"] = "tunnel 8.8.8.8", ["192.168.1.5"] = "tunnel 192.168.1.5",
    nas = "tunnel 192.168.7.7", loop = "outside", nowhere = "outside",
    -- Its peer takes no IPv6, and then nothing else does.
    ["2606:4700::1"] = "tunnel 2606:4700::1",
  })
  holds({ Router.tailnet{ node = NODE, exit = true }, Router.wireguard{ config = SOME, tunnel = tunnel(SOME) } }, {
    ["example.com"] = "node example.com", ["10.77.3.4"] = "tunnel 10.77.3.4", ["192.168.1.5"] = "outside", nas = "tunnel 10.77.0.5",
  })
end

local function test_nothing_goes_another_way_while_a_network_is_down()
  local lost, off = Failure.new("node away"), Failure.new("tunnel away")
  holds({ Router.tailnet{ away = lost, suffix = "my-net.example.com" }, Router.wireguard{ config = ALL, away = off } }, {
    db = "node away", ["db.my-net.example.com."] = "node away", ["a.tail1.ts.net"] = "node away", ["100.101.1.2"] = "node away",
    ["example.com"] = "tunnel away", ["8.8.8.8"] = "tunnel away", ["10.0.0.1"] = "tunnel away", ["nas.home.test"] = "tunnel away",
    ["printer.local"] = "tunnel away", localhost = "outside",
  })
  holds({ Router.tailnet{ away = lost, exit = true }, Router.wireguard{ config = SOME, away = off } }, {
    ["example.com"] = "node away", ["nas.home.test"] = "tunnel away", ["10.77.0.1"] = "tunnel away", ["10.0.0.1"] = "outside",
  })
  -- One that cannot be read may be for everything.
  holds({ Router.wireguard{ away = off } }, { ["example.com"] = "tunnel away", nas = "tunnel away", localhost = "outside" })
  holds({ Router.wireguard{ config = SOME, away = off } }, { ["example.com"] = "outside", nas = "outside" })
end

local function test_a_tunnel_that_takes_most_addresses_is_for_everything()
  for _, allowed in ipairs({ "0.0.0.0/0", "::/0", "2000::/3", "0.0.0.0/1 128.0.0.0/1", "::/1 8000::/1",
      "0.0.0.0/5 8.0.0.0/7 11.0.0.0/8 12.0.0.0/6 16.0.0.0/4 32.0.0.0/3 64.0.0.0/2 128.0.0.0/3" }) do
    local prefixes: mut {string} = {}
    for prefix in allowed:gmatch("%S+") do
      prefixes[#prefixes + 1] = prefix
    end
    assert(Router.wireguard{ config = config(prefixes) }:carries_rest(), allowed)
  end
  for _, allowed in ipairs({ { "10.0.0.0/8", "10.0.0.0/9" }, { "192.168.0.0/16", "fd00::/8" }, { "10.77.0.1" }, { "0.0.0.0/1" } }) do
    assert(not Router.wireguard{ config = config(allowed) }:carries_rest(), allowed[1])
  end
end

--- The tunnel's DNS hears the names that are no one's yet, and none with `quiet`; once it was silent, it is left alone a while.
local function test_which_names_a_tunnels_dns_hears()
  local far = tunnel(SOME)
  local router = Router.new({ Router.tailnet{ node = NODE }, Router.wireguard{ config = SOME, tunnel = far } })
  for _, host in ipairs({ "wiki", "gone.example.ts.net", "nas.home.test", "10.0.0.1", "localhost", "fd00::1%eth0" }) do
    local _ = router:way(host)
  end
  assert(#far.asked == 0, table.concat(far.asked, " "))
  assert(router:way("nas", { quiet = true }).network == nil and #far.asked == 0)
  assert(router:way("nas").host == "10.77.0.5" and #far.asked == 1)
  local all = tunnel(ALL)
  assert(Router.new({ Router.wireguard{ config = ALL, tunnel = all } }):way("example.com").host == "example.com" and #all.asked == 0)
  local mute = tunnel(SOME, true)
  local behind = Router.new({ Router.wireguard{ config = SOME, tunnel = mute } })
  assert(behind:way("nas").network == nil and behind:way("nas").network == nil and #mute.asked == 1)
end

--- What a caller that sends public hosts another way asks: is the host the network's own?
local function test_a_way_says_whose_the_host_is()
  local router = Router.new({ Router.tailnet{ node = NODE, exit = true }, Router.wireguard{ config = ALL, tunnel = tunnel(ALL) } })
  for _, host in ipairs({ "wiki", "gone.example.ts.net", "100.64.0.1", "nas", "nas.home.test", "192.168.1.5" }) do
    local way = router:way(host)
    assert(way.own and way.network ~= nil, host)
  end
  -- Named by the tailnet, and reached by no network: not the public's either.
  local alone = Router.new({ Router.tailnet{ node = NODE } })
  for _, host in ipairs({ "near", "public", "this" }) do
    local way = alone:way(host)
    assert(way.own and way.network == nil, host)
  end
  for _, host in ipairs({ "example.com", "public", "8.8.8.8", "64:ff9b::808:808", "198.18.0.1", "localhost", "nowhere" }) do
    assert(not router:way(host).own, host)
  end
end

local function test_a_suffix_of_one_label_claims_no_part_of_the_public()
  local node: Node = { ends = "com" }
  holds({ Router.tailnet{ node = node } }, { ["example.com"] = "outside", wiki = "node 100.101.102.103", nowhere = "outside" })
  holds({ Router.tailnet{ suffix = "com" } }, { ["example.com"] = "outside" })
end

local function test_a_router_says_whether_it_carries_public_hosts()
  local function carries(networks: {Router.Network}): boolean
    local yes, why = NetProxy.carries_out(Router.new(networks):dialer(), WAIT)
    if yes == nil then error(why.message) end
    return yes
  end
  assert(not carries({ Router.tailnet{ node = NODE }, Router.wireguard{ config = SOME, tunnel = tunnel(SOME) } }))
  assert(carries({ Router.tailnet{ node = NODE, exit = true } }))
  assert(carries({ Router.tailnet{ node = NODE }, Router.wireguard{ config = ALL, tunnel = tunnel(ALL) } }))
end

local function test_a_refusal_names_the_networks()
  local _, why = Router.new({ Router.tailnet{ node = NODE } }):dial("example.com", 80, WAIT)
  assert(why!.message == "example.com is no name of the tailnet, and nothing else is reached here", tostring(why))
  local _, both = Router.new({ Router.tailnet{ node = NODE }, Router.wireguard{ config = SOME, tunnel = tunnel(SOME) } }):dial("8.8.8.8", 80, WAIT)
  assert(both!.message:find("no address of the tailnet or the WireGuard tunnel", 1, true) ~= nil, tostring(both))
end

local function test_the_ranges_of_a_network()
  local function ranges(network: Router.Network): string
    return table.concat(network:ranges(), " ")
  end
  assert(ranges(Router.tailnet{ node = NODE }) == "100.64.0.0/10 fd7a:115c:a1e0::/48 *.example.ts.net")
  assert(ranges(Router.tailnet{}) == "100.64.0.0/10 fd7a:115c:a1e0::/48")
  assert(ranges(Router.wireguard{ config = SOME }) == "10.77.0.0/16 203.0.113.0/24 fd77::/64 *.home.test")
  assert(ranges(Router.wireguard{ config = ALL }) == "*.home.test")
  assert(ranges(Router.wireguard{}) == "")
end
