--- Cuts a template into runs of literal text and `{{ ... }}` actions, applying trim markers as it goes. Private to
--- [`cosmic.template`].
---
--- Outside an action, everything is literal text, byte for byte. Inside an action, words are separated by whitespace
--- and by `|`, `,`, `:=` and `"`. Each of `|`, `,` and `:=` is a word of its own. A word starting with `.` is a field
--- path, one starting with `$` is a variable, and any other is a bare word. A `"` starts a string token that runs
--- through the next unescaped `"`, so `}}` inside it does not end the action. A string's value is its bytes, with
--- `\"` for `"` and `\\` for `\`. Any other backslash escape or a newline before the closing quote is refused, so a
--- string stays on one line and the action keeps the template's line numbers. The lexer does not know which words are
--- keywords or where a string may appear. `parse` decides that.
---
--- `{{-` (followed by whitespace) drops whitespace before the action, and `-}}` (preceded by whitespace) drops
--- whitespace after it, including newlines. Any text run left empty is dropped. A remaining text run keeps the line
--- and column of its first byte, so later stages never miscount dropped newlines.

local Failure = require("cosmic.failure")
local types = require("cosmic.template.types")

--- Lexer position: the next byte to read, its line number, and the byte offset where that line started. Advanced in
--- place so each fallible helper stays within two return values.
local record Cursor
  mut pos: integer
  mut line: integer
  mut start: integer
end

--- Returns whether byte `b` is whitespace that trim markers and actions skip. Returns false for nil (a read past
--- either end of the text).
local function blank(b: integer?): boolean
  return b == 32 or b == 9 or b == 10 or b == 13 or b == 12
end

--- Moves `cur` to `upto`, counting the newlines it passes. Stops at `upto` so a single-line template is not scanned
--- to its end at each word.
local function advance(src: string, cur: Cursor, upto: integer)
  local passed = src:sub(cur.pos, upto - 1)
  local at = passed:find("\n", 1, true)
  while at ~= nil do
    cur.line = cur.line + 1
    cur.start = cur.pos + at
    at = passed:find("\n", at + 1, true)
  end
  cur.pos = upto
end

--- Returns the line and column after skipping `skip` bytes from `cur`.
local function after(src: string, cur: Cursor, skip: integer): integer, integer
  local moved: Cursor = { pos = cur.pos, line = cur.line, start = cur.start }
  advance(src, moved, cur.pos + skip)
  return moved.line, moved.pos - moved.start + 1
end

--- Returns the length of the leading whitespace in `text`.
local function leading(text: string): integer
  local at = 1
  while at <= #text and blank(text:byte(at)) do
    at = at + 1
  end
  return at - 1
end

--- Returns `text` without its trailing whitespace.
local function trimmed_end(text: string): string
  local at = #text
  while at > 0 and blank(text:byte(at)) do
    at = at - 1
  end
  return text:sub(1, at)
end

--- Reads the string whose opening `"` is at `cur`, advancing `cur` past its closing quote. Returns its value, or nil
--- and a failure when refused.
local function quoted(src: string, cur: Cursor, name: string): (string) | (nil, Failure)
  local col = cur.pos - cur.start + 1
  local out: mut {string} = {}
  local at = cur.pos + 1
  while true do
    local stop = src:find('[\\"\n]', at)
    if stop == nil or (stop == #src and src:byte(stop) == 92) then
      return nil, Failure.at("unterminated string: no closing \"", cur.line, col, name)
    end
    local b = src:byte(stop)
    if b == 10 or (b == 92 and src:byte(stop + 1) == 10) then
      return nil, Failure.at("unterminated string: a newline before its closing \"", cur.line, col, name)
    end
    out[#out + 1] = src:sub(at, stop - 1)
    if b == 34 then
      cur.pos = stop + 1
      return table.concat(out)
    end
    local escaped = src:sub(stop + 1, stop + 1)
    if escaped ~= '"' and escaped ~= "\\" then
      return nil, Failure.at("unknown escape '\\" .. escaped .. "' in a string: only \\\" and \\\\ are escapes",
        cur.line, stop - cur.start + 1, name)
    end
    out[#out + 1] = escaped
    at = stop + 2
  end
end

--- Reads one action's words from just after `{{` (and `{{-`'s dash) to just after `}}`, appending them to `tokens`.
--- Returns whether the action ended in `-}}`, or nil and a failure formatted as `name:line:col: ...` if a string is
--- malformed or the action never closes (with `line` and `col` at its `{{`).
local function words(src: string, cur: Cursor, tokens: mut {types.Token}, name: string, open_line: integer,
                     open_col: integer): (boolean) | (nil, Failure)
  local n = #src
  while cur.pos <= n do
    local b = src:byte(cur.pos)
    local line = cur.line
    local col = cur.pos - cur.start + 1
    if blank(b) then
      advance(src, cur, cur.pos + 1)
    elseif src:sub(cur.pos, cur.pos + 2) == "-}}" and (cur.pos == 1 or blank(src:byte(cur.pos - 1))) then
      cur.pos = cur.pos + 3
      return true
    elseif src:sub(cur.pos, cur.pos + 1) == "}}" then
      cur.pos = cur.pos + 2
      return false
    elseif b == 124 then
      tokens[#tokens + 1] = { kind = "pipe", value = "|", line = line, col = col }
      cur.pos = cur.pos + 1
    elseif b == 44 then
      tokens[#tokens + 1] = { kind = "comma", value = ",", line = line, col = col }
      cur.pos = cur.pos + 1
    elseif b == 58 and src:byte(cur.pos + 1) == 61 then
      tokens[#tokens + 1] = { kind = "declare", value = ":=", line = line, col = col }
      cur.pos = cur.pos + 2
    elseif b == 34 then
      local value, why = quoted(src, cur, name)
      if value == nil then
        return nil, why
      end
      tokens[#tokens + 1] = { kind = "string", value = value, line = line, col = col }
    else
      local stop = cur.pos
      while stop <= n do
        local c = src:byte(stop)
        if blank(c) or c == 124 or c == 34 or c == 44 or (c == 58 and src:byte(stop + 1) == 61) or
            (c == 125 and src:byte(stop + 1) == 125) then
          break
        end
        stop = stop + 1
      end
      local word = src:sub(cur.pos, stop - 1)
      local first = word:byte(1)
      local kind: types.Part = "word"
      if first == 46 then
        kind = "field"
      elseif first == 36 then
        kind = "variable"
      end
      tokens[#tokens + 1] = { kind = kind, value = word, line = line, col = col }
      cur.pos = stop
    end
  end
  return nil, Failure.at("unterminated action: no closing }}", open_line, open_col, name)
end

local record Lex
end

--- Cuts `src` into items. `name` is the template's name, which heads each
--- message. Returns the items and the line count, or nil and the reason,
--- as `name:line:col: ...`, on failure.
function Lex.lex(src: string, name: string): (types.Lexed) | (nil, Failure)
  local items: mut {types.Item} = {}
  local cur: Cursor = { pos = 1, line = 1, start = 1 }
  local n = #src
  local trim_next = false
  while cur.pos <= n do
    local open = src:find("{{", cur.pos, true)
    local stop = open or (n + 1)
    local last: types.Item? = nil
    if stop > cur.pos then
      local text = src:sub(cur.pos, stop - 1)
      local skip = if trim_next then leading(text) else 0 end
      local line, col = after(src, cur, skip)
      text = text:sub(skip + 1)
      if text ~= "" then
        last = { action = false, text = text, tokens = {}, line = line, col = col, end_line = line }
        items[#items + 1] = last
      end
      advance(src, cur, stop)
    end
    trim_next = false
    if open == nil then
      break
    end
    local line = cur.line
    local col = cur.pos - cur.start + 1
    local first = src:byte(open + 2)
    local dash = first == 45 and open + 3 <= n and blank(src:byte(open + 3))
    if dash and last ~= nil then
      last.text = trimmed_end(last.text)
      if last.text == "" then
        items[#items] = nil
      end
    end
    advance(src, cur, open + (if dash then 3 else 2 end))
    local tokens: mut {types.Token} = {}
    local trimmed, why = words(src, cur, tokens, name, line, col)
    if trimmed == nil then
      return nil, why
    end
    trim_next = trimmed
    items[#items + 1] = { action = true, text = "", tokens = tokens, line = line, col = col,
      end_line = cur.line }
  end
  return { items = items, lines = cur.line }
end

return Lex
