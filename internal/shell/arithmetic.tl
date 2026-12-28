--- The arithmetic of `$((...))`: C's operators over integers of 64 bits, which wrap, and variables by name.
--- @computes

local Failure = require("cosmic.failure")
local Number = require("cosmic.number")

--- The variables an expression reads and writes.
local record Names
  get: function(string): string
  set: function(string, string)
end

local class Trouble
  why: string
end

--- The binary operators, each with how tightly it binds.
local BINDS <const>: {string: integer} = {
  ["||"] = 1, ["&&"] = 2, ["|"] = 3, ["^"] = 4, ["&"] = 5, ["=="] = 6, ["!="] = 6,
  ["<"] = 7, [">"] = 7, ["<="] = 7, [">="] = 7, ["<<"] = 8, [">>"] = 8,
  ["+"] = 9, ["-"] = 9, ["*"] = 10, ["/"] = 10, ["%"] = 10, ["**"] = 11,
}

local function fail(why: string): never
  local trouble: Trouble = { why = why }
  error(trouble, 0)
end

local function bit(b: boolean): integer
  return if b then 1 else 0 end
end

--- `a` divided by `b`, toward zero, and what is left.
local function divided(a: integer, b: integer): integer, integer
  if b == 0 then fail("division by zero") end
  if b == -1 then return Number.wrapping_sub(0, a), 0 end
  local whole = a // b
  if a % b ~= 0 and (a < 0) ~= (b < 0) then whole = whole + 1 end
  return whole, a - whole * b
end

local function power(a: integer, b: integer): integer
  if b < 0 then fail("a negative exponent") end
  local out, base, left = 1, a, b
  while left > 0 do
    if left % 2 == 1 then out = Number.wrapping_mul(out, base) end
    base = Number.wrapping_mul(base, base)
    left = left // 2
  end
  return out
end

local function applied(op: string, a: integer, b: integer): integer
  if op == "+" then return Number.wrapping_add(a, b) end
  if op == "-" then return Number.wrapping_sub(a, b) end
  if op == "*" then return Number.wrapping_mul(a, b) end
  if op == "/" then
    local whole, _ = divided(a, b)
    return whole
  end
  if op == "%" then
    local _, left = divided(a, b)
    return left
  end
  if op == "**" then return power(a, b) end
  if op == "<<" then return a << (b & 63) end
  if op == ">>" then
    local by = b & 63
    local out = a >> by
    if a < 0 and by > 0 then out = out | ~(-1 >> by) end
    return out
  end
  if op == "&" then return a & b end
  if op == "|" then return a | b end
  if op == "^" then return a ~ b end
  if op == "==" then return bit(a == b) end
  if op == "!=" then return bit(a ~= b) end
  if op == "<" then return bit(a < b) end
  if op == ">" then return bit(a > b) end
  if op == "<=" then return bit(a <= b) end
  if op == ">=" then return bit(a >= b) end
  fail("no operator " .. op)
end

--- The integer that `text` is, as the shell writes one: decimal, `0x1f`, `017` or `2#101`.
local function number(text: string): integer?
  local sign, digits = text:match("^%s*([-+]?)(%w[%w#]*)%s*$")
  if sign == nil or digits == nil then return nil end
  local base, rest = digits:match("^(%d+)#(%w+)$")
  local value: integer?
  if base ~= nil and rest ~= nil then
    local n = math.tointeger(tonumber(base)) or 0
    if n < 2 or n > 36 then return nil end
    value = math.tointeger(tonumber(rest, n))
  elseif digits:find("^0[xX]%x+$") ~= nil then
    value = math.tointeger(tonumber(digits:sub(3), 16))
  elseif digits:find("^0[0-7]+$") ~= nil then
    value = math.tointeger(tonumber(digits, 8))
  elseif digits:find("^%d+$") ~= nil then
    value = math.tointeger(tonumber(digits))
  end
  if value == nil then return nil end
  return if sign == "-" then Number.wrapping_sub(0, value) else value end
end

local class Reader
  text: string
  names: Names
  mut at: integer
  mut depth: integer
  --- Above 0 in a branch that is read but not taken: nothing is set, and no division fails.
  mut idle: integer

  function blanks(self)
    self.at = self.text:find("%S", self.at) or (#self.text + 1)
  end

  function takes(self, op: string): boolean
    self:blanks()
    if self.text:sub(self.at, self.at + #op - 1) ~= op then return false end
    self.at = self.at + #op
    return true
  end

  function value(self, name: string): integer
    local text = self.names.get(name)
    if text:find("%S") == nil then return 0 end
    local n = number(text)
    if n ~= nil then return n end
    -- A variable may hold an expression, as in every shell.
    if self.depth > 50 then fail(name .. " is nested too deep") end
    local inner: Reader = { text = text, names = self.names, at = 1, depth = self.depth + 1, idle = self.idle }
    return inner:whole()
  end

  function put(self, name: string, value: integer): integer
    if self.idle == 0 then self.names.set(name, tostring(value)) end
    return value
  end

  function primary(self): integer
    self:blanks()
    local two = self.text:sub(self.at, self.at + 1)
    if two == "++" or two == "--" then
      self.at = self.at + 2
      self:blanks()
      local name = self.text:match("^[%a_][%w_]*", self.at)
      if name == nil then fail(two .. " needs a variable") end
      self.at = self.at + #name
      return self:put(name, applied(two:sub(1, 1), self:value(name), 1))
    end
    if self:takes("(") then
      local value = self:list()
      if not self:takes(")") then fail("a ( has no )") end
      return value
    end
    if self:takes("-") then return Number.wrapping_sub(0, self:primary()) end
    if self:takes("+") then return self:primary() end
    if self:takes("!") then return bit(self:primary() == 0) end
    if self:takes("~") then return ~self:primary() end
    local digits = self.text:match("^%d[%w#]*", self.at)
    if digits ~= nil then
      self.at = self.at + #digits
      local value = number(digits)
      if value == nil then fail(digits .. " is not a number") end
      return value
    end
    local name = self.text:match("^[%a_][%w_]*", self.at)
    if name == nil then
      if self.at > #self.text then fail("expected a number at the end") end
      fail("expected a number, not `" .. self.text:sub(self.at) .. "`")
    end
    self.at = self.at + #name
    self:blanks()
    local after = self.text:sub(self.at, self.at + 1)
    if after == "++" or after == "--" then
      self.at = self.at + 2
      local was = self:value(name)
      self:put(name, applied(after:sub(1, 1), was, 1))
      return was
    end
    local op = self.text:match("^(<<)=", self.at) or self.text:match("^(>>)=", self.at) or self.text:match("^([-+*/%%&|^]?)=", self.at)
    if op ~= nil and self.text:sub(self.at, self.at + 1) ~= "==" then
      self.at = self.at + #op + 1
      local right = self:choice()
      return self:put(name, if op == "" then right else applied(op, self:value(name), if self.idle > 0 and right == 0 then 1 else right end) end)
    end
    return self:value(name)
  end

  --- The operator that stands here, not passed.
  function operator(self): string?
    self:blanks()
    local two = self.text:sub(self.at, self.at + 1)
    if BINDS[two] ~= nil then return two end
    local one = two:sub(1, 1)
    if BINDS[one] ~= nil then return one end
    return nil
  end

  function binary(self, least: integer): integer
    local left = self:primary()
    while true do
      local op = self:operator()
      if op == nil then return left end
      local binds = BINDS[op] or 0
      if binds < least then return left end
      self.at = self.at + #op
      local skip = (op == "&&" and left == 0) or (op == "||" and left ~= 0)
      if skip then self.idle = self.idle + 1 end
      local right = self:binary(if op == "**" then binds else binds + 1 end)
      if skip then self.idle = self.idle - 1 end
      if op == "&&" then
        left = bit(left ~= 0 and right ~= 0)
      elseif op == "||" then
        left = bit(left ~= 0 or right ~= 0)
      else
        if self.idle > 0 and right == 0 and (op == "/" or op == "%") then right = 1 end
        left = applied(op, left, right)
      end
    end
  end

  function choice(self): integer
    self.depth = self.depth + 1
    if self.depth > 150 then fail("expression is nested too deep") end
    local test = self:binary(1)
    if self:takes("?") then
      if test == 0 then self.idle = self.idle + 1 end
      local yes = self:list()
      if test == 0 then self.idle = self.idle - 1 end
      if not self:takes(":") then fail("a ? has no :") end
      if test ~= 0 then self.idle = self.idle + 1 end
      local no = self:choice()
      if test ~= 0 then self.idle = self.idle - 1 end
      test = if test ~= 0 then yes else no end
    end
    self.depth = self.depth - 1
    return test
  end

  function list(self): integer
    local value = self:choice()
    while self:takes(",") do value = self:choice() end
    return value
  end

  function whole(self): integer
    self:blanks()
    if self.at > #self.text then return 0 end
    local value = self:list()
    self:blanks()
    if self.at <= #self.text then fail("`" .. self.text:sub(self.at) .. "` is unexpected here") end
    return value
  end
end

local record Arithmetic
  type Names = Names
  --- The integer that a text is, as the shell writes one: decimal, `0x1f`, `017` or `2#101`.
  number: function(string): integer?
end

Arithmetic.number = number

--- The integer that `text` writes in decimal, where a zero before it means nothing: what `test` and `exit` take.
function Arithmetic.decimal(text: string): integer?
  local digits = text:match("^%s*([-+]?%d+)%s*$")
  return if digits ~= nil then math.tointeger(tonumber(digits)) else nil end
end

--- The value of `text`, or nil and why it has none.
function Arithmetic.value(text: string, names: Names): (integer) | (nil, Failure)
  local value = 0
  local reader: Reader = { text = text, names = names, at = 1, depth = 0, idle = 0 }
  local ok, trouble = pcall(function() value = reader:whole() end)
  if ok then return value end
  if trouble is Trouble then return nil, Failure.new(trouble.why) end
  error(trouble, 0)
end

return Arithmetic
