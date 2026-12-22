--- What a [`Shape.Spec`] decodes and describes, for the tests that hold one to it. Test support.

local Shape = require("cosmic.shape")

local record shape_fixture
end

--- The array of values of `spec` the JSON `text` holds, or a failed assertion that says why it is none.
function shape_fixture.list<T>(text: string, spec: Shape.Spec<T>): {T}
  local values, why: {T}?, string = Shape.decode_into(text, Shape.list(spec))
  assert(values ~= nil, tostring(why) .. ": " .. text)
  return values
end

--- The node `spec` describes.
function shape_fixture.described<T>(spec: Shape.Spec<T>): Shape.Node
  local describe = spec.describe
  assert(describe ~= nil, "a spec that describes nothing")
  return describe()
end

return shape_fixture
