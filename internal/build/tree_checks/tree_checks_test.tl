--- [`internal.build.tree_checks`] on fixture trees, each built to a projection by
--- the build's own code ([`internal.build.docs_fixture`]): every check refuses a
--- tree with the defect it is for planted in it, and passes the same
--- tree without it.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local fanout = require("internal.build.compile_fanout")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local SyntaxNode = require("internal.build.syntax_node")
local fixture = require("internal.build.docs_fixture")
local rebuild = require("internal.build.rebuild")
local symbols = require("internal.cosmic.symbols")
local Test = require("cosmic.test")
local Tree = require("internal.build.tree")
local tree_checks = require("internal.build.tree_checks")
local tree_build = require("internal.build.tree_checks.build")
local tree_ci = require("internal.build.tree_checks.ci")
local tree_common = require("internal.build.tree_checks.common")
local tree_declares = require("internal.build.tree_checks.declares")
local tree_docs = require("internal.build.tree_checks.docs")
local tree_durations = require("internal.build.tree_checks.durations")
local tree_failures = require("internal.build.tree_checks.failures")
local tree_flags = require("internal.build.tree_checks.flags")
local tree_readers = require("internal.build.tree_checks.readers")
local tree_tests = require("internal.build.tree_checks.tests")
local writer = require("internal.build.writer")
local support = require("internal.build.test_support_fixture")
local build_schema = require("internal.build.schema")
local AnchorFixture = require("internal.build.tree_checks.anchor_fixture")

Test.policy{
  grants = {
    { path = "core/syscalls.h", letters = "r" }, { path = "core/process.h", letters = "r" },
    { path = "core/socket.h", letters = "r" }, { path = "lang/stdlib.d.tl", letters = "r" },
    { path = "lang/prelude.d.tl", letters = "r" },
  },
}

--- What `check` says of each file of the tree under `dir`, of its path and its text.
local function each_file(dir: string, check: function(file: string, text: string): {string}): {string}
  local out: mut {string} = {}
  for _, entry in ipairs((assert(tree_common.sources_of(dir)))) do
    for _, line in ipairs(check(support.nth(entry, 1), support.nth(entry, 2))) do
      out[#out + 1] = line
    end
  end
  return out
end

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
  -- A run over some paths asks of those files alone.
  assert(#tree_docs.unnamed_types(tree(false), { ["cosmic/thing.tl"] = true }) == 3)
  assert(#tree_docs.unnamed_types(tree(false), { ["cosmic/other.tl"] = true }) == 0)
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

local anchor = AnchorFixture.source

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
      "local tool = Store.meta" .. "(\"compiled_by\")",
      "return { tool = tool }"),
  })
  local found = tree_readers.meta_readers(db, "compiler", {})
  assert(#found == 1 and found[1]:find("^internal%.build%.reader reads the meta row compiled_by") ~= nil,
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

--- A shared cache that `cosmic cache` does not know is refused, whether its name is given to the call or to a function
--- that passes it on, and so are a name that is no literal and the function under another name. A comment, a string, a
--- declaration, another function and a test are not.
local function test_a_shared_cache_cosmic_cache_does_not_know_is_refused()
  local passers: {string: {string}} = { ["internal/build/passes.tl"] = { "located" } }
  local function found(file: string, ...: string): string
    local lines = tree_readers.cache_names(file, source(...), { "listed" }, passers)
    return (table.concat(lines, "\n"):gsub("[^\n]*:(%d+): ([^\n]*)", function(line: string, why: string): string
      return line .. (why:match("^makes the shared cache (%S+),") or why:match("^(%l+)") or "?")
    end))
  end
  local plain = found("internal/build/keeps.tl",
    "local a, _ = Fs.cache_dir(\"listed\") -- Fs.cache_dir(said)",
    "local b, _ = Fs.cache_dir(\"new\", { make = false })",
    "local cache_dir = Fs.cache_dir",
    "local c, _ = cache_dir ('newer')",
    "local function at(): string? local d, _ = Fs.cache_dir(\"inner\") return d end",
    "local e = Fs.program_cache_dir(\"program\") .. \"Fs.cache_dir(said)\"",
    "local f, _ = Fs.cache_dir(tool)",
    "local make = Fs.cache_dir",
    "local ok = pcall(Fs.cache_dir, \"new\")",
    "local g, _ = Fs.cache_dir(\"listed\" .. tool)",
    "local h = shared_sqlite.location(variable, \"base\", \"file.db\")",
    "local i = shared_sqlite.location(variable, tool, \"file.db\")",
    "local j = shared_sqlite.location(pick(a, \"listed\"), \"nested\", \"file.db\")",
    "local k = pcall(cache_dir, \"new\")")
  assert(plain == "2new\n4newer\n5inner\n7asks\n8takes\n9takes\n10asks\n11base\n12asks\n13nested\n14takes", plain)
  local passing = found("internal/build/passes.tl",
    "local function located(variable: string, tool: string): string?",
    "  local made, _ = Fs.cache_dir(tool)",
    "  return made",
    "end",
    "return { a = located(\"V\", \"listed\"), b = located(\"V\", \"newest\") }")
  assert(passing == "5newest", passing)
  local declared = found("cosmic/fs.tl", "function Fs.cache_dir(tool: string): string",
    "  return tool", "end", "local function cache_dir(): string return \"\" end", "local a = cache_dir()")
  assert(declared == "", declared)
  assert(found("internal/build/keeps_test.tl", "local a, _ = Fs.cache_dir(\"new\")") == "")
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

--- A public field or parameter that names a length of time with no unit is refused by its place, and so is a listed
--- one that names none; one that names its unit passes, and a listed one that does not passes.
local function test_a_duration_with_no_unit_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "local record Thing",
      "end",
      "--- Waits.",
      "function Thing.wait(_timeout: integer) end",
      "--- Sleeps.",
      "function Thing.sleep(_timeout_ns?: integer) end",
      "return Thing"),
  })
  local found = tree_durations.durations(db, {})
  assert(#found == 1, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^cosmic/thing%.tl:4: cosmic%.thing wait names `_timeout`") ~= nil, found[1])
  found = tree_durations.durations(db, { "cosmic.thing wait", "cosmic.thing gone" })
  assert(#found == 1 and support.nth(found, 1):find("^cosmic%.thing gone is listed") ~= nil, table.concat(found, "\n"))
end

--- A public function that takes a flag by its place is refused by its place, and so is a listed one that takes none;
--- one that takes an options record passes, and a listed one that does take a flag passes.
local function test_a_flag_taken_by_its_place_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "local record Thing",
      "end",
      "--- Opens.",
      "function Thing.open(_path: string, _plain?: boolean) end",
      "--- Reads.",
      "function Thing.read(_opts?: {string: boolean}) end",
      "return Thing"),
  })
  local found = tree_flags.flags(db, {})
  assert(#found == 1, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^cosmic/thing%.tl:4: cosmic%.thing open takes `_plain%?: boolean`") ~= nil, found[1])
  found = tree_flags.flags(db, { "cosmic.thing open", "cosmic.thing gone" })
  assert(#found == 1 and support.nth(found, 1):find("^cosmic%.thing gone is listed") ~= nil, table.concat(found, "\n"))
end

--- A public function that answers words where it fails is refused by its place, whether its module declares it or its
--- record's field does; one that answers a `Failure`, or takes such a function, passes, and so does one listed until it
--- answers a Failure too.
local function test_a_public_failure_in_words_is_refused(dir: string)
  local db = fixture.database(dir, {
    ["cosmic/thing.tl"] = source(
      "local Failure = require(\"cosmic.failure\")",
      "local record Thing",
      "  record Part",
      "    --- Its bytes.",
      "    bytes: function(self: Part): string?, string",
      "  end",
      "end",
      "--- Reads.",
      "function Thing.read(_path: string): (string) | (nil, string) return nil, \"no\" end",
      "--- Opens.",
      "function Thing.open(_path: string): (string) | (nil, Failure) return nil, Failure.new(\"no\") end",
      "--- Calls.",
      "function Thing.call(_fn: function(string): boolean, string): integer return 1 end",
      "--- Splits.",
      "function Thing.split(line: string): string, string return line, line end",
      "local function own(): boolean, string return false, \"no\" end",
      "own()",
      "return Thing"),
    ["internal/build/inner.tl"] = source(
      "local record inner",
      "end",
      "function inner.read(): string?, string return nil, \"no\" end",
      "return inner"),
  })
  local found = tree_failures.worded(db)
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("^cosmic/thing%.tl:5: cosmic%.thing Part%.bytes answers a failure") ~= nil, found[1])
  assert(support.nth(found, 2):find("^cosmic/thing%.tl:9: cosmic%.thing read answers a failure") ~= nil, found[2])
end

--- A length of time names its unit, as a field or a parameter.
local function test_which_signatures_name_no_unit()
  for _, signature in ipairs({
      "timeout?: integer",
      "mut sweep_interval: integer",
      "function T.f(wait?: integer): string",
      "f: function(self: T, max_age: integer)",
  }) do
    assert(#tree_durations.named(signature) == 1, signature)
  end
  for _, signature in ipairs({
      "timeout_ns?: integer",
      "max_age_seconds?: integer",
      "waits: integer",
      "timeout: string",
      "function T.f(opts?: T.Options): integer",
  }) do
    assert(#tree_durations.named(signature) == 0, signature)
  end
end

--- Only an optional boolean taken by its place is a flag: not one of a record, a callback's, or a required one.
local function test_which_signatures_take_a_flag()
  for _, signature in ipairs({
      "function T.f(a: string, plain?: boolean): string",
      "function T:f<T>(x: {string: T}, force?: boolean)",
      "f: function(self: T, path: string, force?: boolean): (true) | (nil, Failure)",
      "mut f?: (function(browser?: boolean): boolean)?",
      "function T.f(a: string, mut plain?: boolean)",
  }) do
    assert(#tree_flags.positional(signature) == 1, signature)
  end
  for _, signature in ipairs({
      "function T.f(opts?: T.Options): boolean",
      "function T.f(fn: function(flag?: boolean): string)",
      "function T.f(value: boolean): T.Value",
      "function T.f(w: T.Writing, value: boolean?)",
      "function T.f(a: string): (true) | (nil, Failure)",
      "plain?: boolean",
  }) do
    assert(#tree_flags.positional(signature) == 0, signature)
  end
end

--- What a signature answers a failure as: words beside nil, a value that may be nil, or a boolean.
local function test_which_signatures_answer_words()
  for _, signature in ipairs({
      "function T.f(a: string): string?, string",
      "function T:f(): boolean, string",
      "function T.f<T>(a: {string: integer}, b?: function(string): (T) | (nil, string)): (T, integer) | (nil, string)",
      "f: function(self: T): {string: T}?, string",
      "f?: function(): (true) | (nil, string)",
      "mut f: function(self: T): boolean, string",
      "type F = function(a: string): string?, string",
      "function T.f(): (true) | (false, string)",
      "function T.f(): (true) | (nil, string?)",
      "f: (function(): boolean, string)?",
      "mut f?: (function(a: string): string?, string)?",
      "type F = (function(): boolean, string)?",
  }) do
    assert(tree_failures.words(signature), signature)
  end
  for _, signature in ipairs({
      "function T.f(a: string)",
      "function T.f(a: string): string, string",
      "function T.f(a: string): (string) | (nil, Failure)",
      "function T.f(a: string): string?, string, integer",
      "function T.f(a: string): (string, Failure?)",
      "function T.f(a: function(): boolean, string): {string}",
      "f: (function(): (true) | (nil, Failure))?",
      "f: (string)?",
      "record T",
      "f: string?",
  }) do
    assert(not tree_failures.words(signature), signature)
  end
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

--- A module of the library that a program can load requires the library alone: the tool holds more, a program does not.
local function test_a_library_module_requiring_one_outside_the_library_is_refused(dir: string)
  local function plain(name: string): string
    return source("local record " .. name, "end", "return " .. name)
  end
  local db = fixture.database(dir, {
    ["lang/words.tl"] = plain("words"),
    ["lang/kinds.tl"] = plain("kinds"),
    ["internal/cosmic/held.tl"] = source('local _ = require("lang.words")', "local record held", "end", "return held"),
    ["internal/cosmic/apart.tl"] = source('local _ = require("lang.words")', "local record apart", "end", "return apart"),
    ["cosmic/shown.tl"] = source("--- Shows.", "--- @public", 'local _ = require("internal.cosmic.held")',
      'local type _kinds = require("lang.kinds")', "local record shown", "end", "return shown"),
  })
  local found = tree_declares.library(db)
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("cosmic.shown: requires lang.kinds, which no program", 1, true) == 1, found[1])
  assert(support.nth(found, 2):find("internal.cosmic.held: requires lang.words, which no program", 1, true) == 1, found[2])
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

--- A module that words a failure and has no row in the error catalog is refused at the failure's line, whatever shape
--- hides it from the analyzer; one with a row, one whose failures only pass words on, and a test are not. An excuse that
--- is needed holds, and one that is not is named.
local function test_a_module_whose_failures_the_catalog_lacks_is_refused(dir: string)
  local function words(body: string): string
    return source('local Failure = require("cosmic.failure")', "local record M", "end", body, "return M")
  end
  local db = fixture.database(dir, {
    ["internal/build/seen.tl"] = words('function M.f(): nil, Failure return nil, Failure.new("the seen words") end'),
    ["internal/build/hidden.tl"] = words("function M.f(): nil, Failure\n" ..
        '  local why = Failure.new("the hidden words")\n  return nil, why\nend'),
    ["internal/build/refused.tl"] = words("local refuse = Failure.refuser(\"m\")\nfunction M.f(): nil, Failure\n" ..
        '  local none, why = refuse(("%d hidden words"):format(1))\n  return none, why\nend'),
    ["internal/build/passed.tl"] = words("function M.f(why: string): nil, Failure\n" ..
        '  local made = Failure.new("m: " .. why)\n  return nil, made\nend'),
    ["internal/build/prefixed.tl"] = words('local refuse = Failure.refuser("archive")\nfunction M.f(why: string): nil, Failure\n' ..
        '  return refuse(why)\nend'),
    ["internal/build/pathed.tl"] = words("function M.f(why: string): nil, Failure\n" ..
        '  return nil, Failure.system(2, "/etc/hostname", why)\nend'),
    ["internal/build/keyed.tl"] = words('function M.f(a: {string: string}): nil, Failure\n' ..
        '  local made = Failure.new(if a["message"] == "timeout" then "late" else a["message"] or "" end)\n' ..
        '  return nil, made\nend'),
    ["internal/build/renamed.tl"] = source('--- local Other = require("cosmic.failure")', 'local Fail <const> = require("cosmic.failure")', "local record M", "end",
      'function M.f(): nil, Fail return nil, Fail.within(M.why({ 1, 2 }), "the renamed words") end', "return M"),
    -- It requires the module and uses nothing of it.
    ["internal/build/unused.tl"] = source('local _ = require("cosmic.failure")', "local record M", "end",
      "local function refuse(why: string): nil, string return nil, why end",
      'function M.f(): nil, string return refuse("the hidden words") end', "return M"),
    ["internal/build/hidden_test.tl"] = words('local why = Failure.new("the hidden words")'),
  })
  local found = tree_docs.uncataloged(db, {})
  assert(#found == 3, table.concat(found, "\n"))
  assert(support.nth(found, 3):find("^internal/build/renamed%.tl:5: words a failure") ~= nil, found[3])
  assert(support.nth(found, 1):find("^internal/build/hidden%.tl:5: words a failure") ~= nil, found[1])
  assert(support.nth(found, 2):find("^internal/build/refused%.tl:6: words a failure") ~= nil, found[2])
  local excused = { ["internal.build.hidden"] = "a reason", ["internal.build.refused"] = "a reason",
    ["internal.build.renamed"] = "a reason" }
  assert(#tree_docs.uncataloged(db, excused) == 0)
  excused = { ["internal.build.hidden"] = "a reason", ["internal.build.refused"] = "a reason",
    ["internal.build.renamed"] = "a reason", ["internal.build.seen"] = "none" }
  found = tree_docs.uncataloged(db, excused)
  assert(#found == 1 and support.nth(found, 1):find("^internal%.build%.seen is named in") ~= nil, table.concat(found, "\n"))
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
  local found = each_file(dir, function(file: string, text: string): {string}
    return tree_readers.package_readers(file, text, { ["internal/build/allowed.tl"] = "needs it" })
  end)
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
  put("internal/build/globals_spaced.tl", "local f = _G[\"\\zload\"]\nreturn f\n")
  put("internal/build/globals_rawget.tl", "local f = rawget(_G, \"loadfile\")\nreturn f\n")
  put("internal/build/fine.tl", "local t = { load = 1 }\nlocal s = \"load(x)\"\n-- load(x)\n" ..
      "local record R\n  load: function(): integer\nend\nfunction R.load(): integer return 1 end\n" ..
      "return t.load, s, R.load()\n")
  put("internal/build/probe_test.tl", "local f = load(\"return 1\")\nreturn f\n")
  local found = each_file(dir, function(file: string, text: string): {string}
    return tree_readers.text_loaders(file, text, { ["internal/build/allowed.tl"] = "builds a chunk" })
  end)
  local files: mut {string} = {}
  for _, line in ipairs(found) do
    files[#files + 1] = line:match("^([^:]+):%d+: uses ") or line
  end
  table.sort(files)
  assert(table.concat(files, " ") == "internal/build/aliased.tl internal/build/called.tl internal/build/dofiled.tl internal/build/file.tl internal/build/globals_field.tl " ..
      "internal/build/globals_index.tl internal/build/globals_rawget.tl internal/build/globals_spaced.tl " ..
      "internal/build/passed.tl",
    table.concat(found, "\n"))
end

--- A comment's `@param` or `@return` line is found in a doc comment, a field's and a plain comment, with a space before
--- the `@` or none; a word of prose, another tag and a line of a string are not.
local function test_a_doc_tag_line_is_found_in_comments_alone()
  local written = table.concat({
    "--- Adds one. An `@param` line is refused.",
    "--- @param n the number",
    "---@return the sum",
    "--- @computes",
    "local record Box",
    "  --- @param at the place",
    "  get: function(at: integer): integer",
    "end",
    "-- @return nothing",
    "local text = [[",
    "--- @param inside a string",
    "]]",
    "return text",
    "",
  }, "\n")
  local lines: mut {string} = {}
  for _, found in ipairs(tree_readers.doc_tags("one.tl", written)) do
    lines[#lines + 1] = found:match("^one%.tl:(%d+): .*`@%a+` line") or found
  end
  assert(table.concat(lines, " ") == "2 3 6 9", table.concat(lines, "\n"))
end

--- A file that sends a descriptor is refused unless the list names it: the call and the function taken as a value, by
--- a name or a string, are found; a comment, a string of its own, a name of its own and a test are not.
local function test_a_module_sending_descriptors_outside_the_list_is_refused(dir: string)
  local function put(file: string, text: string)
    assert(Fs.mkdirs(dir .. "/internal/build"))
    assert(Fs.write(dir .. "/" .. file, text))
  end
  put("internal/build/allowed.tl", "local ok = raw.sendfds(1, { 2 })\nreturn ok\n")
  put("internal/build/called.tl", "local ok = raw.sendfds(1, { 2 })\nreturn ok\n")
  put("internal/build/taken.tl", "local send = raw.sendfds\nreturn send\n")
  put("internal/build/indexed.tl", "local send = raw[\"sendfds\"]\nreturn send\n")
  put("internal/build/fine.tl", "-- raw.sendfds(1, { 2 })\nlocal sendfds = \"sendfds\"\nreturn sendfds\n")
  put("internal/build/probe_test.tl", "local ok = raw.sendfds(1, { 2 })\nreturn ok\n")
  local found = each_file(dir, function(file: string, text: string): {string}
    return tree_readers.descriptor_senders(file, text, { ["internal/build/allowed.tl"] = "holds it" })
  end)
  local files: mut {string} = {}
  for _, line in ipairs(found) do
    files[#files + 1] = line:match("^([^:]+):%d+: uses `sendfds`") or line
  end
  table.sort(files)
  assert(table.concat(files, " ") == "internal/build/called.tl internal/build/indexed.tl internal/build/taken.tl",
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
  local found = each_file(dir, tree_tests.test_returns)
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
  local found = each_file(dir, tree_tests.undeclared_programs)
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
  local found = each_file(dir, tree_tests.test_returns)
  assert(#found == 1, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/early_test.tl:3: test_early returns early"), found[1])
  -- The file changes after the parse: the check reads the new text.
  local fine = "local function test_early()\n  assert(true)\nend\n"
  assert(Fs.write(dir .. "/internal/build/early_test.tl", fine))
  found = each_file(dir, tree_tests.test_returns)
  assert(#found == 0, table.concat(found, "\n"))
  -- A parse of the fine text that saw no early return is read for it: the same findings, from the same text.
  local fine_chunk = assert(SyntaxNode.parse(fine, "internal/build/early_test.tl"))
  tree_common.knows_parse(fine, "internal/build/early_test.tl", fine_chunk)
  found = each_file(dir, tree_tests.test_returns)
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
  local found = tree_tests.test_clones((assert(tree_common.sources_of(dir))), 20)
  assert(#found == 1, table.concat(found, "\n"))
  assert(found[1]:find("^internal/build/a_test.tl:3: join is copied token for token in internal/build/b_fixture.tl:2 %(join%): " ..
      "move it into a shared fixture"), found[1])
  assert(found[1]:find("internal/build/test_support_fixture.tl", 1, true) ~= nil, found[1])
  found = tree_tests.test_clones((assert(tree_common.sources_of(dir))), 80)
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
  local found = tree_tests.test_clones((assert(tree_common.sources_of(dir))), 20)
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
  local found = tree_tests.test_clones((assert(tree_common.sources_of(dir))), 5)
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
  local found = tree_tests.test_clones((assert(tree_common.sources_of(dir))), 5)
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

--- A module that requires `root` is one root-tests.sh names whole, or it would run nowhere.
local function test_a_module_that_requires_root_is_one_the_root_run_names()
  local script = "test cosmic/a_test.tl ci/c_test.tl:test_x \\\n"
  local found = tree_build.unrun_as_root({ ["cosmic.a_test"] = { "nest", "root" }, ["b_test"] = { "nest" } }, script)
  assert(#found == 0, table.concat(found, "\n"))
  found = tree_build.unrun_as_root({ ["cosmic.b_test"] = { "root" }, ["ci.c_test"] = { "root" } }, script)
  assert(#found == 2, table.concat(found, "\n"))
  assert(support.nth(found, 1):find("ci.c_test requires root, and", 1, true) == 1, found[1])
  assert(support.nth(found, 2):find("does not name cosmic/b_test.tl", 1, true) ~= nil, found[2])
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
  local x, y = legs["x"]!, legs["y"]!
  assert(#x == 2 and x[2] == "nest" and #y == 0)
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
  assert(db:exec("INSERT INTO test_inputs VALUES ('h1', 1, 'place', '3 1 40 12'), ('h1', 2, 'requires', 'nest'), " ..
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
--- fails each check that expects them, a public member with no doc
--- comment fails the rendered docs, and one that answers its failure in
--- words the worded failures.
local function test_a_run_names_each_check(dir: string)
  local db = fixture.database(dir, {
    ["internal/build/thing.tl"] = source("local record thing", "end", "return thing"),
    ["cosmic/bare.tl"] = source("--- Bare.", "local record Bare", "end",
      "function Bare.go()", "end", "function Bare.worded(): integer?, string", "  return nil, \"no\"", "end",
      "return Bare"),
  })
  local seen: mut {string: boolean} = {}
  for _, line in ipairs(tree_checks.run(db)) do
    seen[line:match("^([^:]+): ") or line] = true
  end
  for _, name in ipairs({ "doc anchors", "compiler readers", "image_hash readers", "stand-ins",
      "docs queries", "quieted", "worded failures", "rendered docs", "doc references", "docs searches",
      "error catalog" }) do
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
    return tree_checks.run(db, nil, nil, function(): build_schema.Build?, build_schema.Build?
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
  assert(table.concat(tree_checks.run(db, nil, nil, nil, none), "\n") == alone)
  assert(told["rendered docs"] ~= nil and told["public docs"] ~= nil, "a check that ran was not told")
  -- The check whose lines a run once left out, so that no run held them all: the fixture lacks the readers it names.
  assert(told["left-out meta readers"] ~= nil and alone:find("left-out meta readers: ", 1, true) ~= nil, alone)
  local all: tree_checks.Held = { lines = told, found = function(name: string, _: {string})
    error("a check ran though every one was held: " .. name)
  end }
  assert(table.concat(tree_checks.run(db, nil, nil, nil, all), "\n") == alone)
  told = {}
  local some: tree_checks.Held = { lines = { ["rendered docs"] = { "held line", "" } },
    found = function(name: string, lines: {string}) told[name] = lines end }
  local lines = tree_checks.run(db, nil, nil, nil, some)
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

--- The projection the tree checks build is the one a lookup reads ([`writer.other_code`]): in the one mode there is, it is
--- written by the code that reads it, so `cosmic docs` and the link check of `cosmic check .` find the tree's own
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
