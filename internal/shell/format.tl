--- The formats of `printf`, for the command and for awk's function.
--- @computes

local Number = require("internal.shell.arithmetic")
local String = require("cosmic.string")
local Syntax = require("internal.shell.syntax")

--- One conversion of a format: what stands before it, and its parts.
local record Piece
  before: string
  flags: string
  --- A width or a precision: digits, "*" for an argument, or "" for none.
  width: string
  precision?: string
  --- The letter, or "" for the text after the last conversion.
  letter: string
end

local record Format
  type Piece = Piece
end

--- `text` as wide as `width`, blanks or zeros before it, or blanks after it where `flags` has "-".
local function padded(text: string, flags: string, width: integer, zeros: boolean): string
  local size = utf8.len(text) or #text
  if size >= width then return text end
  local fill = math.min(width - size, 1000000)
  if String.contains(flags, "-") then return text .. (" "):rep(fill) end
  if zeros and String.contains(flags, "0") then
    local sign, digits = text:match("^([-+ ]?0?[xX]?)(.*)$")
    return (sign or "") .. ("0"):rep(fill) .. (digits or "")
  end
  return (" "):rep(fill) .. text
end

local function signed(text: string, negative: boolean, flags: string): string
  if negative then return "-" .. text end
  if String.contains(flags, "+") then return "+" .. text end
  if String.contains(flags, " ") then return " " .. text end
  return text
end

--- Cuts a format into its conversions; `%%` is text.
function Format.pieces(format: string): {Piece}
  local out: mut {Piece} = {}
  local before: mut {string} = {}
  local at = 1
  while true do
    local mark = format:find("%", at, true)
    if mark == nil then break end
    before[#before + 1] = format:sub(at, mark - 1)
    if format:sub(mark + 1, mark + 1) == "%" then
      before[#before + 1] = "%"
      at = mark + 2
    else
      local flags, width, rest = format:match("^([-+ #0]*)([%d*]*)()", mark + 1)
      local after = math.tointeger(rest) or (mark + 1)
      local precision = format:match("^%.([%d*]*)", after)
      if precision ~= nil then after = after + 1 + #precision end
      after = format:find("[^hlLjzt]", after) or (#format + 1)
      out[#out + 1] = { before = table.concat(before), flags = flags or "", width = width or "", precision = precision, letter = format:sub(after, after) }
      before = {}
      at = after + 1
    end
  end
  before[#before + 1] = format:sub(at)
  out[#out + 1] = { before = table.concat(before), flags = "", width = "", precision = nil, letter = "" }
  return out
end

--- A string as `%s` gives it.
function Format.text(text: string, flags: string, width: integer, precision?: integer): string
  local shown = text
  if precision ~= nil then
    local size = utf8.len(text)
    if size == nil then
      shown = text:sub(1, precision)
    elseif size > precision then
      shown = text:sub(1, (utf8.offset(text, precision + 1) or 1) - 1)
    end
  end
  return padded(shown, flags, width, false)
end

--- An integer as `%d`, `%i`, `%u`, `%x`, `%X` or `%o` gives it.
function Format.integer(value: integer, letter: string, flags: string, width: integer, precision?: integer): string
  local digits: string
  local negative = false
  if letter == "x" or letter == "X" or letter == "o" then
    digits = string.format(if letter == "x" then "%x" elseif letter == "X" then "%X" else "%o" end, value)
  elseif letter == "u" and value < 0 then
    digits = string.format("%u", value)
  else
    negative = value < 0
    digits = tostring(value):gsub("^%-", "")
  end
  if precision ~= nil and #digits < precision then
    digits = ("0"):rep(math.min(precision - #digits, 10000)) .. digits
  end
  if String.contains(flags, "#") and value ~= 0 then
    if letter == "x" then
      digits = "0x" .. digits
    elseif letter == "X" then
      digits = "0X" .. digits
    elseif letter == "o" then
      digits = "0" .. digits
    end
  end
  if letter == "d" or letter == "i" then digits = signed(digits, negative, flags) end
  return padded(digits, flags, width, precision == nil)
end

--- A number as `%f`, `%e`, `%g` and their capitals give it.
function Format.number(value: number, letter: string, flags: string, width: integer, precision?: integer): string
  local text: string
  if value ~= value then
    text = "nan"
  elseif value == math.huge or value == -math.huge then
    text = signed("inf", value < 0, flags)
  else
    local spec = "%" .. (if String.contains(flags, "#") then "#" else "" end) .. "." .. tostring(math.min(precision or 6, 99)) .. letter
    local size = math.abs(value)
    text = signed(string.format(spec, size), value < 0 or (value == 0 and 1 / value < 0), flags)
    return padded(text, flags, width, true)
  end
  return padded(text, flags, width, false)
end

--- What a value given to `printf` in the shell is as a number: C's forms, or `'x` for the code of a character.
local function number_of(text: string): number?
  if text == "" then return 0 end
  local first = text:match("^['\"](.+)$")
  if first ~= nil then
    if utf8.len(first) ~= nil then return utf8.codepoint(first) end
    return first:byte()
  end
  return Number.number(text) or tonumber(text)
end

--- What the shell's `printf` says.
local record Printed
  text: string
  --- What was wrong with an argument: each is told, and the rest printed.
  faults: {string}
end

--- The text of `format` with `args`, used again while arguments are left.
function Format.printf(format: string, args: {string}): Printed
  local whole = Syntax.unescape(format, false)
  local pieces = Format.pieces(whole.text)
  local out: mut {string} = {}
  local faults: mut {string} = {}
  local at = 1
  local function take(): string
    local value = args[at] or ""
    at = at + 1
    return value
  end
  local function whole_number(text: string): integer
    local n = number_of(text)
    if n ~= nil and math.abs(n) >= 2.0 ^ 63 then
      faults[#faults + 1] = "`" .. text .. "` is out of range"
      return if n < 0 then math.mininteger else math.maxinteger end
    end
    local value = if n ~= nil then math.tointeger(n) or math.tointeger(if n < 0 then math.ceil(n) else math.floor(n) end) else nil end
    if value == nil then
      faults[#faults + 1] = "`" .. text .. "` is not a number"
      return Number.number(text:match("^%s*[-+]?%d+") or "0") or 0
    end
    return value
  end
  local function size(text: string): integer?
    if text == "*" then return whole_number(take()) end
    return math.tointeger(tonumber(text))
  end
  repeat
    local began = at
    for _, piece in ipairs(pieces) do
      out[#out + 1] = piece.before
      local letter = piece.letter
      if letter ~= "" then
        local flags = piece.flags
        local width = size(piece.width) or 0
        if width < 0 then flags, width = flags .. "-", -width end
        local precision: integer? = nil
        if piece.precision ~= nil then precision = size(piece.precision) or 0 end
        if letter == "s" then
          local shown = Format.text(take(), flags, width, precision)
          out[#out + 1] = shown
        elseif letter == "b" then
          local text = Syntax.unescape(take(), true)
          local shown = Format.text(text.text, flags, width, precision)
          out[#out + 1] = shown
          if text.ended then return { text = table.concat(out), faults = faults } end
        elseif letter == "q" then
          local shown = Format.text(Syntax.quote(take()), flags, width, precision)
          out[#out + 1] = shown
        elseif letter == "c" then
          local text = take()
          local shown = Format.text(text:match("^" .. utf8.charpattern) or text:sub(1, 1), flags, width, nil)
          out[#out + 1] = shown
        elseif letter:find("^[diuxXo]") ~= nil then
          local shown = Format.integer(whole_number(take()), letter, flags, width, precision)
          out[#out + 1] = shown
        elseif letter:find("^[fFeEgGaA]") ~= nil then
          local text = take()
          local value = number_of(text)
          if value == nil then faults[#faults + 1] = "`" .. text .. "` is not a number" end
          local shown = Format.number(value or 0, if letter == "F" then "f" else letter end, flags, width, precision)
          out[#out + 1] = shown
        else
          faults[#faults + 1] = "%" .. letter .. " is not a valid conversion"
          return { text = table.concat(out), faults = faults }
        end
      end
    end
  until at > #args or at == began or whole.ended
  return { text = table.concat(out), faults = faults }
end

return Format
