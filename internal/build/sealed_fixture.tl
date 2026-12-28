--- Test support for a worker that runs the core on the sealed database of its closure. Checks whether this worker
--- runs on a sealed database, and requires it when the runner holds the worker.

local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")

local record sealed_fixture
end

--- Returns this worker's relaunch, with `database` set, for running the core on the sealed database of its closure.
--- If the worker does not run on a sealed database, a held worker (internal.build.confine's `held_variable`) fails
--- the test, and an unheld worker skips the test.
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
