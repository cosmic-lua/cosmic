--- [`internal.build.syntax_load_types`] over small projects: what a compile splices into [`Load.file_of`], and what it refuses.
local Driver = require("internal.build.driver")
local Fixture = require("internal.build.syntax_resolver_fixture")
local LoadTypes = require("internal.build.syntax_load_types")
local RecordCalls = require("internal.build.syntax_record_calls")
local Test = require("cosmic.test")

Test.policy{}

local PARTS <const> = "local record Parts\n  type View = function(string): string\nend\nreturn Parts\n"
local HEAD <const> = 'local Load = require("cosmic.load")\nlocal Parts = require("lib.parts")\n'

local function build_of(main: string): Driver.Build
  return Fixture.build_of({ ["main.tl"] = main, ["lib/parts.tl"] = PARTS },
    { ["cosmic.load"] = "local record Load\nend\nreturn Load\n" })
end

--- The text of `main` with its calls completed, or what the build refuses it for.
local function completed(main: string): string?, string
  local found = LoadTypes.splices(build_of(main), "main", main)
  if found.refusal ~= nil then return nil, Fixture.said(found) end
  return RecordCalls.spliced(main, found.splices), ""
end

local function completes(call: string, want: string)
  local main = HEAD .. "local V = " .. call .. "\nreturn V\n"
  local text, why = completed(main)
  assert(text == HEAD .. "local V = " .. want .. "\nreturn V\n", tostring(text) .. why)
end

local function refuses(main: string, want: string)
  local text, why = completed(main)
  assert(text == nil and why:find(want, 1, true) ~= nil, tostring(text) .. why)
end

local function test_a_call_is_given_the_names_of_its_type_and_the_type()
  completes('Load.file_of("Parts.View")', [[Load.file_of("Parts.View", 'local type Parts = require("lib.parts") ', ]] ..
      "function(value: Parts.View): Parts.View return value end)")
  completes('Load.file_of("{string: Parts.View}")',
    [[Load.file_of("{string: Parts.View}", 'local type Parts = require("lib.parts") ', ]] ..
      "function(value: {string: Parts.View}): {string: Parts.View} return value end)")
  -- The name of a parameter is no name of a type, though the module binds it.
  completes('Load.file_of("function(Parts: string): string")', [[Load.file_of("function(Parts: string): string", '', ]] ..
      "function(value: function(Parts: string): string): function(Parts: string): string return value end)")
end

--- The language server completes a text again.
local function test_a_call_completed_before_is_left_as_it_is()
  local text = assert(completed(HEAD .. 'local V = Load.file_of("Parts.View")\nreturn V\n'))
  assert(completed(text) == text)
end

local function test_a_call_the_build_cannot_complete_is_refused()
  refuses(HEAD .. 'local V = Load.file_of("Parts.View", "", function(value: Parts.View): Parts.View return value end)\nreturn V\n',
    "the build writes what follows the type")
  refuses(HEAD .. "local name = \"Parts.View\"\nlocal V = Load.file_of(name)\nreturn V\n", "a plain quoted string")
  refuses(HEAD .. "local record Own\nend\nlocal V = Load.file_of(\"Own\")\nreturn V\n", "Own has no name in another file")
  -- The name in scope at the call is not the module.
  refuses(HEAD .. "do\n  local record Parts\n  end\n  local V = Load.file_of(\"Parts\")\n  print(V)\nend\nreturn 1\n",
    "Parts has no name in another file")
end

--- Another way to the function could give it a type and the text of another.
local function test_a_module_that_takes_it_another_way_is_refused()
  for _, line in ipairs({
      "local Other = Load\nprint(Other)",
      "print(Load)",
      "local make = Load.file_of\nprint(make)",
      'print((require("cosmic.load")))',
      'local make = require("cosmic.load").file_of\nprint(make)',
      'print(pcall(require, "cosmic.load"))',
      'do\n  local Inner = require("cosmic.load")\n  print(Inner)\nend',
  }) do
    refuses(HEAD .. line .. "\nreturn Parts\n", "cosmic.load is taken other than by a call")
  end
  -- A string may spell the name with escapes.
  for _, name in ipairs({ "cosmic\\46load", "cosmic\\x2eload", "cosmic\\u{02e}load", "cosmic\\z  .l\\111ad" }) do
    assert(LoadTypes.mentions('local Load = require("' .. name .. '")') == true, name)
  end
  assert(LoadTypes.mentions('local bold = "\\27[1m" -- cosmic load') == false)
  -- A name of its own is another thing, and a type is no way to the function.
  assert(completed(HEAD .. "local function f(Load: string): string return Load end\nprint(f(\"\"), Parts)\nreturn 1\n"))
  assert(completed('local type Load = require("cosmic.load")\nreturn 1\n'))
end
