--- Proves cosmic.json reads exactly RFC 8259 JSON, says where text
--- stopped being JSON, keeps integers and floats apart and exact, and
--- refuses to encode what JSON cannot say rather than writing something
--- else.

local Array = require("cosmic.array")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Number = require("cosmic.number")
local Test = require("cosmic.test")
local Bench = require("cosmic.bench")
local JsonFixture = require("internal.build.json_fixture")

-- TODO: once a test can build a value its type refuses without a cast, the casts left here go: a marked array with a string key, an array with an element at 1 << 40, `max_depth = 1.5`, a map holding `print`, and [`Json.null`] indexed as a table (json_path_test.tl keeps one: the step 1.5 in Json.Steps).

--- The value of a value-and-reason pair, which is there: `assert` takes no optional that may hold `false`, which it would
--- raise for as for nil.
local function known_value(value: Json.Value?, why?: string): Json.Value
  assert(value ~= nil, why)
  return value
end

--- The bits of a double, in hex, and the shortest text RFC 8785 writes it as.
local record Sample
  hex: string
  canonical: string
end

local decoded = JsonFixture.decoded

local function encoded(value: any, opts?: Json.EncodeOptions): string
  local text, err = Json.encode_any(value, opts)
  assert(text ~= nil and err == nil, "encode failed: " .. tostring(err))
  return text
end

--- The message decode fails on `text` with; the test fails if it does not.
local function decode_failure(text: string, opts?: Json.DecodeOptions): string
  local value, err = Json.decode(text, opts)
  assert(value == nil and tostring(err) ~= "", "expected " .. string.format("%q", text) .. " to fail, with a reason")
  return tostring(err)
end

local function encode_failure(value: any, opts?: Json.EncodeOptions): string
  local text, err = Json.encode_any(value, opts)
  assert(text == nil and tostring(err) ~= "", "expected encode to fail, with a reason, got " .. tostring(text))
  return tostring(err)
end

--- Whether two decoded values are the same value: same types, same
--- numbers down to integer or float, same keys.
local function same(a: any, b: any): boolean
  if type(a) ~= type(b) then return false end
  if type(a) == "number" then
    return math.type(a) == math.type(b) and a == b
  end
  if type(a) ~= "table" or a == b then return a == b end
  if Json.is_array(a) ~= Json.is_array(b) then return false end
  local xs, _ = Json.to_array(a)
  local ys, _ = Json.to_array(b)
  if xs ~= nil and ys ~= nil then
    for i = 1, math.max(#xs, #ys) do
      if not same(xs[i], ys[i]) then return false end
    end
    return true
  end
  local xo, _ = Json.to_object(a)
  local yo, _ = Json.to_object(b)
  if xo == nil or yo == nil then return false end
  for k, x in pairs(xo) do
    if not same(x, yo[k]) then return false end
  end
  for k in pairs(yo) do
    if xo[k] == nil then return false end
  end
  return true
end

local function test_encode_writes_a_literal_value_as_encode_any_does()
  local text = assert(Json.encode({ first = "x", second = "y" }))
  assert(text == assert(Json.encode_any({ first = "x", second = "y" })), text)
  assert(assert(Json.encode({ "a", "b" })) == '["a","b"]')
  assert(assert(Json.encode_any(nil)) == "null")
end

local function test_decode_object()
  local v = assert(Json.decode_object('{"a": 1, "b": "hello", "c": [true, false]}'))
  assert(v["a"] == 1 and v["b"] == "hello", "members decode by key")
  local c = assert(Json.to_array(v["c"]))
  assert(c[1] == true and c[2] == false and #c == 2, "a nested array decodes")
  assert(not Json.is_array(v), "an object carries no array mark")
  assert(Json.is_array(v["c"]), "an array carries the array mark")
end

local function test_decode_only_builds_the_selected_values()
  local text = '{"id": 7, "text": "long", "user": {"name": "ann", "bio": "b", "tags": [1, 2]}, "n": null}'
  local v = assert(Json.decode_object(text, { only = { { "user", "name" }, { "id" }, { "missing", "x" }, { "text", "x" } } }))
  assert(v["id"] == 7, "a top-level member is kept")
  local user = assert(Json.to_object(v["user"]))
  assert(user["name"] == "ann" and user["bio"] == nil and user["tags"] == nil, "only the named member of user is kept")
  assert(v["text"] == nil and v["missing"] == nil, "a step into a string, or past a missing key, keeps nothing")
  local whole = assert(Json.decode_object(text, { only = { { "user" }, { "user", "name" } } }))
  local all_of_user = assert(Json.to_object(whole["user"]))
  assert(all_of_user["bio"] == "b", "a path that ends at user keeps all of user, whatever a longer path says")
  local kept_null = assert(Json.decode_object(text, { only = { { "n" } }, null_value = Json.null }))
  assert(rawequal(kept_null["n"], Json.null), "a selected null is the stand-in when one is given")
  local everything = assert(Json.decode_object(text, { only = { {} } }))
  assert(everything["text"] == "long", "an empty path keeps the whole document")
  assert(decoded("42", { only = { { "a" } } }) == 42, "a text that is no container is the value whole")
  local near = assert(Json.decode_object('{"ab": 1, "a": 2, "abc": 3}', { only = { { "a" } } }))
  assert(near["a"] == 2 and near["ab"] == nil and near["abc"] == nil, "a key is matched whole, not by its prefix")
  local five = assert(Json.decode_object("{a: 1, b: 'x', // c\n}", { json5 = true, only = { { "b" } } }))
  assert(five["b"] == "x" and five["a"] == nil, "JSON5 text is selected from as it is read")
  local none = assert(Json.decode_object('{"a": 1}', { only = {} }))
  assert(next(none) == nil, "no path selects nothing")
end

--- A member's name reaches a failure with nothing a terminal acts on, the same from the core's pointer as from
--- [`Json.quote`], which the messages written in Teal use.
local function test_a_failures_pointer_escapes_terminal_controls()
  for code = 0x80, 0x206f do
    if code < 0x100 or (code >= 0x600 and code < 0x640) or code >= 0x2000 then
      local name = "a" .. utf8.char(code) .. "2J"
      local got, why = Json.decode('{"' .. name .. '": 1, "' .. name .. '": 2}')
      assert(got == nil, "a duplicate key decoded")
      local said = tostring(why)
      assert(said:find("(pointer " .. Json.quote("/" .. name) .. ")", 1, true) ~= nil, ("U+%04X: %s"):format(code, said))
    end
  end
  local _, why = Json.decode('{"\u{9b}2J": 1, "\u{9b}2J": 2}')
  assert(tostring(why):find("\u{9b}", 1, true) == nil, tostring(why))
end

local function test_decode_only_keeps_array_positions()
  local v = assert(Json.decode_object('{"xs": [10, 20, {"a": 1, "b": 2}]}', { only = { { "xs", 2 }, { "xs", 3, "b" }, { "xs", 9 } } }))
  assert(Json.is_array(v["xs"]), "a selected array is still marked an array")
  local first, _ = Json.get(v, { "xs", 1 })
  local second, _ = Json.get(v, { "xs", 2 })
  local b, _ = Json.get(v, { "xs", 3, "b" })
  local a, _ = Json.get(v, { "xs", 3, "a" })
  assert(first == nil and second == 20, "an element keeps its position")
  assert(b == 2 and a == nil, "a path goes on into an element")
  assert(assert(Json.encode(v)) == '{"xs":[null,20,{"b":2}]}', "the holes encode as null")
end

local function test_decode_only_refuses_what_decode_refuses()
  local _, why = Json.decode('{"a": 1, "b": {"c": 1, "c": 2}}', { only = { { "a" } } })
  assert(tostring(why):find("duplicate key", 1, true) ~= nil, why)
  local _, deep = Json.decode('{"a": 1, "b": [[[1]]]}', { only = { { "a" } }, max_depth = 3 })
  assert(deep ~= nil, "a text nested past max_depth is refused outside the selection too")
  local last = assert(Json.decode_object('{"a": 1, "a": 2}', { only = { { "a" } }, duplicate_keys = true }))
  assert(last["a"] == 2, "with duplicate_keys, the last of a key twice is selected, as decode keeps it")
  local _, from_end = Json.decode("[1]", { only = { { -1 } } })
  assert(tostring(from_end):find("from the end", 1, true) ~= nil, from_end)
  local _, after_empty = Json.decode("[1]", { only = { {}, { -1 } } })
  assert(after_empty ~= nil, "every path is checked, after an empty one too")
  local ok, checked = Json.check("[1]", { only = { { -1 } } })
  assert(not ok and tostring(checked):find("from the end", 1, true) ~= nil, "check refuses a selection decode refuses")
  local _, zero = Json.decode("[1]", { only = { { "a", 0 } } })
  assert(tostring(zero):find("path 1: step 2 is 0", 1, true) ~= nil, zero)
end

local function test_decode_lines_takes_only()
  local rows = assert(Json.decode_lines('{"a": 1, "b": 2}\n{"a": 3, "b": 4}\n', { only = { { "b" } } }))
  local second = assert(Json.to_object(rows[2]))
  assert(second["b"] == 4 and second["a"] == nil, "only applies to each line")
end

local function test_decode_scalars()
  assert(decoded("42") == 42, "a number")
  assert(decoded('"s"') == "s", "a string")
  assert(decoded("true") == true and decoded("false") == false, "the booleans")
  local value, err = Json.decode("null")
  assert(rawequal(value, Json.null) and err == nil, "null alone is Json.null")
  local with_opts, _ = Json.decode("false", { json5 = true })
  assert(with_opts == false, "false is false under options too, not Json.null")
  local member, _ = Json.get(decoded('{"on": false}'), { "on" })
  assert(member == false, "a member that is false is got as false")
  assert(decoded(" \t\r\n[] \n") ~= nil, "whitespace around a value is allowed")
end

local function test_decode_object_and_array_check_the_shape()
  local obj, err = Json.decode_object('{"a": 1}')
  assert(obj ~= nil and obj.a == 1 and err == nil, "an object is an object") -- checked: map_field
  local empty, _ = Json.decode_object("{}")
  assert(empty ~= nil and next(empty) == nil, "{} is an empty object")
  local list, _ = Json.decode_array('[1, "two"]')
  assert(list ~= nil and list[2] == "two", "an array is an array")
  for text, kind in pairs({ ["[1]"] = "array", ["[]"] = "array", ["42"] = "number",
      ['"s"'] = "string", ["true"] = "boolean", ["null"] = "null" }) do
    local none, why = Json.decode_object(text)
    assert(none == nil and tostring(why) == "json: expected a JSON object, got " .. kind, why)
  end
  for text, kind in pairs({ ['{"a": 1}'] = "object", ["{}"] = "object", ["1.5"] = "number",
      ["null"] = "null" }) do
    local none, why = Json.decode_array(text)
    assert(none == nil and tostring(why) == "json: expected a JSON array, got " .. kind, why)
  end
  local _, sentinel_why = Json.decode_object("null", { null_value = Json.null })
  assert(tostring(sentinel_why) == "json: expected a JSON object, got null", sentinel_why)
  local _, invalid = Json.decode_array("[1,")
  assert(tostring(invalid):match("^json: invalid JSON"), "a syntax error passes through: " .. tostring(invalid))
end

local function test_a_failure_names_line_and_column()
  local err = decode_failure('{\n  "a": tru\n}')
  assert(err:match("^json: invalid JSON at line 2, column 8: "), err)
  assert(decode_failure("[1] x"):match("line 1, column 5: unexpected content"), "trailing text")
  assert(decode_failure("") == "json: invalid JSON: the text is empty", "empty text")
  assert(decode_failure(" \n ") == "json: invalid JSON: the text is empty", "blank text")
end

local function test_only_rfc_8259_is_read()
  for _, text in ipairs({
      "[1,]", '{"a":1,}', "// c\n1", "/* c */ 1", "NaN", "Infinity", "-Infinity",
      "'s'", "{a:1}", "0x10", "+1", ".5", "1.", "01", '"\\x41"', '"\\a"',
      '"tab\tinside"', "\239\187\191{}", "[1] [2]", "tru", "nul",
  }) do
    decode_failure(text)
  end
end

local function test_json5_is_read_when_asked()
  local five: Json.DecodeOptions = { json5 = true }
  local text = [[
// a comment
{
  unquoted: 'single',
  "trailing": [1, 2,],
  hex: 0x1F, plus: +1, lead: .5, trail: 5.,
  /* block */ nl: "a\
b",
}
]]
  local v = assert(Json.decode_object(text, five))
  assert(v["unquoted"] == "single", "an unquoted key and a single-quoted string")
  assert(#assert(Json.to_array(v["trailing"])) == 2 and Json.is_array(v["trailing"]), "a trailing comma")
  assert(v["hex"] == 31 and math.type(v["hex"]) == "integer", "a hexadecimal integer")
  assert(v["plus"] == 1 and v["lead"] == 0.5 and v["trail"] == 5.0, "the other number forms")
  assert(v["nl"] == "ab", "a line continuation")
  local nan = decoded("NaN", five)
  assert(nan ~= nan, "NaN is the float")
  assert(decoded("-Infinity", five) == -math.huge, "and so is -Infinity")
  assert(decoded("[inf]", five) ~= nil, "inf is taken in any case")
  assert(decoded("'\\a'", five) == "\a", "and escapes JSON5 does not have")
  assert(assert(Json.decode_object("{a: 1,}", five)), "decode_object takes json5")
  assert(assert(Json.decode_array("[1,]", five)), "and decode_array")
  assert(decode_failure("{a: 1,}"):match("^json: invalid JSON"), "the default stays strict")
  assert(decode_failure("{a: 1", five):match("^json: invalid JSON at line 1"), "JSON5 fails with a place too")
  assert(encoded(decoded("{a: [1,],}", five)) == '{"a":[1]}', "output is RFC 8259")
end

--- JSON5's whitespace past ASCII right after an object's `{` or `,` is
--- passed, as anywhere else: the object reads as it would
--- without it. Whitespace with no key after it is no key.
local function test_json5_whitespace_where_an_object_key_starts_is_passed()
  local five: Json.DecodeOptions = { json5 = true }
  for _, space in ipairs({ "\u{a0}", "\u{2028}", "\u{2029}", "\u{feff}", "\u{3000}", "\u{1680}", "\u{2000}",
      "\u{200a}", "\u{202f}", "\u{205f}", " \u{a0}", "\n\u{a0}" }) do
    for _, shape in ipairs({ "{%sa:1}", "{%s'a':1}", '{%s"a":1}', "{a:1,%sb:2}", "{%s}", "{a:1,%s}",
        "{a:1,%s'b':2}", '{%s/**/"a":1}', "[{%sa:1}]",
        "{\n  %sa:1}", "{\n  a:1,\n  %sb:2}", "{\n  a:1,\n  %s}" }) do
      local text = shape:format(space)
      local want, why = Json.decode(text, five)
      assert(want ~= nil, ("decode reads %q: %s"):format(text, tostring(why)))
      assert(Json.encode(want) == Json.encode(decoded(shape:format(""), five)!), text)
    end
  end
  local value, why = Json.decode("{\u{a0}#c\na:1}", { json5 = true, hash_comments = true })
  assert(value ~= nil, why)
  for _, text in ipairs({ "{\u{a0}:1}", "{a:1,\u{a0}:2}" }) do
    assert(Json.decode(text, five) == nil, text)
  end
end

--- What is refused is what comes first, and numbers at the edges of what a token holds are the nearest floats.
local function test_the_first_fault_of_a_text_is_the_one_told()
  assert(decode_failure('{"a":1,"a":2,]'):match("duplicate key at line 1, column 8"))
  assert(decode_failure('["\xff",]'):match("line 1, column 3: invalid UTF%-8"))
  assert(decode_failure('[1 "\xff"]'):match("line 1, column 4: unexpected character, expected ',' or '%]'"))
  assert(decode_failure("[1, # a, b\n #,\n]", { hash_comments = true }):match("line 1, column 3: trailing comma"), "not a comment's")
  assert(decode_failure('{"a":1 , /*,*/ }', { hash_comments = true }):match("line 1, column 10: "), "RFC 8259 has no such comment")
  assert(decode_failure('{"a":1 ,\n }'):match("line 1, column 8: trailing comma"))
  assert(decode_failure("//\xff\n1", { json5 = true }):match("line 1, column 3: invalid UTF%-8"), "a comment is UTF-8 too")
end

--- A null member is told apart from a key after it, however many come before.
local function test_a_key_twice_is_found_after_null_members()
  local members: mut {string} = {}
  for i = 1, 20 do
    members[#members + 1] = '"key ' .. tostring(i) .. '":' .. (if i % 5 == 0 then "[{}]" else "null" end)
  end
  local text = "{" .. table.concat(members, ",")
  local read = assert(Json.decode_object(text .. "}"))
  local names: mut {string} = {}
  for name in pairs(read) do
    names[#names + 1] = name
  end
  table.sort(names)
  assert(table.concat(names, ",") == "key 10,key 15,key 20,key 5")
  for i = 1, 20 do
    for _, name in ipairs({ "key " .. tostring(i), "key \\u003" .. tostring(i):sub(1, 1) .. tostring(i):sub(2) }) do
      assert(decode_failure(text .. ',"' .. name .. '":1}'):match('duplicate key at line 1, column ' .. tostring(#text + 2)), name)
    end
  end
end

--- `check` keeps no value, and tells keys apart in objects with many keys and in many open at once.
local function test_check_finds_a_key_twice_among_many()
  for _, count in ipairs({ 1, 30, 63, 64, 65, 200 }) do
    local members: mut {string} = {}
    for i = 1, count do
      members[#members + 1] = '"k' .. tostring(i) .. '":{"k1":0,"\\u006b2":0,"k3":{}}'
    end
    local text = "{" .. table.concat(members, ",")
    assert(Json.check(text .. "}"))
    -- As the last member of twelve objects of the same keys, one in another.
    local deep = text:rep(12, ',"next":')
    assert(Json.check(deep .. ("}"):rep(12)))
    for _, name in ipairs({ "k1", "k" .. tostring(count), "k" .. tostring(count // 2 + 1), "\\u006b1" }) do
      local _, once = Json.check(text .. ',"' .. name .. '":1}')
      assert(tostring(once):match("duplicate key at line 1, column " .. tostring(#text + 2)), tostring(once))
      local _, within = Json.check(deep .. "}" .. ',"' .. name .. '":1}')
      assert(tostring(within):match("duplicate key at line 1, column " .. tostring(#deep + 3)), tostring(within))
    end
  end
end

--- Numbers that no table of powers settles: halfway between two floats, a tie going to the even one, or just past it;
--- under the least normal float; at the end of the range.
local function test_a_number_is_the_nearest_float()
  local five: Json.DecodeOptions = { json5 = true }
  local ways: {Json.DecodeOptions} = { {}, five }
  -- Halfway between 0 and the least float, whose 752 digits are 2^-1075's.
  local digits: {integer} = { 1 }
  for _ = 1, 1075 do
    local product: mut {integer} = {}
    local carry = 0
    for _, digit in ipairs(digits) do
      carry = carry + (digit * 5)
      product[#product + 1] = carry % 10
      carry = carry // 10
    end
    if carry > 0 then product[#product + 1] = carry end
    digits = product
  end
  local half = table.concat(digits):reverse()
  for text, float in pairs({
      ["9007199254740993.0"] = 9007199254740992.0,
      ["9007199254740993." .. ("0"):rep(900) .. "1"] = 9007199254740994.0, ["9007199254740995.0"] = 9007199254740996.0,
      ["8.5e22"] = 8.5e22, ["1e23"] = 1e23, ["1e300"] = 1e300, ["9e307"] = 9e307, ["1.7976931348623157e308"] = 1.7976931348623157e+308,
      ["1.7976931348623158079e308"] = 1.7976931348623157e+308, ["5e-324"] = 5e-324, ["2.4703282292062327e-324"] = 0.0,
      ["2.4703282292062328e-324"] = 5e-324, ["2.2250738585072011e-308"] = 2.225073858507201e-308,
      ["1e-400"] = 0.0, [half .. "e-1075"] = 0.0, [half .. "1e-1076"] = 5e-324, [half .. ("0"):rep(900) .. "1e-1976"] = 5e-324,
  }) do
    for _, way in ipairs(ways) do
      local value = decoded(text, way)
      assert(value == float, ("%s is %s, not %.17g"):format(text:sub(1, 40), tostring(value), float))
    end
  end
  -- Halfway between the largest float and 2^1024 is past the range, and all below it is not.
  local limit = "179769313486231580793728971405303415079934132710037826936173778980444968292764750946649017977587207096330286" ..
    "416692887910946555547851940402630657488671505820681908902000708383676273854845817711531764475730270069855571366959622" ..
    "842914819860834936475292719074168444365510704342711559699508093042880177904174497792"
  local under = limit:sub(1, -2) .. "1"
  assert(#limit == 309 and decoded(under) == 1.7976931348623157e+308 and decoded("-" .. under) == -1.7976931348623157e+308)
  assert(decoded(under .. "." .. ("9"):rep(900)) == 1.7976931348623157e+308)
  assert(decode_failure(limit):match("infinity"))
  assert(decoded("-" .. limit, five) == -math.huge and decoded("-9007199254740993.0") == -9007199254740992.0)
  assert(decoded("9007199254740992." .. ("9"):rep(900)) == 9007199254740992.0)
  assert(decoded("0x20000000000001000000", five) == 2.0 ^ 77 and decoded("0x20000000000001000001", five) == 2.0 ^ 77 + 2.0 ^ 25)
  assert(decoded("0x1" .. ("0"):rep(256), five) == math.huge and decoded("1.7976931348623159e308", five) == math.huge)
  assert(decode_failure("1.7976931348623159e308"):match("infinity") and decode_failure("[1e309]"):match("infinity"))
  assert(Json.check("[1.7976931348623157e308]"))
  assert(Json.check("[1e309]") == nil)
end

local function test_numbers_at_the_edges()
  local five: Json.DecodeOptions = { json5 = true }
  assert(math.type(decoded("-0")) == "integer" and encoded(decoded("-0.0")) == "-0.0")
  assert(decoded("-9223372036854775808") == math.mininteger and decoded("-0x8000000000000000", five) == math.mininteger)
  assert(decoded("9223372036854775808") == 2.0 ^ 63 and decoded("0x10000000000000000", five) == 2.0 ^ 64)
  assert(decoded("0x00000000000000001", five) == 1 and decoded("+1", five) == 1 and math.type(decoded("+1", five)) == "integer")
  assert(decoded("0.18446744073709551616") == 0.18446744073709551616)
  assert(decoded("0.000000000000000000000000000018446744073709551617e30") == 18.446744073709551617)
  assert(decoded("9007199254740993.0") == 9007199254740992.0 and decoded("9007199254740993.00000000000000000001") == 9007199254740994.0)
  assert(decoded("2.2250738585072011e-308") == 2.2250738585072011e-308 and decoded("4.9e-324") == 4.9e-324)
  assert(decoded("1.7976931348623157e308") == 1.7976931348623157e+308)
  assert(decoded("0e99999999999") == 0.0 and decoded("1e-99999999999") == 0.0 and decoded("1" .. ("0"):rep(400) .. "e-400") == 1.0)
end

local function test_strings_are_utf8()
  assert(decoded('"\\u0041\\u00e9"') == "A\xc3\xa9", "escapes decode to UTF-8")
  assert(decoded('"\\ud83d\\ude00"') == "\xf0\x9f\x98\x80", "a surrogate pair is one character")
  assert(decode_failure('"\\ud800"'):match("surrogate"), "a lone high surrogate")
  decode_failure('"\\udc00"')
  assert(decode_failure('"\xff"'):match("UTF%-8"), "a byte that is not UTF-8")
  decode_failure('"\xed\xa0\x80"')
  decode_failure('"\xc0\xaf"')
  assert(decoded('"a\\u0000b"') == "a\0b", "an escaped NUL is one byte")
  assert(encoded("a\0b") == '"a\\u0000b"', "a NUL encodes escaped")
end

local function test_encode_refuses_what_is_not_utf8()
  assert(encode_failure("\xff") == "json: cannot encode a string that is not UTF-8", "a stray byte")
  encode_failure("\xc0\xaf")
  encode_failure("\xed\xa0\x80")
  encode_failure("\xf4\x90\x80\x80")
  encode_failure("\xe2\x82")
  encode_failure({ ["\xff"] = 1 })
  assert(encoded("\xf0\x9f\x98\x80\xe2\x82\xac\xc3\xa9") == '"\xf0\x9f\x98\x80\xe2\x82\xac\xc3\xa9"',
    "UTF-8 passes through unescaped")
  -- The same in strings long enough that simdutf checks them (core/simd_text.h), at the start, middle and end.
  for _, bad in ipairs({ "\xff", "\xc0\xaf", "\xed\xa0\x80", "\xf4\x90\x80\x80", "\xe2\x82", "\x80" }) do
    for _, s in ipairs({ bad .. ("a"):rep(100), ("a"):rep(50) .. bad .. ("a"):rep(50), ("a"):rep(100) .. bad }) do
      assert(encode_failure(s) == "json: cannot encode a string that is not UTF-8", "a long text holding " .. s:sub(1, 8))
    end
  end
  -- Lengths about COSMIC_SIMD_UTF8_MIN (32), with a character across the last two bytes or a stray last byte.
  for n = 29, 35 do
    local good = ("a"):rep(n - 2) .. "\xc3\xa9"
    assert(encoded(good) == '"' .. good .. '"', "UTF-8 of " .. tostring(n) .. " bytes")
    assert(utf8.len(good) == n - 1, "utf8.len of " .. tostring(n) .. " bytes")
    local bad = ("a"):rep(n - 1) .. "\xc3"
    assert(encode_failure(bad) == "json: cannot encode a string that is not UTF-8", "a cut character at byte " .. tostring(n))
    local none, at = utf8.len(bad)
    assert(none == nil and at == n, "utf8.len refuses byte " .. tostring(n))
    -- A ranged call reads only what it names, and an explicit whole range refuses as the default does.
    local whole, whole_at = utf8.len(bad, 1, -1)
    assert(utf8.len(bad, 1, n - 1) == n - 1 and whole == nil and whole_at == n, "a range of " .. tostring(n))
  end
  local long = ("\xf0\x9f\x98\x80\xe2\x82\xac\xc3\xa9a"):rep(20)
  assert(encoded(long) == '"' .. long .. '"', "long UTF-8 passes through unescaped")
end

local function test_encode_escapes()
  assert(encoded('q" b\\ \b\f\n\r\t \1\31 /') == '"q\\" b\\\\ \\b\\f\\n\\r\\t \\u0001\\u001f /"',
    "quotes, backslashes and control characters are escaped")
end

local function test_integers_stay_exact()
  local n = 9007199254740993
  assert(encoded(n) == "9007199254740993", "2^53 + 1 encodes exactly")
  local back = decoded("9007199254740993")
  assert(back == n and math.type(back) == "integer", "and decodes as that integer")
  assert(encoded(math.maxinteger) == "9223372036854775807", "the largest integer")
  assert(encoded(math.mininteger) == "-9223372036854775808", "the smallest integer")
  assert(decoded("-9223372036854775808") == math.mininteger, "the smallest integer decodes")
  local past = decoded("9223372036854775808")
  assert(math.type(past) == "float" and past == 2.0 ^ 63, "an integer past 64 bits decodes as the nearest float")
  assert(math.type(decoded("-9223372036854775809")) == "float", "and below")
  assert(math.type(decoded("123456789012345678901234567890")) == "float", "far past")
end

local function test_floats_stay_floats()
  assert(math.type(decoded("1.0")) == "float", "1.0 is a float")
  assert(math.type(decoded("1e2")) == "float", "1e2 is a float")
  assert(encoded(1.0) == "1.0", "an integral float keeps its point")
  assert(encoded(-0.0) == "-0.0", "negative zero")
  for _, f in ipairs({ 0.1, 3.141592653589793, 1e300, -2.5e-10, 5e-324, 2.0 ^ 63 }) do
    local back = decoded(encoded(f))
    assert(back == f and math.type(back) == "float", "a float round-trips exactly: " .. tostring(f))
  end
  assert(encoded(0.1) == "0.1", "the shortest text that reads back")
  assert(decode_failure("1e400"):match("infinity"), "a number past a double's range")
end

local function test_nan_and_infinity()
  assert(encode_failure(0 / 0) == "json: cannot encode NaN", "NaN")
  assert(encode_failure(math.huge) == "json: cannot encode an infinite number", "infinity")
  encode_failure({ x = -math.huge })
end

local function test_null_policy()
  local obj = assert(Json.decode_object('{"a": null, "b": 1}'))
  assert(obj["a"] == nil and obj["b"] == 1, "a null member is absent")
  assert(encoded(obj) == '{"b":1}', "and stays absent")
  local list = assert(Json.decode_array("[1, null, 3]"))
  assert(list[1] == 1 and list[2] == nil and list[3] == 3, "a null element is a hole")
  assert(encode_failure(list) == "json: cannot encode an array with a hole (index 2 is nil)",
    "a hole is an error, not a truncation")
  local kept = assert(Json.decode_object('{"a": null, "b": [null]}', { null_value = Json.null }))
  assert(kept["a"] == Json.null and assert(Json.to_array(kept["b"]))[1] == Json.null, "the stand-in keeps them")
  assert(encoded(kept) == '{"a":null,"b":[null]}', "and the round trip is whole")
  assert(decoded("null", { null_value = Json.null }) == Json.null, "a null document")
  assert(encoded(nil) == "null" and encoded(Json.null) == "null", "nil and the stand-in")
  assert(tostring(Json.null) == "null", "the stand-in prints as null")
  assert(not pcall(function(): any return (Json.null as {string: any})["x"] end), -- checked: alternatives_as_value, cast_refused
    "indexing the stand-in raises")
end

--- A key twice in one object is refused, at the second, by line,
--- column and path; `duplicate_keys` reads it, the last member standing.
local function test_duplicate_keys_are_refused()
  assert(decode_failure('{"a": 1, "a": 2}') == "json: duplicate key at line 1, column 10 (pointer \"/a\")",
    "the second is named")
  assert(decode_failure('{"a": 1, "a": null}') == "json: duplicate key at line 1, column 10 (pointer \"/a\")",
    "a null member is a member")
  assert(decode_failure('{"a": null, "a": 1}') == "json: duplicate key at line 1, column 13 (pointer \"/a\")",
    "and so is a null one before")
  assert(decode_failure('{"a": 1, "\\u0061": 2}') == "json: duplicate key at line 1, column 10 (pointer \"/a\")",
    "a key compares as it reads, not as it is escaped")
  local nested = '{"users": [\n  {"id": 1},\n  {"id": 2, "role": "a",\n   "role": "b"}]}'
  assert(decode_failure(nested) == "json: duplicate key at line 4, column 4 (pointer \"/users/1/role\")",
    "the path names where it is")
  assert(decode_failure('{"a": {"x": 1, "x": 2}, "a": 3}') == "json: duplicate key at line 1, column 16 (pointer \"/a/x\")",
    "the first in the text is named, inner before outer")
  assert(decode_failure('{"a b": 1, "a b": 2}') == 'json: duplicate key at line 1, column 12 (pointer "/a b")',
    "a key that is no word is quoted")
  assert(decode_failure("{a: 1, 'b': 2, a: 3}", { json5 = true }) ==
      "json: duplicate key at line 1, column 16 (pointer \"/a\")", "an unquoted key")
  assert(decode_failure("{a: 1, 'a': 3}", { json5 = true }) ==
      "json: duplicate key at line 1, column 8 (pointer \"/a\")", "a single-quoted key")
  local many: mut {string} = {}
  for i = 1, 40 do
    many[#many + 1] = ('"k%d": %d'):format(i, i)
  end
  many[#many + 1] = '"k7": 0'
  many[#many + 1] = '"k3": 0'
  local wide = "{" .. table.concat(many, ", ") .. "}"
  local _, at = wide:find('"k7": 0', 1, true)
  assert(at ~= nil, "the text holds the repeated member")
  assert(decode_failure(wide) == ("json: duplicate key at line 1, column %d (pointer \"/k7\")"):format(at - 6),
    "an object too large to compare pair by pair names the first repeat in the text")
  for _, size in ipairs({ 8, 9, 64, 65 }) do
    local members: mut {string} = {}
    for i = 1, size - 1 do
      members[#members + 1] = if i == 2 then '"k2": {"x": 1, "x": 2}' else ('"k%d": {"x": %d}'):format(i, i) end
    end
    members[#members + 1] = '"k1": 0'
    assert(decode_failure("{" .. table.concat(members, ", ") .. "}") ==
        "json: duplicate key at line 1, column 33 (pointer \"/k2/x\")",
      tostring(size) .. " members, compared in pairs, in a set or in the table: a repeat inside an earlier member comes first")
    -- Scalars but for one value nested too deep, after a null and
    -- before the repeated key: the nesting is named, and nothing held
    -- for the null is left behind.
    local flat: mut {string} = {}
    for i = 1, size - 2 do
      flat[#flat + 1] = ('"k%d": %s'):format(i, if i == 3 then "null" else tostring(i) end)
    end
    flat[#flat + 1] = '"deep": [[1]]'
    flat[#flat + 1] = '"k1": 0'
    assert(decode_failure("{" .. table.concat(flat, ", ") .. "}", { max_depth = 2 }) ==
        ("json: JSON nests deeper than 2 levels at line 1, column %d (pointer \"/deep/0\")"):format(
          #("{" .. table.concat(flat, ", ", 1, size - 2) .. ', "deep": [') + 1),
      tostring(size) .. " members: nesting too deep before the repeat is named first")
  end
  -- An object looked up as it is built holds a null member's key until
  -- it is whole, so a key twice after a null is found, and the null's
  -- key is absent after.
  local large: mut {string} = {}
  for i = 1, 70 do
    large[#large + 1] = if i == 5 then '"k5": null' else ('"k%d": %d'):format(i, i) end
  end
  local whole = assert(Json.decode_object("{" .. table.concat(large, ", ") .. "}"))
  assert(whole["k5"] == nil and whole["k6"] == 6, "a null member is absent")
  large[#large + 1] = '"k5": 0'
  assert(decode_failure("{" .. table.concat(large, ", ") .. "}"):match('^json: duplicate key .* %(pointer "/k5"%)$'),
    "a key twice after a null member")
  -- Large objects holding nulls inside large objects, decoded whole.
  local inner = "{" .. table.concat(large, ", ", 1, 70) .. "}"
  local outer: mut {string} = {}
  for i = 1, 70 do
    outer[#outer + 1] = ('"o%d": %s'):format(i, if i % 2 == 0 then "null" else inner end)
  end
  local within = assert(Json.decode_object("{" .. table.concat(outer, ", ") .. "}"))
  local got1, why1 = Json.get(within, { "o1", "k6" })
  assert(got1 ~= nil, tostring(why1))
  local k5, _ = Json.get(within, { "o1", "k5" })
  assert(within["o2"] == nil and k5 == nil and got1 == 6, "every held null let go")
  for _, v in pairs((assert(Json.to_object(within["o1"])))) do
    assert(type(v) == "number", "only the values the text holds")
  end
  local _, lines = Json.decode_lines('1\n{"a": 1, "a": 2}')
  assert(tostring(lines) == "json: duplicate key at line 2, column 10 (pointer \"/a\")", lines)
  assert(decode_failure('{"a": [[{"x": 1, "x": 1}]]}', { max_depth = 2 }):match("^json: JSON nests deeper"),
    "nothing past max_depth is searched")
  assert(decode_failure('{"a": [[[1]]], "b": 1, "b": 2}', { max_depth = 2 }) ==
      "json: JSON nests deeper than 2 levels at line 1, column 8 (pointer \"/a/0\")",
    "a depth failure earlier in the text comes first")
  assert(decode_failure('{"b": 1, "b": 2, "a": [[[1]]]}', { max_depth = 2 }) ==
      "json: duplicate key at line 1, column 10 (pointer \"/b\")", "and a key twice before it does")
  local allowed = { duplicate_keys = true }
  assert(assert(Json.decode_object('{"a": 1, "a": 2}', allowed))["a"] == 2, "the last value of a key stands") -- checked: not_assignable
  assert(assert(Json.decode_object('{"a": 1, "a": null}', allowed))["a"] == nil, "even when it is null") -- checked: not_assignable
  assert(assert(Json.decode_object('{"a": 1, "a": 2}', allowed)), "decode_object takes it") -- checked: not_assignable
end

--- Keys that differ only in their lone surrogates read as the same key,
--- which is a key twice.
local function test_repaired_surrogates_can_repeat_a_key()
  local text = '{"\\ud800": 1, "\\udc00": 2}'
  assert(decode_failure(text, { lone_surrogates = true }) ==
      "json: duplicate key at line 1, column 15 (pointer \"/\u{fffd}\")", decode_failure(text, { lone_surrogates = true }))
  local v = assert(Json.decode_object(text, { lone_surrogates = true, duplicate_keys = true }))
  assert(v["\u{fffd}"] == 2, "the last stands")
end

local function test_empty_containers_round_trip()
  assert(encoded(decoded("[]")) == "[]", "[] stays an array")
  assert(encoded(decoded("{}")) == "{}", "{} stays an object")
  assert(encoded({}) == "{}", "an unmarked empty table is an object") -- checked: literal_needs_type
  assert(encoded(Json.array()) == "[]", "a marked one is an array")
  local t: {any} = {}
  assert(Json.array(t) == t and Json.is_array(t), "array marks the table it is given")
  assert(Json.array(t) == t, "marking twice is harmless")
  assert(encoded({ Json.array(), {} }) == "[[],{}]", "nested") -- checked: literal_needs_type
  assert(not Json.is_array({}) and not Json.is_array("x") and not Json.is_array(nil), -- checked: literal_needs_type
    "is_array is false for everything unmarked")
  -- A generic function is no value to pass, so `pcall` calls one instance of it.
  local function mark(v: {Json.Value}): {Json.Value} return Json.array(v) end
  assert(not pcall(mark, setmetatable({}, {})), "a table with a metatable of its own is refused") -- checked: alternatives_as_value, setmetatable_call
end

local function test_tables_are_classified_by_their_keys()
  assert(encoded({ 1, 2, 3 }) == "[1,2,3]", "keys 1..n are an array")
  assert(encoded({ b = 1, a = 2 }) == '{"a":2,"b":1}', "string keys are an object")
  assert(encode_failure({ 1, a = 2 }) == "json: cannot encode a table with both string and integer keys", -- checked: literal_shape
    "mixed")
  assert(encode_failure({ [true] = 1 }) == "json: cannot encode a table with a boolean key",
    "boolean key")
  assert(encode_failure({ [1.5] = 1 }) == "json: cannot encode a table with a fractional number key", -- checked: float_key
    "float key")
  assert(encode_failure({ [0] = 1 }) == "json: cannot encode a table with an integer key below 1",
    "zero key")
  assert(encode_failure({ [{}] = 1 }) == "json: cannot encode a table with a table key", -- checked: literal_needs_type
    "table key")
  local marked = Json.array({ 1 }) as {any: any} -- declared: key_type -- checked: cast_refused
  marked.x = 1
  assert(encode_failure(marked) == "json: cannot encode an array with a string key", "marked with a string key")
  assert(encoded(setmetatable({ x = 1 }, { __index = function(): integer return 2 end })) == '{"x":1}', "another metatable encodes the raw contents") -- checked: setmetatable_call
end

local function test_values_json_cannot_say()
  assert(encode_failure(print) == "json: cannot encode a function", "function")
  assert(encode_failure(coroutine.create(print)) == "json: cannot encode a thread", "thread")
  local hasher = assert(Hash.hasher("sha256"))
  assert(encode_failure(hasher) == "json: cannot encode a userdata", "userdata")
  assert(encode_failure({ f = print }) == "json: cannot encode a function at pointer \"/f\"", "nested")
end

local function test_depth_limits()
  local ok = decoded(string.rep("[", 64) .. "1" .. string.rep("]", 64))
  assert(ok ~= nil, "64 levels decode by default")
  local deep = string.rep("[", 65) .. "1" .. string.rep("]", 65)
  assert(decode_failure(deep) == "json: JSON nests deeper than 64 levels at line 1, column 65 (pointer \"" .. string.rep("/0", 64) .. "\")", "65 do not")
  assert(decode_failure(string.rep("[", 150) .. string.rep("]", 150), { max_depth = 149 }) ==
      "json: JSON nests deeper than 149 levels at line 1, column 150 (pointer ending \"" .. string.rep("/0", 99) .. "\")",
    "a pointer too long to tell keeps its innermost segments")
  assert(decode_failure('{"a":{"b":1}}', { max_depth = 1 }) == "json: JSON nests deeper than 1 level at line 1, column 6 (pointer \"/a\")",
    "an object counts")
  assert(decoded(deep, { max_depth = 65 }) ~= nil, "the limit is the caller's")
  local root: mut {Json.Value} = {}
  local t = root
  for _ = 2, 64 do
    local inner: mut {Json.Value} = {}
    t[1] = inner
    t = inner
  end
  assert(encoded(root) ~= "", "64 levels encode by default")
  local past: mut {Json.Value} = {}
  t[1] = past
  assert(encode_failure(root):match("^json: cannot encode a value nested deeper than 64 levels"), "65 do not")
  local cycle: mut {Json.Value} = {}
  cycle[1] = cycle
  assert(encode_failure(cycle, { max_depth = 5 }):match("contain itself"), "a cycle fails")
  Test.raises(function() local _, _ = Json.decode("1", { max_depth = 0 }) end) -- a limit below 1 raises
  assert(Json.default_depth == 64 and Json.depth_limit == 1000, "the core's limits")
  assert(assert(Json.encode(1, { max_depth = Json.depth_limit })) == "1", "the limit itself is allowed")
  Test.raises(function() local _, _ = Json.encode(1, { max_depth = Json.depth_limit + 1 }) end) -- a limit past the most raises
  local fractional: any = { max_depth = 1.5 } -- checked: any_use
  Test.raises(function() local _, _ = Json.encode(1, fractional as Json.EncodeOptions) end) -- checked: cast_refused
end

local function test_expanded()
  assert(encoded({ b = { 1, 2 }, a = {}, c = Json.array() }, { layout = "expanded" }) == -- checked: literal_needs_type
      '{\n  "a": {},\n  "b": [\n    1,\n    2\n  ],\n  "c": []\n}', "two spaces a level")
  assert(encoded({ a = { 1 } }) == '{"a":[1]}', "compact by default")
  assert(encoded({ a = { 1 } }, { layout = "compact" }) == '{"a":[1]}', "compact by name")
end

local function test_ascii_escapes_every_character_past_ascii()
  local ascii = { ascii = true }
  assert(encoded("caf\xc3\xa9", ascii) == '"caf\\u00e9"', "two bytes") -- checked: not_assignable
  assert(encoded("\xe2\x82\xac", ascii) == '"\\u20ac"', "three bytes") -- checked: not_assignable
  assert(encoded("\xf0\x9f\x98\x80", ascii) == '"\\ud83d\\ude00"', "a surrogate pair above U+FFFF") -- checked: not_assignable
  assert(encoded("\xf4\x8f\xbf\xbf", ascii) == '"\\udbff\\udfff"', "the last code point") -- checked: not_assignable
  assert(encoded("\xef\xbf\xbf", ascii) == '"\\uffff"', "the last of the plane") -- checked: not_assignable
  assert(encoded("\xc2\x80", ascii) == '"\\u0080"', "the first past ASCII") -- checked: not_assignable
  assert(encoded("a\"\\\n\127\xc3\xa9z", ascii) == '"a\\"\\\\\\n\127\\u00e9z"', -- checked: not_assignable
    "ASCII escapes and DEL are as without the option")
  assert(encoded({ ["\xc3\xa9"] = { "\xe2\x82\xac" } }, ascii) == '{"\\u00e9":["\\u20ac"]}', "keys too") -- checked: not_assignable
  assert(encoded({ a = "\xc3\xa9" }, { ascii = true, layout = "expanded" }) == '{\n  "a": "\\u00e9"\n}',
    "expanded")
  assert(encoded("\xc3\xa9", { ascii = false }) == '"\xc3\xa9"', "false leaves the text alone")
  assert(encoded("\xc3\xa9") == '"\xc3\xa9"', "off by default")
  assert(encoded("plain", ascii) == '"plain"') -- checked: not_assignable
end

local function test_strings_escape_at_every_offset()
  -- The writer scans sixteen bytes a step; an escape or a non-ASCII byte
  -- at each offset of a long string, past two steps, crosses that edge.
  for at = 1, 40 do
    for _, c in ipairs({ "\"", "\\", "\n", "\0", "\31", "é", "😀" }) do
      local s = ("a"):rep(at - 1) .. c .. ("b"):rep(40 - at)
      local plain = assert(Json.encode(s))
      assert(decoded(plain) == s, "encode round-trips at offset " .. tostring(at))
      assert(assert(Json.format(plain)) == plain, "format keeps the text at offset " .. tostring(at))
      local ascii = assert(Json.encode(s, { ascii = true }))
      assert(not ascii:find("[\128-\255]"), "ascii escapes every byte from 0x80 at offset " .. tostring(at))
      assert(decoded(ascii) == s, "ascii round-trips at offset " .. tostring(at))
    end
    local key = ("k"):rep(at)
    local object = '{"' .. key .. '":"' .. ("v"):rep(at) .. '"}'
    assert(assert(Json.format(object)) == object, "format keeps a plain key and value of " .. tostring(at) .. " bytes")
    local bad = ("a"):rep(at - 1) .. "\255" .. ("b"):rep(40 - at)
    local none, why = Json.encode(bad)
    assert(none == nil and tostring(why):find("not UTF-8", 1, true) ~= nil, "a stray byte at offset " .. tostring(at) .. " is refused")
  end
end

--- The writer copies eight and sixteen bytes a step, and a short string in one: a string of each length to 40 with
--- one ASCII byte of any value in it, at a place that moves with the byte, is written as its bytes one by one are.
local function test_a_byte_of_each_value_in_a_string_of_each_length()
  local names: {string:string} = { ["\""] = "\\\"", ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n",
    ["\r"] = "\\r", ["\t"] = "\\t" }
  for length = 1, 40 do
    for byte = 0, 127 do
      local c = string.char(byte)
      local want = names[c] or (if byte < 32 then ("\\u%04x"):format(byte) else c end)
      local at = byte % length
      local before, after = ("x"):rep(at), ("~"):rep(length - at - 1)
      local text = '"' .. before .. want .. after .. '"'
      assert(Json.encode(before .. c .. after) == text, text)
      assert(encoded({ [before .. c .. after] = c }) == "{" .. text .. ':"' .. want .. '"}', text)
    end
    -- Escapes alone make a text six times as long as what it writes.
    assert(Json.encode(("\1"):rep(length * 50)) == '"' .. ("\\u0001"):rep(length * 50) .. '"')
    assert(Json.encode(("\u{1f600}"):rep(length * 50), { ascii = true }) == '"' .. ("\\ud83d\\ude00"):rep(length * 50) .. '"')
  end
end

local function test_ascii_round_trips_through_decode()
  local value = { name = "Zo\xc3\xab \xe2\x82\xac \xf0\x9f\x98\x80", ["k\xc3\xa9y"] = { "\xc2\x80", "\xef\xbf\xbf" } } -- checked: literal_shape
  local text = encoded(value, { ascii = true })
  assert(not text:find("[\128-\255]"), "no byte past 0x7f: " .. text)
  local back = assert(Json.decode_object(text))
  assert(back["name"] == value.name and back["k\xc3\xa9y"] ~= nil, "decodes to the value written")
  assert(encoded(decoded(text)) == encoded(value), "and to the same plain text")
end

local function test_ascii_still_refuses_what_is_not_utf8()
  local ascii = { ascii = true }
  assert(encode_failure("\xff", ascii) == "json: cannot encode a string that is not UTF-8", "a stray byte") -- checked: not_assignable
  encode_failure("\xc3", ascii) -- checked: not_assignable
  encode_failure("\xed\xa0\x80", ascii) -- checked: not_assignable
  encode_failure({ x = { ["\xff"] = 1 } }, ascii) -- checked: not_assignable
  assert(encode_failure("a\xc3\xa9\xff", ascii) == encode_failure("a\xc3\xa9\xff"), "the same message") -- checked: not_assignable
end

local function test_sorted_is_byte_order()
  assert(encoded({ ["b"] = 1, ["a"] = 2, ["ab"] = 3, ["B"] = 4, ["\xc3\xa9"] = 5 }) ==
      '{"B":4,"a":2,"ab":3,"b":1,"\xc3\xa9":5}', "keys in byte order")
  -- An object of a few members and one of many are written by two paths, in the same order.
  for _, size in ipairs({ 1, 3, 28, 29, 60, 61, 173, 1000 }) do
    local object: mut {string: integer} = {}
    local names: mut {string} = {}
    for i = 1, size do
      -- Some names share their first eight bytes, or hold NUL bytes,
      -- which a compare by those bytes alone cannot order.
      local name = if i % 4 == 0 then "a_shared_head_" .. ("="):rep(i % 7) .. tostring(size - i)
        elseif i % 4 == 1 then "a" .. string.rep("\0", i % 5) .. tostring(i)
        else string.rep("k", i % 3) .. tostring(size - i) end
      object[name] = i
      names[#names + 1] = name
    end
    -- Names that differ only by trailing NUL bytes, and ones whose first
    -- eight bytes include a byte past 0x7f.
    for _, name in ipairs({ "z", "z\0", "z\0\0", "\xc3\xa9x" }) do
      object[name] = #names + 1
      names[#names + 1] = name
    end
    table.sort(names)
    local members: mut {string} = {}
    for _, name in ipairs(names) do
      members[#members + 1] = Json.quote(name) .. ':' .. tostring(object[name])
    end
    assert(encoded(object) == "{" .. table.concat(members, ",") .. "}", tostring(size) .. " keys in byte order")
  end
end

local function test_a_large_document_round_trips()
  local list: mut {Json.Value} = {}
  for i = 1, 5000 do
    list[i] = 0
  end
  local text = encoded(list)
  local back = assert(Json.decode_array(text))
  assert(#back == 5000 and back[5000] == 0, "every element")
  local big: mut {string: Json.Value} = {}
  for i = 1, 2000 do
    big["key" .. tostring(i)] = Json.array({ i, tostring(i), i + 0.5 })
  end
  assert(same(decoded(encoded(big)), big), "a wide object round-trips whole")
end

--- A small seeded generator, so the random cases below are the same on
--- every run and a verdict can stand.
local function generator(seed: integer): function(integer, integer): integer
  local state = { value = seed }
  return function(lo: integer, hi: integer): integer
    state.value = Number.wrapping_add(Number.wrapping_mul(state.value, 6364136223846793005), 1442695040888963407)
    return lo + ((state.value >> 33) % (hi - lo + 1))
  end
end

local alphabet = { "a", "Z", "0", " ", '"', "\\", "/", "\n", "\t", "\0", "\31", "\127",
  "\xc3\xa9", "\xe2\x82\xac", "\xf0\x9f\x98\x80", "{", "]", ":", "," }

local function random_string(pick: function(integer, integer): integer): string
  local parts: mut {string} = {}
  for _ = 1, pick(0, 8) do
    local char = assert(alphabet[pick(1, #alphabet)])
    parts[#parts + 1] = char
  end
  return table.concat(parts)
end

local function random_value(pick: function(integer, integer): integer, depth: integer): Json.Value
  local kind = pick(1, if depth > 3 then 5 else 7 end)
  if kind == 1 then return pick(0, 1) == 1 end
  if kind == 2 then return pick(-1000000, 1000000) * pick(1, 1 << 40) end
  if kind == 3 then return pick(-1000000, 1000000) / pick(1, 1000) + 0.5 end
  if kind == 4 then return random_string(pick) end
  if kind == 5 then return Json.null end
  if kind == 6 then
    local made: mut {Json.Value} = {}
    for _ = 1, pick(0, 4) do
      made[#made + 1] = random_value(pick, depth + 1)
    end
    return Json.array(made)
  end
  local obj: mut {string: Json.Value} = {}
  for _ = 1, pick(0, 4) do
    obj[random_string(pick)] = random_value(pick, depth + 1)
  end
  return obj
end

local function test_random_values_round_trip()
  local pick = generator(20260923)
  local keep = { null_value = Json.null }
  local layouts: {Json.TextLayout} = { "expanded", "fractured" }
  for _ = 1, 500 do
    local value = random_value(pick, 0)
    local text = encoded(value)
    assert(same(decoded(text, keep), value), "round trip of " .. text) -- checked: not_assignable
    for _, layout in ipairs(layouts) do
      local laid = encoded(value, { layout = layout, width = 30 })
      assert(same(decoded(laid, keep), value), layout .. " round trip of " .. laid) -- checked: not_assignable
    end
    local ascii = encoded(value, { ascii = true })
    assert(not ascii:find("[\128-\255]"), "ascii text is ASCII: " .. ascii)
    assert(same(decoded(ascii, keep), value), "ascii round trip of " .. ascii) -- checked: not_assignable
  end
end

local function test_any_bytes_are_answered()
  local pick = generator(7)
  local seeds = { '{"a":[1,2.5,"x",true,null]}', '"\\u00e9\\ud83d\\ude00"', "[[[]]]", "-0.5e-3" }
  for i = 1, 2000 do
    local text: string
    if i % 2 == 0 then
      -- `pick(1, #seeds)` is a position of `seeds`.
      local base = Array.at(seeds, pick(1, #seeds))
      local at = pick(1, #base)
      text = base:sub(1, at - 1) .. string.char(pick(0, 255)) .. base:sub(at + 1)
    else
      local bytes: mut {string} = {}
      for j = 1, pick(0, 12) do
        bytes[j] = string.char(pick(0, 255))
      end
      text = table.concat(bytes)
    end
    local value, err = Json.decode(text)
    if err == nil then
      -- Re-decoded with Json.null so no hole is left: encode refuses holes, which the fuzz property writes as nulls through the raw table.
      local whole, _ = Json.decode(text, { null_value = Json.null })
      assert(assert(Json.encode_any(whole)), "what decodes encodes: " .. string.format("%q", text))
    else
      assert(value == nil, "a failure carries no value")
    end
  end
end

local function test_an_encode_failure_says_where()
  local users = { { name = "ada" }, { name = "bob" }, { name = print } } -- checked: arms_differ
  assert(encode_failure({ users = users }) == "json: cannot encode a function at pointer \"/users/2/name\"",
    "a path through objects and arrays")
  assert(encode_failure({ ["a key"] = { 1, 0 / 0 } }) == 'json: cannot encode NaN at pointer "/a key/1"',
    "a key that is not a word is quoted")
  assert(encode_failure({ ['q"\1'] = print }) == 'json: cannot encode a function at pointer "/q\\"\\u0001"',
    "its quotes escaped and its unprintable bytes shown as ?")
  local holed: {integer: integer} = { [1] = 1, [3] = 3 }
  assert(encode_failure({ x = holed }) ==
      "json: cannot encode an array with a hole (index 2 is nil) at pointer \"/x\"", "a table's own failure names the table")
  assert(encode_failure({ x = { ["\xff"] = 1 } }) == "json: cannot encode a key that is not UTF-8 at pointer \"/x\"",
    "a bad key is the object's")
  assert(encode_failure(print) == "json: cannot encode a function", "nothing to say at the top")
  local long = string.rep("k", 60)
  local deep: {string: any} = { [long] = print } -- checked: any_use
  for _ = 1, 8 do
    deep = { [long] = deep } -- checked: any_use
  end
  local where = encode_failure(deep)
  assert(where == 'json: cannot encode a function at pointer ending "' .. string.rep("/" .. long, 3) .. '"',
    "a pointer too long keeps its innermost segments, whole: " .. where)
end

--- `big_numbers` reads a number past what a Lua number keeps exactly as
--- a [`Json.Number`] holding its text, which encodes back as that number.
local function test_big_numbers()
  local text = '{"id": 18446744073709551615, "big": 123456789012345678901234567890,' ..
    ' "fits": 9223372036854775807, "neg": -9223372036854775809, "huge": 1e400, "f": 0.5}'
  local v = assert(Json.decode_object(text, { big_numbers = true }))
  local function text_of(value?: Json.Value): string
    local n = Json.as_number(value)
    assert(n ~= nil, "a Json.Number")
    return tostring(n)
  end
  assert(text_of(v["id"]) == "18446744073709551615", "past a Lua integer, below 2^64")
  assert(text_of(v["big"]) == "123456789012345678901234567890", "past 64 bits")
  assert(text_of(v["neg"]) == "-9223372036854775809", "below the smallest integer")
  assert(text_of(v["huge"]) == "1e400", "past a double")
  assert(v["fits"] == math.maxinteger and math.type(v["fits"]) == "integer", "what fits is a number")
  assert(v["f"] == 0.5, "and so is an ordinary float")
  assert(math.type(decoded("18446744073709551615")) == "float", "the default is unchanged")
  assert(encoded(v) == '{"big":123456789012345678901234567890,"f":0.5,"fits":9223372036854775807,' ..
      '"huge":1e400,"id":18446744073709551615,"neg":-9223372036854775809}', "it encodes back as a number")
  local again = assert(Json.decode_object(encoded(v), { big_numbers = true }))
  assert(again["id"] == v["id"], "two are equal when their texts are")
  assert(again["id"] ~= v["big"])
  local value, why = Json.to_value(v)
  assert(value ~= nil, why)
end

--- [`Json.number`] makes a [`Json.Number`] of an RFC 8259 number's text
--- and refuses any other.
local function test_number_holds_the_text_of_a_json_number()
  local id = assert(Json.number("340282366920938463463374607431768211455"))
  assert(encoded({ id = id }) == '{"id":340282366920938463463374607431768211455}')
  assert(encoded(assert(Json.number("-0.10"))) == "-0.10", "the text as it is")
  for _, bad in ipairs({ "", "+1", "01", "1.", ".5", "0x10", "NaN", "Infinity", "1e", " 1", "1 " }) do
    local n, why = Json.number(bad)
    assert(n == nil and tostring(why):find("not a JSON number", 1, true) ~= nil, bad)
  end
  assert(Json.as_number(1) == nil and Json.as_number("1") == nil, "a Lua number or a string is not one")
end

--- A big number JSON5 spells as RFC 8259 does not -- in hex, with a `+`,
--- with no digit on one side of a point -- holds its RFC 8259 text.
local function test_a_json5_big_number_holds_its_rfc_text()
  local text = "[0xFFFFFFFFFFFFFFFFFF, -0x10000000000000000, +123456789012345678901234567890, .5e400, 5.e400]"
  local v = assert(Json.decode_array(text, { json5 = true, big_numbers = true }))
  assert(encoded(v) == "[4722366482869645213695,-18446744073709551616,123456789012345678901234567890,0.5e400,5e400]",
    encoded(v))
  assert(Json.number_of(v[1]) == 4722366482869645213695.0 and Json.number_of(v[2]) == -(2.0 ^ 64))
  assert(Json.integer_of(v[2]) == nil, "past an integer's range")
  assert(#Json.diff(v[2]!, -(2.0 ^ 64)) == 0)
  local zeros = assert(Json.decode_array("[0x" .. string.rep("0", 1100) .. "1]", { json5 = true, big_numbers = true }))
  assert(encoded(zeros) == "[1]", "leading zeros are not counted")
  local long = assert(Json.decode_array("[0x1" .. string.rep("0", 1100) .. "]", { json5 = true, big_numbers = true }))
  assert(long[1] == math.huge, "past what is written out, a double")
end

--- [`Json.diff`] compares a [`Json.Number`] by its value, inside tables the core compares and outside them, and with a
--- float as doubles.
local function test_diff_reads_a_json_number_as_a_number()
  local text = "123456789012345678901234567890"
  local big, again = assert(Json.number(text)), assert(Json.number(text))
  assert(#Json.diff(big, again) == 0 and #Json.diff(big, 1.2345678901234568e29) == 0)
  assert(#Json.diff({ n = big, a = Json.array({ big, 1 }) }, { n = again, a = Json.array({ again, 1.0 }) }) == 0)
  local next_one = assert(Json.number("123456789012345678901234567891"))
  assert(#Json.diff(big, next_one) == 1 and #Json.diff({ n = big }, { n = next_one }) == 1, "the last digit counts")
  assert(#Json.diff(big, assert(Json.number("1234567890123456789012345678.90e2"))) == 0, "one value, spelled two ways")
  local found = Json.diff({ n = big, s = "x" }, { n = assert(Json.number("1e400")), s = "x" })
  assert(#found == 1 and found[1].path == "/n" and found[1].want == big, "a different number differs")
  local kinds = Json.diff(Json.array({ big }), Json.array({ text }))
  assert(#kinds == 1 and kinds[1].path == "/0" and kinds[1].got == text, "a string is not a number")
end

-- The next values `lines` reads, raising where it reads none.
local function batch(lines: Json.LineReader, most: integer): {Json.Value}
  local values, why = lines:next(most)
  if values == nil or values == false then error("no values: " .. tostring(why)) end
  return values
end

--- A line reader reads some lines at a time, as decode_lines reads them,
--- numbering a failure's line across reads, and stops at false.
local function test_line_reader_reads_some_lines_at_a_time()
  local text = '1\n\n{"a": 2}\r\n3\n4\n'
  local lines = assert(Json.line_reader(text, { null_value = Json.null }))
  local first = batch(lines, 2)
  assert(#first == 2 and first[1] == 1, "two values")
  local rest = batch(lines, 10)
  assert(#rest == 2 and rest[1] == 3 and rest[2] == 4, "the rest")
  local ended, _ = lines:next(10)
  local still, _ = lines:next(1)
  assert(ended == false and still == false, "then false")
  local bad = assert(Json.line_reader('1\n2\n\n{"a": tru}\n5'))
  assert(#batch(bad, 2) == 2)
  local _, why = bad:next(2)
  assert(tostring(why) == "json: invalid JSON at line 4, column 7: invalid literal, expected 'true'", why)
  local _, again = bad:next(2)
  assert(again == why, "the same failure again")
  -- `only` is checked when the reader is made; a duplicate key under it
  -- names its line.
  local _, refused = Json.line_reader("1", { only = { { 0 } } })
  assert(refused ~= nil, "a step of 0 is refused")
  local twice = assert(Json.line_reader('{"a": 1}\n{"b": 1}\n{"a": 1, "a": 2}', { only = { { "a" } } }))
  local _, dup = twice:next(5)
  assert(tostring(dup):match("^json: duplicate key at line 3, "), dup)
  local kept = assert(Json.line_reader('{"a": 1, "a": 2}', { only = { { "a" } }, duplicate_keys = true }))
  local values = batch(kept, 5)
  assert(assert(Json.to_object(values[1]))["a"] == 2, "the last stands")
  Test.raises(function() local _, _ = kept:next(0) end, "read at least one value")
end

--- A line of only \v, \f or \r is blank; a line of U+00A0 is not.
local function test_json_lines_blank_is_ascii_space_alone()
  local values = assert(Json.decode_lines("1\n\v\n\f\n\r\n \t\n2"))
  assert(#values == 2 and values[2] == 2, #values)
  local _, nbsp = Json.decode_lines("1\n\u{a0}")
  assert(tostring(nbsp):match("^json: invalid JSON at line 2"), nbsp)
end

local function test_json_lines()
  local values, err = Json.decode_lines('{"a": 1}\n[2]\r\n\n  \n"three"\nnull\n4')
  assert(values ~= nil, err)
  assert(assert(Json.to_object(values[1]))["a"] == 1 and assert(Json.to_array(values[2]))[1] == 2, "values in order")
  assert(values[3] == "three" and values[4] == nil and values[5] == 4, "blank lines skipped, null a hole")
  assert(Json.is_array(values), "a marked array")
  local empty, _ = Json.decode_lines("")
  assert(empty ~= nil and #empty == 0, "no lines")
  local _, bad = Json.decode_lines('1\n\n{"a": tru}\n')
  assert(tostring(bad) == "json: invalid JSON at line 3, column 7: invalid literal, expected 'true'", bad)
  local _, deep = Json.decode_lines('1\n[[1]]', { max_depth = 1 })
  assert(tostring(deep) == "json: JSON nests deeper than 1 level at line 2, column 2 (pointer \"/0\")", deep)
  -- Records split on \n alone: a lone \r, or in JSON5 a U+2028, is
  -- no record boundary, before a failing record or inside it, and a
  -- failure's column counts from its record's start.
  local _, past_cr = Json.decode_lines('[1,\r2]\n{"a": tru}')
  assert(tostring(past_cr) == "json: invalid JSON at line 2, column 7: invalid literal, expected 'true'", past_cr)
  local _, past_ls = Json.decode_lines('[1,\u{2028}2]\n[[1]]', { json5 = true, max_depth = 1 })
  assert(tostring(past_ls) == "json: JSON nests deeper than 1 level at line 2, column 2 (pointer \"/0\")", past_ls)
  local _, inside_cr = Json.decode_lines('1\n[1,\r x]')
  assert(tostring(inside_cr):match("^json: invalid JSON at line 2, column 6: "), inside_cr)
  local _, inside_ls = Json.decode_lines('1\n[1,\u{2028} x]', { json5 = true })
  assert(tostring(inside_ls):match("^json: invalid JSON at line 2, column 8: "), inside_ls)
  -- A JSON5 record holding only a comment holds no value.
  local _, comment = Json.decode_lines('1\n// c', { json5 = true })
  assert(tostring(comment) == "json: invalid JSON at line 2: the line holds no value", comment)
  local kept, _ = Json.decode_lines("null\n1", { null_value = Json.null })
  assert(kept ~= nil and kept[1] == Json.null, "options apply to each line")
  -- Each line's repaired copy (a lone surrogate) goes with its line, and
  -- a value of every later line is still read.
  local many: mut {string} = {}
  for i = 1, 3000 do
    many[i] = if i % 2 == 0 then '["\\ud83d"]' else tostring(i) end
  end
  local read = assert(Json.decode_lines(table.concat(many, "\n"), { lone_surrogates = true }))
  assert(#read == 3000 and read[2999] == 2999, #read)
  assert(assert(Json.to_array(read[3000]))[1] == "\u{FFFD}")
end

--- `hash_comments` reads a `#` line comment, in RFC 8259 JSON and in
--- JSON5 alike, and only where it is asked for; a `#` inside a string
--- stays a character.
local function test_hash_comments_are_read_when_asked()
  local hash: Json.DecodeOptions = { hash_comments = true }
  local list = assert(Json.decode_array('# lead\n[1, # one\n2] # end', hash))
  assert(#list == 2 and list[1] == 1 and list[2] == 2, "comments before, inside and after")
  local strings = assert(Json.decode_array('["#x", "# y"]', hash))
  assert(strings[1] == "#x" and strings[2] == "# y", "a # in a string")
  assert(decoded("1 # no newline", hash) == 1, "a comment the text ends in")
  local five: Json.DecodeOptions = { json5 = true, hash_comments = true }
  local text = [[
# the name GitHub shows
{
  name: "ci", # after a member
  // JSON5's own comments still read
  "runs-on": ["ubuntu-24.04",],
}
]]
  local v = assert(Json.decode_object(text, five))
  assert(v["name"] == "ci" and assert(Json.to_array(v["runs-on"]))[1] == "ubuntu-24.04", "JSON5 with # comments")
  assert(assert(Json.decode_object(text, five)), "decode_object takes hash_comments")
  assert(decode_failure("# c\n1"):match("^json: invalid JSON at line 1, column 1"), "RFC 8259 has no # comment")
  assert(decode_failure("# c\n1", { json5 = true }):match("^json: invalid JSON at line 1, column 1"),
    "nor does JSON5")
  assert(decode_failure("# only", hash) == "json: invalid JSON: the text is empty", "a comment is no value")
  -- A # comment ends where a // one does: at U+2028 in JSON5, and
  -- only at \n or \r outside it.
  assert(decoded("# c\u{2028}1", five) == 1, "JSON5 ends it at U+2028")
  assert(decode_failure("# c\u{2028}1", hash) == "json: invalid JSON: the text is empty",
    "outside JSON5, U+2028 is inside it")
  local values = assert(Json.decode_lines("1 # one\n3", hash))
  assert(#values == 2 and values[2] == 3, "decode_lines takes hash_comments")
  local _, only = Json.decode_lines("1\n# two", hash)
  assert(tostring(only) == "json: invalid JSON at line 2: the line holds no value", only)
end

--- A depth failure says where the refused array or object opens,
--- counting past strings that hold brackets, and, in JSON5, past
--- comments and single-quoted strings.
local function test_a_depth_failure_says_where()
  local text = '{"s": "[[{", "a": [\n  [1, {"x": [2]}]]}'
  assert(decode_failure(text, { max_depth = 3 }) ==
      "json: JSON nests deeper than 3 levels at line 2, column 7 (pointer \"/a/0/1\")", decode_failure(text, { max_depth = 3 }))
  local five = "// [[[\n{'s': '[{', /* { */ a: [[0]]}"
  assert(decode_failure(five, { json5 = true, max_depth = 2 }) ==
      "json: JSON nests deeper than 2 levels at line 2, column 25 (pointer \"/a/0\")", decode_failure(five, { json5 = true, max_depth = 2 }))
  -- JSON5 ends a line comment at \r, U+2028 and U+2029 as well as \n,
  -- and the line it names counts each as a line end.
  for _, eol in ipairs({ "\r", "\r\n", "\u{2028}", "\u{2029}" }) do
    local failure = decode_failure("// c" .. eol .. "[[1]]", { json5 = true, max_depth = 1 })
    assert(failure == "json: JSON nests deeper than 1 level at line 2, column 2 (pointer \"/0\")", failure)
    local hashed = decode_failure("# c" .. eol .. "[[1]]", { json5 = true, hash_comments = true, max_depth = 1 })
    assert(hashed == "json: JSON nests deeper than 1 level at line 2, column 2 (pointer \"/0\")", hashed)
  end
  -- Outside JSON5, a # comment runs past U+2028 to the \n, and the
  -- brackets it holds are no part of the count.
  local past = decode_failure("# [ \u{2028} [\n[[1]]", { hash_comments = true, max_depth = 1 })
  assert(past == "json: JSON nests deeper than 1 level at line 2, column 2 (pointer \"/0\")", past)
end

--- A syntax error's line counts every line end the text's grammar
--- has: \n, a lone \r, and \r\n as one; in JSON5, U+2028 and U+2029
--- too. RFC 8259 has those two only inside a string, where they are
--- characters, and the column counts their bytes.
local function test_a_failure_counts_each_line_end()
  for _, eol in ipairs({ "\n", "\r", "\r\n" }) do
    for _, five in ipairs({ false, true }) do
      local err = decode_failure("[1," .. eol .. eol .. "  x]", { json5 = five })
      assert(err:match("^json: invalid JSON at line 3, column 3: "), err)
    end
  end
  for _, eol in ipairs({ "\u{2028}", "\u{2029}" }) do
    local err = decode_failure("[1," .. eol .. "  x]", { json5 = true })
    assert(err:match("^json: invalid JSON at line 2, column 3: "), err)
    local strict = decode_failure('["' .. eol .. '", x]')
    assert(strict:match("^json: invalid JSON at line 1, column 9: "), strict)
    -- JSON5 takes one raw inside a quoted string, and it ends the
    -- line there too, as an editor shows it.
    local quoted = decode_failure("['a" .. eol .. "b', x]", { json5 = true })
    assert(quoted:match("^json: invalid JSON at line 2, column 5: "), quoted)
  end
end

--- `lone_surrogates` reads a lone surrogate escape as U+FFFD -- a high
--- half with no low half after it, a high half before another escape,
--- or a low half alone, in keys as in values -- and leaves a pair, and
--- an escaped backslash before `u`, as they are. Without it, one is
--- refused.
local function test_lone_surrogates_read_as_the_replacement_character()
  local opts: Json.DecodeOptions = { lone_surrogates = true }
  local text = '{"\\ud83d": ["a\\ud83d", "\\ude00", "\\ud83d\\u0041", "\\ud83d\\ude00", "\\\\ud83d"]}'
  local value = assert(Json.decode_object(text, opts))
  local list, _ = Json.to_array(value["\u{FFFD}"])
  assert(list ~= nil, "the key's lone surrogate")
  assert(list[1] == "a\u{FFFD}" and list[2] == "\u{FFFD}" and list[3] == "\u{FFFD}A", (assert(Json.encode_any(list))))
  assert(list[4] == "\u{1F600}" and list[5] == "\\ud83d", (assert(Json.encode_any(list))))
  local refused = decode_failure('["a\\ud83d"]')
  assert(refused:find("surrogate", 1, true), refused)
  local still = decode_failure('["a\\ud83d", tru]', opts)
  assert(still:find("invalid literal", 1, true), still)
end

local function test_quote_spells_a_key_for_a_message()
  assert(Json.quote('a"b\\c\n') == '"a\\"b\\\\c\\u000a"')
  assert(Json.quote("\xff") == '"\xff"', "bytes that are not UTF-8 pass through")
  assert(Json.quote("\u{9b}\u{61c}\u{200e}\u{2028}\u{202e}\u{2069}") == '"\\u009b\\u061c\\u200e\\u2028\\u202e\\u2069"')
  assert(Json.quote("\u{a0}\u{600}\u{200d}\u{2030}\u{2065}\u{206a}") == '"\u{a0}\u{600}\u{200d}\u{2030}\u{2065}\u{206a}"')
end

--- `layout` is the one classification of a table: what `encode` and the
--- walks over a decoded value each decide by.
local function test_layout_classifies_a_table_as_encode_does()
  assert(Json.layout({}) == "object", "an unmarked empty table is an object")
  assert(Json.layout(Json.array()) == "array", "a marked one is an array")
  assert(Json.layout({ 1, 2, 3 }) == "array")
  assert(Json.layout({ b = 1, a = 2 }) == "object")
  assert(Json.layout({ [1] = 1, [3] = 3 }) == "hole")
  assert(Json.layout({ 1, a = 2 }) == "mixed")
  assert(Json.layout({ [0] = 1 }) == "mixed", "an integer key below 1")
  assert(Json.layout({ [1.5] = 1 }) == "mixed", "a fractional key")
  assert(Json.layout({ [true] = 1 }) == "mixed", "a boolean key")
end

--- `members` lists the keys a walk visits, sorted, and an array's extent
--- is its highest index even where a `null` left holes.
local function test_members_lists_what_a_walk_visits()
  local object = Json.members({ b = 1, a = 2, c = 3 })
  assert(object.layout == "object" and #object.keys == 3 and object.keys[1] == "a" and object.keys[2] == "b" and object.keys[3] == "c")
  assert(object.extent == 0)
  local hole = Json.members({ [7] = "g", [1] = "a", [3] = "c" })
  assert(hole.layout == "hole" and #hole.keys == 3 and hole.keys[1] == 1 and hole.keys[2] == 3 and
      hole.keys[3] == 7 and hole.extent == 0)
  local array = Json.members({ "x", "y" })
  assert(array.layout == "array" and #array.keys == 0 and array.extent == 2, "no key list for an array")
  local holed = Json.members((assert(Json.decode_array("[1, null, null, 4, null]"))))
  assert(holed.layout == "array" and holed.extent == 4, "a decoded array's extent")
  assert(#holed.keys == 0, "a marked array's keys are listed only when asked")
  local holed_keys = Json.members(assert(Json.decode_array("[1, null, null, 4, null]")), { gaps = true }).keys
  assert(#holed_keys == 2 and holed_keys[1] == 1 and holed_keys[2] == 4, "a marked array's keys, past a gap")
  local dense = Json.members((assert(Json.decode_array("[1, 2]"))))
  assert(#dense.keys == 0 and dense.extent == 2, "a marked array with no gap lists no keys")
  local mixed = Json.members({ 1, a = 2 })
  assert(mixed.layout == "mixed" and #mixed.keys == 0 and mixed.extent == 0)
  assert(Json.members(Json.array()).extent == 0)
  -- A marked array that holds a key no array has is mixed, as `encode`
  -- refuses it, and only a request for gaps lists a gap's keys.
  for _, stray in ipairs({ "x", 0, -1, 1.5, true }) do
    local odd: mut {any: any} = Json.array({ 1 }) as {any: any} -- declared: key_type*2 -- checked: cast_refused
    odd[stray] = 2
    local m = Json.members(odd)
    assert(m.layout == "mixed" and #m.keys == 0 and m.extent == 0, tostring(stray))
  end
  assert(#Json.members((assert(Json.decode_array("[1, null, 3]")))).keys == 0, "no gap keys unless asked")
  assert(#Json.members(assert(Json.decode_array("[1, null, 3]")), { gaps = true }).keys == 2)
  -- `rawlen` of this table is 3, and its keys are as many, but 5 lies past it.
  local bordered: mut {any: any} = { 1, 2, 3 } -- declared: key_type
  bordered[2] = nil
  bordered[5] = 5
  assert(Json.layout(bordered) == "hole", "a border is not the extent")
  local far = Json.members(Json.array({ [1 << 40] = 7 } as {any}) as {any: any}, { gaps = true }) -- declared: key_type -- checked: cast_refused*2
  assert(far.layout == "array" and far.extent == (1 << 40) and #far.keys == 1)
end

--- `check` agrees with `decode`, building nothing.
local function test_check_answers_as_decode_would()
  assert(assert(Json.check('{"a": [1, 2]}')) == true)
  local ok, err = Json.check('{"a": 1, "a": 2}')
  assert(not ok and tostring(err) == "json: duplicate key at line 1, column 10 (pointer \"/a\")", err)
  assert(Json.check('{"a": 1, "a": 2}', { duplicate_keys = true }))
  local _, deep = Json.check("[[1]]", { max_depth = 1 })
  assert(tostring(deep) == "json: JSON nests deeper than 1 level at line 1, column 2 (pointer \"/0\")", deep)
  local _, big = Json.check("1e400")
  assert(tostring(big):match("infinity"), big)
  assert(assert(Json.check("1e400", { big_numbers = true })), "the options are decode's")
  local strict, _ = Json.check("{a: 1}")
  assert(assert(Json.check("{a: 1}", { json5 = true })) and not strict)
  local _, bad = Json.check("[1,]")
  local _, decode_bad = Json.decode("[1,]")
  assert(tostring(bad) == tostring(decode_bad), "the message is decode's")
end

--- `format` writes the text again, keeping its order and its numbers'
--- text, and refuses what `decode` refuses.
local function test_format_keeps_order_and_numbers()
  local text = '{ "b" : 1.50, "a": [ ], "c": {"x": [123456789012345678901234567890, -0, "\\u00e9\\/"], "e": {}} }'
  assert(assert(Json.format(text)) == '{"b":1.50,"a":[],"c":{"x":[123456789012345678901234567890,-0,"\u{e9}/"],"e":{}}}',
    assert(Json.format(text)))
  assert(assert(Json.format(text, { layout = "expanded" })) == [[
{
  "b": 1.50,
  "a": [],
  "c": {
    "x": [
      123456789012345678901234567890,
      -0,
      "]] .. "\u{e9}" .. [[/"
    ],
    "e": {}
  }
}]], "laid out as encode lays out a value")
  assert(assert(Json.format('"x"')) == '"x"' and assert(Json.format(" null ")) == "null", "a scalar")
  assert(assert(Json.format('{"a": 1, "a": 2}', { duplicate_keys = true })) == '{"a":1,"a":2}',
    "each member of a key twice, in its place")
  local _, refused1 = Json.format('{"a": 1, "a": 2}')
  assert(tostring(refused1) == "json: duplicate key at line 1, column 10 (pointer \"/a\")")
  local _, deep = Json.format("[[1]]", { max_depth = 1 })
  assert(tostring(deep):match("^json: JSON nests deeper"), deep)
  local five = "// c\n{a: 0x1F, 'b': +1, c: .5, d: 5., e: -0x10, f: 1.50, g: -.5e3, h: +1e400, i: 5.E2, # h\n}"
  local formatted, _ = Json.format(five, { json5 = true, hash_comments = true })
  assert(formatted == '{"a":31,"b":1,"c":0.5,"d":5.0,"e":-16,"f":1.50,"g":-0.5e3,"h":1e400,"i":5.0E2}', formatted)
  for _, number in ipairs({ "1e400", "0x", "[0x]", "1E+-1", "1ee1", "[1.e]" }) do
    local five_too = number:match("x") ~= nil
    local _, refused = Json.format(number, { json5 = five_too })
    local _, decoded_err = Json.decode(number, { json5 = five_too })
    assert(refused ~= nil and tostring(refused) == tostring(decoded_err), number .. ": " .. tostring(refused) .. " vs " .. tostring(decoded_err))
  end
  assert(assert(Json.format("[0x10000000000000000, -0xFFFFFFFFFFFFFFFFFF]", { json5 = true })) ==
      "[18446744073709551616,-4722366482869645213695]", "a hexadecimal number past 64 bits keeps every digit")
  local _, refused2 = Json.format("{a: [1, NaN]}", { json5 = true })
  assert(tostring(refused2) == "json: cannot format NaN at pointer \"/a/1\"")
  local _, refused3 = Json.format("[-Infinity]", { json5 = true })
  assert(tostring(refused3) == "json: cannot format an infinite number at pointer \"/0\"")
  assert(assert(Json.format('["\\ud83d"]', { lone_surrogates = true })) == '["\u{fffd}"]')
end

--- An object with many keys is in the order of their UTF-16 too: a character past U+FFFF, whose surrogates are lower,
--- comes before U+FFFD.
local function test_canonical_orders_many_keys()
  local members: mut {string} = {}
  local want: mut {string} = {}
  for i = 60, 11, -1 do
    members[#members + 1] = '"k' .. tostring(i) .. '" : ' .. tostring(i)
  end
  for i = 11, 60 do
    want[#want + 1] = '"k' .. tostring(i) .. '":' .. tostring(i)
  end
  local text = '{"\u{fffd}": 1, ' .. table.concat(members, ", ") .. ', "\u{1f600}": 2}'
  local canonical = Json.canonical(text)
  assert(canonical == "{" .. table.concat(want, ",") .. ',"\u{1f600}":2,"\u{fffd}":1}', canonical)
end

--- RFC 8785's own example, its number samples (appendix B) and its key
--- order (section 3.2.3).
local function test_canonical_is_rfc_8785()
  local example = '{"numbers": [333333333.33333329, 1E30, 4.50, 2e-3, 0.000000000000000000000000001], ' ..
    '"string": "\\u20ac$\\u000F\\u000aA\'\\u0042\\u0022\\u005c\\\\\\"\\/", "literals": [null, true, false]}'
  assert(assert(Json.canonical(example)) == '{"literals":[null,true,false],"numbers":[333333333.3333333,1e+30,4.5,0.002,1e-27],' ..
      '"string":"\u{20ac}$\\u000f\\nA\'B\\"\\\\\\\\\\"/"}', assert(Json.canonical(example)))
  local samples: {Sample} = {
    { hex = "0000000000000000", canonical = "0" },
    { hex = "8000000000000000", canonical = "0" },
    { hex = "0000000000000001", canonical = "5e-324" },
    { hex = "8000000000000001", canonical = "-5e-324" },
    { hex = "7fefffffffffffff", canonical = "1.7976931348623157e+308" },
    { hex = "ffefffffffffffff", canonical = "-1.7976931348623157e+308" },
    { hex = "4340000000000000", canonical = "9007199254740992" },
    { hex = "c340000000000000", canonical = "-9007199254740992" },
    { hex = "4430000000000000", canonical = "295147905179352830000" },
    { hex = "44b52d02c7e14af5", canonical = "9.999999999999997e+22" },
    { hex = "44b52d02c7e14af6", canonical = "1e+23" },
    { hex = "44b52d02c7e14af7", canonical = "1.0000000000000001e+23" },
    { hex = "444b1ae4d6e2ef4e", canonical = "999999999999999700000" },
    { hex = "444b1ae4d6e2ef4f", canonical = "999999999999999900000" },
    { hex = "444b1ae4d6e2ef50", canonical = "1e+21" },
    { hex = "3eb0c6f7a0b5ed8c", canonical = "9.999999999999997e-7" },
    { hex = "3eb0c6f7a0b5ed8d", canonical = "0.000001" },
    { hex = "41b3de4355555553", canonical = "333333333.3333332" },
    { hex = "41b3de4355555554", canonical = "333333333.33333325" },
    { hex = "41b3de4355555555", canonical = "333333333.3333333" },
    { hex = "41b3de4355555556", canonical = "333333333.3333334" },
    { hex = "41b3de4355555557", canonical = "333333333.33333343" },
    { hex = "becbf647612f3696", canonical = "-0.0000033333333333333333" },
    { hex = "43143ff3c1cb0959", canonical = "1424953923781206.2" },
  }
  for _, sample in ipairs(samples) do
    local bits = (assert(math.tointeger(tonumber(sample.hex:sub(1, 8), 16))) << 32) |
      assert(math.tointeger(tonumber(sample.hex:sub(9), 16)))
    local f = string.unpack("<d", string.pack("<i8", bits))
    local got, _ = Json.canonical(("%.17g"):format(f))
    assert(got == sample.canonical, sample.hex .. ": " .. tostring(got))
  end
  local keys = '{"\\u20ac": 1, "\\r": 2, "\\ufb33": 3, "1": 4, "\\ud83d\\ude00": 5, "\\u0080": 6, "\\u00f6": 7}'
  assert(assert(Json.canonical(keys)) ==
      '{"\\r":2,"1":4,"\u{80}":6,"\u{f6}":7,"\u{20ac}":1,"\u{1f600}":5,"\u{fb33}":3}',
    "by UTF-16 code units: a pair sorts before U+FB33")
  assert(assert(Json.canonical("[1, 1.0, 1e0, 10E-1, 9007199254740993]")) == "[1,1,1,1,9007199254740992]",
    "every number is the double it reads as")
  assert(assert(Json.canonical('{"b": {"d": 1, "c": 2}, "a": []}')) == '{"a":[],"b":{"c":2,"d":1}}', "nested objects sort")
  local _, refused4 = Json.canonical('{"a": 1, "a": 2}')
  assert(tostring(refused4) == "json: duplicate key at line 1, column 10 (pointer \"/a\")",
    "a key twice has no canonical form")
  local _, big = Json.canonical("1e400")
  assert(tostring(big):match("infinity"), "nor a number past a double's range")
  assert(assert(Json.canonical("{a: 0x10, b: [.5]}", { json5 = true })) == '{"a":16,"b":[0.5]}')
  local _, refused5 = Json.canonical("NaN", { json5 = true })
  assert(tostring(refused5) == "json: cannot format NaN")
end

local function test_to_value_copies_a_decoded_document_by_kind()
  local got3, why3 = Json.to_value(decoded('{"name": "x", "n": 3, "f": 1.0, "ok": false, "tags": ["a", []], "o": {}}'))
  assert(got3 ~= nil, tostring(why3))
  local value = known_value(got3)
  assert(encoded(value) == '{"f":1.0,"n":3,"name":"x","o":{},"ok":false,"tags":["a",[]]}')
  local got4, why4 = Json.to_value(decoded("3"))
  assert(got4 ~= nil, tostring(why4))
  local n = known_value(got4)
  local got5, why5 = Json.to_value(decoded("3.0"))
  assert(got5 ~= nil, tostring(why5))
  local f = known_value(got5)
  assert(encoded(n) == "3" and encoded(f) == "3.0", "an integer stays apart from a float")
  local got6, why6 = Json.to_value("s")
  assert(got6 ~= nil, tostring(why6))
  local got7, why7 = Json.to_value(false)
  assert(got7 ~= nil, tostring(why7))
  assert(got6 == "s" and got7 == false)
  local got8, why8 = Json.to_value(Json.null)
  assert(got8 ~= nil, tostring(why8))
  assert(got8 == Json.null)
  local got9, why9 = Json.to_value(decoded('{"a": null}', { null_value = Json.null }))
  assert(got9 ~= nil, tostring(why9))
  local kept = known_value(got9)
  assert(encoded(kept) == '{"a":null}')
  local got10, why10 = Json.to_value(decoded("[]"))
  assert(got10 ~= nil, tostring(why10))
  assert(Json.is_array((known_value(got10))), "an empty array stays an array")
  local none: {string: Json.Value} = {}
  local got11, why11 = Json.to_value(none)
  assert(got11 ~= nil, tostring(why11))
  local object = known_value(got11)
  assert(not Json.is_array(object) and encoded(object) == "{}", "a table with no keys and no mark is an object")
  local got12, why12 = Json.to_value({ 1, 2 })
  assert(got12 ~= nil, tostring(why12))
  assert(Json.is_array((known_value(got12))), "an unmarked array is marked")
end

local function test_to_value_refuses_what_json_cannot_say_naming_where()
  local _, nothing = Json.to_value(nil)
  assert(tostring(nothing) == 'json: no value at pointer ""', nothing)
  local _, dropped = Json.to_value(decoded('{"a": [1, null, 3]}'))
  assert(tostring(dropped) == 'json: the array at pointer "/a" has a hole; fill it with Json.null (decode with null_value = Json.null keeps a null)', dropped)
  local _, fn = Json.to_value({ list = { print } })
  assert(tostring(fn) == 'json: the value at pointer "/list/0" is a function, which JSON cannot say', fn)
  local _, gap = Json.to_value({ [1] = 1, [3] = 3 })
  assert(tostring(gap) == 'json: the array at pointer "" has a hole; fill it with Json.null (decode with null_value = Json.null keeps a null)', gap)
  local _, nan = Json.to_value({ x = 0 / 0 })
  assert(tostring(nan) == 'json: the number at pointer "/x" is NaN or an infinity', nan)
  local _, inf = Json.to_value(-math.huge)
  assert(tostring(inf):find("NaN or an infinity", 1, true), inf)
  local _, bytes = Json.to_value({ ["a/b"] = "\xff" })
  assert(tostring(bytes) == 'json: the string at pointer "/a~1b" is not UTF-8', bytes)
  local _, key = Json.to_value({ ["\xff"] = 1 })
  assert(tostring(key) == 'json: a name at pointer "" is not UTF-8', key)
end

local function test_to_value_leaves_its_argument_alone()
  local source = decoded('{"a": [1, {"b": 2}]}')
  local got13, why13 = Json.to_value(source)
  assert(got13 ~= nil, tostring(why13))
  local copy = known_value(got13)
  assert(copy ~= source and same(source, decoded('{"a": [1, {"b": 2}]}')))
end

local function test_to_object_and_to_array_name_the_kind_they_wanted()
  local object = assert(Json.to_object(decoded('{"a": [1, {"b": null}]}')))
  assert(encoded(object) == '{"a":[1,{}]}')
  assert(encoded((assert(Json.to_object(decoded("{}"))))) == "{}")
  local items = assert(Json.to_array(decoded('[1, "x", {"k": true}]')))
  assert(encoded(items) == '[1,"x",{"k":true}]' and #items == 3)
  assert(Json.is_array((assert(Json.to_array(decoded("[]"))))), "an empty array stays an array")
  local _, array = Json.to_object(decoded("[1]"))
  assert(tostring(array) == "json: expected a JSON object, got array", array)
  local _, scalar = Json.to_object("x")
  assert(tostring(scalar) == "json: expected a JSON object, got string", scalar)
  local _, empty = Json.to_object(decoded("[]"))
  assert(tostring(empty) == "json: expected a JSON object, got array", empty)
  local _, object_for_array = Json.to_array(decoded('{"a": 1}'))
  assert(tostring(object_for_array) == "json: expected a JSON array, got object", object_for_array)
  local _, null = Json.to_array(nil)
  assert(tostring(null) == "json: expected a JSON array, got null", null)
  local _, inner = Json.to_object(decoded('{"a": [1, null, 3]}'))
  assert(tostring(inner):find('the array at pointer "/a" has a hole', 1, true), inner)
  local _, unmarked = Json.to_array({ a = 1 })
  assert(tostring(unmarked) == "json: expected a JSON array, got object", unmarked)
  local _, unmarked_empty = Json.to_array({ [1] = 1, [3] = 3 })
  assert(tostring(unmarked_empty):find("has a hole", 1, true), unmarked_empty)
  local _, bad_name = Json.to_object({ ["\xff"] = 1 })
  assert(tostring(bad_name) == 'json: a name at pointer "" is not UTF-8', bad_name)
  local _, bad_item = Json.to_array({ "ok", "\xff" })
  assert(tostring(bad_item) == 'json: the string at pointer "/1" is not UTF-8', bad_item)
  local _, nan = Json.to_object({ x = 0 / 0 })
  assert(tostring(nan) == 'json: the number at pointer "/x" is NaN or an infinity', nan)
  local _, holed = Json.to_array(decoded("[null, 1, null, null]"))
  assert(tostring(holed):find('the array at pointer "" has a hole', 1, true), holed)
end

--- What the Lua in `source`, which sees `Json`, returns; a chunk of Lua because the checker would not let a test name some of
--- what it builds or refuses.
local function lua_of(source: string): any, any
  local chunk = assert(load("local Json = ...\n" .. source))
  return chunk(Json)
end

--- The refusal [`Json.with_holes`] returns for the Lua in `source`.
local function with_holes_refusal(source: string): string
  local list, why = lua_of(source)
  assert(list == nil, "expected a refusal")
  assert(why ~= nil, "a refusal is a Failure")
  return tostring(why)
end

--- The array of `items` marked as one that may have holes, or a failed assertion naming the refusal.
local function holed<T>(items: {integer: T}): {integer: T}
  local list, err = Json.with_holes(items)
  assert(list ~= nil, "with_holes failed: " .. tostring(err))
  return list
end

local function test_with_holes_writes_each_hole_as_null_at_any_depth()
  local row = holed({ [1] = "a", [3] = "c" })
  assert(Json.is_array(row), "it is marked as an array")
  assert(row[1] == "a" and row[2] == nil and row[3] == "c", "the items stay at their positions")
  assert(encoded(row) == '["a",null,"c"]', encoded(row))
  assert(encoded({ list = row }) == '{"list":["a",null,"c"]}')
  local twice: {{integer: string}} = { row, row }
  assert(encoded({ twice }) == '[[["a",null,"c"],["a",null,"c"]]]', "at any depth")
  assert(encoded(holed({ [2] = true })) == "[null,true]", "a hole at the start")
  local nothing: {integer: integer} = {}
  assert(encoded(holed(nothing)) == "[]", "no item is `[]`, not `{}`")
end

local function test_with_holes_marks_the_table_it_is_given_so_its_length_follows_the_table()
  local items: mut {integer: string} = { [1] = "a", [2] = "b", [3] = "c" }
  local list = holed(items)
  assert(list == items, "it is the same table, not a copy")
  assert(encoded(list) == '["a","b","c"]')
  items[3] = nil
  assert(encoded(list) == '["a","b"]', "shrinking it shortens what it encodes as")
  items[5] = "e"
  assert(encode_failure(list):find("array with a hole", 1, true), "a hole made after it was marked is still refused")
end

local function test_with_holes_marks_a_table_with_no_hole_as_a_plain_array()
  local dense = holed({ [1] = "a", [2] = "b" })
  assert(Json.is_array(dense) and encoded(dense) == '["a","b"]')
  local grown, why = lua_of("local t = assert(Json.with_holes({ 'a', 'b' })); t[4] = 'd'; return Json.encode_any(t)")
  assert(grown == nil and tostring(why) == "json: cannot encode an array with a hole (index 3 is nil)", "as any array refuses a hole")
  local holey = lua_of("local t = assert(Json.with_holes({ [1] = 'a', [3] = 'c' })); t[5] = 'e'; return Json.encode_any(t)")
  assert(holey == '["a",null,"c",null,"e"]', "one that had a hole when marked still writes null")
end

--- A copy [`Json.set`] or [`Json.remove`] makes of an array marked as one
--- that may have holes keeps that mark, so its holes still write `null`.
local function test_a_changed_copy_of_an_array_with_holes_keeps_its_mark()
  local row = holed({ [1] = "a", [3] = "c" })
  local set, set_why = Json.set({ row = row }, { "row", 4 }, "d")
  assert(set ~= nil, set_why)
  assert(encoded(set) == '{"row":["a",null,"c","d"]}', encoded(set))
  local removed, removed_why = Json.remove(row, { 1 })
  assert(removed ~= nil, removed_why)
  assert(encoded(removed) == '[null,"c"]', encoded(removed))
  local plain, plain_why = Json.set(Json.array({ "a", "b" }), { 2 }, "c")
  assert(plain ~= nil, plain_why)
  assert(encoded(plain) == '["a","c"]', "a plain array's copy stays a plain array")
end

local function test_with_holes_refuses_a_key_below_1_naming_it()
  local _, zero = Json.with_holes({ [0] = "x" })
  assert(tostring(zero) == "json: an array with holes has keys from 1 up, not 0", tostring(zero))
  local _, negative = Json.with_holes({ [1] = "a", [-2] = "x" })
  assert(tostring(negative):find("not -2", 1, true), tostring(negative))
end

local function test_with_holes_refuses_a_table_that_has_a_metatable_without_raising()
  local why = with_holes_refusal("return Json.with_holes(setmetatable({ 'a' }, {}))")
  assert(why:find("metatable", 1, true), why)
  assert(with_holes_refusal("return Json.with_holes(Json.array({ 'a' }))"):find("metatable", 1, true))
end

local function test_an_array_with_holes_does_not_write_a_million_holes()
  local items: mut {integer: string} = { [1] = "a", [1 << 40] = "b" }
  local list = holed(items)
  local failed = encode_failure(list)
  assert(failed:find("more than 1048576 holes", 1, true) and failed:find("holds 2 items", 1, true), failed)
  assert(failed:find("use an object, or fill the holes", 1, true), failed)
  items[1 << 40] = nil
  items[1048578] = "b"
  assert(encoded(list):sub(1, 14) == '["a",null,null', "the most it may hold is written")
end

local function test_a_plain_array_still_refuses_a_hole()
  assert(encode_failure({ [1] = 1, [3] = 3 }):find("array with a hole (index 2 is nil)", 1, true))
  local plain = lua_of("local t = Json.array({ 1, 2, 3 }); t[2] = nil; return t")
  assert(encode_failure(plain):find("array with a hole (index 2 is nil)", 1, true), "so does a marked one")
end

local function test_decode_never_answers_an_array_that_may_have_holes()
  local dropped = assert(Json.decode_array('[1,null,3]'))
  assert(encode_failure(dropped):find("array with a hole", 1, true), "a decoded array with a dropped null")
  local whole = lua_of("local t = assert(Json.decode_array('[1,2]')); t[4] = 4; return t")
  assert(encode_failure(whole):find("array with a hole", 1, true), "refuses a hole made later")
end

local function test_to_value_and_to_array_refuse_an_array_with_a_hole_naming_where()
  local row = holed({ [1] = "a", [3] = "c" })
  local _, array = Json.to_array(row)
  assert(tostring(array):find('the array at pointer "" has a hole', 1, true), array)
  assert(tostring(array):find("fill it with Json.null", 1, true), "it says how to go on: " .. tostring(array))
  local _, value = Json.to_value({ list = row })
  assert(tostring(value):find('the array at pointer "/list" has a hole', 1, true), value)
  local full = assert(Json.to_array(holed({ [1] = "a", [2] = "b" })))
  assert(full[1] == "a" and full[2] == "b" and #full == 2, "with no hole it converts")
  local items: {integer: Json.Value} = { [1] = "a", [2] = Json.null, [3] = "c" }
  local filled = assert(Json.to_array(holed(items)))
  assert(encoded(filled) == '["a",null,"c"]', "a hole filled with Json.null converts")
end

local function test_to_value_refuses_a_table_that_holds_itself()
  local single: mut {Json.Value} = {}
  single[1] = single
  local _, one = Json.to_value(single)
  assert(tostring(one) == 'json: the table at pointer "/0" contains itself', one)
  local double: mut {Json.Value} = {}
  double[1] = double
  double[#double + 1] = double
  local _, two = Json.to_value(double)
  assert(tostring(two) == 'json: the table at pointer "/0" contains itself', two)
  local named: mut {string: Json.Value} = {}
  named["again"] = { named }
  local _, deep = Json.to_value(named)
  assert(tostring(deep) == 'json: the table at pointer "/again/0" contains itself', deep)
end

local function test_to_value_copies_a_shared_table_once()
  local pair: {Json.Value} = { 1 }
  local got14, why14 = Json.to_value({ pair, pair })
  assert(got14 ~= nil, tostring(why14))
  local twice = known_value(got14)
  assert(encoded(twice) == "[[1],[1]]")
  local copies = assert(Json.to_array(twice))
  assert(rawequal(copies[1], copies[2]), "the shared table is copied once")
  local node: {Json.Value} = { 1 }
  for _ = 1, 40 do
    node = { node, node }
  end
  local got15, why15 = Json.to_value(node)
  assert(got15 ~= nil, tostring(why15))
  local value = known_value(got15)
  assert(value ~= node)
  local top = assert(Json.to_array(value))
  assert(rawequal(top[1], top[2]), "the shared table below the top is copied once")
end

local wrapped = JsonFixture.wrapped

local function test_to_value_refuses_a_shared_table_reached_again_past_the_depth_limit()
  local shared: {Json.Value} = { 1 }
  -- Seen at depth 2, then again at depth 1001 (the root is depth 1): the copy made
  -- at 2 cannot stand there.
  local _, why = Json.to_value({ shared, wrapped(shared, 999) })
  assert(tostring(why):match("^json: nesting at pointer ending \"[%d/]+\" is deeper than 1000$"), why)
  local _, from_object = Json.to_object({ a = shared, b = wrapped(shared, 999) })
  assert(tostring(from_object):match("is deeper than 1000"), from_object)
end

local function test_to_value_reuses_a_shared_table_copied_as_deep_or_deeper()
  local shared: {Json.Value} = { 1 }
  -- Copied at depth 1000 first, then met at depth 2: it stands.
  local got16, why16 = Json.to_value({ wrapped(shared, 998), shared })
  assert(got16 ~= nil, tostring(why16))
  local value = known_value(got16)
  local down: mut {integer | string} = {}
  for i = 1, 999 do
    down[i] = 1
  end
  local deep, _ = Json.get(value, down)
  local shallow, _ = Json.get(value, { 2 })
  assert(rawequal(deep, shallow))
  -- Exactly at the limit is accepted from either side.
  local limit, limit_trouble = Json.to_value({ shared, wrapped(shared, 998) })
  assert(limit ~= nil, limit_trouble)
end

local function test_to_object_and_to_array_refuse_a_table_that_holds_itself()
  local list: mut {Json.Value} = {}
  list[1] = list
  list[#list + 1] = list
  local _, in_array = Json.to_array(list)
  assert(tostring(in_array) == 'json: the table at pointer "/0" contains itself', in_array)
  local map: mut {string: Json.Value} = {}
  map["me"] = map
  local _, in_object = Json.to_object(map)
  assert(tostring(in_object) == 'json: the table at pointer "/me" contains itself', in_object)
end

--- The text as a [`Json.Value`], nulls kept.
local function value_of(text: string): Json.Value
  local value, why = Json.to_value(decoded(text, { null_value = Json.null }))
  assert(value ~= nil, why)
  return value
end

local function paths(differences: {Json.Difference}): string
  local out: mut {string} = {}
  for _, difference in ipairs(differences) do
    out[#out + 1] = difference.path
  end
  return table.concat(out, " ")
end

local function nth(differences: {Json.Difference}, at: integer): Json.Difference
  local difference = differences[at]
  assert(difference ~= nil, "no difference " .. tostring(at))
  return difference
end

--- The message `run` raises, or "" when it does not raise.
local function raised(run: function(): {Json.Difference}): string
  local ok, why = pcall(run)
  return if ok then "" else tostring(why) end
end

local function test_diff_of_equal_values_is_empty_whatever_the_member_order()
  local want = value_of('{"a": 1, "b": [true, null, "x"], "c": {"d": {}}}')
  local got = value_of('{"c": {"d": {}}, "b": [true, null, "x"], "a": 1}')
  assert(#Json.diff(want, got) == 0)
  assert(#Json.diff("x", "x") == 0 and #Json.diff(Json.null, Json.null) == 0)
end

local function test_diff_names_each_difference_by_json_pointer()
  local want = value_of('{"users": [{"name": "ada", "role": "admin"}, {"name": "bob"}], "a/b": 1, "m~n": 2}')
  local got = value_of('{"users": [{"name": "ada", "role": "user"}, {"name": "bo"}, 3], "a/b": 2, "m~n": 2}')
  local differences = Json.diff(want, got)
  assert(paths(differences) == "/a~1b /users/0/role /users/1/name /users/2", paths(differences))
  assert(nth(differences, 1).want == 1 and nth(differences, 1).got == 2)
  assert(nth(differences, 2).want == "admin" and nth(differences, 2).got == "user")
  assert(nth(differences, 4).want == nil and nth(differences, 4).got == 3)
  -- Each path is one Json.from_pointer reads back.
  local steps = assert(Json.from_pointer(decoded('{"users": [{"role": 1}]}'), nth(differences, 2).path))
  assert(steps[1] == "users" and steps[2] == 1 and steps[3] == "role")
end

local function test_diff_tells_a_missing_member_from_a_null()
  local none: {string: Json.Value} = {}
  local differences = Json.diff({ a = Json.null }, none)
  assert(#differences == 1 and nth(differences, 1).path == "/a")
  assert(nth(differences, 1).want == Json.null and nth(differences, 1).got == nil)
  differences = Json.diff(none, { a = Json.null })
  assert(#differences == 1 and nth(differences, 1).want == nil and nth(differences, 1).got == Json.null)
end

local function test_diff_reports_a_change_of_kind_once_at_its_place()
  local differences = Json.diff({ a = { b = 1 } }, { a = Json.array({ 1 }) })
  assert(#differences == 1 and nth(differences, 1).path == "/a", paths(differences))
  differences = Json.diff({ a = "1" }, { a = 1 })
  assert(#differences == 1 and nth(differences, 1).want == "1" and nth(differences, 1).got == 1)
  differences = Json.diff({ a = 0 }, { a = false })
  assert(#differences == 1)
  -- An unmarked empty table is an object, as encode writes it.
  local none: {string: Json.Value} = {}
  differences = Json.diff({ a = none }, { a = Json.array() })
  assert(#differences == 1 and nth(differences, 1).path == "/a")
  assert(#Json.diff({ a = none }, { a = none }) == 0)
end

local function test_diff_compares_arrays_by_position_and_notes_a_longer_one()
  local differences = Json.diff(Json.array({ 1, 2, 3 }), Json.array({ 1, 3, 2, 4 }))
  assert(paths(differences) == "/1 /2 /3", paths(differences))
  assert(nth(differences, 3).want == nil and nth(differences, 3).got == 4)
  differences = Json.diff(Json.array({ 1, 2 }), Json.array({ 1 }))
  assert(#differences == 1 and nth(differences, 1).path == "/1")
  assert(nth(differences, 1).want == 2 and nth(differences, 1).got == nil)
end

local function test_diff_compares_numbers_by_value()
  assert(#Json.diff({ n = 1 }, { n = 1.0 }) == 0)
  assert(#Json.diff(value_of("[1, 0.5]"), value_of("[1e0, 5e-1]")) == 0)
  assert(#Json.diff(0.0, -0.0) == 0)
  assert(#Json.diff(1, 2) == 1 and #Json.diff(1, 1.5) == 1)
  -- 2^53 + 1 and 2^53 are the same double, as canonical writes them alike, but two integers.
  assert(assert(Json.canonical("[9007199254740993]")) == assert(Json.canonical("[9007199254740992]")))
  assert(#Json.diff(9007199254740993, 9007199254740992) == 1)
  assert(#Json.diff({ 9007199254740993 }, { 9007199254740992 }) == 1)
  assert(#Json.diff(0 / 0, 0 / 0) == 0 and #Json.diff(0 / 0, 1.0) == 1)
end

--- The number `text` spells, a [`Json.Number`] whatever its size.
local function spelled(text: string): Json.Number
  return (assert(Json.number(text)))
end

local function test_compare_numbers_is_exact()
  -- Each above the one before.
  local ascending: {string} = { "-1e999999999999999999999", "-18446744073709551617", "-18446744073709551616.5",
    "-18446744073709551616", "-1", "-0.1", "-1e-400", "0", "1e-999999999999999999999", "1e-999999999999999999", "1e-401", "0.09", "0.1", "0.10000000000000000001",
    "1", "10", "9223372036854775808", "18446744073709551616", "18446744073709551617", "1e400", "1.5e400",
    "1e999999999999999999", "1e999999999999999999999" }
  for i, a in ipairs(ascending) do
    for j, b in ipairs(ascending) do
      local want = if i < j then -1 elseif i > j then 1 else 0 end
      assert(Json.compare_numbers(spelled(a), spelled(b)) == want, a .. " against " .. b)
    end
  end
  for _, pair in ipairs({ { "0", "-0.00e5" }, { "1e3", "1000" }, { "0.0012", "12e-4" }, { "10.50", "1.05E+1" },
      { "100", "1e2" }, { "0.0001e4", "1" } }) do
    assert(Json.compare_numbers(spelled(pair[1]!), spelled(pair[2]!)) == 0, pair[1])
  end
  -- An exponent of 19 digits or more is read as 10^18, on each side of what 63 and 64 bits hold.
  for _, exponent in ipairs({ "1000000000000000000", "9223372036854775807", "9223372036854775808",
      "9999999999999999999", "18446744073709551616", "99999999999999999999" }) do
    assert(Json.compare_numbers(spelled("1e" .. exponent), spelled("1e5")) == 1, exponent)
    assert(Json.compare_numbers(spelled("-1e" .. exponent), spelled("1")) == -1, exponent)
    assert(Json.compare_numbers(spelled("1e-" .. exponent), spelled("1e-5")) == -1, exponent)
    assert(Json.compare_numbers(spelled("1e-" .. exponent), spelled("0")) == 1, exponent)
    assert(Json.compare_numbers(spelled("1e" .. exponent), spelled("1e1000000000000000000")) == 0, exponent)
  end
  assert(Json.compare_numbers(math.mininteger, spelled("-9223372036854775808")) == 0)
  assert(Json.compare_numbers(math.maxinteger, spelled("9223372036854775808")) == -1)
  assert(Json.compare_numbers(2.0 ^ 64, spelled("18446744073709551617")) == 0, "a float is compared as doubles are")
  assert(Json.compare_numbers(1, 1.5) == -1 and Json.compare_numbers(0 / 0, 1) == nil)
end

local function test_diff_raises_rather_than_loop_on_a_table_that_contains_itself()
  local loop: mut {string: Json.Value} = {}
  loop["again"] = loop
  assert(raised(function(): {Json.Difference} return Json.diff(loop, loop) end):find("json: diff: nesting", 1, true) ~= nil)
end

--- `levels` arrays inside one another around a 1.
local function nested(levels: integer, leaf: Json.Value): Json.Value
  local value = leaf
  for _ = 1, levels do
    value = Json.array({ value })
  end
  return value
end

local function test_diff_accepts_the_nesting_decode_accepts_and_no_more()
  assert(#Json.diff(nested(Json.depth_limit, 1), nested(Json.depth_limit, 1)) == 0)
  assert(#Json.diff(nested(Json.depth_limit, 1), nested(Json.depth_limit, 2)) == 1)
  local over = nested(Json.depth_limit + 1, 1)
  assert(raised(function(): {Json.Difference} return Json.diff(over, over) end):find("json: diff: nesting", 1, true) ~= nil)
  -- A difference of another kind at the limit is copied without raising either.
  assert(#Json.diff(nested(Json.depth_limit, 1), nested(Json.depth_limit, "x")) == 1)
end

--- The core tells a whole equal table at once, so the walk goes only
--- into the parts that differ, and still refuses what is not JSON
--- inside parts that are equal.
local function test_diff_skips_equal_tables_and_still_refuses_what_is_not_json()
  local text = '{"a":[1,2,{"b":null}],"c":{"d":"e","f":[]},"g":{},"h":1.0}'
  assert(#Json.diff(decoded(text)!, decoded(text)!) == 0)
  local changed = decoded('{"a":[1,2,{"b":null}],"c":{"d":"e","f":[]},"g":{},"h":1}')!
  assert(#Json.diff(decoded(text)!, changed) == 0, "1.0 and 1 are one number")
  local deep = Json.diff(decoded(text)!, decoded('{"a":[1,2,{"b":0}],"c":{"d":"e","f":[]},"g":{},"h":1}')!)
  assert(#deep == 1 and deep[1].path == "/a/2/b", "the one difference, deep inside")
  local kinds = Json.diff(decoded('{"f":[]}')!, decoded('{"f":{}}')!)
  assert(#kinds == 1 and kinds[1].path == "/f", "an empty array and an empty object differ")
  local ok, why = lua_of("local inside = { x = { y = { 1, a = 2 } } }; return pcall(Json.diff, inside, inside)")
  assert(ok == false and tostring(why):find("mixed keys", 1, true) ~= nil, tostring(why))
  -- A marked array holding a key that is not a position is mixed too.
  local marked_ok, marked_why = lua_of("local t = Json.array({ 1 }); t.x = 2; return pcall(Json.diff, { t }, { t })")
  assert(marked_ok == false and tostring(marked_why):find("mixed keys", 1, true) ~= nil, tostring(marked_why))
end

local function test_diff_compares_nan_and_infinities_without_failing()
  local nan = 0 / 0
  local inf = math.huge
  assert(#Json.diff({ a = { b = nan } }, { a = { b = nan } }) == 0)
  assert(#Json.diff(Json.array({ inf, -inf }), Json.array({ inf, -inf })) == 0)
  local differences = Json.diff({ a = { b = nan } }, { a = { b = 1 } })
  assert(paths(differences) == "/a/b", paths(differences))
  assert(nth(differences, 1).want ~= nth(differences, 1).want and nth(differences, 1).got == 1)
  assert(paths(Json.diff({ a = inf }, { a = -inf })) == "/a")
  assert(paths(Json.diff({ a = inf }, { a = nan })) == "/a")
  -- A subtree with a NaN in it is reported whole, at its own place.
  differences = Json.diff({ a = { b = nan } }, { a = "x" })
  assert(paths(differences) == "/a" and nth(differences, 1).got == "x")
end

--- Benches. One small object, an array of 1000 records, and a tweet-shaped object of 41 members.
local SMALL <const> = '{"id":42,"name":"cosmic","tags":["lua","teal"],"ok":true,"score":3.5,"owner":{"login":"x"}}'

--- The array of 1000 records the encode and decode benches share.
local function records(): Json.Value
  local out: mut {Json.Value} = {}
  for i = 1, 1000 do
    out[i] = { id = i, name = "user" .. tostring(i), email = "u" .. tostring(i) .. "@example.com",
      active = i % 2 == 0, score = i / 7, tags = Json.array({ "a", "b", "c" }) }
  end
  return Json.array(out)
end

--- Plain Lua tables of the same shape, built with no JSON call: the floor for the record benches.
local function bench_lua_build_1000_records(b: Bench.B)
  for _ = 1, b.n do
    local out: mut {Json.Value} = {}
    for i = 1, 1000 do
      out[i] = { id = i, name = "user", email = "u@example.com", active = true, score = 1.5, tags = { "a", "b", "c" } }
    end
  end
end

local function bench_decode_small(b: Bench.B)
  b.bytes = #SMALL
  for _ = 1, b.n do
    local _ = decoded(SMALL)
  end
end

local function bench_decode_1000_records(b: Bench.B)
  local text = assert(Json.encode(records()))
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = decoded(text)
  end
end

local function bench_encode_1000_records(b: Bench.B)
  local value = records()
  b.reset()
  for _ = 1, b.n do
    assert(Json.encode(value))
  end
end

--- A 64 KB string, mostly not ASCII, which the encoder checks is UTF-8 before it writes it.
local function bench_encode_utf8_64k(b: Bench.B)
  local text = string.rep("h\u{e9}llo w\u{f6}rld \u{6771}\u{4eac} \u{1f600} ", 2048)
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    assert(Json.encode(text))
  end
end

local function bench_encode_small(b: Bench.B)
  local value = decoded(SMALL)!
  b.reset()
  for _ = 1, b.n do
    assert(Json.encode(value))
  end
end

local function bench_to_value_1000_records(b: Bench.B)
  local value = records()
  b.reset()
  for _ = 1, b.n do
    assert(Json.to_value(value) ~= nil)
  end
end

--- An object of 41 members whose member `user` is one of 41 too, as a tweet is: each step of a Json.get
--- classifies the table it steps into.
local function tweet(): Json.Value
  local parts: mut {string} = {}
  for i = 1, 40 do
    parts[i] = ('"field%d":%d'):format(i, i)
  end
  local wide = "{" .. table.concat(parts, ",")
  return decoded(wide .. ',"user":' .. wide .. ',"screen_name":"cosmic"}}')!
end

--- A plain table of 41 members, not decoded, so it carries no layout mark.
local function tweet_user(): {string: Json.Value}
  local user: mut {string: Json.Value} = { screen_name = "cosmic" }
  for i = 1, 40 do
    user["field" .. tostring(i)] = i
  end
  return user
end

local function bench_get_2_steps_41_keys(b: Bench.B)
  local value = tweet()
  b.reset()
  for _ = 1, b.n do
    local got, why = Json.get(value, { "user", "screen_name" })
    if got ~= "cosmic" then error(tostring(why)) end
  end
end

--- An object of more than 32 members, which the encoder sorts off the stack.
local function bench_encode_41_keys(b: Bench.B)
  local user = tweet_user()
  b.reset()
  for _ = 1, b.n do
    assert(Json.encode(user))
  end
end

--- The same with keys of 48 bytes, which Lua does not intern.
local function bench_encode_41_long_keys(b: Bench.B)
  local user: mut {string: Json.Value} = {}
  for i = 1, 41 do
    user[("member_with_a_long_name_%024d"):format(i)] = i
  end
  b.reset()
  for _ = 1, b.n do
    assert(Json.encode(user))
  end
end

local function bench_layout_41_keys(b: Bench.B)
  local user = tweet_user()
  b.reset()
  for _ = 1, b.n do
    assert(Json.layout(user) == "object")
  end
end

local function bench_members_41_keys(b: Bench.B)
  local user = tweet_user()
  b.reset()
  for _ = 1, b.n do
    assert(#Json.members(user).keys == 41)
  end
end

--- A decoded record of 41 members, each an object, and a nested `user`, as a tweet is: walked, laid out and diffed.
local function tweet_record_text(): string
  local parts: mut {string} = {}
  for i = 1, 40 do
    parts[#parts + 1] = ('"k%d":{"a":%d,"b":"x"}'):format(i, i)
  end
  return "{" .. table.concat(parts, ",") .. ',"user":{"id":1,"name":"n","x":2,"y":3,"z":4,"w":5,"tags":["a","b","c"]}}'
end

--- Times Json.get of `path` in the tweet record.
local function getting(b: Bench.B, path: Json.Steps)
  local value = decoded(tweet_record_text())!
  b.reset()
  for _ = 1, b.n do
    local v, why = Json.get(value, path)
    if v == nil then error(tostring(why)) end
  end
end

local function bench_get_shallow(b: Bench.B) getting(b, { "k7" }) end
local function bench_get_user_name(b: Bench.B) getting(b, { "user", "name" }) end
local function bench_get_user_tags_3(b: Bench.B) getting(b, { "user", "tags", 3 }) end

--- Each of 1000 records asked for by its place, as a program does that keeps no row.
local function bench_get_a_name_of_each_record(b: Bench.B)
  local value = records()
  b.reset()
  for _ = 1, b.n do
    for i = 1, 1000 do
      if Json.get(value, { i, "name" }) == nil then error("a record has no name") end
    end
  end
end

local function bench_members_41_keys_decoded(b: Bench.B)
  local members_of = assert(Json.to_object(decoded(tweet_record_text())!))
  b.reset()
  for _ = 1, b.n do
    local _ = Json.members(members_of)
  end
end

local function bench_layout_41_keys_decoded(b: Bench.B)
  local members_of = assert(Json.to_object(decoded(tweet_record_text())!))
  b.reset()
  for _ = 1, b.n do
    local _ = Json.layout(members_of)
  end
end

local function bench_diff_equal_41_keys(b: Bench.B)
  local text = tweet_record_text()
  local one, other = decoded(text)!, decoded(text)!
  b.reset()
  for _ = 1, b.n do
    local _ = Json.diff(one, other)
  end
end

local function selecting(b: Bench.B, text: string)
  local value, query = records(), assert(Json.query(text))
  b.reset()
  for _ = 1, b.n do
    assert(#assert(Json.select(value, query)) == 1000)
  end
end

local function bench_select_each_id_below(b: Bench.B) selecting(b, "$..id") end
local function bench_select_each_name(b: Bench.B) selecting(b, "$[*].name") end

local function bench_decode_only_2_fields(b: Bench.B)
  local text = tweet_record_text()
  local opts: Json.DecodeOptions = { only = { { "user", "name" }, { "k7", "a" } } }
  b.bytes = #text
  for _ = 1, b.n do
    local _ = decoded(text, opts)
  end
end

--- The texts of the floats that are hard to write short: each power of two, whose neighbours are not equally far, each
--- power of ten, and the floats beside them. printf gives the nearest text of any count of digits.
local function test_a_float_is_written_with_the_fewest_digits()
  local function written(f: number)
    local text = Json.encode(f)!
    assert(tonumber(text) == f, text)
    local digits = text:match("^[%d.]+")!:gsub("%.", ""):gsub("^0+", ""):gsub("0+$", "")
    local count = #digits
    local nearest = ("%%.%de"):format(count - 1):format(f)
    -- The nearest text to a power of two can read back as the float just under it: 7.120236347223044e-307 does.
    if tonumber(nearest) == f then
      assert(nearest:match("^[%d.]+")!:gsub("%.", "") == digits, text .. " is not nearest, " .. nearest)
    end
    if count > 1 then
      local fewer = ("%%.%de"):format(count - 2):format(f)
      assert(tonumber(fewer) ~= f, text .. " is longer than " .. fewer)
    end
  end
  for exponent = -1074, 1023 do
    local f = 2.0 ^ exponent
    written(f)
    written(f + math.max(f * 2.0 ^ -52, 5e-324))
    if exponent > -1074 then written(f - math.max(f * 2.0 ^ -53, 5e-324)) end
  end
  for exponent = -323, 308 do
    local f = tonumber("1e" .. tostring(exponent))! * 1.0
    written(f)
    written(f * 1.1)
    written(f / 7 + 5e-324)
  end
  -- Floats that a small fault in the interval's ends or in the last bits of a power of ten writes otherwise, one
  -- halfway between two texts, and two powers of two.
  for wanted, f in pairs({
      ["207496569356339220000.0"] = 2.0749656935633922e+20, ["2.4131383841914878e23"] = 2.4131383841914878e+23,
      ["1264382429999070.8"] = 1264382429999070.8, ["5.5765343093869216e-273"] = 5.5765343093869216e-273,
      ["3.4208436402627665e-278"] = 3.4208436402627665e-278, ["9.326890203486481e-294"] = 9.326890203486481e-294,
      ["6.6538680076769594e-298"] = 6.6538680076769594e-298, ["7.120236347223045e-307"] = 2.0 ^ -1017,
      ["9.671406556917033e24"] = 2.0 ^ 83,
  }) do
    local text = Json.encode(f)!
    assert(text == wanted, text .. " for " .. wanted)
  end
  assert(Json.encode({ 0.0, -0.0, 100.0, 1.5, 1e20, 1e21, -1.5e21, 1e-6, 1e-7, 1.25e-10, 1e100 })! ==
      "[0.0,-0.0,100.0,1.5,100000000000000000000.0,1e21,-1.5e21,0.000001,1e-7,1.25e-10,1e100]")
  assert(Json.encode({ math.mininteger, math.maxinteger, 0, -7, 10, 100 })! ==
      "[-9223372036854775808,9223372036854775807,0,-7,10,100]")
end

--- A table of 1000 rows as JSON text.
local function table_text(): string
  local rows: mut {string} = {}
  for i = 1, 1000 do
    rows[i] = ('{"id":%d,"name":"user%d","score":%d.5,"at":{"x":%d,"y":%d},"tags":["a","b"]}'):format(i, i, i, i, -i)
  end
  return "[" .. table.concat(rows, ",") .. "]"
end

local function bench_format_expanded_1000_rows(b: Bench.B)
  local text = table_text()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Json.format(text, { layout = "expanded" })!
  end
end

local function bench_format_fractured_1000_rows(b: Bench.B)
  local text = table_text()
  b.bytes = #text
  b.reset()
  for _ = 1, b.n do
    local _ = Json.format(text, { layout = "fractured" })!
  end
end
