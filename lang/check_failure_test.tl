--- Tests of the calls that return a value or a failure, `(T) | (nil, E)`, in [`lang.check`]: the lists are told apart
--- by a first value that is `nil` or never nil, and a test of the first local narrows the others. Every program the
--- checker takes is also run.
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

local HEAD <const> = [[
local function parse(s: string): (integer) | (nil, string)
  local n = math.tointeger(tonumber(s))
  if n == nil then
    return nil, "not a number: " .. s
  end
  return n
end
local function flag(on: boolean): (boolean) | (nil, string)
  if on then
    return false
  end
  return nil, "off"
end
]]

local function stands(body: string, want: string)
  Programs.stands(HEAD .. body, want)
end

local function refused(body: string, codes: string)
  Programs.refused(HEAD .. body, codes)
end

local function type_of(body: string, name: string): string
  return Programs.type_of(HEAD .. body, name)
end

local function test_lists_told_apart_by_a_first_nil_are_declared()
  stands("local n, why = parse(\"4\")\nprint(n, why)\n", "4\tnil")
  -- A value at that position that may be nil tells nothing, nor one that stands for any type: [`lang.declarations_test`].
  -- Any position may tell the lists apart.
  Programs.stands("local function f(): (string, integer) | (string, nil, string)\n  return \"a\", nil, \"b\"\nend\n" ..
      "local _, n, e = f()\nif n == nil then\n  print(e)\nend\n", "b")
end

local function test_a_test_of_the_first_local_narrows_the_failure()
  refused("local n, why = parse(\"x\")\nprint(#why)\n", "nil_not_allowed")
  refused("local n, why = parse(\"4\")\nprint(n + 1)\n", "nil_not_allowed")
  stands("local n, why = parse(\"x\")\nif n == nil then\n  print(#why)\nelse\n  print(n + 1)\nend\n", "15")
  stands("local n, why = parse(\"4\")\nif n ~= nil then\n  print(n + 1)\nelse\n  print(#why)\nend\n", "5")
  stands("local n, why = parse(\"x\")\nif not n then\n  print(why)\nend\n", "not a number: x")
  stands("local n, why = parse(\"4\")\nif n then\n  print(n + 1)\nelse\n  print(why:upper())\nend\n", "5")
  stands("local function f(s: string): integer\n  local n, why = parse(s)\n  if n == nil then\n    error(why)\n  end\n  return n * 2\nend\nprint(f(\"3\"))\n", "6")
  assert(type_of("local n, why = parse(\"x\")\nif n == nil then\n  local seen = why\nend\n", "seen") == "string")
  assert(type_of("local n, why = parse(\"4\")\nif n ~= nil then\n  local seen = why\nend\n", "seen") == "nil")
  -- The wrong list is refused.
  refused("local n, why = parse(\"4\")\nif n ~= nil then\n  print(#why)\nend\n", "nil_not_allowed")
end

--- `e!` is `must(e)`: the value of a `(T) | (nil, E)` call, or a raise with its reason; on a value that may be nil,
--- the value. It reads on as a call does, and the failure list is no value without it.
--- `!` raises at nil alone, as `assert` does not: a `false` passes. So the value of a `(boolean) | (nil, E)` call, a
--- `boolean?` and a map read of booleans are taken with `!`, and `v!` narrows `v` as `v ~= nil` does.
local function test_a_must_passes_false()
  stands("print(flag(true)!)\n", "false")
  stands("local ok, why = pcall(function(): boolean\n  local v = flag(false)!\n  return v\nend)\nprint(ok, why)\n", "false\tt:15: off")
  assert(type_of("local seen = flag(true)!\n", "seen") == "boolean")
  stands("local t: {string: boolean} = { a = false }\nprint(t[\"a\"]!)\n", "false")
  stands("local function f(v: boolean?): boolean\n  v!\n  return v\nend\nprint(f(false))\n", "false")
  stands("local function take(v: boolean?): boolean\n  return v!\nend\nlocal ok, why = pcall(take, nil)\n" ..
      "print(ok, tostring(why):find(\"the value before `!` is nil\", 1, true) ~= nil)\n", "false\ttrue")
  -- A failure told by `false` is no failure to `!`, which would pass it: the lists are refused as `!` cannot tell them apart.
  Programs.says("local function put(on: boolean): (true) | (false, string)\n  if on then\n    return true\n  end\n" ..
      "  return false, \"off\"\nend\nlocal done = put(true)!\nprint(done)\n", "alternatives_as_value", "`put(true)!` tells none of them apart",
    "`local ok, why = put(true)`")
end

local function test_a_must_takes_the_value_or_raises()
  stands("local n: integer = parse(\"4\")!\nprint(n + 1)\n", "5")
  stands("print(parse(\"4\")! * 2, parse(\"7\")! + 1)\n", "8\t8")
  stands("local t: {string: integer} = { a = 1 }\nprint(t[\"a\"]! + 1)\n", "2")
  stands("local ok, why = pcall(function(): integer return parse(\"x\")! end)\n" ..
      "print(ok, tostring(why):find(\"not a number: x\", 1, true) ~= nil)\n", "false\ttrue")
  assert(type_of("local seen = parse(\"4\")!\n", "seen") == "integer")
  -- the first value alone is optional, so it is tested before it is used
  refused("print(parse(\"4\") + 1)\n", "nil_not_allowed")
  assert(type_of("local text = parse(\"4\")\n", "text") == "integer?")
  stands("local n = parse(\"x\")\nif n == nil then\n  n = parse(\"4\")!\nend\nprint(n + 1)\n", "5")
  stands("assert(parse(\"4\"), \"not a number\")\nprint(assert(parse(\"4\") and parse(\"5\")))\n", "5")
  -- lists told apart by `false` keep no value alone
  refused("local function g(): (true, integer) | (false, string)\n  return true, 1\nend\nlocal v = g()\nprint(v)\n",
    "alternatives_as_value")
end

local function test_each_form_of_the_test_narrows()
  stands("local n, why = parse(\"x\")\nif nil == n then\n  print(#why)\nend\n", "15")
  stands("local n, why = parse(\"4\")\nassert(n ~= nil)\nprint(n + 1)\n", "5")
  stands("local n, why = parse(\"4\")\nassert(n)\nprint(n + 1)\n", "5")
  stands("local n, why = parse(\"4\")\nprint(n and (n + 1))\n", "5")
  stands("local n, why = parse(\"x\")\nwhile n == nil do\n  print(#why)\n  break\nend\n", "15")
end

local function test_a_member_that_may_be_nil_or_false_in_a_union_tells_nothing()
  -- An alias inside a union is read through: `A | string` may be nil, and `Flag | string` false.
  local r = Programs.run("local type A = integer?\nlocal function f(): (A | string) | (nil, string)\n  return nil\nend\n")
  assert(table.concat(r.before, " ") == "lists_overlap", table.concat(r.before, " "))
  refused("local type Flag = boolean\nlocal function g(on: boolean): (Flag | string) | (nil, string)\n  if on then\n" ..
      "    return false\n  end\n  return nil, \"x\"\nend\nlocal v, why = g(true)\nif not v then\n  print(#why)\nend\n",
    "condition_type nil_not_allowed")
end

local function test_three_lists_are_tied_by_the_one_that_is_nil()
  local head = "local function f(k: integer): (true, integer) | (false, string) | (nil, string)\n" ..
    "  if k == 1 then\n    return true, 1\n  elseif k == 2 then\n    return false, \"c\"\n  end\n  return nil, \"no\"\nend\n"
  Programs.stands(head .. "local v, why = f(3)\nif v == nil then\n  print(#why)\nelse\n  print(v, why)\nend\n", "2")
  assert(Programs.type_of(head .. "local v, why = f(1)\nif v ~= nil then\n  local seen = why\nend\n", "seen") == "integer | string")
  -- `false` is a value of the second list, so a test of truth leaves two lists where it fails.
  Programs.refused(head .. "local v, why = f(3)\nif v then\n  print(why + 1)\nelse\n  print(#why)\nend\n", "condition_type")
end

local function test_a_function_that_assigns_a_local_leaves_it_untied()
  refused("local n, why = parse(\"x\")\nlocal function poke()\n  why = nil\nend\npoke()\nif n == nil then\n  print(#why)\nend\n",
    "nil_not_allowed")
end

local function test_a_first_value_that_may_be_false_is_told_by_nil_and_not_by_truth()
  -- `if v` would take `false` for the failure, so it tells nothing; `v == nil` does.
  refused("local v, why = flag(false)\nif not v then\n  print(#why)\nend\n", "condition_type nil_not_allowed")
  stands("local v, why = flag(false)\nif v == nil then\n  print(#why)\nelse\n  print(v)\nend\n", "3")
  stands("local v, why = flag(true)\nif v ~= nil then\n  print(v)\nend\n", "false")
end

--- A call of one plain function has the function's own lists whatever it is given: an argument of a refused type, an
--- error of its own, still leaves the locals tied (cosmic/json.tl's [`cosmic.json.Check.changed`] reads a `{any: any}`).
local function test_an_argument_of_a_refused_type_keeps_a_plain_call_tied()
  local body = "local function g(n: integer): (integer) | (nil, string)\n  local bad: Nope = n\n  local v, why = f(bad)\n" ..
    "  if v == nil then\n    return nil, why\n  end\n  return v\nend\nlocal a, b = g(1)\nprint(a, b)\n"
  local r = Programs.run("local function f(x: integer): (integer) | (nil, string)\n  return x\nend\n" .. body)
  -- The refused type is its one error: no `return_arity` of `why`, which the tie shows is a `string`.
  assert(table.concat(r.before, " ") == "unknown_type" and Programs.codes(r) == "", table.concat(r.before, " ") .. " | " ..
      Programs.codes(r))
end

local function test_an_assignment_to_a_local_ends_the_tie()
  refused("local n, why = parse(\"x\")\nwhy = nil\nif n == nil then\n  print(#why)\nend\n", "nil_not_allowed")
  refused("local n, why = parse(\"x\")\nn = nil\nif n == nil then\n  print(#why)\nend\n", "nil_not_allowed")
end

local function test_a_nil_is_told_from_true_by_a_test_against_nil()
  Programs.stands("local function f(on: boolean): (true, integer) | (nil, string)\n  if on then\n    return true, 1\n  end\n" ..
      "  return nil, \"no\"\nend\nlocal ok, v = f(true)\nif ok ~= nil then\n  print(v + 1)\nelse\n  print(#v)\nend\n", "2")
end

--- Where Lua keeps the first value alone (one name, an operand, an argument before the last, a parenthesized call), a
--- call whose lists are told apart by a nil first value gives the optional of that value, and the failure is dropped:
--- [`ValueLists.kept_value`].
local function test_each_place_that_keeps_the_first_value_alone_takes_its_optional()
  -- A method call.
  local tool = "local class Tool\n  function run(self, s: string): (integer) | (nil, string)\n    return parse(s)\n  end\nend\n" ..
    "local t: Tool = {}\n"
  assert(type_of(tool .. "local got = t:run(\"4\")\n", "got") == "integer?")
  stands(tool .. "local got = t:run(\"4\")\nprint(got)\n", "4")
  refused(tool .. "print(t:run(\"4\") + 1)\n", "nil_not_allowed")
  -- A parenthesized call.
  assert(type_of("local got = (parse(\"4\"))\n", "got") == "integer?")
  -- An assignment to a name declared before.
  stands("local got: integer? = 1\ngot = parse(\"x\")\nprint(got)\n", "nil")
  refused("local got = 1\ngot = parse(\"x\")\nprint(got)\n", "nil_not_allowed")
  -- Three lists: one value and two failures, told apart by nil. Where two lists have a value, none is kept.
  local three = "local function f(k: integer): (integer) | (nil, string) | (nil, nil, integer)\n" ..
    "  if k == 1 then\n    return 1\n  elseif k == 2 then\n    return nil, \"c\"\n  end\n  return nil, nil, 3\nend\n"
  assert(Programs.type_of(three .. "local v = f(1)\n", "v") == "integer?")
  Programs.stands(three .. "local v = f(3)\nprint(v)\n", "nil")
  Programs.refused("local function f(k: integer): (true, integer) | (false, string) | (nil, string)\n  if k == 1 then\n" ..
      "    return true, 1\n  end\n  return nil, \"no\"\nend\nlocal v = f(1)\nprint(v)\n", "alternatives_as_value")
  -- The call before the last argument.
  stands("local function show(n: integer?, s: string)\n  print(n, s)\nend\nshow(parse(\"4\"), \"x\")\n", "4\tx")
  refused("local function show(n: integer, s: string)\n  print(n, s)\nend\nshow(parse(\"4\"), \"x\")\n", "nil_not_allowed")
  -- The optional is narrowed by a return at nil.
  stands("local function f(s: string): integer\n  local n = parse(s)\n  if n == nil then\n    return 0\n  end\n" ..
      "  return n + 1\nend\nprint(f(\"4\"), f(\"x\"))\n", "5\t0")
  -- A declared type takes the optional, or says that nil is left over.
  stands("local got: integer? = parse(\"4\")\nprint(got)\n", "4")
  refused("local got: integer = parse(\"4\")\nprint(got)\n", "nil_not_allowed")
  -- A `<close>` local, which is never nil: `!` raises where nothing was opened, and a test narrows.
  local closer = "local class C\n  function __close(self)\n    print(\"closed\")\n  end\nend\n" ..
    "local function open(on: boolean): (C) | (nil, string)\n  if on then\n    local c: C = {}\n    return c\n  end\n" ..
    "  return nil, \"off\"\nend\n"
  Programs.stands(closer .. "do\n  local c <close> = open(true)!\n  print(\"held\")\nend\n", "held,closed")
  Programs.stands(closer .. "local c = open(false)\nif c ~= nil then\n  local held <close> = c\nend\nprint(c == nil)\n", "true")
  Programs.says(closer .. "local c <close> = open(false)\n", "close_not_closable", "which may be nil", "`open(false)!`")
end

local function test_a_call_that_may_fail_is_no_statement()
  refused("parse(\"x\")\n", "failure_ignored")
  refused("local function f(): (true, integer) | (false, string)\n  return true, 1\nend\nf()\n", "failure_ignored")
  -- Discarding both values says so on purpose, and binding them is how the failure is read.
  stands("local _, _ = parse(\"x\")\nprint(\"on\")\n", "on")
  stands("local _, _ = pcall(error, \"x\")\nprint(\"on\")\n", "on")
  -- One name that nothing reads drops the failure as the statement does.
  Programs.says(HEAD .. "local _ = parse(\"x\")\n", "failure_ignored", "given to `_` alone", "`local v, why = parse(\"x\")`")
  refused("local _: integer? = nil\n_ = parse(\"x\")\n", "failure_ignored")
  refused("local _n = parse(\"x\")\n", "failure_ignored")
  refused("local _: integer? = parse(\"x\")\n", "failure_ignored")
  refused("local _ = pcall(error, \"x\")\n", "failure_ignored")
  refused("local _n: integer? = nil\n_n = parse(\"x\")\n", "failure_ignored")
  -- An unused name is told the discard that stands, not a name that would be refused.
  local warnings = Programs.run(HEAD .. "local unread = parse(\"x\")\n").result.warnings
  local warned = warnings[#warnings]
  assert(warned ~= nil and warned.fix:find("`local _, _ = parse(\"x\")`", 1, true) ~= nil, if warned ~= nil then warned.fix else "none" end)
  -- A name that is read keeps the value, and a call of one list has no failure to drop.
  stands("local _n = parse(\"4\")\nprint(_n)\n", "4")
  stands("local _: integer? = nil\n_ = parse(\"4\")\nprint(_)\n", "4")
  stands("local function g(): integer\n  return 1\nend\nlocal _ = g()\nprint(\"on\")\n", "on")
  stands("local _ = assert(parse(\"4\"))\nprint(\"on\")\n", "on")
  -- A call of one list is a statement as before.
  stands("local function g(): integer\n  print(\"g\")\n  return 1\nend\ng()\n", "g")
end

--- A call in parentheses or before the last value keeps its first value alone, and a name that nothing reads after it drops
--- that as a name of its own does.
local function test_one_unread_name_drops_no_failure_beside_another_value()
  Programs.says(HEAD .. "local _ = (parse(\"x\"))\n", "failure_ignored", "`parse(\"x\")` answers one of 2 lists",
    "`local v, why = parse(\"x\")`")
  refused("local _ = ((parse(\"x\")))\n", "failure_ignored")
  refused("local _, x = parse(\"x\"), 1\nprint(x)\n", "failure_ignored")
  refused("local x, _ = 1, (parse(\"x\"))\nprint(x)\n", "failure_ignored")
  refused("local _, _n = parse(\"x\"), (flag(true))\n", "failure_ignored failure_ignored")
  refused("local x, _ = 1, parse(\"x\")\nprint(x)\n", "failure_ignored")
  refused("local x, _m: integer, integer? = 1, nil\nx, _m = 2, parse(\"x\")\nprint(x)\n", "failure_ignored")
  refused("local _: integer? = nil\n_ = (parse(\"x\"))\n", "failure_ignored")
  refused("local _: integer? = nil\nlocal x = 0\nx, _ = 1, (parse(\"x\"))\nprint(x)\n", "failure_ignored")
  -- A read before the assignment reads another value.
  refused("local _n: integer? = 1\nprint(_n)\n_n = parse(\"x\")\n", "failure_ignored")
  refused("local _n: integer? = 1\nfor _ = 1, 2 do\n  print(_n)\nend\nfor _ = 1, 2 do\n  _n = parse(\"x\")\nend\n", "failure_ignored")
  refused("for _ = 1, 2 do\n  local _n: integer? = 1\n  print(_n)\n  _n = parse(\"x\")\nend\n", "failure_ignored")
  -- An `if` expression, the right of `or`, and `or nil` hand on what the call inside them kept.
  refused("local n = 1\nlocal _ = if n > 0 then parse(\"x\") else 1 end\n", "failure_ignored")
  refused("local n = 1\nlocal _ = if n > 0 then 1 elseif n > -1 then (parse(\"x\")) else parse(\"y\") end\n", "failure_ignored failure_ignored")
  refused("local _ = parse(\"x\") or nil\n", "failure_ignored")
  refused("local _ = parse(\"x\") or parse(\"y\")\n", "failure_ignored")
  stands("local n = 1\nlocal _n = if n > 1 then parse(\"x\") else 1 end\nprint(_n)\n", "1")
  -- One that a later statement, the next pass of a loop or a function reads is kept.
  stands("local _, x = parse(\"x\"), 1\nprint(_, x)\n", "nil\t1")
  stands("local _n: integer? = 1\nprint(_n)\n_n = parse(\"x\")\nprint(_n)\n", "1,nil")
  stands("local _n: integer? = 1\nfor _ = 1, 2 do\n  print(_n)\n  _n = parse(\"x\")\nend\n", "1,nil")
  stands("local _n: integer? = 1\nlocal function show()\n  print(_n)\nend\n_n = parse(\"4\")\nshow()\n", "4")
  -- A named value, and a value of its own, drop nothing unseen; nor does one name for each value.
  stands("local x, _, _ = 1, parse(\"x\")\nprint(x)\n", "1")
  stands("local n, _ = parse(\"4\"), 1\nprint(n)\n", "4")
  stands("local _ = (parse(\"4\") or 1)\nprint(\"on\")\n", "on")
end

local function test_the_fix_names_a_binding_the_checker_takes()
  -- A method call, a protected call and a resumed coroutine are held alike.
  Programs.says("local class Tool\n  function run(self): (integer) | (nil, string)\n    return 1\n  end\nend\n" ..
      "local t: Tool = {}\nt:run()\n", "failure_ignored", "`t:run()` answers one of 2 lists", "`local v, why = t:run()`")
  Programs.says("local function f(): integer\n  return 1\nend\npcall(f)\n", "failure_ignored", nil, "`local _, _ = pcall(f)`")
  Programs.says("local c = coroutine.create(function(): integer\n  return 1\nend)\ncoroutine.resume(c)\n", "failure_ignored")
  -- Three values are named one by one, and a call too long to show whole is spelled by its callee.
  Programs.says("local function f(): (true, integer, string) | (false, string)\n  return true, 1, \"x\"\nend\nf()\n",
    "failure_ignored", nil, "`local ok, why, v3 = f()`")
  Programs.says("local function f(a: integer, b: integer, c: integer, d: integer): (integer) | (nil, string)\n  return a\n" ..
      "end\nf(1111111111111, 2222222222222, 3333333333333, 4444444444444)\n", "failure_ignored", nil, "`local _, _ = f(...)`")
  -- What the fix names stands.
  stands("local ok, why, v3 = pcall(function(): (integer, string)\n  return 1, \"x\"\nend)\nprint(ok, v3)\n", "true\tx")
end

local function test_a_failure_with_a_text_of_its_own_is_read_by_tostring()
  -- A class with a `__tostring`, as a [`cosmic.failure`] is, is no string: where one is wanted, the fix reads its text.
  local class = "local class F\n  message: string\n  function __tostring(self): string\n    return self.message\n" ..
    "  end\nend\nlocal why: F = { message = \"gone\" }\n"
  Programs.says(class .. "local s: string = why\nprint(s)\n", "not_assignable", nil, "`tostring(why)`")
  Programs.says(class .. "local function take(s: string?)\n  print(s)\nend\ntake(why)\n", "not_assignable", nil,
    "`tostring(why)`")
  Programs.says(class .. "print(\"x: \" .. why)\n", "operand_type", nil, "`tostring(why)`")
  Programs.stands(class .. "local s: string = tostring(why)\nprint(\"x: \" .. s)\n", "x: gone")
end

local function test_assert_passes_the_list_that_is_no_failure()
  -- `assert` raises at a nil or false first value, so what it returns is the one list whose first value is neither.
  assert(type_of("local n = assert(parse(\"4\"))\n", "n") == "integer")
  stands("print(assert(parse(\"4\")) + 1)\n", "5")
  local pair = "local function pair(on: boolean): (true, integer) | (false, string)\n  if on then\n    return true, 3\n" ..
    "  end\n  return false, \"off\"\nend\n"
  Programs.stands(pair .. "local ok, v = assert(pair(true))\nprint(ok, v + 1)\n", "true\t4")
  -- The failure is what it raises.
  stands("local ok, raised = pcall(function()\n  local _ = assert(parse(\"x\"))\nend)\nprint(ok, raised)\n",
    "false\tt:15: not a number: x")
  -- Where the value of the list that is no failure may be false, `assert` would raise at it too: no list passes.
  Programs.says(HEAD .. "local f = assert(flag(true))\nprint(f)\n", "alternatives_as_value", "`assert` tells none of them apart",
    "`local v, why = flag(true)`")
  -- A list whose first value may be true or false (a `boolean`) may pass `assert` as well: none is chosen.
  Programs.says("local function f(on: boolean): (integer, true) | (boolean, false)\n  if on then\n    return 1, true\n" ..
      "  end\n  return true, false\nend\nlocal a = assert(f(false))\nprint(a)\n", "alternatives_as_value",
    "`assert` tells none of them apart")
  -- In `assert(x, f())`, `x` is what `assert` tests: the call is no value there.
  refused("print(assert(true, parse(\"x\")))\n", "alternatives_as_value")
end

local function test_a_call_that_may_fail_is_passed_whole_where_every_value_is_any()
  -- `print` takes whichever list the call returns, the failure included, so none is dropped.
  stands("print(parse(\"4\"))\n", "4")
  stands("print(parse(\"x\"))\n", "nil\tnot a number: x")
  stands("print(select(2, parse(\"x\")))\n", "not a number: x")
  stands("local function show(...: any)\n  print(...)\nend\nshow(1, parse(\"4\"))\nshow(2, parse(\"x\"))\n",
    "1\t4,2\tnil\tnot a number: x")
  -- Where it is not the last argument, the first value alone is kept, as an optional.
  stands("print(parse(\"4\"), 1)\n", "4\t1")
  -- Where the lists differ in length and the parameters are counted, one of them does not fit.
  refused("print(tostring(parse(\"4\")))\n", "alternatives_as_value")
end

--- The lists of a last value stand after the values before it, for the names given and for the values returned.
local function test_a_last_value_of_several_lists_after_another_value_keeps_its_place()
  refused("local x, v = 1, parse(\"7\")\nif v ~= nil then\n  print(v:upper(), x)\nend\n", "not_indexable")
  stands("local x, v, why = 1, parse(\"7\")\nif v ~= nil then\n  print(v + x, why)\nend\n", "8\tnil")
  refused("local x, v = \"\", 0\nx, v = 1, parse(\"7\")\nprint(x, v)\n", "not_assignable nil_not_allowed")
  stands("local v: integer? = 0\nlocal x = 1\nx, v = 1, parse(\"7\")\nprint(x, v)\n", "1\t7")
  refused("local function f(): (integer) | (nil, string)\n  return \"text\", parse(\"7\")\nend\nprint(f())\n", "not_assignable")
  refused("local function f(): (string, integer) | (string, nil, string)\n  return 1, parse(\"7\")\nend\nprint(f())\n", "not_assignable")
  stands("local function f(): (string, integer) | (string, nil, string)\n  return \"text\", parse(\"7\")\nend\nprint(f())\n", "text\t7")
end
