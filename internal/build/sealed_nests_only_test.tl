--- A module that declares `nests` alone (the promise "nest", no profile
--- "cosmic") runs on a sealed database of its closure too: a worker that
--- the runner marks as held (internal.build.confine's `held_variable`) and that runs
--- on none fails the test; an unmarked worker on none is skipped.
local Store = require("cosmic.store")
local Test = require("cosmic.test")
local sealed_fixture = require("internal.build.sealed_fixture")

Test.policy{ grants = { { calls = "nest" } } }

local function test_a_worker_that_only_nests_runs_on_a_sealed_database()
  local _ = sealed_fixture.relaunch()
  local outside, _ = Store.source("cosmic.zip")
  assert(outside == nil, "a module outside the closure is in the program")
  local inside, _ = Store.bytecode("cosmic.store")
  assert(inside ~= nil, "a module of the closure is not")
end
