--- Tests of `{any: any}`, the type of a table nothing is known of ([`lang.types.Types.any_table`]): each table is one, it
--- is read alone, each key and each value read of it is `any`, and a value of `any` is tested for it with `is`. With them,
--- how a function type picks among the overloads of a function read as a value. Every program the checker takes is also run.
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

--- A reader of any table: how many of its keys are strings, and the sum of its integers.
local COUNT <const> = [[
local function count(v: any): string
  if not v is {any: any} then return "none" end
  local names, sum = 0, 0
  for k, x in pairs(v) do
    if k is string then names = names + #k end
    if x is integer then sum = sum + x end
  end
  return tostring(names) .. "/" .. tostring(sum) .. "/" .. tostring(rawlen(v))
end
]]

local function test_a_value_of_any_is_tested_for_a_table_and_walked()
  Programs.stands(COUNT .. "local record R\n  ab: integer\nend\nlocal r: R = { ab = 2 }\nlocal list: {integer} = { 3, 4 }\n" ..
      "local m: {string: integer} = { x = 5 }\nprint(count(r))\nprint(count(list))\nprint(count(m))\nprint(count(7))\nprint(count(nil))\n",
    "2/2/0,0/7/2,1/5/0,none,none")
end

local function test_a_read_takes_any_key_and_gives_any()
  Programs.stands("local function at(t: {any: any}, key: string): string\n  local got = t[key]\n  return if got is string then got " ..
      "elseif t[1] is integer then \"first\" else \"no\" end\nend\nprint(at({ a = \"x\" }, \"a\"))\nprint(at({ 1 }, \"a\"))\nprint(at({}, \"a\"))\n",
    "x,first,no")
  Programs.says("local function f(t: {any: any}): string\n  return t[\"a\"]\nend\nprint(f({}))\n", "any_use")
end

local function test_every_table_is_below_it_and_no_other_value_is()
  Programs.stands("local function size(t: {any: any}): integer return rawlen(t) end\nlocal record R\n  n: integer\nend\n" ..
      "local class C\n  n: integer\n  function get(self): integer return self.n end\nend\nlocal r: R = { n = 1 }\n" ..
      "local function make(): C return { n = 2 } end\nlocal list: mut {string} = { \"a\", \"b\" }\n" ..
      "print(size(r), size(make()), size(list), size({ 1, 2, 3, x = {}, [{}] = { 1 } }))\n", "0\t0\t2\t3")
  for _, value in ipairs({ "1", "\"s\"", "nil", "print" }) do
    local codes = Programs.codes_of("local function size(t: {any: any}): integer return rawlen(t) end\nprint(size(" .. value .. "))\n")
    assert(codes ~= "", value .. " is taken for a table")
  end
end

--- Lua raises where a key is nil or NaN, so a literal's key is neither.
local function test_a_literals_key_is_never_nil_nor_nan()
  local size = "local function size(t: {any: any}): integer return rawlen(t) end\nlocal function maybe(n: integer): string? return if n > 1 then \"a\" else nil end end\n"
  Programs.refused(size .. "print(size({ [maybe(1)] = 1 }))\n", "nil_not_allowed")
  Programs.refused(size .. "print(size({ [0 / 0] = 1 }))\n", "float_key")
  Programs.refused(size .. "local function g(v: number | string): integer return size({ [v] = 1 }) end\nprint(g(1))\n", "float_key")
  Programs.refused(size .. "local function g<T>(v: T): integer return size({ [v] = 1 }) end\nprint(g(1))\n", "bound_unmet")
  Programs.stands(size .. "local function g<T is Key>(v: T): integer return size({ [v] = 1 }) end\nprint(g(1))\n", "1")
  Programs.stands(size .. "print(size({ [maybe(2)!] = 1, [1] = 2, [true] = 3, [1.5] = 4, [-1.5] = 5, [{}] = 6, [size] = 7 }))\n", "1")
end

local function test_it_is_never_written()
  Programs.says("local function f(t: {any: any})\n  t[\"a\"] = 1\nend\nf({})\n", "view_written any_use")
  -- `any` keys nothing else, and what is `mut` is written
  for _, wrong in ipairs({ "mut {any: any}", "{any: string}", "{any?: any}" }) do
    local r = Programs.run("local function f(t: " .. wrong .. ")\n  print(t)\nend\nprint(f)\n")
    assert(#r.before > 0 or #r.errors > 0, wrong .. " is taken")
  end
  -- a table read through it is no `mut` one of another type
  Programs.refused("local function f(t: {any: any}): {string: any}\n  return t\nend\nprint(f({}))\n", "invariant_mut")
end

local function test_next_and_rawget_read_it()
  Programs.stands("local function f(t: {any: any})\n  for k, v in next, t do\n    if k is string and v is integer then print(k, v) end\n" ..
      "  end\n  local got = rawget(t, \"a\")\n  if got is integer then print(got) end\nend\nf({ a = 1 })\n", "a\t1,1")
end

local function test_a_place_of_a_function_type_picks_the_overload_that_fits_it()
  Programs.stands("local swap: function(s: string, pattern: string, repl: string): (string, integer) = string.gsub\n" ..
      "print(swap(\"aa\", \"a\", \"b\"))\n", "bb\t2")
  -- a parameter declared `any` takes the function whole
  Programs.stands("local function kind(v: any): string return type(v) end\nprint(kind(string.gsub))\n", "function")
  Programs.refused("local f = string.gsub\nprint(f)\n", "overload_value")
  Programs.refused("local f: function(s: boolean): string = string.gsub\nprint(f)\n", "overload_value")
end
