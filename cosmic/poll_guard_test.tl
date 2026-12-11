--- A wait of cosmic.poll outside a task and a guard of cosmic.signal:
--- the wait ends at a signal the guard caught and has not read. The
--- signal is this process's own, and the guard is released, so none is
--- delivered again.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local type Failure = require("cosmic.failure")

--- A wait's Failure as its kind and words, or "" for none.
local function seen(why?: Failure): string
  if why == nil then return "" end
  return why.kind .. " " .. why.message
end

--- A wait outside a task ends at a signal the innermost guard caught and
--- has not read, as the core's own waits do, and leaves the signal for
--- the guard: Poll.readable on a pipe nothing writes returns at once.
local function test_a_wait_outside_a_task_ends_at_a_caught_signal()
  local ends = assert(sys.pipe())
  local r = ends.reader
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local began = Clock.monotonic_ns()
  local ready, why = Poll.readable(r, Clock.seconds(30))
  assert(ready == nil and why.kind == "cancelled" and why.message == Poll.INTERRUPTED, seen(why))
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "the wait outlasted the signal")
  assert(guard:take() == sys.SIGTERM, "the wait took the guard's signal")
  -- Once read, the signal no longer ends a wait: it times out.
  local again, again_why = Poll.readable(r, Clock.ms(20))
  assert(again == nil and again_why.kind == "timeout", seen(again_why))
  do
    local released, _ = guard:release()
    assert(released == sys.SIGTERM)
  end
  assert(sys.close(r))
  assert(sys.close(ends.writer))
end
