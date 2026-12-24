--- How Lua writes a float as text: from its shortest digits where 15 say it
--- (patch/lua/79-float-text-shortest.txt), and always as printf writes it with 15 digits, or with 17
--- where 15 do not say it.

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
