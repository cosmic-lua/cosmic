--- Polling wait for conditions a test can only observe by checking: a file another process writes, or a field another
--- task sets. Conditions that can wake a waiter (a child exiting, a descriptor, a notifier) do not need polling. Kept
--- in its own module so a test keyed by what it loads depends only on this. Test support.

local Clock = require("cosmic.clock")

local record await_fixture end

--- Waits until `holds` returns true, checking every `every_ns` (10 ms by default). Raises "gave up waiting for
--- `what`" if `limit_ns` passes first. The default limit of 8 seconds is under the 10 seconds a test has by default,
--- so the failure names what was waited for. Waiting for a program to start needs a longer limit. Inside a task,
--- other tasks continue to run while waiting. `what` names what is waited for in the failure message. If `what` is a
--- function, it is called on timeout to report what was seen. `every_ns` is the interval between checks.
function await_fixture.await(what: string | function(): string, holds: function(): boolean, limit_ns?: integer,
                             every_ns?: integer)
  local deadline = Clock.monotonic_ns() + (limit_ns or Clock.seconds(8))
  while not holds() do
    if Clock.monotonic_ns() >= deadline then
      error("gave up waiting for " .. (if what is string then what else what() end), 2)
    end
    assert(Clock.sleep(every_ns or Clock.ms(10)))
  end
end

return await_fixture
