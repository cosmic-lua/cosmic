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

--- How much a transfer moved, against its [`Meter.Limits`]. Its clock
--- runs only while the exchange waits for the peer: neither a caller that
--- reads slowly nor a body that is slow to come from it is a stall.
local class Measure
  limits: Meter.Limits
  --- The stretch one average covers; nil with no stall guard.
  window?: integer
  --- The bytes moved, both ways.
  mut moved: integer
  --- How long the peer was waited for, up to `seen`.
  mut waited: integer
  --- The [`Clock.monotonic_ns`] `waited` is of.
  mut seen: integer
  --- The exchange waits, for the peer or the caller's Reader.
  mut waiting: boolean
  --- The caller's Reader is asked for more of the request's body.
  mut asking: boolean
  --- How much of the request's body is queued and not yet taken by the
  --- peer, where a queue holds it: the peer is waited for while there is
  --- any, whatever the Reader does.
  mut unsent: integer
  --- What `waited` was when the stretch being averaged began, and `moved`
  --- then.
  mut since: integer
  mut before: integer
  --- How long, straight, the stretches before it were too slow.
  mut slow_ns: integer

  --- Brings `waited` up to `now`.
  function tick(self, now: integer)
    if self.waiting and (not self.asking or self.unsent > 0) then
      self.waited = self.waited + (now - self.seen)
    end
    self.seen = now
  end

  --- A wait begins, at `now`.
  function enter(self, now: integer)
    self:tick(now)
    self.waiting = true
  end

  --- A wait ends.
  function leave(self)
    self:tick(Clock.monotonic_ns())
    self.waiting = false
  end

  --- The caller's Reader is asked for more, until it has [`given`].
  function ask(self)
    self:tick(Clock.monotonic_ns())
    self.asking = true
  end

  --- The caller's Reader answered.
  function given(self)
    self:tick(Clock.monotonic_ns())
    self.asking = false
  end

  --- `n` bytes of the body are queued.
  function queue(self, n: integer)
    self:tick(Clock.monotonic_ns())
    self.unsent = self.unsent + n
  end

  --- The peer took `n` of the bytes queued.
  function took(self, n: integer)
    self:tick(Clock.monotonic_ns())
    self.unsent, self.moved = self.unsent - n, self.moved + n
  end

  --- Whether the transfer is within its limits at `now`; nil and why not.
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

  --- How long, from `now`, a wait may last before [`holds`], called at
  --- `now` too, has anything new to say; nil for ever.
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

--- A meter of a transfer held to `limits`, which waits for the peer from
--- `now` on.
function Meter.new(limits: Meter.Limits, now: integer): Meter.Gauge
  local guarded = limits.low_speed_bytes > 0 and limits.low_speed_ns > 0
  local meter: Measure = {
    limits = limits, window = if guarded then math.min(WINDOW_NS, limits.low_speed_ns) else nil end, moved = 0,
    waited = 0, seen = now, waiting = true, asking = false, unsent = 0, since = 0, before = 0, slow_ns = 0,
  }
  return meter
end

return Meter
