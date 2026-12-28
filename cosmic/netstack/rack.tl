--- Tracks when segments were sent and detects loss with RACK (RFC 8985). A segment is lost once a later-sent segment
--- is acknowledged and the reordering window has passed. [`cosmic.netstack.tcp`] keeps one [`Times`] per connection
--- along with what the peer holds; this module tracks only timestamps, stream offsets, and byte counts.

local MS <const> = 1000000
--- How long the minimum RTT stands before a longer one replaces it, such as when a path switches from direct to a
--- relay.
local MIN_RTT_AGE <const> = 10000 * MS
--- The wait for a reordered segment before any round trip is measured.
local FIRST_WAIT <const> = 250 * MS

--- A retransmitted byte range.
local record Again
  mut from: integer
  --- Just past its last byte.
  to: integer
  --- Offset just past the data, which is before `to` when FIN is included.
  data_to: integer
  --- Send timestamp.
  time: integer
  --- Send sequence position across all transmissions.
  order: integer
  --- Whether it is lost again.
  mut lost: boolean
  --- Whether this range was sent as a tail loss probe before any sign of loss.
  probe: boolean
end

--- Transmission timestamps and RACK state for one connection.
local class Times
  --- Original transmissions, oldest first, indexed from `first` to `last`: the stream offset just past each burst,
  --- its send time, its send order, and how many bytes had been acknowledged when it ended. One burst covers
  --- everything sent at the same time with no retransmissions in between.
  ends: mut {integer: integer}
  times: mut {integer: integer}
  orders: mut {integer: integer}
  had: mut {integer: integer}
  mut first: integer
  mut last: integer
  --- Retransmitted ranges not yet acknowledged, oldest first.
  mut again: mut {Again}
  --- Send order of the most recent transmission.
  mut order: integer
  --- Most recently sent acknowledged segment: its send order (0 before any), the offset just past it, and its RTT.
  mut newest: integer
  mut newest_end: integer
  mut rtt: integer
  --- Total bytes acknowledged when the last measured segment was sent.
  mut had_then: integer
  --- Offset below which all unacknowledged original transmissions are considered lost.
  mut lost_to: integer
  --- Send time of the latest retransmitted range that was lost again.
  mut lost_time: integer
  --- Recent minimum RTT (0 before any is measured) and when it was observed.
  mut min_rtt: integer
  mut min_rtt_at: integer
  --- Whether the path has been seen to reorder.
  mut reordered: boolean

  --- Records that bytes up to `to` were sent at `now` (for the first time or in order again after a timeout), with
  --- `come` total bytes acknowledged so far.
  function sent(self, to: integer, come: integer, now: integer)
    local last = self.last
    if last < self.first or self.times[last] ~= now or self.orders[last] ~= self.order then
      last = last + 1
      self.last = last
      self.order = self.order + 1
      self.times[last], self.orders[last] = now, self.order
    end
    self.ends[last], self.had[last] = to, come
  end

  --- Returns the index of the burst containing the byte before `to`, or the last burst if `to` is past all bursts.
  function burst(self, to: integer): integer
    local lo, hi = self.first, self.last
    while lo < hi do
      local mid = (lo + hi) // 2
      if self.ends[mid]! < to then lo = mid + 1 else hi = mid end
    end
    return lo
  end

  --- Returns when the burst ending at `to` was sent, or the last burst's send time if `to` is past all bursts.
  --- Returns 0 if nothing has been sent.
  function when(self, to: integer): integer
    return self.times[self:burst(to)] or 0
  end

  --- Records that bytes from `from` to `to` (data up to `data_to`) were retransmitted at `now`. Set `probe` to true
  --- if sent as a tail loss probe.
  function resent(self, from: integer, to: integer, data_to: integer, now: integer, probe: boolean)
    self.order = self.order + 1
    self.again[#self.again + 1] = {
      from = from, to = to, data_to = data_to, time = now, order = self.order, lost = false, probe = probe,
    }
  end

  --- Records that a segment ending at `to`, sent at `time` in send order `order`, was acknowledged at `now`. Returns
  --- true if its RTT measures the path. A retransmitted segment (`doubtful`) is not a valid measurement, and is
  --- ignored completely if it arrives sooner than the minimum RTT, which means an earlier copy arrived.
  function came(self, to: integer, time: integer, order: integer, now: integer, doubtful: boolean): boolean
    local r = now - time
    if doubtful and r < self.min_rtt then return false end
    if order < self.newest or (order == self.newest and to <= self.newest_end) then return false end
    self.newest, self.newest_end, self.rtt = order, to, r
    if doubtful then return false end
    if self.min_rtt == 0 or r <= self.min_rtt or now - self.min_rtt_at > MIN_RTT_AGE then
      self.min_rtt, self.min_rtt_at = math.max(r, 1), now
    end
    return true
  end

  --- Takes an ACK: all bytes below `una` have arrived, along with new bytes up to `high` (`una` or less if none
  --- arrived past `una`). The ranges from each `starts` entry to its `stops` entry are all bytes that arrived past
  --- `una`. Bytes sent below `doubt` may have been sent more than once, in order again after a timeout. Returns
  --- whether `rtt` is a new measure of the path.
  function acked(self, una: integer, high: integer, starts: {integer}, stops: {integer}, doubt: integer,
                 now: integer): boolean
    if #self.again > 0 then
      local left: mut {Again} = {}
      for _, r in ipairs(self.again) do
        local come = r.to <= una
        if not come then
          if r.from < una then r.from = una end
          -- The last range that starts at or before `r.from`.
          local lo, hi = 1, #starts + 1
          while lo < hi do
            local mid = (lo + hi) // 2
            if starts[mid]! <= r.from then lo = mid + 1 else hi = mid end
          end
          -- A peer may not say that it holds a FIN.
          local stop = if lo > 1 then stops[lo - 1]! else 0 end
          come = stop > r.from and stop >= r.data_to
        end
        if come then
          -- Marked lost because later segments arrived, yet here before a retransmission could arrive: it was late,
          -- not lost.
          if not r.probe and now - r.time < self.min_rtt // 2 then self.reordered = true end
          local _ = self:came(r.to, r.time, r.order, now, true)
        else
          left[#left + 1] = r
        end
      end
      self.again = left
    end
    local measured = false
    local top = math.max(una, high)
    local i = self:burst(top)
    if i <= self.last and top > (if i > self.first then self.ends[i - 1]! else self.lost_to end) and
        top <= self.ends[i]! then
      measured = self:came(top, self.times[i]!, self.orders[i]!, now, top <= doubt)
      if measured then self.had_then = self.had[i]! end
    end
    while self.first <= self.last and self.ends[self.first]! <= una do self:forget() end
    if self.lost_to < una then self.lost_to = una end
    return measured
  end

  --- Forgets the oldest burst.
  function forget(self)
    local i = self.first
    self.ends[i], self.times[i], self.orders[i], self.had[i] = nil, nil, nil, nil
    self.first = i + 1
  end

  --- Returns how long past a round trip a segment may take to arrive: a quarter of the shortest round trip for a path
  --- that reorders. Returns none when `sure` is true (three segments sent later have arrived), unless the path is
  --- known to reorder.
  function patience(self, sure: boolean): integer
    if sure and not self.reordered then return 0 end
    if self.min_rtt == 0 then return FIRST_WAIT end
    return self.min_rtt // 4
  end

  --- Advances `lost_to` and marks retransmitted segments that are lost as of `now`. Returns when the next segment
  --- will be lost unless it arrives, or nil.
  function detect(self, sure: boolean, now: integer): integer?
    if self.newest == 0 then return nil end
    local wait = self.rtt + self:patience(sure)
    local next_at: integer? = nil
    while self.first <= self.last do
      local time, ends, order = self.times[self.first]!, self.ends[self.first]!, self.orders[self.first]!
      if order > self.newest then break end
      local to = if order == self.newest then math.min(ends, self.newest_end) else ends end
      if to <= self.lost_to and to < ends then break end
      if time + wait > now then
        if to > self.lost_to then next_at = time + wait end
        break
      end
      if to > self.lost_to then self.lost_to = to end
      if to < ends then break end
      self:forget()
    end
    for _, r in ipairs(self.again) do
      if r.order < self.newest and not r.lost then
        if r.time + wait <= now then
          r.lost = true
          self.lost_time = math.max(self.lost_time, r.time)
        elseif next_at == nil or r.time + wait < next_at then
          next_at = r.time + wait
        end
      end
    end
    return next_at
  end

  --- Returns the retransmitted bytes that may still arrive.
  function flying(self): integer
    local n = 0
    for _, r in ipairs(self.again) do
      if not r.lost then n = n + r.to - r.from end
    end
    return n
  end

  --- Takes the first range lost again to send once more. Returns its ends, or equal ends if there is none.
  function take_lost(self): (integer, integer)
    for i, r in ipairs(self.again) do
      if r.lost then
        table.remove(self.again, i)
        return r.from, r.to
      end
    end
    return 0, 0
  end

  --- Forgets every send time because all bytes from `una` are being sent again in order.
  function start_over(self, una: integer)
    while self.first <= self.last do self:forget() end
    self.again = {}
    self.newest, self.newest_end, self.rtt = 0, 0, 0
    self.lost_to, self.lost_time = una, -1
  end
end

local record rack
  type Times = Times
  type Again = Again
end

--- Returns the times of a connection that has sent nothing.
function rack.new(): Times
  return {
    ends = {}, times = {}, orders = {}, had = {}, first = 1, last = 0, again = {}, order = 0, newest = 0, newest_end = 0, rtt = 0, had_then = 0, lost_to = 0, lost_time = -1,
    min_rtt = 0, min_rtt_at = 0, reordered = false,
  }
end

return rack
