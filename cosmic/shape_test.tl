local Bench = require("cosmic.bench")
local Json = require("cosmic.json")
local Shape = require("cosmic.shape")
local Untyped = require("internal.build.untyped_fixture")

local record Server
  host: string
  port: integer
  tls: boolean?
end

local SERVER <const> = Shape.record_of("Server")

local record Item
  name: string
  tags: {string}
end

local record Doc
  items: {Item}
  by_id: {string: {integer}}
end

local record Row
  id: string
end

local enum Level
  "debug"
  "info"
end

local record Cfg
  host: string
  port: integer
  level: Level
  rows: {Row}
  tags: {string: boolean}
end

local record Pair
  b: string
  a: string
  c: string
end

local record Loose
  a: string?
end

local record Tagged
  any: any
end

local record Odd
  ["a b"]: string
  ["a-b"]: string
  ["1st"]: string
  _ok9: string
end

local record Inner
  name: string
end

local record Looping
  name: string
  self: Inner
end

local record Port
  port: integer
end

local record Nested
  nested: Port
end

local record Tag
  name: string
  count: integer?
end

local record Artist
  name: string
  score: integer?
  area: Inner?
  tags: {Tag}?
  aliases: {string}
  links: {string: string}?
end

local ARTIST <const> = Shape.record_of("Artist")

local function present_or<T>(v: T?, err: string): T
  if v == nil then
    error(err)
  end
  return v
end

--- `value` checked against the spec is refused with `want`.
local function fails<T is Some>(value: any, spec: Shape.Spec<T>, want: string)
  local v, err = Shape.into(value, spec)
  assert(v == nil, "expected a failure: " .. want)
  assert(tostring(err) == want, ("wanted %q, got %q"):format(want, tostring(err)))
end

local function test_a_record_answers_a_copy_of_the_fields_it_names()
  local decoded: {string: any} = { host = "localhost", port = 8080, extra = { 1, 2 } } -- checked: any_use*3
  local s = assert(Shape.into(decoded, SERVER.spec))
  assert(s.host == "localhost" and s.port == 8080 and s.tls == nil)
  assert(assert(Json.encode_any(s)) == '{"host":"localhost","port":8080}', "a field the spec does not name was kept")
  assert(not rawequal(s, decoded), "into answered the table it was given")
  assert(decoded.extra ~= nil, "into wrote to its input") -- checked: map_field
end

local function test_a_mismatch_names_its_path()
  fails({ host = "h", port = "8080" }, SERVER.spec, "$.port: want integer, got string")
  fails({ port = 1 }, SERVER.spec, "$.host: missing")
  fails("text", SERVER.spec, "$: want record, got string")
  local got1, why1 = Json.decode('[{"id": "a"}, {"id": 2}]')
  assert(got1 ~= nil, tostring(why1))
  fails(present_or(got1, tostring(why1)), Shape.list(Shape.record_of("Row").spec),
    "$[1].id: want string, got integer")
  local by_key: {string: {string: boolean}} = { ["a key"] = { id = true } }
  fails(by_key, Shape.map(Shape.record_of("Row").spec), '$["a key"].id: want string, got boolean')
end

local function test_the_first_failure_is_the_same_every_run()
  local spec = Shape.record_of("Pair").spec
  for _ = 1, 10 do
    fails({ c = 1, b = 1 }, spec, "$.a: missing")
  end
end

-- A map's values, and a list's elements, go in key order too: a map
-- reports its least failing key, whichever `next` meets first. Forty
-- keys, built in two orders, leave `next` little chance of meeting
-- the least first in both.
local function test_a_map_reports_its_least_failing_key()
  local spec = Shape.map(Shape.string)
  local forward: mut {string: integer} = {}
  local backward: mut {string: integer} = {}
  for i = 1, 40 do
    forward["k" .. string.format("%02d", i)] = i
  end
  for i = 40, 1, -1 do
    backward["k" .. string.format("%02d", i)] = i
  end
  fails(forward, spec, "$.k01: want string, got integer")
  fails(backward, spec, "$.k01: want string, got integer")
end

local function test_a_list_reports_its_first_miss_in_index_order()
  local spec = Shape.list(Shape.string)
  fails({ [1] = 1, [3] = "c" }, spec, "$[0]: want string, got integer")
  fails({ [1] = "a", [3] = 3 }, spec, "$[1]: missing")
end

local function test_integer_takes_a_whole_float_and_nothing_else()
  local v = assert(Shape.into(8080.0, Shape.integer))
  assert(math.type(v) == "integer" and v == 8080)
  fails(1.5, Shape.integer, "$: want integer, got 1.5")
  fails(2.0 ^ 63, Shape.integer, "$: want integer, got " .. tostring(2.0 ^ 63))
  fails(0 / 0, Shape.integer, "$: want integer, got " .. tostring(0 / 0))
  fails("1", Shape.integer, "$: want integer, got string")
  fails("1", Shape.number, "$: want number, got string")
  local f = assert(Shape.into(1.5, Shape.number))
  assert(f == 1.5)
end

local function test_a_list_is_keyed_from_one()
  local strings = Shape.list(Shape.string)
  local l = assert(Shape.into({ "a", "b" }, strings))
  assert(#l == 2 and l[2] == "b")
  local empty = assert(Shape.into({}, strings)) -- checked: literal_needs_type
  assert(#empty == 0)
  fails({ [1] = "a", [3] = "c" }, strings, "$[1]: missing")
  fails({ [2] = "b" }, strings, "$[0]: missing")
  fails({ x = "a" }, strings, '$: want list, got the string key "x"')
  fails({ [0] = "a" }, strings, "$: want list, got the integer key 0")
  fails({ [1.5] = "a" }, strings, "$: want list, got the float key 1.5") -- checked: float_key
end

-- A list's check returns a JSON array, so an empty one encodes back as `[]`,
-- whether it came from JSON or was built in Lua.
local function test_a_list_answers_a_json_array()
  local integers = Shape.list(Shape.integer)
  local got2, why2 = Json.decode("[]")
  assert(got2 ~= nil, tostring(why2))
  local from_json = assert(Shape.into(present_or(got2, tostring(why2)), integers))
  assert(Json.is_array(from_json))
  assert((assert(Json.encode(from_json))) == "[]")
  local from_lua = assert(Shape.into({}, integers)) -- checked: literal_needs_type
  assert((assert(Json.encode(from_lua))) == "[]")
end

local function test_a_map_or_record_refuses_a_json_array()
  local got3, why3 = Json.decode("[]")
  assert(got3 ~= nil, tostring(why3))
  local empty = present_or(got3, tostring(why3))
  fails(empty, Shape.map(Shape.string), "$: want map, got array")
  fails(empty, Shape.record_of("Loose").spec, "$: want record, got array")
  local got4, why4 = Json.decode('{"a": [1]}')
  assert(got4 ~= nil, tostring(why4))
  fails(present_or(got4, tostring(why4)), Shape.record_of("Pair").spec, "$.a: want string, got array")
end

-- A strict record names the first key it does not know, before the
-- field that key was probably meant to be, and whatever its value.
local function test_a_strict_record_refuses_a_key_it_does_not_name()
  local strict = SERVER:strict()
  local s = assert(Shape.into({ host = "h", port = 1, tls = Json.null }, strict.spec))
  assert(s.host == "h" and s.port == 1 and s.tls == nil)
  fails({ host = "h", prot = 1 }, strict.spec, "$.prot: unknown key")
  fails({ host = "h", port = 1, zz = 1, ["a key"] = 1 }, strict.spec, '$[\"a key\"]: unknown key') -- checked: literal_shape
  fails({ host = "h", port = 1, tlss = Json.null }, strict.spec, "$.tlss: unknown key")
  fails({ host = "h", port = 1, [1] = "x" }, strict.spec, "$: want record, got the integer key 1") -- checked: literal_shape
  local got5, why5 = Json.decode("[]")
  assert(got5 ~= nil, tostring(why5))
  fails(present_or(got5, tostring(why5)), strict.spec, "$: want record, got array")
  -- A record the strict form is made of is made strict whatever it is nested in.
  local record Outer
    server: Server?
  end
  local OUTER <const> = Shape.record_of("Outer"):strict()
  fails({ server = { host = "h", port = 1, extra = true } }, OUTER.spec, "$.server.extra: unknown key")
end

local function test_a_map_refuses_a_key_that_is_not_a_string()
  local m = assert(Shape.into({ a = 1, b = 2.0 }, Shape.map(Shape.integer)))
  assert(m.a == 1 and math.type(m.b) == "integer") -- checked: map_field*2
  fails({ a = 1, [2] = 2 }, Shape.map(Shape.integer), "$: want map, got the integer key 2") -- checked: literal_shape
end

-- [`Json.null`] is a missing value: optional admits it and returns nil,
-- and a required field refuses it by name.
local function test_json_null_is_a_missing_value()
  local text = '{"host": "h", "port": 1, "tls": null}'
  local keep: Json.DecodeOptions = { null_value = Json.null }
  local got6, why6 = Json.decode(text, keep)
  assert(got6 ~= nil, tostring(why6))
  local s = assert(Shape.into(present_or(got6, tostring(why6)), SERVER.spec))
  assert(s.tls == nil)
  local got7, why7 = Json.decode('{"host": null, "port": 1}', keep)
  assert(got7 ~= nil, tostring(why7))
  fails(present_or(got7, tostring(why7)), SERVER.spec, "$.host: missing")
  fails({ host = "h", port = Json.null }, SERVER.spec, "$.port: missing")
  -- An array holds no hole, so a list whose elements may be missing is a map from the indexes that are there.
  local sparse = Shape.sparse_list(Shape.optional(Shape.integer))
  local got8, why8 = Json.decode("[1, null, 3]", keep)
  assert(got8 ~= nil, tostring(why8))
  local l = assert(Shape.into(present_or(got8, tostring(why8)), sparse))
  assert(l[1] == 1 and l[2] == nil and l[3] == 3)
  -- Decoded without a stand-in, the null leaves a hole, which is the
  -- same missing element.
  local got9, why9 = Json.decode("[1, null, 3]")
  assert(got9 ~= nil, tostring(why9))
  local holed = assert(Shape.into(present_or(got9, tostring(why9)), sparse))
  assert(holed[3] == 3)
  local got10, why10 = Json.decode("[1, null, 3]")
  assert(got10 ~= nil, tostring(why10))
  fails(present_or(got10, tostring(why10)), Shape.list(Shape.integer), "$[1]: missing")
  -- A sparse list of optional elements is walked by its keys, never by
  -- counting up to the highest one.
  local far = assert(Shape.into({ [1 << 40] = 7 }, sparse))
  assert(far[1 << 40] == 7)
end

-- A whole number another encoder wrote as a float reads as an integer,
-- and a number too big for one, kept as a Json.Number, is refused by name.
local function test_json_numbers_meet_integer()
  local got11, why11 = Json.decode("8080.0")
  assert(got11 ~= nil, tostring(why11))
  local port = assert(Shape.into(present_or(got11, tostring(why11)), Shape.integer))
  assert(math.type(port) == "integer" and port == 8080)
  local got12, why12 = Json.decode("18446744073709551615", { big_numbers = true })
  assert(got12 ~= nil, tostring(why12))
  local big = present_or(got12, tostring(why12))
  fails(big, Shape.integer, "$: want integer, got big number")
end

-- Decode, check, re-encode: the result holds only what the spec names,
-- so a field the payload grew does not reach the output.
local function test_a_checked_payload_re_encodes_without_its_extras()
  local text = '{"port": 8080, "host": "h", "debug": {"x": 1}}'
  local got13, why13 = Json.decode(text)
  assert(got13 ~= nil, tostring(why13))
  local s = assert(Shape.into(present_or(got13, tostring(why13)), SERVER.spec))
  assert((assert(Json.encode_any(s))) == '{"host":"h","port":8080}')
end

local function test_one_of_admits_only_its_values()
  local level = Shape.one_of("debug", "info")
  local v = assert(Shape.into("info", level))
  assert(v == "info")
  fails("warn", level, '$: want one of "debug", "info", got "warn"')
  fails({}, level, '$: want one of "debug", "info", got table') -- checked: literal_needs_type
  local raised, _ = pcall(function(): Shape.Spec<string> return Shape.one_of() end)
  assert(not raised)
end

local function test_any_passes_the_value_through()
  local t = {} -- checked: literal_needs_type
  local v, err = Shape.into({ any = t }, Shape.record_of("Tagged").spec)
  assert(v ~= nil, err)
  -- a field of `any` may be missing, as `any` holds nil
  local missing, why = Shape.into({}, Shape.record_of("Tagged").spec) -- checked: literal_needs_type
  assert(missing ~= nil, why)
  local fits, anything = Shape.any.check(t)
  assert(fits and rawequal(anything, t))
  local given, miss = Shape.any.check(nil)
  assert(not given and miss.message == "missing")
end

local function test_a_failure_names_its_path_from_the_root()
  local spec = Shape.record_of("Doc").spec
  local function fails_on(text: string, want: string)
    local got14, why14 = Json.decode(text)
    assert(got14 ~= nil, tostring(why14))
    fails(present_or(got14, tostring(why14)), spec, want)
  end
  local function items(fourth: string): string
    return '{"by_id": {}, "items": [' ..
      '{"name": "a", "tags": []}, {"name": "b", "tags": []}, {"name": "c", "tags": []}, ' .. fourth .. ']}'
  end
  local got15, why15 = Json.decode(items('{"name": "d", "tags": []}'))
  assert(got15 ~= nil, tostring(why15))
  local good, good_err = Shape.into(present_or(got15, tostring(why15)), spec)
  assert(good ~= nil, good_err)
  fails_on(items('{"name": 4, "tags": []}'), "$.items[3].name: want string, got integer")
  fails_on(items('{"tags": []}'), "$.items[3].name: missing")
  fails_on(items('{"name": null, "tags": []}'), "$.items[3].name: missing")
  fails_on(items('{"name": "d", "tags": ["x", true]}'), "$.items[3].tags[1]: want string, got boolean")
  fails_on('{"items": [], "by_id": {"7": [1, "x"]}}', '$.by_id["7"][1]: want integer, got string')
  fails_on('"text"', "$: want record, got string")
  fails_on("[]", "$: want record, got array")
  fails(nil, spec, "$: missing")
end

-- [`Json.null`] is missing for every kind a field can have, an enum and a record among them.
local function test_json_null_is_missing_for_a_required_enum_or_record()
  local keep: Json.DecodeOptions = { null_value = Json.null }
  local cfg = Shape.record_of("Cfg").spec
  local got16, why16 = Json.decode('{"host": "h", "port": 1, "level": null}', keep)
  assert(got16 ~= nil, tostring(why16))
  fails(present_or(got16, tostring(why16)), cfg, "$.level: missing")
  local looping = Shape.record_of("Looping").spec
  local got17, why17 = Json.decode('{"name": "n", "self": null}', keep)
  assert(got17 ~= nil, tostring(why17))
  fails(present_or(got17, tostring(why17)), looping, "$.self: missing")
  local got18, why18 = Json.decode('null', keep)
  assert(got18 ~= nil, tostring(why18))
  fails(present_or(got18, tostring(why18)), looping, "$: missing")
  fails(Json.null, Shape.one_of("a", "b"), "$: missing")
end

local function test_a_key_that_is_not_an_identifier_is_quoted_in_the_path()
  local spec = Shape.record_of("Odd").spec
  local nothing: {string: any} = {}
  local _, first = Shape.into(nothing, spec)
  assert(tostring(first) == '$["1st"]: missing', first)
  local function bad(key: string, want: string)
    local text = '{"1st": "x", "_ok9": "x", "a b": "x", "a-b": "x"}'
    local escaped = key:gsub("%p", "%%%0")
    local got19, why19 = Json.decode((text:gsub('"' .. escaped .. '": "x"', '"' .. key .. '": 1')))
    assert(got19 ~= nil, tostring(why19))
    fails(present_or(got19, tostring(why19)), spec, want)
  end
  bad("a b", '$["a b"]: want string, got integer')
  bad("a-b", '$["a-b"]: want string, got integer')
  bad("1st", '$["1st"]: want string, got integer')
  bad("_ok9", "$._ok9: want string, got integer")
end

local function test_a_cyclic_value_is_walked_as_deep_as_the_spec()
  local t: mut {string: any} = { name = "loop" } -- checked: any_use
  Untyped.put(t, "self", t)
  local v, err = Shape.into(t, Shape.record_of("Looping").spec)
  assert(v ~= nil, err)
  assert(assert(Json.encode_any(v)) == '{"name":"loop","self":{"name":"loop"}}')
end

--- `v` as untrusted data: a value reaches `any` as an argument to a parameter declared `any`.
local function untyped(v: any): any
  return v
end

local function test_into_answers_only_the_first_of_several_failures()
  local spec = Shape.record_of("Cfg").spec
  local value: mut {string: any} = {
    port = "8080", level = "warn", -- checked: any_use*2
    rows = untyped({ { id = 1 }, { id = "b" }, { id = true } }),
    tags = untyped({ b = 1, a = "x", c = true }),
  }
  fails(value, spec, "$.host: missing")
  Untyped.put(value, "host", "h")
  fails(value, spec, '$.level: want one of "debug", "info", got "warn"')
  Untyped.put(value, "level", "info")
  fails(value, spec, "$.port: want integer, got string")
  Untyped.put(value, "port", 8080)
  fails(value, spec, "$.rows[0].id: want string, got integer")
  Untyped.put(value, "rows", { { id = "a" } })
  fails(value, spec, "$.tags.a: want boolean, got string")
end

-- A key a list, map or record refuses fails it where it stands, whatever
-- its values, and the least such key in an order no address decides is
-- the one named.
local function test_a_refused_key_is_named_before_any_value_is_looked_at()
  local bad: {any: any} = { a = 1, [{}] = true, [print] = true, [true] = 1, [10] = 1, [2] = 1, [1.5] = 1 } -- declared: key_type
  fails(bad, Shape.map(Shape.string), "$: want map, got the float key 1.5")
  fails({ a = 1, [10] = 1, [2] = 1 }, Shape.map(Shape.string), "$: want map, got the integer key 2") -- checked: literal_shape
  local scalar_and_function: {any: any} = { [true] = 1, [print] = 1, a = 1 } -- declared: key_type
  fails(scalar_and_function, Shape.map(Shape.string), "$: want map, got the boolean key true")
  local function_only: {any: any} = { [print] = 1, a = 1 } -- declared: key_type
  fails(function_only, Shape.map(Shape.string), "$: want map, got a function key")
  fails({ [{}] = 1 }, Shape.map(Shape.string), "$: want map, got a table key") -- checked: literal_needs_type
  fails({ "a", x = 1, [0] = 2 }, Shape.list(Shape.integer), "$: want list, got the integer key 0") -- checked: literal_shape
  fails({ "a", x = 1 }, Shape.list(Shape.integer), '$: want list, got the string key "x"') -- checked: literal_shape
  local strict = Shape.record_of("Pair"):strict()
  local got20, why20 = Json.decode('{"prot": 1, "hots": "h", "a": "x", "b": "x", "c": "x"}')
  assert(got20 ~= nil, tostring(why20))
  fails(present_or(got20, tostring(why20)), strict.spec, "$.hots: unknown key")
  fails({ prot = 1, [2] = true, [1] = true }, strict.spec, "$: want record, got the integer key 1") -- checked: literal_shape
  fails({ nested = { prot = 1, a = 2 } }, Shape.record_of("Nested"):strict().spec, "$.nested.a: unknown key")
end

-- A dense list stays an ordinary array: shrinking it shortens what it
-- encodes as, and a key added past its end is refused, as for any array
-- with a hole. A sparse list writes null where it has a hole.
local function test_a_dense_list_stays_a_plain_array_and_a_sparse_list_writes_null()
  -- A chunk of Lua, because the checker would not let a test change what [`Shape.into`] returns.
  local chunk = assert(load([[
    local Json, Shape = ...
    local r = assert(Shape.into({ 1, 2, 3 }, Shape.list(Shape.integer)))
    r[#r] = nil
    local shrunk = Json.encode_any(r)
    r[5] = 5
    local grown, why = Json.encode_any(r)
    local holed = assert(Shape.into({ [1] = 1, [3] = 3 }, Shape.sparse_list(Shape.optional(Shape.integer))))
    return shrunk, grown, why, Json.encode_any(holed)
  ]]))
  local shrunk, grown, why, holed: any, any, any, any = chunk(Json, Shape)
  assert(shrunk == "[1,2]", "the last element is gone, not written as null")
  assert(grown == nil and tostring(why) == "json: cannot encode an array with a hole (index 3 is nil)", why)
  assert(holed == "[1,null,3]")
end

-- A hole is a missing element however the table came by it: a marked
-- array that dropped a null, an unmarked table with a gap, and a table
-- whose length is a border short of its highest index.
local function test_a_hole_is_a_missing_element_in_every_table_that_has_one()
  local optional = Shape.sparse_list(Shape.optional(Shape.integer))
  local required = Shape.list(Shape.integer)
  local got21, why21 = Json.decode("[1, null, null, 4, null]")
  assert(got21 ~= nil, tostring(why21))
  local decoded = present_or(got21, tostring(why21))
  local l = assert(Shape.into(decoded, optional))
  assert(l[1] == 1 and l[2] == nil and l[4] == 4)
  fails(decoded, required, "$[1]: missing")
  -- Keys 1, 3 and 5, with 3 a border of the table.
  local gappy: mut {any: any} = { 1, 2, 3 } -- declared: key_type
  gappy[2] = nil
  gappy[5] = 5
  fails(gappy, required, "$[1]: missing")
  local g = assert(Shape.into(gappy, optional))
  assert(g[1] == 1 and g[3] == 3 and g[5] == 5)
  -- A marked array with one far index is walked by its keys.
  local far = assert(Shape.into(Json.array({ [1 << 40] = 7 } as {any}), optional)) -- checked: cast_refused
  assert(far[1 << 40] == 7)
  fails(Json.array({ [1 << 40] = 7 } as {any}), required, "$[0]: missing") -- checked: cast_refused
end

-- A marked array holding a key that is no positive index is refused as
-- an unmarked table is, and nothing it holds is dropped silently.
local function test_a_marked_array_with_a_stray_key_is_refused()
  local optional = Shape.sparse_list(Shape.optional(Shape.integer))
  local function marked(key: any): {any: any} -- declared: key_type
    local t: mut {any: any} = Json.array({ 1 }) as {any: any} -- declared: key_type*2 -- checked: cast_refused
    t[key] = 2
    return t
  end
  fails(marked("x"), optional, '$: want list, got the string key "x"')
  fails(marked(0), optional, "$: want list, got the integer key 0")
  fails(marked(-3), optional, "$: want list, got the integer key -3")
  fails(marked(1.5), optional, "$: want list, got the float key 1.5")
  fails(marked(true), optional, "$: want list, got the boolean key true")
end

local function test_decode_into_answers_a_record_from_text()
  local s = assert(Shape.decode_into('{"host": "h", "port": 80, "extra": 1}', SERVER.spec))
  assert(s.host == "h" and s.port == 80 and s.tls == nil)
end

local function test_decode_into_names_a_decode_error_as_json_does()
  local text = '{"host": '
  local _, want = Json.decode(text)
  local s, err = Shape.decode_into(text, SERVER.spec)
  assert(s == nil and tostring(err) == tostring(want), tostring(err))
end

local function test_decode_into_names_the_path_of_a_shape_failure()
  local s, err = Shape.decode_into('{"host": "h", "port": "x"}', SERVER.spec)
  assert(s == nil)
  assert(tostring(err) == "$.port: want integer, got string", err)
end

local function test_decode_into_forwards_the_decode_options()
  local text = "{host: 'h', /* why */ port: 1,}"
  local plain, err = Shape.decode_into(text, SERVER.spec)
  assert(plain == nil and tostring(err):find("line 1", 1, true) ~= nil, tostring(err))
  local s = assert(Shape.decode_into(text, SERVER.spec, { json5 = true }))
  assert(s.host == "h" and s.port == 1)
  -- null_value cannot tell: `into` treats the sentinel as missing too.
  local list = Shape.list(Shape.list(Shape.integer))
  local deep, derr = Shape.decode_into("[[1]]", list, { max_depth = 1 })
  assert(deep == nil and derr.message:sub(1, 1) ~= "$", tostring(derr))
  local ok = assert(Shape.decode_into("[[1]]", list, { max_depth = 2 }))
  assert(assert(ok[1])[1] == 1)
end

local function test_decode_into_null_text_is_nothing_to_check()
  local s, err = Shape.decode_into("null", SERVER.spec)
  assert(s == nil and tostring(err) == "$: missing", err)
  -- An optional shape takes it, and its `check` says so: `into` answers nil for a failure alone, and refuses the
  -- shape when it is compiled (lang/check_generics_test.tl).
  local fits, found = Shape.optional(SERVER.spec).check(Json.null)
  assert(fits and found == nil)
end

-- What the types refuse: a list whose elements may be missing is no array, and a spec says the type of its result.
local function test_a_list_of_optional_elements_is_a_map_in_the_type()
  local slots = assert(Shape.into({ 1, 2 }, Shape.sparse_list(Shape.optional(Shape.integer))))
  local first: integer? = slots[1]
  assert(first == 1)
end

-- `any?` is `any` to the checker, so the type cannot tell a list of elements that may be missing from one that may not:
-- the list fails where an element is missing, whatever its element spec returns for it.
local function test_a_list_whose_element_may_be_missing_fails_even_where_the_type_cannot_say()
  local got22, why22 = Json.decode("[1, null, 3]")
  assert(got22 ~= nil, tostring(why22))
  fails(present_or(got22, tostring(why22)), Shape.list(Shape.optional(Shape.any)), "$[1]: missing")
  fails({ [1] = 1, [3] = 3 }, Shape.list(Shape.optional(Shape.any)), "$[1]: missing")
end

-- `record_of` is completed by the build only where it is written `Shape.record_of("Name")`. A call written another way
-- gets no check, and raises when it runs; one that passes a check of its own passes a function the checker types
-- (lang/check_generics_test.tl), so no route names a `T` the check does not return.
local function test_a_record_of_the_build_did_not_complete_raises_by_every_route()
  local alias = Shape
  local by_alias, why = pcall(function() local _: Shape.Typed<Row> = alias.record_of("Row") end) -- record_of: unresolved on purpose
  assert(not by_alias and tostring(why):find("was not resolved", 1, true) ~= nil, tostring(why))
  local inline, inline_why = pcall(function()
    local _: Shape.Typed<Row> = require("cosmic.shape").record_of("Row") -- record_of: unresolved on purpose
  end)
  assert(not inline and tostring(inline_why):find("was not resolved", 1, true) ~= nil, tostring(inline_why))
  local indexed, indexed_why = pcall(function()
    local _: Shape.Typed<Row> = Shape["record_of"]("Row") -- record_of: unresolved on purpose
  end)
  assert(not indexed and tostring(indexed_why):find("was not resolved", 1, true) ~= nil, tostring(indexed_why))
end

-- A `Spec<T>` is a check, and one written by hand is a function the checker types: it returns a `T` or it does not
-- compile (lang/check_generics_test.tl). So it composes as any other does, by its check; it only has no fields to
-- describe, which a strict record needs.
local function test_a_spec_written_by_hand_composes_by_its_check()
  local text: Shape.Spec<string> = {
    check = function(value: any): (true, string) | (false, Shape.Miss)
      if value is string then return true, value end
      return false, { code = "type", message = "a string, by hand", steps = {} }
    end,
  }
  assert(Shape.into("x", text) == "x")
  local _, why = Shape.into(5, text)
  assert(tostring(why) == "$: a string, by hand", why)
  local _, trouble = Shape.decode_into("5", text)
  assert(tostring(trouble) == "$: a string, by hand", trouble)
  local list = assert(Shape.into({ "a", "b" }, Shape.list(text)))
  assert(#list == 2 and list[2] == "b")
  local got23, why23 = Json.decode("[\"a\", 2]")
  assert(got23 ~= nil, tostring(why23))
  fails(present_or(got23, tostring(why23)), Shape.list(text), "$[1]: a string, by hand")
  fails({ k = 1 }, Shape.map(text), "$.k: a string, by hand")
  local fits, none = Shape.optional(text).check(Json.null)
  assert(fits and none == nil)
  fails({ [1] = "a", [3] = "c" }, Shape.list(text), "$[1]: missing")
  -- a record written by hand is checked by a check written by hand, whatever it is named
  local honest: Shape.Spec<Server> = {
    check = function(_value: any): (true, Server) | (false, Shape.Miss)
      return false, { code = "type", message = "no server is a Server here", steps = {} }
    end,
  }
  local forged: Shape.Typed<Server> = {
    name = "Server", spec = honest, make = function(_mode: Shape.Mode): Shape.Spec<Server>
      return honest
    end,
    node = { kind = "record", optional = false }, into = SERVER.into, decode_into = SERVER.decode_into,
    strict = SERVER.strict, lenient = SERVER.lenient,
  }
  local _, said = forged:into({ host = "h" })
  assert(tostring(said) == "Server: $: no server is a Server here", said)
  -- the specs the module makes are composed, strict ones included, and `strict` returns the same spec each time
  assert(SERVER:strict() == SERVER:strict() and SERVER:strict():strict() == SERVER:strict())
end

--- A miss names the value by steps, for a caller that spells its place another way, and what is wrong by a code.
local function test_a_miss_holds_its_code_and_its_steps()
  local spec = Shape.map(Shape.list(SERVER:strict().spec))
  local function missed(value: any): string
    local fits, found = spec.check(value)
    if fits then return "fits" end
    return found.code .. " " .. assert(Json.pointer(found.steps)) .. " " .. found.message
  end
  assert(missed(nil) == "required  missing")
  assert(missed({ ["a/b"] = { { host = "h", port = 1 }, { host = 5 } } }) == "type /a~1b/1/host want string, got integer")
  assert(missed({ k = { { host = "h", port = 1 }, { port = 1 } } }) == "required /k/1/host missing")
  assert(missed({ k = { [2] = { host = "h" } } }) == "required /k/0 missing")
  assert(missed({ k = { { host = "h", port = 1, prot = 1 } } }) == "unknown /k/0/prot unknown key")
  assert(missed({ k = { { host = "h", port = "1" } } }) == "integer /k/0/port want integer, got string")
  -- A spec written by hand may answer the same miss each time.
  local no: Shape.Miss = { code = "type", message = "no", steps = {} }
  local never: Shape.Spec<string> = {
    check = function(_value: any): (true, string) | (false, Shape.Miss) return false, no end,
  }
  for _ = 1, 2 do
    local _, why = Shape.into({ k = { "x" } }, Shape.map(Shape.list(never)))
    assert(tostring(why) == "$.k[0]: no", why)
  end
  local fits, none = Shape.optional(spec).check(nil)
  assert(fits and none == nil, "an optional spec reads a missing value as nothing")
end

local function test_a_lenient_record_passes_over_what_does_not_fit()
  local decoded, decode_why = Json.decode('{"name": "Jeff Mills", "score": "high", "area": "Detroit", ' ..
      '"tags": [{"name": "techno", "count": 9}, "house", {"count": 2}, {"name": "ambient", "count": 1.5}], ' ..
      '"aliases": ["The Wizard", 7, "Millsart"], "links": {"ra": "https://ra.co/dj/jeffmills", "x": false}, ' ..
      '"grown": true}')
  local untidy = present_or(decoded, tostring(decode_why))
  -- The plain record refuses it at the first field that does not fit.
  local _, why = ARTIST:into(untidy)
  assert(tostring(why) == "Artist: $.aliases[1]: want string, got integer", why)
  local a = assert(ARTIST:lenient():into(untidy))
  assert(a.name == "Jeff Mills" and a.score == nil and a.area == nil)
  -- An element that does not fit is dropped, one of a record whose required field does not fit too, and an optional
  -- field of a kept element that does not fit reads as nil.
  local tags = present_or(a.tags, "tags")
  assert(#tags == 2 and tags[1].name == "techno" and tags[1].count == 9, #tags)
  assert(tags[2].name == "ambient" and tags[2].count == nil)
  assert(#a.aliases == 2 and a.aliases[1] == "The Wizard" and a.aliases[2] == "Millsart")
  local links = present_or(a.links, "links")
  assert(links["ra"] == "https://ra.co/dj/jeffmills" and links["x"] == nil)
  -- What is kept is still a JSON array.
  local kept, _ = Json.encode(a.aliases)
  assert(Json.is_array(a.aliases) and kept == '["The Wizard","Millsart"]')
end

local function test_a_lenient_record_still_fails_on_a_required_field()
  local lenient = ARTIST:lenient()
  local _, missing = lenient:into({ aliases = Json.array() })
  assert(tostring(missing) == "Artist: $.name: missing", missing)
  local _, wrong = lenient:into({ name = 3, aliases = Json.array() })
  assert(tostring(wrong) == "Artist: $.name: want string, got integer", wrong)
  -- A required list that is no list at all fails: only what is in it is passed over.
  local _, flat = lenient:into({ name = "n", aliases = "a" })
  assert(tostring(flat) == "Artist: $.aliases: want list, got string", flat)
  local _, none = lenient:into("text")
  assert(tostring(none) == "Artist: $: want record, got string", none)
  -- An empty list stays one.
  local decoded, decode_why = Json.decode('{"name": "n", "aliases": [7]}')
  local empty = assert(lenient:into(present_or(decoded, tostring(decode_why))))
  local text, _ = Json.encode(empty.aliases)
  assert(#empty.aliases == 0 and text == "[]")
end

local function test_lenient_is_kept_and_is_not_strict_too()
  assert(ARTIST:lenient() == ARTIST:lenient() and ARTIST:lenient():lenient() == ARTIST:lenient())
  local ok, why = pcall(function(): Shape.Typed<Artist> return ARTIST:lenient():strict() end)
  assert(not ok and tostring(why):find("Artist is lenient", 1, true) ~= nil, tostring(why))
  local ok2, why2 = pcall(function(): Shape.Typed<Artist> return ARTIST:strict():lenient() end)
  assert(not ok2 and tostring(why2):find("Artist is strict", 1, true) ~= nil, tostring(why2))
  -- The lenient record describes the same fields, so what reads its node reads the same record.
  assert(ARTIST:lenient().node == ARTIST.node)
end

local record Dot
  dot: integer
end

local record Span
  span: integer
end

local record Faulty
  either: Dot | Span
  rows: {integer}
end

local FAULTY <const> = Shape.record_of("Faulty")

--- What `misses` finds in `value`, each as its path and code.
local function misses_of<T is Some>(value: any, typed: Shape.Typed<T>): string
  local out: mut {string} = {}
  for _, miss in ipairs(typed.spec.misses!(value)) do
    local parts: mut {string} = {}
    for _, step in ipairs(miss.steps) do
      parts[#parts + 1] = tostring(step)
    end
    out[#out + 1] = table.concat(parts, ".") .. ":" .. miss.code
  end
  return table.concat(out, " ")
end

local function test_misses_finds_each_value_that_does_not_fit()
  local both = { dot = 1, span = 2 }
  local got = misses_of({ either = both, rows = { [1] = 1, [4] = "x", [5] = Json.null } }, FAULTY)
  assert(got == "either:type rows.2:required rows.4:integer rows.5:required", got)
  local odd: {integer: integer} = { [7] = 2 }
  got = misses_of(odd, FAULTY)
  assert(got == "either:required rows:required", got)
  got = misses_of({ either = { dot = "x", far = 1 }, rows = Json.array(), more = 1, less = 2 }, FAULTY:strict())
  assert(got == "less:unknown more:unknown either.far:unknown either.dot:integer", got)
  got = misses_of(odd, FAULTY:strict())
  assert(got == ":type", got)
  assert(misses_of({ either = { dot = 1 }, rows = { 1 } }, FAULTY) == "")
end

local function test_a_list_is_read_whatever_order_its_keys_were_set_in()
  local ints = Shape.list(Shape.integer)
  local back: mut {integer: integer | string} = {}
  for i = 40, 1, -1 do
    back[i] = i
  end
  local out = Shape.into(back, ints)!
  assert(#out == 40 and out[1] == 1 and out[40] == 40 and Json.is_array(out))
  back[17] = "x"
  local _, wrong = Shape.into(back, ints)
  assert(tostring(wrong) == "$[16]: want integer, got string", wrong)
  back[17] = nil
  local _, hole = Shape.into(back, ints)
  assert(tostring(hole) == "$[16]: missing", hole)
end

local function test_a_map_reports_its_first_miss_in_byte_order()
  local ints = Shape.map(Shape.integer)
  local many: mut {string: integer | string} = {}
  for i = 99, 10, -1 do
    many["k" .. tostring(i)] = i
    if i % 7 == 0 then many["k" .. tostring(i)] = "x" end
  end
  local _, wrong = Shape.into(many, ints)
  assert(tostring(wrong) == "$.k14: want integer, got string", wrong)
  -- Of many values that do not fit, few are checked: each miss costs its message.
  local calls = 0
  local counted: Shape.Spec<integer> = {
    check = function(value: any): (true, integer) | (false, Shape.Miss)
      calls = calls + 1
      return Shape.integer.check(value)
    end,
  }
  local bad: mut {string: string} = {}
  for i = 1000, 1999 do
    bad["k" .. tostring(i)] = "x"
  end
  local _, first = Shape.into(bad, Shape.map(counted))
  assert(tostring(first) == "$.k1000: want integer, got string", first)
  assert(calls < 200, calls)
end

-- Benches of 10000 lines of JSON, some 1.8 MB: the text decoded, and the values it holds checked and copied by a spec.

local ARTISTS <const> = Shape.list(ARTIST.spec)

local function artist_lines(): string
  local lines: mut {string} = {}
  for i = 1, 10000 do
    lines[i] = ('{"name":"Artist %d","score":%d,"area":{"name":"Berlin"},"tags":[{"name":"rock","count":%d},{"name":"live"}],' ..
      '"aliases":["a%d","b"],"links":{"home":"https://example.com/%d"}}'):format(i, i % 100, i % 7, i, i)
  end
  return table.concat(lines, "\n")
end

local function bench_decode_10000_lines(b: Bench.B)
  local text = artist_lines()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Json.decode_lines(text)!
  end
end

local function bench_into_10000_decoded_lines(b: Bench.B)
  local text = artist_lines()
  local decoded = Json.decode_lines(text)!
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Shape.into(decoded, ARTISTS)!
  end
end
