--- Where the patched VM runs a finalizer: at a Lua function's call of a Lua function, or of a C function that the
--- checker does not count as running no code of the program (patch/lua/19-finalizers-at-calls-gc.txt and
--- 31-finalizers-at-c-calls-run-call.txt), never inside a collection. Each chunk below arms finalizable tables, then loops
--- over calls of C functions alone, allocating enough to finish collections, and reads the count of finalizers that ran
--- before it calls anything else.
local Test = require("cosmic.test")

Test.policy{}

--- Runs `body` after arming 1000 finalizable tables, and returns how many finalizers ran in it: the arming loop's own calls
--- of `setmetatable` may run some, which are not counted.
local function finalized_during(body: string): integer
  local chunk = assert(load([[
    local random = (...).random
    local ran = 0
    local mt = { __gc = function() ran = ran + 1 end }
    for _ = 1, 1000 do setmetatable({}, mt) end
    local before = ran
    ]] .. body .. [[
    local seen = ran - before
    return seen
  ]], "=finalizer_calls", "t"))
  -- `math` is given for `math.random`, which the environment `load` gives a chunk leaves out.
  local seen = chunk(math)
  assert(seen is integer, "the chunk returned no count")
  return seen
end

local function test_a_loop_of_calls_of_a_c_function_runs_the_pending_finalizers()
  -- `setmetatable` runs code of the program (a `__gc` it is given), so its call may run a finalizer: a loop of nothing
  -- else gives back the memory of what it made.
  local seen = finalized_during([[for _ = 1, 200000 do setmetatable({}, mt) end]])
  assert(seen > 0, "no finalizer ran in a loop of setmetatable calls")
end

local function test_a_loop_of_calls_the_checker_counts_inert_runs_none()
  -- `string.rep` (also as a method), `math.max` and `math.random` (a C closure) run no code of the
  -- program, so no finalizer runs at their calls, however much they
  -- allocate (lang/check/tests.tl's [`Tests.inert_callee`]).
  local seen = finalized_during([[
    for i = 1, 200000 do
      local s = string.rep("x", 64 + i % 7); s = s:rep(2); math.max(i, random(3))
    end
  ]])
  assert(seen == 0, tostring(seen) .. " finalizers ran at calls of inert C functions")
end

--- `string.rep`, `string.format` and `table.concat` build a result over 1 KiB in a boxed buffer, and charge the
--- collector with its length as it becomes a string (lauxlib.c's luaL_pushresult): the charge may step the collector,
--- but runs no finalizer inside these inert calls (patch/lua/40-pushresult-empty-no-gc-step.txt).
local boxed_results = [[
  local parts = { string.rep("p", 2000), string.rep("q", 2000) }
  for i = 1, 3000 do
    local s = string.rep("x", 100000 + i % 7)
    s = string.format("%s%d", s, i)
    s = table.concat(parts, "x")
  end
]]

local function test_inert_calls_with_boxed_results_run_none()
  local seen = finalized_during(boxed_results)
  assert(seen == 0, tostring(seen) .. " finalizers ran at inert calls with boxed results")
end

local function test_inert_calls_with_boxed_results_run_none_in_generational_mode()
  collectgarbage("generational")
  local seen = finalized_during(boxed_results)
  collectgarbage("incremental")
  assert(seen == 0, tostring(seen) .. " finalizers ran at inert calls with boxed results in generational mode")
end

local function test_a_call_of_print_runs_none()
  -- `print` of plain values runs no code of the program (core/surface.c's surface_print), so the checker counts it inert
  -- too: no finalizer runs at its calls. It prints a string and a number every 1000 passes, after collections have left
  -- finalizers pending.
  local seen = finalized_during([[
    for i = 1, 200000 do
      local s = string.rep("x", 64 + i % 7)
      if i % 1000 == 0 then print(s, i) end
    end
  ]])
  assert(seen == 0, tostring(seen) .. " finalizers ran at calls of print")
end

local function test_a_loop_of_calls_of_a_value_whose_call_is_a_c_function_runs_them()
  local seen = finalized_during([[
    local inner = setmetatable({}, { __call = rawequal })
    local callable = setmetatable({}, { __call = inner })
    for _ = 1, 200000 do local s = string.rep("x", 100); callable(s); inner(s) end
  ]])
  assert(seen > 0, "no finalizer ran in a loop of calls of a value whose __call is rawequal")
end

local function test_a_generic_for_over_a_c_iterator_runs_them()
  -- `string.gmatch`'s iterator is a C closure the checker does not count, called at each step; the body calls only inert
  -- functions.
  local seen = finalized_during([[
    local text = string.rep("x", 200000)
    for c in text:gmatch(".") do local s = string.rep(c, 100); s = s:upper() end
  ]])
  assert(seen > 0, "no finalizer ran in a generic for over string.gmatch")
end

local function test_a_generic_for_over_ipairs_or_pairs_runs_none()
  -- `ipairs`, `pairs`, their iterators (`next` for `pairs`) and `table.insert` run no code of the program given an array or
  -- a map, so the checker counts them inert (lang/check/tests.tl's [`Tests.table_walker`]): no finalizer runs at their
  -- calls, nor at each step of the loop.
  local seen = finalized_during([[
    local t = {}
    for i = 1, 100000 do table.insert(t, true) end
    for _, v in ipairs(t) do local s = string.rep("x", 100); s = s:upper() end
    for _, v in pairs(t) do local s = string.rep("x", 100); s = s:upper() end
    for _ in next, t do local s = string.rep("x", 100); s = s:upper() end
  ]])
  assert(seen == 0, tostring(seen) .. " finalizers ran in loops over ipairs, pairs and next")
end
