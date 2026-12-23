--- The count of work the speed tests share. A speed test holds one piece of
--- work to a multiple of another, and counts both in place of timing them: the
--- VM instructions each runs and the bytes Lua's allocator gives it
--- ([`internal.cosmic.steps`]). A count is the same on any machine, under any
--- load and in every run, but for the little that the order of `pairs` moves,
--- so each side is run once and a limit can lie close to what the work costs:
--- 6 for four times the input, where a linear form counts about 4 and a
--- quadratic one 16.
---
--- Work inside a C function that allocates nothing (a search of a string, a
--- statement of SQLite, a parser of the core, a chain of colliding keys in a
--- table) is not counted. A test of such work is held to [`lang.cpu_time`].
local Steps = require("internal.cosmic.steps")

local record Speed
  --- Whether `scaled` costs at most `limit` times what `base` costs, or
  --- `false` and what each cost. Each is called once.
  within: function(base: function(), scaled: function(), limit: number): boolean, string
end

--- How many bytes given count as much as one instruction: about what copying
--- them takes. The bytes show the cost of the C that builds strings and tables,
--- so a string made longer a piece at a time counts as quadratic.
local BYTES_A_STEP <const> = 8

local function cost(steps: integer, bytes: integer): integer
  return steps + bytes // BYTES_A_STEP
end

function Speed.within(base: function(), scaled: function(), limit: number): boolean, string
  local base_steps, base_bytes = Steps.count(base)
  local scaled_steps, scaled_bytes = Steps.count(scaled)
  local small, large = cost(base_steps, base_bytes), cost(scaled_steps, scaled_bytes)
  if large <= limit * small then
    return true, ""
  end
  return false, ("ran %d instructions and was given %d bytes, against %d and %d: %.2f times the cost, over %s times"):format(
    scaled_steps, scaled_bytes, base_steps, base_bytes, large / small, tostring(limit))
end

return Speed
