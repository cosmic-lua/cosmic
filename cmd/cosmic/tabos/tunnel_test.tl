--- Holds [`cmd.cosmic.tabos.tunnel`] and its command: what the router is told of a tunnel, also while it is not up. The page's own
--- test is desktop/tests/wireguard.cjs.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Home = require("cmd.cosmic.tabos.home")
local Key = require("cosmic.key")
local Router = require("cosmic.net.router")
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

local function test_a_tunnel_for_everything_is_so_before_it_is_up(tmp: string)
  local some, keys = wanted(tmp, "10.77.0.0/16")
  assert(not some:carries_all() and some:network()!:claims("nas.home.test") and some:network()!:claims("10.77.3.4"))
  local _, why = Router.new({ some:network()! }):dial("nas.home.test", 80, 1)
  assert(why!.message:find("carries this site, and it is not up", 1, true) ~= nil, tostring(why))
  assert(keys:write("wireguard.config", config("0.0.0.0/0")))
  assert(Tunnels.open(keys, some.log, some.on_up):carries_all())
  assert(keys:write("wireguard.config", "no config"))
  assert(Tunnels.open(keys, some.log, some.on_up):carries_all(), "one that cannot be read may be for everything")
  assert(keys:write("wireguard.on", ""))
  local none = Tunnels.open(keys, some.log, some.on_up)
  assert(none:network() == nil and not none:carries_all(), "none is wanted")
end

local function test_the_command_reads_its_words_before_it_asks_for_a_secret(tmp: string)
  local keys = assert(Home.open(tmp))
  local tunnel = Tunnels.open(keys, function(_line: string) end, function() end)
  local home = config("10.77.0.0/16")
  local let: string? = nil
  local function say(words: {string}, token?: string): string
    local got, why = TunnelCommand.run(tunnel, { words = words, origin = "https://desk.example", token = token, let = let,
      file = function(name: string): (string) | (nil, Failure)
        if name == "home.conf" then return home end
        if name == "bad.conf" then
          return "[Interface]\nPrivateKey = secret-and-wrong\nPostUp = reboot\n"
        end
        return nil, Failure.new("no such file: " .. name)
      end })
    if got == nil then return "refused: " .. why.message end
    return if got.reach ~= nil then "reach " .. got.reach else got.question or got.text end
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
    let = nil
    assert(say({ "up", "home.conf", "--relay", relay }) == "reach " .. relay)
    assert(say({ "up", "home.conf", "--relay=wss://other.example/", "--relay", relay }) == "reach " .. relay, "the last one counts")
    let = relay
    assert(say({ "up", "home.conf", "--relay", relay }) == "The relay's token: ", relay)
  end
  let = "wss://r.example/"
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
