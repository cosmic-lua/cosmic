local Net = require("cosmic.net")
local NetstackFixture = require("internal.build.netstack_fixture")

local function test_pair_joins_two_stacks_both_ways()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local sa = assert(a:datagram(1))
  local sb = assert(b:datagram(2))
  for _, hosts in ipairs({ { "100.64.0.1", "100.64.0.2" }, { "fd7a:115c:a1e0::1", "fd7a:115c:a1e0::2" } }) do
    assert(sa:send("there", Net.udp(hosts[2]!, 2)))
    local there = assert(sb:receive(0))
    assert(there.data == "there" and there.address.host == hosts[1], there.address.host)
    assert(sb:send("back", there.address))
    local back = assert(sa:receive(0))
    assert(back.data == "back" and back.address.host == hosts[2], back.address.host)
  end
  a:close()
  b:close()
end
