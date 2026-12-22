--- [`internal.build.tree_checks`] on fixture trees, each built to a projection by
--- the build's own code ([`internal.build.docs_fixture`]): every check refuses a
--- tree with the defect it is for planted in it, and passes the same
--- tree without it.

local Clock = require("cosmic.clock")
local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local fanout = require("internal.build.compile_fanout")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local PluralSites = require("internal.build.plural_sites")
local SyntaxNode = require("internal.build.syntax_node")
local fixture = require("internal.build.docs_fixture")
local rebuild = require("internal.build.rebuild")
local symbols = require("internal.cosmic.symbols")
local Test = require("cosmic.test")
local Tree = require("internal.build.tree")
local tree_checks = require("internal.build.tree_checks")
local tree_build = require("internal.build.tree_checks.build")
local tree_checked = require("internal.build.tree_checks.checked")
local tree_ci = require("internal.build.tree_checks.ci")
local tree_common = require("internal.build.tree_checks.common")
local tree_declares = require("internal.build.tree_checks.declares")
local tree_docs = require("internal.build.tree_checks.docs")
local tree_readers = require("internal.build.tree_checks.readers")
local tree_tests = require("internal.build.tree_checks.tests")
local writer = require("internal.build.writer")
local support = require("internal.build.test_support_fixture")
local build_schema = require("internal.build.schema")

Test.policy{
  grants = {
    { path = "core/syscalls.h", letters = "r" }, { path = "core/process.h", letters = "r" },
    { path = "core/socket.h", letters = "r" }, { path = "lang/stdlib.d.tl", letters = "r" },
    { path = "lang/prelude.d.tl", letters = "r" },
  },
}

--- Lines as one source file's text.
local function source(...: string): string
  return table.concat({ ... }, "\n") .. "\n"
end

--- A type the API names must itself be a member of the returned record:
--- one left local is refused, naming the module and the line, whether it
--- is reached directly, through a field of an exported type, as a return
--- value only, or through a method declared outside its record; the same
--- types exported (one under another name) pass, a comment after the
--- return too.
local function test_a_type_the_api_names_but_does_not_export_is_refused(dir: string)
  local function tree(exported: boolean, tail?: string): build_schema.Build
    return fixture.database(dir, {
      ["cosmic/thing.tl"] = source(
        "local enum Where",
        "  \"here\"",
        "end",
        "",
        "local record Made",
        "end",
        "",
        "local record Gone",
        "end",
        "",
        "local record Options",
        "  place: Where",
        "end",
        "",
        "local class Handle",
        "  function go(self, gone: Gone) end",
        "end",
        "",
        "local record Thing",
        "  type Opts = Options",
        "  type Handle = Handle",
        if exported then "  type Where = Where" else "" end,
        if exported then "  type Made = Made" else "" end,
        if exported then "  type Alias = Gone" else "" end,
        "end",
        "",
        "function Thing.run(options: Options) end",
        "function Thing.make(): Made end",
        "return Thing" .. (tail or "")),
    })
  end
  local found = tree_docs.unnamed_types(tree(false))
  local text = table.concat(found, "\n")
  assert(#found == 3, text)
  assert(found[1]:find("^cosmic/thing%.tl:8: cosmic%.thing: Gone is named .* add `type Gone = Gone` " ..
      "to Thing, so a caller can write Thing%.Gone") ~= nil, text)
  assert(support.nth(found, 2):find("^cosmic/thing%.tl:5: cosmic%.thing: Made is named") ~= nil, text)
  assert(support.nth(found, 3):find("^cosmic/thing%.tl:1: cosmic%.thing: Where is named") ~= nil, text)
  found = tree_docs.unnamed_types(tree(true))
  assert(#found == 0, table.concat(found, "\n"))
  local tail = " -- the module\n-- a probe\n\n-- more\n"
  found = tree_docs.unnamed_types(tree(false, tail))
  text = table.concat(found, "\n")
  assert(#found == 3 and found[1]:find("to Thing, so a caller can write Thing%.Gone") ~= nil, text)
  found = tree_docs.unnamed_types(tree(true, tail))
  assert(#found == 0, table.concat(found, "\n"))
end

--- An exported function no code uses is refused, naming it and its line; one another module or a test calls, and one whose doc has a line saying who calls it from outside the typed code (`@entry`), pass. A mention of
--- the tag mid-sentence names no caller.
local function test_an_export_used_nowhere_is_refused_unless_its_doc_names_its_caller(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/parts.tl"] = source(
      "local record parts",
      "end",
      "",
      "--- Called by cosmic/whole.tl.",
      "function parts.used(): integer return 1 end",
      "",
      "--- Called by nobody.",
      "function parts.dead(): integer return 2 end",
      "",
      "--- Called from a snippet.",
      "--- @entry a snippet calls it by name",
      "function parts.entry(): integer return 3 end",
      "",
      "--- @entry emitted code calls it",
      "function parts.first(): integer return 4 end",
      "",
      "--- Says @entry mid-sentence, which names no caller.",
      "function parts.mention(): integer return 5 end",

      "",
      "--- Called by a test.",
      "function parts.tested(): integer return 7 end",
      "",
      "return parts"),
    ["cosmic/parts_test.tl"] = source(
      "local parts = require(\"cosmic.parts\")",
      "",
      "local function test_tested()",
      "  assert(parts.tested() == 7)",
      "end"),
    ["cosmic/whole.tl"] = source(
      "local parts = require(\"cosmic.parts\")",
      "",
      "local record whole",
      "end",
      "",
      "--- Calls a part.",
      "function whole.go(): integer return parts.used() end",
      "",
      "return whole"),
  })
  local found = tree_docs.unused_exports(db)
  local text = table.concat(found, "\n")
  local dead, go, mention = false, false, false
  for _, line in ipairs(found) do
    dead = dead or line:find("^cosmic/parts%.tl:8: parts%.dead is exported and used nowhere: delete it") ~= nil
    go = go or line:find("^cosmic/whole%.tl:7: whole%.go ") ~= nil
    for _, kept in ipairs({ "parts.used", "parts.entry", "parts.first", "parts.tested" }) do
      assert(line:find(kept, 1, true) == nil, kept .. " is refused:\n" .. text)
    end
    mention = mention or line:find("parts.mention is exported", 1, true) ~= nil
  end
  -- whole.go is used by nothing either: no `@entry` names who calls it.
  assert(dead and go and mention and #found == 3, text)
end

--- A Teal module of `internal/cosmic/` has rows in the projection but is
--- not in the public documentation set, as no raw table is.
local function test_an_internal_module_is_absent_from_the_public_docs(dir: string)
  local db = fixture.database(dir, {
    ["internal/cosmic/shared.tl"] = source(
      "local record shared",
      "end",
      "--- Does the shared thing.",
      "function shared.used() end",
      "return shared"),
    ["cosmic/fs.tl"] = source(
      "local record fs",
      "end",
      "--- Does the public thing.",
      "function fs.read() end",
      "return fs"),
  })
  local all = assert(db:rows("SELECT DISTINCT module FROM docs ORDER BY module"))
  local public = assert(db:rows("SELECT DISTINCT module FROM docs WHERE " ..
      symbols.public_only("module", true) .. " ORDER BY module"))
  assert(#all == 2 and all[1]:text(1) == "cosmic.fs" and support.nth(all, 2):text(1) == "internal.cosmic.shared",
    tostring(#all) .. " modules")
  assert(#public == 1 and public[1]:text(1) == "cosmic.fs")
  assert(symbols.is_library_module("cosmic.fs"))
  assert(not symbols.is_library_module("internal.cosmic.shared"))
end

--- An anchor module of one documented string field, `field`.
local function anchor(name: string, field: string): string
  return source(
    "--- Doc anchors.",
    "local record " .. name,
    "  --- what " .. field .. " means here",
    "  " .. field .. ": string",
    "end",
    "local value: " .. name .. " = { " .. field .. " = \"" .. field .. "\" }",
    "return value")
end

--- Two anchors sharing a name are refused, and an anchor expected that
--- is no longer one; anchors of names of their own pass.
local function test_anchors_sharing_a_name_are_refused(dir: string)
  local expected = { "cosmic.verbs Verbs", "cosmic.shapes Shapes" }
  local shared = fixture.database(dir, {
    ["cosmic/verbs.tl"] = anchor("Verbs", "test"),
    ["cosmic/shapes.tl"] = anchor("Shapes", "test"),
  })
  local found = tree_docs.anchors(shared, expected)
  assert(#found == 1 and found[1]:find("`cosmic docs test` answers both", 1, true) ~= nil,
    table.concat(found, "\n"))
  local apart = fixture.database(dir, {
    ["cosmic/verbs.tl"] = anchor("Verbs", "test"),
    ["cosmic/shapes.tl"] = anchor("Shapes", "tests"),
  })
  found = tree_docs.anchors(apart, expected)
  assert(#found == 0, table.concat(found, "\n"))
  found = tree_docs.anchors(apart, { "cosmic.verbs Verbs", "cosmic.gone Gone" })
  assert(#found == 1 and found[1] == "cosmic.gone Gone is no longer taken for a doc anchor",
    table.concat(found, "\n"))
end

--- A module that reads the compiler's identity is refused until the
--- list names it; spelled apart, so this module's own source reads
--- nothing.
local function test_an_unnamed_reader_of_the_compiler_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/reader.tl"] = source(
      "local Store = require(\"internal.build.load_module\")",
      "local tool = Store.meta" .. "(\"compiler\")",
      "return { tool = tool }"),
  })
  local found = tree_readers.meta_readers(db, "compiler", {})
  assert(#found == 1 and found[1]:find("^internal%.build%.reader reads the meta row compiler/compiled_by") ~= nil,
    table.concat(found, "\n"))
  found = tree_readers.meta_readers(db, "compiler", { "internal.build.reader" })
  assert(#found == 0, table.concat(found, "\n"))
end

--- A module that joins a path to `/o` spells the build directory by hand
--- and is refused until an excuse names its file; a comment that does is
--- not, nor a test, and an excuse for a file that no longer does is stale.
--- The joins are spelled apart, so this module's own source holds none.
local function test_a_build_directory_spelled_by_hand_is_refused(dir: string)
  local join = ".. \"/o"
  local db = fixture.database(dir, {
    ["internal/build/spells.tl"] = source(
      "local root = \"/r\"",
      "local out = root " .. join .. "\"",
      "local tool = root " .. join .. "/bin/cosmic\"",
      "return { out = out, tool = tool }"),
    ["internal/build/says.tl"] = source(
      "-- root " .. join .. "\" is where it was",
      "local outer = \"/r\" .. \"/other\"",
      "return { outer = outer }"),
    ["internal/build/spells_test.tl"] = source(
      "local out = \"/r\" " .. join .. "\"",
      "assert(out)"),
  })
  local found = tree_readers.build_directory(db, {})
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^internal/build/spells%.tl:2: spells the build directory") ~= nil, found[1])
  assert(support.nth(found, 2):find("^internal/build/spells%.tl:3: ") ~= nil, found[2])
  assert(#tree_readers.build_directory(db, { ["internal/build/spells.tl"] = "kept" }) == 0)
  found = tree_readers.build_directory(db, { ["internal/build/spells.tl"] = "kept", ["internal/build/says.tl"] = "gone" })
  assert(#found == 1 and found[1]:find("^internal/build/says%.tl: excused") ~= nil, table.concat(found, "\n"))
end

--- A function whose doc comment names the command it stands in for is
--- what `cosmic docs <command>` shows first; one whose doc comment
--- stopped naming it is refused.
local function test_a_stand_in_that_stops_naming_its_command_is_refused(dir: string)
  local function proc(doc: string): string
    return source(
      "local record Proc",
      "end",
      "",
      "--- " .. doc,
      "function Proc.find(name: string): string",
      "  return name",
      "end",
      "",
      "return Proc")
  end
  local cases = { { "which", "Proc.find" } }
  local named = fixture.database(dir, {
    ["cosmic/proc.tl"] = proc("Where a program would run from, as `which` finds it."),
  })
  local found = tree_readers.stand_ins(named, cases)
  assert(#found == 0, table.concat(found, "\n"))
  local unnamed = fixture.database(dir, {
    ["cosmic/proc.tl"] = proc("Where a program would run from."),
  })
  found = tree_readers.stand_ins(unnamed, cases)
  assert(#found == 1 and found[1]:find("^`cosmic docs which` answers nothing first, not Proc.find") ~=
      nil, table.concat(found, "\n"))
end

--- A query a compile's failure points to is resolved by a worked
--- example of that name; one no example resolves is refused.
local function test_a_query_no_example_answers_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "local record Thing",
      "end",
      "--- Does the thing.",
      "function Thing.run() end",
      "return Thing"),
    ["cosmic/thing_example.tl"] = source(
      "local Thing = require(\"cosmic.thing\")",
      "local Example = {}",
      "function Example.records_and_their_fields()",
      "  Thing.run()",
      "end",
      "return Example"),
  })
  local found = tree_docs.queries(db, { "records_and_their_fields" })
  assert(#found == 0, table.concat(found, "\n"))
  found = tree_docs.queries(db, { "records_and_their_fields", "unions_and_their_members" })
  assert(#found == 1 and found[1]:find("^`cosmic docs unions_and_their_members` answers nothing") ~=
      nil, table.concat(found, "\n"))
end

--- A quieted method its record declares passes; one it lacks, or a
--- record no module declares, is refused.
local function test_a_quieted_method_no_record_declares_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/log.tl"] = source(
      "local record Log",
      "  record Logger",
      "    --- Writes a line.",
      "    say: function(Logger, string)",
      "  end",
      "end",
      "return Log"),
  })
  local found = tree_declares.quieted(db, { "cosmic.log Logger", "cosmic.log Logger.say" })
  assert(#found == 0, table.concat(found, "\n"))
  found = tree_declares.quieted(db, { "cosmic.log Logger.shout", "cosmic.gone Gone" })
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^cosmic%.log Logger%.shout is quieted") ~= nil, found[1])
  assert(support.nth(found, 2):find("^cosmic%.gone Gone is quieted") ~= nil, found[2])
end

--- A member kept to a few files passes in them and is refused anywhere
--- else, a test included.
local function test_a_restricted_member_used_outside_its_files_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/probe.tl"] = source(
      "local record probe",
      "end",
      "--- Whether the host has it.",
      "function probe.has(): boolean return true end",
      "return probe"),
    ["internal/build/asker.tl"] = source(
      'local probe = require("internal.build.probe")',
      "local record asker",
      "end",
      "function asker.ask(): boolean return probe.has() end",
      "return asker"),
    ["internal/build/other_test.tl"] = source(
      'local probe = require("internal.build.probe")',
      "local function test_asks()",
      "  assert(probe.has())",
      "end"),
  })
  local rules = { ["internal.build.probe has"] = { files = { "internal/build/asker.tl" }, why = "ask the host" } }
  local found = tree_declares.restricted(db, rules)
  assert(#found == 1, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^internal/build/other_test%.tl:%d+: internal%.build%.probe has is used outside internal/build/asker%.tl: ask the host") ~=
      nil, found[1])
  rules = { ["internal.build.probe has"] = { files = { "internal/build/asker.tl", "internal/build/other_test.tl" }, why = "ask the host" } }
  found = tree_declares.restricted(db, rules)
  assert(#found == 0, table.concat(found, "\n"))
end

--- The loader of a module by a name computed at run time is kept to the tool's entry and the test worker by who may
--- require it: a module that holds it under an alias or reads `load` off it by a key is refused all the same.
local function test_a_module_requiring_the_loader_outside_the_entry_and_the_worker_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/load_module.tl"] = source(
      "local record loader",
      "end",
      "--- Loads a module by a name got at run time.",
      "function loader.load(name: string): any return name end",
      "return loader"),
    ["cmd/cosmic/dispatch.tl"] = source(
      'local loader = require("internal.build.load_module")',
      "local record dispatch",
      "end",
      'function dispatch.run(): any return loader.load("x") end',
      "return dispatch"),
    ["internal/build/plugin.tl"] = source(
      'local loader = require("internal.build.load_module")',
      "local record plugin",
      "end",
      'function plugin.run(): any return loader["load"]("x") end',
      "return plugin"),
    ["internal/build/aliased.tl"] = source(
      'local loader = require("internal.build.load_module")',
      "local alias = loader",
      "local record aliased",
      "end",
      'function aliased.run(): any return alias.load("x") end',
      "return aliased"),
    ["internal/build/probing.tl"] = source(
      'local found, _ = pcall(require, "internal.build.load_module")',
      "local record probing",
      "end",
      "function probing.run(): boolean return found end",
      "return probing"),
  })
  local found = tree_declares.requirers(db)
  assert(#found == 3, table.concat(found, "\n"))
  local line = assert(found[1])
  assert(line:find("^internal%.build%.aliased: requires internal%.build%.load_module, which only cmd%.cosmic%.dispatch, internal%.build%.test_worker, " ..
      "internal%.build%.load_module_test may require: ") ~= nil, line)
  assert(line:find("require(\"cosmic.fs\")", 1, true) ~= nil, line)
  local all = table.concat(found, "\n")
  assert(all:find("\ninternal%.build%.plugin: requires") ~= nil and all:find("\ninternal%.build%.probing: requires") ~= nil, all)
end

--- A module that reads the store's text (its sources, or a table of text-derived rows, however it spells the table)
--- without requiring one of the `internal.build.reads.*` modules by value is refused, naming it; requiring one by value passes,
--- and requiring one by type alone does not, since a test's closure leaves that edge out. Prose, a commented query and
--- a read of rows no pure store withholds are none.
local function test_a_module_reading_store_text_without_declaring_it_is_refused(dir: string)
  local function reads(name: string, body: string, requires?: string): {string}
    return { name, source(
      'local Store = require("cosmic.store")',
      requires or "",
      "local record reader",
      "end",
      body,
      "return reader") }
  end
  local files: mut {string:string} = {
    ["internal/build/reads/all.tl"] = source("--- @public", "local record all", "end", "return all"),
    ["internal/build/reads/pipeline.tl"] = source("--- @public", "local record pipeline", "end", "return pipeline"),
  }
  local cases = {
    reads("internal/build/undeclared.tl", "function reader.run(): string? local s, _ = Store.source(\"x\") return s end"),
    reads("internal/build/declared.tl", "function reader.run(): string? local s, _ = Store.source(\"x\") return s end",
      'local _ = require("internal.build.reads.all")'),
    reads("internal/build/typed.tl", "function reader.run(): string? local s, _ = Store.source(\"x\") return s end",
      'local type _ = require("internal.build.reads.all")'),
    reads("internal/build/withheld.tl", "function reader.run(): string? local w, _ = Store.withheld(\"x\") return w end"),
    reads("internal/build/queries.tl",
      'function reader.run(): string local _ = Store.databases() return "SELECT symbol FROM docs" end'),
    reads("internal/build/counts.tl", "function reader.run(): integer return #Store.databases() end"),
    -- A table named with a schema, as its full-text table, in a list, in pieces, or after a `--` inside a literal.
    reads("internal/build/schema_named.tl", 'function reader.run(): string return "SELECT text FROM main.catalog WHERE 1" end'),
    reads("internal/build/full_text.tl", 'function reader.run(): string return "SELECT 1 FROM examples_fts JOIN examples e ON 1" end'),
    reads("internal/build/listed.tl", 'function reader.run(): string return "SELECT 1 FROM modules m, docs d" end'),
    reads("internal/build/pieces.tl", 'function reader.run(): string return "SELECT 1 " .. "FROM " .. "places p" end'),
    reads("internal/build/dashed.tl", 'function reader.run(): string return "SELECT \'--\' FROM links" end'),
    -- Prose that says "from links", a commented query and a table of rows no pure store withholds are no read.
    reads("internal/build/prose.tl", 'function reader.run(): string return "Read from links, then stop" end'),
    reads("internal/build/commented.tl", 'function reader.run(): integer return 1 end -- "SELECT 1 FROM docs"'),
    reads("internal/build/kept.tl", 'function reader.run(): string return "SELECT path FROM modules" end'),
    -- A part of a module (internal/build/undeclared/part.tl beside build.undeclared), and a module further down.
    reads("internal/build/undeclared/part.tl", "function reader.run(): string? local s, _ = Store.source(\"part\") return s end"),
    reads("internal/build/undeclared/part/deep.tl",
      "function reader.run(): string? local s, _ = Store.source(\"deep\") return s end"),
  }
  for _, case in ipairs(cases) do
    local path, text = case[1], case[2]
    if path ~= nil and text ~= nil then files[path] = text end
  end
  local db = fixture.database(dir, files)
  local found = tree_readers.text_readers(db)
  local joined = table.concat(found, "\n")
  for _, name in ipairs({ "internal.build.undeclared", "internal.build.typed", "internal.build.withheld", "internal.build.queries", "internal.build.schema_named",
      "internal.build.full_text", "internal.build.listed", "internal.build.pieces", "internal.build.dashed" }) do
    assert(joined:find(name .. " reads text", 1, true) ~= nil, name .. " is refused: " .. joined)
  end
  for _, name in ipairs({ "internal.build.declared", "internal.build.counts", "internal.build.prose", "internal.build.commented", "internal.build.kept" }) do
    assert(joined:find(name .. " reads", 1, true) == nil, name .. " is not: " .. joined)
  end
  -- An excused module excuses its parts, one level down, and no module further down.
  local excused = table.concat(tree_readers.text_readers(db, { ["internal.build.undeclared"] = "a reason" }), "\n")
  assert(excused:find("internal.build.undeclared reads", 1, true) == nil, excused)
  assert(excused:find("internal.build.undeclared.part reads", 1, true) == nil, excused)
  assert(excused:find("internal.build.undeclared.part.deep reads", 1, true) ~= nil, excused)
end

--- A module outside the list that reads `package` is refused, whether it indexes it, reads a field or holds it under
--- another name; a field called `package`, a table key and text are no read; a test is not held to the list.
local function test_a_module_reading_package_outside_the_list_is_refused(dir: string)
  local function put(file: string, text: string)
    assert(Fs.mkdirs(dir .. "/internal/build"))
    assert(Fs.write(dir .. "/" .. file, text))
  end
  put("internal/build/allowed.tl", "local x = package.searchers\nreturn x\n")
  put("internal/build/alias.tl", "local p = package\nreturn p\n")
  put("internal/build/indexed.tl", "local s = package[\"searchers\"]\nreturn s\n")
  put("internal/build/searchers.tl", "local s = package.searchers\nreturn s\n")
  put("internal/build/preload.tl", "local s = package.preload\nreturn s\n")
  put("internal/build/searchpath.tl", "local s = package.searchpath\nreturn s\n")
  put("internal/build/loadlib.tl", "local s = package.loadlib\nreturn s\n")
  put("internal/build/path.tl", "package.cpath = \"\"\npackage.path = \"\"\n")
  put("internal/build/loaded.tl", "local s = package.loaded\nreturn s\n")
  put("internal/build/fine.tl", "local t = { package = 1 }\n-- package.searchers\nlocal s = \"package.loaded\"\nreturn t.package, s\n")
  put("internal/build/record.tl", "local record R\n  package: string\nend\nreturn R\n")
  put("internal/build/probe_test.tl", "local s = package.searchers\nreturn s\n")
  local found = tree_readers.package_readers(dir, { ["internal/build/allowed.tl"] = "needs it" })
  local files: mut {string} = {}
  for _, line in ipairs(found) do
    files[#files + 1] = line:match("^([^:]+):%d+: reads `package`") or line
  end
  table.sort(files)
  assert(table.concat(files, " ") == "internal/build/alias.tl internal/build/indexed.tl internal/build/loaded.tl internal/build/loadlib.tl internal/build/path.tl " ..
      "internal/build/path.tl internal/build/preload.tl internal/build/searchers.tl internal/build/searchpath.tl", table.concat(found, "\n"))
end

--- A file that builds a function from text is refused unless the list names it: the call, an alias and an argument are
--- found; a field of that name, a function defined by it, a string and a test are not.
local function test_a_module_building_a_chunk_from_text_outside_the_list_is_refused(dir: string)
  local function put(file: string, text: string)
    assert(Fs.mkdirs(dir .. "/internal/build"))
    assert(Fs.write(dir .. "/" .. file, text))
  end
  put("internal/build/allowed.tl", "local f = load(\"return 1\")\nreturn f\n")
  put("internal/build/called.tl", "local f = load(\"return 1\", \"=x\", \"t\", {})\nreturn f\n")
  put("internal/build/aliased.tl", "local l = load\nreturn l\n")
  put("internal/build/passed.tl", "local ok = pcall(load, \"return 1\")\nreturn ok\n")
  put("internal/build/file.tl", "local f = loadfile(\"x.lua\")\nreturn f\n")
  put("internal/build/dofiled.tl", "dofile(\"x.lua\")\n")
  put("internal/build/globals_field.tl", "local f = _G.load(\"return 1\")\nreturn f\n")
  put("internal/build/globals_index.tl", "local f = _G[\"load\"]\nreturn f\n")
  put("internal/build/globals_rawget.tl", "local f = rawget(_G, \"loadfile\")\nreturn f\n")
  put("internal/build/fine.tl", "local t = { load = 1 }\nlocal s = \"load(x)\"\n-- load(x)\n" ..
      "local record R\n  load: function(): integer\nend\nfunction R.load(): integer return 1 end\n" ..
      "return t.load, s, R.load()\n")
  put("internal/build/probe_test.tl", "local f = load(\"return 1\")\nreturn f\n")
  local found = tree_readers.text_loaders(dir, { ["internal/build/allowed.tl"] = "builds a chunk" })
  local files: mut {string} = {}
  for _, line in ipairs(found) do
    files[#files + 1] = line:match("^([^:]+):%d+: uses ") or line
  end
  table.sort(files)
  assert(table.concat(files, " ") == "internal/build/aliased.tl internal/build/called.tl internal/build/dofiled.tl internal/build/file.tl internal/build/globals_field.tl " ..
      "internal/build/globals_index.tl internal/build/globals_rawget.tl internal/build/passed.tl",
    table.concat(found, "\n"))
end

--- A test that returns early from its own body is refused with its file, line and name; a skip, a return in a branch that
--- asserts, and a module that is no test are not.
local function test_a_test_returning_early_is_refused(dir: string)
  local function put(file: string, text: string)
    assert(Fs.mkdirs(dir .. "/" .. (file:match("^(.*)/[^/]*$") or ".")))
    assert(Fs.write(dir .. "/" .. file, text))
  end
  put("internal/build/guard_test.tl", "local function test_guarded()\n  local x = nil\n  if x == nil then return end\n  assert(x)\nend\n")
  put("internal/build/bare_test.tl", "local function test_bare()\n  assert(true)\n  return\nend\n")
  put("internal/build/skips_test.tl", "local Test = require(\"cosmic.test\")\nlocal function test_skips()\n" ..
      "  if nothing() then\n    Test.skip(\"no\")\n    return\n  end\n  assert(true)\nend\n")
  put("internal/build/arm_test.tl", "local function test_arm()\n  if nothing() then\n    assert(true)\n    return\n  end\n  assert(false)\nend\n")
  put("internal/build/helper.tl", "local function test_not_a_test_file()\n  if nothing() then return end\nend\n")
  local found = tree_tests.test_returns(dir)
  assert(#found == 2, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/bare_test.tl:3: test_bare returns early %(`return`%)"), found[1])
  assert(found[2]:find("^internal/build/guard_test.tl:3: test_guarded returns early %(`if ... then return end`%)"), found[2])
end

--- A test that looks for a program it does not declare is a finding; the baseline, a declared program and
--- other files are not.
local function test_undeclared_programs_are_found(dir: string)
  local function put(file: string, text: string)
    assert(Fs.mkdirs(dir .. "/" .. (file:match("^(.*)/[^/]*$") or ".")))
    assert(Fs.write(dir .. "/" .. file, text))
  end
  put("internal/build/a_test.tl", "local p = Proc.find(\"curl\")\n")
  put("internal/build/b_test.tl", "local p = Proc.find(\"sh\")\n")
  put("internal/build/c_test.tl", "local requires = { \"program:curl\" }\nlocal p = Proc.find(\"curl\")\n")
  put("cosmic/d_test.tl", "local p = Proc.find(\"git\")\n")
  put("internal/build/e.tl", "local p = Proc.find(\"git\")\n")
  local found = tree_tests.undeclared_programs(dir)
  assert(#found == 2, table.concat(found, "\n"))
  assert(found[1]:find("^cosmic/d_test.tl:1: looks for `git`"), found[1])
  assert(found[2]:find("^internal/build/a_test.tl:1: looks for `curl`"), found[2])
end

--- The early returns `fix` found in its own parse of a file are the ones the check reports, as a parse of its own would
--- find them; a parse of other text than the file now holds is not read.
local function test_early_returns_read_the_parse_fix_made_of_the_same_text(dir: string)
  assert(Fs.mkdirs(dir .. "/internal/build"))
  local early = "local function test_early()\n  assert(true)\n  return\nend\n"
  assert(Fs.write(dir .. "/internal/build/early_test.tl", early))
  local chunk = assert(SyntaxNode.parse(early, "internal/build/early_test.tl"))
  tree_common.knows_parse(early, "internal/build/early_test.tl", chunk)
  local found = tree_tests.test_returns(dir)
  assert(#found == 1, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/early_test.tl:3: test_early returns early"), found[1])
  -- The file changes after the parse: the check reads the new text.
  local fine = "local function test_early()\n  assert(true)\nend\n"
  assert(Fs.write(dir .. "/internal/build/early_test.tl", fine))
  found = tree_tests.test_returns(dir)
  assert(#found == 0, table.concat(found, "\n"))
  -- A parse of the fine text that saw no early return is read for it: the same findings, from the same text.
  local fine_chunk = assert(SyntaxNode.parse(fine, "internal/build/early_test.tl"))
  tree_common.knows_parse(fine, "internal/build/early_test.tl", fine_chunk)
  found = tree_tests.test_returns(dir)
  assert(#found == 0, table.concat(found, "\n"))
end

--- A helper written token for token in two files, one a test or a fixture, is refused with both files and lines,
--- whatever its comments and layout; one renamed inside, too short, in two files that are neither, twice in one file, or
--- a test itself is not.
local function test_a_helper_copied_between_test_files_is_refused(dir: string)
  local function put(file: string, text: string)
    assert(Fs.write(dir .. "/" .. file, text))
  end
  local function swap(text: string, from: string, to: string): string
    return (text:gsub(from, to))
  end
  local function helper(name: string, tail: string): string
    return source(
      "local function " .. name .. "(first: string, second: string): string",
      "  local out: {string} = {}",
      "  out[#out + 1] = first",
      "  out[#out + 1] = second",
      "  return table.concat(out, \"" .. tail .. "\")",
      "end")
  end
  local body = helper("join", "/")
  assert(Fs.mkdirs(dir .. "/internal/build"))
  put("internal/build/a_test.tl", "local x = 1\n\n" .. body)
  -- Comments and the line breaks around the helper are no part of it.
  put("internal/build/b_fixture.tl", "-- Joins.\n" .. swap(body, "  out%[#out %+ 1%] = first", "  -- first\n  out[#out + 1] = first"))
  -- A name inside differs, so it is another helper.
  put("internal/build/renamed_test.tl", swap(body, "second", "other"))
  put("internal/build/literal_test.tl", helper("join", "-"))
  put("internal/build/short_test.tl", "local function f(a: string): string\n  return a\nend\n")
  put("internal/build/short_other_test.tl", "local function f(a: string): string\n  return a\nend\n")
  local library = helper("library", "|")
  put("internal/build/lib.tl", library)
  put("internal/build/lib_other.tl", library)
  -- A plain script is no side of a pair, though the other side is a test.
  put("internal/build/script.tl", body)
  local twice = helper("twice", ";")
  put("internal/build/twice_test.tl", twice .. "\n" .. swap(twice, "twice", "again"))
  put("internal/build/tests_test.tl", helper("test_join", ","))
  put("internal/build/tests_other_test.tl", helper("test_join", ","))
  local found = tree_tests.test_clones(dir, 20)
  assert(#found == 1, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/a_test.tl:3: join is copied token for token in internal/build/b_fixture.tl:2 %(join%): " ..
      "move it into a shared fixture"), found[1])
  assert(found[1]:find("internal/build/test_support_fixture.tl", 1, true) ~= nil, found[1])
  found = tree_tests.test_clones(dir, 80)
  assert(#found == 0, table.concat(found, "\n"))
end

--- Two fixtures that copy each other are refused though no test file holds either.
local function test_a_copy_between_fixtures_is_refused(dir: string)
  local body = source(
    "local function join(first: string, second: string): string",
    "  local out: {string} = {}",
    "  out[#out + 1] = first",
    "  out[#out + 1] = second",
    "  return table.concat(out, \"/\")",
    "end")
  assert(Fs.mkdirs(dir .. "/internal/build"))
  assert(Fs.write(dir .. "/internal/build/one_fixture.tl", body))
  assert(Fs.write(dir .. "/internal/build/two_fixture.tl", body))
  local found = tree_tests.test_clones(dir, 20)
  assert(#found == 1, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/one_fixture.tl:1: join is copied token for token in internal/build/two_fixture.tl:1"), found[1])
end

--- Two files that embed the same snippet of Teal in a string, with a `local function` at the left margin in it, hold no
--- helper of it: nothing is found, though the heads match and one of them is unreadable.
local function test_a_snippet_in_a_string_is_no_helper(dir: string)
  local function put(file: string, text: string)
    assert(Fs.write(dir .. "/" .. file, text))
  end
  local text = source(
    "local function writes(root: string)",
    "  assert(Fs.write(root .. \"/a.tl\", [[",
    "local function inner(first: string, second: string): string",
    "  local out: {string} = {}",
    "  out[#out + 1] = first",
    "  out[#out + 1] = second",
    "  return table.concat(out, \"/\")",
    "end",
    "local function broken(a: string): string",
    "  return a +",
    "end",
    "]]))",
    "  assert(Fs.write(root .. \"/b.tl\", \"x\"))",
    "end")
  assert(Fs.mkdirs(dir .. "/internal/build"))
  put("internal/build/first_test.tl", (text:gsub("writes", "first")))
  put("internal/build/second_test.tl", (text:gsub("\"x\"", "\"y\"")))
  local found = tree_tests.test_clones(dir, 5)
  assert(#found == 0, table.concat(found, "\n"))
end

--- A helper that writes Teal source in a long string, with `end` lines of its own, and one written on a line are read
--- whole, so their copies are found.
local function test_a_helper_holding_a_string_of_source_or_on_one_line_is_found(dir: string)
  local function put(file: string, text: string)
    assert(Fs.write(dir .. "/" .. file, text))
  end
  local body = source(
    "local function writes(root: string)",
    "  assert(Fs.write(root .. \"/a.tl\", [[",
    "  local function inner()",
    "    return 1",
    "end",
    "]]))",
    "  assert(Fs.write(root .. \"/b.tl\", \"x\"))",
    "end",
    "local function one(a: string): string return a .. a .. a end")
  assert(Fs.mkdirs(dir .. "/internal/build"))
  put("internal/build/a_test.tl", body)
  put("internal/build/b_test.tl", body)
  local found = tree_tests.test_clones(dir, 5)
  assert(#found == 2, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/a_test.tl:1: writes is copied token for token in internal/build/b_test.tl:1 %(writes%)"), found[1])
  assert(found[2]:find("^internal/build/a_test.tl:9: one is copied token for token in internal/build/b_test.tl:9 %(one%)"), found[2])
end

--- A declaration that requires only declarations or modules of the tree passes; one that requires a name the tree
--- does not hold is refused.
local function test_a_declaration_that_requires_what_the_tree_lacks_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/base.d.tl"] = source("--- @kind binding", "local record base", "  x: integer", "end", "return base"),
  })
  local found = tree_declares.declarations(db)
  assert(#found == 0, table.concat(found, "\n"))
  db = fixture.database(dir, {
    ["internal/build/thing.tl"] = source("local record thing", "  x: integer", "end", "return thing"),
    ["internal/build/raw.d.tl"] = source(
      "--- @kind binding",
      "local type thing = require(\"internal.build.thing\")",
      "local record raw",
      "  t: thing",
      "end",
      "return raw"),
  })
  found = tree_declares.declarations(db)
  assert(#found == 0, table.concat(found, "\n"))
  db = fixture.database(dir, {
    ["internal/build/raw.d.tl"] = source(
      "--- @kind binding",
      "local type thing = require(\"internal.build.gone\")",
      "local record raw",
      "  t: thing",
      "end",
      "return raw"),
  })
  found = tree_declares.declarations(db)
  assert(#found == 1 and found[1]:find("^internal%.build%.raw requires internal%.build%.gone, which is no " ..
      "declaration or module") ~= nil, table.concat(found, "\n"))
end

--- The files held to earn no note are the public standard library's:
--- `cosmic/` outside `internal/cosmic/`.
local function test_the_standard_library_is_the_public_cosmic_tree()
  assert(tree_build.standard("cosmic/fs.tl"))
  assert(tree_build.standard("./cosmic/child/group.tl"))
  assert(not tree_build.standard("internal/cosmic/buffer.tl"))
  assert(not tree_build.standard("internal/build/fix/init.tl"))
  assert(not tree_build.standard("ci/cosmic/thing.tl"))
end

--- A requirement a test module declares that no CI leg promises is
--- refused, naming the module and the name: it would be n/a or skipped on
--- every leg and run nowhere. A name a leg promises, a Landlock version
--- below one it promises, `os:` and `portable`, and a module that declares
--- none are not; a leg
--- promising a name the table refuses is.
local function test_a_requirement_no_leg_promises_is_refused()
  local legs: {string:{string}} = {
    ["linux"] = { "sandbox", "landlock:3", "nest" },
    ["mac"] = {},
  }
  local declared: {string:{string}} = {
    ["a_test"] = { "nest", "landlock:2" },
    ["b_test"] = { "proc", "root" },
  }
  local found = tree_build.promises(declared, legs)
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("b_test requires proc, which no CI leg promises", 1, true), found[1])
  assert(support.nth(found, 2):find("b_test requires root, which no CI leg promises", 1, true), found[2])
  assert(#tree_build.promises({ ["a_test"] = { "nest" } }, legs) == 0)
  assert(#tree_build.promises({ ["a_test"] = { "os:linux" }, ["b_test"] = { "os:darwin" } }, legs) == 0,
    "an os: requirement needs no promise")
  assert(#tree_build.promises({ ["a_test"] = { "portable" } }, legs) == 0,
    "portable needs no leg's promise: the portable suite promises it")
  assert(#tree_build.promises({}, legs) == 0)
  local refused = tree_build.promises({}, { linux = { "nope" } })
  assert(#refused == 1 and refused[1]:find("leg linux promises \"nope\", which is refused", 1, true) ~= nil, refused[1])
end

--- A fixture of the CI driver is held apart: an `env:` name it requires is one ci/orchestration.tl sets on a line of
--- code (a comment is not one), and any other name is one a leg promises, as a test module's is.
local function test_a_fixture_requirement_the_driver_never_sets_or_no_leg_promises_is_refused()
  local legs: {string:{string}} = { ["linux"] = { "sandbox", "landlock:3" } }
  local driver = "local extra = { COSMIC_FIXTURE_TARGET = target }\n-- COSMIC_FIXTURE_GONE is only a comment\n"
  local declared: {string:{string}} = {
    ["ci.fixtures.a_test"] = { "env:COSMIC_FIXTURE_TARGET", "landlock:2" },
    ["ci.fixtures.b_test"] = { "env:COSMIC_FIXTURE_GONE", "root", "os:linux" },
  }
  local found = tree_build.fixture_promises(declared, legs, driver)
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("ci.fixtures.b_test requires env:COSMIC_FIXTURE_GONE, which ci/orchestration.tl " ..
      "never sets", 1, true), found[1])
  assert(support.nth(found, 2):find("ci.fixtures.b_test requires root, which no CI leg promises", 1, true), found[2])
  assert(#tree_build.fixture_promises({}, { linux = { "nope" } }, driver) == 0, "a refused promise is told once")
  local longer = tree_build.fixture_promises({ ["ci.fixtures.c_test"] = { "env:COSMIC_FIXTURE_TARG", "nope" } },
    { linux = { "nope" } }, driver)
  assert(#longer == 2, "a longer name set is not the name, and a refused promise meets nothing: " ..
      table.concat(longer, "\n"))
end

--- The legs are read out of ci/capabilities.json, and a file
--- that holds no `legs` of lists of names is refused.
local function test_the_legs_are_read_from_the_capabilities_file(dir: string)
  assert(Fs.mkdirs(dir .. "/ci"))
  local path = dir .. "/ci/capabilities.json"
  assert(Fs.write(path, '{"legs": {"x": ["sandbox", "nest"], "y": []}}'))
  local legs = assert(tree_build.legs(dir))
  assert(#legs.x == 2 and legs.x[2] == "nest" and #legs.y == 0) -- checked: map_field*3
  for _, bad in ipairs({ "{}", '{"legs": {"x": 1}}', "not json", "{" }) do
    assert(Fs.write(path, bad))
    local found, why = tree_build.legs(dir)
    assert(found == nil and why:find("capabilities.json", 1, true) ~= nil, bad .. ": " .. tostring(why))
  end
end

--- The requirements a module declares are read from the working
--- database's `test_inputs` by the module that holds the source, in the
--- order written, and a module declaring none is not listed.
local function test_the_declared_requirements_are_read_by_module()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  assert(db:exec("CREATE TABLE inputs (path TEXT, source_hash TEXT)"))
  assert(db:exec("CREATE TABLE test_inputs (source_hash TEXT, ordinal INTEGER, field TEXT, value TEXT)"))
  assert(db:exec("INSERT INTO inputs VALUES ('m.a_test', 'h1'), ('m.b_test', 'h2')"))
  assert(db:exec("INSERT INTO test_inputs VALUES ('h1', 1, 'line', '3'), ('h1', 2, 'requires', 'nest'), " ..
      "('h1', 3, 'requires', 'proc'), ('h2', 1, 'host', '/proc')"))
  assert(db:exec("INSERT INTO inputs VALUES ('ci.fixtures.f_test', 'h3')"))
  assert(db:exec("INSERT INTO test_inputs VALUES ('h3', 1, 'requires', 'env:COSMIC_FIXTURE_ROOT')"))
  local found = assert(tree_build.requirements(db))
  local needs = found["m.a_test"]
  assert(needs, "m.a_test has requirements")
  assert(#needs == 2 and needs[1] == "nest" and needs[2] == "proc")
  assert(found["m.b_test"] == nil and found["ci.fixtures.f_test"] == nil)
  local fixtures = assert(tree_build.fixture_requirements(db))
  local declared_by = fixtures["ci.fixtures.f_test"]
  assert(declared_by ~= nil and #declared_by == 1 and declared_by[1] == "env:COSMIC_FIXTURE_ROOT" and
      fixtures["m.a_test"] == nil)
  local _, _ = db:close()
end

--- A module granted the zig cache starts the pinned zig, so it must require `pinned_zig`: one that does not is a
--- finding, and one that does, or is granted another cache, or is a fixture of the CI driver, is not.
local function test_a_module_granted_the_zig_cache_requires_pinned_zig()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  assert(db:exec("CREATE TABLE inputs (path TEXT, source_hash TEXT)"))
  assert(db:exec("CREATE TABLE test_inputs (source_hash TEXT, ordinal INTEGER, field TEXT, value TEXT)"))
  assert(db:exec("INSERT INTO inputs VALUES ('m.a_test', 'h1'), ('m.b_test', 'h2'), ('m.c_test', 'h3'), " ..
      "('ci.fixtures.format_test', 'h4')"))
  assert(db:exec("INSERT INTO test_inputs VALUES ('h1', 1, 'caches', 'zig'), ('h2', 1, 'caches', 'zig'), " ..
      "('h2', 2, 'requires', 'pinned_zig'), ('h3', 1, 'caches', 'bootstrap'), ('h4', 1, 'caches', 'zig')"))
  local found = assert(tree_build.unguarded_zig(db))
  assert(#found == 1, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("m.a_test is granted the zig cache and does not require pinned_zig", 1, true),
    found[1])
  local _, _ = db:close()
end

--- A test that declares `tool` or `store`, or `requires` "portable", is
--- the portable launcher's to read; the unsealed modules are those.
local function test_the_unsealed_modules_are_those_declaring_a_launcher_reader()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  assert(db:exec("CREATE TABLE inputs (path TEXT, source_hash TEXT)"))
  assert(db:exec("CREATE TABLE test_inputs (source_hash TEXT, ordinal INTEGER, field TEXT, value TEXT)"))
  assert(db:exec("INSERT INTO inputs VALUES ('m.a_test', 'h1'), ('m.b_test', 'h2'), " ..
      "('m.c_test', 'h3'), ('m.d_test', 'h4'), ('m.e_test', 'h5')"))
  assert(db:exec("INSERT INTO test_inputs VALUES ('h1', 1, 'tool', 'true'), ('h2', 1, 'store', 'true'), " ..
      "('h3', 1, 'requires', 'portable'), ('h4', 1, 'requires', 'proc'), ('h5', 1, 'nests', 'true')"))
  local found = assert(tree_build.unsealed(db))
  assert(found["m.a_test"] == true and found["m.b_test"] == true and found["m.c_test"] == true)
  assert(found["m.d_test"] ~= true and found["m.e_test"] ~= true)
  local _, _ = db:close()
end

--- A sealed test that names the launcher's contract is refused until
--- something keys it by the launcher (it declares it) or an allowance
--- says it reads none, and an allowance for a test that no longer names
--- it is stale. A comment and a call to Proc.relaunch are no mention.
local function test_a_sealed_test_naming_the_launcher_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/reads_test.tl"] = source("local env = os.getenv(\"COSMIC_PORTABLE_ARTIFACT_FD\")"),
    ["internal/build/argv_test.tl"] = source("local on = argv[2] == \"--artifact\""),
    ["internal/build/declared_test.tl"] = source("local fd = os.getenv(\"COSMIC_PORTABLE_CORE_FD\")"),
    ["internal/build/quiet_test.tl"] = source("-- COSMIC_PORTABLE_CORE_FD, said in a comment",
      "local launched = Proc.relaunch()"),
  })
  local found = tree_build.sealed_launch(db, { ["internal.build.declared_test"] = true }, {})
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^internal%.build%.argv_test names the portable launcher's contract") ~= nil, found[1])
  assert(support.nth(found, 2):find("^internal%.build%.reads_test names the portable launcher's contract") ~= nil, found[2])
  found = tree_build.sealed_launch(db, { ["internal.build.declared_test"] = true },
    { ["internal.build.argv_test"] = "a made-up start", ["internal.build.reads_test"] = "text only",
      ["internal.build.quiet_test"] = "wrongly excused" })
  assert(#found == 1 and found[1]:find("^internal%.build%.quiet_test is excused") ~= nil, table.concat(found, "\n"))
end

--- Every check runs, each line named by its check: a projection with
--- none of the tree's own anchors, stand-ins, docs or quieted records
--- fails each check that expects them, and a public member with no doc
--- comment fails the rendered docs.
local function test_a_run_names_each_check(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/thing.tl"] = source("local record thing", "end", "return thing"),
    ["cosmic/bare.tl"] = source("--- Bare.", "local record Bare", "end",
      "function Bare.go()", "end", "return Bare"),
    ["internal/build/undeclared_reader.tl"] = source('local Store = require("cosmic.store")', "local record reader", "end",
      'function reader.run(): string? local s, _ = Store.source("x") return s end', "return reader"),
  })
  local seen: mut {string: boolean} = {}
  for _, line in ipairs(tree_checks.run(db)) do
    seen[line:match("^([^:]+): ") or line] = true
  end
  for _, name in ipairs({ "doc anchors", "compiler readers", "image_hash readers", "stand-ins",
      "docs queries", "quieted", "rendered docs", "doc references", "text readers" }) do
    assert(seen[name] == true, name .. " reported nothing on a projection that has none of the tree")
  end
end

--- The checks run in copies of the process ([`internal.build.compile_fanout`]), each over a connection of its own, tell the
--- lines the process tells running them all itself, in the same order.
local function test_a_run_in_copies_tells_what_the_process_tells(dir: string)
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  local own = dir .. "/fanned"
  assert(Fs.mkdirs(own))
  local db = fixture.database(own, {
    ["internal/build/thing.tl"] = source("local record thing", "end", "return thing"),
    ["cosmic/bare.tl"] = source("--- Bare.", "local record Bare", "end",
      "function Bare.go()", "end", "return Bare"),
  })
  local listed = assert(Fs.list(own))
  local path = own .. "/" .. assert(listed[1], "the fixture wrote its database")
  local alone = table.concat(tree_checks.run(db), "\n")
  -- Closed, so the process can run no check itself: every line told is a copy's.
  assert(db:close())
  local meminfo = fanout.meminfo
  fanout.meminfo = "MemAvailable: 67108864 kB\n"
  local ran, told = pcall(function(): {string}
    return tree_checks.run(db, nil, nil, nil, nil, function(): build_schema.Build?, build_schema.Build?
      local opened, _ = Sqlite.open(path, { schema = build_schema.Build })
      return opened, nil
    end)
  end)
  fanout.meminfo = meminfo
  assert(ran, "the process ran a check itself: " .. tostring(told))
  local copied = table.concat(told, "\n")
  assert(alone:find("rendered docs: ", 1, true) ~= nil, alone)
  assert(copied == alone, "the copies told:\n" .. copied .. "\nthe process:\n" .. alone)
end

--- A check whose lines are held does not run, and its lines, a blank one among them, are told where it would print
--- them; each check that runs is told with its lines, and a run that holds every check's lines tells what one that ran
--- them all did.
local function test_a_held_checks_lines_stand_for_it(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/bare.tl"] = source("--- Bare.", "local record Bare", "end",
      "function Bare.go()", "end", "return Bare"),
  })
  local alone = table.concat(tree_checks.run(db), "\n")
  local told: mut {string: {string}} = {}
  local none: tree_checks.Held = { lines = {}, found = function(name: string, lines: {string})
    told[name] = lines
  end }
  assert(table.concat(tree_checks.run(db, nil, nil, nil, nil, nil, none), "\n") == alone)
  assert(told["rendered docs"] ~= nil and told["plurals"] ~= nil, "a check that ran was not told")
  local all: tree_checks.Held = { lines = told, found = function(name: string, _: {string})
    error("a check ran though every one was held: " .. name)
  end }
  assert(table.concat(tree_checks.run(db, nil, nil, nil, nil, nil, all), "\n") == alone)
  told = {}
  local some: tree_checks.Held = { lines = { ["rendered docs"] = { "held line", "" } },
    found = function(name: string, lines: {string}) told[name] = lines end }
  local lines = tree_checks.run(db, nil, nil, nil, nil, nil, some)
  assert(told["rendered docs"] == nil, "a held check ran")
  local rendered: mut {string} = {}
  for _, line in ipairs(lines) do
    if line:find("rendered docs: ", 1, true) == 1 then rendered[#rendered + 1] = line end
  end
  assert(table.concat(rendered, "|") == "rendered docs: held line|rendered docs: ", table.concat(lines, "\n"))
end

--- A public `---` doc that carries a TODO or cites the build, the C or an
--- internal module is refused with the rule and the fix; a `--` comment
--- may hold both, a private symbol's doc is not shown, nor is a code
--- span's definition, and an exemption whose doc no longer breaks the
--- rule is stale.
local function test_a_public_doc_naming_internals_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "local record thing",
      "end",
      "--- Does it, as internal/build/thing.tl does.",
      "function thing.a() end",
      "--- Does it. TODO: do more.",
      "function thing.b() end",
      "--- Does it through core/thing.c and internal.cosmic.thing.",
      "function thing.c() end",
      "--- Does it as internal.build.thing does, or vendor/thing, not build.zig.",
      "function thing.d() end",
      "--- Does it plainly (127.a.b.c, <errno.h>, e.g. `o/build.db`, and the build.then it did).",
      "function thing.e() end",
      "-- TODO: do more, as internal/build/thing.tl does.",
      "",
      "function thing.f() end",
      "--- Private, in core/thing.c.",
      "local function g() end",
      "return thing"),
    ["internal/build/thing.tl"] = source("local record thing", "end", "return thing"),
    ["internal/build/zig.tl"] = source("local record zig", "end", "return zig"),
  })
  local found = tree_docs.public_docs(db, {})
  local text = table.concat(found, "\n")
  assert(#found == 6, text)
  assert(found[1]:find("^cosmic/thing%.tl:5: cosmic%.thing a: .*`internal/build/thing%.tl`.*%(path rule%) %-%- say what a caller needs") ~=
      nil, text)
  assert(support.nth(found, 2):find("^cosmic/thing%.tl:7: .*`TODO:` %(todo rule%).*`%-%-` comment") ~= nil, text)
  assert(support.nth(found, 3):find("^cosmic/thing%.tl:9: .*`core/thing%.c`") ~= nil, text)
  assert(support.nth(found, 4):find("^cosmic/thing%.tl:9: .*`internal%.cosmic%.thing%.`") ~= nil, text)
  assert(support.nth(found, 5):find("^cosmic/thing%.tl:11: .*`internal%.build%.thing`") ~= nil, text)
  assert(support.nth(found, 6):find("^cosmic/thing%.tl:11: .*`vendor/thing,`") ~= nil, text)
  local excused = {
    ["cosmic.thing a path"] = "a",
    ["cosmic.thing b todo"] = "b",
    ["cosmic.thing c path"] = "c",
    ["cosmic.thing d path"] = "d",
    ["cosmic.thing e path"] = "unneeded",
  }
  found = tree_docs.public_docs(db, excused)
  assert(#found == 1 and found[1]:find("^cosmic.thing e path: exempt, but") ~= nil,
    table.concat(found, "\n"))
  -- Held to some files, the docs of the rest say nothing, nor does an exemption nothing named matches.
  found = tree_docs.public_docs(db, { ["cosmic.thing a path"] = "a", ["cosmic.thing x path"] = "unneeded" },
    { ["cosmic/thing.tl"] = true })
  assert(#found == 5 and found[1]:find("^cosmic/thing%.tl:7: .*%(todo rule%)") ~= nil, table.concat(found, "\n"))
  found = tree_docs.public_docs(db, {}, { ["cosmic/other.tl"] = true })
  assert(#found == 0, table.concat(found, "\n"))
  local clean = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "--- Things.",
      "local record thing",
      "end",
      "--- Does it, and says what a caller needs, as [`thing.b`] does.",
      "---",
      "--- [`thing.b`]: ../core/thing.c",
      "function thing.a() end",
      "--- Does it.",
      "function thing.b() end",
      "return thing"),
    ["internal/build/internal.tl"] = source(
      "--- Cites core/thing.c, TODO: freely.",
      "local record internal",
      "end",
      "return internal"),
  })
  found = tree_docs.public_docs(clean, {})
  assert(#found == 0, table.concat(found, "\n"))
end

--- The checkers that read the sources for the plurals.
--- A literal plural after a number is refused -- joined by `..` to a
--- length, `tostring(...)` or a literal, or after a `%d` -- with the fix;
--- [`plural.count`], a verb after a number, a label (`at byte %d`), a
--- comment and a test source pass, and an exemption nothing needs is stale.
local function test_a_literal_plural_after_a_number_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/count.tl"] = source(
      "local record count",
      "end",
      "function count.a(rows: {string}): string",
      "  return #rows .. \" tests\"",
      "end",
      "function count.b(n: integer): string",
      "  return \"has \" .. tostring(n) ..",
      "    \" files in it\"",
      "end",
      "function count.c(n: integer): string",
      "  return (\"%d of %d tests\"):format(n, n)",
      "end",
      "function count.d(a: integer, b: integer): string",
      "  return (a - b) .. \" rows\"",
      "end",
      "function count.e(stores: integer): string",
      "  return stores .. \" closure stores\"",
      "end",
      "return count"),
    ["internal/build/fine.tl"] = source(
      "local plural = { count = function(n: integer, s: string): string return s end }",
      "local record fine",
      "end",
      "function fine.a(rows: {string}, at: integer, name: string): string",
      "  -- #rows .. \" tests\" in a comment",
      "  return plural.count(#rows, \"test\") .. name .. \" is here\" ..",
      "    (\"at byte %d needs\"):format(at) .. (\"%d of %s\"):format(at, name) ..",
      "    (\"iters=%d\"):format(at) .. #rows .. \" is the count\" .. name .. \" needs it\"",
      "end",
      "return fine"),
    ["internal/build/fine_test.tl"] = source(
      "local function test_x(rows: {string})",
      "  local _ = #rows .. \" tests\"",
      "end"),
  })
  local found = tree_docs.plurals(db, {}, {})
  local text = table.concat(found, "\n")
  assert(#found == 5, text)
  assert(found[1]:find("^internal/build/count%.tl:4: .*`tests`.*plural%.count") ~= nil, text)
  assert(support.nth(found, 2):find("^internal/build/count%.tl:8: .*`files`") ~= nil, text)
  assert(support.nth(found, 3):find("^internal/build/count%.tl:11: .*`tests`.*plural%.noun") ~= nil, text)
  assert(support.nth(found, 4):find("^internal/build/count%.tl:14: .*`rows`") ~= nil, text)
  assert(support.nth(found, 5):find("^internal/build/count%.tl:17: .*`stores`") ~= nil, text)
  found = tree_docs.plurals(db, { { "ci/x.tl", "return #arg .. \" arguments\"\n" } }, {
    ["internal/build/count.tl:tests"] = "always many", ["internal/build/count.tl:files"] = "always many",
    ["internal/build/count.tl:rows"] = "always many", ["internal/build/count.tl:stores"] = "always many",
    ["internal/build/fine.tl:tests"] = "unneeded" })
  assert(#found == 2 and found[1]:find("^ci/x%.tl:1: .*`arguments`") ~= nil and
      support.nth(found, 2):find("^internal/build/fine%.tl:tests: exempt, but nothing") ~= nil, table.concat(found, "\n"))
  -- A source with an optional type is read as written.
  local newer = { { "ci/x.tl", "local function f(rows: {string}, x: string?): string\n" ..
      "  return #rows .. \" tests\"\nend\nreturn f\n" } }
  local second = tree_docs.plurals(db, newer, {})
  local last = assert(second[#second])
  assert(last:find("^ci/x%.tl:2: .*`tests`") ~= nil, table.concat(second, "\n"))
end

--- The plurals found before the checks stand for a file's only while its text is the one read: a file whose text has moved
--- since is read again, a file the check does not read is found nothing in, and a source that does not parse is found
--- nothing in and is named by the check.
local function test_plurals_found_before_stand_for_the_same_text(dir: string)
  local text = source("local n = 2", "return n .. \" tests\"")
  local db = fixture.database(dir, {
    ["internal/build/count.tl"] = text,
    ["internal/build/moved.tl"] = source("local n = 2", "return n .. \" rows\""),
  })
  assert(PluralSites.found_in("internal/build/count_test.tl", text) == nil)
  assert(PluralSites.found_in("examples/count.tl", text) == nil)
  assert(PluralSites.found_in("internal/build/count.tl", "if x then\n") == nil)
  local counted = assert(PluralSites.found_in("internal/build/count.tl", text))
  assert(counted.source == text and #counted.sites == 1)
  local site = assert(counted.sites[1])
  assert(site[1] == "2" and site[2] == "tests", table.concat(site, "|"))
  local edited: mut {string} = {}
  for at, part in ipairs(site) do
    edited[#edited + 1] = if at == 2 then "kept" else part end
  end
  local kept: tree_docs.Plurals = { source = counted.source, sites = { edited } }
  local read: {string: tree_docs.Plurals} = {
    ["internal/build/count.tl"] = kept,
    ["internal/build/moved.tl"] = { source = "return 1\n", sites = {} },
  }
  local found = tree_docs.plurals(db, {}, {}, read)
  local all = table.concat(found, "\n")
  assert(#found == 2, all)
  assert(assert(found[1]):find("^internal/build/count%.tl:2: .*`kept`") ~= nil, all)
  assert(assert(found[2]):find("^internal/build/moved%.tl:2: .*`rows`") ~= nil, all)
  local unread = tree_docs.plurals(db, { { "ci/bad.tl", "if x then\n" } }, {})
  assert(assert(unread[#unread]):find("^ci/bad%.tl: cannot read it to check its plurals: ") ~= nil,
    table.concat(unread, "\n"))
end

--- The plurals of some files, as a run of `cosmic fix` over some paths holds them: each file the whole tree's check reads
--- is held to it, an exemption still counts, a file the check does not read (a test, one outside the tool's trees, one
--- under `testdata/`) is passed over, and an exemption nothing
--- named matches is no line, since the files not named may match it.
local function test_the_plurals_of_some_files_are_the_whole_checks_lines_for_them()
  local counting = source("local n = 2", "return n .. \" tests\"")
  local found = tree_docs.plurals_of({
    { "cosmic/count.tl", counting },
    { "ci/rows.tl", source("local n = 2", "return n .. \" rows\"") },
    { "internal/build/kept.tl", source("local n = 2", "return n .. \" files\"") },
    { "cosmic/count_test.tl", counting },
    { "examples/count.tl", counting },
    { "ci/testdata/portable/count.tl", counting },
  }, { ["internal/build/kept.tl:files"] = "always many", ["internal/build/gone.tl:files"] = "nothing answers" })
  local all = table.concat(found, "\n")
  assert(#found == 2, all)
  assert(assert(found[1]):find("^cosmic/count%.tl:2: .*`tests`") ~= nil, all)
  assert(assert(found[2]):find("^ci/rows%.tl:2: .*`rows`") ~= nil, all)
end

--- The whole tree's check reads the files a run of some paths does: a module of `ci/` is held to the plurals, one under
--- its `testdata/` is not, so `cosmic fix ci/x.tl` and `cosmic fix --check .` agree on it.
local function test_the_whole_check_holds_ci_to_the_plurals(dir: string)
  local counting = source("local n = 2", "return n .. \" rows\"")
  local db = fixture.database(dir, {
    ["ci/rows.tl"] = counting,
    ["ci/testdata/portable/rows.tl"] = counting,
  })
  local found = tree_docs.plurals(db, {}, {})
  local all = table.concat(found, "\n")
  assert(#found == 1 and assert(found[1]):find("^ci/rows%.tl:2: .*`rows`") ~= nil, all)
  local some = tree_docs.plurals_of({ { "ci/rows.tl", counting }, { "ci/testdata/portable/rows.tl", counting } }, {})
  assert(table.concat(some, "\n") == all, "a run of some paths found " .. table.concat(some, "\n"))
end

--- A file under `ci/testdata` that does not type-check is named with its
--- line; a test module is not refused for functions nothing calls, any other file for an unused one.
local function test_ci_testdata_type_errors_are_named(dir: string)
  local base = dir .. "/tree/ci/testdata/sub"
  assert(Fs.mkdirs(base))
  assert(Fs.write(base .. "/good_test.tl", "local function test_x()\n  assert(true)\nend\n"))
  assert(Fs.write(base .. "/bad.tl", "local x: integer = \"s\"\nreturn x\n"))
  assert(Fs.write(base .. "/loose.tl", "local function helper() end\nreturn 1\n"))
  assert(Fs.write(base .. "/foreign.tl", "local m = require(\"ci.nowhere\")\nreturn m\n"))
  local found = tree_ci.ci_testdata(dir .. "/tree")
  local all = table.concat(found, "\n")
  assert(found[1] ~= nil and support.nth(found, 1):find("^ci/testdata/sub/bad%.tl:1:") ~= nil, all)
  assert(all:find("ci/testdata/sub/foreign.tl", 1, true) ~= nil, all)
  assert(all:find("good_test", 1, true) == nil, all)
  assert(all:find("ci/testdata/sub/loose.tl:1:", 1, true) ~= nil, all)
  assert(#tree_ci.ci_testdata(dir .. "/nowhere") == 0)
end

--- An unused local is as unused as an unused import: a test module under
--- `ci/testdata` is not refused for one, and any other file is.
local function test_an_unused_local_in_ci_testdata_follows_the_unused_rule(dir: string)
  local base = dir .. "/tree/ci/testdata/sub"
  assert(Fs.mkdirs(base))
  assert(Fs.write(base .. "/zz_test.tl", "local function test_x()\n  local lonely = 1\n  assert(true)\nend\n"))
  assert(Fs.write(base .. "/label.tl", "do\n  local lonely = 1\nend\nreturn 1\n"))
  local found = tree_ci.ci_testdata(dir .. "/tree")
  local all = table.concat(found, "\n")
  assert(all:find("zz_test", 1, true) == nil, all)
  assert(all:find("ci/testdata/sub/label.tl:2:", 1, true) ~= nil, all)
end

--- A module of `ci/` may require only `ci.*` and `cosmic.*`, which the pinned release gives it from the stage; one that
--- requires another module of the tree is named. Fixtures and testdata, projects of their own, are not read.
local function test_a_ci_module_that_requires_outside_ci_and_the_stdlib_is_named(dir: string)
  local base = dir .. "/reqtree/ci"
  assert(Fs.mkdirs(base .. "/fixtures/x"))
  assert(Fs.mkdirs(base .. "/testdata"))
  assert(Fs.write(base .. "/fine.tl", "local Fs = require(\"cosmic.fs\")\nlocal o = require(\"ci.other\")\n" ..
      "return { Fs, o }\n"))
  assert(Fs.write(base .. "/reach.tl", "local identity = require(\"internal.build.identity\")\nreturn identity\n"))
  assert(Fs.write(base .. "/fixtures/x/main.tl", "local a = require(\"lang.ast\")\nreturn a\n"))
  assert(Fs.write(base .. "/testdata/t.tl", "local a = require(\"lang.ast\")\nreturn a\n"))
  local found = tree_ci.ci_requires(dir .. "/reqtree")
  local all = table.concat(found, "\n")
  assert(#found == 1, all)
  assert(all:find("ci/reach.tl: requires `internal.build.identity`", 1, true) ~= nil, all)
end

--- A name the scope builder cannot resolve, and a declaration that hides one, are refused past
--- their pins with the place, the message and the fix; the globals are the ones the tree's
--- declaration file declares; the fork's files are not read; a pin above what the tree has is
--- told to fall.
local function test_a_name_the_scope_builder_cannot_resolve_is_refused_with_its_fix_unless_a_marker_holds_it(dir: string)
  local root = dir .. "/scoperoot"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.mkdirs(root .. "/vendor"))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", source("global print: integer")))
  assert(Fs.write(root .. "/internal/build/ok.tl", source("local x = 1", "print(x)", "return x")))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x = 1", "local x = 2", "print(y)", "return x")))
  assert(Fs.write(root .. "/vendor/v.tl", source("print(unknown_to_vendor)")))
  local found = table.concat(tree_checked.scoped(root), "\n")
  assert(found:find("internal/build/bad.tl:2:7: variable `x` shadows the variable `x` declared at 1:7 (shadows): to change the existing", 1, true) and
      found:find("internal/build/bad.tl:3:7: `y` is not declared (unknown_variable): declare it with `local y = ...`", 1, true) and
      found:find("internal/build/bad.tl: 1 error of shadows in its scopes on line 2, marked 0; follow the fix above rather than add a marker",
        1, true),
    found)
  assert(not found:find("ok.tl", 1, true) and not found:find("lang/stdlib.d.tl", 1, true) and
      not found:find("vendor", 1, true) and not found:find("print", 1, true), found)
  -- a marker on each line holds each finding, and the one of a line with none is still told
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x = 1", "local x = 2 -- scoped: shadows", "print(y) -- scoped: unknown_variable",
    "return x")))
  local marked = tree_checked.scoped(root)
  assert(#marked == 0, table.concat(marked, "\n"))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x = 1", "local x = 2 -- scoped: shadows", "print(y)", "return x")))
  local one = table.concat(tree_checked.scoped(root), "\n")
  assert(one:find("internal/build/bad.tl:3:7: `y` is not declared (unknown_variable)", 1, true) ~= nil and not one:find("(shadows)", 1, true), one)
end

--- A declaration the lowering refuses is listed with the place, the message and the fix, unless a marker holds it; a
--- module imported by a literal name is found; a pin above what the
--- tree has is told to fall.
local function test_a_declaration_the_lowering_refuses_is_refused_with_its_fix_and_held_by_its_marker(dir: string)
  local root = dir .. "/declareroot"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lib"))
  assert(Fs.write(root .. "/lib/shape.tl", source("local record Shape", "  n: integer", "end", "return Shape")))
  assert(Fs.write(root .. "/internal/build/ok.tl", source("local type Shape = require(\"lib.shape\")", "local x: Shape", "return x")))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local type Shape = require(\"lib.shape\")",
    "local x: {Shape: string?}", "local y: {number: integer}", "local z: {string?}", "return x")))
  local found = table.concat(tree_checked.declared(root), "\n")
  assert(found:find("internal/build/bad.tl:3:11: a map is keyed by `integer`, not `number`", 1, true) and
      found:find("(float_key): key by `integer`", 1, true) and
      found:find("internal/build/bad.tl: 1 error of float_key in its declarations on line 3, marked 0; follow the fix above rather than add a marker",
        1, true),
    found)
  assert(found:find("array_of_optional", 1, true), found)
  assert(not found:find("ok.tl", 1, true), found)
  local held = source("local type Shape = require(\"lib.shape\")", "local x: {Shape: string?} -- declared: array_of_optional",
    "local y: {number: integer} -- declared: float_key", "local z: {string?} -- declared: array_of_optional", "return x")
  assert(Fs.write(root .. "/internal/build/bad.tl", held))
  local only = tree_checked.declared(root)
  assert(#only == 0, table.concat(only, "\n"))
  -- a marker whose finding is gone is stale, and one for the wrong code holds nothing
  assert(Fs.write(root .. "/internal/build/bad.tl", (held:gsub("{string%?} %-%- declared: array_of_optional", "{string} -- declared: array_of_optional"))))
  local stale = table.concat(tree_checked.declared(root), "\n")
  assert(stale:find("internal/build/bad.tl:4: its marker holds 1 finding of array_of_optional that the line no longer has", 1, true), stale)
  assert(Fs.write(root .. "/internal/build/bad.tl", (held:gsub("declared: float_key", "declared: key_type"))))
  local wrong = table.concat(tree_checked.declared(root), "\n")
  assert(wrong:find("(float_key)", 1, true) and wrong:find("its marker holds 1 finding of key_type", 1, true), wrong)
end

--- Narrowed to some files (`only`), the checks judge those files alone, against the modules they require: a file
--- that requires a named one waits for the run of the whole tree, as does a module a named file requires, and one
--- that requires none is not read.
local function test_the_checks_narrowed_to_a_file_judge_it_against_what_it_requires(dir: string)
  local root = dir .. "/narrowed"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/named.tl", source("local record Named", "  n: integer", "end",
    "local wrong: integer = \"named\"", "return Named")))
  assert(Fs.write(root .. "/internal/build/above.tl", source("local Named = require(\"internal.build.named\")",
    "local r: Named = { n = \"above\" }", "return r")))
  assert(Fs.write(root .. "/internal/build/apart.tl", source("local n: integer = \"apart\"", "return n")))
  local checked = table.concat(tree_checked.checked(root, nil, nil, nil, { ["internal/build/above.tl"] = true }), "\n")
  -- The record it requires is read: its field's type is what judges the line.
  assert(checked:find("internal/build/above.tl:2:", 1, true), checked)
  assert(checked:find("internal/build/named.tl", 1, true) == nil, checked)
  assert(checked:find("internal/build/apart.tl", 1, true) == nil, checked)
  checked = table.concat(tree_checked.checked(root, nil, nil, nil, { ["internal/build/named.tl"] = true }), "\n")
  assert(checked:find("internal/build/named.tl:4:", 1, true), checked)
  assert(checked:find("internal/build/above.tl", 1, true) == nil, checked)
  local whole = table.concat(tree_checked.checked(root), "\n")
  assert(whole:find("internal/build/apart.tl:1:", 1, true) and whole:find("internal/build/above.tl:2:", 1, true), whole)
  local only = { ["internal/build/named.tl"] = true }
  assert(#tree_checked.scoped(root, nil, nil, only) == 0, table.concat(tree_checked.scoped(root, nil, nil, only), "\n"))
end

--- Files that require each other reach the same modules, and keep their own results.
local function test_files_that_require_each_other_keep_their_own_answers_in_the_memo(dir: string)
  local root = dir .. "/declarecycle"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/a.tl", source("local b = require(\"internal.build.b\")", "local x: {number: integer}", "return b")))
  assert(Fs.write(root .. "/internal/build/b.tl", source("local a = require(\"internal.build.a\")", "local y: {any: integer}", "return a")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.declared(root, memo), "\n")
  assert(plain:find("internal/build/a.tl:2:", 1, true) and plain:find("internal/build/b.tl:2:", 1, true), plain)
  assert(table.concat(tree_checked.declared(root, memo), "\n") == plain)
  assert(memo:close())
end

--- A file whose translation does not parse is lowered for the files that import it and counts nothing of its own
--- and the files of a `testdata` directory are not read.
local function test_a_file_that_does_not_parse_and_a_testdata_file_count_no_errors_of_their_own(dir: string)
  local root = dir .. "/declarebroken"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lab/testdata"))
  assert(Fs.write(root .. "/internal/build/broken.tl", source("local record R", "  n: integer", "end", "local t: {{string, integer}}",
    "local x: {number: integer}", "return R")))
  assert(Fs.write(root .. "/internal/build/user.tl", source("local type R = require(\"internal.build.broken\")", "local y: R", "local z: {R: integer}", "return y")))
  assert(Fs.write(root .. "/lab/testdata/t.tl", source("local x: {number: integer}", "return x")))
  assert(Fs.write(root .. "/lab/testdata/u.tl", source("local type Gone = require(\"gone\")", "local g: Gone", "return g")))
  assert(#tree_checked.declared(root) == 0, table.concat(tree_checked.declared(root), "\n"))
end

--- The result for a file is kept under the sources of every module it requires: a change to a module it
--- imports, however far, misses; an unrelated file does not.
local function test_a_memo_answers_the_declaration_check_until_a_module_a_file_requires_changes(dir: string)
  local root = dir .. "/declarememo"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/lang/declarations.tl", "-- one\n"))
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  n: integer", "end", "return Base")))
  assert(Fs.write(root .. "/internal/build/mid.tl", source("local type Base = require(\"internal.build.base\")", "local record Mid", "  b: Base", "end", "return Mid")))
  assert(Fs.write(root .. "/internal/build/top.tl", source("local type Mid = require(\"internal.build.mid\")", "local x: {number: Mid}", "return x")))
  assert(Fs.write(root .. "/internal/build/alone.tl", source("local x: {number: integer}", "return x")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.declared(root), "\n")
  assert(plain:find("internal/build/top.tl:2:", 1, true) and plain:find("internal/build/alone.tl:1:", 1, true), plain)
  assert(table.concat(tree_checked.declared(root, memo), "\n") == plain)
  local count = assert(memo:rows("SELECT count(*) FROM check_memo WHERE kind = 'declared'"))
  assert(support.nth(count, 1):integer(1) == 5, "the four files and the code")
  -- Plant another result under every key: a run that finds it did not lower.
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE kind = 'declared'", { { text = "N\nE\tkey_type\t7\t9\tplanted\tdo it" } }))
  local hit = table.concat(tree_checked.declared(root, memo), "\n")
  assert(hit:find("internal/build/top.tl:7:9: planted (key_type): do it", 1, true) ~= nil and not hit:find("float_key", 1, true), hit)
  -- A module far below changed: the files that require it, through others, are lowered again; one that does not is not.
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  m: integer", "end", "return Base")))
  local again = table.concat(tree_checked.declared(root, memo), "\n")
  assert(again:find("internal/build/top.tl:2:", 1, true) ~= nil and again:find("internal/build/mid.tl", 1, true) == nil, again)
  assert(again:find("internal/build/alone.tl:7:9: planted", 1, true), again)
  assert(memo:close())
end

--- What a file reads of a module it requires is its tokens, not its comments or its blank lines: an edit to either of a
--- module misses the module's own result alone, and an edit to a token misses the files that require it as well.
local function test_a_comment_in_a_module_misses_its_own_answer_and_no_other_file_of_the_declaration_check(dir: string)
  local root = dir .. "/declareshape"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  n: integer", "end", "return Base")))
  assert(Fs.write(root .. "/internal/build/mid.tl", source("local type Base = require(\"internal.build.base\")", "local record Mid", "  b: Base", "end", "return Mid")))
  assert(Fs.write(root .. "/internal/build/top.tl", source("local type Mid = require(\"internal.build.mid\")", "local x: {number: Mid}", "return x")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.declared(root, memo), "\n")
  assert(plain:find("internal/build/top.tl:2:", 1, true), plain)
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE kind = 'declared'", { { text = "N\nE\tkey_type\t7\t9\tplanted\tdo it" } }))
  -- A comment, a doc comment and blank lines in the module far below: only its own file is lowered again.
  assert(Fs.write(root .. "/internal/build/base.tl", source("-- a comment", "local record Base", "  --- the count", "  n: integer -- here", "end", "", "", "return Base")))
  local commented = table.concat(tree_checked.declared(root, memo), "\n")
  assert(commented:find("internal/build/top.tl:7:9: planted", 1, true) and commented:find("internal/build/mid.tl:7:9: planted", 1, true), commented)
  assert(commented:find("internal/build/base.tl", 1, true) == nil, "the module itself was answered from the memo: " .. commented)
  -- A token of it changed: the files that require it, through another, are lowered again.
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  m: integer", "end", "return Base")))
  local changed = table.concat(tree_checked.declared(root, memo), "\n")
  assert(changed:find("internal/build/top.tl:2:", 1, true) ~= nil and not changed:find("planted", 1, true), changed)
  assert(memo:close())
end

--- Each declaration file that decides what the check finds is in the memo's salt by its text: a change to any of
--- them misses. The code that checks goes in by the tool's bytecode of it ([`check_memo.salt`]), so the tree's text of
--- a module the tool holds moves nothing.
local function test_a_change_to_the_code_or_the_declarations_the_declaration_check_reads_misses_the_memo(dir: string)
  local root = dir .. "/declaresalt"
  local salted: {string} = { "lang/prelude.d.tl", "lang/stdlib.d.tl", "core/syscalls.h", "core/process.h",
    "core/socket.h" }
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/lang"))
  for _, path in ipairs(salted) do
    assert(Fs.write(root .. "/" .. path, "-- one\n"))
  end
  assert(Fs.write(root .. "/lang/ast.tl", "-- one\n"))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x: {number: integer}", "return x")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.declared(root, memo), "\n")
  assert(plain:find("(float_key)", 1, true), plain)
  assert(memo:run("UPDATE check_memo SET value = ?1", { { text = "N\nE\tkey_type\t7\t9\tplanted\tdo it" } }))
  assert(Fs.write(root .. "/lang/ast.tl", "-- two\n"))
  local held = table.concat(tree_checked.declared(root, memo), "\n")
  assert(held:find("planted", 1, true), "the tree's text of a module the tool holds moved the key: " .. held)
  for _, path in ipairs(salted) do
    assert(memo:run("UPDATE check_memo SET value = ?1", { { text = "N\nE\tkey_type\t7\t9\tplanted\tdo it" } }))
    local hit = table.concat(tree_checked.declared(root, memo), "\n")
    assert(hit:find("planted", 1, true), path .. " moved the key by itself: " .. hit)
    assert(Fs.write(root .. "/" .. path, "-- two " .. path .. "\n"))
    local missed = table.concat(tree_checked.declared(root, memo), "\n")
    assert(missed:find("(float_key)", 1, true) ~= nil and not missed:find("planted", 1, true), path .. " is not in the salt: " .. missed)
  end
  assert(memo:close())
end

--- A mistake in a body is listed with the place, the message and the fix, unless a marker holds it, in a file that imports the
--- declarations it uses; the fork's file, a declaration file, a file whose translation does not parse and the files of
--- a `testdata` directory are not checked; a marker above what the tree has is stale.
local function test_a_mistake_in_a_body_is_refused_with_its_fix_and_held_by_its_marker(dir: string)
  local root = dir .. "/checkroot"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lab/testdata"))
  assert(Fs.write(root .. "/internal/build/shape.tl", source("local record Shape", "  n: integer", "end", "return Shape")))
  assert(Fs.write(root .. "/internal/build/ok.tl", source("local Shape = require(\"internal.build.shape\")", "local s: Shape = { n = 1 }")))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local Shape = require(\"internal.build.shape\")", "local s: Shape = { n = 1.5 }",
    "local t: integer = 3.5")))
  assert(Fs.write(root .. "/internal/build/broken.tl", source("local t: {{string, integer}}", "local u: integer = 3.5", "return t")))
  assert(Fs.write(root .. "/internal/build/types.d.tl", source("global record Gone", "  n: integer", "end")))
  assert(Fs.write(root .. "/lab/testdata/t.tl", source("local u: integer = 3.5", "return u")))
  local found = table.concat(tree_checked.checked(root), "\n")
  assert(found:find("internal/build/bad.tl:2:24: `1.5` is `number`, where `integer` is wanted as the field `n` of `Shape`", 1, true) and
      found:find("(not_assignable): convert with `math.tointeger(1.5)` or `math.floor(1.5)`", 1, true) and
      found:find("internal/build/bad.tl:3:20:", 1, true) and
      found:find("internal/build/bad.tl: 1 error of not_assignable in its bodies on line 3, marked 0; follow the fix above rather than add a marker",
        1, true),
    found)
  assert(not found:find("ok.tl", 1, true) and not found:find("broken.tl", 1, true) and
      not found:find("testdata", 1, true), found)
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local Shape = require(\"internal.build.shape\")",
    "local s: Shape = { n = 1.5 } -- checked: not_assignable", "local t: integer = 3.5 -- checked: not_assignable")))
  local held = tree_checked.checked(root)
  assert(#held == 0, table.concat(held, "\n"))
  -- the count of a marker is the findings it holds: one more is stale, one less leaves the line refused
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local Shape = require(\"internal.build.shape\")",
    "local s: Shape = { n = 1.5 } -- checked: not_assignable*2", "local t: integer = 3.5")))
  local both = table.concat(tree_checked.checked(root), "\n")
  assert(both:find("internal/build/bad.tl:2: its marker holds 1 finding of not_assignable", 1, true) and
      both:find("1 error of not_assignable in its bodies on line 3, marked 0", 1, true), both)
end

--- The phases of a check that lowered files are timed, and a run the memo settles times none.
local function test_the_phases_of_a_check_are_timed_for_the_files_the_memo_lacked(dir: string)
  local root = dir .. "/checkphases"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/a.tl", source("local n: integer = 3.5")))
  local memo = assert(Sqlite.memory())
  local phases: {string: integer} = {}
  local first = table.concat(tree_checked.checked(root, memo, phases), "\n")
  assert(phases.prepare > 0 and phases.lower > 0 and phases.check > 0, first) -- checked: map_field*3
  local again: {string: integer} = {}
  assert(table.concat(tree_checked.checked(root, memo, again), "\n") == first)
  assert(again.check == nil) -- checked: map_field
  assert(memo:close())
end

--- The result for a file is kept under the sources of every module it requires and of the checker: a change to a
--- module it imports, however far, or to the checker misses; an unrelated file does not.
local function test_a_memo_answers_the_body_check_until_a_module_a_file_requires_or_the_checker_changes(dir: string)
  local root = dir .. "/checkmemo"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  n: integer", "end", "return Base")))
  assert(Fs.write(root .. "/internal/build/top.tl", source("local Base = require(\"internal.build.base\")", "local b: Base = { n = 1.5 }")))
  assert(Fs.write(root .. "/internal/build/alone.tl", source("local x: integer = 1.5")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.checked(root, memo), "\n")
  assert(plain:find("internal/build/top.tl:2:", 1, true) and plain:find("internal/build/alone.tl:1:", 1, true), plain)
  local count = assert(memo:rows("SELECT count(*) FROM check_memo WHERE kind = 'checked'"))
  assert(support.nth(count, 1):integer(1) == 3, "the three files: " .. tostring(support.nth(count, 1):integer(1)))
  assert(memo:run("UPDATE check_memo SET value = ?1 WHERE kind = 'checked'", { { text = "N\nE\tnil_not_allowed\t7\t9\tplanted\tdo it" } }))
  local hit = table.concat(tree_checked.checked(root, memo), "\n")
  assert(hit:find("internal/build/top.tl:7:9: planted (nil_not_allowed): do it", 1, true) ~= nil and not hit:find("not_assignable", 1, true), hit)
  assert(Fs.write(root .. "/internal/build/base.tl", source("local record Base", "  n: integer", "  m: integer", "end", "return Base")))
  local again = table.concat(tree_checked.checked(root, memo), "\n")
  assert(again:find("internal/build/top.tl:2:", 1, true) and again:find("not_assignable", 1, true), again)
  assert(again:find("internal/build/alone.tl:7:9: planted", 1, true), again)
  assert(memo:close())
end

--- Each declaration file that decides what the check finds is in the memo's salt by its text; the code that checks
--- goes in by the tool's bytecode of it, as the declaration check's does.
local function test_a_change_to_the_code_or_the_declarations_the_body_check_reads_misses_the_memo(dir: string)
  local root = dir .. "/checksalt"
  local salted: {string} = { "lang/prelude.d.tl", "lang/stdlib.d.tl", "core/syscalls.h", "core/process.h",
    "core/socket.h" }
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.mkdirs(root .. "/lang"))
  for _, path in ipairs(salted) do
    assert(Fs.write(root .. "/" .. path, "-- one\n"))
  end
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x: integer = 1.5")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.checked(root, memo), "\n")
  assert(plain:find("(not_assignable)", 1, true), plain)
  for _, path in ipairs(salted) do
    assert(memo:run("UPDATE check_memo SET value = ?1", { { text = "N\nE\tnil_not_allowed\t7\t9\tplanted\tdo it" } }))
    local hit = table.concat(tree_checked.checked(root, memo), "\n")
    assert(hit:find("planted", 1, true), path .. " moved the key by itself: " .. hit)
    assert(Fs.write(root .. "/" .. path, "-- two " .. path .. "\n"))
    local missed = table.concat(tree_checked.checked(root, memo), "\n")
    assert(missed:find("(not_assignable)", 1, true) ~= nil and not missed:find("planted", 1, true), path .. " is not in the salt: " .. missed)
  end
  assert(memo:close())
end

--- A file that has not changed is not scoped again: its findings come from the memo. A change to
--- the file or the declarations is a miss; the code that scopes it is keyed by the tool's bytecode of it.
local function test_a_memo_answers_the_scope_check_for_a_file_that_has_not_changed(dir: string)
  local root = dir .. "/scopememo"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/lang/scopes.tl", "-- one\n"))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", source("global print: integer")))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("print(y)", "return 1")))
  local memo = assert(Sqlite.memory())
  local plain = table.concat(tree_checked.scoped(root), "\n")
  assert(plain:find("(unknown_variable)", 1, true), plain)
  assert(table.concat(tree_checked.scoped(root, memo), "\n") == plain)
  local count = assert(memo:rows("SELECT count(*) FROM check_memo WHERE kind = 'scoped'"))
  assert(support.nth(count, 1):integer(1) == 2, "the two files")
  -- Plant another result under the key: a run that finds it did not scope.
  local planted = "C\t\nE\tshadows\t7\t9\tplanted\tdo it"
  assert(memo:run("UPDATE check_memo SET value = ?1", { { text = planted } }))
  local hit = table.concat(tree_checked.scoped(root, memo), "\n")
  assert(hit:find("internal/build/bad.tl:7:9: planted (shadows): do it", 1, true) ~= nil and not hit:find("unknown_variable", 1, true), hit)
  -- The declarations changed: the salt moves, the file is scoped again.
  assert(Fs.write(root .. "/lang/stdlib.d.tl", source("global print: integer", "global other: integer")))
  assert(table.concat(tree_checked.scoped(root, memo), "\n") == plain)
  assert(memo:close())
end

--- A file's refusal by the tree's checks of this root.
local function refused_by_the_tree(root: string, file: string): boolean
  for _, found in ipairs({ tree_checked.scoped(root), tree_checked.declared(root), tree_checked.checked(root) }) do
    for _, line in ipairs(found) do
      if line:find(file, 1, true) == 1 then
        return true
      end
    end
  end
  return false
end

--- The refusal of a compile through the driver for the same file.
local function refused_by_the_driver(root: string, file: string): boolean
  local entries: mut {{string}} = {}
  for _, name in ipairs({ "bad", "fine" }) do
    local text = assert(Fs.read(root .. "/internal/build/" .. name .. ".tl"))
    entries[#entries + 1] = { "internal/build/" .. name .. ".tl", tostring(text) }
  end
  local build = Driver.new({ globals = {}, adjust = nil, external = {}, types = false })
  build:provide(Driver.files(Driver.index(entries, function(_file: string): boolean
    return false
  end)))
  local names = { "internal.build.bad", "internal.build.fine" }
  build:lower(names)
  local name = assert(file:match("build/(%w+)%.tl$"), "a file is a build module")
  local result = assert(build:result("internal.build." .. name, true))
  return #build:held(result, true) > 0
end

--- The tree's checks and a compile through the driver refuse the same files over the same markers. (A file that does not
--- parse is refused when `cosmic fix` reads it, before any stage.)
local function test_the_tree_checks_and_the_drivers_held_give_one_verdict_over_the_same_markers(dir: string)
  local root = dir .. "/oneverdict"
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x: {number: integer}", "return x")))
  assert(Fs.write(root .. "/internal/build/fine.tl", source("local record Fine", "  n: integer", "end", "return Fine")))
  for _, file in ipairs({ "internal/build/bad.tl", "internal/build/fine.tl" }) do
    local open = refused_by_the_tree(root, file)
    assert(open == refused_by_the_driver(root, file), file .. " with no marker: the tree says " .. tostring(open))
  end
  assert(refused_by_the_tree(root, "internal/build/bad.tl") and not refused_by_the_tree(root, "internal/build/fine.tl"))
  -- the marker holds the finding in both
  assert(Fs.write(root .. "/internal/build/bad.tl", source("local x: {number: integer} -- declared: float_key", "return x")))
  for _, file in ipairs({ "internal/build/bad.tl", "internal/build/fine.tl" }) do
    local held = refused_by_the_tree(root, file)
    assert(held == refused_by_the_driver(root, file), file .. " with its marker: the tree says " .. tostring(held))
    assert(not held, file)
  end
end

--- A `.d.tl` edited under a warm memo changes the result for the modules that read it.
local function test_an_edit_of_the_declaration_of_a_module_given_as_declaration_and_source_misses_the_memo(dir: string)
  local root = dir .. "/declpair"
  assert(Fs.mkdirs(root .. "/p"))
  assert(Fs.mkdirs(root .. "/q"))
  assert(Fs.write(root .. "/p/foo.d.tl", source("local record Box", "  s: string", "end", "return Box")))
  assert(Fs.write(root .. "/p/foo.tl", source("local record Box", "  n: integer", "end", "return Box")))
  assert(Fs.write(root .. "/q/use.tl", source("local Box = require(\"p.foo\")", "local b: Box = { s = \"x\" }", "return b")))
  local memo = assert(Sqlite.memory())
  assert(#tree_checked.checked(root, memo) == 0, table.concat(tree_checked.checked(root), "\n"))
  assert(Fs.write(root .. "/p/foo.d.tl", source("local record Box", "  s: integer", "end", "return Box")))
  local again = table.concat(tree_checked.checked(root, memo), "\n")
  assert(again:find("q/use.tl:2:", 1, true), again)
  assert(again == table.concat(tree_checked.checked(root), "\n"), "a warm memo and a cold run agree")
  assert(memo:close())
end

--- A tree for `typed`: a standard-library module with a record nested in its own, and a module that reads a field of it.
local function typed_tree(root: string)
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.mkdirs(root .. "/cosmic"))
  assert(Fs.write(root .. "/cosmic/m.tl", source(
    "local record M",
    "  record Item",
    "    n: integer",
    "  end",
    "  make: function(): Item",
    "end",
    "function M.make(): M.Item",
    "  return { n = 1 }",
    "end",
    "return M")))
  assert(Fs.write(root .. "/internal/build/use.tl", source(
    'local M = require("cosmic.m")',
    "local item = M.make()",
    "local n = item.n",
    "return n")))
end

--- The calls the checker gave no function are held by the markers at their lines.
local function test_a_call_the_checker_could_type_no_function_for_is_held_by_its_marker(dir: string)
  local root = dir .. "/typeduntyped"
  typed_tree(root)
  assert(Fs.write(root .. "/internal/build/open.tl", source("local x = missing(2)", "local y = x.field(1)", "return y")))
  local found = table.concat(tree_checked.untyped(root), "\n")
  assert(found:find("internal/build/open.tl: 1 error of call in its calls on line 1, marked 0; follow the fix above rather than add a marker",
    1, true) ~= nil and found:find("internal/build/open.tl: 1 error of call in its calls on line 2, marked 0", 1, true) ~= nil, found)
  assert(Fs.write(root .. "/internal/build/open.tl", source("local x = missing(2) -- untyped: call",
    "local y = x.field(1) -- untyped: call", "return y")))
  assert(#tree_checked.untyped(root) == 0, table.concat(tree_checked.untyped(root), "\n"))
  -- a marker above what the line has is stale, and a line with none is refused
  assert(Fs.write(root .. "/internal/build/open.tl", source("local x = missing(2) -- untyped: call*2", "local y = x.field(1)", "return y")))
  local stale = table.concat(tree_checked.untyped(root), "\n")
  assert(stale:find("internal/build/open.tl:1: its marker holds 1 finding of call that the line no longer has", 1, true) and
      stale:find("on line 2, marked 0", 1, true), stale)
end

--- The checks of the declarations, the bodies and the untyped calls give the same findings, and keep the same results,
--- where copies of the process ([`internal.build.compile_fanout`]) lower the files as where the process lowers them all.
local function test_the_checks_find_the_same_in_copies_of_the_process(dir: string)
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  local root = dir .. "/fannedchecks"
  typed_tree(root)
  assert(Fs.write(root .. "/internal/build/open.tl", source("local x = missing(2)", "local y = x.field(1)", "return y")))
  assert(Fs.write(root .. "/internal/build/shape.tl", source("local record Shape", "  n: integer", "end", "return Shape")))
  for index = 1, 6 do
    assert(Fs.write(root .. "/internal/build/f" .. tostring(index) .. ".tl", source("local Shape = require(\"internal.build.shape\")",
      "local s: Shape = { n = 1.5 }", "local t: {number: integer} = {}", "return { s, t }")))
  end
  local least, meminfo = fanout.least, fanout.meminfo
  local function run(copied: boolean): string, integer
    fanout.least = if copied then 1 else 1000000 end
    fanout.meminfo = "MemAvailable: 67108864 kB\n"
    local memo = assert(Sqlite.memory())
    local found = table.concat(tree_checked.declared(root, memo), "\n") .. "\n--\n" ..
      table.concat(tree_checked.checked(root, memo), "\n") .. "\n--\n" ..
      table.concat(tree_checked.untyped(root, memo), "\n")
    local count = assert(memo:rows("SELECT count(*) FROM check_memo"))
    local rows = support.nth(count, 1):integer(1)
    assert(memo:close())
    return found, rows
  end
  local alone, alone_rows = run(false)
  local ended = fanout.ended_well
  local copied, copied_rows = run(true)
  assert(fanout.ended_well > ended, "no copy did the work")
  fanout.least, fanout.meminfo = least, meminfo
  assert(alone:find("internal/build/f6.tl:2:", 1, true) ~= nil and alone:find("internal/build/open.tl: 1 error of call", 1, true) ~= nil, alone)
  assert(copied == alone, "the copies found otherwise:\n" .. copied .. "\n\nthan the process:\n" .. alone)
  assert(copied_rows == alone_rows, "the copies kept " .. tostring(copied_rows) .. " answers, the process " ..
      tostring(alone_rows))
end

--- A tree with the headers of the bindings of C declares them from the headers (as the build derives them), so a call of one is
--- typed; a tree without them leaves the bindings untyped, and the calls of them are held by a marker.
local function test_the_bindings_of_c_are_typed_where_the_tree_has_their_headers(dir: string)
  local root = dir .. "/typedbindings"
  typed_tree(root)
  local user = source("local sys = require(\"cosmic.sys\")", "sys.unlink(\"x\") -- untyped: call", "return {}")
  assert(Fs.write(root .. "/internal/build/uses_sys.tl", user))
  assert(#tree_checked.untyped(root) == 0, "untyped: no header, no judgment")
  assert(Fs.mkdirs(root .. "/core"))
  for _, header in ipairs({ "core/syscalls.h", "core/process.h", "core/socket.h" }) do
    assert(Fs.write(root .. "/" .. header, (assert(Fs.read(header)))))
  end
  -- with the headers the call is typed, so its marker is stale
  local found = table.concat(tree_checked.untyped(root), "\n")
  assert(found:find("internal/build/uses_sys.tl:2: its marker holds 1 finding of call that the line no longer has", 1, true) ~= nil, found)
end

--- The projection the tree checks build is the one a lookup reads ([`writer.other_code`]): in the one mode there is, it is
--- written by the code that reads it, so `cosmic docs` and the link check of `cosmic fix --check .` find the tree's own
--- modules in it.
local function test_the_projection_of_the_tree_checks_is_written_by_the_code_that_reads_it(tmp: string)
  local root = tmp .. "/new"
  assert(Fs.mkdirs(root .. "/core"))
  assert(Fs.write(root .. "/core/.keep", ""))
  assert(Fs.mkdirs(root .. "/internal/build"))
  assert(Fs.write(root .. "/internal/build/importer.tl", "local record importer\nend\n\nreturn importer\n"))
  assert(Fs.mkdirs(root .. "/lang"))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", (assert(Fs.read("lang/stdlib.d.tl")))))
  assert(Fs.write(root .. "/lang/prelude.d.tl", (assert(Fs.read("lang/prelude.d.tl")))))
  assert(Fs.write(root .. "/things.tl", "--- Opens.\nlocal function open(): integer\n  return 1\nend\n\nreturn open\n"))
  local db = assert(tree_build.projection(root, (assert(Tree.standing(root, (assert(Tree.built_from(root))))))))
  local own, trouble = writer.other_code(db, rebuild.compiled_by())
  assert(own == nil and trouble == "", tostring(own) .. trouble)
  assert(db:close())
end

--- A run of some paths keeps the carried database of a projection under a name of its signature: a second run of the
--- same projection opens the one the first made, a run removes the scratch copy a killed run left, and a run of a new
--- signature makes its own and removes the old one.
local function test_the_carried_database_of_a_projection_is_kept_for_its_signature(dir: string)
  assert(fixture.database(dir, { ["cosmic/thing.tl"] = source("--- A thing.", "local thing = {}", "", "return thing") }):close())
  local projection = ""
  for _, entry in ipairs(assert(Fs.list(dir))) do
    if entry:match("^cosmic%-%d+%.db$") then projection = dir .. "/" .. entry end
  end
  assert(projection ~= "", "a projection")
  local db = assert(Sqlite.open(projection, { schema = build_schema.Build, writable = true }))
  local docs_check = dir .. "/docs-check.db"
  local function names(): {string}
    local out: mut {string} = {}
    for _, entry in ipairs(assert(Fs.list(dir))) do
      if entry:find("docs-check.db.named", 1, true) then out[#out + 1] = entry end
    end
    table.sort(out)
    return out
  end
  assert(db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('projected', 'one')"))
  local first = assert(tree_checks.carried_named(db, projection, docs_check))
  assert(first:close())
  local made = names()
  assert(#made == 1 and made[1]:find("^docs%-check%.db%.named%-%x+$") ~= nil, table.concat(made, " "))
  local before = assert(assert(Fs.status(dir .. "/" .. made[1])).stat)
  local again = assert(tree_checks.carried_named(db, projection, docs_check))
  assert(again:close())
  local kept = names()
  assert(#kept == 1 and kept[1] == made[1], table.concat(kept, " "))
  assert(assert(assert(Fs.status(dir .. "/" .. kept[1])).stat).ino == before.ino, "the same file is opened again")
  -- A killed run's scratch copy, unwritten for ten minutes, is removed by the next run; a live run's (pid 1 runs), or
  -- one written a moment ago, is left.
  local dead, live = kept[1]! .. ".part.99999999", kept[1]! .. ".part.1"
  local fresh = kept[1]! .. ".part.99999998"
  local long_ago = Clock.now_ns() // 1000000000 - 600
  assert(Fs.write(dir .. "/" .. dead, "a killed run's copy"))
  assert(sys.utimensat(dir .. "/" .. dead, nil, nil, long_ago, 0))
  assert(Fs.write(dir .. "/" .. live, "a live run's copy"))
  assert(sys.utimensat(dir .. "/" .. live, nil, nil, long_ago, 0))
  -- Written a moment ago: it may be a live run's in another pid namespace.
  assert(Fs.write(dir .. "/" .. fresh, "a copy still being written"))
  local swept = assert(tree_checks.carried_named(db, projection, docs_check))
  assert(swept:close())
  local left = names()
  assert(#left == 3 and left[1] == kept[1] and left[2] == live and left[3] == fresh, table.concat(left, " "))
  assert(Fs.remove(dir .. "/" .. live))
  assert(Fs.remove(dir .. "/" .. fresh))
  assert(db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('projected', 'two')"))
  local other = assert(tree_checks.carried_named(db, projection, docs_check))
  assert(other:close())
  local now = names()
  assert(#now == 1 and now[1] ~= made[1], table.concat(now, " "))
  assert(db:close())
end
