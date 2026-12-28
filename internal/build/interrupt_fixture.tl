--- Runs calls under a [`Signal.guard`] that catches SIGINT, sent to this process as a keystroke sends it, to test
--- what a caught signal ends. Every exit path releases the guard instead of closing it, because closing it would
--- deliver the signal again and end the test process.

local type Failure = require("cosmic.failure")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

local record interrupt_fixture
  --- The result of a call run under the guard.
  record Interrupted
    --- The Failure the call returned, or nil if it returned no Failure.
    mut why?: Failure
    --- The signal the guard caught, or 0 if no signal was caught.
    mut caught: integer
  end
end

local type Interrupted = interrupt_fixture.Interrupted

--- Runs `body` under a fresh guard and returns the signal caught. Releases the guard however `body` exits, and raises
--- again any error that `body` raised.
local function guarded(body: function()): integer
  local guard = assert(Signal.guard())
  local ok, raised = pcall(body)
  local caught = assert(guard:release())
  if not ok then error(raised, 0) end
  return caught
end

--- Runs `call` in a [`Poll.run`] task while a sibling task sends SIGINT after `after_ns` nanoseconds. The run waits
--- for the sender, so the signal always arrives while the guard is open.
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

--- Runs `call` with SIGINT already caught and not yet read.
function interrupt_fixture.before(call: function(): Failure?): Interrupted
  local ended: Interrupted = { caught = 0 }
  ended.caught = guarded(function()
    assert(sys.kill(sys.getpid(), sys.SIGINT))
    ended.why = call()
  end)
  return ended
end

return interrupt_fixture
