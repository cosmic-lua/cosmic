--- File timestamps in nanoseconds since the epoch, as stored and compared by the build.
---
--- This module requires no other modules, because a verdict key and a closure store address depend on the modules
--- that require it.

local record file_time
end

--- Maximum offset from the epoch in seconds (about 146 years), so the difference between a timestamp and the clock
--- fits in a nanosecond integer.
local furthest <const> = (1 << 62) // 1000000000

--- Returns nanoseconds since the epoch for `seconds` and `nanoseconds`, as returned by stat. A file can be dated
--- centuries away (`touch -d 2300-01-01`), past what a nanosecond integer holds. A time further from the epoch than
--- `furthest` is returned as that limit, later or earlier than any clock.
function file_time.ns(seconds: integer, nanoseconds: integer): integer
  if seconds >= furthest then return furthest * 1000000000 end
  if seconds <= -furthest then return -furthest * 1000000000 end
  return seconds * 1000000000 + nanoseconds
end

return file_time
