--- Tests of the protected calls and of the locals bound to the lists of one call in [`lang.check`]: `pcall` and `xpcall`
--- return the tagged lists of a call that returned and one that raised, and a test of the first local narrows the
--- others. Every program the checker takes is also run as the Lua [`lang.codegen`] writes ([`Programs.execute`]); a
--- program that would fail at run time if a rule had a hole is held refused beside the one that stands.
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

local HEAD <const> = [[
local function either(win: boolean): (true, integer) | (false, string)
  if win then
    return true, 1
  end
  return false, "lost"
end
local function triple(): (true, integer, string) | (false, string)
  return true, 1, "x"
end
]]

--- [`Programs.stands`] of `body` after the head.
local function stands(body: string, want: string)
  Programs.stands(HEAD .. body, want)
end

--- [`Programs.refused`] of `body` after the head.
local function refused(body: string, codes: string)
  Programs.refused(HEAD .. body, codes)
end

--- [`Programs.type_of`] of `body` after the head.
local function type_of(body: string, name: string): string
  return Programs.type_of(HEAD .. body, name)
end

-- pcall and xpcall ------------------------------------------------------------------------------------------------

local function test_pcall_answers_the_values_of_the_call_or_the_error()
  stands("local function f(n: integer): integer\n  return n + 1\nend\nlocal okay, v = pcall(f, 1)\nif okay then\n  print(v)\nelse\n  print(\"raised\")\nend\n", "2")
  stands("local function f(n: integer): integer\n  error(\"boom\")\nend\nlocal okay, v = pcall(f, 1)\nif okay then\n  print(v)\nelse\n  print(\"raised\")\nend\n",
    "raised")
  assert(type_of("local function f(): string\n  return \"a\"\nend\nlocal okay, v = pcall(f)\n", "okay") == "boolean")
  assert(type_of("local function f(): string\n  return \"a\"\nend\nlocal okay, v = pcall(f)\nif okay then\n  local seen = v\nend\n",
    "seen") == "string")
  -- A function that returns nothing, and one that returns two values.
  stands("local function g() end\nlocal okay, _ = pcall(g)\nprint(if okay then \"done\" else \"raised\" end)\n", "done")
  stands("local function h(): integer, string\n  return 1, \"x\"\nend\nlocal okay, n, s = pcall(h)\nif okay then\n  print(n, s)\nend\n",
    "1\tx")
  -- A function literal says what it returns.
  stands("local okay, v = pcall(function(): integer return 3 end)\nif okay then\n  print(v)\nelse\n  print(0)\nend\n", "3")
end

local function test_the_arguments_of_pcall_are_held_to_the_parameters_of_the_function()
  refused("local function f(n: integer): integer\n  return n\nend\nlocal okay, v = pcall(f, \"x\")\n", "overload_none")
  refused("local function f(n: integer): integer\n  return n\nend\nlocal okay, v = pcall(f)\n", "overload_none")
  refused("local function f(n: integer): integer\n  return n\nend\nlocal okay, v = pcall(f, 1, 2)\n", "overload_none")
  refused("local okay, v = pcall(7)\n", "overload_none")
  stands("local function f(a: string, b: integer): string\n  return a .. tostring(b)\nend\nlocal okay, v = pcall(f, \"n\", 2)\nprint(okay, v)\n", "true\tn2")
end

local function test_a_refused_protected_call_names_the_limits_of_the_overloads()
  local r = Programs.run(HEAD .. "local function many(): (integer, integer, integer, integer)\n  return 1, 2, 3, 4\nend\n" ..
      "local okay, v = pcall(many)\n")
  assert(#r.errors == 1 and r.errors[1].code == "overload_none", Programs.codes(r))
  local refusal = assert(r.errors[1], "the refusal of the call")
  assert(refusal.fix:find("`pcall` passes on at most 6 values", 1, true) ~= nil, refusal.fix)
  assert(refusal.fix:find("answers at most 3 values or any number of one type (`T...`)", 1, true) ~= nil, refusal.fix)
end

--- Each list of a union of value lists has its own tail: the one without may not answer more, and one later in the
--- union keeps its own.
local function test_each_list_of_a_union_has_its_own_tail()
  refused("local function f(): (true, integer...) | (false, string)\n  return false, \"e\", \"extra\"\nend\n" ..
      "local done, why = f()\nprint(done, why)\n", "return_arity")
  stands("local function f(): (false, string) | (true, integer...)\n  return true, 1, 2, 3\nend\n" ..
      "local won, a, b, c = f()\nprint(won, a, b, c)\n", "true\t1\t2\t3")
end

local function test_a_protected_call_takes_a_function_that_answers_any_number_of_one_type()
  stands("local function many(n: integer): integer...\n  return n, n + 1\nend\n" ..
      "local okay, a, b = pcall(many, 1)\nprint(okay, a, b)\n", "true\t1\t2")
  stands("local function many(): string...\n  return \"x\", \"y\"\nend\n" ..
      "local okay, a, b = xpcall(many, function(e: any): string return tostring(e) end)\nprint(okay, a, b)\n", "true\tx\ty")
end

--- A function that returns alternatives goes to `pcall` as it is: the call returns `true` before each of its lists, or
--- `false` and the error.
local function test_a_function_that_returns_alternatives_is_called_protected()
  local get = "local function get(n: integer): (integer) | (nil, string, integer)\n  if n > 0 then return n end\n" ..
    "  if n < 0 then error(\"boom\") end\n  return nil, \"none\", 7\nend\n"
  stands(get .. "print(pcall(get, 1))\nprint(pcall(get, 0))\nlocal okay, _ = pcall(get, -1)\nprint(okay)\n", "true\t1,true\tnil\tnone\t7,false")
  assert(type_of(get .. "local okay, v = pcall(get, 1)\nif okay then\n  local seen = v\nend\n", "seen") == "integer?")
  refused(get .. "local okay, v = pcall(get, 1)\nif okay then\n  local s: string = v\nend\n", "not_assignable")
  refused(get .. "local okay, v = pcall(get, \"x\")\n", "overload_none")
  refused(get .. "local okay, v = pcall(get)\n", "overload_none")
  refused(get .. "pcall(get, 1)\n", "failure_ignored")
  -- A literal says its lists too, and a handler returns the error.
  stands("local okay, v, why = pcall(function(): (integer) | (nil, string)\n  return nil, \"x\"\nend)\nprint(okay, v, why)\n",
    "true\tnil\tx")
  local handler = "local function handler(e: any): integer\n  return 9\nend\n"
  stands(get .. handler .. "print(xpcall(get, handler, 0))\nprint(xpcall(get, handler, -1))\n", "true\tnil\tnone\t7,false\t9")
  assert(type_of(get .. handler .. "local okay, v = xpcall(get, handler, 1)\nif not okay then\n  local seen = v\nend\n", "seen") ==
      "integer | string")
end

--- A refused call of a builtin with many overloads names the few that take as many arguments as it gives, counts the
--- rest, and says what `pcall` takes.
local function test_a_refused_protected_call_names_its_nearest_overloads_and_counts_the_rest()
  local r = Programs.run(HEAD .. "local function f(a: integer, b: integer): integer, integer, integer, integer\n" ..
      "  return a, b, a, b\nend\nlocal okay, v = pcall(f, 1, 2)\n")
  assert(#r.errors == 1 and r.errors[1].code == "overload_none", Programs.codes(r))
  local fix = assert(r.errors[1], "the refusal of the call").fix
  assert(fix:find("function<T, U>((function(T, U)), T, U)", 1, true) ~= nil, fix)
  assert(fix:find("too many arguments", 1, true) == nil, fix)
  assert(fix:find("; and %d+ more overloads? of `pcall` refused$") ~= nil, fix)
  assert(fix:find("takes a function that answers at most 3 values", 1, true) ~= nil, fix)
  assert(#fix < 1500, tostring(#fix))
end

local function test_a_protected_call_is_no_value_to_one_name_and_its_failure_is_untrusted_data()
  refused("local function f(): integer\n  return 1\nend\nlocal okay = pcall(f)\n", "alternatives_as_value")
  refused("local function f(): integer\n  return 1\nend\nlocal okay, why = pcall(f)\nlocal n: string = why\n", "any_use")
  refused("local function f(): integer\n  return 1\nend\nlocal okay, v = pcall(f)\nif okay then\n  print(v)\nelse\n  print(v .. \"\")\nend\n", "any_use")
  stands("local function f(): integer\n  return 1\nend\nlocal okay, v = pcall(f)\nif okay then\n  print(v)\nelse\n  print(tostring(v))\nend\n", "1")
end

local function test_xpcall_answers_what_the_message_handler_answers_on_failure()
  local head = "local function f(n: integer): integer\n  error(\"boom\")\nend\nlocal function handler(e: any): string\n  return \"handled\"\nend\n"
  stands(head .. "local okay, v = xpcall(f, handler, 1)\nif okay then\n  print(v)\nelse\n  print(v)\nend\n", "handled")
  assert(type_of(head .. "local okay, v = xpcall(f, handler, 1)\nif not okay then\n  local seen = v\nend\n", "seen") == "string")
  refused(head .. "local okay, v = xpcall(f, handler, \"x\")\n", "overload_none")
  -- A handler that raises leaves Lua's own string as the result, so the failure is not the handler's number.
  local raising = "local function risky(): integer\n  error(\"a\")\nend\nlocal function code(m: any): integer\n  error(\"handler dies\")\nend\n"
  local shown = type_of(raising .. "local okay, v = xpcall(risky, code)\nif not okay then\n  local seen = v\nend\n", "seen")
  assert(shown == "integer | string", shown)
  refused(raising .. "local okay, v = xpcall(risky, code)\nif not okay then\n  print(v + 1)\nend\n", "operand_type")
  stands(raising .. "local okay, v = xpcall(risky, code)\nprint(okay, v)\n", "false\terror in error handling")
end

-- locals bound to the lists of one call -------------------------------------------------------------------------

local TIED <const> = [[
local function coin(): boolean
  return true
end
local other_good, w = either(false)
]]

local function test_a_test_of_the_first_local_narrows_the_others_to_the_list_it_selects()
  refused("local good, v = either(true)\nprint(v + 1)\n", "operand_type")
  stands("local good, v = either(true)\nif good then\n  print(v + 1)\nelse\n  print(v .. \"!\")\nend\n", "2")
  stands("local good, v = either(false)\nif not good then\n  print(v .. \"!\")\nend\n", "lost!")
  stands("local good, v = either(true)\nprint(good and v + 1 == 2)\n", "true")
  stands("local good, v = either(true)\nassert(good)\nprint(v + 1)\n", "2")
  stands("local good, v = either(true)\nif good == true then\n  print(v + 1)\nend\nif good == false then\n  print(v .. \"!\")\nend\n", "2")
  stands("local good, v = either(false)\nif good ~= true then\n  print(v .. \"!\")\nend\n", "lost!")
  stands("local function f(): integer\n  local good, v = either(true)\n  if not good then\n    return 0\n  end\n  return v + 1\nend\nprint(f())\n", "2")
  assert(type_of("local good, v = either(true)\nif good then\n  local seen = v\nend\n", "seen") == "integer")
  assert(type_of("local good, v = either(true)\nif not good then\n  local seen = v\nend\n", "seen") == "string")
  -- The wrong list is refused.
  refused("local good, v = either(true)\nif good then\n  print(v .. \"!\")\nend\n", "concat_type")
  refused("local good, v = either(true)\nif not good then\n  print(v + 1)\nend\n", "operand_type")
end

local function test_the_locals_of_a_list_of_three_values_are_tied_too()
  stands("local good, n, s = triple()\nif good then\n  print(n + 1, s .. \"!\")\nend\n", "2\tx!")
  assert(type_of("local good, n, s = triple()\nif not good then\n  local seen = n\nend\n", "seen") == "string")
  assert(type_of("local good, n, s = triple()\nif not good then\n  local seen = s\nend\n", "seen") == "nil")
end

local function test_a_protected_call_ties_its_locals()
  local head = "local function f(n: integer): integer\n  return n + 1\nend\nlocal function handler(e: any): string\n  return \"handled\"\nend\n"
  stands(head .. "local good, v = pcall(f, 1)\nif good then\n  print(v + 1)\nend\n", "3")
  stands(head .. "local good, v = pcall(f, 1)\nif not good then\n  print(tostring(v))\nelse\n  print(v + 1)\nend\n", "3")
  refused(head .. "local good, v = pcall(f, 1)\nif not good then\n  print(v .. \"\")\nend\n", "any_use")
  refused(head .. "local good, v = pcall(f, 1)\nprint(v + 1)\n", "any_use")
  stands(head .. "local good, v = xpcall(f, handler, 1)\nif good then\n  print(v + 1)\nelse\n  print(v .. \"!\")\nend\n", "3")
  assert(type_of(head .. "local good, v = xpcall(f, handler, 1)\nif not good then\n  local seen = v\nend\n", "seen") == "string")
end

--- Lists may be told apart past their first value, and each value that some of them could not give tells them apart.
local function test_a_test_of_any_of_the_locals_narrows_the_others()
  local late = "local function late(n: integer): (string, true, integer) | (string, false)\n  if n > 0 then\n    return \"a\", true, n\n" ..
    "  end\n  return \"b\", false\nend\nlocal name, good, v = late(2)\n"
  stands(late .. "if good then\n  print(name, v + 1)\nend\n", "a\t3")
  assert(type_of(late .. "if not good then\n  local seen = v\nend\n", "seen") == "nil")
  refused(late .. "if good then\n  print(v .. \"!\")\nend\n", "concat_type")
  refused(late .. "name = \"c\"\nif good then\n  print(name, v + 1)\nend\n", "nil_not_allowed")
  refused(late .. "print(name, good, v + 1)\n", "nil_not_allowed")
  -- The failure may be tested in place of the value.
  local parse = "local function parse(s: string): (boolean) | (nil, string)\n  if s == \"\" then\n    return nil, \"empty\"\n  end\n" ..
    "  return s == \"y\"\nend\n"
  stands(parse .. "local v, why = parse(\"n\")\nif why ~= nil then\n  print(why)\nelse\n  print(not v)\nend\n", "true")
  assert(type_of(parse .. "local v, why = parse(\"\")\nif why == nil then\n  local seen = v\nend\n", "seen") == "boolean")
end

--- Each test rules lists out for the tests after it.
local function test_tests_of_two_locals_together_select_a_list()
  local three = "local function three(n: integer): (true, integer) | (false, true, string) | (false, false, number)\n  if n > 0 then\n" ..
    "    return true, n\n  elseif n == 0 then\n    return false, true, \"s\"\n  end\n  return false, false, 1.5\nend\n" ..
    "local a, b, c = three(0)\n"
  stands(three .. "if a then\n  print(b + 1)\nelseif b then\n  print(c .. \"!\")\nelse\n  print(c + 1)\nend\n", "s!")
  refused(three .. "if a then\n  print(b + 1)\nelseif b then\n  print(c + 1)\nend\n", "operand_type")
  -- The first list has a true value there too, so `b` alone does not say that `c` is a string.
  refused(three .. "if b then\n  print(c .. \"!\")\nend\n", "condition_type nil_not_allowed")
  -- What one branch rules out is not known after it.
  refused(three .. "if a then\n  print(b)\nend\nif b == true then\n  print(c .. \"!\")\nend\n", "nil_not_allowed")
  -- A protected call of a function that returns a value or a failure.
  local inner = "local function get(n: integer): (integer) | (nil, string)\n  if n > 0 then\n    return n\n  end\n  return nil, \"low\"\nend\n" ..
    "local good, v, why = pcall(get, 0)\n"
  stands(inner .. "if good then\n  if v == nil then\n    print(#why)\n  else\n    print(v + 1)\n  end\nend\n", "3")
  refused(inner .. "if v == nil then\n  print(#why)\nend\n", "nil_not_allowed")
end

local function test_an_assignment_to_any_of_the_locals_ends_the_tie()
  refused(TIED .. "local good, v = either(true)\ngood = coin()\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\nv = w\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\ngood, v = coin(), w\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\nv, good = w, true\nif good then\n  print(v + 1)\nend\n", "operand_type")
  -- A test before the assignment narrowed with the tie; after it the locals are tied to nothing.
  refused(TIED .. "local good, v = either(true)\nif good then\n  print(v + 1)\nend\ngood, v = other_good, w\nif good then\n  print(v + 1)\nend\n", "operand_type")
end

local function test_a_join_keeps_the_tie_only_where_no_path_assigned_a_local()
  stands(TIED .. "local good, v = either(true)\nif coin() then\n  print(\"x\")\nend\nif good then\n  print(v + 1)\nend\n", "x,2")
  refused(TIED .. "local good, v = either(true)\nif coin() then\n  v = w\nend\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\nif coin() then\n  good = other_good\nend\nif good then\n  print(v + 1)\nend\n", "operand_type")
  -- A test inside a branch narrows there, and the narrowing is gone after the branch.
  refused(TIED .. "local good, v = either(true)\nif coin() then\n  if not good then\n    return\n  end\nend\nprint(v + 1)\n", "operand_type")
end

local function test_an_assignment_of_all_the_locals_ties_them_again()
  stands(TIED .. "local good, v = either(true)\nif good then\n  print(v + 1)\nend\ngood, v = either(false)\nif not good then\n  print(v .. \"!\")\nend\n", "2,lost!")
  refused(TIED .. "local good, v = either(true)\nif not good then\n  return\nend\ngood, v = either(false)\nprint(v + 1)\n", "operand_type")
  -- A test before the assignment ruled out a list of the first call alone.
  refused(TIED .. "local good, v = either(true)\nif not good then\n  return\nend\ngood, v = either(false)\nif not good then\n  print(v + 1)\nend\n", "operand_type")
  -- Either call gives the same lists, so which of them ran does not matter; other lists are another tie.
  stands(TIED .. "local good, v = either(true)\nif coin() then\n  good, v = either(false)\nend\nif not good then\n  print(v .. \"!\")\nend\n", "lost!")
  local turned = "local function turned(): (true, string) | (false, integer)\n  return true, \"t\"\nend\n"
  refused(TIED .. turned .. "local good, v = either(true)\nif coin() then\n  good, v = turned()\nend\nif good then\n  print(v + 1)\nend\n", "operand_type")
  stands(TIED .. turned .. "local good, v = either(true)\ngood, v = turned()\nif good then\n  print(v .. \"!\")\nend\n", "t!")
  stands(TIED .. turned .. "local good, v = either(true)\nif not coin() then\n  good, v = turned()\n  return\nend\nif good then\n  print(v + 1)\nend\n", "2")
  -- One of them assigned after it, the two in another order, and a local a function assigns.
  refused(TIED .. "local good, v = either(true)\ngood, v = either(true)\nv = w\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\ngood, v = either(true)\nlocal function poke()\n  v = w\nend\npoke()\nif good then\n  print(v + 1)\nend\n", "operand_type")
  stands("for i = 1, 2 do\n  local good, v = either(i == 1)\n  for k = 1, 2 do\n    if good then\n      print(v + 1)\n    end\n    good, v = either(k == 1)\n  end\nend\n", "2,2,2")
end

--- A local keeps the view it is declared with, where the lists hold a `mut` one.
local function test_an_assignment_gives_a_tied_local_no_mut()
  local make = "local function make(): (mut {integer}) | (nil, string)\n  return {}\nend\nlocal list: {integer}? = nil\nlocal why: string? = nil\nlist, why = make()\n"
  refused(make .. "if why == nil then\n  list[1] = 1\nend\n", "view_written")
  stands(make .. "if why == nil then\n  print(#list)\nend\n", "0")
end

--- What is wrong in the body of an argument says nothing of what the call answers.
local function test_an_error_in_a_callback_leaves_the_locals_tied()
  local run = "local function run(f: function(): string): (integer) | (nil, string)\n  return #f()\nend\n"
  refused(run .. "local n, why = run(function(): string\n  local x: integer = \"s\"\n  return tostring(x)\nend)\nif n == nil then\n  print(why .. \"!\")\nend\n", "not_assignable")
end

--- A plain function returns the lists it declares whatever is wrong in its arguments, so the error is told alone.
local function test_an_error_in_an_argument_of_a_plain_function_leaves_the_locals_tied()
  local wait = "local function wait(n: integer): (true) | (nil, string)\n  if n > 9 then return nil, \"long\" end\n  return true\nend\n" ..
    "local function twice(n: integer): (true) | (nil, string)\n  "
  local rest = "\n  if ok == nil then return nil, why end\n  return true\nend\nprint(twice(1))\n"
  refused(wait .. "local ok, why = wait(n // 10 * 9)" .. rest, "mixed_operators")
  refused(wait .. "local ok, why = wait(1)\n  ok, why = wait(n // 10 * 9)" .. rest, "mixed_operators")
  refused(wait .. "local ok, why = wait(\"a\")" .. rest, "not_assignable")
  local waiter = "local class P\n  k: integer\n  function wait(self, n: integer): (true, nil) | (nil, string)\n" ..
    "    if n > self.k then return nil, \"long\" end\n    return true, nil\n  end\nend\n" ..
    "function P.new(k: integer): P\n  return { k = k }\nend\n"
  refused(waiter .. "local ok, why = P.new(1):wait(7 // 10 * 9)\nif not ok then print(#why) end\n", "mixed_operators")
  -- The type of a method's receiver may itself come of the argument refused: its lists are not known then.
  local box = "local class Box<T>\n  v: T\n  function get(self): (true, T) | (nil, nil)\n    return true, self.v\n  end\nend\n" ..
    "function Box.new<T>(v: T, w: T): Box<T>\n  print(w)\n  return { v = v }\nend\n"
  refused(box .. "local ok, v = Box.new(\"a\", 1):get()\nif ok then\n  if v ~= nil then print(v) end\nend\n", "not_assignable")
end

local function test_a_loop_keeps_the_tie_only_if_its_body_assigns_none_of_the_locals()
  stands(TIED .. "local good, v = either(true)\nfor i = 1, 2 do\n  if good then\n    print(v + i)\n  end\nend\n", "2,3")
  refused(TIED .. "local good, v = either(true)\nfor i = 1, 2 do\n  if good then\n    print(v + i)\n  end\n  v = w\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\nwhile coin() do\n  if good then\n    print(v + 1)\n  end\n  good = other_good\nend\n", "operand_type")
  -- A statement in a loop ties its locals again each time round.
  stands("for i = 1, 2 do\n  local good, v = either(i == 1)\n  if good then\n    print(v + 1)\n  else\n    print(v .. \"!\")\n  end\nend\n", "2,lost!")
end

local function test_a_function_that_assigns_a_local_leaves_it_untied()
  refused(TIED .. "local good, v = either(true)\nlocal function poke()\n  v = w\nend\npoke()\nif good then\n  print(v + 1)\nend\n", "operand_type")
  refused(TIED .. "local good, v = either(true)\nlocal function poke()\n  good = other_good\nend\npoke()\nif good then\n  print(v + 1)\nend\n", "operand_type")
  -- A function that only reads them sees them as they were when it was made, and a test inside it narrows.
  stands("local good, v = either(true)\nlocal function use(): integer\n  if good then\n    return v + 1\n  end\n  return 0\nend\nprint(use())\n", "2")
end

local function test_a_name_in_a_test_that_is_no_first_local_narrows_nothing()
  refused("local function lists(): (true, integer) | (false, string)\n  return true, 1\nend\nlocal good, v = lists()\nlocal again = good\nif again then\n  print(v + 1)\nend\n", "operand_type")
end
