local Code = require("build.todo_code")
local Test = require("cosmic.test")

Test.policy{}

local function source(path: string, line: integer, text: string): Code.Source
  return { path = path, line = line, text = text, date = "2026-01-02", commit = "abc1234" }
end

local function alike(a: string, b: string): number
  return (if a == b then 1.0 else 0.0 end)
end

local function test_a_key_survives_a_move_and_a_change_of_case_or_spacing()
  local first = Code.rows({ source("a.tl", 3, "Fix  the  THING") })
  local moved = Code.rows({ source("a.tl", 90, "fix the thing") })
  assert(first[1]!.key == moved[1]!.key, first[1]!.key)
  assert(first[1]!.key:find("^a.tl#%x%x%x%x%x%x%x%x%x%x$") ~= nil, first[1]!.key)
end

local function test_a_repeated_text_in_a_file_is_told_apart_by_the_line_after()
  local function twin(line: integer, after: string): Code.Source
    return { path = "a.tl", line = line, text = "same", date = "2026-01-02", commit = "abc1234", after = after }
  end
  local both = Code.rows({ twin(1, "local x = 1"), twin(5, "local y = 2") })
  assert(both[1]!.key ~= both[2]!.key, both[1]!.key)
  assert(both[1]!.key:find("#", 1, true) == 5 and both[2]!.key:find(both[1]!.key:sub(1, 15), 1, true) == 1)
  -- Deleting the first duplicate leaves the second one found under its key.
  local one = Code.rows({ twin(1, "local y = 2") })
  assert(Code.state(one, both[2]!.key, alike, "").state == "present", one[1]!.key)
  -- The same text and the same line after still get numbers.
  local same = Code.rows({ twin(1, "z"), twin(5, "z") })
  assert(same[2]!.key == same[1]!.key .. ".2", same[2]!.key)
  -- Another file's repeat is not a repeat.
  local other = Code.rows({ source("a.tl", 1, "same"), source("b.tl", 1, "same") })
  assert(other[2]!.key:find(".", 1, true) == 2 and other[2]!.key:sub(-2) ~= ".2", other[2]!.key)
  -- A lone survivor of a pair still counts as present under the old key.
  assert(Code.state(one, both[1]!.key, alike, "").state == "present")
end

local function test_state_tells_present_changed_and_gone()
  local rows = Code.rows({ source("a.tl", 1, "wait for the pin") })
  local row = rows[1]
  assert(row ~= nil)
  assert(Code.state(rows, row.key, alike, "").state == "present")
  assert(Code.state(rows, "a.tl#0000000000", alike, "").state == "gone")
  assert(Code.state(rows, "a.tl#0000000000", alike, "wait for the pin").state == "changed")
  assert(Code.state(rows, "b.tl#0000000000", alike, "wait for the pin").state == "gone")
end

local function test_pinned_and_oldest_and_match()
  local rows = Code.rows({
    { path = "a.tl", line = 1, text = "once the pin moves", date = "2026-03-01", commit = "x" },
    { path = "b.tl", line = 1, text = "tidy up", date = "2025-01-01", commit = "y" },
    { path = "c.tl", line = 1, text = "no date", date = "", commit = "" },
  })
  assert(Code.pinned(rows[1]!) and not Code.pinned(rows[2]!))
  assert(Code.oldest(rows)[1]!.path == "b.tl" and Code.oldest(rows)[3]!.path == "c.tl")
  assert(#Code.match(rows, { "TIDY" }, nil) == 1)
  assert(#Code.match(rows, {}, "c.tl") == 1)
end

local function test_what_is_long_enough_and_never_cuts_a_character()
  local short = Code.rows({ source("a.tl", 1, "tidy up") })[1]!
  assert(#Code.what(short) >= 20, Code.what(short))
  local long = Code.rows({ source("a.tl", 1, ("é"):rep(300)) })[1]!
  local what = Code.what(long)
  assert(#what <= Code.WHAT_MOST and utf8.len(what) ~= nil, "cut inside a character")
end
