--- Tests of coroutines in [`lang.check`] ([`lang/stdlib.d.tl`] declares them): what comes out of one is `any`, which a
--- test narrows, and nothing is sent in. Every program the checker takes is also run ([`Programs.execute`]).
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{}

local stands = Programs.stands
local refused = Programs.refused
local type_of = Programs.type_of

--- A coroutine that yields the length of `sent`, twice, then returns true.
local COUNTER <const> = [[
local sent = "abc"
local counter = coroutine.create(function(): boolean
  for _ = 1, 2 do
    coroutine.yield(#sent)
  end
  return true
end)
]]

local function test_resume_returns_what_was_yielded_or_returned_or_the_error()
  assert(type_of(COUNTER, "counter") == "Coroutine")
  stands(COUNTER .. "local function step(text: string)\n  sent = text\n  local ok, v = coroutine.resume(counter)\n" ..
      "  if ok then print(v) else print(\"raised\") end\nend\nstep(\"abc\")\nstep(\"de\")\nstep(\"\")\nprint(coroutine.status(counter))\n",
    "3,2,true,dead")
  stands("local boom = coroutine.create(function(): integer\n  error(\"no\")\nend)\n" ..
      "local ok, v = coroutine.resume(boom)\nif ok then print(v) else print(\"raised\") end\n", "raised")
  stands("local gen = coroutine.create(function(): string\n  coroutine.yield(1, 2)\n  return \"end\"\nend)\n" ..
      "print(coroutine.resume(gen))\nprint(coroutine.resume(gen))\n", "true\t1\t2,true\tend")
end

local function test_what_comes_out_is_any_until_a_test_narrows_it()
  local head = "local gen = coroutine.create(function() coroutine.yield(\"abc\") end)\nlocal ok, v = coroutine.resume(gen)\n"
  refused(head .. "if ok then\n  print(#v)\nend\n", "any_use")
  stands(head .. "if ok and v is string then\n  print(#v)\nend\n", "3")
end

--- A body with an optional or variadic parameter is a `function()`, so a value sent in would fill it whatever its type.
local function test_no_value_is_sent_in()
  local optional = "local function body(first?: string)\n  print(first)\nend\n"
  local variadic = "local function body(...: string)\n  print(...)\nend\n"
  for _, body in ipairs({ optional, variadic }) do
    stands(body .. "print(coroutine.resume(coroutine.create(body)))\n", if body == optional then "nil,true" else ",true" end)
    refused(body .. "print(coroutine.resume(coroutine.create(body), 5))\n", "arity")
    refused(body .. "local gen = coroutine.wrap(body)\ngen(5)\n", "arity")
    refused(body .. "for v in coroutine.wrap(body), 5 do\n  print(v)\nend\n", "arity")
  end
  refused("local c = coroutine.create(function(first: string) print(first) end)\nprint(c)\n", "overload_none")
  refused("local gen = coroutine.create(function()\n  local got = coroutine.yield(1)\n  print(got)\nend)\nprint(gen)\n", "value_count")
end

local function test_wrap_returns_a_function_that_gives_what_the_body_yields_and_returns()
  stands("local gen = coroutine.wrap(function()\n  coroutine.yield(1)\n  coroutine.yield(2)\nend)\nprint(gen())\nprint(gen())\nprint(gen())\n",
    "1,2,")
  assert(type_of("local gen = coroutine.wrap(function(): boolean return true end)\n", "gen") == "function(): any...")
end

local function test_close_status_and_running_are_typed_and_a_closed_coroutine_is_dead()
  stands(COUNTER .. "local _, _ = coroutine.resume(counter)\nprint(coroutine.status(counter))\n" ..
      "local closed, _ = coroutine.close(counter)\nprint(if closed then \"closed\" else \"failed\" end)\nprint(coroutine.status(counter))\n",
    "suspended,closed,dead")
  assert(type_of(COUNTER .. "local st = coroutine.status(counter)\n", "st") == "coroutine.Status")
  refused(COUNTER .. "if coroutine.status(counter) == \"sleeping\" then\nend\n", "enum_member")
  stands("local mine: Coroutine? = nil\nlocal made = coroutine.create(function()\n  mine = coroutine.running()\nend)\n" ..
      "local _, _ = coroutine.resume(made)\nprint(mine == made)\n", "true")
end
