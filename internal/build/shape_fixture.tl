--- What a [`Shape.Spec`] decodes and describes, for the tests that hold one to it. Test support.

local Shape = require("cosmic.shape")

local record shape_fixture
end

--- The values of `spec` that JSON Lines `text` holds, one a line, or a failed assertion that says why a line is none.
function shape_fixture.lines<T>(text: string, spec: Shape.Spec<T>): {T}
  assert(text == "" or text:sub(-1) == "\n", "the last line does not end: " .. text)
  local values: mut {T} = {}
  for line in text:gmatch("([^\n]*)\n") do
    local value, why: T?, string = Shape.decode_into(line, spec)
    assert(value ~= nil, tostring(why) .. ": " .. text)
    values[#values + 1] = value
  end
  return values
end

--- The node `spec` describes.
function shape_fixture.described<T>(spec: Shape.Spec<T>): Shape.Node
  local describe = spec.describe
  assert(describe ~= nil, "a spec that describes nothing")
  return describe()
end

return shape_fixture
