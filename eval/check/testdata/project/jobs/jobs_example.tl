--- Worked examples for [`jobs`].
local jobs = require("jobs")

local record Example
end

--- A jobfile's problem is named with its job.
function Example.plan()
  local _, why = jobs.plan('{"build": {"cmd": []}}')
  print(why) -- job build: cmd must be a non-empty array of strings
end

return Example
