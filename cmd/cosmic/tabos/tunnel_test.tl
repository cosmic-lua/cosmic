--- Holds [`cmd.cosmic.tabos.tunnel`] and its command: what the router is told of a tunnel, also while it is not up. The page's own
--- test is desktop/tests/wireguard.cjs.

local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Home = require("cmd.cosmic.tabos.home")
local Key = require("cosmic.key")
local Router = require("cosmic.net.router")
local TalkFixture = require("cmd.cosmic.tabos.talk_fixture")
local TunnelCommand = require("cmd.cosmic.tabos.tunnel_command")
local Tunnels = require("cmd.cosmic.tabos.tunnel")
local Verbs = require("cmd.cosmic.tabos.verbs")
local type verb_spec = require("cmd.cosmic.verb_spec")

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
  local left, did = 0, ""
  local function say(words: {string}, person?: TalkFixture.Person): string
    local played = TalkFixture.play(person or {})
    local said = Verbs.run({ "wireguard", table.unpack(words) }, function(read: verb_spec.Read): (string) | (nil, Failure)
      return TunnelCommand.run(tunnel, { read = read, origin = "https://desk.example", talk = played.talk,
        leaves = function(): (true) | (nil, Failure)
          left = left + 1
          return true
        end,
        file = function(name: string): (string) | (nil, Failure)
          if name == "home.conf" then return home end
          if name == "bad.conf" then
            return "[Interface]\nPrivateKey = secret-and-wrong\nPostUp = reboot\n"
          end
          return nil, Failure.new("no such file: " .. name)
        end })
    end)
    did = table.concat(played.did, "|")
    return if said.status ~= 0 then tostring(said.status) .. ": " .. said.why else said.out end
  end
  assert(say({ "status" }):find("1: no tunnel", 1, true) ~= nil)
  assert(say({ "up" }):find("5: no tunnel", 1, true) ~= nil)
  assert(say({ "up", "home.conf" }):find("5: a browser sends no UDP", 1, true) ~= nil)
  assert(say({ "up", "none.conf", "--relay=wss://r.example/" }) == "5: no such file: none.conf")
  for _, relay in ipairs({ "ws://r.example/", "wss://", "https://r.example/", "wss://r.example/?a", "ws://localhost.example/", "" }) do
    assert(say({ "up", "home.conf", "--relay=" .. relay }):find("2: --relay takes", 1, true) ~= nil, relay)
  end
  local bad = say({ "up", "bad.conf", "--relay", "wss://r.example/" })
  assert(bad:find("^5: ") ~= nil and bad:find("secret-and-wrong", 1, true) == nil, bad)
  for _, relay in ipairs({ "wss://r.example/", "ws://127.0.0.1:1081/", "ws://localhost/" }) do
    -- The relay is asked for first, the last one that is named, and nothing goes on without it.
    assert(say({ "up", "home.conf", "--relay=wss://other.example/", "--relay", relay }, { refuses = { reach = "no" } }) == "5: no" and did == 'reach {"url":"' .. relay .. '"}', did)
    assert(say({ "up", "home.conf", "--relay", relay }) == "5: stopped" and did == 'reach {"url":"' .. relay .. '"}|hush {"on":true}|ask hidden Relay token: ', did)
  end
  assert(say({ "up", "home.conf", "--relay=wss://r.example/" }, { typed = { "short" } }):find("5: wireguard: the relay's token", 1, true) ~= nil)
  assert(say({ "up", "a", "b" }) == "2: up takes one word" and say({ "sideways" }):find("2: wireguard: no such command: sideways", 1, true) ~= nil)
  assert(keys:read("wireguard.config") == false, "nothing of an up that failed is kept")
  assert(keys:write_all({ ["wireguard.config"] = home, ["wireguard.token"] = "t", ["wireguard.on"] = "yes" }))
  assert(say({ "status" }) == "1: the tunnel is not up yet")
  assert(say({ "down" }) == "" and say({ "status" }) == "1: the tunnel is down")
  assert(left == 0)
  assert(say({ "down", "--forget" }) == "" and left == 1 and keys:read("wireguard.token") == "" and keys:read("wireguard.config") == "")
end

local function test_a_file_is_found_from_the_shells_folder()
  assert(TunnelCommand.path("home.conf", "/home/tab") == "home.conf")
  assert(TunnelCommand.path("../a/./b.conf", "/home/tab/c") == "a/b.conf")
  assert(TunnelCommand.path("/home/tab/x", "/tmp") == "x")
  assert(TunnelCommand.path("x", "/tmp") == "" and TunnelCommand.path("../../etc/x", "/home/tab") == "")
end
