local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")
local Waits = require("internal.cosmic.waits")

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

local function test_a_hold_that_passes_more_than_its_most_raises_as_it_closes()
  local function slept(ns: integer, why?: string)
    local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
    assert(Clock.sleep(ns))
    if why ~= nil then error(why, 0) end
  end
  slept(Clock.seconds(10))
  Test.raises(function() slept(Clock.ms(10500)) end, "10.5 s passed on the held clock, more than its 10 s")
  -- What failed the test is what it says.
  Test.raises(function() slept(Clock.seconds(11), "the test's own") end, "the test's own")
  assert(Clock.monotonic_ns() - host_ns() < Clock.seconds(5), "the host has its clock back")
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

--- Poll waits in whole milliseconds, which the clock is not rounded to.
local function test_a_deadline_within_a_millisecond_is_met_exactly()
  local time <close> = Testing.hold()
  Poll.run(function() assert(Clock.sleep(500001)) end)
  assert(time:passed() == 500001, tostring(time:passed()))
end

local function test_a_busy_task_gives_way_though_the_clock_stands_still()
  local _time <close> = Testing.hold()
  local others = false
  Poll.run(function()
    local _ = Poll.spawn(function() others = true end)
    local began = host_ns()
    local give_way = assert(Waits.give_way)
    while not others and host_ns() - began < Clock.seconds(5) do give_way() end
    assert(others, "the busy task kept the thread")
  end)
end

--- A request's limit is counted on the held clock, and no timer beside it is early.
local function test_a_requests_limit_is_the_held_clocks()
  local time <close> = Testing.hold()
  local early = false
  Poll.run(function()
    local silent <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
    local timer = Poll.spawn(function()
      if Clock.sleep(Clock.minutes(10)) then early = true end
    end)
    local url = ("http://127.0.0.1:%d/"):format(assert(silent.address.port))
    local got, why = Http.get(url, { timeout_ns = Clock.seconds(30) })
    assert(got == nil and why.kind == "timeout", tostring(why))
    assert(not early, "a timer of ten minutes ended")
    timer:cancel()
  end)
  assert(time:passed() == Clock.seconds(30), tostring(time:passed()))
end

local function test_a_hold_in_a_run_and_a_sleep_past_the_clocks_end_raise()
  Poll.run(function()
    Test.raises(function() local _ = Testing.hold() end, "before Poll.run")
  end)
  local _time <close> = Testing.hold()
  Test.raises(function() assert(Clock.sleep(math.maxinteger)) end, "would never end")
end
