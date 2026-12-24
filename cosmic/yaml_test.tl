local Json = require("cosmic.json")
local Yaml = require("cosmic.yaml")

--- `text` read as YAML and written as JSON.
local function read(text: string, opts?: Yaml.Options): string
  local value, why = Yaml.decode(text, opts)
  assert(value ~= nil, why)
  return assert(Json.encode(value))
end

--- Why `text` is refused.
local function refusal(text: string, opts?: Yaml.Options): string
  local value, why = Yaml.decode(text, opts)
  assert(value == nil, ("%q is read"):format(text))
  return tostring(why)
end

--- Holds each text of `cases` to the JSON beside it.
local function all_read(cases: {string: string})
  for text, want in pairs(cases) do
    local got = read(text)
    assert(got == want, ("%q reads as %s, not %s"):format(text, got, want))
  end
end

--- Holds each text of `cases` to a refusal that holds the words beside it.
local function all_refused(cases: {string: string})
  for text, want in pairs(cases) do
    local got = refusal(text)
    assert(got:find(want, 1, true) ~= nil, ("%q is refused by %s, without %s"):format(text, got, want))
  end
end

local function test_a_workflow_reads()
  assert(read("name: ci\non:\n  push:\n    branches: [main]\njobs:\n  test:\n    runs-on: ubuntu-24.04\n" ..
      "    steps:\n    - uses: actions/checkout@v6  # the tree\n    - name: Run\n      run: |\n        make\n        make test\n") ==
      '{"jobs":{"test":{"runs-on":"ubuntu-24.04","steps":[{"uses":"actions/checkout@v6"},{"name":"Run","run":"make\\nmake test\\n"}]}},' ..
      '"name":"ci","on":{"push":{"branches":["main"]}}}')
end

local function test_a_plain_word_is_a_value_or_text()
  all_read{
    ["null"] = "null", ["~"] = "null", ["True"] = "true", ["false"] = "false", ["nil"] = '"nil"', ["y"] = '"y"',
    ["7"] = "7", ["-7"] = "-7", ["+7"] = "7", ["0"] = "0", ["0x1F"] = "31", ["0x7fffffffffffffff"] = "9223372036854775807",
    ["1.5"] = "1.5", [".5"] = "0.5", ["5."] = "5.0", ["1.5e+3"] = "1500.0", ["-1.0E-2"] = "-0.01",
    ["9223372036854775807"] = "9223372036854775807", ["2026-12-24"] = '"2026-12-24"', ["1.2.3"] = '"1.2.3"', ["+0o17"] = '"+0o17"', [".5e+3"] = "500.0", ["1_a"] = '"1_a"', ["_1"] = '"_1"',
    ["12:75"] = '"12:75"', ["1-2"] = '"1-2"', ["-"] = "[null]", ["-x"] = '"-x"', ["."] = '"."', ["+"] = '"+"', [".e+1"] = '".e+1"',
    ["10.0.0.1"] = '"10.0.0.1"', ["22:33:44:5a"] = '"22:33:44:5a"', ["a#b"] = '"a#b"', ["http://a.b/c"] = '"http://a.b/c"',
  }
  assert(Yaml.decode("null") == Json.null)
  assert(Yaml.decode("-.inf") == -math.huge)
  local nan = Yaml.decode(".nan")
  assert(nan is number and nan ~= nan)
  local large = Yaml.decode("18446744073709551616")
  assert(large is number and math.type(large) == "float")
end

local function test_a_word_that_readers_dispute_is_refused()
  all_refused{
    ["a: no"] = 'write false, or "no" for the text', ["[Yes]"] = "write true", ["OFF"] = "write false",
    ["010"] = "without the leading zero", ["-08"] = "without the leading zero", ["0o17"] = "in decimal", ["0b11"] = "in decimal",
    ["-0x1F"] = "in decimal", ["0x1_F"] = "in decimal", ["1_000"] = "without _", ["1_0.5"] = "without _",
    ["1e3"] = "as in 1.0e+3", ["1.5e3"] = "as in 1.0e+3", ["12e-3"] = "as in 1.0e+3", ["12:30"] = "in decimal", ["-.5"] = "a digit before the point", ["-.5e+3"] = "a digit before the point",
    [".5_0"] = "without _", ["1_0.5e+3"] = "without _", ["1._e+0"] = "without _", ["1:30.5_0"] = "in decimal",
    ["1:30:59"] = "in decimal", ["1_0:30"] = "in decimal", ["1:30:59.5"] = "in decimal", ["0x8000000000000000"] = "past 2^63 - 1", ["1.0e+400"] = "write .inf", ["-1.0e+400"] = "write -.inf", ["0x_"] = "in decimal", [("1"):rep(400)] = "past the largest",
  }
  -- In quotes, or as a key, each is text.
  all_read{ ["a: 'no'"] = '{"a":"no"}', ["on: 1\n010: 2"] = '{"010":2,"on":1}', ["{no: 1, 1e3: 2}"] = '{"1e3":2,"no":1}' }
end

local function test_what_is_left_out_says_what_to_write()
  all_refused{
    ["a: &x 1"] = "write the value out", ["a: *x"] = "write the value out", ["a: !!str 1"] = "leave the tag out",
    ["<<: {a: 1}"] = "write the keys out", ["a: {<<: {b: 1}}"] = "write the keys out", ["? a\n: 1"] = "marked by ?",
    ["[a: 1]"] = "write [{a: 1}]", ["[a]: 1"] = "a key is text", ["a: 1\n---\nb: 2"] = "a second document",
    ["%YAML 1.2\n---\na: 1"] = "take this line out", ["a:\n\tb: 1"] = "write spaces", ["-\ta: 1"] = "put it on the next one",
    ["a: 1\ra: 2"] = "carriage return", ["a: \1"] = "control character", ["a: \xFF"] = "not UTF-8",
    ["a: @b"] = "cannot open with @", ["a: b: c"] = "quote the value", ["a: - b"] = "a list item cannot stand here",
    ["a: 1\na: 2"] = 'the key "a" stands twice', ["{a: 1, 'a': 2}"] = 'the key "a" stands twice',
    ["a: 'x"] = "has no closing '", ['a: "x'] = 'has no closing "', ['"\\q"'] = "no such escape", ['"\\ud800"'] = "names no character",
    ['"\\x4"'] = "2 hexadecimal digits", ["a: [1, 2"] = "this [ is not closed", ["a: [1 2, 3}"] = "a , or ] is missing",
    ["{a}"] = "needs a colon, a space", ["{a:1}"] = "needs a colon, a space", ["[a,,b]"] = "take the comma out",
    ["a:\n|\n  x"] = "a block cannot open here", ["{a: |\n  x}"] = "cannot stand inside {}", ["[a,#b\n c]"] = "a space before its #", ["a: 1\n... x"] = "only a comment", ["a:\n    b: 1\n  c: 2"] = "indented by 2", ["- a\nb"] = "needs a - and a space",
    ["a: 'x'y"] = "more on the line", ["a: |x\n  b"] = "a block opens with", ["a: [\nb]"] = "needs more indentation",
    ["a:\n- {}\n b: 2"] = "indented by 1", ["a: x\n  b: y"] = "inside a value of several lines",
  }
end

local function test_text_in_quotes_and_blocks()
  all_read{
    ["'it''s'"] = '"it\'s"', ['"a\\tb\\x41\\u00e9\\U0001F600"'] = '"a\\tbA\u{E9}\u{1F600}"', ['"\\ud83d\\ude00"'] = '"\u{1F600}"',
    ['"a \\\n  b"'] = '"a b"', ["'a\n\n  b\n  c'"] = '"a\\nb c"', ["a: x\n  y\n\n  z"] = '{"a":"x y\\nz"}',
    ["|\n a\n  b\n\n"] = '"a\\n b\\n"', [">\n a\n b\n\n c\n"] = '"a b\\nc\\n"', ["|-\n a\n"] = '"a"', ["|+\n a\n\n"] = '"a\\n\\n"',
    ["a: |2\n    b\n"] = '{"a":"  b\\n"}', ["a: |\nb: 1"] = '{"a":"","b":1}', ["|\n a"] = '"a\\n"', ["a: | # c\n  b"] = '{"a":"b\\n"}',
    ["a: >\n  b\n    c\n  d\n"] = '{"a":"b\\n  c\\nd\\n"}',
  }
end

local function test_mappings_and_lists_nest()
  all_read{
    ["- - 1\n  - 2\n- a: 1\n  b: 2\n"] = '[[1,2],{"a":1,"b":2}]', ["a:\n- 1\nb:\n  - 2\n"] = '{"a":[1],"b":[2]}',
    ["a:\n\nb: # c\n"] = '{"a":null,"b":null}', ["-\n  a: 1\n-\n"] = '[{"a":1},null]', ["{a: , b: }"] = '{"a":null,"b":null}',
    ['{"a":1,"b":[true,null],}'] = '{"a":1,"b":[true,null]}', ["a: [\n  1,\n  2\n]\nb: {}"] = '{"a":[1,2],"b":{}}',
    ["--- # c\n[]\n...\n# end\n"] = "[]", ["\u{FEFF}a: 1\r\nb: |\r\n  c\r\n"] = '{"a":1,"b":"c\\n"}', [""] = "null",
    ["'a b' : 1\n\"c\": 2"] = '{"a b":1,"c":2}', ["[a, 'b', \"c\" ]"] = '["a","b","c"]',
  }
end

local function test_a_failure_names_the_place()
  assert(refusal("a: 1\n\u{E9}\u{E9}: @x\n"):find("^yaml: line 2, column 5: ") ~= nil)
  assert(refusal("\u{FEFF}a: @"):find("^yaml: line 1, column 4: ") ~= nil)
  assert(refusal("a: 1\n\u{FEFF}b: @"):find("^yaml: line 2, column 5: ") ~= nil)
  assert(refusal("a: 1\r\nb: no\r\n"):find("^yaml: line 2, column 4: ") ~= nil)
  assert(refusal("a:\n  b: [1,\n    2\n"):find("^yaml: line 2, column 6: this %[") ~= nil)
end

local function test_nesting_is_bounded()
  for _, piece in ipairs({ "[", "{a: ", "- " }) do
    assert(refusal(piece:rep(65)):find("nest deeper than 64", 1, true) ~= nil, piece)
    assert(refusal(piece:rep(100000), { max_depth = 1000 }):find("nest deeper than 1000", 1, true) ~= nil, piece)
  end
  assert(read(("- "):rep(64) .. "1") == ("["):rep(64) .. "1" .. ("]"):rep(64))
  assert(read("[[1]]", { max_depth = 2 }) == "[[1]]")
  assert(refusal("a: [[1]]", { max_depth = 2 }):find("nest deeper than 2", 1, true) ~= nil)
  for _, depth in ipairs({ 0, 1001 }) do
    local ok, why = pcall(Yaml.decode, "1", { max_depth = depth })
    assert(not ok and tostring(why):find("not 1 to 1000", 1, true) ~= nil)
  end
end

local function test_front_matter_is_split_from_its_text()
  local page = assert(Yaml.front_matter("---\r\ntitle: 'A: b'\r\ntags: [x]\r\n---\r\n# Hi\r\n---\r\n"))
  assert(Json.encode(assert(page.matter)) == '{"tags":["x"],"title":"A: b"}' and page.body == "# Hi\r\n---\r\n")
  local marked = assert(Yaml.front_matter("\u{FEFF}---\na: 1\n---\nx"))
  assert(assert(marked.matter)["a"] == 1 and marked.body == "x")
  local bare = assert(Yaml.front_matter("# Hi\n---\na: 1\n---\n"))
  assert(bare.matter == nil and bare.body == "# Hi\n---\na: 1\n---\n")
  local empty = assert(Yaml.front_matter("---\n---"))
  assert(empty.matter ~= nil and next(empty.matter) == nil and empty.body == "")
  local dashes = assert(Yaml.front_matter("---\na: '\n ---'\n---b: 1\n---\nz"))
  assert(Json.encode(assert(dashes.matter)) == '{"---b":1,"a":" ---"}' and dashes.body == "z")
end

local function test_a_mapping_is_asked_for()
  assert(assert(Yaml.decode_object("a: 1"))["a"] == 1)
  assert(next(assert(Yaml.decode_object("# nothing is set\n"))) == nil)
  for _, text in ipairs({ "[]", "x" }) do
    local map, why = Yaml.decode_object(text)
    assert(map == nil and tostring(why):find("not a mapping", 1, true) ~= nil, tostring(why))
  end
end

local function test_front_matter_that_is_not_one_is_refused()
  for text, want in pairs({
      ["---"] = "no later line", ["---\na: 1\n"] = "no later line that is --- closes it", ["---\n- 1\n---\n"] = "not a mapping",
      ["---\na: 1\nb: no\n---\n"] = "yaml: line 3, column 4: ",
  }) do
    local page, why = Yaml.front_matter(text)
    assert(page == nil and tostring(why):find(want, 1, true) ~= nil, tostring(why))
  end
end
