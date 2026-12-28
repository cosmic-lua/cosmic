--- [`cosmic.jsonschema`]: what each keyword allows and refuses, where a failure points, and the schemas it will
--- not compile.

local Json = require("cosmic.json")
local JsonSchema = require("cosmic.jsonschema")
local Bench = require("cosmic.bench")
local Shape = require("cosmic.shape")

local function decoded(text: string): Json.Value
  local v, why = Json.decode(text, { null_value = Json.null })
  assert(v ~= nil, tostring(why))
  return v
end

local function schema_of(text: string): JsonSchema.Schema
  return assert(JsonSchema.compile(decoded(text)))
end

--- Holds `schema` to allowing each of `good` and refusing each of `bad`, all JSON text.
local function holds(schema: string, good: {string}, bad: {string})
  local s = schema_of(schema)
  for _, text in ipairs(good) do
    local ok, why = s:check(decoded(text))
    assert(ok, schema .. " refused " .. text .. ": " .. tostring(why))
  end
  for _, text in ipairs(bad) do
    local ok, _ = s:check(decoded(text))
    assert(not ok, schema .. " allowed " .. text)
  end
end

local function test_types_and_values()
  holds('{"type":"integer"}', { "1", "-3", "2.0" }, { "1.5", '"1"', "true", "null", "[]", "{}" })
  holds('{"type":"number"}', { "1", "1.5" }, { '"x"' })
  holds('{"type":["string","null"]}', { '"x"', "null" }, { "1" })
  holds('{"type":"array"}', { "[]", "[1]" }, { "{}" })
  holds('{"type":"object"}', { "{}", '{"a":1}' }, { "[]" })
  holds('{"enum":[1,"a",[2],{"b":null}]}', { "1", "1.0", '"a"', "[2]", '{"b":null}' }, { "2", '{"b":1}', "[2,2]" })
  holds('{"const":{"a":[1,2]}}', { '{"a":[1,2]}' }, { '{"a":[2,1]}', '{"a":[1,2],"b":1}' })
  holds("true", { "1", "null" }, {})
  holds("false", {}, { "1", "null" })
end

--- The [`Json.Number`] `text` names, as a [`Json.Value`].
local function number(text: string): Json.Value
  local n = assert(Json.number(text))
  return n
end

--- A [`Json.Number`], as `big_numbers` reads a number past 64 bits, is a
--- number to a schema: an integer when its text is whole.
local function test_a_big_number_is_a_number()
  local big, big_why = Json.decode("18446744073709551616", { big_numbers = true })
  assert(big ~= nil, big_why)
  local huge, huge_why = Json.decode("1e400", { big_numbers = true })
  assert(huge ~= nil, huge_why)
  for _, case in ipairs({
      { schema = '{"type":"integer"}', value = big, ok = true },
      { schema = '{"type":"integer"}', value = huge, ok = true },
      { schema = '{"type":"integer"}', value = number("1500e-3"), ok = false },
      { schema = '{"type":"integer"}', value = number("2500e-3"), ok = false },
      { schema = '{"type":"integer"}', value = number("25000e-3"), ok = true },
      { schema = '{"type":"integer"}', value = number("1.0"), ok = true },
      { schema = '{"type":"integer"}', value = number("10e9223372036854775807"), ok = true },
      { schema = '{"type":"integer"}', value = number("1.5e-9223372036854775808"), ok = false },
      { schema = '{"type":"number"}', value = huge, ok = true },
      { schema = '{"type":"string"}', value = big, ok = false },
      { schema = '{"minimum":1e19}', value = big, ok = true },
      { schema = '{"maximum":1e19}', value = big, ok = false },
      { schema = '{"const":18446744073709551616}', value = big, ok = true },
      { schema = '{"multipleOf":4096}', value = big, ok = true },
      { schema = '{"multipleOf":3}', value = big, ok = false },
      { schema = '{"multipleOf":3}', value = number("18446744073709551617.0"), ok = false },
      { schema = '{"multipleOf":3}', value = number("-18446744073709551618"), ok = true },
      { schema = '{"multipleOf":9223372036854775807}', value = number("27670116110564327421"), ok = true },
      { schema = '{"multipleOf":9223372036854775807}', value = number("27670116110564327422"), ok = false },
      { schema = '{"multipleOf":9223372036854775807}', value = number("18446744073709551615"), ok = false },
      { schema = '{"multipleOf":3}', value = number("0.0e-9223372036854775808"), ok = true },
      { schema = '{"multipleOf":1250}', value = number("1e999999999999999999999"), ok = true },
      { schema = '{"multipleOf":7}', value = number("35000e-3"), ok = true },
      { schema = '{"multipleOf":7}', value = number("14e30"), ok = true },
      { schema = '{"multipleOf":7}', value = number("0e-30"), ok = true },
      { schema = '{"multipleOf":1}', value = number("18446744073709551616.5"), ok = false },
      { schema = '{"uniqueItems":true}', value = Json.array({ big, number("18446744073709551616.0") }), ok = false },
      { schema = '{"uniqueItems":true}', value = Json.array({ big, number("18446744073709551617") }), ok = true },
  }) do
    local ok = schema_of(case.schema):check(case.value)
    assert((ok == true) == case.ok, case.schema .. " " .. tostring(case.value))
  end
end

--- A schema read with `big_numbers` bounds a number to the last digit.
local function test_a_big_bound_is_exact()
  local below, at, above = number("18446744073709551615"), number("18446744073709551616"), number("18446744073709551617")
  for key, want in pairs({ minimum = { false, true, true }, maximum = { true, true, false },
      exclusiveMinimum = { false, false, true }, exclusiveMaximum = { true, false, false } }) do
    local s = assert(JsonSchema.compile({ [key] = at }))
    for i, v in ipairs({ below, at, above }) do
      local ok = s:check(v)
      assert((ok == true) == want[i], key .. " " .. tostring(v))
    end
  end
  local _, why = JsonSchema.compile({ multipleOf = at })
  assert(why ~= nil and why.path == "/multipleOf", tostring(why))
end

--- A refusal shows the start of a value, cut at a character.
local function test_a_message_shows_the_start_of_a_value()
  local s = schema_of('{"type":"null"}')
  local function said(v: Json.Value): string
    local _, why = s:check(v)
    return (assert(why).message:gsub(" is not .*", ""))
  end
  assert(said("short") == '"short"')
  local full = ("x"):rep(38)
  assert(said(full) == '"' .. full .. '"', "40 bytes are shown whole")
  assert(said(full .. "x") == '"' .. ("x"):rep(36) .. "...")
  assert(said(("é"):rep(500000)) == '"' .. ("é"):rep(18) .. "...")
  assert(said({ b = Json.array({ 1, "x", Json.null, true }), a = 1.5 }) == '{"a":1.5,"b":[...]}')
  assert(said(Json.array({ 1, "x", Json.null, true, { a = 1 } })) == '[1,"x",null,true,{...}]')
  assert(said(Json.array({ Json.array(), decoded("{}"), { { 1, 2 }, { 3 } } })) == '[[],{},[...]]')
  assert(said(Json.array({})) == "[]")
  local long: mut {Json.Value} = {}
  local wide: mut {string: Json.Value} = {}
  for i = 1, 20000 do
    long[i] = i
    wide["k" .. tostring(i)] = i
  end
  assert(said(Json.array(long)) == "[1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,...", said(Json.array(long)))
  assert(said(wide) == "{...}")
  assert(said(number(("9"):rep(1000))) == ("9"):rep(37) .. "...")
  assert(said("\xff") == "the value" and said(("\x80"):rep(100)) == "the value")
end

--- The digits of a long number count as steps, so that many branches that each divide it end.
local function test_dividing_a_long_number_is_bounded()
  local branch = '{"multipleOf":7}'
  local s = schema_of('{"anyOf":[' .. (branch .. ","):rep(199) .. branch .. "]}")
  local ok, why = s:check(number("1" .. ("0"):rep(100000)))
  assert(not ok and assert(why).message:find("the check took more than", 1, true) ~= nil, tostring(why))
end

--- So do those of a long number each time it is compared, and one read alone is within what a check may take.
local function test_comparing_a_long_number_is_bounded()
  local long = number("1" .. ("0"):rep(1000000))
  local s = schema_of('{"enum":[' .. ("1e99,"):rep(999) .. "1e99]}")
  local ok, why = s:check(long)
  assert(not ok and assert(why).message:find("the check took more than", 1, true) ~= nil, tostring(why))
  assert(schema_of('{"minimum":5,"multipleOf":8,"type":"integer"}'):check(long))
  -- The digits of a schema's own bound count too, and two values of ordinary size are compared for equality in one step.
  local fives: mut {Json.Value} = {}
  for i = 1, 600 do
    fives[i] = i
  end
  local bound: Json.Value = { items = { maximum = long } }
  ok, why = JsonSchema.compile(bound)!:check(Json.array(fives))
  assert(not ok and assert(why).message:find("the check took more than", 1, true) ~= nil, tostring(why))
  assert(schema_of('{"uniqueItems":true}'):check(Json.array(fives)))
end

local function test_strings_numbers_and_arrays()
  holds('{"minLength":2,"maxLength":3}', { '"ab"', '"héé"', "5" }, { '"a"', '"abcd"' })
  holds('{"minimum":0,"exclusiveMaximum":10,"multipleOf":2}', { "0", "8", '"x"' }, { "-2", "10", "3" })
  holds('{"multipleOf":0.1}', { "0.3", "1", "0" }, { "0.35", "1e-12" })
  holds('{"multipleOf":1}', { "3", "2.0" }, { "1e-10", "0.5" })
  holds('{"multipleOf":3}', { "9", "-3" }, { "1e300", "4" })
  holds('{"const":null}', { "null" }, { "5", '"null"' })
  holds('{"type":"object","properties":{"x":{"type":"null"}},"required":["x"]}', { '{"x":null}' }, { '{"x":1}', "{}" })
  holds('{"items":{"type":"integer"},"minItems":1,"maxItems":2,"uniqueItems":true}', { "[1]", "[1,2]" },
    { "[]", "[1,2,3]", "[1,1]", '[1,"a"]' })
  holds('{"prefixItems":[{"type":"string"}],"items":{"type":"integer"}}', { '["a",1,2]', '["a"]' }, { '[1]', '["a","b"]' })
  holds('{"contains":{"type":"string"},"maxContains":1}', { '[1,"a"]' }, { "[1]", '["a","b"]' })
end

local function test_objects()
  local schema = '{"type":"object","properties":{"n":{"type":"integer"},"s":{"type":"string"}},' ..
    '"required":["n"],"additionalProperties":false}'
  holds(schema, { '{"n":1}', '{"n":1,"s":"x"}' }, { "{}", '{"n":"1"}', '{"n":1,"x":2}' })
  holds('{"additionalProperties":{"type":"boolean"}}', { '{"a":true}' }, { '{"a":1}' })
  holds('{"propertyNames":{"maxLength":2},"minProperties":1,"maxProperties":2}', { '{"ab":1}' },
    { "{}", '{"abc":1}', '{"a":1,"b":2,"c":3}' })
  holds('{"dependentRequired":{"a":["b"]}}', { "{}", '{"b":1}', '{"a":1,"b":1}' }, { '{"a":1}' })
end

local function test_combinators_and_refs()
  holds('{"anyOf":[{"type":"string"},{"type":"integer"}]}', { '"a"', "1" }, { "1.5" })
  holds('{"oneOf":[{"type":"integer"},{"minimum":0}]}', { "-1", "0.5" }, { "1" })
  holds('{"allOf":[{"minimum":0},{"maximum":1}]}', { "0", "1" }, { "2" })
  holds('{"not":{"type":"null"}}', { "1" }, { "null" })
  holds('{"if":{"type":"integer"},"then":{"minimum":0},"else":{"type":"string"}}', { "1", '"a"' }, { "-1", "true" })
  local tree = '{"$defs":{"node":{"type":"object","properties":{"kids":{"type":"array","items":{"$ref":"#/$defs/node"}},' ..
    '"v":{"type":"integer"}}}},"$ref":"#/$defs/node"}'
  holds(tree, { '{"v":1,"kids":[{"v":2,"kids":[]}]}' }, { '{"kids":[{"v":"x"}]}' })
  holds('{"type":"array","items":{"$ref":"#"}}', { "[]", "[[[]]]" }, { "[1]" })
end

local function test_a_failure_points_at_the_value()
  local s = schema_of('{"properties":{"a":{"items":{"properties":{"b~/c":{"type":"string"}}}}}}')
  local ok, failed = s:check(decoded('{"a":[{"b~/c":"x"},{"b~/c":1}]}'))
  local why = assert(failed)
  assert(not ok and why.path == "/a/1/b~0~1c" and why.message:find("is not string", 1, true) ~= nil,
    tostring(why.path) .. " " .. why.message)
  -- A value checked before, and deeper, leaves nothing in the place of a later one.
  local after = schema_of('{"properties":{"a":{"items":{"items":{"type":"integer"}}},"b":{"items":{"minimum":2}}},' ..
      '"required":["b"],"minProperties":2}')
  local _, later_failed = after:check(decoded('{"a":[[1],[2,3]],"b":[2,1]}'))
  assert(assert(later_failed).path == "/b/1", tostring(assert(later_failed).path))
  local _, top_failed = after:check(decoded('{"a":[[1]]}'))
  assert(assert(top_failed).path == "", tostring(assert(top_failed).path))
  -- Failures that a branch throws away, at the place of the one kept and before it.
  local unions = schema_of('{"properties":{"a":{"items":{"anyOf":[{"type":"string"},{"items":{"minimum":2}}]}},' ..
      '"b":{"items":{"type":"integer"}}}}')
  local _, union_failed = unions:check(decoded('{"a":["x",[2],[3,2],[]],"b":[1,"y"]}'))
  assert(assert(union_failed).path == "/b/1", tostring(assert(union_failed).path))
  local items = schema_of('{"items":{"anyOf":[{"type":"string"},{"minimum":2}]}}')
  local _, item_failed = items:check(decoded("[3,1]"))
  assert(assert(item_failed).path == "/1", tostring(assert(item_failed).path))
  local closed = schema_of('{"properties":{"a":{}},"additionalProperties":false}')
  local _, extra_failed = closed:check(decoded('{"a":1,"zz":2}'))
  local extra = assert(extra_failed)
  assert(extra.path == "/zz" and extra.message:find("additionalProperties", 1, true) ~= nil, extra.message)
end

local function test_what_it_will_not_assert_is_refused()
  local function refused(text: string, says: string, at?: string)
    local s, why = JsonSchema.compile(decoded(text))
    assert(s == nil and why.message:find(says, 1, true) ~= nil, text .. ": " .. tostring(why and why.message))
    if at ~= nil then assert(why.path == at, tostring(why.path)) end
  end
  refused('{"pattern":1}', "pattern must be a string", "/pattern")
  refused([[{"properties":{"a":{"patternProperties":{"(?=x)":{}}}}}]], "lookaround",
    "/properties/a/patternProperties/(?=x)")
  refused('{"$ref":"https://example.com/s"}', "only a schema's own")
  refused('{"$ref":"#/$defs/missing"}', "does not have")
  refused('{"$defs":{"bad":{"type":"thing"}}}', "is not a type", "/$defs/bad/type")
  refused('{"minimum":"0"}', "must be a number")
  refused('{"multipleOf":0}', "above 0")
  refused('{"allOf":[]}', "at least one")
  refused('{"properties":{"a":{"$id":"https://example.com/a"}}}', "only at the schema's root", "/properties/a/$id")
  refused('{"$anchor":"1a"}', "$anchor must be a name", "/$anchor")
  refused('{"$ref":"#nowhere"}', "names no $anchor")
  refused('{"$defs":{"a":{"$anchor":"x"},"b":{"$anchor":"x"}}}', 'is anchored at /$defs/a too', "/$defs/b/$anchor")
  -- An anchor deeper than a definition is let through, and a $ref to it is refused.
  refused('{"properties":{"p":{"$anchor":"deep"}},"$ref":"#deep"}', "names no $anchor")
  refused('{"$anchor":"x","properties":{"p":{"$anchor":"x"}}}', 'is anchored at the root too', "/properties/p/$anchor")
  -- A name anchored in a nested $defs would be what a validator's $ref finds too.
  refused('{"$defs":{"a":{"$anchor":"x","type":"string"}},"properties":{"p":{"$ref":"#x"},' ..
      '"q":{"$defs":{"z":{"$anchor":"x","type":"integer"}}}}}', "is anchored at /$defs/a too", "/properties/q/$defs/z/$anchor")
  refused('{"$defs":{"a":{"$anchor":"x"},"b":{"definitions":{"z":{"$dynamicAnchor":"x"}}}}}', "is anchored at")
  -- A property's name is no keyword: one named for data, or for $anchor, may hold a schema that anchors.
  refused('{"$defs":{"a":{"$anchor":"x"}},"allOf":[{"properties":{"default":{"$anchor":"x"}}}]}', "is anchored at")
  refused('{"$defs":{"a":{"$anchor":"x"}},"allOf":[{"properties":{"$anchor":{"$anchor":"x"}}}]}', "is anchored at")
  holds('{"$defs":{"default":{"$anchor":"x","type":"string"}},"$ref":"#x"}', { '"s"' }, { "1" })
  holds('{"$defs":{"a":{"type":"integer"}},"definitions":{"a":{"$anchor":"x","type":"string"}},"$ref":"#x"}',
    { '"s"' }, { "1" })
  holds('{"$defs":{"a/b~":{"$anchor":"x","type":"string"}},"$ref":"#x"}', { '"s"' }, { "1" })
  refused("1", "must be an object, true or false")
  assert(JsonSchema.compile(decoded('{"title":"t","description":"d","format":"email","x-mcp-header":"H",' ..
      '"default":1,"examples":[1],"$id":"https://example.com/s","$schema":"https://json-schema.org/draft/2020-12/schema"}')))
end

local function test_patterns_are_ecmascripts()
  -- Anywhere in the string unless anchored; strings only.
  holds([[{"pattern":"b+"}]], { '"abbc"', '"b"', "1", "null" }, { '"ac"', '""' })
  holds([[{"pattern":"^/[a-z]+$"}]], { '"/help"' }, { '"/Help"', '"/"', '"x/help"', '"/help\\n"' })
  -- . stops at each ECMAScript line end, \r and U+2028 too; \s is Unicode's white space.
  holds([[{"pattern":"^a.b$"}]], { '"axb"', '"a\\u00e9b"' }, { '"a\\nb"', '"a\\rb"', '"a\\u2028b"', '"ab"' })
  holds([[{"pattern":"^\\s$"}]], { '" "', '"\\t"', '"\\u00a0"', '"\\u3000"' }, { '"x"', '""' })
  holds([[{"pattern":"^\\S+$"}]], { '"ab"' }, { '"a b"', '"a\\u00a0b"' })
  holds([[{"pattern":"^[\\s,]+$"}]], { '" , "' }, { '"x"' })
  -- A character at a time, as with ECMAScript's u flag; a - after a set at the end of a class is a member.
  holds([[{"pattern":"^.$"}]], { '"\\ud83d\\ude00"', '"x"' }, { '"xy"' })
  holds([[{"pattern":"^[\\d-]+$"}]], { '"1-2"' }, { '"a"' })
  holds([[{"pattern":"^\\u00e9\\u{1F600}?$"}]], { '"\\u00e9"' }, { '"e"' })
  holds([[{"pattern":"^\\d{2}(?:-(?<n>\\w+))?$"}]], { '"12"', '"12-ab_3"' }, { '"1"', '"12-"' })
  -- \w and \b are ASCII's, as ECMAScript's without the i flag: é is no word character, so \b stands before cat.
  holds([[{"pattern":"^\\w+$"}]], { '"ab_9"' }, { '"\\u00e9"', '"a-b"' })
  holds([[{"pattern":"\\bcat\\b"}]], { '"a cat"', '"\\u00e9cat"' }, { '"concat"', '"cat_"' })
  holds([[{"pattern":"\\Bcat"}]], { '"concat"' }, { '"a cat"' })
  -- A brace that begins no quantifier is a character, as ECMAScript reads it outside the u flag.
  holds([[{"pattern":"^a{,3}$"}]], { '"a{,3}"' }, { '"aa"', '""' })
  holds([[{"pattern":"^x{$"}]], { '"x{"' }, { '"x"' })
  holds([[{"pattern":"^a{2,}$"}]], { '"aaa"' }, { '"a"' })
  -- \s negated in a class is ECMAScript's white space too; a lazy quantifier matches what a greedy one does.
  holds([[{"pattern":"^[^\\s]+$"}]], { '"ab"' }, { '"a b"', '"a\\u00a0b"' })
  holds([[{"pattern":"^a+?b*?$"}]], { '"aab"', '"a"' }, { '"b"' })
  -- \0 not before a digit is NUL; a - first in a class, after ^ too, is a member.
  holds([[{"pattern":"^a\\0$"}]], { '"a\\u0000"' }, { '"a0"', '"a"' })
  holds([[{"pattern":"^[^-\\d]+$"}]], { '"ab"' }, { '"a-"', '"a1"' })
  -- A name a pattern matches is checked by its schema, and is no longer additional.
  holds([[{"properties":{"id":{"type":"integer"}},"patternProperties":{"^x-":{"type":"string"}},
    "additionalProperties":false}]], { '{"id":1,"x-a":"b"}', "{}" }, { '{"x-a":1}', '{"y":1}', '{"id":"1"}' })
  -- What reads otherwise in ECMAScript and cosmic.regex, or needs backtracking, is refused.
  for _, source in ipairs({ [[(a)\1]], "(?=a)", "(?<!a)b", "(?i)a", [[\A]], [[\z]], [[\cA]], [[\p{L}]],
      "[[:alpha:]]", "[]", "[^]", "[a", "[\\S]", [=[[\\-\d]]=], [[\01]], [=[[\s-\u{ffff}]]=], [=[[a-\d]]=], [[\uD83D]], [[\u{dc00}]] }) do
    local s, why = JsonSchema.compile(decoded('{"pattern":' .. assert(Json.encode(source)) .. '}'))
    assert(s == nil and why.path == "/pattern", source .. " was allowed")
  end
  local _, failed = schema_of([[{"pattern":"^a"}]]):check("b")
  assert(failed ~= nil and failed.message:find('"^a" (pattern)', 1, true) ~= nil, failed and failed.message)
  -- Of several names that fail, the first by byte order is reported; of the patterns a name matches, so is the
  -- first by byte order, whatever order the object or the schema writes them in.
  local named = schema_of([[{"patternProperties":{"b$":{"type":"integer"},"^a":{"type":"string"}}}]])
  local _, first = named:check(decoded('{"zz":1,"a2":2,"a1":1}'))
  assert(first ~= nil and first.path == "/a1", first and first.path)
  local _, both = named:check(decoded('{"ab":1.5}'))
  assert(both ~= nil and both.path == "/ab" and both.message:find("not string", 1, true) ~= nil, both and both.message)
end

local function test_a_ref_that_reads_nothing_ends()
  local s = schema_of('{"$defs":{"a":{"$ref":"#/$defs/b"},"b":{"$ref":"#/$defs/a"}},"$ref":"#/$defs/a"}')
  local ok, failed = s:check(1)
  local why = assert(failed)
  assert(not ok and why.message:find("leads back to itself", 1, true) ~= nil, why.message)
end

--- A `definitions` entry is refused at its own pointer, and a name under both `$defs` and `definitions` is two
--- schemas, each reached by its own `$ref`.
local function test_definitions_and_defs_are_apart()
  local s, why = JsonSchema.compile(decoded('{"definitions":{"bad":{"type":"thing"}}}'))
  assert(s == nil and why.path == "/definitions/bad/type", tostring(why and why.path))
  holds('{"$defs":{"x":{"type":"string"}},"definitions":{"x":{"type":"integer"}},' ..
      '"properties":{"a":{"$ref":"#/$defs/x"},"b":{"$ref":"#/definitions/x"}}}',
    { '{"a":"s","b":1}' }, { '{"a":1}', '{"b":"s"}' })
  local _, missing = JsonSchema.compile(decoded('{"$defs":{"x":true},"$ref":"#/definitions/x"}'))
  assert(missing ~= nil and missing.message:find("does not have", 1, true) ~= nil, tostring(missing))
  local _, bad = JsonSchema.compile(decoded('{"$defs":{"x":true},"definitions":{"x":{"minimum":"0"}}}'))
  assert(bad ~= nil and bad.path == "/definitions/x/minimum", tostring(bad and bad.path))
  local _, escaped = JsonSchema.compile(decoded('{"definitions":{"a/b~":{"type":"thing"}}}'))
  assert(escaped ~= nil and escaped.path == "/definitions/a~1b~0/type", tostring(escaped and escaped.path))
  holds('{"definitions":{"a/b":{"type":"string"}},"$ref":"#/definitions/a~1b"}', { '"s"' }, { '1' })
  holds('{"$defs":{"a~b":{"type":"string"}},"$ref":"#/$defs/a~0b"}', { '"s"' }, { '1' })
  local _, unescaped = JsonSchema.compile(decoded('{"$defs":{"a~b":{"type":"string"}},"$ref":"#/$defs/a~b"}'))
  assert(unescaped ~= nil and unescaped.message:find("refers to a definition the schema does not have", 1, true) ~= nil,
    "a ~ that escapes nothing names no member")
  -- A $ref to an anchor follows it, as a $ref to the definition or the root that holds it does.
  holds('{"$defs":{"s":{"$anchor":"str","type":"string"}},"properties":{"a":{"$ref":"#str"}}}',
    { '{"a":"x"}', '{}' }, { '{"a":1}' })
  holds('{"$anchor":"top","type":"array","items":{"$ref":"#top"}}', { "[]", "[[]]" }, { "[1]" })
  holds('{"$defs":{"s":{"$anchor":"unused","type":"string"}},"properties":{"p":{"$anchor":"deep"}}}', { "{}" }, {})
end

--- A schema whose branches double at each level ends with a failure, and so does one that leads back to itself
--- through anyOf.
local function test_a_check_that_branches_for_ever_ends()
  local defs: mut {string} = {}
  for i = 0, 39 do
    defs[#defs + 1] = ('"d%d":{"anyOf":[{"$ref":"#/$defs/d%d"},{"$ref":"#/$defs/d%d"}]}'):format(i, i + 1, i + 1)
  end
  defs[#defs + 1] = '"d40":false'
  local s = schema_of('{"$defs":{' .. table.concat(defs, ",") .. '},"$ref":"#/$defs/d0"}')
  local ok, failed = s:check(1)
  local why = assert(failed)
  assert(not ok and why.message:find("steps", 1, true) ~= nil, why.message)
  local loop = schema_of('{"anyOf":[{"$ref":"#"},{"$ref":"#"}]}')
  local looped, lfailed = loop:check(1)
  assert(not looped and assert(lfailed).message ~= "", "a loop through anyOf ends")
  local same: mut {Json.Value} = {}
  for _ = 1, 2000 do
    same[#same + 1] = decoded('{"a":[1,2,3]}')
  end
  local unique = schema_of('{"uniqueItems":true,"items":{"type":"object"}}')
  local _, dup = unique:check(Json.array(same))
  assert(assert(dup).message:find("are the same", 1, true) ~= nil)
end

--- A value the check runs out of levels in is refused under each keyword that reads a schema's failure as "does not
--- match", as it is where it has the levels: `bad` holds where a chain of `next` ends in `secret`.
local function test_running_out_of_levels_fails_the_whole_check()
  local bad = '{"$ref":"#/$defs/bad"}'
  for _, rule in ipairs({
      '"not":' .. bad,
      '"if":' .. bad .. ',"then":false',
      '"oneOf":[true,' .. bad .. ']',
      '"allOf":[{"anyOf":[{"not":' .. bad .. '},false]}]',
      '"properties":{"list":{"contains":' .. bad .. ',"minContains":0,"maxContains":0}}',
  }) do
    local s = schema_of('{"$defs":{"bad":{"anyOf":[{"type":"object","required":["secret"]},' ..
        '{"type":"object","required":["next"],"properties":{"next":' .. bad .. "}}]}}," .. rule .. "}")
    for _, depth in ipairs({ 1, 10, 19, 20, 21, 22, 30, 50 }) do
      local text = ('{"next":'):rep(depth) .. '{"secret":true}' .. ("}"):rep(depth)
      if rule:find("list", 1, true) ~= nil then text = '{"list":[' .. text .. "]}" end
      assert(not s:check(decoded(text)), ("%s takes the value at depth %d"):format(rule, depth))
    end
    -- What one check ran out of is not held against the next.
    assert(s:check(decoded('{"list":[]}')), rule)
  end
end

--- A branch of an `anyOf` that matches decides, before or after one that runs out of levels.
local function test_a_matching_branch_makes_up_for_one_that_ran_out_of_levels()
  local deep = decoded(('{"next":'):rep(50) .. "{}" .. ("}"):rep(50))
  local chain = '{"$defs":{"t":{"allOf":[{"properties":{"next":{"$ref":"#/$defs/t"}}}]}},"anyOf":[%s]}'
  local t = '{"$ref":"#/$defs/t"}'
  assert(schema_of(chain:format(t .. ',{"type":"object"}')):check(deep))
  assert(schema_of(chain:format('{"type":"object"},' .. t)):check(deep))
  local ok, why = schema_of(chain:format(t .. ',{"type":"array"}')):check(deep)
  assert(not ok and assert(why).message:find("nested past 64", 1, true) ~= nil)
end

--- The first member to fail by the order of the names is the one reported: where the schema names them all, or not all, or
--- far more than there are, or refuses the rest.
local function test_the_first_failure_of_an_object_does_not_change()
  local named: mut {string} = {}
  local held: mut {string} = {}
  for i = 1, 40 do
    named[#named + 1] = ('"m%02d":{"type":"integer"}'):format(41 - i)
    held[#held + 1] = ('"m%02d":%s'):format((i * 7) % 41, if (i * 7) % 41 < 5 then "1" else '"x"' end)
  end
  local properties = '"properties":{' .. table.concat(named, ",") .. "}"
  local all = "{" .. table.concat(held, ",")
  local cases: {{string}} = {
    { "{" .. properties .. "}", all .. "}", "/m05" },
    { "{" .. properties .. "}", all .. ',"a":1}', "/m05" },
    { "{" .. properties .. "}", '{"m09":"x","m07":"x"}', "/m07" },
    { "{" .. properties .. ',"additionalProperties":false}', all .. "}", "/m05" },
    { "{" .. properties .. ',"additionalProperties":false}', all .. ',"m04a":1}', "/m04a" },
    { "{" .. properties .. ',"additionalProperties":{"type":"null"}}', all .. ',"m05a":1}', "/m05" },
  }
  for i, case in ipairs(cases) do
    local ok, why = schema_of(case[1]!):check(decoded(case[2]!))
    assert(not ok and assert(why).path == case[3], tostring(i) .. ": " .. tostring(why))
  end
  local refused, bad = JsonSchema.compile(decoded('{"properties":{"d":1,"c":1,"b":1,"a":1,"e":1}}'))
  assert(refused == nil and assert(bad).path == "/properties/a", tostring(bad))
end

--- Every check of an object reads all its names, so they count as steps: two branches that hold one another double the
--- checks of a wide object at each level above it.
local function test_the_names_of_a_wide_object_count_as_steps()
  local s = schema_of('{"$defs":{"t":{"anyOf":[' ..
      '{"required":["a"],"properties":{"n":{"$ref":"#/$defs/t"}}},' ..
      '{"required":["b"],"properties":{"n":{"$ref":"#/$defs/t"}}}]}},"$ref":"#/$defs/t"}')
  local wide: mut {string} = {}
  for i = 1, 2000 do
    wide[i] = ('"k%d":1'):format(i)
  end
  local value = decoded(('{"a":1,"b":1,"n":'):rep(10) .. "{" .. table.concat(wide, ",") .. "}" .. ("}"):rep(10))
  local ok, why = s:check(value)
  assert(not ok and assert(why).message:find("steps", 1, true) ~= nil, tostring(why))
end

--- What a value holds counts as a level whatever it is, so `not` never judges a value that was not read to its end.
local function test_a_scalar_past_the_deepest_level_is_refused()
  local function read(text: string): Json.Value return Json.decode(text, { max_depth = 80 })! end
  for _, scalar in ipairs({ "1", '"x"', "true", "[]" }) do
    for name, around in pairs({ array = { "[", "]" }, object = { '{"n":', "}" } }) do
      local function nested(levels: integer): string
        return around[1]!:rep(levels) .. scalar .. around[2]!:rep(levels)
      end
      local deep = nested(65)
      for _, schema in ipairs({ "true", "{}", '{"not":{"const":' .. deep .. "}}" }) do
        local ok, why = JsonSchema.compile(read(schema))!:check(read(deep))
        assert(not ok and assert(why).message:find("nested past 64", 1, true) ~= nil, name .. " of " .. scalar)
      end
      assert(JsonSchema.compile(read("{}"))!:check(read(nested(64))), name .. " of " .. scalar)
    end
  end
end

local function test_a_value_nested_too_deep_fails()
  local v: Json.Value = 1
  for _ = 1, 70 do
    v = Json.array({ v })
  end
  local ok, failed = schema_of('{"uniqueItems":true}'):check(Json.array({ v, v }))
  assert(not ok and assert(failed).message:find("nested past 64", 1, true) ~= nil)
end

--- Benches. A schema of five properties, compiled, and 1000 records checked against it.
local BENCH_SCHEMA <const> = [[{"type":"object","required":["id","name"],"properties":{
  "id":{"type":"integer","minimum":1},"name":{"type":"string","minLength":1,"maxLength":40},
  "score":{"type":"number"},"active":{"type":"boolean"},
  "tags":{"type":"array","items":{"type":"string"},"maxItems":8}}}]]

local function sample_schema_value(): Json.Value
  local value, why = Json.decode(BENCH_SCHEMA)
  if value == nil then error(tostring(why)) end
  return value
end

local record Place
  street: string
  floor?: integer
end

local record ByName
  name: string
end

local record ById
  id: integer
end

--- A field of every kind a record's schema is written off.
local record Sample
  enum Level
    "high"
    "low"
  end
  --- words to look for
  words: string
  limit?: integer
  score: number?
  all: boolean
  level: Level
  tags: {string}
  places: {Place}
  weights: {string: number}
  who: ByName | ById
  more: any
end

local SAMPLE <const> = Shape.record_of("Sample")

local function test_a_records_schema_is_its_declaration()
  local text = assert(Json.encode(assert(JsonSchema.of(SAMPLE))))
  local place = '{"additionalProperties":false,"properties":{"floor":{"type":"integer"},"street":{"type":"string"}},' ..
    '"required":["street"],"type":"object"}'
  local want = '{"additionalProperties":false,"properties":{"all":{"type":"boolean"},' ..
    '"level":{"enum":["high","low"],"type":"string"},"limit":{"type":"integer"},"more":{},' ..
    '"places":{"items":' .. place .. ',"type":"array"},"score":{"type":"number"},' ..
    '"tags":{"items":{"type":"string"},"type":"array"},"weights":{"additionalProperties":{"type":"number"},"type":"object"},' ..
    '"who":{"oneOf":[' ..
    '{"additionalProperties":false,"properties":{"name":{"type":"string"}},"required":["name"],"type":"object"},' ..
    '{"additionalProperties":false,"properties":{"id":{"type":"integer"}},"required":["id"],"type":"object"}]},' ..
    '"words":{"description":"words to look for","type":"string"}},' ..
    '"required":["all","level","places","tags","weights","who","words"],"type":"object"}'
  assert(text == want, text)
end

--- Both take a value that fits, and both refuse one that a field's type refuses.
local function test_a_records_schema_and_its_check_agree()
  local schema = assert(JsonSchema.compile(assert(JsonSchema.of(SAMPLE))))
  local good = '{"words":"a","all":true,"level":"low","tags":[],"places":[{"street":"s"}],"weights":{"a":1},"who":{"id":2}}'
  local value = assert(Json.decode_object(good))
  assert(schema:check(value))
  assert(SAMPLE:into(value))
  for _, change in ipairs({ { '"a"', "1" }, { "true", '"yes"' }, { '"low"', '"loud"' }, { "%[%]", "[1]" }, { '"street":"s"', "" },
      { '"a":1', '"a":"1"' }, { '"id":2', "" }, { '"id":2', '"id":2,"name":"n"' }, { '"all":true,', "" } }) do
    local bad = assert(Json.decode_object((good:gsub(change[1]!, change[2]!, 1))))
    assert(schema:check(bad) == nil, "the schema took " .. change[2]!)
    assert(SAMPLE:into(bad) == nil, "the record took " .. change[2]!)
  end
end

local function test_limits_are_added_to_a_records_fields()
  local text = assert(Json.encode(assert(JsonSchema.of(SAMPLE, {
    words = { minLength = 1 }, limit = { minimum = 1, maximum = 9 }, tags = { maxItems = 2, items = { pattern = "^a" } },
    places = { items = { properties = { floor = { minimum = 0 } } } }, more = { minLength = 3 },
    weights = { additionalProperties = { minimum = 0 } },
  }))))
  for _, want in ipairs({ '"words":{"description":"words to look for","minLength":1,"type":"string"}',
      '"limit":{"maximum":9,"minimum":1,"type":"integer"}', '"tags":{"items":{"pattern":"^a","type":"string"},"maxItems":2,',
      '"floor":{"minimum":0,"type":"integer"}', '"more":{"minLength":3}', '"additionalProperties":{"minimum":0,"type":"number"}' }) do
    assert(text:find(want, 1, true) ~= nil, want .. " is not in " .. text)
  end
  -- The record's own schema is as it was.
  assert(assert(Json.encode(assert(JsonSchema.of(SAMPLE)))):find("minLength", 1, true) == nil)
end

local function test_limits_that_do_not_fit_the_record_are_refused()
  local function refused(limits: {string: Json.Value}, why: string)
    local made, said = JsonSchema.of(SAMPLE, limits)
    assert(made == nil and tostring(said):find("the limits of Sample: " .. why, 1, true) == 1, tostring(said))
  end
  refused({ wrods = { minLength = 1 } }, "wrods is not a field of the record")
  refused({ words = 3 }, "words must be an object of keywords")
  refused({ words = { type = "integer" } }, "words.type: the record decides it")
  refused({ words = { description = "other" } }, "words.description: the record decides it")
  refused({ level = { enum = Json.array({ "low" }) } }, "level.enum: the record decides it")
  refused({ limit = { minLength = 1 } }, "limit.minLength does not apply to a value of type integer")
  refused({ places = { items = { properties = { flor = { minimum = 1 } } } } }, "places.items.properties.flor is not a field")
  refused({ who = { minLength = 1 } }, "who.minLength does not apply to a value of type object")
  refused({ tags = { items = 3 } }, "tags.items must be an object of keywords")
  refused({ b = { minimum = 1 }, a = { minimum = 1 }, c = { minimum = 1 } }, "a is not a field")
  refused({ more = { required = Json.array({ "x" }) } }, "more.required: the record decides it")
end

local function bench_compile(b: Bench.B)
  local value = sample_schema_value()
  b.reset()
  for _ = 1, b.n do
    local _ = JsonSchema.compile(value)!
  end
end

local function bench_check_1000_records(b: Bench.B)
  local schema = JsonSchema.compile(sample_schema_value())!
  local records: mut {Json.Value} = {}
  for i = 1, 1000 do
    local record: Json.Value = { id = i, name = "user" .. tostring(i), score = i / 7, active = i % 2 == 0,
      tags = Json.array({ "a", "b", "c" }) }
    records[#records + 1] = record
  end
  b.reset()
  for _ = 1, b.n do
    for _, record in ipairs(records) do
      local ok, why = schema:check(record)
      if not ok then error(tostring(why)) end
    end
  end
end

--- A union under a member of a long name: each item fails two branches, which must not escape the name again.
local function bench_check_2000_unions_under_a_long_name(b: Bench.B)
  local schema = schema_of('{"additionalProperties":{"items":{"anyOf":[{"type":"string"},{"type":"null"},{"type":"integer"}]}}}')
  local items: mut {Json.Value} = {}
  for i = 1, 2000 do
    items[i] = i
  end
  local value: Json.Value = { [("n~"):rep(5000)] = Json.array(items) }
  b.reset()
  for _ = 1, b.n do
    local ok, why = schema:check(value)
    if not ok then error(tostring(why)) end
  end
end
