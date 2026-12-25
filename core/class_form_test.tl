--- The reserved form the patched Lua parser (patch/lua/) reads for the code the compiler writes for a class:
--- `{ ... } @ C` makes the table the constructor makes with the table `C` as its metatable, and `@v` is the
--- metatable of `v`. Only the compiler's loader ([`internal.cosmic.compiled`]) reads them: a chunk of text a program
--- loads cannot spell either.
local Test = require("cosmic.test")
local Compiled = require("internal.cosmic.compiled")

Test.policy{}

--- `string.dump` of `chunk`, which a loader makes: the one place the vararg return of that type meets the single one
--- `string.dump` declares.
local function dump(chunk: function(...: any): any...): string
  return string.dump(chunk) -- checked: not_assignable
end

--- Runs `source` as a chunk and returns its results.
local function run(source: string): any, any, any, any, any, any
  local env: mut {string: any} = { setmetatable = setmetatable, tostring = tostring, string = string, print = print } -- checked: any_use*4
  local chunk, why = Compiled.load(source, "=class_form", env)
  assert(chunk ~= nil, tostring(why))
  return chunk()
end

local function test_a_constructor_followed_by_at_and_a_name_is_a_table_with_that_table_as_its_metatable()
  local method, same, other = run([[
local C = {}; C.__index = C
function C.get(self) return self.n end
local v = { n = 7 } @ C
local w = {} @ C
return v:get(), @v == C and @w == C, @{} == C
]])
  assert(method == 7 and same == true and other == false)
end

local function test_the_class_table_is_the_metatable_of_what_it_is_given_to()
  local shown, closed = run([[
local C = {}; C.__index = C
function C.__tostring(self) return "C#" .. self.n end
function C.__close(self) self.log[#self.log + 1] = "closed " .. self.n end
local log = {}
do
  local a <close> = { n = 1, log = log } @ C
  local b <close> = { n = 2, log = log } @ C
  log[#log + 1] = tostring(a) .. tostring(b)
end
return log[1], log[2] .. "," .. log[3]
]])
  assert(shown == "C#1C#2" and closed == "closed 2,closed 1", tostring(shown) .. " " .. tostring(closed))
end

local function test_the_class_may_be_a_local_an_upvalue_a_global_or_a_path_of_fields()
  local a, b, c, d = run([[
local C = {}; C.__index = C; C.name = "local"
local function make() return {} @ C end
G = {}; G.__index = G; G.name = "global"
local M = { K = {} }; M.K.__index = M.K; M.K.name = "path"
local D = { Inner = { Deep = {} } }; D.Inner.Deep.__index = D.Inner.Deep; D.Inner.Deep.name = "deep"
return make().name, ({} @ G).name, ({} @ M.K).name, ({} @ D.Inner.Deep).name
]])
  assert(a == "local" and b == "global" and c == "path" and d == "deep")
end

local function test_a_class_literal_is_an_expression_that_nests_and_stays_in_its_register()
  local sum, kinds, count = run([[
local A = {}; A.__index = A; function A.v(self) return self.x end
local B = {}; B.__index = B
local function pair(x, y) return x, y end
local t = { { x = 1 } @ A, { x = 2 } @ A, inner = { x = 3, nested = { x = 4 } @ A } @ A }
local first, second = pair({ x = 10 } @ A, { x = 20 } @ B)
local total = t[1]:v() + t[2]:v() + t.inner:v() + t.inner.nested:v() + first:v()
local n = 0
for i = 1, 100 do
  local item = { x = i } @ A
  n = n + item:v()
end
return total, (@first == A and @second == B and @t.inner == A), n
]])
  assert(sum == 1 + 2 + 3 + 4 + 10 and kinds == true and count == 5050, tostring(sum) .. " " .. tostring(count))
end

local function test_at_before_a_value_is_its_metatable_whatever_the_value_is()
  local table_mt, string_mt, number_mt, nil_mt, function_mt, boolean_mt = run([[
local C = {}
return @setmetatable({}, C) == C, (@"x").__index == string, @1 == nil, @nil, @print, @true
]])
  assert(table_mt == true, "a table has its own metatable")
  assert(string_mt == true, "a string has the one the string library gives it")
  assert(number_mt == true and nil_mt == nil and function_mt == nil and boolean_mt == nil)
end

local function test_at_binds_tighter_than_a_comparison_and_looser_than_a_call()
  local a, b, c = run([[
local C = {}; C.__index = C
local function make() return {} @ C end
return @make() == C, @(make()) == C, not (@make() ~= C)
]])
  assert(a == true and b == true and c == true)
end

local function test_a_class_that_is_no_table_is_an_error_naming_it()
  Test.raises(function() run("local D = nil\nreturn {} @ D\n") end, "attempt to use as a class a nil value (local 'D')")
  local again, trouble = pcall(run, "local D = 'text'\nreturn {} @ D\n") -- checked: overload_none
  assert(not again and tostring(trouble):find("attempt to use as a class a string value", 1, true) ~= nil, tostring(trouble))
end

local function test_a_dumped_chunk_runs_after_it_is_loaded_and_names_the_format_of_the_machine_that_wrote_it()
  local chunk = assert(Compiled.load("local C = {}; C.__index = C; C.m = function() return 1 end; return ({} @ C):m()", "=dump", {}))
  local bytes = dump(chunk)
  -- the signature, the version, then the format byte: 1 where this machine's instructions follow Lua's
  assert(bytes:byte(5) == 0x55 and bytes:byte(6) == 1, "format " .. tostring(bytes:byte(6)))
  local again = assert(Compiled.load_binary(bytes, "=dump", {}))
  assert(again() == 1)
  local official = bytes:sub(1, 5) .. string.char(0) .. bytes:sub(7)
  local loaded, why = Compiled.load_binary(official, "=dump", {})
  assert(loaded == nil and tostring(why):find("format mismatch", 1, true) ~= nil, tostring(why))
end

local function test_the_form_needs_a_constructor_before_the_at_and_a_class_after_it()
  local bad = { "return @", "return {} @", "return 1 @ C", "local C = {}\nreturn {} @ C()\n", "return {} @ 1", "return ({}) @ C" }
  local refused = 0
  for _, source in ipairs(bad) do
    local chunk = Compiled.load(source, "=bad", {})
    if chunk == nil then
      refused = refused + 1
    else
      local ran, _ = pcall(chunk)
      if not ran then
        refused = refused + 1
      end
    end
  end
  assert(refused == #bad, "a form was taken: " .. tostring((#bad - refused)))
end

--- The forms a program's text must not reach: the metatable of a string (the host's own `string` behind it), the
--- metatable of a value that hides it, and a table made with a metatable of the chunk's choosing.
local UNREACHABLE = {
  "return (@'').__index",
  "local v = ... return @v",
  "local C = {} return {} @ C",
}

local function test_a_chunk_a_program_loads_from_text_cannot_spell_either_form()
  for _, source in ipairs(UNREACHABLE) do
    local alone, alone_why = load(source)
    local given, given_why = load(source, "=text", "t", {})
    local inner, inner_why = assert(load("return load(...)"))(source)
    local refusal = "'@' is read only in the Lua the compiler writes"
    assert(alone == nil and tostring(alone_why):find(refusal, 1, true) ~= nil, tostring(alone_why))
    assert(given == nil and tostring(given_why):find(refusal, 1, true) ~= nil, tostring(given_why))
    assert(inner == nil and tostring(inner_why):find(refusal, 1, true) ~= nil, tostring(inner_why))
  end
end

local function test_a_metatable_a_value_hides_stays_hidden_from_a_chunk_of_text()
  local hidden = assert(Compiled.load("local M = { __metatable = false }\nreturn {} @ M\n", "=hidden", {}))()
  local read = load("local v = ... return @v")
  local seen: any = if read ~= nil then read(hidden) else nil end
  assert(read == nil and seen == nil, "a chunk of text read the metatable `__metatable` hides")
  local masked = assert(load("local v = ... return getmetatable(v) == false"))
  assert(masked(hidden) == true)
end

local function test_a_program_cannot_ask_load_for_the_mode_that_reads_the_class_forms()
  Test.raises(function() load("return 1", "=text", "tc", {}) end, "mode 'c' is the compiler's")
  Test.raises(function() load("return 1", "=text", "c") end, "mode 'c' is the compiler's")
  local chunk = assert(load("return load('return @\"\"', '=inner', 'tc')"))
  Test.raises(function() chunk() end, "mode 'c' is the compiler's")
end

local function test_the_compilers_loader_takes_text_alone()
  local chunk = assert(Compiled.load("return 1", "=text", {}))
  local bytes = dump(chunk)
  local loaded, why = Compiled.load(bytes, "=bytes", {})
  assert(loaded == nil and tostring(why):find("attempt to load a binary chunk", 1, true) ~= nil, tostring(why))
end

--- The global `load` takes text alone, whatever environment it is given: the bytecode the compiler's forms make (or any
--- other) loads only through the loader of the tree's own bytecode, which in turn takes no text.
local function test_bytecode_loads_through_the_trees_loader_alone()
  local bytes = dump((assert(Compiled.load("local C = {} return @({} @ C) == C", "=text", {}))))
  Test.raises(function() load(bytes, "=bytes", "b", {}) end, "mode 'b' is refused")
  Test.raises(function() load(bytes, "=bytes", "bt", {}) end, "mode 'b' is refused")
  local plain, plain_why = load(bytes, "=bytes", "t", {})
  assert(plain == nil and tostring(plain_why):find("attempt to load a binary chunk", 1, true) ~= nil, tostring(plain_why))
  local bare, bare_why = load(bytes)
  assert(bare == nil and tostring(bare_why):find("attempt to load a binary chunk", 1, true) ~= nil, tostring(bare_why))
  assert(assert(Compiled.load_binary(bytes, "=bytes", {}))() == true)
  local text, text_why = Compiled.load_binary("return 1", "=text", {})
  assert(text == nil and tostring(text_why):find("attempt to load a text chunk", 1, true) ~= nil, tostring(text_why))
  -- A dumped function of no upvalues loads as itself, with no environment to set.
  local no_upvalues = assert(Compiled.load_binary(dump(function(...: any): any... end), "=f", {}))
  assert(type(no_upvalues) == "function" and select("#", no_upvalues()) == 0)
end

local function test_a_class_given_to_a_register_that_holds_no_table_is_an_error()
  local chunk = assert(Compiled.load("local n = 1\nlocal C = {}\nlocal t = {} @ C\nreturn t\n", "=forged", {}))
  local bytes = dump(chunk)
  -- OP_SETCLASS (84, the opcode before OP_EXTRAARG's) with A = 2 (`t`) and B = 1 (`C`), little-endian; a binary chunk
  -- can name any register, so it is written again with A = 0, which holds the number `n`.
  local setclass = string.char(84, 1, 1, 0)
  local at = assert(bytes:find(setclass, 1, true), "the dump holds the instruction")
  assert(bytes:find(setclass, at + 1, true) == nil, "the dump holds it once")
  local forged = bytes:sub(1, at - 1) .. string.char(84, 0, 1, 0) .. bytes:sub(at + 4)
  local forged_chunk = assert(Compiled.load_binary(forged, "=forged", {}))
  Test.raises(function() forged_chunk() end, "attempt to give a class to a number value")
end

--- A program in a page waits by a yield, through the call that runs it.
local function test_what_is_called_may_yield()
  local answer: mut {string} = {}
  local task = coroutine.create(function()
    local got = Compiled.call(function(...: any): any...
      coroutine.yield()
      return (...)
    end, "after the wait")
    answer[1] = tostring(got)
  end)
  assert(coroutine.resume(task))
  assert(answer[1] == nil and coroutine.status(task) == "suspended")
  local ok, why = coroutine.resume(task)
  assert(ok and answer[1] == "after the wait", tostring(why))
end
