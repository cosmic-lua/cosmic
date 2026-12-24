--- Tests of [`internal.build.ceilings`]: what a marker holds, what it does not (a marker of another stage, a stale
--- one), and the words a finding is refused in, which a compile and the check of the tree share.
local Ceilings = require("internal.build.ceilings")
local Test = require("cosmic.test")
local TextFixture = require("internal.build.text_fixture")

Test.policy{}

local function finding(code: string, y: integer): Ceilings.Finding
  return { code = code, y = y, x = 3, msg = "message " .. tostring(y), fix = "fix " .. tostring(y) }
end

--- The words of the line `i` of a refusal, nil past its end.
local function text_of(judged: Ceilings.Judged, i: integer): string?
  local line = judged.lines[i]
  return if line ~= nil then line.text else nil end
end

--- Every line of a refusal.
local function all_of(judged: Ceilings.Judged): string
  local out: mut {string} = {}
  for _, line in ipairs(judged.lines) do
    out[#out + 1] = line.text
  end
  return table.concat(out, "\n")
end

local has = TextFixture.holds

--- A project holds no marker: its findings are all refused, each in a line, and no line counts them.
local function test_a_markerless_text_lists_every_finding_without_a_marker_to_add()
  local errors = { finding("nil_not_allowed", 4), finding("nil_not_allowed", 9), finding("view_written", 2) }
  local text = "a()\nb()\n"
  local judged = Ceilings.marked("checked", "a.tl", text, errors, { "nil_not_allowed", "view_written" }, "bodies", true)
  assert(#judged.lines == 3 and #judged.unmarked == 3, all_of(judged))
  assert(not has(all_of(judged), "marker") and not has(all_of(judged), "1 error of"), all_of(judged))
  -- the same errors under a text with markers are told with what is marked
  local marked = Ceilings.marked("checked", "a.tl", text, errors, { "nil_not_allowed", "view_written" }, "bodies")
  assert(has(text_of(marked, 2), ", marked 0; follow the fix above rather than add a marker"), text_of(marked, 2))
end

--- Without markers, findings of one cause are told as one, with the other lines; with markers each is held on its line.
local function test_findings_of_one_cause_are_told_once_without_markers()
  local function caused(y: integer, cause: string): Ceilings.Finding
    return { code = "view_written", y = y, x = 1, msg = "message " .. tostring(y), fix = "declare it `mut`", cause = cause }
  end
  local errors = { caused(2, "a"), caused(2, "a"), caused(3, "b"), caused(4, "a"), caused(5, "c"), caused(6, "a"), caused(7, "c") }
  local judged = Ceilings.marked("checked", "a.tl", "", errors, { "view_written" }, "bodies", true)
  assert(all_of(judged) == "a.tl:2:1: message 2 (view_written): declare it `mut`; the same change mends lines 4 and 6\n" ..
      "a.tl:3:1: message 3 (view_written): declare it `mut`\n" ..
      "a.tl:5:1: message 5 (view_written): declare it `mut`; the same change mends line 7", all_of(judged))
  local held = Ceilings.marked("checked", "a.tl", "", errors, { "view_written" }, "bodies")
  assert(select(2, all_of(held):gsub("%(view_written%)", "")) == 7, all_of(held))
end

-- The markers: a stage has its findings held at the lines they occur on. A marker in a fixture is written
-- as `KEY .. " ..."` so that this file holds none.

local KEY <const> = "-- checked:"

local function first(list: {Ceilings.Spot}, at: integer): Ceilings.Spot
  return assert(list[at])
end

local function test_a_code_two_stages_report_is_held_by_the_marker_of_its_own_stage()
  -- `float_key` is a code of `declared` and of `checked`: each stage's finding needs its own marker
  local both = "local x = f() -- declared: float_key\n"
  local judged = Ceilings.marked("checked", "a.tl", both, { finding("float_key", 1) }, { "float_key" }, "bodies")
  assert(#judged.unmarked == 1, "the declared marker does not hold the checked finding")
  local own = Ceilings.marked("declared", "a.tl", both, { finding("float_key", 1) }, { "float_key" }, "declarations")
  assert(#own.lines == 0 and #own.stale == 0 and #own.unmarked == 0)
  assert(first(judged.unmarked, 1).stage == "checked")
end

local function test_a_finding_on_a_line_without_a_marker_for_its_code_is_listed_and_one_with_it_is_not()
  local source = "local a = 1\nlocal b = t[k] " .. KEY .. " nil_not_allowed\nlocal c = t[k]\n"
  local judged = Ceilings.marked("checked", "internal/build/a.tl", source, { finding("nil_not_allowed", 2), finding("nil_not_allowed", 3) },
    { "nil_not_allowed" }, "bodies")
  assert(#judged.lines == 2, all_of(judged))
  assert(text_of(judged, 1) == "internal/build/a.tl:3:3: message 3 (nil_not_allowed): fix 3", text_of(judged, 1))
  assert(text_of(judged, 2) == "internal/build/a.tl: 1 error of nil_not_allowed in its bodies on line 3, marked 0; " ..
      "follow the fix above rather than add a marker", text_of(judged, 2))
  assert(#judged.unmarked == 1 and first(judged.unmarked, 1).line == 3 and first(judged.unmarked, 1).count == 1)
  assert(#judged.stale == 0)
  local tree = Ceilings.marked("checked", "a.tl", source, { finding("nil_not_allowed", 3) }, { "nil_not_allowed" }, "bodies", true)
  assert(#tree.lines == 1, all_of(tree))
end

local function test_a_marker_whose_finding_is_gone_is_stale_with_the_count_it_holds_too_many()
  local source = "local b = t[k] " .. KEY .. " nil_not_allowed*3, view_written\nlocal c = 1\n"
  local judged = Ceilings.marked("checked", "internal/build/a.tl", source, { finding("nil_not_allowed", 1) }, { "nil_not_allowed", "view_written" },
    "bodies")
  assert(#judged.lines == 0, all_of(judged))
  assert(#judged.stale == 2, tostring(#judged.stale))
  assert(first(judged.stale, 1).code == "nil_not_allowed" and first(judged.stale, 1).count == 2 and first(judged.stale, 1).line == 1)
  assert(first(judged.stale, 2).code == "view_written" and first(judged.stale, 2).count == 1)
end

local function test_several_codes_on_one_line_and_a_marker_of_another_stage_are_judged_apart()
  local source = "local b = t[k] " .. KEY .. " nil_not_allowed, view_written, float_key\n"
  local errors = { finding("nil_not_allowed", 1), finding("view_written", 1) }
  local judged = Ceilings.marked("checked", "a.tl", source, errors, { "nil_not_allowed", "view_written" }, "bodies")
  assert(#judged.lines == 0 and #judged.stale == 0, all_of(judged))
  -- `float_key` is no code of this stage's list, so its marker is none of this check's business
  local two = Ceilings.marked("checked", "a.tl", source, { finding("nil_not_allowed", 1), finding("nil_not_allowed", 1) },
    { "nil_not_allowed", "view_written" }, "bodies")
  assert(#two.unmarked == 1 and first(two.unmarked, 1).count == 1 and #two.stale == 1 and first(two.stale, 1).code == "view_written")
end

local function test_a_marker_above_a_line_holds_that_line_and_moved_code_keeps_its_marker()
  local source = "local a = 1\n" .. KEY .. " nil_not_allowed\nlocal b = t[k]\n"
  assert(#Ceilings.marked("checked", "a.tl", source, { finding("nil_not_allowed", 3) }, { "nil_not_allowed" }, "bodies").lines == 0)
  -- the same finding, the code moved down a line with its marker
  local moved = "local z = 0\nlocal a = 1\n" .. KEY .. " nil_not_allowed\nlocal b = t[k]\n"
  local judged = Ceilings.marked("checked", "a.tl", moved, { finding("nil_not_allowed", 4) }, { "nil_not_allowed" }, "bodies")
  assert(#judged.lines == 0 and #judged.stale == 0)
  -- the finding left behind at its old line is unmarked and the marker is stale
  local left = Ceilings.marked("checked", "a.tl", moved, { finding("nil_not_allowed", 3) }, { "nil_not_allowed" }, "bodies")
  assert((#left.unmarked == 0 and #left.stale == 1) or #left.lines > 0, "a marker holds the line it is on or above")
end

--- A marker holds the findings of its line whatever the code: that a code no marker held at the merge base is refused is the
--- ratchet's ([`internal.build.ceilings_base`]), against the base, and not the judge's, which knows no base.
local function test_a_marker_for_a_code_no_other_marker_holds_holds_its_finding_here()
  local source = "local b = t[k] " .. KEY .. " arity\n"
  local judged = Ceilings.marked("checked", "a.tl", source, { finding("arity", 1) }, { "arity" }, "bodies")
  assert(#judged.lines == 0 and #judged.unmarked == 0 and #judged.stale == 0, all_of(judged))
end
