--- A function of a binary chunk that is read at its first call (patch/lua/95-body-on-demand-01-declared.txt), with each
--- allocation of the read refused in turn: the call raises, and the next call reads the function whole.
local AllocationFixture = require("internal.build.allocation_fixture")
local Test = require("cosmic.test")
local Compiled = require("internal.cosmic.compiled")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

local LONG <const> = "a text of more than forty characters, so a long one"

--- The chunk makes the function `made` at a call with no argument, and calls it at one with an argument.
local source = [[
if ... == nil then
  local offset = 1000
  function made(a)
    local names = { "one", "]] .. LONG .. [[", 3.5 }
    local function nested(b) return a + b + offset end
    return nested(20), names[2]
  end
  return
end
return made(...)
]]

local function dump(chunk: function(...: any): any...): string
  return string.dump(chunk)
end

local function bytes_of_source(): string
  local chunk, why = Compiled.load(source, "=demand", {})
  assert(chunk ~= nil, tostring(why))
  return dump(chunk)
end

local function check(chunk: function(...: any): any..., when: string)
  local sum, long = chunk(1)
  assert(sum == 1021 and long == LONG, "wrong " .. when)
end

local function test_a_read_refused_memory_part_way_is_made_again_by_the_next_call()
  local bytes = bytes_of_source()
  for after = 0, 1000 do
    local chunk = assert(Compiled.load_binary(bytes, "=demand", {}))
    chunk()
    testing.fail_allocations(after)
    local ok = pcall(chunk, 1) -- checked: alternatives_as_value
    local refused = testing.allow_allocations()
    collectgarbage("collect")
    check(chunk, "after refusal " .. tostring(after))
    if refused == 0 then
      assert(ok, "the call fails with all its memory")
      assert(after > 5, "the read asks for memory: " .. tostring(after))
      return
    end
  end
  error("the call never ran with all its memory")
end

local function test_a_chunk_is_loaded_or_refused_whenever_an_allocation_fails()
  local bytes = bytes_of_source()
  local ended = AllocationFixture.under_every_failure(function()
    local chunk, why = Compiled.load_binary(bytes, "=demand", {})
    assert(chunk ~= nil, why)
    chunk()
    check(chunk, "under refusals")
  end)
  assert(ended > 5, "loading a chunk allocates")
end

--- A closing method and a finalizer are read as they are given, so each runs though memory is out when it is first called.
local function test_a_close_and_a_finalizer_first_called_with_no_memory_run()
  local chunk, why = Compiled.load([[
local closed, finalized = false, false
local closing = setmetatable({}, { __close = function() closed = true end })
setmetatable({}, { __gc = function() finalized = true end })
local function deep(n) if n > 0 then deep(n - 1) end end
local function work()
  local held <close> = closing
  -- Leaves room for more calls: with none, and no memory for it, Lua puts a finalizer off to a later call.
  deep(60)
  refuse(0)
  return {}
end
local ok = pcall(work)
collect()
allow()
return ok, closed, finalized
]], "=demand", {})
  assert(chunk ~= nil, tostring(why))
  local env: mut {string: any} = {
    setmetatable = setmetatable, pcall = pcall, collect = collectgarbage, -- checked: any_use
    refuse = testing.fail_allocations, allow = testing.allow_allocations, -- checked: any_use*2
  }
  local ok, closed, finalized = assert(Compiled.load_binary(dump(chunk), "=demand", env))()
  assert(ok == false, "the table is refused")
  assert(closed == true, "the close did not run")
  assert(finalized == true, "the finalizer did not run")
end

--- Each read of a closing method and of a finalizer refused in turn: a value that was given one still has it run. The
--- class form, as the compiler writes it, and `setmetatable` give them. A class with weak values does not hold its
--- methods, and nothing else here does, so one is also read while the collection that a refusal starts would free it.
local function test_a_close_and_a_finalizer_whose_read_is_refused_still_run()
  local chunk, why = Compiled.load([[
local mode, after, once = ...
if mode == nil then
  -- `finalized` is one more where the class form raised once it had given the class.
  return closed == 1, finalized >= given
end
local function class()
  return setmetatable({
    __close = function() closed = closed + 1 end,
    __gc = function() finalized = finalized + 1 end,
  }, { __mode = mode })
end
local function called(made, class)
  refuse(after, once)
  setmetatable(made, class)
end
local function formed(holds, class)
  refuse(after, once)
  holds[1] = { } @ class
end
for _, give in ipairs({ called, formed }) do
  local made, holds = {}, { false }
  pcall(give, give == called and made or holds, class())
  allow()
  if getmetatable(made) ~= nil or holds[1] then given = given + 1 end
end
local Class = class()
local closing = { } @ Class
given = given + 1
pcall(function()
  refuse(after, once)
  local held <close> = closing
end)
allow()
]], "=demand", {})
  assert(chunk ~= nil, tostring(why))
  local bytes = dump(chunk)
  for _, mode in ipairs({ "", "v" }) do
    for _, once in ipairs({ true, false }) do
      for after = 0, 20 do
        local env: mut {string: any} = {
          setmetatable = setmetatable, getmetatable = getmetatable, pcall = pcall, ipairs = ipairs, -- checked: any_use*3
          refuse = testing.fail_allocations, allow = testing.allow_allocations, -- checked: any_use*2
          closed = 0, finalized = 0, given = 0, -- checked: any_use*3
        }
        local run = assert(Compiled.load_binary(bytes, "=demand", env))
        run(mode, after, once)
        collectgarbage("collect")
        collectgarbage("collect")
        -- Refused for good, the read at the call of a method fails as the one before it did.
        if mode == "" and once then
          local closed, finalized = run()
          assert(closed == true, "no close after refusal " .. tostring(after))
          assert(finalized == true, "no finalizer after refusal " .. tostring(after))
        end
      end
    end
  end
end
