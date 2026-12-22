--- TSMP's ping and pong as Go's `net/packet` lays them out.

local Tsmp = require("cosmic.tailnet.tsmp")

local function test_a_ping_and_its_pong()
  assert(Tsmp.ping("abcdefgh") == "pabcdefgh")
  assert(Tsmp.pong("abcdefgh", 0x1234) == "oabcdefgh\x12\x34")
  local ping = assert(Tsmp.parse("pabcdefgh"))
  assert(ping.kind == "ping" and ping.data == "abcdefgh")
  -- A pong of a client that sends no port, and one that sends more.
  for _, payload in ipairs({ "oabcdefgh", "oabcdefgh\x12\x34more" }) do
    local pong = assert(Tsmp.parse(payload))
    assert(pong.kind == "pong" and pong.data == "abcdefgh")
  end
end

local function test_other_messages_are_none()
  for _, payload in ipairs({ "", "p", "pabcdefg", "!\6A\0\1\0\2xx", "a" .. string.rep("k", 32) }) do
    assert(Tsmp.parse(payload) == nil, payload)
  end
end
