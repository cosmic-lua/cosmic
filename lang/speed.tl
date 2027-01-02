--- Shared work counting for speed tests. A speed test compares one piece of work to a multiple of another by counting
--- instead of timing: it counts the VM instructions run and the bytes Lua's allocator gives each
--- ([`internal.cosmic.steps`]). Counts are the same on any machine, under any load and on every run, except for small
--- variation from `pairs` order. Because of that, one count of each side is enough and the limit can sit close to
--- the real cost: for example, a limit of 6 for four times the input, where linear work counts about 4 and quadratic
--- work counts 16.
---
--- Work inside a C function that allocates nothing (a string search, a SQLite statement, a core parser, or a chain of
--- colliding table keys) is not counted. Tests for that kind of work use [`lang.cpu_time`].
local Steps = require("internal.cosmic.steps")

local record Speed
  --- Returns true if `scaled` costs at most `limit` times what `base` costs, or `false` and the cost of each. `first`
  --- is called before them and not counted: it reads the functions that `base` would be the first to call. It is `base`
  --- itself unless given; give another where the work of `base` can be done only once.
  within: function(base: function(), scaled: function(), limit: number, first?: function()): boolean, string
end

--- Number of allocated bytes counted as one instruction, roughly the cost of copying them. Counting bytes reflects
--- the C work that builds strings and tables, so growing a string a piece at a time counts as quadratic.
local BYTES_A_STEP <const> = 8

local function cost(steps: integer, bytes: integer): integer
  return steps + bytes // BYTES_A_STEP
end

--- Returns what [`Steps.count`] returns for `work`, called on a new stack. The stack of the caller keeps the size that
--- earlier work gave it, and the bytes of a deep recursion would depend on that size.
local function counted(work: function()): integer, integer
  local steps, bytes = 0, 0
  local ran, why = coroutine.resume(coroutine.create(function() steps, bytes = Steps.count(work) end))
  if not ran then error(why, 0) end
  return steps, bytes
end

function Speed.within(base: function(), scaled: function(), limit: number, first?: function()): boolean, string
  if first ~= nil then first() else base() end
  local base_steps, base_bytes = counted(base)
  local scaled_steps, scaled_bytes = counted(scaled)
  local small, large = cost(base_steps, base_bytes), cost(scaled_steps, scaled_bytes)
  if large <= limit * small then
    return true, ""
  end
  return false, ("ran %d instructions and was given %d bytes, against %d and %d: %.2f times the cost, over %s times"):format(
    scaled_steps, scaled_bytes, base_steps, base_bytes, large / small, tostring(limit))
end

return Speed
