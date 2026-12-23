--- [`lang.speed`] passes work that costs its multiple and refuses work that costs a quadratic more, in instructions or
--- in bytes, with the same count in every run.
local Speed = require("lang.speed")
local Steps = require("internal.cosmic.steps")
local Test = require("cosmic.test")

Test.policy{}

--- Work that costs about `n` steps.
local function linear(n: integer): function()
  return function()
    local sum = 0
    for i = 1, n do
      sum = sum + i % 7
    end
    assert(sum >= 0)
  end
end

--- Work that costs about `n` squared steps.
local function quadratic(n: integer): function()
  return function()
    local sum = 0
    for i = 1, n do
      for j = 1, n do
        sum = sum + (i + j) % 7
      end
    end
    assert(sum >= 0)
  end
end

--- Work of about `n` steps that builds a string of `n` pieces, each time copying what it has.
local function copies(n: integer): function()
  return function()
    local text = ""
    for _ = 1, n do
      text = text .. "a piece of it "
    end
    assert(#text == 14 * n)
  end
end

local function test_four_times_the_linear_work_is_within_five_times()
  local ok, why = Speed.within(linear(500), linear(2000), 5)
  assert(ok, why)
end

local function test_four_times_the_input_of_a_quadratic_form_is_over_ten_times()
  local ok, why = Speed.within(quadratic(20), quadratic(80), 10)
  assert(not ok and why:find("times the cost, over 10 times", 1, true) ~= nil, why)
end

local function test_a_string_copied_at_each_step_is_over_ten_times()
  local small, large = Steps.count(copies(500)), Steps.count(copies(2000))
  assert(large < 5 * small, "the instructions alone are linear")
  local ok, why = Speed.within(copies(500), copies(2000), 10)
  assert(not ok and why:find("bytes", 1, true) ~= nil, why)
end

local function test_a_count_is_the_same_each_time()
  local steps, bytes = Steps.count(linear(2345))
  assert(steps > 2 * 2345 and steps < 10 * 2345 and bytes == 0, tostring(steps) .. " " .. tostring(bytes))
  for _ = 1, 3 do
    local again = Steps.count(linear(2345))
    assert(again == steps, tostring(again) .. " against " .. tostring(steps))
  end
  local _, given = Steps.count(copies(100))
  assert(given >= 14 * 100 * 101 // 2, given)
end

local function test_the_work_of_a_coroutine_is_counted()
  local alone = Steps.count(linear(20000))
  local inside = Steps.count(function()
    coroutine.wrap(linear(20000))()
  end)
  assert(inside > alone - 1000 and inside < alone + 1000, tostring(inside) .. " against " .. tostring(alone))
end

--- What the work raises comes out, and the next count starts anew.
local function test_an_error_in_the_work_ends_the_count()
  local before = Steps.count(linear(100))
  local ok, why = pcall(Steps.count, function()
    linear(5000)()
    error("not today", 0)
  end)
  assert(not ok and why == "not today", tostring(why))
  assert(Steps.count(linear(100)) == before)
end

local function test_a_count_inside_a_count_is_refused()
  local ok, why = pcall(Steps.count, function()
    local _ = Steps.count(linear(1))
  end)
  assert(not ok and tostring(why):find("steps are being counted", 1, true) ~= nil, tostring(why))
end
