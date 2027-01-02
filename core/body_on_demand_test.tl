--- A binary chunk's functions are read when they are first called (patch/lua/95-body-on-demand-01-declared.txt): what one
--- holds is the same whether it is asked before its first call or after it, and bytes cut short are refused.
local Test = require("cosmic.test")
local Compiled = require("internal.cosmic.compiled")

Test.policy{}

--- `string.dump` of `chunk`, in the one place where the two types of a function meet.
local function dump(chunk: function(...: any): any...): string
  return string.dump(chunk)
end

local function bytes_of(source: string): string
  local chunk, why = Compiled.load(source, "=demand", {})
  assert(chunk ~= nil, tostring(why))
  return dump(chunk)
end

--- Runs `source` from its binary chunk and returns its results.
local function run(source: string): any, any, any, any
  local env: mut {string: any} = { dump = string.dump, pcall = pcall } -- checked: any_use
  local chunk, why = Compiled.load_binary(bytes_of(source), "=demand", env)
  assert(chunk ~= nil, tostring(why))
  return chunk()
end

local functions = [[
local first, second = "one", 2
local function inner(a, b)
  local sum = a + b
  return function() return first, second, sum, "a text of more than forty characters, so a long one" end
end
]]

local function test_a_function_runs_the_same_at_its_first_call_and_its_second()
  for _, calls in ipairs({ "return inner(3, 4)()", "inner(3, 4)() return inner(3, 4)()" }) do
    local one, two, sum, long = run(functions .. calls)
    assert(one == "one" and two == 2 and sum == 7, tostring(one) .. tostring(two) .. tostring(sum))
    assert(long == "a text of more than forty characters, so a long one")
  end
end

local function test_a_function_dumped_before_its_first_call_is_dumped_whole()
  local unread, read = run(functions .. "local unread = dump(inner) inner(1, 2)() return unread, dump(inner)")
  assert(unread == read and unread ~= nil, "the two dumps differ")
  local bytes = bytes_of(functions .. "return inner")
  local again = assert(Compiled.load_binary(bytes, "=demand", {}))
  assert(dump(again) == bytes, "a loaded chunk is dumped as it was")
end

local function test_an_error_in_a_function_read_at_its_call_names_its_line_and_its_variable()
  local ok, why = run("local t\nlocal function raise()\n  local u = t\n  return u.field\nend\nreturn pcall(raise)")
  assert(ok == false and tostring(why) == "demand:4: attempt to index a nil value (local 'u')", tostring(why))
end

local function test_a_binary_chunk_cut_short_is_refused_at_every_length()
  local bytes = bytes_of(functions .. "return inner")
  for length = 1, #bytes - 1 do
    local chunk, why = Compiled.load_binary(bytes:sub(1, length), "=demand", {})
    assert(chunk == nil and why ~= nil, "a chunk of " .. tostring(length) .. " bytes loads")
  end
end

local function test_a_damaged_chunk_is_refused_or_dumped_without_a_fault()
  local bytes = bytes_of(functions .. "return inner")
  local loads = 0
  for at = 1, #bytes do
    for _, byte in ipairs({ 0, 1, 127, 255 }) do
      local damaged = bytes:sub(1, at - 1) .. string.char(byte) .. bytes:sub(at + 1)
      local chunk = Compiled.load_binary(damaged, "=demand", {})
      if chunk ~= nil then
        loads = loads + 1
        local _, _ = pcall(dump, chunk)
      end
    end
  end
  assert(loads > 0, "some damage is not seen at the load")
end
