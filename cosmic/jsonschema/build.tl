--- A JSON Schema (draft 2020-12) written in Teal rather than as JSON text: each builder returns a plain
--- [`Json.Value`], the schema [`JsonSchema.compile`] takes. A part is an object ([`Build.object`]) of fields a value
--- must have ([`Build.must`]) or may ([`Build.may`]), and no others unless it is left open; a field's value is a
--- text, a count, a number, a flag, a list, a map, one word of a set, a fixed value, a choice of schemas, or another
--- part of the same schema by name ([`Build.ref`]). [`Build.schema`] gathers the parts under `$defs`, with the
--- schema's `$id`, title and description. A builder's optional `doc` is the node's description, for a reader.
---
---     local Build = require("cosmic.jsonschema.build")
---     local JsonSchema = require("cosmic.jsonschema")
---
---     local s = Build.schema("https://example.com/shapes", "Shapes", "Points and paths.", {
---       Build.part("point", Build.object({ Build.must("x", Build.count()), Build.may("tag", Build.text("^t")) })),
---       Build.part("path", Build.object({ Build.must("points", Build.list(Build.ref("point"), 1)) })),
---     }, "path")
---     local path = assert(JsonSchema.compile(s))
---     assert(path:check({ points = { { x = 1, tag = "t1" } } }))
---     assert(not path:check({ points = { { x = 1, y = 2 } } }))
--- @public

local Json = require("cosmic.json")

local record Build
  --- A JSON Schema value, as [`cosmic.jsonschema`] reads one.
  type Node = {string: Json.Value}

  --- A field of an object: its name, its value's schema, and whether a reader must find it.
  record Field
    --- The field's name.
    name: string
    --- Its value's schema.
    node: Node
    --- Whether the object must have it.
    required: boolean
  end

  --- One part of a schema, by its name in `$defs`.
  record Part
    --- Its name: what [`Build.ref`] names.
    name: string
    --- Its schema.
    node: Node
  end
end

--- `node` with `doc` as its description, where `doc` is given: a copy, so a shared node keeps its own.
local function described(node: Build.Node, doc?: string): Build.Node
  if doc == nil then return node end
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(node) do
    out[k] = v
  end
  out["description"] = doc
  return out
end

--- `node` with `doc` as its description: a part's words for a reader, before its shape.
function Build.doc(doc: string, node: Build.Node): Build.Node
  return described(node, doc)
end

--- A text, matching `pattern` (ECMAScript) where given.
function Build.text(pattern?: string, doc?: string): Build.Node
  local node: mut {string: Json.Value} = { type = "string" }
  if pattern ~= nil then node["pattern"] = pattern end
  return described(node, doc)
end

--- A whole number, at least `least` where given.
function Build.count(least?: integer, doc?: string): Build.Node
  local node: mut {string: Json.Value} = { type = "integer" }
  if least ~= nil then node["minimum"] = least end
  return described(node, doc)
end

--- Any number.
function Build.number(doc?: string): Build.Node
  return described({ type = "number" }, doc)
end

--- True or false.
function Build.flag(doc?: string): Build.Node
  return described({ type = "boolean" }, doc)
end

--- A value of one of `types` (JSON Schema's type names: "string", "null"...).
function Build.types(types: {string}, doc?: string): Build.Node
  return described({ type = Json.array({ table.unpack(types) }) }, doc)
end

--- Exactly `value`: a field that, where present, says one thing (`true`, a kind's name).
function Build.is(value: Json.Value, doc?: string): Build.Node
  return described({ const = value }, doc)
end

--- One of `words`.
function Build.word(words: {string}, doc?: string): Build.Node
  return described({ enum = Json.array({ table.unpack(words) }) }, doc)
end

--- The part named `name` of the same schema.
function Build.ref(name: string, doc?: string): Build.Node
  return described({ ["$ref"] = "#/$defs/" .. name }, doc)
end

--- A list of `item`, at least `least` long where given.
function Build.list(item: Build.Node, least?: integer, doc?: string): Build.Node
  local node: mut {string: Json.Value} = { type = "array", items = item }
  if least ~= nil then node["minItems"] = least end
  return described(node, doc)
end

--- A map of any names to values of `value`.
function Build.map(value: Build.Node, doc?: string): Build.Node
  return described({ type = "object", additionalProperties = value }, doc)
end

--- One of `nodes`, and only one (`oneOf`).
function Build.either(nodes: {Build.Node}, doc?: string): Build.Node
  local list: mut {Json.Value} = {}
  for _, n in ipairs(nodes) do
    list[#list + 1] = n
  end
  return described({ oneOf = Json.array({ table.unpack(list) }) }, doc)
end

--- Any of `nodes` (`anyOf`).
function Build.any(nodes: {Build.Node}, doc?: string): Build.Node
  local list: mut {Json.Value} = {}
  for _, n in ipairs(nodes) do
    list[#list + 1] = n
  end
  return described({ anyOf = Json.array({ table.unpack(list) }) }, doc)
end

--- A field the object must have.
function Build.must(name: string, node: Build.Node, doc?: string): Build.Field
  return { name = name, node = described(node, doc), required = true }
end

--- A field the object may have.
function Build.may(name: string, node: Build.Node, doc?: string): Build.Field
  return { name = name, node = described(node, doc), required = false }
end

--- An object of `fields` and no other (`open`: others allowed too).
function Build.object(fields: {Build.Field}, doc?: string, open?: boolean): Build.Node
  local properties: mut {string: Json.Value} = {}
  local required: mut {Json.Value} = {}
  for _, f in ipairs(fields) do
    properties[f.name] = f.node
    if f.required then required[#required + 1] = f.name end
  end
  local node: mut {string: Json.Value} = { type = "object", properties = properties }
  if open ~= true then node["additionalProperties"] = false end
  if #required > 0 then node["required"] = Json.array(required) end
  return described(node, doc)
end

--- The part `name` of a schema.
function Build.part(name: string, node: Build.Node): Build.Part
  return { name = name, node = node }
end

--- A whole schema: its `$id`, title, description and parts, and the part a value at its root must be, where
--- `root` names one; with none, the schema allows any value, and a part is checked through a schema of its own
--- whose `$ref` names it.
function Build.schema(id: string, title: string, doc: string, parts: {Build.Part}, root?: string): Build.Node
  local defs: mut {string: Json.Value} = {}
  for _, p in ipairs(parts) do
    defs[p.name] = p.node
  end
  local node: mut {string: Json.Value} = { ["$schema"] = "https://json-schema.org/draft/2020-12/schema",
    ["$id"] = id, title = title, description = doc, ["$defs"] = defs }
  if root ~= nil then node["$ref"] = "#/$defs/" .. root end
  return node
end

return Build
