--- Hand-written nodes for tests of code that reads a record's structure (the form and query binders of cosmic.web).
--- The binders take the node a record's spec describes, so a test needing a shape that no declared record has can
--- build its own. A node checks nothing. [`ShapeNodes.loose`] pairs a node with a check that accepts any table, so a
--- binder's tree is only bound.
local Shape = require("cosmic.shape")

local record ShapeNodes
  mut string: Shape.Node
  mut number: Shape.Node
  mut integer: Shape.Node
  mut boolean: Shape.Node
  list: function(of: Shape.Node): Shape.Node
  map: function(of: Shape.Node): Shape.Node
  optional: function(of: Shape.Node): Shape.Node
  one_of: function(...: string | number | boolean): Shape.Node
  record: function(fields: {string: Shape.Node}): Shape.Node
  strict_record: function(fields: {string: Shape.Node}): Shape.Node
  --- Returns a spec for a table of untrusted values that describes `node` and accepts any table.
  loose: function(node: Shape.Node): Shape.Spec<{string: any}>
end

local function leaf(kind: Shape.Kind): Shape.Node
  return { kind = kind, optional = false }
end

local function record_node(fields: {string: Shape.Node}, strict: boolean): Shape.Node
  return { kind = "record", optional = false, fields = fields, strict = strict }
end

ShapeNodes.string, ShapeNodes.number, ShapeNodes.integer = leaf("string"), leaf("number"), leaf("integer")
ShapeNodes.boolean = leaf("boolean")
function ShapeNodes.list(of: Shape.Node): Shape.Node
  return { kind = "list", optional = false, of = of }
end
function ShapeNodes.map(of: Shape.Node): Shape.Node
  return { kind = "map", optional = false, of = of }
end
function ShapeNodes.optional(of: Shape.Node): Shape.Node
  return { kind = of.kind, optional = true, of = of.of, fields = of.fields, strict = of.strict,
    values = of.values, arms = of.arms, by = of.by }
end
function ShapeNodes.one_of(...: string | number | boolean): Shape.Node
  local values: {string | number | boolean} = { ... }
  return { kind = "one_of", optional = false, values = values }
end
function ShapeNodes.record(fields: {string: Shape.Node}): Shape.Node
  return record_node(fields, false)
end
function ShapeNodes.strict_record(fields: {string: Shape.Node}): Shape.Node
  return record_node(fields, true)
end

function ShapeNodes.loose(node: Shape.Node): Shape.Spec<{string: any}>
  local anything = Shape.map(Shape.optional(Shape.any))
  return { check = anything.check, describe = function(): Shape.Node return node end }
end

return ShapeNodes
