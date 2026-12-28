--- YAML text to Lua values: a small, strict part of YAML 1.2, for the files people write (configuration, the front
--- matter of a Markdown file).
---
---     local config = assert(Yaml.decode_object("name: tidy\npaths:\n  - src\n  - doc\n"))
---     assert(Json.get(config, { "paths", 2 }) == "doc")
---
--- [`Yaml.decode`] returns a [`Json.Value`], like [`Json.decode`]. [`Yaml.decode_object`] returns a mapping, which
--- most files are. To read a value as a record of your own, check it with [`cosmic.shape`]. [`Yaml.front_matter`]
--- reads the YAML between two `---` lines at the start of a Markdown file.
---
--- Supported YAML features:
---
--- - mappings and lists in block style (by indentation) and flow style (`{a: 1}`, `[a, b]`), nested as needed
--- - plain, single-quoted and double-quoted text, on one line or several
--- - `|` and `>` blocks with their `+`, `-` and indentation digit
--- - comments
---
--- The end of the text ends a block's last line, just like a line feed. A key is always text, spelled as written:
--- `on: 1` has the key `on` and `80: x` has the key `80`. A key or a list item with nothing after it is null.
---
--- A plain word is null (`null`, `~`), a boolean (`true`, `false`), a number, or text. A date is text. An integer
--- past 64 bits is the float nearest to it, as [`Json.decode`] reads it. A null is [`Json.null`] wherever it stands,
--- which [`cosmic.shape`] takes for a missing field or item.
---
--- YAML features that this module refuses, each with a message saying what to write:
---
--- - A plain word that readers of YAML 1.1 and of 1.2 take for different values: `yes`, `no`, `on` and `off`, a
---   number with a leading zero (`010`), `-.5`, `0o17`, `0b11`, `1_000`, `12:30`, and an exponent with no point or
---   no sign (`1e3`; `1.0e+3` is read).
--- - Anchors and aliases (`&a`, `*a`), so that no small text becomes a large value; tags (`!x`); and merge keys
---   (`<<`).
--- - A key that is not text on one line, a key marked by `?`, a key left out (`: 1`), a key in `{}` with no colon
---   (`{a}`), and a pair that stands alone in a list (`[a: 1]`).
--- - More than one document, and directives (`%YAML`).
--- - A number past the largest float, and a hexadecimal one past 2^63 - 1.
--- - A tab that indents, a carriage return that no line feed follows, and any other control character below U+0020.
---
--- Duplicate keys in a mapping, nesting past `max_depth`, and non-UTF-8 text are also refused. The work and memory of
--- a read stay proportional to the text.
---
--- A failure message starts with `yaml: ` and gives the 1-based line and column (in characters).
---
--- A text in the flow style that GitHub's workflows allow can also be read by [`Json.decode`], with `json5` and
--- `hash_comments`.
--- @computes

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local String = require("cosmic.string")

local record Yaml
  --- Options for the read functions. Every field is optional.
  record Options
    --- Maximum nesting depth of mappings and lists, from 1 to 1000 (default 64). A value outside that range raises.
    max_depth?: integer
  end

  --- A text and the front matter that opens it.
  record Page
    --- The front matter's keys. Nil when the text does not open with a `---` line.
    matter?: {string: Json.Value}
    --- What follows the closing `---` line, or the whole text when there is no front matter.
    body: string
  end
end

local DEFAULT_DEPTH <const> = 64
local DEPTH_LIMIT <const> = 1000

local TAB <const>, LF <const>, SPACE <const> = 9, 10, 32
local HASH <const>, COLON <const>, DASH <const>, QUESTION <const> = 35, 58, 45, 63
local DOUBLE <const>, SINGLE <const> = 34, 39
local COMMA <const>, OPEN_LIST <const>, CLOSE_LIST <const>, OPEN_MAP <const>, CLOSE_MAP <const> = 44, 91, 93, 123, 125
local LITERAL <const>, FOLDED <const> = 124, 62

--- A text being read. Positions count bytes from 1.
local record Reader
  mut text: string
  --- The next byte to read.
  mut at: integer
  --- The first byte of the line `at` is on.
  mut line_at: integer
  --- The first refusal, and its place; "" while there is none.
  mut why: string
  mut why_at: integer
  max_depth: integer
end

--- The functions that read a value, which call each other. Each returns nil once it has refused the text.
local record Read end

--- Notes why the text is refused, and where; the first refusal stands.
local function refuse(r: Reader, at: integer, why: string): nil
  if r.why == "" then
    r.why = why
    r.why_at = at
  end
  return nil
end

--- `word` as a message shows it.
local function shown(word: string): string
  return Json.quote(if #word > 40 then String.cut(word, 40) .. "..." else word end)
end

--- Whether `byte` is a space, a tab, a line's end or the text's end.
local function is_white(byte: integer?): boolean
  return byte == nil or byte == SPACE or byte == TAB or byte == LF
end

--- Whether `byte` has a meaning of its own inside `{}` and `[]`.
local function is_flow_mark(byte: integer?): boolean
  return byte == COMMA or byte == OPEN_LIST or byte == CLOSE_LIST or byte == OPEN_MAP or byte == CLOSE_MAP
end

--- The first position from `at` whose byte is not of the pattern class `past`, which the text's end is too.
local function after(text: string, past: string, at: integer): integer
  return text:find(past, at) or (#text + 1)
end

--- The column of the next byte, from 0.
local function column(r: Reader): integer
  return r.at - r.line_at
end

--- Moves past spaces, comments and line ends to the next byte of content, or the text's end. False when a tab indents it.
local function skip(r: Reader): boolean
  local text = r.text
  while true do
    local at = after(text, "[^ ]", r.at)
    if text:byte(at) == TAB then
      local tab = at
      at = after(text, "[^ \t]", at)
      local byte = text:byte(at)
      if r.at == r.line_at and byte ~= nil and byte ~= LF and byte ~= HASH then
        refuse(r, tab, "a tab indents this line: write spaces")
        return false
      end
    end
    if text:byte(at) == HASH and (at == r.line_at or is_white(text:byte(at - 1))) then
      at = after(text, "\n", at)
    end
    if text:byte(at) ~= LF then
      r.at = at
      return true
    end
    r.at = at + 1
    r.line_at = at + 1
  end
end

--- Moves from the end of a value to the next content, which must be on another line.
local function end_line(r: Reader): boolean
  local text = r.text
  local at = after(text, "[^ \t]", r.at)
  local byte = text:byte(at)
  if byte == HASH and not is_white(text:byte(at - 1)) then
    refuse(r, at, "a comment needs a space before its #")
    return false
  end
  if byte ~= nil and byte ~= LF and byte ~= HASH then
    refuse(r, at, "there is more on the line after the value ends: quote the whole value if it is one text")
    return false
  end
  return skip(r)
end

--- Whether the `mark` at the next byte stands alone, as the `-` of a list item does.
local function marks(r: Reader, mark: integer): boolean
  return r.text:byte(r.at) == mark and is_white(r.text:byte(r.at + 1))
end

--- What a plain word that is not text may be.
local WORDS <const>: {string: boolean | Json.Null} = {
  ["null"] = Json.null, ["Null"] = Json.null, ["NULL"] = Json.null, ["~"] = Json.null,
  ["true"] = true, ["True"] = true, ["TRUE"] = true, ["false"] = false, ["False"] = false, ["FALSE"] = false,
}

--- The words that YAML 1.1 reads as booleans and YAML 1.2 as text, and which boolean.
local OLD_BOOLEANS <const>: {string: string} = {
  yes = "true", Yes = "true", YES = "true", on = "true", On = "true", ON = "true",
  no = "false", No = "false", NO = "false", off = "false", Off = "false", OFF = "false",
}

local INFINITE <const>: {string: number} = {
  [".inf"] = math.huge, [".Inf"] = math.huge, [".INF"] = math.huge,
  ["+.inf"] = math.huge, ["+.Inf"] = math.huge, ["+.INF"] = math.huge,
  ["-.inf"] = -math.huge, ["-.Inf"] = -math.huge, ["-.INF"] = -math.huge,
  [".nan"] = 0.0 / 0.0, [".NaN"] = 0.0 / 0.0, [".NAN"] = 0.0 / 0.0,
}

--- How to write the number that `word`, which opens as one does, spells in one version of YAML and not in the other;
--- nil when the versions agree on it.
local function disputed(word: string): string?
  local signless = word:gsub("^[+-]", "")
  local signed = signless ~= word
  if signless:find("^%.?%d") == nil then return nil end
  -- YAML 1.1 passes over `_` in a number. Its readers differ on where one may stand, and some take it anywhere.
  local body = signless:gsub("_", "")
  local spaced = body ~= signless
  if body:find("^0b[01]+$") ~= nil or (spaced and body:find("^0[bx]$") ~= nil) or (body:find("^0o[0-7]+$") ~= nil and not signed and not spaced) or
      (body:find("^0x%x+$") ~= nil and (signed or spaced)) then
    return "the number in decimal"
  end
  if body:find("^%d+:[%d:]*%d%.?%d*$") ~= nil then
    -- Each part after the first is 0 to 59, or no reader takes the word for a number.
    for part in body:gmatch(":([^:.]*)") do
      if part:find("^[0-5]?%d$") == nil then return nil end
    end
    return "the number in decimal"
  end
  local whole, exponent = body:match("^([%d.]+)(.*)$")
  if whole == nil or exponent == nil or whole:find("^%d*%.?%d*$") == nil or
      (exponent ~= "" and exponent:find("^[eE][+-]?%d+$") == nil) then
    return nil
  end
  if spaced then return "the number without _" end
  if exponent ~= "" and (whole:find(".", 1, true) == nil or exponent:find("^.[+-]") == nil) then
    return "an exponent with a point and a sign, as in 1.0e+3"
  end
  if body:find("^0%d+$") ~= nil then return "a number without the leading zero" end
  if signed and body:find("^%.") ~= nil then return "a digit before the point" end
  return nil
end

--- What the plain word at `at` stands for; nil when it is refused.
local function resolve(r: Reader, word: string, at: integer): Json.Value?
  local fixed = WORDS[word]
  if fixed ~= nil then return fixed end
  local boolean = OLD_BOOLEANS[word]
  if boolean ~= nil then
    return refuse(r, at, ("%s is a boolean to some readers of YAML and text to others: write %s, or %s for the text")
        :format(word, boolean, shown(word)))
  end
  if word:find("^[%d.+-]") == nil then return word end
  local infinite = INFINITE[word]
  if infinite ~= nil then return infinite end
  local instead = disputed(word)
  if instead ~= nil then
    return refuse(r, at, ("%s is one value to some readers of YAML and another to others: write %s, or %s for the text")
        :format(String.cut(word, 40), instead, shown(word)))
  end
  local hex = word:match("^0x(%x+)$")
  if hex ~= nil then
    local digits = hex:gsub("^0+", "")
    if #digits > 16 or (#digits == 16 and digits:find("^[0-7]") == nil) then
      return refuse(r, at, "a hexadecimal number is past 2^63 - 1: quote it for the text")
    end
    return math.tointeger(tonumber(word))
  end
  if word:find("^[+-]?%d+$") ~= nil or (word:find("^[+-]?%d*%.%d*$") ~= nil and word:find("%d") ~= nil) or
      word:find("^[+-]?%d+%.%d*[eE][+-]%d+$") ~= nil or word:find("^[+-]?%.%d+[eE][+-]%d+$") ~= nil then
    local number = tonumber(word)
    if number == math.huge or number == -math.huge then
      return refuse(r, at, "a number is too large: write " .. (if word:sub(1, 1) == "-" then "-.inf" else ".inf" end) ..
          " for infinity, or quote it for the text")
    end
    return number
  end
  return word
end

--- Whether plain text may open at the next byte; refuses the text when it may not.
local function opens_plain(r: Reader, flow: boolean): boolean
  local text, at = r.text, r.at
  local byte = text:byte(at)
  local mark = text:sub(at, at)
  if byte == DASH or byte == QUESTION or byte == COLON then
    local following = text:byte(at + 1)
    if not is_white(following) and not (flow and is_flow_mark(following)) then return true end
    if byte == QUESTION then
      refuse(r, at, "a key marked by ? is not read: write the key before a colon, as text")
    elseif byte == COLON then
      refuse(r, at, 'there is no key before this colon: write "" for an empty one')
    else
      refuse(r, at, "a list item cannot stand here: put each item on a line of its own, or write [a, b]")
    end
    return false
  end
  if mark == "&" or mark == "*" then
    refuse(r, at, "anchors and aliases are not read: write the value out where it is used, or quote text that opens with " .. mark)
  elseif mark == "!" then
    refuse(r, at, "tags are not read: leave the tag out, or quote text that opens with !")
  elseif flow and (byte == LITERAL or byte == FOLDED) then
    refuse(r, at, "a " .. mark .. " block cannot stand inside {} or []: put the text in quotes, or write the collection line by line")
  elseif byte == LITERAL or byte == FOLDED then
    refuse(r, at, "a block cannot open here: put the " .. mark .. " after its key's colon or its item's -, or quote text that opens " ..
        "with it")
  elseif byte == COMMA then
    refuse(r, at, "there is no value before this comma: take the comma out, or quote text that opens with one")
  elseif byte == HASH then
    refuse(r, at, "a comment needs a space before its #, and text that opens with # needs quotes")
  elseif mark == "%" or mark == "@" or mark == "`" or is_flow_mark(byte) then
    refuse(r, at, "a value cannot open with " .. mark .. " here: quote it if it is text")
  else
    return true
  end
  return false
end

--- `text` from `first` to `last`, less the spaces and tabs at its end.
local function trimmed(text: string, first: integer, last: integer): string
  while last >= first and is_white(text:byte(last)) do last = last - 1 end
  return text:sub(first, last)
end

--- The plain text from the next byte to where it ends on its line, less the spaces after it.
local function plain_run(r: Reader, flow: boolean): string
  local text, first = r.text, r.at
  local stops = if flow then "[:#\n,%[%]{}]" else "[:#\n]" end
  local at = first
  while true do
    at = after(text, stops, at)
    local byte = text:byte(at)
    if byte == COLON then
      local following = text:byte(at + 1)
      if is_white(following) or (flow and is_flow_mark(following)) then break end
    elseif byte ~= HASH or (at > first and is_white(text:byte(at - 1))) then
      break
    end
    at = at + 1
  end
  r.at = at
  return trimmed(text, first, at - 1)
end

--- The next line that holds more than spaces: its first byte of content, the line's first byte, and how many line ends
--- are passed from the one at `at`.
local function next_line(text: string, at: integer): integer, integer, integer
  local breaks, line_at = 0, at
  while text:byte(at) == LF do
    breaks = breaks + 1
    line_at = at + 1
    at = after(text, "[^ \t]", line_at)
  end
  return at, line_at, breaks
end

--- What `breaks` line ends inside a text read as: one is a space, and more are one fewer.
local function folded(breaks: integer): string
  return if breaks == 1 then " " else ("\n"):rep(breaks - 1) end
end

--- The plain text that `first` opens, with the lines indented more than `over` that go on with it.
local function plain_rest(r: Reader, first: string, over: integer, flow: boolean): string?
  local text = r.text
  local parts: mut {string} = { first }
  while text:byte(r.at) == LF do
    local at, line_at, breaks = next_line(text, r.at)
    local byte = text:byte(at)
    if byte == nil or byte == HASH or after(text, "[^ ]", line_at) - line_at <= over then break end
    if flow and (is_flow_mark(byte) or (byte == COLON and
        (is_white(text:byte(at + 1)) or is_flow_mark(text:byte(at + 1))))) then
      break
    end
    r.at = at
    r.line_at = line_at
    parts[#parts + 1] = folded(breaks)
    parts[#parts + 1] = plain_run(r, flow)
    if text:byte(r.at) == COLON then
      return refuse(r, r.at, "a colon and a space stand inside a value of several lines: quote the value if it is one text, " ..
          "or give a key the indentation of the mapping it belongs to")
    end
  end
  return table.concat(parts)
end

--- Moves over the line ends inside quoted text to the next line's content and returns the break count, or nil when
--- that line is indented too little.
local function fold_quoted(r: Reader, over: integer): integer?
  local text = r.text
  local at, line_at, breaks = next_line(text, r.at)
  r.at = at
  r.line_at = line_at
  if at <= #text and after(text, "[^ ]", line_at) - line_at <= over then
    return refuse(r, at, "a quoted text continues here: indent this line more, or add the closing quote")
  end
  return breaks
end

--- The single-quoted text at the next byte.
local function single_quoted(r: Reader, over: integer): string?
  local text, opened = r.text, r.at
  local parts: mut {string} = {}
  r.at = opened + 1
  while true do
    local from = r.at
    local at = after(text, "['\n]", from)
    local byte = text:byte(at)
    if byte == nil then return refuse(r, opened, "this quoted text has no closing '") end
    if byte == LF then
      parts[#parts + 1] = trimmed(text, from, at - 1)
      r.at = at
      local breaks = fold_quoted(r, over)
      if breaks == nil then return nil end
      parts[#parts + 1] = folded(breaks)
    elseif text:byte(at + 1) == SINGLE then
      parts[#parts + 1] = text:sub(from, at)
      r.at = at + 2
    else
      parts[#parts + 1] = text:sub(from, at - 1)
      r.at = at + 1
      return table.concat(parts)
    end
  end
end

--- What a backslash and one character stand for.
local ESCAPES <const>: {string: string} = {
  ["0"] = "\0", a = "\a", b = "\b", t = "\t", ["\t"] = "\t", n = "\n", v = "\v", f = "\f", r = "\r", e = "\27",
  [" "] = " ", ['"'] = '"', ["/"] = "/", ["\\"] = "\\", N = "\u{85}", _ = "\u{A0}", L = "\u{2028}", P = "\u{2029}",
}

--- How many hexadecimal digits follow the escapes that take them.
local HEX_DIGITS <const>: {string: integer} = { x = 2, u = 4, U = 8 }

--- The character of the escape whose backslash is at `at`; moves past it.
local function escaped(r: Reader, at: integer): string?
  local text = r.text
  local name = text:sub(at + 1, at + 1)
  local fixed = ESCAPES[name]
  if fixed ~= nil then
    r.at = at + 2
    return fixed
  end
  local count = HEX_DIGITS[name]
  if count == nil then
    return refuse(r, at, "a double-quoted text has no such escape: write \\\\ for a backslash, or use single quotes")
  end
  local digits = text:sub(at + 2, at + 1 + count)
  if #digits < count or digits:find("%X") ~= nil then
    return refuse(r, at, ("\\%s takes %d hexadecimal digits"):format(name, count))
  end
  local code = math.tointeger(tonumber(digits, 16)) or 0
  local past = at + 2 + count
  if code >= 0xD800 and code <= 0xDBFF and name == "u" then
    -- JSON writes a character past U+FFFF as two escapes.
    local low = math.tointeger(tonumber(text:match("^\\u([dD][c-fC-F]%x%x)", past) or "", 16))
    if low ~= nil then
      code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
      past = past + 6
    end
  end
  if code > 0x10FFFF or (code >= 0xD800 and code <= 0xDFFF) then
    return refuse(r, at, "this escape is not a valid character")
  end
  r.at = past
  return utf8.char(code)
end

--- The double-quoted text at the next byte.
local function double_quoted(r: Reader, over: integer): string?
  local text, opened = r.text, r.at
  local parts: mut {string} = {}
  r.at = opened + 1
  while true do
    local from = r.at
    local at = after(text, '["\\\n]', from)
    local byte = text:byte(at)
    if byte == nil then return refuse(r, opened, 'this quoted text has no closing "') end
    if byte == DOUBLE then
      parts[#parts + 1] = text:sub(from, at - 1)
      r.at = at + 1
      return table.concat(parts)
    elseif byte == LF then
      parts[#parts + 1] = trimmed(text, from, at - 1)
      r.at = at
      local breaks = fold_quoted(r, over)
      if breaks == nil then return nil end
      parts[#parts + 1] = folded(breaks)
    elseif text:byte(at + 1) == LF then
      -- An escaped line end joins the lines with nothing between them; the spaces before it stay.
      parts[#parts + 1] = text:sub(from, at - 1)
      r.at = at + 1
      local breaks = fold_quoted(r, over)
      if breaks == nil then return nil end
      parts[#parts + 1] = ("\n"):rep(breaks - 1)
    else
      parts[#parts + 1] = text:sub(from, at - 1)
      local character = escaped(r, at)
      if character == nil then return nil end
      parts[#parts + 1] = character
    end
  end
end

--- The quoted text at the next byte, whichever its quotes.
local function quoted(r: Reader, over: integer): string?
  if r.text:byte(r.at) == DOUBLE then return double_quoted(r, over) end
  return single_quoted(r, over)
end

--- Returns true if a colon follows to make the preceding quoted text a key, and moves to it.
local function colon_follows(r: Reader): boolean
  local at = after(r.text, "[^ \t]", r.at)
  if r.text:byte(at) ~= COLON or not is_white(r.text:byte(at + 1)) then return false end
  r.at = at
  return true
end

--- How far a `|` or `>` block's lines are indented when its header does not say: as its first line with content. Nil
--- when a line before that is indented further.
local function block_indent(r: Reader, over: integer): integer?
  local text = r.text
  local line_at, widest, widest_at = r.at, 0, r.at
  while true do
    local at = after(text, "[^ ]", line_at)
    local spaces = at - line_at
    local byte = text:byte(at)
    if byte ~= LF then
      if byte == nil then return math.max(widest, spaces, over + 1) end
      if spaces <= over then return math.max(widest, over + 1) end
      if widest > spaces then
        return refuse(r, widest_at, "this blank line has more spaces than the block's first line: take them out")
      end
      return spaces
    end
    if spaces > widest then widest, widest_at = spaces, line_at end
    line_at = at + 1
  end
end

--- The `|` or `>` block at the next byte.
local function block_text(r: Reader, over: integer): string?
  local text, opened = r.text, r.at
  local folds = text:byte(opened) == FOLDED
  local header = text:match("^[%w+-]*", opened + 1) or ""
  local chomp = header:match("[+-]") or ""
  local digit = header:match("%d") or ""
  if (header ~= digit .. chomp and header ~= chomp .. digit) or digit == "0" then
    return refuse(r, opened, "a block opens with | or >, then at most one digit from 1 to 9 and one of + and -")
  end
  r.at = opened + 1 + #header
  local at = after(text, "[^ \t]", r.at)
  local byte = text:byte(at)
  if byte ~= nil and byte ~= LF and (byte ~= HASH or at == r.at) then
    return refuse(r, at, "a block's text starts on the line after its | or >")
  end
  r.at = after(text, "\n", at) + 1
  r.line_at = r.at
  local indent = math.max(over, 0) + (math.tointeger(tonumber(digit)) or 0)
  if digit == "" then
    local found = block_indent(r, over)
    if found == nil then return nil end
    indent = found
  end
  local parts: mut {string} = {}
  -- The line ends since the last line with content, that line's own among them, and whether it is indented further.
  local breaks, deeper, any = 0, false, false
  local line_at = r.at
  while line_at <= #text do
    local first = after(text, "[^ ]", line_at)
    local ended = after(text, "\n", first)
    if first == ended and first - line_at <= indent then
      breaks = breaks + 1
    else
      if first - line_at < indent then
        if text:byte(first) == TAB then
          return refuse(r, first, "a tab indents this line: write spaces")
        end
        break
      end
      local content = text:sub(line_at + indent, ended - 1)
      local opens = content:byte(1)
      local further = opens == SPACE or opens == TAB
      if folds and any and not deeper and not further then
        parts[#parts + 1] = folded(breaks)
      else
        parts[#parts + 1] = ("\n"):rep(breaks)
      end
      parts[#parts + 1] = content
      any = true
      deeper = further
      breaks = 1
    end
    line_at = ended + 1
  end
  r.at = math.min(line_at, #text + 1)
  r.line_at = r.at
  if chomp == "+" then
    parts[#parts + 1] = ("\n"):rep(breaks)
  elseif chomp == "" and any then
    parts[#parts + 1] = "\n"
  end
  return table.concat(parts)
end

--- Whether `depth` mappings and lists may nest.
local function may_nest(r: Reader, depth: integer): boolean
  if depth <= r.max_depth then return true end
  refuse(r, r.at, "mappings and lists nest deeper than " .. tostring(r.max_depth))
  return false
end

--- Puts `value` at `key` of a mapping; false when the mapping holds that key.
local function put(r: Reader, into: mut {string: Json.Value}, key: string, at: integer, value: Json.Value): boolean
  if into[key] ~= nil then
    refuse(r, at, "the key " .. shown(key) .. " appears twice in one mapping: remove one")
    return false
  end
  into[key] = value
  return true
end

--- Refuses `key`, written plain at `at`, when it is a merge key.
local function merges(r: Reader, key: string, at: integer): boolean
  if key ~= "<<" then return false end
  refuse(r, at, 'merge keys are not read: write the keys out, or "<<" for the text')
  return true
end

--- Moves to the next content inside the `[` or `{` at `opened`; false when there is none, or it is indented too little.
local function flow_skip(r: Reader, over: integer, opened: integer): boolean
  local line_at = r.line_at
  if not skip(r) then return false end
  local byte = r.text:byte(r.at)
  if byte == nil then
    refuse(r, opened, "this " .. r.text:sub(opened, opened) .. " is not closed")
    return false
  end
  if r.line_at ~= line_at and column(r) <= over and
      not (column(r) == over and (byte == CLOSE_LIST or byte == CLOSE_MAP)) then
    refuse(r, r.at, "a { or [ is open, so this line needs more indentation")
    return false
  end
  return true
end

--- The list in flow style at the next byte.
local function flow_list(r: Reader, over: integer, depth: integer): Json.Value?
  if not may_nest(r, depth) then return nil end
  local text, opened = r.text, r.at
  local items: mut {Json.Value} = {}
  Json.array(items)
  r.at = opened + 1
  while true do
    if not flow_skip(r, over, opened) then return nil end
    if text:byte(r.at) == CLOSE_LIST then break end
    local item = Read.flow(r, over, depth)
    if item == nil or not flow_skip(r, over, opened) then return nil end
    items[#items + 1] = item
    local byte = text:byte(r.at)
    if byte == COLON then
      return refuse(r, r.at, "a pair in a list needs its own braces: write [{a: 1}]")
    elseif byte == COMMA then
      r.at = r.at + 1
    elseif byte ~= CLOSE_LIST then
      return refuse(r, r.at, "a , or ] is missing before this")
    end
  end
  r.at = r.at + 1
  return items
end

--- The mapping in flow style at the next byte.
local function flow_map(r: Reader, over: integer, depth: integer): Json.Value?
  if not may_nest(r, depth) then return nil end
  local text, opened = r.text, r.at
  local map: mut {string: Json.Value} = {}
  r.at = opened + 1
  while true do
    if not flow_skip(r, over, opened) then return nil end
    local key_at, line_at = r.at, r.line_at
    local byte = text:byte(key_at)
    if byte == CLOSE_MAP then break end
    local key: string? = nil
    if byte == DOUBLE or byte == SINGLE then
      key = quoted(r, over)
      if key ~= nil and r.line_at ~= line_at then
        return refuse(r, key_at, "a key must be on one line")
      end
    elseif byte == OPEN_LIST or byte == OPEN_MAP then
      return refuse(r, key_at, "a key is text, not a list or a mapping")
    elseif opens_plain(r, true) then
      key = plain_run(r, true)
      if merges(r, key, key_at) then return nil end
    end
    if key == nil or not flow_skip(r, over, opened) then return nil end
    if text:byte(r.at) ~= COLON then
      return refuse(r, r.at, ("the key %s needs a colon, a space and a value after it, as in {a: 1}"):format(shown(key)))
    end
    r.at = r.at + 1
    if not flow_skip(r, over, opened) then return nil end
    byte = text:byte(r.at)
    local value = if byte == COMMA or byte == CLOSE_MAP then Json.null else Read.flow(r, over, depth) end
    if value == nil or not flow_skip(r, over, opened) then return nil end
    byte = text:byte(r.at)
    if not put(r, map, key, key_at, value) then return nil end
    if byte == COMMA then
      r.at = r.at + 1
    elseif byte ~= CLOSE_MAP then
      return refuse(r, r.at, "a , or } is missing before this")
    end
  end
  r.at = r.at + 1
  return map
end

--- The value at the next byte, inside `depth` mappings and lists of which the innermost is in flow style.
function Read.flow(r: Reader, over: integer, depth: integer): Json.Value?
  local at, line_at = r.at, r.line_at
  local byte = r.text:byte(at)
  if byte == DOUBLE or byte == SINGLE then return quoted(r, over) end
  if byte == OPEN_LIST then return flow_list(r, over, depth + 1) end
  if byte == OPEN_MAP then return flow_map(r, over, depth + 1) end
  if not opens_plain(r, true) then return nil end
  local whole = plain_rest(r, plain_run(r, true), over, true)
  if whole == nil or r.line_at ~= line_at then return whole end
  return resolve(r, whole, at)
end

--- The key at the next byte, with its colon the byte after what was read.
local function block_key(r: Reader): string?
  local at, line_at = r.at, r.line_at
  local byte = r.text:byte(at)
  local key: string
  if byte == DOUBLE or byte == SINGLE then
    local read = quoted(r, -1)
    if read == nil then return nil end
    if r.line_at ~= line_at then return refuse(r, at, "a key must be on one line") end
    key = read
    colon_follows(r)
  elseif byte == OPEN_LIST or byte == OPEN_MAP then
    return refuse(r, at, "a key is text, not a list or a mapping")
  elseif not opens_plain(r, false) then
    return nil
  else
    key = plain_run(r, false)
    if merges(r, key, at) then return nil end
  end
  if not marks(r, COLON) then
    return refuse(r, at, "a key is expected here, and a colon and a space after it")
  end
  return key
end

--- The value of a key or a list item of a collection indented by `indent`, from the byte after its `:` or `-`.
local function member(r: Reader, indent: integer, of_key: boolean, depth: integer): Json.Value?
  local from, line_at = r.at, r.line_at
  if not skip(r) then return nil end
  if r.at > #r.text then return Json.null end
  if r.line_at == line_at then
    -- A list item may open a collection on its own line, whose indentation no tab may measure.
    return Read.block(r, indent, not of_key and r.text:sub(from, r.at - 1):find("\t", 1, true) == nil, depth)
  end
  if column(r) > indent then return Read.block(r, indent, true, depth) end
  -- A key's list may stand at the key's own indentation.
  if of_key and column(r) == indent and marks(r, DASH) then return Read.list(r, true, depth + 1) end
  return Json.null
end

--- Whether a collection indented by `indent` ends before the next content; nil when that is indented as nothing is.
local function closes(r: Reader, indent: integer): boolean?
  if r.at > #r.text or column(r) < indent then return true end
  if column(r) > indent then
    return refuse(r, r.at, ("this line is indented by %d, but its block is indented by %d"):format(column(r), indent))
  end
  return false
end

--- The list in block style at the next byte. With `shared` it stands at the indentation of the mapping it is in,
--- whose next key ends it.
function Read.list(r: Reader, shared: boolean, depth: integer): Json.Value?
  if not may_nest(r, depth) then return nil end
  local indent = column(r)
  local items: mut {Json.Value} = {}
  Json.array(items)
  while true do
    r.at = r.at + 1
    local item = member(r, indent, false, depth)
    if item == nil then return nil end
    items[#items + 1] = item
    local closed = closes(r, indent)
    if closed == nil then return nil end
    if closed then return items end
    if not marks(r, DASH) then
      if shared then return items end
      return refuse(r, r.at, "a list continues here, so this line needs a - and a space")
    end
  end
end

--- The mapping in block style, indented by `indent`, whose first key is `first` at `first_at`, from that key's colon.
local function block_map(r: Reader, indent: integer, first: string, first_at: integer, depth: integer): Json.Value?
  if not may_nest(r, depth) then return nil end
  local map: mut {string: Json.Value} = {}
  local key, key_at = first, first_at
  while true do
    r.at = r.at + 1
    local value = member(r, indent, true, depth)
    if value == nil or not put(r, map, key, key_at, value) then return nil end
    local closed = closes(r, indent)
    if closed == nil then return nil end
    if closed then return map end
    key_at = r.at
    local following = block_key(r)
    if following == nil then return nil end
    key = following
  end
end

--- The value at the next byte, in block style, inside a collection indented by `over` (-1 for none) and `depth` in
--- all. A mapping or a list in block style may open here only when `nests`. Moves to the content after the value.
function Read.block(r: Reader, over: integer, nests: boolean, depth: integer): Json.Value?
  local at, line_at = r.at, r.line_at
  local byte = r.text:byte(at)
  if marks(r, DASH) and nests then return Read.list(r, false, depth + 1) end
  if byte == LITERAL or byte == FOLDED then
    local block = block_text(r, over)
    if block == nil or not skip(r) then return nil end
    return block
  end
  local value: Json.Value?
  local key: string? = nil
  if byte == OPEN_LIST or byte == OPEN_MAP then
    value = if byte == OPEN_LIST then flow_list(r, over, depth + 1) else flow_map(r, over, depth + 1) end
    if value ~= nil and colon_follows(r) then
      return refuse(r, at, "a key is text, not a list or a mapping")
    end
  elseif byte == DOUBLE or byte == SINGLE then
    local text = quoted(r, over)
    if text ~= nil and colon_follows(r) then key = text end
    value = text
  elseif opens_plain(r, false) then
    local text = plain_run(r, false)
    if r.text:byte(r.at) == COLON then
      if merges(r, text, at) then return nil end
      key = text
      value = text
    else
      local whole = plain_rest(r, text, over, false)
      value = if whole ~= nil and r.line_at == line_at then resolve(r, whole, at) else whole end
    end
  end
  if value == nil then return nil end
  if key ~= nil then
    if r.line_at ~= line_at then return refuse(r, at, "a key must be on one line") end
    if not nests then
      return refuse(r, r.at, "a mapping cannot open on this line: put it on the next one, indented, or quote the value " ..
          "if it is one text")
    end
    return block_map(r, at - line_at, key, at, depth + 1)
  end
  if not end_line(r) then return nil end
  return value
end

--- Whether the line at `at` is the mark `mark`, `---` or `...`, alone or with a space after it.
local function is_marker(text: string, at: integer, mark: string): boolean
  return text:sub(at, at + 2) == mark and is_white(text:byte(at + 3))
end

--- The first line from the one at `line_at` that is a `---` or `...` mark; nil when none is.
local function next_marker(text: string, line_at: integer): integer?
  local at: integer? = line_at
  while at ~= nil do
    if is_marker(text, at, "---") or is_marker(text, at, "...") then return at end
    local ended = text:find("\n[.-][.-][.-]", at)
    at = if ended ~= nil then ended + 1 else nil end
  end
  return nil
end

--- The document a text holds; nil when it is refused.
local function document(r: Reader): Json.Value?
  local text = r.text
  local bad = text:find("[\0-\8\11\12\14-\31]") or text:find("\r[^\n]") or text:find("\r$")
  if bad ~= nil then
    return refuse(r, bad, if text:byte(bad) == 13 then "a line ends with a carriage return alone: end it with a line feed"
      else "a control character is not text: write it as an escape in double quotes" end)
  end
  local _, broken = utf8.len(text)
  if broken ~= nil then return refuse(r, broken, "the text is not UTF-8") end
  if text:find("\r", 1, true) ~= nil then
    text = text:gsub("\r\n", "\n")
    r.text = text
  end
  if text:sub(1, 3) == "\u{FEFF}" then
    r.at = 4
    r.line_at = 4
  end
  if not skip(r) then return nil end
  if column(r) == 0 and text:byte(r.at) == 37 then
    return refuse(r, r.at, "directives are not read: take this line out")
  end
  local nests = true
  if column(r) == 0 and is_marker(text, r.at, "---") then
    r.at = r.at + 3
    nests = false
  end
  local ended = next_marker(text, if nests then r.line_at else r.at end)
  if ended ~= nil then
    -- Only `...` ends the text, and only comments and more of it may follow.
    local rest: Reader = { text = text, at = ended, line_at = ended, why = "", why_at = 0, max_depth = 0 }
    while is_marker(text, rest.at, "...") and column(rest) == 0 do
      rest.at = rest.at + 3
      if not end_line(rest) then
        return refuse(r, rest.why_at, "only a comment may follow the ... that ends a document")
      end
    end
    if rest.at <= #text then
      return refuse(r, rest.at, "a second document starts here, and one is read: split the text, or make a list of them")
    end
    r.text = text:sub(1, ended - 1)
  end
  local line_at = r.line_at
  if not skip(r) then return nil end
  if r.at > #r.text then return Json.null end
  local value = Read.block(r, -1, nests or r.line_at ~= line_at, 0)
  if value ~= nil and r.at <= #r.text then
    return refuse(r, r.at, "the document's value has ended before this line")
  end
  return value
end

--- Reads `text`; nil and why, with the place, when it is refused.
local function read(text: string, opts: Yaml.Options?): Json.Value?, string
  local max_depth = if opts ~= nil then opts.max_depth or DEFAULT_DEPTH else DEFAULT_DEPTH end
  if max_depth < 1 or max_depth > DEPTH_LIMIT then
    error("yaml: max_depth is " .. tostring(max_depth) .. ", not 1 to " .. tostring(DEPTH_LIMIT), 3)
  end
  local r: Reader = {
    text = text, at = 1, line_at = 1, why = "", why_at = 1, max_depth = max_depth,
  }
  local value = document(r)
  if value ~= nil then return value, "" end
  local before = r.text:sub(1, r.why_at - 1)
  local _, lines = before:gsub("\n", "")
  -- A byte order mark is no character of the first line.
  local line = before:match("[^\n]*$") or ""
  if lines == 0 then line = line:gsub("^\u{FEFF}", "") end
  -- A byte that opens a character, so that text before a broken one still counts.
  local _, characters = line:gsub("[^\128-\191]", "")
  return nil, ("yaml: line %d, column %d: %s"):format(lines + 1, characters + 1, r.why)
end

--- The value that `text`, one YAML document, holds. A text of comments alone, or of nothing, is null, and a text that
--- is null decodes to [`Json.null`].
function Yaml.decode(text: string, opts?: Yaml.Options): (Json.Value) | (nil, Failure)
  local value, why = read(text, opts)
  if value == nil then return nil, Failure.new(why) end
  return value
end

--- `value`, read from a text, as a mapping; nil and why when it is something else. Null is an empty one, so that a
--- file whose every line is a comment reads as one that sets nothing.
local function mapping(value: Json.Value): {string: Json.Value}?, string
  if value == Json.null then
    local empty: {string: Json.Value} = {}
    return empty, ""
  end
  local map = Json.object_of(value)
  if map == nil then return nil, "yaml: the value is not a mapping of keys to values" end
  return map, ""
end

--- [`Yaml.decode`] for a text whose value is a mapping, refusing any other. A text that is null, one of comments alone
--- among them, is an empty mapping.
function Yaml.decode_object(text: string, opts?: Yaml.Options): ({string: Json.Value}) | (nil, Failure)
  local value, why = read(text, opts)
  if value == nil then return nil, Failure.new(why) end
  local map, trouble = mapping(value)
  if map == nil then return nil, Failure.new(trouble) end
  return map
end

--- The front matter of `text` and the text after it. Front matter is a YAML mapping between a first line and a later
--- line that are each `---`. Refuses a text that opens with such a line and has no second one, and front matter that
--- is not a mapping. A failure counts lines from the start of `text`.
---
---     local page = assert(Yaml.front_matter("---\ntitle: Hello\n---\nThe text.\n"))
---     assert(page.matter ~= nil and page.matter["title"] == "Hello")
---     assert(page.body == "The text.\n")
function Yaml.front_matter(text: string, opts?: Yaml.Options): (Yaml.Page) | (nil, Failure)
  local from = if text:sub(1, 3) == "\u{FEFF}" then 4 else 1 end
  local _, opened = text:find("^%-%-%-[ \t]*\r?\n", from)
  if opened == nil and text:find("^%-%-%-[ \t]*\r?$", from) ~= nil then opened = #text end
  if opened == nil then return { body = text } end
  local at = opened
  while true do
    local found = text:find("\n---", at, true)
    if found == nil then
      return nil, Failure.new("yaml: line 1, column 1: this --- opens front matter, and no later line that is --- closes it")
    end
    local _, past = text:find("^[ \t]*\r?\n", found + 4)
    if past == nil and text:find("^[ \t]*\r?$", found + 4) ~= nil then past = #text end
    if past ~= nil then
      local value, why = read(text:sub(1, found), opts)
      if value == nil then return nil, Failure.new(why) end
      local matter, trouble = mapping(value)
      if matter == nil then return nil, Failure.new(trouble) end
      return { matter = matter, body = text:sub(past + 1) }
    end
    at = found + 1
  end
end

return Yaml
