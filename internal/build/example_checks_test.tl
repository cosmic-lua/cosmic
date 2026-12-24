--- [`internal.build.example_checks`] on fixture trees: an example whose shown text
--- lacks a `require`, or reads a name only the harness defines, is
--- refused, and a good one passes; a guide's example likewise.

-- The fixtures require cosmic.fs too. In the closure, it is read past the
-- worker's hold by the checker's [`Store.source`].
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local build_schema = require("internal.build.schema")
local check_memo = require("internal.build.check_memo")
local fanout = require("internal.build.compile_fanout")
local Test = require("cosmic.test")
local example_checks = require("internal.build.example_checks")
local fixture = require("internal.build.docs_fixture")

-- The new checker types an example against the declarations the tool carries, which only a worker that holds the tool's
-- database ("cosmic") has.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The module that the examples are of: a comment of it holds no block.
local thing <const> = source("local record thing", "end", "return thing")

--- What the check says of one example file paired with `cosmic.thing`.
local function found_in(dir: string, example: string): {string}
  -- The check reads the example file from the tree, as `cosmic check` does.
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.write(dir .. "/cosmic/thing_example.tl", example))
  assert(Fs.write(dir .. "/cosmic/thing.tl", thing))
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = thing,
    ["cosmic/thing_example.tl"] = example,
  })
  return example_checks.run(db, dir, {})
end

local good = source(
  'local Fs = require("cosmic.fs")',
  "local record Example end",
  "",
  "--- Reads a file.",
  "function Example.read()",
  '  local data, _ = Fs.read("/nonexistent")',
  "  print(data)",
  "end",
  "return Example")

local function test_an_example_that_runs_as_shown_passes(dir: string)
  local found = found_in(dir, good)
  assert(#found == 0, table.concat(found, "\n"))
end

local function test_an_example_missing_a_require_is_refused(dir: string)
  local found = found_in(dir, (good:gsub('local Fs = require%("cosmic.fs"%)\n', "")))
  -- The finding names the line the function sits at in the example file.
  assert(#found > 0 and found[1]:find("^cosmic/thing_example%.tl:4: example read:%d+:%d+: `Fs` is not declared " ..
      "%(unknown_variable%)") ~= nil, table.concat(found, "\n"))
end

local function test_an_example_reading_a_harness_variable_is_refused(dir: string)
  local found = found_in(dir, source(
    "local record Example end",
    "--- Uses the test's directory.",
    "function Example.where()",
    "  print(tmp)",
    "end",
    "return Example"))
  assert(#found > 0 and found[1]:find("`tmp` is not declared (unknown_variable)", 1, true) ~= nil, table.concat(found, "\n"))
end

--- Runs the check over one guide, written under `dir`.
local function found_in_guide(dir: string, text: string): {string}
  assert(Fs.mkdirs(dir .. "/doc/guides"))
  assert(Fs.write(dir .. "/doc/guides/fixture.md", text))
  local db = fixture.database(dir, {})
  return example_checks.run(db, dir, { "fixture" })
end

local function test_a_guide_example_must_compile_alone(dir: string)
  local found = found_in_guide(dir, source(
    "# Fixture", "", "```teal", 'local Fs = require("cosmic.fs")', "print(assert(Fs.status(\".\")).exists)", "```"))
  assert(#found == 0, table.concat(found, "\n"))
  found = found_in_guide(dir, source(
    "# Fixture", "", "```teal", "print(assert(Fs.status(\".\")).exists)", "```"))
  assert(#found >= 1 and assert(found[1]):find("^doc/guides/fixture%.md:3: example:%d+:%d+: `Fs` is not declared") ~= nil,
    table.concat(found, "\n"))
  found = found_in_guide(dir, source(
    "# Fixture", "", "```teal", "print(tmp)", "```"))
  assert(#found > 0 and found[1]:find("tmp", 1, true) ~= nil, table.concat(found, "\n"))
end

--- An entry with `file=` companions reads them through `tmp`, which is
--- the harness's; it is not refused for that, and is for any other name.
local function test_a_guide_entry_with_companions_may_read_tmp(dir: string)
  local found = found_in_guide(dir, source(
    "# Fixture", "", "```teal file=a.txt", "hi", "```", "",
    "```teal", "print(tmp .. \"/a.txt\")", "```"))
  assert(#found == 0, table.concat(found, "\n"))
  found = found_in_guide(dir, source(
    "# Fixture", "", "```teal file=a.txt", "hi", "```", "",
    "```teal", "print(Fs.read(tmp .. \"/a.txt\"))", "```"))
  assert(#found > 0 and found[1]:find("Fs", 1, true) ~= nil, table.concat(found, "\n"))
end

--- The `file=` blocks of an example are compiled as the project they are: each requires another, a template among them, and
--- a finding is told at the guide's own line.
local function test_a_guide_s_file_blocks_are_compiled_as_a_project(dir: string)
  local function guide(count: string, called: string, markup: string): string
    return source(
      "# Fixture", "",
      "```teal file=site/page.tl",
      "--- What a page shows.",
      "local record Site",
      "  record Page",
      "    count: integer",
      "  end",
      "end",
      "return Site",
      "```", "", "```teal file=pages/home.tmpl",
      "{{type Page from site.page}}",
      markup,
      "```", "", "```teal file=main_test.tl",
      "local Home = require(\"pages.home\")",
      "",
      "local function test_home()",
      "  print(Home." .. called .. "({ count = " .. count .. " }))",
      "end",
      "```", "", "```teal", "print(tmp)", "```")
  end
  local found = found_in_guide(dir, guide("1", "render", "<p>{{.count}}</p>"))
  assert(#found == 0, table.concat(found, "\n"))
  found = found_in_guide(dir, guide("\"one\"", "render", "<p>{{.count}}</p>"))
  assert(#found > 0 and table.concat(found, "\n"):find("\ndoc/guides/fixture%.md:22:%d+: .*%(in main_test%.tl%)") ~= nil,
    table.concat(found, "\n"))
  found = found_in_guide(dir, guide("1", "rendered", "<p>{{.count}}</p>"))
  assert(#found > 0 and table.concat(found, "\n"):find("\ndoc/guides/fixture%.md:22:%d+: ") ~= nil, table.concat(found, "\n"))
  -- A field the template's type has not, at the template's own line.
  found = found_in_guide(dir, guide("1", "render", "<p>{{.total}}</p>"))
  assert(#found > 0 and table.concat(found, "\n"):find("\ndoc/guides/fixture%.md:15:%d+: [^\n]*%(in pages/home%.tmpl%)") ~= nil, table.concat(found, "\n"))
  -- What the template's compiler refuses.
  found = found_in_guide(dir, guide("1", "render", "<p>{{if}}</p>"))
  assert(#found == 1 and found[1]:find("^doc/guides/fixture%.md:15:.*%(in pages/home%.tmpl%)$") ~= nil,
    table.concat(found, "\n"))
end

--- A file of a guide opens with its own doc block, so a `#!` line or a `--- @public` there is read as in a file; one that
--- is no source is not compiled; the last of two of one path stands.
local function test_a_guide_s_file_blocks_are_read_as_files(dir: string)
  local found = found_in_guide(dir, source(
    "# Fixture", "",
    "```teal file=main.tl", "#!/usr/bin/env cosmic", "local n: string = 1", "print(n)", "```", "",
    "```teal file=notes.txt", "not (Teal", "```", "",
    "```teal file=held.d.tl", "--- @kind binding", "local record held", "  size: integer", "end", "return held", "```", "",
    "```teal file=main.tl", "#!/usr/bin/env cosmic", "print(\"hi\")", "```", "",
    "```teal", "print(tmp)", "```"))
  assert(#found == 0, table.concat(found, "\n"))
  -- What the checker refuses of a declaration is told, though a declaration writes no Lua.
  for _, wrong in ipairs({ ": integer", "Nope" }) do
    found = found_in_guide(dir, source(
      "# Fixture", "",
      "```teal file=held.d.tl", "--- @kind binding", "local record held", "  size: " .. wrong, "end", "return held", "```", "",
      "```teal", "print(tmp)", "```"))
    assert(table.concat(found, "\n"):find("doc/guides/fixture.md:6:9: ", 1, true) ~= nil, table.concat(found, "\n"))
  end
end

--- The text shown is the one function, so a call of a sibling example
--- (`Example.other`), which the reader has not copied, is refused.
local function test_an_example_calling_a_sibling_is_refused(dir: string)
  local found = found_in(dir, source(
    "local record Example end",
    "function Example.other() end",
    "function Example.first()",
    "  Example.other()",
    "end",
    "return Example"))
  assert(#found > 0 and found[1]:find("other", 1, true) ~= nil, table.concat(found, "\n"))
end

--- A helper the example file declares is carried, so an example that
--- uses it passes as shown; one too long to carry is refused, naming it.
local function test_a_short_helper_is_carried_and_a_long_one_is_refused(dir: string)
  local function with_helper(size: integer): string
    local body: mut {string} = { "local function helper(): string" }
    for at = 1, size do
      body[#body + 1] = "  print(" .. tostring(at) .. ")"
    end
    body[#body + 1] = '  return "x"'
    body[#body + 1] = "end"
    return source(
      "local record Example end",
      table.concat(body, "\n"),
      "",
      "--- Uses the helper.",
      "function Example.use()",
      "  print(helper())",
      "end",
      "return Example")
  end
  local found = found_in(dir, with_helper(3))
  assert(#found == 0, table.concat(found, "\n"))
  found = found_in(dir, with_helper(20))
  assert(#found == 1 and found[1]:find("uses helper helper, too long to carry: inline it", 1, true) ~= nil,
    table.concat(found, "\n"))
end

--- A helper that calls `Example.x` is refused with what a copy lacks,
--- not with a bare unknown name.
local function test_a_helper_calling_an_example_is_refused(dir: string)
  local found = found_in(dir, source(
    "local record Example end",
    "",
    "local function shared()",
    "  Example.other()",
    "end",
    "",
    "function Example.other() end",
    "",
    "function Example.use()",
    "  shared()",
    "end",
    "return Example"))
  assert(#found > 0 and found[1]:find("helper shared calls Example.other, which a copy does not carry",
    1, true) ~= nil, table.concat(found, "\n"))
end

--- An unknown name no top-level declaration makes is the checker's own
--- finding. Every name of `local a, b = ...` is a helper's.
local function test_only_declarations_count_as_helpers(dir: string)
  local found = found_in(dir, source(
    "local record Example end",
    "",
    "function Example.use()",
    "  print(Missing)",
    "end",
    "return Example"))
  assert(#found > 0 and found[1]:find("`Missing` is not declared (unknown_variable)", 1, true) ~= nil and
      not found[1]:find("helper", 1, true), table.concat(found, "\n"))
  local long: mut {string} = { "local a, b = {" }
  for at = 1, 20 do
    long[#long + 1] = "  " .. tostring(at) .. ","
  end
  long[#long + 1] = "}, 2"
  found = found_in(dir, source(
    "local record Example end",
    table.concat(long, "\n"),
    "",
    "function Example.use()",
    "  print(b)",
    "end",
    "return Example"))
  assert(#found == 1 and found[1]:find("uses helper b, too long to carry: inline it", 1, true) ~= nil,
    table.concat(found, "\n"))
end

--- An example is compiled as a file alone, with the table of the examples a record of that name (the checker refuses a
--- literal with no type to make it from), and what it finds is said in the checker's words and fixes.
local function test_an_example_whose_file_declares_its_table_either_way_passes_as_shown(dir: string)
  -- the text shown holds the function and the requires it needs, not the file's table: the file may declare it either way
  local found = found_in(dir, source(
    'local Fs = require("cosmic.fs")',
    "local Example = {}",
    "",
    "--- Reads a file.",
    "function Example.read()",
    '  local data, _ = Fs.read("/nonexistent")',
    "  print(data)",
    "end",
    "return Example"))
  assert(#found == 0, table.concat(found, "\n"))
end

--- An array an example writes is a view until it is declared `mut`: the example is refused with the fix.
local function test_an_example_writing_a_view_is_refused(dir: string)
  local writes = source(
    "local record Example end",
    "--- Collects words.",
    "function Example.collect()",
    "  local words: {string} = {}",
    "  local function add()",
    '    words[#words + 1] = "a"',
    "  end",
    "  add()",
    "  print(#words)",
    "end",
    "return Example")
  local found = found_in(dir, writes)
  assert(#found >= 1 and assert(found[1]):find("(view_written): declare `words` `mut {string}` where it is made or received", 1, true) ~= nil,
    table.concat(found, "\n"))
end

--- The example of a view written, with `mark` after the line that writes it.
local function writes(mark: string): string
  return source(
    "local record Example end",
    "--- Collects words.",
    "function Example.collect()",
    "  local words: {string} = {}",
    "  local function add()",
    '    words[#words + 1] = "a"' .. mark,
    "  end",
    "  add()",
    "  print(#words)",
    "end",
    "return Example")
end

--- A finding of the checker in an example is held by the marker on its line, which is part of the text shown.
local function test_a_finding_with_a_marker_on_its_line_is_held(dir: string)
  local found = found_in(dir, writes(" -- checked: view_written"))
  assert(#found == 0, table.concat(found, "\n"))
end

--- Without the marker the same example is told, with the line of the text shown and what the markers hold.
local function test_a_finding_with_no_marker_is_told(dir: string)
  local told = table.concat(found_in(dir, writes("")), "\n")
  assert(told:find("(view_written)", 1, true) ~= nil, told)
  assert(told:find("cosmic/thing_example.tl:3: example collect: 1 error of view_written on line 4 of the text shown, " ..
      "marked 0 rather than add a marker; follow the fix above", 1, true) ~= nil, told)
end

--- A marker holds the findings of its own line: one on another line holds nothing here, and is stale where it is.
local function test_a_marker_on_another_line_holds_nothing_and_is_stale(dir: string)
  local moved = writes(""):gsub('(  local words: {string} = {})', "%1 -- checked: view_written")
  local told = table.concat(found_in(dir, moved), "\n")
  assert(told:find("1 error of view_written on line 4 of the text shown, marked 0", 1, true) ~= nil, told)
  assert(told:find("line 2 of the text shown: its marker holds 1 finding of view_written that the line no longer has; " ..
      "remove the marker", 1, true) ~= nil, told)
end

--- A marker whose finding is gone is told, so a marker is not left behind when the example is made clean.
local function test_a_marker_with_no_finding_is_stale(dir: string)
  local clean = source(
    "local record Example end",
    "--- Prints.",
    "function Example.say()",
    '  print("hi") -- checked: map_field',
    "end",
    "return Example")
  local found = found_in(dir, clean)
  assert(#found == 1 and found[1]:find("line 2 of the text shown: its marker holds 1 finding of map_field that the line " ..
      "no longer has", 1, true) ~= nil, table.concat(found, "\n"))
end

--- A marker holds as many findings as it counts: `view_written*2` over one finding is stale by one.
local function test_a_marker_holds_no_more_than_it_counts(dir: string)
  local found = found_in(dir, writes(" -- checked: view_written*2"))
  assert(#found == 1 and found[1]:find("its marker holds 1 finding of view_written that the line no longer has", 1, true) ~= nil,
    table.concat(found, "\n"))
end

--- A marker holds a finding in the shown text whatever its code: that no new marker may hold a code no marker held is the
--- ratchet's, against the merge base, as it is for a file of the tree.
local function test_a_marker_holds_a_finding_in_the_shown_text_whatever_its_code(dir: string)
  local found = found_in(dir, source(
    "local record Example end",
    "function Example.use()",
    "  print(Missing) -- scoped: unknown_variable",
    "end",
    "return Example"))
  assert(#found == 0, table.concat(found, "\n"))
end

--- A guide's block is copied whole, so it holds no marker: its finding is told whatever the block says.
local function test_a_guide_block_holds_no_marker(dir: string)
  local found = found_in_guide(dir, source(
    "# Fixture", "", "```teal", "local words: {string} = {}",
    'local function add() words[#words + 1] = "a" end -- checked: view_written',
    "add()", "print(#words)", "```"))
  local told = table.concat(found, "\n")
  assert(told:find("(view_written)", 1, true) ~= nil and told:find("doc/guides/fixture.md:3: example: 1 error of view_written " ..
      "on line 2 of the text shown; follow the fix above", 1, true) ~= nil, told)
end

--- The example of a float key in an index, a finding of `checked` (the code is a finding of `declared` too), with `mark` after
--- the line that writes it.
local function float_key(mark: string): string
  return source(
    "local record Example end",
    "--- Keys by a float.",
    "function Example.keys()",
    '  local words: {integer: string} = { [1] = "a" }',
    "  local at: number = 1.5",
    "  print(words[at])" .. mark,
    "end",
    "return Example")
end

--- A marker holds the findings of its own stage: `declared: float_key` holds none of the `checked` finding of the code, and
--- is stale for the `declared` finding the line does not have.
local function test_a_marker_of_another_stage_holds_nothing(dir: string)
  local held = found_in(dir, float_key(" -- checked: float_key"))
  assert(#held == 0, table.concat(held, "\\n"))
  local told = table.concat(found_in(dir, float_key(" -- declared: float_key")), "\\n")
  assert(told:find("1 error of float_key on line 4 of the text shown, marked 0", 1, true) ~= nil, told)
  assert(told:find("line 4 of the text shown: its marker holds 1 finding of float_key that the line no longer has", 1, true) ~=
      nil, told)
end

--- What the check says of the doc comments of `cosmic/thing.tl`, whose text is `text`.
local function found_in_comments(dir: string, text: string, kept?: example_checks.Kept): {string}
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.write(dir .. "/cosmic/thing.tl", text))
  local db = fixture.database(dir, { ["cosmic/thing.tl"] = text })
  return example_checks.run(db, dir, {}, kept)
end

--- A module whose comment holds `lines` as an indented block, the first of them at line 3.
local function with_block(...: string): string
  local out: mut {string} = { "--- A thing.", "---" }
  for _, line in ipairs({ ... }) do
    out[#out + 1] = "---     " .. line
  end
  for _, line in ipairs({ 'local Json = require("cosmic.json")', "local record Thing", "end", "local _ = Json",
      "return Thing" }) do
    out[#out + 1] = line
  end
  return table.concat(out, "\n") .. "\n"
end

local function test_a_block_of_a_comment_that_does_not_compile_is_refused_at_its_place(dir: string)
  local found = found_in_comments(dir, with_block("local x = '1'", "local doc = assert(Json.decode(x))"))
  assert(#found == 1 and found[1]:find("^cosmic/thing%.tl:4:28: .*%(alternatives_as_value%)") ~= nil,
    table.concat(found, "\n"))
end

local function test_a_block_of_a_comment_may_be_a_part_of_a_program(dir: string)
  local found = found_in_comments(dir, with_block("local doc = Json.decode(text)!", "local function later() end",
    "return serve(doc)"))
  assert(#found == 0, table.concat(found, "\n"))
end

local function test_a_block_that_is_no_teal_is_text_unless_it_declares_a_local(dir: string)
  local found = found_in_comments(dir, with_block("cosmic thing --all <file>", "THING_KEY   the key"))
  assert(#found == 0, table.concat(found, "\n"))
  found = found_in_comments(dir, with_block("local x = 1", "...", "print(x)"))
  assert(#found > 0 and found[1]:find("^cosmic/thing%.tl:4:9: .*%(unexpected_token%)") ~= nil, table.concat(found, "\n"))
end

--- A block with no finding is kept under its text, wherever it stands; one with a finding is compiled each time, so it is
--- told at its place.
local function test_a_refused_block_that_moved_is_told_at_its_new_place(dir: string)
  local memo = assert(Sqlite.memory())
  local text = with_block('local doc = assert(Json.decode("1"))')
  local function run(source_text: string): {string}
    assert(check_memo.prepare(memo, "example"))
    local lines = found_in_comments(dir, source_text, example_checks.kept_in(memo, "one"))
    check_memo.finish(memo, "example")
    return lines
  end
  assert(assert(run(text)[1]):find("^cosmic/thing%.tl:3:") ~= nil)
  assert(assert(run("--- More.\n" .. text)[1]):find("^cosmic/thing%.tl:4:") ~= nil)
  local good_text = with_block('local doc = Json.decode("1")!')
  assert(#run(good_text) == 0)
  assert(assert(memo:rows("SELECT 1 FROM check_memo WHERE kind = 'example'"))[1] ~= nil)
  assert(memo:close())
end

--- An example or a guide whose key the memo holds is not compiled again: its findings are the memo's, so a finding planted
--- under its key is what the run says; under another salt it is compiled, and says what it finds.
local function test_an_example_whose_key_stands_is_taken_from_the_memo(dir: string)
  local memo = assert(Sqlite.memory())
  local refusing = (good:gsub('local Fs = require%("cosmic.fs"%)\n', ""))
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.mkdirs(dir .. "/doc/guides"))
  assert(Fs.write(dir .. "/cosmic/thing_example.tl", refusing))
  assert(Fs.write(dir .. "/cosmic/thing.tl", thing))
  assert(Fs.write(dir .. "/doc/guides/fixture.md", source("# Fixture", "", "```teal", "print(Fs)", "```")))
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = thing,
    ["cosmic/thing_example.tl"] = refusing,
  })
  local function run(salt: string): {string}
    assert(check_memo.prepare(memo, "example"))
    local lines = example_checks.run(db, dir, { "fixture" }, example_checks.kept_in(memo, salt))
    check_memo.finish(memo, "example")
    return lines
  end
  local first = run("one")
  assert(#first >= 2, table.concat(first, "\n"))
  -- Each kept text replaced by one planted line: a run that compiled would not say it.
  assert(memo:run("UPDATE check_memo SET value = 'L\tplanted' WHERE kind = 'example'"))
  local again = run("one")
  assert(#again == 2 and again[1] == "planted" and again[2] == "planted", table.concat(again, "\n"))
  local other = run("two")
  assert(table.concat(other, "\n") == table.concat(first, "\n"), table.concat(other, "\n"))
  assert(memo:close())
end

--- The rows of the memo `memo`, but the one that says that copies ran under the salt "one".
local function rows_of(memo: Sqlite.Handle): string, integer
  local out: mut {string} = {}
  for _, row in ipairs(assert(memo:rows("SELECT key, value FROM check_memo WHERE kind = 'example' AND key <> ?1 ORDER BY key",
      { { text = check_memo.key("one", "ran", "") } }))) do
    out[#out + 1] = row:text(1) .. " " .. row:text(2)
  end
  return table.concat(out, "\n"), #out
end

--- Copies of the process keep the rows that one run keeps, and the run after them tells the same findings; under one salt
--- they are made once.
local function test_copies_keep_what_one_run_keeps(dir: string)
  local refusing = (good:gsub('local Fs = require%("cosmic.fs"%)\n', ""))
  local text = with_block('local doc = Json.decode("1")!')
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.mkdirs(dir .. "/doc/guides"))
  assert(Fs.mkdirs(dir .. "/built"))
  local files: {string: string} = { ["cosmic/thing_example.tl"] = refusing, ["cosmic/thing.tl"] = text }
  for name, held in pairs(files) do
    assert(Fs.write(dir .. "/" .. name, held))
  end
  assert(Fs.write(dir .. "/doc/guides/fixture.md", source("# Fixture", "", "```teal", "print(Fs)", "```")))
  local db = fixture.database(dir .. "/built", files)
  local path = dir .. "/built/" .. assert(assert(Fs.list(dir .. "/built"))[1], "the fixture wrote its database")
  local guides: {string} = { "fixture" }
  local alone, shared = assert(Sqlite.memory()), assert(Sqlite.memory())
  assert(check_memo.prepare(alone, "example"))
  local first = example_checks.run(db, dir, guides, example_checks.kept_in(alone, "one"))
  assert(#first >= 2 and rows_of(alone) ~= "", table.concat(first, "\n"))
  check_memo.finish(alone, "example")
  assert(check_memo.prepare(shared, "example"))
  local kept = example_checks.kept_in(shared, "one")
  local function fanned(): integer
    return example_checks.fan(function(): build_schema.Build?
      local opened, _ = Sqlite.open(path, { schema = build_schema.Build })
      return opened
    end, dir, guides, kept)
  end
  local meminfo, ended = fanout.meminfo, fanout.ended_well
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local made = fanned()
  local forked = fanout.ended_well > ended
  ended = fanout.ended_well
  local again = fanned()
  fanout.meminfo = meminfo
  if not forked then Test.skip("no copy of the process can be forked here", "processors") end
  -- Each row by one copy: copies that each made every row would make more.
  local _, count = rows_of(alone)
  assert(made == count, tostring(made) .. " rows made for " .. tostring(count))
  assert(again == 0 and fanout.ended_well == ended, "copies were made again under one salt")
  assert(rows_of(shared) == rows_of(alone), rows_of(shared) .. "\nalone:\n" .. rows_of(alone))
  local told = example_checks.run(db, dir, guides, kept)
  assert(table.concat(told, "\n") == table.concat(first, "\n"), table.concat(told, "\n"))
end
