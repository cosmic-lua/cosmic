--- `cosmic test --check-types` end to end for the declared parameters and return values of a function: a project's source
--- is read, checked and written by the new checker, each function with typed parameters begins with a check of them and
--- each `return` of a declared list checks its values ([`lang.boundary_checks`]), and the tool's worker runs the tests with the hook that records a value of another kind
--- ([`internal.build.test_worker`]'s `install_checks`). A violation is reported at the line of the caller in the summary and in the working
--- database's `type_violations`, as kind "parameter" (a value returned, at the `return`, as kind "return", and a field
--- written, at the write, as kind "field", and a typed local, as kind "local"), and fails nothing, since the project declares it outside cosmic/ (a parameter declared there
--- fails the test, [`internal.build.boundary_hook_test`]); a correct call reports nothing.
---
--- The project is compiled by the tool the test starts, in the new mode.
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local nested_test_fixture = require("internal.build.nested_test_fixture")
local CheckedRunFixture = require("internal.build.checked_run_fixture")

--- The program itself, which this test starts; it carries the declarations of the standard library.
Test.policy{ profiles = { "cosmic" }, grants = {
  { path = "o/bin", letters = "rx" },
} }

--- The module under test: `take` declares a string and an optional integer, `half` an integer, `boxed` an integer it
--- writes to a record's integer field, `owned` an instance of a class of the module, and `loose` an `any` and a variadic,
--- which no check is made of.
local LIB <const> = table.concat({
  "local function take(name: string, count?: integer): string",
  "  return tostring(name) .. tostring(count)",
  "end",
  "",
  "local function half(n: integer): integer",
  "  return n // 2",
  "end",
  "",
  "local function loose(a: any, ...: integer): any",
  "  return a",
  "end",
  "",
  "local record Box",
  "  mut count: integer",
  "end",
  "",
  "local function boxed(n: integer): Box",
  "  local box: Box = { count = 0 }",
  "  box.count = n",
  "  local kept, other: integer, integer = box.count, 1",
  "  local most = math.max(box.count, other)",
  "  return if most == kept then box else { count = 0 } end",
  "end",
  "",
  "local function apply(f: function(string): string): string",
  "  local call = assert(load(\"local f = ...; local said = f(7); return said\", \"=apply_sender\"))",
  "  return tostring(call(f))",
  "end",
  "",
  "local class Own",
  "  n: integer",
  "end",
  "",
  "local function owned(own?: Own): integer?",
  "  return if own ~= nil then own.n else nil end",
  "end",
  "",
  "local function sound(): integer?",
  "  return owned({ n = 3 })",
  "end",
  "",
  "local Kin = require(\"kin\")",
  "",
  "local record Lib",
  "  take: function(string, count?: integer): string",
  "  half: function(integer): integer",
  "  loose: function(any, ...: integer): any",
  "  boxed: function(integer): Box",
  "  apply: function(function(string): string): string",
  "  owned: function(own?: Own): integer?",
  "  sound: function(): integer?",
  "  kin: function(Kin.Kin): Kin.Kin",
  "  hidden: function(integer, string, boolean, integer, string?): string",
  "  own: function(): Own",
  "end",
  "",
  "local record Holder",
  "  mut kin: Kin.Kin",
  "end",
  "",
  "local function kin_of(kin: Kin.Kin): Kin.Kin",
  "  local holder: Holder = { kin = Kin.make(1) }",
  "  holder.kin = kin",
  "  return holder.kin",
  "end",
  "",
  "local function own(): Own",
  "  return { n = 5 }",
  "end",
  "",
  "local function hidden(__cosmic_mt: integer, __cosmic_ty: string, __cosmic_tc: boolean, __cosmic_cl: integer, __fact?: string): string",
  "  local said = __cosmic_ty .. tostring(__cosmic_mt + __cosmic_cl) .. tostring(__cosmic_tc)",
  "  if __fact ~= nil then return said .. __fact end",
  "  return said",
  "end",
  "",
  "local lib: Lib = { take = take, half = half, loose = loose, boxed = boxed, apply = apply, owned = owned, sound = sound,",
  "  kin = kin_of, hidden = hidden, own = own }",
  "return lib",
  "",
}, "\n")

--- A module of the project that declares a class `lib` holds a parameter, a value returned and a field to.
local KIN <const> = table.concat({
  "local class Kin",
  "  n: integer",
  "end",
  "",
  "local record M",
  "  type Kin = Kin",
  "  make: function(n: integer): Kin",
  "end",
  "",
  "function M.make(n: integer): Kin",
  "  return { n = n }",
  "end",
  "",
  "return M",
  "",
}, "\n")

--- The tests of the project: sound calls pass; a call that sends an integer for the string and a float for the integer is
--- one row each at the line of the call, and the functions run on: `half` of the float returns a float, one more row, at
--- its `return`; `boxed` of a float is four more, one at the chunk that calls it, one at the write to the field, one at the
--- local that declares its type and one at the local that takes what `math.max` returns; and
--- `apply` calls the function literal it is given, whose parameter takes its type from `apply`'s, with an integer, one
--- more row at the chunk that calls it; `owned` of a table that is no instance of the class it declares is one, and an instance
--- of `lib`'s class where the class of `kin` is declared is three, a parameter, a field and a value returned. A function whose
--- parameters have the names of the hooks is checked as any other. The calls
--- are made by chunks of Lua text, which a
--- program of the checker's grammar may `load` and pass a function to (an argument of `...: any`): the chunk is not
--- checked against the types of the function it calls, as a library written in C would not be.
local SUITE <const> = table.concat({
  "local Lib = require(\"lib\")",
  "local Kin = require(\"kin\")",
  "local function test_a_sound_call_passes()",
  "  assert(Lib.take(\"a\") == \"anil\" and Lib.take(\"b\", 2) == \"b2\" and Lib.half(7) == 3)",
  "  assert(Lib.sound() == 3 and Lib.owned() == nil and Lib.kin(Kin.make(2)).n == 2)",
  "  assert(Lib.loose(\"x\", 1, 2) == \"x\" and Lib.loose(nil) == nil and Lib.hidden(1, \"a\", false, 2, \"b\") == \"a3falseb\")",
  "end",
  "",
  "local function test_a_value_of_another_kind_is_found_at_the_caller_and_the_function_runs_on()",
  "  local take = assert(load(\"local take = ...; return take(42)\", \"=take_sender\"))",
  "  assert(tostring(take(Lib.take)) == \"42nil\")",
  "  local half = assert(load(\"local half = ...; return half(1.5)\", \"=half_sender\"))",
  "  assert(tostring(half(Lib.half)) == \"0.0\")",
  "  local boxed = assert(load(\"local boxed = ...; return boxed(2.5).count\", \"=boxed_sender\"))",
  "  assert(tostring(boxed(Lib.boxed)) == \"2.5\")",
  "  local owned = assert(load(\"local owned = ...; return owned({ n = 4 })\", \"=owned_sender\"))",
  "  assert(tostring(owned(Lib.owned)) == \"4\")",
  "  local kin = assert(load(\"local kin, own = ...; return kin(own).n\", \"=kin_sender\"))",
  "  assert(tostring(kin(Lib.kin, Lib.own())) == \"5\")",
  "  assert(Lib.apply(function(s) return tostring(s) end) == \"7\")",
  "end",
  "",
}, "\n")

--- The project under `tmp`.
local function project(tmp: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/lib.tl", LIB))
  assert(Fs.write(root .. "/kin.tl", KIN))
  assert(Fs.write(root .. "/boundary_test.tl", SUITE))
  return root
end

--- Runs `cosmic test` with `words` in `root`, unsandboxed (a sandbox nested in this test's own may be refused where the
--- host nests only two deep), compiling with the new checker, and returns what it said.
local function invoke(root: string, tmp: string, words: {string}): Child.Result, string
  local ran = nested_test_fixture.run_in(root, tmp, words)
  return ran.result, ran.text
end

local violations = CheckedRunFixture.violations

local function test_a_checked_run_reports_the_parameter_that_is_false_at_the_caller(tmp: string)
  local root = project(tmp)
  local checked, text = invoke(root, tmp, { "--check-types" })
  assert(checked.ok, text)
  assert(text:find("test: 2 tests passed in ", 1, true) ~= nil, text)
  assert(text:find("run-time types: 12 violations, 12 distinct, at 12 places", 1, true) ~= nil, text)

  local rows = violations(root)
  local seen: mut {string} = {}
  for _, row in ipairs(rows) do
    seen[#seen + 1] = table.concat(row:as_texts(), " | ")
  end
  local want = {
    "parameter | apply_sender:1 | parameter s of function (boundary_test.tl:20) | string | integer | 1",
    "parameter | boundary_test.tl:11 | parameter name of take (lib.tl:1) | string | integer | 1",
    "parameter | boundary_test.tl:13 | parameter n of half (lib.tl:5) | integer | float | 1",
    "parameter | boundary_test.tl:17 | parameter own of owned (lib.tl:34) | class lib.Own|nil | table | 1",
    "parameter | boxed_sender:1 | parameter n of boxed (lib.tl:17) | integer | float | 1",
    "parameter | kin_sender:1 | parameter kin of kin_of (lib.tl:61) | class kin.Kin | class lib.Own | 1",
    "field | lib.tl:19 | field Box.count | integer | float | 1",
    "local | lib.tl:20 | local kept | integer | float | 1",
    "local | lib.tl:21 | local most | integer | float | 1",
    "return | lib.tl:6 | return value 1 of half | integer | float | 1",
    "field | lib.tl:63 | field Holder.kin | class kin.Kin | class lib.Own | 1",
    "return | lib.tl:64 | return value 1 of kin_of | class kin.Kin | class lib.Own | 1",
  }
  assert(table.concat(seen, "\n") == table.concat(want, "\n"), table.concat(seen, "\n"))
end

--- An unchecked run writes no check: the same calls report nothing, because the Lua carries no call of the hook.
local function test_an_unchecked_run_carries_no_check(tmp: string)
  local root = project(tmp)
  local plain, text = invoke(root, tmp, {})
  assert(plain.ok, text)
  assert(text:find("run-time types", 1, true) == nil, text)
end
