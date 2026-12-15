--- A worker whose module declares `nests` (the promise "nest") and neither `store` nor
--- `tool` runs on a sealed database of its closure like any other (internal/build/test_key.tl's
--- `sealed_for`), its policy carrying `nest` beside the `database`: a module
--- beyond the closure is not in the program it reads, and a process it
--- confines in a root of its own starts on that same database and reads no
--- more. A worker the runner marks as held (internal.build.confine's
--- `held_variable`) and that runs on no database fails the test; an
--- unmarked worker on none is skipped.
local Child = require("cosmic.child")
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local sealed_fixture = require("internal.build.sealed_fixture")

-- The profile "cosmic" (`lua`) for what `cosmic -e` loads, which the child runs.
-- A worker that nests is held by a root of its own, which only Linux builds
-- and a host may refuse: the module is not applicable off Linux and skipped
-- where the host gives no nest.
Test.policy{ profiles = { "cosmic" }, grants = { { calls = "nest" } }, requires = { "nest" } }

local function test_a_worker_that_nests_runs_on_a_sealed_database()
  local _ = sealed_fixture.relaunch()
  local outside, _ = Store.source("cosmic.zip")
  assert(outside == nil, "a module outside the closure is in the program")
  local writer, _ = Store.bytecode("internal.build.writer")
  assert(writer == nil)
  local inside, _ = Store.bytecode("cosmic.store")
  assert(inside ~= nil, "a module of the closure is not")
end

local function test_a_worker_that_nests_confines_a_child_on_the_same_database()
  local relaunch = sealed_fixture.relaunch()
  local chunk = [[
local Store = require("cosmic.store")
local outside, _ = Store.source("cosmic.zip")
assert(outside == nil, "a child reads a module outside the closure")
local inside, _ = Store.bytecode("cosmic.store")
assert(inside ~= nil)
print("confined")
]]
  -- The child runs the core on the worker's own database, which it reads.
  local reads = confine.itself()
  local database = assert(relaunch.database)
  reads[#reads + 1] = database
  confine.must_confine({ reads = reads })
  local started = Test.cosmic({ "-e", chunk }, { timeout_ns = Child.FOREVER, env = {},
    stdout = "capture", stderr = "capture" })
  local result, trouble = Child.run(started.argv, started.options)
  confine.confine(nil)
  assert(result ~= nil, tostring(trouble))
  assert(result.code == 0, tostring(result.stderr) .. tostring(result.stdout))
  assert(tostring(result.stdout):find("confined", 1, true), tostring(result.stdout))
end
