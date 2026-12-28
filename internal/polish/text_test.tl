local Test = require("cosmic.test")
local Text = require("internal.polish.text")

Test.policy({})

local function units(path: string, lines: {string}): {Text.Unit}, string
  local source = table.concat(lines, "\n")
  return Text.units(path, source), source
end

local function test_markdown_prose_leaves_code_headings_and_definitions_out()
  local got, source = units("a.md", { "# a heading", "", "One line", "of text.", "", "- An item.", "", "```sh", "cosmic a b",
    "```", "", "After it.", "", "[`x`]: x.tl" })
  assert(#got == 2)
  local first, second = assert(got[1]), assert(got[2])
  assert(first.text == "One line\nof text.\n\n- An item." and first.line == 3 and first.kind == "doc")
  assert(first.near:find("cosmic a b", 1, true) ~= nil)
  assert(second.text == "After it.")
  for _, unit in ipairs(got) do
    assert(source:sub(unit.first, unit.last) == unit.text)
  end
end

local function test_teal_prose_is_comments_and_sentences()
  local got, source = units("a.tl", { "--- Reads the whole file.", "--- @public", "local x = 1 -- checked: map_field",
    "  -- A note about", "  -- the next line.", 'error("the file is gone")', 'local q = "SELECT a FROM b"',
    'local k = "two words"' })
  assert(#got == 3)
  local doc, note, message = assert(got[1]), assert(got[2]), assert(got[3])
  assert(doc.text == "Reads the whole file." and doc.lead == "---")
  assert(note.text == "A note about\nthe next line." and note.lead == "  --")
  assert(source:sub(note.first, note.last) == "  -- A note about\n  -- the next line.")
  assert(message.kind == "message" and source:sub(message.first, message.last) == "the file is gone")
end

local function test_a_comment_is_laid_out_with_its_lead()
  local got = units("a.tl", { "  --- Some words here." })
  local unit = assert(got[1])
  local laid = Text.laid(unit, "First. " .. string.rep("a ", 200) .. "\n\n- One.\n- Two.")
  local lines: mut {string} = {}
  for line in laid:gmatch("[^\n]+") do
    assert(#line <= 118 and line:find("^  %-%-%-") ~= nil, line)
    lines[#lines + 1] = line
  end
  assert(lines[#lines] == "  --- - Two." and lines[#lines - 2] == "  ---")
end

local function test_wrapping_keeps_code_spans_whole_and_starts_no_list()
  local got = units("a.md", { "Some words here." })
  local unit = assert(got[1])
  local before = string.rep("x", 66)
  assert(Text.laid(unit, before .. " `a b c d e f`") == before .. "\n`a b c d e f`")
  assert(Text.laid(unit, before .. " xxxxx - more") == before .. " xxxxx -\nmore")
end

local function test_a_change_of_a_fact_is_refused()
  local got = units("a.md", { "Run `cosmic fix` at path 3 times; see [the doc](a.md)." })
  local unit = assert(got[1])
  assert(Text.refusal(unit, "See [the doc](a.md). Run `cosmic fix` at `path` 3 times.") == nil)
  local function refused(new: string, part: string)
    local why = Text.refusal(unit, new)
    assert(why ~= nil and why:find(part, 1, true) ~= nil, tostring(why))
  end
  refused("Run it at path 3 times; see [the doc](a.md).", "code spans")
  refused("Run `cosmic fix` or `cosmic test` at path 3 times; see [the doc](a.md).", "code spans")
  refused("Run `cosmic fix` at path 4 times; see [the doc](a.md).", "numbers")
  refused("Run `cosmic fix` at path 3 times.", "links")
  refused("  ", "empty")
end

local function test_a_message_keeps_its_directives_quotes_and_ends()
  local got = units("a.tl", { [[error("no such file: %s in %d\n ")]] })
  local unit = assert(got[1])
  assert(Text.refusal(unit, [[the file %s is not in %d\n ]]) == nil)
  assert(Text.refusal(unit, [[%d has no file %s\n ]]) ~= nil)
  assert(Text.refusal(unit, [[the file %s is not in %d\n]]) ~= nil)
  assert(Text.refusal(unit, [[no such file %s in %d\n\ ]]) ~= nil)
  assert(Text.refusal(unit, [[the file %s is not (in %d\n ]]) ~= nil)
  assert(Text.refusal(unit, [[the "file" %s is not in %d\n ]]) ~= nil)
end

local function test_front_matter_rules_banners_and_code_are_not_prose()
  local got = units("a.md", { "---", "name: a skill of mine", "---", "", "A title here", "============", "", "~~~", "some code here",
    "~~~", "- An item.", "", "      code  in it", "", "## head", "", "    code  after it", "", "The end of it." })
  local texts: mut {string} = {}
  for _, unit in ipairs(got) do
    texts[#texts + 1] = unit.text
  end
  assert(table.concat(texts, "/") == "A title here/- An item./The end of it.", table.concat(texts, "/"))
  got = units("a.tl", { "-- ----------", "-- A banner of words", "-- ----------", "-- checked: map_field, nil_not_allowed",
    "-- why it is held", "local x = 1" })
  assert(#got == 2 and assert(got[1]).text == "A banner of words" and assert(got[2]).text == "why it is held")
  assert(#units("a.md", { "Some words here.\r", "More." }) == 0)
end

local function test_numbers_and_directives_are_compared_whole()
  local got = units("a.md", { "Wait 5 of 15 seconds, once internal/ci/cosmic-driver.pin names it." })
  local unit = assert(got[1])
  assert(Text.refusal(unit, "Wait 15 seconds, once internal/ci/cosmic-driver.pin names it.") ~= nil)
  assert(Text.refusal(unit, "Wait 5 of 15 seconds until the pin names it.") ~= nil)
  assert(Text.refusal(unit, "Wait 5 of 15 seconds \u{2014} once internal/ci/cosmic-driver.pin names it.") ~= nil)
  got = units("a.tl", { [[error("the size is %5d bytes")]] })
  assert(Text.refusal(assert(got[1]), "the size is %5s bytes") ~= nil)
  assert(Text.refusal(assert(got[1]), "%5d bytes is the size") == nil)
end

local function test_a_number_that_starts_a_line_of_a_paragraph_is_no_item()
  local got = units("a.md", { "The least is 1. Some words." })
  local unit = assert(got[1])
  assert(Text.laid(unit, "The least is\n1. Some words.") == "The least is 1. Some words.")
  assert(Text.laid(unit, "Steps:\n1. One.\n2. Two.") == "Steps:\n1. One.\n2. Two.")
  assert(Text.laid(unit, "- Say `a\n  b` here.") == "- Say `a b` here.")
end

local function test_edits_go_to_their_place_and_leave_the_rest()
  local source = "-- One note of three.\nlocal a = 1\n-- One note of three.\nerror('the file is gone')\n"
  local function edit(line: integer, kind: string, old: string, new: string): Text.Edit
    return { path = "a.tl", line = line, kind = kind, old = old, new = new }
  end
  local done = Text.applied("a.tl", source, {
    edit(3, "comment", "One note of three.", "A note."),
    edit(9, "message", "the file is gone", "the file does not exist"),
    edit(4, "message", "no such words", "other words"),
  })
  assert(done.text == "-- One note of three.\nlocal a = 1\n-- A note.\nerror('the file does not exist')\n", done.text)
  assert(#done.left == 1 and assert(done.left[1]):find("a.tl:4: ", 1, true) == 1)
  -- An edit changed by hand is held to the same rules.
  done = Text.applied("a.tl", source, { edit(4, "message", "the file is gone", "the file isn't there") })
  assert(done.text == source and #done.left == 1)
end

local function test_a_code_span_ends_at_as_many_backticks()
  local got = units("a.md", { "Each of `` a`b  c `` and `d` is code." })
  local unit = assert(got[1])
  assert(Text.refusal(unit, "`d` and `` a`b  c `` are code.") == nil)
  assert(Text.refusal(unit, "`d` and `` a`b c `` are code.") ~= nil)
end

local function test_code_after_a_list_is_not_prose()
  local got = units("a.tl", { "--- Two ways:", "--- - One way.", "---   Its rest.", "---", "---     local a = 1", "---     local b = read(the, whole, file)",
    "return {}" })
  assert(#got == 1 and assert(got[1]).text == "Two ways:\n- One way.\n  Its rest.", assert(got[1]).text)
end

local function test_a_long_run_is_cut_at_a_blank_line()
  local got = units("a.md", { string.rep("word ", 201) .. "here.", "", "  - still", "", "Next one here." })
  assert(#got == 2 and assert(got[2]).text == "Next one here.")
end
