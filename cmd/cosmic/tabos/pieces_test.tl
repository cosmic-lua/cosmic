--- Holds [`cmd.cosmic.tabos.pieces`]: what `−` and `+` make of a selection.

local Open = require("cosmic.open")
local Pieces = require("cmd.cosmic.tabos.pieces")

local CODE <const> = "local names = {\n\n  \"Vega\",\n  \"Altair one\",\n  \"Deneb\",\n\n}\nprint(names)"

--- The names and the texts that `+` goes through from `[…]` in `marked`, or `−`, where `less`. The place stays that of the start.
local function steps(marked: string, less?: boolean, yours?: {Open.Size}, prose?: boolean, at?: integer): string
  local before, chosen, after = marked:match("^(.-)%[%[(.-)%]%](.*)$")
  local text = before! .. chosen! .. after!
  local start, stop = #before! + 1, #before! + #chosen!
  local place <const> = at or start
  local out: mut {string} = {}
  for _ = 1, 12 do
    local got = Pieces.around(yours or {}, text, start, stop, place, prose == true, false)
    local to = if less == true then got.less else got.more end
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

local function test_it_grows_from_a_word_to_all()
  local whole = CODE:gsub("\n", "/")
  local block = "Block=  \"Vega\",/  \"Altair one\",/  \"Deneb\","
  same(steps(code("Altair")), "Text=\"Altair one\"|Line=  \"Altair one\",|" .. block .. "|All=" .. whole)
  same(steps(code("lta")), "Word=Altair|Text=\"Altair one\"|Line=  \"Altair one\",|" .. block .. "|All=" .. whole)
  same(steps("[[x]]"), "")
end

local function test_it_shrinks_to_the_word_where_it_began()
  local all = "[[" .. CODE .. "]]"
  local place = CODE:find("one", 1, true)!
  same(steps(all, true, nil, nil, place), "Block=  \"Vega\",/  \"Altair one\",/  \"Deneb\",|Line=  \"Altair one\",|Text=\"Altair one\"|Word=one")
  same(steps("a [[  bc d]]", true), "Word=bc")
end

local function test_what_a_hand_selected_grows_to_whole_lines()
  same(steps("a b\nc [[d\ne]] f\n\ng"), "Lines=c d/e f|Block=a b/c d/e f|All=a b/c d/e f//g")
  same(steps("ab [[cd\nef]] gh", true), "Word=cd")
end

local function test_a_name_and_a_line_of_the_prompt()
  same(steps("in src/a-b.tl:12[[:30]]: no"), "Name=src/a-b.tl:12:30|Line=in src/a-b.tl:12:30: no")
  same(steps("~/sky $ cosmic [[check]] a.tl\nok"), "Command=cosmic check a.tl|Line=~/sky $ cosmic check a.tl|Block=~/sky $ cosmic check a.tl/ok")
end

local function test_prose_has_sentences()
  local text = "It is so. Run [[it]] now, e.g. here. Then go."
  same(steps(text, nil, nil, true), "Sentence=Run it now, e.g.|Line=It is so. Run it now, e.g. here. Then go.")
  same(steps(text), "Line=It is so. Run it now, e.g. here. Then go.")
end

local function test_the_persons_sizes_come_first()
  local yours: {Open.Size} = { { name = "Pair", match = [[\w+ one]] }, { name = "Line", match = "" }, { name = "Text", match = [["\w+]] } }
  same(steps(code("one"), nil, yours):match("^(.-)|Block")!, "Pair=Altair one")
end

local function test_a_part_of_a_text_has_no_all()
  local got = Pieces.around({}, "a b", 1, 3, 1, false, true)
  assert(got.more == nil and got.name == "Line")
end

local function test_a_selection_has_a_name()
  local function name(text: string, start: integer, stop: integer): string
    return Pieces.around({}, text, start, stop, start, false, false).name
  end
  same(name("ab cd\nef", 1, 2), "Word")
  same(name("ab cd\nef", 1, 1), "Part")
  same(name("ab cd\nef", 4, 7), "2 lines")
  same(name(" ", 1, 1), "Part")
end

local function test_units_are_those_of_javascript()
  assert(Pieces.units("aé✦😀") == 5)
end
