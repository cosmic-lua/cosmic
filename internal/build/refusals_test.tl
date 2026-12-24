--- Tests of [`internal.build.refusals`]: the refusals of a compile, as a run that fails for them shows them.

local refusals = require("internal.build.refusals")

--- The refusals of a tree where `internal/build/one.tl` and `internal/build/two.tl` are refused for what they hold, and three files require
--- one or both, in the order they compiled; and the positions holding each file out.
local function tree(): {string}, {string:{integer}}
  local lines = {
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/two.tl: the compiler refused it\ninternal/build/two.tl:1:1: also wrong (code): fix",
    "internal/build/mid.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/mid_test.tl: not compiled: it requires internal.build.mid, which did not build",
  }
  local roots = { ["internal/build/one.tl"] = { 1 }, ["internal/build/one_test.tl"] = { 1 }, ["internal/build/two.tl"] = { 3 },
    ["internal/build/mid.tl"] = { 1, 3 }, ["internal/build/mid_test.tl"] = { 1, 3 } }
  return lines, roots
end

--- A whole run shows each refusal of a file refused for what it holds, whole and ahead of the rest, and the files that
--- only require one in a line of their own with a count, so the diagnostic is never buried under its dependents.
local function test_the_refusals_a_run_shows_are_the_roots_first_and_the_dependents_in_one_line()
  local lines, roots = tree()
  local cascade = refusals.cascade(lines, roots)
  assert(#cascade.roots == 2 and cascade.roots[1] == lines[1] and cascade.roots[2] == lines[3],
    table.concat(cascade.roots, "|"))
  assert(table.concat(cascade.dependents, " ") == "internal/build/one_test.tl internal/build/mid.tl internal/build/mid_test.tl")
  assert(refusals.collapsed(cascade) ==
      "not compiled, since each requires a refused module, directly or through another: internal/build/one_test.tl, internal/build/mid.tl, " ..
      "internal/build/mid_test.tl; their own findings show once the files above build")
  assert(refusals.counted(cascade) == "2 files refused on their own, 3 not compiled because they require one")
  assert(refusals.text(lines, roots) == assert(lines[1]) .. "\n" .. assert(lines[3]) .. "\n" ..
      assert(refusals.collapsed(cascade)) .. "\n" .. assert(refusals.counted(cascade)))
end

--- Chosen lines show the roots they rest on and no other; a tree with no dependents shows its refusals alone; and a
--- result that gives no positions shows every line as it is.
local function test_chosen_lines_show_the_roots_they_rest_on_and_a_lone_root_is_counted_by_nothing()
  local lines, roots = tree()
  local one = refusals.cascade(lines, roots, { [2] = true })
  assert(#one.roots == 1 and one.roots[1] == lines[1] and table.concat(one.dependents) == "internal/build/one_test.tl")
  assert(refusals.counted(one) == "1 file refused on its own, 1 not compiled because it requires one")
  local alone = refusals.cascade({ assert(lines[3]) }, { ["internal/build/two.tl"] = { 1 } })
  assert(#alone.roots == 1 and #alone.dependents == 0)
  assert(refusals.collapsed(alone) == nil and refusals.counted(alone) == nil)
  -- One refusal of a source that two files hold (sources alike are one) refuses each on its own.
  local alike = refusals.cascade({ "x.tl: does not parse", "z.tl: not compiled: it requires y, which did not build" },
    { ["x.tl"] = { 1 }, ["y.tl"] = { 1 }, ["z.tl"] = { 1 } })
  assert(refusals.counted(alike) == "2 files refused on their own, 1 not compiled because it requires one")
  local unplaced = refusals.cascade(lines, {})
  assert(#unplaced.roots == #lines and #unplaced.dependents == 0)
end

--- A cascade of many files names the first ten and counts the rest.
local function test_the_line_of_many_dependents_names_ten_and_counts_the_rest()
  local lines: mut {string} = { "a.tl: the compiler refused it" }
  local roots: mut {string:{integer}} = { ["a.tl"] = { 1 } }
  for i = 1, 13 do
    local file = "d" .. tostring(i) .. ".tl"
    lines[#lines + 1] = file .. ": not compiled: it requires a, which did not build"
    roots[file] = { 1 }
  end
  local collapsed = assert(refusals.collapsed(refusals.cascade(lines, roots)))
  assert(collapsed:find(": d1.tl, d2.tl, ", 1, true) and collapsed:find("d10.tl, and 3 more; their own", 1, true), collapsed)
  assert(not collapsed:find("d11.tl", 1, true), collapsed)
end

--- A file that requires a refused module and was checked all the same is named in the one line of the dependents, which
--- says so: a reader who took "their own findings show once the files above build" for it would expect another round.
local function test_the_line_of_the_dependents_says_which_were_checked()
  local root = "a.tl: the compiler refused it\na.tl:1:1: wrong (code): fix"
  local clean = "; checked all the same, it has no finding of its own"
  local unchecked = "c.tl: not compiled: it requires a, which did not build"
  local checked = "b.tl: not compiled: it requires a, which did not build" .. clean
  local head = "not compiled, since each requires a refused module, directly or through another: "
  local function collapsed(lines: {string}, roots: {string:{integer}}): string
    return assert(refusals.collapsed(refusals.cascade(lines, roots)))
  end
  assert(collapsed({ root, checked }, { ["a.tl"] = { 1 }, ["b.tl"] = { 1 } }) ==
      head .. "b.tl; it was checked all the same, and has no finding of its own")
  assert(collapsed({ root, checked, "d.tl: not compiled: it requires a, which did not build" .. clean },
    { ["a.tl"] = { 1 }, ["b.tl"] = { 1 }, ["d.tl"] = { 1 } }) ==
      head .. "b.tl, d.tl; each was checked all the same, and has no finding of its own")
  assert(collapsed({ root, checked, unchecked }, { ["a.tl"] = { 1 }, ["b.tl"] = { 1 }, ["c.tl"] = { 1 } }) ==
      head .. "b.tl, c.tl; 1 of them was checked all the same, with no finding of its own, and the findings of the rest " ..
      "show once the files above build")
  assert(collapsed({ root, unchecked }, { ["a.tl"] = { 1 }, ["c.tl"] = { 1 } }) ==
      head .. "c.tl; their own findings show once the files above build")
end

--- A file checked though it requires a refused module, with a finding of its own, is refused for what it holds: it is
--- counted so, and a run that chose it alone shows the refusal it rests on beside its own, since it builds only once both
--- are fixed.
local function test_a_dependent_with_a_finding_of_its_own_is_a_root_that_rests_on_another()
  local lines = {
    "a.tl: the compiler refused it\na.tl:1:1: wrong (code): fix",
    "b.tl: the compiler refused it\nb.tl:2:1: wrong too (code): fix",
    "c.tl: not compiled: it requires b, which did not build; checked all the same, it has no finding of its own",
  }
  local roots = { ["a.tl"] = { 1 }, ["b.tl"] = { 1, 2 }, ["c.tl"] = { 1, 2 } }
  local whole = refusals.cascade(lines, roots)
  assert(#whole.roots == 2 and table.concat(whole.dependents) == "c.tl")
  assert(refusals.counted(whole) == "2 files refused on their own, 1 not compiled because it requires one")
  local chosen = refusals.cascade(lines, roots, { [2] = true })
  assert(#chosen.roots == 2 and chosen.roots[1] == lines[1] and chosen.roots[2] == lines[2] and #chosen.dependents == 0,
    table.concat(chosen.roots, "|"))
end

--- A tree whose refusals are all of files the tool carries none of (tests, test support, a root script, another app)
--- writes a tool; one refused module the tool carries, a file that requires one, a refusal of no file a root holds, or no
--- refusal at all, does not.
local function test_only_uncarried_files_refused_leave_the_tool_whole()
  local lines = {
    "internal/build/one_test.tl: the compiler refused it\ninternal/build/one_test.tl:1:1: wrong (code): fix",
    "test/helper.tl: the compiler refused it\ntest/helper.tl:1:1: wrong (code): fix",
    "internal/build/two_test.tl: not compiled: it requires test.helper, which did not build",
  }
  local roots = { ["internal/build/one_test.tl"] = { 1 }, ["test/helper.tl"] = { 2 }, ["internal/build/two_test.tl"] = { 2 } }
  assert(refusals.uncarried_only(lines, roots))
  assert(refusals.boot_goes_on(lines, roots) and refusals.boot_goes_on(lines, roots, "0"))
  assert(not refusals.boot_goes_on(lines, roots, "1"), "a boot of CI's")
  assert(not refusals.uncarried_only(lines, nil), "a result with no roots")
  assert(not refusals.uncarried_only({}, {}), "no refusal")
  local carried, carried_roots = tree()
  assert(not refusals.uncarried_only(carried, carried_roots), "a module the tool carries")
  local first = assert(lines[1])
  local more: {string} = { first, "internal/build/fixture.tl: the compiler refused it" }
  assert(not refusals.uncarried_only(more, { ["internal/build/one_test.tl"] = { 1 } }), "a line of a module the tool carries")
  assert(not refusals.uncarried_only({ first }, { ["internal/build/one_test.tl"] = { 1 }, ["internal/build/mid.tl"] = { 1 } }),
    "a module the tool carries held out")
  -- A scratch script at the root and another app under cmd/ are not carried either; the tool's own app is.
  local apart = {
    "scratch.tl: the compiler refused it\nscratch.tl:1:1: wrong (code): fix",
    "cmd/foo/main.tl: the compiler refused it\ncmd/foo/main.tl:1:1: wrong (code): fix",
  }
  assert(refusals.uncarried_only(apart, { ["scratch.tl"] = { 1 }, ["cmd/foo/main.tl"] = { 2 } }))
  local own = { "cmd/cosmic/x.tl: the compiler refused it\ncmd/cosmic/x.tl:1:1: wrong (code): fix" }
  assert(not refusals.uncarried_only(own, { ["cmd/cosmic/x.tl"] = { 1 } }), "the tool's own app")
end

--- A tree whose refusals are all of files apart from the tool (a root script, another app) is whole but for them; a test,
--- the tool's own app, or no refusal is not.
local function test_only_apart_files_refused()
  local apart = {
    "scratch.tl: the compiler refused it\nscratch.tl:1:1: wrong (code): fix",
    "cmd/foo/main.tl: not compiled: it requires scratch, which did not build",
  }
  assert(refusals.apart_only(apart, { ["scratch.tl"] = { 1 }, ["cmd/foo/main.tl"] = { 1 } }))
  assert(not refusals.apart_only(apart, nil), "a result with no roots")
  assert(not refusals.apart_only({}, {}), "no refusal")
  local test = { "internal/build/one_test.tl: the compiler refused it" }
  assert(not refusals.apart_only(test, { ["internal/build/one_test.tl"] = { 1 } }), "a test")
  local own = { "cmd/cosmic/x.tl: the compiler refused it" }
  assert(not refusals.apart_only(own, { ["cmd/cosmic/x.tl"] = { 1 } }), "the tool's own app")
  assert(not refusals.apart_only(apart, { ["scratch.tl"] = { 1 }, ["internal/build/mid.tl"] = { 1 } }),
    "a module the tool carries held out")
end

--- A long text is bounded in its roots alone: the dependents and the count are said whatever is left out.
local function test_a_bounded_text_keeps_the_dependents_and_the_count(tmp: string)
  local lines, roots = tree()
  local text = refusals.text(lines, roots)
  assert(refusals.bounded(text, "") == text)
  local long: mut {string} = {}
  for i, line in ipairs(lines) do
    long[#long + 1] = if i == 1 then line .. string.rep("\ninternal/build/one.tl:2:1: wrong (code): fix", 500) else line end
  end
  local path = tmp .. "/findings.txt"
  local said = refusals.bounded(refusals.text(long, roots), path)
  assert(#said < 9000 and said == refusals.text(long, roots, path), said)
  assert(said:sub(-#"3 not compiled because they require one") == "3 not compiled because they require one", said:sub(-200))
end
