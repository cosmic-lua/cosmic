--- When what a connection sent was sent, and what of it is lost by that
--- (RACK, RFC 8985): a segment is lost once one sent later has come and
--- the wait for a reordered one has passed. [`cosmic.netstack.tcp`] keeps
--- one [`Times`] per connection, and what the peer holds; this module
--- knows times, stream offsets and counts of bytes alone.

local MS <const> = 1000000
--- How long the least round trip stands before a longer one takes its
--- place, as where a path moved from direct to a relay.
local MIN_RTT_AGE <const> = 10000 * MS
--- The wait for a reordered segment before any round trip is measured.
local FIRST_WAIT <const> = 250 * MS

--- A range sent again.
local record Again
  mut from: integer
  --- Just past its last byte.
  to: integer
  --- Just past its data, before `to` where the FIN went too.
  data_to: integer
  --- When it went.
  time: integer
  --- Its place in the order all went in.
  order: integer
  --- Whether it is lost again.
  mut lost: boolean
  --- Whether it went as a tail loss probe, before any sign of loss.
  probe: boolean
end

--- The times of one connection.
local class Times
  --- What went once, oldest first, from `first` to `last`: the stream
  --- offset just past each burst, when it went, its place in the order
  --- all went in, and how many bytes had come when its end went. One
  --- burst is all that went at one time, with nothing sent again between.
  ends: mut {integer: integer}
  times: mut {integer: integer}
  orders: mut {integer: integer}
  had: mut {integer: integer}
  mut first: integer
  mut last: integer
  --- What was sent again and has not come, oldest first.
  mut again: mut {Again}
  --- The place of the last sent.
  mut order: integer
  --- Of what has come, the segment sent last: its place, the offset just
  --- past it, and its round trip. Place 0 before one has.
  mut newest: integer
  mut newest_end: integer
  mut rtt: integer
  --- How many bytes had come when the segment last measured went.
  mut had_then: integer
  --- The offset below which all that went once and has not come is lost.
  mut lost_to: integer
  --- When the last went of those sent again and lost again.
  mut lost_time: integer
  --- The least round trip of late, 0 before one, and when it was seen.
  mut min_rtt: integer
  mut min_rtt_at: integer
  --- Whether the path has been seen to reorder.
  mut reordered: boolean

  --- Notes that the bytes up to `to` went at `now`, for the first time or
  --- in order again after a timeout, `come` bytes in all having come.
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

  --- The burst that holds the byte before `to`, or the last where that is
  --- past them all.
  function burst(self, to: integer): integer
    local lo, hi = self.first, self.last
    while lo < hi do
      local mid = (lo + hi) // 2
      if self.ends[mid]! < to then lo = mid + 1 else hi = mid end
    end
    return lo
  end

  --- When what ends at `to` went, or the last where that is past them
  --- all; 0 where nothing did.
  function when(self, to: integer): integer
    return self.times[self:burst(to)] or 0
  end

  --- Notes that the bytes from `from` to `to`, its data up to `data_to`,
  --- went again at `now`, as a tail loss probe where `probe`.
  function resent(self, from: integer, to: integer, data_to: integer, now: integer, probe: boolean)
    self.order = self.order + 1
    self.again[#self.again + 1] = {
      from = from, to = to, data_to = data_to, time = now, order = self.order, lost = false, probe = probe,
    }
  end

  --- Notes that a segment ending at `to`, sent at `time` in place `order`,
  --- has come: whether its round trip is a measure of the path. One sent more than once
  --- (`doubtful`) is none, and says nothing at all where it comes sooner
  --- than a round trip takes, as an earlier copy came.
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

  --- Takes an ACK: all below `una` has come, and new bytes up to `high`
  --- (`una` or less where none past it), the ranges from each of `starts`
  --- to its `stops` being all that has come past `una`. What went below
  --- `doubt` may have gone more than once, in order again after a
  --- timeout. Whether `rtt` is a new measure of the path.
  function acked(self, una: integer, high: integer, starts: {integer}, stops: {integer}, doubt: integer,
                 now: integer): boolean
    if #self.again > 0 then
      local left: mut {Again} = {}
      for _, r in ipairs(self.again) do
        local come = r.to <= una
        if not come then
          if r.from < una then r.from = una end
          -- The last range that starts no later than it.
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
          -- Lost, by what came after it, and here before one sent again
          -- could be: it was late, not lost.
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

  --- How long past a round trip a segment may take to come: a quarter of
  --- the least one, for a path that reorders; none where `sure`, three
  --- segments sent later having come, unless the path is known to.
  function patience(self, sure: boolean): integer
    if sure and not self.reordered then return 0 end
    if self.min_rtt == 0 then return FIRST_WAIT end
    return self.min_rtt // 4
  end

  --- Moves `lost_to`, and marks what was sent again and is lost, as of
  --- `now`; when the next segment will be lost unless it comes, or nil.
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

  --- The bytes sent again that may yet come.
  function flying(self): integer
    local n = 0
    for _, r in ipairs(self.again) do
      if not r.lost then n = n + r.to - r.from end
    end
    return n
  end

  --- Takes the first range lost again, to send once more: its ends, equal
  --- for none.
  function take_lost(self): (integer, integer)
    for i, r in ipairs(self.again) do
      if r.lost then
        table.remove(self.again, i)
        return r.from, r.to
      end
    end
    return 0, 0
  end

  --- Forgets every time, all from `una` being sent again in order.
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

--- The times of a connection that has sent nothing.
function rack.new(): Times
  return {
    ends = {}, times = {}, orders = {}, had = {}, first = 1, last = 0, again = {}, order = 0, newest = 0, newest_end = 0, rtt = 0, had_then = 0, lost_to = 0, lost_time = -1,
    min_rtt = 0, min_rtt_at = 0, reordered = false,
  }
end

return rack
