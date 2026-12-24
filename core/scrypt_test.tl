--- What [`internal.cosmic.scrypt`] refuses, and that a run gives its memory back however it ends. cosmic/password_test.tl
--- holds the hashes themselves.

local Codec = require("cosmic.codec")
local Test = require("cosmic.test")

Test.policy{}

local scrypt = require("internal.cosmic.scrypt")

--- The key of a whole run.
local function key(password: string, salt: string, log2_n: integer, r: integer, p: integer): string
  local run <close> = assert(scrypt.start(password, salt, log2_n, r, p))
  while true do
    local got = run:step()
    if got ~= nil then return got end
  end
end

--- RFC 7914 section 12, the first 32 bytes of its first vector: N is 16, and r and p are 1.
local function test_the_smallest_vector_of_the_rfc()
  assert(Codec.hex(key("", "", 4, 1, 1)) == "77d6576238657b203b19ca42c18a0497f16b4844e3074ae8dfdffa3fede21442")
end

--- Each cost at its bounds is taken, and past them it raises, naming the argument.
local function test_a_cost_out_of_range_raises()
  for _, cost in ipairs({ { 1, 1, 1 }, { 15, 1, 1 }, { 1, 32, 1 }, { 1, 1, 64 } }) do
    assert(#key("a", "b", cost[1]!, cost[2]!, cost[3]!) == 32)
  end
  for _, cost in ipairs({ { 0, 8, 1 }, { -1, 8, 1 }, { 16, 1, 1 }, { 25, 8, 1 } }) do
    Test.raises(function() local _, _ = scrypt.start("", "", cost[1]!, cost[2]!, cost[3]!) end, "N must be 2^1 to 2^24")
  end
  for _, r in ipairs({ 0, 33 }) do
    Test.raises(function() local _, _ = scrypt.start("", "", 1, r, 1) end, "r must be 1 to 32")
  end
  for _, p in ipairs({ 0, 65 }) do
    Test.raises(function() local _, _ = scrypt.start("", "", 1, 1, p) end, "p must be 1 to 64")
  end
end

local function test_a_finished_or_closed_run_raises()
  local run = assert(scrypt.start("", "", 4, 1, 1))
  assert(run:step() ~= nil)
  Test.raises(function() local _ = run:step() end, "the run is finished")
  local kept: scrypt.Run
  do
    local closed <close> = assert(scrypt.start("", "", 15, 8, 3))
    assert(closed:step() == nil, "one step does not mix 96 MiB")
    kept = closed
  end
  Test.raises(function() local _ = kept:step() end, "the run is finished")
end
