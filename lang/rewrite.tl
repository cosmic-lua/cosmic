--- Puts the checker's errors right where each has one rewrite that keeps what the program means ([`Codes.Rewrite`]):
--- `n` in `"n=" .. n` becomes `tostring(n)`, and a `boolean?` condition `x` becomes `x == true`. `cosmic fix` writes
--- them into a file, and cosmic agent's run into a refused snippet before it runs it, telling the model what it changed.
local Codes = require("lang.check_codes")

local record Rewrite
  --- A rewrite at a place of a text: the error's code and where it is, and what to write before and after the place.
  record Edit
    code: string
    y: integer
    x: integer
    --- The byte the place begins at, from 1, and how many bytes it spans.
    offset: integer
    length: integer
    before: string
    after: string
    --- What replaces the text of the place, between `before` and `after`; nil where the text of the place stays.
    text?: string
  end

  --- A rewrite made: where, under which code, and the text of the place before and after it.
  record Made
    code: string
    y: integer
    x: integer
    was: string
    now: string
  end

  --- A piece of a text put in place of `length` bytes from the byte `offset` (from 1); a length of 0 puts it before that
  --- byte.
  record Splice
    offset: integer
    length: integer
    text: string
  end

  --- A text with edits made to it, and what each made, in the order of the text.
  record Applied
    text: string
    made: {Made}
  end

  --- What [`Rewrite.fixed`] made of a text: the text left once its rewrites are made, what each made, and what the
  --- check made of the text left.
  record Fixed<R>
    text: string
    made: {Made}
    checked: R
  end
end

--- The edit that makes the rewrite `r` of an error `code` at the place `y`, `x`, `offset`, `length`: at the place the
--- rewrite names where it names one.
function Rewrite.edit(code: string, y: integer, x: integer, offset: integer, length: integer, r: Codes.Rewrite): Rewrite.Edit
  local place = r.place
  if place ~= nil then
    y, x, offset, length = place.y, place.x, place.offset, place.length
  end
  return { code = code, y = y, x = x, offset = offset, length = length, before = r.before, after = r.after, text = r.text }
end

--- `text` with each of `splices` made, which come in the order of the text and do not overlap; two at one offset are
--- written in the order they come.
function Rewrite.splice(text: string, splices: {Rewrite.Splice}): string
  local parts: mut {string} = {}
  local at = 1
  for _, s in ipairs(splices) do
    parts[#parts + 1] = text:sub(at, s.offset - 1)
    parts[#parts + 1] = s.text
    at = s.offset + s.length
  end
  parts[#parts + 1] = text:sub(at)
  return table.concat(parts)
end

--- Whether `e` writes one pair of parentheses around its place and nothing else.
local function parenthesizes(e: Rewrite.Edit): boolean
  return e.before == "(" and e.after == ")" and e.text == nil
end

--- Whether `e` puts a text in and takes nothing out.
local function inserts(e: Rewrite.Edit): boolean
  return e.length == 0 and e.text ~= nil and e.before == "" and e.after == ""
end

--- `text` with `edits` made to it. Of two edits whose places overlap, the first made is kept and the other left: the
--- text it was about is gone. But parentheses change nothing of what they stand around, so those inside the place of
--- an edit that keeps its text are made with it, however deep they nest. The same edit twice (two stages that tell one
--- error) is made once. Different texts put in at one place are all made, in the order of their bytes; of those that end
--- with an empty line, as a `require` before the first statement does, the last alone keeps it.
function Rewrite.apply(text: string, edits: {Rewrite.Edit}): Rewrite.Applied
  local sorted: mut {Rewrite.Edit} = {}
  for _, e in ipairs(edits) do
    sorted[#sorted + 1] = e
  end
  table.sort(sorted, function(a: Rewrite.Edit, b: Rewrite.Edit): boolean
    if a.offset ~= b.offset then return a.offset < b.offset end
    if a.length ~= b.length then return a.length > b.length end
    return (a.text or "") < (b.text or "")
  end)
  local made: mut {Rewrite.Made} = {}
  local splices: mut {Rewrite.Splice} = {}
  -- The edits made whose `after` is not written yet, the outermost first.
  local open: mut {Rewrite.Edit} = {}
  -- The first byte no edit made has taken.
  local free = 1
  -- Writes the `after` of each open edit whose place ends at or before the byte `at`.
  local function close(at: integer)
    while true do
      local last = open[#open]
      if last == nil or last.offset + math.max(last.length, 1) > at then return end
      splices[#splices + 1] = { offset = last.offset + last.length, length = 0, text = last.after }
      open[#open] = nil
    end
  end
  for _, e in ipairs(sorted) do
    close(e.offset)
    local stop = e.offset + e.length
    local around = open[#open]
    local put = splices[#splices]
    if put ~= nil and around ~= nil and inserts(e) and inserts(around) and around.offset == e.offset then
      local text_put = e.text or ""
      if text_put ~= around.text then
        made[#made + 1] = { code = e.code, y = e.y, x = e.x, was = "", now = text_put }
        if put.text:sub(-2) == "\n\n" and text_put:sub(-2) == "\n\n" then
          splices[#splices] = nil
          splices[#splices + 1] = { offset = put.offset, length = 0, text = put.text:sub(1, -2) }
        end
        splices[#splices + 1] = { offset = e.offset, length = 0, text = text_put }
        open[#open] = nil
        open[#open + 1] = e
      end
      continue
    end
    local fits: boolean
    if around == nil then
      fits = e.offset >= free and stop <= #text + 1
    else
      fits = parenthesizes(e) and around.text == nil and e.length < around.length and stop <= around.offset + around.length
    end
    if fits then
      local was = text:sub(e.offset, stop - 1)
      made[#made + 1] = { code = e.code, y = e.y, x = e.x, was = was, now = e.before .. (e.text or was) .. e.after }
      local replaced = e.text
      splices[#splices + 1] = if replaced == nil then
        { offset = e.offset, length = 0, text = e.before }
        else
        { offset = e.offset, length = e.length, text = e.before .. replaced }
        end
      open[#open + 1] = e
      free = math.max(free, e.offset + math.max(e.length, 1))
    end
  end
  close(#text + 2)
  return { text = Rewrite.splice(text, splices), made = made }
end

--- `text` with the rewrites its checks find made, round after round, and what `check` made of the text that is left:
--- a checker tells one error of an expression at a time (the right operand of `a > b` once the left is put right), so
--- the text each round makes is checked again, until `edits_of` finds no rewrite in what `check` made of it or `most`
--- rounds are made. `check` runs once for each text, the first `text` itself, so `checked` is of the text left,
--- whatever round it ended on. What each round made is in the order of the rounds. `cosmic fix` writes a file so, and
--- the agent's worker checks a snippet so before it runs it.
function Rewrite.fixed<R>(text: string, check: function(text: string): R, edits_of: function(result: R): {Rewrite.Edit},
                          most: integer): Rewrite.Fixed<R>
  local made: mut {Rewrite.Made} = {}
  local now = text
  local result = check(now)
  for _ = 1, most do
    local edits = edits_of(result)
    if #edits == 0 then return { text = now, made = made, checked = result } end
    local applied = Rewrite.apply(now, edits)
    if applied.text == now then return { text = now, made = made, checked = result } end
    for _, m in ipairs(applied.made) do
      made[#made + 1] = m
    end
    now = applied.text
    result = check(now)
  end
  return { text = now, made = made, checked = result }
end

--- What `made` changed in the file `file`, a line for each: `file:y:x: code: `was` -> `now``, or `` `now` written `` where it
--- replaces nothing, with a space for each line break.
function Rewrite.told(file: string, made: {Rewrite.Made}): {string}
  local out: mut {string} = {}
  for _, m in ipairs(made) do
    local was, now = m.was:gsub("\n%s*", " "), m.now:gsub("\n%s*", " ")
    out[#out + 1] = file .. ":" .. tostring(m.y) .. ":" .. tostring(m.x) .. ": " .. m.code .. ": " ..
      (if was == "" then "`" .. now:match("^%s*(.-)%s*$")! .. "` written" else "`" .. was .. "` -> `" .. now .. "`" end)
  end
  return out
end

return Rewrite
