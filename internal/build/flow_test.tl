local flow = require("internal.build.flow")

local function formatted(text: string): string
  return (assert(flow.format(text)))
end

local function test_a_canonical_text_comes_back_byte_for_byte()
  local text = table.concat({
    "# a header",
    "",
    "{",
    "  name: \"ci\",",
    "",
    "  # the triggers",
    "  \"on\": {push: {branches: [\"main\"]}, workflow_dispatch: {}},",
    "  jobs: { # every job",
    "    a: {",
    "      \"runs-on\": \"x\", # the runner",
    "      steps: [",
    "        {run: \"echo #1 \\\"q\\\"\"},",
    "        # last",
    "      ],",
    "    },",
    "  },",
    "}",
    "# a footer",
    "",
  }, "\n")
  assert(formatted(text) == text, formatted(text))
end

local function test_layout_is_made_canonical()
  local text = table.concat({
    "{ 'x': 1 }",
  }, "\n")
  assert(flow.format(text) == nil, "a single-quoted string is refused")
  local messy = table.concat({
    "",
    "",
    "{\"name\":   \"ci\" ,  jobs: {},",
    "",
    "",
    "",
    "   \"plain\" : [ 1,2 , true, null ],   list: [",
    "  \"a\", \"b\"",
    "  ]  # after",
    "   , \"on\": \"\\u00e9\" }",
  }, "\n")
  local want = table.concat({
    "{",
    "  name: \"ci\",",
    "  jobs: {},",
    "",
    "  plain: [1, 2, true, null],",
    "  list: [",
    "    \"a\",",
    "    \"b\",",
    "  ], # after",
    "  \"on\": \"é\",",
    "}",
    "",
  }, "\n")
  local got = formatted(messy)
  assert(got == want, got)
  assert(formatted(got) == got)
end

local function test_what_it_cannot_lay_out_is_refused()
  for _, text in ipairs({
      "{a: # between\n 1}",
      "{a 1}",
      "{a: 1 b: 2}",
      "{a: [1}",
      "{a: 1} x",
      "",
  }) do
    local out, why = flow.format(text)
    assert(out == nil and why:match("^line %d+: ") ~= nil, ("%q: %s"):format(text, tostring(out)))
  end
end

local function test_keys_are_bare_only_where_yaml_reads_them_as_text()
  assert(flow.bare("name") and flow.bare("merge_group"))
  assert(not flow.bare("on") and not flow.bare("Yes") and not flow.bare("runs-on") and not flow.bare("1a"))
end

local function test_flow_style_is_told_from_block_style()
  assert(flow.is_flow("# c\n\n{a: 1}\n"))
  assert(not flow.is_flow("# c\na: 1\n"))
end

local function test_problems_names_what_the_readers_read_apart()
  local cases: {string: string} = {
    ["{a: 'x'}"] = "single-quoted",
    ["{a: 1} // c"] = "// comment",
    ["{a: 1} /* c */"] = "/* comment",
    ["{a: 1}# c"] = "right after a token",
    ["{a: 1}\t# c"] = 'the character "\\9"',
    ['{a:"x"}'] = "no space after",
    ['{"a"\n: 1}'] = "another line than its key",
    ['{on: "x"}'] = "the bare key on",
    ['{NULL: "x"}'] = "the bare key NULL",
    ['{"a": x}'] = "the bare value x",
    ['{"a": 0x1F}'] = "the bare value 0x1F",
    ['{"a": NaN}'] = "the bare value NaN",
    ['{"a": 1.5}'] = "the bare value 1.5",
    ['{"a": 1234567890123456}'] = "the bare value 1234567890123456",
    ['{"a": "\\\'"}'] = "the escape \\'",
    ['{"a": "x\\\ny"}'] = "the escape \\\n",
    ['{"a": "\\N"}'] = "the escape \\N",
    ['{"a": "\\U0001F600"}'] = "the escape \\U",
    ['{"a": "\\u00"}'] = "the escape \\u",
    ['{"a": 1, "a": 2}'] = "the key a twice",
    ['{a: 1, "a": 2}'] = "the key a twice",
    ["{\\u0061: 1}"] = 'the character "\\\\"',
    ['{\t"a": 1}'] = 'the character "\\9"',
    ['{"a": *x}'] = 'the character "*"',
    ["{\n# c\r\"a\": 1}"] = "a \\r alone",
    ["{\n# c\u{2028}\"a\": 1}"] = "U+2028",
    ["{\n# c\u{85}\"a\": 1}"] = "U+0085",
    ['{"a": "x\u{2029}y"}'] = "U+2029",
    ['{"a": "x\x7fy"}'] = "U+007F",
    ['{"a": "x\u{FFFE}"}'] = "U+FFFE",
    ["{\n# \x01\n}"] = "U+0001",
    ['{"a": "\xff"}'] = "not UTF-8",
    ['{"a": "\\uD83D\\uDE00"}'] = "the escape \\uD83D",
    ['{"a": \u{e9}}'] = 'the character \\xC3',
  }
  for text, want in pairs(cases) do
    local got = flow.problems(text)
    assert(#got >= 1 and got[1]:find(want, 1, true) ~= nil, text .. ": " .. table.concat(got, "; "))
  end
  local fine = '# lead \u{2014} \u{2192} \u{2026}\r\n{\n  "on": {push: {}}, # after\n  a: [true, false, null, 0, -12, 123456789012345,],\n' ..
    '  b: "it\'s # not a comment: //, \\"quoted\\" \\u00e9\\n",\n  "c-d": {a: "x:y"},\n  e: [{a: 1}, {a: 2}],\n}\n'
  local none = flow.problems(fine)
  assert(#none == 0, table.concat(none, "; "))
  local got = flow.problems('{\n  a: 1,\n  b: x,\n}')
  assert(got[1] == "line 3: the bare value x: quote it, or write a decimal integer of at most 15 digits", got[1])
end

--- A string is written with each character the subset refuses raw kept
--- as an escape, which YAML reads as that character and not as a line
--- break or a space.
local function test_characters_yaml_reads_otherwise_stay_escaped()
  for _, escape in ipairs({ "\\u2028", "\\u2029", "\\u0085", "\\u007f", "\\u009b", "\\ufeff", "\\uffff" }) do
    local text = '{\n  a: "x' .. escape .. 'y",\n}\n'
    assert(formatted(text) == text, formatted(text))
  end
  assert(formatted('{a: "\\u00e9"}\n') == '{a: "\u{e9}"}\n')
end

--- Nothing the layout would drop or read otherwise is written: a comment
--- after a key with a blank line before it, text outside the subset, and
--- nesting past what `cosmic.json` reads.
local function test_what_would_be_lost_is_refused()
  local out, why = flow.format("{\n  a:\n\n  # kept?\n  1,\n}\n")
  assert(out == nil and why:find("between a key and its value", 1, true) ~= nil, tostring(why))
  out, why = flow.format("{a:1}\n")
  assert(out == nil and why:find("no space after", 1, true) ~= nil, tostring(why))
  out, why = flow.format("{a: foo}\n")
  assert(out == nil and why:find("the bare value foo", 1, true) ~= nil, tostring(why))
  out, why = flow.format(string.rep("[", 100) .. string.rep("]", 100) .. "\n")
  assert(out == nil and why:find("nested deeper", 1, true) ~= nil, tostring(why))
  local ok = pcall(flow.format, string.rep("[", 300000)) -- checked: alternatives_as_value
  assert(ok, "deep nesting is refused, not raised")
end

local function test_a_comment_after_the_root_keeps_its_line()
  local text = "{a: 1} # c\n"
  assert(formatted(text) == text, formatted(text))
end

local function test_values_the_subset_cannot_hold_are_refused()
  local out, why = flow.format('{"<<": {a: 1}}\n')
  assert(out == nil and why:find("merge", 1, true) ~= nil, tostring(why))
  out, why = flow.format('{a: "x\ty"}\n')
  assert(out == nil and why:find("a tab in a string", 1, true) ~= nil, tostring(why))
  out, why = flow.format("{\n  a: 1 # c1\n  , # c2\n  b: 2,\n}\n")
  assert(out == nil and why:find("on a line of its own", 1, true) ~= nil, tostring(why))
  assert(#flow.comments("# a\n{b: \"# no\"} # c\n") == 2)
end
