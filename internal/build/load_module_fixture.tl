--- A module whose top level yields the first of its words, for `load_module_test.tl`.
local record fixture
  went_on: boolean
end

local first = ...
coroutine.yield(first)

local value: fixture = { went_on = true }
return value
