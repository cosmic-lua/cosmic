--- Proves cosmic.json's three spellings of a path -- Lua steps counted
--- from 1, JSON Pointer (RFC 6901) and JSONPath (RFC 9535) counted from
--- 0 -- say the same places, and that each text form is read strictly:
--- what the subset leaves out is refused by name, never read as
--- something else.

local Array = require("cosmic.array")
local type Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Untyped = require("internal.build.untyped_fixture")

--- A text `input` and the `err` its reading is refused with.
local record Said
  input: string
  err: string
end

--- A singular query `text` and the `steps` it reads as.
local record Read
  text: string
  steps: Json.Steps
end

local function steps_text(steps: Json.Steps): string
  local parts: mut {string} = {}
  for _, step in ipairs(steps) do
    local text = if step is string then Json.quote(step) else tostring(step) end
    parts[#parts + 1] = text
  end
  return "{" .. table.concat(parts, ", ") .. "}"
end

local function same_steps(a: Json.Steps, b: Json.Steps): boolean
  return steps_text(a) == steps_text(b)
end

--- The message `f` fails with; the test fails if it does not.
local function failure(value: any, err: Failure?, what?: string): string
  assert(value == nil and err ~= nil, (what or "it") .. " should fail")
  return tostring(err)
end

local DOC <const> = assert(Json.decode_object([[{
  "users": [{"name": "ada", "tags": ["x", "y"]}, {"name": "bob"}],
  "a/b": 1, "m~n": 2, "": 3, "it's": 4, "nil": null
}]], { null_value = Json.null }))

local function test_a_pointer_counts_from_0_and_escapes_its_separators()
  assert(assert(Json.pointer({})) == "", "the whole value")
  assert(assert(Json.pointer({ "users", 2, "name" })) == "/users/1/name")
  assert(assert(Json.pointer({ "a/b", "m~n", "" })) == "/a~1b/m~0n/")
  local miss1, refusal1 = Json.pointer({ "users", -1 })
  assert(failure(miss1, refusal1) ==
      "json: step 2 is -1, from the end, which a JSON Pointer cannot say")
  local miss2, refusal2 = Json.pointer({ 0 })
  assert(failure(miss2, refusal2) == "json: step 1 is 0: positions count from 1, or from -1 at the end")
end

local function test_get_follows_steps_and_counts_back_from_the_end()
  local got3, why3 = Json.get(DOC, { "users", 1, "name" })
  assert(got3 ~= nil, tostring(why3))
  assert(got3 == "ada")
  local got4, why4 = Json.get(DOC, { "users", -1, "name" })
  assert(got4 ~= nil, tostring(why4))
  assert(got4 == "bob")
  local got5, why5 = Json.get(DOC, { "users", 1, "tags", -2 })
  assert(got5 ~= nil, tostring(why5))
  assert(got5 == "x")
  local got6, why6 = Json.get(DOC, {})
  assert(got6 ~= nil, tostring(why6))
  assert(got6 == DOC)
  local miss3, refusal3 = Json.get(DOC, { "users", 3 })
  assert(failure(miss3, refusal3) == 'json: no value at pointer "/users/2"')
  local miss4, refusal4 = Json.get(DOC, { "users", -3 })
  assert(failure(miss4, refusal4) == 'json: no element 3 from the end at pointer "/users"')
  local least, least_refusal = Json.get(DOC, { "users", math.mininteger })
  assert(failure(least, least_refusal) == 'json: no element 9223372036854775808 from the end at pointer "/users"')
  local miss5, refusal5 = Json.get(DOC, { "users", "name" })
  assert(failure(miss5, refusal5) == 'json: the value at pointer "/users" is an array, not an object')
  local miss6, refusal6 = Json.get(DOC, { 1 })
  assert(failure(miss6, refusal6) == 'json: the value at pointer "" is an object, not an array')
  local miss7, refusal7 = Json.get(DOC, { "it's", "x" })
  assert(failure(miss7, refusal7) == 'json: the value at pointer "/it\'s" is number, not an array or object')
  local miss8, refusal8 = Json.get({ [0] = 1 }, { 1 })
  assert(failure(miss8, refusal8) == 'json: the value at pointer "" is a table with mixed keys, not an array')
end

local function test_a_normalized_path_counts_from_0()
  assert(assert(Json.path({})) == "$")
  assert(assert(Json.path({ "users", 2, "name" })) == "$['users'][1]['name']")
  assert(assert(Json.path({ "it's", "a\\b", "\n\t\1\127" })) == "$['it\\'s']['a\\\\b']['\\n\\t\\u0001\127']")
  assert(assert(Json.path({ "users", -1 })) == "$['users'][-1]", "from the end, as a query reads it")
  local miss32, refusal32 = Json.path({ 0 })
  assert(failure(miss32, refusal32):match("step 1 is 0"))
end

local function test_a_singular_query_reads_as_steps()
  local cases: {Read} = {
    { text = "$", steps = {} },
    { text = "$.users[0].name", steps = { "users", 1, "name" } },
    { text = "$['users'][1][\"name\"]", steps = { "users", 2, "name" } },
    { text = "$.users[-1]", steps = { "users", -1 } },
    { text = "$['it\\'s']", steps = { "it's" } },
    { text = "$[\"a\\\"b\"]", steps = { 'a"b' } },
    { text = "$['\\u00e9\\ud83d\\ude00\\n\\/']", steps = { "\u{e9}\u{1f600}\n/" } },
    { text = "$.\u{e9}t\u{e9}", steps = { "\u{e9}t\u{e9}" } },
    { text = "$ .a [ 0 ] ['b']", steps = { "a", 1, "b" } },
    { text = "$[9007199254740991]", steps = { 9007199254740992 } },
  }
  for _, case in ipairs(cases) do
    local text, want = case.text, case.steps
    local steps, err = Json.from_path(text)
    assert(steps ~= nil and same_steps(steps, want), text .. ": " .. tostring(err) .. " " .. steps_text(steps or {}))
  end
  local normalized: {Json.Steps} = { {}, { "users", 1, "name" }, { "it's", "\0", -3 } }
  for _, steps in ipairs(normalized) do
    assert(same_steps(assert(Json.from_path((assert(Json.path(steps))))), steps), "a normalized path reads back")
  end
end

--- What the subset leaves out, or the RFC's grammar refuses, is refused,
--- naming the byte.
local function test_queries_are_read_strictly()
  local cases: {Said} = {
    { input = "users", err = "byte 1: a query starts with `$`" },
    { input = "$users", err = "byte 2: a segment starts with `.`, `..` or `[`" },
    { input = "$.a ", err = "byte 4: blank space after the last segment" },
    { input = "$. a", err = "byte 3: after `.` comes a name or `*`" },
    { input = "$.1a", err = "byte 3: after `.` comes a name or `*`" },
    { input = "$..", err = "byte 4: after `..` comes a name, `*` or `[`" },
    { input = "$[01]", err = "byte 3: an index is 0, or has no leading zero and is not -0" },
    { input = "$[-0]", err = "byte 3: an index is 0, or has no leading zero and is not -0" },
    { input = "$[-a]", err = "byte 3: an index is 0, or has no leading zero and is not -0" },
    { input = "$[9007199254740992]", err = "byte 3: an index past 2^53 - 1" },
    { input = "$[1:2]", err = "byte 4: slices (`start:end:step`) are not in the subset cosmic reads" },
    { input = "$[:2]", err = "byte 3: slices (`start:end:step`) are not in the subset cosmic reads" },
    { input = "$[?@.a]", err = "byte 3: filters (`?`) are not in the subset cosmic reads" },
    { input = "$[0, 1]", err = "byte 4: unions (`[a, b]`) are not in the subset cosmic reads" },
    { input = "$['a'", err = "byte 6: expected `]`" },
    { input = "$['a]", err = "byte 3: a string the query ends inside" },
    { input = "$['\\q']", err = "byte 4: `\\q` is no escape a JSONPath string has" },
    { input = "$['\\ud83d']", err = "byte 4: a high surrogate with no low one after it" },
    { input = "$['\\ude00']", err = "byte 4: a low surrogate with no high one before it" },
    { input = "$['a\nb']", err = "byte 5: a control character in a string, which must be escaped" },
    { input = "$[a]", err = "byte 3: a selector is a name in quotes, an index or `*`" },
    { input = "$['\xff']", err = "byte 4: a byte that is not UTF-8" },
  }
  for _, case in ipairs(cases) do
    local q, err = Json.query(case.input)
    assert(q == nil and tostring(err) == "json: JSONPath " .. case.err, ("%q: %s"):format(case.input, err))
  end
  local _, many = Json.from_path("$..a")
  assert(tostring(many) == 'json: JSONPath "$..a" selects many values (segment 1): read it with Json.query', many)
  local _, star = Json.from_path("$.a[*]")
  assert(tostring(star):match("selects many values %(segment 2%)"), star)
end

--- RFC 9535's own examples (section 1.5), on its bookstore.
local function test_select_answers_the_rfc_examples()
  local store = assert(Json.decode_object([[{ "store": {
    "book": [
      { "category": "reference", "author": "Nigel Rees", "title": "Sayings of the Century", "price": 8.95 },
      { "category": "fiction", "author": "Evelyn Waugh", "title": "Sword of Honour", "price": 12.99 },
      { "category": "fiction", "author": "Herman Melville", "title": "Moby Dick", "isbn": "0-553-21311-3",
        "price": 8.99 },
      { "category": "fiction", "author": "J. R. R. Tolkien", "title": "The Lord of the Rings",
        "isbn": "0-395-19395-8", "price": 22.99 }
    ],
    "bicycle": { "color": "red", "price": 399 } } }]]))
  local function run(text: string): {Json.Match}
    return (assert(Json.select(store, (assert(Json.query(text))))))
  end
  local function values(found: {Json.Match}): string
    local out: mut {string} = {}
    for i, m in ipairs(found) do
      out[i] = assert(Json.encode_any(m.value))
    end
    return table.concat(out, " ")
  end
  local function pointers(found: {Json.Match}): string
    local out: mut {string} = {}
    for i, m in ipairs(found) do
      out[i] = assert(Json.pointer(m.steps))
    end
    return table.concat(out, " ")
  end
  assert(values(run("$.store.book[*].author")) == '"Nigel Rees" "Evelyn Waugh" "Herman Melville" "J. R. R. Tolkien"')
  assert(values(run("$..author")) == '"Nigel Rees" "Evelyn Waugh" "Herman Melville" "J. R. R. Tolkien"')
  assert(pointers(run("$.store.*")) == "/store/bicycle /store/book", "members in byte order")
  assert(values(run("$.store..price")) == "399 8.95 12.99 8.99 22.99", "the node before its children")
  assert(values(run("$..book[2].title")) == '"Moby Dick"')
  assert(values(run("$..book[-1].title")) == '"The Lord of the Rings"')
  assert(#run("$..*") == 27, "every member and element beneath the root")
  assert(#run("$.store.book[4]") == 0 and #run("$.store.book.x") == 0 and #run("$.nothing[0]") == 0,
    "what a selector does not find selects nothing")
  local found = run("$..book[0]")
  assert(#found == 1 and assert(Json.path(found[1].steps)) == "$['store']['book'][0]")
  -- `#found == 1` was just asserted.
  assert(Array.at(found, 1).steps[3] == 1, "a match's steps count from 1")
end

--- The walks of the descendant segments after the first are counted: over 60 nested arrays each of them multiplies the
--- matches by about 15.
local function test_a_chain_of_descendant_segments_is_bounded()
  local doc = Json.decode_array(("["):rep(60) .. ("]"):rep(60))!
  local function chain(count: integer): Json.Query
    return (assert(Json.query("$" .. ("..*"):rep(count))))
  end
  -- 59 matches, over which the second walks 59 + 58 + ... + 1 values.
  assert(#assert(Json.select(doc, chain(2), { max_walked = 1770 })) == 1711)
  local none, why = Json.select(doc, chain(2), { max_walked = 1769 })
  assert(none == nil and tostring(why):find("walk more than 1769 values (max_walked)", 1, true) ~= nil, tostring(why))
  local many, trouble = Json.select(doc, chain(5))
  assert(many == nil and tostring(trouble):find("more than 100000 values", 1, true) ~= nil, tostring(trouble))
  -- Matches that hold none of each other multiply nothing, however many the document has.
  local wide = Json.decode_object('{"users":[' .. ('{"id":1,"name":"x"},'):rep(39999) .. '{"id":1,"name":"x"}]}')!
  assert(#assert(Json.select(wide, assert(Json.query("$..users..name")))) == 40000)
  -- One descendant segment walks each value once, and is not counted.
  assert(#assert(Json.select(doc, chain(1), { max_walked = 1 })) == 59)
  Test.raises(function() local _, _ = Json.select(doc, chain(1), { max_walked = 0 }) end)
end

local function test_select_refuses_what_is_not_json()
  local loop: mut {string: any} = {}
  Untyped.put(loop, "self", loop)
  local _, cycle = Json.select(loop, (assert(Json.query("$..x"))), { max_depth = 5 })
  assert(tostring(cycle) == 'json: a value nests deeper than 5 levels at pointer "/self/self/self/self/self" ' ..
      "(does it contain itself?)", cycle)
  local _, mixed = Json.select({ a = { 1, b = 2 } }, (assert(Json.query("$.a[0]")))) -- checked: literal_shape
  assert(tostring(mixed) == 'json: the value at pointer "/a" is a table with mixed keys', mixed)
  -- A marked array given a name later passes the shape test of `[*]` but not the walk of its children: the wildcard
  -- names the place too, as a descendant segment does.
  local grown = assert(load("local Json = ...; local t = { a = Json.array({ 1 }) }; t.a.b = 2; return t"))
  local marked = grown(Json)
  local _, wild = Json.select(marked, (assert(Json.query("$.a[*]"))))
  assert(tostring(wild) == 'json: the value at pointer "/a" is a table with mixed keys', tostring(wild))
  local everything = assert(Json.query("$"))
  Test.raises(function() local _, _ = Json.select({}, everything, { max_depth = 0 }) end) -- checked: literal_needs_type
end

--- A table with a hole counts from its highest position, as its
--- elements do; a step of 0, or that is no step, is named.
local function test_steps_count_from_a_holes_highest_position()
  local holed: {any: any} = { [1] = "a", [3] = "c" } -- declared: key_type
  local got47, why47 = Json.get(holed, { -1 })
  assert(got47 ~= nil, tostring(why47))
  local got48, why48 = Json.get(holed, { -3 })
  assert(got48 ~= nil, tostring(why48))
  assert(got47 == "c" and got48 == "a")
  local last = assert(Json.select(holed, (assert(Json.query("$[-1]")))))
  assert(#last == 1 and last[1].value == "c" and last[1].steps[1] == 3)
  local miss33, refusal33 = Json.get(holed, { 0 })
  assert(failure(miss33, refusal33) == "json: step 1 is 0: positions count from 1, or from -1 at the end")
  local miss34, refusal34 = Json.path({ "\xff" })
  assert(failure(miss34, refusal34) == "json: step 1 is a name that is not UTF-8")
  local miss35, refusal35 = Json.pointer({ "a", "\xff" })
  assert(failure(miss35, refusal35) == "json: step 2 is a name that is not UTF-8")
end

--- A place too long for a message keeps its innermost segments, and a
--- key too long even alone keeps its start, in the core's messages and
--- in this module's alike; DEL is escaped in both.
local function test_a_long_place_is_named_by_its_innermost_part()
  local long = string.rep("k", 250)
  local _, encoded = Json.encode_any({ a = { [long] = print } })
  assert(tostring(encoded) == 'json: cannot encode a function at pointer ending "/' .. string.rep("k", 40) .. '..."', encoded)
  local slashes = string.rep("/", 150)
  local _, decoded = Json.decode(('{"a": {"%s": 1, "%s": 2}}'):format(slashes, slashes))
  assert(tostring(decoded):match('%(pointer ending "/' .. string.rep("~1", 20) .. '%.%.%."%)$'), decoded)
  local _, got = Json.get({ [long] = 1 }, { long, "x" })
  assert(tostring(got) == 'json: the value at pointer ending "/' .. string.rep("k", 40) .. '..." is number, not an array or object',
    got)
  local loop: mut {string: any} = {}
  Untyped.put(loop, "self", loop)
  local _, cycle = Json.select(loop, (assert(Json.query("$..x"))), { max_depth = 100 })
  assert(tostring(cycle):match('^json: a value nests deeper than 100 levels at pointer ending "/self/') ~= nil and #tostring(cycle) < 300, cycle)
  local _, del = Json.encode_any({ ["a\127"] = print })
  assert(tostring(del) == 'json: cannot encode a function at pointer "/a\\u007f"', del)
  local _, del_get = Json.get({ ["a\127"] = 1 }, { "a\127", 1 })
  assert(tostring(del_get) == 'json: the value at pointer "/a\\u007f" is number, not an array or object', del_get)
end
