--- `cosmic compile` (cmd/cosmic/compile.tl, internal/build/compile_grammar.tl): files in the new checker's
--- grammar are lexed, parsed, scoped, lowered, checked and written as Lua, and the Lua is written despite type
--- errors, as for Teal. The grammar is named, never guessed.

local Driver = require("internal.build.driver")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local compile = require("cmd.cosmic.compile")
local Grammar = require("internal.build.compile_grammar")

Test.policy{ profiles = { "cosmic" } }

local record Ran
  mut code: integer
  mut out: string
  mut err: string
end

local type IsColor = function(string): boolean
local type Kinder = function(any): string

--- The directory of the test's files, which a run takes as `--root`.
local where: mut {string} = {}

--- One run of `cosmic compile` with `words`.
local function run(words: {string}): Ran
  local argv: mut {string} = { "compile", "--root", where[1] or "" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local ran: Ran = { code = -1, out = "", err = "" }
  ran.code = compile.run(argv, {
    out = function(text: string): boolean, string
      ran.out = ran.out .. text
      return true, ""
    end,
    err = function(line: string) ran.err = ran.err .. line .. "\n" end,
  })
  return ran
end

local function file(tmp: string, name: string, text: string): string
  where[1] = tmp
  local path = tmp .. "/" .. name
  assert(Fs.mkdirs((path:gsub("/[^/]*$", ""))))
  assert(Fs.write(path, text))
  return path
end

--- The Lua `text` runs as, and what it returns.
local function value_of(code: string): any
  local chunk = assert(load(code, "=compiled"))
  return chunk()
end

--- The module `name` of the files written to `dir`, run with a `require` that finds the others there.
local function module_of_dir(dir: string, name: string): any
  local env: mut {string: any} = {}
  local made: mut {string: any} = {}
  env["require"] = function(wanted: string): any -- checked: any_use
    if made[wanted] == nil then
      local text = (assert(Fs.read(dir .. "/" .. wanted .. ".lua")))
      made[wanted] = assert(load(text, "=" .. wanted, "t", env))()
    end
    return made[wanted]
  end
  setmetatable(env, { __index = _G }) -- checked: setmetatable_call, unchecked_binding
  local text = (assert(Fs.read(dir .. "/" .. name .. ".lua")))
  return assert(load(text, "=" .. name, "t", env))()
end

local function test_a_type_error_is_reported_and_the_lua_is_written_line_for_line(tmp: string)
  local path = file(tmp, "typed.tl", "local count = 1\n\nlocal s: string = count\nreturn s\n")
  local ran = run({ "--errors", path })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("typed.tl:3:", 1, true) and ran.err:find("(not_assignable)", 1, true), ran.err)
  assert(ran.err:find("1 type error", 1, true) and ran.err:find("written anyway", 1, true), ran.err)
  local lines: mut {string} = {}
  for line in (ran.out .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  assert(lines[1] == "local count = 1" and lines[3] == "local s = count" and lines[4] == "return s", ran.out)
  assert(value_of(ran.out) == 1)
end

local function test_the_count_alone_is_reported_without_errors(tmp: string)
  local path = file(tmp, "typed.tl", "local s: string = 1\nreturn s\n")
  local ran = run({ path })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("1 type error", 1, true) and ran.err:find("--errors", 1, true), ran.err)
  assert(not ran.err:find("typed.tl:1:", 1, true), ran.err)
end

--- A file compiled alone keeps the `require` of a type import it never reads as a value, as the fork writes it; only the build
--- that serves every module drops it ([`lang.codegen`]'s `served`, [`Pipeline.generate`]).
local function test_a_file_compiled_alone_keeps_the_require_of_an_import_it_never_reads(tmp: string)
  local path = file(tmp, "alone.tl", "local type _fs = require(\"cosmic.fs\")\nreturn 7\n")
  local ran = run({ path })
  assert(ran.code == 0, ran.err)
  assert(ran.out:find('local _fs = require("cosmic.fs")', 1, true) ~= nil, ran.out)
end

--- The forms the grammar adds are written as the Lua they mean.
local function test_the_forms_of_the_new_grammar_run_as_what_they_mean(tmp: string)
  local text = table.concat({
    "local enum Color",
    "  \"red\"",
    "  \"green\"",
    "end",
    "local function name(c: Color): string",
    "  return if c == \"red\" then \"warm\" else \"cool\" end",
    "end",
    "local out: {string} = {}",
    "for i = 1, 4 do",
    "  if i == 2 then continue end",
    "  out[#out + 1] = tostring(i)",
    "end",
    "local v: Color = \"green\"",
    "return name(v) .. table.concat(out, \",\")",
    "",
  }, "\n")
  local ran = run({ file(tmp, "forms.tl", text) })
  assert(ran.code == 0, ran.err)
  assert(value_of(ran.out) == "cool1,3,4", ran.out)
end

local function test_a_syntax_error_is_refused_naming_the_file_and_line_and_writes_nothing(tmp: string)
  local good = file(tmp, "good.tl", "return 1\n")
  local bad = file(tmp, "bad.tl", "local a = 1\nlocal b = = 2\nreturn a\n")
  local ran = run({ "-o", tmp .. "/out", good, bad })
  assert(ran.code == 4, ran.code)
  assert(ran.err:find("bad.tl:2:", 1, true) and ran.err:find("syntax error", 1, true), ran.err)
  assert(not ran.err:find("good.tl", 1, true), ran.err)
  assert(not assert(Fs.status(tmp .. "/out/good.lua")).exists and not assert(Fs.status(tmp .. "/out/bad.lua")).exists)
end

--- Teal's `T | nil` is a form the new grammar cuts, and the refusal says what to write.
local function test_a_form_the_grammar_cuts_is_a_syntax_error(tmp: string)
  local ran = run({ file(tmp, "cut.tl", "local x: string | nil = nil\nreturn x\n") })
  assert(ran.code == 4 and ran.out == "", ran.out)
  assert(ran.err:find("cut.tl:1:", 1, true) and ran.err:find("(nil_union)", 1, true), ran.err)
end

--- A text in the fork's forms is a syntax error, and one in the grammar's compiles.
local function test_a_text_in_the_forks_forms_is_a_syntax_error(tmp: string)
  local new_only = file(tmp, "new.tl", "for i = 1, 2 do\n  if i == 1 then continue end\nend\nreturn 1\n")
  local teal_only = file(tmp, "teal.tl", "local x: string | nil = nil\nreturn x\n")
  local as_new = run({ teal_only })
  assert(as_new.code == 4, as_new.err)
  assert(as_new.err:find("teal.tl:1:", 1, true), as_new.err)
  local fine = run({ new_only })
  assert(fine.code == 0, fine.err)
end

--- With no declaration file named, a module of the binary's own is the one it carries, as a standalone run types it: the
--- mistake after it is reported and nothing is called invalid.
local function test_a_cosmic_module_is_typed_from_the_binary_when_no_declaration_is_named(tmp: string)
  local text = "local Fs = require(\"cosmic.fs\")\nlocal data, _ = Fs.read(\"x\")\nlocal n: integer = data\nreturn n\n"
  local ran = run({ "--errors", file(tmp, "uses.tl", text) })
  assert(ran.code == 0, ran.err)
  assert(not ran.err:find("unchecked_binding", 1, true), ran.err)
  assert(ran.err:find("uses.tl:3:", 1, true) and ran.err:find("(not_assignable)", 1, true), ran.err)
  assert(ran.out:find("require(\"cosmic.fs\")", 1, true), ran.out)
end

--- Given a declaration file, a module of the binary's own is one the checker cannot declare: typed `invalid`, and said so.
local function test_a_cosmic_module_is_invalid_and_reported_beside_a_declaration_file(tmp: string)
  local decl = file(tmp, "std.d.tl", "--- @kind binding\nglobal print: function(...: any)\n")
  local text = "local Fs = require(\"cosmic.fs\")\nlocal data, _ = Fs.read(\"x\")\nlocal n: integer = data\nreturn n\n"
  local ran = run({ "--errors", decl, file(tmp, "uses.tl", text) })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("uses.tl:1:", 1, true) and ran.err:find("(unchecked_binding)", 1, true), ran.err)
  assert(ran.err:find("cosmic.fs", 1, true), ran.err)
  -- Nothing is typed from it, so the mistake after it is not reported on top: `invalid` is one report.
  assert(not ran.err:find("uses.tl:3:", 1, true), ran.err)
end

--- A cosmic module given as a file is the module the file names, and is checked from it.
local function test_a_cosmic_module_given_as_a_file_is_typed_from_it(tmp: string)
  local lib = file(tmp, "cosmic/tiny.tl",
    "local record Tiny\n  n: integer\nend\nreturn Tiny\n")
  local user = file(tmp, "user.tl",
    "local Tiny = require(\"cosmic.tiny\")\nlocal t: Tiny = { n = \"text\" }\nreturn t\n")
  local ran = run({ "--errors", "-o", tmp .. "/out", lib, user })
  assert(ran.code == 0, ran.err)
  assert(not ran.err:find("unchecked_binding", 1, true), ran.err)
  assert(ran.err:find("user.tl:2:", 1, true), ran.err)
end

local function test_a_require_nothing_names_says_how_to_fix_it(tmp: string)
  local ran = run({ "--errors", file(tmp, "main.tl", "local lib = require(\"lib\")\nreturn lib\n") })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("(require_unknown)", 1, true), ran.err)
  assert(ran.err:find("--root", 1, true) and ran.err:find("pass that file", 1, true), ran.err)
end

--- A file given is the module its path below the root names, whichever order the files come in.
local function test_a_require_of_a_given_file_is_typed_from_it_in_any_order(tmp: string)
  local lib = file(tmp, "pkg/lib.tl", "local record Box\n  n: integer\nend\nreturn Box\n")
  local main = file(tmp, "main.tl",
    "local Box = require(\"pkg.lib\")\nlocal b: Box = { n = \"text\" }\nreturn b\n")
  for _, order in ipairs({ { lib, main }, { main, lib } }) do
    local words: mut {string} = { "--errors", "-o", tmp .. "/out" }
    for _, path in ipairs(order) do
      words[#words + 1] = path
    end
    local ran = run(words)
    assert(ran.code == 0, ran.err)
    assert(ran.err:find("main.tl:2:", 1, true) ~= nil and not ran.err:find("require_unknown", 1, true), ran.err)
    assert(assert(Fs.status(tmp .. "/out/lib.lua")).exists and assert(Fs.status(tmp .. "/out/main.lua")).exists)
  end
end

--- The globals are the declaration files': one given, its global is declared; none given, a standalone run's are.
local function test_the_globals_are_those_the_declaration_files_declare(tmp: string)
  local decl = file(tmp, "std.d.tl", "--- @kind binding\nglobal shout: function(...: any)\n")
  local user = file(tmp, "user.tl", "shout(\"hi\")\nlocal record Done\nend\nreturn Done\n")
  local without = run({ "--errors", user })
  assert(without.code == 0, without.err)
  assert(without.err:find("user.tl:1:", 1, true) and without.err:find("(unknown_variable)", 1, true), without.err)
  local with = run({ "--errors", "-o", tmp .. "/out", decl, user })
  assert(with.code == 0, with.err)
  assert(not with.err:find("user.tl", 1, true), with.err)
  assert(with.err:find("std.d.tl: declares globals and types and has no Lua", 1, true), with.err)
  assert(assert(Fs.status(tmp .. "/out/user.lua")).exists and not assert(Fs.status(tmp .. "/out/std.lua")).exists)
end

--- A syntax error in a declaration file refuses the run, as one in a program does.
local function test_a_syntax_error_in_a_declaration_file_is_refused(tmp: string)
  local decl = file(tmp, "std.d.tl", "--- @kind binding\nglobal print: function(...: any\n")
  local user = file(tmp, "user.tl", "return 1\n")
  local ran = run({ "-o", tmp .. "/out", decl, user })
  assert(ran.code == 4, ran.err)
  assert(ran.err:find("std.d.tl:3:1: expected `)`", 1, true), ran.err)
  assert(not assert(Fs.status(tmp .. "/out/user.lua")).exists)
end

--- A declaration beside its source is refused, and so are two sources of one module: the program has one file for a module.
local function test_a_declaration_beside_its_source_and_two_sources_are_refused(tmp: string)
  local decl = file(tmp, "foo.d.tl", "local record Foo\n  n: integer\nend\nreturn Foo\n")
  local source = file(tmp, "foo.tl", "local record Foo\n  n: integer\nend\nlocal f: Foo = { n = 1 }\nreturn f\n")
  local ran = run({ "-o", tmp .. "/out", decl, source })
  assert(ran.code == 2, ran.err)
  assert(ran.err:find("is already the module foo", 1, true) ~= nil, ran.err)
  assert(not assert(Fs.status(tmp .. "/out/foo.lua")).exists)
  assert(Fs.mkdirs(tmp .. "/foo"))
  local nested = file(tmp, "foo/init.tl", "local n: integer = 1\nreturn n\n")
  local twice = run({ "-o", tmp .. "/out2", source, nested })
  assert(twice.code == 2, twice.err)
  assert(twice.err:find("both answer to import path 'foo'", 1, true), twice.err)
end

--- Two files that name each other's types: the one lowered first finds the other declared, not lowered.
local function test_a_cycle_between_given_files_names_each_others_types(tmp: string)
  local a = file(tmp, "a.tl", "local type B = require(\"b\")\nlocal record A\n  b: B?\nend\nreturn A\n")
  local b = file(tmp, "b.tl", "local type A = require(\"a\")\nlocal record B\n  a: A?\nend\nreturn B\n")
  local ran = run({ "--errors", "-o", tmp .. "/out", a, b })
  assert(ran.code == 0 and ran.err == "", ran.err)
  assert(assert(Fs.status(tmp .. "/out/a.lua")).exists and assert(Fs.status(tmp .. "/out/b.lua")).exists)
end

--- A file is lowered after the files it requires, whichever order they are given in: the value a module
--- returns is typed once the module is lowered, and a module named first can need it.
local function test_a_module_is_checked_against_the_files_it_requires_given_after_it(tmp: string)
  local main = file(tmp, "main.tl", "local f = require(\"lib\")\nlocal s: string = f()\nreturn s\n")
  local lib = file(tmp, "lib.tl", "local function f(): integer\n  return 1\nend\nreturn f\n")
  local ran = run({ "--errors", "-o", tmp .. "/out", main, lib })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("main.tl:2:", 1, true) and ran.err:find("(not_assignable)", 1, true), ran.err)
end

--- The Lua is written from what the checker concluded: `v is Color` of a local enum tests the value, not
--- only that it is a string.
local function test_a_test_for_an_enum_is_a_test_for_its_values(tmp: string)
  local text = table.concat({
    "local enum Color",
    "  \"red\"",
    "  \"green\"",
    "end",
    "local function is_color(v: string): boolean",
    "  return v is Color",
    "end",
    "return is_color",
    "",
  }, "\n")
  local ran = run({ file(tmp, "enum.tl", text) })
  assert(ran.code == 0, ran.err)
  local test = value_of(ran.out)
  assert(test is IsColor, "not a function") -- checked: is_on_record
  assert(test("red") == true and test("blue") == false)
end

--- What the generator does not write yet is a refusal, since the Lua would lack it.
local function test_a_form_the_generator_refuses_writes_no_lua(tmp: string)
  local text = "local record Outer\n  class Inner\n    n: integer\n  end\nend\nreturn Outer\n"
  local ran = run({ "-o", tmp .. "/out", file(tmp, "nested.tl", text) })
  assert(ran.code == 4, ran.code)
  assert(ran.err:find("the generator wrote no Lua", 1, true) and ran.err:find("(class_nested_refused)", 1, true), ran.err)
  assert(not assert(Fs.status(tmp .. "/out/nested.lua")).exists)
end

--- The errors of every stage are listed in the order of the source, whichever stage found them.
local function test_the_errors_of_every_stage_are_listed_in_source_order(tmp: string)
  local text = "local s: string = 1\nlocal list: {integer?} = {}\nreturn list\n"
  local ran = run({ "--errors", file(tmp, "order.tl", text) })
  assert(ran.code == 0, ran.err)
  local checked = ran.err:find("order.tl:1:", 1, true)
  local declared = ran.err:find("(array_of_optional)", 1, true)
  assert(checked ~= nil and declared ~= nil and checked < declared, ran.err)
end

--- No file is scoped, lowered or checked once any has a syntax error.
local function test_a_syntax_error_stops_before_any_other_stage(tmp: string)
  local made = Grammar.compile({
    { path = "a.tl", relative = "a.tl", text = "local s: string = 1\nreturn s\n", declaration = false },
    { path = "b.tl", relative = "b.tl", text = "local = 2\n", declaration = false },
  })
  assert(#made == 2)
  for _, compiled in ipairs(made) do
    assert(compiled.code == nil and #compiled.type_errors == 0, compiled.path .. " went past the syntax error")
    assert((#compiled.syntax_errors > 0) == (compiled.path == "b.tl"), compiled.path)
  end
  assert(tmp ~= "")
end

--- A name of another file that stands for a primitive is a test for that primitive: the generator reads one file
--- and cannot see the alias, so what the checker found reaches it.
local function test_a_test_for_an_alias_of_another_file_is_a_test_for_what_it_stands_for(tmp: string)
  local defs = file(tmp, "defs.tl", table.concat({
    "local record Defs",
    "  type Name = string",
    "  type Count = integer",
    "  type Flag = boolean",
    "  type Action = function(): integer",
    "end",
    "return Defs",
    "",
  }, "\n"))
  local use = file(tmp, "use.tl", table.concat({
    "local Defs = require(\"defs\")",
    "local type Local = Defs.Count",
    "local function kind(v: any): string",
    "  if v is Defs.Name then return \"name\" end",
    "  if v is Defs.Count then return \"count\" end",
    "  if v is Local then return \"never\" end",
    "  if v is Defs.Flag then return \"flag\" end",
    "  if v is Defs.Action then return \"action\" end",
    "  return \"other\"",
    "end",
    "return kind",
    "",
  }, "\n"))
  for _, defs_first in ipairs({ true, false }) do
    local first, second = defs, use
    if not defs_first then
      first, second = use, defs
    end
    local ran = run({ "-o", tmp .. "/out", first, second })
    assert(ran.code == 0, ran.err)
    local kind = module_of_dir(tmp .. "/out", "use")
    assert(kind is Kinder, "not a function") -- checked: is_on_record
    assert(kind("a") == "name" and kind(3) == "count" and kind(3.5) == "other" and kind(true) == "flag", "values")
    assert(kind(function(): integer return 1 end) == "action" and kind({ 1 }) == "other" and kind(nil) == "other", "others")
  end
end

--- A test the Lua cannot tell is refused, not written as a test for a table: `v is Circle` of a record would be
--- true of every table. A collection and a function type, whose Lua test is the right one, are only reported.
local function test_an_is_test_of_a_record_or_an_interface_is_refused_not_written_as_a_table_test(tmp: string)
  local shapes = file(tmp, "shapes.tl", table.concat({
    "local record Shapes",
    "  record Circle",
    "    r: integer",
    "  end",
    "  interface Round",
    "    r: integer",
    "  end",
    "end",
    "return Shapes",
    "",
  }, "\n"))
  local local_record = file(tmp, "local.tl", "local record Circle\n  r: integer\nend\n" ..
      "local function f(v: any): boolean\n  return v is Circle\nend\nreturn f\n")
  local imported = file(tmp, "imported.tl", "local Shapes = require(\"shapes\")\n" ..
      "local function f(v: any): boolean\n  return v is Shapes.Round\nend\nreturn f\n")
  for _, path in ipairs({ local_record, imported }) do
    local ran = run({ "-o", tmp .. "/out", shapes, path })
    assert(ran.code == 4, ran.err)
    assert(ran.err:find("the generator wrote no Lua", 1, true) and ran.err:find("(is_on_record)", 1, true), ran.err)
    assert(not assert(Fs.status(tmp .. "/out/" .. (path:match("([^/]*)%.tl$") or "") .. ".lua")).exists)
  end
  local tags = file(tmp, "tags.tl", "local function f(v: any): boolean\n  return v is {string: any} or v is function(): integer\nend\nreturn f\n")
  local ran = run({ "--errors", "-o", tmp .. "/ok", tags })
  assert(ran.code == 0, ran.err)
  assert(ran.err:find("(is_on_record)", 1, true), ran.err)
  local code = (assert(Fs.read(tmp .. "/ok/tags.lua")))
  assert(code:find('type(v) == "table"', 1, true) and code:find('type(v) == "function"', 1, true), code)
end

--- A class of another file cannot be tested here: its table is that file's local.
local function test_an_is_test_of_a_class_of_another_file_is_refused(tmp: string)
  local zoo = file(tmp, "zoo.tl", "local class Cat\n  lives: integer\nend\nreturn Cat\n")
  local user = file(tmp, "user.tl", "local Cat = require(\"zoo\")\nlocal function f(v: any): boolean\n  return v is Cat\nend\nreturn f\n")
  local ran = run({ "-o", tmp .. "/out", zoo, user })
  assert(ran.code == 4, ran.err)
  assert(ran.err:find("whose table this module cannot reach", 1, true), ran.err)
end

--- An enum of another file is a test for its values, as a local one is.
local function test_an_is_test_of_an_enum_of_another_file_tests_its_values(tmp: string)
  local defs = file(tmp, "colors.tl", "local record Colors\n  enum Color\n    \"red\"\n    \"green\"\n  end\nend\nreturn Colors\n")
  local user = file(tmp, "user.tl", "local Colors = require(\"colors\")\nlocal function f(v: string): boolean\n  return v is Colors.Color\nend\nreturn f\n")
  local ran = run({ "-o", tmp .. "/out", defs, user })
  assert(ran.code == 0, ran.err)
  local test = module_of_dir(tmp .. "/out", "user")
  assert(test is IsColor, "not a function") -- checked: is_on_record
  assert(test("red") == true and test("blue") == false)
end

local SHAPE <const> = table.concat({
  "local record Shape",
  "  w: integer",
  "  h: integer",
  "end",
  "function Shape.area(self: Shape, k?: integer): integer",
  "  return self.w * self.h * (k or 1)",
  "end",
  "function Shape.make(w: integer, h: integer): Shape",
  "  return { w = w, h = h }",
  "end",
  "local s = Shape.make(2, 3)",
  "assert(s:area() == 6 and s:area(2) == 12)",
  "return Shape",
}, "\n") .. "\n"

--- A function of a record that takes a value of it first is a method of its values: `v:m(...)` is the call of it on the
--- record's table, reached through the local that declares the record, a local that requires its module as a value, or a
--- `require` of the module where the file imports it as a type alone.
local function test_a_function_of_a_record_that_takes_its_value_first_is_a_method_of_its_values(tmp: string)
  local shape = file(tmp, "shape.tl", SHAPE)
  local valued = file(tmp, "valued.tl", "local Shape = require(\"shape\")\nlocal type S = require(\"shape\")\n" ..
      "local function f(s: S): integer\n  return s:area(10)\nend\nreturn f(Shape.make(1, 2))\n")
  local typed = file(tmp, "typed.tl", "local type S = require(\"shape\")\nlocal function f(s: S): integer\n" ..
      "  return s:area(10)\nend\nreturn f({ w = 2, h = 5 })\n")
  local ran = run({ "-o", tmp .. "/out", shape, valued, typed })
  assert(ran.code == 0, ran.err)
  local written = assert(Fs.read(tmp .. "/out/shape.lua"))
  assert(written:find("Shape.area(s, 2)", 1, true) ~= nil, written)
  assert(module_of_dir(tmp .. "/out", "valued") == 20)
  assert(assert(Fs.read(tmp .. "/out/valued.lua")):find("return Shape.area(s, 10)", 1, true) ~= nil)
  assert(assert(Fs.read(tmp .. "/out/typed.lua")):find("return require(\"shape\").area(s, 10)", 1, true) ~= nil)
  assert(module_of_dir(tmp .. "/out", "typed") == 100)
end

--- A read of the function as a field of a value is no method call: the value holds no such field.
local function test_a_function_of_a_record_read_as_a_field_of_its_value_is_refused(tmp: string)
  local shape = file(tmp, "shape.tl", SHAPE)
  local user = file(tmp, "user.tl", "local type S = require(\"shape\")\nlocal function f(s: S): function(S, integer): integer\n" ..
      "  return s.area\nend\nreturn f\n")
  local ran = run({ "--errors", "-o", tmp .. "/out", shape, user })
  assert(ran.err:find("(field_unknown)", 1, true) ~= nil and ran.err:find("call it as a method", 1, true) ~= nil, ran.err)
end

--- A record declared inside a function has no functions of its own, so a method call on its value finds none.
local function test_a_method_call_on_a_record_declared_in_a_function_is_refused(tmp: string)
  local user = file(tmp, "user.tl", table.concat({
    "local function make(): any",
    "  local record P",
    "    n: integer",
    "  end",
    "  function P.get(self: P): integer return self.n end",
    "  local p: P = { n = 1 }",
    "  return p:get()",
    "end",
    "return make()",
  }, "\n") .. "\n")
  local ran = run({ "--errors", "-o", tmp .. "/out", user })
  assert(ran.err:find("7:10: `P` has no field `get` (field_unknown)", 1, true) ~= nil, ran.err)
end

--- A build over `text`, the module `m`.
local function built(text: string): Driver.Build
  local build = Driver.new({ globals = {}, adjust = nil, external = {}, types = false })
  build:provide(Driver.files(Driver.index({ { "m.tl", text }, { "d.d.tl", "local record D\n  n: integer\nend\nreturn D\n" } },
    function(_file: string): boolean
      return false
    end)))
  return build
end

local function test_emit_writes_the_lua_of_a_module_checked_with_its_bodies_and_a_declaration_has_none()
  local build = built("local record R\n  n: integer\nend\nlocal r: R = { n = 1 }\nreturn r\n")
  local emitted = Grammar.emit(build, assert(build:result("m", true)))
  local code = emitted.code
  assert(code ~= nil and emitted.trouble == "" and type(value_of(code)) == "table")
  -- with no narrowed read the wraps add nothing
  assert(Grammar.emit(build, assert(build:result("m", true)), true).code == code)
  local none = Grammar.emit(build, assert(build:result("d", true)))
  assert(none.code == nil and none.trouble == "")
  -- a module whose bodies were not checked has none either
  local unchecked = built("return 1\n")
  assert(Grammar.emit(unchecked, assert(unchecked:result("m", false))).code == nil)
end

--- A build of `text` as the module `m` whose checker keeps the type of each node.
local function typed_build(text: string): Driver.Build
  local build = Driver.new({ globals = {}, adjust = nil, external = {}, types = true })
  build:provide(Driver.files(Driver.index({ { "m.tl", text } }, function(_file: string): boolean
    return false
  end)))
  return build
end

-- A module the checker found no error in takes what the type report says of a name, a call, a field and an index: one
-- that can be neither false nor nil makes its `if` expression `c and a or b`, and one that may be stays a function.
local function test_emit_takes_truthiness_from_the_type_report_of_a_module_with_no_error()
  local text = table.concat({
    "local record R",
    "  s: string",
    "  o: string?",
    "  b: boolean",
    "end",
    "local function g(): string return \"g\" end",
    "local function h(): string? return nil end",
    "local type V = (string | integer | boolean)?",
    "local function id(v: V): V return v end",
    "local function pick(c: boolean, r: R, n: integer, s: string?): V, V, V, V, V, V, V, V",
    "  return id(if c then r.s else \"d\" end), id(if c then g() else \"d\" end), id(if c then n else 0 end),",
    "    id(if c then (r.s) else \"d\" end), id(if c then r.o else \"d\" end), id(if c then r.b else true end),",
    "    id(if c then h() else \"d\" end), id(if c then s else \"d\" end)",
    "end",
    "return pick",
  }, "\n") .. "\n"
  local build = typed_build(text)
  local result = assert(build:result("m", true))
  assert(#result.errors == 0, if #result.errors > 0 then assert(result.errors[1]).msg else "" end)
  local written = assert(Grammar.emit(build, result).code)
  for _, plain in ipairs({ "c and r.s or \"d\"", "c and g() or \"d\"", "c and n or 0", "c and (r.s) or \"d\"" }) do
    assert(written:find(plain, 1, true) ~= nil, plain .. " in\n" .. written)
  end
  for _, held in ipairs({ "return (r.o)", "return (r.b)", "return (h())", "return (s)" }) do
    assert(written:find(held, 1, true) ~= nil, held .. " in\n" .. written)
  end
  -- The module returns `pick`, which the Lua around it calls.
  local called = "return (function()\n" .. written .. "\nend)()(true, { s = \"s\", b = false }, 3, nil)\n"
  local got = table.pack(assert(load(called, "=compiled"))())
  local want: {string} = { "s", "g", "3", "s", "nil", "false", "nil", "nil" }
  for i, v in ipairs(want) do
    assert(tostring(got[i]) == v, tostring(i) .. ": " .. tostring(got[i]))
  end
end

-- An error a marker holds may be a value that is nil where its type says it is not: a module with any error takes the
-- syntax alone.
local function test_emit_takes_the_syntax_alone_for_a_module_with_an_error()
  local text = "local m: {string: string} = {}\nlocal v: string = m[\"k\"]\nlocal function id(s: string?): string? return s end\n" ..
    "local function f(c: boolean): string?\n  return id(if c then v else \"d\" end)\nend\nreturn f(true)\n"
  local build = typed_build(text)
  local result = assert(build:result("m", true))
  assert(#result.errors > 0)
  local written = assert(Grammar.emit(build, result).code)
  assert(written:find("c and v or", 1, true) == nil, written)
  assert(value_of(written) == nil, tostring(value_of(written)))
end

-- A file writes an `if` expression only for a middle value that is never false. The generator is told so for every source, or
-- it writes a function called on the spot where a file writes `and` and `or`.
local function test_emit_tells_the_generator_what_is_never_false_of_an_if_expression()
  local text = "local n = 3\nlocal s: string = if n > 2 then \"v\" else \"z\" end\nreturn s\n"
  local plain = built(text)
  local written = assert(Grammar.emit(plain, assert(plain:result("m", true))).code)
  assert(written:find("function", 1, true) == nil, written)
  assert(value_of(written) == "v")
end
