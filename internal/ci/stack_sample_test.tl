local StackSample = require("internal.ci.stack_sample")

--- The processes under a pid are read from a listing by parent, the pid first, each once.
local function test_the_processes_under_a_pid_are_read_by_parent()
  local listing = "  1     0 init\n 10     1 sh\n 11    10 cosmic\n 12    11 worker\n 13    11 worker\n 20     1 other\n"
  local found = StackSample.descendants(listing, 10)
  local words: mut {string} = {}
  for _, pid in ipairs(found) do
    words[#words + 1] = tostring(pid)
  end
  assert(table.concat(words, " ") == "10 11 12 13", table.concat(words, " "))
  assert(#StackSample.descendants(listing, 99) == 1, "a pid not listed is still the first")
end
