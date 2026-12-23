--- Netstack stacks for tests.

local Netstack = require("cosmic.netstack")

local record NetstackFixture
  --- Two stacks, each sending to the other.
  record Pair
    --- At 100.64.0.1 and fd7a:115c:a1e0::1.
    a: Netstack.Stack
    --- At 100.64.0.2 and fd7a:115c:a1e0::2.
    b: Netstack.Stack
  end

  --- Two new stacks joined back to back.
  pair: function(): Pair
end

local function pair(): NetstackFixture.Pair
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({
    addresses = { "100.64.0.1", "fd7a:115c:a1e0::1" },
    output = function(packet: string) assert(b):input(packet) end,
  }))
  local made_b = assert(Netstack.new({
    addresses = { "100.64.0.2", "fd7a:115c:a1e0::2" },
    output = function(packet: string) assert(a):input(packet) end,
  }))
  a, b = made_a, made_b
  return { a = made_a, b = made_b }
end

NetstackFixture.pair = pair

return NetstackFixture
