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
--- A program that holds no clock pays nothing for this: a hold puts its own
--- functions in the place of the system calls that read a clock or wait, and its
--- close puts the system's back.
--- @public

local Clock = require("cosmic.clock")
-- Loaded before any hold, so that it takes the host's clock for its own use.
local _ = require("cosmic.poll")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local Waits = require("internal.cosmic.waits")

local MS <const> = 1000000

--- How long the thread really waits for a descriptor before the clock goes
--- on without it: the host may deliver what a loopback socket was sent a
--- moment after the send returns.
local SETTLE_MS <const> = 1

--- The host's own calls, which a hold puts others in the place of.
local host_clock <const>, host_sleep <const> = sys.clock_gettime, sys.nanosleep
local host_poll <const>, host_epoll_wait <const> = sys.poll, sys.epoll_wait

--- The host's monotonic clock, held or not.
local function host_ns(): integer
  return (assert(host_clock(sys.CLOCK_MONOTONIC)))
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
    testing.release_waits()
  end

  function __close(self)
    self:close()
  end
end

--- Brings `hold` up to the host's clock where a child lives by it; whether one does.
local function follow(hold: Hold): boolean
  local lives = testing.has_child()
  local since = hold.child_ns
  if not lives and since == nil then return false end
  -- The time to the reading that finds the child reaped counts too: it may have been one long wait for it.
  local now = host_ns()
  hold.at_ns = hold.at_ns + (now - (since or now))
  hold.child_ns = if lives then now else nil end
  return lives
end

--- What a wait of `ms` milliseconds (-1 for no limit) found, on the held
--- clock: `look` waits as long as it is told on the host's, and `none` says
--- whether what it returned is nothing.
local function wait_for(hold: Hold, ms: integer, look: function(ms: integer): ({integer}) | (nil, string, integer),
                        none: function(found: {integer}): boolean): ({integer}) | (nil, string, integer)
  -- With no limit, only a descriptor ends it.
  if ms <= 0 or follow(hold) then return look(ms) end
  for _, settle in ipairs({ 0, SETTLE_MS }) do
    local found, why, errno = look(settle)
    if found == nil then return nil, why, errno end
    if not none(found) then return found end
  end
  local ends = hold.at_ns + ms * MS
  -- The run rounded its nearest deadline up to whole milliseconds.
  local next_at = Waits.next_at
  local at = if next_at ~= nil then next_at() else nil end
  if at ~= nil and at > hold.at_ns and at < ends and ends - at < MS then ends = at end
  hold.at_ns = ends
  return look(0)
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
  testing.hold_waits(function(clock: integer): (integer) | (nil, string, integer)
    if clock ~= sys.CLOCK_MONOTONIC and clock ~= sys.CLOCK_REALTIME then
      return host_clock(clock)
    end
    local _ = follow(hold)
    return if clock == sys.CLOCK_REALTIME then hold.at_ns + hold.wall_ns else hold.at_ns end
  end, function(ns: integer): (true) | (false, string, integer)
    if follow(hold) then return host_sleep(ns) end
    hold.at_ns = hold.at_ns + ns
    return true
  end, function(fds: {integer}, events: {integer}, ms: integer): ({integer}) | (nil, string, integer)
    return wait_for(hold, ms, function(slice: integer): ({integer}) | (nil, string, integer)
      return host_poll(fds, events, slice)
    end, function(found: {integer}): boolean
      for _, happened in ipairs(found) do
        if happened ~= 0 then return false end
      end
      return true
    end)
  end, function(epoll: integer, ms: integer): ({integer}) | (nil, string, integer)
    return wait_for(hold, ms, function(slice: integer): ({integer}) | (nil, string, integer)
      return host_epoll_wait(epoll, slice)
    end, function(found: {integer}): boolean
      return #found == 0
    end)
  end)
  return hold
end

return Testing
