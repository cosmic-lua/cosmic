--- Helpers for testing what a [`Shape.Spec`] decodes and describes. Test support.

local Shape = require("cosmic.shape")

local record shape_fixture
end

--- Decodes each line of JSON Lines `text` with `spec` and returns the values. Raises an assertion error with the
--- reason if any line fails to decode.
function shape_fixture.lines<T is Some>(text: string, spec: Shape.Spec<T>): {T}
  assert(text == "" or text:sub(-1) == "\n", "the last line does not end: " .. text)
  local values: mut {T} = {}
  for line in text:gmatch("([^\n]*)\n") do
    local value, why = Shape.decode_into(line, spec)
    assert(value ~= nil, tostring(why) .. ": " .. text)
    values[#values + 1] = value
  end
  return values
end

--- Returns the node that `spec` describes.
function shape_fixture.described<T>(spec: Shape.Spec<T>): Shape.Node
  local describe = spec.describe
  assert(describe ~= nil, "a spec that describes nothing")
  return describe()
end

return shape_fixture
