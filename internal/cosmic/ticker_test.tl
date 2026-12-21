local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Tickers = require("internal.cosmic.ticker")

local function test_an_armed_timer_wakes_a_loop_waiting_for_none_and_stop_ends_it()
  Poll.run(function()
    local ticker = Tickers.new()
    local due: integer? = nil
    local ticks = 0
    local task = Poll.spawn(function()
      ticker:run(function(): integer return 10 end, function(): integer? return due end, function()
        ticks = ticks + 1
        due = nil
      end)
    end)
    local _, _ = Poll.notifier():wait(Clock.ms(5))
    assert(ticks == 0, "a loop with no deadline waits")
    due = 5
    ticker:armed(5)
    local _, _ = Poll.notifier():wait(Clock.ms(5))
    assert(ticks == 1, "an armed timer wakes the loop: " .. tostring(ticks))
    ticker:stop()
    assert(task:join(Clock.seconds(5)), "stop ends the loop")
  end)
end

local function test_a_timer_armed_later_than_the_plan_leaves_the_wait_alone()
  Poll.run(function()
    local ticker = Tickers.new()
    local ticks = 0
    local task = Poll.spawn(function()
      ticker:run(Clock.monotonic_ns, function(): integer?
        return Clock.monotonic_ns() + Clock.seconds(60)
      end,
        function() ticks = ticks + 1 end)
    end)
    local _, _ = Poll.notifier():wait(Clock.ms(5))
    ticker:armed(Clock.monotonic_ns() + Clock.seconds(120))
    local _, _ = Poll.notifier():wait(Clock.ms(5))
    assert(ticks == 0, "a later timer does not wake the loop: " .. tostring(ticks))
    task:cancel()
    local _, _ = task:join()
  end)
end
