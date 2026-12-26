--- `cosmic tailscale proxy --wireguard` run as this program: a node that
--- cannot start ends it, tunnel and all.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Test = require("cosmic.test")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local function test_a_tunnel_ends_with_a_node_that_cannot_start(tmp: string)
  assert(Fs.write_new(tmp .. "/home.conf", "[Interface]\nPrivateKey = " .. Codec.base64(Key.generate("x25519").secret) ..
      "\nAddress = 10.77.0.2\n\n[Peer]\nPublicKey = " .. Codec.base64(Key.generate("x25519").public.bytes) ..
      "\nEndpoint = 127.0.0.1:9\nAllowedIPs = 10.77.0.0/16\n", 384))
  -- A file where the state's directory is to be.
  assert(Fs.write(tmp .. "/state", ""))
  local held = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local at = "127.0.0.1:" .. tostring(held.address.port)
  assert(held:close())
  local started = Test.cosmic({ "tailscale", "proxy", "--listen", at, "--state", "state", "--wireguard", "home.conf" },
    { cwd = tmp, env = Test.environment(), stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(20) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 5 and (ran.stderr or ""):find("the state's directory", 1, true) ~= nil, tostring(ran.code) .. " " .. (ran.stderr or ""))
end
