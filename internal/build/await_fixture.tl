--- One wait for what a test can only look at: a file another process writes, or a field another task sets. What
--- can wake its waiter (a child's end, a descriptor, a notifier) needs no such looks. A module of its own, so that
--- a test keyed by what it loads takes in this alone. Test support.

local Clock = require("cosmic.clock")

local record await_fixture end

--- Waits until `holds` returns true, looking again every `every_ns` (10 ms by default), and raises "gave up
--- waiting for `what`" once `limit_ns` have passed without it. The default, 8 seconds, is under the 10 a test has
--- by default, so that the failure says what was waited for; a wait for a program to start needs more. In a task the
--- other tasks of its run go on meanwhile.
--- @param what what is waited for, as the failure names it; a function is called for it then, to say what was seen
--- @param holds whether it has come
--- @param limit_ns the longest wait
--- @param every_ns the time between two looks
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
