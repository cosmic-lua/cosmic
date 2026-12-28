--- [`Env.hide`] moves a variable's value out of the memory the process
--- started with, as another process reads it (/proc/<pid>/environ here,
--- KERN_PROCARGS2 on macOS) and keeps it in the environment a child is
--- handed ([`Env.all`]), and [`Env.set`] writes over an old value
--- there (D077). The check reads a child's own start memory as another
--- process does (`start_memory` of internal.cosmic.testing), on Linux
--- and macOS alike: macOS is where a process of the user that no sandbox
--- holds reads it.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

--- Whether the child's start memory holds `text`.
local function holds(text: string): boolean
  return assert(testing.start_memory()):find(text, 1, true) ~= nil
end

test_child.register("hide", function(_: {string}): integer
  local before = holds("s3cret")
  local hid = Env.hide("COSMIC_TEST_SECRET")
  print(hid, before, holds("s3cret"), Env.get("COSMIC_TEST_SECRET"), Env.all()["COSMIC_TEST_SECRET"],
    Env.hide("COSMIC_TEST_NEVER_SET"))
  return 0
end)

test_child.register("set", function(_: {string}): integer
  local before = holds("first-a") and holds("first-b")
  assert(Env.set("COSMIC_TEST_A", "other"))
  assert(Env.set("COSMIC_TEST_B", nil))
  print(before, holds("first-a"), holds("first-b"))
  return 0
end)

--- What the child `name` of this module prints, started with `env` added to the test's own.
local function run(tmp: string, name: string, env: {string: string}): string
  local whole = Test.environment()
  for key, value in pairs(env) do
    whole[key] = value
  end
  local started = Test.cosmic(test_child.words(tmp, "cosmic.env_hide_test", name), { env = whole,
    stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(30) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 0, tostring(ran.code) .. ": " .. tostring(ran.stdout))
  return ran.stdout or ""
end

local function test_hide_moves_a_secret_out_of_the_memory_the_process_started_with(tmp: string)
  local said = run(tmp, "hide", { COSMIC_TEST_SECRET = "s3cret-value" })
  assert(said == "true\ttrue\tfalse\ts3cret-value\ts3cret-value\tfalse\n", said)
end

local function test_set_and_unset_write_over_the_old_value(tmp: string)
  local said = run(tmp, "set", { COSMIC_TEST_A = "first-a", COSMIC_TEST_B = "first-b" })
  assert(said == "true\tfalse\tfalse\n", said)
end

local function test_hide_refuses_a_name_that_names_no_variable()
  for _, name in ipairs({ "", "A=B" }) do
    local ok, raised = pcall(Env.hide, name)
    assert(not ok and tostring(raised):find("variable name cannot be empty", 1, true) ~= nil, tostring(raised))
  end
end

--- `process_seen` (the instrument cosmic/sandbox_restrict_seatbelt_test.tl reads another process with) answers for
--- this process too: its program's path or why not, and whether a listing names it; a pid that is no pid raises.
local function test_process_seen_answers_for_this_process_and_refuses_no_pid()
  local path, why, errno, listed = testing.process_seen(require("cosmic.proc").pid())
  assert((path ~= nil and path:sub(1, 1) == "/") or (why ~= nil and errno ~= nil), tostring(why))
  assert(type(listed) == "boolean")
  local ok, raised = pcall(function() local _, _, _, _ = testing.process_seen(0) end)
  assert(not ok and tostring(raised):find("a pid is a positive integer", 1, true) ~= nil, tostring(raised))
end
