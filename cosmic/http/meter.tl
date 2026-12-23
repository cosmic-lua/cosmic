--- Internal: how much a transfer moves, against the limits of the request
--- it belongs to: its end, and the stall guard of
--- [`Http.Options.low_speed_bytes`]. The exchanges of [`cosmic.http.h1`]
--- and [`cosmic.http.h2`] each hold one.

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
    --- The least bytes a second a transfer moves, over `low_speed_ns`
    --- straight; either 0 for no such limit.
    low_speed_bytes: integer
    low_speed_ns: integer
  end

  --- What [`Meter.new`] returns.
  type Gauge = Measure

  --- Why a request took longer than its limits allow.
  TOO_LONG: string
end

Meter.TOO_LONG = "http: the request took longer than opts.timeout_ns"

--- How much a transfer moved, against its [`Meter.Limits`]. Time counts
--- only while the exchange waits for the peer: a caller that reads
--- slowly, or a body that is slow to come from it, is no stall.
local class Measure
  limits: Meter.Limits
  --- The stretch one average covers; nil with no stall guard.
  window?: integer
  --- The bytes moved, both ways.
  mut moved: integer
  --- When the stretch being averaged began, and `moved` then.
  mut since: integer
  mut before: integer
  --- How long, straight, the stretches before it were too slow.
  mut slow_ns: integer
  --- When the last wait ended.
  mut left: integer
  --- The caller's Reader is asked for more of the request's body, or has
  --- given it since the last measure: what it gave may not have moved yet.
  mut asking: boolean
  mut gave: boolean

  --- A wait begins, at `now`.
  function enter(self, now: integer)
    self.since = self.since + (now - self.left)
  end

  --- A wait ends.
  function leave(self)
    self.left = Clock.monotonic_ns()
  end

  --- The caller's Reader is asked for more: the time until it has
  --- [`given`] is not the peer's.
  function ask(self)
    self.asking = true
  end

  --- The caller's Reader answered.
  function given(self)
    self.asking, self.gave = false, true
  end

  --- Whether the transfer is within its limits at `now`; nil and why not.
  function holds(self, now: integer): (true) | (nil, Failure)
    if self.asking or self.gave then
      self.since, self.before, self.slow_ns, self.gave = now, self.moved, 0, false
    end
    local limits = self.limits
    local deadline = limits.deadline
    if deadline ~= nil and now >= deadline then return nil, Failure.timeout(Meter.TOO_LONG) end
    local window = self.window
    if window == nil or now - self.since < window then return true end
    local seconds = (now - self.since) / 1e9
    if (self.moved - self.before) / seconds < limits.low_speed_bytes then
      self.slow_ns = self.slow_ns + (now - self.since)
    else
      self.slow_ns = 0
    end
    self.since, self.before = now, self.moved
    if self.slow_ns < limits.low_speed_ns then return true end
    return nil, Failure.timeout(("http: the transfer moved under opts.low_speed_bytes, %d a second, for %g s")
        :format(limits.low_speed_bytes, limits.low_speed_ns / 1e9))
  end

  --- How long, from `now`, a wait may last before [`holds`] has anything
  --- new to say; nil for ever.
  function patience(self, now: integer): integer?
    local rest: integer? = nil
    local window = self.window
    if window ~= nil then rest = self.since + window - now end
    local deadline = self.limits.deadline
    if deadline ~= nil and (rest == nil or deadline - now < rest) then rest = deadline - now end
    if rest == nil then return nil end
    return math.max(1, math.min(rest, Poll.MOST_NS))
  end
end

--- A meter of a transfer that begins at `now` and is held to `limits`.
function Meter.new(limits: Meter.Limits, now: integer): Meter.Gauge
  local guarded = limits.low_speed_bytes > 0 and limits.low_speed_ns > 0
  local window: integer? = if guarded then math.min(WINDOW_NS, limits.low_speed_ns) else nil end
  local meter: Measure = { limits = limits, window = window, moved = 0, since = now, before = 0, slow_ns = 0, left = now, asking = false, gave = false }
  return meter
end

return Meter
