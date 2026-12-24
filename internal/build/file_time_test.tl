--- Tests of [`internal.build.file_time`].

local Clock = require("cosmic.clock")
local file_time = require("internal.build.file_time")

local function test_a_time_the_clock_can_reach_is_told_whole()
  assert(file_time.ns(2, 3) == 2000000003)
  assert(file_time.ns(-1, 999999999) == -1)
end

--- A time past what an integer of nanoseconds holds is far from now, and its distance from now is told.
local function test_a_time_centuries_away_is_the_furthest_told()
  local now = Clock.now_ns()
  for _, seconds in ipairs({ 10413792000, math.maxinteger }) do
    local at = file_time.ns(seconds, 999999999)
    assert(at > now and now - at < 0, tostring(at))
    local before = file_time.ns(-seconds, 0)
    assert(before < 0 and now - before > now, tostring(before))
  end
  assert(file_time.ns(math.mininteger, 0) == file_time.ns(-10413792000, 0))
end
