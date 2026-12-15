local Assertions = require("internal.build.assertions")

--- Each of these runs in a worker that has installed the counting `assert`
--- as the global, so `assert` below is the one under test.

local function tail(condition: any, message?: any): any...
  return assert(condition, message)
end

local function position_of(f: function(): any...): any
  local ok, message = pcall(f)
  assert(not ok)
  return message
end

local function test_it_counts_each_call_through_a_tail_call_a_helper_and_a_capture()
  local capture = assert -- checked: overload_value
  Assertions.reset()
  local before = Assertions.count()
  assert(true)
  capture(true)
  tail(true)
  local _, _ = pcall(tail, false, "x")
  assert(Assertions.count() == before + 4, "counted " .. tostring(Assertions.count()))
end

--- `v!` calls the global `must`, which the worker counts as it counts `assert`.
local function test_a_must_is_counted()
  local held: boolean? = false
  Assertions.reset()
  local _ = held!
  assert(Assertions.count() == 1, "counted " .. tostring(Assertions.count()))
end

--- `must` passes `false` and raises at nil alone: with the reason it is given, a string gaining the caller's position.
local function test_a_must_raises_at_nil_alone()
  local function find(on: boolean?): (boolean) | (nil, string)
    if on == nil then
      return nil, "gone"
    end
    return on
  end
  assert(find(false)! == false)
  local message = position_of(function()
    local _ = find(nil)!
  end)
  assert(tostring(message):find("assertions_test:%d+: gone$"), tostring(message))
  local bare = position_of(function()
    local v: string? = nil
    local _ = v!
  end)
  assert(tostring(bare):find(": the value before `!` is nil", 1, true), tostring(bare))
end

local function test_reset_starts_from_zero()
  assert(true)
  Assertions.reset()
  assert(Assertions.count() == 0)
end

local function test_it_answers_every_argument_of_a_passing_call()
  local a, b, c = assert(1, "two", 3)
  assert(a == 1 and b == "two" and c == 3)
  assert(select("#", assert(true, nil, nil)) == 3)
end

local function test_a_failing_call_in_tail_position_reports_the_helpers_position()
  local message = position_of(function(): any... return tail(false, "boom") end)
  assert(tostring(message):find("assertions_test:7: boom", 1, true), tostring(message))
end

local function test_a_failing_call_reports_the_position_of_its_caller()
  local message = position_of(function() assert(false, "plain") end)
  assert(tostring(message):find("assertions_test:", 1, true) and tostring(message):find(": plain", 1, true),
    tostring(message))
end

local function test_a_missing_message_is_assertion_failed()
  local message = position_of(function() assert(false) end)
  assert(tostring(message):find(": assertion failed!", 1, true), tostring(message))
  local nilled = position_of(function() assert(nil) end)
  assert(tostring(nilled):find(": assertion failed!", 1, true), tostring(nilled))
end

local function test_arguments_after_the_message_are_dropped_from_a_failure()
  local message = position_of(function() assert(nil, "m", "extra", 3) end)
  assert(tostring(message):find(": m$"), tostring(message))
end

local function test_a_message_that_is_not_a_string_is_raised_as_it_is()
  local value = {} -- checked: literal_needs_type
  assert(position_of(function() assert(false, value) end) == value)
  assert(position_of(function() assert(false, 42) end) == 42)
end

local function test_no_condition_is_a_bad_argument()
  local message = position_of(function() (assert as function(...: any): any...)() end) -- checked: cast_refused
  assert(tostring(message):find("bad argument #1 to 'assert' (value expected)", 1, true), tostring(message))
end

--- Values packed with their count, as `table.pack` gives them.
local record Packed is {any}
  n: integer
end

--- `call` run protected with `...`: what `pcall` answers, packed with its count.
local function protected(call: function(...: any): any..., ...: any): table.PackTable<any>
  local results: table.PackTable<any>? = nil
  local ran, raised = pcall(function(...: any)
    results = table.pack(true, call(...))
  end, ...)
  if ran then
    return results!
  end
  return table.pack(false, raised)
end

--- What `f` does with `...`, called from this one line so that a position
--- in a failure's message is the same whichever `assert` it is.
local function outcome(f: function(...: any): any..., ...: any): table.PackTable<any>
  return protected(function(...: any): any... return f(...) end, ...)
end

--- The same, with the `assert` called in tail position.
local function tail_outcome(f: function(...: any): any..., ...: any): table.PackTable<any>
  local function call(...: any): any... return f(...) end
  return protected(call, ...)
end

local function same(a: table.PackTable<any>, b: table.PackTable<any>, case: string)
  local an, bn = a.n, b.n
  assert(an == bn, case .. ": " .. tostring(an) .. " results against " .. tostring(bn))
  for i = 1, an do
    assert(rawequal(a[i], b[i]), case .. ": result " .. tostring(i) .. " is " .. tostring(a[i]) ..
        " against Lua's " .. tostring(b[i]))
  end
end

--- The counting `assert` behaves in every case as Lua's own does: the
--- same results, the same raised value, the same message and position. A
--- Lua upgrade that changes `luaB_assert` fails here rather than
--- drifting.
local function test_it_answers_as_luas_own_assert_does()
  local value = {} -- checked: literal_needs_type
  local function hole(): any return nil end -- checked: any_use
  local cases: {string: Packed} = {
    ["true"] = table.pack(true) as Packed, -- checked: cast_refused
    ["values"] = table.pack(1, "two", nil, 4) as Packed, -- checked: cast_refused
    ["false"] = table.pack(false) as Packed, -- checked: cast_refused
    ["nil"] = table.pack(nil) as Packed, -- checked: cast_refused
    ["no arguments"] = table.pack() as Packed, -- checked: cast_refused
    ["a message"] = table.pack(false, "m") as Packed, -- checked: cast_refused
    ["a message and more"] = table.pack(nil, "m", "extra", 3) as Packed, -- checked: cast_refused
    ["a format in the message"] = table.pack(false, "%d %s") as Packed, -- checked: cast_refused
    ["a number message"] = table.pack(false, 42) as Packed, -- checked: cast_refused
    ["a table message"] = table.pack(false, value) as Packed, -- checked: cast_refused
    ["a nil message and more"] = table.pack(false, hole(), "x") as Packed, -- checked: cast_refused
  }
  local lua_assert = Assertions.lua_assert as function(...: any): any... -- checked: cast_refused
  -- Taken after install, it would be the counting one, held to itself.
  assert(not rawequal(lua_assert, assert), "internal.build.assertions took the counting assert as Lua's") -- checked: overload_value
  for case, args in pairs(cases) do
    local n = args.n
    same(outcome(assert, table.unpack(args, 1, n)), outcome(lua_assert, -- checked: overload_value
      table.unpack(args, 1, n)), case)
    same(tail_outcome(assert, table.unpack(args, 1, n)), tail_outcome(lua_assert, -- checked: overload_value
      table.unpack(args, 1, n)), case .. " (tail call)")
  end
end
