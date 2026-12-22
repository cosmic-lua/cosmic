--- Time that a test holds: from [`Testing.hold`] to the end of the block, a
--- sleep, a timeout or a timer is over as soon as nothing else can happen, and
--- the clock reads exactly what it would have read. The code under test
--- changes in nothing: it calls [`Clock.sleep`], [`Clock.monotonic_ns`] and
--- [`cosmic.poll`]'s waits as ever.
---
---     local Clock = require("cosmic.clock")
---     local Testing = require("cosmic.clock.testing")
---
---     local function test_the_third_try_comes_after_the_backoff()
---       local time <close> = Testing.hold()
---       local got = assert(fetch_with_retries("http://cosmic.test/"))
---       assert(got.tries == 3)
---       assert(time:passed() == Clock.seconds(30))
---     end
---
--- The clock stands still while code runs, so a slow host fails no test.
--- It moves only when every task waits: it then goes to the nearest
--- deadline at once. To let time pass, a test calls [`Clock.sleep`].
---
--- While this process has a child it has not reaped, the clock runs as the
--- host's does, since the child lives by that one. What waits inside the
--- kernel or a C library keeps the host's time too: SQLite's lock wait
--- outside a task, and the timers of curl under [`cosmic.http`].
---
--- Take hold before making what is to be timed: an object that kept a
--- clock function of its own when it was made goes on reading that one.
--- @public

local Clock = require("cosmic.clock")
-- Loaded so that a run finds the clock held.
local _ = require("cosmic.poll")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")
local Waits = require("internal.cosmic.waits")

local MS <const> = 1000000

--- How long the thread really waits for a descriptor before the clock goes
--- on without it: the host may deliver what a loopback socket was sent a
--- moment after the send returns.
local SETTLE_MS <const> = 1

--- The host's monotonic clock, held or not.
local function host_ns(): integer
  return (assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)))
end

--- The hold in force, if any.
local record Held
  mut hold?: Hold
end

local held: Held = {}

--- Time held by a test, from [`Testing.hold`], until it closes.
local class Hold
  --- Internal: the reading it began at.
  began_ns: integer
  --- Internal: what to add to a reading for the wall clock's.
  wall_ns: integer
  --- Internal: the reading now.
  mut at_ns: integer
  --- Internal: the host's reading up to which a child's time is counted; nil
  --- while there is no child.
  mut child_ns?: integer

  --- How long the held clock has gone on since the hold began, in nanoseconds.
  function passed(self): integer
    return Clock.monotonic_ns() - self.began_ns
  end

  --- Gives the clock back to the host. A second close does nothing.
  function close(self)
    if held.hold ~= self then return end
    held.hold = nil
    Waits.held_for, Waits.held_sleep = nil, nil
    Waits.held_monotonic, Waits.held_wall = nil, nil
  end

  function __close(self)
    self:close()
  end
end

--- Brings `hold` up to the host's clock where a child lives by it; whether one does.
local function follow(hold: Hold): boolean
  local lives = process.has_child()
  local since = hold.child_ns
  if not lives and since == nil then return false end
  -- The time to the reading that finds the child reaped counts too: it may have been one long wait for it.
  local now = host_ns()
  hold.at_ns = hold.at_ns + (now - (since or now))
  hold.child_ns = if lives then now else nil end
  return lives
end

local function wait_for(hold: Hold, look: function(ms: integer): boolean, ms: integer, at?: integer)
  -- No deadline: only a descriptor ends it.
  if ms < 0 then
    local _ = look(ms)
    return
  end
  if follow(hold) then
    local _ = look(ms)
    return
  end
  if look(0) or look(SETTLE_MS) then return end
  local ends = hold.at_ns + ms * MS
  if at ~= nil then ends = math.min(ends, at) end
  hold.at_ns = math.max(hold.at_ns, ends)
end

local record Testing
  type Hold = Hold

  record Options
    --- What the wall clock ([`Clock.now_ns`]) reads as the hold begins, in
    --- nanoseconds since the epoch; the host's reading when nil.
    wall_ns?: integer
  end
end

--- Holds the clock until what it returns closes: keep it in a `<close>`
--- variable. Raises while another hold is open.
function Testing.hold(opts?: Testing.Options): Testing.Hold
  if held.hold ~= nil then error("clock: a test holds the clock already", 2) end
  local now = host_ns()
  local wall = if opts ~= nil and opts.wall_ns ~= nil then opts.wall_ns else Clock.now_ns() end
  local hold: Hold = { began_ns = now, at_ns = now, wall_ns = wall - now, child_ns = nil }
  held.hold = hold
  local function reading(): integer
    local _ = follow(hold)
    return hold.at_ns
  end
  Waits.held_monotonic = reading
  Waits.held_wall = function(): integer return reading() + hold.wall_ns end
  Waits.held_for = function(look: function(ms: integer): boolean, ms: integer, at?: integer)
    wait_for(hold, look, ms, at)
  end
  Waits.held_sleep = function(ns: integer)
    if follow(hold) then
      local _, _ = sys.nanosleep(ns)
      return
    end
    hold.at_ns = hold.at_ns + ns
  end
  return hold
end

return Testing
