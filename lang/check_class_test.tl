--- The class piece of the new checker ([`lang.check`], [`lang.declarations`]): classes are nominal to each other, a value of one is
--- made by a table literal typed as it, a class's names are distinct and its `__close`, `__gc`, `__tostring`, `__lt` and `__le` are held to
--- what Lua calls, a `<close>` local holds one with a `__close`, and `is` of one is the test of its metatable. A
--- declaration used as a value is a type of its own. The code generator's side is [`lang.codegen_test`]'s.
local Array = require("cosmic.array")
local Fs = require("cosmic.fs")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")
local Types = require("lang.types")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

-- A test reads `Array.at(r.errors, 1)` of a program it holds refused, so a program with no error fails at the read.

--- Checks that `source` has exactly the errors `codes` (space separated) after the declarations, and that the first
--- says `msg`.
local function refused(source: string, codes: string, msg?: string, modules?: {string: string}, declared?: {string: string})
  local r = Programs.run(source, modules, declared)
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
  assert(Programs.codes(r) == codes, "wanted " .. codes .. ", got " .. Programs.codes(r) .. " in\n" .. source .. "\n" ..
      (r.errors[1] ~= nil and r.errors[1].msg or "")) -- checked: and_ternary
  if msg ~= nil then
    assert(Array.at(r.errors, 1).msg:find(msg, 1, true) ~= nil, Array.at(r.errors, 1).msg .. "\nwanted " .. msg)
  end
end

--- Checks that `source` has no error.
local function accepted(source: string, modules?: {string: string}, declared?: {string: string})
  local r = Programs.run(source, modules, declared)
  assert(#r.before == 0 and #r.errors == 0, table.concat(r.before, " ") .. (r.errors[1] ~= nil and r.errors[1].msg or "") .. -- checked: and_ternary
      " in\n" .. source)
end

--- Checks that the declarations of `source` have exactly the errors `codes`, and that the first says `msg`.
local function declared_wrong(source: string, codes: string, msg: string)
  local r = Programs.run(source)
  local got: mut {string} = {}
  for _, e in ipairs(r.lowered.errors) do
    got[#got + 1] = e.code
  end
  assert(table.concat(got, " ") == codes, table.concat(got, " ") .. " in\n" .. source)
  local found = false
  for _, e in ipairs(r.lowered.errors) do
    found = found or e.msg:find(msg, 1, true) ~= nil
  end
  assert(found, "no error says " .. msg .. " in\n" .. source)
end

local COUNTER <const> = "local class Counter\n  mut n: integer\n  function bump(self, by: integer): integer\n" ..
  "    self.n = self.n + by\n    return self.n\n  end\nend\n"

-- nominal ---------------------------------------------------------------------------------------------------

local function test_two_classes_of_one_shape_are_two_types()
  local twins = "local class A\n  n: integer\nend\nlocal class B\n  n: integer\nend\nlocal a: A = { n = 1 }\n"
  refused(twins .. "local b: B = a\n", "not_assignable", "`a` is `A`, where `B` is wanted")
  refused(twins .. "local function take(b: B)\nend\ntake(a)\n", "not_assignable")
  accepted(twins .. "local again: A = a\n")
end

local function test_a_class_and_a_record_of_one_shape_are_two_types()
  local pair = "local class C\n  n: integer\nend\nlocal record R\n  n: integer\nend\n"
  refused(pair .. "local c: C = { n = 1 }\nlocal r: R = c\n", "not_assignable", "where `R` is wanted")
  refused(pair .. "local r: R = { n = 1 }\nlocal c: C = r\n", "not_assignable", "where `C` is wanted")
end

local function test_a_class_is_below_the_interfaces_it_lists_and_those_whose_fields_it_has()
  local head = "local interface Sized\n  size: function(self: Sized): integer\nend\n" ..
    "local interface Other\n  size: function(self: Other): integer\nend\n" ..
    "local interface Named\n  name: string\nend\n" ..
    "local class Bag is Sized\n  function size(self): integer\n    return 1\n  end\nend\n"
  accepted(head .. "local b: Bag = {}\nlocal s: Sized = b\n")
  -- `Other` declares the method `Bag` has, with `Other` as its receiver: `Bag` conforms with no listing.
  accepted(head .. "local b: Bag = {}\nlocal o: Other = b\n")
  refused(head .. "local b: Bag = {}\nlocal n: Named = b\n", "not_assignable",
    "`b` is `Bag`, where `Named` is wanted as the value of `n` (`Bag` has no field `name: string`, which `Named` declares)")
  local r = Programs.run(head .. "local b: Bag = {}\nlocal n: Named = b\n")
  assert(Array.at(r.errors, 1).fix:find("declare `name: string` in `Bag`", 1, true) ~= nil, Array.at(r.errors, 1).fix)
end

-- a value is made by a literal -------------------------------------------------------------------------------

local function test_a_record_or_class_has_the_fields_of_the_interfaces_it_lists_that_it_leaves_out()
  local head = "local interface Named\n  name: string\n  mut seen: integer\n  note?: string\nend\n" ..
    "local interface Titled is Named\n  title: string\nend\n" ..
    "local record Page is Titled\nend\n"
  -- A record has each field of what it lists, and of what that lists, as the interface declares it.
  accepted(head .. "local p: Page = { name = \"a\", seen = 0, title = \"t\" }\nlocal n: string = p.name\n" ..
      "p.seen = p.seen + 1\nlocal t: string = p.title\nlocal o: string? = p.note\nlocal x: Named = p\n")
  refused(head .. "local p: Page = { name = \"a\", seen = 0 }\n", "literal_missing", "leaves out `title`")
  -- A spread copies them.
  accepted(head .. "local p: Page = { name = \"a\", seen = 0, title = \"t\" }\nlocal q: Page = { ...p, title = \"u\" }\n" ..
      "local n: string = q.name\n")
  -- A tag it has from the interface tells the members of a union apart.
  accepted("local enum K\n  \"a\"\nend\nlocal enum L\n  \"c\"\nend\nlocal interface J\n  kind: K\nend\n" ..
      "local record R is J\nend\nlocal record S\n  kind: L\nend\nlocal u: R | S = { kind = \"a\" }\n" ..
      "if u.kind == \"a\" then\n  local r: R = u\nend\n")
  refused(head .. "local p: Page = { name = \"a\", seen = 0, title = \"t\" }\nlocal n: integer = p.name\n", "not_assignable")
  refused(head .. "local p: Page = { name = \"a\", seen = 0, title = \"t\" }\np.name = \"b\"\n", "field_fixed")
  -- The arguments of a listing are put in.
  accepted("local interface Holder<T>\n  item: T\nend\nlocal record Box<T> is Holder<T>\nend\n" ..
      "local b: Box<integer> = { item = 1 }\nlocal i: integer = b.item\n")
  refused("local interface Holder<T>\n  item: T\nend\nlocal record Box<T> is Holder<T>\nend\n" ..
      "local b: Box<integer> = { item = \"x\" }\n", "not_assignable")
  -- A class has the data fields, and a literal of it names each; a method it must write itself.
  accepted(head .. "local class Card is Named\n  function shout(self): string\n    return self.name\n  end\nend\n" ..
      "local c: Card = { name = \"a\", seen = 0, note = nil }\nlocal s: string = c:shout()\n")
  declared_wrong("local interface Sized\n  size: function(self: Sized): integer\nend\nlocal class Bag is Sized\nend\n",
    "interface_disagrees", "`Bag` lists `Sized` but has no field or method `size`")
end

local function test_a_literal_of_a_class_names_every_field_a_field_not_yet_known_by_its_empty_value()
  local head = "local class Handle\n  fd: integer\n  name?: string\n  mut tries: integer\nend\n"
  refused(head .. "local h: Handle = { fd = -1, tries = 0 }\n", "literal_missing", "this literal of `Handle` leaves out `name`")
  refused(head .. "local h: Handle = {}\n", "literal_missing", "leaves out `fd`, `name` and `tries`")
  accepted(head .. "local h: Handle = { fd = -1, name = nil, tries = 0 }\n")
  accepted(head .. "local h: Handle = { fd = -1, name = \"x\", tries = 0 }\n")
  local r = Programs.run(head .. "local h: Handle = { fd = 1 }\n")
  assert(Array.at(r.errors, 1).fix:find("a class literal names every field", 1, true) ~= nil, Array.at(r.errors, 1).fix)
  assert(Array.at(r.errors, 1).fix:find("a `?` field as `name = nil`", 1, true) ~= nil, Array.at(r.errors, 1).fix)
  -- A record leaves a `?` field out.
  accepted("local record Plain\n  fd: integer\n  name?: string\nend\nlocal p: Plain = { fd = 1 }\n")
end

local function test_the_literals_that_make_a_class_are_the_ones_the_checker_reports_to_the_generator()
  local r = Programs.run(COUNTER .. "local record Plain\n  n: integer\nend\n" ..
      "local c: Counter = { n = 0 }\nlocal p: Plain = { n = 0 }\nlocal d: Counter = { n = 1 }\n")
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  local classes: mut {string} = {}
  for _, decl in pairs(r.result.literals) do
    classes[#classes + 1] = decl.name
  end
  assert(table.concat(classes, " ") == "Counter Counter", table.concat(classes, " "))
end

local function test_a_class_value_is_made_by_nothing_but_a_literal_typed_as_the_class()
  -- the declaration is the table of its functions, no value of it
  refused(COUNTER .. "local c: Counter = Counter\n", "declaration_value", "`Counter` is `Counter (declaration)`, the table of " ..
      "the functions of `Counter`, where a value of `Counter` is wanted")
  refused(COUNTER .. "local function take(c: Counter)\nend\ntake(Counter)\n", "declaration_value")
  -- a cast and a call of `setmetatable` make none
  refused(COUNTER .. "local record Plain\n  n: integer\nend\nlocal p: Plain = { n = 0 }\nlocal c: Counter = p as Counter\n",
    "cast_refused")
  refused(COUNTER .. "local c = setmetatable({ n = 0 }, Counter)\n", "setmetatable_call", "a program has no `setmetatable`")
  -- a literal without the class to make it from is no class value
  refused(COUNTER .. "local t = { n = 0 }\nlocal c: Counter = t\n", "not_assignable",
    "`t` is `{ n: integer }`, where `Counter` is wanted")
  -- a literal is the class only where it is checked against it
  refused(COUNTER .. "local interface Bumper\n  n: integer\nend\nlocal b: Bumper = { n = 0 }\n", "literal_shape")
  accepted(COUNTER .. "local c: Counter = { n = 0 }\nlocal d: Counter? = { n = 1 }\n" ..
      "local function make(): Counter\n  return { n = 2 }\nend\n")
end

local function test_a_class_of_another_module_is_made_there_by_a_function_and_not_by_a_literal_here()
  local modules: {string: string} = { other = "local class K\n  n: integer\n  function get(self): integer\n    return self.n\n  end\nend\n" ..
      "function K.make(): K\n  return { n = 1 }\nend\nreturn K\n" }
  local head = "local type K = require(\"other\")\nlocal K_module = require(\"other\")\n"
  refused(head .. "local k: K = { n = 1 }\n", "class_scope", "a class of the module `other`, whose metatable only that module reaches",
    modules)
  accepted(head .. "local k: K = K_module.make()\nlocal n: integer = k:get()\n", modules)
  local r = Programs.run(head .. "local k: K = { n = 1 }\n", modules)
  assert(next(r.result.literals) == nil, "a literal of a class out of reach is not reported to the generator")
end

local function test_a_class_declared_inside_another_type_has_no_table_to_make_or_test_its_values_with()
  local head = "local record Outer\n  class Inner\n    n: integer\n  end\nend\n"
  refused(head .. "local i: Outer.Inner = { n = 1 }\n", "class_scope",
    "this literal makes a value of `Outer.Inner`, a class declared inside `Outer`, which has no table of its own at run time")
  refused(head .. "local function f(v: any): boolean\n  return v is Outer.Inner\nend\n", "class_scope",
    "tests the metatable of a class declared inside `Outer`")
  local r = Programs.run(head .. "local i: Outer.Inner = { n = 1 }\n")
  assert(Array.at(r.errors, 1).fix == "declare `Outer.Inner` beside the type around it, as a statement of the module", Array.at(r.errors, 1).fix)
  local module = Programs.run("local class Cell\n  n: integer\nend\nlocal c: Cell = { n = 1 }\n")
  assert(#module.errors == 0)
end

local function test_a_literal_or_a_test_of_a_class_before_its_declaration_reads_a_table_that_is_not_made_yet()
  local later = "local class B\n  m: integer\nend\n"
  refused("local function make(): B\n  return { m = 1 }\nend\n" .. later, "class_scope",
    "this literal makes a value of `B`, a class declared further down the module, whose table is not made yet")
  refused("local class A\n  function mk(self): B\n    return { m = 1 }\n  end\nend\n" .. later, "class_scope",
    "a class declared further down the module")
  local r = Programs.run("local function make(): B\n  return { m = 1 }\nend\n" .. later)
  assert(Array.at(r.errors, 1).fix:find("move the declaration of `B` above this", 1, true) ~= nil, Array.at(r.errors, 1).fix)
  assert(next(r.result.literals) == nil, "a literal before its class is not reported to the generator")
  -- after the declaration, in a function or in a method of the class itself, it is fine
  accepted(later .. "local function make(): B\n  return { m = 1 }\nend\n")
  accepted("local class C\n  m: integer\n  function again(self): C\n    return { m = self.m }\n  end\nend\n")
end

local function test_a_class_declared_in_a_block_has_a_table_for_each_run_so_no_literal_or_test_reaches_it()
  local head = "local function f(): integer\n  local class B\n    m: integer\n  end\n"
  refused(head .. "  local b: B = { m = 1 }\n  return b.m\nend\n", "class_scope",
    "a class declared in a block, whose table is made again each time the block runs")
  refused(head .. "  local function g(v: any): boolean\n    return v is B\n  end\n  return 1\nend\n", "class_scope",
    "tests the metatable of a class declared in a block")
  local r = Programs.run(head .. "  local b: B = { m = 1 }\n  return b.m\nend\n")
  assert(Array.at(r.errors, 1).fix == "declare `B` at the top level of the module, as a statement of it", Array.at(r.errors, 1).fix)
end

local function test_the_table_of_a_class_has_its_methods_and_functions_and_none_of_the_fields_of_its_values()
  local head = "local class K\n  s?: string\n  mut n: integer\n  function m(self): integer\n    return 1\n  end\nend\n" ..
    "function K.make(): K\n  return { s = nil, n = 1 }\nend\n"
  -- a write to a field would set what every value that lacks it reads
  refused(head .. "K.s = \"x\"\n", "field_unknown", "`K` has no field `s`")
  refused(head .. "K.n = 2\n", "field_unknown", "`K` has no field `n`")
  refused(head .. "local n: integer = K.n\n", "field_unknown", "`K` has no field `n`")
  -- a metamethod can neither be read from it nor set on it
  refused("local class P\n  n: integer\nend\nP.__gc = 1\n", "field_unknown", "`P` has no field `__gc`")
  -- its methods are read, as functions of the value first, and not assigned; its functions are called and not assigned
  accepted(head .. "local f = K.m\nlocal made: K = K.make()\nlocal one: integer = K.m(made)\n")
  refused(head .. "local f = K.m\nK.m = f\n", "field_unknown", "`K` has no field `m`")
  refused(head .. "local g = K.make\nK.make = g\n", "field_fixed", "`K.make` is fixed")
  -- an instance still has its fields, and writes its `mut` ones
  accepted(head .. "local k: K = K.make()\nk.n = 3\nlocal s: string? = k.s\n")
end

local function test_the_error_for_a_module_typed_with_its_record_says_what_to_write_instead()
  local record = "local record Circle\n  radius: number\nend\nfunction Circle.unit(): Circle\n  return { radius = 1.0 }\nend\n"
  local r = Programs.run(record .. "local c: Circle = Circle\n")
  assert(Programs.codes(r) == "declaration_value", Programs.codes(r))
  -- a project has no ceilings file, and the checker's TODO is no advice to its author: the fix says what to write
  local told = assert(r.errors[1]).fix
  assert(told:find("ceilings", 1, true) == nil and told:find("TODO", 1, true) == nil, told)
  assert(told:find("call a function on the module (`Circle.f(...)`) or pass the function itself", 1, true) ~= nil, told)
  local field = Programs.run(record .. "local record Holder\n  circle: Circle\nend\nlocal h: Holder = { circle = Circle.unit() }\n" ..
      "local f = h.circle.unit\n")
  assert(Programs.codes(field) == "field_unknown", Programs.codes(field))
  assert(Array.at(field.errors, 1).msg:find("`unit` is a function of the declaration `Circle` used as a value, and this is typed as a value of it", 1, true) ~= nil,
    Array.at(field.errors, 1).msg)
  local field_told = assert(field.errors[1]).fix
  assert(field_told:find("call it on the declaration: `Circle.unit(...)`", 1, true) ~= nil, field_told)
  assert(field_told:find("ceilings", 1, true) == nil and field_told:find("TODO", 1, true) == nil, field_told)
  -- a class says how to make a value instead
  local class = Programs.run("local class C\n  n: integer\nend\nlocal c: C = C\n")
  assert(Array.at(class.errors, 1).fix:find("make a value with a table literal", 1, true) ~= nil, Array.at(class.errors, 1).fix)
end

local function test_a_method_of_an_interface_is_called_on_its_receiver_and_never_read_as_a_value()
  local head = "local interface Sized\n  size: function(self: Sized): integer\nend\n" ..
    "local class Bag is Sized\n  items: {integer}\n  function size(self): integer\n    return #self.items\n  end\nend\n" ..
    "local class Num is Sized\n  n: integer\n  function size(self): integer\n    return self.n\n  end\nend\n" ..
    "local b: Bag = { items = { 1, 2 } }\nlocal n: Num = { n = 7 }\nlocal function make(): Sized\n  return n\nend\nlocal s: Sized = make()\n"
  -- the reviewer's program: another implementer is handed to the one function the value has
  refused(head .. "local f = s.size\nlocal x = f(b)\n", "interface_method_value",
    "`s.size` reads the method `size` of the interface `Sized` as a value, and its implementation depends on the receiver")
  refused(head .. "local x: integer = s.size(b)\n", "interface_method_value")
  local r = Programs.run(head .. "local f = s.size\n")
  assert(Array.at(r.errors, 1).fix == "call it as `s:size(...)`", Array.at(r.errors, 1).fix)
  -- called on its receiver it is fine, through the interface and a bound
  accepted(head .. "local x: integer = s:size()\nlocal y: integer = b:size()\n")
  accepted(head .. "local function total<T is Sized>(v: T): integer\n  return v:size()\nend\n")
  refused(head .. "local function total<T is Sized>(v: T): integer\n  return v.size(v)\nend\n", "interface_method_value")
  -- a class's method read through the class or an instance is one class's: its receiver is that class
  accepted(head .. "local g = Bag.size\nlocal h = b.size\nlocal x: integer = h(b)\n")
  refused(head .. "local x: integer = b.size(n)\n", "not_assignable")
  -- a function field of a record is a callback, and a field that is no method of the interface stays a field
  accepted("local interface Named\n  describe: function(self: Named, string): string\n  tag: function(string): string\nend\n" ..
      "local function f(v: Named): string\n  local g = v.tag\n  return g(\"x\")\nend\n")
end

local function test_calling_a_function_of_a_declaration_through_a_value_says_how_to_call_it()
  local class = "local class K\n  n: integer\nend\nfunction K.make(): K\n  return { n = 1 }\nend\nlocal k: K = K.make()\n"
  local r = Programs.run(class .. "local m = k.make\n")
  assert(Programs.codes(r) == "field_unknown" and Array.at(r.errors, 1).fix == "call it on the declaration: `K.make(...)`", Array.at(r.errors, 1).fix)
  local colon = Programs.run(class .. "local m = k:make()\n")
  assert(Array.at(colon.errors, 1).fix == "call it on the declaration: `K.make(...)`", Array.at(colon.errors, 1).fix)
  -- a record of this module read through a local or through a field has the function on its declaration
  local record = "local record Circle\n  radius: number\nend\nfunction Circle.unit(): Circle\n  return { radius = 1.0 }\nend\n" ..
    "local record Holder\n  circle: Circle\nend\nlocal c: Circle = Circle.unit()\nlocal h: Holder = { circle = c }\n"
  local local_read = Programs.run(record .. "local f = c.unit\n")
  assert(Array.at(local_read.errors, 1).fix == "call it on the declaration: `Circle.unit(...)`", Array.at(local_read.errors, 1).fix)
  local field_read = Programs.run(record .. "local f = h.circle.unit\n")
  assert(Array.at(field_read.errors, 1).fix == "call it on the declaration: `Circle.unit(...)`", Array.at(field_read.errors, 1).fix)
end

-- distinct names ----------------------------------------------------------------------------------------------

local function test_a_class_has_each_name_once_among_its_fields_methods_and_functions()
  declared_wrong("local class C\n  n: integer\n  function n(self)\n  end\nend\n", "repeated_field",
    "`n` is declared twice in `C`")
  declared_wrong("local class C\n  function m(self)\n  end\nend\nfunction C.m()\nend\n", "repeated_field",
    "a function `C.m` and a field or method of its values")
  declared_wrong("local class C\n  n: integer\nend\nfunction C.n()\nend\n", "repeated_field", "`n` is declared twice in `C`")
  accepted("local class C\n  n: integer\n  function m(self)\n  end\nend\nfunction C.make(): C\n  return { n = 1 }\nend\n")
end

-- metamethods -------------------------------------------------------------------------------------------------

local function test_a_close_method_takes_the_value_and_a_tostring_method_answers_a_string()
  accepted("local class G\n  n: integer\n  function __close(self)\n  end\n  function __tostring(self): string\n" ..
      "    return \"g\"\n  end\nend\n")
  accepted("local class G\n  function __close(self, err: any)\n  end\nend\n")
  declared_wrong("local class G\n  function __close(self, by: integer)\n  end\nend\n", "metamethod_signature",
    "the method `__close` of `G` takes more than the value")
  declared_wrong("local class G\n  function __tostring(self, indent: integer): string\n    return \"\"\n  end\nend\n",
    "metamethod_signature", "takes more than the value")
  declared_wrong("local class G\n  function __tostring(self): integer\n    return 1\n  end\nend\n", "metamethod_signature",
    "does not answer a `string`")
  declared_wrong("local class G\n  function __tostring(self)\n  end\nend\n", "metamethod_signature", "does not answer a `string`")
  declared_wrong("local class G\n  function __tostring(self): string, string\n    return \"\", \"\"\n  end\nend\n",
    "metamethod_signature", "does not answer a `string`")
end

local function test_no_other_metamethod_has_a_form_in_a_class()
  for _, name in ipairs({ "__index", "__newindex", "__call", "__mode", "__len", "__eq", "__concat", "__add",
      "__pairs", "__metatable", "__name", "__anything" }) do
    declared_wrong("local class C\n  function " .. name .. "(self)\n  end\nend\n", "class_metamethod",
      "the method `" .. name .. "` of `C` would be read by Lua as a metamethod")
  end
  declared_wrong("local class C\n  function m(self)\n  end\nend\nfunction C.__index()\nend\n", "class_metamethod",
    "the function `C.__index` is a name Lua reads as a metamethod")
  declared_wrong("local class C\n  function m(self)\n  end\nend\nfunction C.__close()\nend\n", "class_metamethod",
    "`__close`, `__gc`, `__tostring`, `__lt` and `__le` are written as methods")
end

local VERSION <const> = "local class Version\n  major: integer\n  minor: integer\n" ..
  "  function __lt(self, other: Version): boolean\n" ..
  "    return self.major < other.major or (self.major == other.major and self.minor < other.minor)\n  end\n" ..
  "  function __le(self, other: Version): boolean\n    return not (other < self)\n  end\nend\n" ..
  "local a: Version = { major = 1, minor = 2 }\nlocal b: Version = { major = 1, minor = 3 }\n"

local function test_a_class_that_declares_lt_and_le_is_compared_and_is_ordered()
  accepted(VERSION .. "local lt: boolean = a < b\nlocal le: boolean = a <= b\nlocal gt: boolean = a > b\n" ..
      "local ge: boolean = a >= b\n")
  accepted(VERSION .. "local function max<T is Ordered>(x: T, y: T): T\n  if x < y then\n    return y\n  end\n" ..
      "  return x\nend\nlocal m: Version = max(a, b)\n")
  accepted(VERSION .. "local all: mut {Version} = { b, a }\ntable.sort(all)\n")
  local x = Programs.execute(VERSION .. "print(tostring(a < b) .. \" \" .. tostring(a <= b) .. \" \" .. tostring(b < a) .. " ..
      "\" \" .. tostring(a <= a))\n", false)
  assert(x.ran and x.fault == nil, Programs.codes(x.run) .. " " .. tostring(x.fault))
  assert(table.concat(x.printed, ",") == "true true false true", table.concat(x.printed, ","))
end

local function test_a_class_compares_by_the_metamethod_the_operator_calls()
  local only_lt = "local class P\n  n: integer\n  function __lt(self, other: P): boolean\n    return self.n < other.n\n" ..
    "  end\nend\nlocal a: P = { n = 1 }\nlocal b: P = { n = 2 }\n"
  accepted(only_lt .. "local lt: boolean = a < b\nlocal gt: boolean = a > b\n")
  refused(only_lt .. "local le: boolean = a <= b\n", "operand_type")
  local r = Programs.run(only_lt .. "local le: boolean = a <= b\n")
  assert(Array.at(r.errors, 1).fix == "declare `function __le(self, other: P): boolean` in `P`", Array.at(r.errors, 1).fix)
  -- `Ordered` asks for both, since a function bounded by it may use any of the four operators
  local bounded = Programs.run(only_lt .. "local function max<T is Ordered>(x: T, y: T): T\n  return x\nend\n" ..
      "local m = max(a, b)\n")
  local only = "declare `function __le(self, other: P): boolean` in `P`: it declares `__lt`, and `Ordered` takes a class " ..
    "that declares both"
  assert(Array.at(bounded.errors, 1).fix == only, Array.at(bounded.errors, 1).fix)
  refused(only_lt .. "local all: mut {P} = { b, a }\ntable.sort(all)\n", "overload_none")
  local sorted = Programs.run(only_lt .. "local all: mut {P} = { b, a }\ntable.sort(all)\n")
  local said = Array.at(sorted.errors, 1).fix
  assert(said:find("classes that declare `__lt` and `__le`", 1, true) ~= nil, said)
  -- two classes are not compared with each other, nor a class with a number
  refused(VERSION .. "local class W\n  n: integer\nend\nlocal w: W = { n = 1 }\nlocal bad = a < w\n", "operand_type",
    "a value of `Version`, as its left operand is")
  refused(VERSION .. "local bad = 1 <= a\n", "operand_type", "a value of `Version`, as its right operand is")
  local mixed = Programs.run(VERSION .. "local bad = a < 1\n")
  assert(Array.at(mixed.errors, 1).fix == "compare two values of one class, which `<` gives to its `__lt`: it converts nothing",
    Array.at(mixed.errors, 1).fix)
end

local function test_a_generic_class_compares_two_values_of_one_instance()
  local box = "local class Box<T>\n  n: integer\n  function __lt(self, other: Box<T>): boolean\n    return self.n < other.n\n" ..
    "  end\n  function __le(self, other: Box<T>): boolean\n    return self.n <= other.n\n  end\nend\n" ..
    "local a: Box<string> = { n = 1 }\nlocal b: Box<string> = { n = 2 }\n"
  accepted(box .. "local lt: boolean = a < b\nlocal all: mut {Box<string>} = { b, a }\ntable.sort(all)\n")
  refused(box .. "local c: Box<integer> = { n = 3 }\nlocal bad = a < c\n", "operand_type")
end

local function test_a_comparison_of_class_values_may_shorten_an_array_as_a_call_may()
  -- `__lt` is code of the program, so a loop over `#xs` that compares two values of a class no longer knows `xs[i]` is set.
  local head = "local xs: mut {integer} = { 1, 2, 3 }\nlocal class C\n  n: integer\n" ..
    "  function __lt(self, other: C): boolean\n    table.remove(xs)\n    return true\n  end\n" ..
    "  function __le(self, other: C): boolean\n    return true\n  end\nend\nlocal a: C = { n = 1 }\nlocal b: C = { n = 2 }\n"
  accepted(head .. "for i = 1, #xs do\n  local n: integer = xs[i]\nend\n")
  refused(head .. "for i = 1, #xs do\n  local _ = a < b\n  local n: integer = xs[i]\nend\n", "index_may_be_nil")
  -- a comparison with a number calls no metamethod
  accepted(head .. "for i = 1, #xs do\n  local _ = xs[i] < 2\n  local n: integer = xs[i]\nend\n")
end

local function test_table_sort_takes_any_ordered_array_and_a_comparator_that_may_be_nil()
  accepted("local all: mut {integer | number} = { 2, 1.5 }\ntable.sort(all)\n")
  accepted("local enum Color\n  \"red\"\n  \"blue\"\nend\nlocal all: mut {Color} = { \"red\", \"blue\" }\ntable.sort(all)\n")
  accepted("local all: mut {string} = { \"b\", \"a\" }\nlocal by: (function(string, string): boolean)? = nil\n" ..
      "table.sort(all, by)\n")
  accepted("local function f<N is Numeric>(xs: mut {N})\n  table.sort(xs)\nend\n")
  refused("local all: mut {integer | string} = { 2, \"a\" }\ntable.sort(all)\n", "overload_none")
end

local function test_a_comparison_method_takes_the_value_and_another_of_its_class_and_answers_a_boolean()
  for _, bad in ipairs({ "(self): boolean", "(self, other: integer): boolean", "(self, other?: Q): boolean",
      "(self, other: Q, more: Q): boolean", "(self, other: Q): integer", "(self, other: Q)",
      "(self, other: Q): boolean, boolean", "(self, ...: Q): boolean" }) do
    declared_wrong("local class Q\n  function __lt" .. bad .. "\n    return nil as any\n  end\nend\n",
      "metamethod_signature", "the method `__lt` of `Q` is not what `<` calls")
  end
  declared_wrong("local class Q\n  function __le(self): boolean\n    return true\n  end\nend\n", "metamethod_signature",
    "the method `__le` of `Q` is not what `<=` calls")
end

local function test_a_field_of_a_class_named_for_a_metamethod_is_refused_as_a_method_is()
  -- A value that lacks the field reads the table of its class for it, which holds the metamethods.
  for _, name in ipairs({ "__index", "__gc", "__close", "__anything" }) do
    declared_wrong("local class C\n  " .. name .. "?: integer\nend\n", "class_metamethod",
      "the field `" .. name .. "` of `C` is a name Lua reads as a metamethod")
  end
  -- a record's value is no class's table
  accepted("local record R\n  __index: integer\nend\nlocal r: R = { __index = 1 }\n")
end

-- `<close>` ---------------------------------------------------------------------------------------------------

local function test_a_close_local_holds_a_class_that_declares_close_and_never_nil()
  local head = "local class Guard\n  n: integer\n  function __close(self)\n  end\nend\n" ..
    "local class Plain\n  n: integer\nend\n"
  accepted(head .. "local g <close>: Guard = { n = 1 }\n" ..
      "local function make(): Guard\n  return { n = 2 }\nend\nlocal j <close> = make()\n")
  -- Lua closes nothing for nil, so a value that was not made would pass unseen: `!` raises there, and a test narrows
  local open = "local function open(on: boolean): Guard?\n  if on then\n    return { n = 1 }\n  end\n  return nil\nend\n"
  accepted(head .. open .. "local h <close> = open(true)!\n")
  accepted(head .. open .. "local v = open(true)\nif v ~= nil then\n  local h <close> = v\nend\n")
  refused(head .. open .. "local h <close> = open(true)\n", "close_not_closable", "`h` is a `<close>` local of `Guard?`, which may be nil")
  refused(head .. "local h <close>: Guard? = nil\n", "close_not_closable", "which may be nil")
  -- the fix names the type to declare where one is written, and no second `!`
  local function fix_of(source: string): string
    local r = Programs.run(head .. open .. source)
    assert(Programs.codes(r) == "close_not_closable", Programs.codes(r))
    return assert(r.errors[1]).fix
  end
  assert(fix_of("local h <close>: Guard? = open(true)!\n") == "declare it `Guard`")
  assert(fix_of("local h <close>: Guard? = open(true)\n"):find("`open%(true%)!`.*declare the local `Guard`") ~= nil)
  accepted(head .. "local function two(): (integer, Guard)\n  return 1, { n = 1 }\nend\nlocal n, h <close> = two()\nprint(n)\n")
  local untyped = Programs.run("local h <close>\n")
  assert(Programs.codes(untyped) == "local_untyped", Programs.codes(untyped))
  assert(assert(untyped.errors[1]).fix == "give it a value: a `<close>` local is never assigned")
  -- the warning of one that nothing reads names no discard, which would leave the value open
  local answering = "local function start(): (Guard) | (nil, string)\n  return nil, \"off\"\nend\n"
  for _, w in ipairs(Programs.run(head .. answering .. "local h <close> = start()\n").result.warnings) do
    assert(w.fix:find("discard", 1, true) == nil, w.fix)
  end
  for _, declared in ipairs({ "Guard?", "Guard" }) do
    assert(fix_of("local h <close>: " .. declared .. "\n"):find("give it a value of type `Guard`", 1, true) ~= nil)
  end
  refused(head .. "local i <close> = nil\n", "close_not_closable", "which may be nil")
  refused(head .. "local p <close>: Plain = { n = 1 }\n", "close_not_closable",
    "`p` is a `<close>` local of `Plain`, and the class `Plain` declares no `__close`")
  refused(head .. "local p <close>: Plain? = nil\n", "close_not_closable")
  refused(head .. "local n <close> = 5\n", "close_not_closable", "`n` is a `<close>` local of `integer`, and `integer` is not a class")
  refused(head .. "local interface Closer\n  __close: function(self: Closer)\nend\nlocal function f(c: Closer)\n" ..
      "  local x <close> = c\nend\n", "close_not_closable", "`Closer` is not a class: it is an interface with a `__close`")
  refused(head .. "local record Shut\n  __close: function(Shut)\nend\nlocal function g(c: Shut)\n  local x <close> = c\nend\n",
    "close_not_closable", "`Shut` is not a class: it is a record with a `__close`")
  refused(head .. "local s <close>: string = \"s\"\n", "close_not_closable")
  refused(head .. "local function f(v: any)\n  local a <close> = v\nend\n", "close_not_closable", "`a` is a `<close>` local of `any`")
  refused(head .. "local q <close>: Plain\n", "close_not_closable")
  refused(head .. "local both <close>: Guard | Plain\n", "close_not_closable")
  -- the declaration of a class with `__close`, used as a value, is no class value
  refused(head .. "local d <close> = Guard\n", "close_not_closable", "`Guard (declaration)`")
end

--- Checks that `source` is refused with `close_not_closable`, whose message has `msg` and whose fix has `fix`.
local function refused_with_fix(source: string, msg: string, fix: string, modules?: {string: string})
  local r = Programs.run(source, modules)
  assert(Programs.codes(r) == "close_not_closable", Programs.codes(r) .. " in\n" .. source)
  local e = assert(r.errors[1])
  assert(e.msg:find(msg, 1, true) ~= nil, e.msg .. "\nwanted " .. msg)
  assert(e.fix:find(fix, 1, true) ~= nil, e.fix .. "\nwanted " .. fix)
end

local function test_a_class_gc_runs_only_where_the_program_calls()
  -- The finalizer of a class runs where the program calls a Lua function or `collectgarbage`, never at an allocation: a
  -- loop that only allocates keeps every fact about lengths it had, so it sees no finalizer run, and the next call runs
  -- the finalizers the collections in it left.
  local source = [[
local count = 0
local class Held
  n: integer
  function __gc(self)
    count = count + self.n
  end
end
local function drop(n: integer)
  local h: Held = { n = n }
  print(h.n > 0)
end
for i = 1, 200 do
  drop(1)
end
local before = count
for i = 1, 200000 do
  local t = { i }
  if #t ~= 1 then
    break
  end
end
local after = count
drop(1)
print(before == after, count > after)
]]
  local done = Programs.execute(source, false)
  assert(done.ran and done.fault == nil, tostring(done.fault) .. Programs.codes(done.run))
  assert(done.printed[#done.printed] == "true\ttrue", done.printed[#done.printed])
  declared_wrong("local class G\n  function __gc(self, other: G)\n  end\nend\n", "metamethod_signature",
    "the method `__gc` of `G` takes more than the value")
  declared_wrong("local class G\n  function __gc(self): integer\n    return 1\n  end\nend\n", "metamethod_signature",
    "or answers a value")
end

local function test_close_not_closable_says_an_interface_with_close_is_not_a_class()
  local own = "local interface Closer\n  __close: function(self: Closer)\nend\n"
  local use = "local function f(c: Closer)\n  local x <close> = c\nend\n"
  local lib_fix = "the library that declares `Closer` must declare it as a class with `function __close(self)`; until it does, " ..
    "call its close function by hand and make `x` an ordinary local"
  -- a type of the user's own file is theirs to declare as a class
  refused_with_fix(own .. use, "`Closer` is not a class: it is an interface with a `__close`, and a `<close>` local needs " ..
      "a class or a userdata record", "declare `Closer` as a class with `function __close(self)`, or call its close function by hand")
  -- a type of another module is the library's to declare
  local modules: {string: string} = { lib = "local interface Closer\n  __close: function(self: Closer)\nend\n" ..
      "local record Lib\n  type Closer = Closer\n  open: function(): Closer?, string\nend\nLib.open = error()\nreturn Lib\n" }
  local head = "local Lib = require(\"lib\")\n"
  refused_with_fix(head .. "local x <close> = assert(Lib.open())\n", "`Closer` is not a class: it is an interface with", lib_fix, modules)
  -- the reason and the fix agree for an optional and for a union
  refused_with_fix(own .. "local function f(c: Closer?)\n  local x <close> = c\nend\n",
    "of the union is not closable: `Closer` is not a class: it is an interface with a `__close`",
    "declare `Closer` as a class with `function __close(self)`")
  -- a union whose first refused member has no `__close` keeps the old advice
  refused_with_fix(own .. "local function f(c: string | Closer)\n  local x <close> = c\nend\n", "`string` is not a class or a userdata record",
    "declare `function __close(self)` as a method on the class or userdata record")
  -- a `__close` inherited from an interface it extends
  refused_with_fix(own .. "local interface Child is Closer\n  n: integer\nend\nlocal function f(c: Child)\n  local x <close> = c\nend\n",
    "`Child` is not a class: it is an interface with a `__close`", "declare `Child` as a class with `function __close(self)`")
  -- a generic one
  refused_with_fix("local interface Box<T>\n  __close: function(self: Box<T>)\n  item: T\nend\n" ..
      "local function f(c: Box<integer>)\n  local x <close> = c\nend\n", "is not a class: it is an interface with a `__close`",
    "as a class with `function __close(self)`")
  -- a `__close` that is not a function is no close
  refused_with_fix("local interface Odd\n  __close: integer\nend\nlocal function f(c: Odd)\n  local x <close> = c\nend\n",
    "`Odd` is not a class or a userdata record", "declare `function __close(self)` as a method on the class or userdata record")
  -- an interface without `__close` keeps the old message and advice
  refused_with_fix("local interface Plain\n  n: integer\nend\nlocal function f(c: Plain)\n  local x <close> = c\nend\n",
    "`Plain` is not a class or a userdata record", "declare `function __close(self)` as a method on the class or userdata record")
end

local function test_a_close_local_holds_a_class_a_module_answers_with_a_failure()
  -- The shape of the signal module's guard: a class that implements an interface, returned as `T?, string` and held as
  -- `local g <close> = assert(M.guard())`, where `assert` narrows the optional.
  local modules: {string: string} = { held = "local interface Held\n  n: integer\nend\n" ..
      "local class Guard is Held\n  n: integer\n  function __close(self)\n  end\nend\n" ..
      "local record Held_module\n  type Guard = Guard\n  guard: function(): Guard?, string\nend\n" ..
      "function Held_module.guard(): Guard?, string\n  local g: Guard = { n = 1 }\n  return g, \"\"\nend\n" ..
      "return Held_module\n" }
  local head = "local Held = require(\"held\")\n"
  accepted(head .. "local g <close> = assert(Held.guard())\n", modules)
  accepted(head .. "local g <close>: Held.Guard = assert(Held.guard())\n", modules)
  -- the record that sets its metatable by hand, the shape the signal guard had, is still no value to close
  local record_modules: {string: string} = { held = "local record Guard\n  n: integer\n  __close: function(Guard)\nend\n" ..
      "local record Held_module\n  type Guard = Guard\n  guard: function(): Guard?, string\nend\n" ..
      "Held_module.guard = error()\nreturn Held_module\n" }
  refused(head .. "local g <close> = assert(Held.guard())\n", "close_not_closable",
    "`Guard` is not a class: it is a record with a `__close`", record_modules)
end

local DEV <const> = "local record dev\n" ..
  "  record Handle\n    userdata\n    __close: function(self: Handle)\n    fd: function(self: Handle): integer\n  end\n" ..
  "  record Bare\n    userdata\n    fd: function(self: Bare): integer\n  end\n" ..
  "  record Empty\n    userdata\n  end\n" ..
  "  record Odd\n    userdata\n    __close: integer\n  end\n" ..
  "  record Maybe\n    userdata\n    __close?: function(self: Maybe)\n  end\n" ..
  "  record NoSelf\n    userdata\n    __close: function()\n  end\n" ..
  "  record AnySelf\n    userdata\n    __close: function(self: any)\n  end\n" ..
  "  record Super\n    userdata\n    __close: function(self: Closer)\n  end\n" ..
  "  record MutSelf\n    userdata\n    __close: function(self: mut MutSelf)\n  end\n" ..
  "  record Over\n    userdata\n    __close: function(self: Over, a: integer)\n    __close: function(self: Over)\n  end\n" ..
  "  record Other\n    userdata\n    __close: function(other: Bare)\n  end\n" ..
  "  record TwoMore\n    userdata\n    __close: function(self: TwoMore, a: integer, b: integer)\n  end\n" ..
  "  record Err\n    userdata\n    __close: function(self: Err, err: any)\n  end\n" ..
  "  record ErrInt\n    userdata\n    __close: function(self: ErrInt, err: integer)\n  end\n" ..
  "  record Answers\n    userdata\n    __close: function(self: Answers): integer\n  end\n" ..
  "  interface Closer\n    __close: function(self: Closer)\n  end\n" ..
  "  record Inherits\n    userdata\n    is Closer\n    fd: function(self: Inherits): integer\n  end\n" ..
  "  open: function(): Handle?\n  make: function(): Handle\n  bare: function(): Bare\n  empty: function(): Empty\n" ..
  "  odd: function(): Odd\n  maybe: function(): Maybe\n  noself: function(): NoSelf\n  other: function(): Other\n" ..
  "  anyself: function(): AnySelf\n  super: function(): Super\n  mutself: function(): MutSelf\n  over: function(): Over\n  twomore: function(): TwoMore\n  err: function(): Err\n  errint: function(): ErrInt\n  answers: function(): Answers\n" ..
  "  closer: function(): Closer\n  inherits: function(): Inherits\n" ..
  "end\nreturn dev\n"

--- `body`, a program that requires the module `module` as `dev`.
local function with_dev(module: string, body: string): string
  return "local dev = require(\"" .. module .. "\")\n" .. body
end

local function test_a_close_local_holds_a_userdata_record_that_declares_close_as_a_method()
  -- from any module: the declaration is taken as true, in the core's or a program's
  for _, module in ipairs({ "dev", "internal.cosmic.dev" }) do
    accepted(with_dev(module, "local h <close> = dev.open()!\nlocal g <close> = dev.make()\n" ..
        "local function f(handle: dev.Handle)\n  local x <close> = handle\nend\n"), nil, { [module] = DEV })
  end
end

local function test_a_userdata_record_without_a_close_method_is_not_closable()
  local declared = { dev = DEV }
  local function bad(call: string, why: string)
    refused(with_dev("dev", "local x <close> = dev." .. call .. "()\n"), "close_not_closable", why, nil, declared)
  end
  bad("bare", "the userdata record `dev.Bare` declares no `__close` method")
  bad("empty", "declares no `__close` method")
  -- a field of that name is no method: not a function, or optional, or without the record first
  bad("odd", "as a field and not a method")
  bad("maybe", "as a field and not a method")
  bad("noself", "as a field and not a method")
  bad("other", "as a field and not a method")
  bad("anyself", "as a field and not a method")
  bad("super", "as a field and not a method")
  bad("mutself", "as a field and not a method")
  -- an interface's `__close` is no metatable's, whether the local is typed by the interface or the record lists it
  bad("inherits", "declares no `__close` method")
  refused(with_dev("dev", "local x <close> = dev.closer()\n"), "close_not_closable", "is not a class", nil, declared)
end

local function test_a_close_method_must_take_the_value_alone_and_answer_nothing()
  local declared = { dev = DEV }
  accepted(with_dev("dev", "local x <close> = dev.err()\n"), nil, declared)
  -- every overload must be one, not just one of them
  for _, call in ipairs({ "twomore", "errint", "answers", "over" }) do
    refused(with_dev("dev", "local x <close> = dev." .. call .. "()\n"), "close_not_closable",
      "declares a `__close` that is not what Lua calls", nil, declared)
  end
  declared_wrong("local class G\n  function __close(self): integer\n    return 1\n  end\nend\n", "metamethod_signature",
    "or answers a value")
end

local function test_a_union_with_a_member_that_is_not_closable_is_refused_naming_it()
  local declared = { dev = DEV }
  for _, other in ipairs({ "false", "boolean", "integer" }) do
    refused(with_dev("dev", "local function f(h: dev.Handle | " .. other .. ")\n  local x <close> = h\nend\n"),
      "close_not_closable", "of the union is not closable", nil, declared)
  end
  refused(with_dev("dev", "local function f(h: dev.Handle | dev.Bare)\n  local x <close> = h\nend\n"),
    "close_not_closable", "the member `dev.Bare` (of dev) of the union", nil, declared)
end

local function test_the_standard_library_s_userdata_are_closable_where_they_declare_close()
  local checks = Programs.session((assert(Fs.read("lang/prelude.d.tl"))), (assert(Fs.read("lang/stdlib.d.tl"))))
  local sources = {
    "local function f(v: debug.Userdata)\n  local x <close> = v\nend\n",
    "local function f(v: Coroutine)\n  local x <close> = v\nend\n",
  }
  -- a file declares `__close`, as Lua's do
  local file = checks("local x <close> = io.stdout\n", "std0")
  assert(#file.before == 0 and Programs.codes(file) == "", Programs.codes(file))
  for i, source in ipairs(sources) do
    local r = checks(source, "std" .. tostring(i))
    assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
    assert(Programs.codes(r) == "close_not_closable", Programs.codes(r) .. " in\n" .. source)
  end
end

-- `is` --------------------------------------------------------------------------------------------------------

local function test_is_of_a_class_is_allowed_and_is_of_a_record_is_not()
  local head = "local class C\n  n: integer\nend\nlocal record R\n  n: integer\nend\n"
  accepted(head .. "local function f(v: any): boolean\n  return v is C\nend\n")
  accepted(head .. "local function f(v: C | string): boolean\n  return v is C\nend\n")
  refused(head .. "local function f(v: any): boolean\n  return v is R\nend\n", "is_on_record", "a record leaves nothing to test")
  refused("local interface I\n  n: integer\nend\nlocal function f(v: any): boolean\n  return v is I\nend\n", "is_on_record",
    "an interface leaves nothing to test")
end

local function test_is_of_a_generic_class_cannot_tell_the_arguments_and_is_refused()
  refused("local class Box<T>\n  item: T\nend\nlocal function f(v: any): boolean\n  return v is Box<integer>\nend\n", "is_on_record",
    "the metatable tells the class and not its type arguments")
end

local function test_is_of_a_class_of_another_module_is_out_of_reach()
  local modules: {string: string} = { other = "local class K\n  n: integer\nend\nreturn K\n" }
  refused("local type K = require(\"other\")\nlocal function f(v: any): boolean\n  return v is K\nend\n", "class_scope",
    "tests the metatable of a class of the module `other`", modules)
end

--- A union is tested for each member, so one that holds a class no test here can tell is refused as the class is.
local function test_is_of_a_union_that_holds_a_class_no_test_can_tell_is_refused()
  local modules: {string: string} = { other = "local class K\n  n: integer\nend\nreturn K\n" }
  local head = "local type K = require(\"other\")\nlocal type U = K | string\n"
  local why = "tests the metatable of a class of the module `other`"
  refused(head .. "local function f(v: K | string | integer): boolean\n  return v is U\nend\n", "class_scope", why, modules)
  refused(head .. "local function f(v: K | string | integer): integer\n  match v do\n  | U u then return 1\n  | integer i then return i\n" ..
      "  end\nend\n", "class_scope", "the arm `| ", modules)
  refused("local class Box<T>\n  item: T\nend\nlocal type U = Box<integer> | string\n" ..
      "local function f(v: Box<integer> | string | integer): boolean\n  return v is U\nend\n", "is_on_record",
    "the metatable tells the class and not its type arguments")
end

-- a declaration used as a value -----------------------------------------------------------------------------

local function test_a_declaration_used_as_a_value_has_a_type_of_its_own()
  local r = Programs.run(COUNTER .. "local value = Counter\nlocal c: Counter = { n = 0 }\n")
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  local value, instance = Programs.var(r, "value"), Programs.var(r, "c")
  assert(value ~= instance and Types.display(value) == "Counter (declaration)" and Types.display(instance) == "Counter")
  assert((value.tag == "named") and (instance.tag == "named") and value.value and not instance.value and
      value.decl == instance.decl)
  refused(COUNTER .. "local c: Counter = { n = 0 }\nlocal value = Counter\nvalue = c\n", "declaration_value",
    "is a value of `Counter`, where the declaration `Counter` itself is wanted")
end

local function test_the_statics_of_a_record_are_fields_of_its_declaration_and_not_of_its_values()
  local record = "local record Circle\n  radius: number\nend\nfunction Circle.unit(): Circle\n  return { radius = 1.0 }\nend\n"
  accepted(record .. "local c: Circle = Circle.unit()\nlocal r: number = c.radius\n")
  refused(record .. "local c: Circle = Circle.unit()\nlocal f = c.unit\n", "field_unknown", "`Circle` has no field `unit`")
  refused(record .. "local c: Circle = Circle\n", "declaration_value")
  -- a literal of the record gives the fields it declares and not the functions
  accepted(record .. "local c: Circle = { radius = 2.0 }\n")
  -- the value of the module is the declaration: its functions, called as such
  accepted(record .. "local make = Circle.unit\nlocal c: Circle = make()\n")
  local modules: {string: string} = { circles = record .. "return Circle\n" }
  accepted("local Circles = require(\"circles\")\nlocal c = Circles.unit()\n", modules)
  refused("local type Circle = require(\"circles\")\nlocal Circles = require(\"circles\")\nlocal c: Circle = Circles\n",
    "declaration_value", nil, modules)
end

-- generic methods ------------------------------------------------------------------------------------------------

local BAG <const> = [[
local class Bag
  items: {integer}
  function map<U>(self, f: function(integer): U): {U}
    local out: mut {U} = {}
    for i, item in ipairs(self.items) do
      out[i] = f(item)
    end
    return out
  end
end
local b: Bag = { items = { 1, 2, 3 } }
]]

--- A method takes type parameters of its own, which each call infers from its arguments.
local function test_a_generic_method_is_inferred_at_each_call()
  local source = BAG .. [[
local names = b:map(function(n: integer): string return "#" .. tostring(n) end)
local twice = b:map(function(n: integer): integer return n * 2 end)
print(table.concat(names, ","), twice[3])
]]
  local done = Programs.execute(source, false)
  assert(done.ran and done.fault == nil, tostring(done.fault) .. Programs.codes(done.run))
  assert(done.printed[1] == "#1,#2,#3\t6", done.printed[1])
  refused(BAG .. "local names: {integer} = b:map(function(n: integer): string return tostring(n) end)\nprint(names)\n",
    "not_assignable")
end

--- A method's type parameter may be bounded, and sits inside the class's own.
local function test_a_generic_method_of_a_generic_class_has_both_binders()
  accepted([[
local class Pair<A>
  left: A
  function with<B is Ordered>(self, right: B, other: B): {A | B}
    if right < other then
      return { self.left, right }
    end
    return { self.left, other }
  end
end
local p: Pair<string> = { left = "x" }
print(#p:with(1, 2))
]])
  declared_wrong("local class C\n  function f<T>(self): integer\n    return 1\n  end\nend\n", "unused_type_parameter", "`T`")
  declared_wrong("local class C\n  function __tostring<T>(self): string\n    return \"c\"\n  end\nend\n", "metamethod_signature unused_type_parameter",
    "Lua never gives a metamethod")
end

--- A class meets an interface's generic function field with a generic method.
local function test_a_generic_method_meets_a_generic_field_of_an_interface()
  accepted([[
local record Key<T>
  name: string
end
local interface Store
  get: function<T>(Store, key: Key<T>): T?
end
local class Mem is Store
  function get<T>(self, key: Key<T>): T?
    local _ = key
    return nil
  end
end
local m: Mem = {}
local s: Store = m
local k: Key<string> = { name = "k" }
print(s:get(k))
]])
end

-- weak tables ----------------------------------------------------------------------------------------------------

--- `setmetatable({}, { __mode = ... })` makes a weak table, the `mut` map its place declares; any other call of
--- `setmetatable` is refused, and so is a weak table whose type nothing gives.
local function test_a_weak_table_is_the_map_its_place_declares()
  local source = [[
local class Node
  n: integer
end
local seen: mut {Node: boolean} = setmetatable({}, { __mode = "k" })
local a: Node = { n = 1 }
seen[a] = true
print(seen[a])
]]
  local done = Programs.execute(source, false)
  assert(done.ran and done.fault == nil, tostring(done.fault) .. Programs.codes(done.run))
  assert(done.printed[1] == "true", done.printed[1])
  assert(done.lua:find("__mode", 1, true) ~= nil, done.lua)
  refused("local seen = setmetatable({}, { __mode = \"k\" })\nprint(seen)\n", "setmetatable_call", "a weak table is a `mut` map")
  refused("local seen: {string: boolean} = setmetatable({}, { __mode = \"v\" })\nprint(seen)\n", "setmetatable_call")
  -- An array of weak values would gain holes as the collector drops them, which an array never has.
  refused("local held: mut {string} = setmetatable({}, { __mode = \"v\" })\nprint(held)\n", "setmetatable_call")
  refused("local seen: mut {string: boolean} = setmetatable({}, { __mode = \"x\" })\nprint(seen)\n", "setmetatable_call",
    "a program has no `setmetatable`")
  refused("local seen: mut {string: boolean} = setmetatable({ a = true }, { __mode = \"k\" })\nprint(seen)\n",
    "setmetatable_call", "a program has no `setmetatable`")
  -- The collector may drop a weak value between a write and a read, so a read stays optional after a test.
  refused("local m: mut {string: string} = setmetatable({}, { __mode = \"v\" })\nm[\"a\"] = \"x\"\n" ..
      "if m[\"a\"] ~= nil then print(m[\"a\"]:upper()) end\n", "nil_not_allowed")
end
