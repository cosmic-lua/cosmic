--- Dollars for each solved task, and the ratio of two arms with its interval.
local Solved = require("eval.solved")
local Test = require("cosmic.test")

Test.policy{}

--- `n` runs of each of two tasks, one ten times the other's price, whose costs swing by a fifth; every fifth fails.
local function runs(n: integer, scale: number): {Solved.Run}
  local out: mut {Solved.Run} = {}
  for i = 1, n do
    local swing = 1 + (i % 3 - 1) * 0.2
    out[#out + 1] = { task = "small", cost = 0.01 * swing * scale, passed = i % 5 ~= 0 }
    out[#out + 1] = { task = "large", cost = 0.1 * swing * scale, passed = true }
  end
  return out
end

local function test_a_failed_run_is_paid_for_by_the_solved_ones()
  assert(Solved.cost({ { task = "a", cost = 1, passed = true }, { task = "a", cost = 2, passed = false } }) == 3)
  assert(Solved.cost({ { task = "a", cost = 1, passed = false } }) == nil)
  assert(Solved.cost({}) == nil)
end

--- The ratio of `n` runs of each task to as many at 0.85 of the price, and its interval's ends.
local function cheaper(n: integer): (number, number, number)
  local found = assert(Solved.against(runs(n, 1), runs(n, 0.85)))
  local interval = assert(found.interval)
  return found.ratio, interval.low, interval.high
end

local function test_the_interval_holds_the_ratio_and_narrows_with_more_runs()
  local ratio, low, high = cheaper(6)
  assert(math.abs(ratio - 0.85) < 1e-9 and low < 0.85 and high > 0.85, tostring(low) .. " " .. tostring(high))
  local _, many_low, many_high = cheaper(60)
  assert(many_low < 0.85 and many_high > 0.85 and many_high < 1 and many_high - many_low < (high - low) / 2)
  local _, low_again, high_again = cheaper(6)
  assert(low_again == low and high_again == high)
end

local function test_two_runs_of_a_task_give_no_interval()
  local found = assert(Solved.against(runs(2, 1), runs(2, 0.85)))
  assert(math.abs(found.ratio - 0.85) < 1e-9 and found.interval == nil)
end

local function test_a_task_that_ran_more_often_weighs_no_more()
  local function some(small: integer, large: integer): {Solved.Run}
    local out: mut {Solved.Run} = {}
    for _ = 1, small do
      out[#out + 1] = { task = "small", cost = 0.01, passed = true }
    end
    for _ = 1, large do
      out[#out + 1] = { task = "large", cost = 1, passed = true }
    end
    return out
  end
  local found = assert(Solved.against(some(3, 4), some(3, 3)))
  local interval = assert(found.interval)
  assert(math.abs(found.ratio - 1) < 1e-9 and math.abs(interval.low - 1) < 1e-9 and math.abs(interval.high - 1) < 1e-9)
end

local function test_only_tasks_both_ran_are_compared()
  local base = { { task = "a", cost = 1, passed = true } }
  local other = { { task = "a", cost = 2, passed = true }, { task = "b", cost = 50, passed = true } }
  assert(assert(Solved.against(base, other)).ratio == 2)
  assert(Solved.against(base, { { task = "a", cost = 2, passed = false } }) == nil)
  assert(Solved.against(base, { { task = "b", cost = 2, passed = true } }) == nil)
end
