--- [`kv`]: what its map drops, and which waits it takes.
local kv = require("kv")

local function test_a_get_keeps_its_key_from_being_dropped()
  local lru: kv.Lru<string, integer> = kv.Lru.new(2)
  lru:put("a", 1)
  lru:put("b", 2)
  assert(lru:get("a") == 1)
  assert(lru:put("c", 3) == "b")
end

local function test_a_wait_is_a_number_up_to_sixty()
  assert(kv.wait_of("wait=0.5") == 0.5 and kv.wait_of("") == 0)
  assert(kv.wait_of("wait=61") == nil and kv.wait_of("wait=soon") == nil)
end
