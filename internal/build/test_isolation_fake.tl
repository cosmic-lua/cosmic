--- Fake program for the test isolation tests (internal/build/test_isolation_fixture.tl and
--- internal/build/test_isolation_tool_test.tl), run as a [`cosmic.fake`] main by tests under a nested `cosmic test`.
--- The first argument names the case, and the remaining arguments are passed to that case.

local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Steps = require("cosmic.fake.steps")

--- Case handlers, each receiving the arguments after the case name.
local cases: {string:function({string}): integer} = {
  -- Sleeps until terminated; its arguments only mark it in /proc.
  ["sleep-forever"] = function(_: {string}): integer return Steps.sleep_forever() end,
  -- Starts the given program with its arguments and leaves it running.
  start = function(argv: {string}): integer return Steps.finish(Steps.start(argv) or 0) end,
  -- Waits for `go` beside its own program, then writes `done` there.
  late = function(_: {string}): integer
    local self, trouble = Proc.executable()
    if self == nil then return Steps.fail("late", tostring(trouble)) end
    local dir = Fs.dirname(self)
    return Steps.wait_for(dir .. "/go") or Steps.write(dir .. "/done", "done") or 0
  end,
}

local function main(argv: {string}): integer
  return Steps.dispatch("test isolation fake", cases, argv)
end

return main
