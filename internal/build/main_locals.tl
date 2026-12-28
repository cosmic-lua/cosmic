--- Counts the maximum number of local variables in a module's main Lua chunk, which [`internal.build.pipeline`] keeps
--- under a limit. Lua allows 200 local variables per function, and a module's main chunk is a function. A file at the
--- limit builds alone but fails when two changes that each add a top-level local are merged, so the enforced limit
--- leaves room.
---
--- The count comes from Lua itself on the code [`lang.codegen`] writes, not from reading the Teal source. Which
--- locals the generator emits (a class table, an import read as a value, a `<const>` Lua folds) is its choice, so
--- this module probes the chunk. It loads the chunk with `n` locals in front. The largest `n` that fits is the room
--- the chunk leaves under Lua's 200 ([`internal.build.lua_tail`]'s `fits_with`). Nothing runs: each chunk is compiled
--- and dropped.
local LuaTail = require("internal.build.lua_tail")

local record MainLocals
  --- Returns the maximum number of local variables the main chunk of `lua` holds at one point (including nested
  --- blocks) if that exceeds `limit`. Returns nil otherwise, including if `lua` does not compile or if Lua refuses it
  --- for a reason other than too many locals (such as too many registers). One load settles the common case.
  over: function(lua: string, limit: integer): integer?
end

--- Lua's limit on the locals of a function.
local LIMIT <const> = 200

--- Returns true if Lua's error message `trouble` reports too many local variables and nothing else. A chunk that
--- needs too many registers fails with a different message, which the prepended locals can trigger.
local function crowded(trouble: string): boolean
  return trouble:find("too many local variables", 1, true) ~= nil
end

--- Returns the number of local variables the main chunk of `lua` holds, found by the maximum number of locals that
--- fit in front of it. Returns nil if `lua` does not compile alone. A refusal that does not report too many locals
--- counts as a fit, because registers ran out rather than locals.
local function count(lua: string): integer?
  local alone, _ = LuaTail.fits_with(lua, 0)
  if not alone then
    return nil
  end
  local low, high = 0, LIMIT
  while low < high do
    local middle = (low + high + 1) // 2
    local fits, trouble = LuaTail.fits_with(lua, middle)
    if fits or not crowded(trouble) then
      low = middle
    else
      high = middle - 1
    end
  end
  return LIMIT - low
end

function MainLocals.over(lua: string, limit: integer): integer?
  local fits, trouble = LuaTail.fits_with(lua, LIMIT - limit)
  -- A refusal for too many registers does not count locals. Return nil for that and for a chunk Lua refuses on its
  -- own.
  if fits or not crowded(trouble) then
    return nil
  end
  local held = count(lua)
  if held ~= nil and held > limit then
    return held
  end
  return nil
end

return MainLocals
