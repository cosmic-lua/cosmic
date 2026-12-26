--- Holds [`cmd.cosmic.tabos.pieces`]: what `−` and `+` make of a selection.

local Open = require("cosmic.open")
local Pieces = require("cmd.cosmic.tabos.pieces")

local CODE <const> = "local names = {\n\n  \"Vega\",\n  \"Altair one\",\n  \"Deneb\",\n\n}\nprint(names)"

--- The names and the texts that `count` presses go through from `[[…]]` in `marked`. The place stays that of the start, or byte `at`.
local function steps(marked: string, count: integer, yours?: {Open.Size}, prose?: boolean, at?: integer): string
  local before, chosen, after = marked:match("^(.-)%[%[(.-)%]%](.*)$")
  local text = before! .. chosen! .. after!
  local start, stop = #before! + 1, #before! + #chosen!
  local place <const> = at or start
  local out: mut {string} = {}
  for _ = 1, count do
    local to = Pieces.next(yours or {}, text, start, stop, place, prose == true)
    if to == nil then break end
    start, stop = to.start, to.stop
    out[#out + 1] = to.name .. "=" .. text:sub(start, stop)
  end
  return (table.concat(out, "|"):gsub("\n", "/"))
end

local function same(got: string, wanted: string)
  assert(got == wanted, got)
end

--- `CODE` with the first `word` selected.
local function code(word: string): string
  local first, last = CODE:find(word, 1, true)
  return CODE:sub(1, first! - 1) .. "[[" .. word .. "]]" .. CODE:sub(last! + 1)
end

local BLOCK <const> = "Block=  \"Vega\",/  \"Altair one\",/  \"Deneb\","

local function test_it_grows_from_a_word_to_a_block_and_begins_anew()
  same(steps(code("Altair"), 5), "Text=\"Altair one\"|Line=  \"Altair one\",|" .. BLOCK .. "|Word=Altair|Text=\"Altair one\"")
  same(steps(code("lta"), 1), "Word=Altair")
  same(steps("[[x]]", 2), "Word=x|Word=x")
end

local function test_with_nothing_selected_it_is_the_smallest_at_the_place()
  same(steps("one tw[[]]o", 2), "Word=two|Line=one two")
  same(steps("one[[]] two", 1), "Word=one")
  same(steps("a  [[]]  b", 1), "Line=a    b")
  same(steps("a\n\n[[]]\n\nb", 1), "")
end

local function test_what_a_hand_selected_grows_to_whole_lines()
  same(steps("a b\nc [[d\ne]] f\n\ng", 3), "Lines=c d/e f|Block=a b/c d/e f|Word=d")
end

local function test_a_name_and_a_line_of_the_prompt()
  same(steps("in src/a-b.tl:12[[:30]]: no", 2), "Name=src/a-b.tl:12:30|Line=in src/a-b.tl:12:30: no")
  same(steps("~/sky $ cosmic [[check]] a.tl\nok", 3), "Command=cosmic check a.tl|Line=~/sky $ cosmic check a.tl|Block=~/sky $ cosmic check a.tl/ok")
end

local function test_prose_has_sentences()
  local text = "It is so. Run [[it]] now, e.g. here. Then go."
  same(steps(text, 2, nil, true), "Sentence=Run it now, e.g.|Line=It is so. Run it now, e.g. here. Then go.")
  same(steps(text, 1), "Line=It is so. Run it now, e.g. here. Then go.")
end

local function test_the_persons_sizes_come_first()
  local yours: {Open.Size} = { { name = "Pair", match = [[\w+ one]] }, { name = "Line", match = "" }, { name = "Text", match = [["\w+]] } }
  same(steps(code("one"), 3, yours), "Pair=Altair one|" .. BLOCK .. "|Word=one")
end

local function test_units_are_those_of_javascript()
  assert(Pieces.units("aé✦😀") == 5)
end
