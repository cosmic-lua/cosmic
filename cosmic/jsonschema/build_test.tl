--- [`cosmic.jsonschema.build`]: each builder's schema, compiled by [`cosmic.jsonschema`], allows the values it says
--- and refuses the rest.

local Build = require("cosmic.jsonschema.build")
local Json = require("cosmic.json")
local JsonSchema = require("cosmic.jsonschema")

local function decoded(text: string): Json.Value
  local v, why = Json.decode(text, { null_value = Json.null })
  assert(v ~= nil, tostring(why))
  return v
end

--- Holds `node` to allowing each of `good` and refusing each of `bad`, all JSON text.
local function holds(node: Build.Node, good: {string}, bad: {string})
  local s = assert(JsonSchema.compile(node))
  for _, text in ipairs(good) do
    local ok, why = s:check(decoded(text))
    assert(ok, "refused " .. text .. ": " .. tostring(why))
  end
  for _, text in ipairs(bad) do
    local ok, _ = s:check(decoded(text))
    assert(not ok, "allowed " .. text)
  end
end

local function test_values()
  holds(Build.text(), { '"x"', '""' }, { "1", "null" })
  holds(Build.text("^t\\d+$"), { '"t7"' }, { '"x7"', '"t"' })
  holds(Build.count(), { "0", "-2", "3.0" }, { "1.5", '"1"' })
  holds(Build.count(1), { "1" }, { "0" })
  holds(Build.number(), { "1.5", "2" }, { '"x"' })
  holds(Build.flag(), { "true", "false" }, { "0", "null" })
  holds(Build.types({ "string", "null" }), { '"x"', "null" }, { "1" })
  holds(Build.is(true), { "true" }, { "false", "1" })
  holds(Build.word({ "red", "blue" }), { '"red"', '"blue"' }, { '"green"', "1" })
  holds(Build.list(Build.count()), { "[]", "[1,2]" }, { '["a"]', "{}" })
  holds(Build.list(Build.text(), 2), { '["a","b"]' }, { '["a"]' })
  holds(Build.map(Build.flag()), { "{}", '{"a":true}' }, { '{"a":1}', "[]" })
  holds(Build.either({ Build.count(), Build.number() }), { "1.5" }, { "1", '"x"' })
  holds(Build.any({ Build.count(), Build.number() }), { "1", "1.5" }, { '"x"' })
end

local function test_object_fields()
  local point = Build.object({ Build.must("x", Build.count()), Build.may("tag", Build.text()) })
  holds(point, { '{"x":1}', '{"x":1,"tag":"a"}' }, { "{}", '{"tag":"a"}', '{"x":1,"y":2}', '{"x":"1"}', "[]" })
  local open = Build.object({ Build.must("x", Build.count()) }, nil, true)
  holds(open, { '{"x":1,"y":2}' }, { '{"y":2}' })
  holds(Build.object({ Build.may("x", Build.count()) }), { "{}", '{"x":1}' }, { '{"x":"a"}' })
end

local function test_descriptions_go_on_a_copy()
  local base = Build.count()
  local a = Build.doc("A count.", base)
  local f = Build.must("n", base, "The n.")
  assert(a["description"] == "A count." and f.node["description"] == "The n.")
  assert(base["description"] == nil, "a description is written on a copy, not on the shared node")
  holds(Build.text(nil, "Any text."), { '"x"' }, { "1" })
  local words = { "a", "b" }
  Build.word(words)
  assert(not Json.is_array(words), "the caller's list is left as it was")
end

local function test_schema_parts_and_root()
  local parts = {
    Build.part("point", Build.object({ Build.must("x", Build.count()), Build.must("y", Build.count()) }, "A place.")),
    Build.part("path", Build.object({
      Build.must("points", Build.list(Build.ref("point"), 1)),
      Build.may("next", Build.ref("path")),
    })),
  }
  local s = Build.schema("https://example.com/paths", "Paths", "Paths of points.", parts, "path")
  assert(s["$id"] == "https://example.com/paths" and s["title"] == "Paths")
  holds(s, { '{"points":[{"x":1,"y":2}]}', '{"points":[{"x":1,"y":2}],"next":{"points":[{"x":0,"y":0}]}}' }, {
    '{"points":[]}', '{"points":[{"x":1}]}', '{"points":[{"x":1,"y":2}],"next":{"points":[{"x":"a","y":0}]}}',
    '{"points":[{"x":1,"y":2}],"extra":1}',
  })
  -- With no root the schema allows any value, and its parts still compile.
  holds(Build.schema("https://example.com/p", "P", "Parts.", parts), { "1", "{}" }, {})
  local encoded = assert(Json.encode(s))
  local again = assert(JsonSchema.compile(Json.decode_object(encoded)!))
  assert(again:check({ points = { { x = 1, y = 2 } } }), "the schema survives a round trip through JSON text")
end

local function test_unknown_ref_is_refused()
  local s = Build.schema("x", "X", "A schema.", { Build.part("a", Build.ref("missing")) })
  local ok, why = JsonSchema.compile(s)
  assert(not ok and tostring(why):find("does not hold", 1, true) ~= nil, why)
end
