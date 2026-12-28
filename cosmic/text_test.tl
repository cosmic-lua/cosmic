--- Tests for [`cosmic.text`]: changes from several writers, undo, marks and places.

local Clock = require("cosmic.clock")
local Json = require("cosmic.json")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")
local Text = require("cosmic.text")

Test.policy{}

--- What `mark` has of `text`.
local function under(text: Text.Buffer, mark: Text.Mark): string
  return text:body():sub(mark.start, mark.stop)
end

--- Types `now` before the byte `at`.
local function types(text: Text.Buffer, at: integer, now: string)
  text:replace(at, at - 1, now, { by = "will", typed = true })!
end

local function test_a_change_says_what_changed()
  local text = Text.new("one two")
  local change = text:replace(5, 7, "2", { by = "will" })!
  assert(text:body() == "one 2" and text:version() == 1 and change.version == 1 and change.by == "will")
  local part = assert(change.parts[1])
  assert(#change.parts == 1 and part.start == 5 and part.was == "two" and part.now == "2")
  local same, whole = text:replace(5, 5, "2")!, text:set("one 2")!
  assert(#same.parts == 0 and same.version == 1 and #whole.parts == 0 and text:version() == 1)
end

local function test_a_place_outside_of_the_text_is_refused()
  local text = Text.new("abc")
  for _, place in ipairs({ { 0, 1 }, { 1, 4 }, { 3, 1 }, { 5, 4 } }) do
    local change, why = text:replace(place[1]!, place[2]!, "x")
    assert(change == nil and tostring(why):find("in a text of 3", 1, true) ~= nil)
  end
  assert(text:body() == "abc")
  -- The places are those of the version that the writer saw.
  text:replace(1, 3, "")!
  text:replace(4, 3, "d", { version = 0 })!
  assert(text:body() == "d")
  local change, why = text:replace(3, 3, "d")
  assert(change == nil and tostring(why):find("in a text of 1", 1, true) ~= nil)
end

local function test_set_changes_only_the_lines_that_differ()
  local text = Text.new("a\nkeep\nb\nstay\nc\n")
  local keep, stay = text:mark(3, 6), text:mark(10, 13)
  local change = text:set("A\nkeep\nnew\nB\nstay\nc!\n")!
  assert(#change.parts == 3 and text:body() == "A\nkeep\nnew\nB\nstay\nc!\n")
  assert(under(text, keep) == "keep" and under(text, stay) == "stay")
end

local function test_the_parts_of_a_change_make_it_in_order()
  local old, new = "a\nb\nc\nd\ne", "aa\nb\nd\nx\ny\ne\n"
  local text = Text.new(old)
  local change = text:set(new)!
  assert(#change.parts > 1)
  local body = old
  for _, part in ipairs(change.parts) do
    assert(body:sub(part.start, part.start + #part.was - 1) == part.was)
    body = body:sub(1, part.start - 1) .. part.now .. body:sub(part.start + #part.was)
  end
  assert(body == new)
end

local function test_set_cuts_no_letter()
  -- The first two share their first byte, and the others their last one.
  for _, pair in ipairs({ { "é", "è" }, { "é", "©" } }) do
    local text = Text.new(pair[1]!)
    local change = text:set(pair[2]!)!
    assert(assert(change.parts[1]).now == pair[2])
  end
end

local function test_set_changes_only_the_words_that_differ()
  local base = "alpha beta gamma delta\n"
  local text = Text.new(base)
  local beta = text:mark(7, 10)
  text:set("alpha beta GAMMA delta\n", { by = "agent" })!
  text:set("ALPHA beta gamma DELTA\n", { by = "will", version = 0 })!
  assert(text:body() == "ALPHA beta GAMMA DELTA\n" and under(text, beta) == "beta")
  -- Lines that share only a small word have nothing in common.
  local other = Text.new("take the first road\n")
  assert(#other:set("bring the second one now\n")!.parts == 1)
end

local function test_an_editor_does_not_wait_for_answers()
  local text = Text.new("")
  text:set("a", { by = "will", version = 0 })!
  text:replace(1, 0, "agent ", { by = "agent" })!
  local seen = text:set("ab", { by = "will", version = 0 })!.version
  assert(text:body() == "agent ab", text:body())
  text:replace(1, 0, "the ", { by = "agent" })!
  -- The places are those of the text that the editor has.
  text:replace(3, 2, "c", { by = "will", version = 0 })!
  text:replace(#text:body() + 1, #text:body(), "!", { by = "agent" })!
  text:set("agent abcd", { by = "will", version = seen })!
  assert(text:body() == "the agent abcd!", text:body())
  local change, why = text:replace(12, 12, "", { by = "will", version = seen })
  assert(change == nil and tostring(why):find("in a text of 10", 1, true) ~= nil)
  local back, older = text:set("x", { by = "will", version = 0 })
  assert(back == nil and tostring(older):find("name the version that the last answer gave", 1, true) ~= nil)
  -- After an undo, and a change of the text as it is, it goes on from there.
  text:undo("will")
  local now = text:set("x", { by = "will" })!.version
  local late, too_late = text:set("y", { by = "will", version = now - 1 })
  assert(late == nil and tostring(too_late):find("is not what they change", 1, true) ~= nil)
  assert(text:set("y", { by = "will", version = now }) and text:body() == "y")
end

local function test_a_writer_that_is_behind_keeps_what_others_did()
  local text = Text.new("one two three")
  text:replace(1, 3, "first", { by = "agent" })!
  text:replace(14, 13, "!", { version = 0 })!
  assert(text:body() == "first two three!")
  text:set("one 2 three", { version = 0 })!
  assert(text:body() == "first 2 three!")
  -- Both changed the same word: what each wrote stays.
  local both = Text.new("a word b")
  both:replace(3, 6, "agent")!
  both:replace(3, 6, "person", { version = 0 })!
  assert(both:body() == "a personagent b", both:body())
end

local function test_a_version_out_of_reach_is_refused()
  local text = Text.new("")
  local ahead, why = text:set("x", { version = 1 })
  assert(ahead == nil and tostring(why):find("not there yet", 1, true) ~= nil)
  for i = 1, 1001 do
    text:replace(i, i - 1, "x")!
  end
  local old, too_old = text:set("y", { version = 0 })
  assert(old == nil and tostring(too_old):find("since 1 are known", 1, true) ~= nil, too_old)
  text:set("y", { version = 1 })!
end

local function test_the_log_holds_a_large_change()
  local text = Text.new(("x"):rep(150 << 10))
  text:set(("y"):rep(150 << 10))!
  text:replace(1, 0, "z")!
  assert(text:replace(1, 0, "a", { version = 0 }))
  -- What is large beside the text is dropped.
  text:set("")!
  text:replace(1, 0, "b")!
  local change, why = text:replace(1, 0, "a", { version = 0 })
  assert(change == nil and tostring(why):find("too old", 1, true) ~= nil)
end

local function test_an_undo_gives_the_others_their_steps_back()
  local text = Text.new("base ")
  text:set("base will", { by = "will" })!
  text:set("other", { by = "agent" })!
  text:set("other thing", { by = "agent" })!
  text:set("all new", { by = "agent" })!
  for _ = 1, 2 do
    for _ = 1, 3 do
      assert(text:undo("agent"))
    end
    assert(text:body() == "base will" and text:can_undo("will"))
    for _ = 1, 3 do
      assert(text:redo("agent"))
    end
    assert(text:body() == "all new")
  end
  for _ = 1, 3 do
    assert(text:undo("agent"))
  end
  assert(text:undo("will") and text:body() == "base ")
  assert(text:redo("will") and text:body() == "base will")
end

local function test_an_undo_of_an_empty_step_loses_nothing()
  local text = Text.new("")
  text:replace(1, 0, "a", { by = "will" })!
  text:replace(2, 1, "b", { by = "will" })!
  text:replace(2, 2, "", { by = "agent" })!
  assert(text:undo("will") and text:body() == "")
  assert(text:redo("will") and text:body() == "a")
  assert(text:undo("agent") and text:body() == "ab")
  assert(text:undo("will") and text:body() == "a")
  assert(text:undo("will") and text:body() == "")
  assert(text:undo("will") == nil)
  assert(text:redo("will") and text:redo("will") and text:body() == "ab")
  text:set("", { by = "agent" })!
  assert(text:undo("will") == nil)
  assert(text:undo("agent") and text:can_undo("will"))
end

local function test_two_writers_do_not_hold_memory()
  local text = Text.new("two of us")
  local function used(): number
    for i = 1, 1000 do
      text:replace(i % 9 + 1, i % 9 + 1, tostring(i % 10), { by = if i % 2 == 0 then "will" else "agent" end })!
    end
    collectgarbage()
    return collectgarbage("count")
  end
  local first = used()
  assert(used() < first + 500)
end

local function test_typing_that_an_undo_takes_back_as_one_gives_steps_back()
  local _time <close> = Testing.hold()
  local text = Text.new("")
  text:replace(1, 0, "agent", { by = "agent" })!
  text:replace(1, 5, "w", { by = "will", typed = true })!
  types(text, 2, "x")
  assert(text:undo("will") and text:body() == "agent")
  assert(text:undo("agent") and text:body() == "")
  -- With a change of the agent between them, the steps are those of no one state.
  text:replace(1, 0, "agent", { by = "agent" })!
  text:replace(1, 5, "w", { by = "will", typed = true })!
  text:replace(2, 1, "!", { by = "agent" })!
  types(text, 2, "x")
  assert(text:body() == "wx!")
  assert(text:undo("will") and text:body() == "agent!")
  assert(text:undo("agent") and text:body() == "agent")
end

local function test_each_writer_takes_back_their_own_changes()
  local text = Text.new("base\n")
  text:replace(1, 0, "will 1\n", { by = "will" })!
  text:replace(#text:body() + 1, #text:body(), "agent 1\n", { by = "agent" })!
  text:replace(1, 0, "will 2\n", { by = "will" })!
  text:replace(#text:body() + 1, #text:body(), "output\n")!
  assert(text:undo("will") and text:body() == "will 1\nbase\nagent 1\noutput\n")
  assert(text:undo("agent") and text:body() == "will 1\nbase\noutput\n")
  assert(text:undo("will") and text:body() == "base\noutput\n")
  assert(not text:undo("will") and not text:can_undo("will") and text:can_redo("will"))
  assert(text:redo("will") and text:redo("will") and text:redo("agent"))
  assert(text:body() == "will 2\nwill 1\nbase\nagent 1\noutput\n")
  assert(not text:redo("will") and not text:undo("nobody"))
end

local function test_an_undo_leaves_what_another_wrote_in_the_middle()
  local text = Text.new("")
  text:replace(1, 0, "abcdef", { by = "will" })!
  text:replace(4, 3, "XYZ", { by = "agent" })!
  assert(text:undo("will") and text:body() == "XYZ")
  assert(text:redo("will") and text:body() == "abcXYZdef")
end

local function test_a_step_whose_text_is_gone_is_passed_over()
  local text = Text.new("")
  text:replace(1, 0, "a", { by = "will" })!
  text:replace(2, 1, "b", { by = "will" })!
  text:replace(2, 2, "", { by = "agent" })!
  assert(text:undo("will") and text:body() == "")
  text:replace(1, 0, "c", { by = "will" })!
  text:replace(1, 1, "", { by = "agent" })!
  assert(not text:can_undo("will") and not text:undo("will"))
  local again = Text.new("ab")
  again:replace(1, 1, "", { by = "will" })!
  assert(again:undo("will"))
  again:replace(1, 1, "", { by = "agent" })!
  assert(not again:can_redo("will") and not again:redo("will"))
end

local function test_a_new_change_forgets_what_was_taken_back()
  local text = Text.new("")
  text:replace(1, 0, "a", { by = "will" })!
  assert(text:undo("will"))
  text:replace(1, 0, "b", { by = "agent" })!
  assert(text:can_redo("will"))
  text:replace(1, 0, "c", { by = "will" })!
  assert(not text:can_redo("will") and not text:redo("will"))
end

local function test_typing_without_a_pause_is_one_step()
  local time <close> = Testing.hold()
  local text = Text.new("say \n")
  types(text, 5, "h")
  types(text, 6, "x")
  -- The agent writes above meanwhile, and the person takes the last letter away.
  text:replace(1, 0, "note\n", { by = "agent" })!
  text:replace(11, 11, "", { by = "will", typed = true })!
  types(text, 11, "i")
  assert(text:body() == "note\nsay hi\n")
  assert(Clock.sleep(Clock.seconds(1)))
  types(text, 12, "!")
  types(text, 13, "\n")
  types(text, 14, "x")
  assert(text:undo("will") and text:body() == "note\nsay hi!\n\n")
  assert(text:undo("will") and text:body() == "note\nsay hi\n")
  assert(text:undo("will") and text:body() == "note\nsay \n")
  assert(not text:can_undo("will"))
  assert(text:redo("will") and text:body() == "note\nsay hi\n")
  -- What is typed after that is a step of its own.
  types(text, 12, "?")
  assert(text:undo("will") and text:body() == "note\nsay hi\n")
  assert(time:passed() == Clock.seconds(1))
end

local function test_typing_taken_away_again_leaves_no_step()
  local _time <close> = Testing.hold()
  local text = Text.new("ab")
  types(text, 2, "x")
  text:replace(2, 2, "", { by = "will", typed = true })!
  assert(not text:can_undo("will") and text:undo("will") == nil)
end

local function test_typing_around_what_another_wrote_in_it()
  local _time <close> = Testing.hold()
  local text = Text.new("")
  types(text, 1, "abcd")
  text:replace(3, 2, "XY", { by = "agent" })!
  types(text, 7, "e")
  assert(text:body() == "abXYcde")
  assert(text:undo("will") and text:undo("will") and text:body() == "XY")
end

local function test_typing_taken_away_again_keeps_the_steps_of_others()
  local _time <close> = Testing.hold()
  local text = Text.new("")
  text:replace(1, 0, "hello", { by = "agent" })!
  text:replace(1, 5, "", { by = "will" })!
  types(text, 1, "x")
  text:replace(1, 1, "", { by = "will", typed = true })!
  assert(text:undo("will") and text:body() == "hello")
  assert(text:undo("agent") and text:body() == "")
end

local function test_typing_elsewhere_is_another_step()
  local _time <close> = Testing.hold()
  local text = Text.new("one two")
  types(text, 1, "a")
  types(text, 6, "b")
  assert(text:undo("will") and text:body() == "aone two")
end

local function test_letters_typed_before_the_same_letters_are_one_step()
  local _time <close> = Testing.hold()
  -- An editor gives its whole text, so a letter counts as the last of its like.
  local text = Text.new("xaaa")
  for _, body in ipairs({ "bxaaa", "baxaaa", "ba xaaa" }) do
    text:set(body, { by = "will", typed = true })!
  end
  assert(text:undo("will") and text:body() == "xaaa")
  local before = Text.new("-aaa")
  before:set("-baaa", { by = "will", typed = true })!
  before:set("-baaaa", { by = "will", typed = true })!
  before:set("-baaa", { by = "will", typed = true })!
  assert(before:undo("will") ~= nil and before:body() == "-aaa" and not before:can_undo("will"))
end

local function test_a_place_that_is_known_stays()
  local _time <close> = Testing.hold()
  local text = Text.new("abab")
  types(text, 1, "ab")
  local mark = text:mark(3, 4)
  types(text, 7, "ab")
  assert(mark.start == 3)
  assert(text:undo("will") and text:body() == "ababab")
end

local function test_a_typed_step_over_text_that_was_there()
  local _time <close> = Testing.hold()
  -- The person types a letter, and then takes it away with what stood on both sides.
  local text = Text.new("abcdef")
  types(text, 4, "X")
  text:replace(3, 5, "", { by = "will", typed = true })!
  assert(text:body() == "abef")
  assert(text:undo("will") ~= nil and text:body() == "abcdef" and not text:can_undo("will"))
end

local function test_only_so_many_steps_are_kept()
  local text = Text.new("")
  for i = 1, 250 do
    text:replace(i, i - 1, "x", { by = "will" })!
  end
  local steps = 0
  while text:undo("will") ~= nil do steps = steps + 1 end
  assert(steps == 200 and #text:body() == 50)
  -- A step is kept whatever its size, and those before it go.
  text:set(("y"):rep(300 << 10), { by = "will" })!
  text:set("", { by = "will" })!
  assert(text:undo("will") and not text:can_undo("will"))
  assert(#text:body() == (300 << 10))
  -- That holds for what is taken back too.
  local large = Text.new("")
  for _ = 1, 5 do
    large:replace(1, 0, ("z"):rep(100 << 10), { by = "will" })!
  end
  local count = 0
  while large:undo("will") ~= nil do count = count + 1 end
  assert(count == 2 and #large:save().writers["will"]!.redo == 2)
end

local function test_a_mark_that_nobody_holds_is_forgotten()
  local text = Text.new("abc")
  local weak: mut {integer: Text.Mark} = setmetatable({}, { __mode = "v" })
  local kept = text:mark(1, 1)
  weak[1], weak[2] = kept, text:mark(2, 2)
  collectgarbage()
  assert(weak[1] == kept and weak[2] == nil)
end

local function test_a_mark_moves_with_its_text()
  local text = Text.new("one two three")
  local mark = text:mark(5, 7)
  text:replace(5, 4, "<")!
  text:replace(9, 8, ">")!
  assert(text:body() == "one <two> three" and under(text, mark) == "two")
  text:replace(7, 7, "WW")!
  assert(under(text, mark) == "tWWo")
  -- Text in the place of a part of it is under it, and so is what replaces all of it.
  text:replace(4, 6, "-T")!
  assert(text:body() == "one-TWWo> three" and under(text, mark) == "-TWWo")
  text:replace(mark.start, mark.stop, "2")!
  assert(under(text, mark) == "2")
  text:replace(1, #text:body(), "all")!
  assert(under(text, mark) == "all")
  text:replace(1, 3, "")!
  assert(mark.start == 1 and mark.stop == 0)
  assert(text:undo("will") == nil)
end

local function test_an_empty_mark_is_a_place()
  local text = Text.new("abcdef")
  local mark = text:mark(4, 3)
  text:replace(4, 3, "X")!
  assert(mark.start == 4 and mark.stop == 3)
  text:replace(1, 0, "YY")!
  assert(mark.start == 6 and mark.stop == 5)
  text:replace(1, #text:body(), "abc")!
  assert(mark.start == 4 and mark.stop == 3)
  local cut = text:mark(-3, 90)
  assert(cut.start == 1 and cut.stop == 3)
  local after = text:mark(9, 12)
  assert(after.start == 4 and after.stop == 3)
end

local function test_marks_move_when_a_change_is_taken_back()
  local text = Text.new("two")
  local mark = text:mark(1, 3)
  text:replace(1, 0, "one ", { by = "will" })!
  assert(text:undo("will") and under(text, mark) == "two")
  assert(text:redo("will") and under(text, mark) == "two")
end

--- Holds each place of `text` against a count from its beginning.
local function check_places(text: Text.Buffer)
  local lines, units = 1, 0
  local starts: mut {integer} = { 1 }
  for at, code in utf8.codes(text:body()) do
    assert(text:line_of(at) == lines, at)
    assert(text:utf16_of(at) == units and text:utf16_start(units) == at, at)
    units = units + 1
    if code >= 0x10000 then
      assert(text:utf16_start(units) == at, at)
      units = units + 1
    end
    if code == 10 then
      lines = lines + 1
      starts[#starts + 1] = at + 1
    end
  end
  local past = #text:body() + 1
  assert(text:line_of(past) == lines and text:utf16_of(past) == units and text:utf16_start(units) == past)
  assert(text:line_of(past + 9) == lines and text:utf16_of(past + 9) == units and text:utf16_start(units + 9) == past)
  assert(text:line_of(-5) == 1 and text:utf16_of(-5) == 0 and text:utf16_start(-5) == 1)
  for line, start in ipairs(starts) do
    assert(text:line_start(line) == start, line)
  end
  assert(text:line_start(lines + 5) == starts[lines] and text:line_start(0) == 1)
end

local function test_places_in_a_short_text()
  for _, body in ipairs({ "", "a", "\n", "é\n\n😀x", "a\r\nb" }) do
    check_places(Text.new(body))
  end
end

local function test_places_in_a_long_text_that_changes()
  -- Letters of 1 to 4 bytes lie over the ends of the pieces that the index counts.
  local text = Text.new(("aé€😀\n"):rep(900))
  check_places(text)
  text:replace(1, 1, "\n\n")!
  check_places(text)
  text:replace(5002, 5001, "")!
  local at = text:line_start(500)
  text:replace(at, at, "😀😀\n")!
  check_places(text)
  text:set(text:body():sub(1, 4096))!
  check_places(text)
end

local function test_a_saved_text_has_its_undo()
  local text = Text.new("a\nb\nc\n")
  text:set("A\nb\nC\n", { by = "will" })!
  text:replace(1, 0, "x", { by = "agent" })!
  text:replace(1, 0, "y", { by = "will" })!
  assert(text:undo("will"))
  local again = Text.restore(Json.decode(Json.encode_any(text:save())!)!)!
  assert(again:body() == "xA\nb\nC\n" and again:version() == 0)
  assert(again:redo("will") and again:body() == "yxA\nb\nC\n")
  assert(again:undo("will") and again:undo("will") and again:body() == "xa\nb\nc\n")
  assert(again:undo("agent") and again:body() == "a\nb\nc\n")
  assert(Text.restore(Json.decode(Json.encode_any(Text.new(""):save())!)!)!:body() == "")
end

local function test_only_so_many_saved_steps_come_back()
  local steps: mut {string} = {}
  for i = 1, 50000 do
    steps[i] = '[{"from":1,"past":1,"now":"x"}]'
  end
  local kept = '{"body":"","writers":{"will":{"undo":[' .. table.concat(steps, ",") .. '],"redo":[]}}}'
  local text = Text.restore(Json.decode(kept)!)!
  assert(#text:save().writers["will"]!.undo == 200)
end

local function test_what_is_no_saved_text_is_refused()
  for _, kept in ipairs({
      '{}', '{"body":"abc","writers":{"will":{"undo":[[{"from":3,"past":5,"now":""}]],"redo":[]}}}',
      '{"body":"abc","writers":{"will":{"undo":[],"redo":[[{"from":2,"past":1,"now":""}]]}}}',
      '{"body":"abc","writers":{"will":{"undo":[[{"from":3,"past":4,"now":""},{"from":1,"past":2,"now":""}]],"redo":[]}}}',
      '{"body":"abc","writers":{"will":{"undo":[[{"from":3,"past":4,"now":""}],[{"from":1,"past":3,"now":""}]],"redo":[]}}}',
  }) do
    local text, _ = Text.restore(Json.decode(kept)!)
    assert(text == nil, kept)
  end
end
