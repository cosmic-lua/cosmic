--- A guide (`doc/guides/*.md`, `doc/guides/internal/*.md`) becomes an ordinary, runnable `kind = "test"`
--- module through [`internal.build.importer.compile`] over a fixture tree, never
--- through [`internal.build.doctest`] itself, which is private to `internal/build/doctest/`
--- ([`internal/build/doctest/markdown_test.tl`] and
--- [`internal/build/doctest/generate_test.tl`] test its two halves).
--- The fixtures call no `cosmic.*` module: the checker types a fixture's
--- `require` of one from the store, which gives a worker only the
--- modules of its closure. The tree's own guides, built with it, hold
--- `cosmic.*` examples, file= blocks included.
local Fs = require("cosmic.fs")
local Sys = require("cosmic.sys")
local Test = require("cosmic.test")
local GrammarMode = require("internal.build.grammar_mode")
local importer = require("internal.build.importer")
local work = require("internal.build.work")

local type Module = importer.Module

-- The new checker types a project against the declarations the tool carries, which only a worker that holds the tool's
-- database ("cosmic") has.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local function doc(parts: {string}): string
  return table.concat(parts, "\n") .. "\n"
end

local matching_doc = doc({
  "# Fixture",
  "",
  "```teal",
  'print("hello")',
  "```",
  "",
  "```output",
  "hello",
  "```",
})

local tilde_matching_doc = doc({
  "# Fixture",
  "",
  "~~~~teal",
  "-- ~~~",
  'print("hello")',
  "~~~~~",
  "",
  "~~~output",
  "hello",
  "~~~",
})

local mismatching_doc = doc({
  "# Fixture",
  "",
  "```teal",
  'print("hello")',
  "```",
  "",
  "```output",
  "goodbye",
  "```",
})

local compile_only_doc = doc({
  "# Fixture",
  "",
  "```teal",
  "print(1 + 1)",
  "```",
})

local skip_doc = doc({
  "# Fixture",
  "",
  "```teal skip=intended",
  'print("not yet")',
  "```",
})

--- Writes one `doc/guides/fixture.md` into a fresh project root of its
--- own, named after `case`.
local function write_fixture(case: string, content: string): string?, string
  local root = assert(Fs.mkdtemp("cosmic-doctest-test-" .. case .. "-"))
  local made, trouble = Fs.mkdirs(root .. "/doc/guides")
  if not made then
    return nil, tostring(trouble)
  end
  local ok, write_trouble = Fs.write(root .. "/doc/guides/fixture.md", content)
  if not ok then
    return nil, tostring(write_trouble)
  end
  return root, ""
end

local function compile_fixture(root: string): importer.Result?, string
  local handle, open_trouble = work.open(root)
  if handle == nil then
    return nil, open_trouble
  end
  local staged, stage_trouble = work.stage(handle, { own = false })
  if staged == nil then
    work.close(handle)
    return nil, stage_trouble
  end
  local result, compile_trouble = importer.compile(handle,
    GrammarMode.tool("doctest-test"),
    false,
    nil,
    false)
  work.close(handle)
  if result == nil then
    return nil, compile_trouble
  end
  -- The new checker goes on past a module it refuses and says so in the result.
  if #result.refused > 0 then
    return nil, table.concat(result.refused, "\n")
  end
  return result, ""
end

local function find_module(result: importer.Result, path: string): Module?
  for _, m in ipairs(result.modules) do
    if m.path == path then
      return m
    end
  end
  return nil
end

--- Puts `value` in the environment `env` under `name`: a value of any type is taken as an argument declared `any`.
local function put(env: mut {string: any}, name: string, value: any)
  env[name] = value
end

--- Loads one compiled module's Lua (the test tail already appended,
--- exactly the shape [`internal.build.test`] itself loads) and returns the table
--- `require` would hand the runner. Its environment holds the globals
--- the code reads (and no others, so a new one the generator reads is
--- added here), among them a `require` that gives the capture its
--- [`cosmic.sys`] and [`cosmic.fs`].
local function load_module(m: Module): {string:any}
  local modules: mut {string: any} = {}
  put(modules, "cosmic.sys", Sys)
  put(modules, "cosmic.fs", Fs)
  local env: mut {string: any} = {}
  put(env, "require", function(name: string): any
    local found = modules[name]
    assert(found ~= nil, "the module requires " .. name)
    return found
  end)
  put(env, "print", print)
  put(env, "assert", function(...: any): any...
    return assert(...)
  end)
  put(env, "must", function(...: any): any...
    return must(...)
  end)
  put(env, "error", error)
  put(env, "tostring", tostring)
  put(env, "string", string)
  put(env, "table", table)
  local chunk, load_err = load(assert(m.lua), "@" .. m.path, "t", env)
  assert(chunk ~= nil, "load failed: " .. tostring(load_err))
  return chunk() as {string:any} -- checked: cast_refused
end

local function fresh_tmp(): string
  local tmp, trouble = Fs.mkdtemp("cosmic-doctest-test-")
  assert(tmp ~= nil, "could not make a temp dir: " .. tostring(trouble))
  return tmp
end

local function test_an_output_matching_example_actually_passes()
  local root, write_trouble = write_fixture("match", matching_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil, "doc.guides.fixture was not among the compiled modules")
  assert(#m.tests == 1 and m.tests[1] == "test_1",
    "expected exactly test_1, got " .. table.concat(m.tests, ","))
  local mod = load_module(m)
  local fn = mod.test_1 as function(...: any): (any...) -- checked: cast_refused, map_field
  local ok, err = pcall(fn, fresh_tmp())
  assert(ok, "expected the matching example to pass, got: " .. tostring(err))
end

--- A guide under `doc/guides/internal/` is a guide too, for those working
--- on the tree: it is extracted and compiled as any guide, or its examples
--- would go unchecked. A Markdown file deeper than that is no guide.
local function test_a_guide_under_internal_is_a_test_of_its_own()
  local root = assert(write_fixture("internal", matching_doc))
  assert(Fs.mkdirs(root .. "/doc/guides/internal/deep"))
  assert(Fs.write(root .. "/doc/guides/internal/notes.md", matching_doc))
  assert(Fs.write(root .. "/doc/guides/internal/deep/far.md", matching_doc))
  local result = assert(compile_fixture(root))
  assert(find_module(result, "doc.guides.fixture") ~= nil, "a guide directly under doc/guides")
  local notes = assert(find_module(result, "doc.guides.internal.notes"), "a guide under doc/guides/internal")
  assert(notes.kind == "test", notes.kind)
  assert(find_module(result, "doc.guides.internal.deep.far") == nil, "a file below that is no guide")
  assert(Fs.remove_tree(root))
end

--- A guide's name holds no dot: the dot would read as a directory in its
--- module's name, where a guide's place says whether it is public, so the
--- guide would be taken for one below `doc/guides/` and silently not ship.
local function test_a_guide_named_with_a_dot_is_refused()
  local root = assert(write_fixture("dotted", matching_doc))
  assert(Fs.write(root .. "/doc/guides/v1.2.md", matching_doc))
  local result, trouble = compile_fixture(root)
  assert(result == nil and trouble:find("doc/guides/v1.2.md: a guide's name holds no dot", 1, true) ~= nil, trouble)
  assert(Fs.remove_tree(root))
end

--- The test the generator writes for an example with output (its capture of `print` among it) is code the new checker takes
--- with no ceiling to hold it. (The run of what it writes is the test above, in the suite's.)
local function test_an_output_matching_example_builds_with_the_new_checker_and_passes()
  local root, write_trouble = write_fixture("match-new", matching_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil and #m.tests == 1, "doc.guides.fixture was not compiled with its test")
  assert(assert(m.lua):find("__doctest_capture", 1, true) ~= nil, "the capture is not in the module")
end

local function test_a_tilde_fenced_example_actually_passes()
  local root, write_trouble = write_fixture("tilde", tilde_matching_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil, "doc.guides.fixture was not among the compiled modules")
  assert(#m.tests == 1 and m.tests[1] == "test_1",
    "expected a long tilde-fenced example to be extracted as test_1, got " ..
      table.concat(m.tests, ","))
  local mod = load_module(m)
  local fn = mod.test_1 as function(...: any): (any...) -- checked: cast_refused, map_field
  local ok, err = pcall(fn, fresh_tmp())
  assert(ok, "expected the tilde-fenced example to pass, got: " .. tostring(err))
end

local function test_an_output_mismatching_example_fails_clearly()
  local root, write_trouble = write_fixture("mismatch", mismatching_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil, "doc.guides.fixture was not among the compiled modules")
  local mod = load_module(m)
  local fn = mod.test_1 as function(...: any): (any...) -- checked: cast_refused, map_field
  local ok, err = pcall(fn, fresh_tmp())
  assert(not ok, "expected the mismatching example to fail")
  local message = tostring(err)
  assert(message:find("doc/guides/fixture.md", 1, true) ~= nil,
    "expected the failure to name the doc, got: " .. message)
  assert(message:find("did not match", 1, true) ~= nil,
    "expected the failure to say the output did not match, got: " .. message)
end

local function test_a_no_output_example_compiles_but_is_never_run()
  local root, write_trouble = write_fixture("compile-only", compile_only_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil, "doc.guides.fixture was not among the compiled modules")
  assert(#m.tests == 0, "expected no tests, got " .. tostring(#m.tests))
  assert(m.source:find("local function example_1", 1, true) ~= nil,
    "expected example_1 in the generated source:\n" .. m.source)
  -- `with_test_tail` appends a `return` only when `m.tests` is
  -- non-empty, so a module with none returns nothing at all: nothing
  -- outside this file could ever reach `example_1` to call it.
  local chunk, load_err = load(assert(m.lua), "@" .. m.path, "t")
  assert(chunk ~= nil, "load failed: " .. tostring(load_err))
  local produced: any = chunk()
  assert(produced == nil,
    "a module with no runnable examples should return nothing, got: " ..
      tostring(produced))
end

local function test_a_skip_block_compiles_and_defines_nothing()
  local root, write_trouble = write_fixture("skip", skip_doc)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result ~= nil, "compile failed: " .. tostring(trouble))
  local m = find_module(result, "doc.guides.fixture")
  assert(m ~= nil, "doc.guides.fixture was not among the compiled modules")
  assert(#m.tests == 0, "expected no tests, got " .. tostring(#m.tests))
  assert(m.source:find("skipped: intended", 1, true) ~= nil,
    "expected the skip's own reason in the generated source:\n" .. m.source)
end

--- An example calls the global `print`, whose output the generated test
--- catches at descriptor 1; an example that declares a `print` of its own
--- shadows the global, which is its author's to rename.
local function test_an_example_that_redeclares_print_is_refused()
  local redeclared = doc({
    "# Fixture",
    "",
    "```teal",
    "local print = function(_: string) end",
    'print("hello")',
    "```",
    "",
    "```output",
    "hello",
    "```",
  })
  local root, write_trouble = write_fixture("redeclared-print", redeclared)
  assert(root ~= nil, "could not write fixture: " .. tostring(write_trouble))
  local result, trouble = compile_fixture(root)
  assert(result == nil, "an example that redeclares print was accepted")
  -- in the words of the checker that refused it
  assert(trouble:find("variable `print` shadows the global `print`", 1, true) ~= nil, trouble)
end
