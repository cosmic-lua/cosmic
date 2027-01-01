--- Tests of [`lang.check`]: a case for each code it reports, with the place, message and fix; programs that stand;
--- the types of names; and programs stock Teal accepts and the checker refuses, as the questions of expressions
--- they are.
local Array = require("cosmic.array")
local Check = require("lang.check")
local Codes = require("lang.check_codes")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")
local Types = require("lang.types")

Test.policy{}

local function has(text: string, part: string): boolean
  return text:find(part, 1, true) ~= nil
end

--- A place in a source, counted from 1.
local record Place
  line: integer
  column: integer
end

--- A case for each code: a source with one mistake, and what its message and fix say.
local record Case
  code: Codes.Code
  source: string
  msg: string
  fix: string
  --- The modules the source requires, by name.
  modules?: {string: string}
  --- The codes it has, when it has more than its own.
  codes?: string
  --- The line and column of the error.
  at?: Place
  --- The module the source is, where its name matters (an entry point's); "t" when absent.
  module?: string
end

local RECORD <const> = "local record R\n  name: string\n  n: integer\nend\n"
local FIND <const> = "local function find(): string?\n  return nil\nend\n"

local CASES <const>: {Case} = {
  {
    code = "not_assignable", source = "local n: integer = 3.5\n", at = { line = 1, column = 20 },
    msg = "`3.5` is `number`, where `integer` is wanted as the value of `n`",
    fix = "convert with `math.tointeger(3.5)` or `math.floor(3.5)`, or declare what takes it `number`",
  },
  {
    code = "not_assignable", source = "local record A\nend\nlocal record B\nend\nlocal a: A = {}\nlocal b: B = a\n",
    msg = "`a` is `A`, where `B` is wanted as the value of `b`", fix = "pass a value of type `B`, or change the declaration to `A`",
  },
  {
    code = "nil_not_allowed", source = FIND .. "local s: string = find()\n", at = { line = 4, column = 19 },
    msg = "`find()` is `string?`, so it may be nil, where `string` is wanted as the value of `s`",
    fix = "take the value with `local v = find()!`, or test it first",
  },
  {
    code = "nil_not_allowed", source = "local x = 1\nx = x + nil\n", at = { line = 2, column = 9 },
    msg = "`nil` is nil, and `+` takes numbers", fix = "`nil` is always nil, so no test helps",
  },
  {
    code = "nil_not_allowed", source = "local s: string = nil\n",
    msg = "nil is given as the value of `s`, where `string` is wanted", fix = "declare what takes it `string?`",
  },
  {
    code = "nil_not_allowed", source = "local u: string | integer = nil\n",
    msg = "nil is given as the value of `u`, where `integer | string` is wanted",
    fix = "declare what takes it `(integer | string)?`",
  },
  {
    code = "nil_not_allowed", source = "local f: function(): (true, integer...) | (false, string) = nil\n",
    msg = "nil is given as the value of `f`, where `function(): (true, integer...) | (false, string)` is wanted",
    fix = "declare what takes it `(function(): (true, integer...) | (false, string))?`",
  },
  {
    code = "index_may_be_nil", source = "local xs: {string} = {}\nlocal s: string = xs[1]\n", at = { line = 2, column = 19 },
    msg = "`xs[1]` is `string?` (an index read may be nil), where `string` is wanted",
    fix = "iterate with `for _, v in ipairs(xs)`",
  },
  {
    code = "view_as_mut",
    source = "local function add(xs: mut {string}) end\nlocal v: {string} = {}\nadd(v)\n",
    msg = "`v` is `{string}`, where `mut {string}` is wanted as argument 1 of `add`",
    fix = "declare `v` `mut {string}` where it is made or received, or pass a collection made `mut`; or, if `add` " ..
      "does not change it, declare that parameter `{string}`, which takes both",
  },
  {
    code = "nil_not_allowed",
    source = "local function f(n: integer): integer?, string\n  if n > 0 then\n    return n, nil\n  end\n" ..
      "  return nil, \"negative\"\nend\nprint(f(1))\n",
    at = { line = 3, column = 15 },
    msg = "nil is given as return value 2, the reason of a `integer?, string` result, where `string` is wanted",
    fix = "a reason is \"\" on success: `return n, \"\"`",
  },
  {
    code = "nil_not_allowed",
    source = "local function f(): boolean, string\n  return true, nil\nend\nprint(f())\n",
    msg = "nil is given as return value 2, the reason of a `boolean, string` result",
    fix = "a reason is \"\" on success: `return true, \"\"`",
  },
  {
    code = "nil_not_allowed",
    source = "local function f(): integer?, string\n  return nil, nil\nend\nprint(f())\n",
    msg = "nil is given as return value 2, where `string` is wanted",
    fix = "declare what takes it `string?`",
  },
  {
    code = "arms_differ", source = "local t = { { 1 }, { \"a\" } }\n",
    msg = "the elements of this literal have no common type",
    fix = "declare a record and write each row by name (`{ name = ..., weight = ... }`), or make the elements one type",
  },
  {
    code = "invariant_mut",
    source = "local function f(xs: mut {number}) end\nlocal v: mut {integer} = {}\nf(v)\n",
    msg = "`integer` is not `number`", fix = "pass a view, or declare the receiver's type `mut {integer}` as the argument has it",
  },
  {
    code = "record_as_map",
    source = RECORD .. "local function f(m: {string: integer}) end\nlocal r: R = { name = \"a\", n = 1 }\nf(r)\n",
    msg = "`r` is `R`, where `{string: integer}` is wanted as argument 1 of `f`: a record is not a map",
    fix = "declare a map `{K: V}` for the data that is keyed",
  },
  {
    code = "any_use", source = "local function f(v: any)\n  local n: integer = v\nend\n",
    msg = "`v` is untrusted data (`any`), where `integer` is wanted as the value of `n`",
    fix = "validate it with a [`cosmic.shape`] validator",
  },
  {
    code = "any_use", source = "local function f(v: any): integer\n  return #v\nend\n",
    msg = "`v` is untrusted data (`any`), and `#` takes a string or an array", fix = "test its tag",
  },
  {
    code = "view_written", source = "local function f(xs: {integer})\n  xs[#xs + 1] = 1\nend\n", at = { line = 2, column = 3 },
    msg = "`xs` is a view `{integer}`, so `xs[#xs + 1]` cannot be assigned",
    fix = "declare `xs` `mut {integer}` where it is made or received",
  },
  {
    code = "field_fixed", source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nr.n = 2\n", at = { line = 6, column = 1 },
    msg = "`R.n` is fixed: it is not declared `mut`", fix = "declare `mut n: integer` in `R`, or make a new `R`",
  },
  {
    code = "array_hole", source = "local xs: mut {integer} = {}\nxs[2] = 2\n", at = { line = 2, column = 1 },
    msg = "`xs[2]` may leave a hole in the array `xs`", fix = "append with `xs[#xs + 1] = v` or `table.insert`",
  },
  {
    code = "insert_position", at = { line = 2, column = 18 },
    source = "local xs: mut {integer} = {}\ntable.insert(xs, 0, 5)\nprint(#xs)\n",
    msg = "`table.insert` takes a position from 1, and raises at `0`", fix = "write the position `1` to put the value first",
  },
  {
    code = "float_key", source = "local xs: mut {integer} = {}\nlocal i: number = 1.5\nlocal v = xs[i]\n", at = { line = 3, column = 14 },
    msg = "`i` is a `number`, and `xs` is keyed by `integer`", fix = "convert it: `math.tointeger(i)` or `math.floor(i)`",
    codes = "float_key",
  },
  {
    code = "field_unknown", source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nlocal x = r.nam\n",
    msg = "`R` has no field `nam`, nearest `name`", fix = "write `name`, or declare `nam` in `R`",
  },
  {
    code = "field_unknown", source = "local enum Kind\n  \"a\"\n  \"b\"\nend\nlocal k: Kind = \"a\"\nlocal x = k.upper\n",
    msg = "`Kind` is an enum, whose values have no fields: `upper` is not one",
    fix = "call a function of `string` on it, `v:upper(...)`, or compare it with `==` to a member",
  },
  {
    code = "map_field", source = "local m: {string: integer} = {}\nlocal x = m.a\n",
    msg = "`m.a` reads a field of a map, `{string: integer}`, which is read by a key",
    fix = "write `[\"a\"]` after the map, or declare a record for the fields",
  },
  {
    code = "record_index",
    source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nlocal k: string = \"name\"\nlocal x = r[k]\n",
    msg = "`k` is `string`, which names no field of `R`: a record is not a map",
    fix = "write the field (`r.field`), or index a `{K: V}`",
  },
  {
    code = "not_indexable", source = "local n = 1\nlocal x = n.a\n",
    msg = "`n.a` reads a field of `integer`, which has none", fix = "read a field of a record, class or interface",
  },
  {
    code = "not_callable", source = "local n = 1\nn()\n",
    msg = "`n` is `integer`, which is not a function", fix = "call a function",
  },
  {
    code = "overload_value", source = "local f = string.gsub\n",
    msg = "`string.gsub` has several overloads, which are not a value: a call picks one, or the type of the place does",
    fix = "write a function of the one you mean: `function(...) return string.gsub(...) end`",
  },
  {
    code = "arity", source = "local function f(a: integer)\nend\nf(1, 2)\n", at = { line = 3, column = 1 },
    msg = "`f` takes 1 argument, but 2 are given", fix = "remove the extra argument",
  },
  {
    code = "arity", source = "local function f(a: integer, b?: string)\nend\nf()\n",
    msg = "`f` takes 1 to 2 arguments, but 0 are given", fix = "pass the missing argument 1, `integer`",
  },
  {
    code = "overload_none", source = "local x = string.gsub(\"a\", 1, 2)\n",
    msg = "no overload of `string.gsub` takes the arguments (string, integer, integer)",
    fix = "pass arguments one overload accepts, in its order: function(string, string, string, p4?: integer)",
  },
  {
    code = "cannot_infer", source = "local function empty<T>(): mut {T}\n  return {}\nend\nlocal xs = empty()\n", at = { line = 4, column = 12 },
    msg = "`empty` is generic, and nothing fixes its type parameter `T`",
    fix = "type the result, so the call is expected to have the type (`local v: T = empty(...)`)",
  },
  {
    code = "infer_conflict", source = "local function pick<T>(a: T, b: T): T\n  return a\nend\nlocal n = 1\nlocal s = \"a\"\nlocal x = pick(n, s)\n",
    at = { line = 6, column = 19 }, msg = "`T` of `pick` is `integer` from argument 1 and `string` from argument 2, which have no common type",
    fix = "pass values of one type to `pick`, or convert argument 2 to `integer`",
  },
  {
    code = "bound_unmet",
    source = "local interface Named\n  name: string\nend\nlocal record Plain\n  title: string\nend\n" ..
      "local function label<T is Named>(x: T): string\n  return x.name\nend\nlocal p: Plain = { title = \"a\" }\nlocal s = label(p)\n",
    at = { line = 11, column = 11 }, msg = "`Plain` is the type parameter `T` of `label`, which is bounded by `Named`",
    fix = "declare `name: string` in `Plain`, as the interface does, or pass a type that has it",
  },
  {
    code = "return_arity", source = "local function f(): integer, string\n  return 1\nend\n", at = { line = 2, column = 3 },
    msg = "this returns 1 value, where the function returns 2 values", fix = "return 2 values",
  },
  {
    code = "return_unexpected", source = "local function f()\n  return 1\nend\n",
    msg = "this function returns nothing, and this returns 1 value", fix = "declare the return list after the parameters: `): integer`, as in `function(): integer return ... end`",
  },
  {
    code = "return_unexpected", source = "local function f(): never\n  return\nend\n",
    msg = "this function is declared `never` and cannot return", fix = "end it with `error(...)`",
  },
  {
    code = "no_value", source = "local function f()\nend\nlocal x = f() .. \"a\"\n",
    msg = "`f()` returns nothing, so it has no value here", fix = "use the call as a statement",
  },
  {
    code = "alternatives_as_value",
    source = "local f: function(): (true, integer) | (false, string) = function() return true, 1 end\nlocal x = f()\n",
    msg = "`f()` returns one of 2 lists of values, which is not a value", fix = "bind its values and test the first (`local ok, why = f()`)",
  },
  {
    code = "failure_ignored", at = { line = 2, column = 1 },
    source = "local f: function(): (true, integer) | (false, string) = function() return true, 1 end\nf()\n",
    msg = "`f()` returns one of 2 lists of values, one of which may be a failure, and as a statement it drops which one it returned",
    -- A failure told by `false` passes `!`, which raises at nil alone: `!` is not offered.
    fix = "bind its values and test the first (`local ok, why = f()`), " ..
      "or discard them on purpose: `local _, _ = f()`",
  },
  {
    code = "value_unused", at = { line = 2, column = 1 },
    source = "local s = \"a\"\ns:upper()\nprint(s)\n",
    msg = "`s:upper()` only returns a value and changes nothing, so as a statement it does nothing",
    fix = "use the value (`local v = s:upper()`), delete the statement, or drop the value on purpose, where the call is " ..
      "made to raise: `local _ = s:upper()`",
  },
  {
    -- A failure told by `nil` is raised by `!`, whose value may be false.
    code = "failure_ignored", at = { line = 2, column = 1 },
    source = "local f: function(): (boolean, integer) | (nil, string) = function() return true, 1 end\nf()\n",
    msg = "`f()` returns one of 2 lists of values, one of which may be a failure",
    fix = "bind its values and test the first (`local v, why = f()`), raise where it fails with `f()!`, " ..
      "or discard them on purpose: `local _, _ = f()`",
  },
  {
    -- The first value alone of lists told apart by a nil first value is optional: the failure is dropped.
    code = "nil_not_allowed",
    source = "local f: function(): (integer) | (nil, string) = function() return 1 end\nlocal x = f() + 1\n",
    msg = "`f()` is `integer?`, so it may be nil", fix = "take the value with `local v = f()!`",
  },
  {
    -- `pcall(f)!` would raise what `pcall` caught: `!` is not offered for it.
    code = "alternatives_as_value", source = "local function f(): integer return 1 end\nlocal x = pcall(f) + 1\n",
    msg = "`pcall(f)` returns one of 2 lists of values, which is not a value", fix = "bind its values and test the first (`local ok, why = pcall(f)`)",
  },
  {
    code = "value_count", source = "local a, b = 1\n", at = { line = 1, column = 1 },
    msg = "this gives 1 value to 2 names, so the last name is nil", fix = "give 2 values",
  },
  {
    code = "value_count", source = "local function f()\nend\nlocal _ = f()\n", at = { line = 3, column = 1 },
    msg = "this gives 0 values to 1 name, so the last name is nil",
    fix = "`f` returns nothing: write the call as a statement, `f()`",
  },
  {
    code = "value_count", source = "local record R\n  f: function(R)\nend\nlocal r: R = { f = function(_: R) end }\nlocal x: integer\nx = r:f()\n",
    msg = "this gives 0 values to 1 target, so the last target is nil",
    fix = "`r:f` returns nothing: write the call as a statement, `r:f()`",
  },
  {
    code = "vararg_outside", source = "local function f()\n  local x = ...\nend\n",
    msg = "`...` is used in a function that has no rest parameter", fix = "declare the rest parameter `...: T`",
  },
  {
    code = "param_untyped", source = "local function f(a)\nend\n", at = { line = 1, column = 18 },
    msg = "the parameter `a` of `f` has no type, and no function type is expected here to give it one",
    fix = "write the type: `a: T`",
  },
  {
    code = "local_untyped", source = "local x\n", at = { line = 1, column = 7 },
    msg = "`x` has no type and no value", fix = "write its type: `local x: T` (`T?` if it may stay unset)",
  },
  {
    code = "condition_type", source = "local s = \"a\"\nif s then\nend\n", at = { line = 2, column = 4 },
    msg = "`s` is `string`, which is not a boolean or optional, so it cannot be a condition", fix = "write the test: `s ~= \"\"`",
  },
  {
    code = "condition_type", source = "local function f(b: boolean?)\n  while b do\n  end\nend\n",
    msg = "`b` is `boolean?`: nil and false would not be told apart", fix = "write the test: `b == true` or `b == nil`",
  },
  {
    code = "or_mix", source = "local b = true\nlocal x = b or 1\n",
    msg = "`b` is a boolean and `1` is `integer`", fix = "write the test: `if b then ... else ... end`",
  },
  {
    code = "or_mix", source = FIND .. "local x = find() or 1\n",
    msg = "`find()` is `string?` and `1` is `integer`, which have no common type for the default",
    fix = "give a default of `string`",
  },
  {
    code = "and_ternary", source = "local c = true\nlocal x = c and 1 or 2\n", at = { line = 2, column = 11 },
    msg = "`c and 1 or 2` is a ternary: it returns `2` when `1` is false or nil",
    fix = "use the `if` expression: `if c then 1 else 2 end`",
  },
  {
    code = "mixed_operators", source = "local n = 6\nlocal x = n & 2 == 2\n", at = { line = 2, column = 11 },
    msg = "`&` and `==` stand together with no parentheses: `n & 2` is read first",
    fix = "write `(n & 2)`, as `cosmic fix` does, or put the parentheses where you mean them",
  },
  {
    code = "concat_type", source = "local n = 1\nlocal s = \"a\" .. n\n", at = { line = 2, column = 18 },
    msg = "`n` is `integer`, and `..` takes strings", fix = "write `tostring(n)` or `string.format(\"%d\", n)`",
  },
  {
    code = "operand_type", source = "local s = \"a\"\nlocal n = s + 1\n",
    msg = "`s` is `string`, and `+` takes numbers", fix = "convert it with `tonumber(s)`",
  },
  {
    code = "compare_disjoint", source = "local n = 1\nif n == \"a\" then\nend\n",
    msg = "`n` is `integer` and `\"a\"` is `string`, which share no value: the test is never true",
    fix = "convert one side so both have the same type: `tostring(n) == s`, or `tonumber(s) == n`",
  },
  {
    code = "condition_repeated", at = { line = 2, column = 36 },
    source = "local function f(a: integer): string\n  if a == 1 then return \"x\" elseif a == 1 then return \"y\" end\n" ..
      "  return \"z\"\nend\n",
    msg = "`a == 1` is a condition of this `if` already, and this one is checked only when that is false",
    fix = "remove this branch, or write the test you mean in its place",
  },
  {
    code = "condition_repeated", at = { line = 2, column = 20 },
    source = "local function f(a: integer): boolean\n  return a == 1 or a == 1\nend\n",
    msg = "`a == 1` is an operand of this `or` already, so here it is always false",
    fix = "remove it, or write the test you mean in its place",
  },
  {
    code = "condition_repeated", at = { line = 4, column = 10 },
    source = "local function f(v: \"a\" | \"b\"): integer\n  if v == \"a\" then return 1\n  elseif v == \"b\" then return 2\n" ..
      "  elseif v == \"c\" then return 3 end\nend\n",
    msg = "the branches before this one take every value there is, so `v == \"c\"` is never checked",
    fix = "remove this branch, or write the test you mean in its place",
  },
  -- A record that holds the value wanted in one field, as a [`Shape.Typed`] holds its `spec`.
  {
    code = "not_assignable", source = "local record Spec<T>\n  n: T\nend\nlocal record Typed<T>\n  spec: Spec<T>\nend\n" ..
      "local function run(s: Spec<integer>): integer\n  return s.n\nend\nlocal job: Typed<integer> = { spec = { n = 1 } }\nprint(run(job))\n",
    msg = "`job` is `Typed<integer>`, where `Spec<integer>` is wanted", fix = "pass `job.spec`, of type `Spec<integer>`",
  },
  -- A cursor made of a value that runs out to nil is declared optional where it is made.
  {
    code = "compare_disjoint", source = "local p = 1\nwhile p ~= nil do\nend\n",
    msg = "`p` is `integer` and `nil` is `nil`, which share no value: the test is never false",
    fix = "declare `p` `integer?` where it is declared (`local p: integer? = ...`), so it may be nil, or remove the test",
  },
  -- A value that an earlier test settled, its own or one of a local tied to it, is told the line of that test.
  {
    code = "compare_disjoint", at = { line = 6, column = 4 },
    source = "local function get(): (string) | (nil, string)\n  return \"a\"\nend\nlocal text, why = get()\nassert(why == nil)\nif text ~= nil then\nend\n",
    msg = "`text` is `string` and `nil` is `nil`, which share no value: the test is never false",
    fix = "remove the test: the test on line 5 already shows that `text` is not nil here",
  },
  {
    code = "compare_disjoint", source = "local function f(s: string?)\n  if s == nil then return end\n  if s ~= nil then print(s) end\nend\nf(\"a\")\n",
    msg = "`s` is `string` and `nil` is `nil`, which share no value: the test is never false",
    fix = "remove the test: the code above it already shows that `s` is not nil here",
  },
  -- A miscounted prefix: the range is shorter than the string it is tested against.
  {
    code = "compare_disjoint", source = "local l = \"x\"\nif l:sub(1, 3) == \"abcd\" then\nend\n",
    msg = "`l:sub(1, 3)` has at most 3 bytes and `\"abcd\"` has 4: the test is never true",
    fix = "write `l:sub(1, 4)`, which is as long as the string",
  },
  {
    code = "compare_disjoint", source = "local l = \"x\"\nif \"abcd\" ~= l:sub(-3) then\nend\n",
    msg = "`l:sub(-3)` has at most 3 bytes and `\"abcd\"` has 4: the test is never false",
    fix = "write `l:sub(-4)`, which is as long as the string",
  },
  {
    code = "nil_not_allowed", source = "local p = 1\np = nil\n", at = { line = 2, column = 5 },
    msg = "nil is given in the assignment to `p`, where `integer` is wanted",
    fix = "declare `p` `integer?` where it is declared (`local p: integer? = ...`), so it may be nil, or give a value",
  },
  {
    code = "generic_op", source = "local function lt<T>(a: T, b: T): boolean\n  return a < b\nend\n",
    msg = "`a` is the type parameter `T`, which ranges over every type, and `<` takes numbers or strings",
    fix = "bound `T` by `Ordered` where it is declared (`<T is Ordered>`)",
  },
  {
    code = "cast_refused", source = "local x = 1\nlocal y = x as number\n",
    msg = "`as` is not in the language: `x as number` changes a type without a check", fix = "validate the value with a [`cosmic.shape`] validator",
  },
  {
    code = "is_on_record", source = RECORD .. "local function f(v: R | {string})\n  if v is R then\n  end\nend\n",
    msg = "`is R` cannot be told by a run-time tag: a record leaves nothing to test",
    fix = "test a tag (`x.kind == \"...\"`), declare a class",
  },
  {
    code = "is_disjoint", source = "local function f(n: integer): boolean\n  return n is string\nend\n", at = { line = 2, column = 10 },
    msg = "`n is string` is always false: `n` is `integer`, and no value of it is `string`",
    fix = "this test is always false: remove it and the branch it guards, or test a type that `n` can have (`integer`)",
  },
  {
    code = "interface_method_value",
    source = "local interface Sized\n  size: function(self: Sized): integer\nend\nlocal function f(s: Sized)\n  local g = s.size\nend\n",
    at = { line = 5, column = 13 }, msg = "`s.size` reads the method `size` of the interface `Sized` as a value",
    fix = "call it as `s:size(...)`",
  },
  {
    code = "static_before_definition",
    source = "local class C\n  n: integer\nend\nlocal x: C = { n = 1 }\nlocal k = C.twice(x)\n" ..
      "function C.twice(self: C): integer\n  return 1\nend\n",
    at = { line = 5, column = 11 }, msg = "`C.twice` reads the function `C.twice` before the statement that defines it has run",
    fix = "move the statement `function C.twice(...)` above this use",
  },
  {
    code = "declaration_value", source = "local class C\n  n: integer\nend\nlocal c: C = C\n",
    msg = "`C` is `C (declaration)`, the table of the functions of `C`, where a value of `C` is wanted as the value of `c`",
    fix = "make a value with a table literal typed as the type (`local v: C = { ... }`)",
  },
  {
    code = "class_scope", source = "local type K = require(\"other\")\nlocal k: K = { n = 1 }\n", at = { line = 2, column = 14 },
    modules = { other = "local class K\n  n: integer\nend\nreturn K\n" },
    msg = "this literal makes a value of `K`, a class of the module `other`, whose metatable only that module reaches",
    fix = "make the value in `other` with a function of the class (`function K.new(...): K`)",
  },
  {
    code = "close_not_closable", source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nlocal c <close>: R = r\n",
    msg = "`c` is a `<close>` local of `R`, and `R` is not a class",
    fix = "declare `function __close(self)` as a method on the class or userdata record `c` holds",
  },
  {
    code = "setmetatable_call", source = "local t = setmetatable({}, {})\n", at = { line = 1, column = 11 },
    msg = "a program has no `setmetatable`: the metatable of a value is the compiler's",
    fix = "declare a `class` with the methods and write the value as a table literal typed as the class",
  },
  {
    code = "setmetatable_call", source = "local t: {string: integer} = { a = 1 }\nlocal o = setmetatable({}, { __index = t })\n",
    msg = "a program has no `setmetatable`",
    fix = "for a temporary change to a shared table (an overlay through `__index`), write the keys into the table in " ..
      "place, keep each key's old value, and restore them after",
  },
  {
    code = "enum_member", source = "local enum E \"a\" \"b\" end\nlocal e: E = \"c\"\n", at = { line = 2, column = 14 },
    msg = "`\"c\"` is not a member of `E`", fix = "write `\"a\"` or `\"b\"`",
  },
  {
    code = "literal_missing", source = RECORD .. "local r: R = { name = \"a\" }\n", at = { line = 5, column = 14 },
    msg = "this literal of `R` leaves out `n`", fix = "add `n` to the literal",
  },
  {
    code = "literal_unknown", source = RECORD .. "local r: R = { name = \"a\", n = 1, nam = \"b\" }\n",
    msg = "`R` has no field `nam`, nearest `name`", fix = "write `name`, or declare `nam` in `R`",
  },
  {
    code = "literal_spread", source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nlocal xs: {integer} = { 1 }\nlocal c = { ...xs }\n",
    msg = "`xs` is `{integer}`, and a spread copies the fields of a record, not the elements of an array",
    fix = "spread a value of a record or map type, or write the fields by name",
  },
  {
    code = "literal_spread", source = RECORD .. "local r: R = { name = \"a\", n = 1 }\nlocal c: R = { n = 2, ...r }\n",
    msg = "a spread must be the first item of a literal", fix = "write the spread first",
  },
  {
    code = "literal_repeated", source = RECORD .. "local r: R = { name = \"a\", n = 1, name = \"b\" }\n",
    msg = "the key `name` is written twice in this literal", fix = "remove the second `name`, or give the two different keys",
  },
  {
    code = "literal_repeated", source = "local t = { a = 1, a = 2 }\nlocal _ = t\n",
    msg = "the key `a` is written twice in this literal", fix = "remove the second `a`, or give the two different keys",
  },
  {
    code = "literal_repeated", source = "local t: {string: integer} = { a = 1, [\"a\"] = 2 }\nlocal _ = t\n",
    msg = "the key `a` is written twice in this literal", fix = "remove the second `a`, or give the two different keys",
  },
  {
    code = "literal_repeated", source = "local t: {integer: string} = { [1] = \"x\", [1] = \"y\" }\nlocal _ = t\n",
    msg = "the key 1 is written twice in this literal", fix = "remove the second 1, or give the two different keys",
  },
  {
    code = "literal_needs_type", source = "local n = #{}\nlocal _ = n\n", at = { line = 1, column = 12 },
    msg = "this literal has no items and no type to make it from", fix = "declare the type: `local name: mut {T} = {}`",
  },
  {
    code = "literal_needs_type", source = "local function f(_text: string, _data?: any) end\nf(\"a\", {})\n", at = { line = 2, column = 8 },
    msg = "this literal has no items and no type to make it from", fix = "or leave it out, where it is an argument that may be left out",
  },
  {
    code = "literal_ambiguous",
    source = "local enum AK \"a\" end\nlocal enum BK \"b\" end\nlocal record A\n  kind: AK\n  n: integer\nend\n" ..
      "local record B\n  kind: BK\n  n: integer\nend\nlocal x: A | B = { n = 1 }\n",
    msg = "this literal could be any of `A` or `B`", fix = "give the tag field of the member it is",
  },
  {
    code = "literal_shape", source = "local interface I\n  n: integer\nend\nlocal x: I = { n = 1 }\n",
    msg = "a table literal cannot make `I`, an interface", fix = "make the value with a class that lists `I`",
  },
  {
    code = "literal_shape", source = "local x = { 1, a = 2 }\nprint(x)\n",
    msg = "this literal mixes positional, named and keyed items",
    fix = "declare a record and write its fields by name: `{name: string, count: integer}` is a record (items `name = v`), " ..
      "`{string: integer}` a map",
  },
  {
    code = "arms_differ", source = "local t = { 1, \"a\" }\n",
    msg = "the elements of this literal have no common type: `integer` or `string`",
    fix = "type the literal with their union: `local name: {integer | string} = ...`; for values that differ by " ..
      "position (a row), declare a record",
  },
  {
    code = "arms_differ", source = "local rows = { { \"name\", 1.0 } }\n", at = { line = 1, column = 16 },
    msg = "the elements of this literal have no common type: `number` or `string`",
    fix = "`local name: {string | number} = ...`; for values that differ by position (a row), declare a record",
  },
  {
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal j = Fs.join\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read: function(string): string\nend\nreturn Fs\n" },
    msg = "`Fs` has no field `join`", fix = "`Fs` has: read",
  },
  {
    -- An option of the server's given flat to [`Web.serve`], as it was before `server`.
    code = "literal_unknown",
    source = "local Types = require(\"cosmic.web.types\")\nlocal o: Types.ServeOptions = { listeners = 1 }\n",
    modules = { ["cosmic.web.types"] = "local record Types\n  record ServeOptions\n    server?: integer\n  end\nend\nreturn Types\n" },
    msg = "has no field `listeners`", fix = "it is under `server`: write `{ server = { listeners = ... } }`",
  },
  {
    -- A name the guess begins with is shown with its type, and the other members by name.
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal r = Fs.read_file\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read: function(string): string\n  walk: function(string)\nend\nreturn Fs\n" },
    msg = "`Fs` has no field `read_file`", fix = "`Fs` has `read: function(string): string`; its other members: walk",
  },
  {
    -- Parameters are shown with the names their declaration gives them: a field's function type, and a function statement.
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal r = Fs.read_file\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read: function(path: string, string, mode?: integer): string\n" ..
        "  readlink: function(string): string\nend\nfunction Fs.reads(path: string, n?: integer): string return path end\n" ..
        "return Fs\n" },
    msg = "`Fs` has no field `read_file`", fix = "`Fs` has `read: function(path: string, string, " ..
      "mode?: integer): string`; its other members: readlink, reads",
  },
  {
    -- So does a function statement's, and an optional one's.
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal r = Fs.read_file\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read_is: function(v: any): boolean\nend\n" ..
        "function Fs.read(path: string, n?: integer): string return path end\nreturn Fs\n" },
    msg = "`Fs` has no field `read_file`",
    fix = "`Fs` has `read: function(path: string, n?: integer): string`, `read_is: function(v: any): boolean`",
  },
  {
    -- A field whose function may be nil, written either way.
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal r = Fs.read_file\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read: (function(path: string): string)?\n" ..
        "  read_at?: function(path: string, at: integer): string\nend\nreturn Fs\n" },
    msg = "`Fs` has no field `read_file`",
    fix = "`Fs` has `read: (function(path: string): string)?`, `read_at: (function(path: string, at: integer): string)?`",
  },
  {
    -- A signature too long to show whole keeps its first parameters and its returns.
    code = "field_unknown", source = "local Fs = require(\"cosmic.fs\")\nlocal r = Fs.read_file\n",
    modules = { ["cosmic.fs"] = "local record Fs\n  read: function(path: string, offset: integer, length: integer, " ..
        "flags: {string: boolean}, encoding: string, callback: function(chunk: string)): string, integer\nend\nreturn Fs\n" },
    msg = "`Fs` has no field `read_file`",
    fix = "`Fs` has `read: function(path: string, offset: integer, length: integer, flags: {string: boolean}, " ..
      "...): string, integer`",
  },
  {
    -- A method of a class.
    code = "field_unknown",
    source = "local Fs = require(\"cosmic.fs\")\nlocal function f(b: Fs.Box): any return b.grw end\n",
    modules = { ["cosmic.fs"] = "local interface Reads\n  reed_all: function(path: string): string\nend\n" ..
        "local record Fs\n  record R is Reads\n  end\n  class Box\n    n: integer\n" ..
        "    function grow(self, by: integer): integer return self.n + by end\n  end\nend\nreturn Fs\n" },
    msg = "`Fs.Box` has no field `grw`", fix = "`Fs.Box` has `grow: function(self: Fs.Box, by: integer): integer`",
  },
  {
    -- A field a record has from the interface it lists.
    code = "field_unknown",
    source = "local Fs = require(\"cosmic.fs\")\nlocal function f(r: Fs.R): any return r.reed end\n",
    modules = { ["cosmic.fs"] = "local interface Reads\n  reed_all: function(path: string): string\nend\n" ..
        "local record Fs\n  record R is Reads\n  end\n  class Box\n    n: integer\n" ..
        "    function grow(self, by: integer): integer return self.n + by end\n  end\nend\nreturn Fs\n" },
    msg = "`Fs.R` has no field `reed`", fix = "`Fs.R` has `reed_all: function(path: string): string`",
  },
  {
    code = "require_unknown", source = "local x = require(\"cosmic.io\")\n",
    msg = "cosmic has no module `cosmic.io`", fix = "`cosmic docs` lists the modules cosmic holds",
  },
  {
    code = "array_of_optional", source = "local t = { 1, nil }\n",
    msg = "an element of this literal may be nil, and an array is dense", fix = "use a map `{integer: T}` for sparse data",
  },
  {
    code = "method_dot", at = { line = 5, column = 7 },
    source = "local record R\n  get: function(self: R): integer\nend\nlocal r: R = { get = function(_self: R): integer return 1 end }\nprint(r.get(r))\n",
    msg = "`get` is a method of `R`, called with `.` and its receiver as the first argument",
    fix = "write `r:get()` and pass the receiver once",
  },
  {
    -- A test module returns nothing to bind; the fix says how it is run.
    code = "unchecked_binding", source = "local t = require(\"stock_test\")\n",
    modules = { stock_test = "local function test_one() assert(true) end\n" },
    msg = "the module `stock_test` returns no declaration and no value of a written type",
    fix = "`cosmic test stock_test.tl` runs its test_* functions",
  },
  {
    code = "require_unknown", source = "local x = require(\"nope\")\n",
    msg = "the project has no module `nope`", fix = "a file sees the modules of the tree it is in",
  },
  {
    code = "export_not_declared", source = "local t = { 1 }\nreturn t\n", at = { line = 2, column = 1 },
    msg = "this module returns `t`, which no declaration describes", fix = "return a record, class, interface or enum of the module",
  },
  {
    code = "entry_signature", module = "cmd.tool.main", source = "return function(n: integer): integer\n  return n\nend\n",
    at = { line = 1, column = 8 },
    msg = "the function this entry point returns is `function(integer): integer`, which cannot take the command line's words",
    fix = "declare it `function(argv: {string}): integer`",
  },
  {
    code = "missing_return", source = "local function f(): integer\n  local x = 1\nend\n", at = { line = 2, column = 3 },
    msg = "control can reach the end of this function, which returns (integer), with no `return`",
    fix = "end every path with a `return` of (integer) (or `error(...)`)",
  },
  {
    code = "missing_return", source = "local function f(): never\n  local x = 1\nend\n", at = { line = 2, column = 3 },
    msg = "this function is declared `never`, and control can reach its end",
    fix = "end every path with `error(...)` or a call of a function that never returns",
  },
  {
    code = "not_assigned", source = "local x: integer\nlocal y = x\n", at = { line = 2, column = 11 },
    msg = "`x` is read before every path assigns it: `local x` was given no value",
    fix = "assign `x` on every path before this read, give it a value where it is declared (`local x: integer = ...`), " ..
      "or declare it `integer?`",
  },
  {
    code = "unreachable", source = "local function f()\n  error(\"x\")\n  print(2)\nend\n", at = { line = 3, column = 3 },
    msg = "control never reaches this statement: what comes before it ends the block",
    fix = "remove it, or move it before the `return`, `break`, `continue`",
  },
  {
    code = "narrowing_dropped", at = { line = 8, column = 11 },
    source = FIND .. "local function f(): integer\n  local s = find()\n  if s == nil then return 0 end\n  s = find()\n" ..
      "  return #s\nend\n",
    msg = "(a test showed it was not nil, and the assignment at 7:3 dropped that)",
    fix = "test `s` again after the assignment at 7:3 (`if s == nil then error(\"s is missing\") end`)",
  },
  {
    code = "iterator_extra", at = { line = 5, column = 23 },
    source = "local function it(): function(): integer\n  return function(): integer return 1 end\nend\nlocal f = it()\n" ..
      "for x in f, nil, nil, 3 do\n  print(x)\nend\n",
    msg = "a generic `for` takes an iterator, a state and a first control value", fix = "write at most three expressions",
  },
  {
    code = "iterator_variables", at = { line = 5, column = 11 },
    source = "local m: {string: integer} = {}\nlocal function pairs_of(): function(): (string, integer)\n  return function(): (string, integer) return \"a\", 1 end\nend\nfor a, b, c in pairs_of() do\nend\n",
    msg = "`c` is variable 3 of a `for`", fix = "name no more variables than the iterator returns",
  },
  {
    code = "list_loop", at = { line = 2, column = 13 },
    source = "local xs: {string} = {}\nfor i, s in xs do\n  print(i, s)\nend\n",
    msg = "`xs` is `{string}`, and a `for` calls what follows `in`", fix = "write `for i, s in ipairs(xs) do`",
  },
  {
    code = "list_loop", at = { line = 2, column = 10 },
    source = "local xs: {string} = {}\nfor s in xs do\n  print(s:upper())\nend\n",
    msg = "`xs` is `{string}`, and a `for` calls what follows `in`", fix = "write `for _, s in ipairs(xs) do`, as `cosmic fix` does",
  },
  {
    code = "loop_never_counts", at = { line = 2, column = 9 },
    source = "local xs = { 1, 2 }\nfor i = #xs, 1 do\n  print(i)\nend\n",
    msg = "this `for` counts up from `#xs` to `1`, so its body runs only where `#xs` is at most 1",
    fix = "to count down write `for i = #xs, 1, -1 do`, or test the length with an `if`",
  },
  {
    code = "loop_never_counts", at = { line = 2, column = 9 },
    source = "local xs = { 1, 2 }\nfor i = #xs, 0, 2 do\n  print(i)\nend\n",
    msg = "this `for` counts up from `#xs` to `0`, so its body runs only where `#xs` is at most 0",
    fix = "to count down write `for i = #xs, 0, -2 do`, or test the length with an `if`",
  },
  {
    code = "loop_never_counts", at = { line = 2, column = 9 },
    source = "local xs = { 1, 2 }\nfor i = #xs, -3 do\n  print(i)\nend\n",
    msg = "this `for` counts up from `#xs` to `-3`, so its body never runs", fix = "to count down write `for i = #xs, -3, -1 do`",
  },
  {
    code = "loop_never_counts", at = { line = 1, column = 9 }, source = "for i = 3, 1 do\n  print(i)\nend\n",
    msg = "this `for` counts up from `3` to `1`, so its body never runs", fix = "to count down write `for i = 3, 1, -1 do`",
  },
  {
    code = "loop_never_counts", at = { line = 1, column = 15 }, source = "for i = 3, 1, 0 do\n  print(i)\nend\n",
    msg = "the step of this `for` is 0, and Lua raises \"'for' step is zero\"", fix = "write the step the loop counts by",
  },
  {
    code = "not_callable", at = { line = 2, column = 10 },
    source = "local m: {string: integer} = {}\nfor k in m do\n  print(k)\nend\n",
    msg = "`m` is `{string: integer}`, which is no iterator function", fix = "iterate a list with `ipairs(...)`",
  },
  {
    code = "pattern_malformed", at = { line = 1, column = 24 }, source = "local x = (\"abc\"):find(\"a)\")\nprint(x)\n",
    msg = "the pattern of `find` is malformed: `)` closes no capture (at character 2), and Lua raises \"invalid pattern capture\"",
    fix = "escape it as `%)` to match the character, or open the capture with `(` before it",
  },
  {
    code = "format_malformed", at = { line = 1, column = 25 }, source = "local x = string.format(\"%y\", 1)\nprint(x)\n",
    msg = "the format of `string.format` is malformed: `%y` is not a valid conversion of `string.format` (at character 1), and Lua raises " ..
      "\"invalid conversion '%y' to 'format'\"",
    fix = "write `%d` or `%i` for an integer, `%f`, `%e` or `%g` for a number, `%s` for text",
  },
  {
    code = "pack_malformed", at = { line = 1, column = 23 }, source = "local x = string.pack(\"X\", 1)\nprint(x)\n",
    msg = "the format of `string.pack` is malformed: `X` aligns to nothing (at character 1), and Lua raises \"invalid next option " ..
      "for option 'X'\"",
    fix = "follow `X` with an option of a size, such as `Xi4`",
  },
  {
    code = "gsub_key", at = { line = 2, column = 30 }, source = "local repl: {integer: string} = {}\nlocal s = (\"abc\"):gsub(\"%w\", repl)\nprint(s)\n",
    msg = "the table of `gsub` is looked up with the captured text, a `string` as the key, and its keys are `integer`",
    fix = "declare the table `{string: string}`, or capture a position with `()` for integer keys",
  },
  {
    code = "sql_schema", at = { line = 2, column = 14 },
    source = "local Sqlite = require(\"cosmic.sqlite\")\nlocal schema S \"CREATE TABLE t (x\"\nprint(Sqlite, S)\n",
    modules = { ["cosmic.sqlite"] = "local record Handle\n  run: function(Handle, string, ?{integer}): boolean\n  rows: function(Handle, string): boolean\nend\n" ..
        "local record Schema\n  ddl: string\nend\nlocal record Options\n  schema?: Schema\nend\nlocal record Sqlite\n" ..
        "  schema: function(string): Schema\n  memory: function(?Options): Handle\nend\nSqlite.memory = error()\nreturn Sqlite\n" },
    msg = "SQLite refuses the DDL of the schema `S`: incomplete input", fix = "write DDL that SQLite runs, and that creates the tables alone",
  },
  {
    code = "sql_refused", at = { line = 4, column = 15 },
    source = "local Sqlite = require(\"cosmic.sqlite\")\nlocal schema S \"CREATE TABLE t (x)\"\n" ..
      "local db = Sqlite.memory({ schema = S })\nprint(db:rows(\"SELECT y FROM t\"))\n",
    modules = { ["cosmic.sqlite"] = "local record Handle\n  run: function(Handle, string, ?{integer}): boolean\n  rows: function(Handle, string): boolean\nend\n" ..
        "local record Schema\n  ddl: string\nend\nlocal record Options\n  schema?: Schema\nend\nlocal record Sqlite\n" ..
        "  schema: function(string): Schema\n  memory: function(?Options): Handle\nend\nSqlite.memory = error()\nreturn Sqlite\n" },
    msg = "`db` is a handle of the schema `S`, and SQLite refuses this SQL against it: no such column: y",
    fix = "name only the tables and columns the schema creates, in SQL that SQLite reads",
  },
  {
    code = "sql_parameters", at = { line = 4, column = 43 },
    source = "local Sqlite = require(\"cosmic.sqlite\")\nlocal schema S \"CREATE TABLE t (x)\"\n" ..
      "local db = Sqlite.memory({ schema = S })\nprint(db:run(\"INSERT INTO t VALUES (?1)\", { 1, 2 }))\n",
    modules = { ["cosmic.sqlite"] = "local record Handle\n  run: function(Handle, string, ?{integer}): boolean\n  rows: function(Handle, string): boolean\nend\n" ..
        "local record Schema\n  ddl: string\nend\nlocal record Options\n  schema?: Schema\nend\nlocal record Sqlite\n" ..
        "  schema: function(string): Schema\n  memory: function(?Options): Handle\nend\nSqlite.memory = error()\nreturn Sqlite\n" },
    msg = "the SQL binds 1 value, and 2 are given", fix = "give 1 value, one for each parameter, in order",
  },
  {
    code = "sql_column", at = { line = 5, column = 16 },
    source = "local Sqlite = require(\"cosmic.sqlite\")\nlocal schema S \"CREATE TABLE t (x INTEGER) STRICT\"\n" ..
      "local db = Sqlite.memory({ schema = S })\nlocal row = db:one(\"SELECT x FROM t\")\nprint(row:text(1))\n",
    modules = { ["cosmic.sqlite"] = "local record Row\n  text: function(Row, integer): string\nend\nlocal record Handle\n" ..
        "  one: function(Handle, string): Row\nend\nlocal record Schema\n  ddl: string\nend\nlocal record Options\n" ..
        "  schema?: Schema\nend\nlocal record Sqlite\n  schema: function(string): Schema\n  memory: function(?Options): Handle\n" ..
        "end\nSqlite.memory = error()\nreturn Sqlite\n" },
    msg = "column 1 is t.x, declared INTEGER in a STRICT table, so `text` raises on each of its cells", fix = "read it with `integer(1)`",
  },
  {
    code = "paren_is", at = { line = 2, column = 11 }, source = "local x: integer | string = 1\nlocal y = (x) is integer\nprint(y)\n",
    msg = "`(x) is ...` tests a value: the parentheses make `x` not a place, so the test narrows nothing",
    fix = "write `x is integer` without the parentheses, so that the test narrows it",
  },
  {
    code = "enum_member", at = { line = 2, column = 15 }, source = "local x = 1\nif type(x) == \"int\" then\n  print(x)\nend\n",
    msg = "`\"int\"` is not a member of `Lib.Type`, so the test is always false",
    fix = "write `\"nil\"`, `\"boolean\"`, `\"number\"`",
  },
  {
    code = "assign_repeated", source = "local x = 1\nx, x = 2, 3\n", at = { line = 2, column = 4 },
    msg = "`x` is assigned twice by one statement, and Lua leaves the order of the two open",
    fix = "assign `x` once, or in two statements in the order you mean",
  },
}

local function test_each_case_has_its_error_with_place_message_and_fix()
  local seen: mut {string: boolean} = {}
  local problems: mut {string} = {}
  for i, case in ipairs(CASES) do
    local module = case.module
    local r = if module ~= nil then Programs.runner()(case.source, module, case.modules) else
      Programs.run(case.source, case.modules) end
    local label = "case " .. tostring(i) .. " " .. case.code
    seen[case.code] = true
    if #r.before > 0 then
      problems[#problems + 1] = label .. ": the source has " .. table.concat(r.before, " ")
    elseif Programs.codes(r) ~= (case.codes or case.code) then
      problems[#problems + 1] = label .. ": has " .. Programs.codes(r) .. (if r.errors[1] ~= nil then " (" .. r.errors[1].msg .. ")" else "" end)
    else
      -- `codes` matched a code the case names, so the program has an error
      local e = Array.at(r.errors, #r.errors)
      for _, each in ipairs(r.errors) do
        if each.code == case.code then
          e = each
        end
      end
      if not has(e.msg, case.msg) then
        problems[#problems + 1] = label .. ": msg " .. e.msg .. "\n    wanted " .. case.msg
      end
      if not has(e.fix, case.fix) then
        problems[#problems + 1] = label .. ": fix " .. e.fix .. "\n    wanted " .. case.fix
      end
      local at = case.at
      if at ~= nil and (e.y ~= at.line or e.x ~= at.column) then
        problems[#problems + 1] = label .. ": at " .. tostring(e.y) .. ":" .. tostring(e.x) .. ", wanted " .. tostring(at.line) .. ":" .. tostring(at.column)
      end
    end
  end
  assert(#problems == 0, table.concat(problems, "\n"))
  for _, code in ipairs(Check.codes) do
    -- The names nothing uses have a test of their own (lang/check_unused_test.tl).
    if code ~= "unread" and tostring(code):find("^unused_") == nil then
      assert(seen[code] == true, code .. " has no case")
    end
  end
end

--- The first error of `source` with `code`, or a failure that prints what the source reported.
local function first_error(source: string, code: Codes.Code): Codes.Error
  local r = Programs.run(source)
  assert(#r.before == 0, table.concat(r.before, " "))
  for _, e in ipairs(r.errors) do
    if e.code == code then
      return e
    end
  end
  error("no " .. code .. " in " .. Programs.codes(r))
end

local function test_the_default_of_a_value_a_test_made_non_nil_is_deleted_not_made_a_comparison()
  -- `~= 0` for the integer left of `or` would only turn the error into `or_mix`.
  for _, field in ipairs({ "stop_year: integer?", "stop_year?: integer" }) do
    local e = first_error("local record C\n  " .. field .. "\nend\nlocal function f(c: C, y: integer): boolean\n" ..
        "  if c.stop_year == nil or y <= (c.stop_year or 9999) then\n    return true\n  end\n  return false\nend\n",
      "condition_type")
    assert(has(e.msg, "`c.stop_year` is `integer`"), e.msg)
    assert(has(e.fix, "never nil here"), e.fix)
    assert(has(e.fix, "a test before may have narrowed it"), e.fix)
    assert(has(e.fix, "delete `or ...`"), e.fix)
    assert(not has(e.fix, "~= 0"), e.fix)
  end
  local generic = first_error("local function h<T>(x: T?, d: T): T\n  if x == nil then\n    return d\n  end\n  return x or d\nend\n",
    "condition_type")
  assert(has(generic.fix, "a type parameter may be nil or false"), generic.fix)
  local own = first_error("local function g(y: integer?): integer\n  return (y or 9) or 3\nend\n", "condition_type")
  assert(has(own.fix, "is never nil, so the default") and not has(own.fix, "narrowed"), own.fix)
  local bare = first_error("local n = 1\nif n then\nend\n", "condition_type")
  assert(has(bare.fix, "remove the condition") and has(bare.fix, "declare it `integer?` and write the test `n ~= nil`"), bare.fix)
  local text = first_error("local s = \"a\"\nlocal t = s or \"b\"\n", "condition_type")
  assert(has(text.fix, "delete `or ...`") and not has(text.fix, "~="), text.fix)
end

--- 0 is true in Lua, so `~= 0` is no other spelling of a number as a condition: it is told only for what an operator gives,
--- which no declaration makes nil.
local function test_a_number_as_a_condition_is_told_to_be_removed_or_declared_optional()
  local function fix(source: string): string
    return first_error(source, "condition_type").fix
  end
  local value = fix("local function f(v: number): string\n  return v and \"x\" or \"none\"\nend\n")
  assert(has(value, "declare it `number?`") and has(value, "`v ~= nil`") and not has(value, "~= 0"), value)
  local tested = fix("local function f(v: number?)\n  if v ~= nil then\n    if v then end\n  end\nend\n")
  assert(has(tested, "remove the condition: `v` is not nil here") and not has(tested, "declare"), tested)
  local called = fix("local function f(s: string)\n  if #s and s:len() then end\nend\n")
  assert(has(called, "write the test: `#s ~= 0`"), called)
  local answer = fix("local function f(s: string)\n  if s:len() then end\nend\n")
  assert(has(answer, "remove the condition") and not has(answer, "declare"), answer)
  local masked = fix("local function f(v: integer)\n  if v & 1 then end\nend\n")
  assert(has(masked, "write the test: `v & 1 ~= 0`") and not has(masked, "declare"), masked)
end

--- The `mut` that makes the elements of a field writable stands before its type, not before its name.
--- The fix of a value returned with no return list, of an argument that may be nil and of `or` with another type is what to
--- write, and a program that writes it is taken.
local function test_a_fix_shows_the_whole_of_what_to_write()
  local get = "local function get(s: string): (string) | (nil, integer)\n  if s == \"\" then return nil, 1 end\n  return s\nend\n"
  local calls: {{string}} = {
    { "return 1, \"x\"", "(integer, string)" }, { "return get(\"a\")", "(string) | (nil, integer)" }, { "return get(\"a\")!", "string" },
  }
  for _, case in ipairs(calls) do
    local body, list = case[1]!, case[2]!
    local fix = first_error(get .. "print(pcall(function() " .. body .. " end))\n", "return_unexpected").fix
    assert(has(fix, "as in `function(): " .. list .. " return ... end`"), fix)
    local taken = Programs.codes(Programs.run(get .. "print(pcall(function(): " .. list .. " " .. body .. " end))\n"))
    assert(taken == "", taken .. " of " .. list)
  end
  local lists = "local lists: mut {string: mut {integer}} = {}\n"
  local field = first_error(lists .. "table.insert(lists[\"a\"], 1)\n", "overload_none").fix
  assert(has(field, "argument 1, `lists[\"a\"]`, may be nil") and has(field, "`local v = lists[\"a\"]`, then `if v ~= nil then`"), field)
  assert(Programs.codes(Programs.run(lists .. "local v = lists[\"a\"]\nif v ~= nil then\n  table.insert(v, 1)\nend\n")) == "")
  local named = first_error(lists .. "local v = lists[\"a\"]\ntable.insert(v, 1)\n", "overload_none").fix
  assert(has(named, "test it first (`if v ~= nil then`)"), named)
  -- A test of a local that a function assigns narrows nothing.
  local held = first_error("local xs: mut {integer}? = nil\nlocal function s() xs = {} end\ns()\ntable.insert(xs, 1)\n", "overload_none").fix
  assert(has(held, "`local v = xs`"), held)
  -- An argument of another type is refused for that, nil or not.
  local other = first_error("local function f(s: string?)\n  table.insert(s, 1)\nend\nprint(f)\n", "overload_none").fix
  assert(not has(other, "may be nil"), other)
  -- What no test narrows is bound first, and a value with no type from its place gets one.
  local count = "local function count(): integer?\n  return nil\nend\nlocal enum Color \"red\" \"blue\" end\n"
  local bound = first_error(count .. "local n: integer | Color = count() or \"red\"\nprint(n)\n", "or_mix").fix
  assert(has(bound, "(`local v = count()`) and write the test: `if v ~= nil then v else \"red\" end`"), bound)
  assert(Programs.codes(Programs.run(count .. "local v = count()\nlocal n: integer | Color = if v ~= nil then v else \"red\" end\nprint(n)\n")) == "")
  local printed = first_error(count .. "local n = count()\nprint(n or \"none\")\n", "or_mix").fix
  local typed = printed:match("write the test: `(.*)`$") or ""
  assert(has(typed, "local w: ") and Programs.codes(Programs.run(count .. "local n = count()\n" .. typed .. "\nprint(w)\n")) == "", printed)
  -- A module and a call that never returns have no return list to write.
  for _, body in ipairs({ "return string", "return {string}", "return error(\"x\")" }) do
    local plain = first_error("print(pcall(function() " .. body .. " end))\n", "return_unexpected").fix
    assert(has(plain, "`function f(): T`"), plain)
  end
end

--- The values that a function returns with no return list are told once, with the one list that takes them all: a
--- program that writes it, and tests what it is told to, is taken. A call of the function is no error of its own.
local function test_a_function_with_no_return_list_is_told_one_list_that_takes_every_return()
  local head, tail = "local function f(xs: {string}, n: integer)", "\nend\nlocal v, why = f({}, 1)\nprint(v, why)\n"
  local cases: {{string}} = {
    { "\n  if n == 1 then return \"a\" end\n  return nil, \"none\"", "(string) | (nil, string)", "" },
    { "\n  if n == 1 then return true end\n  return false, \"none\"", "(true) | (false, string)", "" },
    { "\n  if n == 1 then return n, \"\" end\n  return nil, \"none\"", "(integer?, string)", "" },
    { "\n  if n == 1 then return xs[n] end\n  if n == 2 then return \"a\" end\n  return nil, \"none\"", "(string) | (nil, string)",
      "test the first value of the `return` on line 2, which may be nil" },
  }
  for _, case in ipairs(cases) do
    local body, list, note = case[1]!, case[2]!, case[3]!
    local made = Programs.run(head .. body .. tail)
    assert(Programs.codes(made) == "return_unexpected", Programs.codes(made) .. " of " .. body)
    local e = made.errors[1]!
    assert(has(e.fix, "`): " .. list .. "`") and has(e.fix, note), e.fix)
    local tested = body:gsub("return xs%[n%]", "local x = xs[n] if x ~= nil then return x end")
    local taken = Programs.codes(Programs.run(head .. ": " .. list .. tested .. tail))
    assert(taken == "", taken .. " of " .. list)
  end
  local recursive = Programs.run("local function f(n: integer)\n  if n == 0 then return 1 end\n  return n * f(n - 1)\nend\nprint(f(3))\n")
  assert(Programs.codes(recursive) == "return_unexpected" and has(recursive.errors[1]!.fix, "`): integer`"), Programs.codes(recursive))
  -- A call ahead of the first `return`, or of a function below, is no error of its own; one of another function is.
  assert(Programs.codes(Programs.run("local function f(n: integer)\n  if n > 0 then\n    local x = f(n - 1)\n    return x\n  end\n" ..
      "  return 1\nend\nlocal v: integer = f(3)\nprint(v + f(1))\n")) == "return_unexpected")
  local other = Programs.codes(Programs.run("local function good(n: integer)\n  print(n)\nend\nlocal function bad(n: integer)\n  return n\nend\n" ..
      "local x: string = good(1)\nprint(x, bad(1))\n"))
  assert(other == "return_unexpected value_count" or other == "value_count return_unexpected", other)
  -- The words for a list of one value given nothing offer no list that the `return` would not fit either.
  local empty = first_error("local function f(n: integer): string\n  if n == 1 then return end\n  return \"a\"\nend\nprint(f(1))\n", "return_arity").fix
  assert(empty == "return 1 value, or change the declared return list", empty)
  local bare = first_error("local function f(n: integer)\n  if n == 1 then return end\n  if n == 2 then return n end\nend\nf(1)\n",
    "return_unexpected")
  assert(has(bare.fix, "`): integer?`") and has(bare.fix, "give the `return` on line 2 a value too") and
      has(bare.fix, "end the function with a `return` too"), bare.fix)
  -- A `return nil` beside a reason, a type no program writes and a second value that is no reason.
  local short = first_error("local function f(n: integer)\n  if n == 1 then return nil end\n  if n == 2 then return nil, \"x\" end\n" ..
      "  return n\nend\nf(1)\n", "return_unexpected").fix
  assert(has(short, "`): (integer) | (nil, string)`") and has(short, "make the `return` on line 2 give the values of the list that begins with `nil`"), short)
  local point = "local record P\n  x: integer\nend\nlocal function f(p: P?)\n  if p ~= nil then return p end\n  return { x = 0 }\nend\nf(nil)\n"
  assert(has(first_error(point, "return_unexpected").fix, "`): P`"), first_error(point, "return_unexpected").fix)
  -- `T?, string` only where each value has the reason "", as the build wants; a function type in parentheses; a type of
  -- another module with its module, and none of a function's own body.
  local held = first_error("local function f(n: integer, s: string)\n  if n == 1 then return n, s end\n  return nil, \"x\"\nend\nf(1, \"\")\n",
    "return_unexpected").fix
  assert(has(held, "`): (integer, string) | (nil, string)`"), held)
  local maybe = first_error("local function f(n: integer?, s: string)\n  return n, s\nend\nf(1, \"\")\n", "return_unexpected").fix
  assert(has(maybe, "`): (integer, string)`") and has(maybe, "test the first value of the `return` on line 2"), maybe)
  local made = first_error("local function g(n: integer): integer\n  return n\nend\nlocal function f()\n  return g, 1\nend\nf()\n", "return_unexpected").fix
  assert(has(made, "`): ((function(integer): integer), integer)`"), made)
  local inner = first_error("local function f()\n  local record R\n    x: integer\n  end\n  local r: R = { x = 1 }\n  return r\nend\nf()\n", "return_unexpected").fix
  assert(has(inner, "`function f(): T`"), inner)
  local code = first_error("local function f(n: integer)\n  if n == 1 then return n, 1 end\n  return nil, 0\nend\nf(1)\n", "return_unexpected").fix
  assert(has(code, "`): (integer, integer) | (nil, integer)`"), code)
  local none = first_error("local function f(n: integer)\n  if n == 1 then return n, n end\n  return n\nend\nf(1)\n", "return_unexpected")
  assert(has(none.fix, "no one list takes the values that they give now") and has(none.msg, "as does the `return` on line 3"), none.msg)
end

--- A `return` of too few values is told the list that the function's own `return`s give, where one takes them all.
local function test_a_return_of_too_few_values_is_told_the_list_its_function_gives()
  local body = "\n  if n == 1 then return n end\n  return nil, \"none\"\nend\nlocal v, why = f(1)\nprint(v, why)\n"
  local fix = first_error("local function f(n: integer): integer?, string" .. body, "return_arity").fix
  assert(fix == "return 2 values, or declare the list that its `return`s give, `(integer) | (nil, string)`", fix)
  assert(Programs.codes(Programs.run("local function f(n: integer): (integer) | (nil, string)" .. body)) == "")
  -- A nil after the values of a list is one value too many.
  local more = first_error("local function f(n: integer): (integer) | (nil, string)\n  if n == 1 then return n, nil end\n" ..
      "  return nil, \"none\"\nend\nprint(f)\n", "return_arity").fix
  assert(has(more, "write `return n`, with no nil after it") and has(more, "`(integer) | (nil, string)`"), more)
end

--- A type that admits nil is spelled as the grammar takes it, and a part of a type that was refused is not named.
local function test_a_type_in_a_fix_is_one_a_program_can_write()
  local never = first_error("local function f(g: function(integer): integer?)\n  if g ~= nil then print(g(1)) end\nend\nprint(f)\n",
    "compare_disjoint").fix
  assert(has(never, "`(function(integer): integer?)?`"), never)
  local grid = Programs.run("local record Grid\n  cells: {{integer?}}\nend\nlocal function f(g: Grid)\n  g.cells[1] = {}\nend\nprint(f)\n")
  local views = 0
  for _, e in ipairs(grid.errors) do
    assert(not has(e.msg .. e.fix, "invalid"), e.msg .. e.fix)
    if e.code == "view_written" and has(e.msg, "`{...}`") then views = views + 1 end
  end
  assert(views == 1, Programs.codes(grid))
end

--- A field of another type is not advised: following that would be refused again.
local function test_a_record_that_holds_another_type_is_not_told_to_pass_its_field()
  local fix = first_error("local record Spec<T>\n  n: T\nend\nlocal record Typed<T>\n  spec: Spec<T>\nend\n" ..
      "local function run(s: Spec<integer>): integer\n  return s.n\nend\nlocal job: Typed<string> = { spec = { n = \"a\" } }\nprint(run(job))\n",
    "not_assignable").fix
  assert(has(fix, "pass a value of type `Spec<integer>`") and not has(fix, "job.spec"), fix)
end

--- The line named is that of the test that left no list with a nil for the value: another test may leave out other lists.
local function test_a_settled_nil_test_names_the_line_that_settled_it()
  local function told(lists: string, body: string): string
    return first_error("local function get(): " .. lists .. "\n  return nil, nil\nend\nlocal text, num = get()\n" .. body ..
        "if text ~= nil then print(text) end\n", "compare_disjoint").fix
  end
  local three = "(string, integer) | (string, nil) | (nil, nil)"
  local first = told(three, "if text == nil then return end\nassert(num ~= nil)\n")
  assert(has(first, "the test on line 5 already"), first)
  local own = told("(string?, integer) | (nil, nil)", "assert(num ~= nil)\nif text == nil then return end\n")
  assert(has(own, "the code above it already"), own)
  local either = told(three, "if tostring(1) == \"1\" then\n  assert(text ~= nil)\nelse\n  assert(text ~= nil)\nend\n")
  assert(has(either, "the code above it already"), either)
end

--- An append whose value runs code stays an append: a map has no length to append at. The hole it may leave is told apart.
local function test_an_append_of_a_call_to_a_view_is_told_to_declare_an_array()
  local source = "local function f(xs: {integer}, g: function(): integer)\n  xs[#xs + 1] = g()\nend\n"
  local fix = first_error(source, "view_written").fix
  assert(has(fix, "declare `xs` `mut {integer}` where it is made or received"), fix)
  local hole = first_error(source, "array_hole").fix
  assert(has(hole, "take the value first"), hole)
end

local function test_a_view_held_by_a_field_is_told_the_whole_declaration_of_the_field()
  local function fix(fields: string, body: string, code: Codes.Code): string
    return first_error("local record Room\n  " .. fields .. "\nend\nlocal function f(r: Room)\n  " .. body .. "\nend\n", code).fix
  end
  local fixed = fix("items: {string}", "r.items[#r.items + 1] = \"a\"", "view_written")
  assert(fixed == "declare the field `items: mut {string}` in `Room`", fixed)
  local reassigned = fix("mut items: {string: integer}", "r.items[\"a\"] = 1", "view_written")
  assert(reassigned == "declare the field `mut items: mut {string: integer}` in `Room`", reassigned)
  local optional = fix("items: {string}?", "if r.items ~= nil then r.items[1] = \"a\" end", "view_written")
  assert(optional == "declare the field `items: mut {string}?` in `Room`", optional)
  local passed = fix("items: {string}", "table.insert(r.items, \"a\")", "overload_none")
  assert(has(passed, "declare the field `items: mut {string}` in `Room`"), passed)
  local removed = fix("items: {string}", "table.remove(r.items)", "view_as_mut")
  assert(has(removed, "declare the field `items: mut {string}` in `Room`"), removed)
  local generic = first_error("local record Box<T>\n  items: {T}\nend\nlocal function f(b: Box<string>)\n  b.items[1] = \"a\"\nend\n",
    "view_written").fix
  assert(generic == "declare the field `items` in `Box` with `mut` before its type: `items: mut ...`", generic)
  local hole = fix("items: {string}", "r.items[5] = \"a\"", "view_written")
  assert(hole == "declare the field `items: mut {integer: string}` (a map: this write may leave a hole in an array) in `Room`", hole)
  local open_hole = first_error("local record Box<T>\n  items: {T}\nend\nlocal function f(b: Box<string>)\n  b.items[5] = \"a\"\nend\n",
    "view_written").fix
  assert(has(open_hole, "`items: mut {integer: ...}` (a map: "), open_hole)
  -- A field an interface declares is written there, and again where a record that lists it declares it too.
  local body = "local function f(r: A)\n  r.xs[1] = \"a\"\nend\n"
  local inherited = first_error("local interface I\n  xs: {string}\nend\nlocal record A is I\n  n: integer\nend\n" .. body, "view_written").fix
  assert(inherited == "declare the field `xs: mut {string}` in `I`", inherited)
  local again = first_error("local interface I\n  xs: {string}\nend\nlocal record A is I\n  xs: {string}\nend\n" .. body, "view_written").fix
  assert(again == "declare the field `xs: mut {string}` in `A` and in `I`", again)
  local nested = first_error("local record In\n  xs: {string}\nend\nlocal record Out\n  ins: {In}\nend\n" ..
      "local function f(o: Out)\n  for _, i in ipairs(o.ins) do i.xs[1] = \"a\" end\nend\n", "view_written").fix
  assert(has(nested, "declare the field `xs: mut {string}` in `In`"), nested)
  -- A call's declared result, a method's and `!` lead to the field as a local does.
  local room = "local class M\n  function get(self): (Room) | (nil, string) return nil, \"\" end\nend\n" ..
    "local function mk(): Room return { xs = {} } end\nlocal function f(u: Room?, m: M)\n  "
  for _, object in ipairs({ "u!", "mk()", "m:get()!" }) do
    local through = first_error("local record Room\n  xs: {string}\nend\n" .. room .. object .. ".xs[1] = \"a\"\nend\n",
      "view_written").fix
    assert(through == "declare the field `xs: mut {string}` in `Room`", object .. ": " .. through)
  end
  -- what it says to write is taken
  for _, field in ipairs({ "items: mut {string}", "items: mut {string}?" }) do
    local r = Programs.run("local record Room\n  " .. field .. "\nend\nlocal function f(r: Room)\n" ..
        "  if r.items ~= nil then r.items[1] = \"a\" end\nend\n")
    for _, e in ipairs(r.errors) do
      assert(e.code ~= "view_written", field .. ": " .. e.msg)
    end
  end
end

--- A probe of a module's table (`Http and nil`, `if Fs then`) always holds: it is taken, and `and` answers the right.
local function test_a_module_table_is_a_condition_that_always_holds()
  local module = { ["m.fs"] = "local record Fs\n  x: integer\nend\nreturn Fs\n" }
  for _, source in ipairs({
      "local Fs = require(\"m.fs\")\nlocal r = Fs and nil\nlocal s: string = Fs and \"a\"\nif Fs then\n  print(r, s)\nend\n",
      "local Fs = require(\"m.fs\")\nwhile not Fs do\nend\n",
  }) do
    local r = Programs.run(source, module)
    assert(#r.before == 0 and #r.errors == 0, Programs.codes(r) .. " in\n" .. source)
  end
  -- A default of it is still never used, and a function is still no condition.
  local r = Programs.run("local Fs = require(\"m.fs\")\nlocal t = Fs or 1\nprint(t)\n", module)
  assert(Programs.codes(r) == "condition_type", Programs.codes(r))
  local f = first_error("local function g() end\nif g then\nend\n", "condition_type")
  assert(has(f.fix, "never false"), f.fix)
end

--- `or` of a boolean and a `true?` (an effect's `(true) | (nil, Failure)`) is a `true?`, and a condition.
local function test_a_boolean_or_an_optional_true_is_a_condition()
  local r = Programs.run("local function f(): true?\n  return true\nend\nlocal why: string? = nil\nlocal ok = f()\n" ..
      "if why == nil or ok then\n  print(1)\nend\n")
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  local maybe = first_error("local function f(b: boolean, c: boolean?): boolean\n  return b or c\nend\n", "or_mix")
  assert(has(maybe.msg, "`or` of a boolean and another type"), maybe.msg)
end

local function test_a_needless_default_of_an_index_read_says_what_made_it_never_nil()
  local e = first_error("local function f(xs: {number}): number\n  assert(#xs == 6)\n  return xs[5] or 0\nend\n", "condition_type")
  assert(has(e.fix, "`xs[5]` is never nil here (a loop that counts its keys, or an earlier test or `assert` of it or its length"),
    e.fix)
  assert(has(e.fix, "until a call or a write to what it indexes"), e.fix)
end

local function test_a_write_through_a_view_read_out_of_a_collection_names_the_inner_mut()
  local e = first_error("local function f(t: mut {integer: {integer: number}}, k: integer)\n  local sum = t[k]\n" ..
      "  if sum ~= nil then\n    sum[1] = 2\n  end\nend\n", "view_written")
  assert(has(e.fix, "one read out of a collection is `mut` where that collection's type says so (`{K: mut {integer: number}}`)"),
    e.fix)
  local array = first_error("local function f(t: mut {string: {number}})\n  local row = t[\"a\"]\n  if row ~= nil then\n" ..
      "    row[1] = 2\n  end\nend\n", "view_written")
  assert(has(array.fix, "that collection's type says so"), array.fix)
  local parameter = first_error("local function g(p: {string: number})\n  p[\"a\"] = 1\nend\n", "view_written")
  assert(not has(parameter.fix, "read out of a collection"), parameter.fix)
end

local function test_a_local_given_nil_alone_is_told_to_be_declared_optional()
  -- A function that may run before the last store reads it.
  local e = first_error("local function f(xs: {integer}): integer\n  local x = nil\n  local get = function(): integer? return x end\n" ..
      "  for _, v in ipairs(xs) do\n    x = v\n  end\n  return get() or 0\nend\n", "not_assignable")
  assert(has(e.fix, "`local x: integer? = nil`"), e.fix)
  assert(not has(e.fix, "pass a value of type `nil`"), e.fix)
  local optional = first_error("local function f(xs: {string}): string\n  local x = nil\n  local get = function(): string? return x end\n" ..
      "  x = xs[1]\n  return get() or \"\"\nend\n",
    "not_assignable")
  assert(has(optional.fix, "`local x: string? = nil`"), optional.fix)
  -- What is declared `nil` and is no local keeps the plain fix.
  local parameter = first_error("local function f(_x: nil)\nend\nf(3)\n", "not_assignable")
  assert(has(parameter.fix, "pass a value of type `nil`") and not has(parameter.fix, "local"), parameter.fix)
end

local function test_a_call_returned_past_the_declared_results_is_told_the_parentheses_that_cut_it()
  local e = first_error("local function g(): integer?, string\n  return 1, \"\"\nend\nlocal function f(): integer\n" ..
      "  return assert(g())\nend\n", "return_arity")
  assert(has(e.fix, "write `(assert(g()))` to return its first value alone"), e.fix)
end

local function test_a_value_returned_where_nothing_is_answered_is_told_the_statement()
  local e = first_error("local function run(_f: function())\nend\nlocal function g(): integer\n  return 1\nend\n" ..
      "run(function() return g() end)\n", "return_unexpected")
  assert(has(e.fix, "write the call as a statement, with no `return`"), e.fix)
  local value = first_error("local function f()\n  return 1\nend\n", "return_unexpected")
  assert(not has(value.fix, "statement"), value.fix)
end

--- `or` cuts a call to its first value, so deleting a needless default of a call could return or pass the values after
--- it: the fix keeps the cut with parentheses.
local function test_the_needless_default_of_a_call_is_replaced_by_parentheses_not_deleted()
  local e = first_error("local function f(x: string): string\n  return string.gsub(x, \" \", \"\") or \"\"\nend\n",
    "condition_type")
  assert(has(e.fix, "is never nil, so the default is never used"), e.fix)
  assert(has(e.fix, "replace `string.gsub(x, \" \", \"\") or \"\"` with `(string.gsub(x, \" \", \"\"))`"), e.fix)
  assert(not has(e.fix, "delete `or ...`"), e.fix)
  local method = first_error("local function f(x: string): string\n  local s = x:gsub(\"a\", \"b\") or \"\"\n  return s\nend\n",
    "condition_type")
  assert(has(method.fix, "with `(x:gsub(\"a\", \"b\"))`"), method.fix)
  -- A call that returns one value loses nothing to the deletion.
  local one = first_error("local function f(x: string): string\n  local s = x:upper() or \"\"\n  return s\nend\n",
    "condition_type")
  assert(has(one.fix, "delete `or ...`") and not has(one.fix, "replace"), one.fix)
  local tailed = first_error("local function g(): string, string...\n  return \"a\"\nend\n" ..
      "local function f(): string\n  return g() or \"\"\nend\n", "condition_type")
  assert(has(tailed.fix, "with `(g())`"), tailed.fix)
  -- A call already in parentheses returns one value: the default goes.
  local paren = first_error("local function f(x: string): string\n  return (x:upper()) or \"\"\nend\n", "condition_type")
  assert(has(paren.fix, "delete `or ...`"), paren.fix)
end

--- A return of a call that returns more values than the function does says to cut it with parentheses.
local function test_a_return_of_a_call_with_values_to_spare_is_told_to_parenthesize_it()
  local e = first_error("local function f(x: string): string\n  return string.gsub(x, \" \", \"\")\nend\n", "return_arity")
  assert(has(e.fix, "`string.gsub(x, \" \", \"\")` is the last value and returns 2 values"), e.fix)
  assert(has(e.fix, "write `(string.gsub(x, \" \", \"\"))` to return its first value alone"), e.fix)
  -- Too few values are not mended by parentheses.
  local short = first_error("local function f(): integer, string\n  return 1\nend\n", "return_arity")
  assert(not has(short.fix, "first value alone"), short.fix)
end

local TWO <const> = "local function two(): string?, string\n  return nil, \"x\"\nend\n"

local function test_a_call_that_answers_several_values_as_the_last_argument_says_where_they_land()
  local e = first_error(TWO .. "local function w(p: string, s: string, n: integer?)\nend\nw(\"a\", assert(two()))\n",
    "not_assignable")
  assert(has(e.fix, "`assert(two())` is the last argument and returns 2 values"), e.fix)
  assert(has(e.fix, "value 2 lands in the following parameter"), e.fix)
  assert(has(e.fix, "`(assert(two()))`"), e.fix)
  assert(has(e.fix, "bind it to a local"), e.fix)
  assert(has(e.fix, "`assert(f())` passes every value of `f()` through"), e.fix)
  local arity = first_error(TWO .. "local function h(s: string)\nend\nh(assert(two()))\n", "arity")
  assert(has(arity.fix, "`assert(two())` is the last argument and returns 2 values"), arity.fix)
  assert(has(arity.fix, "are passed as further arguments"), arity.fix)
  assert(has(arity.fix, "write `(assert(two()))`"), arity.fix)
  -- A single-valued last argument, and a parenthesized call, have nothing to spill.
  local plain = first_error("local function w(s: string, n: integer?)\nend\nw(\"a\", \"b\")\n", "not_assignable")
  assert(not has(plain.fix, "values 2.."), plain.fix)
end

--- The orders that stand with no parentheses: comparisons under `and` and `or`, arithmetic and `..` in a comparison, the
--- arithmetic a school teaches, a chain that groups either way, and a sign or `not` where it binds first.
local function test_the_usual_orders_of_operators_need_no_parentheses()
  local head = "local a, b, c = 6, 3, 2\nlocal p, q, r = true, false, true\nlocal s = \"x\"\n"
  for _, written in ipairs({
      "p and q and r", "p or q or r", "a < b and b < c", "a == b or b ~= c", "p and not q", "not p or q",
      "a + 1 < b - 1", "a * b >= c % b", "a ^ 2 > b", "s .. s == s", "a + b * c - a // b", "a - b - c + a",
      "a * b * c", "2 * a ^ 2 + b ^ 2", "a | b | c", "a & b & c", "a ~ b ~ c", "s .. s .. s", "2 ^ -a", "-a * b",
      "~a & b", "#s + a", "a * -b", "(p and q) or r", "(a & b) == c", "not not p", "not p is boolean", "p is boolean and q",
  }) do
    local r = Programs.run(head .. "print(" .. written .. ")\n")
    assert(Programs.codes(r):find("mixed_operators", 1, true) == nil, written)
  end
end

local function test_every_code_has_a_row_with_a_rule_a_reason_and_a_fix_and_the_catalog_names_each_once()
  local owned: mut {string: boolean} = {}
  for _, row in ipairs(Check.catalog) do
    assert(owned[row.code] ~= true, row.code .. " is in the catalog twice")
    owned[row.code] = true
    assert(row.rule ~= "" and row.why ~= "" and row.fix ~= "")
  end
  for _, code in ipairs(Check.codes) do
    local row = Codes.row(code)
    assert(row ~= nil and row.code == code, code .. " has no row")
  end
  for code in pairs(owned) do
    local listed = false
    for _, each in ipairs(Check.codes) do
      listed = listed or tostring(each) == code
    end
    assert(listed, code .. " is in the catalog and not in the list of codes")
  end
end

local function test_the_codes_the_declarations_also_have_take_their_rows_from_there()
  local Declarations = require("lang.declarations")
  local owned: {Codes.Code} = { "float_key", "array_of_optional", "param_untyped" }
  for _, code in ipairs(owned) do
    local row = assert(Codes.row(code))
    local theirs: Declarations.Row? = nil
    for _, r in ipairs(Declarations.catalog) do
      if tostring(r.code) == tostring(code) then
        theirs = r
      end
    end
    assert(theirs ~= nil and theirs.rule == row.rule and theirs.why == row.why and theirs.fix == row.fix,
      code .. " has a row of its own, not lang.declarations'")
  end
end

-- programs that stand ------------------------------------------------------------------------------

--- Programs that follow the rules, each checked clean.
local STANDING <const>: {string: string} = {
  ["records and literals"] = [[
local enum Color "red" "green" end
local record Point
  x: number
  y: number
  color: Color
  mut label?: string
end
local record Line
  from: Point
  to: Point
  tags: mut {string}
end
local p: Point = { x = 1, y = 2.5, color = "red" }
local line: Line = { from = p, to = { x = 0, y = 0, color = "green", label = "o" }, tags = {} }
p.label = "start"
line.tags[#line.tags + 1] = "a"
local c: Color = if p.x > 1 then "red" else "green" end
]],
  ["arithmetic, concatenation and comparison"] = [[
local a: integer = 1
local b: number = 2.5
local sum = a + b
local whole: integer = ((a * 2) // 3) % 5
local ratio: number = a / 2
local power: number = a ^ 2
local bits: integer = (a & 3) | ((a << 1) ~ a)
local text: string = "n=" .. tostring(a) .. "!"
local less: boolean = a < b
local same: boolean = "a" < text
local neg: integer = -a
local length: integer = #text
local ok: boolean = (not less and same) or a == 1
]],
  ["optionals, defaults and honest or"] = [[
local function find(): string?
  return nil
end
local s: string = find() or "none"
local n: number = tonumber("1") or 0
local b: boolean = true or false
local maybe: string? = nil
local both: string? = find() or nil
if maybe then
end
while find() do
end
]],
  ["calls, overloads and methods"] = [[
local function opt(a: integer, b?: string, ...: number): string
  return b or "d"
end
local x = opt(1)
local y = opt(1, "b", 2.5, 3)
local up: string = ("abc"):upper()
local s = "abc"
local sub: string = s:sub(1, 2)
local replaced, count = s:gsub("a", "b")
local mapped = s:gsub("a", function(c: string): string return c end)
local function two(): integer, string
  return 1, "a"
end
local one, other = two()
print(two())
print(opt(1), 2, "x")
local last: string = string.format("%d", one)
]],
  ["function literals take their types from the position"] = [[
local function apply(f: function(integer, string): string): string
  return f(1, "a")
end
local r: string = apply(function(n, s) return s .. tostring(n) end)
local handlers: {string: function(integer): integer} = {
  double = function(n) return n * 2 end,
}
local never: function(string): never = function(m) error(m) end
]],
  ["loops"] = [[
local xs: mut {integer} = {}
for i = 1, 10 do
  xs[#xs + 1] = i
end
for i = 10, 1, -2 do
  local half: integer = i // 2
end
local record State
  mut n: integer
end
local state: State = { n = 0 }
local function counter(): function(): integer?
  return function(): integer?
    state.n = state.n + 1
    return state.n
  end
end
for v in counter() do
  local doubled: integer = v * 2
end
repeat
  xs = {}
until #xs == 0
]],
  ["indexes and writes"] = [[
local m: mut {string: integer} = {}
m["a"] = 1
m["b"] = nil
local got: integer = m["a"] or 0
local xs: mut {string} = {}
xs[#xs + 1] = "a"
]],
  ["returns of several lists"] = [[
local function a(): string?, string
  return nil, "why"
end
local function b(s: string): string?, string
  if s == "" then
    return nil, "empty"
  end
  return s, ""
end
local function c(): (true, integer) | (false, string)
  return true, 1
end
local function d(): (true, integer) | (false, string)
  return false, "no"
end
local function e(): string?, string
  return b("x")
end
local function f(): never
  error("never")
end
]],
  ["generic calls over unions and iterators"] = [[
local function first<T>(xs: {T}): T?
  return xs[1]
end
local function widest(u: {integer} | {number}): number?
  return first(u)
end
local function sum(u: ({integer} | {number})?): number
  local total: number = 0
  if u ~= nil then
    for _, v in ipairs(u) do
      total = total + v
    end
  end
  return total
end
local names: {string: integer} = {}
for k, v in pairs(names) do
  print(k, v)
end
local whole: {integer} = { 1 }
local parts: {number} = { 1.5 }
print(widest(whole), sum(parts))
]],
  ["modules"] = [[
local M = require("m")
local v: integer = M.f(1)
local w: integer = M.count
]],
}

local MODULES <const>: {string: string} = {
  m = "local record M\n  count: integer\nend\nfunction M.f(a: integer): integer\n  return a\nend\nM.count = 1\nreturn M\n",
}

--- The first error of `source` with `code`; fails, printing what `source` reported, when it has none.
local function error_of(source: string, code: Codes.Code): Codes.Error
  local r = Programs.run(source)
  assert(#r.before == 0, table.concat(r.before, " "))
  for _, e in ipairs(r.errors) do
    if e.code == code then
      return e
    end
  end
  error("no " .. code .. " in " .. Programs.codes(r))
end

local function test_a_literal_that_leaves_out_an_optional_field_tells_it_from_a_field_that_may_be_left_out()
  local source = "local record R\n  name: string\n  note: string?\nend\nlocal r: R = { name = \"a\" }\n"
  local e = error_of(source, "literal_missing")
  assert(has(e.msg, "leaves out `note`"), e.msg)
  assert(has(e.fix, "`note = nil` for a value that may be nil"), e.fix)
  assert(has(e.fix, "`note: string?` is a field that must be written, though it may hold nil"), e.fix)
  assert(has(e.fix, "`note?: string` is a field that may be left out"), e.fix)
  -- No field that may hold nil, nothing to tell apart: the fix names the first field left out, with its own type.
  local plain = error_of("local record R\n  count: integer\nend\nlocal r: R = {}\n", "literal_missing")
  assert(not has(plain.fix, "must be written"), plain.fix)
  assert(has(plain.fix, "declare the field `count?: integer`"), plain.fix)
  -- No field may hold nil, so the fix offers no `= nil`: a `count = nil` is refused in turn.
  assert(not has(plain.fix, "= nil"), plain.fix)
end

local function test_a_list_of_texts_given_for_a_text_says_to_join_it()
  local e = error_of("local lines: {string} = { \"a\", \"b\" }\nlocal s: string = lines\nprint(s)\n", "not_assignable")
  assert(has(e.fix, "`table.concat(lines, \"\\n\")`"), e.fix)
  -- A list of numbers is no list of texts: the fix stays the general one.
  local n = error_of("local xs: {integer} = { 1 }\nlocal s: string = xs\nprint(s)\n", "not_assignable")
  assert(not has(n.fix, "table.concat"), n.fix)
end

--- A fix that tests a value for nil writes the statement the place takes: a raise in the module's chunk and in a
--- function whose results take no nil, `return nil, "..."` where it may return that, and `return` where it returns nothing.
local function test_a_nil_test_in_a_fix_fits_the_function_it_is_in()
  local head = "local t: {string: string} = {}\n"
  local top = error_of(head .. "local v = t[\"a\"]\nlocal n: string = v\nprint(n)\n", "nil_not_allowed")
  assert(has(top.fix, "`if v == nil then error(\"v is missing\") end`"), top.fix)
  local failing = error_of(head .. "local function f(): (string?, string?)\n  local v = t[\"a\"]\n  local n: string = v\n" ..
      "  return n, nil\nend\nprint(f())\n", "nil_not_allowed")
  assert(has(failing.fix, "`if v == nil then return nil, \"v is missing\" end`"), failing.fix)
  local silent = error_of(head .. "local function f()\n  local v = t[\"a\"]\n  local n: string = v\n  print(n)\nend\nf()\n",
    "nil_not_allowed")
  assert(has(silent.fix, "`if v == nil then return end`"), silent.fix)
  assert(not has(top.fix .. failing.fix .. silent.fix, "why"))
end

--- A generic function is shown with the names its author gave its type parameters, not with letters.
local function test_a_generic_function_is_shown_with_its_own_type_parameter_names()
  local source = "local function pick<Item, Key>(xs: {Item}, _k: Key): Item\n  return assert(xs[1])\nend\n" ..
    "local f: function(integer): string = pick\nprint(f)\n"
  local e = error_of(source, "not_assignable")
  assert(has(e.msg, "`pick` is `function<Item, Key>({Item}, Key): Item`"), e.msg)
  -- A function declared in a generic body keeps its names too, beside the binder's in scope.
  local inner = "local function outer<Item>(x: Item): Item\n  local function pick<Key>(xs: {Key}): Key\n" ..
    "    return assert(xs[1])\n  end\n  local f: function(integer): string = pick\n  print(f)\n  return x\nend\nprint(outer(1))\n"
  local nested = error_of(inner, "not_assignable")
  assert(has(nested.msg, "`function<Key>({Key}): Key`"), nested.msg)
end

--- The literal_missing fix of a generic record shows the field's type with the use's arguments put in.
local function test_a_generic_record_literal_is_told_the_type_its_field_has_at_the_use()
  local e = error_of("local record G<T>\n  a: T\nend\nlocal r: G<integer> = {}\nprint(r)\n", "literal_missing")
  assert(has(e.fix, "`a?: integer`"), e.fix)
end

--- Two generic functions of one type that their authors named apart are shown with letters, since the type does not say
--- which one a value is; a call that fixes no type parameter names it as its author did.
local function test_two_generic_functions_of_one_type_named_apart_are_shown_with_letters()
  local source = "local function a<A>(x: A): A\n  return x\nend\nlocal function b<B>(x: B): B\n  return x\nend\n" ..
    "local f: function(integer): string = b\nprint(a, f)\n"
  local e = error_of(source, "not_assignable")
  assert(has(e.msg, "`function<T>(T): T`"), e.msg)
  local unbound = error_of("local function make<Item>(): {Item}\n  return {}\nend\nlocal v = make()\nprint(v)\n",
    "cannot_infer")
  assert(has(unbound.msg, "its type parameter `Item`"), unbound.msg)
end

--- A function that may return nil alone returns nil in the fix; one whose results take no nil raises.
local function test_a_nil_test_in_a_fix_returns_nil_or_raises_as_the_results_take()
  local head = "local t: {string: string} = {}\n"
  local optional = error_of(head .. "local function f(): string?\n  local v = t[\"a\"]\n  local n: string = v\n" ..
      "  return n\nend\nprint(f())\n", "nil_not_allowed")
  assert(has(optional.fix, "`if v == nil then return nil end`"), optional.fix)
  local plain = error_of(head .. "local function f(): string\n  local v = t[\"a\"]\n  local n: string = v\n" ..
      "  return n\nend\nprint(f())\n", "nil_not_allowed")
  assert(has(plain.fix, "`if v == nil then error(\"v is missing\") end`"), plain.fix)
end

--- Two uses of a declaration that both reads and writes its argument, with related arguments (`integer` is below
--- `number`), are told the arguments must be the same, not that `integer` is not below `number`.
local function test_a_generic_use_with_a_related_argument_is_told_the_arguments_must_be_the_same()
  local source = "local record Box<T>\n  mut v: T\nend\nlocal a: Box<integer> = { v = 1 }\nlocal b: Box<number> = a\n"
  local e = error_of(source, "not_assignable")
  assert(not has(e.msg, "is not below"), e.msg)
  assert(has(e.msg, "`integer` and `number` are two types, and a type argument the declaration both reads and writes"),
    e.msg)
end

local function test_a_missing_optional_parameter_fix_says_to_write_it_omittable()
  local head = "local function f(a: integer, b: string?): integer\n  return a\nend\n"
  local fix = error_of(head .. "local v = f(1)\n", "arity").fix
  assert(has(fix, "write the `?` of parameter 2 after its name (`?: string`), not after its type (`: string?`), which takes nil"), fix)
  -- A required parameter after it keeps the general fix: leaving out the one before it is no choice.
  local before = error_of("local function h(a: integer, b: string?, c: integer): integer\n  return a + c\nend\n" ..
      "local v = h(1)\n", "arity").fix
  assert(has(before, "declare the parameter `name?: T`"), before)
  -- A method counts from after its receiver.
  local method = error_of("local class M\n  function f(self, a: integer, b: string?): integer\n    return a\n  end\nend\n" ..
      "local function g(m: M): integer\n  return m:f(1)\nend\n", "arity").fix
  assert(has(method, "write the `?` of parameter 2 after its name (`?: string`)"), method)
  -- A parameter that takes no nil keeps the general fix.
  local plain = error_of("local function g(a: integer, b: string): integer\n  return a\nend\nlocal v = g(1)\n", "arity").fix
  assert(has(plain, "declare the parameter `name?: T`"), plain)
end

local function test_a_field_none_is_near_lists_the_members_in_its_fix()
  local head = "local record R\n  alpha: integer\n  beta: integer\nend\nlocal r: R = { alpha = 1, beta = 2 }\n"
  local fix = error_of(head .. "local v = r.zzzz\n", "field_unknown").fix
  assert(fix == "declare `zzzz` in `R`; the members of `R` are `alpha`, `beta`", fix)
  -- A near name is the fix alone.
  assert(not has(error_of(head .. "local v = r.alpa\n", "field_unknown").fix, "the members of"))
  -- Past eight members it counts the rest.
  local wide = "local record W\n"
  local values = "local w: W = { "
  for i = 1, 10 do
    wide = wide .. "  f" .. tostring(i) .. ": integer\n"
    values = values .. "f" .. tostring(i) .. " = 1, "
  end
  local many = error_of(wide .. "end\n" .. values .. "}\nlocal v = w.zzzz\n", "field_unknown").fix
  assert(has(many, " and 2 more"), many)
end

local function test_a_long_call_is_cut_after_its_own_callee()
  local open = "local record H\n  two: function(string): (string) | (nil, string)\nend\n" ..
    "local class C\n  n: integer\n  function two(self, s: string): (string) | (nil, string) return nil, s end\nend\n" ..
    "local function h(_: integer): H error(\"no\") end\nlocal function c(_: integer): C error(\"no\") end\n"
  local long = "\"" .. ("a"):rep(80) .. "\""
  for call, shown in pairs({ ["h(1).two("] = "h(1).two(...)", ["c(1):two("] = "c(1):two(...)" }) do
    local fix = error_of(open .. call .. long .. ")\n", "failure_ignored").fix
    assert(has(fix, "`local v, why = " .. shown .. "`") and has(fix, "`" .. shown .. "!`"), fix)
  end
  -- a callee that passes its varargs on is whole
  local passed = error_of(open .. "local function g(...: integer) h(...).two(" .. long .. ") end\ng(1)\n", "failure_ignored").fix
  assert(has(passed, "`h(...).two(...)!`"), passed)
end

local function test_a_pcall_taken_as_a_value_in_a_test_file_names_test_raises()
  local source = "local function f()\nend\nlocal ok = pcall(f)\n"
  local in_test = Programs.runner()(source, "t_test")
  local named: string? = nil
  for _, e in ipairs(in_test.errors) do
    if e.code == "alternatives_as_value" then
      named = e.fix
    end
  end
  assert(named ~= nil and has(named, "test the first (`local "), tostring(named))
  assert(has(named, "`Test.raises(function() f(x) end, says?)`"), named)
  -- It leads the fix, ahead of binding the values.
  local at_raises = named:find("Test.raises", 1, true)
  local at_bind = named:find("bind its values", 1, true)
  assert(at_raises ~= nil and at_bind ~= nil and at_raises < at_bind, named)
  assert(not has(error_of(source, "alternatives_as_value").fix, "Test.raises"))
  -- A name that only ends in `_test.tl` is no test file.
  local other = Programs.runner()(source, "t_test.tlx")
  for _, e in ipairs(other.errors) do
    assert(not has(e.fix, "Test.raises"), e.fix)
  end
  local handled = Programs.runner()("local function f()\nend\nlocal function h(m: string): string\n  return m\nend\n" ..
      "local ok = xpcall(f, h)\n", "t_test")
  for _, e in ipairs(handled.errors) do
    if e.code == "alternatives_as_value" then
      assert(has(e.fix, "`Test.raises(function() f(x) end, says?)`"), e.fix)
    end
  end
end

--- A program of `STANDING` with its name.
local record Named
  name: string
  source: string
end

local function test_programs_that_follow_the_rules_check_clean()
  local programs: mut {Named} = {}
  for name, source in pairs(STANDING) do
    programs[#programs + 1] = { name = name, source = source }
  end
  table.sort(programs, function(a: Named, b: Named): boolean return a.name < b.name end)
  local problems: mut {string} = {}
  for _, program in ipairs(programs) do
    local name = program.name
    local r = Programs.run(program.source, MODULES)
    local found: mut {string} = {}
    for _, e in ipairs(r.errors) do
      found[#found + 1] = tostring(e.y) .. ":" .. tostring(e.x) .. " " .. e.code .. " " .. e.msg
    end
    for _, c in ipairs(r.before) do
      found[#found + 1] = "before: " .. c
    end
    if #found > 0 then
      problems[#problems + 1] = name .. ":\n  " .. table.concat(found, "\n  ")
    end
  end
  assert(#problems == 0, table.concat(problems, "\n"))
end

-- the types of names ---------------------------------------------------------------------------------

--- The display of the type of each variable `names` lists (space separated) in `r`.
local function shown(r: Programs.Run, names: {string}): {string: string}
  local out: mut {string: string} = {}
  for _, name in ipairs(names) do
    out[name] = Types.display(Programs.var(r, name))
  end
  return out
end

local function test_a_local_has_the_type_of_its_annotation_or_its_value()
  local r = Programs.run([[
local a = 1
local b = 1.5
local c = "s"
local d = true
local e = nil
local f = { 1, 2 }
local g = { x = 1 }
local h: {string}? = nil
local i = a + b
local j = a // 2
local k = #c
local l = a < b
local m = not d
local n = a / 2
local o = c .. c
local p = -a
local q = if d then 1 else 2.5 end
local function two(): integer, string?
  return 1, nil
end
local r1, r2 = two()
local fn = two
]])
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  local got = shown(r, { "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r1", "r2", "fn" })
  local want: {string: string} = {
    a = "integer", b = "number", c = "string", d = "boolean", e = "nil", f = "mut {integer}", g = "{ x: integer }",
    h = "{string}?", i = "number", j = "integer", k = "integer", l = "boolean", m = "boolean", n = "number", o = "string",
    p = "integer", q = "number", r1 = "integer", r2 = "string?", fn = "function(): integer, string?",
  }
  for name, display in pairs(want) do
    assert(got[name] == display, name .. " is " .. tostring(got[name]) .. ", wanted " .. display)
  end
end

local function test_parameters_loop_variables_and_the_names_of_a_module_have_their_types()
  local r = Programs.run([[
local m = require("m")
local record Item
  n: integer
  tags: {string}
end
local function f(item: Item, rest?: string, ...: number): integer
  local first = ...
  for i = 1, item.n do
    local j = i
  end
  for k = 1.5, 3 do
    local x = k
  end
  return item.n
end
local up = ("a"):upper()
local count = m.count
local pick = m.f(1)
]], { m = "local record M\n  count: integer\nend\nfunction M.f(a: integer): integer\n  return a\nend\nM.count = 1\nreturn M\n" })
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r) .. (if r.errors[1] ~= nil then r.errors[1].msg else "" end))
  local got = shown(r, { "item", "rest", "first", "i", "j", "k", "x", "up", "count", "pick" })
  local want: {string: string} = {
    item = "Item", rest = "string?", first = "number?", i = "integer", j = "integer", k = "number", x = "number",
    up = "string", count = "integer", pick = "integer",
  }
  for name, display in pairs(want) do
    assert(got[name] == display, name .. " is " .. tostring(got[name]) .. ", wanted " .. display)
  end
end

local function test_a_call_with_several_lists_gives_each_name_the_union_of_its_column_and_no_value_to_one_name()
  local r = Programs.run([[
local f: function(): (true, integer) | (false, string) = function() return true, 1 end
local ok, v = f()
]])
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  assert(Types.display(Programs.var(r, "ok")) == "boolean" and Types.display(Programs.var(r, "v")) == "integer | string")
end

local function test_the_first_overload_that_accepts_is_taken_and_a_literal_is_checked_against_it()
  local r = Programs.run([[
local a, n = ("x"):gsub("a", "b")
local b = ("x"):gsub("a", function(c: string): string return c end)
local c = ("x"):gsub("a", function(c: integer): string return "" end)
]])
  assert(#r.before == 0 and Programs.codes(r) == "not_assignable", Programs.codes(r))
  assert(Types.display(Programs.var(r, "a")) == "string" and Types.display(Programs.var(r, "n")) == "integer")
  local e = Array.at(r.errors, 1) -- the code asserted above is of an error
  assert(e.y == 3 and has(e.msg, "`function(c: integer): string return \"\" end` is `function(integer): string`, where " ..
      "`function(string): string` is wanted as argument 2"), e.msg)
end

local function test_a_function_literal_takes_its_returns_from_the_position_and_the_body_is_checked_against_them()
  local r = Programs.run([[
local function apply(f: function(string): string): string
  return f("a")
end
local x = apply(function(s) return s .. 1 end)
local y = apply(function(s) return 2 end)
]])
  assert(#r.before == 0 and Programs.codes(r) == "concat_type not_assignable", Programs.codes(r))
end

local function test_a_class_method_has_self_and_the_fields_of_its_class_and_a_generic_body_reads_through_its_bound()
  local r = Programs.run([[
local interface Sized
  size: integer
end
local class Bag is Sized
  size: integer
  mut count: integer
  function add(self, n: integer): integer
    self.count = self.count + n
    return self.size + self.count
  end
  function bad(self): string
    self.size = 1
    return self.count
  end
end
local function total<T is Sized>(a: T, b: T): integer
  return a.size + b.size
end
]])
  assert(#r.before == 0 and Programs.codes(r) == "field_fixed not_assignable", Programs.codes(r))
end

local function test_a_statement_that_defines_a_function_of_a_record_is_the_field_and_is_held_to_it()
  local r = Programs.run([[
local record R
  declared: function(integer): integer
end
function R.declared(n: string): integer
  return 1
end
function R.defined(n: integer): integer
  return n
end
local x: integer = R.defined(1)
local y: string = R.defined(1)
]])
  assert(#r.before == 0 and Programs.codes(r) == "not_assignable not_assignable", Programs.codes(r))
  -- the code asserted above is of two errors
  local first = Array.at(r.errors, 1)
  assert(first.y == 4 and has(first.msg, "as the declaration of `R.declared`"), first.msg)
end

local function test_a_global_value_a_declaration_file_gives_and_a_global_record_are_typed_from_the_declarations()
  local r = Programs.run([[
local s: string = tostring(1)
local u = string.upper("x")
local n: integer = tostring(1)
local v = print
]])
  assert(#r.before == 0 and Programs.codes(r) == "not_assignable", Programs.codes(r))
  assert(Types.display(Programs.var(r, "u")) == "string" and Types.display(Programs.var(r, "v")) == "function(...: any)")
end

local function test_a_chain_of_any_length_is_checked_without_recursion()
  local terms: mut {string} = {}
  for i = 1, 30000 do
    terms[i] = "a"
  end
  local r = Programs.run("local a: integer = 1\nlocal b: integer = " .. table.concat(terms, " + ") .. "\n")
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r) .. (r.before[1] or ""))
  local hops: mut {string} = {}
  for i = 1, 30000 do
    hops[i] = ".next"
  end
  local c = Programs.run("local record Node\n  next: Node\nend\nlocal function chase(n: Node)\n  local deep = n" .. table.concat(hops) .. "\nend\n")
  assert(#c.before == 0 and #c.errors == 0 and Types.display(Programs.var(c, "deep")) == "Node", Programs.codes(c))
  -- the body of a loop over the keys of an array is read for what it does to the array, and a chain in it is no recursion
  local d = Programs.run("local xs: mut {integer} = {}\nlocal a: integer = 1\nfor n = 1, #xs do\n  xs[n] = " ..
      table.concat(terms, " + ") .. "\nend\n")
  assert(#d.before == 0 and #d.errors == 0, Programs.codes(d) .. (d.before[1] or ""))
end

-- holes a review found ----------------------------------------------------------------------------------

--- The codes of checking `source` (with `modules`), which has no error of the parser, the scopes or the lowering.
local function codes_of(source: string, modules?: {string: string}): string
  local r = Programs.run(source, modules)
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
  return Programs.codes(r)
end

--- Checks that checking `source` (with `modules`) gives exactly `want`, the codes [`codes_of`] gives, and says the codes it
--- gave where they differ, with the source.
local function expect_codes(source: string, want: string, modules?: {string: string})
  local got = codes_of(source, modules)
  assert(got == want, "want \"" .. want .. "\", got \"" .. got .. "\" in\n" .. source)
end

--- The library the checker's test programs are checked against declares the common string functions, so a program
--- that calls one is not refused for a field the library lacks.
local function test_the_programs_library_has_the_common_string_functions()
  expect_codes("local s: string = string.rep(\"ab\", 3, \",\")\nlocal n: integer = string.len(s)\n" ..
      "print(string.lower(s), string.reverse(s), n, string.byte(s, 1), string.char(65))\n", "")
end

--- A type parameter may be `boolean`, so an optional of one (`T?`) is held to the rule of a condition as `boolean?` is:
--- `if x`, `not x`, `x and y`, `x or d` and `assert(x)` are refused, whatever its bounds, and `x ~= nil` and `must(x)`,
--- which raises at nil alone, stand.
local function test_an_optional_of_a_type_parameter_is_no_condition()
  local head = "local function f<T>(x: T?, d: T): T\n"
  expect_codes(head .. "  if x then return d end\n  return d\nend\n", "condition_type")
  expect_codes(head .. "  if not x then return d end\n  return d\nend\n", "condition_type")
  expect_codes(head .. "  return x or d\nend\n", "condition_type")
  expect_codes(head .. "  return (assert(x))\nend\n", "condition_type")
  expect_codes(head .. "  return (assert(x, \"gone\"))\nend\n", "condition_type")
  expect_codes("local function f<T is Ordered>(x: T?): T\n  return (assert(x))\nend\n", "condition_type")
  expect_codes("local function f<T>(xs: {T}): T\n  return (assert(xs[1]))\nend\n", "condition_type")
  expect_codes(head .. "  if x ~= nil then return x end\n  return d\nend\n", "")
  expect_codes(head .. "  return (must(x, \"gone\"))\nend\n", "")
  expect_codes(head .. "  assert(x ~= nil)\n  return x\nend\n", "")
  local held = first_error(head .. "  if x then return d end\n  return d\nend\n", "condition_type")
  assert(has(held.msg, "`x` is `T?`, an optional of a type parameter, which may stand for `boolean`"), held.msg)
  assert(has(held.fix, "write the test: `x ~= nil`"), held.fix)
  local negated = first_error(head .. "  if not x then return d end\n  return d\nend\n", "condition_type")
  assert(has(negated.fix, "write the test: `x == nil`"), negated.fix)
  local defaulted = first_error(head .. "  return x or d\nend\n", "condition_type")
  assert(has(defaulted.fix, "write the test: `if x ~= nil then x else d end`"), defaulted.fix)
  local asserted = first_error(head .. "  return (assert(x, \"gone\"))\nend\n", "condition_type")
  assert(has(asserted.fix, "`must(x, ...)`, which raises at nil alone") and has(asserted.fix, "`assert(x ~= nil)`"),
    asserted.fix)
end

--- `assert` raises for false as for nil, so its first argument is held to the rule of a condition where it is an optional
--- that may hold a boolean: a name, a field, an index read, the first value of a call, and a union with `boolean` in it.
local function test_assert_of_an_optional_that_may_hold_a_boolean_is_refused()
  local pair = "local function g(): boolean?, string\n  return nil, \"none\"\nend\n"
  expect_codes("local function f(x: boolean?)\n  assert(x)\nend\n", "condition_type")
  expect_codes("local record R\n  flag: boolean?\nend\nlocal function f(r: R)\n  assert(r.flag, \"unset\")\nend\n", "condition_type")
  expect_codes("local function f(flags: {boolean})\n  assert(flags[1])\nend\n", "condition_type")
  expect_codes("local function f(flags: {boolean})\n  if assert(flags[1]) then\n    print(1)\n  end\nend\n", "condition_type")
  expect_codes("local function f(seen: {string: boolean}, k: string)\n  assert(seen[k], k)\nend\n", "condition_type")
  expect_codes(pair .. "print(assert(g()))\n", "condition_type")
  expect_codes("local function f(v: (boolean | string)?)\n  assert(v)\nend\n", "condition_type")
  expect_codes("local type V = boolean | number | string | {V}\nlocal function f(v: V?)\n  assert(v)\nend\n", "condition_type")
  local named = first_error("local function f(x: boolean?)\n  assert(x)\nend\n", "condition_type")
  assert(has(named.msg, "`x` is `boolean?`: nil and false would not be told apart"), named.msg)
  assert(has(named.fix, "`assert(x ~= nil)` that it is there, or `assert(x == true)` that it is true"), named.fix)
  assert(named.y == 2 and named.x == 10, tostring(named.y) .. ":" .. tostring(named.x))
  -- A comparison would keep only the first value of a call, so the reason is bound to be passed on.
  local called = first_error(pair .. "print(assert(g()))\n", "condition_type")
  assert(has(called.fix, "`local value, reason = g()`") and has(called.fix, "`assert(value ~= nil, reason)`") and
      has(called.fix, "`assert(value == true, reason)`"), called.fix)
  -- A call that gives one value has no reason to name: two names for it would be refused in turn (`value_count`).
  local one = "local function h(): boolean?\n  return nil\nend\n"
  local single = first_error(one .. "print(assert(h()))\n", "condition_type")
  assert(has(single.fix, "`local value = h()`") and has(single.fix, "`assert(value ~= nil)`") and
      has(single.fix, "`assert(value == true)`") and not has(single.fix, "reason"), single.fix)
  local method = first_error("local record R\n  flag: function(R): boolean?\nend\nlocal function f(r: R)\n" ..
      "  assert(r:flag())\nend\n", "condition_type")
  assert(has(method.fix, "`local value = r:flag()`") and not has(method.fix, "reason"), method.fix)
  -- A message after the call cuts it to its first value, whatever it gives: the value is named alone.
  local cut = first_error(pair .. "assert(g(), \"none\")\n", "condition_type")
  assert(has(cut.fix, "`local value = g()`") and has(cut.fix, "`assert(value ~= nil, ...)`"), cut.fix)
  -- Each fix, written as it says, checks.
  expect_codes(pair .. "local value, reason = g()\nassert(value ~= nil, reason)\nassert(value == true, reason)\n", "")
  expect_codes(one .. "local value = h()\nassert(value ~= nil)\nassert(value == true)\n", "")
  expect_codes("local function f(x: boolean?)\n  assert(x ~= nil)\n  assert(x == true)\nend\n", "")
end

--- A `true?` (an effect's `(true) | (nil, Failure)`) holds no false, so it is a condition like any optional. Of `and` and
--- `or`, the right operand is the one whose value is asked: an optional that may hold false there is still refused.
local function test_a_true_optional_is_a_condition_and_the_right_operand_is_held_to_the_rule()
  local head = "local function f(ok: true?, flag: boolean?, n: integer?)\n"
  expect_codes(head .. "  if ok then\n  end\n  assert(ok)\nend\n", "")
  expect_codes(head .. "  if ok and n == nil then\n  end\n  assert(ok and n == nil)\nend\n", "")
  expect_codes(head .. "  if ok and flag then\n  end\nend\n", "condition_type")
  expect_codes(head .. "  if ok or flag then\n  end\nend\n", "condition_type")
  expect_codes(head .. "  assert(ok and flag)\nend\n", "condition_type")
end

--- The fix of a value that may be nil sends none that may hold a boolean to `assert(x)`, which is refused in turn: it is
--- taken with `!`, which raises at nil alone, so a `false` passes. A map read of booleans is given no `or <default>`,
--- which would replace a false, and an array read keeps [`Array.at`].
local function test_the_fix_of_an_optional_that_may_hold_a_boolean_names_no_bare_assert()
  local array = first_error("local function f(flags: {boolean}): boolean\n  return flags[1]\nend\n", "index_may_be_nil")
  assert(has(array.fix, "`Array.at(flags, 1)`") and has(array.fix, "or `flags[1]!`") and
      not has(array.fix, "assert(flags[1])") and not has(array.fix, "`or <default>` where"), array.fix)
  local map = first_error("local function f(seen: {string: boolean}, k: string): boolean\n  return seen[k]\nend\n",
    "index_may_be_nil")
  assert(has(map.fix, "take it with `seen[k]!`") and not has(map.fix, "assert(seen[k])") and
      not has(map.fix, "or <default>"), map.fix)
  local name = first_error("local function f(x: boolean?): boolean\n  return x\nend\n", "nil_not_allowed")
  assert(has(name.fix, "take it with `x!`") and not has(name.fix, "`assert(x)`"), name.fix)
  local field = first_error("local record R\n  flag: boolean?\nend\nlocal function f(r: R): boolean\n  return r.flag\nend\n",
    "nil_not_allowed")
  assert(has(field.fix, "take it with `r.flag!`") and not has(field.fix, "`assert(r.flag)`"), field.fix)
  local call = first_error("local function h(): boolean?\n  return nil\nend\nlocal b: boolean = h()\nprint(b)\n",
    "nil_not_allowed")
  assert(has(call.fix, "`local v = h()!`") and not has(call.fix, "assert(h())"), call.fix)
  -- Written as the fixes say, each checks.
  expect_codes("local function f(flags: {boolean}): boolean\n  return flags[1]!\nend\n", "")
  expect_codes("local function f(seen: {string: boolean}, k: string): boolean\n  return seen[k]!\nend\n", "")
  expect_codes("local function f(x: boolean?): boolean\n  return x!\nend\n", "")
  -- A value that holds no boolean is taken with `assert` as before.
  local whole = first_error("local function f(xs: {integer}): integer\n  return xs[1]\nend\n", "index_may_be_nil")
  assert(has(whole.fix, "`Array.at(xs, 1)`") and has(whole.fix, "or `xs[1]!`"), whole.fix)
  local keyed = first_error("local function f(m: {string: integer}, k: string): integer\n  return m[k]\nend\n",
    "index_may_be_nil")
  assert(has(keyed.fix, "take it with `m[k]!`") and has(keyed.fix, "`m[k] or <default>`"), keyed.fix)
  local text = first_error("local function f(s: string?): string\n  return s\nend\n", "nil_not_allowed")
  assert(has(text.fix, "take it with `s!`"), text.fix)
end

--- What `assert` takes as before: a boolean, an optional that holds no boolean, a value and its reason, an effect and its
--- reason, and the two tests the refusal sends an optional boolean to, each of which leaves it not nil.
local function test_assert_of_a_boolean_or_of_an_optional_with_no_boolean_stands()
  expect_codes("local function f(b: boolean)\n  assert(b)\nend\n", "")
  expect_codes("local function f(s: string?): string\n  assert(s, \"none\")\n  return s\nend\n", "")
  expect_codes("local function f(xs: {integer}): integer\n  return assert(xs[1])\nend\n", "")
  expect_codes("local function g(): integer?, string\n  return nil, \"none\"\nend\nprint(assert(g()))\n", "")
  expect_codes("local function w(): boolean, string\n  return true, \"\"\nend\nassert(w())\n", "")
  expect_codes("local function f(x: boolean?): boolean\n  assert(x ~= nil)\n  return x\nend\n", "")
  expect_codes("local function f(x: boolean?): boolean\n  assert(x == true, \"unset\")\n  return x\nend\n", "")
  expect_codes("local function f(flags: {boolean}): boolean\n  assert(flags[1] ~= nil)\n  return flags[1]\nend\n", "")
end

--- What equals `true` or `false` is not nil, in the arm where it is equal and after an `assert` of it. What differs from
--- one may be the other or nil, so that arm keeps the optional.
local function test_a_place_equal_to_true_or_false_is_not_nil_where_it_is_equal()
  local function arm(test: string, holds: boolean): string
    local read = "    return x\n"
    local other = "    return false\n"
    return codes_of("local function f(x: boolean?): boolean\n  if " .. test .. " then\n" ..
        (if holds then read else other end) .. "  else\n" .. (if holds then other else read end) .. "  end\nend\n")
  end
  for _, test in ipairs({ "x == true", "x == false", "true == x", "false == x" }) do
    assert(arm(test, true) == "", test .. ": " .. arm(test, true))
    assert(arm(test, false) == "nil_not_allowed", test .. ": " .. arm(test, false))
  end
  for _, test in ipairs({ "x ~= true", "x ~= false", "true ~= x" }) do
    assert(arm(test, false) == "", test .. ": " .. arm(test, false))
    assert(arm(test, true) == "nil_not_allowed", test .. ": " .. arm(test, true))
  end
  expect_codes("local function f(x: boolean?): boolean\n  assert(x ~= true)\n  return x\nend\n", "nil_not_allowed")
  expect_codes("local function f(x: boolean?, y: boolean?): boolean\n  assert(x == true)\n  return y\nend\n", "nil_not_allowed")
  -- Only a literal is known not to be nil, and only a place is narrowed: a variable and a call narrow nothing.
  expect_codes("local function f(x: boolean?, y: boolean): boolean\n  if x == y then\n    return x\n  end\n" ..
      "  return false\nend\n", "nil_not_allowed")
  expect_codes("local function f(x: boolean?, g: function(): boolean?): boolean\n  if g() == true then\n    return x\n" ..
      "  end\n  return false\nend\n", "nil_not_allowed")
  -- An optional union loses its nil alone.
  expect_codes("local function f(v: (boolean | string)?): boolean | string\n  if v == false then\n    return v\n  end\n" ..
      "  return \"\"\nend\n", "")
  -- An element read of an array is there where it equals one.
  local element = codes_of("local function f(flags: {boolean}): boolean\n  if flags[1] == true then\n    return flags[1]\n" ..
      "  end\n  return false\nend\n")
  assert(element == "", element)
end

local TAILED <const> = "local tailed: function(): string... = function() end\n"

local function test_a_pragma_comment_changes_nothing_a_call_is_held_to_its_declared_arity()
  local call = "local function f(a: integer)\nend\nf(1, 2)\n"
  expect_codes(call, "arity")
  expect_codes("--#pragma arity off\n" .. call, "arity")
  expect_codes("--#pragma arity off\nlocal function f(a: integer)\nend\n--#pragma\nf()\n", "arity")
  expect_codes("--#pragma arity off\nlocal function f(a: integer)\nend\nf(1)\n", "")
end

local function test_the_arms_of_an_if_expression_are_held_to_the_type_the_position_wants_when_they_have_no_join()
  local head = "local b: boolean = true\nlocal enum Color \"red\" \"green\" end\n"
  expect_codes(head .. "local x: string = if b then 1 else \"a\" end\n", "not_assignable")
  expect_codes(head .. "local x: string = if b then \"a\" elseif tostring(b) == \"x\" then 2 else 3 end\n", "not_assignable not_assignable")
  expect_codes(head .. "local x: integer? = if b then 1 else nil end\n", "")
  -- the position's type reaches the arms: a string is a member of the enum or it is not
  expect_codes(head .. "local c: Color = if b then \"red\" else \"blue\" end\n", "enum_member")
  expect_codes(head .. "local c: Color = if b then \"red\" else \"green\" end\n", "")
  expect_codes("local function f(a: any)\nend\nlocal b: boolean = true\nf(if b then 1 else \"a\" end)\n", "arms_differ")
end

local function test_an_or_or_and_whose_left_operand_is_never_adds_no_type_and_no_refusal()
  -- Found by the check-of-a-typed-program fuzz: `sn0` is nil here, so the branch that holds it non-nil is unreachable.
  local source = "local sn0: string? = nil\nlocal m: mut {string: integer} = {}\n" ..
    "if not (sn0 == nil) then\n  m[sn0 or \"a\"] = nil\nend\n"
  assert(codes_of(source) == "", codes_of(source))
  local typed = "local sn0: string? = nil\nif sn0 ~= nil then\n  local s: string = sn0 or \"a\"\n  print(s)\nend\n"
  assert(codes_of(typed) == "", codes_of(typed))
  local conj = "local sn0: string? = nil\nif sn0 ~= nil then\n  local a = sn0 and 1\n  local b = (sn0 and 1) or 2\n  print(a, b)\nend\n"
  assert(codes_of(conj) == "", codes_of(conj))
  -- a never left does not excuse a right operand that is wrong for its position
  local wrong = "local sn0: string? = nil\nif sn0 ~= nil then\n  local n: integer = sn0 or \"a\"\n  print(n)\nend\n"
  assert(codes_of(wrong) == "not_assignable", codes_of(wrong))
  local wrong_and = "local sn0: string? = nil\nif sn0 ~= nil then\n  local n: string = sn0 and 1\n  print(n)\nend\n"
  assert(codes_of(wrong_and) == "not_assignable", codes_of(wrong_and))
end

--- A union's field is written where every member is a record that declares it `mut`, of one type; else the write is
--- refused, as one onto a string is.
local function test_a_write_through_a_union_takes_a_field_every_member_declares_mut_alike()
  local function union(a: string, b: string): string
    return "local enum AK \"a\" end\nlocal enum BK \"b\" end\n" ..
      "local record A\n  kind: AK\n  " .. a .. "\nend\nlocal record B\n  kind: BK\n  " .. b .. "\nend\n" ..
      "local function f(u: A | B, o: (A | B)?, s: string)\n"
  end
  local alike = union("mut x: string", "mut x: string")
  expect_codes(alike .. "  u.x = \"written\"\nend\n", "")
  expect_codes(alike .. "  u.x = 1\nend\n", "not_assignable")
  expect_codes(alike .. "  o.x = \"written\"\nend\n", "nil_not_allowed")
  expect_codes(alike .. "  u.kind = \"a\"\nend\n", "field_fixed")
  expect_codes(alike .. "  s.upper = nil\nend\n", "field_fixed")
  expect_codes(union("mut x: string", "x: string") .. "  u.x = \"wrong\"\nend\n", "field_fixed")
  expect_codes(union("mut x: string", "mut x: integer") .. "  u.x = \"wrong\"\nend\n", "field_fixed")
  expect_codes(union("mut x: string", "mut y: string") .. "  u.x = \"wrong\"\nend\n", "field_unknown")
  -- An index by the field's name in quotes is the same write.
  expect_codes(alike .. "  u[\"x\"] = \"ok\"\nend\n", "")
  expect_codes(alike .. "  u[\"x\"] = 1\nend\n", "not_assignable")
  expect_codes(union("mut x: string", "x: string") .. "  u[\"x\"] = \"wrong\"\nend\n", "field_fixed")
  expect_codes(union("mut x: string", "mut y: string") .. "  u[\"x\"] = \"wrong\"\nend\n", "field_unknown")
  -- A class member, and a generic one whose field is the same type once its argument is put in.
  local mixed = "local enum AK \"a\" end\nlocal enum CK \"c\" end\nlocal enum BK \"b\" end\n" ..
    "local record A\n  kind: AK\n  mut x: string\nend\nlocal class C\n  kind: CK\n  mut x: string\nend\n" ..
    "local record Box<T>\n  kind: BK\n  mut x: T\nend\n"
  expect_codes(mixed .. "local function f(u: A | C)\n  u.x = \"s\"\nend\n", "")
  expect_codes(mixed .. "local function f(u: A | Box<string>)\n  u.x = \"s\"\nend\n", "")
  expect_codes(mixed .. "local function f(u: A | Box<integer>)\n  u.x = \"s\"\nend\n", "field_fixed")
  local r = Programs.run(union("mut x: string", "x: string") .. "  u.x = \"wrong\"\nend\n")
  -- the program is refused, and the first error carries the fix read below
  local fix = Array.at(r.errors, 1).fix
  assert(has(fix, "narrow the value to one record, then write its `mut` field"), fix)
  -- The write lands in the table, whichever member it is.
  local ran = Programs.execute(alike .. "  u.x = \"written\"\nend\nlocal a: A = { kind = \"a\", x = \"\" }\n" ..
      "f(a, nil, \"\")\nassert(a.x == \"written\")\n", false)
  assert(ran.ran and ran.fault == nil, tostring(ran.fault))
end

local function test_the_tail_a_return_ends_in_is_held_to_the_return_list()
  local function g(ret: string, value: string): string
    return codes_of(TAILED .. "local function g(): " .. ret .. "\n  return " .. value .. "\nend\n")
  end
  assert(g("string", "tailed()") == "nil_not_allowed", g("string", "tailed()"))
  assert(g("string?", "tailed()") == "", g("string?", "tailed()"))
  assert(g("integer?", "tailed()") == "not_assignable", g("integer?", "tailed()"))
  assert(g("string?, string?", "tailed()") == "", g("string?, string?", "tailed()"))
  assert(g("string?", "\"a\", tailed()") == "return_arity", g("string?", "\"a\", tailed()"))
  local r = Programs.run("local function g(...: string): string\n  return ...\nend\n")
  assert(#r.before == 0 and Programs.codes(r) == "nil_not_allowed" and has(Array.at(r.errors, 1).fix, "varargs end in nil"))
  expect_codes("local function g(...: string): string?\n  return ...\nend\n", "")
end

local function test_the_tail_and_the_lists_of_a_last_item_of_a_literal_are_checked()
  expect_codes(TAILED .. "local xs: {integer} = { tailed() }\n", "not_assignable")
  expect_codes(TAILED .. "local xs: {string} = { 1, tailed() }\n", "not_assignable")
  expect_codes(TAILED .. "local xs: {string} = { \"a\", tailed() }\n", "")
  expect_codes(TAILED .. "local record L is {integer}\nend\nlocal l: L = { tailed() }\n", "not_assignable")
  local lists = "local f: function(): (true, integer) | (false, string) = function() return true, 1 end\n"
  expect_codes(lists .. "local xs = { f() }\n", "alternatives_as_value")
  expect_codes(lists .. "local xs: {integer} = { f() }\n", "alternatives_as_value")
  expect_codes(lists .. "local record L is {integer}\nend\nlocal l: L = { f() }\n", "alternatives_as_value")
end

local function test_a_local_with_no_type_and_no_value_is_reported()
  local r = Programs.run("local x, y: integer\nlocal z: integer\n")
  assert(Programs.codes(r) == "local_untyped" or Programs.codes(r) == "", Programs.codes(r))
  expect_codes("local x\n", "local_untyped")
  expect_codes("local x: integer\nlocal y: integer? = nil\n", "")
end

local function test_a_module_that_returns_a_function_gives_its_importers_the_type_of_the_function()
  local modules: {string: string} = {
    f = "local function f(a: integer): integer\n  return a\nend\nreturn f\n",
    lit = "return function(a: string): string\n  return a\nend\n",
    typed = "local g: function(string): integer = nil\nreturn g\n",
    plain = "local t = { 1 }\nreturn t\n",
  }
  expect_codes("local f = require(\"f\")\nlocal s: string = f(1)\n", "not_assignable", modules)
  expect_codes("local f = require(\"f\")\nlocal n: integer = f(1)\n", "", modules)
  expect_codes("local f = require(\"lit\")\nlocal n: integer = f(\"a\")\n", "not_assignable", modules)
  expect_codes("local g = require(\"typed\")\nlocal n: integer = g(\"a\")\n", "", modules)
  -- a module whose value has no written type is reported where it is returned and where it is required
  expect_codes("local t = require(\"plain\")\n", "unchecked_binding", modules)
  assert(Programs.codes(Programs.run(modules["plain"]!)) == "export_not_declared")
end

local function test_a_returned_local_declared_with_a_type_of_an_imported_module_is_an_export()
  local modules: {string: string} = {
    mt = "local record T\n  n: integer\nend\nreturn T\n",
    mu = "local T = require(\"mt\")\nlocal x: T = { n = 1 }\nreturn x\n",
  }
  local r = Programs.run("local U = require(\"mu\")\nlocal v: integer = U.n\n", modules)
  assert(#r.before == 0 and Programs.codes(r) == "", Programs.codes(r) .. (if r.errors[1] ~= nil then r.errors[1].msg else "" end))
  assert(r.program.modules["mu"]!.export ~= nil)
end

local function test_a_loop_over_a_call_that_gives_no_iterator_is_reported()
  expect_codes("local function f()\nend\nfor x in f() do\nend\n", "no_value")
  expect_codes("local f: function(): (true, integer) | (false, string) = function() return true, 1 end\nfor x in f() do\nend\n", "alternatives_as_value")
end

local function test_a_function_statement_with_no_name_does_not_stop_the_check()
  local r = Programs.run("function() end\nlocal x: integer = \"a\"\n")
  assert(#r.before > 0)
  assert(Programs.codes(r) == "not_assignable", Programs.codes(r))
end

local function test_only_a_literal_nil_deletes_a_key_of_a_map()
  local head = "local m: mut {string: integer} = {}\nlocal v: integer? = nil\n"
  expect_codes(head .. "m[\"a\"] = v\n", "nil_not_allowed")
  expect_codes(head .. "m[\"a\"] = nil\nm[\"b\"] = 1\n", "")
  expect_codes(head .. "m[\"a\"], m[\"b\"] = nil, v\n", "nil_not_allowed")
end

local function test_a_write_to_an_array_that_leaves_no_hole_stands()
  local head = "local xs: mut {integer} = {}\nlocal i: integer = 1\nlocal v: integer = 3\n"
  -- the first element: an append where the array is empty, an overwrite where it is not
  expect_codes(head .. "xs[1] = v\nxs[1] = 4\n", "")
  -- the last element goes, and an append at the end is the write that grows
  expect_codes(head .. "xs[#xs] = nil\nxs[#xs + 1] = v\n", "")
  -- a path of fields that has no call is the same table on both sides
  local record_head = "local record Box\n  mut items: mut {integer}\nend\nlocal box: Box = { items = {} }\n"
  expect_codes(record_head .. "box.items[#box.items] = nil\nbox.items[#box.items + 1] = 1\n", "")
  -- a loop over the keys of the array whose body leaves its length alone writes a value that is not nil at them
  expect_codes(head .. "for n = 1, #xs do\n  xs[n] = n * 2\nend\n", "")
  expect_codes(head .. "for n = 2, #xs, 2 do\n  xs[n] = v\n  local m = xs[n]\nend\n", "")
  -- an inner loop
  expect_codes(head .. "for n = 1, #xs do\n  for m = 1, 2 do\n    xs[n] = m\n  end\nend\n", "")
end

local function test_a_write_at_a_key_a_test_shows_to_be_there_stands()
  local head = "local xs: mut {integer} = {3, 1, 2}\nlocal v: integer = 3\nlocal function shrink(): integer\n  table.remove(xs)\n  return 7\nend\n"
  local function put(test: string, body: string): string
    return codes_of(head .. "local function put(t: mut {integer}, i: integer, j: integer)\n  if " .. test .. " then\n    " .. body ..
        "\n  end\nend\n")
  end
  assert(put("t[i] ~= nil and t[j] ~= nil", "t[i], t[j] = t[j], t[i]") == "")
  assert(put("t[i] ~= nil", "t[i] = v") == "")
  assert(put("t[2] ~= nil", "t[1], t[2] = t[2], t[1]") == "")
  assert(put("#t > 0", "t[#t] = v") == "")
  -- a swap leaves both elements there
  assert(put("t[i] ~= nil and t[j] ~= nil", "t[i], t[j] = t[j], t[i]\n    t[j] = v") == "")
  -- one key tested, another array, a nil, and a key that is not the one tested
  assert(put("t[i] ~= nil", "t[i], t[j] = v, v") == "array_hole")
  assert(put("t[i] ~= nil", "xs[i] = v") == "array_hole")
  assert(has(put("t[i] ~= nil", "t[i] = nil"), "array_hole"))
  assert(put("t[i] ~= nil", "i = j\n    t[i] = v") == "array_hole")
  assert(put("t[2] ~= nil", "t[3] = v") == "array_hole")
  -- a call, a removal and an alias may shorten the array between the test and the write, as may a call in the statement once
  -- its key is computed, whatever a test after that call shows
  assert(put("t[i] ~= nil", "local _ = shrink()\n    t[i] = v") == "array_hole")
  assert(put("t[i] ~= nil", "t[i] = shrink()") == "array_hole")
  assert(put("t[i] ~= nil", "t[#t] = nil\n    t[i] = v") == "array_hole")
  assert(put("t[i] ~= nil", "xs[#xs] = nil\n    t[i] = v") == "array_hole")
  assert(put("t[1] ~= nil", "t[#t], i = shrink(), assert(t[1])") == "array_hole")
  -- a function made there may run when the array is shorter
  assert(put("t[i] ~= nil", "local f = function() t[i] = v end\n    f()") == "array_hole")
  -- an array whose elements may be nil may have no element where the key is
  assert(has(codes_of("local function put<T>(t: mut {T}, i: integer, v: T)\n  if t[i] ~= nil then\n    t[i] = v\n  end\nend\n"),
    "array_hole"))
end

local function test_a_write_that_may_leave_a_hole_is_refused_with_its_fix()
  local head = "local xs: mut {integer} = {}\nlocal i: integer = 1\nlocal v: integer = 3\nlocal m: integer? = nil\n"
  expect_codes(head .. "xs[2] = v\n", "array_hole")
  expect_codes(head .. "xs[#xs + 2] = v\n", "array_hole")
  expect_codes(head .. "xs[0] = v\n", "array_hole")
  expect_codes(head .. "xs[i] = v\n", "array_hole")
  -- an element is not taken out of the first place or from the middle, and a nil does not stand for a value
  assert(has(codes_of(head .. "xs[1] = nil\n"), "array_hole"))
  assert(has(codes_of(head .. "xs[1] = m\n"), "array_hole"))
  assert(has(codes_of(head .. "xs[i] = nil\n"), "array_hole"))
  -- the last element is overwritten where there is one, and is no key where the array is empty
  expect_codes(head .. "xs[#xs] = v\n", "array_hole")
  -- `#t` at a table other than the one written
  assert(has(codes_of(head .. "local ys: mut {integer} = {}\nys[#xs] = nil\n"), "array_hole"))
  -- a removal and a write in one statement may put the write past the end the removal makes
  expect_codes(head .. "xs[#xs], xs[#xs + 1] = nil, v\n", "array_hole nil_not_allowed")
  -- a call can be a different table each time it is evaluated
  expect_codes(head .. "local function pick(): mut {integer}\n  return xs\nend\npick()[#pick() + 1] = v\n", "array_hole")
end

local function test_an_append_in_a_statement_that_calls_stands_only_for_a_table_no_call_can_name()
  local function holes(body: string): string
    return codes_of(body)
  end
  local shrinks = "local xs: mut {integer} = {1, 2, 3}\nlocal function shrink(): integer\n  table.remove(xs)\n  table.remove(xs)\n  return 7\nend\n"
  -- the call runs after `#xs + 1` is computed and may shorten `xs`, so the write lands past the end: a hole
  assert(holes(shrinks .. "xs[#xs + 1] = shrink()\n") == "array_hole")
  assert(holes(shrinks .. "xs[#xs + 1] = 1 + shrink()\n") == "array_hole")
  -- a call in the key of another target runs between the key and the write too
  assert(holes(shrinks .. "local ys: mut {integer} = {}\nys[shrink()], xs[#xs + 1] = 1, 2\n") == "array_hole array_hole")
  -- a local made from a table literal that nothing else names: the call cannot reach it
  assert(holes("local out: mut {string} = {}\nout[#out + 1] = tostring(1)\nout[#out + 1] = tostring(2)\n") == "")
  assert(holes("local out: mut {string} = {}\nfor i = 1, 3 do\n  out[#out + 1] = tostring(i)\nend\nreturn out\n") == "")
  assert(holes("local out: mut {string} = {}\nout[#out + 1] = tostring(1)\nprint(table.concat(out))\nlocal n = #out\n") == "")
  -- a function literal in the statement is no call: its body runs elsewhere
  assert(holes("local fs: mut {function(): integer} = {}\nfs[#fs + 1] = function(): integer\n  return #tostring(1)\nend\n") == "")
  -- a statement with no call is an append whatever names the table
  assert(holes(shrinks .. "xs[#xs + 1] = 1 + #xs\n") == "")
  -- a call that runs no code of the program shortens nothing, whatever names the table
  assert(holes("local function put(out: mut {string}, i: integer)\n  out[#out + 1] = tostring(i)\nend\n") == "")
  assert(holes("local function put(rows: mut {{string}}, i: integer)\n  rows[#rows + 1] = { tostring(i), (\"x\"):rep(i) }\nend\n") == "")
  assert(holes("local record Box\n  mut items: mut {string}\nend\nlocal box: Box = { items = {} }\n" ..
      "box.items[#box.items + 1] = tostring(1)\n") == "")
  -- one given a value whose `__tostring` the program wrote runs it
  assert(holes("local class Loud\n  n: integer\n  function __tostring(self): string\n    return \"loud\"\n  end\nend\n" ..
      "local function put(out: mut {string}, v: Loud)\n  out[#out + 1] = tostring(v)\nend\n") == "array_hole")
  -- a comparison of two values of a class runs its `__lt` or `__le`; one of numbers or strings runs nothing
  local ordered = "local class V\n  n: integer\n  function __lt(self, other: V): boolean\n    return self.n < other.n\n  end\nend\n"
  assert(holes(ordered .. "local function put(out: mut {boolean}, a: V, b: V)\n  out[#out + 1] = a < b\nend\n") == "array_hole")
  assert(holes(ordered .. "local function put(out: mut {{boolean}}, a: V, b: V)\n  out[#out + 1] = { not (a > b) }\nend\n") == "array_hole")
  assert(holes(ordered .. "local function put(a: V, b: V)\n  local out: mut {boolean} = {}\n  out[#out + 1] = a < b\nend\n") == "")
  assert(holes("local function put(out: mut {boolean}, a: integer, b: integer, s: string)\n  out[#out + 1] = a < b\n" ..
      "  out[#out + 1] = s <= \"b\"\nend\n") == "")
  local calls = "local function text(i: integer): string\n  return (\"x\"):rep(i)\nend\n"
  -- near misses, with a call that runs code of the program: a parameter, a field and a local that a closure reads may be
  -- named from the call
  assert(holes(calls .. "local function put(out: mut {string})\n  out[#out + 1] = text(1)\nend\n") == "array_hole")
  assert(holes(calls .. "local record Box\n  mut items: mut {string}\nend\nlocal box: Box = { items = {} }\nbox.items[#box.items + 1] = text(1)\n") == "array_hole")
  assert(holes(calls .. "local out: mut {string} = {}\nlocal function pop()\n  table.remove(out)\nend\nout[#out + 1] = text(1)\n") == "array_hole")
  -- a local made from a call, or from another name, may be held by something else
  assert(holes(calls .. "local function make(): mut {string}\n  return {}\nend\nlocal out = make()\nout[#out + 1] = text(1)\n") == "array_hole")
  -- a local the program let out before the write, in the statement, or in a loop that holds it
  local escapes = "local keep: mut {mut {string}} = {}\nlocal out: mut {string} = {}\n"
  assert(holes(calls .. escapes .. "keep[1] = out\nout[#out + 1] = text(1)\n") == "array_hole")
  assert(holes(calls .. escapes .. "local function hold(a: mut {string}): string\n  keep[1] = a\n  return \"\"\nend\nout[#out + 1] = hold(out)\n") == "array_hole")
  assert(holes(calls .. escapes .. "for i = 1, 2 do\n  out[#out + 1] = text(i)\n  keep[1] = out\nend\n") == "array_hole")
  -- a loop over the local as a list reads it as `ipairs` does, and lets it out no more
  local looped = "local out: mut {string} = {}\nlocal ys: mut {string} = {}\n"
  assert(holes(calls .. looped .. "for _, s in ipairs(out) do\n  ys[#ys + 1] = s\nend\nout[#out + 1] = text(1)\n") == "")
  assert(holes(calls .. escapes .. "for _, s in ipairs(out) do\n  keep[1] = out\nend\nout[#out + 1] = text(1)\n") == "array_hole")
  assert(holes(calls .. looped .. "for _, s in ipairs((out)) do\n  ys[#ys + 1] = s\nend\nout[#out + 1] = text(1)\n") == "array_hole")
  -- one let out after the write, and outside any loop that holds it, is not yet out when the write runs
  assert(holes(calls .. escapes .. "out[#out + 1] = text(1)\nkeep[1] = out\n") == "")
  -- a read of the table by the code of the statement reaches it in the call that may shorten it
  local own = "local xs: mut {integer} = {1, 2, 3}\n"
  assert(holes(own .. "xs[#xs + 1] = table.remove(xs) or 0\n") == "array_hole")
  assert(holes(own .. "xs[#xs + 1] = table.remove(xs, 1) or 0\n") == "array_hole")
  assert(holes(own .. "local function g(a: mut {integer}): integer\n  table.remove(a)\n  return 1\nend\nxs[#xs + 1] = g(xs)\n") == "array_hole")
  assert(holes("local record Bag\n  mut items: mut {integer}\n  drop: function(self: Bag): integer\nend\nlocal xs: mut {integer} = {1, 2, 3}\nlocal bag: Bag = { items = xs, drop = function(self: Bag): integer\n  table.remove(self.items)\n  return 1\nend }\nxs[#xs + 1] = bag:drop()\n") == "array_hole")
  -- a local assigned again may be another table
  assert(holes(calls .. "local out: mut {string} = {}\nout = {}\nout[#out + 1] = text(1)\n") == "array_hole")
end

local function test_a_loop_over_the_keys_of_an_array_writes_them_only_while_it_leaves_the_length_alone()
  local head = "local xs: mut {integer} = {}\nlocal v: integer = 3\nlocal m: integer? = nil\n" ..
    "local function shrink(): integer?\n  xs[#xs] = nil\n  return nil\nend\n"
  local function in_loop(header: string, body: string): string
    return codes_of("local class Guard\n  function __close(self)\n  end\nend\nlocal guard: Guard = {}\n" .. head .. header .. "\n" ..
        body .. "\nend\n")
  end
  assert(in_loop("for n = 1, #xs do", "  xs[n] = v") == "")
  -- a nil may take an element out of the middle
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = nil"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = m"), "array_hole"))
  -- the body appends, shortens, assigns the array, or calls what may do any of that
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  xs[#xs + 1] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  xs[#xs] = nil"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  table.remove(xs)"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  xs = {}"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  xs[1] = v\n  xs[n + 1] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  local f = function()\n    xs[#xs + 1] = v\n  end"), "array_hole"))
  -- a closure made in the loop may run when the array is shorter
  assert(has(in_loop("for n = 1, #xs do", "  local put = function()\n    xs[n] = v\n  end"), "array_hole"))
  -- another table is another table, and an alias may be shortened where the array is not named
  assert(has(in_loop("for n = 1, #xs do", "  local ys: mut {integer} = xs\n  ys[#ys] = nil\n  xs[n] = v"), "array_hole"))
  -- a generic `for` calls its iterator, and a `<close>` local its `__close`, neither of which is a call to read
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  for _ in shrink do\n  end"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n] = v\n  local closing <close> = guard"), "array_hole"))
  -- the index of an inner loop is no key of the array the outer one counts
  assert(has(in_loop("for n = 1, #xs do", "  for k = 1, 2 do\n    xs[k] = v\n  end"), "array_hole"))
  -- a loop that counts something else, or from before the first key, or past the end, or backwards
  assert(has(in_loop("for n = 1, #xs + 1 do", "  xs[n] = v"), "array_hole"))
  assert(has(in_loop("for n = 0, #xs do", "  xs[n] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs, -1 do", "  xs[n] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, 3 do", "  xs[n] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  xs[n + 1] = v"), "array_hole"))
  assert(has(in_loop("for n = 1, #xs do", "  local function put(at: integer)\n    xs[at] = v\n  end"), "array_hole"))
  -- a write before the loop or after it is outside it
  assert(has(codes_of(head .. "for n = 1, #xs do\nend\nlocal n: integer = 1\nxs[n] = v\n"), "array_hole"))
end

local function test_a_write_inside_a_range_test_of_its_index_overwrites_only_while_nothing_moves_the_index_or_the_length()
  local head = "local xs: mut {integer} = {}\nlocal v: integer = 3\nlocal m: integer? = nil\nlocal c = true\n" ..
    "local function shrink(): integer\n  table.remove(xs)\n  return 1\nend\n"
  local function guarded(cond: string, body: string): string
    return codes_of(head .. "local function put(i: integer)\n  if " .. cond .. " then\n" .. body .. "\n  end\nend\n")
  end
  -- accepted: both bounds, either side of each comparison, in either order, among other operands of a chain of `and`
  assert(guarded("i >= 1 and i <= #xs", "    xs[i] = v") == "")
  assert(guarded("1 <= i and i <= #xs", "    xs[i] = v") == "")
  assert(guarded("#xs >= i and i >= 1", "    xs[i] = v") == "")
  assert(guarded("c and (i >= 1) and (i <= #xs) and v > 1", "    xs[i] = v") == "")
  -- `i > 0` is `i >= 1` for an integer, and `i < #xs` is inside the array too
  assert(guarded("i > 0 and i <= #xs", "    xs[i] = v") == "")
  assert(guarded("i >= 1 and i < #xs", "    xs[i] = v") == "")
  assert(guarded("i >= 1 and #xs > i", "    xs[i] = v") == "")
  -- a read and another write at the index leave the length alone
  assert(guarded("i >= 1 and i <= #xs", "    local old = xs[i]\n    xs[i] = v\n    xs[i] = v + 1") == "")
  -- the guard of an `elseif` arm holds in its block
  expect_codes(head .. "local function put(i: integer)\n  if c then\n  elseif i >= 1 and i <= #xs then\n    xs[i] = v\n" ..
      "  end\nend\n", "")
  -- refused: one bound alone, a bound that admits 0 or a key past the end, or a bound of another array or local
  assert(guarded("i >= 1", "    xs[i] = v") == "array_hole")
  assert(guarded("i <= #xs", "    xs[i] = v") == "array_hole")
  assert(guarded("i >= 0 and i <= #xs", "    xs[i] = v") == "array_hole")
  assert(guarded("i > -1 and i <= #xs", "    xs[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs + 1", "    xs[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i - 1 <= #xs", "    xs[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    local ys: mut {integer} = {}\n    ys[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    local j = i + 1\n    xs[j] = v") == "array_hole")
  -- an `or` does not hold both bounds, nor does a negation, nor the `else` of the test
  assert(guarded("(i >= 1 and i <= #xs) or c", "    xs[i] = v") == "array_hole")
  assert(guarded("not (i < 1) and i <= #xs", "    xs[i] = v") == "array_hole")
  expect_codes(head .. "local function put(i: integer)\n  if i >= 1 and i <= #xs then\n  else\n    xs[i] = v\n  end\nend\n", "array_hole")
  -- a nil, or a value that may be nil, takes an element out of the middle
  assert(has(guarded("i >= 1 and i <= #xs", "    xs[i] = nil"), "array_hole"))
  assert(has(guarded("i >= 1 and i <= #xs", "    xs[i] = m"), "array_hole"))
  -- the block moves the index, shortens the array, writes it elsewhere, assigns it, or calls what may do any of that
  assert(guarded("i >= 1 and i <= #xs", "    i = i + 1\n    xs[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    xs[i] = v\n    i = 2") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    table.remove(xs)\n    xs[i] = v") == "array_hole")
  -- `table.insert` adds a key and takes none out, so `i` is still a key the array has
  assert(guarded("i >= 1 and i <= #xs", "    table.insert(xs, v)\n    xs[i] = v") == "")
  assert(has(guarded("i >= 1 and i <= #xs", "    xs[#xs] = nil\n    xs[i] = v"), "array_hole"))
  assert(guarded("i >= 1 and i <= #xs", "    xs = {}\n    xs[i] = v") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    xs[i] = shrink()") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs", "    local n = shrink()\n    xs[i] = n") == "array_hole")
  assert(guarded("i >= 1 and i <= #xs and shrink() > 0", "    xs[i] = v") == "array_hole")
  -- an alias may be shortened where the array is not named
  assert(has(guarded("i >= 1 and i <= #xs", "    local ys: mut {integer} = xs\n    ys[#ys] = nil\n    xs[i] = v"), "array_hole"))
  -- a function made in the block may run when the array is shorter
  assert(guarded("i >= 1 and i <= #xs", "    local f = function()\n      xs[i] = v\n    end") == "array_hole")
  -- a write after the block is outside the test
  expect_codes(head .. "local function put(i: integer)\n  if i >= 1 and i <= #xs then\n  end\n  xs[i] = v\nend\n", "array_hole")
  -- a `number` index is no key of an array, whatever its bounds
  assert(has(codes_of(head .. "local function put(i: number)\n  if i >= 1 and i <= #xs then\n    xs[i] = v\n  end\nend\n"),
    "array_hole"))
end

local function test_the_fix_of_a_write_that_may_leave_a_hole_shows_a_test_of_its_index()
  local said = first_error("local xs: mut {integer} = {}\nlocal function put(id: integer)\n  xs[id] = 1\nend\n", "array_hole")
  assert(has(said.fix, "overwrite an element inside `if xs[id] ~= nil then`, with no call that may shorten `xs`"), said.fix)
  -- a local that a function assigns keeps no fact of its elements, so the test is of the range
  local reset = first_error("local xs: mut {integer} = {}\nlocal function reset()\n  xs = {}\nend\nreset()\n" ..
      "local function put(id: integer)\n  xs[id] = 1\nend\nput(1)\n", "array_hole")
  assert(has(reset.fix, "`if id >= 1 and id <= #xs then`"), reset.fix)
  -- a nil element says nothing of the key, so the test is of the range
  local e = first_error("local xs: mut {any} = {}\nlocal function put(id: integer)\n  xs[id] = 1\nend\n", "array_hole")
  assert(has(e.fix, "overwrite an element inside `if id >= 1 and id <= #xs then`"), e.fix)
  assert(has(e.fix, "calls no function but `math`'s, writes nil to no table"), e.fix)
  -- where no test could let the write stand, the fix does not offer it
  local function fix_of(source: string): string
    return first_error(source, "array_hole").fix
  end
  local head = "local xs: mut {integer} = {}\nlocal m: integer? = nil\n"
  for _, write in ipairs({
      "local function put(k: integer)\n  xs[k + 1] = 2\nend\n",
      "local function put(k: integer)\n  xs[k] = m\nend\n",
      "local function put(k: integer)\n  xs[k] = nil\nend\n",
      "local function put(k: number)\n  xs[k] = 2\nend\n",
      "local record Box\n  mut items: mut {integer}\nend\nlocal function put(b: Box, k: integer)\n  b.items[k] = 2\nend\n",
  }) do
    local fix = fix_of(head .. write)
    assert(has(fix, "append with `") and not has(fix, "overwrite an element"), write .. ": " .. fix)
  end
end

local function test_a_map_read_that_may_be_nil_is_told_a_missing_key_not_an_array_fix()
  local e = first_error("local spans: {string: integer} = {}\nlocal function at(a: string): integer\n  return spans[a]\nend\n",
    "index_may_be_nil")
  assert(has(e.fix, "`spans[a]!` where the key must be there"), e.fix)
  assert(not has(e.fix, "ipairs") and not has(e.fix, "Array.at"), e.fix)
  -- an array's read keeps the array's fix
  local a = first_error("local xs: {integer} = {}\nlocal function at(i: integer): integer\n  return xs[i]\nend\n", "index_may_be_nil")
  assert(has(a.fix, "Array.at(xs, i)"), a.fix)
end

local function test_a_loop_that_counts_from_one_and_writes_an_array_it_alone_names_in_every_pass_fills_it()
  local head = "local n: integer = 3\nlocal c: boolean = true\nlocal m: integer? = nil\nlocal src: {integer} = { 4, 5 }\n" ..
    "local function f(k: integer): integer\n  return k * 2\nend\n" ..
    "local out: mut {integer} = {}\n"
  local function fills(loop: string): string
    return codes_of(head .. loop .. "return out\n")
  end
  -- accepted: a numeric loop from 1 by 1, or `ipairs`, with a call in the value and the write in a statement of the body
  assert(fills("for i = 1, n do\n  out[i] = f(i)\nend\n") == "")
  assert(fills("for i = 1, n, 1 do\n  out[i] = i\nend\n") == "")
  assert(fills("for i = 1, #src do\n  out[i] = f(i + #src)\nend\n") == "")
  assert(fills("for i, v in ipairs(src) do\n  out[i] = f(v)\nend\n") == "")
  assert(fills("for i, v in ipairs(src) do\n  local w = f(v)\n  out[i] = w + i\nend\n") == "")
  -- a `break` or a `return` leaves the keys before it, a `continue` after the write skips nothing
  assert(fills("for i = 1, n do\n  out[i] = i\n  if c then\n    break\n  end\nend\n") == "")
  assert(fills("for i = 1, n do\n  if c then\n    return out\n  end\n  out[i] = i\nend\n") == "")
  assert(fills("for i = 1, n do\n  out[i] = i\n  if c then\n    continue\n  end\n  out[i] = f(i)\nend\n") == "")
  -- an overwrite, a read of an element, a second write in the pass and an append are not in the way
  assert(fills("for i = 1, n do\n  out[i] = i\n  out[i] = i + 1\n  table.insert(out, 1)\nend\n") == "")
  assert(fills("for i = 1, n do\n  out[i] = i\n  if c then\n    out[i] = f(i)\n  end\nend\n") == "")
  -- two arrays, an inner loop, and a loop in a loop that fills the same array again
  expect_codes(head .. "local other: mut {integer} = {}\nfor i = 1, n do\n  out[i] = i\n  other[i] = f(i)\n  for j = 1, 2 do\n    other[i] = j\n  end\nend\n", "")
  assert(fills("for r = 1, 2 do\n  for i = 1, n do\n    out[i] = f(r)\n  end\nend\n") == "")
  assert(fills("while c do\n  local row: mut {integer} = {}\n  for i = 1, n do\n    row[i] = i\n  end\n  c = false\nend\n") == "")
  -- a write at a key that is not the index of the loop is what it was
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  out[i + 1] = i\nend\n"), "array_hole"))
  -- a loop that does not count 1, 2, 3
  assert(has(fills("for i = 1, n, 2 do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 0, n do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 2, n do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = n, 1, -1 do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i, v in pairs(src) do\n  out[i] = v\nend\n"), "array_hole"))
  assert(has(fills("for i, v in ipairs(src) do\n  out[i * 2] = v\nend\n"), "array_hole"))
  -- a pass that may not write: the write is under a test, in an inner loop, or after a `continue`
  assert(has(fills("for i = 1, n do\n  if c then\n    out[i] = i\n  end\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  for j = 1, 2 do\n    out[i] = j\n  end\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  if c then\n    continue\n  end\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  while c do\n    continue\n  end\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = m\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = nil\nend\n"), "array_hole"))
  -- a body that takes an element out or writes the array at another key
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  table.remove(out)\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  out[#out] = nil\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  out[#out + 1] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  out[1] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  for j = 1, 2 do\n    out[j] = j\n  end\n  out[i] = i\nend\n"), "array_hole"))
  -- an array another name or another function can reach: a call in the loop may shorten it
  local shrinks = "local function shrink(): integer\n  table.remove(out)\n  return 1\nend\n"
  assert(has(fills(shrinks .. "for i = 1, n do\n  out[i] = shrink()\nend\n"), "array_hole"))
  assert(has(fills("local alias = out\nfor i = 1, n do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("local function take(a: mut {integer}): integer\n  table.remove(a)\n  return 1\nend\nfor i = 1, n do\n  out[i] = take(out)\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = i\n  local alias = out\n  alias[#alias] = nil\nend\n"), "array_hole"))
  assert(has(codes_of(head .. "local keep: mut {mut {integer}} = {}\nkeep[1] = out\nfor i = 1, n do\n  out[i] = f(i)\nend\n"), "array_hole"))
  assert(has(codes_of(head .. "local keep: mut {mut {integer}} = {}\nfor r = 1, 2 do\n  for i = 1, n do\n    out[i] = f(i)\n  end\n  keep[r] = out\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  out[i] = f(i)\nend\nout = {}\n"), "array_hole"))
  assert(has(codes_of("local function fill(out: mut {integer}, n: integer)\n  for i = 1, n do\n    out[i] = i\n  end\nend\n"), "array_hole"))
  assert(has(codes_of("local function make(): mut {integer}\n  return {}\nend\nlocal out = make()\nfor i = 1, 3 do\n  out[i] = i\nend\n"), "array_hole"))
  -- a closure that names the array, made before or in the loop
  assert(has(fills("local function size(): integer\n  return #out\nend\nfor i = 1, n do\n  out[i] = size()\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  local get = function(): integer\n    return #out\n  end\n  out[i] = get()\nend\n"), "array_hole"))
  -- an array made in the body is empty at the start of every pass
  assert(has(codes_of(head .. "for i = 1, n do\n  local row: mut {integer} = {}\n  row[i] = i\nend\n"), "array_hole"))
  -- a literal with items has no proof here, and neither has a write that a closure makes
  assert(has(codes_of("local out: mut {integer} = { 1 }\nfor i = 1, 3 do\n  out[i] = i\nend\n"), "array_hole"))
  assert(has(fills("for i = 1, n do\n  local put = function()\n    out[i] = i\n  end\n  out[i] = i\nend\n"), "array_hole"))
end

-- An array holds the keys 1 to `#t`, so a test of its length against a literal shows the elements a read of it names, until
-- code runs that may shorten an array.
local LENGTH_HEAD <const> = "local class Guard\n  function __close(self)\n  end\nend\nlocal guard: Guard = {}\n" ..
  "local xs: {integer} = { 1, 2, 3 }\nlocal ys: {integer} = {}\nlocal zs: mut {integer} = { 1, 2 }\n" ..
  "local function touch()\nend\nlocal function none(): integer?\n  return nil\nend\nlocal n: integer = 0\n"

local function reads(body: string, want: string)
  local got = codes_of(LENGTH_HEAD .. body)
  assert(got == want, "got " .. got .. ", wanted " .. want .. " in\n" .. body)
end

local function reads_after(between: string, want: string)
  reads("if #zs > 0 then\n" .. between .. "  n = zs[1]\nend\n", want)
end

--- `table.unpack` gives nil for a key outside the array, so its values are `T` only where the range is shown to be inside.
local function test_table_unpack_gives_the_element_type_only_where_its_range_is_inside_the_array()
  local head = "local function takes(...: integer)\nend\nlocal xs: {integer} = { 7, 8, 9 }\nlocal k = 2\n"
  local function gives(body: string, want: string)
    expect_codes(head .. body, want)
  end
  local inside = {
    "xs", "xs, 1", "xs, 2", "xs, 1, #xs", "xs, 2, #xs - 1", "xs, math.max(k, 1)", "xs, 1, math.min(k, #xs)",
    "xs, 2, math.min(9, #xs - 1, k)", "{ 7, 8 }, 2",
  }
  for _, args in ipairs(inside) do
    gives("takes(table.unpack(" .. args .. "))\n", "")
    gives("local up = table.unpack\ntakes(5, up(" .. args .. "))\n", "")
  end
  local outside = {
    "xs, 0", "xs, -1", "xs, k", "xs, k + 1", "xs, 0, 3", "xs, 1, 3", "xs, 1, k", "xs, 1, #xs + 1", "xs, 1, #xs - k",
    "xs, 1, math.max(k, #xs)", "xs, math.min(k, 1)", "xs, 1, -#xs", "{ 7, 8, 9 }, 0, 3", "{ 7, 8 }, 1, #xs",
  }
  for _, args in ipairs(outside) do
    gives("takes(table.unpack(" .. args .. "))\n", "nil_not_allowed")
    gives("local up = table.unpack\ntakes(5, up(" .. args .. "))\n", "nil_not_allowed")
  end
  -- the index of a loop that counts up from 1 or more, and one that does not
  gives("for i = 1, 9 do\n  takes(table.unpack(xs, i))\n  takes(table.unpack(xs, i + 1))\nend\n", "")
  gives("for i, _ in ipairs(xs) do\n  local rest = { table.unpack(xs, i + 1) }\n  takes(table.unpack(rest))\nend\n", "")
  gives("for i = 1, #xs, 2 do\n  takes(table.unpack(xs, i, math.min(i + 1, #xs)))\nend\n", "")
  gives("for i = 0, 9 do\n  takes(table.unpack(xs, i))\nend\n", "nil_not_allowed")
  gives("for i = 3, 0, -1 do\n  takes(table.unpack(xs, i))\nend\n", "nil_not_allowed")
  gives("for i = 1, 9 do\n  takes(table.unpack(xs, i - 1))\nend\n", "nil_not_allowed")
  -- a key that a test shows the array to have
  gives("if #xs >= 3 then\n  takes(table.unpack(xs, 1, 3))\nend\n", "")
  gives("if #xs >= 2 then\n  takes(table.unpack(xs, 1, 3))\nend\n", "nil_not_allowed")
  gives("if k >= 1 and k <= #xs then\n  print(math.max(1, table.unpack(xs, k, k)))\nend\n", "")
  gives("local ys: {integer} = { 1 }\nif k >= 1 and k <= #xs then\n  print(math.max(1, table.unpack(ys, k, k)))\nend\n", "bound_unmet")
  -- a function that runs after the array is read, which may assign it or shorten it
  gives("local function f(): integer\n  xs = { 1, 2, 3, 4 }\n  return 1\nend\n" ..
      "takes(table.unpack(xs, math.max(1, f()), #xs))\n", "nil_not_allowed")
  -- a range that a call or the varargs give
  gives("local function f(): {integer}, integer, integer\n  return xs, 0, 9\nend\ntakes(table.unpack(f()))\n", "nil_not_allowed")
  gives("local function f(): {integer}\n  return xs\nend\ntakes(table.unpack(f()))\n", "")
  gives("local function f(...: integer)\n  takes(table.unpack(xs, ...))\nend\nf(0)\n", "nil_not_allowed")
  -- a sum past the largest integer
  gives("takes(table.unpack(xs, math.max(k, 1) + 9223372036854775807))\n", "nil_not_allowed")
  gives("for i = 1, #xs do\n  takes(table.unpack(xs, i + 1, #xs))\n  takes(table.unpack(xs, i + 1, #xs - 9223372036854775807))\nend\n",
    "nil_not_allowed")
  -- the library held by a local, and a field
  gives("local t = table\nlocal up = t.unpack\ntakes(t.unpack(xs))\ntakes(up(xs, 1, #xs))\ntakes(up(xs, 1, 3))\n", "nil_not_allowed")
  gives("local r = { xs = { 7, 8 } }\ntakes(table.unpack(r.xs, 1, #r.xs))\n", "")
end

local function test_the_fix_of_an_unpacked_range_holds_it_inside_and_compiles()
  local head = "local function takes(...: integer)\nend\nlocal xs: {integer} = { 7, 8, 9 }\nlocal k = 2\nlocal r = { xs = xs }\n" ..
    "local function f(): integer\n  return k\nend\nlocal function g(): integer, integer\n  return k, k\nend\n" ..
    "local function box(): {string: integer}\n  return {}\nend\nlocal function rows(): {{integer}}\n  return { xs }\nend\n"
  -- the call with the keys that may be outside held inside, and the others left
  for args, held in pairs({
      ["xs, k, k + 1"] = "xs, math.max(k, 1), math.min(k + 1, #xs)", ["r.xs, 1, k"] = "r.xs, 1, math.min(k, #r.xs)",
      ["xs, k, math.min(k, #xs)"] = "xs, math.max(k, 1), math.min(k, #xs)", ["xs, k"] = "xs, math.max(k, 1)",
  }) do
    Programs.says(head .. "takes(table.unpack(" .. args .. "))\n", "nil_not_allowed", "may be nil", "`table.unpack(" .. held .. ")`")
    Programs.says(head .. "local ys = { table.unpack(" .. args .. ") }\nprint(#ys)\n", "array_of_optional", "may be nil",
      "`table.unpack(" .. held .. ")`")
    expect_codes(head .. "takes(table.unpack(" .. held .. "))\n", "")
  end
  -- a key or an array that must be a local first: the form to write, and none that would lose a key or call twice
  for _, args in ipairs({ "xs, f()", "xs, 1, f()", "xs, math.max(f(), 1), #xs", "xs, g()", "rows()[1]!, 1, k", "xs, box()[\"first\"]!, 2", "xs, nil, 3" }) do
    Programs.says(head .. "takes(table.unpack(" .. args .. "))\n", "nil_not_allowed", "may be nil",
      "`table.unpack(xs, math.max(i, 1), math.min(j, #xs))`, with the array in a local `xs`")
  end
  -- an item that may be nil beside the call is not its range's to mend
  Programs.says(head .. "local m = box()[\"first\"]\nlocal ys = { m, table.unpack(xs, k) }\nprint(#ys)\n", "array_of_optional", "may be nil",
    "use a map `{integer: T}`")
  -- one value: the range held inside may be empty, so the value is taken with `!`
  Programs.says(head .. "local a: integer = table.unpack(xs, k, k)\nprint(a)\n", "nil_not_allowed", "may be nil", "take it with `!` after the call")
  expect_codes(head .. "local a: integer = table.unpack(xs, k, k)!\nprint(a)\n", "")
end

local function test_a_read_of_an_array_is_an_element_where_a_length_test_shows_it_is_there()
  -- every way to say the array has the first element, and the later ones, for a view and for a `mut` array
  reads("if #xs > 0 then\n  n = xs[1]\nend\n", "")
  reads("if #xs >= 1 then\n  n = xs[1]\nend\n", "")
  reads("if #xs ~= 0 then\n  n = xs[1]\nend\n", "")
  reads("if 0 < #xs then\n  n = xs[1]\nend\n", "")
  reads("if 1 <= #xs then\n  n = xs[1]\nend\n", "")
  reads("if #xs == 3 then\n  n = xs[1] + xs[2] + xs[3]\nend\n", "")
  reads("if #xs > 1 then\n  n = xs[2]\nend\n", "")
  reads("if #xs >= 2 and #xs <= 9 then\n  n = xs[2]\nend\n", "")
  reads("if #zs > 0 then\n  n = zs[1]\nend\n", "")
  reads("if not (#xs == 0) then\n  n = xs[1]\nend\n", "")
  -- the last element is there where the first is
  reads("if #xs > 0 then\n  n = xs[#xs]\nend\n", "")
  -- the test that leaves the function, or ends a branch, shows it to the code after
  reads("if #xs == 0 then\n  return\nend\nn = xs[1]\n", "")
  reads("if #xs < 2 then\n  error(\"short\")\nend\nn = xs[2]\n", "")
  -- the right operand of `and` and `or`, and a test inside a condition
  reads("local ok = #xs == 3 and xs[3] + 1 == 4\n", "")
  reads("local ok = #xs == 0 or xs[1] + 1 == 2\n", "")
  reads("local ok = #xs > 0 and #xs < 9 and xs[1] + 1 == 2\n", "")
  -- `assert` runs no code of the program, with or without a message that runs none
  reads("assert(#xs == 3)\nn = xs[3]\n", "")
  reads("assert(#xs > 0, \"empty\")\nn = xs[1]\n", "")
  reads("assert(#xs > 1)\nassert(xs[2] + 1 == 3)\nn = xs[1]\n", "")
  reads("assert(type(n) == \"number\")\nassert(#xs > 0)\nn = xs[1]\n", "")
  -- a test from the other side, and the condition that ends a `repeat`
  reads("if 3 <= #xs then\n  n = xs[3]\nend\n", "")
  reads("if 3 > #xs then\n  return\nend\nn = xs[3]\n", "")
  reads("if 3 > #xs then\n  return\nend\nn = xs[4]\n", "index_may_be_nil")
  reads("repeat\n  n = n + 1\nuntil #xs > 0\nn = xs[1]\n", "")
  -- the test is made again where the loop begins
  reads("while #zs > 0 do\n  n = zs[1]\n  table.remove(zs)\nend\n", "")
  -- fixed fields from a local are a place
  local box = "local record Box\n  items: {integer}\nend\nlocal box: Box = { items = { 1 } }\n"
  reads(box .. "if #box.items > 0 then\n  n = box.items[1]\nend\n", "")
end

local function test_a_length_test_shows_no_more_than_it_says()
  -- off by one, below the first, past the first, not the test
  reads("if #xs > 0 then\n  n = xs[2]\nend\n", "index_may_be_nil")
  reads("if #xs >= 1 then\n  n = xs[2]\nend\n", "index_may_be_nil")
  reads("if #xs == 2 then\n  n = xs[3]\nend\n", "index_may_be_nil")
  reads("if #xs >= 0 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs > -1 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs < 2 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs <= 1 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs ~= 1 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs == 0 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs > 0.5 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs > 0 then\n  n = xs[0]\nend\n", "index_may_be_nil")
  reads("if #xs > 0 then\n  n = xs[n]\nend\n", "index_may_be_nil")
  reads("if #xs > 1 then\n  n = xs[#xs - 1]\nend\n", "index_may_be_nil")
  -- the length of another table, or of one the read does not name
  reads("if #ys > 0 then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if #xs > 0 then\n  n = xs[#ys]\nend\n", "index_may_be_nil")
  reads("if #xs > 0 then\n  n = ys[1]\nend\n", "index_may_be_nil")
  -- the test says nothing past the branch it makes
  reads("if #xs > 0 then\n  n = 1\nend\nn = xs[1]\n", "index_may_be_nil")
  reads("if #xs == 0 then\n  n = 1\nend\nn = xs[1]\n", "index_may_be_nil")
  reads("local ok = #xs > 0 or xs[1] + 1 == 2\n", "nil_not_allowed")
  -- a test that stops at a bound: the first sixteen elements are told, a literal past them is not
  reads("if #xs >= 17 then\n  n = xs[17]\nend\n", "index_may_be_nil")
  -- a field a record may assign is not a place, and an array under another name is another place
  local box = "local record Box\n  mut items: mut {integer}\nend\nlocal box: Box = { items = { 1 } }\n"
  reads(box .. "if #box.items > 0 then\n  n = box.items[1]\nend\n", "index_may_be_nil")
  reads("local alias = xs\nif #xs > 0 then\n  n = alias[1]\nend\n", "index_may_be_nil")
  -- an assignment to the array, or to the path it is read from
  reads("if #xs > 0 then\n  xs = ys\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads(box .. "if #box.items > 0 then\n  box = { items = {} }\n  n = box.items[1]\nend\n", "index_may_be_nil")
end

local function test_code_that_may_shorten_an_array_ends_what_a_length_test_showed()
  reads_after("", "")
  -- a call, a method call, a call of the library, or of a function that never runs code of the array
  reads_after("  touch()\n", "index_may_be_nil")
  reads_after("  table.remove(zs)\n", "index_may_be_nil")
  reads_after("  local _, _ = pcall(touch)\n", "index_may_be_nil")
  -- a nil written to any index, one array being another's name, whichever target
  reads_after("  zs[#zs] = nil\n", "index_may_be_nil")
  reads_after("  zs[1] = nil\n", "array_hole nil_not_allowed index_may_be_nil")
  reads_after("  local ws: mut {integer} = zs\n  ws[#ws] = nil\n", "index_may_be_nil")
  reads_after("  local k: integer = 1\n  local w: mut {integer} = zs\n  k, w[#w] = 2, nil\n", "array_hole nil_not_allowed index_may_be_nil")
  -- a write that is not nil does not shorten
  reads_after("  zs[#zs + 1] = 5\n", "")
  reads_after("  zs[1] = 5\n", "")
  -- a generic `for` calls its iterator, and a `<close>` local runs its handler where its scope ends
  reads_after("  for _ in none do\n  end\n", "index_may_be_nil")
  reads_after("  for _ in ipairs(ys) do\n  end\n", "index_may_be_nil")
  reads("if #zs > 0 then\n  do\n    local c <close> = guard\n  end\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads("while n < 3 do\n  local c <close> = guard\n  if #zs == 0 then\n    break\n  end\n  n = n + 1\nend\nn = zs[1]\n",
    "index_may_be_nil")
  reads("if #zs > 0 then\n  do\n    local c <close> = guard\n    if #zs > 0 then\n      n = zs[1]\n    end\n  end\nend\n",
    "index_may_be_nil")
  reads("repeat\n  local c <close> = guard\nuntil #zs > 0\nn = zs[1]\n", "index_may_be_nil")
  -- the value a generic `for` closes is closed where the loop ends, a `break` included
  reads("if #zs > 0 then\n  for _ in none do\n    if #zs > 0 then\n      break\n    end\n  end\n  n = zs[1]\nend\n",
    "index_may_be_nil")
  -- a function made inside the scope of a `<close>` local runs in a scope of its own
  reads("do\n  local c <close> = guard\n  local read = function(a: {integer}): integer\n    if #a > 0 then\n      return a[1]\n    end\n" ..
      "    return 0\n  end\nend\n", "")
  -- a function made there may run when the array is shorter
  reads("if #zs > 0 then\n  local read = function(): integer\n    return zs[1]\n  end\nend\n", "index_may_be_nil")
  -- a message that runs code runs it after the test
  reads("assert(#zs > 0, tostring(none()))\nn = zs[1]\n", "index_may_be_nil")
  -- a call in the test itself, and a message that changes the state without a call
  reads("assert(#zs > 0 and none() ~= nil, (if n == 0 then \"a\" else \"b\" end))\nn = zs[1]\n", "index_may_be_nil")
  reads("assert(#zs > 0, \"empty\")\nn = zs[1]\n", "")
  -- the loop's own back edge: a call at the end of the body ends what the head showed on the next pass
  reads("if #zs > 0 then\n  while n < 3 do\n    n = zs[1]\n    table.remove(zs)\n  end\nend\n", "index_may_be_nil")
  reads("if #zs > 0 then\n  while n < 3 do\n    n = zs[1]\n    n = n + 1\n  end\nend\n", "")
  -- a test inside a condition is the state of its operand: a call before the test is before it
  reads("local ok = #zs > 0 and none() == nil and zs[1] + 1 == 2\n", "nil_not_allowed")
end

-- An array has no key but 1 to `#t`, so an element that is not nil shows the array is that long, as a length test does.
local function test_a_nil_test_of_an_element_shows_the_array_has_its_key()
  reads("if xs[1] ~= nil then\n  n = xs[1]\nend\n", "")
  reads("if xs[2] ~= nil then\n  n = xs[1] + xs[2]\nend\n", "")
  reads("if nil ~= xs[3] then\n  n = xs[3]\nend\n", "")
  reads("if not (xs[1] == nil) then\n  n = xs[1] + xs[#xs]\nend\n", "")
  reads("if xs[#xs] ~= nil then\n  n = xs[1]\nend\n", "")
  -- the test that leaves, the element as a condition, and the right operand of `and`
  reads("if xs[2] == nil then\n  return\nend\nn = xs[2]\n", "")
  reads("if xs[1] then\n  n = xs[1]\nend\n", "")
  reads("local ok = xs[1] ~= nil and xs[1] + 1 == 2\n", "")
  -- a local key: the read at that local, while it holds the key
  reads("local i = 1\nwhile xs[i] ~= nil do\n  n = n + xs[i]\n  i = i + 1\nend\n", "")
  reads("for i = 1, 3 do\n  if zs[i] ~= nil then\n    n = zs[i]\n  end\nend\n", "")
  local box = "local record Box\n  items: {integer}\nend\nlocal box: Box = { items = { 1 } }\n"
  reads(box .. "if box.items[1] ~= nil then\n  n = box.items[1]\nend\n", "")
end

local function test_a_nil_test_of_an_element_shows_no_more_than_the_key_it_reads()
  reads("if xs[1] ~= nil then\n  n = xs[2]\nend\n", "index_may_be_nil")
  reads("if xs[1] == nil then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if xs[0] ~= nil then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("if ys[1] ~= nil then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("local ok = xs[1] ~= nil or xs[1] + 1 == 2\n", "nil_not_allowed")
  -- a local key may be 0 where an array has holes, so it shows no first element, and no other key
  reads("local i = 0\nif xs[i] ~= nil then\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("local i = 1\nif xs[i] ~= nil then\n  n = xs[i + 1]\nend\n", "index_may_be_nil")
  reads("local i, j = 1, 1\nif xs[i] ~= nil then\n  n = xs[j]\nend\n", "index_may_be_nil")
  -- the local assigned, alone or with another
  reads("local i = 1\nif xs[i] ~= nil then\n  i = i + 1\n  n = xs[i]\nend\n", "index_may_be_nil")
  reads("local i, j = 1, 2\nif xs[i] ~= nil then\n  i, j = j, i\n  n = xs[i]\nend\n", "index_may_be_nil")
  -- a map has no length
  reads("local m: {integer: integer} = { [1] = 1, [3] = 3 }\nif m[3] ~= nil then\n  n = m[1]\nend\n", "index_may_be_nil")
  -- code that may shorten the array, the array under another name, and a function made there
  reads("if zs[1] ~= nil then\n  touch()\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads("local i = 1\nif zs[i] ~= nil then\n  table.remove(zs)\n  n = zs[i]\nend\n", "index_may_be_nil")
  reads("if zs[1] ~= nil then\n  local ws: mut {integer} = zs\n  ws[#ws] = nil\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads("if zs[1] ~= nil then\n  for _ in none do\n  end\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads("if zs[1] ~= nil then\n  local read = function(): integer\n    return zs[1]\n  end\nend\n", "index_may_be_nil")
  reads("if zs[1] ~= nil then\n  do\n    local c <close> = guard\n  end\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads("local i = 1\nwhile zs[i] ~= nil do\n  touch()\n  n = n + zs[i]\n  i = i + 1\nend\n", "nil_not_allowed")
  reads("if xs[1] ~= nil then\n  xs = ys\n  n = xs[1]\nend\n", "index_may_be_nil")
  reads("local alias = xs\nif xs[1] ~= nil then\n  n = alias[1]\nend\n", "index_may_be_nil")
  -- an array of a type variable may have holes, as `{ ... }` has where a caller gives nil for `T`, so neither a nil test
  -- nor a length test shows its elements
  for _, test in ipairs({ "t[3] ~= nil", "#t >= 3" }) do
    local got = codes_of("local function mark<T>(d: T, ...: T): T\n  local t = { ... }\n  if " .. test .. " then\n" ..
        "    return t[1]\n  end\n  return d\nend\n")
    assert(got == "index_may_be_nil", got .. " for " .. test)
  end
  expect_codes("local function sum<T>(d: T, xs: {T}): T\n  for i = 1, #xs do\n    d = xs[i]\n  end\n  return d\nend\n", "index_may_be_nil")
end

-- A value of a class that declares `__tostring` runs code of the program where `tostring` meets it, and that code may shorten
-- any array.
local EATER <const> = "local class Eater\n  n: integer\n  function __tostring(self): string\n    table.remove(zs)\n" ..
  "    return \"x\"\n  end\n  function shrink(self): string\n    table.remove(zs)\n    return \"y\"\n  end\nend\n" ..
  "local function shrink(): string\n  table.remove(zs)\n  return \"z\"\nend\nlocal e: Eater = { n = 1 }\n"

local function test_a_call_of_the_standard_library_given_plain_values_ends_no_length_fact()
  for _, call in ipairs({ "tostring(n)", "tostring(#zs)", "tostring(true)", "tostring(nil)", "rawlen(zs)", "math.tointeger(n)", "tonumber(\"1\")",
      "(\"a\"):upper()", "(\"abc\"):find(\"b\")", "(\"abc\"):sub(1, 2)", "string.upper(\"a\")", "string.format(\"%d\", n)",
      "string.sub(\"abc\", n, 2)", "math.max(n, 2)", "table.concat({ \"a\" })", "select(1, n)" }) do
    reads_after("  local t = " .. call .. "\n", "")
  end
  -- a recursive alias of plain values is plain
  reads("local type Tree = string | {Tree}\nlocal tr: Tree = { \"a\", { \"b\" } }\nif #zs > 0 then\n  local t = tostring(tr)\n  n = zs[1]\nend\n", "")
  -- in the message of an `assert` that tests the length, and in the test itself
  reads("assert(#zs > 0, tostring(n))\nn = zs[1]\n", "")
  reads("assert(#zs > 0, \"short: \" .. string.format(\"%d\", #zs))\nn = zs[1]\n", "")
  reads("assert(#zs > 0 and #tostring(n) > 0)\nn = zs[1]\n", "")
  reads("assert(#zs == 2, tostring(#zs))\nassert(zs[1] == 1)\nn = zs[2]\n", "")
end

local function test_a_call_that_may_run_code_of_the_program_ends_the_length_fact_though_it_is_the_library_s()
  -- `tostring` of a class value runs its `__tostring`, which here shortens the array
  reads(EATER .. "if #zs > 0 then\n  local t = tostring(e)\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local function show(a: any): integer\n  if #zs > 0 then\n    local t = tostring(a)\n    return zs[1]\n  end\n" ..
      "  return 0\nend\nn = show(e)\n", "index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local t = string.format(\"%s\", e)\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local es: {Eater} = { e }\n  local t = tostring(es)\n  n = zs[1]\nend\n",
    "index_may_be_nil")
  reads(EATER .. "local u: Eater | integer = e\nif #zs > 0 then\n  local t = tostring(u)\n  n = zs[1]\nend\n",
    "index_may_be_nil")
  -- the library tables are not the program's to extend, so a name of them is always the library's
  reads("function string.trim(s: string): string\n  table.remove(zs)\n  return s\nend\nif #zs > 0 then\n  local t = string.trim(\"x\")\n  n = zs[1]\nend\n",
    "field_unknown field_unknown index_may_be_nil")
  reads(EATER .. "assert(#zs > 0, tostring(e))\nn = zs[1]\n", "index_may_be_nil")
  -- a function given a callback, a function that writes an array, and one that calls
  reads_after("  local t = (\"a\"):gsub(\"a\", function(c: string): string\n    table.remove(zs)\n    return c\n  end)\n",
    "index_may_be_nil")
  reads_after("  table.sort(zs)\n", "index_may_be_nil")
  -- (`table.insert` adds a key and takes none out, so the fact stands: [`Tests.table_walker`])
  reads_after("  table.insert(zs, 1)\n", "")
  reads_after("  local _, _ = pcall(touch)\n", "index_may_be_nil")
  -- a name that is not the library's, or is it under another name, or is a method of a value that is no string
  -- a method of a value that is no string, though the call looks the library's
  reads(EATER .. "if #zs > 0 then\n  local t = e:shrink()\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local t = (\"%s\"):format(e)\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local u: Eater | string = e\nif #zs > 0 then\n  local t = u:upper()\n  n = zs[1]\nend\n", "field_unknown index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local t = math.tointeger(e)\n  n = zs[1]\nend\n", "index_may_be_nil")
  -- a class given to a library function that takes any, or in a value that holds one
  reads(EATER .. "if #zs > 0 then\n  local t = select(1, e)\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local t = table.unpack({ e })\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local m: Eater? = e\nif #zs > 0 then\n  local t = tostring(m)\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local record Holder\n  held: Eater\nend\nlocal h: Holder = { held = e }\nif #zs > 0 then\n  local t = tostring(h)\n" ..
      "  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local ms: {string: Eater} = { a = e }\nif #zs > 0 then\n  local t = tostring(ms)\n  n = zs[1]\nend\n", "index_may_be_nil")
  -- a user call as the argument, as the receiver, and in the test of an assert
  reads(EATER .. "if #zs > 0 then\n  local t = string.upper(shrink())\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "if #zs > 0 then\n  local t = shrink():upper()\n  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "assert(#zs > 0 and #string.upper(shrink()) > 0)\nn = zs[1]\n", "index_may_be_nil")
  -- a callback of gsub, written in place or held in a variable
  reads(EATER .. "if #zs > 0 then\n  local t = string.gsub(\"a\", \"a\", function(c: string): string\n    table.remove(zs)\n    return c\n  end)\n" ..
      "  n = zs[1]\nend\n", "index_may_be_nil")
  reads(EATER .. "local cb = function(c: string): string\n  table.remove(zs)\n  return c\nend\nif #zs > 0 then\n  local t = (\"a\"):gsub(\"a\", cb)\n" ..
      "  n = zs[1]\nend\n", "index_may_be_nil")
  -- the values a vararg gives are of no known type
  reads(EATER .. "local function f(...: any): integer\n  if #zs > 0 then\n    local t = string.format(\"%s\", ...)\n    return zs[1]\n  end\n" ..
      "  return 0\nend\nn = f(e)\n", "nil_not_allowed index_may_be_nil")
  reads_after("  local ts = tostring\n  local t = ts(n)\n", "index_may_be_nil")
  reads_after("  local t = tostring(none())\n  local u = tostring(touch)\n", "index_may_be_nil")
  reads("assert(#zs > 0, tostring(none()))\nn = zs[1]\n", "index_may_be_nil")
  reads("assert(#zs > 0 and none() ~= nil, tostring(n))\nn = zs[1]\n", "index_may_be_nil")
end

local function test_a_call_of_math_given_numbers_leaves_a_fill_loop_a_fill_loop()
  local head = "local u: mut {integer} = { 1, 2, 3 }\nlocal k: integer = 2\nlocal function pick(): integer\n  return 1\nend\n"
  expect_codes(head .. "for i = 1, #u do\n  u[i] = math.max(i, 2)\nend\n", "")
  expect_codes(head .. "for i = 1, #u do\n  u[i] = math.max(i + 1, #u * 2, -i)\nend\n", "")
  -- a name typed as a number is as plain as the index, while a call of a function of the program runs its code, which may
  -- shorten an array that has another name
  expect_codes(head .. "for i = 1, #u do\n  u[i] = math.max(i, k)\nend\n", "")
  expect_codes(head .. "for i = 1, #u do\n  u[i] = math.max(i, pick())\nend\n", "")
  expect_codes(head .. "local w = u\nfor i = 1, #u do\n  u[i] = math.max(i, pick())\nend\n", "array_hole")
  expect_codes(head .. "local w = u\nfor i = 1, #u do\n  u[i] = pick()\nend\n", "array_hole")
  -- a function of `string` given strings runs no code of the program either
  expect_codes(head .. "for i = 1, #u do\n  u[i] = #string.upper(\"a\")\nend\n", "")
end

local function test_a_statement_that_only_computes_a_value_is_refused()
  local head = "local s = \"a\"\nlocal n = 2.5\nlocal xs: mut {string} = { s }\n"
  for _, call in ipairs({ "s:upper()", "s:gsub(\"a\", \"b\")", "string.format(\"%s\", s)", "math.max(n, 1.0)", "tostring(n)",
      "table.concat(xs)", "ipairs(xs)", "type(xs)" }) do
    expect_codes(head .. call .. "\nprint(n)\n", "value_unused")
  end
  -- one that raises, prints or writes a table does something, and a value dropped on purpose passes
  -- as does one given what a call that does something answers
  head = head .. "local function step(): integer\n  return 1\nend\n"
  for _, call in ipairs({ "assert(n > 1)", "print(s)", "table.insert(xs, s)", "table.sort(xs)", "table.remove(xs)", "local _ = s:upper()", "tostring(table.remove(xs))",
      "math.max(step(), 1)", "table.remove(xs)!:upper()", "type(step())",
      "type(xs[1]!)" }) do
    expect_codes(head .. call .. "\nprint(n)\n", "")
  end
  -- one that may run code of the program: `__tostring` of a class, a function given to `gsub`
  expect_codes("local class C\n  function __tostring(self): string\n    return \"c\"\n  end\nend\nlocal c: C = {}\ntostring(c)\n" ..
      "print(c)\n", "")
  expect_codes(head .. "s:gsub(\"a\", function(m: string): string\n  print(m)\n  return m\nend)\nprint(n)\n", "")
end

local function test_no_metamethod_runs_in_the_body_of_a_fill_loop_while_three_refusals_stand()
  -- the loop rule reads no code but calls, iterators and `__close`: relax one of these and it must be revisited
  local declared = Programs.run("local class C\n  function __add(self)\n  end\nend\n")
  local first = declared.lowered.errors[1]
  assert(first ~= nil and first.code == "class_metamethod")
  expect_codes("local t = setmetatable({}, {})\n", "setmetatable_call")
  local got = codes_of("local record R\n  n: integer\nend\nlocal r: R = { n = 1 }\nlocal x = r + r\n")
  assert(got == "operand_type operand_type", got)
  -- a closure made in the loop is refused because a function body has no loop around it, not for what the body does
  expect_codes("local saved: function() = function() end\nlocal u: mut {integer} = { 1, 2, 3 }\nfor i = 1, #u do\n" ..
      "  saved = function() u[i] = 1 end\nend\n", "array_hole")
end

local LOOPED <const> = "local record Holder\n  items: {integer}\nend\n" ..
  "local function other(v: {integer}): integer\n  return #v\nend\n" ..
  "local xs: mut {integer} = { 1, 2, 3 }\nlocal ys: mut {integer} = { 4 }\nlocal h: Holder = { items = xs }\n" ..
  "local fns: mut {function(): integer} = {}\nlocal total = 0\n"

local function counted(loop: string): string
  return codes_of(LOOPED .. loop)
end

--- A range at the ends of the integers is told of by no finding, for the arithmetic on it does not fit.
local function test_a_range_of_a_huge_bound_is_not_compared_with_a_string()
  expect_codes("local s = \"abc\"\nprint(s:sub(-0x8000000000000000) == \"x\")\n", "")
  expect_codes("local s = \"abc\"\nprint(s:sub(9223372036854775807, 9223372036854775807) == \"xy\")\n", "")
end

local function test_the_hint_of_an_index_read_names_the_loop_and_the_checked_read_and_steers_from_a_default()
  local function fix_of(source: string, code: string): string
    local r = Programs.run(source)
    local e = r.errors[1]
    assert(e ~= nil and e.code == code, source)
    return e.fix
  end
  local named = fix_of("local xs: {integer} = {}\nlocal i: integer = 2\nlocal n: integer = xs[i]\n", "index_may_be_nil")
  for _, part in ipairs({ "for i = 1, #xs do", "if i >= 1 and i <= #xs then", "Array.at(xs, i)", "xs[i]!", "ipairs(xs)",
      "or <default>", "a wrong value", "before the read or after it, calls a function that may run code of the program",
      "compares values of a class", "over other than `ipairs` or `pairs`" }) do
    assert(has(named, part), part .. " is not in " .. named)
  end
  -- in a loop over the length that its body stopped from counting the keys, the hint names what stopped it, and where
  local looped = fix_of("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal n = 0\n" ..
      "for i = 1, #xs do\n  n = n + other()\n  n = n + xs[i]\nend\n", "nil_not_allowed")
  for _, part in ipairs({ "ipairs(xs)", "xs[i]!", "`other()` (line 7) may", "calls a function that may run code" }) do
    assert(has(looped, part), part .. " is not in " .. looped)
  end
  assert(not has(looped, "count the keys"), looped)
  local assigned = fix_of("local xs: mut {integer} = {}\nlocal n = 0\nfor i = 1, #xs do\n  xs[#xs] = nil\n" ..
      "  n = xs[i]\nend\n", "index_may_be_nil")
  assert(has(assigned, "(line 4) may") and has(assigned, "writes a nil"), assigned)
  -- the earliest such code in the source, and the loop of the read's own index in a nest
  local earliest = fix_of("local function other(): integer\n  return 1\nend local function made(): mut {integer} return {} end\nlocal xs: mut {integer} = made()\nlocal n = 0\n" ..
      "for i = 1, #xs do\n  n = n + other()\n  xs[#xs] = nil\n  n = n + xs[i]\nend\n", "nil_not_allowed")
  assert(has(earliest, "`other()` (line 7) may"), earliest)
  local nested = fix_of("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal ys: {integer} = made()\n" ..
      "local n = 0\nfor i = 1, #xs do\n  for j = 1, #ys do\n    n = n + other()\n    n = n + ys[j]\n  end\nend\n",
    "nil_not_allowed")
  assert(has(nested, "the loop over `#ys`") and has(nested, "`other()` (line 9) may"), nested)
  -- in a range test that its block stopped from proving the keys, the hint names what stopped it, and where
  local ranged = fix_of("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal i = 2\nlocal n = 0\n" ..
      "if i >= 1 and i <= #xs then\n  n = n + other()\n  n = n + xs[i]\nend\n", "nil_not_allowed")
  for _, part in ipairs({ "ipairs(xs)", "xs[i]!", "the range test of `i` against `#xs`", "its condition or its block",
      "`other()` (line 8) may", "out of the `if`" }) do
    assert(has(ranged, part), part .. " is not in " .. ranged)
  end
  assert(not has(ranged, "count the keys"), ranged)
  -- a write in the block, and a call in the condition after the bounds
  local written = fix_of("local xs: mut {integer} = {}\nlocal i = 2\nlocal n = 0\nif i >= 1 and i <= #xs then\n" ..
      "  xs[#xs] = nil\n  n = xs[i]\nend\n", "index_may_be_nil")
  assert(has(written, "the range test of `i`") and has(written, "(line 5) may") and has(written, "writes a nil"), written)
  local in_condition = fix_of("local function other(): boolean\n  return true\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal i = 2\n" ..
      "local n = 0\nif 1 <= i and i <= #xs and other() then\n  n = n + xs[i]\nend\n", "nil_not_allowed")
  assert(has(in_condition, "`other()` (line 7) may"), in_condition)
  -- an `elseif` arm, and a range test nested in another, name their own culprit
  local in_elseif = fix_of("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal i = 2\n" ..
      "local n = 0\nif i > 5 then\n  n = 1\nelseif i >= 1 and i <= #xs then\n  n = other() + xs[i]\nend\n", "nil_not_allowed")
  assert(has(in_elseif, "the range test of `i`") and has(in_elseif, "`other()` (line 10) may"), in_elseif)
  local nest = Programs.run("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\n" ..
      "local ys: {integer} = made()\nlocal i, j = 2, 3\nlocal n = 0\nif i >= 1 and i <= #xs then\n  n = xs[i]\n" ..
      "  if j >= 1 and j <= #ys then\n    n = other() + ys[j]\n  end\nend\n")
  local outer, inner = assert(nest.errors[1]), assert(nest.errors[2])
  assert(has(outer.fix, "against `#xs`") and has(outer.fix, "`other()` (line 11) may"), outer.fix)
  assert(has(inner.fix, "against `#ys`") and has(inner.fix, "`other()` (line 11) may"), inner.fix)
  -- a read in a function made in the block, or after the `if`, is under no range test
  local closure = fix_of("local function other(): integer\n  return 1\nend local function made(): {integer} return {} end\nlocal xs: {integer} = made()\nlocal i = 2\n" ..
      "if i >= 1 and i <= #xs then\n  local _ = other()\n  local f = function(): integer return xs[i] end\n  print(f())\nend\n",
    "index_may_be_nil")
  assert(not has(closure, "the range test") and has(closure, "count the keys"), closure)
  -- a call given an array of the loop's own, past one that cannot reach it
  local own = fix_of("local function other(): integer\n  return 1\nend\nlocal xs: mut {integer} = {}\nlocal n = 0\n" ..
      "for i = 1, #xs do\n  n = n + other()\n  table.remove(xs)\n  n = n + xs[i]\nend\n", "nil_not_allowed")
  assert(has(own, "`table.remove(xs)` (line 8) may") and not has(own, "other()"), own)
  -- the loop is offered only for a local array read at a name
  local literal = fix_of("local xs: {integer} = {}\nlocal n: integer = xs[2]\n", "index_may_be_nil")
  assert(has(literal, "Array.at(xs, 2)") and has(literal, "xs[2]!") and not has(literal, "for 2 = 1"), literal)
  local path = fix_of("local record R\n  items: {integer}\nend\nlocal r: R = { items = {} }\nlocal i: integer = 1\n" ..
      "local n: integer = r.items[i]\n", "index_may_be_nil")
  assert(has(path, "Array.at(r.items, i)") and not has(path, "count the keys") and not has(path, "test the index"), path)
  -- an operand gets the same pointer
  local operand = fix_of("local xs: {integer} = {}\nlocal i: integer = 2\nlocal n = xs[i] + 1\n", "nil_not_allowed")
  assert(has(operand, "Array.at(xs, i)") and has(operand, "or <default>"), operand)
end

--- A call may run any code where nothing but the function's own can name the array: no such code can shorten it.
local function test_a_read_of_an_array_no_other_code_can_name_is_not_optional_past_a_call()
  local head = "local record Holder\n  items: {integer}\nend\nlocal class C\n  n: integer\n  function __lt(self, o: C): boolean\n" ..
    "    return self.n < o.n\n  end\n  function __close(self)\n  end\nend\n" ..
    "local kept: mut {Holder} = {}\nlocal function other(v?: {integer}): integer\n  return 1\nend\n" ..
    "local function walk(): (function(): integer?)\n  return function(): integer? return nil end\nend\n" ..
    "local xs: mut {integer} = { 1, 2 }\nlocal ys: mut {integer} = {}\nlocal a: C = { n = 1 }\nlocal total = 0\n"
  local function own(program: string): string
    return codes_of(head .. program)
  end
  local function is_element(program: string)
    local got = own(program)
    assert(got == "", got .. " in\n" .. program)
  end
  local function stays(program: string)
    local got = own(program)
    assert(got == "index_may_be_nil", got .. " in\n" .. program)
  end
  is_element("for i = 1, #xs do\n  total = xs[i]\n  other()\n  total = xs[i]\nend\n")
  is_element("for i = 2, #xs do\n  other(ys)\n  total = xs[i - 1]\nend\n")
  is_element("for i = 1, math.min(#xs, other()) do\n  total = xs[i]\nend\n")
  is_element("for i = 1, #xs do\n  for y in walk() do\n    total = y\n  end\n  total = xs[i]\nend\n")
  is_element("for i = 1, #xs do\n  if a < a then total = 0 end\n  total = xs[i]\nend\n")
  is_element("for i = 1, #xs do\n  local c <close> = a\n  total = xs[i]\nend\n")
  is_element("local i = 2\nif i >= 1 and i <= #xs and other() == 1 then\n  other()\n  total = xs[i]\nend\n")
  -- one let out after the loop is not yet out in it
  is_element("for i = 1, #xs do\n  other()\n  total = xs[i]\nend\nkept[1] = { items = xs }\n")
  -- the call is given the array, or the array was let out before it: before the loop, in it or in a loop around it
  stays("for i = 1, #xs do\n  other(xs)\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  table.remove(xs)\n  total = xs[i]\nend\n")
  stays("kept[1] = { items = xs }\nfor i = 1, #xs do\n  other()\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  other()\n  total = xs[i]\n  kept[1] = { items = xs }\nend\n")
  stays("for _ = 1, 2 do\n  for i = 1, #xs do\n    other()\n    total = xs[i]\n  end\n  kept[1] = { items = xs }\nend\n")
  -- a function reads the array, or assigns the index of a range test
  stays("local function drop()\n  table.remove(xs)\nend\nfor i = 1, #xs do\n  drop()\n  total = xs[i]\nend\n")
  stays("local i = 2\nlocal function move()\n  i = 9\nend\nif i >= 1 and i <= #xs then\n  move()\n  total = xs[i]\nend\n")
  -- the function reads the index from the code around, which assigns it while a coroutine waits in the block
  stays("local i = 1\nlocal function f()\n  local zs: mut {integer} = { 1, 2 }\n  if i >= 1 and i <= #zs then\n" ..
      "    coroutine.yield()\n    total = zs[i]\n  end\nend\nf()\ni = 9\n")
  local written = own("local i = 1\nlocal function f()\n  local zs: mut {integer} = { 1, 2 }\n  if i >= 1 and i <= #zs then\n" ..
      "    coroutine.yield()\n    zs[i] = 5\n  end\nend\nf()\ni = 9\n")
  assert(written == "array_hole", written)
  is_element("local function f()\n  local zs: mut {integer} = { 1, 2 }\n  local i = 1\n  if i >= 1 and i <= #zs then\n" ..
      "    other()\n    total = zs[i]\n  end\n  i = 9\nend\nf()\n")
  -- what shortens one array of two leaves the range of the other
  is_element("local i = 1\nif i >= 1 and i <= #xs and i <= #ys then\n  other()\n  table.remove(ys)\n  total = xs[i]\nend\n")
  is_element("local class P\n  function __tostring(self): string\n    return \"p\"\n  end\nend\nlocal p: P = {}\nlocal i = 1\n" ..
      "kept[1] = { items = ys }\nif i >= 1 and i <= #xs and i <= #ys then\n  print(p)\n  total = xs[i]\nend\n")
  -- one array of two in a condition may be named by other code
  stays("local i = 1\nkept[1] = { items = ys }\nif i >= 1 and i <= #xs and i <= #ys then\n  other()\n  total = ys[i]\nend\n")
  -- the body itself still ends the proof
  stays("for i = 1, #xs do\n  other()\n  xs[#xs] = nil\n  total = xs[i]\nend\n")
end

local function test_a_read_at_the_index_of_a_loop_over_the_length_of_the_array_is_not_optional()
  -- what the hint of an index read names: a call of a function of the program or a comparison of two locals, before
  -- the read or after it, keeps it optional, in a loop and in a test of the index alike
  assert(counted("for i = 1, #xs do\n  total = total + xs[i]\n  other(ys)\nend\n") ~= "")
  assert(counted("local class C\n  n: integer\n  function __lt(self, o: C): boolean\n    return self.n < o.n\n  end\nend\n" ..
      "local a: C = { n = 1 }\nlocal b: C = { n = 2 }\nfor i = 1, #xs do\n  total = xs[i]\n  if a < b then total = 0 end\nend\n") ~= "")
  assert(counted("local i = 2\nif i >= 1 and i <= #xs then\n  total = xs[i]\n  local _ = tostring(h)\nend\n") ~= "")
  local kept = counted("for i = 1, #xs do\n  total = total + xs[i]\n  if xs[i] > 0 then total = 0 end\nend\n")
  assert(kept == "", kept)
  assert(counted("for i = 1, #xs do\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 2, #xs do\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs, 1 do\n  total = total + xs[i]\nend\n") == "")
  -- an element is overwritten in place, and a nested loop keeps the outer index
  assert(counted("for i = 1, #xs do\n  xs[i] = xs[i] * 2\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  for j = 1, #xs do\n    total = total + xs[i] * xs[j]\n  end\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  for j = 1, #ys do\n    total = total + xs[i]\n  end\nend\n") == "")
  -- a view parameter, whose elements are views, and a record element
  expect_codes("local function sum(v: {integer}): integer\n  local s = 0\n  for i = 1, #v do\n    s = s + v[i]\n  end\n" ..
      "  return s\nend\n", "")
  expect_codes("local record R\n  name: string\nend\nlocal function size(v: {R}): integer\n  local n = 0\n" ..
      "  for i = 1, #v do\n    n = n + #v[i].name\n  end\n  return n\nend\n", "")
  -- an upvalue is a local the loop's function reads
  assert(counted("local function sum(): integer\n  local s = 0\n  for i = 1, #xs do\n    s = s + xs[i]\n  end\n  return s\nend\n" ..
      "total = sum()\n") == "")
  -- a call that runs no code of the program, by what it is given: `print` and `tostring` of plain values, `string.*`,
  -- and a method of a string, also of the element read
  assert(counted("for i = 1, #xs do\n  print(i)\n  total = xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  for j = 1, #ys do\n    print(j, ys[j])\n  end\n  total = xs[i]\nend\n") == "")
  -- a proof inside another's quiet run is taken on trust there and tested after, so the cost of nested proofs is linear in
  -- their depth: 20 levels check in well under a second, and took minutes when each level ran its own quiet run
  local deep = "local function f(): integer\n  local s = 0\n"
  for k = 1, 20 do
    deep = deep .. "for i" .. tostring(k) .. " = 1, #xs do\nprint(i" .. tostring(k) .. ")\n"
  end
  deep = deep .. "s = s + xs[i1] + xs[i20]\n" .. string.rep("end\n", 20) .. "  return s\nend\ntotal = f()\n"
  assert(counted(deep) == "")
  assert(counted("for i = 1, #xs do\n  print(tostring(i) .. \": \" .. tostring(xs[i]))\n  total = xs[i]\nend\n") == "")
  do
    local got = counted("for i = 1, #xs do\n  local u = (\"a\"):upper()\n  total = xs[i] + #string.sub(u, 1, i)\nend\n")
    assert(got == "", got)
  end
  -- a loop over `ipairs` or `pairs` of an array or a map, whatever it holds, an append with `table.insert`, and a
  -- comparison of two numbers run no code of the program ([`Tests.table_walker`], [`Operators.runs`])
  assert(counted("for i = 1, #xs do\n  for _, y in ipairs(ys) do\n    total = total + y\n  end\n  total = total + xs[i]\nend\n") == "")
  assert(counted("local m: {string: integer} = {}\nfor i = 1, #xs do\n  for k, v in pairs(m) do\n    total = total + v + #k\n" ..
      "  end\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  local n = 0\n  for _, f in ipairs(fns) do\n    n = n + 1\n  end\n  total = xs[i] + n\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  table.insert(ys, xs[i])\n  total = xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  table.insert(xs, 1, 0)\n  total = xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs do\n  local v: integer = xs[i]\n  if v > total then total = v end\nend\n") == "")
  expect_codes("local function longest(lines: {string}): string\n  local best = \"\"\n  for i = 1, #lines do\n" ..
      "    if lines[i] > best then best = lines[i] end\n  end\n  return best\nend\n", "")
  expect_codes("local function head(lines: {string}): integer\n  local n = 0\n  for i = 1, #lines do\n" ..
      "    if lines[i]:sub(1, 3) == \"---\" then\n      n = i\n    else\n      break\n    end\n  end\n" ..
      "  for j = 1, math.min(n + 2, #lines) do\n    print(tostring(j) .. \": \" .. lines[j])\n  end\n  return n\nend\n", "")
end

--- `math.min` returns the least of its arguments, so a limit of `math.min(n, #t)` is at most `#t`.
local function test_a_read_at_the_index_of_a_loop_to_the_least_of_a_number_and_the_length_is_not_optional()
  assert(counted("for i = 1, math.min(2, #xs) do\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 1, math.min(#xs, total, 5) do\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 1, math.min(h.items[1] or 0, #xs) do\n  total = total + xs[i]\nend\n") == "")
  assert(counted("for i = 2, math.min(total, #xs - 1) do\n  total = xs[i - 1] + xs[i + 1]\nend\n") == "")
  assert(counted("for i = 1, math.min(3, #xs) do\n  xs[i] = 0\nend\n") == "")
  assert(counted("for i = 1, math.min(#xs, 2.5) do\n  total = total + xs[i]\nend\n") == "")
end

--- A `math.min` holds its limit at the length only where nothing else it reads can change the array first.
local function test_a_read_at_the_index_of_a_loop_to_the_least_of_values_stays_optional_where_another_runs_code()
  local function stays(loop: string)
    local got = counted(loop)
    assert(got == "index_may_be_nil", got .. " in\n" .. loop)
  end
  stays("for i = 1, math.min(#xs, other(xs)) do\n  total = xs[i]\nend\n")
  stays("for i = 1, math.min(5, #ys) do\n  total = xs[i]\nend\n")
  stays("for i = 1, math.max(2, #xs) do\n  total = xs[i]\nend\n")
  stays("for i = 1, math.min(2, #xs) - 1 do\n  total = xs[i + 1]\nend\n")
  stays("for i = 1, math.min(2, #xs) do\n  table.remove(xs)\n  total = xs[i]\nend\n")
  -- what proves less, kept so that a change is deliberate: a nested `math.min`, a call before the length
  stays("for i = 1, math.min(math.min(#xs, 2), 3) do\n  total = xs[i]\nend\n")
  stays("for i = 1, math.min(other(xs), #xs) do\n  total = xs[i]\nend\n")
end

local function test_a_read_at_the_index_of_a_counted_loop_stays_optional_where_the_loop_is_not_the_proof()
  -- `also` is the other code the program has, which does not change the verdict on the read
  local function stays(loop: string, also?: string)
    local got = counted(loop)
    local want = if also == nil then "index_may_be_nil" else also .. " index_may_be_nil" end
    assert(got == want, got .. " in\n" .. loop)
  end
  -- the loop does not count the keys of the array read
  stays("for i = 0, #xs do\n  total = xs[i]\nend\n")
  stays("for i = 1, #ys do\n  total = xs[i]\nend\n")
  stays("for i = 1, 3 do\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  total = xs[i + 1]\nend\n")
  stays("for i = 2, #xs do\n  total = xs[i + 9223372036854775807]\nend\n")
  stays("for i = 1, #xs do\n  total = xs[#xs]\nend\n")
  stays("for i = 1, #xs do\n  for j = 1, #ys do\n    total = xs[j]\n  end\nend\n")
  stays("for i = 1, #h.items do\n  total = h.items[i]\nend\n")
  -- the body may shorten the array, or lose it
  stays("for i = 1, #xs do\n  table.remove(xs)\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  local n = other(xs)\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  local f = print\n  f(i)\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  print(h)\n  total = xs[i]\nend\n")
  -- an element whose `__tostring` may run code of the program, given to `print`; and a nested loop's call
  expect_codes("local class C\n  function __tostring(self): string\n    return \"c\"\n  end\nend\n" ..
      "local cs: mut {C} = { {} }\nlocal function first(): C\n  local got: C = {}\n  for i = 1, #cs do\n" ..
      "    print(cs[i])\n    got = cs[i]\n  end\n  return got\nend\n", "index_may_be_nil")
  stays("for i = 1, #xs do\n  for j = 1, #ys do\n    print(j, other(ys))\n  end\n  total = xs[i]\nend\n")
  -- a loop over another iterator, a call of a function the loop over `ipairs` reaches, and a walker of what may be no
  -- table of the library's
  stays("for i = 1, #xs do\n  for w in (\"a b\"):gmatch(\"%a\") do\n    total = total + #w\n  end\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  for _, f in ipairs(fns) do\n    total = total + f()\n  end\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  for _, y in ipairs(ys) do\n    total = other(ys)\n  end\n  total = xs[i]\nend\n")
  stays("local function walk(t: {integer}): (function(): integer?)\n  return function(): integer? return nil end\nend\n" ..
      "for i = 1, #xs do\n  for y in walk(ys) do\n    total = y\n  end\n  total = xs[i]\nend\n")
  -- a comparison of a type parameter that may be a class's, and `pairs` of what may be no table of the library's (a
  -- local named `ipairs` is refused as `shadows` before the check)
  expect_codes("local function top<T is Ordered>(v: {T}, best: T): T\n  for i = 1, #v do\n" ..
      "    if best < best then best = v[i] end\n  end\n  return best\nend\n", "index_may_be_nil")
  stays("local a: any = {}\nfor i = 1, #xs do\n  for _, _ in pairs(a) do\n  end\n  total = xs[i]\nend\n", "literal_needs_type any_use")
  stays("for i = 1, #xs do\n  xs = {}\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  xs[#xs] = nil\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs do\n  xs[i + 1] = 1\n  total = xs[i]\nend\n", "array_hole")
  stays("for i = 1, #xs do\n  ys[#ys] = nil\n  total = xs[i]\nend\n")
  -- (an assignment to `i` is refused before the check, as `const_assigned`)
  -- a function made in the loop may run when the array is shorter
  stays("for i = 1, #xs do\n  fns[#fns + 1] = function(): integer\n    return xs[i]\n  end\nend\n")
end

local function test_a_read_beside_the_index_of_a_counted_loop_is_not_optional_where_the_bounds_of_the_loop_hold_it()
  -- a stencil: the loop stops short of the length by as much as the read reaches ahead, and starts as far in as it reaches back
  assert(counted("for i = 2, #xs - 1 do\n  total = xs[i - 1] + xs[i] + xs[i + 1]\nend\n") == "")
  assert(counted("for i = 1, #xs - 1 do\n  total = xs[i]\nend\n") == "")
  assert(counted("for i = 1, #xs - 1 do\n  total = xs[i + 1] - xs[i]\nend\n") == "")
  assert(counted("for i = 2, #xs do\n  total = xs[i] - xs[i - 1]\nend\n") == "")
  assert(counted("for i = 3, #xs - 2, 1 do\n  total = xs[i - 2] + xs[(i + 2)]\nend\n") == "")
  assert(counted("for i = 1, #xs - 0 do\n  total = xs[i]\nend\n") == "")
  -- a loop that stops further short than the read reaches
  assert(counted("for i = 1, #xs - 3 do\n  total = xs[i + 2]\nend\n") == "")
  -- the element is the type declared, with no test
  assert(counted("for i = 2, #xs do\n  local before: integer = xs[i - 1]\n  total = before\nend\n") == "")
  expect_codes("local function smooth(v: {number}): number\n  local s = 0.0\n  for i = 2, #v - 1 do\n" ..
      "    s = s + (v[i - 1] + v[i] + v[i + 1]) / 3\n  end\n  return s\nend\n", "")
end

local function test_a_loop_that_counts_down_or_by_more_than_one_holds_the_keys_between_its_bounds()
  for _, loop in ipairs({ "for i = #xs, 1, -1 do\n  total = xs[i]", "for i = #xs, 2, -1 do\n  total = xs[i] + xs[i - 1]",
      "for i = #xs - 1, 1, -2 do\n  total = xs[i] + xs[i + 1]", "for i = math.min(total, #xs), 1, -1 do\n  total = xs[i]",
      "for i = #xs, 1, -1 do\n  xs[i] = 0", "for i = 1, #xs - 1, 2 do\n  total = xs[i] + xs[i + 1]",
      "for i = 2, #xs, 3 do\n  total = xs[i - 1]" }) do
    local got = counted(loop .. "\nend\n")
    assert(got == "", got .. " in\n" .. loop)
  end
  for _, loop in ipairs({ "for i = #xs, 0, -1 do\n  total = xs[i]", "for i = #xs, 1, -1 do\n  total = xs[i - 1]",
      "for i = #xs, 1, -1 do\n  total = xs[i + 1]", "for i = #xs + 1, 1, -1 do\n  total = xs[i]",
      "for i = #ys, 1, -1 do\n  total = xs[i]",
      -- it counts up from the length, or by a step of no known sign
      "for i = #xs, 9, 1 do\n  total = xs[i]",
      "for i = 1, #xs, total do\n  total = xs[i]", "for i = #xs, 1, -total do\n  total = xs[i]",
      -- the body shortens the array, whose later passes are at lower keys all the same
      "for i = #xs, 1, -1 do\n  table.remove(xs)\n  total = xs[i]", "for i = #xs, 1, -1 do\n  xs[#xs] = nil\n  total = xs[i]" }) do
    local got = counted(loop .. "\nend\n")
    assert(got == "index_may_be_nil", got .. " in\n" .. loop)
  end
end

local function test_a_numeric_loop_that_never_counts_is_refused()
  for _, loop in ipairs({ "1, 0", "1.5, 1", "-1, -2", "1, 3, -1", "-3, -1, -2", "0, 5, -0.5", "1, 2, 0", "1, 2, 0.0", "1, 2, -0",
      "#xs, 1", "#xs, 0", "(#xs), 1, 1", "1, #xs, -1" }) do
    Programs.refused("local xs = { 1, 2 }\nfor i = " .. loop .. " do print(i, #xs) end\n", "loop_never_counts")
  end
  -- One pass is a pass, and what is not written out is not judged.
  for _, loop in ipairs({ "1, 1", "1, 3", "3, 1, -1", "3, 1, -2", "#xs, 1, -1", "#xs, 10", "#xs + 1, 3", "1, #xs", "0, #xs - 1", "1, n",
      "n, 1", "3, 1, n", "#xs, n", "0, #xs, -1", "3, #xs, -1", "10, #xs, -1", "#xs, 2" }) do
    Programs.accepted("local xs = { 1, 2 }\nlocal n = tonumber(\"3\") or 0\nfor i = " .. loop .. " do print(i, #xs, n) end\n")
  end
end

local function test_a_read_beside_the_index_of_a_counted_loop_stays_optional_where_the_bounds_do_not_hold_it()
  local function stays(loop: string, also?: string)
    local got = counted("local k: integer = 1\n" .. loop)
    local want = if also == nil then "index_may_be_nil" else also .. " index_may_be_nil" end
    assert(got == want, got .. " in\n" .. loop)
  end
  -- the read reaches before the first key
  stays("for i = 1, #xs do\n  total = xs[i - 1]\nend\n")
  stays("for i = 2, #xs do\n  total = xs[i - 2]\nend\n")
  stays("for i = 2, #xs - 1 do\n  total = xs[i - 2]\nend\n")
  -- or past the length
  stays("for i = 1, #xs do\n  total = xs[i + 1]\nend\n")
  stays("for i = 1, #xs - 1 do\n  total = xs[i + 2]\nend\n")
  stays("for i = 1, #xs + 1 do\n  total = xs[i - 1]\nend\n")
  stays("for i = 1, #xs - -1 do\n  total = xs[i]\nend\n")
  -- a start, a limit or an offset that is no literal, and an offset that is no integer
  stays("for i = k, #xs do\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs - k do\n  total = xs[i]\nend\n")
  stays("for i = 1, #xs - 1 do\n  total = xs[i + k]\nend\n")
  stays("for i = 2, #xs do\n  total = xs[i - k]\nend\n")
  assert(counted("for i = 1, #xs - 1 do\n  total = xs[i + 1.0]\nend\n") == "index_may_be_nil float_key")
  stays("for i = 1, #xs - 1 do\n  total = xs[i * 1]\nend\n")
  -- a loop from 0
  stays("for i = 0, #xs do\n  total = xs[i]\nend\n")
  stays("for i = 0, #xs - 1 do\n  total = xs[i + 1]\nend\n")
  -- another array than the one the loop counts, and a field
  stays("for i = 2, #xs - 1 do\n  total = ys[i + 1]\nend\n")
  stays("for i = 2, #ys - 1 do\n  total = xs[i - 1]\nend\n")
  stays("for i = 2, #h.items - 1 do\n  total = h.items[i - 1]\nend\n")
  -- the index of another loop
  stays("for i = 2, #xs - 1 do\n  for j = 1, #ys do\n    total = xs[j + 1]\n  end\nend\n")
  -- the body may shorten the array, or lose it, or write it beside the index
  stays("for i = 2, #xs - 1 do\n  table.remove(xs)\n  total = xs[i + 1]\nend\n")
  stays("for i = 2, #xs - 1 do\n  xs[#xs] = nil\n  total = xs[i + 1]\nend\n")
  stays("for i = 2, #xs - 1 do\n  ys[#ys] = nil\n  total = xs[i - 1]\nend\n")
  stays("for i = 2, #xs - 1 do\n  local n = other(xs)\n  total = xs[i - 1]\nend\n")
  stays("for i = 2, #xs - 1 do\n  print(h)\n  total = xs[i + 1]\nend\n")
  stays("for i = 2, #xs - 1 do\n  xs = {}\n  total = xs[i + 1]\nend\n")
  stays("for i = 1, #xs - 1 do\n  xs[i + 1] = 1\n  total = xs[i]\nend\n", "array_hole")
  -- a function made in the loop may run when the array is shorter
  stays("for i = 2, #xs - 1 do\n  fns[#fns + 1] = function(): integer\n    return xs[i + 1]\n  end\nend\n")
  -- an array of a type variable may hold nil between its keys
  expect_codes("local function last<T>(d: T, v: {T}): T\n  for i = 2, #v do\n    d = v[i - 1]\n  end\n  return d\nend\n", "index_may_be_nil")
end

local function test_a_read_inside_a_range_test_of_its_index_is_not_optional_while_nothing_moves_the_index_or_the_length()
  local head = "local xs: mut {integer} = { 1, 2, 3 }\nlocal ys: mut {integer} = { 4 }\nlocal c = true\n" ..
    "local fns: mut {function(): integer} = {}\n" ..
    "local record Holder\n  items: {integer}\nend\nlocal h: Holder = { items = xs }\n" ..
    "local function shrink(): integer\n  table.remove(xs)\n  return 1\nend\n"
  local function guarded(cond: string, body: string): string
    return codes_of(head .. "local function at(i: integer): integer\n  if " .. cond .. " then\n" .. body .. "\n  end\n" ..
        "  return 0\nend\n")
  end
  -- accepted: both bounds, either side of each comparison, in either order, among other operands of a chain of `and`
  assert(guarded("i >= 1 and i <= #xs", "    return xs[i]") == "")
  assert(guarded("1 <= i and #xs >= i", "    return xs[i]") == "")
  assert(guarded("i > 0 and i < #xs", "    return xs[i]") == "")
  assert(guarded("c and (i >= 1) and (i <= #xs) and #ys > 0", "    return xs[i]") == "")
  -- an operand, a declared local, a write at the index, a loop in the block and a call of `math` on the index
  assert(guarded("i >= 1 and i <= #xs", "    local a: integer = xs[i]\n    xs[i] = a + 1\n    return xs[i] * 2 + math.max(i, 2)") == "")
  assert(guarded("i >= 1 and i <= #xs", "    local s = 0\n    while s < 9 do\n      s = s + xs[i]\n    end\n    return s") == "")
  -- the guard of an `elseif` arm holds in its block, and a view parameter is read as a local is
  expect_codes(head .. "local function at(i: integer): integer\n  if c then\n    return 1\n  elseif i >= 1 and i <= #xs then\n" ..
      "    return xs[i]\n  end\n  return 0\nend\n", "")
  expect_codes("local function at(v: {string}, i: integer): string\n  if i >= 1 and i <= #v then\n    return v[i]\n  end\n" ..
      "  return \"\"\nend\n", "")
  -- a function made in the block leaves the block's own read standing
  assert(guarded("i >= 1 and i <= #xs", "    fns[#fns + 1] = function(): integer\n      return 0\n    end\n    return xs[i]") == "")
  -- a call that runs no code of the program, by what it is given: `print` and `tostring` of plain values, `string.*`,
  -- and a method of a string, also on the element read
  assert(guarded("i >= 1 and i <= #xs", "    print(i, \"at \" .. tostring(xs[i]))\n    return xs[i]") == "")
  do
    local got = guarded("i >= 1 and i <= #xs", "    local s = string.sub(\"xyz\", 1, i):upper()\n    return xs[i] + #s")
    assert(got == "", got)
  end
  expect_codes("local function at(v: {string}, i: integer): string\n  if i >= 1 and i <= #v then\n" ..
      "    print(v[i]:sub(1, 3))\n    return v[i]\n  end\n  return \"\"\nend\n", "")
  local function stays(cond: string, body: string, also?: string)
    local got = guarded(cond, body)
    local want = if also == nil then "index_may_be_nil" else also .. " index_may_be_nil" end
    assert(got == want, got .. " in\n" .. cond .. "\n" .. body)
  end
  -- refused: one bound alone, a bound that admits 0 or a key past the end, or a bound of another array or local
  stays("i >= 1", "    return xs[i]")
  stays("i <= #xs", "    return xs[i]")
  stays("i >= 0 and i <= #xs", "    return xs[i]")
  stays("i > -1 and i <= #xs", "    return xs[i]")
  stays("i >= 1 and i <= #xs + 1", "    return xs[i]")
  stays("i >= 1 and i - 1 <= #xs", "    return xs[i]")
  stays("i >= 1 and i <= #ys", "    return xs[i]")
  stays("i >= 1 and i <= #xs", "    local j = i\n    return xs[j]")
  stays("i >= 1 and i <= #h.items", "    return h.items[i]")
  -- a key beside the index is not the key tested
  stays("i >= 1 and i <= #xs", "    return xs[i + 1]")
  stays("i >= 1 and i <= #xs", "    return xs[i - 1]")
  -- an `or` does not hold both bounds, nor does a negation, nor the `else` of the test, nor the code after it
  stays("(i >= 1 and i <= #xs) or c", "    return xs[i]")
  stays("not (i < 1) and i <= #xs", "    return xs[i]")
  expect_codes(head .. "local function at(i: integer): integer\n  if i >= 1 and i <= #xs then\n    return 1\n  else\n" ..
      "    return xs[i]\n  end\nend\n", "index_may_be_nil")
  expect_codes(head .. "local function at(i: integer): integer\n  if i >= 1 and i <= #xs then\n    c = false\n  end\n" ..
      "  return xs[i]\nend\n", "index_may_be_nil")
  -- the block moves the index, shortens the array, writes it elsewhere, assigns it, or calls what may do any of that
  stays("i >= 1 and i <= #xs", "    i = i + 1\n    return xs[i]")
  assert(guarded("i >= 1 and i <= #xs", "    local a = xs[i]\n    i = 2\n    return a") == "nil_not_allowed")
  stays("i >= 1 and i <= #xs", "    table.remove(xs)\n    return xs[i]")
  assert(guarded("i >= 1 and i <= #xs", "    table.insert(xs, 1)\n    return xs[i]") == "")
  stays("i >= 1 and i <= #xs", "    xs[#xs] = nil\n    return xs[i]")
  stays("i >= 1 and i <= #xs", "    xs[i + 1] = 1\n    return xs[i]", "array_hole")
  stays("i >= 1 and i <= #xs", "    xs = {}\n    return xs[i]")
  stays("i >= 1 and i <= #xs", "    local n = shrink()\n    return xs[i]")
  -- a call that runs code of the program: a class value's `__tostring`, which `print` and `tostring` run
  expect_codes("local class C\n  function __tostring(self): string\n    return \"c\"\n  end\nend\n" ..
      "local xs: mut {integer} = { 1 }\nlocal c: C = {}\nlocal function at(i: integer): integer\n" ..
      "  if i >= 1 and i <= #xs then\n    print(c)\n    return xs[i]\n  end\n  return 0\nend\n", "index_may_be_nil")
  assert(guarded("i >= 1 and i <= #xs", "    return xs[i] + shrink()") == "nil_not_allowed")
  stays("i >= 1 and i <= #xs and shrink() > 0", "    return xs[i]")
  -- an alias may be shortened where the array is not named
  stays("i >= 1 and i <= #xs", "    local zs: mut {integer} = xs\n    zs[#zs] = nil\n    return xs[i]")
  -- a function made in the block may run when the array is shorter
  stays("i >= 1 and i <= #xs", "    fns[#fns + 1] = function(): integer\n      return xs[i]\n    end")
  -- a `number` index is no key of an array, whatever its bounds
  expect_codes(head .. "local function at(i: number): integer\n  if i >= 1 and i <= #xs then\n    return xs[i]\n  end\n" ..
      "  return 0\nend\n", "index_may_be_nil float_key")
  -- an array of a type variable may hold nil between its keys
  expect_codes("local function at<T>(v: {T}, i: integer, d: T): T\n  if i >= 1 and i <= #v then\n    return v[i]\n  end\n" ..
      "  return d\nend\n", "index_may_be_nil")
end

local function test_a_removal_of_the_last_element_is_held_to_a_mut_array_and_a_write_there_is_not_one()
  -- a view cannot be written
  assert(has(codes_of("local function f(xs: {integer})\n  xs[#xs] = nil\nend\n"), "view_written"))
  assert(has(codes_of("local function f(xs: {integer}?)\n  xs[#xs] = nil\nend\n"), "nil_not_allowed"))
  -- a value at the length is a write at 0 where the array is empty, and a nil of two targets is no removal
  expect_codes("local xs: mut {integer} = {}\nxs[#xs] = 1\n", "array_hole")
  expect_codes("local xs: mut {integer} = {}\nlocal ys: mut {integer} = {}\nxs[#xs], ys[#ys] = nil, nil\n", "array_hole array_hole nil_not_allowed nil_not_allowed")
  -- a swap of two elements puts each where the other is, and is held to the rule of a write at an index: the values of
  -- it are `T?`
  local swap = "local function f(xs: mut {integer}, i: integer, j: integer)\n"
  assert(has(codes_of(swap .. "  xs[i], xs[j] = xs[j], xs[i]\nend\n"), "array_hole"))
end

local function test_a_union_of_enums_and_strings_is_a_string_operand_of_concatenation()
  local head = "local enum A \"a\" end\nlocal enum B \"b\" end\nlocal enum C \"c\" end\n"
  expect_codes(head .. "local function f(u: A | B, s: string): string\n  return u .. s .. u\nend\n", "")
  expect_codes(head .. "local function f(u: A | B | string): string\n  return \"k=\" .. u\nend\n", "")
  expect_codes(head .. "local function f(u: A | B | C): string\n  return u .. \"\"\nend\n", "")
  expect_codes(head .. "local function f(u: A | B?): string\n  return u .. \"\"\nend\n", "nil_not_allowed")
  expect_codes(head .. "local function f(u: A | integer): string\n  return u .. \"\"\nend\n", "operand_type")
  expect_codes(head .. "local function f(u: A | {string}): string\n  return u .. \"\"\nend\n", "operand_type")
end

local function test_a_string_literal_on_the_left_of_an_equality_is_held_to_an_optional_enum()
  local head = "local enum Color \"red\" \"green\" end\nlocal function pick(): Color?\n  return nil\nend\nlocal c: Color? = pick()\n"
  expect_codes(head .. "local a = \"red\" == c\nlocal b = c == \"red\"\n", "")
  expect_codes(head .. "local a = \"blue\" == c\n", "enum_member")
  expect_codes(head .. "local b = c == \"blue\"\n", "enum_member")
end

local function test_a_default_string_for_an_optional_enum_joins_to_a_string()
  local head = "local enum Color \"red\" \"green\" end\nlocal function pick(): Color?\n  return nil\nend\nlocal c: Color? = pick()\n"
  local r = Programs.run(head .. "local s = c or \"x\"\nlocal d: Color = c or \"red\"\n")
  assert(#r.before == 0 and #r.errors == 0, Programs.codes(r))
  assert(Types.display(Programs.var(r, "s")) == "string")
  expect_codes(head .. "local d: Color = c or \"x\"\n", "enum_member")
end

local function test_a_key_that_is_invalid_names_no_second_error_on_a_record()
  local head = "local record R\n  a: integer\nend\nlocal r: R = { a = 1 }\n"
  expect_codes(head .. "local x = r[r.nam]\n", "field_unknown")
  expect_codes(head .. "r[r.nam] = 1\n", "field_unknown")
end

local function test_the_array_part_of_a_record_is_a_view_and_a_write_to_it_says_so()
  local head = "local record L is {integer}\n  name: string\nend\nlocal l: L = { 1, 2, name = \"a\" }\n"
  expect_codes(head .. "local x: integer? = l[1]\nlocal n: integer = #l\n", "")
  expect_codes(head .. "l[1] = 3\n", "view_written")
  expect_codes(head .. "l[#l + 1] = 3\n", "view_written")
  expect_codes(head .. "local k: string = \"name\"\nl[k] = \"b\"\n", "record_index")
end

local function test_a_write_to_a_view_that_may_leave_a_hole_reports_array_hole_beside_view_written()
  local head = "local buf: {integer} = {}\n"
  expect_codes(head .. "buf[3] = 1\n", "view_written array_hole")
  expect_codes(head .. "buf[#buf + 1] = 1\n", "view_written")
  expect_codes(head .. "buf[1] = 1\n", "view_written")
  -- a call that cannot reach a local view cannot shorten it
  local call = "local function f(): integer\n  return 1\nend\n" .. head
  expect_codes(call .. "buf[#buf + 1] = f()\n", "view_written")
  -- a call may shorten a view the statement can reach, as it may a `mut` array, so the append lands past the end
  local param = "local function f(): integer\n  return 1\nend\nlocal function put(buf: {integer})\n"
  expect_codes(param .. "  buf[#buf + 1] = f()\nend\n", "view_written array_hole")
  expect_codes(param .. "  buf[#buf + 1] = 1\nend\n", "view_written")
end

local function test_a_parenthesised_literal_and_an_if_expression_of_functions_pick_the_overload_they_fit()
  local head = "local b: boolean = true\nlocal function up(c: string): string\n  return c\nend\n"
  expect_codes(head .. "local r = (\"x\"):gsub(\"a\", (function(c: string): string return c end))\n", "")
  expect_codes(head .. "local r = (\"x\"):gsub(\"a\", if b then up else up end)\n", "")
  expect_codes(head .. "local r = (\"x\"):gsub(\"a\", if b then function(c: string): string return c end else up end)\n", "")
  expect_codes(head .. "local r = (\"x\"):gsub(\"a\", if b then \"y\" else \"z\" end)\n", "")
end

--- The problems of the variables of type `invalid` that nothing was reported for, in the cases from `first` to `last` and,
--- where `standing`, in the standing programs. Split in three tests so that none runs near the limit of a test.
local function silent_invalids(first: integer, last: integer, standing: boolean): {string}
  local problems: {string} = {}
  local function hold(label: string, source: string, modules?: {string: string})
    local r = Programs.run(source, modules)
    if #r.before > 0 or #r.errors > 0 then
      return
    end
    for _, v in ipairs(r.scoped.list) do
      local t = r.result.vars[v.id]
      if t ~= nil and t.tag == "invalid" then
        problems[#problems + 1] = label .. ": " .. v.name .. " is invalid and nothing is reported" -- checked: view_written
      end
    end
  end
  for i = first, math.min(last, #CASES) do
    -- every caller passes a `first` of at least 1, and the loop stops at `#CASES`
    local case = Array.at(CASES, i)
    hold("case " .. tostring(i) .. " " .. case.code, case.source, case.modules)
  end
  if standing then
    for name, source in pairs(STANDING) do
      hold(name, source, MODULES)
    end
  end
  return problems
end

local function test_every_variable_of_type_invalid_comes_with_an_error_in_the_first_cases()
  local problems = silent_invalids(1, #CASES // 2, false)
  assert(#problems == 0, table.concat(problems, "\n"))
end

local function test_every_variable_of_type_invalid_comes_with_an_error_in_the_last_cases()
  local problems = silent_invalids(#CASES // 2 + 1, #CASES, false)
  assert(#problems == 0, table.concat(problems, "\n"))
end

local function test_every_variable_of_type_invalid_comes_with_an_error_in_the_standing_programs()
  local problems = silent_invalids(1, 0, true)
  assert(#problems == 0, table.concat(problems, "\n"))
end

local function test_a_generic_for_closes_only_a_fourth_value_it_can_see_and_takes_three_expressions()
  local head = "local function it(): function(): integer\n  return function(): integer return 1 end\nend\nlocal f = it()\n"
  local step = "local type Step = function(): integer\n"
  local function four(last: string): string
    return step .. "local function four(): (Step, nil, nil, " .. last .. ")\n  return function(): integer return 1 end, nil, nil, " ..
      (if last == "nil" then "nil" else "3" end) .. "\nend\nfor x in four() do\n  print(x)\nend\n"
  end
  local said: {string} = {
    -- three expressions are an iterator, a state and a control value, and one the iterator takes no parameter for is refused
    codes_of(head .. "for x in f, nil, nil do\n  print(x)\nend\n"),
    codes_of(head .. "for x in f, nil, 1 do\n  print(x)\nend\n"),
    -- a call that returns four values: the fourth is the value to close, unless it is nil
    codes_of(four("integer")),
    codes_of(four("nil")),
    -- an iterator that returns a `...` tail, or nil alone, takes any number of names
    codes_of("local function tail(): function(): integer...\n  return function(): integer... return 1, 2 end\nend\n" ..
        "for a, b, c, d in tail() do\n  print(a, b, c, d)\nend\n"),
    codes_of("local function none(): function(): nil\n  return function(): nil return nil end\nend\n" ..
        "for a, b in none() do\n  print(a, b)\nend\n"),
    -- the most of the lists an iterator returns sets the names it may take
    codes_of("local function more(): function(): (true, integer) | (false, string, boolean)\n" ..
        "  return function(): (true, integer) return true, 1 end\nend\nfor a, b, c in more() do\n  print(a, b, c)\nend\n"),
    codes_of("local function more(): function(): (true, integer) | (false, string, boolean)\n" ..
        "  return function(): (true, integer) return true, 1 end\nend\nfor a, b, c, d in more() do\n  print(a, b, c, d)\nend\n"),
  }
  assert(table.concat(said, " | ") == " | arity | iterator_extra |  |  |  |  | iterator_variables", table.concat(said, " | "))
end

--- Lua calls the iterator with the state and the last first value: each is held to a parameter, nil where the loop names none.
local function test_a_generic_for_holds_what_it_passes_its_iterator_to_the_parameters()
  local count = "local function count(n: integer, i: integer): integer?\n  return if i < n then i + 1 else nil end\nend\n"
  local texts = "local function texts(_state?: string, last?: string): integer?\n  return if last == nil then 1 else nil end\nend\n"
  local rest = "local function rest(...: integer): integer?\n  local _ = ...\n  return nil\nend\n"
  local function loop(over: string): string
    return "for x in " .. over .. " do\n  print(x)\nend\n"
  end
  for _, source in ipairs({ count .. loop("count, 3, 0"),
      loop("coroutine.wrap(function() coroutine.yield(1) end)"), loop("(\"a b\"):gmatch(\"%a\")") }) do
    assert(codes_of(source) == "", codes_of(source) .. " in\n" .. source)
  end
  for source, msg in pairs({
      ["local function bad(s: string, last: string): integer?\n  return if s == last then nil else 1 end\nend\n" ..
          loop("bad, \"a\", 2")] = "as the first value of the iterator",
      [count .. loop("count")] = "the iterator takes `integer` as its first argument, and this `for` names no state",
      [count .. loop("count, 3")] = "the iterator takes `integer` as its second argument, and this `for` names no first control value",
      [rest .. loop("rest")] = "the iterator takes `integer` as its first argument",
      [texts .. loop("texts")] = "the iterator returns `integer` first, which a `for` passes back to it",
  }) do
    local r = Programs.run(source)
    assert(#r.before == 0 and #r.errors == 1 and Array.at(r.errors, 1).msg:find(msg, 1, true) ~= nil,
      Programs.codes(r) .. " in\n" .. source)
  end
  -- What a type leaves out of an iterator's parameters is not filled: the function is not below the type, or the loop over
  -- the type is refused.
  local each = "local function each(f: function(): integer?)\n  " .. loop("f") .. "end\n"
  for source, code in pairs({
      [texts .. each .. "each(texts)\n"] = "not_assignable",
      [texts .. each .. "each(function(a?: string, b?: string): integer? return texts(a, b) end)\n"] = "not_assignable",
      [texts .. each .. "each(function(): integer? return texts() end)\n"] = "",
      [each .. "each(function(_s?: string, _last?: integer): integer? return nil end)\n"] = "",
      [each .. "each(function(...: string): integer? local _ = ... return nil end)\n"] = "not_assignable",
      ["local function over(f: function(string): integer?)\n  " .. loop("f, \"a\"") .. "end\nprint(over)\n"] = "arity",
      ["local function own(_s: string): integer?\n  return nil\nend\n" .. loop("own, \"a\"")] = "",
      ["local own = function(_s: string): integer?\n  return nil\nend\n" .. loop("own, \"a\"")] = "",
      ["local own: function(string): integer? = function(_s: string): integer?\n  return nil\nend\n" .. loop("own, \"a\"")] = "arity",
  }) do
    assert(codes_of(source) == code, codes_of(source) .. " in\n" .. source)
  end
  -- The wrapper that the fix writes checks, and passes on what the type shows. Another mismatch is told first.
  local scale = "local function scale(x?: integer, unit?: string): integer\n  return (x or 0) * (if unit == \"k\" then 2 else 1 end)\nend\n" ..
    "local function with(f: function(integer?): integer)\n  print(f(1))\nend\n"
  local wrapped = Array.at(Programs.run(scale .. "with(scale)\n").errors, 1).fix
  local wrapper = wrapped:match("`(function.*end)`")
  assert(wrapper ~= nil and wrapper:find("scale(a)", 1, true) ~= nil and codes_of(scale .. "with(" .. wrapper .. ")\n") == "", wrapped)
  local inside = Array.at(Programs.run(texts .. "local function mk(): (function(_s?: string, _l?: string): integer?) return texts end\n" ..
      "local function run(m: function(): (function(): integer?)) print(m()) end\nrun(mk)\n").errors, 1).fix
  assert(inside:find("mk()", 1, true) == nil, inside)
  local literal = Array.at(Programs.run(each .. "each(function(_a?: string, _b?: string): integer? return nil end)\n").errors, 1).fix
  assert(literal == "leave out its second parameter", literal)
  local masked = Array.at(Programs.run("local function close(_a?: integer, _b?: string): boolean return true end\n" ..
      "local function defer(f: function()) f() end\ndefer(close)\n").errors, 1).msg
  assert(masked:find("a `for` over", 1, true) == nil, masked)
  -- The fix names a type that takes the value the loop names too, and says nothing of a parameter the program may not own.
  local step = "local function step(_s: string, last: string): integer?\n  return if last == \"b\" then nil else 1 end\nend\n"
  local named = Array.at(Programs.run(step .. loop("step, \"a\", \"b\"")).errors, 1).fix
  assert(named:find("declare its second parameter `integer | string`", 1, true) ~= nil, named)
  local other = Array.at(Programs.run(step .. "local again = step\n" .. loop("again, \"a\", \"b\"")).errors, 1).fix
  assert(other:find("declare", 1, true) == nil, other)
end

--- An iterator that ends after two values, and a function that returns it with `values` after it.
local COUNTED <const> = "local type Step = function(state: nil, control: integer?): integer?\n" ..
  "local function st(_state: nil, control: integer?): integer?\n  if control == nil then\n    return 1\n  elseif control == 1 then\n" ..
  "    return 0\n  end\n  return nil\nend\n"

--- A loop over `explist`, where `mk` returns `answer` as `values`.
local record Looped
  values: string
  answer: string
  explist: string
end

--- The program that loops over what `looped` says, with the iterator `st` that ends after two values.
local function loop_over(looped: Looped): string
  return COUNTED .. "local function mk(): " .. looped.values .. "\n  return " .. looped.answer .. "\nend\nfor x in " ..
    looped.explist .. " do\n  print(x)\nend\n"
end

local function test_a_generic_for_over_values_that_may_include_a_fourth_is_refused_and_the_fourth_would_be_closed()
  -- The values after the third are any number, and the fourth is the value Lua closes when the loop ends.
  local tails: {Looped} = {
    { values = "(Step, nil, nil, integer...)", answer = "st, nil, nil, 5", explist = "mk()" },
    { values = "(Step, nil, integer...)", answer = "st, nil, 1, 5", explist = "mk()" },
    { values = "(nil, nil, integer...)", answer = "nil, nil, 5", explist = "st, mk()" },
  }
  for _, looped in ipairs(tails) do
    local source = loop_over(looped)
    assert(codes_of(source) == "iterator_extra", looped.values .. ": " .. codes_of(source))
    local x = Programs.execute(source, false, nil, nil, nil, true)
    local fault = x.fault or ""
    assert(x.ran and fault:find("closable", 1, true) ~= nil, looped.values .. ": " .. fault)
  end
  local refused = Programs.run(loop_over({ values = "(Step, nil, nil, integer...)", answer = "st, nil, nil", explist = "mk()" }))
  local message = refused.errors[1]
  assert(message ~= nil, "no error")
  assert(message.msg:find("`mk()` returns any number of `integer` values after those it lists", 1, true) ~= nil, message.msg)
  assert(message.fix:find("name the three values first", 1, true) ~= nil, message.fix)
  -- a tail of a type the checker refused is told once, by the type
  local unknown = Programs.run(loop_over({ values = "(Step, nil, nil, Nowhere...)", answer = "st, nil, nil", explist = "mk()" }))
  assert(table.concat(unknown.before, " ") == "unknown_type" and Programs.codes(unknown) == "", Programs.codes(unknown))
  -- the rest parameter of the function is any number of values as well
  expect_codes(COUNTED .. "local function each(...: Step)\n  for x in ... do\n    print(x)\n  end\nend\nprint(each)\n", "iterator_extra")
end

local function test_a_generic_for_over_the_three_values_it_takes_runs_and_closes_nothing()
  local taken: {Looped} = {
    -- exactly an iterator, a state and a control value
    { values = "(Step, nil, nil)", answer = "st, nil, nil", explist = "mk()" },
    -- a tail of nil gives none
    { values = "(Step, nil...)", answer = "st", explist = "mk()" },
    -- the three expressions after `in`
    { values = "(Step, nil, nil)", answer = "st, nil, nil", explist = "st, nil, nil" },
  }
  for _, looped in ipairs(taken) do
    local source = loop_over(looped)
    assert(codes_of(source) == "", looped.values .. ": " .. codes_of(source))
    local x = Programs.execute(source, false)
    assert(x.ran and x.fault == nil and table.concat(x.printed, ",") == "1,0", looped.values .. ": " .. tostring(x.fault))
  end
  -- the first three values of any number, named first, are an iterator, a state and a control value
  local named = COUNTED .. "local function mk(): (Step, nil, nil, integer...)\n  return st, nil, nil, 5\nend\n" ..
    "local iterator, state, control = mk()\nfor x in iterator, state, control do\n  print(x)\nend\n"
  assert(codes_of(named) == "", codes_of(named))
  local x = Programs.execute(named, false)
  assert(x.fault == nil and table.concat(x.printed, ",") == "1,0", tostring(x.fault))
end

local function test_a_literal_of_the_string_library_is_read_only_where_the_call_is_the_librarys()
  local said: {string} = {
    -- a method of text, the function by its name, and the receiver of `format`
    codes_of("local x = (\"abc\"):gsub(\"(\", \"x\")\nprint(x)\n"),
    codes_of("local x = string.find(\"abc\", \"[\")\nprint(x)\n"),
    codes_of("local x = (\"%y\"):format(1)\nprint(x)\n"),
    -- the text the pattern is not taken as, the pattern that is right, and the values a format asks for
    codes_of("local x = string.find(\"abc\", \")\", 1, true)\nprint(x)\n"),
    codes_of("local x = (\"abc\"):gsub(\"(%w)\", \"%1%0\")\nprint(x)\n"),
    codes_of("local function two(): (integer, integer)\n  return 1, 2\nend\nlocal x = string.format(\"%d %d\", two())\nprint(x)\n"),
    codes_of("local x = string.format(\"%d %d\", 1)\nprint(x)\n"),
    codes_of("local x = string.format(\"%d %%\", 1)\nprint(x)\n"),
    -- a record with a method of the same name
    codes_of("local record Finder\n  find: function(Finder, string): integer\nend\nlocal function use(f: Finder): integer\n" ..
        "  return f:find(\"(\")\nend\nprint(use)\n"),
    -- a table keyed as the pattern captures, and one keyed the other way
    codes_of("local repl: {string: string} = {}\nlocal s = (\"abc\"):gsub(\"%w\", repl)\nprint(s)\n"),
    codes_of("local repl: {integer: string} = {}\nlocal s = (\"abc\"):gsub(\"()\", repl)\nprint(s)\n"),
    codes_of("local repl: {string: string} = {}\nlocal s = (\"abc\"):gsub(\"()\", repl)\nprint(s)\n"),
    codes_of("local repl: {integer: string} = {}\nlocal p: string = \"%w\"\np = p .. \"\"\nlocal s = (\"abc\"):gsub(p, repl)\nprint(s)\n"),
  }
  assert(table.concat(said, " | ") == "pattern_malformed | pattern_malformed | format_malformed |  |  |  | arity |  |  |  |  | gsub_key | ",
    table.concat(said, " | "))
end

local function test_type_is_compared_with_the_eight_names_it_answers_and_is_tests_a_place_not_a_value()
  local said: mut {string} = {}
  for _, name in ipairs({ "nil", "boolean", "number", "string", "table", "function", "thread", "userdata" }) do
    said[#said + 1] = codes_of("local x: integer | string = 1\nlocal y = type(x) == \"" .. name .. "\"\nprint(y)\n")
  end
  assert(table.concat(said, "|") == "|||||||", table.concat(said, "|"))
  local function refused(source: string): string
    return codes_of(source)
  end
  -- the name on either side, either test, a name that is a type of the program, and a name held in a variable
  assert(refused("local x = 1\nprint(\"int\" == type(x))\n") == "enum_member")
  assert(refused("local x = 1\nprint(type(x) ~= \"integer\")\n") == "enum_member")
  assert(refused("local x = 1\nprint((type(x)) == \"float\")\n") == "enum_member")
  assert(refused("local x = 1\nprint(type(x) == \"Number\")\n") == "enum_member")
  assert(refused("local x = 1\nlocal k = \"int\"\nprint(type(x) == k)\n") == "")
  assert(refused("local x = 1\nlocal y = tostring(x)\nprint(y == \"int\")\n") == "")
  -- `(x) is T` for a name or a field is refused; any other parenthesized value is a test of that value
  local head = "local record R\n  v: integer | string\nend\nlocal r: R = { v = 1 }\nlocal x: integer | string = 1\n"
  assert(refused(head .. "print((x) is integer)\n") == "paren_is")
  assert(refused(head .. "print((r.v) is integer)\n") == "paren_is")
  assert(refused(head .. "print(((x)) is integer)\n") == "paren_is")
  assert(refused(head .. "print(x is integer)\n") == "")
  assert(refused(head .. "print(r.v is integer)\n") == "")
  assert(refused(head .. "print((x == 1) is boolean)\n") == "")
  assert(refused(head .. "print((tostring(x)) is string)\n") == "")
end

local function test_the_arguments_of_a_library_call_are_read_where_they_are_written()
  local function msg_of(source: string): string
    local r = Programs.run(source)
    local first = r.errors[1]
    return if first ~= nil then first.msg else "" end
  end
  local said: {string} = {
    -- the plain argument of a method call is the third argument, and `false` is no plain text
    codes_of("local x = (\"abc\"):find(\"a)\", 1, true)\nprint(x)\n"),
    codes_of("local x = (\"abc\"):find(\"a)\", 1, false)\nprint(x)\n"),
    -- a literal in parentheses, and a call or `...` that may give several values in the last place
    codes_of("local x = (\"abc\"):find((\"a)\"))\nprint(x)\n"),
    codes_of("local function f(...: integer): string\n  return string.format(\"%d %d\", ...)\nend\nprint(f)\n"),
    codes_of("local function two(): (string, string)\n  return \"a\", \"b\"\nend\nprint(string.format(\"%s %s\", two()))\n"),
    codes_of("local function two(): (string, string)\n  return \"a\", \"b\"\nend\nprint(string.format(\"%s %s\", (two())))\n"),
    -- a function of a record that is called `find`, a size that depends on the value, and `type` with two arguments
    codes_of("local record Finder\n  find: function(string, string): integer\nend\nlocal finder: Finder = { find = function(a: string, b: string): integer return 1 end }\n" ..
        "print(finder.find(\"a\", \"(\"))\n"),
    codes_of("print(string.packsize(\"z\"), string.packsize(\"i4\"))\n"),
    codes_of("local x = 1\nprint(type(x, 1) == \"int\")\n"),
  }
  assert(table.concat(said, " | ") == " | pattern_malformed | pattern_malformed | nil_not_allowed |  | arity |  | pack_malformed | arity enum_member",
    table.concat(said, " | "))
  -- the error stands on the literal: the receiver of a method call is the first argument
  local r = Programs.run("local x = (\"%y\"):format(1)\nprint(x)\n")
  local first = r.errors[1]
  assert(first ~= nil and first.y == 1 and first.x == 11 and first.length == 6, if first ~= nil then tostring(first.length) else "no error" end)
  -- and `~=` says the test is always true
  assert(has(msg_of("local x = 1\nprint(type(x) ~= \"int\")\n"), "so the test is always true"))
  assert(has(msg_of("local x = 1\nprint(type(x) == \"int\")\n"), "so the test is always false"))
end

local function test_the_types_a_literal_gives_are_held_to_the_arguments_and_the_results_of_a_library_call()
  local said: {string} = {
    -- the argument each conversion and option takes
    codes_of("print(string.format(\"%d\", \"x\"))\n"),
    codes_of("print(string.format(\"%d\", 1.5))\n"),
    codes_of("print(string.format(\"%c\", \"a\"))\n"),
    codes_of("print(string.format(\"%f\", true))\n"),
    codes_of("print(string.pack(\"i\", \"x\"))\n"),
    codes_of("print(string.pack(\"z\", 1))\n"),
    codes_of("print(string.format(\"%d %x %f %e %s %q\", 1, 2, 3, 4.5, \"t\", false))\n"),
    codes_of("print(string.pack(\"i4 d z\", 1, 2.5, \"s\"))\n"),
    -- a value too many is no value Lua uses, and a call that returns fewer than the format takes is told
    codes_of("print(string.format(\"%d\", 1, 2))\n"),
    codes_of("local function f(): integer\n  return 1\nend\nprint(string.format(\"%d %d\", f()))\n"),
    codes_of("local function f(): (integer, integer)\n  return 1, 2\nend\nprint(string.format(\"%d %d\", f()))\n"),
    -- the results of `unpack`, a position capture and the other captures
    codes_of("local a, b = string.unpack(\"i4\", \"abcd\")\nlocal n: integer = a\nlocal m: integer = b\nprint(n, m)\n"),
    codes_of("local a = string.unpack(\"z\", \"abcd\")\nlocal n: integer = a\nprint(n)\n"),
    codes_of("for p in (\"abc\"):gmatch(\"()\") do\n  local s: string = p\n  print(s)\nend\n"),
    codes_of("for p in (\"abc\"):gmatch(\"()\") do\n  local n: integer = p\n  print(n)\nend\n"),
    codes_of("for k, v in (\"a=1\"):gmatch(\"(%w)=(%w)\") do\n  print(k:upper(), v:upper())\nend\n"),
    codes_of("local _, _, p = (\"abc\"):find(\"()\")\nlocal s: string = p\nprint(s)\n"),
    codes_of("local _, _, c = (\"abc\"):find(\"(b)\")\nif c ~= nil then\n  print(c:upper())\nend\n"),
    -- a callback takes the captures: an integer for `()`, and no more parameters than the pattern has captures
    codes_of("print((\"abc\"):gsub(\"()\", function(p: string): string return p:upper() end))\n"),
    codes_of("print((\"abc\"):gsub(\"()\", function(p: integer): string return tostring(p) end))\n"),
    codes_of("print((\"abc\"):gsub(\"%w\", function(c: string, d: string): string return c end))\n"),
    -- a literal held in a local, and a library function held in a local, are read; a local that is assigned is not
    codes_of("local P <const> = \"%b(\"\nprint((\"abc\"):find(P))\n"),
    codes_of("local P = \"%b(\"\nprint((\"abc\"):find(P))\n"),
    codes_of("local P = \"%b(\"\nP = P .. \"\"\nprint((\"abc\"):find(P))\n"),
    codes_of("local find = string.find\nprint(find(\"abc\", \"%b(\"))\n"),
    codes_of("local fmt = string.format\nprint(fmt(\"%d\", \"x\"))\n"),
    codes_of("local fmt = string.format\nfmt = string.format\nprint(fmt(\"%d\", \"x\"))\n"),
    -- the type of a format that is wrong is not told twice, a plain `find` has no captures, a pattern with none returns the match
    codes_of("local a, b, c = string.unpack(\"i4 y\", \"x\")\nprint(a, b, c)\n"),
    codes_of("local _, _, c = (\"abc\"):find(\"()\", 1, true)\nif c ~= nil then\n  local s: string = c\n  print(s)\nend\n"),
    codes_of("local m = (\"abc\"):match(\"b\")\nif m ~= nil then\n  print(m:upper())\nend\n"),
    codes_of("for w in (\"a b\"):gmatch(\"%a\") do\n  print(w:upper())\nend\n"),
    codes_of("local P = (\"%b(\")\nprint((\"abc\"):find(P))\n"),
    codes_of("print(string.format(\"%s %s\", 1, true))\n"),
    -- a tail that may be empty fills no conversion, whatever the conversion takes: Lua raises on a missing value, nil or not
    codes_of("local function g(...: string): string\n  return string.format(\"%s %s\", ...)\nend\nprint(g)\n"),
    codes_of("local function g(a: string, ...: string): string\n  return string.format(\"%s %s %s\", a, ...)\nend\nprint(g)\n"),
    codes_of("local function f(): string...\n  return\nend\nprint(string.format(\"%q\", f()))\n"),
    codes_of("local t: {string} = {}\nprint(string.format(\"%s\", table.unpack(t)))\n"),
    codes_of("local function g(...: any): string\n  return string.format(\"%s-%s\", select(2, ...))\nend\nprint(g)\n"),
    codes_of("local function g(...: integer): string\n  return string.pack(\"i4 i4\", ...)\nend\nprint(g)\n"),
    codes_of("local function g(...: any): string\n  return string.format(\"%s\", \"x\", ...)\nend\nprint(g)\n"),
    -- the library function by what it is: the table in a local, a text, a string key, a local that holds another
    codes_of("local str = string\nprint(str.format(\"%d\", \"x\"))\n"),
    codes_of("local str = string\nprint(str.find(\"abc\", \"%b(\"))\n"),
    codes_of("local fmt = string.format\nlocal fmt2 = fmt\nprint(fmt2(\"%d\", \"x\"))\n"),
    codes_of("print((\"x\").format(\"%d\", \"x\"))\n"),
    codes_of("local s = \"x\"\nprint(s.format(\"%d\", \"x\"))\n"),
    codes_of("print(string[\"format\"](\"%d\", \"x\"))\n"),
    codes_of("local record Finder\n  find: function(string, string): integer\nend\nlocal f: Finder = { find = function(a: string, b: string): integer return 1 end }\nprint(f.find(\"a\", \"(\"))\n"),
    codes_of("print(Matcher.find(\"a\", \"(\"))\n"),
  }
  local want = {
    "not_assignable", "not_assignable", "not_assignable", "not_assignable", "not_assignable", "not_assignable", "", "",
    "arity", "arity", "",
    "", "not_assignable", "not_assignable", "", "", "not_assignable", "",
    "not_assignable", "", "overload_none",
    "pattern_malformed", "pattern_malformed", "", "pattern_malformed", "not_assignable", "",
    "pack_malformed", "", "", "", "pattern_malformed", "",
    "nil_not_allowed", "nil_not_allowed", "nil_not_allowed", "nil_not_allowed", "nil_not_allowed", "nil_not_allowed", "",
    "not_assignable", "pattern_malformed", "not_assignable", "not_assignable", "not_assignable", "not_assignable", "", "",
  }
  assert(#said == #want)
  local wrong: mut {string} = {}
  for i, each in ipairs(want) do
    -- `said` has as many entries as `want`, asserted above
    if said[i] ~= each then
      wrong[#wrong + 1] = tostring(i) .. ": " .. Array.at(said, i) .. " (wanted " .. each .. ")"
    end
  end
  assert(#wrong == 0, table.concat(wrong, "; "))
end

local function test_a_value_refused_by_a_parameter_carries_the_call_and_an_assignment_carries_none()
  local r = Programs.run([[
local function put(a: string, n: integer): integer
  return n
end
local x = put("a", "b")
local s: string = 1
local a, n = ("x"):gsub("a", function(c: integer): string return "" end)
]])
  assert(#r.errors == 3, Programs.codes(r))
  local own, plain, library = assert(r.errors[1]), assert(r.errors[2]), assert(r.errors[3])
  local argument = own.argument
  assert(own.code == "not_assignable" and argument ~= nil and argument.callee == "put" and argument.position == 2 and
      argument.module == "", own.msg)
  assert(plain.code == "not_assignable" and plain.argument == nil, plain.msg)
  local method = library.argument
  assert(method ~= nil and method.position == 2 and has(method.callee, "gsub"), library.msg)
end

local function test_an_argument_of_a_function_read_from_a_declaration_names_the_module_that_declares_it()
  local r = Programs.run([[
local class C
  n: integer
end
function C.make(n: integer): integer
  return n
end
local x = C.make("s")
local y = ("x"):sub("a")
local z = C.make("s")
]])
  assert(#r.errors == 3, Programs.codes(r))
  local statics, method = assert(r.errors[1]), assert(r.errors[2])
  local again = assert(r.errors[3])
  local a, b, c = statics.argument, method.argument, again.argument
  assert(a ~= nil and b ~= nil and c ~= nil, Programs.codes(r))
  assert(a.module ~= "" and a.module == c.module and a.callee == "C.make", a.module)
  -- the module of the callee is the one read last: another call between the two does not leave its module behind
  assert(b.callee:find("sub", 1, true) ~= nil and b.module ~= a.module, b.module)
end

local function test_an_argument_of_a_call_inside_an_argument_keeps_the_module_of_its_own_call()
  local r = Programs.run([[
local class C
  n: integer
end
function C.make(n: integer, m: integer): integer
  return n
end
local function id(n: integer): integer
  return n
end
local x = C.make(id(1), "s")
]])
  assert(#r.errors == 1, Programs.codes(r))
  local argument = assert(r.errors[1]).argument
  assert(argument ~= nil and argument.callee == "C.make" and argument.module ~= "" and argument.position == 2, Programs.codes(r))
end

local function test_the_marker_of_an_argument_does_not_outlast_the_call_it_belongs_to()
  local r = Programs.run([[
local function id(n: integer): integer
  return n
end
local x = id("s")
local y: string = id(1)
]])
  assert(#r.errors == 2, Programs.codes(r))
  local call, assignment = assert(r.errors[1]), assert(r.errors[2])
  assert(call.argument ~= nil and assignment.argument == nil, Programs.codes(r))
end

local function fix_of(source: string, modules?: {string: string}): string
  local r = Programs.run(source, modules)
  assert(#r.before == 0, table.concat(r.before, " ") .. " in\n" .. source)
  assert(#r.errors == 1, Programs.codes(r))
  return assert(r.errors[1]).fix
end

local function test_a_local_that_started_as_an_integer_is_told_to_start_as_a_float()
  -- `math.tointeger` of a fraction is nil, so the fix names where the name is declared
  local fix = fix_of("local t = 0\nt = t + 1.5\nlocal _ = t\n")
  assert(has(fix, "start `t` as `0.0` where it is declared") and has(fix, "`local t: number = 0`"), fix)
  assert(not has(fix, "math.tointeger"), fix)
  assert(has(fix_of("local u = -1\nu = u / 2\nlocal _ = u\n"), "start `u` as `-1.0`"))
  assert(has(fix_of("local n = 12\nn = n / 5\nlocal _ = n\n"), "as `12.0`"))
  -- a name declared with its type, a field and a name that started as a call keep the generic fix
  assert(has(fix_of("local t: integer = 0\nt = t + 1.5\nlocal _ = t\n"), "math.tointeger(t + 1.5)"))
  assert(has(fix_of("local record R\n  mut n: integer\nend\nlocal r: R = { n = 0 }\nr.n = r.n + 1.5\n"), "math.tointeger"))
  assert(has(fix_of("local function f(): integer\n  return 1\nend\nlocal t = f()\nt = t + 1.5\nlocal _ = t\n"), "math.tointeger"))
end

local TIME <const> = "local record Time\n  interface CivilFields\n    year: integer\n  end\n  from_civil: function(c: CivilFields): integer\nend\nTime.from_civil = error()\nreturn Time\n"

local function test_a_table_literal_for_an_interface_with_library_advice_is_told_it()
  local use = "local Time = require(\"cosmic.time\")\nlocal t = Time.from_civil({ year = 2026 })\nlocal _ = t\n"
  local fix = fix_of(use, { ["cosmic.time"] = TIME })
  assert(has(fix, "Time.Wall") and has(fix, "Time.parse_date"), fix)
  assert(not has(fix, "class C is"), fix)
  -- an interface of no advice keeps the class it asks for
  local other = fix_of((use:gsub("cosmic.time", "other.time")), { ["other.time"] = TIME })
  assert(has(other, "class C is Time.CivilFields"), other)
end

local function test_a_table_literal_for_an_interface_has_its_fields_held_to_it_all_the_same()
  -- the literal cannot make the interface, and a marker may hold that finding: a field of another shape, and one the
  -- interface has none of, are findings of their own, which the marker does not hold
  local source = "local interface Reader\n  read: function(Reader, integer): string\nend\n" ..
    "local r: Reader = { -- checked: literal_shape\n  read = function(_self: Reader, _n: integer): integer return 1 end,\n" ..
    "  other = 1,\n}\nlocal _ = r\n"
  local r = Programs.run(source)
  local all = Programs.codes(r)
  assert(has(all, "not_assignable") and has(all, "literal_unknown"), all)
  -- it asks for no field the literal leaves out, and refuses no item's shape a second time
  local bare = Programs.codes(Programs.run(
    "local interface Reader\n  read: function(Reader): string\nend\nlocal r: Reader = { 1 }\nlocal _ = r\n"))
  assert(not has(bare, "literal_missing"), bare)
  local _, shapes = bare:gsub("literal_shape", "")
  assert(shapes == 1, bare)
end

local RULES <const> = "local record rules\n  record Policy\n    profiles?: {string}\n  end\nend\nreturn rules\n"

local function test_a_field_a_library_type_had_once_is_told_what_took_its_place()
  local modules = { ["cosmic.sandbox.policy"] = RULES }
  local head = "local rules = require(\"cosmic.sandbox.policy\")\n"
  local written = fix_of(head .. "local p: rules.Policy = { promises = { \"fork\" } }\nlocal _ = p\n", modules)
  assert(has(written, "calls = \"fork\"") and has(written, "Sandbox.calls(policy)"), written)
  local read = fix_of(head .. "local p: rules.Policy = {}\nlocal _ = p.promises\n", modules)
  assert(has(read, "Sandbox.calls(policy)"), read)
  -- a field of no advice keeps the generic fix
  local other = fix_of(head .. "local p: rules.Policy = { profile = { \"a\" } }\nlocal _ = p\n", modules)
  assert(has(other, "write `profiles`"), other)
end

local function test_a_write_to_a_view_that_may_leave_a_hole_names_the_map_that_runs_clean()
  local r = Programs.run("local buf: {number} = {}\nbuf[3] = 1\nlocal _ = buf\n")
  assert(#r.errors == 2 and assert(r.errors[1]).code == "view_written", Programs.codes(r))
  local fix = assert(r.errors[1]).fix
  assert(has(fix, "`mut {integer: number}`") and has(fix, "may leave a hole"), fix)
  -- a write that cannot leave a hole, or an append, keeps the array
  assert(has(fix_of("local buf: {number} = {}\nbuf[1] = 1\nlocal _ = buf\n"), "`mut {number}`"))
  assert(has(fix_of("local buf: {number} = {}\nbuf[#buf + 1] = 1\nlocal _ = buf\n"), "`mut {number}`"))
  -- and the destination it names is clean
  expect_codes("local buf: mut {integer: number} = {}\nbuf[3] = 1\nlocal _ = buf\n", "")
end

local function test_a_range_as_long_as_its_string_or_not_literal_is_not_a_dead_test()
  local head = "local l = \"x\"\nlocal n = 2\n"
  expect_codes(head .. "assert(l:sub(1, 4) == \"abcd\" or l:sub(-4) ~= \"abcd\" or l:sub(1, 9) == \"ab\")\n", "")
  -- a bound that is not a literal, or bounds of two signs, can answer any length
  expect_codes(head .. "assert(l:sub(1, n) == \"abcd\" or l:sub(2, -1) == \"abcd\" or l:sub(2) == \"abcd\")\n", "")
end

local function test_a_json_value_refusal_names_what_to_take_instead()
  local source = "local function decode(t: string): (true, integer) | (false, string) return true, 1 end\n" ..
    "local Json = { decode = decode }\nlocal text = \"{}\"\nlocal v = Json.decode(text) + 1\nprint(v)\n"
  local fix = error_of(source, "alternatives_as_value").fix
  assert(has(fix, "`Json.decode_object(text)!`") and has(fix, "`JsonFile.read_object(path)!`") and
      has(fix, "`Json.string_of(v)`") and has(fix, "`Shape.decode_into(text, spec)`"), fix)
  -- another call is told none of it
  assert(not has(error_of("local f: function(): (true, integer) | (false, string) = function() return true, 1 end\nlocal x = f() + 1\n",
    "alternatives_as_value").fix, "Json"))
end

local function test_a_record_read_by_a_number_names_its_fields()
  local source = "local record Ran\n  output: string\n  code: integer\n  ok: boolean\nend\n" ..
    "local function run(): Ran return { output = \"\", code = 0, ok = true } end\nlocal r = run()\nprint(r[1])\n"
  local told = error_of(source, "record_index").msg
  assert(has(told, "(it has `output`, `code`, `ok`)"), told)
end

local function test_only_a_local_with_a_plain_type_is_told_to_be_declared_optional()
  local never = "is never nil: remove the test, or give it a type that allows nil"
  local fix = fix_of
  -- a parameter, a loop variable, a narrowed optional and a union are not told to declare `local x: T?`, only that the
  -- value is never nil
  local param = fix("local function f(x: integer): integer\n  if x ~= nil then return 1 end\n  return 0\nend\nprint(f(1))\n")
  assert(has(param, never) and not has(param, "local x"), param)
  assert(has(fix("for i = 1, 3 do\n  if i ~= nil then print(i) end\nend\n"), never))
  assert(has(fix("local function g(): integer? return nil end\nlocal p = g()\nif p == nil then return end\n" ..
      "if p ~= nil then print(p) end\n"), "the code above it already shows that `p` is not nil"))
  assert(has(fix("local u: integer | string = 1\nif u ~= nil then print(u) end\n"), never))
  -- text against a number is told to convert one side; two strings of different types, to compare one type
  assert(has(fix("local n = 1\nlocal s = \"a\"\nif n == s then print(n) end\n"), "tostring(n) == s"))
-- a method named `sub` of a record is not the string library's
  expect_codes("local record U\n  sub: function(self: U, i: integer, j: integer): string\nend\n" ..
      "local function h(o: U): boolean return o:sub(1, 1) == \"ab\" end\nprint(h)\n", "")
end

local function test_two_types_of_one_name_are_written_with_their_modules()
  local function box(field: string): string
    return "local record Box\n  " .. field .. "\n  make: function(): Box\nend\nfunction Box.make(): Box\n" ..
      "  return {}\nend\nreturn Box\n"
  end
  local modules = { ["one.box"] = box("n?: integer"), ["two.box"] = box("s?: string") }
  local head = "local One = require(\"one.box\")\nlocal Two = require(\"two.box\")\n"
  local function refusal(body: string, code: string): Codes.Error
    local r = Programs.run(head .. body, modules)
    assert(#r.before == 0, table.concat(r.before, " "))
    for _, e in ipairs(r.errors) do
      if e.code == code then
        return e
      end
    end
    error("no " .. code .. " in " .. Programs.codes(r))
  end
  local e = refusal("local b: Two = One.make()\nprint(b)\n", "not_assignable")
  assert(has(e.msg, "is `one.box.Box`, where `two.box.Box` is wanted"), e.msg)
  -- The fix and the types the error names keep the program's own spelling.
  assert(not has(e.fix, "one.box.Box") and not has(e.fix, "two.box.Box"), e.fix)
  -- Within a type, and in what is not below what.
  local nested = refusal("local bs: {Two} = { One.make() }\nprint(bs)\n", "not_assignable")
  assert(has(nested.msg, "`one.box.Box` is not below `two.box.Box`") or has(nested.msg, "is `one.box.Box`"), nested.msg)
  assert(not has(nested.msg, "`Box`"), nested.msg)
  -- One name of one declaration is written alone.
  local alone = refusal("local b: string = One.make()\nprint(b)\n", "not_assignable")
  assert(has(alone.msg, "`Box`") and not has(alone.msg, "one.box.Box"), alone.msg)
  -- Two of one module, a block's own beside the top level's, are not told apart by the module.
  local local_box = Programs.run("local record Box\n  n: integer\nend\nlocal function f(): Box\n  return { n = 1 }\nend\n" ..
      "do\n  local record Box\n    s: string\n  end\n  local b: Box = f()\n  print(b)\nend\n")
  assert(Programs.codes(local_box) ~= "", "the block's Box is refused")
  for _, err in ipairs(local_box.errors) do
    assert(not has(err.msg, "@"), err.msg)
  end
end

--- A union of enums and strings, none of it nil, is a string whichever member it is: `..`, `#` and the orderings take it.
local function test_a_union_of_enums_and_strings_is_text_to_every_string_operator()
  local two = "local enum A\n  \"a\"\nend\nlocal enum B\n  \"b\"\nend\nlocal function f(x: A | B, y: A | B, s: string)\n"
  local all = codes_of(two .. "  print(x .. s, #x, x < y, x <= s, s > x)\nend\n")
  assert(all == "", all)
  -- With nil in it, it is no string, and an operand of something else is still refused.
  local maybe = "local enum A\n  \"a\"\nend\nlocal enum B\n  \"b\"\nend\nlocal function f(x: (A | B)?, n: A | integer)\n"
  assert(codes_of(maybe .. "  print(#x)\nend\n") == "nil_not_allowed", codes_of(maybe .. "  print(#x)\nend\n"))
  assert(codes_of(maybe .. "  print(n < \"a\")\nend\n") == "operand_type", codes_of(maybe .. "  print(n < \"a\")\nend\n"))
end

--- A default of another type stands where the place it is written in takes both; the left is never false there.
local function test_a_default_of_another_type_stands_where_both_are_wanted()
  local head = "local record Null end\nlocal NULL: Null = {}\nlocal type Value = string | integer | Null\n" ..
    "local function take(v: Value, ...: Value) print(v, ...) end\nlocal function list(vs: {Value}) print(#vs) end\n" ..
    "local function find(): integer?\n  return nil\nend\nlocal function numbers(): {integer} return { 7 } end\n" ..
    "local function counts(): {string: integer} return { a = 1 } end\nlocal function one(n: integer): integer return n end\n"
  local given = "s: string?, xs: {string}?, m: {string: string}?, named: (function(integer): string)?"
  for _, body in ipairs({
      "local v: Value = s or NULL\n  print(v)", "take(s or NULL)", "take(1, 2, s or NULL)", "list({ s or NULL, 2 })",
      "local v: Value\n  v = s or NULL\n  print(v)", "local m: {string: Value} = { a = s or NULL }\n  print(m)",
      "local r: {v: Value} = { v = (s or NULL) }\n  print(r)", "take(find() or \"none\")",
      "local v: string | integer | nil = s or find()\n  print(v)",
      "local g = function(): Value\n    return s or NULL\n  end\n  print(g)",
      -- What is wanted is what is then read: a list of either, not a list of one or of the other.
      "local v: {string | integer} = xs or numbers()\n  print(v[1], #v)\n  for _, x in ipairs(v) do print(x) end",
      "local v: {string: string | integer} = m or counts()\n  print(v[\"a\"])\n  for k, x in pairs(v) do print(k, x) end",
      "local v: function(integer): integer | string = named or one\n  print(v(2))",
  }) do
    local taken = Programs.codes(Programs.run(head .. "local function f(" .. given .. ")\n  " .. body .. "\nend\nprint(f)\n"))
    assert(taken == "", taken .. " of " .. body)
  end
  -- With no type wanted, with one that takes one side alone, or where the left may be false, it is refused.
  local refused: {{code: Codes.Code, body: string}} = {
    { code = "or_mix", body = "local v = s or NULL\n  print(v)" }, { code = "or_mix", body = "print(s or NULL)" },
    { code = "or_mix", body = "local v: string | integer = s or NULL\n  print(v)" },
    { code = "or_mix", body = "local v: integer | Null = s or NULL\n  print(v)" },
    { code = "or_mix", body = "local v: string | integer = s or find()\n  print(v)" },
    { code = "or_mix", body = "local v: any = s or NULL\n  print(v)" },
    { code = "or_mix", body = "take(s or find() or NULL)" },
    { code = "or_mix", body = "if s or find() then print(1) end" },
    { code = "or_mix", body = "local v: boolean | Null = b or NULL\n  print(v)" },
    { code = "condition_type", body = "local v: boolean | Null = o or NULL\n  print(v)" },
    { code = "condition_type", body = "local v: string | boolean | Null = w or NULL\n  print(v)" },
  }
  for _, case in ipairs(refused) do
    local _ = first_error(head .. "local function f(s: string?, b: boolean, o: boolean?, w: (string | boolean)?)\n  " ..
        case.body .. "\nend\nprint(f)\n", case.code)
  end
  -- The value is what the place is then narrowed to: no nil, where the default has none.
  assert(Programs.codes(Programs.run(head .. "local function f(s: string?): Value\n  local v: Value? = s or NULL\n" ..
      "  return v\nend\nprint(f)\n")) == "")
end

--- A marker lets a refused expression stand, so the program goes on with its value: it has the type it answers, and a
--- wrong use of it is told after it. With no marker the refusal is all that is told: one mistake is one error.
local function test_a_marked_expression_keeps_its_type_for_what_uses_it()
  local head = "local function g(c: boolean): (string) | (nil, string)\n  if c then return \"a\" end\n  return nil, \"b\"\nend\n" ..
    "local function f(c: boolean, m: {string: string}, n: integer, s: string, o: string?, b: boolean?, v: any)\n"
  local as_integer = "local y: integer = x\n  print(y)"
  local as_string = "local y: string = x\n  print(y)"
  for _, case in ipairs({
      { code = "and_ternary", value = "c and s or o", wrong = "print(#x)", after = "nil_not_allowed" },
      { code = "and_ternary", value = "c and n or s", wrong = as_integer, after = "not_assignable" },
      { code = "and_ternary", value = "c and nil or nil", wrong = as_integer, after = "nil_not_allowed" },
      { code = "condition_type", value = "b and s or n", wrong = as_string, after = "not_assignable" },
      { code = "any_use", value = "v and s or \"d\"", wrong = as_integer, after = "not_assignable" },
      { code = "any_use", value = "v.x", wrong = as_integer, after = "any_use" },
      { code = "any_use", value = "v[1]", wrong = as_integer, after = "any_use" },
      { code = "any_use", value = "v()", wrong = as_integer, after = "any_use" },
      { code = "any_use", value = "v:m()", wrong = as_integer, after = "any_use" },
      { code = "setmetatable_call", value = "setmetatable({ a = n }, {})", wrong = as_integer, after = "not_assignable" },
      { code = "or_mix", value = "c or s", wrong = as_string, after = "not_assignable" },
      { code = "or_mix", value = "o or n", wrong = as_string, after = "not_assignable" },
      { code = "or_mix", value = "c and (n > 1) and s", wrong = as_integer, after = "not_assignable" },
      { code = "concat_type", value = "s .. n", wrong = as_integer, after = "not_assignable" },
      { code = "operand_type", value = "n | s", wrong = as_string, after = "not_assignable" },
      { code = "operand_type", value = "~s", wrong = as_string, after = "not_assignable" },
      { code = "operand_type", value = "n + s", wrong = as_string, after = "not_assignable" },
      { code = "operand_type", value = "n // s", wrong = as_string, after = "not_assignable" },
      { code = "operand_type", value = "-s", wrong = as_string, after = "not_assignable" },
      { code = "arms_differ", value = "{ n, s }", wrong = as_string, after = "not_assignable" },
      { code = "arms_differ", value = "{ [n] = n, [s] = s }", wrong = as_string, after = "not_assignable" },
      { code = "operand_type", value = "#n", wrong = as_string, after = "not_assignable" },
      { code = "cast_refused", value = "n as string", wrong = as_integer, after = "not_assignable" },
      { code = "map_field", value = "m.a", wrong = "print(#x)", after = "nil_not_allowed" },
      { code = "alternatives_as_value", value = "pcall(g, c)", wrong = as_integer, after = "not_assignable" },
      { code = "array_of_optional", value = "{ s, o }", wrong = "local y: {integer} = x\n  print(y)", after = "not_assignable" },
      { code = "arms_differ", value = "if c then n else s end", wrong = as_integer, after = "not_assignable" },
  }) do
    local marked = head .. "  local x = " .. case.value .. " -- checked: " .. case.code .. "\n"
    expect_codes(marked .. "  print(x)\nend\n", case.code)
    expect_codes(marked .. "  " .. case.wrong .. "\nend\n", case.code .. " " .. case.after)
    expect_codes(head .. "  local x = " .. case.value .. "\n  " .. case.wrong .. "\nend\n", case.code)
  end
end

--- A marked read or call of untrusted data has the type that its place wants, so the marker holds the one mistake.
local function test_a_marked_use_of_any_has_the_type_its_place_wants()
  for _, value in ipairs({ "v.x", "v[1]", "v()", "v:m()" }) do
    expect_codes("local function f(v: any)\n  local y: integer = " .. value .. " -- checked: any_use\n  print(y)\nend\n", "any_use")
  end
end

--- A refused `and` or `or` is not told again as the condition it is, marked or not.
local function test_a_refused_and_or_or_is_told_once()
  local head = "local function f(b: boolean?, c: boolean, d: boolean, n: integer, s: string, o: string?)\n  "
  for _, case in ipairs({
      { code = "or_mix", text = "if c and n then print(s) end" },
      { code = "or_mix", text = "if not (c or n) then print(s) end" },
      { code = "or_mix", text = "if o or n then print(s) end" },
      { code = "or_mix", text = "assert(c and s)" },
      { code = "condition_type", text = "if b and n > 1 then print(s) end" },
      { code = "condition_type", text = "if (b and n > 1) or c then print(s) end" },
      { code = "condition_type", text = "if b and c and d then print(s) end" },
      { code = "and_ternary", text = "local x: string = c and s or \"\" print(x)" },
      { code = "and_ternary", text = "local x = c and n or 0 print(x + 1)" },
  }) do
    expect_codes(head .. case.text .. "\nend\n", case.code)
    expect_codes(head .. case.text .. " -- checked: " .. case.code .. "\nend\n", case.code)
  end
end

--- The arms of a ternary that a marker holds are given the type the whole is wanted as, as those of an `if` expression are.
local function test_a_marked_ternary_answers_what_it_is_wanted_as()
  local head = "local enum E \"x\" \"y\" end\nlocal record K\n  k: E\nend\nlocal function want(_: E) end\n" ..
    "local function f(c: boolean, v: any)\n  "
  for _, case in ipairs({
      { code = "and_ternary", text = "local e: E = c and \"x\" or \"y\"" },
      { code = "and_ternary", text = "want(c and \"x\" or \"y\")", after = "" },
      { code = "and_ternary", text = "local e: {E} = c and { \"x\" } or {}" },
      { code = "and_ternary", text = "local e: K = c and { k = \"x\" } or { k = \"y\" }" },
      { code = "any_use", text = "local e: E = v and \"x\" or \"y\"" },
  }) do
    local use = if case.after == "" then "" else "\n  print(e)" end
    expect_codes(head .. case.text .. " -- checked: " .. case.code .. use .. "\nend\n", case.code)
  end
  expect_codes(head .. "local e: E = c and \"x\" or \"z\" -- checked: and_ternary\n  print(e)\nend\n", "and_ternary enum_member")
end

--- The marker stands on the line of the refusal, wherever what holds the refused value begins.
local function test_a_refusal_marked_inside_parentheses_keeps_its_type()
  local head = "local function f(c: boolean, n: integer, s: string)\n  local x = (\n    c or s -- checked: or_mix\n  ) and n\n"
  expect_codes(head .. "  print(x)\nend\n", "or_mix")
  expect_codes(head .. "  local y: string = x\n  print(y)\nend\n", "or_mix not_assignable")
end

--- A write to a field of a map is refused as the read is, and where a marker holds it its value is held to the map's.
local function test_a_field_written_to_a_map_is_held_to_the_maps_value()
  local map = "local m: mut {string: integer} = {}\n"
  expect_codes(map .. "m.a = 1 -- checked: map_field\n", "map_field")
  expect_codes(map .. "m.a = \"x\" -- checked: map_field\n", "map_field not_assignable")
  expect_codes(map .. "m.a = \"x\"\n", "map_field")
  local view = "local function f(m: {string: integer})\n  m.a = 1"
  expect_codes(view .. " -- checked: map_field\nend\n", "map_field view_written")
  expect_codes(view .. "\nend\n", "map_field")
end

--- An array of nothing but nil has no type of an element to go on with, marked or not.
local function test_a_literal_of_nil_alone_has_no_type()
  expect_codes("local a = { nil } -- checked: array_of_optional\nfor _, x in ipairs(a) do\n  print(x)\nend\n", "array_of_optional")
end

local function test_a_function_that_ends_after_an_if_is_told_the_member_no_branch_takes()
  local tags = "local record A\n  kind: \"a\"\nend\nlocal record B\n  kind: \"b\"\nend\nlocal record C\n  kind: \"c\"\nend\n"
  local e = first_error(tags .. "local function f(v: A | B | C): integer\n  if v.kind == \"a\" then\n    return 1\n  elseif v.kind == \"b\" then\n" ..
      "    return 2\n  end\nend\n", "missing_return")
  assert(has(e.msg, "with no `return`: there `v` may be `C`") and has(e.fix, "return where `v` is `C`, or end every path"), e.msg .. e.fix)
  local text = first_error("local function f(v: \"x\" | \"y\" | \"z\"): integer\n  if v == \"x\" then\n    return 1\n  end\nend\n", "missing_return")
  assert(has(text.msg, "there `v` may be `\"y\" | \"z\"`"), text.msg)
  -- Nothing is left out where the branch does not return, nor where the condition says nothing of a value.
  local plain = first_error("local function f(v: \"x\" | \"y\"): integer\n  if v == \"x\" then\n    print(v)\n  end\nend\n", "missing_return")
  assert(not has(plain.msg, "there `"), plain.msg)
  local number = first_error("local function f(n: integer): integer\n  if n > 1 then\n    return 1\n  end\nend\n", "missing_return")
  assert(not has(number.msg, "there `"), number.msg)
  -- A branch that takes a member and does not return leaves it.
  local taken = first_error("local function f(v: \"x\" | \"y\" | \"z\"): integer\n  if v == \"x\" then\n    print(v)\n  elseif v == \"y\" then\n" ..
      "    return 1\n  end\nend\n", "missing_return")
  assert(has(taken.msg, "there `v` may be `\"x\" | \"z\"`"), taken.msg)
end

local function test_a_field_that_no_name_is_near_is_told_with_the_fields_there_are()
  local opts = "local record Limits\n  timeout_ms?: integer\n  retries?: integer\nend\nlocal function take(o: Limits) print(o.retries) end\n"
  local e = first_error(opts .. "take({ timeout = 3 })\n", "literal_unknown")
  assert(has(e.fix, "`Limits` has `timeout_ms: integer?`; its other members: retries; write one of them, or declare `timeout` in `Limits`"), e.fix)
  local only = first_error("local record Limits\n  timeout_ms?: integer\nend\nlocal o: Limits = { timeout = 3 }\n", "literal_unknown")
  assert(only.fix == "`Limits` has `timeout_ms: integer?`; write one of them, or declare `timeout` in `Limits`", only.fix)
  local near = first_error(opts .. "take({ retrys = 3 })\n", "literal_unknown")
  assert(near.fix == "write `retries`, or declare `retrys` in `Limits`", near.fix)
  -- Only a field that the literal may still give is told, and a method is none.
  local given = first_error(opts .. "take({ retries = 1, zzzzzz = 3 })\n", "literal_unknown")
  assert(given.fix == "`Limits` has: timeout_ms; write one of them, or declare `zzzzzz` in `Limits`", given.fix)
  local all = first_error(opts .. "take({ retries = 1, timeout_ms = 2, zzzzzz = 3 })\n", "literal_unknown")
  assert(all.fix == "declare `zzzzzz` in `Limits`", all.fix)
  local method = first_error("local class K\n  gamma: integer\n  function run(self): integer return self.gamma end\nend\n" ..
      "local k: K = { gamma = 1, run = function(self: K): integer return self.gamma end }\nprint(k)\n", "literal_unknown")
  assert(method.fix == "declare `run` in `K`", method.fix)
end

local function test_two_tests_of_a_place_that_one_operator_decides_are_told_the_other_operator()
  local head = "local function f(k: string, b: boolean, j: string): boolean\n  return "
  local tail = "\nend\nprint(f(\"a\", true, \"b\"))\n"
  local e = first_error(head .. "k ~= \"a\" or k ~= \"b\"" .. tail, "enum_member")
  assert(e.fix == "write `and` in place of this `or`: `k` is never both texts, so one of the two tests is always true", e.fix)
  local both = first_error(head .. "k == \"a\" and \"b\" == k" .. tail, "enum_member")
  assert(both.fix == "write `or` in place of this `and`: `k` is one text, so the two tests are never both true", both.fix)
  local long = first_error(head .. "b or k ~= \"a\" or k ~= \"b\"" .. tail, "enum_member")
  assert(has(long.fix, "write `and` in place"), long.fix)
  -- Where the place is of a type that lacks the text, the operator is not at fault.
  local other = first_error("local function f(k: \"a\" | \"b\", b: boolean): boolean\n  return b or k ~= \"c\"\nend\nprint(f(\"a\", true))\n", "enum_member")
  assert(has(other.fix, "write `\"a\"` or `\"b\"`"), other.fix)
  local never = first_error("local function f(k: \"a\" | \"b\"): boolean\n  return k ~= \"a\" or k ~= \"c\"\nend\nprint(f(\"a\"))\n", "enum_member")
  assert(not has(never.fix, "in place"), never.fix)
  local gone = first_error("local function f(k: \"a\" | \"b\" | \"c\"): boolean\n  if k == \"c\" then return true end\n" ..
      "  return k ~= \"a\" or k ~= \"c\"\nend\nprint(f(\"a\"))\n", "enum_member")
  assert(not has(gone.fix, "in place"), gone.fix)
end

local function test_a_generic_call_that_lacks_an_argument_is_one_error_that_names_the_type_parameter()
  local twice = "local function twice<T is Numeric>(x: T): T\n  return x + x\nend\nprint(twice())\n"
  Programs.refused(twice, "arity")
  local e = first_error(twice, "arity")
  assert(has(e.fix, "pass the missing argument 1, `T is Numeric`"), e.fix)
  local second = first_error("local function pair<T>(n: integer, xs: {T}): T?\n  return xs[n]\nend\nlocal v = pair(1)\nprint(v)\n", "arity")
  assert(has(second.fix, "pass the missing argument 2, `{T}`"), second.fix)
end
