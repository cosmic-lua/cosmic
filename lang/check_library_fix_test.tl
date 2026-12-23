--- The fixes of the errors about what the language's libraries and cosmic's own modules declare: a program cannot edit
--- those, so no fix tells it to declare a field or a parameter there, and a name Lua 5.1 had says what to write now.
local Fs = require("cosmic.fs")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } },
}

--- A module of a library: a record of options, a function that takes them and a union with a record of the library.
local LIBRARY <const> = "local record Box\n  record Options\n    limit: integer\n    name: string?\n  end\n" ..
  "  record Listed\n    names: {string}\n  end\n  record Plain\n    limit: integer\n  end\n  run: function(argv: {string}, options: Options): integer\n" ..
  "  plain: function(options: Plain): integer\n  vary: function(m: mut {string: string | integer})\n" ..
  "  list: function(): mut {string: string}\n  keyed: function(m: {string: string})\n  class Item\n    limit: integer\n  end\n" ..
  "  record Left\n    kind: \"left\"\n    stop: function(Left)\n  end\n" ..
  "  record Right\n    kind: \"right\"\n    stop: function(Right)\n  end\nend\nBox.run, Box.plain, Box.vary, Box.list, Box.keyed = error()\nreturn Box\n"

--- The message and the fix of the one error of `source`, checked as `module` with `LIBRARY` as the module `library`.
local function told(source: string, library?: string, module?: string): string, string
  local check = Programs.session((assert(Fs.read("lang/prelude.d.tl"))), (assert(Fs.read("lang/stdlib.d.tl"))))
  local modules: mut {string: string} = {}
  if library ~= nil then
    modules[library] = LIBRARY
  end
  local r = check(source, module or "t", modules)
  if #r.before > 0 then
    local first = assert(r.scoped.errors[1], table.concat(r.before, " "))
    return first.msg, first.fix
  end
  assert(#r.errors == 1, Programs.codes(r) .. " in\n" .. source)
  local first = assert(r.errors[1])
  return first.msg, first.fix
end

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

local function test_a_name_of_lua_5_1_says_what_to_write_now()
  local wanted: {string: string} = {
    ["table.getn({})"] = "`#list`", ["math.pow(2, 3)"] = "`x ^ y`", ["math.mod(2, 3)"] = "`a % b`",
    ["string.gfind(\"a\", \"a\")"] = "string.gmatch", ["(\"a\"):gfind(\"a\")"] = "string.gmatch",
    ["unpack({ 1 })"] = "table.unpack(list)", ["math.cosh(1)"] = "math.exp(x)", ["loadstring(\"x\")"] = "load(text)",
    ["setfenv(1, {})"] = "load(text, name, \"t\", globals)", ["getfenv(1)"] = "load(text, name, \"t\", globals)",
  }
  for call, part in pairs(wanted) do
    local _, fix = told("local v = " .. call .. "\nprint(v)\n")
    assert(has(fix, part) and not has(fix, "declare"), call .. ": " .. fix)
  end
end

local function test_a_field_a_library_lacks_lists_what_it_has_and_is_not_to_be_declared()
  local msg, fix = told("print(string.nothing_here)\n")
  assert(has(msg, "`string` has no field") and not has(msg, "std."), msg)
  assert(has(fix, "`string` has") and has(fix, "gmatch") and not has(fix, "declare") and not has(fix, "std."), fix)
  local _, near = told("print(table.concatt({}))\n")
  assert(has(near, "write `concat`; ") and not has(near, "declare"), near)
  -- a program's own record is its to edit
  local _, own = told("local record table_like\n  a: integer\nend\nlocal v: table_like = { a = 1 }\nprint(v.b)\n")
  assert(has(own, "declare `b` in `table_like`"), own)
end

local function test_a_literal_of_a_library_record_is_told_its_fields_and_not_to_declare_one()
  local head = "local Box = require(\"cosmic.box\")\n"
  local _, missing = told(head .. "print(Box.plain({}))\n", "cosmic.box")
  assert(missing == "add `limit` to the literal (`limit: integer`)", missing)
  local _, optional = told(head .. "print(Box.run({}, { limit = 1 }))\n", "cosmic.box")
  assert(optional == "add `name` to the literal (`name: string?`), with `name = nil` for no value", optional)
  local _, unknown = told(head .. "print(Box.plain({ limit = 1, limits = 2 }))\n", "cosmic.box")
  assert(has(unknown, "write `limit`; ") and has(unknown, "`limit: integer`") and not has(unknown, "declare"), unknown)
  -- another module's record is the project's to edit, and a cosmic module's is to another of them
  local _, own = told((head:gsub("cosmic%.box", "own.box")) .. "print(Box.plain({}))\n", "own.box")
  assert(has(own, "or declare the field `limit?: integer`"), own)
  local _, inside = told(head .. "print(Box.plain({}))\n", "cosmic.box", "cosmic.other")
  assert(has(inside, "or declare the field `limit?: integer`"), inside)
end

local function test_a_call_of_a_library_function_with_the_wrong_count_is_not_to_declare_a_parameter()
  local head = "local Box = require(\"cosmic.box\")\n"
  local _, few = told(head .. "print(Box.run({}))\n", "cosmic.box")
  assert(few == "pass the missing argument 2, `Box.Options`", few)
  local _, many = told("print(rawequal(1, 2, 3))\n")
  assert(many == "remove the extra argument", many)
  local _, own = told("local function f(a: integer): integer\n  return a\nend\nprint(f(1, 2))\n")
  assert(has(own, "or declare the parameter"), own)
end

local function test_a_member_of_a_union_the_program_cannot_edit_is_only_narrowed()
  local source = "local type Box = require(\"cosmic.box\")\nlocal record Own3\n  kind: \"own\"\nend\n" ..
    "local function f(v: Box.Plain | Own3): any\n  return v.kind\nend\nprint(f)\n"
  local _, fix = told(source, "cosmic.box")
  assert(has(fix, "narrow the value") and not has(fix, "declare"), fix)
  -- and where the program's own member lacks the name too and comes first: a union sorts its members by a digest of their
  -- names, which puts `Own3` before the library's
  local _, neither = told((source:gsub("v%.kind", "v.nothing")), "cosmic.box")
  assert(has(neither, "narrow the value") and not has(neither, "declare"), neither)
  local text = "local record Own\n  a: integer\nend\nlocal function f(v: string | Own): any\n  return v.nothing\nend\nprint(f)\n"
  local _, of_text = told(text)
  assert(not has(of_text, "declare"), of_text)
  -- nor where the library `string` has the name, which neither a field nor a method of the program's own can join
  for _, read in ipairs({ "v.upper", "v:upper()" }) do
    local _, held = told((text:gsub("v%.nothing", read)))
    assert(has(held, "narrow the value") and not has(held, "declare"), held)
  end
  local _, own = told((source:gsub("cosmic%.box", "own.box")), "own.box")
  assert(has(own, "or declare `kind` in every member"), own)
end

local function test_a_method_of_every_library_member_with_the_wrong_count_is_not_to_declare_a_parameter()
  local source = "local type Box = require(\"cosmic.box\")\nlocal function f(v: Box.Left | Box.Right)\n  v:stop(1)\nend\nprint(f)\n"
  local _, fix = told(source, "cosmic.box")
  assert(fix == "remove the extra argument", fix)
  local _, own = told((source:gsub("cosmic%.box", "own.box")), "own.box")
  assert(has(own, "or declare the parameter"), own)
end

local function test_pairs_of_an_array_says_ipairs()
  local _, fix = told("local xs = { 1, 2 }\nfor k, v in pairs(xs) do\n  print(k, v)\nend\n")
  assert(fix == "`pairs` walks a map: walk an array with `for i, v in ipairs(xs) do`", fix)
end

local function test_a_field_a_library_holds_fixed_or_typed_is_not_to_be_declared()
  local msg, held = told("math.pi = 3\n")
  assert(has(msg, "`math.pi` is fixed") and has(held, "in a local of your own") and not has(held, "declare"), held)
  local _, ran = told("local Box = require(\"cosmic.box\")\nprint((Box.run)())\n", "cosmic.box")
  assert(has(ran, "pass the missing argument 1") and not has(ran, "declare"), ran)
  local options = "local Box = require(\"cosmic.box\")\n"
  local _, given = told(options .. "local o: Box.Options = { limit = \"a\", name = nil }\nprint(o)\n", "cosmic.box")
  assert(has(given, "pass a value of type `integer`") and not has(given, "declar"), given)
  local _, made = told(options .. "local o: Box.Options = { limit = 1, name = nil }\no.limit = 2\n", "cosmic.box")
  assert(has(made, "make a new `Box.Options`") and not has(made, "declare"), made)
  local _, listed = told(options .. "local function f(b: Box.Listed)\n  b.names[1] = \"a\"\nend\nprint(f)\n", "cosmic.box")
  assert(has(listed, "write a copy that you make") and not has(listed, "declare"), listed)
  -- a program's own record is its to edit
  local _, own = told("local record R\n  n: integer\nend\nlocal r: R = { n = 1 }\nr.n = 2\n")
  assert(has(own, "declare `mut n: integer` in `R`, or make a new `R`"), own)
end

local function test_an_argument_a_library_function_refuses_is_what_changes()
  local _, wrong = told("print(string.upper({}))\n")
  assert(has(wrong, "string") and not has(wrong, "declar"), wrong)
  local _, none = told("print(string.upper(nil))\n")
  assert(none == "give a value of type `string`", none)
  local _, fraction = told("print(string.rep(\"x\", 1.5))\n")
  assert(has(fraction, "math.floor(1.5)") and not has(fraction, "declare"), fraction)
  local _, view = told("local xs: {integer} = { 1 }\ntable.remove(xs)\n")
  assert(has(view, "where it is made") and not has(view, "declare that parameter"), view)
  local _, vary = told("local Box = require(\"cosmic.box\")\nlocal m: mut {string: string} = {}\nBox.vary(m)\n", "cosmic.box")
  assert(has(vary, "declare `m` `mut {string: ") and has(vary, "where it is made"), vary)
  local _, method = told("print((\"a\"):upper(1))\n")
  assert(method == "remove the extra argument", method)
  local _, builtin = told("print(ipairs(1))\n")
  assert(not has(builtin, "change the declaration"), builtin)
  -- a function of the program's own takes what its declaration says
  local _, own = told("local function f(a: integer): integer\n  return a\nend\nprint(f(\"x\"))\n")
  assert(has(own, "or change the declaration to `string`"), own)
end

--- The call through a local, the parts of a literal, a write, a comparison, and what an interface asks for: the declaration
--- of each is the library's too.
local function test_no_other_path_tells_a_program_to_edit_a_library()
  local head = "local Box = require(\"cosmic.box\")\n"
  local item = "local function f(a: Box.Item, b: Box.Item): boolean\n  return "
  local named = "local interface Named\n  title: string\nend\n"
  for source, fix in pairs({
      ["local run = Box.run\nprint(run())\n"] = "pass the missing argument 1, `{string}`",
      ["local run = Box.plain\nprint(run(3))\n"] = "pass a value of type `Box.Plain`",
      ["print(Box.run({ \"a\", 3 }, { limit = 1, name = nil }))\n"] = "pass a value of type `string`",
      ["local list: {Box.Plain} = { { limit = \"x\" } }\nprint(list)\n"] = "pass a value of type `integer`",
      [item .. "a < b\nend\nprint(f)\n"] = "compare a field of each that is a number or a string",
      ["local run, take = Box.run, Box.plain\nprint(run)\nprint((take)(3))\n"] = "pass a value of type `Box.Plain`",
      ["local take, run = Box.plain, Box.run\nlocal again = take\nprint(run)\nprint(again(3))\n"] = "pass a value of type `Box.Plain`",
      ["Box.keyed({ a = 3 })\n"] = "pass a value of type `string`",
      ["local function take(l: mut {string})\n  l[#l + 1] = \"b\"\nend\nlocal xs: {string} = { \"a\" }\ntake(assert(xs))\n"] =
        "declare `assert(xs)` `mut {string}` where it is made or received",
      ["local xs: mut {integer} = table.pack(1, \"a\")\nprint(xs)\n"] = "copy what it holds into a collection of your own",
      ["for x in string.upper, 3 do\n  print(x)\nend\n"] = "pass a value of type `string`",
      [named .. "local function f(p: Box.Plain): Named\n  return p\nend\nprint(f)\n"] = "pass a value of your own that has it: " ..
        "a program adds no field to what a library declares",
      [named .. "local function show<T is Named>(x: T): string\n  return x.title\nend\n" ..
          "local function f(p: Box.Plain): string\n  return show(p)\nend\nprint(f)\n"] = "pass a type that has the fields of `Named`",
      ["Box.vary(Box.list())\n"] = "copy what it holds into a collection of your own, declared `mut {string: ",
      ["local function take(xs: mut {string | integer})\n  xs[#xs + 1] = 1\nend\ntake(table.pack(\"a\"))\n"] =
        "copy what it holds into a collection of your own, declared `mut {integer | string}`; or, if `take` does not change it, ",
  }) do
    local _, got = told(head .. source, "cosmic.box")
    assert(got:sub(1, #fix) == fix and not has(got, "change the declaration"), source .. got)
  end
end
