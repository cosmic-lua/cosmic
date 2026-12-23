--- What a path carries, and the window a loss leaves a connection by
--- that, much as TCP Westwood's: what came in a round trip of late,
--- less the part that was only waiting in a queue. A loss by noise, the
--- queues empty, so takes little of the window, and one at a full queue
--- empties it. Halving at each loss, as NewReno does, holds a path that
--- loses 1% to some ten segments a round trip. [`cosmic.netstack.tcp`]
--- keeps one [`Estimate`] per connection.

local MS <const> = 1000000
--- How long after a loss that halved the window the next one does: the
--- least round trip is measured anew from there, since a path may grow
--- longer, or its queue may not have emptied since.
local HALVE_EVERY <const> = 10000 * MS
--- The part of the least round trip that one may take longer, by jitter
--- and not by a queue: a sixteenth. With an eighth, the first of two
--- connections kept most of a full link whose queue holds few packets.
local SLACK <const> = 16

--- What one connection has measured.
local class Estimate
  --- The most bytes the path carried in a round trip with no queue,
  --- since `since`, and in the round trip before that.
  mut best: integer
  mut before: integer
  mut since: integer
  --- The least round trip since a loss halved the window, 0 before one.
  mut least: integer
  --- When a loss may next halve the window whatever the path carries.
  mut halve_at: integer

  --- Takes a round trip of `rtt`, measured at `now`, in which `came`
  --- bytes came.
  function sample(self, came: integer, rtt: integer, now: integer)
    if rtt <= 0 then return end
    if self.least == 0 or rtt < self.least then self.least = rtt end
    if now - self.since >= rtt then
      self.before, self.best, self.since = self.best, 0, now
    end
    local unqueued = self.least + self.least // SLACK
    if rtt > unqueued then came = came * unqueued // rtt end
    self.best = math.max(self.best, came)
  end

  --- The window a loss at `now` leaves, with `flight` bytes in flight:
  --- between half of them and all.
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

--- The estimate of a connection that has measured nothing.
function rate.new(): Estimate
  return { best = 0, before = 0, since = 0, least = 0, halve_at = 0 }
end

return rate
