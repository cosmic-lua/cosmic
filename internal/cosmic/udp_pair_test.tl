--- [`internal.cosmic.udp_pair`]: the sockets of both families.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Test = require("cosmic.test")
local UdpPair = require("internal.cosmic.udp_pair")

Test.policy{ loopback = { "127.0.0.1" } }

local function test_both_families_have_the_port_asked_for()
  local udp = assert(UdpPair.bind(0))
  local port = udp[1]!.port
  for _, u in ipairs(udp) do
    assert(u.port == port, u.family .. " has port " .. tostring(u.port) .. ", not " .. tostring(port))
  end
  local out <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  assert(out:send("hi", Net.udp("127.0.0.1", port)))
  assert(udp[1]!.family == "ipv4" and assert(udp[1]!.socket:receive(Clock.seconds(5))).data == "hi")
  for _, u in ipairs(udp) do
    assert(u.socket:close())
  end
end
