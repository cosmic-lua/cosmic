--- The count of a call's work provided by core/coverage.c: the same on any
--- machine and under any load, which no clock is.
--- @kind binding

local record steps
  --- Calls `work` and returns the VM instructions it ran, those of the
  --- coroutines it made with them (short of up to 1,000 for each, and
  --- none for one made outside any count or budget), and the
  --- bytes Lua's allocator gave it: the whole of each block made or made
  --- larger. The garbage collector stands still meanwhile. Work inside a C
  --- function that allocates nothing is not counted. Raises what `work`
  --- raises, and where a count or an instruction budget is already on.
  count: function(work: function()): integer, integer
end

return steps
