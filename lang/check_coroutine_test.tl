--- Tests of Lua's own coroutines in [`lang.check`] ([`lang/stdlib.d.tl`] declares them): what goes in and out of one is
--- `any`, which a test narrows. Every program the checker takes is also run ([`Programs.execute`]).
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

local stands = Programs.stands
local refused = Programs.refused
local type_of = Programs.type_of

--- A coroutine that yields the length of each string it is sent, twice, then returns true.
local COUNTER <const> = [[
local counter = coroutine.create(function(...: any): boolean
  local sent = (...)
  for _ = 1, 2 do
    sent = coroutine.yield(if sent is string then #sent else -1 end)
  end
  return true
end)
]]

local function test_resume_sends_values_and_answers_what_was_yielded_or_returned_or_the_error()
  assert(type_of(COUNTER, "counter") == "Coroutine")
  stands(COUNTER .. "local function step(sent: any)\n  local ok, v = coroutine.resume(counter, sent)\n" ..
      "  if ok then print(v) else print(\"raised\") end\nend\nstep(\"abc\")\nstep(4)\nstep(\"\")\nprint(coroutine.status(counter))\n",
    "3,-1,true,dead")
  stands("local boom = coroutine.create(function(): integer\n  error(\"no\")\nend)\n" ..
      "local ok, v = coroutine.resume(boom)\nif ok then print(v) else print(\"raised\") end\n", "raised")
  -- A coroutine sent nothing, or several values.
  stands("local gen = coroutine.create(function(): string\n  print(coroutine.yield(1, 2))\n  return \"end\"\nend)\n" ..
      "print(coroutine.resume(gen))\nprint(coroutine.resume(gen, 3, 4))\n", "true\t1\t2,3\t4,true\tend")
end

local function test_what_goes_in_and_out_is_any_until_a_test_narrows_it()
  refused("local gen = coroutine.create(function() coroutine.yield(\"abc\") end)\nlocal ok, v = coroutine.resume(gen)\n" ..
      "if ok then\n  print(#v)\nend\n", "any_use")
  stands("local gen = coroutine.create(function() coroutine.yield(\"abc\") end)\nlocal ok, v = coroutine.resume(gen)\n" ..
      "if ok and v is string then\n  print(#v)\nend\n", "3")
  refused("local gen = coroutine.create(function()\n  local got: string = coroutine.yield(1)\n  print(got)\nend)\nprint(gen)\n", "any_use")
  -- A body that asks for a type would be given any value a `resume` sends.
  refused("local c = coroutine.create(function(first: string) print(first) end)\nprint(c)\n", "overload_none")
  refused("local c = coroutine.wrap(function(first: string) print(first) end)\nprint(c)\n", "overload_none")
end

local function test_wrap_answers_a_function_that_gives_what_the_body_yields_and_returns()
  stands("local gen = coroutine.wrap(function()\n  coroutine.yield(1)\n  coroutine.yield(2)\nend)\nprint(gen())\nprint(gen())\nprint(gen())\n",
    "1,2,")
  assert(type_of("local gen = coroutine.wrap(function(): boolean return true end)\n", "gen") == "function(...: any): any...")
end

local function test_close_status_and_running_are_typed_and_a_closed_coroutine_is_dead()
  stands(COUNTER .. "local _, _ = coroutine.resume(counter, \"abc\")\nprint(coroutine.status(counter))\n" ..
      "local closed, _ = coroutine.close(counter)\nprint(if closed then \"closed\" else \"failed\" end)\nprint(coroutine.status(counter))\n",
    "suspended,closed,dead")
  assert(type_of(COUNTER .. "local st = coroutine.status(counter)\n", "st") == "coroutine.Status")
  refused(COUNTER .. "if coroutine.status(counter) == \"sleeping\" then\nend\n", "enum_member")
  stands("local mine: Coroutine? = nil\nlocal made = coroutine.create(function()\n  mine = coroutine.running()\nend)\n" ..
      "local _, _ = coroutine.resume(made)\nprint(mine == made)\n", "true")
end
