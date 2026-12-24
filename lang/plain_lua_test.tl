--- Plain Lua means here what it means to Lua. The rule: where Lua runs a program to its end, cosmic refuses the program,
--- or the program prints what it prints under Lua, or it raises an error. It never runs on with another result.
---
--- The programs are held as the compiler writes them. How `cosmic` runs a file is not: that `print` writes the items of a
--- table, and that a file's returned `main` is called.
---
--- `gives` is what an unpatched Lua 5.5 prints (built from the sources that the vendored Lua is made of, before cosmic's
--- patches), run on the text of the row, so it is written down here and never taken from a run of cosmic. A change that starts to take a program of
--- `REFUSED` moves its row to `TAKEN`, where the result is compared.
local Fs = require("cosmic.fs")
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } },
}

--- One program of plain Lua.
local record Plain
  --- Its text.
  lua: string
  --- What Lua prints for it, without the last newline.
  gives: string
  --- The code of the first error cosmic refuses it with; nil where it takes the program.
  refused?: string
end

--- The programs that print here what they print under Lua.
local TAKEN: {Plain} = {
  { lua = [==[local t = {}
t[#t + 1] = "a"
table.insert(t, "b")
table.insert(t, 1, "c")
print(#t, table.concat(t, ","))]==], gives = "3\tc,a,b" },
  { lua = [==[local t = {}
for i = 1, 3 do t[i] = i * i end
print(#t, table.concat(t, " "))]==], gives = "3\t1 4 9" },
  { lua = [==[local p = { x = 1 }
p.x = 2
print(p.x)]==], gives = "2" },
  { lua = [==[local m = {}
m.a = 1
m.b = 2
m.a = nil
print(m.a, m.b)]==], gives = "nil\t2" },
  { lua = [==[local n = 0
local function step() n = n + 1 end
step() step()
print(n)]==], gives = "2" },
  { lua = [==[local fs = {}
for i = 1, 3 do fs[i] = function() print(i) end end
for _, f in ipairs(fs) do f() end]==], gives = "1\n2\n3" },
  { lua = [==[local x = 10
repeat local y = x x = x - 3 until y < 5
print(x)]==], gives = "1" },
  { lua = [==[local n = 0
for i = 3, 1, -1 do print(i) end
for i = 1, n do print("never", i) end]==], gives = "3\n2\n1" },
  { lua = [==[for x = 0, 1, 0.5 do print(x) end
for x = 1, 2.5 do print(x) end]==], gives = "0.0\n0.5\n1.0\n1\n2" },
  { lua = [==[print(7 // 2, 7 / 2, 7 % 3, -7 // 2, -7 % 3, 7 % -3, 7.5 // 2, -7.5 % 2)]==], gives = "3\t3.5\t1\t-4\t2\t-2\t3.0\t0.5" },
  { lua = [==[print(1 == 1.0, 2 ^ 53, 10 / 2, 1e15, 1e100, 3.0, 100 // 1.0, 3 | 0)]==], gives = "true\t9007199254740992.0\t5.0\t1e+15\t1e+100\t3.0\t100.0\t3" },
  { lua = [==[print(5 ~ 3, 5 & 3, 5 | 3, ~0, 1 << 2, 1 << 63, 1 << 64, -1 >> 60)]==], gives = "6\t1\t7\t-1\t4\t-9223372036854775808\t0\t15" },
  { lua = [==[print(-0.0, 0 / 0 ~= 0 / 0, 1 // 0.0, -1 / 0)]==], gives = "-0.0\ttrue\tinf\t-inf" },
  { lua = [==[print(2 ^ (3 ^ 2), -(2 ^ 2), ("a" .. "b") .. "c", (not true) == false)]==], gives = "512.0\t-4.0\tabc\ttrue" },
  { lua = [==[print(0xff, 0xffffffffffffffff, 9223372036854775807, 9223372036854775808)]==], gives = "255\t-1\t9223372036854775807\t9.2233720368547758e+18" },
  { lua = [==[print("a" < "b", "Z" < "a", "a" < "ab", "10" < "9")]==], gives = "true\ttrue\ttrue\ttrue" },
  { lua = [==[local a, b = 1, 2
a, b = b, a
print(a, b)]==], gives = "2\t1" },
  { lua = [==[local s = "hello world"
print(#s, s:upper(), s:sub(-5), s:sub(2, 3), s:rep(2, "-"), s:reverse())]==], gives = "11\tHELLO WORLD\tworld\tel\thello world-hello world\tdlrow olleh" },
  { lua = [==[print(("a,b,,c"):gsub(",", ";"))
print(("abc"):gsub("%w", "%0%0", 2))
print(("hello"):gsub("l", { l = "L" }))]==], gives = "a;b;;c\t3\naabbc\t2\nheLLo\t2" },
  { lua = [==[local match = ("abc"):match("b")
print(match)]==], gives = "b" },
  { lua = [==[local is, as, mut = 1, 2, 3
is = is + as
as, mut = mut, is
print(is, as, mut)]==], gives = "3\t3\t3" },
  { lua = [==[local continue, asserts, userdata = 1, "x", { mut = 2 }
continue = continue + userdata.mut
print(continue, asserts)]==], gives = "3\tx" },
  { lua = [==[for k, v in ("a=1, b=2"):gmatch("(%w+)=(%w+)") do print(k, v) end]==], gives = "a\t1\nb\t2" },
  { lua = [==[print(("key = value"):find("(%w+) = (%w+)"))
print(("a.b"):find(".", 2, true))]==], gives = "1\t11\tkey\tvalue\n2\t2" },
  { lua = [==[print(("%5.2f|%-5s|%05d|%x|%q|%s"):format(2.5, "a", 42, 255, "a\nb", true))]==], gives = " 2.50|a    |00042|ff|\"a\\\nb\"|true" },
  { lua = [==[print("a\tb\65\x41\u{e9}\z
       c", [[
x]], 'it\'s')]==], gives = "a\tbAAéc\tx\tit's" },
  { lua = [==[print(#"é", utf8.len("é"), utf8.char(233, 8364))]==], gives = "2\t1\té€" },
  { lua = [==[local t = { 3, 1, 2 }
table.sort(t)
print(table.concat(t, " "))
table.sort(t, function(a, b) return a > b end)
print(table.concat(t, " "))]==], gives = "1 2 3\n3 2 1" },
  { lua = [==[local t = { 1, 2, 3 }
print(table.remove(t), table.remove(t, 1), #t)]==], gives = "3\t1\t1" },
  { lua = [==[print(table.unpack({ 1, 2, 3 }))
print((table.unpack({ 1, 2, 3 })))]==], gives = "1\t2\t3\n1" },
  { lua = [==[print(select("#", nil, nil), select(2, "a", "b", "c"))]==], gives = "2\tb\tc" },
  { lua = [==[print(pcall(error, "x"))
print(pcall(function() error("x", 0) end))
print(pcall(function() end))]==], gives = "false\tx\nfalse\tx\ntrue" },
  { lua = [==[print(tostring(nil), tostring(1.5), tostring(true), type(print), type(nil))]==], gives = "nil\t1.5\ttrue\tfunction\tnil" },
  { lua = [==[print(tonumber("0x10"), tonumber(" 5 "), tonumber("5x"), tonumber("z", 36), tonumber("1e1"))]==], gives = "16\t5\tnil\t35\t10.0" },
  { lua = [==[print(math.floor(-1.5), math.ceil(-1.5), math.max(1, 2.5), math.type(1), math.type(1.0), math.tointeger(3.0))]==], gives = "-2\t-1\t2.5\tinteger\tfloat\t3" },
  { lua = [==[print(math.maxinteger // -1, math.mininteger, math.abs(-3), math.fmod(-7, 3))]==], gives = "-9223372036854775807\t-9223372036854775808\t3\t-1" },
  { lua = [==[local t = { { 1, 2 }, { 3 } }
for i, row in ipairs(t) do print(i, #row) end]==], gives = "1\t2\n2\t1" },
  { lua = [==[local t = { a = 1 }
for k, v in pairs(t) do print(k, v) end]==], gives = "a\t1" },
  { lua = [==[local co = coroutine.wrap(function() coroutine.yield("a") coroutine.yield("b") end)
print(co()) print(co())]==], gives = "a\nb" },
  { lua = [==[do local x = 1 print(x) end
local x = "outer"
print(x)]==], gives = "1\nouter" },
  { lua = [==[local i = 0
while true do i = i + 1 if i == 3 then break end end
print(i)]==], gives = "3" },
  { lua = [==[local s = ""
for c in ("abc"):gmatch(".") do s = c .. s end
print(s)]==], gives = "cba" },
  { lua = [==[local record = 1
local class = record + 1
local enum = class + 1
print(record, class, enum)]==], gives = "1\t2\t3" },
  { lua = [==[print(string.pack("<i4", 7):byte(1, -1))]==], gives = "7\t0\t0\t0" },
  { lua = [==[print((("x"):rep(3)), ("%d"):format(3), #{ 1, 2, 3 })]==], gives = "xxx\t3\t3" },
}

--- The programs that Lua runs to their end and that raise here: an integer result that no integer holds.
local RAISES: {Plain} = {
  { lua = [==[local h = 5381
for i = 1, 20 do h = h * 33 + i end
print(h)]==], gives = "-1465133955980581737" },
  { lua = [==[local m = math.maxinteger
print(m + 1)]==], gives = "-9223372036854775808" },
  { lua = [==[local m = math.mininteger
print(-m)]==], gives = "-9223372036854775808" },
  { lua = [==[local m = math.mininteger
print(m // -1)]==], gives = "-9223372036854775808" },
  { lua = [==[print(math.abs(math.mininteger))]==], gives = "-9223372036854775808" },
}

--- The programs of Lua that cosmic refuses, so that none of them runs with another meaning. The code of each is pinned: a
--- program that is refused for another fault than the one its row is here for shows nothing.
local REFUSED: {Plain} = {
  { lua = [==[local g = print
local pick = coroutine.wrap(function() coroutine.yield(print) end)
local y = pick
(g)("hi")
print(type(y))]==], gives = "hi\nnil", refused = "call_on_new_line" },
  { lua = [==[local n = 3
print("n=" .. n)]==], gives = "n=3", refused = "concat_type" },
  { lua = [==[local n = 3
print(n > 2 and "big" or "small")]==], gives = "big", refused = "and_ternary" },
  { lua = [==[local a, b, c = true, false, true
print(a and b or c)]==], gives = "true", refused = "mixed_operators" },
  { lua = [==[local t = {}
if #t then print("yes") end]==], gives = "yes", refused = "literal_needs_type" },
  { lua = [==[print("10" + 1)]==], gives = "11", refused = "operand_type" },
  { lua = [==[local t = { 1, 2, 3 }
print(t[1] + t[2])]==], gives = "3", refused = "nil_not_allowed" },
  { lua = [==[local t = { 1, 2, 3 }
t[2] = 5
print(t[2])]==], gives = "5", refused = "array_hole" },
  { lua = [==[local t = { 1, 2, 3 }
print(t[(1 + 3) / 2])]==], gives = "2", refused = "float_key" },
  { lua = [==[local t = { 1, nil, 3 }
print(t[3])]==], gives = "3", refused = "array_of_optional" },
  { lua = [==[print(tonumber("5") + 1)]==], gives = "6", refused = "nil_not_allowed" },
  { lua = [==[local function one() return 1 end
print(one())]==], gives = "1", refused = "return_unexpected" },
  { lua = [==[local function add(a, b) return a + b end
print(add(1, 2))]==], gives = "3", refused = "param_untyped" },
  { lua = [==[x = 1
print(x)]==], gives = "1", refused = "unknown_variable" },
  { lua = [==[function f() print("hi") end
f()]==], gives = "hi", refused = "bare_function" },
  { lua = [==[print "hi"]==], gives = "hi", refused = "string_call" },
  { lua = [==[local T = {}
function T:m() return 1 end
print(T:m())]==], gives = "1", refused = "method_in_record" },
  { lua = [==[local P = {}
P.__index = P
print(setmetatable({ n = 3 }, P).n)]==], gives = "3", refused = "literal_needs_type" },
  { lua = [==[for i = 1, 3 do
  if i == 2 then goto next end
  print(i)
  ::next::
end]==], gives = "1\n3", refused = "label_or_goto" },
  { lua = [==[local t = { 1; 2 }
print(#t)]==], gives = "2", refused = "semicolon" },
  { lua = [==[--[[ a
comment ]]
print(1)]==], gives = "1", refused = "long_comment" },
  { lua = [==[local s = "a"
s:upper()
print(s)]==], gives = "a", refused = "value_unused" },
  { lua = [==[local x = 1
local x = 2
print(x)]==], gives = "2", refused = "shadows" },
  { lua = [==[print(string.format("%d", 3.0))]==], gives = "3", refused = "not_assignable" },
  { lua = [==[local ok, e = pcall(error, { code = 2 })
print(ok, e.code)]==], gives = "false\t2", refused = "any_use" },
  { lua = [==[for i = 1, 0 do print("never", i) end
print("end")]==], gives = "end", refused = "loop_never_counts" },
  { lua = [==[print(0x1p4)]==], gives = "16.0", refused = "hex_float" },
  { lua = [==[print(0xffffffffffffffffff)]==], gives = "-1", refused = "hex_wraps" },
  { lua = [==[local t = { a = 1 }
print(t.b)]==], gives = "nil", refused = "field_unknown" },
}

local type Session = function(source: string, module?: string, modules?: {string: string}): Programs.Run

--- The checker over the real standard library.
local function session(): Session
  return Programs.session((assert(Fs.read("lang/prelude.d.tl"))), (assert(Fs.read("lang/stdlib.d.tl"))))
end

--- The code of the first error of `run`, the parser's and the scope builder's first; "" where there is none.
local function first_code(run: Programs.Run): string
  return run.before[1] or Programs.codes(run):match("^%S*") or ""
end

--- Runs `lua` and returns whether it came to its end, and what it printed (the error, where it raised).
local function printed(lua: string): boolean, string
  local lines: mut {string} = {}
  local function collect(...: any)
    local words: mut {string} = {}
    for i = 1, select("#", ...) do
      words[i] = tostring((select(i, ...)))
    end
    lines[#lines + 1] = table.concat(words, "\t")
  end
  local chunk = assert(load("local print = ... " .. lua, "=plain", "t"))
  local ok, why = pcall(function() chunk(collect) end)
  if not ok then
    return false, tostring(why)
  end
  return true, table.concat(lines, "\n")
end

--- Asserts that `got` of the program `plain` is `wanted`.
local function holds(got: string, wanted: string, plain: Plain)
  assert(got == wanted, "wanted [" .. wanted .. "], got [" .. got .. "] of\n" .. plain.lua)
end

local function test_a_program_that_is_taken_prints_what_lua_prints()
  local check = session()
  for i, plain in ipairs(TAKEN) do
    local run = check(plain.lua, "p" .. tostring(i))
    holds(first_code(run), "", plain)
    local ended, text = printed(Programs.lua(run))
    assert(ended, plain.lua .. "\nraised " .. text)
    holds(text, plain.gives, plain)
  end
end

local function test_an_integer_result_that_does_not_fit_raises()
  local check = session()
  for i, plain in ipairs(RAISES) do
    local run = check(plain.lua, "p" .. tostring(i))
    holds(first_code(run), "", plain)
    local ended, text = printed(Programs.lua(run))
    assert(not ended, plain.lua .. "\nprinted " .. text)
    assert(text:find("which no integer holds", 1, true), plain.lua .. "\nraised " .. text)
  end
end

local function test_the_rest_of_lua_is_refused()
  local check = session()
  for i, plain in ipairs(REFUSED) do
    holds(first_code(check(plain.lua, "p" .. tostring(i))), plain.refused or "", plain)
  end
end
