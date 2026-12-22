--- [`await_fixture.await`] ends as soon as what it waits for has come, and names it where it does not come.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local await = require("internal.build.await_fixture").await

local function test_it_ends_once_another_task_has_done_it()
  local done = false
  local looks = 0
  Poll.run(function()
    Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(5)))
      done = true
    end)
    await("the other task", function(): boolean
      looks = looks + 1
      return done
    end, nil, Clock.ms(1))
  end)
  assert(done and looks > 1, tostring(looks))
end

local function test_past_its_limit_it_raises_what_it_waited_for()
  local never = function(): boolean return false end
  Test.raises(function() await("a reply", never, Clock.ms(2), Clock.ms(1)) end, "gave up waiting for a reply")
  local seen = 0
  Test.raises(function()
    await(function(): string return "three, seen " .. tostring(seen) end, function(): boolean
      seen = 2
      return false
    end, 0)
  end, "gave up waiting for three, seen 2")
end
