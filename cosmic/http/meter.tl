--- Internal transfer meter. Tracks bytes moved against a request's deadline and the stall guard of
--- [`Http.Options.low_speed_bytes`]. Each exchange in [`cosmic.http.h1`] and [`cosmic.http.h2`] holds one.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")

--- The longest stretch the transfer rate is averaged over, as curl's:
--- a body that comes in bursts is not slow between two of them.
local WINDOW_NS <const> = Clock.seconds(5)

local record Meter
  --- What an exchange may take.
  record Limits
    --- The [`Clock.monotonic_ns`] the whole request ends at; nil for none.
    deadline?: integer
    --- Minimum transfer rate in bytes per second, sustained over `low_speed_ns`. Set either to 0 to disable.
    low_speed_bytes: integer
    low_speed_ns: integer
  end

  --- What [`Meter.new`] returns.
  type Gauge = Measure

  --- Error message when a request exceeds its time limit.
  TOO_LONG: string
end

Meter.TOO_LONG = "http: the request took longer than opts.timeout_ns"

--- Tracks transfer progress against [`Meter.Limits`]. Its clock runs only while the exchange waits for the peer, so
--- neither a slow reader nor a slow request body from the caller counts as a stall.
local class Measure
  limits: Meter.Limits
  --- The stretch one average covers; nil with no stall guard.
  window?: integer
  --- The bytes moved, both ways.
  mut moved: integer
  --- How long the peer was waited for, up to `seen`.
  mut waited: integer
  --- The [`Clock.monotonic_ns`] timestamp of `waited`.
  mut seen: integer
  --- Whether the exchange is waiting for the peer or the caller's Reader.
  mut waiting: boolean
  --- Whether the caller's Reader is being asked for more of the request body.
  mut asking: boolean
  --- Bytes of the request body queued and not yet taken by the peer. While any bytes are queued, the exchange is
  --- waiting on the peer regardless of the Reader.
  mut unsent: integer
  --- What `waited` was when the stretch being averaged began, and `moved`
  --- then.
  mut since: integer
  mut before: integer
  --- Consecutive duration of preceding stretches that were too slow.
  mut slow_ns: integer

  --- Brings `waited` up to `now`.
  function tick(self, now: integer)
    if self.waiting and (not self.asking or self.unsent > 0) then
      self.waited = self.waited + (now - self.seen)
    end
    self.seen = now
  end

  --- Starts a wait at `now`.
  function enter(self, now: integer)
    self:tick(now)
    self.waiting = true
  end

  --- Ends the current wait.
  function leave(self)
    self:tick(Clock.monotonic_ns())
    self.waiting = false
  end

  --- Marks that the caller's Reader is being asked for more data, until [`given`] is called.
  function ask(self)
    self:tick(Clock.monotonic_ns())
    self.asking = true
  end

  --- Marks that the caller's Reader returned.
  function given(self)
    self:tick(Clock.monotonic_ns())
    self.asking = false
  end

  --- Records that `n` bytes of the body are queued.
  function queue(self, n: integer)
    self:tick(Clock.monotonic_ns())
    self.unsent = self.unsent + n
  end

  --- Records that the peer took `n` queued bytes.
  function took(self, n: integer)
    self:tick(Clock.monotonic_ns())
    self.unsent, self.moved = self.unsent - n, self.moved + n
  end

  --- Returns true if the transfer is within its limits at `now`, or nil and a failure.
  function holds(self, now: integer): (true) | (nil, Failure)
    self:tick(now)
    local limits = self.limits
    local deadline = limits.deadline
    if deadline ~= nil and now >= deadline then return nil, Failure.timeout(Meter.TOO_LONG) end
    local window, spent = self.window, self.waited - self.since
    if window == nil or spent < window then return true end
    if (self.moved - self.before) / (spent / 1e9) < limits.low_speed_bytes then
      self.slow_ns = self.slow_ns + spent
    else
      self.slow_ns = 0
    end
    self.since, self.before = self.waited, self.moved
    if self.slow_ns < limits.low_speed_ns then return true end
    return nil, Failure.timeout(("http: the transfer moved under opts.low_speed_bytes, %d a second, for %g s")
        :format(limits.low_speed_bytes, limits.low_speed_ns / 1e9))
  end

  --- Returns how long from `now` a wait may last before [`holds`] (when also called at `now`) has a new result, or
  --- nil if there is no limit.
  function patience(self, now: integer): integer?
    local rest = self.window
    if rest ~= nil and (not self.asking or self.unsent > 0) then
      rest = self.since + rest - self.waited
    end
    local deadline = self.limits.deadline
    if deadline ~= nil and (rest == nil or deadline - now < rest) then rest = deadline - now end
    if rest == nil then return nil end
    return math.max(1, math.min(rest, Poll.MOST_NS))
  end
end

--- Returns a meter for a transfer held to `limits`, waiting for the peer starting at `now`.
function Meter.new(limits: Meter.Limits, now: integer): Meter.Gauge
  local guarded = limits.low_speed_bytes > 0 and limits.low_speed_ns > 0
  local meter: Measure = {
    limits = limits, window = if guarded then math.min(WINDOW_NS, limits.low_speed_ns) else nil end, moved = 0,
    waited = 0, seen = now, waiting = true, asking = false, unsent = 0, since = 0, before = 0, slow_ns = 0,
  }
  return meter
end

return Meter
