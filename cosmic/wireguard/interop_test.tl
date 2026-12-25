--- [`cosmic.wireguard`] against the kernel's WireGuard, where every other
--- test of it meets a second tunnel of its own. It runs only where
--- `COSMIC_WIREGUARD_INTEROP` is set, as the tailnet-interop workflow sets
--- it (.github/workflows/tailnet-interop.yml), by
--- .github/scripts/wireguard-interop.sh: that gives this machine an
--- interface at 10.77.0.1 and fd77::1, with two peers, and the variable
--- holds the config file of each, in base64 and apart by a space. The
--- first connects to the interface, with a preshared key. The interface
--- connects to the second.
---
--- The far side of each connection is this process too, through the
--- machine's own sockets: the kernel routes 10.77.0.0/24 to its interface.
--- So the test runs with COSMIC_TEST_SANDBOX=0.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Env = require("cosmic.env")
local Hash = require("cosmic.hash")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Wireguard = require("cosmic.wireguard")

Test.policy{
  env = { "COSMIC_WIREGUARD_INTEROP" },
  requires = { "env:COSMIC_WIREGUARD_INTEROP" },
  loopback = { "127.0.0.1" },
  timeout = 120,
}

local WAIT <const> = Clock.seconds(20)
--- What a transfer carries: more than any window.
local BULK <const> = ("0123456789abcdef"):rep(1 << 19)

--- The config files of the two tunnels.
local function configs(): Wireguard.Config, Wireguard.Config
  local text = Env.get("COSMIC_WIREGUARD_INTEROP") or ""
  local first, second = text:match("^(%S+) (%S+)$")
  assert(first ~= nil, "COSMIC_WIREGUARD_INTEROP is not two config files in base64")
  return assert(Wireguard.decode(Codec.unbase64(first)!)), assert(Wireguard.decode(Codec.unbase64(second!)!))
end

--- All that `conn` reads until the other side has written its last.
local function read_all(conn: Net.Conn): string
  local got: mut {string} = {}
  while true do
    local chunk, why = conn:read()
    if chunk == nil then error("read: " .. tostring(why)) end
    if chunk == false then return table.concat(got) end
    got[#got + 1] = chunk
  end
end

--- Sends BULK from `from` to `to`, and back.
local function carry(from: Net.Conn, to: Net.Conn)
  for _, way in ipairs({ { from, to }, { to, from } }) do
    local writer = Poll.spawn(function()
      assert(way[1]!:write(BULK))
      assert(way[1]!:shutdown("write"))
    end)
    local got = read_all(way[2]!)
    assert(Hash.sha256(got) == Hash.sha256(BULK), "read " .. tostring(#got) .. " of " .. tostring(#BULK) .. " bytes")
    assert(writer:join())
  end
end

local function test_a_tunnel_connects_to_the_kernels_and_takes_connections()
  local config = configs()
  Poll.run(function()
    local tunnel <close> = assert(Wireguard.start(config))
    for _, host in ipairs(config.addresses) do
      -- The interface is .1 where the tunnel is .2.
      local kernel = host:gsub("2$", "1")
      local listener <close> = assert(Net.listen(Net.tcp(kernel, 0)))
      local near <close> = assert(tunnel:dial(kernel, listener.address.port!, { timeout_ns = WAIT }))
      local far <close> = assert(listener:accept(WAIT))
      carry(near, far)
    end

    local listener = assert(tunnel:listen(80))
    for _, host in ipairs(config.addresses) do
      local near <close> = assert(Net.dial(host, 80, { timeout_ns = WAIT }))
      local far <close> = assert(listener:accept(WAIT))
      carry(near, far)
    end

    local port <close> = assert(Net.datagram(Net.udp("10.77.0.1", 0)))
    local own = assert(tunnel:datagram(0))
    -- The largest that fits the MTU.
    local most = ("d"):rep(1420 - 28)
    assert(own:send(most, port.address))
    local came = assert(port:receive(WAIT))
    assert(came.data == most and came.address.host == "10.77.0.2")
    assert(port:send("an answer", came.address))
    assert(assert(own:receive(WAIT)).data == "an answer")

    local stands = tunnel:status()[1]!
    assert(stands.last_handshake_ns ~= nil and stands.received_bytes > #BULK and stands.sent_bytes > #BULK)
  end)
end

local function test_the_kernel_connects_to_a_tunnel()
  local _, config = configs()
  Poll.run(function()
    local tunnel <close> = assert(Wireguard.start(config))
    assert(tunnel:status()[1]!.endpoint == nil)
    local listener = assert(tunnel:listen(80))
    local near <close> = assert(Net.dial("10.77.0.3", 80, { timeout_ns = WAIT }))
    local far <close> = assert(listener:accept(WAIT))
    carry(near, far)
    assert(tunnel:status()[1]!.endpoint == "127.0.0.1:51877")
  end)
end
