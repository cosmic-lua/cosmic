--- [`Stream.splice`]: what ends each direction, what it returns, and that no connection or task of it is left.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- A stream that gives `reads` in turn, then what `last` says: the end, a wait without end, or the words of a failure.
local class StandIn is Stream.Duplex
  reads: {string}
  last: string
  refuses: boolean
  mut at: integer
  mut wrote: string
  mut ended: boolean
  mut closed: boolean
  mut aborted: boolean

  --- How long a write takes, and when from its making the first read has its data.
  mut slow_ns: integer
  mut answers_at: integer
  mut timeout_ns?: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local left = self.answers_at - Clock.monotonic_ns()
    if left > 0 then
      local timeout_ns = self.timeout_ns or left
      local slept, why = Clock.sleep(math.min(left, timeout_ns))
      if not slept then return nil, why end
      if timeout_ns < left then return nil, Failure.timeout("no answer yet") end
    end
    if self.closed or self.aborted then return nil, Failure.closed("closed here") end
    self.at = self.at + 1
    local data = self.reads[self.at]
    if data ~= nil then return data end
    if self.last == "end" then return false end
    if self.last == "waits" then
      local _, why = Clock.sleep(self.timeout_ns or Clock.minutes(1))
      return nil, why or Failure.timeout("no end")
    end
    return nil, Failure.of_words(self.last)
  end

  function write(self, data: string): (true) | (nil, Failure)
    if self.refuses then return nil, Failure.new("Broken pipe") end
    if self.slow_ns > 0 then
      local slept, why = Clock.sleep(self.slow_ns)
      if not slept then return nil, why end
    end
    self.wrote = self.wrote .. data
    return true
  end

  function set_timeout(self, wait_ns: integer?)
    self.timeout_ns = wait_ns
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
    self.aborted = true
    return true
  end
end

local function stream(reads: {string}, last: string, refuses?: boolean): StandIn
  return { reads = reads, last = last, refuses = refuses == true, at = 0, wrote = "", ended = false, closed = false, aborted = false, skip = nil,
    slow_ns = 0, answers_at = 0, timeout_ns = nil }
end

--- Calls `body` with a pair of connected loopback connections, twice: what a client holds, and what its server holds.
local function with_pairs(body: function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn))
  local server <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local near <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local a <close> = assert(server:accept())
  local b <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local far <close> = assert(server:accept())
  body(near, a, b, far)
end

--- Outside a run as in one, each side gets what the other sent, and both are ended and closed.
local function test_both_directions_are_carried_to_their_ends()
  local a, b = stream({ "a", "b" }, "end"), stream({ "1", "2" }, "end")
  assert(Stream.splice(a, b))
  assert(b.wrote == "ab" and a.wrote == "12", a.wrote .. " " .. b.wrote)
  assert(a.ended and b.ended and a.closed and b.closed and not a.aborted and not b.aborted)
end

--- A refused write ends its own direction: the answer to an upload cut short is still carried back.
local function test_a_refused_write_leaves_the_other_direction()
  local a, b = stream({ "upload" }, "end"), stream({ "too ", "large" }, "end", true)
  local done, why = Stream.splice(a, b)
  assert(done == nil and why.message == "Broken pipe", why)
  assert(a.wrote == "too large" and a.closed and b.closed, a.wrote)
end

--- A broken connection ends both directions, and the other side is closed, not aborted: it still gets what it was sent.
local function test_a_broken_read_ends_both()
  local a, b = stream({ "a" }, "Connection reset by peer"), stream({}, "end")
  local done, why = Stream.splice(a, b)
  assert(done == nil and why.message == "Connection reset by peer", why)
  assert(b.wrote == "a" and a.closed and b.closed and not b.aborted, b.wrote)
end

--- A side that answers and breaks while a write to it still waits: the other side is read to its end before it closes,
--- because closing on its unread upload would cost it the answer.
local function test_a_side_that_breaks_during_a_write_leaves_its_answer()
  local a, b = stream({ "up", "load" }, "end"), stream({ "answer" }, "Connection reset by peer")
  b.slow_ns = Clock.minutes(1)
  local done, why = Stream.splice(a, b)
  assert(done == nil and why.message == "Connection reset by peer", why)
  assert(a.wrote == "answer" and a.at > #a.reads and a.closed and not a.aborted, a.at)
end

--- The answer to a request that ended comes after that end.
local function test_an_answer_follows_the_end_of_its_request()
  with_pairs(function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn)
    Poll.run(function()
      local splicing = Poll.spawn(function() assert(Stream.splice(a, b)) end)
      assert(near:write("request"))
      assert(near:shutdown("write"))
      assert(Stream.read_all(far) == "request")
      assert(far:write("answer"))
      assert(far:close())
      assert(Stream.read_all(near) == "answer")
      assert(splicing:join(Clock.seconds(5)))
    end)
  end)
end

--- The splice ends by the idle time only when both directions are quiet.
local function test_idle_time_counts_both_directions()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  with_pairs(function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn)
    Poll.run(function()
      Poll.spawn(function()
        for _ = 1, 6 do
          assert(far:write("x"))
          assert(Clock.sleep(Clock.ms(100)))
        end
      end)
      local done, why = Stream.splice(a, b, Clock.ms(300))
      assert(done == nil and why.kind == "timeout", why)
    end)
    assert(Stream.read_all(near) == "xxxxxx")
  end)
end

--- However the splicing task is ended, both connections close and the run returns, though neither peer ended its side.
local function test_an_ended_task_leaves_nothing_behind()
  for _, kill in ipairs({ false, true }) do
    with_pairs(function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn)
      Poll.run(function()
        local kind = ""
        local splicing = Poll.spawn(function()
          local _, why = Stream.splice(a, b)
          kind = if why ~= nil then tostring(why.kind) else "none" end
        end)
        assert(near:write("x"))
        assert(far:read() == "x")
        if kill then splicing:kill() else splicing:cancel() end
        assert(near:read() == false and far:read() == false, "both peers see the end")
        assert(kind == (if kill then "" else "cancelled" end), kind)
      end)
    end)
  end
end

--- One direction has ended and the other is quiet when the task is cancelled.
local function test_a_half_ended_splice_can_be_cancelled()
  with_pairs(function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn)
    Poll.run(function()
      local splicing = Poll.spawn(function()
        local _, why = Stream.splice(a, b)
        assert(why ~= nil and why.kind == "cancelled", why)
      end)
      assert(near:shutdown("write"))
      assert(far:read() == false)
      splicing:cancel()
      assert(near:read() == false, "the splice closed its side")
    end)
  end)
end

--- A connection that waits as it closes cannot be closed in a killed task, so a splice that is killed aborts both.
local function test_a_killed_splice_aborts_its_connections()
  local a, b = stream({}, "waits"), stream({}, "waits")
  Poll.run(function()
    local splicing = Poll.spawn(function() local _, _ = Stream.splice(a, b) end)
    assert(Clock.sleep(Clock.ms(1)))
    splicing:kill()
  end)
  assert(a.aborted and b.aborted and not a.closed and not b.closed)
end

--- The server answers without reading the upload, and closes. The client, which reads only after it has sent all, gets
--- the whole answer: closing on the unread upload would reset its connection. The answer fits in the buffers of the
--- connections, of 128 KiB on macOS: with a longer one, each end would wait for the other to read.
local function test_an_upload_cut_short_gets_its_whole_answer()
  local dir = assert(Fs.mkdtemp("cosmic-stream-splice-"))
  local front <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  local server <close> = assert(Net.listen(Net.unix(dir .. "/s"), { timeout_ns = Clock.seconds(5) }))
  local near <close> = assert(Net.connect(front.address, { timeout_ns = Clock.seconds(5) }))
  local a <close> = assert(front:accept())
  local b <close> = assert(Net.connect(server.address, { timeout_ns = Clock.seconds(5) }))
  local far <close> = assert(server:accept())
  Poll.run(function()
    Poll.spawn(function() local _, _ = Stream.splice(a, b) end)
    Poll.spawn(function()
      assert(Test.chunk(far, 1000) ~= "")
      assert(far:write(string.rep("A", 100000)))
      assert(far:close())
    end)
    assert(near:write(string.rep("u", 30000000)))
    assert(near:shutdown("write"))
    local answer = assert(Stream.read_all(near))
    assert(#answer == 100000, #answer)
  end)
  assert(Fs.remove_tree(dir))
end

--- A write that ends late is movement too, and the idle time runs from the last byte, not from the start of a read.
local function test_idle_time_runs_from_the_last_byte()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  with_pairs(function(near: Net.Conn, a: Net.Conn, b: Net.Conn, far: Net.Conn)
    Poll.run(function()
      local last = 0
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(1500)))
        assert(far:write("x"))
        last = Clock.monotonic_ns()
      end)
      local _, why = Stream.splice(a, b, Clock.ms(2000))
      assert(why ~= nil and why.kind == "timeout", why)
      local idle = Clock.monotonic_ns() - last
      assert(idle >= Clock.ms(1900) and idle < Clock.ms(3000), idle // Clock.ms(1))
    end)
    assert(near:read() == "x")
  end)
end

--- The write of the request ends after 200 ms and its answer comes 400 ms later, within the idle time of 500 ms.
local function test_a_slow_write_counts_as_movement()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local a, b = stream({ "request" }, "waits"), stream({ "answer" }, "waits")
  b.slow_ns = Clock.ms(200)
  b.answers_at = Clock.monotonic_ns() + Clock.ms(600)
  local _, why = Stream.splice(a, b, Clock.ms(500))
  assert(why ~= nil and why.kind == "timeout" and a.wrote == "answer", a.wrote)
end
