--- How Lua reads a float from text (patch/lua/80-float-read-fast.txt), always as strtod reads it, and how it writes
--- one: from its shortest digits where 15 say it (patch/lua/79-float-text-shortest.txt), and always as printf writes it
--- with 15 digits, or with 17 where 15 do not say it.

local Bench = require("cosmic.bench")

--- The text Lua's own C gives `f`.
local function float_printed(f: number): string
  local text = ("%.15g"):format(f)
  if tonumber(text) ~= f then text = ("%.17g"):format(f) end
  if text:find("^[-%d]+$") then text = text .. ".0" end
  return text
end

local function same_float(f: number)
  local wanted = float_printed(f)
  local text = tostring(f)
  assert(text == wanted, text .. " where printf writes " .. wanted)
end

local function test_a_floats_text_is_printfs()
  same_float(0.0)
  same_float(-0.0)
  same_float(math.huge)
  same_float(-math.huge)
  for _, digits in ipairs({ "1", "15", "1.1", "9.5", "123456789012345", "1234567890123456", "9.99999999999999",
      "9.999999999999999", "2.2250738585072014", "4.9406564584124654", "1.7976931348623157", "1.00000000000001" }) do
    for exponent = -330, 310 do
      local f = tonumber(("%se%d"):format(digits, exponent))
      if f and f ~= math.huge then
        same_float(f * 1.0)
        same_float(-f)
      end
    end
  end
  for power = 0, 62 do
    for _, off in ipairs({ -1.0, -0.5, 0.0, 0.5, 1.0 }) do same_float((2.0 ^ power) + off) end
  end
  for i = 1, 2000 do
    same_float(i / 7)
    same_float(i / 1000)
    same_float(i * 1e12)
  end
  assert(tostring(0.1) == "0.1" and tostring(-0.0) == "-0.0" and tostring(1e15) == "1e+15", tostring(1e15))
  assert(tostring(1e14) == "100000000000000.0" and tostring(0.0001) == "0.0001" and tostring(0.00001) == "1e-05")
  assert(tostring(0.1 + 0.2) == "0.30000000000000004", tostring(0.1 + 0.2))
end

--- Checks that `digits` with `exponent` reads as strtod reads it: zeros after the last digit, past the 19 digits the short
--- way takes, change no value and send the text to strtod.
local function same_read(digits: string, exponent: string)
  local long = digits .. (if digits:find(".", 1, true) ~= nil then "" else "." end) .. ("0"):rep(20) .. exponent
  local text = digits .. (if digits:find(".", 1, true) ~= nil then "" else "." end) .. exponent
  local got, wanted = tonumber(text), tonumber(long)
  assert(got == wanted and tostring(got) == tostring(wanted), ("%s reads as %s, not %s"):format(text, tostring(got), tostring(wanted)))
end

local function test_a_float_reads_as_strtod_reads_it()
  for _, digits in ipairs({ "0", "0.0", "-0", "1", "-1.5", ".5", "00012.5", "9007199254740993", "9007199254740992.5",
      "9.999999999999999999", "1234567890123456789", "2.2250738585072014", "4.9406564584124654", "1.7976931348623157",
      "1.7976931348623159", "2.4703282292062327", "0.000000000000000000001", "8.5", "5", "18446744073709551616",
    "18446744073709551616.5", "18446744073709551617.5", "0.18446744073709551616" }) do
    same_read(digits, "")
    for exponent = -345, 310 do
      same_read(digits, "e" .. tostring(exponent))
    end
  end
  local whole = 1
  for i = 1, 20000 do
    whole = ((whole * 6364136) % 1000000007) + i
    same_read(("%d.%d"):format(whole % 1000, whole), "")
    same_read(tostring(whole), "e" .. tostring((whole % 600 - 300)))
  end
end

local function test_text_that_is_no_number_stays_so()
  for _, text in ipairs({ ".", "-", "", " ", "e5", ".e5", "1e", "1e+", "1.5x", "1.5 x", "1..5", "1.5e5.", "--1.5", "1,5", "inf",
      "nan", "1.5\0" }) do
    assert(tonumber(text) == nil, ("%q reads as %s"):format(text, tostring(tonumber(text))))
  end
  assert(tonumber(" \t1.5\n ") == 1.5 and tonumber("+1.5") == 1.5 and tonumber("1.5E+2") == 150.0)
  assert(tonumber("18446744073709551616.0") == 2.0 ^ 64, "the digits read so far wrap to 0")
  assert(tonumber("0x1.8p1") == 3.0 and tonumber("1e400") == math.huge and tonumber("1e-400") == 0.0)
end

local function bench_tostring_floats(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i / 1000)
  end
end

local function bench_tostring_whole_floats(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i * 1.0)
  end
end

--- Floats 15 digits do not say, which printf still writes.
local function bench_tostring_long_floats(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i / 7)
  end
end

local function bench_read_short_floats(b: Bench.B)
  for _ = 1, b.n do
    local _ = tonumber("3.14159")
  end
end

local function bench_read_long_floats(b: Bench.B)
  for _ = 1, b.n do
    local _ = tonumber("0.30000000000000004")
  end
end
