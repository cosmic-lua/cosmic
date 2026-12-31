--- `${expr}`, the arithmetic of Inferno's shell: whole numbers, with each operator after what it works on.
--- @computes

local Array = require("cosmic.array")
local Number = require("cosmic.number")

--- The value of `a op b`, for the operators that take two.
local type Two = function(integer, integer): integer

local TWO <const>: {string: Two} = {
  ["+"] = function(a: integer, b: integer): integer return Number.wrapping_add(a, b) end,
  ["-"] = function(a: integer, b: integer): integer return Number.wrapping_sub(a, b) end,
  x = function(a: integer, b: integer): integer return Number.wrapping_mul(a, b) end,
  ["/"] = function(a: integer, b: integer): integer
    -- The one quotient that no integer holds wraps too.
    if b == -1 then return Number.wrapping_sub(0, a) end
    local whole = a // b
    -- Towards zero, as C's.
    return if whole < 0 and whole * b ~= a then whole + 1 else whole end
  end,
  ["%"] = function(a: integer, b: integer): integer return math.fmod(a, b) end,
  ["and"] = function(a: integer, b: integer): integer return a & b end,
  ["or"] = function(a: integer, b: integer): integer return a | b end,
  xor = function(a: integer, b: integer): integer return a ~ b end,
  ["<<"] = function(a: integer, b: integer): integer return a << b end,
  [">>"] = function(a: integer, b: integer): integer
    return if a >= 0 then a >> b else ~(~a >> b) end
  end,
  ["="] = function(a: integer, b: integer): integer return if a == b then 1 else 0 end end,
  ["!="] = function(a: integer, b: integer): integer return if a ~= b then 1 else 0 end end,
  [">"] = function(a: integer, b: integer): integer return if a > b then 1 else 0 end end,
  ["<"] = function(a: integer, b: integer): integer return if a < b then 1 else 0 end end,
  [">="] = function(a: integer, b: integer): integer return if a >= b then 1 else 0 end end,
  ["<="] = function(a: integer, b: integer): integer return if a <= b then 1 else 0 end end,
}

--- The operators that take one.
local ONE <const>: {string: function(integer): integer} = {
  _ = function(a: integer): integer return Number.wrapping_sub(0, a) end,
  ["!"] = function(a: integer): integer return if a == 0 then 1 else 0 end end,
  ["~"] = function(a: integer): integer return ~a end,
}

--- Other names of operators.
local ALSO <const>: {string: string} = {
  ["*"] = "x", ["×"] = "x", shl = "<<", shr = ">>", ["=="] = "=", eq = "=", neq = "!=", gt = ">", lt = "<", ge = ">=", le = "<=", ["not"] = "!",
}

--- The number that `text` is, also as `16rff`, or nil.
local function number(text: string): integer?
  local sign, radix, digits = text:match("^(-?)(%d%d?)r(%w+)$")
  if sign ~= nil and radix ~= nil and digits ~= nil then
    local base = math.tointeger(tonumber(radix)) or 0
    if base < 2 or base > 36 then return nil end
    local value = math.tointeger(tonumber(digits, base))
    return if value == nil then nil elseif sign == "-" then Number.wrapping_sub(0, value) else value end
  end
  return if text:find("^-?%d+$") ~= nil then math.tointeger(tonumber(text)) else nil end
end

--- `value` in the base `radix`, with the base before it where it is not 10.
local function shown(value: integer, radix: integer): string
  if radix == 10 then return tostring(value) end
  local digits: mut {string} = {}
  local left = value
  repeat
    local digit = math.abs(math.fmod(left, radix))
    table.insert(digits, 1, ("0123456789abcdefghijklmnopqrstuvwxyz"):sub(digit + 1, digit + 1))
    left = (left - math.fmod(left, radix)) // radix
  until left == 0
  return (if value < 0 then "-" else "" end) .. tostring(radix) .. "r" .. table.concat(digits)
end

local record Expr
  number: function(string): integer?
end

Expr.number = number

--- What the words after `expr` give: the numbers that are left; nil and why they are refused.
function Expr.value(words: {string}): ({string}) | (nil, string)
  local radix = 10
  local from = 1
  local asked = (words[1] or ""):match("^%-r(%d*)$")
  if asked ~= nil then
    from = if asked == "" then 3 else 2 end
    radix = math.tointeger(tonumber(if asked == "" then words[2] or "" else asked end)) or 0
    if radix < 2 or radix > 36 then return nil, "expr: -r takes a base from 2 to 36" end
  end
  local stack: mut {integer} = {}
  -- The operator before this word, for `rep`.
  local before: Two? = nil
  for i = from, #words do
    local word = Array.at(words, i)
    local name = ALSO[word] or word
    local two, one = TWO[name], ONE[name]
    if name == "rep" then
      if before == nil then
        return nil, "expr: `rep` repeats the operator before it, as in ${expr 1 2 3 + rep}"
      end
      while #stack > 1 do
        local b, a = table.remove(stack) or 0, table.remove(stack) or 0
        if b == 0 and (words[i - 1] == "/" or words[i - 1] == "%") then
          return nil, "expr: division by zero"
        end
        stack[#stack + 1] = before!(a, b)
      end
      before = nil
    elseif two ~= nil or name == "seq" then
      local b, a = table.remove(stack), table.remove(stack)
      if a == nil or b == nil then
        return nil, "expr: `" .. word .. "` needs two numbers before it, as in ${expr 2 3 " .. word .. "}"
      end
      if two ~= nil then
        if b == 0 and (name == "/" or name == "%") then return nil, "expr: division by zero" end
        stack[#stack + 1] = two(a, b)
        before = two
      else
        for n = a, b, if b < a then -1 else 1 end do
          stack[#stack + 1] = n
        end
        before = nil
      end
    elseif one ~= nil then
      local a = table.remove(stack)
      if a == nil then
        return nil, "expr: `" .. word .. "` needs a number before it, as in ${expr 2 " .. word .. "}"
      end
      stack[#stack + 1] = one(a)
      before = nil
    else
      local value = number(word)
      if value == nil then
        return nil, "expr: `" .. word .. "` is not a whole number or an operator"
      end
      stack[#stack + 1] = value
      before = nil
    end
  end
  local out: mut {string} = {}
  for i, value in ipairs(stack) do
    out[i] = shown(value, radix)
  end
  return out
end

return Expr
