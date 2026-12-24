--- Arithmetic of integers whose result needs more than 64 bits raises (patch/lua/66-overflow-declared.txt and those
--- after it), from each instruction the compiler picks, from arithmetic on a string's number and from a metamethod's
--- fallback; every result that fits is what Lua gives.

local Number = require("cosmic.number")
local Test = require("cosmic.test")

Test.policy{}

local MIN <const> = math.mininteger
local MAX <const> = math.maxinteger

--- The value of the Lua expression `body`, where `a` and `b` name `a` and `b`, or the error it raises. Lua source, so
--- that a constant reaches the compiler of the VM as written and a string can be an operand.
local function value(body: string, a?: any, b?: any): boolean, any
  local chunk = assert(load("local a, b = ...; return " .. body, "=sum", "t"))
  return pcall(chunk, a, b)
end

--- Asserts that `body` raises the error of an overflow in `said`, such as `1 + 2`. An operation on a string is a call of
--- its metamethod, a C function, so its error names no line.
local function refused(body: string, said: string, a?: any, b?: any)
  local ok, why = value(body, a, b)
  local place = if a is string or b is string then "" else "sum:1: " end
  local wanted = place .. "attempt to compute " .. said .. ", which no integer holds"
  assert(not ok and tostring(why):sub(1, #wanted) == wanted, ("%s: %s"):format(body, tostring(why)))
end

--- Asserts that `body` is the integer `wanted`.
local function gives(body: string, wanted: integer, a?: any, b?: any)
  local ok, got = value(body, a, b)
  assert(ok and math.type(got) == "integer" and got == wanted, ("%s: %s"):format(body, tostring(got)))
end

local function test_registers_raise()
  refused("a + b", ("%d + 1"):format(MAX), MAX, 1)
  refused("a + b", ("%d + -1"):format(MIN), MIN, -1)
  refused("a - b", ("%d - 1"):format(MIN), MIN, 1)
  refused("a - b", ("0 - %d"):format(MIN), 0, MIN)
  refused("a * b", ("%d * 2"):format(MAX), MAX, 2)
  refused("a * b", ("%d * -1"):format(MIN), MIN, -1)
  refused("a * b", "4294967296 * 2147483648", 1 << 32, 1 << 31)
  refused("a // b", ("%d // -1"):format(MIN), MIN, -1)
  refused("-a", ("0 - %d"):format(MIN), MIN)
end

local function test_an_operand_in_the_instruction_raises()
  refused("a + 1", ("%d + 1"):format(MAX), MAX)
  refused("1 + a", ("%d + 1"):format(MAX), MAX)
  refused("a - 1", ("%d - 1"):format(MIN), MIN)
  refused("a - -1", ("%d - -1"):format(MAX), MAX)
  refused("a + -1", ("%d + -1"):format(MIN), MIN)
  refused("a + 1000000", ("%d + 1000000"):format(MAX), MAX)
  refused("a - 1000000", ("%d - 1000000"):format(MIN), MIN)
  refused("a * 3", ("%d * 3"):format(MAX), MAX)
  refused("a // -1", ("%d // -1"):format(MIN), MIN)
end

local function test_constants_raise_where_they_run()
  refused("0x7fffffffffffffff + 1", ("1 + %d"):format(MAX))
  refused("-0x7fffffffffffffff - 2", ("%d - 2"):format(-MAX))
  refused("0x7fffffffffffffff * 2", ("2 * %d"):format(MAX))
  refused("-0x8000000000000000", ("0 - %d"):format(MIN))
  refused("0x8000000000000000 // -1", ("%d // -1"):format(MIN))
  gives("a and 1 or 0x7fffffffffffffff + 1", 1, true)
end

local function test_a_number_in_a_string_raises()
  refused("a + b", ("%d + 1"):format(MAX), ("%d"):format(MAX), 1)
  refused("a - b", ("%d - 1"):format(MIN), MIN, "1")
  refused("a * b", ("%d * 2"):format(MAX), ("%d"):format(MAX), "2")
  refused("a // b", ("%d // -1"):format(MIN), MIN, "-1")
end

local function test_a_result_that_fits_is_unchanged()
  gives("a + b", MAX, MAX - 1, 1)
  gives("a + b", -1, MAX, MIN)
  gives("a - b", MIN, MIN + 1, 1)
  gives("a - b", MAX, -1, MIN)
  gives("a * b", MIN, 1 << 62, -2)
  gives("a * b", MIN, MIN, 1)
  gives("a // b", -MAX, MAX, -1)
  gives("a // b", MIN, MIN, 1)
  gives("a % b", 0, MIN, -1)
  gives("-a", MAX, -MAX)
  gives("0x7ffffffffffffffe + 1", MAX)
  gives("a << b", MIN, 1, 63)
  gives("0xffffffffffffffff", -1)
end

local function test_a_float_operand_never_raises()
  for body, wanted in pairs({ ["a + 1.0"] = 2.0 ^ 63, ["a * 2.0"] = 2.0 ^ 64, ["a / 0.5"] = 2.0 ^ 64, ["a ^ 2"] = 2.0 ^ 126 }) do
    local ok, got = value(body, MAX)
    assert(ok and got == wanted, body .. ": " .. tostring(got))
  end
end

local function test_a_loop_to_the_last_integer_ends()
  local seen = 0
  for i = MAX - 2, MAX do seen = seen + (i - (MAX - 3)) end
  assert(seen == 6)
  for i = MIN + 2, MIN, -1 do seen = seen + (i - MIN) end
  assert(seen == 9)
  for _ = MAX - 1, MAX, 5 do seen = seen + 1 end
  assert(seen == 10)
end

local function test_abs_of_the_least_integer_raises()
  local ok, why = pcall(function(): integer return math.abs(MIN) end)
  assert(not ok and tostring(why):find(("attempt to compute math.abs(%d)"):format(MIN), 1, true) ~= nil, tostring(why))
  assert(math.abs(MIN + 1) == MAX and math.abs(-3) == 3)
end

local function test_the_error_names_the_function_that_wraps()
  for sign, name in pairs({ ["+"] = "wrapping_add", ["-"] = "wrapping_sub", ["*"] = "wrapping_mul" }) do
    local ok, why = value("a " .. sign .. " b", if sign == "-" then MIN else MAX end, 2)
    assert(not ok and tostring(why):find("(Number." .. name .. " wraps on purpose)", 1, true) ~= nil, tostring(why))
  end
  assert(Number.wrapping_add(MAX, 1) == MIN and Number.wrapping_sub(MIN, 1) == MAX and Number.wrapping_mul(MAX, 2) == -2)
end
