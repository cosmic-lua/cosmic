--- [`Env.hide`] moves a variable's value out of the memory the process
--- started with, as another process reads it (/proc/<pid>/environ here,
--- KERN_PROCARGS2 on macOS) and keeps it in the environment a child is
--- handed ([`Env.all`]), and [`Env.set`] writes over an old value
--- there (D077). The check reads a child's own /proc/self/environ: Linux.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" }, requires = { "os:linux" } }

--- What the `-e` script prints, started with `env`.
local function run(script: string, env: {string: string}): string
  local started = Test.cosmic({ "-e", script }, { env = env, stdout = "capture", stderr = "stdout",
    timeout_ns = Clock.seconds(30) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 0, tostring(ran.code) .. ": " .. tostring(ran.stdout))
  return ran.stdout or ""
end

local function test_hide_moves_a_secret_out_of_the_memory_the_process_started_with()
  local said = run([[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local before = assert(Fs.read("/proc/self/environ"))
local hid = Env.hide("COSMIC_TEST_SECRET")
local after = assert(Fs.read("/proc/self/environ"))
print(hid, before:find("s3cret", 1, true) ~= nil, after:find("s3cret", 1, true) ~= nil, Env.get("COSMIC_TEST_SECRET"),
  Env.all()["COSMIC_TEST_SECRET"], Env.hide("COSMIC_TEST_NEVER_SET"))
]], { COSMIC_TEST_SECRET = "s3cret-value" })
  assert(said == "true\ttrue\tfalse\ts3cret-value\ts3cret-value\tfalse\n", said)
end

local function test_set_and_unset_write_over_the_old_value()
  local said = run([[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
assert(Env.set("COSMIC_TEST_A", "other"))
assert(Env.set("COSMIC_TEST_B", nil))
local after = assert(Fs.read("/proc/self/environ"))
print(after:find("first-a", 1, true) ~= nil, after:find("first-b", 1, true) ~= nil)
]], { COSMIC_TEST_A = "first-a", COSMIC_TEST_B = "first-b" })
  assert(said == "false\tfalse\n", said)
end

local function test_hide_refuses_a_name_that_names_no_variable()
  for _, name in ipairs({ "", "A=B" }) do
    local ok, raised = pcall(Env.hide, name)
    assert(not ok and tostring(raised):find("names no variable", 1, true) ~= nil, tostring(raised))
  end
end
