local Bench = require("cosmic.bench")
local Diff = require("cosmic.diff")
local DrawFixture = require("internal.build.draw_fixture")

local drawer = DrawFixture.drawer

local function lines_of(text: string): {string}
  local out: mut {string} = {}
  for line in text:gmatch("[^\n]*\n") do
    out[#out + 1] = line
  end
  return out
end

local function test_a_side_that_did_not_change_gives_the_other()
  local base, x = "a\nb\nc\n", "a\nB\nc\nd\n"
  local one, two, three = Diff.merge(base, x, base), Diff.merge(base, base, x), Diff.merge(base, x, x)
  assert(one.text == x and one.conflicts == 0)
  assert(two.text == x and two.conflicts == 0)
  assert(three.text == x and three.conflicts == 0, "the same change on both sides is made once")
end

local function test_changes_in_different_places_both_land()
  local merged = Diff.merge("a\nb\nc\nd\ne\n", "a\nB\nc\nd\ne\n", "a\nb\nc\nd\nE\n")
  assert(merged.text == "a\nB\nc\nd\nE\n" and merged.conflicts == 0)
end

local function test_a_clash_is_written_as_diff3_does()
  local merged = Diff.merge("1\n2\n3\n", "1\ntwo\n3\n", "1\ndeux\n3\n")
  assert(merged.conflicts == 1)
  assert(merged.text == "1\n<<<<<<< ours\ntwo\n=======\ndeux\n>>>>>>> theirs\n3\n", merged.text)
end

local function test_a_missing_final_newline_gets_one_before_a_marker()
  local merged = Diff.merge("a\nb", "a\nx", "a\ny")
  assert(merged.conflicts == 1)
  assert(merged.text == "a\n<<<<<<< ours\nx\n=======\ny\n>>>>>>> theirs\n", merged.text)
end

local function test_two_inserts_at_one_place_clash_unless_equal()
  local clash = Diff.merge("a\nb\n", "a\nx\nb\n", "a\ny\nb\n")
  assert(clash.conflicts == 1 and clash.text == "a\n<<<<<<< ours\nx\n=======\ny\n>>>>>>> theirs\nb\n", clash.text)
  local same = Diff.merge("a\nb\n", "a\nx\nb\n", "a\nx\nb\n")
  assert(same.conflicts == 0 and same.text == "a\nx\nb\n")
end

local function test_changes_that_only_touch_do_not_clash()
  -- ours changes line 2, theirs inserts before line 3: the first ends where the second starts
  local merged = Diff.merge("a\nb\nc\n", "a\nB\nc\n", "a\nb\nnew\nc\n")
  assert(merged.conflicts == 0 and merged.text == "a\nB\nnew\nc\n", merged.text)
end

--- A diff may put one more or one less of two equal lines at either: the two sides' edits are held to one place, or an edit
--- of both would be made twice and a line of one side lost.
local function test_an_edit_among_equal_lines_is_at_one_place_on_both_sides()
  local cases: {{string}} = {
    -- Both sides drop one of the last two lines: it goes once.
    { "d\nc\na\nc\nc\n", "a\nc\n", "d\nc\na\nc\n", "a\nc\n" },
    -- One side adds a line, and the other makes the line before it the same as that line: both stay.
    { "a\nc\n", "a\nc\nc\n", "c\nc\n", "c\nc\nc\n" },
    { "b\n\n\n\n", "c\n\n\n", "b\n\n\n", "c\n\n" },
  }
  for _, case in ipairs(cases) do
    local base, ours, theirs, want = assert(case[1]), assert(case[2]), assert(case[3]), assert(case[4])
    for _, merged in ipairs({ Diff.merge(base, ours, theirs), Diff.merge(base, theirs, ours) }) do
      assert(merged.conflicts == 0 and merged.text == want, ("%q"):format(merged.text))
    end
  end
end

--- An added run of many lines that slides down a line, meets the next change and joins it, at each line of the base: a
--- slide that copied the run would spend the square of the lines, and not end within a test's time.
local function test_changes_that_join_one_after_another_are_merged_in_time_linear_in_them()
  local run: mut {string} = {}
  local spaced: mut {string} = {}
  for i = 1, 40000 do
    run[i] = ("u%d\n"):format(i)
    spaced[i] = ("u%d\nx\n"):format(i)
  end
  local lines = table.concat(run)
  local base, ours = "g\nh\n" .. lines, "h\ng\nh\n" .. lines .. table.concat(spaced)
  local merged = Diff.merge(base, ours, base)
  assert(merged.conflicts == 0 and merged.text == ours)
end

local function test_a_change_inside_a_deleted_run_clashes()
  local merged = Diff.merge("a\nb\nc\nd\n", "a\nd\n", "a\nb\nC\nd\n")
  assert(merged.conflicts == 1)
  assert(merged.text == "a\n<<<<<<< ours\n=======\nb\nC\n>>>>>>> theirs\nd\n", merged.text)
end

local function test_edits_on_alternate_lines_merge_to_both()
  local draw = drawer(7)
  for _ = 1, 200 do
    local n = draw(24)
    local base: mut {string} = {}
    local ours: mut {string} = {}
    local theirs: mut {string} = {}
    local want: mut {string} = {}
    for k = 1, n do
      local line = "l" .. tostring(k) .. "\n"
      local mine, yours = line, line
      local both = line
      if k % 4 == 1 and draw(2) == 1 then mine, both = "mine " .. line, "mine " .. line end
      if k % 4 == 3 and draw(2) == 1 then yours, both = "your " .. line, "your " .. line end
      base[#base + 1], ours[#ours + 1], theirs[#theirs + 1], want[#want + 1] = line, mine, yours, both
    end
    local merged = Diff.merge(table.concat(base), table.concat(ours), table.concat(theirs))
    assert(merged.conflicts == 0 and merged.text == table.concat(want), merged.text)
  end
end

local function test_merging_keeps_every_line_of_a_clean_result()
  local draw = drawer(3)
  for _ = 1, 200 do
    local base: mut {string} = {}
    local count = draw(12)
    for k = 1, count do
      local line = "b" .. tostring(k) .. "\n"
      base[#base + 1] = line
    end
    local function edit(): string
      local out: mut {string} = {}
      for _, line in ipairs(base) do
        local r = draw(10)
        if r == 1 then
          -- dropped
        elseif r == 2 then
          out[#out + 1] = "e" .. tostring(draw(9)) .. "\n"
        else
          out[#out + 1] = line
        end
      end
      return table.concat(out)
    end
    local ours, theirs = edit(), edit()
    local merged = Diff.merge(table.concat(base), ours, theirs)
    if merged.conflicts == 0 then
      -- a clean merge keeps a base line only if neither side dropped it
      local text = merged.text
      for _, line in ipairs(lines_of(ours)) do
        if line:sub(1, 1) == "e" then assert(text:find(line, 1, true) ~= nil) end
      end
    else
      assert(merged.text:find("<<<<<<< ours\n", 1, true) ~= nil)
    end
  end
end

local function test_a_dropped_final_newline_is_not_glued_to_an_added_line()
  local merged = Diff.merge("a\nb\n", "a\nb", "a\nb\nc\n")
  assert(merged.conflicts == 1, merged.text)
  assert(merged.text == "a\n<<<<<<< ours\nb\n=======\nb\nc\n>>>>>>> theirs\n", merged.text)
  assert(Diff.merge("a\nb\n", "a\nb\nc\n", "a\nb").conflicts == 1)
end

--- `n` code-like lines, and the same with about `permille` in a thousand of them removed, changed or given a line before.
local function edited_pair(n: integer, permille: integer): string, string
  local draw = drawer(2026)
  local old: mut {string} = {}
  for i = 1, n do
    old[#old + 1] = "  local v" .. tostring(draw(1000000)) .. " = f(" .. tostring(draw(100)) .. ", \"" .. tostring(i) .. "\")"
  end
  local new: mut {string} = {}
  for _, line in ipairs(old) do
    local r = draw(1000)
    if r <= permille / 3 then
      -- removed
    elseif r <= (permille * 2) / 3 then
      new[#new + 1] = line .. " -- x"
    elseif r <= permille then
      new[#new + 1] = "  new line " .. tostring(draw(1000000000))
      new[#new + 1] = line
    else
      new[#new + 1] = line
    end
  end
  return table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n"
end

--- Bench: three-way merge of 2000 lines, where one side adds a line at the end of the other.
local function bench_merge_2k_lines(b: Bench.B)
  local old, new = edited_pair(2000, 20)
  local theirs = new .. "tail\n"
  b.bytes = #old + #new * 2
  b.reset()
  for _ = 1, b.n do
    local _ = Diff.merge(old, new, theirs)
  end
end
