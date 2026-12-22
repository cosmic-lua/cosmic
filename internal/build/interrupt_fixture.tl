--- Calls run under a [`Signal.guard`] that catches SIGINT, sent to this
--- process as a keystroke would send it, for the tests of what a caught
--- signal ends. The guard is released, never closed, on every way out:
--- closing it would deliver the signal again and end the test's process.

local type Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

local record interrupt_fixture
  --- What a call under the guard came to.
  record Interrupted
    --- The Failure the call returned, nil for none.
    mut why?: Failure
    --- The signal the guard caught, 0 for none.
    mut caught: integer
  end
end

local type Interrupted = interrupt_fixture.Interrupted

--- Runs `body` under a fresh guard, which it releases however `body`
--- leaves, raising again what `body` raised: the signal caught.
local function guarded(body: function()): integer
  local guard = assert(Signal.guard())
  local ok, raised = pcall(body)
  local caught = assert(guard:release())
  if not ok then error(raised, 0) end
  return caught
end

--- Runs `call` in a task of [`Poll.run`], SIGINT sent `after_ns` in by a
--- task beside it. The run waits for the sender, so the signal always
--- comes while the guard is open.
function interrupt_fixture.after(after_ns: integer, call: function(): Failure?): Interrupted
  local ended: Interrupted = { caught = 0 }
  ended.caught = guarded(function()
    Poll.run(function()
      local _ = Poll.spawn(function()
        local _, _ = Clock.sleep(math.max(after_ns, 0))
        assert(sys.kill(sys.getpid(), sys.SIGINT))
      end)
      ended.why = call()
    end)
  end)
  return ended
end

--- Runs `call` with SIGINT caught already and read by nothing.
function interrupt_fixture.before(call: function(): Failure?): Interrupted
  local ended: Interrupted = { caught = 0 }
  ended.caught = guarded(function()
    assert(sys.kill(sys.getpid(), sys.SIGINT))
    ended.why = call()
  end)
  return ended
end

return interrupt_fixture
