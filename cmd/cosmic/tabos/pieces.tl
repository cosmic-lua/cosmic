--- The pieces of a text that `−` and `+` beside a selection go through, from a word to all of it. What a piece is, is a pattern
--- with a name ([`Open.Size`]): those here, and those of the person's `open.tl`, which come before them.

local Open = require("cosmic.open")
local Regex = require("cosmic.regex")

local record Pieces
  --- A part of the text: its first and last byte.
  record Piece
    name: string
    start: integer
    stop: integer
  end

  --- What a selection is, and what the two buttons would make of it.
  record Around
    --- the name of its size, or how many lines it has
    name: string
    less?: Piece
    more?: Piece
  end
end

--- The sizes that the desktop has. Their order does not matter: the length of a piece says what is larger.
local OWN <const>: {Open.Size} = {
  { name = "Word", match = [[(?u)\w+(?:['’]\w+)*]] },
  { name = "Name", match = [[(?u)[\w~./-]*[\w)][./:][\w./-]*\w(?::\d+){0,2}]] },
  { name = "Text", match = [["[^"\n]*"]] },
  { name = "Text", match = [[`[^`\n]*`]] },
  -- A line of the prompt.
  { name = "Command", match = [[(?m)^~[^\n]*? [$✦] ([^\n]+)$]] },
  { name = "Sentence", match = [[([^\s][^\n]*?[.?!]["')”’]*)(?:\s|\z)]], prose = true },
  { name = "Line", match = [[[^\n]+]] },
  { name = "Block", match = [[[^\n]*\S[^\n]*(?:\n[^\n]*\S[^\n]*)*]] },
}

--- The sizes `yours`, and those of the desktop that none of them has the name of.
local function all_of(yours: {Open.Size}, prose: boolean): {Open.Size}
  local named: mut {string: boolean} = {}
  local out: mut {Open.Size} = {}
  for _, size in ipairs(yours) do
    named[size.name] = true
    if size.match ~= "" and (prose or size.prose ~= true) then out[#out + 1] = size end
  end
  for _, size in ipairs(OWN) do
    if named[size.name] ~= true and (prose or size.prose ~= true) then out[#out + 1] = size end
  end
  return out
end

--- `piece` without white space at its ends, but for that at the start of a line, or nil where there is nothing else in it.
local function trimmed(text: string, piece: Pieces.Piece): Pieces.Piece?
  local start, stop = piece.start, piece.stop
  while stop >= start and text:find("^%s", stop) ~= nil do stop = stop - 1 end
  local first = text:find("%S", start)
  if first == nil or first > stop then return nil end
  -- Whole lines that are empty go, and the spaces before the first word of a line stay.
  local line = start
  for at in text:sub(start, first - 1):gmatch("()\n") do
    line = start + at
  end
  if line == 1 or text:sub(line - 1, line - 1) == "\n" then start = line else start = first end
  return { name = piece.name, start = start, stop = stop }
end

--- The piece of `size` at the place before byte `at`, or nil.
local function piece_at(text: string, size: Open.Size, at: integer): Pieces.Piece?
  local pattern = Regex.compile(size.match)
  if pattern == nil then return nil end
  -- A piece that ends at the place is taken only where none begins there.
  local ends: Pieces.Piece? = nil
  for match in pattern:find_all(text) do
    if match.start > at then break end
    local took = if pattern.group_count > 0 then match:span(1) else { start = match.start, stop = match.stop } end
    if took ~= nil and took.stop >= took.start then
      local piece: Pieces.Piece = { name = size.name, start = took.start, stop = took.stop }
      if took.start <= at and took.stop >= at then return trimmed(text, piece) end
      if took.stop == at - 1 then ends = trimmed(text, piece) end
    end
  end
  return ends
end

--- The whole lines that the bytes `start` to `stop` are in.
local function lines(text: string, start: integer, stop: integer): Pieces.Piece
  local first = start
  while first > 1 and text:sub(first - 1, first - 1) ~= "\n" do first = first - 1 end
  local last = if text:sub(stop, stop) == "\n" then stop - 1 else (text:find("\n", stop, true) or (#text + 1)) - 1 end
  return { name = "Lines", start = first, stop = math.max(stop, last) }
end

--- What is around the bytes `start` to `stop` of `text`, which are selected: the pieces at the place before byte `at`, where the selection began, that are
--- the next smaller and the next larger one. `yours` are the person's sizes, `prose` says whether the text is prose, and `cut` whether it is a part of a longer one.
function Pieces.around(yours: {Open.Size}, text: string, start: integer, stop: integer, at: integer, prose: boolean, cut: boolean): Pieces.Around
  -- Spaces have no piece: the place is then the first word that is selected.
  local place = at
  if text:find("^%s", place) ~= nil or place > stop then
    local first = text:find("%S", if place > stop then start else place end) or start
    place = if first <= stop then first else (text:find("%S", start) or start) end
  end
  local found: mut {Pieces.Piece} = {}
  for _, size in ipairs(all_of(yours, prose)) do
    local piece = piece_at(text, size, place)
    if piece ~= nil then found[#found + 1] = piece end
  end
  local whole = trimmed(text, { name = "All", start = 1, stop = #text })
  if whole ~= nil and not cut then found[#found + 1] = whole end
  local size <const> = stop - start
  local name: string? = nil
  local less, more: Pieces.Piece?, Pieces.Piece? = nil, nil
  for _, piece in ipairs(found) do
    if piece.start == start and piece.stop == stop then
      name = name or piece.name
    else
      if piece.start <= start and piece.stop >= stop and (more == nil or piece.stop - piece.start < more.stop - more.start) then
        more = piece
      end
      -- A piece that only begins in what is selected counts as far as it is in it.
      local first, last = math.max(piece.start, start), math.min(piece.stop, stop)
      if last >= first and last - first < size and (less == nil or last - first > less.stop - less.start) then
        less = { name = piece.name, start = first, stop = last }
      end
    end
  end
  if name == nil then
    -- What a person selected by hand grows to whole lines first.
    local all = lines(text, start, stop)
    if text:sub(start, stop):find("\n", 1, true) ~= nil and all.stop - all.start > size and (more == nil or all.stop - all.start < more.stop - more.start) then
      more = all
    end
    local _, ends = text:sub(start, stop):gsub("\n", "")
    local count = ends + 1
    name = if count > 1 then tostring(count) .. " lines" else "Part" end
  end
  return { name = name, less = less, more = more }
end

--- How long `text` is as JavaScript counts it: two for a character past U+FFFF, and one for any other.
function Pieces.units(text: string): integer
  local _, characters = text:gsub("[^\128-\191]", "")
  local _, long = text:gsub("[\240-\247]", "")
  return characters + long
end

return Pieces
