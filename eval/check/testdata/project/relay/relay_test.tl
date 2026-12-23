--- [`relay`]: the targets it takes.
local relay = require("relay")

local function test_a_target_is_a_numeric_host_and_port()
  assert(assert(relay.target("127.0.0.1:80")).port == 80)
  for _, bad in ipairs({ "nowhere", "127.0.0.1:99999", "127.0.0.256:80", "localhost:80", "127.0.0.1:0" }) do
    assert(relay.target(bad) == nil, bad)
  end
end
