--- Clock control for tests: from [`Testing.hold`] to the end of the block, a sleep, timeout, or timer finishes as
--- soon as nothing else can run, and the clock reads what it would have read. The code under test does not change: it
--- calls [`Clock.sleep`], [`Clock.monotonic_ns`] and [`cosmic.poll`]'s waits as usual.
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
--- The clock stands still while code runs, so a slow host does not trigger timeouts early. It advances only when
--- every task waits, jumping at once to the nearest deadline. To let time pass, a test calls [`Clock.sleep`].
---
--- While this process has an unreaped child, the clock follows the host's clock because the child runs on it. Code
--- that blocks the whole thread in C, such as SQLite's lock wait outside a task, waits by the host's clock and does
--- not advance the held clock. A [`cosmic.http`] request uses the held clock: a server in the same process responds
--- in time, while a server in another program not started by this process may be too late.
---
--- Take the hold before [`Poll.run`]; taking a hold inside [`Poll.run`] raises. Anything created under a hold and
--- used afterward, such as a cache or a pacer, keeps timestamps from the held clock, which may be far ahead.
---
--- A wait that is far too long costs a held test nothing, so the runner's time limit does not catch it.
--- [`Testing.Options.most_ns`] does: closing the hold raises if more time passed.
---
--- A program that does not hold the clock pays no overhead. A hold replaces the clock and wait system calls, and
--- closing it restores them.
--- @public

local Clock = require("cosmic.clock")
-- Loaded before any hold, so that it takes the host's clock for its own use.
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local Waits = require("internal.cosmic.waits")

local MS <const> = 1000000

--- How long the thread really waits for a descriptor before the clock goes
--- on without it: the host may deliver what a loopback socket was sent a
--- moment after the send returns.
local SETTLE_MS <const> = 1
--- The same settle time when the clock advances by `long_ms` or more. Those waits are often peer timeouts rather than
--- pauses, and a loaded macOS can take more than 1 ms to deliver data from a peer, causing spurious timeouts. Linux
--- usually delivers data as the send returns, so only the longest waits pay this cost there.
local LONG_SETTLE_MS <const> = 50
local system, _ = sys.uname()
local long_ms <const> = if system ~= nil and system.sysname == "Darwin" then 200 else 5000 end

--- The host's own calls, which a hold replaces.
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
  --- Internal: the host's reading up to which its time is counted; nil
  --- while nothing lives by the host's clock.
  mut followed_ns?: integer
  --- Internal: the most that may pass, or nil for any.
  most_ns?: integer
  --- Returns the nanoseconds elapsed on the held clock since the hold began.
  function passed(self): integer
    return Clock.monotonic_ns() - self.began_ns
  end

  --- Gives the clock back to the host, and raises if more than [`Testing.Options.most_ns`] passed. A second close does
  --- nothing.
  function close(self)
    if held.hold ~= self then return end
    local passed, most = self:passed(), self.most_ns
    held.hold = nil
    testing.release_waits()
    if most ~= nil and passed > most then
      error(("clock: %.15g s passed on the held clock, more than its %.15g s"):format(passed / 1e9, most / 1e9), 2)
    end
  end

  function __close(self, why: any)
    if why == nil then
      self:close()
      return
    end
    -- The test failed already, and says why.
    local _, _ = pcall(self.close, self)
  end
end

--- Advances `hold` to match the host's clock while a child process exists. Returns whether a child exists.
local function follow(hold: Hold): boolean
  local lives = testing.has_child()
  local since = hold.followed_ns
  if not lives and since == nil then return false end
  -- Time up to the reading that detects the child has exited counts too, since it may have been one long wait.
  local now = host_ns()
  hold.at_ns = hold.at_ns + (now - (since or now))
  hold.followed_ns = if lives then now else nil end
  return lives
end

--- Runs a wait of `ms` milliseconds (-1 for no limit) on the held clock. `look` waits on the host clock for the given
--- milliseconds, and `none` reports whether the result is empty.
local function wait_for(hold: Hold, ms: integer, look: function(ms: integer): ({integer}) | (nil, string, integer),
                        none: function(found: {integer}): boolean): ({integer}) | (nil, string, integer)
  -- With no limit, only a descriptor ends it.
  if ms <= 0 or follow(hold) then return look(ms) end
  for _, settle in ipairs({ 0, if ms < long_ms then SETTLE_MS else LONG_SETTLE_MS end }) do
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
    --- The most time that may pass on the held clock, in nanoseconds; any when nil. Closing the hold raises if more
    --- passed.
    most_ns?: integer
  end
end

--- Holds the clock until the returned handle closes; keep it in a `<close>` variable. Raises if another hold is open,
--- or inside [`Poll.run`], where tasks could outlive the hold with held-clock deadlines.
function Testing.hold(opts?: Testing.Options): Testing.Hold
  if Poll.in_task() then error("clock: take the hold before Poll.run, not in it", 2) end
  if held.hold ~= nil then error("clock: a test holds the clock already", 2) end
  local now = host_ns()
  local wall = if opts ~= nil and opts.wall_ns ~= nil then opts.wall_ns else Clock.now_ns() end
  local hold: Hold = { began_ns = now, at_ns = now, wall_ns = wall - now, followed_ns = nil,
    most_ns = if opts ~= nil then opts.most_ns else nil end }
  testing.hold_waits(function(clock: integer): (integer) | (nil, string, integer)
    if clock ~= sys.CLOCK_MONOTONIC and clock ~= sys.CLOCK_REALTIME then
      return host_clock(clock)
    end
    local _ = follow(hold)
    return if clock == sys.CLOCK_REALTIME then hold.at_ns + hold.wall_ns else hold.at_ns end
  end, function(ns: integer): (true) | (false, string, integer)
    if follow(hold) then return host_sleep(ns) end
    if ns > math.maxinteger - hold.at_ns then
      error("clock: this sleep on a held clock would never end", 0)
    end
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
  held.hold = hold
  return hold
end

return Testing
