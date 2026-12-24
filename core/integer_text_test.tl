--- How Lua writes an integer as text: `tostring`, `..` and a plain `%d` of
--- `string.format` write it without the C library (patch/lua/75-integer-text-write.txt),
--- and answer what its printf does, which a width of 1 still runs.

local Bench = require("cosmic.bench")

--- What printf writes of `n`: a width keeps `%d` off the short way.
local function printed(n: integer): string
  return ("%1d"):format(n)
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
