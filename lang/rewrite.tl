--- Fixes checker errors when each has one rewrite that keeps what the program means ([`Codes.Rewrite`]). For example,
--- `n` in `"n=" .. n` becomes `tostring(n)`, and a `boolean?` condition `x` becomes `x == true`. `cosmic fix` writes
--- the rewrites into a file. Cosmic agent's run writes them into a refused snippet before running it, and tells the
--- model what changed.
local Codes = require("lang.check_codes")

local record Rewrite
  --- A rewrite at a location in text: the error code, its location, and what to write before and after it.
  record Edit
    code: string
    y: integer
    x: integer
    --- The byte the place begins at, from 1, and how many bytes it spans.
    offset: integer
    length: integer
    before: string
    after: string
    --- Replacement text placed between `before` and `after`, or nil if the original text stays.
    text?: string
  end

  --- An applied rewrite: its location, error code, and the text before and after.
  record Made
    code: string
    y: integer
    x: integer
    was: string
    now: string
  end

  --- Text that replaces `length` bytes starting at 1-based byte `offset`. A `length` of 0 inserts the text before
  --- that byte.
  record Splice
    offset: integer
    length: integer
    text: string
  end

  --- Text with edits applied, and the list of rewrites made in order of appearance.
  record Applied
    text: string
    made: {Made}
  end

  --- The result of [`Rewrite.fixed`]: the final text after rewrites, the rewrites applied, and the check result for
  --- the final text.
  record Fixed<R>
    text: string
    made: {Made}
    checked: R
  end
end

--- Returns an edit for rewrite `r` of error `code` at `y`, `x`, `offset`, `length`. If `r` specifies its own `place`,
--- uses that location instead.
function Rewrite.edit(code: string, y: integer, x: integer, offset: integer, length: integer, r: Codes.Rewrite): Rewrite.Edit
  local place = r.place
  if place ~= nil then
    y, x, offset, length = place.y, place.x, place.offset, place.length
  end
  return { code = code, y = y, x = x, offset = offset, length = length, before = r.before, after = r.after, text = r.text }
end

--- Applies `splices` to `text` and returns the result. `splices` must be in ascending order and must not overlap. Two
--- splices at the same offset are written in their given order.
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

--- Returns true if `e` wraps its span in one pair of parentheses and changes nothing else.
local function parenthesizes(e: Rewrite.Edit): boolean
  return e.before == "(" and e.after == ")" and e.text == nil
end

--- Returns true if `e` inserts text without removing anything.
local function inserts(e: Rewrite.Edit): boolean
  return e.length == 0 and e.text ~= nil and e.before == "" and e.after == ""
end

--- Applies `edits` to `text` and returns the result. When two edits overlap, the first applied edit is kept and the
--- other is skipped because its target text is gone. Parentheses do not change the text they surround, so
--- parenthesizing edits inside an edit that keeps its text are applied with it, regardless of nesting depth.
--- Duplicate edits (two stages reporting the same error) are applied once. Different insertions at the same offset
--- are all applied in byte order. Among insertions that end with a blank line (such as a `require` before the first
--- statement), only the last keeps the blank line.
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

--- Checks `text` with `check` and applies edits from `edits_of` in rounds, returning the final text, all applied
--- rewrites, and the final check result. A checker reports one error per expression at a time (such as the right
--- operand of `a > b` after the left is fixed), so each round's output is checked again. Rounds stop when `edits_of`
--- returns no edits or after `most` rounds. `check` runs once per version, starting with `text`, so `checked` matches
--- the returned text regardless of when the loop stops. Rewrites are listed in round order. `cosmic fix` uses this to
--- write a file, and the agent's worker uses it to check a snippet before running it.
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

--- Returns one formatted line per rewrite in `made` for `file`: `file:y:x: code: `was` -> `now``, or `` `now` written
--- `` if it replaces nothing. Each line break is replaced by a space.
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
