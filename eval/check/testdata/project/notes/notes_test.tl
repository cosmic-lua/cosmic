--- [`notes`]: what a store keeps and finds.
local notes = require("notes")

local function test_a_search_reads_a_percent_as_itself(dir: string)
  local store <close> = assert(notes.open(dir .. "/notes.db"))
  store:add("50% off")
  store:add("500 off")
  local found = store:search("50%")
  assert(#found == 1 and assert(found[1]).text == "50% off")
end
