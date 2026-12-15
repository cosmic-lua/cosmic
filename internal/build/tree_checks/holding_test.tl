--- Within [`tree_common.holding`], the tree's sources are read once for the checks it runs; outside it, and after a
--- failed call, each call reads them again.

local Fs = require("cosmic.fs")
local tree_common = require("internal.build.tree_checks.common")

--- The files `sources_of` gives for `root`, joined.
local function listed(root: string): string
  local read, trouble = tree_common.sources_of(root)
  assert(read ~= nil, trouble)
  local names: mut {string} = {}
  for _, pair in ipairs(read) do
    table.insert(names, assert(pair[1]))
  end
  table.sort(names)
  return table.concat(names, " ")
end

--- A file written while a holding call runs is not seen until that call ends.
local function test_a_holding_call_reads_the_sources_once(dir: string)
  local root = assert(Fs.absolute(dir))
  assert(Fs.write(root .. "/one.tl", "return 1\n"))
  local seen: mut {string} = {}
  tree_common.holding(root, function()
    table.insert(seen, listed(root))
    assert(Fs.write(root .. "/two.tl", "return 2\n"))
    table.insert(seen, listed(root))
    -- A holding call inside another keeps the outer one's reads.
    tree_common.holding(root, function() table.insert(seen, listed(root)) end)
  end)
  table.insert(seen, listed(root))
  local got = table.concat(seen, "|")
  assert(got == "one.tl|one.tl|one.tl|one.tl two.tl", got)
end

--- A call that fails raises its error, and what it held is let go.
local function test_a_failed_holding_call_lets_go_of_its_reads(dir: string)
  local root = assert(Fs.absolute(dir))
  assert(Fs.write(root .. "/one.tl", "return 1\n"))
  local ok, why = pcall(tree_common.holding, root, function()
    local _ = listed(root)
    error("stopped", 0)
  end)
  assert(not ok and why == "stopped", tostring(why))
  assert(Fs.write(root .. "/two.tl", "return 2\n"))
  local got = listed(root)
  assert(got == "one.tl two.tl", got)
end
