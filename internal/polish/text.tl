--- Finds the prose of a file and puts new wording in its place, for `cmd/polish`. The prose is Markdown text, the
--- comments of Teal source and the strings of Teal source that hold a sentence. Code, tables, headings and link
--- definitions are never part of it.
--- @tree

local Lexer = require("lang.lexer")
local String = require("cosmic.string")

local record Text
  --- What a piece of prose is: Markdown text, a string that a program shows, or a comment.
  enum Kind
    "doc"
    "message"
    "comment"
  end

  --- One piece of prose.
  record Unit
    kind: Kind
    --- The offsets of its first and last byte in the source, from 1.
    first: integer
    last: integer
    --- Its line, from 1.
    line: integer
    --- What stands at the start of each of its lines and is not in `text`: the indent and dashes of a comment.
    lead: string
    --- The words, as written: line breaks stay, and so do the escapes of a string.
    text: string
    --- The source near it, which helps a writer understand it.
    near: string
  end

  --- The prose of `source`, in order. `path` says how to read it: `.md` as Markdown, `.tl` as Teal, and any other as
  --- a file with none.
  units: function(path: string, source: string): {Unit}
  --- Why `new` may not replace the text of `unit`, or nil where it may. It must keep the code spans, links and
  --- numbers and add none, and keep the format directives in their order.
  refusal: function(unit: Unit, new: string): string?
  --- `new` as the source holds it: broken into lines, each with the unit's lead.
  laid: function(unit: Unit, new: string): string
  --- One replacement: the text of a unit of `path`, near `line`, and the text that takes its place.
  record Edit
    path: string
    line: integer
    kind: string
    old: string
    new: string
  end
  --- What [`Text.applied`] returns.
  record Applied
    --- The source with the edits in it.
    text: string
    --- Why each edit that is not in it was left out.
    left: {string}
  end
  --- `source`, the text of `path`, with `edits` in it.
  applied: function(path: string, source: string, edits: {Edit}): Applied
  --- How many words `text` has.
  words: function(text: string): integer
end

--- The widest line of Markdown, and of a comment.
local DOC_WIDTH <const> = 72
local COMMENT_WIDTH <const> = 118

--- The fewest words of a string that is read as a sentence.
local LEAST_WORDS <const> = 3

--- How many lines near a comment or a string are shown with it.
local NEAR_AFTER <const> = 10
local NEAR_AROUND <const> = 4

function Text.words(text: string): integer
  local _, count = text:gsub("%a[%w'-]*", "")
  return count
end

--- A run of prose lines.
local record Run
  first: integer
  last: integer
end

--- What the lines that are no prose match: a heading, a table's row, a quote, a definition, HTML, a tag, a marker of
--- a held finding, a line with no letter or digit (a rule, a table's rule, a banner), and one that ends in a hard break.
local APART <const> = { "^#", "^%s*|", "^%s*>", "^%[[^%]]+%]:", "^%s*<", "^@%l", "^checked: ", "^scoped: ",
  "^declared: ", "^untyped: ", "^%s*%p[%s%p]*$", "  $", "\\$" }

local function is_apart(line: string): boolean
  for _, pattern in ipairs(APART) do
    if line:find(pattern) ~= nil then return true end
  end
  return false
end

--- The mark of the list item that `line` starts, its indent and the spaces after it included; nil for any other line.
local function item_of(line: string): string?
  return line:match("^%s*[-*+]%s+%f[%S]") or line:match("^%s*%d+[.)]%s+%f[%S]")
end

--- The most words of a run that goes on after a blank line. An edit is kept or left as a whole, so a run is not long.
local MOST_WORDS <const> = 200

--- The runs of prose in `lines`: what headings, fences, tables, tags, definitions and code leave.
local function runs_of(lines: {string}): {Run}
  local runs: mut {Run} = {}
  local first, last, words = 0, 0, 0
  local function close()
    words = 0
    if first > 0 then runs[#runs + 1] = { first = first, last = last } end
    first = 0
  end
  local fence: string? = nil
  -- The column where the text of the list item starts; a line 4 past it is code, and so is one 4 deep that a blank
  -- line parts from an item of the first level.
  local item = 0
  local blank, code = false, false
  for i, line in ipairs(lines) do
    local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if fence ~= nil then
      if mark ~= nil and #mark >= #fence and mark:sub(1, 1) == fence:sub(1, 1) then fence = nil end
    elseif mark ~= nil then
      close()
      fence = mark
    elseif line:find("%S") == nil then
      -- A blank line joins two paragraphs of one run, and ends no run by itself.
    else
      local indent = #(line:match("^%s*") or "")
      local found_item = item_of(line)
      if indent == 0 then item = 0 end
      if indent < 4 then
        code = false
      elseif blank and item < 4 and found_item == nil then
        code = true
      end
      if is_apart(line) or indent >= item + 4 or code then
        close()
      else
        if words > MOST_WORDS and indent == 0 and last < i - 1 then close() end
        if first == 0 then first = i end
        words = words + Text.words(line)
        last = i
        if found_item ~= nil then item = #found_item end
      end
    end
    blank = line:find("%S") == nil
  end
  close()
  return runs
end

--- The offset of the first byte of each line of `source`, and its lines.
local function lines_of(source: string): {integer}, {string}
  local starts: mut {integer} = {}
  local lines: mut {string} = {}
  local at = 1
  for _, line in ipairs(String.split(source, "\n")) do
    starts[#starts + 1] = at
    lines[#lines + 1] = line
    at = at + #line + 1
  end
  return starts, lines
end

local function between(lines: {string}, first: integer, last: integer): string
  return table.concat(lines, "\n", math.max(first, 1), math.min(last, #lines))
end

local function markdown_units(source: string): {Text.Unit}
  local starts, lines = lines_of(source)
  -- Front matter is no prose: its lines are read as blank.
  local shown: mut {string} = { table.unpack(lines) }
  local front = 0
  for i = 2, if lines[1] == "---" then #lines else 0 end do
    if lines[i] == "---" then
      front = i
      break
    end
  end
  for i = 1, front do
    if shown[i] ~= nil then shown[i] = "" end
  end
  local runs = runs_of(shown)
  local units: mut {Text.Unit} = {}
  for i, run in ipairs(runs) do
    local next_run = runs[i + 1]
    local text = between(lines, run.first, run.last)
    local first = assert(starts[run.first])
    units[#units + 1] = { kind = "doc", first = first, last = first + #text - 1, line = run.first, lead = "",
      text = text, near = between(lines, run.last + 1, if next_run ~= nil then next_run.first - 1 else run.last end) }
  end
  return units
end

--- A comment alone on its line.
local record Own
  line: integer
  lead: string
  text: string
end

--- The units of a block: comments on lines that follow each other and start alike.
local function block_units(block: {Own}, starts: {integer}, lines: {string}, units: mut {Text.Unit})
  local texts: mut {string} = {}
  for _, own in ipairs(block) do
    texts[#texts + 1] = own.text
  end
  local head = assert(block[1])
  for _, run in ipairs(runs_of(texts)) do
    local text = between(texts, run.first, run.last)
    local top, bottom = head.line + run.first - 1, head.line + run.last - 1
    if Text.words(text) >= LEAST_WORDS then
      local unit: Text.Unit = { kind = "comment", first = assert(starts[top]),
        last = assert(starts[bottom]) + #assert(lines[bottom]) - 1, line = top, lead = head.lead, text = text,
        near = between(lines, bottom + 1, bottom + NEAR_AFTER) }
      units[#units + 1] = unit
    end
  end
end

--- Whether the string of source text `text` may hold a sentence: SQL, a pattern and a path do not.
local function is_sentence(text: string): boolean
  return Text.words(text) >= LEAST_WORDS and text:find("%a%a+ %a+") ~= nil and
    text:find("^%s*%u%u+ ") == nil and text:find("\n", 1, true) == nil
end

local function teal_units(path: string, source: string): {Text.Unit}
  local starts, lines = lines_of(source)
  local tokens = Lexer.lex(source, path).tokens
  local units: mut {Text.Unit} = {}
  local block: mut {Own} = {}
  local function close()
    if #block > 0 then block_units(block, starts, lines, units) end
    block = {}
  end
  for i = 1, Lexer.count(tokens) do
    for _, comment in ipairs(tokens.comments[i] or {}) do
      local indent = assert(lines[comment.y]):sub(1, comment.x - 1)
      if indent:find("%S") == nil then
        local dashes, text = comment.text:match("^(%-%-%-?) ?(.*)$")
        local lead = indent .. assert(dashes, "a comment starts with dashes")
        local before = block[#block]
        if before ~= nil and (before.line ~= comment.y - 1 or before.lead ~= lead) then close() end
        block[#block + 1] = { line = comment.y, lead = lead, text = text or "" }
      end
    end
    close()
    if Lexer.kind(tokens, i) == "string" and not Lexer.long(tokens, i) then
      local whole = Lexer.text(tokens, i)
      local text = whole:sub(2, -2)
      if is_sentence(text) then
        local first, y = Lexer.offset(tokens, i) + 1, Lexer.y(tokens, i)
        local unit: Text.Unit = { kind = "message", first = first, last = first + #text - 1, line = y,
          lead = whole:sub(1, 1), text = text, near = between(lines, y - NEAR_AROUND, y + NEAR_AROUND) }
        units[#units + 1] = unit
      end
    end
  end
  return units
end

function Text.units(path: string, source: string): {Text.Unit}
  -- Laying out would lose the carriage returns.
  if source:find("\r", 1, true) ~= nil then return {} end
  if String.ends_with(path, ".md") then return markdown_units(source) end
  if String.ends_with(path, ".tl") then return teal_units(path, source) end
  return {}
end

--- What `patterns` find in `text`, each thing once, with its spaces made single.
local function found(text: string, patterns: {string}): {string}
  local seen: mut {string: boolean} = {}
  local list: mut {string} = {}
  for _, pattern in ipairs(patterns) do
    for item in text:gmatch(pattern) do
      local one = item:gsub("%s+", " ")
      if seen[one] == nil then
        seen[one] = true
        list[#list + 1] = one
      end
    end
  end
  return list
end

--- The offset of the last byte of the code span that starts at `at` of `text`: a span ends at a run of as many
--- backticks. Nil where none starts there or it does not end.
local function span_end(text: string, at: integer): integer?
  local ticks = text:match("^`+", at)
  if ticks == nil then return nil end
  local from = at + #ticks
  while true do
    local first, last = text:find("`+", from)
    if first == nil or last == nil then return nil end
    if last - first + 1 == #ticks then return last end
    from = last + 1
  end
end

--- The code spans of `text`, each once, with a line break in one made a space.
local function spans(text: string): {string}
  local seen: mut {string: boolean} = {}
  local list: mut {string} = {}
  local at = text:find("`", 1, true)
  while at ~= nil do
    local stop = span_end(text, at)
    if stop ~= nil then
      local span = text:sub(at, stop):gsub("%s*\n%s*", " ")
      if seen[span] == nil then
        seen[span] = true
        list[#list + 1] = span
      end
    end
    at = text:find("`", (stop or (at + #(text:match("^`+", at) or "") - 1)) + 1, true)
  end
  return list
end

--- The first of `items` that `held` lacks.
local function absent(items: {string}, held: {string}): string?
  local set: mut {string: boolean} = {}
  for _, item in ipairs(held) do
    set[item] = true
  end
  for _, item in ipairs(items) do
    if set[item] == nil then return item end
  end
  return nil
end

--- How many more of the first of `pair` than of the second `text` has.
local function surplus(text: string, pair: {string}): integer
  local _, opened = text:gsub(pair[1] or "", "")
  local _, closed = text:gsub(pair[2] or "", "")
  return opened - closed
end

--- What a string holds that a program reads: its escapes and the directives of `string.format`, in order.
local function directives(text: string): string
  local out: mut {string} = {}
  for one, rest in text:gmatch("([%%\\])([-+#0]*%d*%.?%d*.)") do
    out[#out + 1] = one .. rest
  end
  return table.concat(out, " ")
end

--- What the new text must keep and may not add beside code spans, by name.
local KEPT <const>: {{name: string, patterns: {string}}} = {
  { name = "links", patterns = { "%]%(([^)]+)%)", "%[[^%]]+%]%[[^%]]*%]", "%[[^%]]+%]", "https?://[%w%./_%-#?=&]*[%w/]" } },
  { name = "numbers", patterns = { "%f[%w]%d[%d.,:]*%d%f[%D]", "%f[%w]%d%f[%D]", "%a+%d+" } },
  -- A change that moves the pin finds its TODOs by these words.
  { name = "fixed words", patterns = { "TODO:", "once internal/ci/cosmic%-driver%.pin names" } },
}

function Text.refusal(unit: Text.Unit, new: string): string?
  if new:find("%S") == nil then return "it is empty" end
  local old_spans, new_spans = spans(unit.text), spans(new)
  local lost_span = absent(old_spans, new_spans)
  if lost_span ~= nil then return "it loses one of its code spans: " .. lost_span end
  local near = unit.text .. "\n" .. unit.near
  for _, span in ipairs(new_spans) do
    -- A name that the old text, or the source beside it, has without backticks may gain them.
    if absent({ span }, old_spans) ~= nil and not near:find(span:gsub("^`+", ""):gsub("`+$", ""), 1, true) then
      return "it adds to its code spans: " .. span
    end
  end
  for _, kept in ipairs(KEPT) do
    local before, after = found(unit.text, kept.patterns), found(new, kept.patterns)
    local lost = absent(before, after)
    if lost ~= nil then return "it loses one of its " .. kept.name .. ": " .. lost end
    local added = absent(after, before)
    if added ~= nil then return "it adds to its " .. kept.name .. ": " .. added end
  end
  if unit.kind == "message" then
    if new:find("\n", 1, true) ~= nil then return "it has a line break" end
    local bare = new:gsub("\\.", "")
    if bare:find(unit.lead, 1, true) ~= nil or bare:find("\\", 1, true) ~= nil then
      return "it has a bare quote or backslash"
    end
    if new:match("^%s*") ~= unit.text:match("^%s*") or new:match("%s*$") ~= unit.text:match("%s*$") then
      return "its spaces at an end change"
    end
    -- The rest of a pair may be in the next part of the message.
    for _, pair in ipairs({ { "%(", "%)" }, { "%[", "%]" }, { "{", "}" } }) do
      if surplus(new, pair) ~= surplus(unit.text, pair) then return "its brackets change" end
    end
    if directives(new) ~= directives(unit.text) then return "its directives or escapes change" end
  end
  if new:find("—", 1, true) ~= nil and unit.text:find("—", 1, true) == nil then
    return "it adds a long dash"
  end
  return nil
end

--- The words of `text`, a code span part of one word however many spaces it holds.
local function pieces(text: string): {string}
  local out: mut {string} = {}
  local held = ""
  local at = 1
  while at <= #text do
    local stop = span_end(text, at) or at
    local part = text:sub(at, stop)
    if part:find("^%s$") ~= nil then
      if held ~= "" then out[#out + 1] = held end
      held = ""
    else
      held = held .. part
    end
    at = stop + 1
  end
  if held ~= "" then out[#out + 1] = held end
  return out
end

--- Whether a line that starts with `word` would be read as a list item, a heading, a quote or a tag.
local function starts_block(word: string): boolean
  return word:find("^[-+*]$") ~= nil or word:find("^%d+[.)]$") ~= nil or word:find("^[#>|@<=~]") ~= nil
end

--- `text` broken again at `width`: each paragraph and each list item by itself.
local function wrapped(text: string, width: integer): string
  local out: mut {string} = {}
  local words: mut {string} = {}
  local head, hang = "", ""
  local function close()
    if #words == 0 then return end
    local line = head
    local empty = true
    for _, word in ipairs(pieces(table.concat(words, " "))) do
      if not empty and #line + 1 + #word > width and not starts_block(word) then
        out[#out + 1] = line
        line = hang
        empty = true
      end
      line = if empty then line .. word else line .. " " .. word end
      empty = false
    end
    out[#out + 1] = line
    words = {}
  end
  for line in String.lines(text) do
    local mark = item_of(line)
    -- A line of a paragraph may start with a number and a period, but after a colon it starts a list.
    if mark ~= nil and #words > 0 and head:find("%S") == nil and mark:find("%d") ~= nil and
        (words[#words] or ""):find(":$") == nil then
      mark = nil
    end
    if mark ~= nil then
      close()
      head = mark
      hang = string.rep(" ", #mark)
      words[1] = String.trim(line:sub(#mark + 1))
    elseif line:find("%S") == nil then
      close()
      out[#out + 1] = ""
    else
      if #words == 0 then
        head = line:match("^%s*") or ""
        hang = head
      end
      local trimmed = String.trim(line)
      words[#words + 1] = trimmed
    end
  end
  close()
  return table.concat(out, "\n")
end

function Text.laid(unit: Text.Unit, new: string): string
  if unit.kind == "message" then return new end
  local text = new:gsub("%s+$", "")
  if unit.kind == "doc" then return wrapped(text, DOC_WIDTH) end
  local out: mut {string} = {}
  for line in String.lines(wrapped(text, COMMENT_WIDTH - #unit.lead - 1)) do
    out[#out + 1] = if line == "" then unit.lead else unit.lead .. " " .. line end
  end
  return table.concat(out, "\n")
end

function Text.applied(path: string, source: string, edits: {Text.Edit}): Text.Applied
  local units = Text.units(path, source)
  local new_at: mut {integer: string} = {}
  local left: mut {string} = {}
  for _, edit in ipairs(edits) do
    -- The nearest with the same words: a line above it may have come or gone since.
    local best: integer? = nil
    local far = math.maxinteger
    for i, unit in ipairs(units) do
      local distance = math.abs(unit.line - edit.line)
      if unit.text == edit.old and unit.kind == edit.kind and new_at[i] == nil and distance < far then
        best, far = i, distance
      end
    end
    local unit = if best ~= nil then units[best] else nil end
    local why = if unit ~= nil then Text.refusal(unit, edit.new) else "its old text is not there" end
    if best ~= nil and why == nil then
      new_at[best] = edit.new
    else
      left[#left + 1] = ("%s:%d: left as it is: %s"):format(path, edit.line, tostring(why))
    end
  end
  local out: mut {string} = {}
  local at = 1
  for i, unit in ipairs(units) do
    local new = new_at[i]
    if new ~= nil then
      out[#out + 1] = source:sub(at, unit.first - 1)
      local laid = Text.laid(unit, new)
      out[#out + 1] = laid
      at = unit.last + 1
    end
  end
  out[#out + 1] = source:sub(at)
  return { text = table.concat(out), left = left }
end

return Text
