--- The pieces of a text that a press on what is selected goes through, from a word to a block. What a piece is, is a pattern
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

--- How many bytes on each side of the place a size of the person's is looked for in: a pattern can take a time that grows with the square of them.
local YOURS_MOST <const> = 8000

--- The sizes `yours`, and after them those of the desktop that none of them has the name of. The second value is how many are the person's.
local function all_of(yours: {Open.Size}, prose: boolean): {Open.Size}, integer
  local named: mut {string: boolean} = {}
  local out: mut {Open.Size} = {}
  for _, size in ipairs(yours) do
    named[size.name] = true
    if size.match ~= "" and (prose or size.prose ~= true) then out[#out + 1] = size end
  end
  local count <const> = #out
  for _, size in ipairs(OWN) do
    if named[size.name] ~= true and (prose or size.prose ~= true) then out[#out + 1] = size end
  end
  return out, count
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

--- What [`piece_at`] gives in the whole lines of `text` near the place.
local function near(text: string, size: Open.Size, at: integer): Pieces.Piece?
  local from, to = math.max(1, at - YOURS_MOST), math.min(#text, at + YOURS_MOST)
  if from > 1 then
    local line = text:find("\n", from - 1, true)
    if line ~= nil and line < at then from = line + 1 end
  end
  while to > at and to < #text and text:sub(to, to) ~= "\n" do to = to - 1 end
  if to == at then to = math.min(#text, at + YOURS_MOST) end
  local piece = piece_at(text:sub(from, to), size, at - from + 1)
  if piece == nil then return nil end
  return { name = piece.name, start = piece.start + from - 1, stop = piece.stop + from - 1 }
end

--- The whole lines that the bytes `start` to `stop` are in.
local function lines(text: string, start: integer, stop: integer): Pieces.Piece
  local first = start
  while first > 1 and text:sub(first - 1, first - 1) ~= "\n" do first = first - 1 end
  local last = if text:sub(stop, stop) == "\n" then stop - 1 else (text:find("\n", stop, true) or (#text + 1)) - 1 end
  return { name = "Lines", start = first, stop = math.max(stop, last) }
end

--- The next piece from the bytes `start` to `stop` of `text`, which are selected: the smallest one at the place before byte `at` that is larger, or where none is,
--- the smallest one there. Where `stop` is before `start`, nothing is selected. `yours` are the person's sizes, and `prose` says whether the text is prose.
function Pieces.next(yours: {Open.Size}, text: string, start: integer, stop: integer, at: integer, prose: boolean): Pieces.Piece?
  local none <const> = stop < start
  -- What is selected, but for white space at its ends, which no step adds or takes by itself.
  local chosen: Pieces.Piece = { name = "", start = start, stop = stop }
  if not none then chosen = trimmed(text, chosen) or chosen end
  -- Spaces have no piece. A press on the right half of a word's last letter has its place after it, so the place is then that of the word before, where
  -- one is selected and no space is between, and else that of the next one.
  local place = at
  if not none and (place > stop or text:find("^%s", place) ~= nil) then
    local before = at - 1
    while before >= start and text:find("^[^%s%w_\"`\128-\255]", before) ~= nil do
      before = before - 1
    end
    if before >= start and text:find("^%S", before) ~= nil then
      place = before + 1
    else
      local first = text:find("%S", if place > stop then start else place end) or start
      place = if first <= stop then first else (text:find("%S", start) or start) end
    end
  end
  local function shorter(piece: Pieces.Piece, than?: Pieces.Piece): boolean
    return than == nil or piece.stop - piece.start < than.stop - than.start
  end
  local least, more: Pieces.Piece?, Pieces.Piece? = nil, nil
  local sizes, count = all_of(yours, prose)
  for index, size in ipairs(sizes) do
    local piece = if index <= count then near(text, size, place) else piece_at(text, size, place) end
    if piece ~= nil then
      if shorter(piece, least) then least = piece end
      if not none and piece.start <= chosen.start and piece.stop >= chosen.stop and piece.stop - piece.start > chosen.stop - chosen.start and shorter(piece, more) then
        more = piece
      end
    end
  end
  -- What a person selected by hand, of several lines, grows to whole ones first.
  if not none and text:sub(start, stop):find("\n", 1, true) ~= nil then
    local all = trimmed(text, lines(text, start, stop))
    if all ~= nil and all.stop - all.start > chosen.stop - chosen.start and shorter(all, more) then
      more = all
    end
  end
  return more or least
end

--- How long `text` is as JavaScript counts it: two for a character past U+FFFF, and one for any other.
function Pieces.units(text: string): integer
  local _, characters = text:gsub("[^\128-\191]", "")
  local _, long = text:gsub("[\240-\247]", "")
  return characters + long
end

return Pieces
