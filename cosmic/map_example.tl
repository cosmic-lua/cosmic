--- Worked examples for [`cosmic.map`], shown by `cosmic docs` under the symbol each one demonstrates and run by
--- `cosmic test` like any other test. See the `examples` table in doc/design.md.

local Map = require("cosmic.map")

local record Example end

--- A loop over a map in an order that is the same on every run.
function Example.sorted_keys()
  local ages: {string: integer} = { wren = 3, ada = 36 }
  local lines: mut {string} = {}
  for _, name in ipairs(Map.sorted_keys(ages)) do
    lines[#lines + 1] = name .. " is " .. tostring(ages[name])
  end
  print(table.concat(lines, "\n"))
  assert(lines[1] == "ada is 36")
end

--- Options with one more, which leaves the caller's map as it was.
function Example.copy()
  local given: {string: string} = { color = "red" }
  local options = Map.copy(given)
  options["size"] = "10"
  print(options["color"], options["size"])
  assert(given["size"] == nil)
end

return Example
