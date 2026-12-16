--- [`Env.read`] takes a name [`Env.Name`] declares and refuses any other, while [`Env.get`] takes any.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Programs = require("lang.check_programs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" },
  { path = "cosmic/env.tl", letters = "r" } } }

--- The codes of the errors `source` has, checked against the tree's own cosmic.env.
local function codes_of(source: string): string
  local env = assert(Fs.read("cosmic/env.tl"))
  local run = Programs.standard(assert(Fs.read("lang/prelude.d.tl")), assert(Fs.read("lang/stdlib.d.tl")),
    'local Env = require("cosmic.env")\n' .. source, { ["cosmic.env"] = env })
  assert(#run.before == 0, table.concat(run.before, " "))
  return Programs.codes(run)
end

local function test_a_declared_name_is_read()
  assert(codes_of('local x: string? = Env.read("COSMIC_AUTO_BOOT")\n') == "")
end

local function test_a_misspelt_name_is_a_checker_error()
  assert(codes_of('local x = Env.read("COSMIC_AUTO_BOT")\n') == "enum_member")
end

local function test_a_name_of_a_program_outside_the_tree_is_read_by_get()
  assert(codes_of('local x: string? = Env.get("MY_OWN_SETTING")\n') == "")
end

--- A variable set is read back and handed to a child started after;
--- unset, it is gone. A name no variable can have is refused.
local function test_a_variable_set_here_is_read_and_unset()
  local name = "COSMIC_ENV_TEST_SET"
  assert(Env.set(name, "a value"))
  assert(Env.get(name) == "a value" and Env.all()[name] == "a value")
  assert(Env.set(name, nil))
  assert(Env.get(name) == nil and Env.all()[name] == nil)
  for _, bad in ipairs({ "", "A=B", "A\0B" }) do
    local ok, why = Env.set(bad, "x")
    assert(ok == nil and why.errno == sys.EINVAL, bad)
  end
  local ok, why = Env.set(name, "a\0b")
  assert(ok == nil and why.errno == sys.EINVAL)
end

--- A variable set for one call is put back after it, though the call
--- raises: one that was unset is unset again, one that was set keeps
--- its value, and what the call raised reaches the caller.
local function test_a_variable_set_for_one_call_is_put_back()
  local name = "COSMIC_ENV_TEST_WITH"
  assert(Env.set(name, nil))
  local seen: mut {string} = {}
  assert(Env.with(name, "inside", function() table.insert(seen, Env.get(name) or "unset") end))
  assert(seen[1] == "inside" and Env.get(name) == nil)
  assert(Env.set(name, "before"))
  local ran, raised = pcall(function()
    local _, _ = Env.with(name, nil, function()
      table.insert(seen, Env.get(name) or "unset")
      error("raised inside", 0)
    end)
  end)
  assert(not ran and raised == "raised inside", tostring(raised))
  assert(seen[2] == "unset" and Env.get(name) == "before")
end

local function test_a_chunk_environment_takes_the_globals_the_chunk_defines_and_leaves_its_values()
  local values: {string: integer} = { answer = 40 }
  local env = Env.chunk(values)
  local chunk = assert(load("result = answer + 2", "=env_test", "t", env))
  chunk()
  assert(tostring(env["result"]) == "42" and tostring(env["answer"]) == "40", tostring(env["result"]))
  assert(values["result"] == nil, "the chunk wrote into the table it was given")
end

local function test_a_chunk_environment_is_a_new_table_each_call()
  local values: {string: integer} = { answer = 40 }
  local env = Env.chunk(values)
  assert(not rawequal(Env.chunk(values), env), "two calls gave one table")
  local empty: {string: integer} = {}
  assert(next(Env.chunk(empty)) == nil)
end
