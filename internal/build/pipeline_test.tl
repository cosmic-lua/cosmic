--- The tests of [`internal.build.pipeline`]: a module read, checked against its markers and written as Lua and bytecode by the
--- checker. The Lua is run, and compared with what the generator writes alone ([`lang.codegen`]) over the files of the tree.
local ShapeStub = require("internal.build.shape_stub")
local type Ast = require("lang.ast")
local Codegen = require("lang.codegen")
local CompileGrammar = require("internal.build.compile_grammar")
local Compiled = require("internal.cosmic.compiled")
local Ceilings = require("internal.build.ceilings")
local Driver = require("internal.build.driver")
local Hash = require("cosmic.hash")
local Fixture = require("internal.build.syntax_typed_fixture")
local Fs = require("cosmic.fs")
local Lexer = require("lang.lexer")
local Parser = require("lang.parser")
local Pipeline = require("internal.build.pipeline")
local Rewrite = require("lang.rewrite")
local code_identity = require("internal.build.code_identity")
local Programs = require("lang.check_programs")
local Scopes = require("lang.scopes")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Truthy = require("lang.truthy")
local type Types = require("lang.types")
local plans = require("internal.build.plans")
local importer = require("internal.build.importer")
local schema = require("internal.build.schema")
local standard_text = require("internal.build.standard_text")
local work = require("internal.build.work")

Test.policy{ grants = {
  { path = "core", letters = "r" }, { path = "lang/ast.tl", letters = "r" }, { path = "lang/types.tl", letters = "r" },
  { path = "cosmic/removed_example.tl", letters = "r" }, { path = "lang/stdlib.d.tl", letters = "r" },
  { path = "lang/prelude.d.tl", letters = "r" },
  { path = "internal/build/importer.tl", letters = "r" }, { path = "internal/build/plural.tl", letters = "r" },
  { path = "internal/build/bind.tl", letters = "r" }, { path = "internal/build/digest.tl", letters = "r" },
  { path = "internal/build/clock.tl", letters = "r" }, { path = "internal/build/assertions.tl", letters = "r" },
  { path = "internal/build/exit_status.tl", letters = "r" }, { path = "internal/build/key_parts.tl", letters = "r" },
  { path = "internal/build/positions.tl", letters = "r" },
} }

--- The standard library of the checker's own tests, as the globals of every module, and the `cosmic.*` modules the cases name;
--- `cosmic.untyped` returns nothing the checker has a type for.
local STANDARD <const>: mut {string: string} = ShapeStub.standard()
STANDARD["cosmic.untyped"] = "local t = { 1 }\nreturn t\n"

local function options(): Pipeline.Options
  return {
    globals = {
      sources = { Driver.declarations("std", "std.d.tl", Programs.library, {}) },
      adjust = function(_globals: {string: Scopes.Global}) end,
    },
    types = true, standard = Driver.stubs(STANDARD), project = nil,
  }
end

--- The marker of a module that returns a value no declaration describes, which the checker refuses and the programs
--- below, written to be run as Lua as well, do.
local EXPORT <const> = "checked: export_not_declared"

--- `source` with `marker` (`checked: any_use`) at the end of its last line, where a program here has the finding it holds.
local function marked(source: string, marker: string): string
  return (source:gsub("\n+$", "")) .. " -- " .. marker .. "\n"
end

--- The plan of the module `path` that is the file `file` of kind `kind`, as the stage plans one.
local function module_of(path: string, file: string, kind: string, source: string, tests: {string}): plans.Module
  return {
    path = path, file = file, kind = kind, source = source, source_hash = "", requires = {}, tests = tests,
    has_top_level_return = true, generated = false, key = "", graph_key = "", lua = "", inputs = nil,
  }
end

--- What the pipeline gives for one module `source` of the file `m.tl`; its markers are in its text.
local function generated(source: string, kind?: string, tests?: {string}): plans.Generated?, string
  local pipeline = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = kind or "module" }, options())
  return Pipeline.generate(module_of("m", "m.tl", kind or "module", source, tests or {}), pipeline)
end

--- The value the Lua of a module returns.
local function value_of(lua: string): any
  return assert(load(lua, "=m", "t"))()
end

local function test_a_module_is_checked_written_and_dumped_and_the_lua_and_the_bytecode_run()
  local source = "local record Box\n  n: integer\nend\nlocal function make(n: integer): Box\n  return { n = n }\nend\nreturn make(41).n + 1\n"
  local made = assert(generated(marked(source, EXPORT)))
  -- `make(41).n` reads the field of the file's own `Box`
  local read = made.references[1]
  assert(value_of(made.lua) == 42 and not made.refused and #made.references == 1 and read ~= nil and read.member == "Box.n")
  assert(assert(Compiled.load_binary(made.bytecode, "=m", {}))() == 42)
  assert(made.bytecode:sub(1, 4) == "\27Lua")
end

local function test_an_import_read_as_a_value_stays_a_require_and_one_never_read_is_not_loaded()
  local dep = "local record Dep\n  n: integer\nend\nlocal d: Dep = { n = 3 }\nreturn d\n"
  local function lua_of(plain: string): string
    local source = marked(plain, EXPORT)
    local pipeline = Pipeline.over({ { "dep.tl", dep }, { "m.tl", source } }, { ["dep.tl"] = "module", ["m.tl"] = "module" },
      options())
    local made, why = Pipeline.generate(module_of("m", "m.tl", "module", source, {}), pipeline)
    assert(made ~= nil, tostring(why))
    return made.lua
  end
  local kept = lua_of("local type Dep = require(\"dep\")\nreturn Dep.n\n")
  assert(kept:find('local Dep = require("dep")', 1, true) ~= nil, kept)
  local erased = lua_of("local type _dep = require(\"dep\")\nreturn 7\n")
  assert(erased:find("require", 1, true) == nil and value_of(erased) == 7, erased)
end

local function test_a_test_module_hands_its_tests_back_and_none_is_unused()
  local source = "local function test_a(): integer\n  return 1\nend\nlocal function test_b(): integer\n  return 2\nend\n"
  local made = assert(generated(source, "test", { "test_a", "test_b" }))
  assert(made.lua:find("\nreturn { test_a = test_a, test_b = test_b }\n", 1, true) ~= nil, made.lua)
  local tests = value_of(made.lua) as {string: function(): integer} -- checked: cast_refused
  assert(tests["test_a"]!() == 1 and tests["test_b"]!() == 2)
  -- the same module is not a test: its functions are unused
  local plain, why = generated(source)
  assert(plain == nil and why:find("unused_function", 1, true) ~= nil, tostring(why))
end

--- A module of `count` locals, each read, the record it returns the last.
local function locals_module(count: integer): string
  local uses: mut {string} = {}
  local lines: mut {string} = {}
  for index = 1, count - 1 do
    local name = "v" .. tostring(index)
    uses[#uses + 1] = "print(" .. name .. ")"
    lines[#lines + 1] = "local " .. name .. " = " .. tostring(index)
  end
  return table.concat(lines, "\n") .. "\n" .. table.concat(uses, "\n") .. "\nlocal record Kept\nend\nreturn Kept\n"
end

local function test_a_module_over_the_limit_on_main_locals_is_refused_with_its_file_and_count()
  local wide, why = generated(locals_module(181))
  assert(wide == nil and why:find("m.tl: the main chunk of its Lua holds 181 locals, over 180 ", 1, true) ~= nil, why)
  local edge, edge_why = generated(locals_module(180))
  assert(edge ~= nil, edge_why)
end

local function test_an_error_with_no_marker_is_refused_with_the_words_of_the_check_of_the_tree()
  local source = "local n: string = 1\nreturn n\n"
  local made, why = generated(source)
  assert(made == nil)
  assert(why:find("^m.tl: the compiler refused it\nm.tl:1:") ~= nil, why)
  assert(why:find("(not_assignable)", 1, true) ~= nil and
      why:find("m.tl: 1 error of not_assignable in its bodies on line 1, marked 0; follow the fix above rather than add a marker",
        1, true) ~= nil, why)
  -- the marker lets the module in, and the Lua is written line for line all the same
  local held = "local n: string = 1 -- checked: not_assignable\nreturn n\n"
  local held_made = assert(generated(held))
  assert(value_of(held_made.lua) == 1)
  -- a marker for another code holds nothing of it, and a marker whose finding is gone is refused as well
  local wrong, wrong_why = generated((held:gsub("not_assignable", "nil_not_allowed")))
  assert(wrong == nil and wrong_why:find("(not_assignable)", 1, true) ~= nil, tostring(wrong_why))
  -- a marker above what the line has is stale, which the check of the tree tells and the compile lets in
  assert(generated("local n: string = 1 -- checked: not_assignable*2\nreturn n\n") ~= nil)
end

local function test_an_unused_name_refuses_a_module_with_the_checkers_words()
  local made, why = generated(marked("local unused = 1\nreturn 2\n", EXPORT))
  assert(made == nil and why:find("^m.tl: the compiler refused it\nm.tl:1:7: ") ~= nil, tostring(why))
  assert(why:find("(unused_variable)", 1, true) ~= nil, why)
end

--- A program with no annotation, which is Lua as it stands, so that it can be run both ways.
local PROGRAMS <const>: {string} = {
  "local n = 3\nreturn n > 2 and \"big\" or \"small\"\n",
  "local n = 1\nreturn n > 2 and \"big\" or \"small\"\n",
  "local v = nil\nreturn true and v or \"dflt\"\n",
  "local f = false\nreturn f and 1 or 7\n",
  "local n = 0\nreturn n == 0 and n or 9\n",
  "local a = false\nlocal b = 5\nreturn a and 1 or b\n",
}

local function test_the_lua_the_pipeline_writes_answers_what_the_program_answers_as_lua()
  for _, program in ipairs(PROGRAMS) do
    local made, why = generated(marked(program, EXPORT .. ", and_ternary"))
    assert(made ~= nil, program .. tostring(why))
    local want = { assert(load(program, "=plain", "t"))() }
    local got = { value_of(made.lua) }
    assert(#got == #want and got[1] == want[1] and got[2] == want[2], program .. made.lua)
  end
end

local function test_an_if_expression_over_a_value_that_is_never_false_is_not_written_as_a_call()
  -- the middle is a cast to a string: no literal, so only what [`Truthy.never_false`] knows of it keeps the `and` and `or`
  local made = assert(generated("local n = 3\nlocal y: any = \"v\" -- checked: any_use\n" ..
      "local s: string = n > 2 and (y as string) or \"z\" -- checked: and_ternary, cast_refused\nreturn s\n", "example"))
  assert(made.lua:find("function", 1, true) == nil, made.lua)
  assert(value_of(made.lua) == "v")
end

local function test_a_record_the_build_describes_is_resolved_in_the_text_the_checker_reads_and_the_module_is_read_again()
  local source = table.concat({
    "local Shape = require(\"cosmic.shape\")",
    "local record R",
    "  n: integer",
    "end",
    "local S = Shape.record_of(\"R\")",
    "return S",
    "",
  }, "\n")
  -- the code the build splices in is well typed, so the splice adds no error to the module: what is left is its own
  local refused, why = generated(source)
  assert(refused == nil and why:find("(export_not_declared)", 1, true) ~= nil and
      why:find("nil_not_allowed", 1, true) == nil, tostring(why))
  source = marked(source, EXPORT)
  local pipeline = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, options())
  local made = assert(Pipeline.generate(module_of("m", "m.tl", "module", source, {}), pipeline))
  assert(made.lua:find("record_of(\"R\", ", 1, true) ~= nil, made.lua)
  -- the module is retired when it is written, and read again from the text it was given
  assert(pipeline.build:result("m", true) == nil)
  assert(assert(pipeline.build:parsed("m")).text == source)
  -- a module without such a call is read once, as it was
  local one = marked("return 1\n", EXPORT)
  local plain = Pipeline.over({ { "p.tl", one } }, { ["p.tl"] = "module" }, options())
  assert(Pipeline.generate(module_of("p", "p.tl", "module", one, {}), plain) ~= nil)
  assert(assert(plain.build:parsed("p")).text == one)
end

local function test_a_module_the_build_lacks_is_refused_by_name()
  local pipeline = Pipeline.over({ { "m.tl", "return 1\n" } }, {}, options())
  local made, why = Pipeline.generate(module_of("gone", "gone.tl", "module", "return 1\n", {}), pipeline)
  assert(made == nil and why == "gone.tl: the checker's build has no module gone", tostring(why))
end

--- Files of the tree with no class and no test of an enum, whose Lua the pipeline writes as the generator alone does.
local CORPUS <const>: {string} = {
  "internal/build/plural.tl", "internal/build/bind.tl", "internal/build/digest.tl", "internal/build/clock.tl", "internal/build/assertions.tl", "internal/build/exit_status.tl",
  "internal/build/key_parts.tl", "internal/build/positions.tl",
}

--- The Lua the generator writes of `source` alone, as the check of the tree has it: no module served, no globals, and
--- what an `if` expression holds that is never false: by `truthy`, the rule the pipeline gave the module, and the `types`
--- its tests are for (a parse of the same text numbers its nodes alike, so what the pipeline found of its parse holds for
--- this one).
local function alone(file: string, source: string, truthy: function(e: Ast.Exp): boolean, types?: {integer: Types.Type}): string
  local parsed = Parser.parse(Lexer.lex(source, file), file, "tl")
  assert(#parsed.errors == 0, file)
  return Codegen.generate(parsed.chunk, Scopes.build(parsed.chunk, file, {}), { truthy = truthy, types = types }).text
end

local function test_the_lua_over_the_files_of_the_tree_is_the_generators()
  local compared = 0
  local lines = 0
  for _, file in ipairs(CORPUS) do
    local source = assert(Fs.read(file))
    local pipeline = Pipeline.over({ { file, source } }, {}, options())
    local module = file:gsub("%.tl$", ""):gsub("/", ".")
    pipeline.build:lower({ module })
    local result = assert(pipeline.build:result(module, true))
    local emitted = CompileGrammar.emit(pipeline.build, result)
    local ours = assert(emitted.code, file .. ": " .. emitted.trouble)
    -- A module with no error takes the type report as well as the syntax ([`Truthy.typed`]).
    local truthy = if #result.errors == 0 then Truthy.typed(assert(result.checked).types) else Truthy.never_false end
    local oracle = alone(file, source, truthy, assert(result.lowered).types)
    assert(Codegen.compared(ours) == Codegen.compared(oracle), file .. " differs from the generator alone")
    compared = compared + 1
    for _ in ours:gmatch("\n") do
      lines = lines + 1
    end
  end
  assert(compared == #CORPUS and lines > 100, tostring(compared) .. " files, " .. tostring(lines) .. " lines")
  -- a difference planted in the Lua is told apart, in the line, in the order and in the count of lines
  local base = alone("internal/build/bind.tl", (assert(Fs.read("internal/build/bind.tl"))), Truthy.never_false)
  local planted: {string} = {
    (base:gsub("return", "return nil or", 1)), (base:gsub("\n", "\n\n", 1)), (base:gsub("^[^\n]*\n", "")),
  }
  for index, other in ipairs(planted) do
    assert(Codegen.compared(other) ~= Codegen.compared(base), "planted difference " .. tostring(index) .. " not told")
  end
end

local function test_the_options_of_cosmics_own_tree_are_its_declarations_and_a_project_holds_no_marker()
  local own = assert(Pipeline.options(".", true))
  assert(#own.globals.sources == 2)
  assert(own.types)
  assert(own.project == nil)
  -- A project's are the declarations the tool carries, which a worker's store of the modules a test reads does not: either the
  -- options are the project's, or the tool is told to boot again.
  local project, why = Pipeline.options("/nonexistent-project-root", false)
  if project == nil then
    assert(why:find("this tool carries no declarations of the standard library", 1, true) ~= nil, tostring(why))
  else
    assert(project.project == true and #project.globals.sources == 2)
  end
end

local function test_the_options_of_a_project_are_the_texts_it_is_given_and_no_ceiling()
  local project = Pipeline.project({ prelude = "do\n   global interface any\n   end\nend\n", stdlib = "do\nend\n" })
  assert(project.project == true and project.types)
  assert(#project.globals.sources == 2)
  local stdlib = assert(project.globals.sources[2])
  assert(stdlib.filename == "lang/stdlib.d.tl" and stdlib.module == "lang.stdlib")
end

local function test_a_lone_file_takes_the_declarations_the_tool_carries_and_no_ceiling()
  local lone, why = Pipeline.alone()
  if lone == nil then
    assert(why:find("this tool carries no declarations of the standard library", 1, true) ~= nil, tostring(why))
  else
    assert(lone.project == true and #lone.globals.sources == 2)
  end
end

local function test_a_lone_file_is_checked_with_no_ceiling_and_written_as_lua_that_runs()
  local made = assert(Pipeline.lone("script.tl", "local function twice(n: integer): integer\n  return n * 2\nend\nreturn twice(21)\n", options()))
  assert(value_of(made) == 42, made)
  -- what it returns is its entry point, which no declaration describes
  local entry = assert(Pipeline.lone("entry.tl", "return function(): integer\n  return 7\nend\n", options()))
  assert(entry:find("return function", 1, true) ~= nil, entry)
end

--- Lone files checked in one build ([`Pipeline.checked_alone_each`]) are each judged as that file alone is: what one
--- refuses, declares or returns says nothing of another, though they share what they read of the library.
local function test_lone_files_checked_in_one_build_are_each_answered_as_alone()
  local items: {{string}} = {
    { "a.tl", "local function twice(n: integer): integer\n  return n * 2\nend\nreturn twice(21)\n" },
    { "b.tl", "local n: string = 1\nreturn n\n" },
    { "c.tl", "local unused = 1\nreturn 2\n" },
    { "d.tl", "local function twice(n: string): string\n  return n .. n\nend\nreturn twice(\"a\")\n" },
    { "e.tl", "return twice(1)\n" },
    -- Alone it finds no module `lone2`; in the build `lone2` is another item's.
    { "f.tl", "local two = require(\"lone2\")\nreturn two\n" },
    { "g.tl", "local n: string = 1\nreturn n\n" },
  }
  -- The place, the code and the stage of each problem told, in one line.
  local function staged(made: Pipeline.Alone): string
    local keys: mut {string} = {}
    for _, line in ipairs(made.told) do
      local p = line.problem
      keys[#keys + 1] = if p ~= nil then p.stage .. ":" .. tostring(p.y) .. ":" .. tostring(p.x) .. ":" .. p.code else "-" end
    end
    return table.concat(keys, " ")
  end
  local each = Pipeline.checked_alone_each(items, options())
  assert(#each == #items)
  for i, item in ipairs(items) do
    local single = Pipeline.checked_alone(assert(item[1]), assert(item[2]), options())
    local together = assert(each[i])
    assert((single.code == nil) == (together.code == nil) and table.concat(single.lines, "\n") ==
        table.concat(together.lines, "\n") and staged(single) == staged(together),
      assert(item[1]) .. ": " .. table.concat(together.lines, "\n"))
  end
  assert(assert(each[6]).code == nil and table.concat(assert(each[6]).lines, "\n"):find("lone2", 1, true) ~= nil)
  assert(#Pipeline.checked_alone_each({}, options()) == 0)
  assert(assert(each[1]).code ~= nil and assert(each[4]).code ~= nil, "a file is refused for another's mistake")
  assert(assert(each[2]).code == nil and assert(each[3]).code == nil and assert(each[5]).code == nil)
end

local function test_a_lone_file_may_return_at_more_than_one_place()
  local made = assert(Pipeline.lone("exits.tl",
    "local n = 0\nif n == 0 then\n  return 3\nend\nreturn 4\n", options()))
  assert(value_of(made) == 3, made)
  -- the allowance is for the returns alone: the mistake beside them is told
  local refused, told = Pipeline.lone("exits.tl", "local n: string = 1\nif n == \"\" then\n  return 3\nend\nreturn 4\n",
    options())
  assert(refused == nil and told:find("(not_assignable)", 1, true) ~= nil and
      told:find("(export_not_declared)", 1, true) == nil, tostring(told))
end

local function test_a_lone_file_is_refused_for_an_error_an_unused_name_and_a_syntax_error_in_the_checkers_words()
  local code, why = Pipeline.lone("bad.tl", "local n: string = 1\nreturn n\n", options())
  assert(code == nil and why:find("^bad.tl:1:") ~= nil and why:find("(not_assignable)", 1, true) ~= nil, tostring(why))
  -- a file alone has no marker to add: its refusal never speaks of one, and counts no errors
  assert(why:find("marker", 1, true) == nil and why:find("1 error of", 1, true) == nil, why)
  local warned, warning = Pipeline.lone("warn.tl", "local unused = 1\nreturn 2\n", options())
  assert(warned == nil and warning:find("^warn.tl:1:7: ") ~= nil and warning:find("(unused_variable)", 1, true) ~= nil, tostring(warning))
  -- the entry point is the one error allowed: another beside it is told
  local both, told = Pipeline.lone("both.tl", "local n: string = 1\nreturn function(): integer\n  return n\nend\n", options())
  assert(both == nil and told:find("(not_assignable)", 1, true) ~= nil and told:find("(export_not_declared)", 1, true) == nil, tostring(told))
  -- a text that does not parse is told in the words of the translation
  local broken, syntax = Pipeline.lone("tuple.tl", "local t: {{string, integer}}\nreturn t\n", options())
  assert(broken == nil and syntax:find("^tuple.tl:1:") ~= nil and syntax:find("(tuple_type)", 1, true) ~= nil, tostring(syntax))
end

local function test_a_lone_file_keeps_an_import_it_never_reads_and_a_module_of_the_tree_does_not()
  local text = "local type _shape = require(\"cosmic.shape\")\nreturn 7\n"
  local kept = assert(Pipeline.lone("script.tl", text, options()))
  assert(kept:find("require(\"cosmic.shape\")", 1, true) ~= nil, kept)
  local served = assert(generated(marked(text, EXPORT)))
  assert(served.lua:find("require", 1, true) == nil, served.lua)
end

--- A project's error is listed without the marker it has not got, and cosmic's own with it.
local function test_a_project_is_told_its_errors_without_a_marker_to_add()
  local source = "local n: string = 1\nreturn n\n"
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local made, why = Pipeline.generate(module_of("m", "m.tl", "module", source, {}),
    Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, project))
  assert(made == nil)
  assert(why:find("(not_assignable)", 1, true) ~= nil and why:find("marker", 1, true) == nil and
      why:find("1 error of", 1, true) == nil, tostring(why))
  -- a project holds no marker: the text that marks the finding does not hold it
  local held_source = "local n: string = 1 -- checked: not_assignable\nreturn n\n"
  local still, still_why = Pipeline.generate(module_of("m", "m.tl", "module", held_source, {}),
    Pipeline.over({ { "m.tl", held_source } }, { ["m.tl"] = "module" }, project))
  assert(still == nil and still_why:find("(not_assignable)", 1, true) ~= nil, tostring(still_why))
  local _, own_why = generated(source)
  assert(own_why:find("1 error of not_assignable in its bodies on line 1, marked 0; follow the fix above rather than " ..
      "add a marker", 1, true) ~= nil, tostring(own_why))
end

--- The error-slot rules bind a project in the new mode: the fork holds only cosmic's own tree to them, and the pipeline holds
--- every module to them ([`Pipeline.generate`] does not ask whether the tree is cosmic's), as the owner decided: a project gets
--- the full checker.
local function test_a_project_is_held_to_the_error_slot_rules()
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local breach = table.concat({
    "local record M",
    "end",
    "function M.of(s: string): string, string",
    "  return s, \"\"",
    "end",
    "return M",
    "",
  }, "\n")
  local made, why = Pipeline.generate(module_of("m", "m.tl", "module", breach, {}),
    Pipeline.over({ { "m.tl", breach } }, { ["m.tl"] = "module" }, project))
  assert(made == nil and why:find("M.of: an exported function returns one result", 1, true) ~= nil, tostring(why))
  assert(why:find("marker", 1, true) == nil, tostring(why))
  -- a name nothing uses leaves every type known, so the breach is told beside it
  local both = breach:gsub("s: string%)", "s: string, spare: integer)")
  local _, both_why = Pipeline.generate(module_of("m", "m.tl", "module", both, {}),
    Pipeline.over({ { "m.tl", both } }, { ["m.tl"] = "module" }, project))
  assert(both_why:find("(unused_argument)", 1, true) ~= nil and
      both_why:find("M.of: an exported function returns one result", 1, true) ~= nil, both_why)
  -- the same function returning a value or a reason is held
  local fine = table.concat({
    "local record M",
    "end",
    "function M.of(s: string): string?, string",
    "  if s == \"\" then",
    "    return nil, \"empty\"",
    "  end",
    "  return s, \"\"",
    "end",
    "return M",
    "",
  }, "\n")
  local held, held_why = Pipeline.generate(module_of("m", "m.tl", "module", fine, {}),
    Pipeline.over({ { "m.tl", fine } }, { ["m.tl"] = "module" }, project))
  assert(held ~= nil, tostring(held_why))
end

--- Rule 10 holds the modules other code may require: a module private to its directory, beside the package's `init.tl`,
--- exports to the package alone and may answer two results; one that says `--- @public`, and one of a namespace (a
--- top-level directory with no `init.tl`), are held as any module is.
local function test_a_private_module_of_a_package_may_answer_two_results()
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local pair = table.concat({
    "local record M",
    "end",
    "function M.of(s: string): string, string",
    "  return s, \"\"",
    "end",
    "return M",
    "",
  }, "\n")
  local entry = "local record P\nend\nreturn P\n"
  local kinds = { ["p/init.tl"] = "module", ["p/m.tl"] = "module" }
  local held, held_why = Pipeline.generate(module_of("p.m", "p/m.tl", "module", pair, {}),
    Pipeline.over({ { "p/init.tl", entry }, { "p/m.tl", pair } }, kinds, project))
  assert(held ~= nil, tostring(held_why))
  local public = "--- @public\n" .. pair
  local made, why = Pipeline.generate(module_of("p.m", "p/m.tl", "module", public, {}),
    Pipeline.over({ { "p/init.tl", entry }, { "p/m.tl", public } }, kinds, project))
  assert(made == nil and why:find("M.of: an exported function returns one result", 1, true) ~= nil, tostring(why))
  -- A top-level directory with no `init.tl` is a namespace: its modules are open to every importer, and held.
  local open, open_why = Pipeline.generate(module_of("q.m", "q/m.tl", "module", pair, {}),
    Pipeline.over({ { "q/m.tl", pair } }, { ["q/m.tl"] = "module" }, project))
  assert(open == nil and open_why:find("M.of: an exported function returns one result", 1, true) ~= nil,
    tostring(open_why))
end

--- A boot names the code that compiles from the tree it stages, since the release that runs it carries another: the modules the
--- pipeline reaches, and no other, before the tree is parsed as after it.
local function test_the_code_that_compiles_is_named_from_the_staged_tree(tmp: string)
  local root = tmp .. "/named"
  local function write(path: string, text: string)
    assert(Fs.mkdirs(Fs.dirname(root .. "/" .. path)))
    assert(Fs.write(root .. "/" .. path, text))
  end
  write("internal/build/pipeline.tl", "local Reader = require(\"internal.build.reader\")\nreturn Reader\n")
  write("internal/build/reader.tl", "local Check = require(\"lang.check\")\nreturn Check\n")
  write("lang/check.tl", "return 1\n")
  write("internal/build/other.tl", "return 2\n")
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  local first = assert(code_identity.coded_of(handle.db, "basis"))
  assert(importer.derive(handle))
  assert(code_identity.coded_of(handle.db, "basis") == first, "a parse moved the identity")
  assert(#first == 64 and code_identity.coded_of(handle.db, "another basis") ~= first, "the basis is no part of the identity")
  local function again(path: string, text: string): string
    write(path, text)
    assert(work.stage(handle, { own = false }))
    assert(importer.derive(handle))
    return (assert(code_identity.coded_of(handle.db, "basis")))
  end
  -- a module the pipeline does not reach moves nothing; one it reaches, directly or not, moves it
  assert(again("internal/build/other.tl", "return 3\n") == first, "a module the pipeline does not reach moved the identity")
  assert(again("internal/build/reader.tl", "-- a comment\nlocal Check = require(\"lang.check\")\nreturn Check\n") == first,
    "a comment in a module the pipeline requires moved the identity")
  local reader = again("internal/build/reader.tl", "local Check = require(\"lang.check\")\nreturn Check, 1\n")
  assert(reader ~= first, "an edit to a module the pipeline requires did not move the identity")
  assert(again("lang/check.tl", "return 4\n") ~= reader, "an edit to a module it reaches through another did not move the identity")
  assert(work.close(handle))
  local bare = tmp .. "/bare"
  assert(Fs.mkdirs(bare))
  assert(Fs.write(bare .. "/a.tl", "return 1\n"))
  local other = assert(work.open(bare))
  assert(work.stage(other, { own = false }))
  local none, why = code_identity.coded_of(other.db, "basis")
  assert(none == nil and why:find("holds no internal/build/pipeline.tl", 1, true) ~= nil, why)
  assert(work.close(other))
end

--- A project's file of the fork's checker's name is a module of it like any other.
local function test_a_build_over_a_project_keeps_the_file_of_the_forks_name()
  local entries: {{string}} = { { "checker/tl.tl", "return 1\n" } }
  local project = Pipeline.over(entries, {}, Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" }))
  assert(project.build:parsed("checker.tl") ~= nil, "a project's checker/tl.tl is no module of it")
end

local function test_the_standard_library_the_tree_does_not_hold_is_the_binarys_own()
  local carried = Pipeline.carried()
  local source = assert(carried("cosmic.string"))
  assert(not source.checked and source.dialect == "tl" and source.filename == "cosmic/string.tl")
  -- the stub, which a project's checker reads in place of the source
  assert(source.text == assert(standard_text.of("cosmic.string")).text)
  assert(carried("not.a.module") == nil)
end

local function test_a_staged_project_is_built_from_its_inputs_and_compiles_to_what_the_pieces_say(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/doc/guides"))
  assert(Fs.write(root .. "/m.tl", table.concat({
    "local record M", "  double: function(integer): integer", "end",
    "local m: M = { double = function(n: integer): integer return n * 2 end }", "return m", "",
  }, "\n")))
  assert(Fs.write(root .. "/m_test.tl",
    "local m = require(\"m\")\nlocal function test_m()\n  assert(m.double(21) == 42)\nend\n"))
  assert(Fs.write(root .. "/doc/guides/g.md", "# g\n\n```teal\nlocal x = 1\nassert(x == 1)\n```\n"))
  local handle = assert(work.open(root))
  assert(work.stage(handle, { own = false }))
  assert(importer.derive(handle))
  local pipeline = assert(Pipeline.build(handle.db, options()))
  local modules = assert(plans.collect(handle.db))
  local seen: mut {string: boolean} = {}
  for _, m in ipairs(modules) do
    seen[m.path] = true
    if m.path == "m" or m.path == "m_test" then
      local made = assert(Pipeline.generate(m, pipeline))
      assert(#made.bytecode > 0)
      if m.path == "m" then
        assert((value_of(made.lua) as {string: function(integer): integer})["double"]!(21) == 42) -- checked: cast_refused
      else
        assert(made.lua:find("return { test_m = test_m }", 1, true) ~= nil)
      end
    end
  end
  assert(seen["m"] == true and seen["m_test"] == true and seen["doc.guides.g"] == true, "the guide is a module of the project")
  -- the guide is the test module its stage derived, named for its file
  local guide = assert(pipeline.build:parsed("doc.guides.g"))
  assert(guide.source.filename == "doc/guides/g.md" and guide.source.tests)
  assert(work.close(handle))
end

-- what the compile holds a module to besides the checker

--- The contract refusals of the compile for `source`: what it says of the module beyond the prelude's lines.
local function compile_says(source: string): string
  local text = Fixture.PRELUDE .. source .. "\nuse(get, put, name, pair, complain, lead, maybe, sget, log)\n"
  local made, why = generated(text, "module")
  assert(made == nil, "the compile accepts:\n" .. source)
  return why
end

--- A program after the fixture's prelude (which is 13 lines, so its own lines begin at 14) and what the compile says of it.
local record Refusal
  program: string
  says: string
end

local record Stubbed
  source: string
  stub: string
end

local record Expected
  source: string
  wanted: string
end

local DROPPED <const> = "get: its error slot is dropped (failure_dropped): bind both results, wrap it in assert(...), or return it whole"

--- Programs the contract rules refuse, each refused by the compile with exactly these words.
local REFUSALS <const>: {Refusal} = {
  { program = "local v = get()\nuse(v)", says = "m.tl:14:11: " .. DROPPED },
  {
    program = "put()",
    says = "m.tl:14:1: put: its failure is ignored (call_ignored): handle it, or discard both results on purpose: local _, _ = ...",
  },
  { program = "use(get(), 1)", says = "m.tl:14:5: " .. DROPPED },
  {
    program = "local function f(): integer?, string\n  local v, err = get()\n  if v == nil then return 0, err end\n  return v, ''\nend\nuse(f)",
    says = "m.tl:16:20: f: a failure returns nil beside its reason, never a value (failure_with_value): return nil beside the " ..
      "reason; a success's reason is \"\"",
  },
  {
    program = "local function f(): string?, integer\n  return nil, 127\nend\nuse(f)",
    says = "m.tl:14:1: f: a failure's reason is exactly a string; this second result is not (reason_not_string): declare it `string`, and " ..
      "return \"\" for it on success",
  },
  { program = "if get() then use(1) end", says = "m.tl:14:4: " .. DROPPED },
  { program = "use((get()))", says = "m.tl:14:6: " .. DROPPED },
}

local function test_the_compile_refuses_what_the_contract_rules_refuse_with_their_words()
  for _, case in ipairs(REFUSALS) do
    local got = compile_says(case.program)
    assert(got == case.says, "in:\n" .. case.program .. "\nthe compile says:\n" .. got .. "\nnot:\n" .. case.says)
  end
end

--- A module the checker refuses is told the breaches of the discipline in the same refusal, so that a second run is not
--- needed to meet them: those in the top-level statements the checker typed whole.
local function test_a_module_the_checker_refuses_is_told_its_breaches_in_the_same_refusal()
  local got = compile_says("local n: integer = 'x'\nlocal v = get()\nuse(v, n)")
  assert(got:find("m.tl: the compiler refused it", 1, true) == 1 and got:find("(not_assignable)", 1, true) ~= nil, got)
  assert(got:find("\nm.tl:15:11: get: its error slot is dropped (failure_dropped): bind both results", 1, true) ~= nil, got)
  -- A project's refusal holds them too.
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local source = table.concat({
    "local record M", "end", "function M.of(s: string): string, string", "  return s, \"\"", "end",
    "function M.n(): integer", "  return \"one\"", "end", "return M", "",
  }, "\n")
  local made, why = Pipeline.generate(module_of("m", "m.tl", "module", source, {}),
    Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, project))
  assert(made == nil and why:find("m.tl:7:", 1, true) ~= nil and
      why:find("m.tl:3:1: M.of: an exported function returns one result", 1, true) ~= nil, tostring(why))
end

--- A rule that read a place the checker gave no type would refuse code that keeps it: a reason handed to a function the
--- checker could not name, a call in a function the next edit changes. No breach is told of a top-level statement that
--- holds an error or a call with no function, nor are those calls counted, and none at all where a declaration is in error.
local function test_a_refused_module_is_told_no_breach_that_rests_on_what_the_checker_could_not_type()
  local unsound = {
    -- the function holds the error
    "local function f()\n  local n: integer = 'x'\n  local v = get()\n  use(v, n)\nend\nuse(f)",
    -- `nosuch` may take the reason
    "local v = nosuch(get())\nuse(v)",
    "local function f()\n  nosuch(get())\nend\nuse(f)",
    -- a declaration in error
    "local record R\n  x: Nosuch\nend\nlocal v = get()\nuse(v, R)",
  }
  for _, program in ipairs(unsound) do
    local got = compile_says(program)
    assert(got:find("m.tl: the compiler refused it", 1, true) == 1, got)
    assert(got:find("error slot", 1, true) == nil and got:find("its failure is ignored", 1, true) == nil and
        got:find("in its calls", 1, true) == nil and got:find("gave no function", 1, true) == nil,
      "in:\n" .. program .. "\nthe compile says:\n" .. got)
  end
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local source = "local function get(): integer?, string\n  return nil, 'none'\nend\nlocal v = nosuch(get())\nreturn v\n"
  local made, why = Pipeline.generate(module_of("m", "m.tl", "module", source, {}),
    Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, project))
  assert(made == nil and why:find("(unknown_variable)", 1, true) ~= nil, tostring(why))
  assert(why:find("error slot", 1, true) == nil and why:find("gave no function", 1, true) == nil, tostring(why))
end

local function test_a_unjudged_compile_keeps_a_breach_for_the_tool_it_builds_and_marks_it_refused()
  local text = Fixture.PRELUDE .. "local v = get()\nuse(v)\nuse(get, put, name, pair, complain, lead, maybe, sget, log)\n"
  local pipeline = Pipeline.over({ { "m.tl", text } }, { ["m.tl"] = "module" }, options())
  local m = module_of("m", "m.tl", "module", text, {})
  local kept = assert(Pipeline.generate(m, pipeline, false, false))
  assert(kept.refused and #kept.lua > 0)
  local pipeline_again = Pipeline.over({ { "m.tl", text } }, { ["m.tl"] = "module" }, options())
  local refused, why = Pipeline.generate(m, pipeline_again, false, true)
  assert(refused == nil and why:find("its error slot is dropped", 1, true) ~= nil, tostring(why))
end

local function test_a_refused_call_points_to_the_worked_example_when_the_docs_hold_it()
  local db = assert(schema.hold(assert(Sqlite.memory())))
  assert(db:run(
    "INSERT INTO modules (path, file, kind, source_hash, key, source, bytecode, tests) " ..
      "VALUES ('cosmic.fs', 'cosmic/fs.tl', 'module', '', '', '', '', '')"))
  assert(db:run(
    "INSERT INTO examples (module, name, text, file, line, source) " ..
      "VALUES ('cosmic.fs', 'generics_functions_returns', 'Calls.', 'cosmic/fs.tl', 9, 'local x = 1')"))
  assert(db:exec("INSERT INTO examples_fts(examples_fts) VALUES ('rebuild')"))
  local text = "local function f(a: integer): integer\n  return a\nend\nreturn f(1, 2)\n"
  local pipeline = Pipeline.over({ { "m.tl", text } }, { ["m.tl"] = "module" }, options())
  local m = module_of("m", "m.tl", "module", text, {})
  local bare, bare_why = Pipeline.generate(m, pipeline)
  assert(bare == nil and bare_why:find("(arity)", 1, true) ~= nil and not bare_why:find("see also", 1, true), tostring(bare_why))
  -- a module is written once by a build: this reads the same text in another
  local again = Pipeline.over({ { "m.tl", text } }, { ["m.tl"] = "module" }, options())
  local pointed, why = Pipeline.generate(m, again, false, true, function(): {Sqlite.Handle}, {boolean}
    return { db }, { false }
  end)
  assert(pointed == nil and why:find("(arity): ", 1, true) ~= nil and
      why:find(" -- see also: cosmic docs generics_functions_returns", 1, true) ~= nil, tostring(why))
end

local function test_a_test_or_an_example_or_a_generated_module_is_not_held_to_the_discipline()
  local text = Fixture.PRELUDE .. "local v = get()\nuse(v)\nuse(get, put, name, pair, complain, lead, maybe, sget, log)\n"
  for _, kind in ipairs({ "test", "example" }) do
    local made, why = generated(text, kind, if kind == "test" then { "test_none" } else {} end)
    assert(made ~= nil or why:find("error slot", 1, true) == nil, tostring(why))
  end
end

--- A call the checker gave no function is held by an `untyped` marker, and a type error by its own.
local function test_a_call_the_checker_could_not_type_is_held_by_its_untyped_marker()
  local source = "local sys = require(\"cosmic.untyped\") -- checked: unchecked_binding\nlocal v = sys.unlink(\"x\")\n" ..
    "return v -- checked: export_not_declared\n"
  local made, why = generated(source)
  assert(made == nil and why:find("1 error of call in its calls on line 2, marked 0", 1, true) ~= nil, tostring(why))
  local allowed, allowed_why = generated((source:gsub('sys.unlink%("x"%)', 'sys.unlink("x") -- untyped: call')))
  assert(allowed ~= nil, tostring(allowed_why))
end

--- What [`Pipeline.review`] returns tells an editor which lines are the checker's own problems and which only count them,
--- so it reads neither back out of their words.
local function test_a_review_gives_each_line_the_problem_or_the_count_it_tells()
  local function shape_of(source: string, project?: Pipeline.Options): string
    local pipeline = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, project or options())
    local out: mut {string} = {}
    for _, line in ipairs(Pipeline.review(module_of("m", "m.tl", "module", source, {}), pipeline)) do
      local p, count = line.problem, line.count
      if p ~= nil then
        assert(line.text:find("m.tl:" .. tostring(p.y) .. ":" .. tostring(p.x) .. ": " .. p.msg, 1, true) == 1, line.text)
        out[#out + 1] = p.stage .. " " .. p.code .. " " .. tostring(p.y)
      elseif count ~= nil then
        assert(line.text == Ceilings.counted(count), line.text)
        out[#out + 1] = tostring(count.count) .. " of " .. count.code .. " on " .. tostring(count.line)
      else
        out[#out + 1] = line.text
      end
    end
    return table.concat(out, ", ")
  end
  local bad = shape_of("local a: integer = \"x\"\nlocal unused = 1\nreturn a -- checked: export_not_declared\n")
  assert(bad == "checked not_assignable 1, 1 of not_assignable on 1, checked unused_variable 2, 1 of unused_variable on 2", bad)
  local broken = shape_of("local a = = 1\n")
  assert(broken:find("^syntax [%l_]+ 1") ~= nil, broken)
  local untyped = shape_of("local sys = require(\"cosmic.untyped\") -- checked: unchecked_binding\n" ..
      "local v = sys.unlink(\"x\")\nreturn v -- checked: export_not_declared\n")
  assert(untyped == "build call 2, 1 of call on 2", untyped)
  -- The build's own refusals: a breach of the discipline, and what a project may not say.
  local breach = shape_of(Fixture.PRELUDE .. "local v = get()\nuse(v)\nuse(get, put, name, pair, complain, lead, maybe, sget, log)\n")
  assert(breach == "build failure_dropped 14", breach)
  local project = Pipeline.project({ prelude = "do\nend\n", stdlib = "do\nend\n" })
  local refused = shape_of("local a = package\nlocal b: any = a\nreturn b\n", project)
  assert(refused:find("build project_refusal 1", 1, true) ~= nil, refused)
  assert(shape_of("local n: integer = 1\nreturn n\n") == "")
end

--- The module of a guide is written from the guide, so its lines are none of the guide's: each line that refuses it, a count of
--- any stage among them, names the guide's own line, or says it is about what is written around the examples.
local function test_a_guide_is_refused_at_the_guide_s_own_lines()
  local source = table.concat({
    "-- Generated by internal.build.doctest from doc/guides/g.md.",
    "local helper: integer = \"x\"",
    "local function test_g(tmp: string)",
    "  local _ = tmp",
    "  -- doc 40 5",
    "  local a: integer = \"y\"",
    "  local b = 1",
    "  local b = 2",
    "  print(a, b, helper, later)",
    "  local later = 3",
    "end",
    "-- line test_g 39",
    "test_g(\"\")", "" }, "\n")
  local file = "doc/guides/g.md"
  local pipeline = Pipeline.over({ { file, source, "doc.guides.g" } }, { [file] = "test" }, options())
  local m: plans.Module = {
    path = "doc.guides.g", file = file, kind = "test", source = source, source_hash = "", requires = {}, tests = { "test_g" },
    has_top_level_return = false, generated = true, key = "", graph_key = "", lua = "", inputs = nil,
  }
  local made, why = Pipeline.generate(m, pipeline)
  assert(made == nil, "a guide with errors is refused")
  local helpers = " of the helpers internal/build/doctest/generate.tl adds,"
  for _, want in ipairs({
      ":42:7: variable `b` shadows the variable `b` declared at 41:7 ", ": 1 error of shadows in its scopes on line 42,",
      ": the helpers internal/build/doctest/generate.tl adds to every guide, generated line 2:25: `\"x\"` is `string`",
      ": 1 error of not_assignable in its bodies on generated line 2" .. helpers,
      ":40:20: `\"y\"` is `string`", ": 1 error of not_assignable in its bodies on line 40,", ":41:7: unused variable b", ":43:21: `later` is used before",
  }) do
    assert(why:find("\n" .. file .. want, 1, true) ~= nil, want .. "\nis not in\n" .. why)
  end
  assert(why:find("declared at 44:7", 1, true) ~= nil and why:find("(line 44)", 1, true) ~= nil, why)
end

local function test_a_standard_library_module_is_held_to_its_stub()
  local source = table.concat({ "local record Box", "  n: integer", "  more: string", "end", "return Box", "" }, "\n")
  local stub = table.concat({ "local record Box", "  n: integer", "end", "return Box", "" }, "\n")
  local entries: {{string}} = { { "cosmic/box.tl", source } }
  local kinds: {string: string} = { ["cosmic/box.tl"] = "module" }
  local pipeline = Pipeline.over(entries, kinds, options(), { ["cosmic.box"] = stub })
  local m = module_of("cosmic.box", "cosmic/box.tl", "module", source, {})
  m.stub = { text = stub, pruned = true }
  local made, why = Pipeline.generate(m, pipeline)
  assert(made == nil and why:find("cosmic/box.tl: the stub a project's checker reads in its place", 1, true) == 1, tostring(why))
  assert(why:find("Box", 1, true) ~= nil, tostring(why))
  -- a stub that keeps every statement is no stub
  local unpruned = module_of("cosmic.box", "cosmic/box.tl", "module", source, {})
  unpruned.stub = { text = source, pruned = false }
  local whole, whole_why = Pipeline.generate(unpruned, Pipeline.over(entries, kinds, options(), { ["cosmic.box"] = stub }))
  assert(whole == nil and whole_why:find("its stub keeps every statement", 1, true) ~= nil, tostring(whole_why))
  -- a run that does not judge keeps the compile for the tool it builds, marked
  local kept = assert(Pipeline.generate(m, Pipeline.over(entries, kinds, options(), { ["cosmic.box"] = stub }), false, false))
  assert(kept.refused)
  -- the stub that types the module as its source does holds it
  local fine = module_of("cosmic.box", "cosmic/box.tl", "module", source, {})
  fine.stub = { text = source, pruned = true }
  local held = assert(Pipeline.generate(fine, Pipeline.over(entries, kinds, options(), { ["cosmic.box"] = source })))
  assert(not held.refused)
end

--- The Lua of the module `first` and then of the module `second`, written in that order by one build, or why the build refuses it.
local function written_in_order(first: string, first_text: string, second: string, second_text: string): string, string
  local entries: {{string}} = { { first .. ".tl", first_text }, { second .. ".tl", second_text } }
  local kinds: {string: string} = { [first .. ".tl"] = "module", [second .. ".tl"] = "module" }
  local pipeline = Pipeline.over(entries, kinds, options())
  local one, why_one = Pipeline.generate(module_of(first, first .. ".tl", "module", first_text, {}), pipeline)
  local two, why_two = Pipeline.generate(module_of(second, second .. ".tl", "module", second_text, {}), pipeline)
  if one == nil or two == nil then
    return "refused: " .. tostring(why_one), "refused: " .. tostring(why_two)
  end
  return one.lua, two.lua
end

local SHAPE_HEAD <const> = "local Shape = require(\"cosmic.shape\")\n"

--- Modules that declare a record, ask for its spec and hold a local of the type of another module: `a` and `b` require each
--- other, and `top` requires `mid`.
local RA <const> = SHAPE_HEAD .. "local type Other = require(\"b\")\nlocal record RA\n  n: integer\nend\n" ..
  "local spec = Shape.record_of(\"RA\")\nlocal held: Other? = nil\nif spec.name == \"\" or held ~= nil then\n  error(\"no spec\")\nend\nreturn RA\n"
local RB <const> = SHAPE_HEAD .. "local type Other = require(\"a\")\nlocal record RB\n  n: integer\nend\n" ..
  "local spec = Shape.record_of(\"RB\")\nlocal held: Other? = nil\nif spec.name == \"\" or held ~= nil then\n  error(\"no spec\")\nend\nreturn RB\n"
local WRAP <const> = SHAPE_HEAD .. "local record Wrap\n  n: integer\nend\nlocal spec = Shape.record_of(\"Wrap\")\n" ..
  "if spec.name == \"\" then\n  error(\"no spec\")\nend\nreturn Wrap\n"
local OWN <const> = SHAPE_HEAD .. "local type Other = require(\"mid\")\nlocal record Own\n  n: integer\nend\n" ..
  "local spec = Shape.record_of(\"Own\")\nlocal held: Other? = nil\nif spec.name == \"\" or held ~= nil then\n  error(\"no spec\")\nend\nreturn Own\n"

local function test_modules_that_require_one_another_and_each_resolve_a_record_are_each_resolved()
  -- the second module is read in the closure of the first, and still gets its spec
  local a, b = written_in_order("a", RA, "b", RB)
  assert(a:find("record_of(\"RA\", ", 1, true) ~= nil, a)
  assert(b:find("record_of(\"RB\", ", 1, true) ~= nil, b)
  local b_first, a_second = written_in_order("b", RB, "a", RA)
  assert(b_first:find("record_of(\"RB\", ", 1, true) ~= nil, b_first)
  assert(a_second:find("record_of(\"RA\", ", 1, true) ~= nil, a_second)
end

local function test_a_module_that_resolves_a_record_is_resolved_though_the_module_that_requires_it_was_written_first()
  -- `top` is written first, and the closure it is read with holds `mid`, which has a call of its own to resolve
  local top, mid = written_in_order("top", OWN, "mid", WRAP)
  assert(top:find("record_of(\"Own\", ", 1, true) ~= nil, top)
  assert(mid:find("record_of(\"Wrap\", ", 1, true) ~= nil, mid)
end

local function test_a_module_is_written_once_by_a_build_and_asked_twice_it_says_why()
  local source = "local record Box\n  n: integer\nend\nlocal b: Box = { n = 1 }\nreturn b\n"
  local pipeline = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, options())
  local m = module_of("m", "m.tl", "module", source, {})
  assert(Pipeline.generate(m, pipeline) ~= nil)
  local again, why = Pipeline.generate(m, pipeline)
  assert(again == nil and why:find("m.tl: this build has written the module already: a build writes each module once", 1, true) == 1,
    tostring(why))
end

local function test_a_module_asked_for_before_the_module_it_requires_is_written_as_in_the_other_order()
  local dep = "local record Dep\n  n: integer\nend\nlocal d: Dep = { n = 3 }\nreturn d\n"
  local user = "local Dep = require(\"dep\")\nlocal n: integer = Dep.n\nlocal record Out\n  n: integer\nend\nlocal o: Out = { n = n }\nreturn o\n"
  local entries: {{string}} = { { "dep.tl", dep }, { "user.tl", user } }
  local kinds: {string: string} = { ["dep.tl"] = "module", ["user.tl"] = "module" }
  --- The Lua of `path` (the file `path`.tl) written by `pipeline`.
  local function lua_of(pipeline: Pipeline.Built, path: string, text: string): string
    local made, why = Pipeline.generate(module_of(path, path .. ".tl", "module", text, {}), pipeline)
    assert(made ~= nil, tostring(why))
    return made.lua
  end
  local first = Pipeline.over(entries, kinds, options())
  local dep_first = lua_of(first, "dep", dep)
  local user_second = lua_of(first, "user", user)
  local second = Pipeline.over(entries, kinds, options())
  local user_first = lua_of(second, "user", user)
  local dep_second = lua_of(second, "dep", dep)
  assert(dep_first == dep_second and user_second == user_first)
end

--- The stubs of the standard library are those made of each source whether the stage's stored stubs
--- ([`Pipeline.Built.stored`]) are given or not, for a module whose stub is pruned, one that keeps every statement
--- (no declaration spells what it returns) and one that does not parse; and a stored stub is taken by the hash of
--- its very source.
local function test_the_stored_stubs_give_the_stubs_the_sources_would()
  local box = table.concat({ "local record Box", "  n: integer", "end", "local function f(): integer return 1 end",
    "return Box", "" }, "\n")
  local loose = "local x = 1\nprint(x)\n"
  local broken = "local record Bad\n  n: integer\n"
  local entries: {{string}} = { { "cosmic/box.tl", box }, { "cosmic/loose.tl", loose }, { "cosmic/broken.tl", broken } }
  local kinds: {string: string} = { ["cosmic/box.tl"] = "module", ["cosmic/loose.tl"] = "module",
    ["cosmic/broken.tl"] = "module" }
  local function texts_of(stubs: {string: Driver.Source}): {string: string}
    local out: mut {string: string} = {}
    for module, source in pairs(stubs) do
      out[module] = source.text
    end
    return out
  end
  local made = texts_of(Pipeline.stubs_of(Pipeline.over(entries, kinds, options())))
  local box_stub = assert(made["cosmic.box"], "the pruned module has a stub")
  assert(box_stub:find("local function f", 1, true) == nil, box_stub)
  assert(made["cosmic.loose"] == nil and made["cosmic.broken"] == nil)
  local stored = Pipeline.over(entries, kinds, options())
  stored.stored[Hash.hex_sha256(box)] = { text = box_stub, pruned = true }
  stored.stored[Hash.hex_sha256(loose)] = { text = loose, pruned = false }
  local from_stored = texts_of(Pipeline.stubs_of(stored))
  for _, module in ipairs({ "cosmic.box", "cosmic.loose", "cosmic.broken" }) do
    assert(from_stored[module] == made[module], module .. ": " .. tostring(from_stored[module]))
  end
  -- What is stored for a source's hash is what is taken: the source is not read again.
  local other = Pipeline.over(entries, kinds, options())
  other.stored[Hash.hex_sha256(box)] = { text = "local record Box\nend\nreturn Box\n", pruned = true }
  local taken = texts_of(Pipeline.stubs_of(other))
  assert(taken["cosmic.box"] == "local record Box\nend\nreturn Box\n", tostring(taken["cosmic.box"]))
end

local function test_a_standard_library_module_asked_for_before_the_stub_module_it_requires_is_held_to_its_stub()
  local a = table.concat({ 'local Box = require("cosmic.b")', "local record A", "  b: Box", "end", "return A", "" }, "\n")
  local b = table.concat({ "local record Box", "  n: integer", "end", "return Box", "" }, "\n")
  local entries: {{string}} = { { "cosmic/a.tl", a }, { "cosmic/b.tl", b } }
  local kinds: {string: string} = { ["cosmic/a.tl"] = "module", ["cosmic/b.tl"] = "module" }
  local stubs: {string: string} = { ["cosmic.a"] = a, ["cosmic.b"] = b }
  local pipeline = Pipeline.over(entries, kinds, options(), stubs)
  local ma = module_of("cosmic.a", "cosmic/a.tl", "module", a, {})
  ma.stub = { text = a, pruned = true }
  local mb = module_of("cosmic.b", "cosmic/b.tl", "module", b, {})
  mb.stub = { text = b, pruned = true }
  -- `cosmic.a` requires `cosmic.b`, which its stub check lowers: `cosmic.b` is then asked for, and is held to its stub as well
  local made_a, why_a = Pipeline.generate(ma, pipeline)
  assert(made_a ~= nil, tostring(why_a))
  local made_b, why_b = Pipeline.generate(mb, pipeline)
  assert(made_b ~= nil, tostring(why_b))
end

local function test_a_stub_that_types_a_module_otherwise_than_its_source_is_refused()
  local cases: {Stubbed} = {
    {
      source = "local record Box\n  n: integer\n  more: string\nend\nreturn Box\n",
      stub = "local record Box\n  n: integer\nend\nreturn Box\n",
    },
    {
      source = "local record Box\n  f: function(string): integer\nend\nreturn Box\n",
      stub = "local record Box\n  f: function(string): string\nend\nreturn Box\n",
    },
    {
      source = "local record Box\n  record Inner\n    x: integer\n  end\n  inner: Inner\nend\nreturn Box\n",
      stub = "local record Box\n  record Inner\n    x: string\n  end\n  inner: Inner\nend\nreturn Box\n",
    },
    {
      source = "local record Box\n  items: {integer}\nend\nreturn Box\n",
      stub = "local record Box\n  items: {string}\nend\nreturn Box\n",
    },
    {
      source = "local record Box\n  n: integer\nend\nreturn Box\n",
      stub = "local record Box\n  n: integer\n  extra: boolean\nend\nreturn Box\n",
    },
  }
  for _, case in ipairs(cases) do
    local source, stub = case.source, case.stub
    local entries: {{string}} = { { "cosmic/box.tl", source } }
    local kinds: {string: string} = { ["cosmic/box.tl"] = "module" }
    local m = module_of("cosmic.box", "cosmic/box.tl", "module", source, {})
    m.stub = { text = stub, pruned = true }
    local made, why = Pipeline.generate(m, Pipeline.over(entries, kinds, options(), { ["cosmic.box"] = stub }))
    assert(made == nil and why:find("the stub a project's checker reads in its place", 1, true) ~= nil, "accepted:\n" .. stub)
  end
end

local function test_the_record_field_uses_of_a_module_are_found_through_the_types_the_checker_gave()
  local entries: {{string}} = {
    { "cosmic/shape_of.tl", table.concat({
      "local record Shape", "  record Point", "    x: integer", "  end", "  origin: function(): Shape.Point", "end",
      "function Shape.origin(): Shape.Point", "  return { x = 0 }", "end", "return Shape", "" }, "\n") },
    { "user.tl", table.concat({
      'local Shape = require("cosmic.shape_of")', "local p = Shape.origin()", "return p.x + 1 -- " .. EXPORT, "" }, "\n") },
  }
  local pipeline = Pipeline.over(entries, { ["cosmic/shape_of.tl"] = "module", ["user.tl"] = "module" },
    options())
  local user = assert(entries[2])
  local m = module_of("user", "user.tl", "module", assert(user[2]), {})
  local made = assert(Pipeline.generate(m, pipeline))
  -- `Shape.origin` through the require alias (the syntactic half finds it too) and `p.x` through the value it made
  local origin, use = made.references[1], made.references[2]
  assert(#made.references == 2 and origin ~= nil and origin.member == "origin" and origin.line == 2 and use ~= nil and
      use.module == "cosmic.shape_of" and use.member == "Point.x" and use.line == 3, tostring(#made.references) .. " uses")
end

local function test_a_record_test_is_written_as_the_fork_writes_it_for_the_tree_and_refused_for_a_program_without_a_marker()
  -- an array beside the record is a table no tag tells from it
  local source = "local record R\n  n: integer\nend\nlocal function f(v: R | {string}): boolean\n  if v is R then\n" ..
    "    return v.n > 0\n  end\n  return false\nend\nreturn f\n"
  local held = source:gsub("if v is R then", "if v is R then -- checked: is_on_record", 1)
  local made = assert(generated(marked(held, EXPORT)))
  assert(made.lua:find('if type(v) == "table" then', 1, true) ~= nil, made.lua)
  local f = value_of(made.lua) as function(any): boolean -- checked: cast_refused
  assert(f({ n = 1 }) == true)
  -- the marker is held: a test no marker holds is refused
  local over, why = generated(marked(source, EXPORT))
  assert(over == nil and why:find("(is_on_record)", 1, true) ~= nil, tostring(why))
  -- the one table a value may be is told by its kind, with no marker, and written as the test above is
  local lone = source:gsub("R | {string}", "R | string", 1)
  local told = assert(generated(marked(lone, EXPORT)))
  assert(told.lua:find('if type(v) == "table" then', 1, true) ~= nil, told.lua)
end

local function test_into_answers_the_records_type_and_no_annotation_can_say_another()
  local function with_annotation(annotation: string): string
    return table.concat({
      'local Shape = require("cosmic.shape")',
      "local record R",
      "  n: integer",
      "end",
      "local record Other",
      "  s: string",
      "end",
      'local S = Shape.record_of("R")',
      "local got, err: " .. annotation .. "?, string? = S:into({ n = 1 })",
      'local other: Other = { s = "x" }',
      "local function show(a: R?, b: string, c: Other): string",
      "  return tostring(a) .. b .. c.s",
      "end",
      "return show(got, tostring(err), other) -- " .. EXPORT,
      "",
    }, "\n")
  end
  local options_of = options()
  local function compiled(annotation: string): plans.Generated?, string
    local source = with_annotation(annotation)
    local pipeline = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, options_of)
    return Pipeline.generate(module_of("m", "m.tl", "module", source, {}), pipeline)
  end
  local made, trouble = compiled("R")
  assert(made ~= nil, tostring(trouble))
  local other, refusal = compiled("Other")
  assert(other == nil, "a spec built from R answered an Other")
  assert(refusal:find("Other", 1, true) ~= nil and refusal:find("R", 1, true) ~= nil, tostring(refusal))
end

local function test_a_program_refused_for_its_types_is_refused_with_the_checkers_words_through_the_renderer()
  local programs: {Expected} = {
    { source = "local n: string = 1\nreturn n\n", wanted = "(not_assignable)" },
    { source = "local function f(a: integer): integer\n  return a\nend\nreturn f(1, 2)\n", wanted = "(arity)" },
    { source = "return undefined_name\n", wanted = "(unknown_variable)" },
    { source = "local record R\n  n: integer\nend\nlocal r: R = { n = 1 }\nreturn r.m\n", wanted = "(field_unknown)" },
    { source = "local unused = 1\nreturn 2\n", wanted = "(unused" },
    { source = "local x: integer = \"a\"\nreturn x\n", wanted = "(not_assignable)" },
    { source = "local function f(a: integer): string\n  return a\nend\nreturn f(1)\n", wanted = "(not_assignable)" },
    { source = "local t: {string} = { 1 }\nreturn t\n", wanted = "(not_assignable)" },
    { source = "local function f(a: string): integer\n  return #a\nend\nreturn f(1)\n", wanted = "(not_assignable)" },
    { source = "local s: string? = nil\nreturn #s\n", wanted = "(nil_not_allowed)" },
    { source = "local record R\n  n: integer\nend\nlocal r: R = { n = 1, m = 2 }\nreturn r\n", wanted = "(literal_unknown)" },
  }
  for _, case in ipairs(programs) do
    local source, wanted = case.source, case.wanted
    local made, why = generated(source)
    assert(made == nil, "the compile accepts:\n" .. source)
    -- the renderer's layout: the file, the line, the column, the words, the code and the fix
    assert(why:find("^m.tl: the compiler refused it\nm.tl:%d+:%d+: .+ %([%w_]+%): ") ~= nil, why)
    assert(why:find(wanted, 1, true) ~= nil, "expected " .. wanted .. " in:\n" .. why)
  end
end

--- A finding after a call the build completes is told at its place in the file, not in the text with the call completed: an
--- error, the place a message names, and the problem beside the line.
local function test_a_finding_after_a_completed_call_is_told_at_the_files_column()
  local head = "local Shape = require(\"cosmic.shape\")\nlocal record R\n  n: integer\nend\n"
  local call = 'local spec = Shape.record_of("R") '
  --- The refusal of `line` after the call, built as a module of a tree and checked lone.
  local function refused(line: string, wanted: string, column: integer)
    local source = head .. call .. line .. "\nreturn spec.name\n"
    local place = "m.tl:5:" .. tostring(column) .. ": "
    local made, why = generated(source)
    assert(made == nil and why:find(place .. wanted, 1, true) ~= nil, place .. wanted .. "\n" .. why)
    local lone = Pipeline.checked_alone("m.tl", source, options())
    local told = table.concat(lone.lines, "\n")
    assert(lone.code == nil and told:find(place .. wanted, 1, true) ~= nil, place .. wanted .. "\n" .. told)
  end
  local bad = 'local bad: integer = "x"'
  refused(bad, "", #call + (bad:find('"x"', 1, true) or 0))
  refused("local unused = 1", "", #call + #"local " + 1)
  local lone = Pipeline.checked_alone("m.tl", head .. call .. bad .. "\nreturn spec.name\n", options())
  local problem = assert(assert(lone.told[1]).problem)
  assert(problem.y == 5 and problem.x == #call + (bad:find('"x"', 1, true) or 0) and problem.stage == "checked" and
      problem.code == "not_assignable", assert(lone.told[1]).text)
  local twice = "local a = 1 local a = 2 print(a)"
  local at = "declared at 5:" .. tostring(#call + #"local " + 1)
  local _, why = generated(head .. call .. twice .. "\nreturn spec.name\n")
  assert(why:find(at, 1, true) ~= nil, at .. "\n" .. why)
  -- The place of a type a message names in parentheses.
  local nested = "local record Q record In end end local v: In? = nil print(v, Q)"
  local home = "nested in `Q` (5:" .. tostring(#call + (nested:find("In end", 1, true) or 0)) .. ")"
  local _, says = generated(head .. call .. nested .. "\nreturn spec.name\n")
  assert(says:find(home, 1, true) ~= nil, home .. "\n" .. says)
  -- What a project's refusal names.
  local whole = "local p = package print(p)"
  local source = head .. call .. whole .. "\nreturn spec.name\n"
  local plain = options()
  local made, refusal = Pipeline.generate(module_of("m", "m.tl", "module", source, {}),
    Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" },
      { globals = plain.globals, types = true, standard = plain.standard, project = true }))
  local kept = "m.tl:5:" .. tostring(#call + #"local p = " + 1) .. ": `package` holds"
  assert(made == nil and refusal:find(kept, 1, true) ~= nil, kept .. "\n" .. refusal)
end

--- Whether an error is in a body or in the `return` is judged in the text the tree was read from: a call completed before it
--- on its line does not move it out of either.
local function test_an_error_after_a_completed_call_is_in_the_body_or_the_return_it_is_in()
  local head = "local Shape = require(\"cosmic.shape\")\nlocal record R\n  n: integer\nend\n"
  local call = 'local spec = Shape.record_of("R") '
  local got = compile_says(head .. call .. "local function f() nosuch() end\nlocal v = get()\nuse(v, f, spec)")
  assert(got:find("m.tl: the compiler refused it", 1, true) == 1 and
      got:find("\nm.tl:19:11: get: its error slot is dropped", 1, true) ~= nil, got)
  --- Whether the interface of the module `source`, which is refused, stands.
  local function stands(source: string): boolean
    local built = Pipeline.over({ { "m.tl", source } }, { ["m.tl"] = "module" }, options())
    local made, why = Pipeline.generate(module_of("m", "m.tl", "module", source, {}), built)
    assert(made == nil and why:find("not_assignable", 1, true) ~= nil, why)
    return built.standing["m"] == true
  end
  local bad = 'local n: integer = "x" '
  assert(stands(head .. call .. "local r: R = { n = 1 } local function f() " .. bad .. "print(n, spec) end f() return r\n"),
    "an error in a body leaves the interface")
  assert(not stands(marked(head .. "local function f(r: R): R return r end\n" .. call ..
      "print(spec) return f({ n = \"x\" })", EXPORT)),
    "an error in the return is one of the interface")
end

--- The options of [`options`] with one more module of the library, `cosmic.box`, for a kept checker to lower once.
local function boxed(): Pipeline.Options
  local texts: mut {string: string} = {}
  for name, text in pairs(STANDARD) do
    texts[name] = text
  end
  texts["cosmic.box"] = "local record Box\n  n: integer\n  make: function(n: integer): Box\nend\n" ..
    "Box.make = function(n: integer): Box\n  return { n = n, make = Box.make }\nend\nreturn Box\n"
  local made = options()
  return { globals = made.globals, types = made.types, standard = Driver.stubs(texts), project = made.project }
end

--- A text alone whose every syntax error has a fix that moves no token is told what the checker says once they are fixed, by
--- a check made once and by a kept one; one with any other syntax error is told its syntax errors.
local function test_a_text_alone_is_checked_past_the_syntax_errors_whose_fix_is_a_respelling()
  local text = "local t = { 1; 2 }\nif #t != 2 then print(nosuch) end\n"
  local kept = Pipeline.kept_alone("snippet.tl", boxed())
  for _, made in ipairs({ Pipeline.checked_alone("snippet.tl", text, boxed()), kept:check(text), kept:check(text, true) }) do
    local said = table.concat(made.lines, "\n")
    assert(made.code == nil and #made.lines >= 4, said)
    assert(said:find("snippet.tl:1:14: ", 1, true) == 1 and said:find("\nsnippet.tl:2:7: ", 1, true) ~= nil and
        said:find("\nsnippet.tl: with each fix above written in, the checker refuses this too\nsnippet.tl:2:23: `nosuch`", 1, true) ~= nil,
      said)
  end
  -- told once where one check is made of another: of a name bound without its require, and of a call to splice
  local lax = boxed()
  lax.lax = true
  local wrapped = "local Shape = require(\"cosmic.shape\")\nlocal record Wrap\n  n: integer\nend\n" ..
    "local spec = Shape.record_of(\"Wrap\")\nprint(spec)\n" .. text
  for _, given in ipairs({ text .. "print(Box.make(1))\n", wrapped }) do
    for _, how in ipairs({ boxed(), lax }) do
      local again = Pipeline.kept_alone("snippet.tl", how)
      for _, made in ipairs({ Pipeline.checked_alone("snippet.tl", given, how), again:check(given), again:check(given, true) }) do
        local said = table.concat(made.lines, "\n")
        local _, headings = said:gsub("with each fix above", "")
        local _, findings = said:gsub("`nosuch` is not declared", "")
        assert(headings == 1 and findings == 1, said)
      end
    end
  end
  local implied = Pipeline.checked_alone("snippet.tl", "local t = { 1; 2 }\nprint(#t, Box.make(1))\n", boxed())
  assert(#assert(implied.implicit) == 1, "the module a repaired text names is not listed")
  -- a declaration file is read as one: what only it refuses has no repair
  local declared = Pipeline.checked_alone("m.d.tl", "local x = 1\nlocal record M\n  f: function(a: integer,)\nend\nreturn M\n", boxed())
  assert(not table.concat(declared.lines, "\n"):find("with each fix above", 1, true), table.concat(declared.lines, "\n"))
  local whole = Pipeline.checked_alone("snippet.tl", "local t = { 1; 2 }\nprint(#t)\n", boxed())
  assert(#whole.lines == 1, table.concat(whole.lines, "\n"))
  local broken = Pipeline.checked_alone("snippet.tl", text .. "local x = = 1\n", boxed())
  assert(#broken.lines == 3 and not table.concat(broken.lines, "\n"):find("nosuch", 1, true), table.concat(broken.lines, "\n"))
end

--- A kept checker ([`Pipeline.kept_alone`]) judges each text as [`Pipeline.checked_alone`] judges it alone, whatever it
--- checked before: what one text declares, refuses or returns says nothing of the next.
local function test_a_kept_checker_answers_each_text_as_it_is_answered_alone()
  local texts: {string} = {
    "local function twice(n: integer): integer\n  return n * 2\nend\nreturn twice(21)\n",
    "local n: string = 1\nreturn n\n",
    "local Box = require(\"cosmic.box\")\nreturn Box.make(4).n\n",
    "local unused = 1\nreturn 2\n",
    "local function twice(n: string): string\n  return n .. n\nend\nreturn twice(\"a\")\n",
    "return twice(1)\n",
    "local Box = require(\"cosmic.box\")\nreturn Box.make(\"x\").n\n",
    "local x = require(\"lone\")\nreturn x\n",
    "local x = = 1\n",
    "global counted: integer = 3\nreturn counted\n",
    "return counted\n",
    "local Box = require(\"cosmic.box\")\nreturn Box.make(5).n + 1\n",
    "local Shape = require(\"cosmic.shape\")\nlocal record Wrap\n  n: integer\nend\nlocal spec = Shape.record_of(\"Wrap\")\n" ..
      "return spec.kind\n",
    "return 1\n",
    "local Shape = require(\"cosmic.shape\")\nlocal spec = Shape.record_of(\"Nothing\")\nreturn spec.kind\n",
    "local Shape = require(\"cosmic.shape\")\nlocal record Wrap\n  n: integer\nend\nlocal spec = Shape.record_of(\"Wrap\")\n" ..
      "return spec.kind\n",
  }
  local kept = Pipeline.kept_alone("snippet.tl", boxed())
  for round = 1, 2 do
    for i, text in ipairs(texts) do
      local single = Pipeline.checked_alone("snippet.tl", text, boxed())
      local made = kept:check(text)
      local where = tostring(round) .. "." .. tostring(i) .. ": " .. table.concat(made.lines, "\n") .. "\nalone:\n" ..
        table.concat(single.lines, "\n")
      assert((made.code == nil) == (single.code == nil), where)
      assert(table.concat(made.lines, "\n") == table.concat(single.lines, "\n"), where)
      assert(made.code == single.code, where)
    end
  end
end

--- What a kept checker lowered of the library stays lowered: a text that requires only what an earlier one did lowers its
--- own module and no other.
local function test_a_kept_checker_lowers_the_library_once()
  local kept = Pipeline.kept_alone("snippet.tl", boxed())
  assert(kept:lowerings() == 0)
  local first = kept:check("local Box = require(\"cosmic.box\")\nreturn Box.make(1).n\n")
  assert(first.code ~= nil, table.concat(first.lines, "\n"))
  local lowered = kept:lowerings()
  assert(lowered >= 2, "the text and cosmic.box")
  local text = "local Box = require(\"cosmic.box\")\nreturn Box.make(2).n * 10\n"
  local second = kept:check(text)
  assert(second.code ~= nil and second.code == Pipeline.checked_alone("snippet.tl", text, boxed()).code,
    table.concat(second.lines, "\n"))
  assert(kept:lowerings() == lowered + 1, "the text alone, not cosmic.box: " .. tostring(kept:lowerings() - lowered))
end

--- [`Pipeline.implied`] checks the text again with the requires it adds before the first line, after a `#!` line where
--- there is one, and tells the second check's edits and messages at the text's own places. The check here is a stand-in
--- that refuses the word `bad`, as the checker would with a rewrite, wherever it stands in the text it is given. Each
--- message names, twice as `shadows` does, the first `bad` past the first line: a place on another line than its own.
local function test_the_edits_of_an_implied_require_are_told_at_the_texts_places()
  local function check(text: string): Pipeline.Alone
    local places: mut {{integer}} = {}
    local at = 1
    while true do
      local offset = text:find("bad", at, true)
      if offset == nil then
        break
      end
      local before = text:sub(1, offset - 1)
      local _, newlines = before:gsub("\n", "")
      places[#places + 1] = { offset, newlines + 1, offset - (before:match(".*\n()") or 1) + 1 }
      at = offset + 3
    end
    local named = "?"
    for _, p in ipairs(places) do
      if named == "?" and p[2]! > 1 then
        named = tostring(p[2]) .. ":" .. tostring(p[3])
      end
    end
    local told: mut {Driver.Told} = {}
    local edits: mut {Rewrite.Edit} = {}
    for _, p in ipairs(places) do
      local offset, y, x = p[1]!, p[2]!, p[3]!
      local msg = "`bad` is refused, declared at " .. named .. "; rename it (declared at " .. named .. ")"
      told[#told + 1] = { text = "f.tl:" .. tostring(y) .. ":" .. tostring(x) .. ": " .. msg, file = "f.tl", problem = {
        stage = "checked", code = "c", msg = msg, fix = "", y = y, x = x, offset = offset, length = 3, removed = false } }
      edits[#edits + 1] = { code = "c", y = y, x = x, offset = offset, length = 3, before = "", after = "" }
    end
    return Pipeline.refused(told, edits)
  end
  local function implied(text: string): Pipeline.Alone
    local made = Pipeline.refused({ { text = "f.tl:1:1: `Json` is not declared", file = "f.tl" } }, nil,
      { { "Json", "cosmic.json" } })
    return Pipeline.implied(made, "f.tl", text, check)
  end
  -- The second check's edits and messages, told at the text's places, are what a check of the text alone gives.
  local function same(text: string)
    local by_itself = check(text)
    local got = implied(text)
    local edits = assert(got.edits)
    local want = assert(by_itself.edits)
    assert(#edits == #want, tostring(#edits))
    for i, e in ipairs(edits) do
      local w = want[i]!
      assert(e.offset == w.offset and e.y == w.y and e.x == w.x, text .. ": " .. tostring(e.offset) .. " " ..
          tostring(e.y) .. ":" .. tostring(e.x) .. ", where " .. tostring(w.offset) .. " " .. tostring(w.y) .. ":" .. tostring(w.x))
    end
    -- The problems beside the lines are at the text's places too.
    for i, line in ipairs(by_itself.told) do
      local w, p = assert(line.problem), assert(assert(got.told[i]).problem)
      assert(p.offset == w.offset and p.y == w.y and p.x == w.x and p.msg == w.msg, text .. ": " .. p.msg .. " at " ..
          tostring(p.y) .. ":" .. tostring(p.x))
    end
    assert(#got.lines == #by_itself.lines, tostring(#got.lines))
    for i, line in ipairs(got.lines) do
      assert(line == by_itself.lines[i], line .. ", where " .. tostring(by_itself.lines[i]))
    end
  end
  -- A rewrite after a `#!` line, on the line the requires go on, and one on the next line past the width of the
  -- requires, whose message names the place on the line before.
  same("#!/usr/bin/env cosmic\nprint(Json.quote(bad))\nprint(\"a text long enough to pass the requires\", bad)\n")
  -- A `#!` line that ends with CRLF is kept whole.
  same("#!/usr/bin/env cosmic\r\nprint(Json.quote(bad))\r\n")
  -- A rewrite within the `#!` line stays where it is.
  same("#!/usr/bin/bad cosmic\nprint(Json.quote(bad))\n")
  -- Without a `#!` line, the requires go on line 1.
  same("print(Json.quote(bad))\nprint(\"a text long enough to pass the requires\", bad)\n")
  -- A text of only a `#!` line: with no line after it, nothing is added and the refusal stands; with an empty one, the
  -- requires go on it and the text is taken.
  local only = implied("#!/usr/bin/env cosmic")
  assert(only.lines[1] == "f.tl:1:1: `Json` is not declared" and only.edits == nil, only.lines[1])
  local empty = implied("#!/usr/bin/env cosmic\n")
  assert(#empty.lines == 0 and #assert(empty.edits) == 0, empty.lines[1])
end
