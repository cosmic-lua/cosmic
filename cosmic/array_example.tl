--- Worked examples for [`cosmic.array`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See the `examples` table in doc/design.md.

local Array = require("cosmic.array")

local record Example end

--- An element at a computed position; a position past the end raises.
function Example.at()
  local scores: {integer} = { 10, 20, 30 }
  local last = Array.at(scores, #scores)
  print(last)
  assert(last == 30)
  local ok, why = pcall(function(): integer
    return Array.at(scores, 4)
  end)
  assert(not ok and tostring(why):find("outside the array of 3", 1, true) ~= nil)
end

--- An array with one more element, which leaves the caller's array as it was.
function Example.copy()
  local given: {string} = { "git", "log" }
  local argv = Array.copy(given)
  argv[#argv + 1] = "--oneline"
  print(table.concat(argv, " "))
  assert(#given == 2)
end

--- A search of a short list.
function Example.contains()
  local schemes: {string} = { "http", "https" }
  print(Array.contains(schemes, "https"), Array.contains(schemes, "ftp"))
  assert(not Array.contains(schemes, "ftp"))
end

return Example
