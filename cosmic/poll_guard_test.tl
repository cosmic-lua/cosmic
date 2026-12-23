--- A wait of cosmic.poll outside a task and a guard of cosmic.signal:
--- the wait ends at a signal the guard caught and has not read. The
--- signal is this process's own, and the guard is released, so none is
--- delivered again.

local Array = require("cosmic.array")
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

--- [`Poll.wait_any`] outside a task ends at a caught signal too, and
--- leaves it for the guard; with one descriptor ready it returns each
--- descriptor's events by its place.
local function test_a_wait_on_several_descriptors_ends_at_a_caught_signal()
  local a = assert(sys.pipe())
  local b = assert(sys.pipe())
  local fds, events = { a.reader, b.reader }, { sys.POLLIN, sys.POLLIN }
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local began = Clock.monotonic_ns()
  local had, why = Poll.wait_any(fds, events, Clock.seconds(30))
  assert(had == nil and why.kind == "cancelled" and why.message == Poll.INTERRUPTED, seen(why))
  assert(Clock.monotonic_ns() - began < Clock.seconds(10), "the wait outlasted the signal")
  assert(guard:take() == sys.SIGTERM, "the wait took the guard's signal")
  local timed, timed_why = Poll.wait_any(fds, events, Clock.ms(20))
  assert(timed == nil and timed_why.kind == "timeout", seen(timed_why))
  assert(sys.write(b.writer, "x"))
  local ready = assert(Poll.wait_any(fds, events, Clock.seconds(5)))
  assert(#ready == 2 and Array.at(ready, 1) == 0 and (Array.at(ready, 2) & sys.POLLIN) ~= 0,
    tostring(ready[1]) .. " " .. tostring(ready[2]))
  do
    local released, _ = guard:release()
    assert(released == sys.SIGTERM)
  end
  for _, ends in ipairs({ a, b }) do
    assert(sys.close(ends.reader))
    assert(sys.close(ends.writer))
  end
end

--- In a task, [`Poll.wait_any`] waits through the run, and a cancelled
--- task's wait fails "cancelled".
local function test_in_a_run_a_wait_on_several_descriptors_lets_the_others_run()
  local a = assert(sys.pipe())
  local b = assert(sys.pipe())
  local order: mut {string} = {}
  Poll.run(function()
    local waiter = Poll.spawn(function()
      local had = assert(Poll.wait_any({ a.reader, b.reader }, { sys.POLLIN, sys.POLLIN }, Clock.seconds(5)))
      local seen_now = "ready " .. tostring(Array.at(had, 1)) .. " " .. tostring((Array.at(had, 2) & sys.POLLIN) ~= 0)
      order[#order + 1] = seen_now
    end)
    local writer = Poll.spawn(function()
      order[#order + 1] = "write"
      assert(sys.write(b.writer, "x"))
    end)
    assert(writer:join())
    assert(waiter:join())
    local stuck = Poll.spawn(function()
      local had, why = Poll.wait_any({ a.reader }, { sys.POLLIN })
      local seen_now = "stuck " .. tostring(had) .. " " .. (if why ~= nil then why.kind else "" end)
      order[#order + 1] = seen_now
    end)
    assert(Clock.sleep(Clock.ms(10)))
    stuck:cancel()
    assert(stuck:join())
  end)
  assert(table.concat(order, ",") == "write,ready 0 true,stuck nil cancelled", table.concat(order, ","))
  for _, ends in ipairs({ a, b }) do
    assert(sys.close(ends.reader))
    assert(sys.close(ends.writer))
  end
end
