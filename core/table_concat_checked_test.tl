--- table.concat of strings in a table with no metatable makes its
--- buffer once, at the result's size (patch/lua/41-tconcat-presize.txt),
--- so its peak is the result and a small margin. Read with the checked core's heap mark
--- ([`testing.heap_peak`]); another core has no such mark, so this
--- module requires `checked`.

local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- Joining 56 pieces of 64 KiB (3.5 MiB) peaks under 3.5 MiB and
--- 16 KiB; a buffer grown by half each time it filled reaches 4.8 MiB.
local function test_concat_peaks_at_its_result()
  local parts: mut {string} = {}
  for i = 1, 56 do parts[i] = string.rep(string.char(65 + i % 26), 1 << 16) end
  collectgarbage()
  testing.heap_peak(true)
  local joined = table.concat(parts)
  local peak = testing.heap_peak()
  assert(#joined == (56 << 16))
  assert(peak < (56 << 16) + (16 << 10), "the join peaked at " .. tostring(peak) .. " bytes for a " ..
    tostring(#joined) .. "-byte result")
end
