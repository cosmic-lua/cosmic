--- Line counting and protocol positions ([`internal.build.lsp.protocol`]) for `cosmic lsp` ([`internal.build.lsp`]).
--- A line ends at "\r\n", "\n" or a lone "\r". A character is a UTF-16 unit by default, or a byte if the client
--- offers UTF-8 (`general.positionEncodings`). The checker counts lines separately, as its lexer does
--- ([`lines.checker_starts`]).

local Lexer = require("lang.lexer")
local protocol = require("internal.build.lsp.protocol")

local record lines
  --- A text's lines as the protocol counts them: each line's 1-based starting byte offset and its text without its
  --- line ending ("\r\n", "\n" or a lone "\r").
  record Split
    starts: {integer}
    texts: {string}
  end
end

local type Split = lines.Split
local type Position = protocol.Position

--- Returns the lines of `text` ([`lines.Split`]).
function lines.lines_of(text: string): Split
  local starts: mut {integer} = {}
  local texts: mut {string} = {}
  local at = 1
  while true do
    local stop = text:find("[\r\n]", at)
    starts[#starts + 1] = at
    if stop == nil then
      table.insert(texts, text:sub(at))
      return { starts = starts, texts = texts }
    end
    table.insert(texts, text:sub(at, stop - 1))
    at = stop + 1
    if text:sub(stop, stop + 1) == "\r\n" then at = stop + 2 end
  end
end

--- Returns the number of `encoding` units in `text`. Raises on invalid UTF-8.
function lines.units(text: string, encoding: string): integer
  if encoding == "utf-8" or text:find("[\128-\255]") == nil then return #text end
  local units = 0
  for _, code in utf8.codes(text, true) do
    units = units + 1
    if code >= 0x10000 then units = units + 1 end
  end
  return units
end

--- Returns the number of `encoding` units in `line` before 1-based byte `x`, which is the 0-based protocol character
--- for that column.
local function character_of(line: string, x: integer, encoding: string): integer
  return lines.units(line:sub(1, x - 1), encoding)
end

--- Returns the 1-based byte offset for protocol `character` in `line`, or one past the end of `line` if `character`
--- is past the end.
function lines.byte_of(line: string, character: integer, encoding: string): integer
  if encoding == "utf-8" then return math.min(character, #line) + 1 end
  local units = 0
  for at, code in utf8.codes(line, true) do
    if units >= character then return at end
    units = units + 1
    if code >= 0x10000 then units = units + 1 end
  end
  return #line + 1
end

--- Returns the protocol position for 1-based byte `offset` in `of`. A byte in a line ending maps to the position past
--- the line's last character.
function lines.position(of: Split, offset: integer, encoding: string): Position
  local low, high = 1, #of.starts
  while low < high do
    local middle = (low + high + 1) // 2
    if assert(of.starts[middle]) <= offset then low = middle else high = middle - 1 end
  end
  local line = assert(of.texts[low])
  local x = math.min(math.max(offset - assert(of.starts[low]) + 1, 1), #line + 1)
  return { line = low - 1, character = character_of(line, x, encoding) }
end

--- Returns the start offset of each line in `text` as the checker counts lines, matching its lexer. A line ends at
--- "\n", "\r", "\r\n" or "\n\r", each as one break. The checker counts columns in bytes.
function lines.checker_starts(text: string): {integer}
  local out: mut {integer} = { 1 }
  local pos = 1
  while true do
    local at = text:find("[\r\n]", pos)
    if at == nil then return out end
    local after = text:sub(at + 1, at + 1)
    if (after == "\r" or after == "\n") and after ~= text:sub(at, at) then at = at + 1 end
    out[#out + 1] = at + 1
    pos = at + 1
  end
end

--- Returns the index of the last token in `tokens` that starts at or before byte `at`, or 0.
function lines.token_before(tokens: Lexer.Tokens, at: integer): integer
  local low, high = 0, Lexer.count(tokens)
  while low < high do
    local middle = (low + high + 1) // 2
    if Lexer.offset(tokens, middle) <= at then low = middle else high = middle - 1 end
  end
  return low
end

return lines
