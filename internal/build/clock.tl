--- How long a verb took, for its summary.
local Clock = require("cosmic.clock")

local record clock
end

--- Returns whole milliseconds elapsed since `from` (a [`Clock.monotonic_ns`] reading), the unit used by summaries and
--- [`work.record`]'s elapsed column.
function clock.elapsed_ms(from: integer): integer
  return (Clock.monotonic_ns() - from) // Clock.ms(1)
end

--- Returns the elapsed time since `from` formatted for a summary: "<ms> ms".
function clock.took(from: integer): string
  return tostring(clock.elapsed_ms(from)) .. " ms"
end

return clock
