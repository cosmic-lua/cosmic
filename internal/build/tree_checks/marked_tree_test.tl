--- What the markers of a tree hold ([`internal.build.tree_checks.checked`]), on fixture trees of cosmic's own, built to a
--- projection as `cosmic check .` builds one: a finding with no marker on its line refuses the build, and a marker
--- that holds more than its line has is told from what the compile of its module kept, or by the pass over the declaration
--- files or the one over the programs of a `testdata/` directory. A marker in a fixture is written as `KEY .. " ..."` so
--- that this file holds none.
local Ceilings = require("internal.build.ceilings")
local Fs = require("cosmic.fs")
local Markers = require("internal.build.markers")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Tree = require("internal.build.tree")
local build_paths = require("internal.build.paths")
local fix = require("internal.build.fix")
local tree_build = require("internal.build.tree_checks.build")
local tree_checked = require("internal.build.tree_checks.checked")
local tree_checks = require("internal.build.tree_checks")
local work_schema = require("internal.build.work_schema")

Test.policy{
  grants = {
    { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  },
}

local KEY <const> = "-- checked:"

--- Lines as one source file's text.
local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- The end of a fixture module, after its lines: what it returns, described.
local RETURNED <const> = "local record Kept\nend\nreturn Kept"

local function joined(lines: {string}): string
  return table.concat(lines, "\n")
end

--- A tree whose only module is `internal/build/bad.tl` with `body`.
local function tree(dir: string, name: string, body: string): string
  local root = dir .. "/" .. name
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/bad.tl", body))
  return root
end

--- A tree of cosmic's own at `dir/name` that a build takes: the files `files`, by path, beside the declarations of the
--- globals.
local function own_tree(dir: string, name: string, files: {string: string}): string
  local root = dir .. "/" .. name
  local all: mut {string: string} = {
    ["core/.keep"] = "",
    ["internal/build/importer.tl"] = "local record importer\nend\n\nreturn importer\n",
    ["lang/stdlib.d.tl"] = assert(Fs.read("lang/stdlib.d.tl")),
    ["lang/prelude.d.tl"] = assert(Fs.read("lang/prelude.d.tl")),
  }
  for path, text in pairs(files) do
    all[path] = text
  end
  for path, text in pairs(all) do
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
  end
  return root
end

--- Builds the tree at `root`: "" where it builds, else why it does not.
local function built(root: string): string
  local standing = assert(Tree.standing(root, (assert(Tree.built_from(root)))))
  local db, why = tree_build.projection(root, standing)
  if db == nil then return why end
  assert(db:close())
  return ""
end

--- What the checks of the markers tell of the tree at `root`, as its last build left it: the compiles, the declaration
--- files and the programs of `testdata/`.
local function told(root: string, marking?: Ceilings.Marking, only?: {string: boolean}): string
  local working = assert(Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database }))
  local out: mut {string} = {}
  for _, lines in ipairs({ tree_checked.compiled(working, marking, only),
      tree_checked.declarations(root, working, marking, only), tree_checked.fixtures(root, working, marking, only) }) do
    for _, line in ipairs(lines) do
      out[#out + 1] = line
    end
  end
  assert(working:close())
  return joined(out)
end

local FLOAT <const> = "local t: integer = 3.5"

local function test_a_finding_with_no_marker_refuses_the_build_and_a_marker_holds_it(dir: string)
  local root = own_tree(dir, "bare", { ["internal/build/bad.tl"] = source(FLOAT, "return t") })
  local why = built(root)
  assert(why:find("internal/build/bad.tl: 1 error of not_assignable in its bodies on line 1, marked 0", 1, true) ~= nil, why)
  -- the whole run says why, and which files, for the links it then reads from an earlier build
  local found = tree_checks.whole({ root = root, standing = assert(Tree.standing(root, (assert(Tree.built_from(root))))),
    mends = false })
  local unbuilt = assert(found.unbuilt)
  assert(#found.lines == 1 and unbuilt.why == why, unbuilt.why)
  assert(table.concat(unbuilt.refused, " ") == "internal/build/bad.tl", table.concat(unbuilt.refused, " "))
  assert(Fs.write(root .. "/internal/build/bad.tl", source(FLOAT .. " " .. KEY .. " not_assignable", "return t")))
  assert(built(root) == "" and told(root) == "", told(root))
end

--- A marker of each stage that holds more than its line has is told, with how much more, by the build that compiled the
--- module and by a run that compiles nothing; the fix is given each place, and the tree without them tells none.
local function test_a_stale_marker_of_each_stage_is_told_and_the_fix_removes_it(dir: string)
  local bad = source(
    "local M = require(\"cosmic.missing_kind\")",
    "local a: integer = 3 " .. KEY .. " not_assignable",
    "local b: {integer} = { 3.5 } " .. KEY .. " not_assignable*3",
    "local c = 1 -- scoped: shadows",
    "local d: {integer: integer} = {} -- declared: float_key",
    "local e = M.one() -- untyped: call",
    "print(a, b, c, d, e)", RETURNED)
  local root = own_tree(dir, "stale", {
    ["cosmic/missing_kind.tl"] = source("--- A module.", "local record missing_kind", "  --- One.", "  one: function(): integer",
      "end", "", "function missing_kind.one(): integer", "  return 1", "end", "", "return missing_kind"),
    ["internal/build/bad.tl"] = bad,
  })
  assert(built(root) == "", built(root))
  local wanted: mut {string} = {}
  for _, spot in ipairs({ "2: its marker holds 1 finding of not_assignable", "3: its marker holds 2 findings of not_assignable",
      "4: its marker holds 1 finding of shadows", "5: its marker holds 1 finding of float_key",
      "6: its marker holds 1 finding of call" }) do
    wanted[#wanted + 1] = "internal/build/bad.tl:" .. spot .. " that the line no longer has; `cosmic fix` removes the marker"
  end
  local first = told(root)
  for _, line in ipairs(wanted) do
    assert(first:find(line, 1, true) ~= nil, line .. "\nnot in:\n" .. first)
  end
  assert(select(2, first:gsub("\n", "\n")) == #wanted - 1, first)
  -- nothing moved: the build compiles nothing and the markers are told as they were
  assert(built(root) == "" and told(root) == first, told(root))
  -- a run of some paths tells theirs alone
  assert(told(root, nil, { ["internal/build/importer.tl"] = true }) == "")
  assert(told(root, nil, { ["internal/build/bad.tl"] = true }) == first)
  -- a run that mends them collects the places and tells nothing
  local sink: Ceilings.Sink = { unmarked = {}, stale = {}, mend = true }
  assert(told(root, { sink = sink }) == "" and #sink.stale == #wanted and #sink.unmarked == 0, tostring(#sink.stale))
  assert(Fs.write(root .. "/internal/build/bad.tl", Markers.without(bad, "internal/build/bad.tl", sink.stale)))
  local mended = assert(Fs.read(root .. "/internal/build/bad.tl"))
  assert(mended:find("{ 3.5 } " .. KEY .. " not_assignable\n", 1, true) ~= nil and mended:find("shadows", 1, true) == nil, mended)
  assert(built(root) == "" and told(root) == "", told(root))
end

--- A build that was refused leaves the rows of the text it read. The text put back is the last good build's, whose
--- projection stands, and its own markers are told, not those of the text refused.
local function test_the_markers_told_are_those_of_the_text_put_back_after_a_refused_build(dir: string)
  local good = source("local a = 1 " .. KEY .. " not_assignable", "print(a)", RETURNED)
  local root = own_tree(dir, "back", { ["internal/build/bad.tl"] = good,
    ["internal/build/broken.tl"] = source("print(1)", RETURNED) })
  assert(built(root) == "")
  local first = told(root)
  assert(first:find("internal/build/bad.tl:1: its marker", 1, true) ~= nil, first)
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local a = 1", "", "", "local b = 2 " .. KEY .. " map_field", "print(a, b)", RETURNED)))
  assert(Fs.write(root .. "/internal/build/broken.tl", source("local b: integer = \"no\"", "print(b)", RETURNED)))
  assert(built(root) ~= "")
  assert(Fs.write(root .. "/internal/build/bad.tl", good))
  assert(Fs.write(root .. "/internal/build/broken.tl", source("print(1)", RETURNED)))
  assert(built(root) == "" and told(root) == first, told(root))
end

--- A module with no compile that stands is told, since nothing says what its markers hold.
local function test_a_module_the_build_kept_no_compile_of_is_told(dir: string)
  local root = own_tree(dir, "gone", { ["internal/build/bad.tl"] = source(RETURNED) })
  assert(built(root) == "")
  local working = assert(Sqlite.open(build_paths.resolve(root).working, { schema = work_schema.Database, writable = true }))
  assert(working:run("UPDATE compiled SET seen = -1 WHERE key = (SELECT key FROM plan WHERE path = 'internal.build.bad')"))
  assert(working:close())
  assert(told(root) == "internal/build/bad.tl: the build kept no compile of it, so its markers were not judged", told(root))
end

--- A declaration file is compiled to nothing: its findings and its stale markers are told by the pass over those files.
local function test_a_declaration_file_is_held_to_its_markers(dir: string)
  local file = "internal/cosmic/thing.d.tl"
  local root = own_tree(dir, "declared", { [file] = source("--- @kind binding", "local record Thing", "  a: {number: integer}", "end", "return Thing") })
  assert(built(root) == "", built(root))
  local bare = told(root)
  assert(bare:find(file .. ": 1 error of float_key in its declarations on line 3, marked 0", 1, true) ~= nil, bare)
  assert(told(root, nil, { ["internal/build/importer.tl"] = true }) == "")
  assert(told(root, nil, { [file] = true }) == bare)
  assert(Fs.write(root .. "/" .. file, source("--- @kind binding", "local record Thing", "  a: {number: integer} -- declared: float_key",
    "  b: integer -- scoped: shadows", "end", "return Thing")))
  assert(built(root) == "")
  local stale = told(root)
  assert(stale == file .. ":4: its marker holds 1 finding of shadows that the line no longer has; `cosmic fix` removes the marker", stale)
end

--- A program under `testdata/` is no part of the build: its scopes are held to its markers, and what it requires is not
--- looked for. A `.tl` file the build stages nowhere else is told.
local function test_a_program_of_testdata_is_held_to_its_scopes(dir: string)
  local file = "lab/testdata/t.tl"
  local root = own_tree(dir, "fixtures", { [file] = source("local gone = require(\"gone\")", "local x = nowhere",
    "local x = 2 -- scoped: shadows", "return { gone, x }") })
  assert(built(root) == "", built(root))
  local bare = told(root)
  assert(bare:find(file .. ":2:11: `nowhere` is not declared (unknown_variable)", 1, true) ~= nil and
      bare:find("shadows", 1, true) == nil, bare)
  assert(told(root, nil, { ["internal/build/importer.tl"] = true }) == "")
  assert(Fs.write(root .. "/" .. file, source("local x = 2 -- scoped: shadows", "return x")))
  local stale = told(root)
  assert(stale == file .. ":1: its marker holds 1 finding of shadows that the line no longer has; `cosmic fix` removes the marker", stale)
  assert(Fs.write(root .. "/" .. file, source("local x = 2", "return x")))
  assert(told(root) == "")
  assert(Fs.write(root .. "/internal/build/late.tl", source("return 1")))
  assert(told(root) == "internal/build/late.tl: the build does not stage it, so nothing compiles or checks it", told(root))
end

local function test_a_comment_that_is_no_marker_is_left_alone_and_a_marker_of_a_code_nothing_else_holds_is_counted_for_the_ratchet(dir: string)
  local root = tree(dir, "prose", source("local t = 1 " .. KEY .. " done"))
  local found = tree_checked.markers(root)
  assert(#found.lines == 0 and next(found.counts) == nil, "a word that is no code is prose")
  -- no list closes `shadows`: the marker is counted, which is how the ratchet sees it against a merge
  -- base that held none ([`internal.build.ceilings_base`])
  local marked = tree(dir, "unclosed", source("local x = 1", "local x = 2 -- scoped: shadows", "return x"))
  assert(assert(tree_checked.markers(marked).counts["internal/build/bad.tl"])["scoped shadows"] == 1)
end

--- The markers each file holds are kept in a memo by its text: a run of the same text takes the counts kept, and an edit
--- counts the file again.
local function test_the_markers_are_kept_by_each_files_text(dir: string)
  local root = tree(dir, "kept", source("local t: integer = 3.5 " .. KEY .. " not_assignable"))
  local memo = assert(Sqlite.open(dir .. "/memo.db", { writable = true }))
  local first = tree_checked.markers(root, memo)
  assert(assert(first.counts["internal/build/bad.tl"])["checked not_assignable"] == 1, joined(first.lines))
  -- a count kept is taken as kept: poisoned, it shows
  assert(memo:exec("UPDATE check_memo SET value = 'checked not_assignable' || char(9) || '7' WHERE kind = 'markers'"))
  local kept = tree_checked.markers(root, memo)
  assert(assert(kept.counts["internal/build/bad.tl"])["checked not_assignable"] == 7, "the kept count was not taken")
  -- an edit is a text of its own, counted again
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local t: integer = 3.5 " .. KEY .. " not_assignable",
    "local u: integer = 3.5 " .. KEY .. " not_assignable")))
  local edited = tree_checked.markers(root, memo)
  assert(assert(edited.counts["internal/build/bad.tl"])["checked not_assignable"] == 2, "the edit was not counted")
  assert(memo:close())
end

--- A run of some paths tells the types that the API of those files names and their modules lack, and no other file's.
local function test_a_run_of_some_paths_tells_the_unnamed_types_of_those_files(dir: string)
  local thing = "cosmic/thing.tl"
  local root = own_tree(dir, "unnamed", { [thing] = source("--- A thing.", "", "local enum Where", '  "here"', "end", "",
    "local record Thing", "end", "", "--- Puts it.", "function Thing.put(place: Where): Where", "  return place", "end", "",
    "return Thing") })
  assert(built(root) == "")
  local standing = assert(Tree.standing(root, (assert(Tree.built_from(root)))))
  local lines = joined(tree_checks.named(root, standing, { [root .. "/" .. thing] = thing }, true))
  assert(lines:find("unnamed types: " .. thing .. ":3: cosmic.thing: Where is named by the API", 1, true) ~= nil, lines)
  local other = "internal/build/importer.tl"
  lines = joined(tree_checks.named(root, standing, { [root .. "/" .. other] = other }, true))
  assert(lines:find("unnamed types", 1, true) == nil, lines)
end

--- A run over tests alone tells their markers and makes no copy of the docs a tool carries, which hold no test; one over
--- a test and a module makes it.
local function test_a_run_of_tests_alone_reads_no_carried_docs(dir: string)
  local bad = "internal/build/bad_test.tl"
  local other = "internal/build/importer.tl"
  local root = own_tree(dir, "tests", { [bad] = source("local a = 1 " .. KEY .. " not_assignable", "print(a)", RETURNED) })
  assert(built(root) == "")
  local standing = assert(Tree.standing(root, (assert(Tree.built_from(root)))))
  local docs_check = build_paths.resolve(root).docs_check
  local function copies(): integer
    local count = 0
    for _, name in ipairs(assert(Fs.list((assert(Fs.dirname(docs_check)))))) do
      if name:find((assert(Fs.basename(docs_check))) .. ".named", 1, true) == 1 then
        count = count + 1
      end
    end
    return count
  end
  local lines = joined(tree_checks.named(root, standing, { [root .. "/" .. bad] = bad }, true))
  assert(lines:find("markers: " .. bad .. ":1: its marker holds 1 finding of not_assignable", 1, true) ~= nil, lines)
  assert(copies() == 0, "a run of tests alone copied the docs")
  local _ = tree_checks.named(root, standing, { [root .. "/" .. bad] = bad, [root .. "/" .. other] = other }, true)
  assert(copies() == 1, "a run with a module copied no docs")
end

--- A run of some paths that finds another tool's file in the place of the working database its build wrote, as a run
--- beside it leaves one, builds again and tells the markers of those paths.
local function test_a_working_database_replaced_since_the_build_is_made_again(dir: string)
  local bad = "internal/build/bad.tl"
  local root = own_tree(dir, "replaced", { [bad] = source("local a = 1 " .. KEY .. " not_assignable", "print(a)", RETURNED) })
  assert(built(root) == "")
  local working = assert(Sqlite.open(build_paths.resolve(root).working, { writable = true }))
  assert(working:run("DROP TABLE observed_passes"))
  assert(working:run("UPDATE meta SET value = '1' WHERE key = 'schema'"))
  assert(working:close())
  local standing = assert(Tree.standing(root, (assert(Tree.built_from(root)))))
  local lines = joined(tree_checks.named(root, standing, { [root .. "/" .. bad] = bad }, true))
  assert(lines:find("does not hold the schema", 1, true) == nil, lines)
  assert(lines:find("markers: " .. bad .. ":1: its marker holds 1 finding of not_assignable", 1, true) ~= nil, lines)
  -- `cosmic fix` removes the stale markers of the files it is given, and of no other; `cosmic check` tells them
  local function run(file: string, mends: boolean): string, string
    local edited: mut {string} = {}
    local failures: mut {string} = {}
    local found = fix.named_checks(root, standing, { [root .. "/" .. file] = file }, mends, true, edited, failures)
    assert(#failures == 0, joined(failures))
    return joined(found), joined(edited)
  end
  local before = assert(Fs.read(root .. "/" .. bad))
  local checked, written = run(bad, false)
  assert(checked:find("its marker holds", 1, true) ~= nil and written == "", checked)
  local other, unwritten = run("internal/build/importer.tl", true)
  assert(other:find("its marker holds", 1, true) == nil and unwritten == "", other)
  assert(Fs.read(root .. "/" .. bad) == before)
  local mended, edited = run(bad, true)
  assert(mended:find("its marker holds", 1, true) == nil and edited == bad, mended)
  assert(assert(Fs.read(root .. "/" .. bad)):find(KEY, 1, true) == nil, "the marker is still there")
end
