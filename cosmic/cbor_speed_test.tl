--- The speed of [`cosmic.cbor`] on input chosen to slow it, held to a ratio. What it guards is work in C that
--- allocates nothing (a chain of a table's keys, a sort of strings), so its CPU time is held ([`lang.cpu_time`]).
local Cbor = require("cosmic.cbor")
local CpuTime = require("lang.cpu_time")
local Test = require("cosmic.test")

Test.policy{}

--- Decodes a map of 2^14 integer keys, `step` apart.
local function decode_keys(step: integer): function()
  local pieces: mut {string} = { string.pack(">BI2", 0xb9, 1 << 14) }
  for i = 1, 1 << 14 do
    -- Every head is as long, so that the two maps are the same length.
    local entry = string.pack(">BI8B", 0x1b, i * step, 0)
    pieces[#pieces + 1] = entry
  end
  local text = table.concat(pieces)
  return function()
    assert(#assert(assert(Cbor.decode(text)).entries) == (1 << 14))
  end
end

--- Lua places an integer key by its remainder by the table's size less
--- one, so these would all land in one chain of a table they keyed.
local function test_integer_keys_chosen_to_collide_cost_no_more()
  local ok, why = CpuTime.within(decode_keys(1), decode_keys((1 << 14) - 1), 4)
  assert(ok, "chosen integer keys cost more than four times what counted ones do: " .. why)
end

--- Encodes, sorted, a map that holds one key `n` times.
local function encode_repeats(n: integer): function()
  local pairs_of: mut {{Cbor.Item}} = {}
  for i = 1, n do
    pairs_of[#pairs_of + 1] = { Cbor.integer(1), Cbor.bytes(("x"):rep(200) .. tostring(i)) }
  end
  local map = Cbor.map(pairs_of)
  return function()
    assert(#Cbor.encode(map, { sort = true }) > 200 * n)
  end
end

local function test_sorting_a_repeated_key_is_not_quadratic()
  -- What it allocates makes the time noisy, so the limit is far from both: about 8 where it is not quadratic, 64 where
  -- it is.
  local ok, why = CpuTime.within(encode_repeats(1000), encode_repeats(8000), 24)
  assert(ok, "eight times the entries cost more than 24 times the time: " .. why)
end

--- Decodes an array of 2^14 integers as the innermost of `levels` map keys, each inside the next.
local function decode_nested_keys(levels: integer): function()
  local text = ("\xa1"):rep(levels) .. string.pack(">BI2", 0x99, 1 << 14) .. ("\1"):rep(1 << 14) .. ("\0"):rep(levels)
  return function()
    assert(assert(Cbor.decode(text)).kind == "map")
  end
end

local function test_a_key_inside_keys_is_not_spelled_at_each_level()
  local ok, why = CpuTime.within(decode_nested_keys(1), decode_nested_keys(60), 4)
  assert(ok, "sixty levels of keys cost more than four times what one does: " .. why)
end
