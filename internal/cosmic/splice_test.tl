--- One direction of a carried connection (internal/cosmic/splice.tl), between streams that stand in for sockets: what
--- each end of it does to the two, with no clock but the time a read says has passed.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Splice = require("internal.cosmic.splice")
local type Stream = require("cosmic.stream")

--- A stream that gives `reads` in turn, then what `last` says: the end, a timeout or a broken connection.
local class StandIn is Stream.Duplex
  reads: {string}
  last: string
  refuses: boolean
  mut at: integer
  mut wrote: string
  mut ended: boolean
  mut closed: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.at = self.at + 1
    local data = self.reads[self.at]
    if data == "timeout" then return nil, Failure.of_words("timed out") end
    if data ~= nil then return data end
    if self.last == "end" then return false end
    return nil, Failure.of_words(self.last)
  end

  function write(self, data: string): (true) | (nil, Failure)
    if self.refuses then return nil, Failure.new("Broken pipe") end
    self.wrote = self.wrote .. data
    return true
  end

  function set_timeout(self, _wait_ns: integer?)
  end

  function shutdown(self, _how: Stream.Shutdown): (true) | (nil, Failure)
    self.ended = true
    return true
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return self:close()
  end
end

local function stream(reads: {string}, last: string, refuses?: boolean): StandIn
  return { reads = reads, last = last, refuses = refuses == true, at = 0, wrote = "", ended = false, closed = false, skip = nil }
end

--- What ends one direction, its end or a write refused, ends what the other side is sent and closes neither: the answer
--- to an upload cut short is still to be carried back. A broken read closes both.
local function test_the_end_of_one_direction_leaves_the_other()
  for _, case in ipairs({ { "end", "ab" }, { "refused", "" } }) do
    local last, want = case[1]!, case[2]!
    local from, to = stream({ "a", "b" }, if last == "refused" then "end" else last end), stream({}, "end", last == "refused")
    Splice.carry(from, to, Splice.moved(Clock.seconds(300)))
    assert(to.wrote == want and to.ended, last .. ": " .. to.wrote)
    assert(not from.closed and not to.closed and not from.ended, last .. " closed what the other direction carries")
  end
  local broken, far = stream({ "a" }, "Connection reset by peer"), stream({}, "end")
  Splice.carry(broken, far, Splice.moved(Clock.seconds(300)))
  assert(far.wrote == "a" and broken.closed and far.closed, "a broken connection is closed both ways")
end

--- A read that times out goes on while either direction moved a byte within the idle time, and closes both after it.
local function test_a_quiet_direction_ends_only_when_both_are_quiet()
  local from, to = stream({ "timeout", "timeout", "late" }, "end"), stream({}, "end")
  Splice.carry(from, to, Splice.moved(Clock.seconds(300)))
  assert(to.wrote == "late" and not from.closed, to.wrote)
  local quiet, far = stream({ "timeout", "late" }, "end"), stream({}, "end")
  local moved = Splice.moved(Clock.seconds(300))
  moved.at = moved.at - Clock.seconds(301)
  Splice.carry(quiet, far, moved)
  assert(far.wrote == "" and quiet.closed and far.closed, "an idle connection is closed")
end
