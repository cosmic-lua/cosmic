--- Worked examples for [`cosmic.jsonschema`], shown by `cosmic docs` under
--- the symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Json = require("cosmic.json")
local JsonSchema = require("cosmic.jsonschema")

local record Example
end

--- A schema compiled once and held to several values. A refusal's `path` is
--- the JSON Pointer of the value at fault, and its `message` says what is
--- wrong with it.
function Example.check()
  local schema = assert(JsonSchema.compile(Json.decode_object([[{
    "type": "object",
    "properties": {
      "name": { "type": "string", "minLength": 1 },
      "tags": { "type": "array", "items": { "enum": ["hot", "cold"] } }
    },
    "required": ["name"],
    "additionalProperties": false
  }]])!))
  assert(schema:check({ name = "tea", tags = Json.array({ "hot" }) }))
  local ok, why = schema:check({ name = "tea", tags = Json.array({ "hot", "warm" }) })
  assert(ok == nil)
  print(why.path, why.message)
  assert(why.path == "/tags/1" and why.message:find("warm", 1, true) ~= nil)
  local missing, missing_why = schema:check({ tags = Json.array() })
  assert(missing == nil)
  print(missing_why.message)
  assert(missing_why.path == "" and missing_why.message:find("name", 1, true) ~= nil)
end

--- A definition named once in `$defs` and used by `$ref`, here a tree whose
--- nodes hold nodes.
function Example.ref()
  local tree = assert(JsonSchema.compile(Json.decode_object([[{
    "$ref": "#/$defs/node",
    "$defs": { "node": {
      "type": "object",
      "properties": { "children": { "type": "array", "items": { "$ref": "#/$defs/node" } } },
      "required": ["children"]
    } }
  }]])!))
  assert(tree:check(Json.decode_object('{"children":[{"children":[]}]}')!))
  local ok, why = tree:check(Json.decode_object('{"children":[{"children":[{}]}]}')!)
  assert(ok == nil)
  print(why.path) -- /children/0/children/0
  assert(why.path == "/children/0/children/0")
end

--- A schema with a keyword this module does not know is refused as it
--- compiles, so a misspelt one cannot pass every value. A word for a reader
--- (`title`, `format`, `x-...`) is let through, and asserts nothing.
function Example.compile()
  local schema, why = JsonSchema.compile({ type = "string", maxLenght = 5 })
  print(why)
  local email = assert(JsonSchema.compile({ type = "string", title = "Email", format = "email", ["x-owner"] = "shop" }))
  assert(email:check("not an address"))
  assert(schema == nil and tostring(why):find("maxLenght", 1, true) ~= nil)
end

return Example
