--- YAML flow style as this tree writes it: a subset that JSON5 and YAML read alike. It parses into a tree that keeps
--- what `cosmic.json` drops: `#` comments, blank lines, object key order, and whether a container was written on one
--- line. Formatting lays the tree back out in one canonical form, so formatting an already canonical text returns it
--- byte for byte. The workflows and actions under `.github/` follow this form (internal/build/workflows_test.tl), and
--- `cosmic fix` writes it.
---
--- The subset (`problems`) is narrower than what JSON5 and YAML share, and anything it cannot guarantee is refused.
--- The canonical form follows these rules:
---
--- - A container written on one line stays on one line, such as `{a: 1, b: [2]}`, with no trailing comma.
--- - Any other container puts one member per line, indented two spaces per level, each followed by a comma. Comments
---   and single blank lines between members stay in place, and an inline comment stays on its member's line.
--- - A key is bare if YAML reads it as its text (`bare`), and quoted otherwise.
--- - A string is written as `cosmic.json` writes it, except that characters the subset refuses raw are escaped.
--- - A bare word (true, false, null, or an integer) is written as it was.
--- - Comments before and after the root keep their places, and the text ends with one line break.
---
--- `format` refuses any text outside the subset. Rather than write bad output, it also refuses a text whose formatted
--- output would leave the subset, parse as a different value, lose a comment, or change again on a second pass.

local Json = require("cosmic.json")
local String = require("cosmic.string")

local record flow
  --- A value in the text: an object, an array, or a scalar.
  record Node
    mut kind: string
    --- A scalar's text as it is written: a string as `quote` writes
    --- it, or a bare word.
    text?: string
    --- An object's or array's members, in order.
    mut items?: mut {flow.Item}
    --- Whether a container stays on one line.
    mut inline?: boolean
    --- A comment on a multi-line container's opening line.
    mut comment?: string
    --- The comments and blank lines after its last member.
    mut tail?: {string}
  end

  --- A member of an object or array.
  record Item
    --- An object member's key, as the key reads; nil in an array.
    key?: string
    mut value: flow.Node
    --- The comment lines before it, "" for a blank line.
    before: {string}
    --- A comment after it on its line.
    comment?: string
  end

  --- A whole text: the comments around its root value.
  record Doc
    head: {string}
    mut root: flow.Node
    --- A comment after the root on its closing line.
    comment?: string
    foot: {string}
  end
end

--- Maximum container nesting depth, matching `cosmic.json`'s default.
local MAX_DEPTH <const> = Json.default_depth

local READ <const>: Json.DecodeOptions = { json5 = true, hash_comments = true }

--- Bare keys YAML reads as something other than their text: YAML 1.1's
--- booleans and both versions' null, whatever their case.
local unsafe_keys <const>: {string: boolean} = {
  y = true, yes = true, n = true, no = true, on = true, off = true, ["true"] = true, ["false"] = true,
  null = true,
}

--- Returns true if `key` can be written bare as an identifier that YAML reads as its text.
function flow.bare(key: string): boolean
  return key:match("^[%a_$][%w_$]*$") ~= nil and unsafe_keys[key:lower()] ~= true
end

--- Escapes allowed in a double-quoted string. Both formats read them the same way (`\u` takes four hex digits).
local ESCAPES <const>: {string: boolean} = {
  ['"'] = true, ["\\"] = true, ["/"] = true, b = true, f = true, n = true, r = true, t = true, u = true,
}

--- Returns a list of `line N: why` messages for characters in `text` that not every YAML reader handles the same way
--- as JSON5:
---
--- - bytes that are not valid UTF-8;
--- - control characters other than tab or line endings, which YAML refuses (including C1's NEL, U+0085, which YAML
---   1.1 treats as a line end);
--- - a lone `\r`;
--- - U+2028 and U+2029, which JSON5 treats as line ends and YAML 1.2 does not;
--- - U+FEFF, U+FFFE and U+FFFF.
local function characters(text: string): mut {string}
  local found: mut {string} = {}
  if utf8.len(text) == nil then
    return { "the text is not UTF-8" }
  end
  local line = 1
  for at, code in utf8.codes(text) do
    if code == 0x0a then
      line = line + 1
    elseif code == 0x0d then
      if text:sub(at + 1, at + 1) ~= "\n" then
        found[#found + 1] = ("line %d: a \\r alone: end a line with \\n"):format(line)
      end
    elseif (code < 0x20 and code ~= 0x09) or (code >= 0x7f and code < 0xa0) or code == 0x2028 or
        code == 0x2029 or code == 0xfeff or code == 0xfffe or code == 0xffff then
      found[#found + 1] = ("line %d: the character U+%04X, which the two read differently"):format(line, code)
    end
  end
  return found
end

--- Returns a list of `line N: why` messages for anything in `text` that JSON5 and YAML would read differently, or not
--- at all. It enforces a subset narrower than what the two readers share, refusing anything it cannot guarantee:
---
--- - Anywhere, including strings and comments: only UTF-8 tabs, line endings (`\n` or `\r\n`), and printable
---   characters (`characters`).
--- - Outside strings and comments: only spaces, line endings, `{}[],:`, `#`, and bare words. A `#` must follow a
---   space or the start of a line, because YAML reads `#` right after a token as part of it. Each `:` must be on its
---   key's line and followed by a space. No `//` or `/*` comments and no single-quoted strings, which YAML lacks or
---   reads differently.
--- - A bare key must be accepted by [`flow.bare`] (an identifier YAML reads as its text). A bare value must be true,
---   false, null, or a decimal integer of at most 15 digits, which both readers parse as the same number.
--- - In a double-quoted string, only ESCAPES are allowed, with no `\u` escape of half a surrogate pair (YAML keeps it
---   as a lone half while JSON5 joins it to its pair; write the character itself instead).
--- - No duplicate keys in one object, which GitHub refuses.
local function scan(text: string, comments: mut {string}): {string}
  local found: mut {string} = characters(text)
  local line = 1
  local function say(why: string)
    table.insert(found, ("line %d: %s"):format(line, why))
  end
  --- For each open container, an object's keys seen, or false.
  local open: mut {mut {string: boolean} | boolean} = {}
  local function key(name: string)
    local keys = open[#open]
    if keys ~= nil and not (keys is boolean) then
      if keys[name] == true then say("the key " .. name .. " twice in one object") end
      keys[name] = true
    end
  end
  --- The line the last token ended on, which a `:` must share.
  local token_line = 0
  local i = 1
  local n = #text
  while i <= n do
    local c = text:sub(i, i)
    if c == "\r" then
      i = i + 1
    elseif c == "\n" then
      line = line + 1
      i = i + 1
    elseif c == " " then
      i = i + 1
    elseif c == "#" then
      local before = if i > 1 then text:sub(i - 1, i - 1) else "\n" end
      if before ~= " " and before ~= "\n" then
        say("a # right after a token: put a space before it")
      end
      local stop = text:find("\n", i, true) or (n + 1)
      table.insert(comments, (text:sub(i, stop - 1):gsub("[ \t\r]+$", "")))
      i = stop
    elseif c == '"' or c == "'" then
      if c == "'" then say("a single-quoted string: write it double-quoted") end
      local first = i
      i = i + 1
      while i <= n and text:sub(i, i) ~= c do
        local d = text:sub(i, i)
        if d == "\n" then
          line = line + 1
        elseif d == "\t" then
          say("a tab in a string, which cosmic.json refuses: write \\t")
        elseif d == "\\" then
          local e = text:sub(i + 1, i + 1)
          local hex = text:sub(i + 2, i + 5)
          if ESCAPES[e] ~= true or (e == "u" and not hex:match("^%x%x%x%x$")) then
            say("the escape \\" .. e .. ", which the two read differently: write \\uXXXX")
          elseif e == "u" and hex:upper():match("^D[89A-F]") ~= nil then
            say("the escape \\u" .. hex .. ", half a surrogate pair: write the character itself")
          end
          i = i + 1
        end
        i = i + 1
      end
      i = i + 1
      token_line = line
      if text:match("^ *:", i) then
        local name, _ = Json.decode(text:sub(first, i - 1), READ)
        if name == "<<" then say("the key <<, which YAML 1.1 reads as a merge") end
        if name is string then key(name) end
      end
    elseif c == "/" and text:sub(i + 1, i + 1):match("[/*]") ~= nil then
      local opening = text:sub(i, i + 1)
      say("a " .. opening .. " comment, which YAML does not have: write #")
      -- Skips past the comment so its contents are not read as tokens.
      if opening == "//" then
        i = text:find("\n", i, true) or (n + 1)
      else
        local _, close = text:find("*/", i + 2, true)
        i = if close then close + 1 else n + 1 end
      end
    elseif c == ":" then
      if not text:sub(i + 1, i + 1):match("^[ \r\n]") then say("a : with no space after it") end
      if token_line ~= line then say("a : on another line than its key") end
      i = i + 1
    elseif c == "{" or c == "[" then
      open[#open + 1] = if c == "{" then {} else false end
      i = i + 1
    elseif c == "}" or c == "]" then
      open[#open] = nil
      token_line = line
      i = i + 1
    elseif c == "," then
      i = i + 1
    elseif c:match("[%w_$+.%-]") then
      local word = assert(text:match("^[%w_$+.%-]+", i), "the character at i begins a word")
      i = i + #word
      token_line = line
      if text:match("^ *:", i) then
        if not flow.bare(word) then
          say("the bare key " .. word .. ", which YAML reads otherwise: quote it")
        else
          key(word)
        end
      elseif word ~= "true" and word ~= "false" and word ~= "null" and
          (word:match("^%-?[1-9]%d*$") and #word:gsub("^%-", "") <= 15) ~= true and word ~= "0" then
        say("the bare value " .. word .. ": quote it, or write a decimal integer of at most 15 digits")
      end
    else
      local code = String.byte_at(c, 1)
      say(("the character %s outside a string, which the two read differently"):format(
        if code < 0x80 then ("%q"):format(c) else ("\\x%02X"):format(code) end))
      i = i + 1
    end
  end
  return found
end

--- Returns what in `text` either reader would read differently from the other, or not at all, each as `line N: why`
--- (see `scan`).
function flow.problems(text: string): {string}
  return scan(text, {})
end

--- The characters the subset refuses raw in a string, which `quote`
--- escapes: DEL and C1's controls, U+2028, U+2029, U+FEFF, U+FFFE and
--- U+FFFF, as the UTF-8 byte sequences that write them.
local RAW_REFUSED <const> = {
  "\x7f", "\xc2[\x80-\x9f]", "\xe2\x80[\xa8\xa9]", "\xef\xbb\xbf", "\xef\xbf[\xbe\xbf]",
}

--- Returns `s` as the form writes it: encoded by `cosmic.json`, with each character the subset refuses raw escaped as
--- `\uXXXX`.
local function quote(s: string): string
  local out = (assert(Json.encode(s)))
  for _, pattern in ipairs(RAW_REFUSED) do
    out = out:gsub(pattern, function(char: string): string
      local code = assert(utf8.codepoint(char), "the pattern matches one encoded character")
      return ("\\u%04x"):format(code)
    end)
  end
  return out
end

--- Returns `key` as the form writes it.
local function key_text(key: string): string
  if flow.bare(key) then return key end
  return quote(key)
end

--- A parse failure is raised as its message after this prefix, which
--- `parse` catches and returns; any other error passes on.
local FAILURE <const> = "\0flow\0"

local function fail(line: integer, why: string): never
  error(FAILURE .. ("line %d: %s"):format(line, why), 0)
end

--- The parser's position in the text and its nesting depth.
local record Reader
  text: string
  mut at: integer
  mut line: integer
  mut depth: integer
end

--- Trivia between two tokens: the comments with their line numbers, blank lines ("" entries), and the total number of
--- line breaks.
local record Trivia
  entries: mut {string}
  lines: mut {integer}
  mut breaks: integer
end

--- Reads the spaces, line breaks and comments from the reader's place
--- to the next token.
local function trivia(r: Reader): Trivia
  local t: Trivia = { entries = {}, lines = {}, breaks = 0 }
  local run = 0
  local text = r.text
  while r.at <= #text do
    local c = text:sub(r.at, r.at)
    if c == " " or c == "\t" or c == "\r" then
      r.at = r.at + 1
    elseif c == "\n" then
      run = run + 1
      t.breaks = t.breaks + 1
      r.line = r.line + 1
      r.at = r.at + 1
    elseif c == "#" then
      if run >= 2 then
        t.entries[#t.entries + 1] = ""
        t.lines[#t.lines + 1] = r.line
      end
      local stop = text:find("\n", r.at, true) or (#text + 1)
      table.insert(t.entries, (text:sub(r.at, stop - 1):gsub("[ \t\r]+$", "")))
      t.lines[#t.lines + 1] = r.line
      r.at = stop
      run = 0
    else
      break
    end
  end
  if run >= 2 then
    t.entries[#t.entries + 1] = ""
    t.lines[#t.lines + 1] = r.line
  end
  return t
end

--- Returns `entries` with runs of blank lines collapsed to one, trimming leading blank lines if `trim_start` is true
--- and trailing blank lines if `trim_end` is true.
local function tidy(entries: {string}?, trim_start: boolean, trim_end: boolean): {string}
  local out: mut {string} = {}
  for _, entry in ipairs(entries or {}) do
    if entry ~= "" or (#out > 0 and out[#out] ~= "") or (#out == 0 and not trim_start) then
      out[#out + 1] = entry
    end
  end
  if trim_end then
    while #out > 0 and out[#out] == "" do out[#out] = nil end
  end
  return out
end

--- Splits `t` at a trailing comment on `line` (the line the previous token ended on). Returns that comment and the
--- remaining entries, or nil and all entries.
local function trailing(t: Trivia, line: integer): string?, mut {string}
  if #t.entries > 0 and t.entries[1] ~= "" and t.lines[1] == line then
    return t.entries[1], { table.unpack(t.entries, 2) }
  end
  return nil, t.entries
end

--- Holds the value reader, which calls [`parse_container`] and is called by it.
local record Values
end

--- Reads the string token at the reader's position and returns its text.
local function read_string(r: Reader): string
  local text = r.text
  local first = r.at
  if text:sub(first, first) ~= '"' then
    fail(r.line, "a single-quoted string: write it double-quoted")
  end
  local i = first + 1
  while i <= #text do
    local c = text:sub(i, i)
    if c == "\\" then
      i = i + 2
    elseif c == '"' then
      break
    else
      if c == "\n" then fail(r.line, "a line break in a string") end
      i = i + 1
    end
  end
  if i > #text then fail(r.line, "a string with no end") end
  r.at = i + 1
  local value, _ = Json.decode(text:sub(first, i), READ)
  if not value is string then
    error(FAILURE .. ("line %d: a string neither reader reads"):format(r.line), 0)
  end
  return value
end

local function read_word(r: Reader): string
  local word = r.text:match("^[%w_$+.%-]+", r.at)
  if word == nil then
    fail(r.line, ("the character %q where a value belongs"):format(r.text:sub(r.at, r.at)))
  end
  r.at = r.at + #word
  return word
end

local function parse_container(r: Reader): flow.Node
  local open = r.text:sub(r.at, r.at)
  local close = if open == "{" then "}" else "]" end
  r.depth = r.depth + 1
  if r.depth > MAX_DEPTH then
    fail(r.line, "containers nested deeper than " .. tostring(MAX_DEPTH))
  end
  local items: mut {flow.Item} = {}
  local node: flow.Node = { kind = if open == "{" then "object" else "array" end, items = items, tail = {} }
  local open_line = r.line
  r.at = r.at + 1
  local t = trivia(r)
  local pending: {string}
  node.comment, pending = trailing(t, open_line)
  while true do
    if r.at > #r.text then fail(r.line, "a " .. open .. " with no " .. close) end
    if r.text:sub(r.at, r.at) == close then
      node.tail = pending
      node.inline = r.line == open_line
      r.at = r.at + 1
      r.depth = r.depth - 1
      return node
    end
    local key: string? = nil
    if node.kind == "object" then
      local key_line = r.line
      if r.text:sub(r.at, r.at) == '"' or r.text:sub(r.at, r.at) == "'" then
        key = read_string(r)
      else
        key = read_word(r)
      end
      while r.text:sub(r.at, r.at) == " " do r.at = r.at + 1 end
      if r.text:sub(r.at, r.at) ~= ":" then
        fail(key_line, "a key with no : after it on its line")
      end
      r.at = r.at + 1
      for _, entry in ipairs(trivia(r).entries) do
        if entry ~= "" then fail(key_line, "a comment between a key and its value") end
      end
    end
    local value = Values.parse_value(r)
    local after = trivia(r)
    local value_line = r.line - after.breaks
    local comment, rest = trailing(after, value_line)
    if r.text:sub(r.at, r.at) == "," then
      local comma_line = r.line
      r.at = r.at + 1
      local more = trivia(r)
      local on_comma, beyond = trailing(more, comma_line)
      if on_comma ~= nil and (comment ~= nil or #rest > 0) then
        fail(comma_line, "a comment after a , on a line of its own: put it after the member")
      end
      if comment == nil and #rest == 0 then
        comment, rest = on_comma, beyond
      else
        for _, entry in ipairs(more.entries) do
          rest[#rest + 1] = entry
        end
      end
    elseif r.text:sub(r.at, r.at) ~= close then
      fail(r.line, "a member with no , after it")
    end
    items[#items + 1] = { key = key, value = value, before = pending, comment = comment }
    pending = rest
  end
end

function Values.parse_value(r: Reader): flow.Node
  local c = r.text:sub(r.at, r.at)
  if c == "{" or c == "[" then
    return parse_container(r)
  elseif c == '"' or c == "'" then
    return { kind = "scalar", text = quote(read_string(r)) }
  end
  return { kind = "scalar", text = read_word(r) }
end

--- Parses flow-style `text` and returns its tree, or nil and an error message if parsing fails. It does not hold
--- `text` to the subset. `format` does.
function flow.parse(text: string): flow.Doc?, string
  local r: Reader = { text = text, at = 1, line = 1, depth = 0 }
  local doc: mut {flow.Doc} = {}
  local ok, raised = pcall(function(): string
    local head = trivia(r)
    if r.at > #text then fail(r.line, "no value") end
    local root = Values.parse_value(r)
    local foot = trivia(r)
    if r.at <= #text then fail(r.line, "more after the value") end
    local comment, rest = trailing(foot, r.line - foot.breaks)
    doc[1] = { head = head.entries, root = root, comment = comment, foot = rest }
    return ""
  end)
  if not ok then
    if raised is string and String.starts_with(raised, FAILURE) then
      return nil, raised:sub(#FAILURE + 1)
    end
    error(raised, 0)
  end
  return doc[1], ""
end

--- Returns a container's members. Raises if `node` is a scalar.
local function members(node: flow.Node): mut {flow.Item}
  return (assert(node.items, "flow: a scalar has no members"))
end

local function inline_text(node: flow.Node): string
  if node.kind == "scalar" then return (assert(node.text, "flow: a scalar has its text")) end
  local parts: mut {string} = {}
  for _, item in ipairs(members(node)) do
    local value = inline_text(item.value)
    local key = item.key
    parts[#parts + 1] = if key ~= nil then key_text(key) .. ": " .. value else value end
  end
  local open, close = "[", "]"
  if node.kind == "object" then open, close = "{", "}" end
  return open .. table.concat(parts, ", ") .. close
end

--- Returns true if `node` is written on one line: a scalar, an empty container with no comments, or an inline
--- container with no comments whose items are all written on one line.
local function one_line(node: flow.Node): boolean
  if node.kind == "scalar" then return true end
  if node.comment ~= nil or #tidy(node.tail, true, true) > 0 then return false end
  local items = members(node)
  if #items == 0 then return true end
  if node.inline ~= true then return false end
  for _, item in ipairs(items) do
    if item.comment ~= nil or #tidy(item.before, true, true) > 0 or not one_line(item.value) then
      return false
    end
  end
  return true
end

local function comment_lines(out: mut {string}, entries: {string}, pad: string)
  for _, entry in ipairs(entries) do
    out[#out + 1] = if entry == "" then "" else pad .. entry end
  end
end

--- Continues the last line of `out` with `text`.
local function continue_last(out: mut {string}, text: string)
  local last = assert(table.remove(out))
  out[#out + 1] = last .. text
end

--- Appends `node`'s text to `out`, continuing its last line. `pad` is the line's indentation.
local function write(out: mut {string}, node: flow.Node, pad: string)
  if one_line(node) then
    continue_last(out, inline_text(node))
    return
  end
  local open, close = "[", "]"
  if node.kind == "object" then open, close = "{", "}" end
  local comment = node.comment
  continue_last(out, open .. (if comment ~= nil then " " .. comment else "" end))
  local inner = pad .. "  "
  local items = members(node)
  for index, item in ipairs(items) do
    comment_lines(out, tidy(item.before, index == 1, false), inner)
    local key = item.key
    table.insert(out, inner .. (if key ~= nil then key_text(key) .. ": " else "" end))
    write(out, item.value, inner)
    local item_comment = item.comment
    continue_last(out, "," .. (if item_comment ~= nil then " " .. item_comment else "" end))
  end
  comment_lines(out, tidy(node.tail, #items == 0, true), inner)
  out[#out + 1] = pad .. close
end

--- Returns `doc`'s text in the canonical form.
function flow.render(doc: flow.Doc): string
  local out: mut {string} = {}
  comment_lines(out, tidy(doc.head, true, false), "")
  out[#out + 1] = ""
  write(out, doc.root, "")
  local comment = doc.comment
  if comment ~= nil then continue_last(out, " " .. comment) end
  comment_lines(out, tidy(doc.foot, false, true), "")
  return table.concat(out, "\n") .. "\n"
end

--- Returns `text`'s value, with `null` kept, in a canonical encoding for comparison. Returns nil and an error message
--- if decoding or encoding fails.
local function value_of(text: string): string?, string
  local value, trouble = Json.decode(text, { json5 = true, hash_comments = true, null_value = Json.null })
  if value == nil then return nil, tostring(trouble) end
  local encoded, why = Json.encode_any(value)
  if encoded == nil then return nil, tostring(why) end
  return encoded, ""
end

--- Returns true if `a` and `b` hold the same strings, in any order.
local function same_multiset(a: {string}, b: {string}): boolean
  if #a ~= #b then return false end
  local left, right = { table.unpack(a) }, { table.unpack(b) }
  table.sort(left)
  table.sort(right)
  for i = 1, #left do
    if left[i] ~= right[i] then return false end
  end
  return true
end

--- Returns the comments in `text`, as `problems` finds them.
function flow.comments(text: string): {string}
  local found: mut {string} = {}
  scan(text, found)
  return found
end

--- Returns `text` in the canonical form. Returns nil and an error message if `text` is outside the subset, or if
--- formatting it would leave the subset, change its value, lose a comment, or change again on a second pass.
function flow.format(text: string): string?, string
  local before_comments: mut {string} = {}
  local found = scan(text, before_comments)
  if #found > 0 then return nil, found[1] end
  local doc, trouble = flow.parse(text)
  if doc == nil then return nil, trouble end
  local out = flow.render(doc)
  local after_comments: mut {string} = {}
  found = scan(out, after_comments)
  if #found > 0 then return nil, "laid out, it would leave the subset: " .. found[1] end
  local before, before_trouble = value_of(text)
  if before == nil then return nil, "the text does not read as JSON5: " .. before_trouble end
  local after, _ = value_of(out)
  if after ~= before then return nil, "laid out, it would read as another value" end
  if not same_multiset(before_comments, after_comments) then
    return nil, "laid out, it would lose or change a comment"
  end
  local again, _ = flow.parse(out)
  if again == nil or flow.render(again) ~= out then
    return nil, "laid out, a second pass would change it again"
  end
  return out, ""
end

--- Returns true if `text` is in flow style: its first line that is neither blank nor a comment opens with `{` or `[`.
function flow.is_flow(text: string): boolean
  for row in text:gmatch("[^\n]*") do
    if row:match("%S") ~= nil and row:match("^%s*#") == nil then
      return row:match("^%s*[{[]") ~= nil
    end
  end
  return false
end

return flow
