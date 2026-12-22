local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

--- Taken before any hold, so the host's own.
local host_clock <const> = sys.clock_gettime

--- The host's clock, held or not.
local function host_ns(): integer
  return (assert(host_clock(sys.CLOCK_MONOTONIC)))
end

local function test_a_sleep_is_over_at_once_and_counts_whole()
  local real = host_ns()
  local time <close> = Testing.hold()
  assert(Clock.sleep(Clock.hours(24)))
  assert(time:passed() == Clock.hours(24), tostring(time:passed()))
  assert(host_ns() - real < Clock.seconds(5))
end

local function test_the_wall_clock_goes_on_with_it()
  local _time <close> = Testing.hold({ wall_ns = Clock.seconds(1000) })
  assert(Clock.now_ns() == Clock.seconds(1000))
  assert(Clock.sleep(Clock.minutes(1)))
  assert(Clock.now_ns() == Clock.seconds(1060))
end

local function test_tasks_wake_in_the_order_of_their_deadlines()
  local time <close> = Testing.hold()
  local woke: mut {string} = {}
  Poll.run(function()
    for _, minutes in ipairs({ 3, 1, 2 }) do
      local _ = Poll.spawn(function()
        assert(Clock.sleep(Clock.minutes(minutes)))
        local at = time:passed() // Clock.minutes(1)
        local line = tostring(minutes) .. "@" .. tostring(at)
        woke[#woke + 1] = line
      end)
    end
  end)
  assert(table.concat(woke, " ") == "1@1 2@2 3@3", table.concat(woke, " "))
end

local function test_a_read_that_no_one_answers_times_out_at_its_deadline()
  local time <close> = Testing.hold()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local client <close> = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(30) }))
    local before = time:passed()
    local got, why = client:read(10)
    assert(got == nil and tostring(why):find("timed out", 1, true) ~= nil, tostring(why))
    assert(time:passed() - before == Clock.seconds(30), tostring(time:passed() - before))
  end)
end

local function test_the_clock_runs_with_the_host_while_a_child_lives()
  local time <close> = Testing.hold()
  local started = Test.cosmic({ "-e", "local C = require('cosmic.clock') assert(C.sleep(C.ms(300)))" },
    { timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 0, tostring(ran.code))
  local took = time:passed()
  assert(took >= Clock.ms(200) and took < Clock.seconds(50), tostring(took))
end

local function test_a_close_gives_the_host_its_clock_back()
  do
    local _time <close> = Testing.hold()
    assert(Clock.sleep(Clock.hours(1)))
    Test.raises(function() local _ = Testing.hold() end, "holds the clock already")
  end
  assert(Clock.monotonic_ns() - host_ns() < Clock.minutes(1))
end

--- A hold costs a program that takes none nothing: what it puts in the system calls' place is gone with it.
local function test_a_close_puts_the_system_calls_back()
  local clock, sleep, poll, epoll_wait = sys.clock_gettime, sys.nanosleep, sys.poll, sys.epoll_wait
  do
    local _time <close> = Testing.hold()
    assert(sys.clock_gettime ~= clock and sys.nanosleep ~= sleep and sys.poll ~= poll and sys.epoll_wait ~= epoll_wait)
  end
  assert(sys.clock_gettime == clock and sys.nanosleep == sleep and sys.poll == poll and sys.epoll_wait == epoll_wait)
end
