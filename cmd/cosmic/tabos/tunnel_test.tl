--- Holds [`cmd.cosmic.tabos.tunnel`] and its command: which hosts are the tunnel's, which are the tailnet's, and what goes nowhere
--- while it is not up. The page's own test is desktop/tests/wireguard.cjs.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Home = require("cmd.cosmic.tabos.home")
local Key = require("cosmic.key")
local Poll = require("cosmic.poll")
local TunnelCommand = require("cmd.cosmic.tabos.tunnel_command")
local Tunnels = require("cmd.cosmic.tabos.tunnel")

--- A config whose tunnel takes `allowed`.
local function config(allowed: string, dns?: string): string
  return "[Interface]\nPrivateKey = " .. Codec.base64(Key.generate("x25519").secret) .. "\nAddress = 10.77.0.2/32\nDNS = " ..
    (dns or "10.77.0.1, home.test.") .. "\n\n[Peer]\nPublicKey = " .. Codec.base64(Key.generate("x25519").public.bytes) ..
    "\nEndpoint = 127.0.0.1:9\nAllowedIPs = " .. allowed .. "\n"
end

--- A tunnel in `tmp` that is wanted and not up, for `allowed`.
local function wanted(tmp: string, allowed: string): Tunnels.Tunnel, Home.Keys
  local keys = assert(Home.open(tmp))
  assert(keys:write_all({ ["wireguard.config"] = config(allowed), ["wireguard.on"] = "yes" }))
  return Tunnels.open(keys, function(_line: string) end, function() end), keys
end

local function test_a_tunnel_that_takes_most_addresses_is_for_everything(tmp: string)
  local everything = { "0.0.0.0/0", "::/0", "2000::/3", "0.0.0.0/1, 128.0.0.0/1", "::/1, 8000::/1",
    "0.0.0.0/5, 8.0.0.0/7, 11.0.0.0/8, 12.0.0.0/6, 16.0.0.0/4, 32.0.0.0/3, 64.0.0.0/2, 128.0.0.0/3" }
  local some = { "10.0.0.0/8, 10.0.0.0/9", "192.168.0.0/16, fd00::/8", "10.77.0.1", "0.0.0.0/1" }
  local tunnel, keys = wanted(tmp, "10.0.0.0/8")
  assert(not tunnel:carries_all())
  local function whole(allowed: string): boolean
    assert(keys:write("wireguard.config", config(allowed)))
    return Tunnels.open(keys, tunnel.log, tunnel.on_up):carries_all()
  end
  for _, allowed in ipairs(everything) do
    assert(whole(allowed), allowed)
  end
  for _, allowed in ipairs(some) do
    assert(not whole(allowed), allowed)
  end
  assert(keys:write("wireguard.config", "no config"))
  assert(Tunnels.open(keys, tunnel.log, tunnel.on_up):carries_all(), "one that cannot be read may be for everything")
  assert(keys:write("wireguard.on", ""))
  assert(not Tunnels.open(keys, tunnel.log, tunnel.on_up):carries_all(), "none is wanted")
end

local function test_the_hosts_of_the_config_are_its_own_while_it_is_not_up(tmp: string)
  local tunnel = wanted(tmp, "10.77.0.0/16, 203.0.113.0/24, fd77::/64")
  for _, host in ipairs({ "nas.home.test", "NAS.Home.Test.", "home.test", "10.77.3.4", "203.0.113.9", "fd77::1" }) do
    assert(tunnel:claims(host), host)
  end
  for _, host in ipairs({ "nashome.test", "example.com", "10.78.0.1", "203.0.114.1", "fd78::1" }) do
    assert(not tunnel:claims(host), host)
  end
  assert(tunnel:lookup("nas.home.test") == "")
end

--- Why nothing dials `host` by the ways `around` `tunnel`.
local function refused(tunnel: Tunnels.Tunnel, around: Tunnels.Around, host: string): string
  local conn, why = Tunnels.ways(tunnel, around):dial(host, 80)
  assert(conn == nil)
  return why.message
end

local function test_nothing_goes_another_way_while_it_is_not_up(tmp: string)
  Poll.run(function()
    local all = wanted(tmp, "0.0.0.0/0")
    local away = Failure.new("the tailnet is away")
    assert(refused(all, { tailnet = "", exits = false }, "example.com"):find("carries every site, and it is not up", 1, true) ~= nil)
    assert(refused(all, { tailnet = "", exits = true, away = away }, "example.com"):find("carries every site", 1, true) ~= nil)
    local some = wanted(tmp, "10.77.0.0/16")
    assert(refused(some, { tailnet = "", exits = true, away = away }, "nas.home.test"):find("carries nas.home.test, and", 1, true) ~= nil)
    assert(refused(some, { tailnet = "", exits = true, away = away }, "example.com") == "the tailnet is away")
  end)
end

local function test_the_tailnets_hosts_go_to_it_alone(tmp: string)
  local tunnel = wanted(tmp, "0.0.0.0/0, ::/0")
  local away = Failure.new("the tailnet is away")
  local on = Tunnels.ways(tunnel, { tailnet = "my-net.example.com", exits = false, away = away })
  for _, host in ipairs({ "db", "db.my-net.example.com", "db.my-net.example.com.", "a.tail1.ts.net", "100.101.1.2", "fd7a:115c:a1e0::1" }) do
    assert(on:own(host), host)
    assert(refused(tunnel, { tailnet = "my-net.example.com", exits = false, away = away }, host) == "the tailnet is away", host)
  end
  for _, host in ipairs({ "example.com", "100.63.0.1", "10.0.0.1", "nas.home.test" }) do
    assert(not on:own(host), host)
  end
  assert(not Tunnels.ways(tunnel, { tailnet = "", exits = false }):own("db"), "with no tailnet, no host is one's")
end

local function test_the_command_reads_its_words_before_it_asks_for_a_secret(tmp: string)
  local keys = assert(Home.open(tmp))
  local tunnel = Tunnels.open(keys, function(_line: string) end, function() end)
  local home = config("10.77.0.0/16")
  local function say(words: {string}, token?: string): string
    local got, why = TunnelCommand.run(tunnel, { words = words, origin = "https://desk.example", token = token,
      file = function(name: string): (string) | (nil, Failure)
        if name == "home.conf" then return home end
        if name == "bad.conf" then
          return "[Interface]\nPrivateKey = secret-and-wrong\nPostUp = reboot\n"
        end
        return nil, Failure.new("no such file: " .. name)
      end })
    if got == nil then return "refused: " .. why.message end
    return got.question or got.text
  end
  assert(say({ "status" }):find("This tab has no tunnel", 1, true) ~= nil)
  assert(say({ "up" }):find("refused: this tab has no tunnel yet", 1, true) ~= nil)
  assert(say({ "up", "home.conf" }):find("refused: a browser sends no UDP", 1, true) ~= nil)
  assert(say({ "up", "none.conf", "--relay=wss://r.example/" }) == "refused: no such file: none.conf")
  for _, relay in ipairs({ "ws://r.example/", "wss://", "https://r.example/", "wss://r.example/?a", "ws://localhost.example/", "" }) do
    assert(say({ "up", "home.conf", "--relay=" .. relay }):find("refused: --relay takes", 1, true) ~= nil, relay)
  end
  local bad = say({ "up", "bad.conf", "--relay", "wss://r.example/" })
  assert(bad:find("^refused: ") ~= nil and bad:find("secret-and-wrong", 1, true) == nil, bad)
  for _, relay in ipairs({ "wss://r.example/", "ws://127.0.0.1:1081/", "ws://localhost/" }) do
    assert(say({ "up", "home.conf", "--relay", relay }) == "The relay's token: ", relay)
  end
  assert(say({ "up", "home.conf", "--relay=wss://r.example/" }, "short"):find("refused: wireguard: the relay's token", 1, true) ~= nil)
  assert(say({ "up", "a", "b" }):find("refused: cosmic wireguard up", 1, true) ~= nil and say({ "sideways" }):find("refused: cosmic", 1, true) ~= nil)
  assert(keys:read("wireguard.config") == false, "nothing of an up that failed is kept")
  assert(keys:write_all({ ["wireguard.config"] = home, ["wireguard.token"] = "t", ["wireguard.on"] = "yes" }))
  assert(say({ "status" }) == "The tunnel is not up yet.\n")
  assert(say({ "down" }):find("is down", 1, true) ~= nil and say({ "status" }) == "The tunnel is down.\n")
  assert(say({ "down", "--forget" }):find("erased", 1, true) ~= nil and keys:read("wireguard.token") == "" and keys:read("wireguard.config") == "")
end

local function test_a_file_is_found_from_the_shells_folder()
  assert(TunnelCommand.path("home.conf", "/home/tab") == "home.conf")
  assert(TunnelCommand.path("../a/./b.conf", "/home/tab/c") == "a/b.conf")
  assert(TunnelCommand.path("/home/tab/x", "/tmp") == "x")
  assert(TunnelCommand.path("x", "/tmp") == "" and TunnelCommand.path("../../etc/x", "/home/tab") == "")
end
