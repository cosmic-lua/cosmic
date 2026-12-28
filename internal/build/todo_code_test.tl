local Code = require("internal.build.todo_code")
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
  -- Text that reads alike in another file counts only past the higher bar.
  local half = function(_: string, _: string): number return 0.6 end
  assert(Code.state(rows, "b.tl#0000000000", half, "wait for the pin").state == "gone")
  assert(Code.state(rows, "b.tl#0000000000", alike, "wait for the pin").state == "changed")
  -- A key another item holds is never this item's TODO.
  assert(Code.state(rows, "a.tl#0000000000", alike, "wait for the pin", { [row.key] = true }).state == "gone")
end

local function test_a_moved_todo_is_found_by_its_hash_in_another_file()
  local old = Code.rows({ source("internal/build/lsp/init.tl", 4, "split the server"), source("internal/build/x.tl", 2, "tidy") })
  local new = Code.rows({ source("cmd/cosmic/lsp.tl", 9, "split the server"), source("internal/ci/x.tl", 2, "tidy") })
  local at = Code.state(new, old[1]!.key, alike, "")
  assert(at.state == "moved" and at.row!.path == "cmd/cosmic/lsp.tl", at.state)
  assert(Code.state(new, old[2]!.key, alike, "").row!.path == "internal/ci/x.tl")
  -- Two files with the text: the one named like the old file, else none.
  local two = Code.rows({ source("internal/ci/x.tl", 2, "tidy"), source("internal/ci/y.tl", 2, "tidy") })
  assert(Code.state(two, old[2]!.key, alike, "").row!.path == "internal/ci/x.tl")
  local neither = Code.rows({ source("internal/ci/y.tl", 2, "tidy"), source("internal/ci/z.tl", 2, "tidy") })
  assert(Code.state(neither, old[2]!.key, alike, "").state == "gone")
  -- A taken key is skipped, so the other copy is the one.
  assert(Code.state(neither, old[2]!.key, alike, "", { [neither[1]!.key] = true }).row!.path == "internal/ci/z.tl")
  -- A TODO edited in its own file beats a copy of its old text elsewhere.
  local edited = Code.rows({ source("internal/build/x.tl", 2, "tidy up"), source("internal/ci/x.tl", 2, "tidy") })
  local close = function(a: string, b: string): number
    return (if a == b or b == "tidy up" then 1.0 else 0.0 end)
  end
  local kept = Code.state(edited, old[2]!.key, close, "tidy")
  assert(kept.state == "changed" and kept.row!.path == "internal/build/x.tl", kept.state)
  -- Two other files that read alike as closely: neither is it.
  local tie = Code.rows({ source("c.tl", 1, "wait for the pin"), source("d.tl", 1, "wait for the pin") })
  assert(Code.state(tie, "b.tl#0000000000", alike, "wait for the pin").state == "gone")
  -- A twin that moved alone keeps its hash, without what told the twins apart.
  local function twin(line: integer, after: string): Code.Source
    return { path = "a.tl", line = line, text = "same", date = "", commit = "", after = after }
  end
  local twins = Code.rows({ twin(1, "local x = 1"), twin(5, "local y = 2") })
  local alone = Code.rows({ source("b.tl", 1, "same") })
  assert(Code.state(alone, twins[2]!.key, alike, "").state == "moved")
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

local function test_a_path_and_line_names_the_todo_that_holds_the_line()
  local function spanning(path: string, line: integer, last: integer?, text: string): Code.Source
    return { path = path, line = line, last = last, text = text, date = "2026-01-02", commit = "abc1234" }
  end
  local rows = Code.rows({
    spanning("d/x.tl", 10, 10, "first thing"),
    spanning("d/x.tl", 30, 32, "second thing over three lines"),
    spanning("d/y.tl", 30, nil, "second thing elsewhere"),
  })
  local at = Code.match(rows, { "d/x.tl:30" }, nil)
  assert(#at == 1 and at[1]!.line == 30 and at[1]!.path == "d/x.tl", tostring(#at))
  -- A later line of the TODO names it; a line past its end, or above every TODO, names none.
  assert(#Code.match(rows, { "d/x.tl:32" }, nil) == 1)
  assert(#Code.match(rows, { "d/x.tl:33" }, nil) == 0)
  assert(#Code.match(rows, { "d/x.tl:5" }, nil) == 0)
  -- Where the last line is not known, the nearest TODO at or above the line.
  assert(#Code.match(rows, { "d/y.tl:90" }, nil) == 1)
  -- A compiler's path:line:column, and a leading ./, name it too.
  assert(#Code.match(rows, { "./d/x.tl:31:7:" }, nil) == 1)
  -- A word with a colon whose path is no TODO's file is searched as text.
  assert(#Code.match(rows, { "d/nope.tl:5" }, nil) == 0)
  local texted = Code.rows({ spanning("e.tl", 1, 1, "serve on localhost:8080 too") })
  assert(#Code.match(texted, { "localhost:8080" }, nil) == 1)
  -- It goes with words; two lines of one file, or of two files, keep each one's TODO.
  assert(#Code.match(rows, { "d/x.tl:10", "first" }, nil) == 1)
  assert(#Code.match(rows, { "d/x.tl:10", "second" }, nil) == 0)
  assert(#Code.match(rows, { "d/x.tl:10", "d/x.tl:31" }, nil) == 2)
  assert(#Code.match(rows, { "d/x.tl:10", "d/y.tl:40" }, nil) == 2)
  assert(Code.line(at[1]!, nil, 140):find("{" .. at[1]!.key .. "}", 1, true) ~= nil)
end

local function test_only_keeps_logged_unlogged_or_pinned_rows()
  local rows = Code.rows({
    source("a.tl", 1, "once the pin moves"),
    source("b.tl", 1, "tidy up"),
    source("c.tl", 1, "tidy more"),
  })
  local tracked = { [rows[2]!.key] = "build-tidy-up", [rows[1]!.key] = "build-pin" }
  local logged = Code.only(rows, tracked, { logged = true })
  assert(#logged == 2 and logged[1]!.path == "a.tl" and logged[2]!.path == "b.tl", tostring(#logged))
  local loose = Code.only(rows, tracked, { unlogged = true })
  assert(#loose == 1 and loose[1]!.path == "c.tl", tostring(#loose))
  assert(#Code.only(rows, tracked, { logged = true, pin = true }) == 1)
  assert(#Code.only(rows, {}, { logged = true }) == 0)
  assert(#Code.only(rows, tracked, {}) == 3)
end

local function test_what_is_long_enough_and_never_cuts_a_character()
  local short = Code.rows({ source("a.tl", 1, "tidy up") })[1]!
  assert(#Code.what(short) >= 20, Code.what(short))
  local long = Code.rows({ source("a.tl", 1, ("é"):rep(300)) })[1]!
  local what = Code.what(long)
  assert(#what <= Code.WHAT_MOST and utf8.len(what) ~= nil, "cut inside a character")
end
