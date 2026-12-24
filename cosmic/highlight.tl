--- What each part of a program's or a document's text is, for showing it in color: an editor, a page, a terminal.
---
---     local Highlight = require("cosmic.highlight")
---     for _, span in ipairs(Highlight.spans('local x = "a"', "teal")) do
---       print(span.offset, span.length, span.kind)
---     end
---     -- 1  5  keyword
---     -- 11 3  string
---
--- Text that is half typed is read as any other: a string that nothing closes is still a string, and nothing is ever
--- refused. Teal is read by the lexer of cosmic's own checker. What a name is comes from the words around it alone: a
--- name that is called is a function, one that begins with a capital a type or a module.
---
--- [`Highlight.language`] finds the language of a file or of a Markdown code block, and [`Highlight.terminal`] writes
--- the text with a terminal's colors. The work is linear in the text.
--- @public
--- @computes

local Lexer = require("lang.lexer")

local record Highlight
  --- The languages that are read. Lua is read as "teal", and JSON Lines as "json".
  enum Language
    "json"
    "markdown"
    "shell"
    "sql"
    "teal"
  end

  --- What a span is. A name that is none of these, a bracket and a comma have no span. "constant" is `true`, `nil`, a name
  --- in capitals, or a parameter of SQL; "property" a field, a key of JSON or a variable of a shell. The last four are
  --- Markdown's.
  enum Kind
    "comment"
    "constant"
    "function"
    "keyword"
    "number"
    "operator"
    "property"
    "string"
    "type"
    "emphasis"
    "heading"
    "link"
    "strong"
  end

  --- Some bytes of the text, all of one kind.
  record Span
    --- The offset of the first byte, from 1.
    offset: integer
    --- How many bytes there are, at least one.
    length: integer
    --- What they are.
    kind: Highlight.Kind
  end
end

local type Kind = Highlight.Kind
local type Spans = mut {Highlight.Span}

local LANGUAGES <const>: {string: Highlight.Language} = {
  tl = "teal", teal = "teal", lua = "teal",
  json = "json", jsonl = "json", ndjson = "json",
  md = "markdown", markdown = "markdown",
  sh = "shell", bash = "shell", shell = "shell",
  sql = "sql",
}

--- Adds the bytes `first` to `last`.
local function add(spans: Spans, first: integer, last: integer, kind: Kind)
  spans[#spans + 1] = { offset = first, length = last - first + 1, kind = kind }
end

--- The last byte of the text in double quotes from `at`: its closing quote, or the text's last byte where nothing closes
--- it, or its line's where `lines` is false. A backslash keeps the byte after it.
local function quoted(text: string, at: integer, lines: boolean): integer
  local stop = if lines then "[\"\\]" else "[\"\\\r\n]" end
  local i = at + 1
  while true do
    local found = text:find(stop, i)
    if found == nil then return #text end
    local c = text:sub(found, found)
    if c == "\\" then
      i = found + 2
    else
      return if c == "\n" or c == "\r" then found - 1 else found end
    end
  end
end

--- The last byte of what runs from `at` to the next `close`, or to the end of the text.
local function through(text: string, close: string, at: integer): integer
  local _, last = text:find(close, at, true)
  return last or #text
end

--- The last byte of `pattern`, which begins with `^`, at `at`: nil where it is not there.
local function match_end(text: string, pattern: string, at: integer): integer?
  local _, last = text:find(pattern, at)
  return last
end

-- Teal.

local CONSTANTS <const>: {string: boolean} = { ["true"] = true, ["false"] = true, ["nil"] = true }

--- The types that are names of the language.
local TYPES <const>: {string: boolean} = {
  any = true, boolean = true, integer = true, never = true, number = true, string = true, table = true, thread = true,
}

--- The words that are keywords by their place, each before a name.
local DECLARES <const>: {string: boolean} = {
  class = true, enum = true, interface = true, record = true, type = true, userdata = true,
}

--- Those that stand before a type of any form.
local BEFORE_TYPE <const>: {string: boolean} = { as = true, asserts = true, is = true, mut = true }

--- What may begin the type after one of [`BEFORE_TYPE`].
local BEGINS_TYPE <const>: {string: boolean} = { ["identifier"] = true, ["{"] = true, ["("] = true, ["keyword"] = true }

--- What a name is: token `i` of `tokens`, where `braced` says that a table's braces are the innermost open bracket.
local function name_kind(tokens: Lexer.Tokens, i: integer, braced: boolean): Kind?
  local kinds, texts, offsets, lines = tokens.kind, tokens.text, tokens.offset, tokens.y
  local name, before = texts[i] or "", texts[i - 1] or ""
  local kind, after = kinds[i + 1], texts[i + 1]
  local touches = (offsets[i] or 0) + #name == offsets[i + 1]
  local line, next_line = lines[i] or 0, lines[i + 1] or 0
  if before ~= "." then
    if DECLARES[name] ~= nil and kind == "identifier" and next_line == line then
      return "keyword"
    end
    if BEFORE_TYPE[name] ~= nil and kind ~= nil and BEGINS_TYPE[kind] ~= nil and not (touches and kind == "(") then
      return "keyword"
    end
    if name == "continue" and (i == 1 or kinds[i - 1] == "keyword" or Lexer.yend(tokens, i - 1) < line) and
        (kind == "keyword" or kind == "$EOF$" or next_line > line) then
      return "keyword"
    end
    if before == "<" and after == ">" and (name == "const" or name == "close") then
      return "keyword"
    end
  end
  if (touches and (kind == "(" or kind == "{")) or kind == "string" then return "function" end
  if name:find("^%u[%u%d_]+$") ~= nil then return "constant" end
  if name:find("^%u") ~= nil then return "type" end
  if TYPES[name] ~= nil and before ~= "." and after ~= "." then return "type" end
  if name == "self" and before ~= "." then return "constant" end
  if before == "." or (braced and after == "=" and (before == "{" or before == "," or before == ";")) then
    return "property"
  end
  return nil
end

local function teal(text: string, spans: Spans)
  local shebang = match_end(text, "^#![^\r\n]*", 1)
  if shebang ~= nil then add(spans, 1, shebang, "comment") end
  local tokens = Lexer.lex(text, "").tokens
  -- The brackets that are open, true for each `{`.
  local open: mut {boolean} = {}
  for i = 1, Lexer.count(tokens) do
    for _, comment in ipairs(tokens.comments[i] or {}) do
      add(spans, comment.offset, comment.offset + comment.length - 1, "comment")
    end
    local kind, word, first = Lexer.kind(tokens, i), Lexer.text(tokens, i), Lexer.offset(tokens, i)
    local is: Kind? = nil
    if kind == "identifier" then
      is = name_kind(tokens, i, open[#open] == true)
    elseif kind == "keyword" then
      is = if CONSTANTS[word] ~= nil then "constant" else "keyword" end
    elseif kind == "integer" or kind == "number" then
      is = "number"
    elseif kind == "string" then
      is = "string"
    elseif kind == "op" then
      is = "operator"
    elseif kind == "{" or kind == "(" or kind == "[" then
      open[#open + 1] = kind == "{"
    elseif kind == "}" or kind == ")" or kind == "]" then
      open[#open] = nil
    elseif kind == "$ERR$" then
      -- A string or a comment that nothing closes yet, a bad escape or a number with a letter in it.
      is = if word:find("^[\"'%[]") ~= nil then "string" elseif word:find("^%-%-") ~= nil then "comment"
        elseif word:find("^%.?%d") ~= nil then "number" else nil end
    end
    if is ~= nil then add(spans, first, first + #word - 1, is) end
  end
end

-- JSON.

local function json(text: string, spans: Spans)
  local at = 1
  while true do
    local first = text:find("[\"%w-]", at)
    if first == nil then return end
    local last = first
    if text:sub(first, first) == '"' then
      last = quoted(text, first, false)
      add(spans, first, last, if text:find("^[ \t\r\n]*:", last + 1) ~= nil then "property" else "string" end)
    else
      last = match_end(text, "^-?[%w.+-]*", first) or first
      local word = text:sub(first, last)
      if CONSTANTS[word] ~= nil or word == "null" then
        add(spans, first, last, "constant")
      elseif word:find("^-?%d") ~= nil then
        add(spans, first, last, "number")
      end
    end
    at = last + 1
  end
end

-- SQL, as SQLite reads it.

--- The set of the words of `text`.
local function words(text: string): {string: boolean}
  local set: mut {string: boolean} = {}
  for word in text:gmatch("%S+") do
    set[word] = true
  end
  return set
end

local SQL_WORDS <const> = words([[
  abort action add after all alter always analyze and as asc attach autoincrement before begin between by cascade case
  cast check collate column commit conflict constraint create cross current current_date current_time current_timestamp
  database default deferrable deferred delete desc detach distinct do drop each else end escape except exclude exclusive
  exists explain fail filter first following for foreign from full generated glob group groups having if ignore immediate
  in index indexed initially inner insert instead intersect into is isnull join key last left like limit match
  materialized natural no not nothing notnull nulls of offset on or order others outer over partition plan pragma
  preceding primary query raise range recursive references regexp reindex release rename replace restrict returning right
  rollback row rows savepoint select set strict table temp temporary then ties to transaction trigger unbounded union
  unique update using vacuum values view virtual when where window with without]])

local SQL_TYPES <const> = words("any blob boolean date datetime int integer numeric real text varchar")

local function sql(text: string, spans: Spans)
  local at = 1
  while true do
    local first = text:find("[^%s(),;.]", at)
    if first == nil then return end
    local c, two = text:sub(first, first), text:sub(first, first + 1)
    local last = first
    local kind: Kind? = nil
    if two == "--" then
      last, kind = match_end(text, "^[^\r\n]*", first) or first, "comment"
    elseif two == "/*" then
      last, kind = through(text, "*/", first + 2), "comment"
    elseif c == "'" then
      -- A quote in the text is written twice, which reads as two strings side by side.
      last, kind = through(text, "'", first + 1), "string"
    elseif c == '"' or c == "`" then
      last = through(text, c, first + 1)
    elseif c:find("%d") ~= nil then
      last, kind = match_end(text, "^[%w.]+", first) or first, "number"
    elseif c:find("[%a_\128-\255]") ~= nil then
      last = match_end(text, "^[%w_$\128-\255]+", first) or first
      local word = text:sub(first, last):lower()
      if word == "null" or word == "true" or word == "false" then
        kind = "constant"
      elseif SQL_WORDS[word] ~= nil then
        kind = "keyword"
      elseif text:sub(last + 1, last + 1) == "(" then
        kind = "function"
      elseif SQL_TYPES[word] ~= nil then
        kind = "type"
      end
    elseif c:find("[?:@$]") ~= nil then
      last, kind = match_end(text, "^[?:@$][%w_]*", first) or first, "constant"
    else
      last, kind = if two:find("^[=<>!|-][=<>|]") ~= nil then first + 1 else first end, "operator"
    end
    if kind ~= nil then add(spans, first, last, kind) end
    at = last + 1
  end
end

-- The language of a POSIX shell. A here document is read as commands are.

local SHELL_WORDS <const> = words("case do done elif else esac fi for if then until while export local readonly return")

--- Those after which a command begins.
local SHELL_BEFORE_COMMAND <const> = words("do elif else if then until while")

local function shell(text: string, spans: Spans)
  local at = 1
  -- Whether the next word is the name of a command, and whether what comes is still the value of `NAME=`, which leaves
  -- that as it is.
  local command, value = true, false
  while true do
    local first = text:find("[^ \t]", at)
    if first == nil then return end
    local c = text:sub(first, first)
    local last = first
    local kind: Kind? = nil
    if first > at then value = false end
    if c == "\n" or c == "\r" or c == ";" or c == "|" or c == "&" or c == "(" or c == "{" or c == "!" then
      command, value = true, false
    elseif c == "#" and (first == 1 or text:find("^[%s;|&()]", first - 1) ~= nil) then
      last, kind = match_end(text, "^[^\r\n]*", first) or first, "comment"
    elseif c == "'" then
      last, kind = through(text, "'", first + 1), "string"
      command = command and value
    elseif c == '"' then
      last, kind = quoted(text, first, true), "string"
      command = command and value
    elseif c == "\\" then
      last = math.min(first + 1, #text)
    elseif c == "$" then
      last = match_end(text, "^%${[^}\r\n]*}?", first) or match_end(text, "^%$[%w_]+", first) or
        match_end(text, "^%$[?#@*!$-]", first) or first
      if last > first then kind = "property" end
      command = command and value
    elseif c:find("[<>]") ~= nil then
      last, kind = match_end(text, "^[<>&|]+", first) or first, "operator"
    elseif c:find("[)}`]") ~= nil then
      command = command and value
    else
      last = match_end(text, "^[^%s;|&()<>'\"$`\\{}]+", first) or first
      local word = text:sub(first, last)
      local assigned = if command and not value then word:match("^[%a_][%w_]*=") else nil end
      if assigned ~= nil then
        last, kind = first + #assigned - 2, "property"
        add(spans, first, last, kind)
        last, kind = last + 1, "operator"
        first, value = last, true
      elseif value then
        kind = nil
      elseif command and SHELL_WORDS[word] ~= nil then
        kind = "keyword"
        command = SHELL_BEFORE_COMMAND[word] ~= nil
      elseif command then
        kind = "function"
        command = false
      end
    end
    if kind ~= nil then add(spans, first, last, kind) end
    at = last + 1
  end
end

local READERS <const>: mut {string: function(text: string, spans: Spans)} = { json = json, shell = shell, sql = sql, teal = teal }

-- Markdown.

--- The parts of `line`, a line of Markdown whose first byte is at `base` + 1 and which is read from `at`.
local function inline(line: string, base: integer, at: integer, spans: Spans)
  -- What was looked for and is not in the rest of the line, so that it is looked for once.
  local missing: mut {string: boolean} = {}
  local function closed(close: string, from: integer): integer?
    if missing[close] ~= nil then return nil end
    local _, last = line:find(close, from, true)
    if last == nil then missing[close] = true end
    return last
  end
  while true do
    local first = line:find("[`*_%[<\\]", at)
    if first == nil then return end
    local c = line:sub(first, first)
    local run = match_end(line, if c == "`" then "^`+" elseif c == "*" then "^%*+" else "^_+" end, first) or first
    local mark = line:sub(first, run)
    local last: integer? = nil
    local kind: Kind = "string"
    if c == "\\" then
      run = first + 1
    elseif c == "`" then
      last = closed(mark, run + 1)
    elseif c == "[" then
      local words_end = closed("](", first + 1)
      if words_end ~= nil then last, kind = closed(")", words_end + 1), "link" end
    elseif c == "<" then
      if line:find("^<https?://", first) ~= nil then last, kind = closed(">", first + 1), "link" end
    elseif line:find("^%S", run + 1) ~= nil and (c == "*" or first == 1 or line:find("^%w", first - 1) == nil) then
      -- An underscore in a word is a part of it.
      last, kind = closed(mark, run + 1), if #mark == 1 then "emphasis" else "strong" end
    end
    if last ~= nil then
      add(spans, base + first, base + last, kind)
      at = last + 1
    else
      at = run + 1
    end
  end
end

local function markdown(text: string, spans: Spans)
  local at = 1
  while at <= #text do
    local stop = (text:find("\n", at, true) or (#text + 1)) - 1
    local line = text:sub(at, stop)
    local mark, info = line:match("^[ \t]*(```+)[ \t]*([^`]*)$")
    if mark == nil then mark, info = line:match("^[ \t]*(~~~+)[ \t]*(.*)$") end
    if mark ~= nil and info ~= nil then
      if stop >= at then add(spans, at, stop, "comment") end
      -- The block goes on to a line that is a fence as long, or to the end.
      local fence = if mark:sub(1, 1) == "~" then "^[ \t]*(~~~+)[ \t\r]*$" else "^[ \t]*(```+)[ \t\r]*$" end
      local body = stop + 2
      local close, after = body, #text + 1
      while close <= #text do
        local ends = (text:find("\n", close, true) or (#text + 1)) - 1
        if #(text:sub(close, ends):match(fence) or "") >= #mark then
          after = ends + 2
          break
        end
        close = ends + 2
      end
      local code = text:sub(body, close - 1)
      local reader = READERS[LANGUAGES[(info:match("^[%w]+") or ""):lower()] or ""]
      if reader ~= nil then
        local inside: Spans = {}
        reader(code, inside)
        for _, span in ipairs(inside) do
          add(spans, body + span.offset - 1, body + span.offset + span.length - 2, span.kind)
        end
      elseif code:find("%S") ~= nil then
        add(spans, body, body + #code - 1, "string")
      end
      if after <= #text + 1 and close <= #text then
        add(spans, close, math.min(after - 2, #text), "comment")
      end
      at = after
      continue
    end
    if line:find("^ ? ? ?#+[ \t]") ~= nil then
      add(spans, at, stop, "heading")
    else
      local begins = match_end(line, "^[ \t]*[-*+][ \t]+", 1) or match_end(line, "^[ \t]*%d+[.)][ \t]+", 1) or
        match_end(line, "^[ \t]*>[> \t]*", 1)
      if begins ~= nil then
        local mark_first = line:find("%S") or 1
        add(spans, at + mark_first - 1, at + (match_end(line, "^%S+", mark_first) or mark_first) - 1, "operator")
      end
      inline(line, at - 1, (begins or 0) + 1, spans)
    end
    at = stop + 2
  end
end
READERS["markdown"] = markdown

--- The parts of `text`, in order: none overlaps another, and what is in none is plain.
function Highlight.spans(text: string, language: Highlight.Language): {Highlight.Span}
  local spans: Spans = {}
  local reader = READERS[language]
  if reader ~= nil then reader(text, spans) end
  return spans
end

--- The language of `name`: a file by the end of its name (`notes.md`), or the word that a Markdown code block opens with
--- (`sh`). Nil for one that is not read.
function Highlight.language(name: string): Highlight.Language?
  return LANGUAGES[(name:match("([^./]*)$") or ""):lower()]
end

--- The numbers of a terminal's own colors, which its theme chooses.
local COLORS <const>: {Kind: string} = {
  comment = "90", constant = "36", ["function"] = "34", keyword = "35", number = "36", operator = "90", string = "32",
  type = "33", emphasis = "3", heading = "1;33", link = "34", strong = "1",
}

--- `text` with the escapes that color it on a terminal, in the 16 colors of its theme. Ask [`Proc.color`] whether to
--- write any. What the text itself holds passes as it is: text from a stranger is made safe first.
function Highlight.terminal(text: string, language: Highlight.Language): string
  local out: mut {string} = {}
  local at = 1
  for _, span in ipairs(Highlight.spans(text, language)) do
    local color = COLORS[span.kind]
    if color == nil then continue end
    out[#out + 1] = text:sub(at, span.offset - 1)
    at = span.offset + span.length
    -- Each line is colored by itself, so that a pager or a cut leaves no color behind.
    local shown = text:sub(span.offset, at - 1):gsub("[^\r\n]+", "\27[" .. color .. "m%0\27[0m")
    out[#out + 1] = shown
  end
  out[#out + 1] = text:sub(at)
  return table.concat(out)
end

return Highlight
