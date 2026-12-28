--- Estimates what a path carries and the window a loss leaves a connection, much like TCP Westwood: what arrived in a
--- recent round trip, minus the part that only waited in a queue. A loss caused by noise when queues are empty takes
--- little of the window. A loss at a long queue takes up to half. Halving at each loss, as NewReno does, limits a
--- path that loses 1% to about ten segments per round trip. [`cosmic.netstack.tcp`] keeps one [`Estimate`] per
--- connection.

local MS <const> = 1000000
--- How long after [`Estimate.after_loss`] halves the window before the next loss halves it too, when nothing sets
--- [`Estimate.halve_at`] sooner. From there, the minimum round trip is measured again because a path may grow longer
--- or its queue may not have emptied. This also gives room to other connections that halve their window at each loss.
local HALVE_EVERY <const> = 3000 * MS

-- TODO: give a fair share to a connection that halves its window at each loss over a full link whose queue holds less
-- than about a quarter of what is in flight, or that has no queue and drops traffic past a rate. A loss there looks
-- like noise, so that connection keeps a third of the link or less, not half. Waits on a way to tell the two apart,
-- such as ECN.

--- The fraction of the minimum round trip that a round trip may exceed due to jitter rather than a queue (one
--- sixteenth). A larger fraction lets a connection keep more of a short queue full, leaving less of the link for
--- other connections.
local SLACK <const> = 16
--- How many round trips without a measurement before the last estimate is too old.
local STALE <const> = 4

--- What one connection has measured.
local class Estimate
  --- The most bytes the path carried in a round trip with no queue,
  --- since `since`, and in the round trip before that.
  mut best: integer
  mut before: integer
  mut since: integer
  --- The minimum round trip since [`after_loss`] halved the window, or 0 before any measurement.
  mut least: integer
  --- When a loss may next halve the window, regardless of what the path carries.
  mut halve_at: integer

  --- Records a round trip of `rtt`, measured at `now`, in which `came` bytes arrived.
  function sample(self, came: integer, rtt: integer, now: integer)
    if rtt <= 0 then return end
    if self.least == 0 or rtt < self.least then self.least = rtt end
    if now - self.since >= rtt then
      self.before = if now - self.since < STALE * rtt then self.best else 0 end
      self.best, self.since = 0, now
    end
    local unqueued = self.least + self.least // SLACK
    if rtt > unqueued then came = (came * unqueued) // rtt end
    self.best = math.max(self.best, came)
  end

  --- Returns the window left by a loss at `now` with `flight` bytes in flight, between half and all of `flight`.
  function after_loss(self, flight: integer, now: integer): integer
    local half = flight // 2
    if now >= self.halve_at then
      self.halve_at, self.least = now + HALVE_EVERY, 0
      return half
    end
    return math.max(half, math.min(flight, math.max(self.best, self.before)))
  end
end

local record rate
  type Estimate = Estimate
end

--- Returns the estimate for a connection that has measured nothing.
function rate.new(): Estimate
  return { best = 0, before = 0, since = 0, least = 0, halve_at = 0 }
end

return rate
