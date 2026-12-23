--- Worked examples for [`cosmic.signal`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table. The signal each sends to its
--- own process stands in for a Ctrl-C or a `kill`.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

local record Example
end

--- A loop that stops at a signal after a whole step, not in the middle
--- of one; a wait in a step, as on a child or a socket, may end early. `release` gives the signal back without delivering it, so the
--- program ends its own way; closing the guard would deliver it.
function Example.guard()
  local guard <close> = assert(Signal.guard())
  local steps = 0
  while guard:cancelled() == 0 do
    steps = steps + 1
    if steps == 3 then assert(sys.kill(sys.getpid(), sys.SIGTERM)) end
  end
  local signal = assert(guard:release())
  print(steps, signal == sys.SIGTERM) -- 3  true
  assert(steps == 3 and signal == sys.SIGTERM)
end

--- SIGUSR1 taken as "reload the settings", as a server takes it, in a task
--- of its own. A signal that came before the wait is kept for it.
function Example.watch()
  local reloads = 0
  Poll.run(function()
    local watch <close> = assert(Signal.watch(sys.SIGUSR1))
    assert(sys.kill(sys.getpid(), sys.SIGUSR1))
    assert(watch:wait(Clock.seconds(5)))
    reloads = reloads + 1
    -- The wait took the signal, so the next one waits for another.
    local none, why = watch:wait(Clock.ms(1))
    assert(none == nil and why.kind == "timeout")
  end)
  print(reloads) -- 1
  assert(reloads == 1)
end

return Example
