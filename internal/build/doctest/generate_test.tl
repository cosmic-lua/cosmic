--- [`internal.build.doctest.generate`] needs no compiler capsule: it turns a
--- `{markdown.Block}` list into a Teal source string and never asks
--- whether that string type-checks. These tests build blocks by hand and
--- check the generated text and the grammar errors;
--- [`internal.build.doctest.markdown_test`] covers the fence parsing.
local markdown = require("internal.build.doctest.markdown")
local generate = require("internal.build.doctest.generate")
local doctest = require("internal.build.doctest")

local type Block = markdown.Block
local type Modifiers = markdown.Modifiers

local function mods(continued: boolean, file: string?,
                    skip: string?): Modifiers
  return { continue = continued, file = file, skip = skip }
end

local function block(lang: string, content: string, m: Modifiers): Block
  return { lang = lang, modifiers = m, content = content, line = 1 }
end

local no_mods = mods(false, nil, nil)

local function test_a_bare_example_with_no_output_is_named_example_n()
  local blocks: {Block} = { block("teal", "local x = 1", no_mods) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("local function example_1(tmp: string)", 1, true) ~= nil,
    "got:\n" .. code)
  assert(code:find("local _ = example_1", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local x = 1", 1, true) ~= nil, "got:\n" .. code)
end

--- An example with output calls the global `print`, as a reader's program does: the generator catches descriptor 1 and
--- declares no `print` of its own, so the checker reads the example as written.
local function test_the_capture_of_an_example_s_output_leaves_print_the_global()
  local blocks: {Block} = {
    block("teal", 'print("hi")', no_mods),
    block("output", "hi", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("local __doctest_get = __doctest_capture()", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("__doctest_sys.dup2(file, 1)", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local print", 1, true) == nil, "got:\n" .. code)
end

local function test_an_example_with_output_is_named_test_n_and_asserts()
  local blocks: {Block} = {
    block("teal", 'print("hi")', no_mods),
    block("output", "hi", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("local function test_1(tmp: string)", 1, true) ~= nil,
    "got:\n" .. code)
  assert(code:find("local function __doctest_capture", 1, true) ~= nil,
    "got:\n" .. code)
  assert(code:find('__doctest_want = "hi"', 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local _ = example_1", 1, true) == nil,
    "a runnable example must not also get the compile-only marker")
end

local function test_a_second_example_continues_the_shared_numbering()
  local blocks: {Block} = {
    block("teal", "local x = 1", no_mods),
    block("teal", "local y = 2", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("example_1", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("example_2", 1, true) ~= nil, "got:\n" .. code)
end

local function test_continue_appends_to_the_open_example_not_a_new_one()
  local blocks: {Block} = {
    block("teal", "local x = 1", no_mods),
    block("teal", "print(x)", mods(true, nil, nil)),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("example_2", 1, true) == nil,
    "a continue block must not open a second example:\n" .. code)
  assert(code:find("local x = 1", 1, true) ~= nil)
  assert(code:find("print(x)", 1, true) ~= nil)
end

local function test_continue_with_nothing_open_is_refused()
  local blocks: {Block} = { block("teal", "print(a)", mods(true, nil, nil)) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code == nil, "expected a lone continue block to be refused")
  assert(trouble:find("no open example", 1, true) ~= nil, "got: " .. trouble)
end

local function test_output_with_nothing_open_is_refused()
  local blocks: {Block} = { block("output", "hi", no_mods) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code == nil, "expected a lone output block to be refused")
  assert(trouble:find("must immediately follow an example", 1, true) ~= nil,
    "got: " .. trouble)
end

local function test_a_skip_block_produces_a_comment_and_no_function()
  local blocks: {Block} = { block("teal", 'print("no")', mods(false, nil, "intended")) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("-- skipped: intended", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local function", 1, true) == nil, "got:\n" .. code)
end

local function test_a_shebang_line_is_skipped_regardless_of_its_tag()
  local blocks: {Block} = { block("teal", "#!/usr/bin/env cosmic\nprint(1)", no_mods) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("-- skipped:", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local function", 1, true) == nil, "got:\n" .. code)
end

local function test_a_shebang_inside_a_file_block_is_not_a_skip()
  local blocks: {Block} = {
    block("teal", "#!/usr/bin/env cosmic\nprint(1)", mods(false, "run.sh", nil)),
    block("teal", 'print("entry")', no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("-- skipped:", 1, true) == nil, "got:\n" .. code)
  assert(code:find("__doctest_write(tmp,", 1, true) ~= nil, "got:\n" .. code)
end

local function test_a_dangling_file_block_is_refused()
  local blocks: {Block} = { block("teal", "content", mods(false, "run.sh", nil)) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code == nil, "expected a dangling file= block to be refused")
  assert(trouble:find("no entry block to attach it to", 1, true) ~= nil,
    "got: " .. trouble)
end

local function test_a_file_block_after_the_entry_still_attaches_to_it()
  local blocks: {Block} = {
    block("teal", 'print("entry")', no_mods),
    block("teal", "return 1", mods(false, "a.tl", nil)),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  local at_write = code:find("__doctest_write(tmp, \"a.tl\"", 1, true)
  local at_entry = code:find('print("entry")', 1, true)
  assert(at_write ~= nil and at_entry ~= nil, "got:\n" .. code)
  assert(at_write < at_entry,
    "expected the file to still be written before the entry runs:\n" .. code)
end

local function test_a_file_block_after_the_entry_still_reaches_output()
  local blocks: {Block} = {
    block("teal", 'print("entry")', no_mods),
    block("teal", "return 1", mods(false, "a.tl", nil)),
    block("output", "entry", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("local function test_1(tmp: string)", 1, true) ~= nil,
    "expected a file= block after the entry to still let 'output' attach " ..
      "to the same example:\n" .. tostring(code))
end

local function test_a_multi_file_example_writes_every_file_before_the_entry()
  local blocks: {Block} = {
    block("teal", "return 1", mods(false, "a.tl", nil)),
    block("teal", "return 2", mods(false, "b.tl", nil)),
    block("teal", 'print("entry")', no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  local at_a = code:find("__doctest_write(tmp, \"a.tl\"", 1, true)
  local at_b = code:find("__doctest_write(tmp, \"b.tl\"", 1, true)
  local at_entry = code:find('print("entry")', 1, true)
  assert(at_a ~= nil and at_b ~= nil and at_entry ~= nil, "got:\n" .. code)
  assert(at_a < at_entry and at_b < at_entry,
    "expected both files written before the entry runs:\n" .. code)
end

local function test_no_example_needs_no_helpers_at_all()
  local blocks: {Block} = { block("text", "just prose", no_mods) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("require(\"cosmic.fs\")", 1, true) == nil, "got:\n" .. code)
  assert(code:find("__doctest_capture", 1, true) == nil, "got:\n" .. code)
end

--- The generated file names each example's line in the doc, which the
--- build shows in place of the generated file's own lines.
local function test_each_example_names_its_doc_line()
  local first = block("teal", "local x = 1", no_mods)
  local second = block("teal", 'print("hi")', no_mods)
  second.line = 12
  local blocks: {Block} = { first, second, block("output", "hi", no_mods) }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find("\n-- line example_1 1\n", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("\n-- line test_2 12\n", 1, true) ~= nil, "got:\n" .. code)
end

--- A doc's `policy` line becomes its module's top-level declaration,
--- which the build reads as a test module's; a second is refused.
local function test_a_docs_policy_becomes_its_declaration()
  local blocks: mut {Block} = {
    { lang = "policy", modifiers = no_mods, content = "env = { \"A\" }", line = 3 },
    block("teal", "local x = 1", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find('\nlocal __doctest_test = require("cosmic.test")\n' ..
      "-- policy 3\n__doctest_test.policy { env = { \"A\" } }\n", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local function example_1", 1, true) ~= nil, "got:\n" .. code)
  blocks[#blocks + 1] = { lang = "policy", modifiers = no_mods, content = "env = { \"A\" }", line = 9 }
  local again, again_trouble = generate.from_blocks(blocks, "fixture.md")
  assert(again == nil, "a second declaration was taken")
  assert(again_trouble == "line 9: a doc declares its policy once; line 3 did already",
    again_trouble)
end

--- A doc's `policy` line stands between the braces of one table
--- literal or is refused: nothing in it closes the literal early or
--- swallows its close.
local function test_a_docs_policy_line_that_would_escape_its_literal_is_refused()
  local record Refusal
    content: string
    says: string
  end
  local cases: {Refusal} = {
    { content = "tmp = true }, _x = { env = { \"A\"", says = "closes a brace it never opened" },
    { content = "env = { \"A\"", says = "leaves a brace open" },
    { content = "tmp = true -- }", says = "holds a comment" },
    { content = "env = { [[a}]] }", says = "holds a long bracket" },
    { content = "env = { \"a }", says = "leaves a string open" },
  }
  for _, case in ipairs(cases) do
    local blocks: {Block} = {
      { lang = "policy", modifiers = no_mods, content = case.content, line = 4 },
      block("teal", "local x = 1", no_mods),
    }
    local code, trouble = generate.from_blocks(blocks, "fixture.md")
    assert(code == nil, case.content .. " was spliced")
    assert(trouble == "line 4: the policy line " .. case.says, case.content .. ": " .. trouble)
  end
  local ok = generate.from_blocks({
    { lang = "policy", modifiers = no_mods, content = 'env = { "}{" }, tmp = true', line = 4 },
  }, "fixture.md")
  assert(ok ~= nil and ok:find('__doctest_test.policy { env = { "}{" }, tmp = true }', 1, true) ~= nil,
    tostring(ok))
end

local function test_a_docs_prose_is_the_generated_module_s_documentation()
  local prose = generate.prose(table.concat({
    "# a title",
    "",
    "<!-- policy: tmp = true -->",
    "",
    "First paragraph.",
    "",
    "```teal",
    "# not a title",
    "```",
    "",
  }, "\n"))
  assert(prose == "First paragraph.\n\n```teal\n# not a title\n```", prose)
  local code = assert(generate.from_blocks({ block("teal", "local x = 1", no_mods) },
    "fixture.md", prose))
  assert(code:find("^%-%-%- First paragraph%.\n%-%-%-\n%-%-%- ```teal\n") ~= nil,
    "got:\n" .. code)
  assert(code:find("\n\n-- Generated by internal.build.doctest", 1, true) ~= nil, "got:\n" .. code)
end

local function test_a_shorter_fence_inside_a_longer_one_does_not_close_it()
  local prose = generate.prose("# t\n\nIntro.\n\n````text\n```\n# not a title\n```\n````\n")
  assert(prose == "Intro.\n\n````text\n```\n# not a title\n```\n````", prose)
  local hidden = generate.prose("# t\n\n````text\n```\n<!-- policy: tmp = true -->\n```\n````\n")
  assert(hidden:find("policy:", 1, true) ~= nil, hidden)
end

--- The policy a doc whose `sh` blocks run `cosmic` declares.
local cosmic_policy: Block = block("policy", 'profiles = { "cosmic" }', no_mods)

--- A doc runs `cosmic` from a `sh` block only under the `cosmic` profile;
--- without it, the start is refused at run time with only "Permission
--- denied", so the generator refuses it first and names the line to add.
local function test_a_sh_block_needs_the_cosmic_profile()
  local code, trouble = generate.from_blocks({ block("sh", "cosmic help", no_mods) }, "fixture.md")
  assert(code == nil and trouble:find('profiles = { "cosmic" }', 1, true) ~= nil, trouble)
  local quoted = assert(generate.from_blocks({ block("policy", "profiles = { 'cosmic' }", no_mods),
    block("sh", "cosmic help", no_mods) }, "fixture.md"))
  assert(quoted:find("__doctest_cosmic", 1, true) ~= nil, quoted)
end

--- A comment `# exits <n>` after a command is the status it exits with,
--- so a doc can show a command that fails; every other line exits 0.
local function test_a_sh_line_says_the_status_it_exits_with()
  local code = assert(generate.from_blocks({
    cosmic_policy,
    block("sh", "cosmic -e 'return 3'  # exits 3\ncosmic help\r", no_mods),
  }, "fixture.md"))
  assert(code:find('__doctest_cosmic(tmp, { "-e", "return 3" }, 3)', 1, true) ~= nil, code)
  assert(code:find('__doctest_cosmic(tmp, { "help" }, 0)', 1, true) ~= nil, code)
end

--- A `sh` block runs each of its lines as the words after `cosmic`, split
--- as a shell splits them, and what each prints is the example's output.
local function test_a_sh_block_runs_each_line_as_cosmic_s_words()
  local blocks: {Block} = {
    cosmic_policy,
    block("sh", "cosmic json -r '$.a b' \"x \\\"y\\\"\" c\\ d\n\n# a comment\ncosmic help", no_mods),
    block("output", "1", no_mods),
  }
  local code, trouble = generate.from_blocks(blocks, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  assert(code:find('__doctest_cosmic(tmp, { "json", "-r", "$.a b", "x \\"y\\"", "c d" }, 0)', 1, true) ~= nil,
    "got:\n" .. code)
  assert(code:find('__doctest_cosmic(tmp, { "help" }, 0)', 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local function test_1(tmp: string)", 1, true) ~= nil, "got:\n" .. code)
  assert(code:find("local function __doctest_cosmic(", 1, true) ~= nil, "got:\n" .. code)
end

--- A `sh` block runs `cosmic` with no shell, so it refuses what only a
--- shell would do with the line, and any command but `cosmic`.
local function test_a_sh_block_refuses_what_only_a_shell_runs()
  for _, line in ipairs({ "cosmic json $HOME", "cosmic json a | grep b", "cosmic json > out",
      "echo hi", "cosmic json 'open", 'cosmic json "$x"', "cosmic json *.json" }) do
    local code, trouble = generate.from_blocks({ block("sh", line, no_mods) }, "fixture.md")
    assert(code == nil, line .. ": got:\n" .. tostring(code))
    assert(trouble:find("^line 2: ") ~= nil, line .. ": " .. trouble)
  end
  local code, trouble = generate.from_blocks({ block("sh", "\n# nothing", no_mods) }, "fixture.md")
  assert(code == nil and trouble:find("runs no command", 1, true) ~= nil, trouble)
end

--- A `file=` block is the project a `sh` block's commands run in, and
--- `teal continue` cannot add Teal to one.
local function test_a_sh_block_takes_files_and_no_continue()
  local code, trouble = generate.from_blocks({
    cosmic_policy,
    block("teal", 'print("hi")', mods(false, "hello.tl", nil)),
    block("sh", "cosmic hello.tl", no_mods),
    block("output", "hi", no_mods),
  }, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  local wrote = assert(code:find('__doctest_write(tmp, "hello.tl"', 1, true), code)
  local ran = assert(code:find('__doctest_cosmic(tmp, { "hello.tl" }, 0)', 1, true), code)
  assert(wrote < ran, code)
  local refused, why = generate.from_blocks({
    block("sh", "cosmic help", no_mods),
    block("teal", "local x = 1", mods(true, nil, nil)),
  }, "fixture.md")
  assert(refused == nil and why:find("cannot continue a sh block", 1, true) ~= nil, why)
end

--- [`generate.entries`] lists the examples a check compiles alone: a `sh`
--- block has no Teal to compile.
local function test_entries_leave_a_sh_block_out()
  local entries = assert(generate.entries({
    block("sh", "cosmic help", no_mods),
    block("teal", "local x = 1", no_mods),
  }))
  assert(#entries == 1 and assert(entries[1]).source == "local x = 1")
end

--- An error at a line of the generated source names the doc's own line where the line is an example's statement, the
--- line the example opens at where it is another line of its function, and none for a helper.
local function test_a_generated_line_is_relocated_to_the_doc_line_it_came_from()
  local opening: Block = block("teal", "local a = 1\nlocal b = 2", no_mods)
  opening.line = 10
  local more: Block = block("teal", "local c = 3", mods(true, nil, nil))
  more.line = 20
  local shown: Block = block("output", "", no_mods)
  shown.line = 30
  local code, trouble = generate.from_blocks({ opening, more, shown }, "fixture.md")
  assert(code ~= nil, "generate failed: " .. tostring(trouble))
  local at: mut {string:integer} = {}
  local n = 0
  for each in (code .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    at[each:match("^%s*(local [abc]) =") or "-"] = n
  end
  assert(doctest.relocate(code, assert(at["local a"])) == 11, "a")
  assert(doctest.relocate(code, assert(at["local b"])) == 12, "b")
  assert(doctest.relocate(code, assert(at["local c"])) == 21, "c")
  assert(doctest.relocate(code, assert(at["local a"]) - 3) == 10, "the example's own line")
  assert(doctest.relocate(code, 1) == nil, "a line before every example is a helper's")
end

--- A run-time error and the frames of its traceback name the generated module's lines: each is said at the doc's own
--- line, and a helper's line, or a position in another chunk, is left as it is.
local function test_a_run_time_error_names_the_doc_line_it_came_from()
  local opening: Block = block("teal", "local a = 1\nlocal b = 2", no_mods)
  opening.line = 10
  local shown: Block = block("output", "", no_mods)
  shown.line = 20
  local code = assert(generate.from_blocks({ opening, shown }, "doc/x.md"))
  local b_at = 0
  local n = 0
  for each in (code .. "\n"):gmatch("(.-)\n") do
    n = n + 1
    if each:find("local b = 2", 1, true) ~= nil then b_at = n end
  end
  local said = "doc.x:" .. tostring(b_at) .. ": boom\nstack traceback:\n\t[C]: in function 'error'\n" ..
    "\tdoc.x:" .. tostring(b_at) .. ": in local 'test_1'\n\tdoc.x:1: in main chunk\n\tother.doc.x:" ..
    tostring(b_at) .. ": in function <doc.x:" .. tostring(b_at) .. ">"
  local placed = doctest.in_doc(code, "doc.x", "doc/x.md", said)
  assert(placed == "doc/x.md:12: boom\nstack traceback:\n\t[C]: in function 'error'\n" ..
      "\tdoc/x.md:12: in local 'test_1'\n\tdoc.x:1: in main chunk\n\tother.doc.x:" .. tostring(b_at) ..
      ": in function <doc/x.md:12>", placed)
  local dashed = doctest.in_doc(code, "doc.semantic-search", "doc/semantic-search.md",
    "doc.semantic-search:" .. tostring(b_at) .. ": boom")
  assert(dashed == "doc/semantic-search.md:12: boom", dashed)
end
