--- For tests of a worker that runs the core on the sealed database of
--- its closure: whether this worker does, held to it where the runner
--- holds the worker.

local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")

local record sealed_fixture
end

--- This worker's relaunch, which runs the core on the sealed database
--- of its closure. A held worker (internal.build.confine's `held_variable`) that
--- does not fails the test; an unheld one is skipped. Returns the relaunch,
--- whose `database` is set.
function sealed_fixture.relaunch(): Proc.Relaunch
  local relaunch, _ = Proc.relaunch()
  local on_database = relaunch ~= nil and relaunch.database ~= nil
  if Env.get(confine.held_variable) ~= nil then
    assert(on_database, "a sandboxed worker was not given a sealed database")
  end
  if not on_database then Test.skip("this worker does not run on a sealed database") end
  return (assert(relaunch, "Test.skip ends the test where there is no relaunch"))
end

return sealed_fixture
