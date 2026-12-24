--- How Lua writes an integer as text: `tostring`, `..` and a plain `%d` of
--- `string.format` write it without the C library (patch/lua/75-integer-text-write.txt), as is one with a
--- width (patch/lua/83-format-width.txt), and answer what its printf does, which a precision still runs.

local Bench = require("cosmic.bench")

--- What printf writes of `n`: a precision keeps `%d` off the short way.
local function printed(n: integer): string
  return ("%.1d"):format(n)
end

local function test_an_integers_text_is_printfs()
  local seen: mut {integer} = { 0, math.maxinteger, math.mininteger, math.mininteger + 1 }
  local power = 1
  for _ = 1, 19 do
    for _, near in ipairs({ power - 1, power, power + 1 }) do
      seen[#seen + 1] = near
      seen[#seen + 1] = -near
    end
    if power <= math.maxinteger // 10 then power = power * 10 end
  end
  for _, n in ipairs(seen) do
    local wanted = printed(n)
    assert(tostring(n) == wanted, wanted)
    assert(("%d"):format(n) == wanted and ("%i"):format(n) == wanted, wanted)
    assert(("a%db"):format(n) == "a" .. wanted .. "b", wanted)
    assert(math.tointeger(tonumber(wanted)) == n, wanted)
  end
  assert(tostring(math.mininteger) == "-9223372036854775808")
  assert(tostring(math.maxinteger) == "9223372036854775807")
end

--- `text` in `width` columns, as printf pads it: zeros go after the sign.
local function padded(text: string, width: integer, zeros: boolean): string
  local missing = math.max(0, width - #text)
  if not zeros then return (" "):rep(missing) .. text end
  local sign, digits = text:match("^(-?)(.*)$")
  return assert(sign) .. ("0"):rep(missing) .. assert(digits)
end

local function test_an_integer_with_a_width_is_printfs()
  local seen = { 0, 1, -1, 9, 10, -10, 255, 256, 123456789, math.maxinteger, math.mininteger }
  for _, n in ipairs(seen) do
    -- A precision of 1 has printf write the digits.
    local decimal, hex = printed(n), ("%.1x"):format(n)
    for _, width in ipairs({ 1, 2, 5, 9, 10, 19, 20, 21, 99 }) do
      for _, case in ipairs({ { "d", decimal }, { "i", decimal }, { "x", hex } }) do
        local letter, text = case[1]!, case[2]!
        local spaced, zeroed = ("%%%d%s"):format(width, letter), ("%%0%d%s"):format(width, letter)
        assert(spaced:format(n) == padded(text, width, false), spaced .. " of " .. decimal)
        assert(zeroed:format(n) == padded(text, width, true), zeroed .. " of " .. decimal)
      end
    end
  end
  assert(("%5d|%05d|%-5d|%+5d|%5i|%5X|%5s"):format(42, -42, 42, 42, 42, 255, "ab") == "   42|-0042|42   |  +42|   42|   FF|   ab")
end

local function test_a_wrong_format_is_refused_as_before()
  for _, case in ipairs({ { "%100d", "invalid conversion specification: '%100d'" }, { "%y", "invalid conversion '%y' to 'format'" },
      { "%5y", "invalid conversion '%5y' to 'format'" }, { "%", "invalid conversion '%' to 'format'" },
      { "%05", "invalid conversion '%05' to 'format'" } }) do
    local form, wanted = case[1]!, case[2]!
    local ok, why = pcall(function(): string return string.format(form, 1) end)
    assert(not ok and tostring(why):find(wanted, 1, true) ~= nil, form .. ": " .. tostring(why))
  end
end

local function bench_tostring_integers(b: Bench.B)
  for i = 1, b.n do
    local _ = tostring(i)
  end
end

local function bench_format_d(b: Bench.B)
  for i = 1, b.n do
    local _ = ("row %d of 5"):format(i)
  end
end

local function bench_format_words(b: Bench.B)
  for i = 1, b.n do
    local _ = ("%s: %s"):format("name", tostring(i))
  end
end

local function bench_format_padded(b: Bench.B)
  for i = 1, b.n do
    local _ = ("%02d:%02d:%02d"):format(i % 24, i % 60, i % 59)
  end
end

local function bench_format_hex_byte(b: Bench.B)
  for i = 1, b.n do
    local _ = ("%02x"):format(i % 256)
  end
end
