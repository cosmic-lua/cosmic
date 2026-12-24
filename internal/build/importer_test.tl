--- [`internal.build.importer`] over fixture trees: what a module requires, what a
--- warm compile compiles again, the tool's hashes, the compiler's,
--- analyzer's and writer's identities, the uses a projection keeps, and
--- what a compile refuses.
local importer_fixture = require("internal.build.importer_fixture")
local Array = require("cosmic.array")
local CodeHash = require("internal.build.code_hash")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local identity = require("internal.build.identity")
local docs = require("internal.build.docs")
local Doc = require("cosmic.doc")
local importer = require("internal.build.importer")
local Hash = require("cosmic.hash")
local GrammarMode = require("internal.build.grammar_mode")
local code_identity = require("internal.build.code_identity")
local CodeWalk = require("internal.build.code_walk")
local type _ = require("internal.build.test_inputs")
-- Read as source by the closure checks below, though the modules above
-- name it only by type, which no closure follows.
local type _ = require("internal.build.module")
local type _ = require("internal.build.inputs")
local work = require("internal.build.work")
local work_schema = require("internal.build.work_schema")
local build_paths = require("internal.build.paths")
local writer = require("internal.build.writer")
local shared_compiles = require("internal.build.shared_compiles")
local fanout = require("internal.build.compile_fanout")
local Lexer = require("lang.lexer")
local StandardMeant = require("internal.build.standard_meant")
local Parser = require("lang.parser")
local SyntaxNode = require("internal.build.syntax_node")
local support = require("internal.build.test_support_fixture")

--- Whether the tree is cosmic's own. The tests that read the projection
--- beyond this module's closure -- the docs a compile's hint names --
--- are internal/build/importer_store_test.tl's.
Test.policy{
  grants = { { path = "core", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
    { path = "lang/stdlib.d.tl", letters = "r" } },
}

--- The modules the source `source` of the file `file` requires, as a parse of it finds them.
local function requires_of(source: string, file: string): {string}
  local parsed = Parser.parse(Lexer.lex(source, file), file, "tl")
  assert(#parsed.errors == 0, file .. ": " .. (if parsed.errors[1] ~= nil then support.nth(parsed.errors, 1).msg else "" end))
  return SyntaxNode.requires(parsed.chunk)
end

--- A module requiring each of `uses`, by name.
local function module_requiring(uses: {string}): string
  local lines: mut {string} = {}
  for index, used in ipairs(uses) do
    lines[#lines + 1] = "local m" .. tostring(index) .. " = require(\"" .. used .. "\")"
  end
  lines[#lines + 1] = "local record M\n  uses: {any}\nend"
  local names: mut {string} = {}
  for index = 1, #uses do
    names[#names + 1] = "m" .. tostring(index)
  end
  lines[#lines + 1] = "M.uses = { " .. table.concat(names, ", ") .. " }"
  lines[#lines + 1] = "return M"
  return table.concat(lines, "\n") .. "\n"
end

--- A module returning a record that holds `n`, as the grammar takes a module's value.
local function valued(n: integer): string
  return "local record Valued\n  value: integer\nend\nlocal valued: Valued = { value = " .. tostring(n) ..
    " }\nreturn valued\n"
end

--- The module `types` (the file `file`, a `.tl` or a `.d.tl` that declares itself a binding) whose record `Thing` has a
--- `value` of `kind`. The `.tl` is the type-only module a `.d.tl` may not be.
local function types_module(file: string, kind: string): string
  local record_text = "local record Types\n  record Thing\n    value: " .. kind .. "\n  end\n  make: function(): Types.Thing\nend\n"
  if file:find("%.d%.tl$") ~= nil then
    return "--- @kind binding\n" .. record_text .. "return Types\n"
  end
  return record_text .. "return Types\n"
end

--- A module `dep` holding `n`.
local function dep_valued(n: integer): string
  return "local record Dep\n  value: number\nend\nlocal dep: Dep = { value = " .. tostring(n) .. " }\nreturn dep\n"
end

--- A module returning a record that holds the value of the module `name`.
local function requiring(name: string): string
  return "local " .. name .. " = require(\"" .. name .. "\")\nlocal record Requiring\n  value: integer\nend\n" ..
    "local requiring: Requiring = { value = " .. name .. ".value }\nreturn requiring\n"
end

--- The compile of the staged tree in `handle`, which must refuse no module.
local function compiled_clean(handle: work.Handle): importer.Result
  local result, trouble = importer.compile(handle, "importer-test")
  assert(result ~= nil, trouble)
  assert(#result.refused == 0, table.concat(result.refused, "\n"))
  return result
end

--- Writes every entry of `files` (filename -> source) into a fresh
--- project directory of its own, named after `case`.
local function write_fixture(case: string, files: {string:string}): string?, string
  local root, trouble = Fs.mkdtemp("cosmic-importer-test-" .. case .. "-")
  if root == nil then
    return nil, tostring(trouble)
  end
  local all: mut {string:string} = {}
  for filename, source in pairs(files) do
    all[filename] = source
  end
  -- A tree that is cosmic's own ([`internal.build.tree`]) is checked against the declarations of the standard library it holds.
  if files["internal/build/importer.tl"] ~= nil then
    all["lang/prelude.d.tl"] = assert(Fs.read("lang/prelude.d.tl"))
    all["lang/stdlib.d.tl"] = assert(Fs.read("lang/stdlib.d.tl"))
  end
  for filename, source in pairs(all) do
    local parent = filename:match("^(.+)/[^/]+$")
    if parent ~= nil then
      local made, why = Fs.mkdirs(root .. "/" .. parent)
      if not made then return nil, tostring(why) end
    end
    local ok, written_trouble = Fs.write(root .. "/" .. filename, source)
    if not ok then
      return nil, tostring(written_trouble)
    end
  end
  return root, ""
end

--- Builds the fixture project at `root` and returns the `requires` of
--- whichever compiled module has import path `path`.
local function requires_of_fixture(root: string, path: string): {string}?, string
  local handle, open_trouble = work.open(root)
  if handle == nil then
    return nil, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, { own = false })
  if staged == nil then
    work.close(handle)
    return nil, stage_trouble
  end
  local result, compile_trouble = importer.compile(handle, "importer-test")
  work.close(handle)
  if result == nil then
    return nil, compile_trouble
  end
  if #result.refused > 0 then
    return nil, table.concat(result.refused, "\n")
  end
  for _, m in ipairs(result.modules) do
    if m.path == path then
      return m.requires, ""
    end
  end
  return nil, path .. ": not found among compiled modules"
end

--- Observes the real derive and compile through an empty shared cache.
--- Offers must survive a later failure, and no operation may follow finish.
local record SharedTrace
  mut finished: integer
  mut offered: integer
  kept: mut {string}
  flushed: mut {string}
end

local function traced_cache(): importer.Shared, SharedTrace
  local trace: SharedTrace = { finished = 0, offered = 0, kept = {}, flushed = {} }
  local function active()
    assert(trace.finished == 0, "cache used after finish")
  end
  local shared: importer.Shared = {
    parse = function(_analyzer: string, _hash: string, _mapped: boolean): importer.Shared.Parse?
      active()
      return nil
    end,
    offer = function(_analyzer: string, _hash: string, _mapped: boolean, _made: importer.Shared.Parse)
      active()
      trace.offered = trace.offered + 1
    end,
    look = function(_module: importer.Module, _own: boolean): importer.Shared.Compile?
      active()
      return nil
    end,
    keep = function(module: importer.Module, _own: boolean, _made: importer.Shared.Compile)
      active()
      trace.kept[#trace.kept + 1] = module.path
    end,
    finish = function()
      active()
      trace.finished = trace.finished + 1
      for _, path in ipairs(trace.kept) do
        trace.flushed[#trace.flushed + 1] = path
      end
    end,
  }
  return shared, trace
end

local function test_compile_consumes_shared_cache_on_success_and_failure()
  for _, failing in ipairs({ false, true }) do
    local root = assert(write_fixture("cache-compile", {
      -- A root of the analyzer: a tree that holds none of it shares no parse.
      ["internal/build/doctest.tl"] = valued(1),
      ["z.tl"] = if failing then "local value: string = 1\nreturn value\n" else
        valued(2) end,
    }))
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local shared, trace = traced_cache()
    local result, trouble = importer.compile(handle, "cache-lifetime", false, shared)
    assert(trace.finished == 1, "compile did not finish its cache exactly once")
    assert(trace.offered == 2, "derive did not offer both sources")
    assert(trace.flushed[1] == "internal.build.doctest", "a successful compile was lost before finishing")
    if failing then
      assert(result ~= nil, trouble)
      assert(#result.refused == 1 and result.refused[1]:find("z.tl", 1, true) ~= nil, table.concat(result.refused, "\n"))
      assert(#trace.flushed == 1, "a refused compile was shared")
    else
      assert(result ~= nil, trouble)
      assert(result.parses.parsed == 2 and #trace.flushed == 2)
    end
    assert(work.close(handle))
  end
end

local function test_compile_finishes_shared_cache_when_derivation_fails()
  local root = assert(write_fixture("cache-derive", { ["cosmic/claimed.tl"] = "return {}\n" }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local shared, trace = traced_cache()
  local result, trouble = importer.compile(handle, "cache-lifetime", false, shared)
  assert(result == nil and trouble:find("reserved", 1, true) ~= nil, trouble)
  assert(trace.finished == 1 and trace.offered == 0 and #trace.flushed == 0)
  assert(work.close(handle))
end

local function test_self_compile_consumes_cache_after_recording_identities()
  for _, phase in ipairs({ "success", "record" }) do
    local root = assert(write_fixture("cache-identity", {
      -- A root of the analyzer: a tree that holds none of it shares no parse.
      ["internal/build/parse_derive.tl"] = valued(1),
      ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
      ["internal/build/pipeline.tl"] = "local fs = require(\"cosmic.fs\")\nlocal record Pipeline\nend\nlocal pipeline: Pipeline = {}\nlocal _ = fs\nreturn pipeline\n",
      ["core/empty.h"] = "",
    }))
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    if phase == "record" then
      assert(handle.db:exec("CREATE TRIGGER refuse_identity BEFORE INSERT ON meta " ..
          "WHEN NEW.key = 'writer' BEGIN SELECT RAISE(ABORT, 'identity refused'); END"))
    end
    local shared, trace = traced_cache()
    local result, trouble = importer.compile_tree(handle, false, shared)
    assert(trace.finished == 1, "self-build did not finish its cache exactly once")
    if phase == "success" then
      assert(result ~= nil, trouble)
      local recorded = assert(result.identities, "a self-build said no identities")
      local rows = assert(handle.db:rows("SELECT value FROM meta WHERE key = 'writer'"))
      assert(support.nth(rows, 1):text(1) == recorded.writer, "the identities said are not those recorded")
      -- The code that ran, on the tree's basis: the tree's in a boot, the binary's elsewhere.
      local tree = assert(code_identity.coded_of(handle.db, recorded.runtime_basis))
      assert(result.tool == tree or result.tool == code_identity.coded(recorded.runtime_basis), result.tool)
      assert(result.parses.parsed == 3, tostring(result.parses.parsed))
      assert(trace.offered == 3 and #trace.flushed == 3)
    else
      assert(result == nil and trouble:find("refused", 1, true) ~= nil, trouble)
      assert(trace.offered == 3 and #trace.flushed == 0)
    end
    assert(work.close(handle))
  end
end

--- An edit that changes the public type of `file` (see [`types_module`]) must invalidate a warm dependent.
local function edit_invalidates_a_warm_dependent(file: string)
  local root, write_trouble = write_fixture("declaration-cache-" .. file, {
    ["main.tl"] = table.concat({
      'local type Types = require("types")',
      "local value: number = 42",
      "local thing: Types.Thing = { value = value }",
      "return thing",
      "",
    }, "\n"),
    [file] = types_module(file, "number"),
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  assert(importer_fixture.compile_fixture(root))
  assert(Fs.write(root .. "/" .. file, types_module(file, "string")))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result == nil, "a warm compile reused code checked against the old declaration")
  assert(trouble:find("string", 1, true) ~= nil,
    "the changed declaration did not reach the checker: " .. trouble)
end

--- A module of a directory with an `init.tl` is private to it, and may answer two results: with that file gone it is held as
--- any other, and a warm compile refuses it as a cold one does.
local function test_a_module_no_longer_private_is_compiled_again()
  local bar = "local record Bar\nend\nfunction Bar.of(s: string): string, string\n  return s, \"\"\nend\nreturn Bar\n"
  local root = assert(write_fixture("no-longer-private", { ["foo/init.tl"] = "local record Foo\nend\nreturn Foo\n", ["foo/bar.tl"] = bar }))
  assert(importer_fixture.compile_fixture(root))
  assert(Fs.remove(root .. "/foo/init.tl"))
  local result, warm = importer_fixture.compile_fixture(root)
  assert(result == nil and warm:find("Bar.of: an exported function answers one result", 1, true) ~= nil, warm)
  local fresh = assert(write_fixture("never-private", { ["foo/bar.tl"] = bar }))
  local _, cold = importer_fixture.compile_fixture(fresh)
  assert(warm == cold, cold)
end

--- An edit that changes the public type of a declaration of a binding must invalidate a warm dependent.
local function test_declaration_edit_invalidates_a_warm_dependent()
  edit_invalidates_a_warm_dependent("types.d.tl")
end

--- An edit that changes the public type of a type-only module must invalidate a warm dependent.
local function test_type_module_edit_invalidates_a_warm_dependent()
  edit_invalidates_a_warm_dependent("types.tl")
end

--- Type-only imports participate in the same transitive closure. The main
--- module does not name `types` (the file `file`, see [`types_module`]), but changing it must still
--- invalidate `helper` and then main in a warm database.
local function edit_invalidates_transitive_type_only_dependents(file: string)
  local root, write_trouble = write_fixture("transitive-declaration-cache-" .. file, {
    ["main.tl"] = table.concat({
      'local helper = require("helper")',
      "local record Main",
      "  value: number",
      "end",
      "local made = helper.make()",
      "local main: Main = { value = made.value }",
      "return main",
      "",
    }, "\n"),
    ["helper.tl"] = table.concat({
      'local type Types = require("types")',
      "local record helper",
      "  make: function(): Types.Thing",
      "end",
      "function helper.make(): Types.Thing",
      "  return { value = 42 }",
      "end",
      "return helper",
      "",
    }, "\n"),
    [file] = types_module(file, "number"),
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  assert(importer_fixture.compile_fixture(root))
  assert(Fs.write(root .. "/" .. file, types_module(file, "string")))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result == nil, "a warm compile missed a transitive declaration edit")
  assert(trouble:find("string", 1, true) ~= nil,
    "the transitive declaration did not reach the checker: " .. trouble)
end

local function test_declaration_edit_invalidates_transitive_type_only_dependents()
  edit_invalidates_transitive_type_only_dependents("types.d.tl")
end

local function test_type_module_edit_invalidates_transitive_type_only_dependents()
  edit_invalidates_transitive_type_only_dependents("types.tl")
end

--- A module is a declaration or a source, never both: a `.d.tl` beside the `.tl` of its module is refused, naming both files and the fix, and
--- the project builds once it is deleted. A `.d.tl` beside a `.tl` of another module is no pair.
local function test_a_declaration_beside_its_source_is_refused()
  local root, write_trouble = write_fixture("declared-implementation-pair", {
    ["lib/dep.tl"] = dep_valued(1),
    ["lib/dep.d.tl"] = "--- @kind binding\nlocal record Dep\n  value: number\nend\nreturn Dep\n",
    ["lib/other.d.tl"] = "--- @kind binding\nlocal record Other\n  value: number\nend\nreturn Other\n",
    ["main.tl"] = 'local dep = require("lib.dep")\nlocal n: number = dep.value\nreturn n\n',
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result == nil, "a declaration beside its source was built")
  local want = "lib/dep.d.tl: lib/dep.tl is already the module lib.dep. A .d.tl is only for a module implemented in C, " ..
    "and the .tl is what is checked, so one module cannot have both. If the .tl is the module, delete lib/dep.d.tl. " ..
    "To keep both, rename one of them so that they are different modules."
  assert(trouble == want, tostring(trouble))
  assert(Fs.remove(root .. "/lib/dep.d.tl"))
  local built, built_trouble = importer_fixture.compile_fixture(root)
  assert(built ~= nil, "the project did not build once the declaration was deleted: " .. tostring(built_trouble))
end

--- The refusal does not depend on what an earlier run left: a pair of a tagged `.d.tl` and a `.tl` is refused on a cold run
--- and on every warm one after it, with the same words each time, whichever of the two the importer's arity would have fit.
local function test_a_declaration_beside_its_source_is_refused_cold_and_warm()
  local root, write_trouble = write_fixture("declared-implementation-warm", {
    ["m.tl"] = "local M = {}\nfunction M.f(a: integer, b: integer): integer return a + b end\nreturn M\n",
    ["m.d.tl"] = "--- @kind binding\nlocal record M\n  f: function(a: integer): integer\nend\nreturn M\n",
    ["main.tl"] = 'local m = require("m")\nlocal n: integer = m.f(1)\nreturn n\n',
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local first: string? = nil
  for run = 1, 3 do
    local result, trouble = importer_fixture.compile_fixture(root)
    assert(result == nil, "run " .. tostring(run) .. " built a declaration beside its source")
    assert(trouble:find("m.d.tl: m.tl is already the module m.", 1, true) == 1, "run " .. tostring(run) .. ": " .. trouble)
    first = first or trouble
    assert(trouble == first, "run " .. tostring(run) .. " said another thing: " .. trouble)
  end
end

--- Two declaration files of one module (`x.d.tl` and `x/init.d.tl`) are refused, as two sources are, rather than the first
--- by name being taken by the importer; on a cold run and on a warm one.
local function test_two_declarations_of_one_module_are_refused_cold_and_warm()
  local root, write_trouble = write_fixture("two-declarations", {
    ["x.d.tl"] = "--- @kind binding\nlocal record X\n  f: function(a: integer): integer\nend\nreturn X\n",
    ["x/init.d.tl"] = "--- @kind binding\nlocal record X\n  f: function(a: integer, b: integer): integer\nend\nreturn X\n",
    ["main.tl"] = 'local x = require("x")\nlocal n: integer = x.f(1)\nreturn n\n',
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  for run = 1, 3 do
    local result, trouble = importer_fixture.compile_fixture(root)
    assert(result == nil, "run " .. tostring(run) .. " built two declarations of one module")
    assert(trouble == "x.d.tl and x/init.d.tl both answer to import path 'x'; delete or rename one",
      "run " .. tostring(run) .. ": " .. trouble)
  end
  assert(Fs.remove(root .. "/x/init.d.tl"))
  local built, built_trouble = importer_fixture.compile_fixture(root)
  assert(built ~= nil, "the project did not build once one was deleted: " .. tostring(built_trouble))
end

--- The words a `.d.tl` that names no kind is refused in.
local function unnamed_words(file: string): string
  return file .. ": a .d.tl must name what it is, and this one names nothing. If it declares a module implemented in C, " ..
    "add the line `--- @kind binding` to its leading comment; otherwise write it as a .tl (types and code in a .tl are " ..
    "checked and real at run time)."
end

--- What a build of the tree `files` as cosmic's own tree (not a project) says of it: the trouble of its derive, "" for none.
local function tree_trouble(dir: string, files: {string: string}): string
  local db = assert(Sqlite.memory({ schema = work_schema.Database }))
  for path, text in pairs(files) do
    assert(db:run(
      "INSERT INTO files (path, size, mtime_ns, ino, dev, sha256, data) " ..
        "VALUES (?1, length(CAST(?2 AS BLOB)), 0, 0, 0, lower(hex(sha256(?2))), ?2)",
      { { text = path }, { text = text } }))
  end
  local handle: work.Handle = { db = db, root = dir, dir = build_paths.required(dir), run = 1, inside = false,
    standing = { own = true } }
  local parses, trouble = importer.derive(handle)
  assert(db:close())
  assert(parses ~= nil or trouble ~= "", "a derive that gave nothing said nothing")
  return trouble
end

--- What a derive of the tree `files` as cosmic's own tree says, and whether it set `refused`: a source the tree holds
--- stops it as a refusal of the tree, a database that errors (`broken` drops a table the derive writes) as the host's
--- failure.
local function derive_outcome(dir: string, files: {string: string}, broken: boolean): string, boolean
  local db = assert(Sqlite.memory({ schema = work_schema.Database }))
  for path, text in pairs(files) do
    assert(db:run(
      "INSERT INTO files (path, size, mtime_ns, ino, dev, sha256, data) " ..
        "VALUES (?1, length(CAST(?2 AS BLOB)), 0, 0, 0, lower(hex(sha256(?2))), ?2)",
      { { text = path }, { text = text } }))
  end
  if broken then assert(db:exec("DROP TABLE derived")) end
  local handle: work.Handle = { db = db, root = dir, dir = build_paths.required(dir), run = 1, inside = false,
    standing = { own = true } }
  local outcome: importer.Outcome = { refused = false }
  local parses, trouble = importer.derive(handle, nil, nil, outcome)
  assert(db:close())
  assert(parses == nil and trouble ~= "", "the derive did not stop")
  return trouble, outcome.refused
end

local function test_a_derive_tells_a_refusal_of_the_tree_from_a_failure_of_the_host(dir: string)
  local said, refused = derive_outcome(dir, { ["m.tl"] = "local x = = 1\nreturn x\n" }, false)
  assert(refused and said:find("m.tl:1:", 1, true) == 1, said)
  local policy = 'local Test = require("cosmic.test")\nTest.policy{}\nTest.policy{}\n'
  local twice, policy_refused = derive_outcome(dir, { ["m_test.tl"] = policy }, false)
  assert(policy_refused and twice:find("m_test.tl:", 1, true) == 1, twice)
  local failed, host_refused = derive_outcome(dir, { ["m.tl"] = "return 1\n" }, true)
  assert(not host_refused and failed:find("no such table", 1, true) ~= nil, failed)
end

--- A `.d.tl` must name what it is. In a project it is refused when it names nothing, whether it holds types only, a
--- global or a module, and is built when its leading comment says `--- @kind binding`.
local function test_a_declaration_that_names_nothing_is_refused_in_a_project()
  local cases: {{string}} = {
    { "types", "lib/types.d.tl", "local record Types\n  record Page\n  end\nend\nreturn Types\n" },
    { "global-only", "g.d.tl", "global count: integer\n" },
    { "global-record", "foo.d.tl", "global record Foo\n  n: integer\nend\n" },
    { "module", "lib/m.d.tl", "local record M\n  n: integer\nend\nreturn M\n" },
  }
  for _, case in ipairs(cases) do
    local name, file, text = assert(case[1]), assert(case[2]), assert(case[3])
    local root, write_trouble = write_fixture("unnamed-" .. name, { [file] = text, ["main.tl"] = "local n: integer = 1\nreturn n\n" })
    assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
    local result, trouble = importer_fixture.compile_fixture(root)
    assert(result == nil and trouble == unnamed_words(file), name .. ": " .. tostring(trouble))
  end
end

--- The line `--- @kind binding` makes a declaration a module implemented in C, which a project builds.
local function test_a_declaration_that_says_it_is_a_binding_is_built_in_a_project()
  local root, write_trouble = write_fixture("named-binding", {
    ["lib/m.d.tl"] = "--- A module of C.\n--- @kind binding\nlocal record M\n  n: integer\nend\nreturn M\n",
    ["main.tl"] = 'local m = require("lib.m")\nlocal n: integer = m.n\nreturn n\n',
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result ~= nil, tostring(trouble))
end

--- The language's own kind is for the two files that are the build's globals: anywhere else a project is refused for it,
--- offering both ways out.
local function test_a_declaration_of_the_language_outside_its_files_is_refused_in_a_project()
  for _, file in ipairs({ "lib/m.d.tl", "lang/other.d.tl", "stdlib.d.tl" }) do
    local root, write_trouble = write_fixture("language-outside", {
      [file] = "--- @kind language\nlocal record M\n  n: integer\nend\nreturn M\n",
      ["main.tl"] = "local n: integer = 1\nreturn n\n",
    })
    assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
    local result, trouble = importer_fixture.compile_fixture(root)
    local want = file .. ": `--- @kind language` is accepted only when building cosmic's own tree, and this is not one. " ..
      "If it declares a module implemented in C, add the line " ..
      "`--- @kind binding` to its leading comment; otherwise write it as a .tl (types and code in a .tl are checked and " ..
      "real at run time)."
    assert(result == nil and trouble == want, file .. ": " .. tostring(trouble))
  end
end

--- A project has no declarations of the language, whatever it names its files: one at exactly [`lang/stdlib.d.tl`] or
--- [`lang/prelude.d.tl`] that says `language` is refused, as one anywhere else is.
local function test_a_project_file_at_the_path_of_the_language_s_own_is_refused_for_the_language_kind()
  for _, file in ipairs({ "lang/stdlib.d.tl", "lang/prelude.d.tl" }) do
    local root, write_trouble = write_fixture("language-at-path", {
      [file] = "--- @kind language\ndo\n  global record Seen\n  end\nend\n",
      ["main.tl"] = "local n: integer = 1\nreturn n\n",
    })
    assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
    local result, trouble = importer_fixture.compile_fixture(root)
    assert(result == nil and trouble:find(file .. ": `--- @kind language` is accepted only when building cosmic's own tree", 1, true) == 1,
      file .. ": " .. tostring(trouble))
  end
end

--- A declaration that names two kinds is refused in a project, naming the file.
local function test_a_declaration_that_names_two_kinds_is_refused_in_a_project()
  local root, write_trouble = write_fixture("two-kinds", {
    ["lib/m.d.tl"] = "--- @kind binding\n--- @kind language\nlocal record M\n  n: integer\nend\nreturn M\n",
    ["main.tl"] = "local n: integer = 1\nreturn n\n",
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result == nil and trouble:find("lib/m.d.tl: a .d.tl must name exactly one kind", 1, true) == 1, tostring(trouble))
end

--- The same holds of cosmic's own tree: a `.d.tl` that names nothing is refused, one that names a binding is not, and a
--- tree's `language` kind outside the two files is.
local function test_a_declaration_that_names_nothing_is_refused_in_the_tree(tmp: string)
  local source = "local n: integer = 1\nreturn n\n"
  local record_text = "local record M\n  n: integer\nend\nreturn M\n"
  assert(tree_trouble(tmp, { ["cosmic/m.d.tl"] = record_text, ["cosmic/m_user.tl"] = source }) == unnamed_words("cosmic/m.d.tl"))
  assert(tree_trouble(tmp, { ["internal/build/g.d.tl"] = "global count: integer\n" }) == unnamed_words("internal/build/g.d.tl"))
  assert(tree_trouble(tmp, { ["cosmic/m.d.tl"] = "--- @kind binding\n" .. record_text, ["cosmic/m_user.tl"] = source }) == "")
  local outside = tree_trouble(tmp, { ["cosmic/m.d.tl"] = "--- @kind language\n" .. record_text })
  assert(outside:find("cosmic/m.d.tl: `--- @kind language` is only for the language's own declarations", 1, true) == 1, outside)
end

--- A project file named for a module of the language (`math`, `string`, `table`, ...) is refused, as a `.tl` and as a `.d.tl`,
--- or as a package: the binary resolves `require("math")` to its own module, so the checker would type the call against
--- the project and the run would use another. A name that only contains one, a type of the library (`FILE`) and a file
--- below a directory (`lib/math.tl`, whose tail `math` stands for no module) are names like any other.
local function test_a_project_file_named_for_a_module_of_the_language_is_refused()
  local refused: {{string}} = {
    { "math.d.tl", "math" }, { "math.tl", "math" }, { "string.tl", "string" }, { "table.d.tl", "table" },
    { "utf8.tl", "utf8" }, { "coroutine.tl", "coroutine" }, { "table/init.tl", "table" }, { "debug.tl", "debug" },
    { "os.d.tl", "os" }, { "package.tl", "package" }, { "io.d.tl", "io" }, { "_G.tl", "_G" }, { "_G.d.tl", "_G" },
  }
  for _, pair in ipairs(refused) do
    local file, name = assert(pair[1]), assert(pair[2])
    local root, write_trouble = write_fixture("language-module", {
      [file] = (if file:find("%.d%.tl$") ~= nil then "--- @kind binding\n" else "" end) ..
        "local record M\n  abs: function(integer): string\nend\nreturn M\n",
      ["main.tl"] = "local n: integer = 1\nreturn n\n",
    })
    assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
    local result, trouble = importer_fixture.compile_fixture(root)
    local want = file .. ": its module is named for `" .. name .. "`, which the binary answers at run time with " ..
      "the language's own module, so a project file of that name would be checked as one thing and run as another: " ..
      "rename it (for example to `" .. name .. "_lib`)"
    assert(result == nil and trouble == want, file .. ": " .. tostring(trouble))
  end
  -- `metatable` is a type the prelude declares, no module the binary resolves; `math_test` is a test of `math`.
  local allowed = {
    "FILE.tl", "mathlib.tl", "lib/maths.tl", "string_lib.tl", "print_x.tl", "lib/math.tl", "util/string.d.tl", "metatable.tl",
    "metatable.d.tl", "math_test.tl",
  }
  for _, file in ipairs(allowed) do
    local text = "local n: integer = 1\nreturn n\n"
    if file:find("%.d%.tl$") ~= nil then
      text = "--- @kind binding\nlocal record R\n  n: integer\nend\nreturn R\n"
    elseif file:find("_test%.tl$") ~= nil then
      text = "local function test_one()\n  assert(true)\nend\n"
    end
    local root, write_trouble = write_fixture("language-module-near", { [file] = text })
    assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
    local result, trouble = importer_fixture.compile_fixture(root)
    assert(result ~= nil, file .. " was refused: " .. tostring(trouble))
  end
  -- The tail of such a file's name does not stand for the language's module: the call is none of the project's.
  local root, write_trouble = write_fixture("language-module-tail", {
    ["lib/math.d.tl"] = "--- @kind binding\nlocal record M\n  abs: function(integer): string\nend\nreturn M\n",
    ["main.tl"] = 'local s: string = require("math").abs(-1)\nreturn s\n',
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result == nil and trouble:find("the project has no module `math`", 1, true) ~= nil, tostring(trouble))
  -- A language module is a global, which the refusal says.
  assert(trouble:find("`math` is a global the language declares, available without `require`", 1, true) ~= nil,
    tostring(trouble))
  -- `_G` is a module of the language too, and a type of the prelude or the library (`metatable`, `FILE`) is none: it keeps the
  -- generic fix.
  local globals: {string: boolean} = { _G = true, metatable = false, FILE = false }
  for name, hinted in pairs(globals) do
    local named, named_trouble = write_fixture("language-module-hint", {
      ["main.tl"] = 'local s = require("' .. name .. '")\nreturn s\n',
    })
    assert(named ~= nil, "could not write fixture: " .. tostring(named_trouble))
    local _, said = importer_fixture.compile_fixture(named)
    local global_hint = "`" .. name .. "` is a global the language declares, available without `require`"
    assert((said:find(global_hint, 1, true) ~= nil) == hinted, name .. ": " .. tostring(said))
    assert((said:find("require a module of the project: `cosmic docs` lists them", 1, true) ~= nil) == (not hinted),
      name .. ": " .. tostring(said))
  end
  local other, other_trouble = write_fixture("language-module-unknown", {
    ["main.tl"] = 'local s = require("nothing_here")\nreturn s\n',
  })
  assert(other ~= nil, "could not write fixture: " .. tostring(other_trouble))
  local _, unknown = importer_fixture.compile_fixture(other)
  assert(unknown:find("require a module of the project: `cosmic docs` lists them", 1, true) ~= nil, tostring(unknown))
  -- A name of cosmic's that the binary has no module of is refused at the `require`, as a name of the tree's is, with
  -- no stop of the build that names no place.
  local missing, missing_trouble = write_fixture("cosmic-module-unknown", {
    ["main.tl"] = 'local s = require("cosmic.no_such_module")\nreturn s\n',
  })
  assert(missing ~= nil, "could not write fixture: " .. tostring(missing_trouble))
  local _, absent = importer_fixture.compile_fixture(missing)
  assert(absent:find("main.tl:1:", 1, true) ~= nil and absent:find("cosmic has no module `cosmic.no_such_module`", 1,
    true) ~= nil, tostring(absent))
  -- A name an edit from one of cosmic's modules is told the module, from the docs (this test's store withholds the
  -- binary's).
  StandardMeant.read_from({ index = { { module = "cosmic.codec", text = "Byte-to-text encodings.", closed = "" } },
    exact = function(_: string): {{string}} return {} end, takes = function(_: string): {{string}}
      return {}
    end })
  local near, near_trouble = write_fixture("cosmic-module-near", { ["main.tl"] = 'local s = require("cosmic.codecs")\nreturn s\n' })
  assert(near ~= nil, "could not write fixture: " .. tostring(near_trouble))
  local _, told = importer_fixture.compile_fixture(near)
  assert(told:find("cosmic has no module `cosmic.codecs`; did you mean `cosmic.codec` (", 1, true) ~= nil, tostring(told))
end

--- A module's own compile is keyed by its file as well as its import
--- path: `x.tl` moved to `x/init.tl`, the same module of the same source,
--- is compiled again (internal.build.syntax_contracts' exemptions are by file), while a
--- module that requires it, whose compile no file of its dependency
--- decides, stands, and so does the graph key a test's verdict is kept by.
local function test_a_module_moved_to_its_init_file_is_compiled_again()
  local root, write_trouble = write_fixture("moved-to-init", {
    ["x.tl"] = valued(1),
    ["main.tl"] = requiring("x"),
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local first = assert(importer_fixture.compile_fixture(root))
  assert(Fs.mkdirs(root .. "/x"))
  assert(Fs.rename(root .. "/x.tl", root .. "/x/init.tl"))
  local result = assert(importer_fixture.compile_fixture(root))
  assert(result.compiled == 1 and result.cached == 1,
    tostring(result.compiled) .. " compiled, " .. tostring(result.cached) .. " cached")
  local function by_path(modules: {importer.Module}, path: string): importer.Module
    for _, m in ipairs(modules) do
      if m.path == path then return m end
    end
    error(path .. ": not among the modules")
  end
  local before, after = by_path(first.modules, "x"), by_path(result.modules, "x")
  assert(after.file == "x/init.tl", after.file)
  assert(before.key ~= after.key, "the move kept x's compile key")
  assert(before.graph_key == after.graph_key, "the move moved x's graph key")
end

--- What the working database of the project at `root` gives for `sql`,
--- as rows of text.
local function asked_of(root: string, sql: string): {{string}}
  local handle = assert(work.open(root))
  local rows = assert(handle.db:rows(sql))
  work.close(handle)
  local out: mut {{string}} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = row:as_texts()
  end
  return out
end

--- An edit to a module moves its own key and its dependents', and what a
--- module that requires nothing of it holds stands; undoing it finds the keys there were.
local function test_an_edit_moves_the_keys_of_its_module_and_its_dependents()
  local root = assert(write_fixture("keys", {
    ["x.tl"] = valued(1),
    ["main.tl"] = requiring("x"),
    ["other.tl"] = valued(2),
  }))
  local function keys_of(result: importer.Result): {string:string}
    local out: mut {string:string} = {}
    for _, m in ipairs(result.modules) do
      out[m.path] = (m.key or "") .. " " .. (m.graph_key or "")
    end
    return out
  end
  local first = keys_of((assert(importer_fixture.compile_fixture(root))))
  local again = keys_of((assert(importer_fixture.compile_fixture(root))))
  for path, key in pairs(first) do
    assert(again[path] == key, path .. ": the key of an unchanged tree moved")
  end
  assert(Fs.write(root .. "/x.tl", valued(3)))
  local edited = keys_of((assert(importer_fixture.compile_fixture(root))))
  assert(edited["x"] ~= first["x"], "x: an edit kept its key")
  assert(edited["main"] ~= first["main"], "main: an edit to what it requires kept its key")
  assert(edited["other"] == first["other"], "other: an edit to another module moved its key")
  assert(Fs.write(root .. "/x.tl", valued(1)))
  local undone = keys_of((assert(importer_fixture.compile_fixture(root))))
  for path, key in pairs(first) do
    assert(undone[path] == key, path .. ": undoing the edit did not find its keys again")
  end
end

--- A run that finds a compile cached does not write the compile's row, which
--- holds all its Lua and bytecode, to say it used it: its `seen` is written
--- only once it is many runs old, so a compile in use is never dropped.
local function test_a_cached_compile_is_marked_seen_only_once_it_is_old()
  local root = assert(write_fixture("seen-lazily", {
    ["x.tl"] = valued(1),
  }))
  assert(importer_fixture.compile_fixture(root))
  local function seen_of(): integer
    local rows = asked_of(root, "SELECT seen FROM compiled")
    assert(#rows == 1, "expected one compile")
    local row = assert(rows[1])
    return assert(math.tointeger(tonumber(row[1])))
  end
  local made = seen_of()
  assert(importer_fixture.compile_fixture(root))
  assert(seen_of() == made, "a run that used a recent compile wrote its row again")
  local handle = assert(work.open(root))
  assert(handle.db:run("UPDATE compiled SET seen = seen - 50"))
  work.close(handle)
  assert(importer_fixture.compile_fixture(root))
  assert(seen_of() ~= made - 50, "an old compile used by a run kept its old mark")
end

--- The test above sets `seen` below zero, which marks a compile never
--- reused, so it is compiled again whether or not a use of the old one
--- marks it. This one ages the compile by the runs that went by instead:
--- one standing, used by a run many runs after its mark, is marked again
--- and not compiled.
local function test_a_standing_compile_used_many_runs_later_is_marked_not_compiled()
  local root = assert(write_fixture("seen-by-runs", {
    ["x.tl"] = valued(1),
  }))
  assert(importer_fixture.compile_fixture(root))
  local function seen_of(): integer
    local rows = asked_of(root, "SELECT seen FROM compiled")
    assert(#rows == 1, "expected one compile")
    local row = assert(rows[1])
    return assert(math.tointeger(tonumber(row[1])))
  end
  local made = seen_of()
  local handle = assert(work.open(root))
  assert(handle.db:run("UPDATE meta SET value = value + 40 WHERE key = 'run'"))
  work.close(handle)
  local result = assert(importer_fixture.compile_fixture(root))
  assert(result.compiled == 0 and result.cached == 1, "a standing compile was made again")
  assert(seen_of() >= made + 40, "a compile used 40 runs after its mark kept its mark")
end

--- Stages and compiles the fixture at `root` as `cosmic fix` does, asking for
--- the build it made a moment ago where nothing has moved since.
local function compile_again(root: string): importer.Result
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = assert(importer.compile(handle, "importer-test", false, nil, nil, true))
  work.close(handle)
  return result
end

--- A build asked for again is the one before while the files and the plan it
--- left are as they were, not compiled but handed back with nothing made; an
--- edit, a file gone, or a plan another run replaced is built afresh.
local function test_a_build_asked_for_again_is_the_one_before_only_while_nothing_moved()
  local root = assert(write_fixture("again", {
    ["x.tl"] = valued(1),
    ["y.tl"] = requiring("x"),
  }))
  local first = compile_again(root)
  assert(first.compiled == 2, "the first build compiled " .. tostring(first.compiled))
  local again = compile_again(root)
  assert(again.compiled == 0 and again.cached == 2, "a build nothing moved was made again")
  assert(again.modules == first.modules, "the build before was not handed back")

  assert(Fs.write(root .. "/x.tl", valued(2)))
  local edited = compile_again(root)
  assert(edited.compiled >= 1, "an edit was not built")
  assert(compile_again(root).compiled == 0, "the build after an edit was not handed back")

  local handle = assert(work.open(root))
  assert(handle.db:run("DELETE FROM plan WHERE path = 'y'"))
  work.close(handle)
  local replanned = compile_again(root)
  assert(replanned.compiled == 0 and replanned.cached == 2 and replanned.modules ~= edited.modules,
    "a plan another run replaced was served")
  local handle_after = assert(work.open(root))
  local planned = assert(handle_after.db:rows("SELECT count(*) FROM plan"))
  work.close(handle_after)
  assert(assert(planned[1]):integer(1) == 2, "the plan was not written again")

  assert(Fs.remove(root .. "/y.tl"))
  local gone = compile_again(root)
  assert(#gone.modules == 1, "a file gone was served")
end

--- Compiles a tree of `texts`, which is accepted, and again with `text` as its `file`: the reason it is then refused.
local function refused_after(name: string, texts: {string: string}, file: string, text: string): string
  local root = assert(write_fixture(name, texts))
  assert(importer_fixture.compile_fixture(root))
  assert(Fs.write(root .. "/" .. file, text))
  local result, warm = importer_fixture.compile_fixture(root)
  assert(result == nil, "a warm compile kept what a cold one refuses")
  local left: mut {string: string} = {}
  for path, held in pairs(texts) do
    left[path] = held
  end
  left[file] = text
  local fresh = assert(write_fixture(name .. "-cold", left))
  local _, cold = importer_fixture.compile_fixture(fresh)
  assert(warm == cold, "warm: " .. warm .. "\ncold: " .. cold)
  return warm
end

--- A stage of a template written in a call names a function by its import path, and the source only its module.
local function test_a_stage_whose_function_changed_type_is_compiled_again()
  local m = "local record M\nend\nfunction M.f(s: string): string\n  return s\nend\nreturn M\n"
  local why = refused_after("stage-of-a-template", {
    ["m.tl"] = m,
    ["user.tl"] = "local Template = require(\"cosmic.template\")\nlocal _ = require(\"m\")\nlocal function show(b: string): string\n" ..
      "  return Template.text(\"{{.b | m.f}}\", { b = b })\nend\nreturn show\n",
  }, "m.tl", (m:gsub("s: string%): string\n  return s", "n: integer): string\n  return tostring(n)")))
  assert(why:find("user.tl", 1, true) ~= nil and why:find("not_assignable", 1, true) ~= nil, why)
end

--- A stage's module is one the source requires, so a circle through a stage is refused as any other is.
local function test_a_cycle_through_a_stage_is_refused()
  local a = "local record A\nend\nfunction A.f(s: string): string\n  return s\nend\nreturn A\n"
  local m = "local Template = require(\"cosmic.template\")\nlocal _ = require(\"a\")\nlocal record M\nend\n" ..
    "function M.g(b: string): string\n  return Template.text(\"{{.b | a.f}}\", { b = b })\nend\nreturn M\n"
  local back = "local M = require(\"m\")\n" .. (a:gsub("return s\n", "return M.g(s)\n"))
  local why = refused_after("circle-of-a-stage", { ["a.tl"] = a, ["m.tl"] = m }, "a.tl", back)
  assert(why:find("a cycle of imports reaches a", 1, true) ~= nil, why)
  -- Without the `require` the stage is refused, so the circle is not reached another way.
  why = refused_after("stage-not-required", { ["a.tl"] = a, ["m.tl"] = m }, "m.tl", (m:gsub("local _ = [^\n]*\n", "")))
  assert(why:find("m.tl:5:32: the stage 'a.f' calls a module that this file does not require: add " ..
      "`local _ = require(\"a\")` at the top of the file", 1, true) ~= nil, why)
end

--- A stage may name a function of the module the template is written in, which cannot require itself.
local function test_a_stage_of_the_module_itself_is_no_other_module()
  local text = "local Template = require(\"cosmic.template\")\nlocal record Own\nend\n" ..
    "function Own.up(s: string): string\n  return s:upper()\nend\n" ..
    "function Own.to(s: string): string\n  return Template.text(\"{{.s | site.own.up}}\", { s = s })\nend\nreturn Own\n"
  assert(importer_fixture.compile_fixture((assert(write_fixture("stage-of-itself", { ["site/own.tl"] = text })))))
  assert(importer_fixture.compile_fixture((assert(write_fixture("stage-of-its-init", { ["site/own/init.tl"] = text })))))
end

--- A template that fills as its module loads cannot name a stage of that module: the stage would load the module again,
--- and overflow the stack.
local function test_a_stage_of_the_module_itself_used_as_it_loads_is_refused()
  local text = "local Template = require(\"cosmic.template\")\nlocal record Own\nend\n" ..
    "function Own.up(s: string): string\n  return s:upper()\nend\n" ..
    "local title = Template.text(\"{{.s | site.own.up}}\", { s = \"a\" })\nprint(title)\nreturn Own\n"
  local _, why = importer_fixture.compile_fixture((assert(write_fixture("stage-at-load", { ["site/own.tl"] = text }))))
  assert(why:find("site/own.tl:7:37:", 1, true) ~= nil and
      why:find("this stage is a function of this module, which is not loaded yet", 1, true) ~= nil, why)
end

--- Mutually recursive declaration types are valid input to the checker. A
--- cache key closes over the graph without rejecting that cycle itself.
local function test_declaration_dependency_keys_allow_cycles()
  local root, write_trouble = write_fixture("declaration-cycle", {
    ["main.tl"] = table.concat({
      'local type A = require("a")',
      "return function(value: A.Value): number",
      "  return value.n",
      "end",
      "",
    }, "\n"),
    ["a.d.tl"] = table.concat({
      "--- @kind binding",
      'local type B = require("b")',
      "local record A",
      "  record Value",
      "    n: number",
      "    peer: B.Value",
      "  end",
      "end",
      "return A",
      "",
    }, "\n"),
    ["b.d.tl"] = table.concat({
      "--- @kind binding",
      'local type A = require("a")',
      "local record B",
      "  record Value",
      "    n: number",
      "    peer: A.Value",
      "  end",
      "end",
      "return B",
      "",
    }, "\n"),
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result ~= nil, "declaration cycle was refused: " .. tostring(trouble))
end

--- A `require("cosmic.hidden_dep")` inside a comment or a string literal
--- is not an import: [`requires_of`] finds no `require` call in this
--- source, though its bytes carry that text twice. A match over the
--- source text, with no notion of a comment or a string, would report
--- `cosmic.hidden_dep` as a dependency.
local function test_ignores_a_require_inside_a_comment_and_a_string()
  local source = table.concat({
    '-- require("cosmic.hidden_dep") is only text in this comment.',
    'local _sample = "require(\\"cosmic.hidden_dep\\")"',
    "local record thing",
    "end",
    "return thing",
    "",
  }, "\n")
  local root, write_trouble = write_fixture("comment-and-string",
    { ["main.tl"] = source })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local requires, trouble = requires_of_fixture(root, "main")
  assert(requires ~= nil, "compile failed: " .. tostring(trouble))
  assert(#requires == 0,
    "expected no requires, got " .. tostring(#requires) .. ": " .. table.concat(requires, ", "))
end

--- A genuine top-level require of a real sibling module is found.
local function test_finds_a_real_top_level_require()
  local root, write_trouble = write_fixture("real-require", {
    ["main.tl"] = 'local dep = require("real_dep")\nlocal record Main\n  name: string\nend\nlocal main: Main = { name = dep.name }\nreturn main\n',
    ["real_dep.tl"] = "local record real_dep\n  name: string\nend\nlocal real: real_dep = { name = \"x\" }\nreturn real\n",
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local requires, trouble = requires_of_fixture(root, "main")
  assert(requires ~= nil, "compile failed: " .. tostring(trouble))
  assert(#requires == 1, "expected 1 require, got " .. tostring(#requires))
  assert(requires[1] == "real_dep", "got: " .. tostring(requires[1]))
end

--- A `pcall(require, "<name>")` is an import as a `require` is: it is among the module's requires, and an edit to the
--- module it probes moves the key of the module that probes it.
local function test_finds_a_pcall_of_require_with_a_literal_name_and_keys_it()
  local root = assert(write_fixture("pcall-require", {
    ["main.tl"] = "local record Main\n  found: boolean\nend\nlocal found, _ = pcall(require, \"probed\")\n" ..
      "local main: Main = { found = found }\nreturn main\n",
    ["probed.tl"] = valued(1),
  }))
  local requires, trouble = requires_of_fixture(root, "main")
  assert(requires ~= nil, "compile failed: " .. tostring(trouble))
  assert(#requires == 1 and requires[1] == "probed", "got: " .. table.concat(requires, ", "))
  local function key_of(result: importer.Result, path: string): string
    for _, m in ipairs(result.modules) do
      if m.path == path then return (m.key or "") .. " " .. (m.graph_key or "") end
    end
    error(path .. ": not among the modules")
  end
  local first = key_of(assert(importer_fixture.compile_fixture(root)), "main")
  assert(Fs.write(root .. "/probed.tl", valued(2)))
  local edited = key_of(assert(importer_fixture.compile_fixture(root)), "main")
  assert(edited ~= first, "an edit to a module probed with pcall(require, ...) kept its importer's key")
end

--- A `require` or `pcall(require, ...)` whose name is computed is refused, naming the call and what to write.
local function test_a_computed_require_is_refused_with_its_fix()
  local root = assert(write_fixture("computed-require", {
    ["main.tl"] = "local record Main\n  found: boolean\nend\nlocal name = \"probed\"\n" ..
      "local found, _ = pcall(require, name)\nlocal main: Main = { found = found }\nreturn main\n",
    ["probed.tl"] = valued(1),
  }))
  local requires, trouble = requires_of_fixture(root, "main")
  assert(requires == nil, "a computed require compiled")
  assert(trouble:find("`pcall(require, name)` names its module by an expression", 1, true) ~= nil, trouble)
  assert(trouble:find("write the module's name as a string", 1, true) ~= nil, trouble)
end

--- A file under `testdata/` is inert input, even one named as a Teal
--- test. Ordinary sources beside it still compile.
local function test_testdata_is_not_a_module_or_test_source()
  local root, write_trouble = write_fixture("testdata-classification", {
    ["suite/pass_test.tl"] = "local function test_pass() assert(true) end\n",
    ["suite/testdata/hostile_test.tl"] =
      "this is deliberately not valid Teal\n",
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = importer_fixture.compile_fixture(root)
  assert(result ~= nil, "testdata entered compilation: " .. tostring(trouble))
  local found = false
  for _, module in ipairs(result.modules) do
    assert(module.file ~= "suite/testdata/hostile_test.tl",
      "testdata was classified as source")
    if module.file == "suite/pass_test.tl" and module.kind == "test" then
      found = true
    end
  end
  assert(found, "ordinary sibling test was not classified")
end

--- The tool's hash over a tree, staged fresh: each call is its own
--- run, so a file that has gone since the last call is gone from the
--- fingerprints too.
local function boot_hash_of(root: string): string
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local fingerprint = assert(identity.record_fingerprint(handle.db, handle.root))
  work.close(handle)
  return fingerprint.boot
end

--- The tool's hash over what its C core is built from.
local function image_hash_of(root: string): string
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local fingerprint = assert(identity.record_fingerprint(handle.db, handle.root))
  work.close(handle)
  return fingerprint.image
end

--- A Teal test beside the core's C is not a core input, nor one of the
--- tool's: no binary carries it, so an edit to one rebuilds neither.
local function test_image_hash_leaves_out_teal_under_core()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-image-hash-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/core/main.c", "original"))
  assert(Fs.write(root .. "/core/main_test.tl", "original"))
  local image = image_hash_of(root)
  local boot = boot_hash_of(root)
  assert(Fs.write(root .. "/core/main_test.tl", "changed"))
  assert(image_hash_of(root) == image, "a Teal test moved the core's hash")
  assert(boot_hash_of(root) == boot, "a Teal test moved the tool's hash")
  assert(Fs.write(root .. "/core/main.c", "changed"))
  assert(image_hash_of(root) ~= image, "the core's C did not move its hash")
end

--- A rebuild lays the artifact out with the running tool's own
--- internal/build/artifact.tl and layout, so an edit to either boots, as one to the launcher does.
local function test_image_hash_covers_the_artifact_layout()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-image-artifact-"))
  for _, dir in ipairs({ "internal/build", "internal/cosmic", "core", "cosmic", "cmd/cosmic", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/internal/cosmic/artifact_layout.tl", "return {}\n"))
  assert(Fs.write(root .. "/internal/build/artifact.tl", "return {}\n"))
  assert(Fs.write(root .. "/internal/build/launcher.tl", "return {}\n"))
  local image = image_hash_of(root)
  assert(Fs.write(root .. "/internal/build/artifact.tl", "return { changed = true }\n"))
  local moved = image_hash_of(root)
  assert(moved ~= image, "an edit to internal/build/artifact.tl did not move the core's hash")
  assert(Fs.write(root .. "/internal/build/launcher.tl", "return { changed = true }\n"))
  assert(image_hash_of(root) ~= moved, "an edit to internal/build/launcher.tl did not move the core's hash")
  local launched = image_hash_of(root)
  assert(Fs.write(root .. "/internal/cosmic/artifact_layout.tl", "return { changed = true }\n"))
  assert(image_hash_of(root) ~= launched, "an edit to internal/cosmic/artifact_layout.tl did not move the core's hash")
end

--- The identity a boot of the tree `handle` stages compiles by ([`code_identity.coded_of`]), of a tree that may hold no
--- pipeline.
local function compile_identity(handle: work.Handle): string
  return (assert(code_identity.code_of(CodeHash.staged(handle.db), (assert(identity.runtime_basis(handle.db))))))
end

--- The compile identity is what turns source into bytecode: the Teal
--- compiler's and Lua's pins and patches, and the build's own modules a
--- compile or a parse runs ([`internal.build.code_walk`]'s `compile_roots`). The standard
--- library the importer runs on is not in it, so an edit there does not
--- recompile the world. Nor is [`cosmic.removed`], though a refusal
--- quotes it: the names it strips from the checker, which
--- decide what a compile accepts, it spells itself, and no compile keeps
--- a refusal. A stdlib-simplifying change adds to the catalog on almost
--- every edit, and must not compile every module again for it.
local function test_compile_identity_follows_the_compiler_not_the_stdlib()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-identity-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/cosmic/fs.tl", "local record Fs\nend\nreturn Fs\n"))
  assert(Fs.write(root .. "/cosmic/removed.tl",
    "local record Removed\nend\nreturn Removed\n"))
  assert(Fs.write(root .. "/internal/build/withheld.tl",
    "local Fs = require(\"cosmic.fs\")\nlocal Removed = require(\"cosmic.removed\")\n" ..
      "local record withheld\nend\nwithheld.fs = Fs\nwithheld.removed = Removed\nreturn withheld\n"))
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local withheld = require(\"internal.build.withheld\")\nlocal record importer\nend\n" ..
      "importer.withheld = withheld\nreturn importer\n"))
  local function identities(): {string}
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = assert(identity.record_identities(handle.db))
    local compiled = compile_identity(handle)
    work.close(handle)
    return { compiled, found.runtime_basis }
  end
  local original = identities()
  assert(identities()[1] == original[1], "a second open of the same tree moved the identity")
  assert(Fs.write(root .. "/cosmic/fs.tl", "local record Fs\nend\nreturn Fs\n-- edited\n"))
  local after_stdlib = identities()
  assert(after_stdlib[1] == original[1], "a stdlib edit moved the compile identity")
  assert(after_stdlib[2] == original[2], "a stdlib edit moved the runtime basis")
  assert(Fs.write(root .. "/cosmic/removed.tl",
    "local record Removed\nend\nreturn Removed\n-- edited\n"))
  local after_removed = identities()
  assert(after_removed[1] == original[1], "an edit to cosmic.removed moved the compile identity")
  assert(after_removed[2] == original[2], "an edit to cosmic.removed moved the runtime basis")
  assert(Fs.write(root .. "/internal/build/withheld.tl",
    "local Fs = require(\"cosmic.fs\")\nlocal Removed = require(\"cosmic.removed\")\n" ..
      "local record withheld\nend\nwithheld.fs = Fs\nwithheld.removed = Removed\n" ..
      "withheld.globals = { \"io\" }\nreturn withheld\n"))
  local after_withheld = identities()
  assert(after_withheld[1] ~= original[1],
    "an edit to the names the checker strips did not move the compile identity")
end

--- The declarations the checker types a program against, [`lang/stdlib.d.tl`] and [`lang/prelude.d.tl`], are carried as
--- text, so an edit to one moves what every compile is a function of and the tool's boot hash, but not the core's image: no
--- boot compiles them.
local function test_compile_identity_follows_the_new_checkers_declarations()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-identity-new-declarations-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang", "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/lang/prelude.d.tl", "do\nend\n"))
  assert(Fs.write(root .. "/lang/stdlib.d.tl", "do\n   global record Seen\n      n?: integer\n   end\nend\n"))
  assert(Fs.write(root .. "/internal/build/withheld.tl", "local record withheld\nend\nreturn withheld\n"))
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local withheld = require(\"internal.build.withheld\")\nlocal record importer\nend\n" ..
      "importer.withheld = withheld\nreturn importer\n"))
  local function hashes(): {string}, boolean
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = assert(identity.record_identities(handle.db))
    local fingerprint = assert(identity.record_fingerprint(handle.db, handle.root))
    local rows = assert(handle.db:rows("SELECT count(*) FROM files WHERE path GLOB 'lang/*'"))
    local compiled = compile_identity(handle)
    work.close(handle)
    return { compiled, found.runtime_basis, fingerprint.image, fingerprint.boot }, assert(rows[1]):integer(1) == 0
  end
  local original, none_is_input = hashes()
  assert(none_is_input, "a declaration file of the checker is an input of the build")
  for _, file in ipairs({ "lang/stdlib.d.tl", "lang/prelude.d.tl" }) do
    local before = hashes()
    assert(Fs.write(root .. "/" .. file, "do\n   global record Other\n   end\nend\n"))
    local after = hashes()
    assert(after[1] ~= before[1], "an edit to " .. file .. " did not move the compile identity")
    assert(after[2] ~= before[2], "an edit to " .. file .. " did not move the runtime basis")
    assert(after[4] ~= before[4], "an edit to " .. file .. " did not move the boot hash")
    assert(after[3] == before[3], "an edit to " .. file .. " moved the image hash, which no boot is needed for")
  end
  assert(hashes()[1] ~= original[1])
end

--- An edit to anything the tool is built from moves its boot hash: its
--- Teal, examples and C, build.zig, bin/zig and their pins. A vendored
--- tree counts through its pin and the records that patch it: it is
--- never edited in place, so its contents are not walked.
local function test_boot_hash_tracks_embedded_inputs()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-boot-hash-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  local paths = {
    "internal/build/main.tl", "core/main.c", "cosmic/example.tl",
    "cosmic/example_example.tl", "lang/check.tl", "vendor/lua/PIN",
    "cmd/cosmic/main.tl", "build.zig", "build.zig.zon", "bin/zig", "bin/zig.pin",
  }
  for _, path in ipairs(paths) do
    assert(Fs.write(root .. "/" .. path, "original"))
  end
  local original = assert(boot_hash_of(root))
  assert(boot_hash_of(root) == original)
  for _, path in ipairs(paths) do
    assert(Fs.write(root .. "/" .. path, "changed"))
    assert(boot_hash_of(root) ~= original, "missed changed input: " .. path)
    assert(Fs.write(root .. "/" .. path, "original"))
    assert(boot_hash_of(root) == original)
  end
  -- Generated output must not make a freshly built tool stale.
  assert(Fs.mkdirs(root .. "/o"))
  assert(Fs.write(root .. "/o/output", "generated"))
  assert(boot_hash_of(root) == original)
  assert(Fs.write(root .. "/cosmic/added.tl", "new module"))
  assert(boot_hash_of(root) ~= original, "missed added module")
  assert(Fs.remove(root .. "/cosmic/added.tl"))
  assert(boot_hash_of(root) == original)
  -- A vendored tree's own files are reached through its pin, never
  -- edited in place, so a stray write there is not an input.
  assert(Fs.write(root .. "/vendor/lua/lua.c", "edited in place"))
  assert(boot_hash_of(root) == original, "walked into a vendored tree")
end

--- A Teal test is none of what the tool is made of: no binary carries
--- one ([`internal.build.writer`]'s `carried`), so an edit to one, a new one or one
--- removed leaves the tool fresh, whichever of the tool's trees holds
--- it, and a module beside it still moves the hash. The test is staged
--- as an input all the same, for `cosmic test` to build.
local function test_boot_hash_leaves_out_tests()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-boot-hash-tests-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  local tests = { "internal/build/main_test.tl", "core/main_test.tl", "cosmic/example_test.tl",
    "cmd/cosmic/main_test.tl" }
  assert(Fs.write(root .. "/cosmic/example.tl", "original"))
  for _, path in ipairs(tests) do
    assert(Fs.write(root .. "/" .. path, "original"))
  end
  local original = boot_hash_of(root)
  for _, path in ipairs(tests) do
    assert(Fs.write(root .. "/" .. path, "changed"))
    assert(boot_hash_of(root) == original, "a test moved the tool's hash: " .. path)
  end
  assert(Fs.write(root .. "/cosmic/added_test.tl", "new test"))
  assert(boot_hash_of(root) == original, "a new test moved the tool's hash")
  assert(Fs.remove(root .. "/cosmic/example_test.tl"))
  assert(boot_hash_of(root) == original, "a removed test moved the tool's hash")
  assert(Fs.write(root .. "/cosmic/example.tl", "changed"))
  assert(boot_hash_of(root) ~= original, "the module beside the tests did not move it")
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local rows = assert(handle.db:rows(
    "SELECT (SELECT count(*) FROM tool WHERE path GLOB '*_test.tl'), " ..
      "(SELECT count(*) FROM files WHERE path = 'cosmic/added_test.tl')"))
  work.close(handle)
  assert(support.nth(rows, 1):integer(1) == 0, "the tool's rows hold a test")
  assert(support.nth(rows, 1):integer(2) == 1, "a test was not staged as an input")
end

--- A tree that is not cosmic's own can `require` the standard library
--- and be checked against it: the binary carries every `cosmic.*`
--- source and declaration, and the checker reads those
--- rows for a name the tree itself does not hold.
local function test_types_the_standard_library_from_the_binary()
  local root, write_trouble = write_fixture("stdlib", {
    ["main.tl"] = table.concat({
      'local Fs = require("cosmic.fs")',
      "local function exists(path: string): boolean",
      "  return assert(Fs.status(path)).exists",
      "end",
      "return exists",
      "",
    }, "\n"),
  })
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local requires, trouble = requires_of_fixture(root, "main")
  assert(requires ~= nil, "compile failed: " .. tostring(trouble))
  assert(#requires == 1 and requires[1] == "cosmic.fs",
    "expected cosmic.fs, got " .. table.concat(requires, ", "))
end

--- A function held in a nested record's field is used wherever a value
--- the checker typed as that record reads it, by `:` or by `.`, whatever
--- the value is named -- including a record a `.d.tl` declares. An
--- assignment to the field defines it rather than using it, and a
--- module member reached through its alias is still found by name.
local function test_uses_of_a_record_field_follow_the_value_s_type()
  local root = assert(write_fixture("record-field-uses", {
    ["shapes.tl"] = table.concat({
      "local record Shapes",
      "  record Box",
      "    mut width: integer",
      "    area: function(Box): integer",
      "  end",
      "  box: function(integer): Shapes.Box",
      "end",
      "local function area(self: Shapes.Box): integer",
      "  return self.width * self.width",
      "end",
      "function Shapes.box(width: integer): Shapes.Box",
      "  return { width = width, area = area }",
      "end",
      "return Shapes",
      "",
    }, "\n"),
    ["counter.d.tl"] = table.concat({
      "--- @kind binding",
      "local record Counter",
      "  record Tally",
      "    bump: function(Tally, integer)",
      "  end",
      "end",
      "return Counter",
      "",
    }, "\n"),
    ["main.tl"] = table.concat({
      'local Shapes = require("shapes")',
      'local type Counter = require("counter")',
      "local record Main",
      "end",
      "function Main.run(t: Counter.Tally): integer",
      "  local b = Shapes.box(2)",
      "  local first = b:area()",
      "  local read = b.area",
      "  b.width = 3",
      "  t:bump(first)",
      "  return read(b)",
      "end",
      "return Main",
      "",
    }, "\n"),
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = compiled_clean(handle)
  assert(writer.write_result(handle, handle.dir .. "/cosmic.db", result))
  local shipped = assert(Sqlite.open(handle.dir .. "/cosmic.db"))
  local rows = assert(shipped:rows(
    "SELECT module, symbol, line FROM uses WHERE from_module = 'main' " ..
      "ORDER BY line, module, symbol"))
  local got: mut {string} = {}
  for _, row in ipairs(rows) do
    got[#got + 1] = tostring(row:integer(3)) .. " " .. row:text(1) .. " " .. row:text(2)
  end
  local want = "1 shapes , 2 counter , 6 shapes box, 7 shapes Box.area, 8 shapes Box.area, " ..
    "10 counter Tally.bump"
  assert(table.concat(got, ", ") == want, table.concat(got, ", "))
  local view = assert(docs.view({ shipped }))
  for _, query in ipairs({ "Shapes.Box.area", "Box.area", "area" }) do
    local uses = assert(Doc.uses(view, query))
    local lines: mut {string} = {}
    for _, use in ipairs(uses) do
      lines[#lines + 1] = use.from_file .. ":" .. tostring(use.line)
    end
    assert(table.concat(lines, " ") == "main.tl:7 main.tl:8",
      query .. ": " .. table.concat(lines, " "))
  end
  local tally = assert(Doc.uses(view, "Counter.Tally.bump"))
  assert(#tally == 1 and tally[1].line == 10, tostring(#tally))
  assert(shipped:close())
  work.close(handle)
end

--- The compile identity closes over what its roots require
--- ([`internal.build.code_walk`]'s `compile_roots`), so it is the same whether the working
--- database is fresh or has parsed the tree before -- a boot on an empty
--- `o/` must key its modules exactly as a warm one does, or the two
--- ship different databases. A helper only internal.build.importer requires is
--- not in it: the importer is outside the semantic closure.
local function test_compile_identity_is_the_same_on_a_fresh_database()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-fresh-identity-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/internal/build/helper.tl",
    "local record helper\nend\nreturn helper\n"))
  assert(Fs.write(root .. "/internal/build/other.tl",
    "local record other\nend\nreturn other\n"))
  assert(Fs.write(root .. "/internal/build/withheld.tl",
    "local helper = require(\"internal.build.helper\")\nlocal record withheld\nend\n" ..
      "withheld.helper = helper\nreturn withheld\n"))
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local withheld = require(\"internal.build.withheld\")\nlocal other = require(\"internal.build.other\")\n" ..
      "local record importer\nend\nimporter.withheld = withheld\nimporter.other = other\n" ..
      "return importer\n"))
  assert(Fs.write(root .. "/internal/build/writer.tl",
    "local helper = require(\"internal.build.helper\")\nlocal record writer\nend\nwriter.helper = helper\nreturn writer\n"))
  -- The compile identity and the writer's, which is recorded and keeps its modules' code hashes.
  local function identity_now(): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = compile_identity(handle) .. " " .. assert(identity.record_identities(handle.db)).writer
    work.close(handle)
    return found
  end
  local fresh = identity_now()
  local warm = identity_now()
  assert(warm == fresh, "a second open of the same tree moved the compile identity")
  -- With a lexer named, the code hashes are kept: the next takes each from `lexed_code`, and with them gone, lexes
  -- each again, alike.
  local lexed_by = CodeHash.lexed_by
  CodeHash.lexed_by = function(): string? return "a test's lexer" end
  assert(identity_now() == fresh, "keeping the code hashes moved the compile identity")
  assert(identity_now() == fresh, "the code hashes kept moved the compile identity")
  local cache = assert(work.open(root))
  local kept = assert(cache.db:rows("SELECT count(*) FROM lexed_code"))
  assert(Array.at(kept, 1):integer(1) ~= 0, "the identity kept no module's code hash")
  -- A kept hash is taken in place of the lexer's: one set wrong moves the identity, which a lex of each again mends.
  assert(cache.db:exec("UPDATE lexed_code SET code_hash = 'wrong'"))
  work.close(cache)
  assert(identity_now() ~= fresh, "the code hashes kept were not taken")
  cache = assert(work.open(root))
  assert(cache.db:exec("DELETE FROM lexed_code"))
  work.close(cache)
  assert(identity_now() == fresh, "lexing again moved the compile identity")
  -- The edits below run with the cache, so a hash it keeps for a source is never taken for another's.
  assert(Fs.write(root .. "/internal/build/other.tl",
    "local record other\nend\nlocal _ = \"edited\"\nreturn other\n"))
  assert(identity_now() == fresh,
    "an edit to a module only internal.build.importer requires moved the compile identity")
  assert(Fs.write(root .. "/internal/build/helper.tl",
    "-- A comment, and another layout.\nlocal   record helper\n  end\n\nreturn helper -- edited\n"))
  assert(identity_now() == fresh,
    "an edit to a comment and the layout of a module the compiler requires moved its identity")
  assert(Fs.write(root .. "/internal/build/helper.tl",
    "local record helper\nend\nlocal _ = \"edited\"\nreturn helper\n"))
  assert(identity_now() ~= fresh,
    "an edit to the code of a module the compiler requires did not move its identity")
  CodeHash.lexed_by = lexed_by
end

--- The writer identity is every module [`internal.build.writer`] reaches, the
--- standard library's included, but what a root requires that
--- [`identity.writer_modules`] leaves out: an edit to a module it requires
--- moves it, and an edit to internal.build.importer, which internal.build.writer requires
--- for a type alone, or to a module only the importer requires, does
--- not. It is what a projection is signed with ([`internal.build.writer`]), so a
--- tool whose writer stands writes what the tree's own would.
local function test_writer_identity_follows_the_writer_closure()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-writer-identity-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/internal/build/schema.tl",
    "local record schema\nend\nreturn schema\n"))
  assert(Fs.write(root .. "/internal/build/helper.tl",
    "local record helper\nend\nreturn helper\n"))
  assert(Fs.write(root .. "/cosmic/codec.tl",
    "local record codec\nend\nreturn codec\n"))
  assert(Fs.write(root .. "/internal/build/work.tl",
    "local record work\nend\nreturn work\n"))
  assert(Fs.write(root .. "/internal/build/identity.tl",
    "local record identity\nend\nreturn identity\n"))
  assert(Fs.write(root .. "/internal/build/writer.tl",
    "local work = require(\"internal.build.work\")\n" ..
      "local schema = require(\"internal.build.schema\")\n" ..
      "local importer = require(\"internal.build.importer\")\n" ..
      "local codec = require(\"cosmic.codec\")\nlocal record writer\nend\n" ..
      "writer.work = work\nwriter.schema = schema\nwriter.importer = importer\nwriter.codec = codec\n" ..
      "return writer\n"))
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local helper = require(\"internal.build.helper\")\nlocal record importer\nend\n" ..
      "importer.helper = helper\nreturn importer\n"))
  local function writer_identity(): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = assert(identity.record_identities(handle.db))
    work.close(handle)
    return found.writer
  end
  local fresh = writer_identity()
  assert(writer_identity() == fresh, "a second open of the same tree moved the writer identity")
  assert(Fs.write(root .. "/internal/build/work.tl",
    "local _ = \"edited\"\nlocal record work\nend\nreturn work\n"))
  assert(writer_identity() == fresh, "an edit to staging moved the writer identity")
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local helper = require(\"internal.build.helper\")\nlocal _ = \"edited\"\nlocal record importer\nend\n" ..
      "importer.helper = helper\nreturn importer\n"))
  assert(writer_identity() == fresh, "an edit to internal.build.importer moved the writer identity")
  assert(Fs.write(root .. "/internal/build/helper.tl",
    "local _ = \"edited\"\nlocal record helper\nend\nreturn helper\n"))
  assert(writer_identity() == fresh,
    "an edit to a module only internal.build.importer requires moved the writer identity")
  assert(Fs.write(root .. "/internal/build/schema.tl",
    "local _ = \"edited\"\nlocal record schema\nend\nreturn schema\n"))
  local after_build = writer_identity()
  assert(after_build ~= fresh,
    "an edit to a module the writer requires did not move its identity")
  assert(Fs.write(root .. "/cosmic/codec.tl",
    "local _ = \"edited\"\nlocal record codec\nend\nreturn codec\n"))
  assert(writer_identity() ~= after_build,
    "an edit to a standard library module the writer requires did not move its identity")
  local before_definition = writer_identity()
  assert(Fs.write(root .. "/internal/build/identity.tl",
    "local _ = \"edited\"\nlocal record identity\nend\nreturn identity\n"))
  assert(writer_identity() ~= before_definition,
    "an edit to the fingerprint and identity definitions did not move the writer identity")

  assert(Fs.write(root .. "/internal/build/schema.tl",
    "local work = require(\"internal.build.work\")\nlocal record schema\nend\n" ..
      "schema.work = work\nreturn schema\n"))
  local through_schema = writer_identity()
  assert(Fs.write(root .. "/internal/build/work.tl",
    "local _ = \"edited again\"\nlocal record work\nend\nreturn work\n"))
  assert(writer_identity() ~= through_schema,
    "the writer's root exclusion also excluded a dependency reached through its schema")

end

--- A lexer's key is of the image hash and the internal.build.code_text bytecode both, and there is none where either is
--- missing (CodeHash.lexed_by is then nil), so no cached code hash is taken under a key that names no lexer.
local function test_the_lexer_key_is_nil_without_the_image_hash_or_the_code_text()
  assert(CodeHash.lexer_key(nil, "bytecode") == nil)
  assert(CodeHash.lexer_key("image", nil) == nil)
  assert(CodeHash.lexer_key(nil, nil) == nil)
  local key = assert(CodeHash.lexer_key("image", "bytecode"))
  assert(key:sub(1, 6) == "image " and key ~= CodeHash.lexer_key("image", "other bytecode") and
      key ~= CodeHash.lexer_key("other image", "bytecode"), key)
end

--- The stamping code's identity is internal.build.stamps and every module it reaches, each by its code text: an edit to a
--- comment or the layout of one leaves it, so a tool rebuilt across one stamps its database itself, and an edit to
--- the code of one, or to a module nothing of it reaches, moves it or leaves it as it should.
local function test_stamper_identity_follows_the_stamping_code_by_its_code_text()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-stamper-identity-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/cosmic/codec.tl", "local record codec\nend\nreturn codec\n"))
  assert(Fs.write(root .. "/internal/build/other.tl", "local record other\nend\nreturn other\n"))
  assert(Fs.write(root .. "/internal/build/stamps.tl",
    "local codec = require(\"cosmic.codec\")\nlocal record stamps\nend\nstamps.codec = codec\nreturn stamps\n"))
  local function stamper_identity(): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = assert(identity.record_identities(handle.db))
    work.close(handle)
    return found.stamper
  end
  local fresh = stamper_identity()
  assert(stamper_identity() == fresh, "a second open of the same tree moved the stamping code's identity")
  assert(Fs.write(root .. "/internal/build/other.tl", "local _ = \"edited\"\nlocal record other\nend\nreturn other\n"))
  assert(stamper_identity() == fresh, "an edit to a module internal.build.stamps does not reach moved its identity")
  assert(Fs.write(root .. "/cosmic/codec.tl", "-- A comment, and another layout.\nlocal   record codec\n  end\n\nreturn codec\n"))
  assert(stamper_identity() == fresh, "an edit to a comment of a module internal.build.stamps reaches moved its identity")
  assert(Fs.write(root .. "/cosmic/codec.tl", "local _ = \"edited\"\nlocal record codec\nend\nreturn codec\n"))
  assert(stamper_identity() ~= fresh, "an edit to the code of a module internal.build.stamps reaches did not move its identity")
end

--- The links' code identity is internal.build.link_index and every module it reaches, each by its code text: an edit to a
--- comment of one leaves it, an edit to the code of one moves it, and an edit to the rest of the writer (internal.build.writer,
--- which requires internal.build.link_index) leaves it while it moves the writer's, so a tool that writes its database again
--- after such an edit resolves no link again.
local function test_linker_identity_follows_the_link_code_and_not_the_rest_of_the_writer()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-linker-identity-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/cosmic/codec.tl", "local record codec\nend\nreturn codec\n"))
  assert(Fs.write(root .. "/internal/build/link_index.tl",
    "local codec = require(\"cosmic.codec\")\nlocal record link_index\nend\nlink_index.codec = codec\nreturn link_index\n"))
  assert(Fs.write(root .. "/internal/build/writer.tl",
    "local link_index = require(\"internal.build.link_index\")\nlocal record writer\nend\nwriter.link_index = link_index\n" ..
      "return writer\n"))
  local function identities(): identity.Identities
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local found = assert(identity.record_identities(handle.db))
    work.close(handle)
    return found
  end
  local fresh = identities()
  assert(identities().linker == fresh.linker, "a second open of the same tree moved the links' code identity")
  assert(Fs.write(root .. "/internal/build/writer.tl",
    "local link_index = require(\"internal.build.link_index\")\nlocal record writer\nend\nwriter.link_index = link_index\n" ..
      "writer.edited = true\nreturn writer\n"))
  local writer_edited = identities()
  assert(writer_edited.writer ~= fresh.writer, "an edit to internal.build.writer did not move the writer's identity")
  assert(writer_edited.linker == fresh.linker, "an edit to internal.build.writer moved the links' code identity")
  assert(Fs.write(root .. "/cosmic/codec.tl", "-- A comment, and another layout.\nlocal   record codec\n  end\n\nreturn codec\n"))
  assert(identities().linker == fresh.linker, "an edit to a comment of a module internal.build.link_index reaches moved it")
  assert(Fs.write(root .. "/cosmic/codec.tl", "local _ = \"edited\"\nlocal record codec\nend\nreturn codec\n"))
  assert(identities().linker ~= fresh.linker, "an edit to the code of a module internal.build.link_index reaches did not move it")
end

--- The links' code identity holds the core's own C but for the files no link runs (`projection_core`): a C-only edit to
--- one of those moves the image hash, so the tool boots, but resolves no link again; an edit to the C a link runs moves
--- both. The code that finds links ([`identity.links_code`]), which a boot names its found links by, is the Teal
--- `require` reaches from internal.build.link_files by code text: no core C moves it.
local function test_linker_identity_keeps_core_c_no_link_runs()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-linker-core-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/core/bigint.c", "int bigint;\n"))
  assert(Fs.write(root .. "/core/regex.c", "int regex;\n"))
  assert(Fs.write(root .. "/internal/build/link_index.tl", "local record link_index\nend\nreturn link_index\n"))
  assert(Fs.write(root .. "/internal/build/c_tokens.tl", "local record c_tokens\nend\nreturn c_tokens\n"))
  assert(Fs.write(root .. "/internal/build/link_files.tl",
    "local c_tokens = require(\"internal.build.c_tokens\")\nlocal record link_files\nend\n" ..
      "link_files.c_tokens = c_tokens\nreturn link_files\n"))
  local function hashes(): {string}
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    local fingerprint = assert(identity.record_fingerprint(handle.db, handle.root))
    local found = assert(identity.record_identities(handle.db))
    local finding = assert(identity.links_code(handle.db))
    work.close(handle)
    return { fingerprint.image, found.linker, finding }
  end
  local fresh = hashes()
  -- As a tool names the code by what it carries ([`internal.build.work`]'s `links_finder`), so a boot's rows stand for it.
  local carried = assert(CodeHash.identity({ names = { "internal.build.c_tokens", "internal.build.link_files" },
    hash = CodeHash.of(function(name: string): string?, string
      local path = name:gsub("%.", "/")
      local source = assert(Fs.read(root .. "/" .. path .. ".tl"))
      return source, ""
    end) }))
  assert(fresh[3] == carried, "a boot names the code that finds links otherwise than a tool that carries it")
  -- Staged and not parsed, as a boot finds links: an edit to link_files moves the name, and one to what it requires
  -- moves it again.
  local function staged_only(): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    local found = assert(identity.links_code(handle.db))
    work.close(handle)
    return found
  end
  assert(Fs.write(root .. "/internal/build/link_files.tl",
    "local c_tokens = require(\"internal.build.c_tokens\")\nlocal record link_files\nend\n" ..
      "link_files.c_tokens = c_tokens\nlink_files.x = 1\nreturn link_files\n"))
  local unparsed = staged_only()
  assert(unparsed ~= fresh[3], "an edit to internal.build.link_files before any parse kept the name")
  assert(Fs.write(root .. "/internal/build/c_tokens.tl", "local record c_tokens\nend\nc_tokens.y = 2\nreturn c_tokens\n"))
  assert(staged_only() ~= unparsed, "an edit to internal.build.c_tokens before any parse kept the name")
  assert(Fs.write(root .. "/internal/build/c_tokens.tl", "local record c_tokens\nend\nreturn c_tokens\n"))
  assert(Fs.write(root .. "/internal/build/link_files.tl",
    "local c_tokens = require(\"internal.build.c_tokens\")\nlocal record link_files\nend\n" ..
      "link_files.c_tokens = c_tokens\nreturn link_files\n"))
  assert(staged_only() == fresh[3], "the tree as it was parsed names the code as it did")
  assert(Fs.write(root .. "/core/bigint.c", "int bigint; /* edited */\n"))
  local bigint = hashes()
  assert(bigint[1] ~= fresh[1], "an edit to core/bigint.c did not move the image hash")
  assert(bigint[2] == fresh[2], "an edit to core/bigint.c, which no link runs, moved the links' code identity")
  assert(bigint[3] == fresh[3], "an edit to core/bigint.c moved the code that finds links")
  assert(Fs.write(root .. "/core/regex.c", "int regex; /* edited */\n"))
  local regex = hashes()
  assert(regex[1] ~= bigint[1], "an edit to core/regex.c did not move the image hash")
  assert(regex[2] ~= bigint[2], "an edit to core/regex.c, which a link runs, did not move the links' code identity")
  assert(regex[3] == bigint[3], "an edit to core/regex.c moved the code that finds links, which is Teal alone")
  -- A file that no list names counts, and a parser's header goes by its parser's name.
  assert(Fs.write(root .. "/core/unheard_of.h", "int unheard_of;\n"))
  local unheard = hashes()
  assert(unheard[2] ~= regex[2], "a new core file did not move the links' code identity")
  assert(Fs.write(root .. "/core/xml_wuffs.h", "int xml;\n"))
  assert(hashes()[2] == unheard[2], "core/xml_wuffs.h, which no link runs, moved the links' code identity")
  assert(Fs.write(root .. "/internal/build/c_tokens.tl", "-- A comment.\nlocal record c_tokens\nend\nreturn c_tokens\n"))
  assert(hashes()[3] == regex[3], "an edit to a comment of internal.build.c_tokens moved the code that finds links")
  assert(Fs.write(root .. "/internal/build/c_tokens.tl", "local record c_tokens\nend\nc_tokens.x = 1\nreturn c_tokens\n"))
  assert(hashes()[3] ~= regex[3], "an edit to the code of internal.build.c_tokens, which link_files requires, did not move it")
end

--- A write of new code hashes drops the rows of a source no input holds any longer: an edit leaves its old source's
--- row behind otherwise, and a long-lived checkout's working database would keep one for every edit.
local function test_code_hashes_drop_the_rows_of_sources_no_longer_staged()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-code-hashes-prune-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/internal/build/stamps.tl", "local record stamps\nend\nreturn stamps\n"))
  local lexed_by = CodeHash.lexed_by
  CodeHash.lexed_by = function(): string? return "a test's lexer" end
  local function stale_rows(): integer
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(importer.derive(handle))
    assert(identity.record_identities(handle.db))
    local rows = assert(handle.db:rows("SELECT count(*) FROM lexed_code WHERE source_hash NOT LIKE 'seed %' " ..
        "AND source_hash NOT IN (SELECT source_hash FROM inputs)"))
    work.close(handle)
    return Array.at(rows, 1):integer(1)
  end
  assert(stale_rows() == 0, "a first build kept a code hash of no staged source")
  for i = 1, 3 do
    assert(Fs.write(root .. "/internal/build/stamps.tl",
      "local _ = \"edit " .. tostring(i) .. "\"\nlocal record stamps\nend\nreturn stamps\n"))
    local left = stale_rows()
    assert(left == 0, "edit " .. tostring(i) .. " left " .. tostring(left) .. " code hashes of sources gone")
  end
  CodeHash.lexed_by = lexed_by
end

--- A fingerprint takes each seed file by its code text, kept in `lexed_code` by the hash of its bytes: a second
--- fingerprint of the same tree lexes no seed file, taking each hash from there (one set wrong moves the image
--- fingerprint), and with them gone lexes each again, alike.
local function test_a_second_fingerprint_takes_the_seed_files_code_hashes_from_the_cache(tmp: string)
  for _, dir in ipairs({ "internal/build", "core", "lang" }) do
    assert(Fs.mkdirs(tmp .. "/" .. dir))
  end
  assert(Fs.write(tmp .. "/internal/build/seed.txt", "lang/seeded.tl\n"))
  assert(Fs.write(tmp .. "/lang/seeded.tl", "local seeded = 1\nreturn seeded\n"))
  local lexed_by = CodeHash.lexed_by
  CodeHash.lexed_by = function(): string? return "a test's lexer" end
  local function image(change?: string): string
    local handle = assert(work.open(tmp))
    assert(work.stage(handle, { own = true }))
    if change ~= nil then assert(handle.db:exec(change)) end
    local found = assert(identity.record_fingerprint(handle.db, tmp))
    work.close(handle)
    return found.image
  end
  local first = image()
  assert(image() == first, "a second fingerprint of the same tree moved the image fingerprint")
  assert(image("UPDATE lexed_code SET code_hash = 'wrong' WHERE source_hash LIKE 'seed %'") ~= first,
    "the second fingerprint lexed a seed file whose code hash was kept")
  assert(image("DELETE FROM lexed_code WHERE source_hash LIKE 'seed %'") == first,
    "lexing the seed files again moved the image fingerprint")
  CodeHash.lexed_by = lexed_by
end

--- The Lua a module compiles to keeps the line numbers of the Teal it
--- came from: an uncaught error names a Lua line, and the runtime
--- reads that line straight out of the Teal source, so the two must
--- agree on every line a declaration sits on -- however a doc comment
--- or a wrapped signature moved things above it.
local function test_generated_lua_keeps_teal_line_numbers()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-lines-"))
  assert(Fs.mkdirs(root))
  local source = table.concat({
    "--- A module whose lines are known.",
    "---",
    "--- Three lines of comment, then a blank.",
    "",
    "local record lines",
    "end",
    "",
    "--- Adds, on line eight.",
    "function lines.add(a: integer,",
    "                   b: integer): integer",
    "  return a + b",
    "end",
    "",
    "function lines.fail(): boolean, string",
    "  return false, \"line fifteen fails\"",
    "end",
    "",
    "return lines",
  }, "\n") .. "\n"
  assert(Fs.write(root .. "/lines.tl", source))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result = compiled_clean(handle)
  local lua: string? = nil
  for _, m in ipairs(result.modules) do
    if m.path == "lines" then
      lua = m.lua
    end
  end
  work.close(handle)
  assert(lua ~= nil, "lines did not compile")
  local generated: mut {string} = {}
  for line in String.lines(lua) do
    generated[#generated + 1] = line
  end
  assert(support.nth(generated, 9):find("function lines.add", 1, true), "line 9: " .. support.nth(generated, 9))
  assert(support.nth(generated, 11):find("return a + b", 1, true), "line 11: " .. support.nth(generated, 11))
  assert(support.nth(generated, 15):find("line fifteen fails", 1, true), "line 15: " .. support.nth(generated, 15))
end

--- What a parse derived -- docs, requires, tests, the catalog -- is
--- keyed by the source it came from and found again while that source
--- stands. It is right only while the code that derived it stands too:
--- when the analyzer's identity moves, every derived row is forgotten
--- and every source is seen again, so an extractor that learns to see
--- something new sees it in old sources as well. The analyzer is the
--- code that ran, not the tree: a tool edited anywhere else keeps what
--- was derived.
local function test_a_changed_analyzer_forgets_what_it_derived()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-analyzer-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/cosmic/thing.tl",
    "--- A thing.\nlocal record Thing\nend\nreturn Thing\n"))
  local function derived_with(boot_hash: string, plant: boolean, analyzer?: string): integer
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(handle.db:run(
      "INSERT OR REPLACE INTO meta (key, value) VALUES ('boot_hash', ?1)",
      { { text = boot_hash } }))
    if analyzer ~= nil then
      assert(handle.db:run(
        "INSERT OR REPLACE INTO meta (key, value) VALUES ('analyzer', ?1)",
        { { text = analyzer } }))
    end
    if plant then
      -- Under the real source's hash, so only the analyzer sweep, and
      -- not the ordinary collection of rows no input refers to, can
      -- remove it.
      assert(handle.db:run(
        "INSERT OR REPLACE INTO docs (source_hash, ordinal, symbol, source_symbol, " ..
          "exported, kind, signature, text, line) SELECT source_hash, 99, " ..
          "'Planted', 'Planted', 0, 'record', '', '', 1 " ..
          "FROM inputs WHERE path = 'cosmic.thing'"))
    end
    assert(importer.derive(handle))
    local rows = assert(handle.db:rows(
      "SELECT count(*) FROM docs WHERE symbol = 'Planted'"))
    work.close(handle)
    return support.nth(rows, 1):integer(1)
  end
  assert(derived_with("tool-one", false) == 0)
  -- The same analyzer: a planted row survives, as any derived row does.
  assert(derived_with("tool-one", true) == 1, "the same analyzer forgot its rows")
  -- The tool changed, but not the code that analyzes: nothing is re-derived.
  assert(derived_with("tool-two", true) == 1, "an edit outside the analyzer forgot its rows")
  -- Derived by another analyzer: a stale tool rebuilding itself derives
  -- with its own, older code, and its rows are not this binary's.
  assert(derived_with("tool-two", true, "an older analyzer") == 0,
    "rows another analyzer derived were kept")
end

--- Where a source declares its types and members (`places`) is a parse's row like the rest: written for the source's
--- hash, gone with the hash when the file is edited, and forgotten when the analyzer that derived it is not this one.
local function test_places_follow_the_source_they_were_read_from()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-places-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/cosmic/thing.tl", "local record Thing\n  n: integer\nend\nreturn Thing\n"))
  --- The places of `cosmic.thing` after a derive of the staged tree, as `symbol line:column`, one a line, by the analyzer
  --- the database is told derived its rows.
  local function derived(analyzer?: string, plant?: boolean): string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    assert(handle.db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('boot_hash', 'tool-one')"))
    if analyzer ~= nil then
      assert(handle.db:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('analyzer', ?1)",
        { { text = analyzer } }))
    end
    if plant == true then
      -- Under the real source's hash, so only the analyzer sweep can remove it.
      assert(handle.db:run("INSERT OR REPLACE INTO places (source_hash, ordinal, symbol, kind, line, column, " ..
          "length, plain) SELECT source_hash, 99, 'Planted', 'type', 1, 1, 1, 0 FROM inputs WHERE path = 'cosmic.thing'"))
    end
    assert(importer.derive(handle))
    local rows = assert(handle.db:rows("SELECT symbol || ' ' || line || ':' || column FROM places " ..
        "WHERE source_hash IN (SELECT source_hash FROM inputs WHERE path = 'cosmic.thing') ORDER BY ordinal"))
    local every = assert(handle.db:rows("SELECT count(*) FROM places"))
    local out: mut {string} = {}
    for _, row in ipairs(rows) do
      out[#out + 1] = row:text(1)
    end
    work.close(handle)
    return table.concat(out, ";") .. "|" .. tostring(support.nth(every, 1):integer(1))
  end
  assert(derived() == "Thing 1:14;Thing.n 2:3|2", derived())
  -- Edited: the rows of the text before it are pruned, the rows of the text now are written.
  assert(Fs.write(root .. "/cosmic/thing.tl", "\nlocal record Thing\n  n: integer\n  m: integer\nend\nreturn Thing\n"))
  local edited = derived()
  assert(edited == "Thing 2:14;Thing.n 3:3;Thing.m 4:3|3", edited)
  -- The same analyzer keeps a row planted under the source's hash; another analyzer's rows are forgotten, and the source
  -- is read again.
  local planted = derived(nil, true)
  assert(planted == "Thing 2:14;Thing.n 3:3;Thing.m 4:3;Planted 1:1|4", planted)
  local again = derived("an older analyzer", true)
  assert(again == edited, again)
end

--- `ci/` is part of cosmic's own tree: staging it records its modules, but not a stale `ci/o`, a build directory from when
--- ci/ was a tree of its own, and deriving inputs from what was staged yields its modules too.
local function test_own_tree_staging_reads_ci_but_not_a_stale_build_directory()
  local root = assert(Fs.mkdtemp("cosmic-importer-test-skip-ci-"))
  for _, dir in ipairs({ "internal/build", "core", "cosmic", "cmd/cosmic", "lang",
      "patch/lua", "vendor/lua", "bin",
      "ci", "ci/o" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  assert(Fs.write(root .. "/vendor/lua/PIN", "version 1"))
  assert(Fs.write(root .. "/internal/build/importer.tl",
    "local record importer\nend\nreturn importer\n"))
  assert(Fs.write(root .. "/ci/probe_test.tl",
    "local function test_probe()\n  assert(true)\nend\n"))
  assert(Fs.write(root .. "/ci/o/stale.tl", "return 1\n"))

  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local staged = assert(handle.db:rows(
    "SELECT path FROM files WHERE path GLOB 'ci/*' ORDER BY path"))
  assert(#staged == 1 and assert(staged[1]):text(1) == "ci/probe_test.tl", "staging did not record ci/ alone: " ..
      tostring(#staged))

  assert(importer.derive(handle))
  local inputs = assert(handle.db:rows(
    "SELECT file FROM inputs WHERE file GLOB 'ci/*'"))
  assert(#inputs == 1, "derived inputs did not include the module under ci/: " .. tostring(#inputs))
  work.close(handle)
end

--- A module `name` whose function `f` holds a finding of its own (a default for a value that is never nil), after the
--- lines `head`, and hands on to `calls`.
local function defaulting(name: string, head: string, calls: string): string
  return head .. "local record " .. name .. "\nend\nfunction " .. name .. ".f(n: integer): integer\n  local x = n or 4\n" ..
    "  return " .. calls .. "\nend\nreturn " .. name .. "\n"
end

--- The refusals of a compile of the project `files`, the modules it built, and how many compiles it kept.
local function refusals_of_project(case: string, files: {string:string}, outcome?: importer.Outcome): importer.Result, integer
  local root = assert(write_fixture(case, files))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result, trouble = importer.compile(handle, "importer-test", nil, nil, nil, nil, outcome)
  local kept = assert(handle.db:rows("SELECT key FROM compiled"))
  work.close(handle)
  return assert(result, trouble), #kept
end

--- One run tells the findings of a module and of the modules that require it: a module that requires a refused one is
--- checked against the declarations of that one, which stand when its errors are in the bodies of its functions. Without the
--- check a chain of three modules with a finding each takes three runs. Nothing of a module checked so is built or kept.
local function test_a_module_that_requires_a_refused_one_is_checked_and_its_findings_told_in_the_same_run()
  local result, kept = refusals_of_project("checked-dependents", {
    ["a.tl"] = defaulting("A", "", "x"),
    ["b.tl"] = defaulting("B", "local A = require(\"a\")\n", "A.f(x)"),
    ["c.tl"] = defaulting("C", "local B = require(\"b\")\n", "B.f(x)"),
    ["d.tl"] = "local A = require(\"a\")\nlocal record D\nend\nfunction D.f(n: integer): integer\n  return A.f(n)\nend\nreturn D\n",
    ["e.tl"] = "local record E\nend\nfunction E.f(n: integer): integer\n  return n\nend\nreturn E\n",
  })
  local refused = table.concat(result.refused, "\n")
  for _, file in ipairs({ "a.tl", "b.tl", "c.tl" }) do
    assert(refused:find(file .. ": the compiler refused it\n" .. file .. ":", 1, true) ~= nil, refused)
  end
  assert(refused:find("d.tl: not compiled: it requires a, which did not build; checked all the same, it has no finding " ..
      "of its own", 1, true) ~= nil, refused)
  assert(#result.refused == 4, refused)
  -- A finding of a module checked so holds of the other's declarations as they are, and says so.
  assert(refused:find("\nb.tl: checked against the declarations of a as they are written, though it did not build: a fix there " ..
      "that changes a declaration may settle a finding here", 1, true) ~= nil and
      refused:find("\nc.tl: checked against the declarations of b as they are written", 1, true) ~= nil and
      refused:find("a.tl: checked against", 1, true) == nil, refused)
  assert(table.concat(assert(result.own_refused), " ") == "a.tl b.tl c.tl", table.concat(assert(result.own_refused), " "))
  -- Each rests on its own refusal and on those of what it requires, so a run that names it shows them all.
  local roots = assert(result.refusal_roots)
  assert(#assert(roots["a.tl"]) == 1 and #assert(roots["b.tl"]) == 2 and #assert(roots["c.tl"]) == 3 and
      #assert(roots["d.tl"]) == 1)
  assert(#result.modules == 1 and assert(result.modules[1]).path == "e" and kept == 1, tostring(kept))
end

--- A caller that builds again once the refused modules are mended has what requires them left unchecked, and is still told
--- every module refused for what it holds that requires none.
local function test_a_compile_for_the_roots_alone_leaves_what_requires_them_unchecked()
  local result, kept = refusals_of_project("roots-only", {
    ["a.tl"] = defaulting("A", "", "x"),
    ["b.tl"] = defaulting("B", "local A = require(\"a\")\n", "A.f(x)"),
    ["c.tl"] = defaulting("C", "", "x"),
    ["e.tl"] = "local record E\nend\nfunction E.f(n: integer): integer\n  return n\nend\nreturn E\n",
  }, { refused = false, roots_only = true })
  local refused = table.concat(result.refused, "\n")
  assert(table.concat(assert(result.own_refused), " ") == "a.tl c.tl", refused)
  assert(refused:find("b.tl: not compiled: it requires a, which did not build", 1, true) ~= nil and
      refused:find("checked", 1, true) == nil, refused)
  assert(#result.modules == 1 and kept == 1, tostring(kept))
end

--- In cosmic's own tree an error a marker holds is one the module builds with: a module whose `return` holds a marked error
--- stands for the modules that require it, as it would with no error there, so one run still tells the findings of a module
--- two steps from the refused one. It guards against reading a held error as a doubt about the module's interface.
local function test_a_marked_error_in_a_return_leaves_a_module_standing_for_its_dependents()
  local root = assert(write_fixture("marked-standing", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    -- A core/ beside internal/build/importer.tl makes the tree cosmic's own ([`internal.build.tree.standing`]), whose markers hold.
    ["core/syscalls.h"] = "/**\n * --- Reads bytes.\n * ---@param fd integer descriptor\n * ---@return string|nil data bytes\n" ..
      " * ---@return string error failure\n * ---@return integer errno number\n */\nCOSMIC_SYSCALL(read, 1);\n",
    ["internal/build/a.tl"] = defaulting("A", "", "x"),
    ["internal/build/m.tl"] = "local A = require(\"internal.build.a\")\nlocal record M\nend\nfunction M.f(n: integer): integer\n" ..
      "  return A.f(n or 4) -- checked: condition_type\nend\nreturn M\n",
    ["internal/build/c.tl"] = defaulting("C", "local M = require(\"internal.build.m\")\n", "M.f(x)"),
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result, trouble = importer.compile(handle, "marked-standing-test")
  work.close(handle)
  local refused = table.concat(assert(result, trouble).refused, "\n")
  assert(refused:find("internal/build/m.tl: not compiled: it requires internal.build.a, which did not build; checked all the same, it has no " ..
      "finding of its own", 1, true) ~= nil, refused)
  assert(refused:find("internal/build/c.tl: 1 error of condition_type in its bodies", 1, true) ~= nil and
      refused:find("\ninternal/build/c.tl: checked against the declarations of internal.build.m as they are written", 1, true) ~= nil, refused)
end

--- A module that does not parse, or whose declarations are in error or in doubt (a `return` that does not fit them is
--- as often mended by declaring another result), says nothing sound of itself to a module that requires it: a check of
--- that module would refuse it for what the other got wrong. It is left out unchecked, with the line that says its
--- findings are yet to show.
local function test_a_module_that_requires_one_whose_declarations_do_not_stand_is_left_unchecked()
  local unsound: {string:string} = {
    ["does not parse"] = "local record A\nend\nfunction A.f(n: integer): integer\n  return n +\nend\nreturn A\n",
    ["a signature of an unknown type"] = "local record A\nend\nfunction A.f(n: Nosuch): integer\n  return 1\nend\nreturn A\n",
    ["a field of an unknown type"] = "local record A\n  f: function(n: integer): Nosuch\nend\nreturn A\n",
    ["a return that does not fit its declaration"] = "local record A\nend\nfunction A.f(n: integer): integer\n" ..
      "  if n > 0 then\n    return nil\n  end\n  return n\nend\nreturn A\n",
    ["no declaration of what it returns"] = "local a = { f = function(n: integer): integer\n  return n\nend }\nreturn a\n",
  }
  for what, source in pairs(unsound) do
    local result, _ = refusals_of_project("unchecked-dependents", {
      ["a.tl"] = source,
      ["b.tl"] = defaulting("B", "local A = require(\"a\")\n", "A.f(x)"),
    })
    local refused = table.concat(result.refused, "\n")
    assert(refused:find("a.tl:", 1, true) ~= nil, what .. ": " .. refused)
    assert(result.refused[#result.refused] == "b.tl: not compiled: it requires a, which did not build", what .. ": " .. refused)
    assert(#result.modules == 0, what)
  end
end

--- A module that counts in a `global`, which a program may not declare, and returns `returns` from its function.
local function counting(returns: string): string
  return "global count: integer = 0\nlocal record T\nend\nfunction T.next(): integer\n  count = count + 1\n  return " ..
    returns .. "\nend\nreturn T\n"
end

--- A `global` in a program is the parser's refusal, which stops the file before the checker reads it, so its other findings
--- would wait for a second run. Its fix is the word `local` in its place: the checker reads the text with the fix made and
--- its findings are told under the parser's, each `global` of the file among them.
local function test_a_file_refused_for_a_global_is_told_what_the_checker_says_once_it_is_local()
  local result, kept = refusals_of_project("repaired-global", {
    ["t.tl"] = "global other = 1\n" .. counting("nosuch"),
    ["fine.tl"] = counting("count"):gsub("^global", "local"),
  })
  local refused = table.concat(result.refused, "\n")
  assert(#result.refused == 1 and #result.modules == 1 and kept == 1, refused)
  local first = refused:find("t.tl:1:1: `global` declares a global", 1, true)
  local second = refused:find("\nt.tl:2:1: `global` declares a global", 1, true)
  local heading = refused:find("\nt.tl: with each fix above written in, the checker refuses this too\n", 1, true)
  local found = refused:find("\nt.tl:7:10: `nosuch` is not declared (unknown_variable)", 1, true)
  assert(first == 1 and second ~= nil and heading ~= nil and found ~= nil and second < heading and heading < found, refused)
  assert(refused:find("the compiler refused it", 1, true) == nil, refused)
end

--- So is a file whose every syntax error has a fix that moves no token, at the lines and columns of the file as written; one
--- with an error that has none is told each of its syntax errors, and nothing the checker would say.
local function test_a_file_of_respellings_is_told_what_the_checker_says_once_they_are_fixed()
  local respelt = "local record T\n  name: string | nil\nend\nfunction T.f(a: integer): integer\n  local t = { a; 2 }\n" ..
    "  if a != 1 then return #t end return nosuch\nend\nreturn T\n"
  local result, _ = refusals_of_project("repaired-respellings", { ["t.tl"] = respelt })
  local refused = table.concat(result.refused, "\n")
  local at = 1
  for _, line in ipairs({ "t.tl:2:18: ", "\nt.tl:5:16: ", "\nt.tl:6:8: ", "\nt.tl: with each fix above written in, the checker refuses this too\n",
      "t.tl:6:39: `nosuch` is not declared (unknown_variable)" }) do
    local from, to = refused:find(line, at, true)
    assert(from ~= nil and to ~= nil, line .. " is not told in its place: " .. refused)
    at = to + 1
  end
  assert(#result.refused == 1, refused)
  local broken, _ = refusals_of_project("unrepaired-respellings", { ["t.tl"] = respelt .. "local x = = 1\nlocal y = = 2\n" })
  local said = table.concat(broken.refused, "\n")
  assert(#broken.refused == 1 and said:find("t.tl:2:18: ", 1, true) == 1 and said:find("\nt.tl:9:", 1, true) ~= nil and
      said:find("\nt.tl:10:", 1, true) ~= nil and said:find("nosuch", 1, true) == nil, said)
end

--- A run that names a file stops at the first that does not parse, and says so too: where each module it requires
--- parses, with all that one reaches, and its declarations stand.
local function test_a_run_that_names_a_file_with_a_global_is_told_what_the_checker_says_of_it()
  local function refused(files: {string:string}): string
    local root = assert(write_fixture("repaired-global-named", files))
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local outcome: importer.Outcome = { refused = false }
    local result, trouble = importer.compile_for(handle, "importer-test", "main", nil, outcome)
    work.close(handle)
    assert(result == nil and outcome.refused, "the run is refused")
    return trouble
  end
  local main = "local T = require(\"t\")\nlocal n: integer = T.next()\nreturn n\n"
  local heading = "\nt.tl: with each fix above written in, the checker refuses this too\n"
  local finding = heading .. "t.tl:7:10: `nosuch` is not declared (unknown_variable)"
  local sound = "local record A\nend\nfunction A.f(n: integer): integer\n  return n\nend\nreturn A\n"
  -- Required twice, and checked once.
  local using = "local A = require(\"a\") local type _B = require(\"a\") " .. counting("A.f(nosuch)")
  local plain = refused({ ["main.tl"] = main, ["t.tl"] = "local _ = 1\n" .. counting("nosuch") })
  assert(plain:find("t.tl:2:1: `global` declares a global", 1, true) == 1 and plain:find(finding, 1, true) ~= nil, plain)
  local with = refused({ ["main.tl"] = main, ["a.tl"] = sound, ["t.tl"] = using })
  assert(with:find(heading, 1, true) ~= nil and with:find("`nosuch` is not declared", 1, true) ~= nil, with)
  local unsound: {string:{string:string}} = {
    ["its declarations do not stand"] = { ["a.tl"] = (sound:gsub("n: integer", "n: Nosuch")) },
    -- What does not parse in these two sorts after `t.tl` by the hash of its text, the order such sources come in.
    ["it does not parse"] = { ["a.tl"] = sound .. "local x = = 3\n" },
    ["one it requires does not parse"] = { ["a.tl"] = "local _ = require(\"b\")\n" .. sound, ["b.tl"] = "local x = = 10\n" },
  }
  for what, files in pairs(unsound) do
    local all: mut {string:string} = { ["main.tl"] = main, ["t.tl"] = using }
    for file, source in pairs(files) do
      all[file] = source
    end
    local said = refused(all)
    assert(said:find("t.tl:", 1, true) == 1 and said:find("with each fix above", 1, true) == nil, what .. ": " .. said)
  end
end

--- Only a text whose every error is a `global` is read so: after any other error of the parser the tree is no whole
--- program, and a module that requires one whose declarations do not stand would be told of that one's faults. Each keeps
--- the parser's line alone. A file that the checker refuses for nothing more says nothing more.
local function test_a_file_with_a_global_is_not_checked_where_that_is_not_sound()
  local alone: {string:{string:string}} = {
    ["another error of the parser"] = { ["t.tl"] = counting("nosuch") .. "local x = = 1\n" },
    ["a require of a module whose declarations do not stand"] = {
      ["t.tl"] = "local A = require(\"a\")\n" .. counting("A.f(nosuch)"),
      ["a.tl"] = "local record A\nend\nfunction A.f(n: Nosuch): integer\n  return 1\nend\nreturn A\n",
    },
    ["no finding of the checker"] = { ["t.tl"] = counting("count") },
  }
  for what, files in pairs(alone) do
    local result, _ = refusals_of_project("unrepaired-global", files)
    local refused = table.concat(result.refused, "\n")
    assert(refused:find("t.tl:%d:1: `global` declares a global") ~= nil, what .. ": " .. refused)
    assert(refused:find("with each fix above", 1, true) == nil and refused:find("nosuch", 1, true) == nil,
      what .. ": " .. refused)
  end
end

--- [`internal.build.syntax_contracts`] holds a module's exports to rule 10 as it compiles,
--- so an exported function returning a tuple never does.
local function test_compile_rejects_an_exported_tuple()
  local root = assert(write_fixture("api-contract", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    -- A core/ beside internal/build/importer.tl makes the tree cosmic's own
    -- ([`internal.build.tree.standing`]), whose modules the contracts hold.
    ["core/syscalls.h"] = table.concat({
      "/**",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
    }, "\n") .. "\n",
    ["cosmic/bad.tl"] = table.concat({
      "local record Bad end",
      "function Bad.split(): string, string",
      "  return 'a', 'b'",
      "end",
      "return Bad",
    }, "\n") .. "\n",
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result, trouble = importer.compile(handle, "api-contract-test")
  work.close(handle)
  assert(result ~= nil, trouble)
  local refused = table.concat(result.refused, "\n")
  assert(refused:find("Bad.split: an exported function answers one result", 1, true), refused)
end

--- The error-slot discipline ([`internal.build.syntax_contracts`]) is checked beside the
--- checker as cosmic's own modules compile: a dropped reason refuses
--- the module, whatever the compiled cache holds.
local function test_compile_rejects_a_dropped_error_slot()
  local root = assert(write_fixture("error-slot", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["core/syscalls.h"] = table.concat({
      "/**",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
    }, "\n") .. "\n",
    ["cosmic/dropped.tl"] = table.concat({
      "local record Dropped end",
      "local function get(): integer?, string return nil, 'none' end",
      "function Dropped.value(): integer",
      "  return get() or 0",
      "end",
      "return Dropped",
    }, "\n") .. "\n",
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result, trouble = importer.compile(handle, "error-slot-test")
  work.close(handle)
  assert(result ~= nil, trouble)
  local refused = table.concat(result.refused, "\n")
  assert(refused:find("cosmic/dropped.tl:4:10: get: its error slot is dropped (failure_dropped)", 1, true), refused)
end

--- [`cosmic.sys`]'s documentation points into the header it is generated
--- from, not into the generated source: each row's line is its
--- declaration's own line in core/syscalls.h, through the build and
--- into the shipped database, along with the worked examples that pair
--- with it though it is only a declaration.
local function test_generated_syscall_docs_carry_header_lines()
  local root = assert(write_fixture("syscall-lines", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["core/syscalls.h"] = table.concat({
      "/*",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
      "",
      "/*",
      " * ---@class Constants",
      " * ---@field O_RDONLY integer open for reading",
      " */",
      "COSMIC_CONSTANT(O_RDONLY)",
    }, "\n") .. "\n",
    ["cosmic/sys_example.tl"] = table.concat({
      'local syscalls = require("cosmic.sys")',
      "local record Example",
      "end",
      "function Example.read()",
      "  local _, _ = syscalls.read(0)",
      "end",
      "return Example",
    }, "\n") .. "\n",
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result = assert(importer.compile(handle, "syscall-lines-test"))
  assert(writer.write_result(handle, root .. "/out.db", result))
  work.close(handle)

  local out = assert(Sqlite.open(root .. "/out.db"))
  local rows = assert(out:rows(
    "SELECT symbol, file, line, text FROM docs WHERE module = 'cosmic.sys' " ..
      "AND symbol IN ('read', 'O_RDONLY') ORDER BY symbol"))
  local examples = assert(out:rows(
    "SELECT name FROM examples WHERE module = 'cosmic.sys'"))
  assert(out:close())
  assert(#examples == 1 and examples[1]:text(1) == "read", tostring(#examples))
  assert(#rows == 2, tostring(#rows))
  assert(support.nth(rows, 1):text(1) == "O_RDONLY" and support.nth(rows, 1):text(2) == "core/syscalls.h" and
      support.nth(rows, 1):integer(3) == 12, table.concat(support.nth(rows, 1):as_texts(), " "))
  assert(support.nth(rows, 2):text(1) == "read" and support.nth(rows, 2):integer(3) == 8, table.concat(support.nth(rows, 2):as_texts(), " "))
  assert(support.nth(rows, 2):text(4):find("Reads bytes.", 1, true) == 1, support.nth(rows, 2):text(4))
end

--- The file of the tree's module `name`, as the build finds it: nil
--- where the tree has none.
local function tree_file_of(name: string): string?
  local base = name:gsub("%.", "/")
  for _, candidate in ipairs({ base .. ".tl", base .. "/init.tl", base .. ".d.tl" }) do
    if assert(Fs.status(candidate)).exists then return candidate end
  end
  return nil
end

--- A tree laid out as cosmic's own is, as far as the compile identity
--- reaches: internal.build.importer requiring each root and the modules it runs
--- for the rest of the build, which reach internal/build/zig.tl as the real
--- ones do, beside the pins and patches.
local function identity_fixture(case: string): string
  local files: {string:string} = {
    ["vendor/lua/PIN"] = "version 1",
    ["patch/lua/01.txt"] = "a record",
    ["cosmic/fs.tl"] = module_requiring({}),
    ["cosmic/removed.tl"] = module_requiring({}),
    ["internal/build/importer.tl"] = module_requiring({ "internal.build.analysis_schema", "internal.build.plans", "internal.build.withheld", "internal.build.tree",
      "internal.build.work", "internal.cosmic.symbols", "internal.build.caches" }),
    ["internal/build/plans.tl"] = module_requiring({ "internal.build.withheld", "internal.build.bind" }),
    ["internal/build/derivation.tl"] = module_requiring({ "internal.build.analysis_schema", "internal.build.cache_names", "internal.build.bind" }),
    ["internal/build/analysis_schema.tl"] = module_requiring({}),
    ["internal/build/bind.tl"] = module_requiring({}),
    ["internal/build/cache_names.tl"] = module_requiring({}),
    ["internal/build/withheld.tl"] = module_requiring({ "cosmic.fs", "cosmic.removed", "internal.build.withheld_helper" }),
    ["internal/build/withheld_helper.tl"] = module_requiring({}),
    ["internal/build/tree.tl"] = module_requiring({ "cosmic.fs" }),
    ["internal/build/work.tl"] = module_requiring({ "internal.build.analysis_schema", "internal.build.todo_scan" }),
    ["internal/build/todo_scan.tl"] = module_requiring({}),
    ["internal/cosmic/symbols.tl"] = module_requiring({}),
    ["internal/build/caches.tl"] = module_requiring({ "cosmic.fs", "internal.build.cache_names", "build.zig" }),
    ["internal/build/zig.tl"] = module_requiring({ "cosmic.fs" }),
  }
  local root = assert(Fs.mkdtemp("cosmic-importer-test-" .. case .. "-"))
  for _, dir in ipairs({ "core", "cmd/cosmic", "bin" }) do
    assert(Fs.mkdirs(root .. "/" .. dir))
  end
  for name, source in pairs(files) do
    assert(Fs.mkdirs(root .. "/" .. (name:match("^(.+)/[^/]+$") or ".")))
    assert(Fs.write(root .. "/" .. name, source))
  end
  return root
end

--- The compile identity and the analyzer's, as a boot names them
--- over the tree at `root` once it has parsed it.
local function identities_of(root: string): {string}
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  assert(importer.derive(handle))
  local compiled = compile_identity(handle)
  local analyzer = importer.analyzer_identity((assert(importer.tree_code(handle))))
  work.close(handle)
  return { compiled, analyzer }
end

--- Edits the code of the file `path` under `root`, or appends a comment to a file that is not a module.
local function edit(root: string, path: string)
  local source = assert(Fs.read(root .. "/" .. path))
  -- Code, not a comment: an identity hashes a module's code text ([`internal.build.code_text`]), which a comment leaves alone.
  if path:match("%.tl$") ~= nil then
    assert(Fs.write(root .. "/" .. path, "local _ = \"edited\"\n" .. source))
  else
    assert(Fs.write(root .. "/" .. path, source .. "-- edited\n"))
  end
end

--- An edit to a module a compile and a parse do not run to decide what
--- they store -- the working database's staging and records, the build's
--- reports, the host's caches and internal/build/zig.tl, which the caches reach, the
--- catalog of removed names, which only a refusal quotes, though
--- internal.build.withheld requires it -- compiles and parses nothing again: it moves
--- neither the compile identity nor the analyzer's.
local function test_compile_identity_leaves_out_what_shapes_no_compile()
  local root = identity_fixture("identity-leaves-out")
  local original = identities_of(root)
  assert(identities_of(root)[1] == original[1], "a second open moved the identity")
  for _, path in ipairs({ "internal/build/importer.tl", "internal/build/work.tl", "internal/build/todo_scan.tl",
      "internal/cosmic/symbols.tl", "internal/build/caches.tl", "internal/build/zig.tl",
      "cosmic/fs.tl", "cosmic/removed.tl" }) do
    edit(root, path)
    local after = identities_of(root)
    assert(after[1] == original[1], "an edit to " .. path .. " moved the compile identity")
    assert(after[2] == original[2], "an edit to " .. path .. " moved the analyzer identity")
  end
end

--- An edit to a module a compile or a parse runs to decide what it
--- stores, to a module one requires, to the names the checker is
--- stripped of, or to a pin or a patch of Teal or Lua, moves the
--- compile identity: every compile is made again. The analyzer's
--- identity ([`importer.analyzer_identity`]) moves only for the analyzer's
--- modules and the pins, so an edit to a module only a compile runs moves
--- none of it.
local function test_compile_identity_follows_what_shapes_a_compile()
  local root = identity_fixture("identity-follows")
  local seen: mut {string:string} = {}
  local original = identities_of(root)
  seen[support.nth(original, 1)] = "the original tree"
  local parsed: {string:boolean} = {
    ["internal/build/derivation.tl"] = true, ["internal/build/analysis_schema.tl"] = true, ["internal/build/bind.tl"] = true,
    ["internal/build/cache_names.tl"] = true, ["vendor/lua/PIN"] = true, ["patch/lua/01.txt"] = true,
  }
  for _, path in ipairs({ "internal/build/plans.tl", "internal/build/derivation.tl", "internal/build/withheld.tl", "internal/build/withheld_helper.tl",
      "internal/build/tree.tl", "internal/build/analysis_schema.tl", "internal/build/bind.tl", "internal/build/cache_names.tl", "vendor/lua/PIN",
      "patch/lua/01.txt" }) do
    local before = identities_of(root)
    edit(root, path)
    local after = identities_of(root)
    assert(seen[support.nth(after, 1)] == nil, "an edit to " .. path ..
        " did not move the compile identity from that of " .. tostring(seen[support.nth(after, 1)]))
    if parsed[path] == true then
      assert(after[2] ~= before[2], "an edit to " .. path .. " did not move the analyzer identity")
    else
      assert(after[2] == before[2], "an edit to " .. path .. ", which no parse runs, moved the analyzer identity")
    end
    seen[support.nth(after, 1)] = path
  end
end

--- The compile identity holds what a compile or a parse runs to
--- decide what it stores ([`internal.build.code_identity`]). That
--- holds only while the set is closed: every module of the tree's that
--- one of them requires is in it too, or is the standard library the
--- compile runs on.
---
--- internal.build.importer is outside the set, but every module it calls is in
--- the set or named below with the reason it is not; a new require of it
--- fails here until it is one or the other. Every module of the
--- analyzer's but the standard library's is in it too, so a compile is
--- made again wherever a parse is.
---
--- A `cosmic.*` require is let through whole: it is the standard
--- library the compile runs on, which the identity leaves out but for the template compiler. This
--- cannot tell that from data that decides what a compile accepts, so
--- none may be: [`internal.build.withheld`] spells the globals it strips rather than
--- reading [`cosmic.removed`]'s, and requires the catalog by no name a
--- parse records, for a refusal's words alone.
---
--- The walk here reads the running binary's `imports`
--- ([`Store.requires`]), where [`code_identity.coded_of`] reads the working
--- database's sources; internal/build/code_hash_test.tl holds the two to the same edges.
local function test_the_compile_walk_is_closed_under_require()
  local modules = assert(CodeWalk.reach(CodeWalk.pipeline, Store.requires))
  local covered: mut {string:boolean} = {}
  for _, name in ipairs(modules) do
    covered[name] = true
  end
  for _, name in ipairs((assert(importer.analyzer_modules()))) do
    assert(covered[name] == true or name:match("^cosmic%.") ~= nil or name:match("^internal%.cosmic%.") ~= nil,
      name .. " is the analyzer's but not in the compile identity")
  end
  for _, name in ipairs({ "internal.build.plans", "internal.build.derivation", "internal.build.module", "internal.build.withheld", "internal.build.tree",
      "internal.build.analysis_schema", "internal.build.cache_names" }) do
    assert(covered[name] == true, name .. " is not in the compile identity: " ..
        table.concat(modules, ", "))
  end
  --- A template's generated module is stored by derivation, so the
  --- compiler of templates is part of the identity: a change to it
  --- regenerates every template.
  for _, name in ipairs({ "cosmic.template", "cosmic.template.codegen", "cosmic.template.parse" }) do
    assert(covered[name] == true, name .. " is not in the compile identity: " ..
        table.concat(modules, ", "))
  end
  assert(covered["cosmic.removed"] ~= true, "cosmic.removed is in the compile identity: " ..
      table.concat(modules, ", "))
  --- What internal.build.importer requires that the compile identity leaves
  --- out, and why no compile or parse stores anything it decides.
  local left_out: {string:string} = {
    ["internal.build.identity"] = "fingerprints the tool and defines its identities",
    ["internal.build.work"] = "stages the tree and keeps the records; " ..
      "the schema a parse's rows are shaped by is internal.build.analysis_schema's",
    ["internal.build.logger"] = "says a refusal ahead of the report of a long compile; what is said, not what is stored",
    ["internal.build.reads.analyzer"] = "a declaration of what text this module reads, which a test's store follows; no code",
  }
  assert(covered["internal.build.importer"] ~= true, "cache coordination and diagnostics entered compiler identity")
  local used: mut {string:boolean} = {}
  local missing: mut {string} = {}
  local checked: mut {string} = { "internal.build.importer" }
  for _, name in ipairs(modules) do
    checked[#checked + 1] = name
  end
  for _, name in ipairs(checked) do
    local file = tree_file_of(name)
    assert(file ~= nil, name .. " is in the compile identity but is no module of the tree's")
    local source = assert(Fs.read(file))
    for _, required in ipairs(requires_of(source, file)) do
      local ours = (required:match("^internal%.build%.") ~= nil or required:match("^cosmic%.") ~= nil) and
        not required:match("^internal%.cosmic%.") and tree_file_of(required) ~= nil
      if ours and covered[required] ~= true then
        if name == "internal.build.importer" and left_out[required] ~= nil then
          used[required] = true
        elseif not required:match("^cosmic%.") then
          missing[#missing + 1] = name .. " requires " .. required
        end
      end
    end
  end
  assert(#missing == 0, "neither in the compile identity (internal.build.code_walk's " ..
      "compile_roots) nor left out of it with a reason: " .. table.concat(missing, ", "))
  for name in pairs(left_out) do
    assert(covered[name] ~= true, name .. " is named as left out of the compile identity, " ..
        "but is in it")
    assert(used[name] == true, name .. " is left out of the compile identity, " ..
        "but internal.build.importer no longer requires it")
  end
end

--- The writer's identity holds what decides a projection's bytes beside
--- the rows it is filled from ([`internal.build.identity`]'s `record_identities`, `writer`): all
--- that internal.build.writer and internal.build.identity reach, but the few requires of
--- theirs that [`identity.writer_left_out`] names with a reason. Each one
--- named is still a require of theirs, and reaches the identity no
--- other way.
---
--- What that leaves out of internal.build.writer's whole import closure is
--- either the compiler's (whose identity a projection's signature
--- holds) or named below with the reason no projection turns on it,
--- whether a module of the standard library or of the build. So a new
--- require of the importer's that fills a row the writer projects, or
--- that runs on a standard-library module the writer does not, fails
--- here until it is one or the other.
local function test_the_writer_modules_are_closed_under_require()
  local modules = assert(identity.writer_modules(Store.requires))
  local covered: mut {string:boolean} = {}
  for _, name in ipairs(modules) do
    covered[name] = true
  end
  for _, name in ipairs({ "internal.build.writer", "internal.build.identity", "internal.build.schema", "internal.build.bom",
      "internal.build.roots", "internal.build.tree", "internal.build.bind", "internal.cosmic.symbols",
      "cosmic.sqlite", "cosmic.codec", "cosmic.mime", "cosmic.store" }) do
    assert(covered[name] == true, name .. " is not in the writer's identity: " ..
        table.concat(modules, ", "))
  end
  local roots_require: mut {string:boolean} = {}
  for _, root in ipairs({ "internal.build.writer", "internal.build.identity" }) do
    for _, name in ipairs((assert(Store.requires(root)))) do
      roots_require[name] = true
    end
  end
  for name, why in pairs(identity.writer_left_out()) do
    assert(why ~= "", name .. " is left out of the writer's identity with no reason")
    assert(roots_require[name] == true, name .. " is left out of the writer's identity, " ..
        "but neither internal.build.writer nor internal.build.identity requires it")
    assert(covered[name] ~= true, name .. " is left out of the writer's identity, but is in it")
  end
  local compiler: mut {string:boolean} = {}
  for _, name in ipairs((assert(CodeWalk.reach(CodeWalk.pipeline, Store.requires)))) do
    compiler[name] = true
  end
  --- What internal.build.writer's closure reaches that neither identity holds,
  --- and why no projection's bytes turn on it.
  local neither: {string:string} = {
    ["internal.build.work"] = "stages rows and owns transactions and history",
    ["internal.build.link_files"] = "stages prose links, whose rows the projection holds",
    ["internal.build.c_tokens"] = "reads C comments for those staged links",
    ["internal.build.todo_record"] = "finds the TODOs of the patch records, whose rows no projection holds",
    ["internal.build.patch"] = "reads those patch records",
    ["internal.build.importer"] = "coordinates semantic operations and cache transport, and renders diagnostics",
    ["internal.build.reads.analyzer"] = "a declaration of what text a module reads, which a test's store follows; no code",
    ["internal.build.reads.links"] = "a declaration of what text a module reads, which a test's store follows; no code",
  }
  -- What the checker and the parse reach is left out: the build's own modules of it are in the compile identity, and
  -- the standard library's are what the checker runs on, not what fills a row.
  local reached = assert(CodeWalk.walk({ "internal.build.writer" }, Store.requires, function(name: string, _next: string): boolean
    return name == "internal.build.pipeline" or name == "internal.build.parse_derive"
  end))
  local unclassified: mut {string} = {}
  local used: mut {string:boolean} = {}
  for _, name in ipairs(reached) do
    if neither[name] ~= nil then
      used[name] = true
      assert(covered[name] ~= true and compiler[name] ~= true,
        name .. " is named as in neither identity, but is in one")
    elseif covered[name] ~= true and compiler[name] ~= true then
      unclassified[#unclassified + 1] = name
    end
  end
  table.sort(unclassified)
  assert(#unclassified == 0, "internal.build.writer reaches, in neither the writer's identity " ..
      "(internal.build.identity's writer_roots) nor the compiler's, with no reason: " ..
      table.concat(unclassified, ", "))
  for name in pairs(neither) do
    assert(used[name] == true, name .. " is named as in neither identity, " ..
        "but internal.build.writer no longer reaches it")
  end
end

--- What a source parses to is decided by [`importer.analyzer_modules`] and
--- nothing else in the tool, so an edit anywhere else reparses only what
--- it edited. That holds only while the set is closed: every module of
--- the tree's that one of them requires, as a parse of its source finds
--- it, is in it too -- including a module only reached through another
--- ([`internal.build.syntax_match`]), and never one the importer alone reaches
--- ([`internal.build.test`]). No semantic module has an exception. The importer
--- coordinates them from outside the closure. A declaration of a C binding (`internal.cosmic.*`) is
--- types over the core, not analysis.
---
--- The set holds everything a parse runs ([`internal.build.parse_derive`]): the lexer, the parser, the readers of the syntax
--- tree and the statements that write their rows. It holds nothing of the checker, which no parse runs, so that an
--- edit to the checker parses nothing again: a module of the set that came to require one of these, for a type alone
--- even (`requires` records a `local type` like any other), fails here.
local function test_the_analyzer_modules_are_closed_under_require()
  local modules = assert(importer.analyzer_modules())
  local listed: mut {string:boolean} = {}
  for _, name in ipairs(modules) do
    listed[name] = true
  end
  assert(listed["internal.build.derivation"] == true and listed["cosmic.string"] == true, table.concat(modules, ", "))
  assert(listed["internal.build.importer"] ~= true and listed["internal.build.test"] ~= true and listed["internal.build.syntax_receivers"] ~= true,
    table.concat(modules, ", "))
  for _, name in ipairs({ "internal.build.parse_derive", "internal.build.source_parse", "internal.build.syntax_derivation", "internal.build.syntax_analyzer",
      "internal.build.syntax_node", "internal.build.markers", "lang.lexer", "lang.parser", "lang.ast", "lang.declarations" }) do
    assert(listed[name] == true, name .. ", which a parse runs, is not in importer.analyzer_modules: " ..
        table.concat(modules, ", "))
  end
  for _, name in ipairs({ "lang.check", "lang.check.context", "lang.check.naming", "lang.flow", "lang.codegen", "lang.truthy", "lang.warnings", "lang.literals",
      "lang.load_order", "lang.boundaries", "lang.boundary_checks", "lang.fact_wraps", "internal.build.driver", "internal.build.pipeline",
      "internal.build.tree_program", "internal.build.error_render", "internal.build.ceilings", "internal.build.plans",
      -- What the build and a program do with files, the clock and the environment.
      "cosmic.fs", "cosmic.env", "cosmic.clock", "cosmic.log", "cosmic.hash", "internal.build.patch" }) do
    assert(listed[name] ~= true, name .. ", which no parse runs, is in importer.analyzer_modules, so an edit to it " ..
        "would parse the tree again: " .. table.concat(modules, ", "))
  end
  -- The privacy-by-position check, which no parse runs, is not: a compile's key asks it whether a module is private.
  assert(listed["internal.build.positions"] ~= true, table.concat(modules, ", "))
  -- The analysis schema is; the rest of the working database and the caches themselves, which reach internal/build/zig.tl, are not.
  assert(listed["internal.build.analysis_schema"] == true, table.concat(modules, ", "))
  assert(listed["internal.build.work"] ~= true and listed["internal.build.caches"] ~= true and
      listed["build.zig"] ~= true, table.concat(modules, ", "))
  local file_of = tree_file_of
  local missing: mut {string} = {}
  for _, name in ipairs(modules) do
    local file = file_of(name)
    assert(file ~= nil, name .. " is listed but is no module of the tree's")
    local held_source, _ = Store.source(name)
    assert(held_source ~= nil, name .. " has no source in the running binary, " ..
        "so the analyzer could only be named by the whole binary")
    do
      local source = assert(Fs.read(file))
      for _, required in ipairs(requires_of(source, file)) do
        local ours = (required:match("^internal%.build%.") or required:match("^cosmic%.") or required:match("^lang%.")) and
          not required:match("^internal%.cosmic%.")
        if ours == true and listed[required] ~= true and file_of(required) ~= nil then
          missing[#missing + 1] = name .. " requires " .. required
        end
      end
    end
  end
  assert(#missing == 0, "not in importer.analyzer_modules: " .. table.concat(missing, ", "))
end

--- A stale tool rebuilding itself compiles without judging the tree by
--- its own, older internal.build.syntax_contracts; the next judged compile judges every
--- module compiled so, rather than finding it cached.
local function test_an_unjudged_compile_is_judged_by_the_next()
  local root = assert(write_fixture("unjudged", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["core/syscalls.h"] = table.concat({
      "/**",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
    }, "\n") .. "\n",
    ["cosmic/casting.tl"] = table.concat({
      "local record Casting end",
      "local function get(): integer?, string return nil, 'none' end",
      "function Casting.value(): integer",
      "  return get() or 0",
      "end",
      "return Casting",
    }, "\n") .. "\n",
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local unjudged, unjudged_trouble = importer.compile(handle, "unjudged-test", true)
  assert(unjudged ~= nil, unjudged_trouble)
  local result, trouble = importer.compile(handle, "unjudged-test")
  work.close(handle)
  assert(result ~= nil, trouble)
  local refused = table.concat(result.refused, "\n")
  assert(refused:find("cosmic/casting.tl:4:10: get: its error slot is dropped (failure_dropped)", 1, true), refused)
end

--- `count` locals of a main chunk, each read.
local function wide_locals(count: integer): string
  local lines: mut {string} = {}
  for index = 1, count do
    lines[index] = "local v" .. tostring(index) .. " = 1\nprint(v" .. tostring(index) .. ")\n"
  end
  return table.concat(lines)
end

--- A compile a stale tool's rebuild keeps though internal.build.syntax_contracts
--- refuses it is that run's alone: never offered the compiles every
--- checkout shares, while the rest of the same run's are.
local function test_an_unjudged_refused_compile_is_not_shared()
  local root = assert(write_fixture("unjudged-shared", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["core/syscalls.h"] = table.concat({
      "/**",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
    }, "\n") .. "\n",
    ["cosmic/casting.tl"] = table.concat({
      "local record Casting end",
      "local function get(): integer?, string return nil, 'none' end",
      "function Casting.value(): integer",
      "  return get() or 0",
      "end",
      "return Casting",
    }, "\n") .. "\n",
    ["cosmic/clean.tl"] = "local record Clean end\nreturn Clean\n",
    ["cosmic/wide.tl"] = wide_locals(181) .. "local record Wide end\nreturn Wide\n",
  }))
  local path = root .. "/cache/cache.db"
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local result, trouble = importer.compile(handle,
    "unjudged-test",
    true,
    shared_compiles.for_build({ COSMIC_BUILD_CACHE = path }))
  work.close(handle)
  assert(result ~= nil, trouble)
  local cache = assert(shared_compiles.open(path))
  local shared: mut {string:boolean} = {}
  for _, m in ipairs(result.modules) do
    local found, look_trouble = shared_compiles.look(cache,
      shared_compiles.key(assert(m.key), true, m.generated), m.file)
    assert(look_trouble == "", look_trouble)
    shared[m.path] = found ~= nil
  end
  shared_compiles.close(cache)
  assert(shared["cosmic.clean"] == true, "the passing compile was not shared")
  assert(shared["cosmic.wide"] == false, "a compile over the limit on main locals was shared")
  assert(shared["cosmic.casting"] == false, "the refused compile was shared")
end

--- A module a stale tool's rebuild compiles and its contracts pass is
--- cached as any other: the command it re-enters compiles nothing again.
local function test_a_passing_unjudged_compile_is_cached()
  local root = assert(write_fixture("unjudged-clean", {
    ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n",
    ["core/syscalls.h"] = table.concat({
      "/**",
      " * --- Reads bytes.",
      " * ---@param fd integer descriptor",
      " * ---@return string|nil data bytes",
      " * ---@return string error failure",
      " * ---@return integer errno number",
      " */",
      "COSMIC_SYSCALL(read, 1);",
    }, "\n") .. "\n",
    ["cosmic/clean.tl"] = table.concat({
      "local record Clean end",
      "function Clean.value(v: integer): integer",
      "  return v + 1",
      "end",
      "return Clean",
    }, "\n") .. "\n",
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = true }))
  local unjudged, unjudged_trouble = importer.compile(handle, "unjudged-test", true)
  assert(unjudged ~= nil, unjudged_trouble)
  assert(unjudged.compiled > 0, "the rebuild compiled nothing")
  local result, trouble = importer.compile(handle, "unjudged-test")
  work.close(handle)
  assert(result ~= nil, trouble)
  assert(result.compiled == 0 and result.cached == unjudged.compiled,
    tostring(result.compiled) .. " compiled, " .. tostring(result.cached) .. " cached")
end

--- A declaration of what a test reads holds for its own module's tests,
--- so a module that is no test is refused one, naming its line.
local HELPER_BODY <const> = "local record Helper\nend\nlocal helper: Helper = {}\nreturn helper\n"

local function test_only_a_test_module_declares_its_inputs()
  local root = assert(write_fixture("inputs-kind", {
    ["lib/helper.tl"] = "local Test = require(\"cosmic.test\")\n" ..
      "Test.policy { grants = { { path = \"data/\", letters = \"r\" } } }\n" .. HELPER_BODY,
    ["lib/helper_test.tl"] = "local helper = require(\"lib.helper\")\n" ..
      "local Test = require(\"cosmic.test\")\n" ..
      "Test.policy { grants = { { path = \"data/\", letters = \"r\" } } }\n" ..
      "local function test_x() assert(helper) end\n",
  }))
  local requires, trouble = requires_of_fixture(root, "lib.helper_test")
  assert(requires == nil, "a module no test's declared its inputs")
  assert(trouble:find("lib/helper.tl:2:1: test.policy: only a test or example module", 1, true),
    trouble)
  assert(trouble:find("(policy_unread): move the call", 1, true), trouble)
  assert(Fs.write(root .. "/lib/helper.tl", HELPER_BODY))
  local again = assert(requires_of_fixture(root, "lib.helper_test"))
  assert(again[1] == "lib.helper")
end

--- A fixture whose one compile keeps record-field uses in
--- `typed_refs`, compiled once, and its working database left open.
local function compiled_with_references(case: string): work.Handle
  local root = assert(write_fixture(case, {
    ["shapes.tl"] = table.concat({
      "local record Shapes",
      "  record Box",
      "    mut width: integer",
      "  end",
      "  box: function(integer): Shapes.Box",
      "end",
      "function Shapes.box(width: integer): Shapes.Box",
      "  return { width = width }",
      "end",
      "return Shapes",
      "",
    }, "\n"),
    ["main.tl"] = table.concat({
      'local Shapes = require("shapes")',
      "local record Main",
      "  run: function(): integer",
      "end",
      "function Main.run(): integer",
      "  local b = Shapes.box(2)",
      "  b.width = 3",
      "  return b.width",
      "end",
      "return Main",
      "",
    }, "\n"),
  }))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  compiled_clean(handle)
  return handle
end

local function count_of(db: Sqlite.Handle, sql: string): integer
  local rows = assert(db:rows(sql))
  return support.nth(rows, 1):integer(1)
end

--- The record-field uses of a compile `compiled` has dropped go at
--- the end of the next compile, even one that drops no compile itself;
--- the uses of a compile it holds stay.
local function test_a_compile_sweeps_the_uses_of_a_vanished_compile()
  local handle = compiled_with_references("reference-prune")
  local live = count_of(handle.db,
    "SELECT count(*) FROM typed_refs WHERE key IN (SELECT key FROM compiled)")
  assert(live > 0, "the fixture kept no record-field uses")
  assert(handle.db:run(
    "INSERT INTO typed_refs (key, ordinal, module, member, line) " ..
      "VALUES ('no-such-compile', 1, 'shapes', 'Box.width', 3)"))
  local held = "INSERT INTO stale_marks (key, ordinal, stage, code, line, count) "
  assert(handle.db:run(held .. "VALUES ('no-such-compile', 1, 'checked', 'map_field', 3, 1)"))
  assert(handle.db:run(held .. "SELECT max(key), 1, 'checked', 'map_field', 3, 1 FROM compiled"))
  local again = compiled_clean(handle)
  assert(again.compiled == 0, tostring(again.compiled) .. " compiled on a warm run")
  assert(count_of(handle.db,
    "SELECT count(*) FROM typed_refs WHERE key = 'no-such-compile'") == 0,
    "the uses of a vanished compile were kept")
  assert(count_of(handle.db, "SELECT count(*) FROM typed_refs") == live,
    "the uses of a held compile were dropped")
  assert(count_of(handle.db, "SELECT count(*) FROM stale_marks WHERE key <> 'no-such-compile'") == 1 and
      count_of(handle.db, "SELECT count(*) FROM stale_marks") == 1, "the stale markers did not go with their compiles")
  work.close(handle)
end

--- The sweep reads `compiled` once into a list rather than probing its
--- key once per `typed_refs` row: that key is the table itself, its
--- Lua and bytecode inline, and the probes cost a warm build of the
--- whole tree some 300 ms.
local function test_the_reference_sweep_reads_compiled_once()
  local handle = compiled_with_references("reference-prune-plan")
  local plan = assert(handle.db:rows(
    "EXPLAIN QUERY PLAN " .. importer.prune_references))
  work.close(handle)
  local details: mut {string} = {}
  for _, row in ipairs(plan) do
    details[#details + 1] = row:text(4)
  end
  local said = table.concat(details, "; ")
  assert(not said:find("IN-OPERATOR", 1, true), said)
  assert(said:find("LIST SUBQUERY", 1, true), said)
end

--- A shared record must not bring code generation into a position or
--- input-declaration reader's import closure.
local function test_the_module_shape_does_not_reach_the_plans_or_the_readers()
  local seen: mut {string:boolean} = {}
  local pending: mut {string} = { "internal.build.positions", "internal.build.test_inputs" }
  while #pending > 0 do
    local name = assert(table.remove(pending), "the pending list has a module")
    if seen[name] ~= true then
      seen[name] = true
      for _, required in ipairs((assert(Store.requires(name)))) do
        pending[#pending + 1] = required
      end
    end
  end
  assert(seen["internal.build.module"] == true, "position and input readers lost their shared module shape")
  for _, name in ipairs({ "internal.build.plans", "internal.build.syntax_contracts", "internal.build.syntax_receivers" }) do
    assert(seen[name] ~= true, "the shared module shape pulled in " .. name)
  end
end

--- The compile keys of a checked run ([`importer.checked_tool`]) and its verdict keys
--- ([`internal.build.declared_key`]'s `checks`) name what the compile writes by one format, [`GrammarMode.checks_format`]:
--- the importer is outside the compile identity of the modules it may require, so it spells the same text, and
--- this holds the two together.
local function test_the_importer_spells_the_checks_format_of_the_grammar_mode()
  assert(importer.checked_tool("tool") == Hash.hex_sha256("tool\0" .. GrammarMode.checks_format))
end

--- A module whose Lua a checked compile writes checks into: `hello` takes nil out of `name` with an `assert` (a
--- read the test narrowed, so a wrap of `__fact`) and types its parameter (a parameter check).
local COUNTED <const> = table.concat({
  "local record Greet",
  "  hello: function(string?): string",
  "end",
  "local module: Greet = {",
  "  hello = function(name: string?): string",
  "    assert(name)",
  "    return name",
  "  end,",
  "}",
  "return module",
  "",
}, "\n")

--- Stages the fixture at `root` and compiles it, checked or not, handing `shared` on when given; the result.
local function compile_counted(root: string, checks: boolean, shared?: importer.Shared): importer.Result
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result, trouble = importer.compile(handle, "counted-test", false, shared, checks)
  work.close(handle)
  assert(result ~= nil, trouble)
  assert(#result.refused == 0, table.concat(result.refused, "\n"))
  return result
end

--- The number of checks a checked compile wrote is the same whichever way the compile came: made (cold), standing in
--- the working database (warm), or copied from another checkout's through the shared cache; an unchecked compile
--- writes none, though a module names `__fact` in a string. A count lost in a cache would read as an unchecked
--- compile, and fail the run that has to tell the two apart.
local function test_the_checks_written_survive_every_compile_path()
  local files = { ["greet.tl"] = COUNTED, ["marker.tl"] = "local record M\n  text: string\nend\nlocal m: M = { text = \"__fact\" }\nreturn m\n" }
  local root = assert(write_fixture("counted", files))
  local cache = root .. "/cache/cache.db"
  local cold = compile_counted(root, true, shared_compiles.for_build({ COSMIC_BUILD_CACHE = cache }))
  assert(cold.compiled == 2 and cold.cached == 0, "the first compile was not made")
  assert(cold.fact_wraps > 0 and cold.parameter_checks > 0,
    "a checked compile wrote " .. tostring(cold.fact_wraps) .. " wraps and " .. tostring(cold.parameter_checks) .. " checks")
  local warm = compile_counted(root, true)
  assert(warm.compiled == 0 and warm.cached == 2, "a standing compile was made again")
  assert(warm.fact_wraps == cold.fact_wraps and warm.parameter_checks == cold.parameter_checks,
    "a compile that stands lost its counts: " .. tostring(warm.fact_wraps) .. " and " .. tostring(warm.parameter_checks))
  local other = assert(write_fixture("counted-other", files))
  local copied = compile_counted(other, true, shared_compiles.for_build({ COSMIC_BUILD_CACHE = cache }))
  assert(copied.shared == 2 and copied.compiled == 0, "the shared compile was not taken: " .. tostring(copied.shared))
  assert(copied.fact_wraps == cold.fact_wraps and copied.parameter_checks == cold.parameter_checks,
    "a shared compile lost its counts: " .. tostring(copied.fact_wraps) .. " and " .. tostring(copied.parameter_checks))
  local plain = compile_counted(assert(write_fixture("counted-plain", files)), false)
  assert(plain.fact_wraps == 0 and plain.parameter_checks == 0, "an unchecked compile reported checks")
end

--- A meminfo that says the host has memory for every copy: what it has free is not what these tests check.
local plenty <const> = "MemAvailable: 1073741824 kB\n"

--- The stale markers of a module are the same whichever way its compile came: made in the process, made in a copy of it,
--- standing in the working database, or taken from another checkout's through the shared cache.
local function test_the_stale_markers_survive_every_compile_path()
  local files: mut {string: string} = { ["internal/build/importer.tl"] = "local record Stub end\nreturn Stub\n" }
  for index = 1, 8 do
    files["internal/build/m" .. tostring(index) .. ".tl"] = ("\n"):rep(index) ..
      "local a = 1 -- checked: map_field*" .. tostring(index) .. "\nprint(a)\nlocal record Kept end\nreturn Kept\n"
  end
  --- Compiles the fixture at `root`: the result, and the stale markers its working database holds of the plan.
  local function compiled(root: string, cache?: string): importer.Result, string
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = true }))
    local shared = if cache ~= nil then shared_compiles.for_build({ COSMIC_BUILD_CACHE = cache }) else nil end
    local result, trouble = importer.compile(handle, "stale-test", false, shared)
    local lines: mut {string} = {}
    for _, row in ipairs(assert(handle.db:rows("SELECT p.path, s.stage, s.code, s.line, s.count FROM plan AS p " ..
          "JOIN stale_marks AS s ON s.key = p.key ORDER BY p.path"))) do
      lines[#lines + 1] = table.concat(row:as_texts(), " ")
    end
    work.close(handle)
    assert(result ~= nil, trouble)
    assert(#result.refused == 0, table.concat(result.refused, "\n"))
    return result, table.concat(lines, "\n")
  end
  local root = assert(write_fixture("stale", files))
  local cache = root .. "/cache/cache.db"
  local cold, marks = compiled(root, cache)
  assert(cold.compiled == 9, tostring(cold.compiled))
  assert(select(2, marks:gsub("\n", "\n")) == 7 and marks:find("internal.build.m3 checked map_field 4 3", 1, true) ~= nil, marks)
  local warm, warm_marks = compiled(root)
  assert(warm.compiled == 0 and warm_marks == marks, warm_marks)
  local copied, copied_marks = compiled(assert(write_fixture("stale-other", files)), cache)
  assert(copied.shared == 9 and copied.compiled == 0 and copied_marks == marks, copied_marks)
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  local least, ended = fanout.least, fanout.ended_well
  fanout.least = 1
  fanout.meminfo = plenty
  local fan_root = assert(write_fixture("stale-fanned", files))
  local _, fanned_marks = compiled(fan_root, fan_root .. "/cache/cache.db")
  fanout.least = least
  fanout.meminfo = nil
  if fanout.ended_well == ended then
    Test.skip("this host made no copy of the process, though it has more than one processor: COSMIC_COMPILE_COPIES, memory room or a refused fork")
  end
  assert(fanned_marks == marks, fanned_marks)
end

--- Whether a copy of the process, forked here, ran.
local function forks(): boolean
  return fanout.run(1, function(_: integer) end).ended[1] == true
end

--- Sources parsed and modules compiled in copies of the process are those one process parses and compiles: the same
--- Lua of each, the same count made, and a module a copy is refused is refused by the build in the same words. A
--- copy compiles nothing that requires a module one of them could not compile, and the build tells of that module
--- while the copies run. A copy is forked here for two modules, where a build asks for many more.
local function test_modules_compiled_in_copies_are_those_one_process_compiles()
  -- Three modules in a row, a fourth that requires them, and twenty that each require the fourth.
  local files: mut {string:string} = {}
  for index = 1, 24 do
    local before = if index > 4 then 4 elseif index > 1 then index - 1 else 0 end
    local requires = if before > 0 then 'local before = require("m' .. tostring(before) .. '")\n' else "" end
    files["m" .. tostring(index) .. ".tl"] = requires .. "local record M\n  count: integer\nend\nlocal m: M = { count = " ..
      (if before > 0 then "before.count + " else "" end) .. tostring(index) .. " }\nreturn m\n"
  end
  -- What a compile told of ahead of its report, and how much of it by the time its copies had ended.
  local told: mut {string} = {}
  local told_by_copies = 0
  --- Compiles the fixture named `name` over `over`, in copies or not: the result, whether copies parsed and compiled,
  --- and the modules the copies made a compile of.
  local function compiled(name: string, over: {string:string}, at_once: boolean): importer.Result, boolean, string
    local root = assert(write_fixture(name, over))
    local shared = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = root .. "/cache/cache.db" }))
    local fan, fan_parses = assert(shared.fan), assert(shared.fan_parses)
    local fanned, parses_fanned = false, false
    local made_path = root .. "/made-by-copies"
    local watched: importer.Shared = { ...shared,
      fan = function(due: {importer.Module}, own_tree: boolean,
                     make: function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?,
                     watch?: function()): importer.Shared.Fanned?
        if not at_once then return nil end
        local made = fan(due, own_tree, function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?
          local one = make(m, rest)
          if one ~= nil then assert(Fs.append(made_path, m.path .. "\n")) end
          return one
        end, watch)
        fanned = made ~= nil
        told_by_copies = #told
        return made
      end,
      fan_parses = function(count: integer,
                            make: function(copy: integer, copies: integer): {importer.Shared.ParseMade}):
        importer.Shared.ParsesFanned?
        if not at_once then return nil end
        local made = fan_parses(count, make)
        parses_fanned = made ~= nil
        return made
      end }
    local handle = assert(work.open(root))
    assert(work.stage(handle, { own = false }))
    local result, trouble = importer.compile(handle, "fanned-test", false, watched, nil, nil,
      { refused = false, patience_ns = 0, tell = function(said: string) told[#told + 1] = said end })
    work.close(handle)
    local got, _ = Fs.read(made_path)
    return assert(result, trouble), fanned and parses_fanned, got or ""
  end
  -- The fourth module with an error in a function's body: its declarations stand, so a module that requires it
  -- compiles wherever it is compiled, and only a copy that knows the fourth was refused leaves it.
  local broken: mut {string:string} = {}
  for name, text in pairs(files) do
    broken[name] = text
  end
  broken["m4.tl"] = assert(files["m4.tl"]):gsub("return m\n", 'local function four(): integer\n  return "four"\nend\nm.count = four()\nreturn m\n')
  local least = fanout.least
  fanout.least = 1
  fanout.meminfo = plenty
  local at_once, fanned, made = compiled("fanned", files, true)
  local told_whole = #told
  local broken_at_once, _, broken_made = compiled("fanned-broken", broken, true)
  local told_broken = told_by_copies
  fanout.least = least
  fanout.meminfo = nil
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  if not fanned then
    Test.skip("this host made no copy of the process, though it has more than one processor: COSMIC_COMPILE_COPIES, memory room or a refused fork")
  end
  assert(forks(), "no copy of the process could be forked")
  local alone, _, _ = compiled("alone", files, false)
  assert(at_once.compiled == 24 and alone.compiled == 24 and at_once.shared == 0, tostring(at_once.compiled))
  assert(#at_once.refused == 0, table.concat(at_once.refused, "\n"))
  assert(told_whole == 0, "a tree that builds told of a refusal")
  local _, made_count = made:gsub("\n", "")
  assert(made_count == 24, "the copies made " .. tostring(made_count) .. " of the 24 compiles")
  local lua_of: mut {string:string} = {}
  for _, m in ipairs(alone.modules) do
    lua_of[m.path] = assert(m.lua)
  end
  for _, m in ipairs(at_once.modules) do
    assert(m.lua == lua_of[m.path], m.path .. " differs where a copy compiled it")
  end
  assert(#at_once.modules == #alone.modules)
  local broken_alone, _, _ = compiled("alone-broken", broken, false)
  assert(#broken_at_once.refused > 0)
  assert(table.concat(broken_at_once.refused, "\n"):gsub("fanned%-broken", "alone-broken") ==
      table.concat(broken_alone.refused, "\n"), table.concat(broken_at_once.refused, "\n"))
  assert(broken_at_once.compiled == 3 and broken_alone.compiled == 3, tostring(broken_at_once.compiled))
  -- The copy that could not compile the fourth module had at least two of the twenty that require it still to
  -- compile, whatever the number of copies up to eight, and compiled neither: every other copy may have compiled its
  -- own before it heard.
  local _, broken_count = broken_made:gsub("\n", "")
  assert(broken_made:find("m4\n", 1, true) == nil and broken_count >= 3, broken_made)
  assert(broken_count <= 3 + 18, "a copy compiled what requires a module it knew was refused: " .. tostring(broken_count))
  -- And the build told of the fourth by the time its copies had ended, before it compiled a module itself.
  assert(told_broken >= 1, "nothing was told while the copies ran")
  assert(assert(told[1]):find("m4.tl is refused, and the rest of the tree is still being checked", 1, true) ~= nil,
    assert(told[1]))
end

--- A compile whose caller needs a part of the tree leaves the rest out where more of it than [`importer.few`] waits, keeps
--- what the part requires, and counts what it left. What is written of it says so and is no projection of the tree, nor
--- does a tool carry the mark. The next compile of the whole tree makes the rest and no more, and is whole; so is one
--- asked for a part with nothing left to compile, and one whose caller cannot name its part.
local function test_a_part_of_the_tree_is_compiled_and_never_taken_for_the_whole()
  local files: mut {string:string} = {
    ["base.tl"] = "local record Base end\nreturn Base\n",
    ["middle.tl"] = 'local base = require("base")\nlocal record Middle end\nlocal _ = base\nreturn Middle\n',
    ["one_test.tl"] = 'local middle = require("middle")\nlocal function test_it()\n  local _ = middle\nend\n',
  }
  for index = 1, 4 do
    files["other" .. tostring(index) .. "_test.tl"] = "local function test_it()\n  print(1)\nend\n"
  end
  local root = assert(write_fixture("part", files))
  local handle = assert(work.open(root))
  local layout = build_paths.under(handle.dir)
  local function compiled(wanted: importer.Wanted): importer.Result
    assert(work.stage(handle, { own = false }))
    local result = assert(importer.compile(handle, "part-test", false, nil, nil, nil, nil, wanted))
    assert(#result.refused == 0, table.concat(result.refused, "\n"))
    return result
  end
  local function one(_: Sqlite.Handle, modules: {importer.Module}): {string:boolean}?, string
    if #modules == 0 then return nil, "no module" end
    return { ["one_test"] = true }, ""
  end
  local function unknown(_: Sqlite.Handle, modules: {importer.Module}): {string:boolean}?, string
    return nil, if #modules == 0 then "no module" else "" end
  end
  local few = importer.few
  importer.few = 4
  local under = compiled(one)
  assert(under.apart == nil and #under.modules == 7, "four modules were left out, which are few")
  assert(work.rollback(handle))
  importer.few = 3
  local part = compiled(one)
  assert(table.concat(part.apart or {}, " ") == "other1_test other2_test other3_test other4_test" and part.compiled == 3,
    table.concat(part.apart or {}, " ") .. ", " .. tostring(part.compiled))
  local names: mut {string} = {}
  for _, m in ipairs(part.modules) do
    names[#names + 1] = m.path
  end
  assert(table.concat(names, " ") == "base middle one_test", table.concat(names, " "))
  local planned = assert(handle.db:rows("SELECT path FROM plan"))
  assert(#planned == 3, tostring(#planned))
  local refused, why = writer.write_result(handle, layout.projection, part)
  assert(not refused and why == "a build that left out 4 modules is no projection of the tree", why)
  assert(not assert(Fs.status(layout.projection)).exists)
  assert(writer.write_result(handle, layout.part, part))
  assert(writer.carried(layout.part, root .. "/carried.db"))
  local function mark(path: string): string?
    local db = assert(Sqlite.open(path))
    local row = db:one("SELECT value FROM meta WHERE key = '" .. writer.part_key .. "'")
    assert(db:close())
    return if row ~= nil then row:text(1) else nil end
  end
  assert(mark(layout.part) == "4", "what was written of a part does not say so")
  assert(mark(root .. "/carried.db") == nil, "a tool carries the mark of a part")
  local whole = compiled(unknown)
  assert(whole.apart == nil and whole.compiled == 4 and whole.cached == 3, tostring(whole.compiled))
  assert(writer.write_result(handle, layout.projection, whole))
  assert(mark(layout.projection) == nil)
  local again = compiled(one)
  importer.few = few
  assert(again.apart == nil and #again.modules == 7 and again.compiled == 0, "a tree that stands was left in part")
  assert(work.close(handle))
end

--- A run of a file stops at the first module the file needs that does not build, so once a copy says that module
--- is refused, and every module before it is said to be compiled, refused or left, the copies are told to compile no
--- more: here each of the forty modules after it waits for that word, and the copies make none of them, where
--- without the word they make them all. A module before it that a copy leaves, since it requires another that does
--- not build, does not hold the word back. The run fails with what the refused module's compile said.
local function test_a_file_run_tells_its_copies_to_stop_at_the_refusal_it_stops_at()
  local files: mut {string:string} = {
    ["main.tl"] = 'local needed = require("a_needed")\nreturn needed\n',
    ["a_needed.tl"] = 'local function four(): integer\n  return "four"\nend\nreturn { count = four() }\n',
    -- Neither is the file's: one that does not build, and one that requires it, which its copy reaches late and leaves.
    ["a_a_broken.tl"] = 'local function five(): integer\n  return "five"\nend\nreturn { count = five() }\n',
    ["a_b_user.tl"] = 'local broken = require("a_a_broken")\nreturn broken\n',
  }
  for index = 1, 40 do
    files[string.format("other%02d.tl", index)] = "local record M\n  count: integer\nend\nlocal m: M = { count = " ..
      tostring(index) .. " }\nreturn m\n"
  end
  local root = assert(write_fixture("stopped", files))
  local shared = assert(shared_compiles.for_build({ COSMIC_BUILD_CACHE = root .. "/cache/cache.db" }))
  local fan = assert(shared.fan)
  local fanned = false
  local made_path = root .. "/made-by-copies"
  local tried_path = root .. "/tried-by-copies"
  -- Made once the copies have been told to stop.
  local gate_path = root .. "/stopped-gate"
  local gate_open = false
  --- Waits, twenty milliseconds a look and twenty seconds at most, until `ready` says yes.
  local function wait_for(ready: function(): boolean)
    for _ = 1, 1000 do
      if ready() then return end
      local _, _ = sys.nanosleep(20 * 1000000)
    end
  end
  local function settled(tried: string): boolean
    return tried:find("a_a_broken\n", 1, true) ~= nil and tried:find("a_b_user\n", 1, true) ~= nil and
      tried:find("a_needed\n", 1, true) ~= nil
  end
  local watched: importer.Shared = { ...shared,
    fan = function(due: {importer.Module}, own_tree: boolean,
                   make: function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?,
                   watch?: function()): importer.Shared.Fanned?
      local made = fan(due, own_tree, function(m: importer.Module, rest: {string:boolean}): importer.Shared.Compile?
        -- Every module after the refused one waits for the word to stop, so a copy hears it with its whole share
        -- still to make, and the module that requires a broken one waits for that refusal to be said, so it knows
        -- of it. Each waits on what the run has done, not on a time, however long a compile takes on this host.
        if m.path:find("^other") ~= nil then
          wait_for(function(): boolean return Fs.stat(gate_path) ~= nil end)
        end
        if m.path == "a_b_user" then
          wait_for(function(): boolean
            return (Fs.read(tried_path) or ""):find("a_a_broken\n", 1, true) ~= nil
          end)
        end
        local one = make(m, rest)
        assert(Fs.append(tried_path, m.path .. "\n"))
        if one ~= nil then assert(Fs.append(made_path, m.path .. "\n")) end
        return one
      end, function()
        -- The three the stop rests on were said before they were tried, so a look that follows their tries hears
        -- them all, and sends the stop: only then are the other modules let go.
        local was_settled = settled(Fs.read(tried_path) or "")
        if watch ~= nil then watch() end
        if was_settled and not gate_open then
          gate_open = true
          assert(Fs.write(gate_path, ""))
        end
      end)
      fanned = made ~= nil
      return made
    end }
  local least = fanout.least
  fanout.least = 1
  fanout.meminfo = plenty
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local result, trouble = importer.compile_for(handle, "stopped-test", "main", watched)
  work.close(handle)
  fanout.least = least
  fanout.meminfo = nil
  if Proc.cpu_count() < 2 then
    Test.skip("this host has one processor, for which no copy is forked", "processors")
  end
  if not fanned then
    Test.skip("this host made no copy of the process, though it has more than one processor: COSMIC_COMPILE_COPIES, memory room or a refused fork")
  end
  assert(forks(), "no copy of the process could be forked")
  assert(result == nil and trouble:find("a_needed.tl", 1, true) ~= nil, trouble)
  local got, _ = Fs.read(made_path)
  local _, made_count = (got or ""):gsub("\n", "")
  assert(made_count == 0, "the copies compiled " .. tostring(made_count) .. " modules of a run that had stopped")
end

--- A working database of an older tool has `compiled` without the counts: the new tool opens it, adds them, reads
--- the rows it holds as compiles of no checks, and compiles a checked tree afresh.
local function test_a_build_directory_of_the_old_tool_opens_under_the_new_one()
  local root = assert(write_fixture("counted-old", { ["greet.tl"] = COUNTED }))
  local first = compile_counted(root, false)
  assert(first.compiled == 1 and first.fact_wraps == 0)
  local db = assert(Sqlite.open(assert(build_paths.directory(root)) .. "/build.db", { writable = true }))
  assert(db:exec("DROP INDEX compiled_by_checks"))
  assert(db:exec("ALTER TABLE compiled DROP COLUMN fact_wraps"))
  assert(db:exec("ALTER TABLE compiled DROP COLUMN parameter_checks"))
  assert(db:close())
  local again = compile_counted(root, false)
  assert(again.compiled == 0 and again.cached == 1, "the old file's compile did not stand")
  assert(again.fact_wraps == 0 and again.parameter_checks == 0)
  local checked = compile_counted(root, true)
  assert(checked.compiled == 1 and checked.fact_wraps > 0 and checked.parameter_checks > 0,
    "a checked compile of the old file was not made")
end

--- A file with one of the two columns only (a run that added the first and was ended) opens, and gains the other.
local function test_a_build_directory_with_one_count_column_gains_the_other()
  local root = assert(write_fixture("counted-half", { ["greet.tl"] = COUNTED }))
  assert(compile_counted(root, false).compiled == 1)
  local db = assert(Sqlite.open(assert(build_paths.directory(root)) .. "/build.db", { writable = true }))
  assert(db:exec("DROP INDEX compiled_by_checks"))
  assert(db:exec("ALTER TABLE compiled DROP COLUMN parameter_checks"))
  assert(db:close())
  local again = compile_counted(root, false)
  assert(again.compiled == 0 and again.cached == 1, "the half-migrated file's compile did not stand")
  local checked = compile_counted(root, true)
  assert(checked.parameter_checks > 0)
end

--- What a compile says of a refusal ahead of its report is the file and the first finding against it, once, and nothing
--- before the compile has gone on past it for as long as the caller is patient.
local function test_a_refusal_is_said_ahead_of_the_report_once_the_compile_has_gone_on_past_it()
  local second = 1000000000
  local early: importer.Early = { file = "lang/check.tl", told = false, at_ns = 10 * second,
    trouble = "lang/check.tl: the compiler refused it\nlang/check.tl:908:25: `\"three\"` is `string`, where `integer` is wanted\n" ..
      "lang/check.tl: 1 error of not_assignable in its bodies on line 908" }
  assert(importer.due(nil, 99 * second, 2 * second) == nil, "a compile that refused nothing said a refusal")
  assert(importer.due(early, 11 * second, 2 * second) == nil and not early.told,
    "a refusal was said before the compile had gone on")
  local said = assert(importer.due(early, 12 * second, 2 * second), "a refusal was not said once the compile had gone on past it")
  assert(said:find("lang/check.tl is refused", 1, true) == 1 and
      said:find("\nlang/check.tl:908:25: `\"three\"` is `string`, where `integer` is wanted", 1, true) ~= nil and
      said:find("1 error of", 1, true) == nil, said)
  assert(importer.due(early, 60 * second, 2 * second) == nil, "a refusal was said twice")
  -- A refusal of one line is said by that line.
  local bare: importer.Early = { file = "a.tl", trouble = "a.tl: a module a build writes once", at_ns = 0, told = false }
  assert(assert(importer.due(bare, 2 * second, 2 * second)):find("\na.tl: a module a build writes once", 1, true) ~= nil)
  -- So is one of a line an error with no line ahead of them, as a text that does not parse has: by the first.
  local lines: importer.Early = { file = "g.tl", trouble = "g.tl:1:1: one\ng.tl:2:1: two", at_ns = 0, told = false }
  local first = assert(importer.due(lines, 2 * second, 2 * second))
  assert(first:find("\ng.tl:1:1: one", 1, true) ~= nil and first:find("two", 1, true) == nil, first)
end

--- Compiles the fixture `files` as a run over the tree does, and returns what it was told ahead of the report by a
--- caller patient for `patience_ns`, and the refusals of the report.
local function told_of_project(case: string, files: {string:string}, patience_ns: integer?, deaf?: boolean): {string}, {string}
  local root = assert(write_fixture(case, files))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local told: mut {string} = {}
  local outcome: importer.Outcome = { refused = false, patience_ns = patience_ns }
  if deaf ~= true then
    outcome = { refused = false, patience_ns = patience_ns, tell = function(line: string)
      told[#told + 1] = line
    end }
  end
  local result, trouble = importer.compile(handle, "importer-test", nil, nil, nil, nil, outcome)
  work.close(handle)
  return told, assert(result, trouble).refused
end

--- A compile over a tree tells its caller the first module it refuses while it goes on to the rest, once, whichever way
--- the module is refused: by the checker, or for a text that does not parse. A caller that asks for nothing is told
--- nothing, nor is one more patient than the compile is long; the report holds every refusal all the same.
local function test_a_compile_over_a_tree_tells_its_first_refusal_while_it_goes_on_to_the_rest()
  local files: {string:string} = {
    ["a.tl"] = defaulting("A", "", "x"),
    ["b.tl"] = defaulting("B", "local A = require(\"a\")\n", "A.f(x)"),
    ["c.tl"] = defaulting("C", "local B = require(\"b\")\n", "B.f(x)"),
    ["d.tl"] = "local C = require(\"c\")\nlocal record D\nend\nfunction D.f(n: integer): integer\n  return C.f(n)\nend\nreturn D\n",
    ["e.tl"] = defaulting("E", "", "x"),
  }
  -- `e.tl` is refused on its own too, after `a.tl` in the order: the first is the one told, and once.
  local told, refused = told_of_project("told-checker", files, 0)
  assert(#told == 1 and told[1]:find("a.tl is refused, and the rest of the tree is still being checked", 1, true) == 1 and
      told[1]:find("\na.tl:", 1, true) ~= nil, table.concat(told, "\n"))
  assert(#refused == 5, table.concat(refused, "\n"))
  local patient, as_ever = told_of_project("told-patient", files, 3600 * 1000000000)
  assert(#patient == 0 and #as_ever == 5, table.concat(patient, "\n"))
  local unasked, still = told_of_project("told-unasked", files, 0, true)
  assert(#unasked == 0 and #still == 5, table.concat(unasked, "\n"))
  local broken, _ = told_of_project("told-broken", {
    ["p.tl"] = "local record P\nend\nfunction P.f(: integer\nreturn P\n",
    ["q.tl"] = "local record Q\nend\nfunction Q.f(n: integer): integer\n  return n\nend\nreturn Q\n",
    ["r.tl"] = "local Q = require(\"q\")\nlocal record R\nend\nfunction R.f(n: integer): integer\n  return Q.f(n)\nend\nreturn R\n",
  }, 0)
  assert(#broken == 1 and broken[1]:find("p.tl is refused", 1, true) == 1, table.concat(broken, "\n"))
end
