--- The end of a socket pair sent to another process and held here until
--- it is let go of ([`internal.cosmic.handoff`]).

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Handoff = require("internal.cosmic.handoff")
local raw = require("internal.cosmic.socket")

--- The end passed reaches the receiver connected to the one kept, and is
--- open here too until it is released.
local function test_a_passed_end_is_held_until_it_is_released()
  Poll.run(function()
    local channel = assert(raw.pair())
    local sender <close> = channel[1]!
    local receiver <close> = channel[2]!
    local passed = assert(Handoff.pass(sender:fd(), Clock.monotonic_ns() + Clock.seconds(5)))
    local mine <close> = passed.mine
    local held = passed.sent.socket:fd()
    assert(sys.fd_flags(held) ~= nil, "the end sent is open here")
    assert(Poll.readable(receiver:fd(), Clock.seconds(5)))
    local got = assert(raw.recvfds(receiver:fd(), 1))
    local theirs <close> = got[1]!
    passed.sent:release()
    assert(raw.send(mine:fd(), "hello") == 5)
    assert(Poll.readable(theirs:fd(), Clock.seconds(5)))
    assert(sys.read(theirs:fd(), 16) == "hello")
  end)
end

--- A channel no one reads fills up: an end is then waited on until the
--- deadline, or until the caller says to stop, and closed unsent.
local function test_a_full_channel_is_given_up_on()
  Poll.run(function()
    local channel = assert(raw.pair())
    local sender <close> = channel[1]!
    local receiver <close> = channel[2]!
    local sent, errno = true, 0
    while sent do
      local took, _, number = raw.sendfds(sender:fd(), { sender:fd() })
      sent, errno = took, number or 0
    end
    assert(errno == raw.EAGAIN, "the channel filled: " .. tostring(errno))
    local late, why = Handoff.pass(sender:fd(), Clock.monotonic_ns() + Clock.ms(50))
    assert(late == nil and why ~= "", why)
    local asked = 0
    local stopping = Poll.spawn(function()
      local none, _ = Handoff.pass(sender:fd(), Clock.monotonic_ns() + Clock.seconds(5), function(): boolean
        asked = asked + 1
        return true
      end)
      assert(none == nil, "an end was sent after the caller said to stop")
    end)
    -- Once it waits, room comes, which ends its wait well before the deadline.
    assert(Clock.sleep(Clock.ms(1)))
    local taken = true
    while taken do
      local batch, _, _ = raw.recvfds(receiver:fd(), 1)
      if batch ~= nil then assert(batch[1]!:close()) end
      taken = batch ~= nil
      if taken then assert(Clock.sleep(Clock.ms(1))) end
    end
    assert(stopping:join())
    assert(asked == 1)
  end)
end
