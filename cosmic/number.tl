--- Integer parsing with clear errors, and wrapping 64-bit arithmetic. `tonumber` and `math.tointeger` return nil with
--- no reason and accept "0x10", "1e2" and " 7". [`Number.integer`] accepts only digits and returns nil and a
--- [`Failure`] naming the text. A caller that has already checked the text's shape (a `%d+` match or a hex group) can
--- assert the result.
---
--- [`Number.wrapping_add`], [`Number.wrapping_sub`] and [`Number.wrapping_mul`] keep the low 64 bits of the result,
--- as used by hashes and random number generators.
---
---     local port = assert(Number.integer("8080")) -- 8080
---     local none, why = Number.integer("12x") -- nil, a Failure
--- @computes

local Failure = require("cosmic.failure")
local raw = require("internal.cosmic.bigint")

local record Number
end

local DIGITS <const> = "0123456789abcdefghijklmnopqrstuvwxyz"

--- The value of the digit `char` in a base, or nil when `char` is no digit
--- of that base.
local function digit_value(char: string, base: integer): integer?
  local at = DIGITS:find(char:lower(), 1, true)
  if at == nil or at > base then return nil end
  return at - 1
end

--- The most digits any text of a base can have and still fit an integer:
--- base ^ n - 1 is at most `math.maxinteger`.
local function safe_digits(radix: integer): integer
  return math.floor(63 / math.log(radix, 2))
end

--- Parses `text` as an integer in `radix`, or returns nil and a "parse" Failure at line 1 of `text` (and the
--- offending byte, if any).
local function read(text: string, radix: integer): (integer) | (nil, Failure)
  local negative = text:sub(1, 1) == "-"
  local first = if negative then 2 else 1 end
  if #text < first then
    return nil, Failure.at(("number: integer of %q has no digits"):format(text), 1)
  end
  -- A text of letters and digits with few enough digits to fit is `tonumber`'s to
  -- read: it refuses a digit past the base, and the loop below then says
  -- which. Anything else (space, "+", a long run) is the loop's alone.
  if #text - first + 1 <= safe_digits(radix) and text:find("^%-?%w+$") ~= nil then
    local whole = math.tointeger(tonumber(text, radix))
    if whole ~= nil then return whole end
  end
  -- Built as a negative so that math.mininteger, whose magnitude no
  -- positive integer holds, reads like the rest.
  local value = 0
  for at = first, #text do
    local digit = digit_value(text:sub(at, at), radix)
    if digit == nil then
      return nil, Failure.at(("number: integer of %q has %q at %d, which is not a base %d digit"):format(
        text, text:sub(at, at), at, radix), 1, at)
    end
    if value < (math.mininteger + digit + radix - 1) // radix then
      return nil, Failure.at(("number: integer of %q is out of range"):format(text), 1)
    end
    value = value * radix - digit
  end
  if negative then return value end
  if value == math.mininteger then
    return nil, Failure.at(("number: integer of %q is out of range"):format(text), 1)
  end
  return -value
end

--- Returns `base`, or 10 if nil. Raises at the caller's caller if the result is not between 2 and 36.
local function radix_of(base?: integer): integer
  local radix = base or 10
  if radix < 2 or radix > 36 then
    error(("number: integer base %d must be 2 to 36"):format(radix), 3)
  end
  return radix
end

--- Parses `text` as an integer: an optional "-" followed by one or more digits in `base` (10 by default, 2 to 36,
--- letters in either case). Spaces, "+" or "0x" prefixes, fractions, and exponents are refused. Values outside
--- `math.mininteger` to `math.maxinteger` are refused rather than wrapped like `tonumber(text, base)`. On invalid
--- input, returns nil and a "parse" [`Failure`] naming the text and position. Raises at the caller only if `base` is
--- outside 2 to 36.
---
---     local limit = assert(Number.integer("20")) -- 20
---     local none, why = Number.integer("1e2") -- nil, and why
---
--- Returns the integer, or nil and a "parse" Failure at line 1 of the text (and the offending byte, if any).
function Number.integer(text: string, base?: integer): (integer) | (nil, Failure)
  return read(text, radix_of(base))
end

--- Returns the low 64 bits of `a + b` in two's complement. A sum past `math.maxinteger` or `math.mininteger` wraps
--- around.
function Number.wrapping_add(a: integer, b: integer): integer
  return raw.wrapping_add(a, b)
end

--- Returns the low 64 bits of `a - b`, wrapping like [`Number.wrapping_add`]. Useful for clocks and counters that
--- wrap from their maximum back to their minimum, keeping the distance right across the wrap.
function Number.wrapping_sub(a: integer, b: integer): integer
  return raw.wrapping_sub(a, b)
end

--- Returns `a * b` modulo 2^64, as used by FNV, splitmix64 and other hashes. Discards the high 64 bits of the 128-bit
--- product without error.
function Number.wrapping_mul(a: integer, b: integer): integer
  return raw.wrapping_mul(a, b)
end

return Number
