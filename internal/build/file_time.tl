--- A file's time in nanoseconds since the epoch, as the build keeps it and compares it.
---
--- It requires nothing, since a verdict's key and a closure store's address turn on the modules that ask it.

local record file_time
end

--- How far from the epoch a time is told, in seconds: some 146 years, so that a time and the clock's difference is one
--- an integer of nanoseconds holds.
local furthest <const> = (1 << 62) // 1000000000

--- The nanoseconds since the epoch of `seconds` and `nanoseconds`, as a stat gives them. A file can be dated centuries
--- away (`touch -d 2300-01-01`), past what an integer of nanoseconds holds: such a time is the furthest one told, later
--- or earlier than any clock's.
function file_time.ns(seconds: integer, nanoseconds: integer): integer
  if seconds >= furthest then return furthest * 1000000000 end
  if seconds <= -furthest then return -furthest * 1000000000 end
  return seconds * 1000000000 + nanoseconds
end

return file_time
