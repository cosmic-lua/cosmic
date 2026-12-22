--- `cosmic test`'s own pieces, held directly: how a selector chooses a
--- test, how a failing one is named to be run again, and what the
--- harness's digest holds.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Speed = require("lang.speed")
local type PolicyRules = require("internal.build.policy_rules")
local type plans = require("internal.build.plans")
local test = require("internal.build.test")
local type test_state = require("internal.build.test_state")
local dispatch_sites = require("internal.build.dispatch_sites")
local lua_tail = require("internal.build.lua_tail")
local test_key = require("internal.build.test_key")
local test_report = require("internal.build.test_report")
local work = require("internal.build.work")
local worker = require("internal.build.test_worker")
local support = require("internal.build.test_support_fixture")

local function test_a_run_that_names_tests_is_failed_by_the_refusals_of_the_files_it_names_alone()
  local lines = {
    "cosmic/removed_example.tl:279:3: `function Friendly:greet` is not in the grammar (method_in_record): declare it",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
  }
  assert(#test.refusals_of(lines, {}) == 3, "a run that names nothing is failed by every refusal")
  assert(#test.refusals_of(lines, { "internal/build/other_test.tl" }) == 0)
  assert(#test.refusals_of(lines, { "internal/build/one_test.tl" }) == 1)
  assert(#test.refusals_of(lines, { "internal/build" }) == 2)
  assert(test.refusals_of(lines, { "cosmic" })[1] == lines[1])
  assert(#test.refusals_of(lines, { "internal/build/one_test.tl:test_it" }) == 1, "a selector that names a test is its module's")
end

local function test_a_named_file_that_did_not_compile_is_shown_the_refusals_it_rests_on_first()
  local lines = {
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/two.tl: the compiler refused it\ninternal/build/two.tl:1:1: also wrong (code): fix",
    "internal/build/mid.tl: not compiled: it requires internal.build.one, which did not build",
  }
  local roots = { ["internal/build/one_test.tl"] = { 2 }, ["internal/build/one.tl"] = { 2 }, ["internal/build/two.tl"] = { 3 },
    ["internal/build/mid.tl"] = { 2, 3 } }
  local explained = test.explained(lines, roots, { "internal/build/one_test.tl" })
  local shown = explained.lines
  assert(#shown == 2 and shown[1] == lines[2] and shown[2] == lines[1], table.concat(shown, "|"))
  assert(explained.matched["internal/build/one_test.tl"] == true)
  -- A directory choosing the root and its dependents shows each line once, roots ahead of dependents.
  local whole = test.explained(lines, roots, { "internal/build" }).lines
  assert(#whole == 4 and whole[1] == lines[2] and whole[2] == lines[3], table.concat(whole, "|"))
  local mid = test.explained(lines, roots, { "internal/build/mid.tl" }).lines
  assert(#mid == 3 and mid[1] == lines[2] and mid[2] == lines[3] and mid[3] == lines[4], table.concat(mid, "|"))
  local none = test.explained(lines, roots, { "internal/build/absent_test.tl" })
  assert(#none.lines == 0 and none.matched["internal/build/absent_test.tl"] == nil)
end

--- A run shows the refusals it fails for with the roots apart from the files that only require one: all of them for a
--- run that names nothing, and for one that names files, theirs and the roots they rest on.
local function test_a_run_shows_the_refusals_it_fails_for_roots_apart_from_dependents()
  local lines = {
    "internal/build/one_test.tl: not compiled: it requires internal.build.one, which did not build",
    "internal/build/one.tl: the compiler refused it\ninternal/build/one.tl:1:1: wrong (code): fix",
    "internal/build/two.tl: the compiler refused it\ninternal/build/two.tl:1:1: also wrong (code): fix",
    "internal/build/mid.tl: not compiled: it requires internal.build.one, which did not build",
  }
  local roots = { ["internal/build/one_test.tl"] = { 2 }, ["internal/build/one.tl"] = { 2 }, ["internal/build/two.tl"] = { 3 },
    ["internal/build/mid.tl"] = { 2, 3 } }
  local whole = test.cascade(lines, roots, {})
  assert(#whole.roots == 2 and whole.roots[1] == lines[2], table.concat(whole.roots, "|"))
  assert(table.concat(whole.dependents, " ") == "internal/build/one_test.tl internal/build/mid.tl")
  local named = test.cascade(lines, roots, { "internal/build/one_test.tl" })
  assert(#named.roots == 1 and named.roots[1] == lines[2] and table.concat(named.dependents) == "internal/build/one_test.tl")
end

local function test_selection_is_exact_or_at_a_directory_boundary()
  assert(test.matches("internal.build.test_test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(test.matches("internal/build/test_test.tl", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(test.matches("./internal/build", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(test.matches("./internal/build/", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(test.matches(".", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(test.matches("./", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not test.matches("", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not test.matches("/", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not test.matches("test_test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not test.matches("internal/build/test", "internal.build.test_test", "internal/build/test_test.tl"))
  assert(not test.matches("build", "builder.other_test", "builder/other_test.tl"))
end

--- Each line of a row goes to `packed_out` too, packed as the shared verdicts keep it, a run's first as its
--- distance from the line before, and a line packed once is looked up after.
local function test_a_rows_lines_are_packed_once_as_the_shared_verdicts_keep_them()
  local packs: mut {string:string} = {}
  local packed_out: mut {string} = {}
  local texts = { ["internal.build.a"] = "0123abcd" }
  local row = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = { [3] = true, [4] = true, [5] = true, [9] = true } },
    texts, nil, nil, nil, packs, packed_out) ..
    test.take_hits({}, {}, {}, {}, { ["internal.build.b"] = { [2] = true } }, texts, nil, nil, nil, packs, packed_out)
  assert(row == "internal.build.a 0123abcd\t3+2,9\ninternal.build.b -\t2\n", row)
  local packed = table.concat(packed_out)
  assert(packed == "internal.build.a 0123abcd\t3+2,4\ninternal.build.b -\t2\n", packed)
  packs["internal.build.b -\t2\n"] = "held\n"
  local again: mut {string} = {}
  local _ = test.take_hits({}, {}, {}, {}, { ["internal.build.b"] = { [2] = true } }, texts, nil, nil, nil, packs, again)
  assert(table.concat(again) == "held\n", "a line packed once is looked up")
end

--- A worker's load hits and test hits of one module are two lines of its
--- row, each naming the module's text, the run's hits hold their union, and
--- a table taken before is not folded or spelled again.
local function test_a_modules_load_and_test_hits_are_two_lines_of_its_row()
  local hits: mut {string:mut {integer:boolean}} = {}
  local folded: {{integer:boolean}:boolean} = {} -- declared: key_type
  local spelled: {{integer:boolean}:string} = {} -- declared: key_type
  local loaded: {integer:boolean} = { [3] = true, [1] = true }
  local texts = { ["internal.build.a"] = "0123abcd" }
  local row = test.take_hits(hits, { ["core"] = {} }, folded, spelled,
    { ["internal.build.a"] = loaded, ["core"] = { [9] = true } }, texts) ..
    test.take_hits(hits, { ["core"] = {} }, folded, spelled, { ["internal.build.a"] = { [7] = true } }, texts)
  assert(row == "internal.build.a 0123abcd\t1,3\ninternal.build.a 0123abcd\t7\n", row)
  local taken = assert(hits["internal.build.a"], "internal.build.a is taken")
  assert(taken[1] == true and taken[3] == true and taken[7] == true)
  assert(hits["core"] == nil)
  taken[1] = nil
  row = test.take_hits(hits, {}, folded, spelled, { ["internal.build.a"] = loaded }, texts)
  local retaken = hits["internal.build.a"]
  assert(row == "internal.build.a 0123abcd\t1,3\n" and retaken ~= nil and retaken[1] == nil, "a taken table is folded once")
  local again = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = loaded }, texts)
  assert(again == row)
  -- A path that is no module of the run (the core's C) names no text: the key holds it.
  assert(test.take_hits({}, {}, {}, {}, { ["core/a.c"] = { [2] = true } }, texts) == "core/a.c -\t2\n")
end

--- A test's lines as its report wrote them are spelled as written, the row the same as of the lines sorted.
local function test_a_tests_lines_as_its_report_wrote_them_spell_its_row()
  local texts = { ["internal.build.a"] = "0123abcd" }
  local report: worker.Report = { loaded = true, passed = true, message = "", elapsed_ns = 1, load_hits = {},
    test_hits = { ["internal.build.a"] = { [7] = true, [2] = true, [30] = true, [31] = true } }, modules = {} }
  local back = assert(worker.decode(worker.encode(report)))
  local tested = assert(back.test_hits["internal.build.a"], "the report has lines of internal.build.a")
  local runs = assert(back.test_runs, "the report's lines come with their text")
  local sorted = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts)
  local given = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts, nil, nil, runs)
  assert(sorted == "internal.build.a 0123abcd\t2,7,30+1\n" and given == sorted, given)
  -- The text is taken as given: the row is the report's.
  local taken = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts, nil, nil,
    { ["internal.build.a"] = "2,7,30+1" })
  assert(taken == sorted, taken)
  -- Lines placed elsewhere than reported, of a module no code names, are spelled sorted.
  local placed = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts,
    { ["internal.build.a"] = { [5] = true, [1] = true } }, nil, runs)
  assert(placed == "internal.build.a 0123abcd\t1,5\n", placed)
end

--- A run of adjacent lines is spelled as its first, a `+` and how many follow, and read back as each of its lines; a
--- row of one number a line, as a binary before runs wrote it, and a row of distances read as they did.
local function test_a_run_of_adjacent_lines_is_spelled_as_one_and_read_as_each()
  local named = string.rep("a", 16)
  local texts = { ["internal.build.a"] = named }
  local tested: {integer:boolean} = { [2] = true, [3] = true, [4] = true, [5] = true, [9] = true, [11] = true,
    [12] = true }
  local row = test.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts)
  assert(row == "internal.build.a " .. named .. "\t2+3,9,11+1\n", row)
  local function read(encoded: string): string
    local hits: mut {string:mut {integer:boolean}} = {}
    local _ = test.decode_hits(encoded, hits, texts, {})
    local lines: mut {integer} = {}
    for line in pairs(hits["internal.build.a"] or {}) do
      lines[#lines + 1] = line
    end
    table.sort(lines)
    return table.concat(lines, ",")
  end
  assert(read(row) == "2,3,4,5,9,11,12", read(row))
  assert(read("internal.build.a " .. named .. "\t2,3,4,5,9\n") == "2,3,4,5,9", "a row of one number a line reads as it did")
  -- Distances: a run's first is its distance from the last line of the run before.
  assert(read("lines as distances\ninternal.build.a " .. named .. "\t2,1+2,4\n") == "2,3,4,5,9")
  assert(read("lines as distances\ninternal.build.a " .. named .. "\t2,1,1,1,4\n") == "2,3,4,5,9")
end

--- A worker given a pure store reports the lines of an imported module's numbered chunk as instruction ordinals
--- ([`lua_tail.numbered`]), placed at the source lines this run's text gives each instruction; a module's own lines
--- and those of a module with no ordinal are left as they are, the same table for the same table, and an ordinal
--- that cannot be placed is dropped and named, never put on another line.
local function test_a_pure_stores_instruction_ordinals_are_placed_at_this_runs_lines()
  local base = lua_tail.ordinal_base
  local lines: {string:{integer}} = { ["internal.build.lib"] = { 4, 4, 9 } }
  local asked = 0
  local function lines_of(path: string): {integer}?, string
    asked = asked + 1
    local known = lines[path]
    if known == nil then return nil, "no module of the projection" end
    return known, ""
  end
  local modules = { ["internal.build.lib"] = "0123abcd", ["internal.build.lib_test"] = "4567cdef", ["internal.build.gone"] = "89abcdef" }
  local placed: mut {string:mut {test_state.Placed}} = {}
  local unplaced: mut {string:string} = {}
  local plain: {string:{integer:boolean}} = { ["internal.build.lib_test"] = { [2] = true } }
  local same = test.place_hits(plain, modules, lines_of, placed, unplaced)
  assert(same.hits == plain and same.whole, "hits with no ordinal were made again")
  local loaded: {integer:boolean} = { [base + 1] = true, [base + 3] = true }
  local hits: {string:{integer:boolean}} = { ["internal.build.lib"] = loaded, ["internal.build.lib_test"] = { [2] = true } }
  local placing = test.place_hits(hits, modules, lines_of, placed, unplaced)
  local out = placing.hits
  assert(placing.whole, "hits every one of which was placed are said not to be")
  local lib = assert(out["internal.build.lib"], "the library's hits are dropped")
  assert(lib[4] == true and lib[9] == true and lib[base + 1] == nil and lib[1] == nil, "an ordinal is not placed at its line")
  assert(out["internal.build.lib_test"] == hits["internal.build.lib_test"], "the test's own lines were made again")
  local again = test.place_hits({ ["internal.build.lib"] = loaded }, modules, lines_of, placed, unplaced).hits
  assert(again["internal.build.lib"] == lib and asked == 1, "the same table of hits was placed twice")
  assert(next(unplaced) == nil)
  local past_hits: {integer:boolean} = { [base + 4] = true, [5] = true }
  local past = test.place_hits({ ["internal.build.lib"] = past_hits }, modules, lines_of, placed, unplaced)
  local kept = assert(past.hits["internal.build.lib"])
  assert(not past.whole, "hits some of which were dropped are said to be whole")
  -- The same table again, remembered placed, is still said not to be whole: its test keeps no verdict either.
  assert(not test.place_hits({ ["internal.build.lib"] = past_hits }, modules, lines_of, placed, unplaced).whole, "a remembered table some of whose hits were dropped is said to be whole")
  assert(kept[5] == true and kept[4] == nil and kept[9] == nil, "an ordinal past the instructions was put on a line")
  assert(unplaced["internal.build.lib"] ~= nil, "an ordinal past the instructions was dropped unsaid")
  local gone = test.place_hits({ ["internal.build.gone"] = { [base + 1] = true } }, modules, lines_of, placed, unplaced)
  assert(next(assert(gone.hits["internal.build.gone"])) == nil and unplaced["internal.build.gone"] == "no module of the projection")
  assert(not gone.whole)
  -- The run says so, a line each, with why, and that no verdict of a test that reached them is kept.
  local said = test.unplaced_errors(unplaced)
  assert(#said == 2 and said[1] == "coverage: the hits of internal.build.gone are not placed at its lines: no module of " ..
      "the projection; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(said[2] == "coverage: the hits of internal.build.lib are not placed at its lines: instruction 4 is past the " ..
      "module's 3; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(#test.unplaced_errors({}) == 0)
  -- A chunk the test numbers itself is no module of the run, and its lines are kept as no module's are.
  local own: {string:{integer:boolean}} = { ["m"] = { [base + 1] = true } }
  local own_out = test.place_hits(own, modules, lines_of, placed, unplaced)
  assert(own_out.hits == own and own_out.whole and unplaced["m"] == nil)
  -- The largest line a report read alone says whether any is an ordinal: one under the base leaves the table as it
  -- is, and one past it has the table placed.
  local fresh: mut {string:mut {test_state.Placed}} = {}
  local said_plain: {string:{integer:boolean}} = { ["internal.build.lib"] = { [base + 1] = true } }
  local by_text = test.place_hits(said_plain, modules, lines_of, fresh, unplaced, { ["internal.build.lib"] = 2 })
  assert(by_text.hits == said_plain and next(fresh) == nil, "lines whose largest is under the base were walked")
  local said_past: {string:{integer:boolean}} = { ["internal.build.lib"] = { [base + 1] = true, [2] = true } }
  local by_run = test.place_hits(said_past, modules, lines_of, fresh, unplaced, { ["internal.build.lib"] = base + 1 })
  assert(assert(by_run.hits["internal.build.lib"])[4] == true and by_run.whole, "ordinals under the largest are not placed")
end

--- A traceback's frame of a function of a pure store's import names it by the instruction before its first, which
--- is shown at the module's file and the line this run's text defines the function on; a frame of another chunk, one
--- no function starts at, and a message's position (which a numbered chunk writes as -1) are left as they are.
local function test_a_frame_of_a_numbered_chunk_is_shown_at_the_line_its_function_is_defined_on()
  local base = lua_tail.ordinal_base
  -- The function whose first instruction is the second is defined on line 8.
  local function defined_of(path: string): {integer:integer}?, string
    if path == "internal.build.lib" then return { [1] = 8 }, "" end
    return nil, "no module of the projection"
  end
  local files = { ["internal.build.lib"] = "internal/build/lib.tl", ["internal.build.gone"] = "internal/build/gone.tl" }
  local said = "internal.build.lib:-1: attempt to index a nil value\n" ..
    "  internal.build.lib_test:7: in function <internal.build.lib_test:5>\n" ..
    "  internal.build.gone: in function <internal.build.gone:" .. tostring(base + 1) .. ">\n" ..
    "  internal.build.lib: in function <internal.build.lib:" .. tostring(base + 1) .. ">\n" ..
    "  internal.build.lib: in function <internal.build.lib:" .. tostring(base + 2) .. ">"
  local shown = test.placed_positions(said, files, defined_of)
  assert(shown == "internal.build.lib:-1: attempt to index a nil value\n" ..
      "  internal.build.lib_test:7: in function <internal.build.lib_test:5>\n" ..
      "  internal.build.gone: in function <internal.build.gone:" .. tostring(base + 1) .. ">\n" ..
      "  internal.build.lib: in function <internal/build/lib.tl:8>\n" ..
      "  internal.build.lib: in function <internal.build.lib:" .. tostring(base + 2) .. ">",
    shown)
  -- A module made from a guide keeps its name, at the generated line, for doctest.in_doc to say at the guide's.
  local guide = test.placed_positions("  doc.x: in function <doc.x:" .. tostring(base + 1) .. ">",
    { ["doc.x"] = "doc/x.md" }, function(_: string): {integer:integer}?, string
      return { [1] = 40 }, ""
    end)
  assert(guide == "  doc.x: in function <doc.x:40>", guide)
end

--- A row as the shared verdicts keep it, each module's lines as distances, is read as the row of its lines in
--- full is, whichever of its lines an earlier row held: the same lines credited, and a module whose lines an
--- earlier row dropped named stale again by a later one, since a run reads `stale` after every row. What comes back
--- is the row as it came, but the lines this checkout does not own, under a first line that says its lines are
--- distances; a later run that reads that back from the working database credits the same lines again.
local function test_a_kept_row_is_read_as_its_text_whatever_earlier_rows_held()
  local function module(path: string, hash: string): plans.Module
    return { path = path, file = path, kind = "lib", source = "", source_hash = hash, requires = {}, tests = {}, inputs = nil }
  end
  local texts = test.identities({ module("internal.build.moved", string.rep("b", 64)),
    module("internal.build.same", string.rep("c", 64)), module("internal.build.unowned", string.rep("e", 64)) })
  local mark = "lines as distances\n"
  -- Each line as the shared verdicts keep it, and in full.
  local moved = "internal.build.moved " .. string.rep("a", 16) .. "\t"
  local same = "internal.build.same " .. string.rep("c", 16) .. "\t"
  local unowned = "internal.build.unowned " .. string.rep("e", 16) .. "\t2\n"
  local core = "core/a.c -\t9\n"
  local kept_rows: {string} = { moved .. "4,1\n" .. same .. "1,1,5\n" .. core,
    same .. "1,1,5\n" .. unowned .. moved .. "4,1\n", "", same .. "1,1,5\n" }
  local full_rows: {string} = { moved .. "4,5\n" .. same .. "1,2,7\n" .. core,
    same .. "1,2,7\n" .. unowned .. moved .. "4,5\n", "", same .. "1,2,7\n" }
  local owned_rows: {string} = { kept_rows[1] or "", same .. "1,1,5\n" .. moved .. "4,1\n", "", kept_rows[4] or "" }
  local not_owned: {string:mut {integer:boolean}} = { ["internal.build.unowned"] = {} }
  local met: mut {string:test_state.SharedLine} = {}
  local hits: mut {string:mut {integer:boolean}} = {}
  --- Whether `got` credits every line `want` does.
  local function holds(got: {string:mut {integer:boolean}}, want: {string:mut {integer:boolean}}): boolean
    for path, lines in pairs(want) do
      local credited = got[path]
      if credited == nil then return false end
      for line in pairs(lines) do
        if credited[line] ~= true then return false end
      end
    end
    return true
  end
  for at, row in ipairs(kept_rows) do
    local want_hits: mut {string:mut {integer:boolean}} = {}
    local want_stale: mut {string:string} = {}
    local _ = test.decode_hits(assert(full_rows[at]), want_hits, texts, want_stale, not_owned)
    local stale: mut {string:string} = {}
    local got = test.decode_kept(row, met, hits, texts, stale, not_owned)
    assert(got == mark .. assert(owned_rows[at]), "row " .. tostring(at) .. " came back as " .. got)
    for path, why in pairs(want_stale) do
      assert(stale[path] == why, "row " .. tostring(at) .. " left " .. path .. " " .. tostring(stale[path]))
    end
    for path in pairs(stale) do
      assert(want_stale[path] ~= nil, "row " .. tostring(at) .. " named " .. path .. " stale, which its text does not")
    end
    assert(holds(hits, want_hits), "row " .. tostring(at) .. " credited fewer lines than its lines in full")
    -- Read back as the working database keeps it.
    local back_hits: mut {string:mut {integer:boolean}} = {}
    local back_stale: mut {string:string} = {}
    local back = test.decode_hits(got, back_hits, texts, back_stale, not_owned)
    assert(back == got, "row " .. tostring(at) .. " read back came out as " .. back)
    assert(holds(back_hits, want_hits) and holds(want_hits, back_hits),
      "row " .. tostring(at) .. " read back credits other lines than its lines in full")
    for path, why in pairs(want_stale) do
      assert(back_stale[path] == why, "row " .. tostring(at) .. " read back left " .. path .. " unnamed")
    end
  end
  assert(assert(hits["internal.build.same"])[7] == true and hits["internal.build.moved"] == nil,
    "a line's distances were not added up, or a moved module was credited")
  -- A line an earlier row held is not read again: nothing is credited for it a second time.
  local again: mut {string:mut {integer:boolean}} = {}
  local _ = test.decode_kept(same .. "1,1,5\n" .. "core/b.c -\t3\n", met, again, texts, {}, not_owned)
  assert(again["internal.build.same"] == nil and assert(again["core/b.c"])[3] == true,
    "a line already met was read again, or a new one was not read")
end

--- A standing row's lines are credited only for the modules whose text it
--- names is still this run's. A comment that moves a harness module's lines
--- moves no key, so a row written before it numbers lines the text no longer
--- has there: those are dropped and the module named stale, as is every
--- module of a row too old to name its text. The core's C is credited as it
--- stands, its text held by the key.
local function test_standing_hits_of_a_module_whose_text_moved_are_dropped_and_counted()
  local function module(path: string, hash: string): plans.Module
    return { path = path, file = path, kind = "lib", source = "", source_hash = hash, requires = {}, tests = {}, inputs = nil }
  end
  local texts = test.identities({ module("internal.build.moved", string.rep("b", 64)),
    module("internal.build.same", string.rep("c", 64)) })
  assert(texts["internal.build.same"] == string.rep("c", 16), texts["internal.build.same"])
  local row = "internal.build.moved " .. string.rep("a", 16) .. "\t4,5\n" ..
    "internal.build.same " .. string.rep("c", 16) .. "\t1,2\n" ..
    "core/a.c -\t9\n" .. "core/b.c\t8\n" ..
    "internal.build.old\t3\n"
  local hits: mut {string:mut {integer:boolean}} = {}
  local stale: mut {string:string} = {}
  local kept = test.decode_hits(row, hits, texts, stale)
  assert(hits["internal.build.moved"] == nil, "a module numbered in another text is credited no line")
  local same = assert(hits["internal.build.same"], "a module of the same text is credited")
  assert(same[1] == true and same[2] == true)
  assert(assert(hits["core/a.c"])[9] == true and assert(hits["core/b.c"])[8] == true,
    "the core's C is credited as it stands")
  assert(stale["internal.build.moved"] == test_report.other_text and stale["internal.build.same"] == nil, "the moved module is stale")
  assert(hits["internal.build.old"] ~= nil and stale["internal.build.old"] == nil,
    "a path that is no module of this run is no figure's, and folded as it stands")
  -- A row from before rows named their text names a module of this run: stale.
  local before: mut {string:string} = {}
  local _ = test.decode_hits("internal.build.same\t1,2\n", {}, texts, before)
  assert(before["internal.build.same"] == test_report.other_text, "a row naming no text credits no module")
  -- A path may hold a space: only a last word of 16 hex digits (or "-") is a text.
  local spaced = test.identities({ module("suite.he lper", string.rep("d", 64)) })
  local old_spaced: mut {string:string} = {}
  local old_hits: mut {string:mut {integer:boolean}} = {}
  local _ = test.decode_hits("suite.he lper\t3\n", old_hits, spaced, old_spaced)
  assert(old_spaced["suite.he lper"] == test_report.other_text and old_hits["suite.he lper"] == nil and old_hits["suite.he"] == nil,
    "an old row of a path with a space was read as naming a text")
  local new_hits: mut {string:mut {integer:boolean}} = {}
  local _ = test.decode_hits("suite.he lper " .. string.rep("d", 16) .. "\t3\n", new_hits, spaced, {})
  assert(assert(new_hits["suite.he lper"])[3] == true, "a row of a path with a space naming its text is credited")
  assert(kept == row, "the row is kept as written, so a run standing on it drops the same lines: " .. kept)
  -- A share keeps no line of the core's C another project owns.
  local unowned_kept = test.decode_hits(row, {}, texts, {}, { ["core/a.c"] = {}, ["core/b.c"] = {} })
  assert(unowned_kept:find("core/", 1, true) == nil and unowned_kept:find("internal.build.moved", 1, true) ~= nil, unowned_kept)
end

--- A pure store's import is reported by instruction, and its row keeps the
--- ordinals, named by the module's stripped bytecode, not the lines this run
--- placed them at: a comment above them later moves the lines and not the
--- key, and a run standing on the row places each ordinal at the line its own
--- text has it on, so the module is credited and not stale. The row names no
--- text, so a decoder that reads a row's numbers as lines (an older tool's,
--- or the line path here, given no bytecode) drops it as of another text and
--- never credits an ordinal as a line. An ordinal the run cannot place is
--- dropped, and the module named stale with why.
local function test_a_standing_rows_ordinals_are_placed_at_the_lines_of_this_runs_text()
  local base = lua_tail.ordinal_base
  local text, code = string.rep("d", 16), string.rep("c", 16)
  local reported: {integer:boolean} = { [base + 1] = true, [base + 3] = true }
  local placed: {integer:boolean} = { [4] = true, [9] = true }
  local hits: mut {string:mut {integer:boolean}} = {}
  local codes = { ["internal.build.lib"] = code }
  local row = test.take_hits(hits, {}, {}, {}, { ["internal.build.lib"] = reported, ["internal.build.lib_test"] = { [2] = true } },
    { ["internal.build.lib"] = text, ["internal.build.lib_test"] = text }, { ["internal.build.lib"] = placed }, codes)
  assert(row == "internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 3) .. "\n" ..
      "internal.build.lib_test " .. text .. "\t2\n", row)
  local folded = assert(hits["internal.build.lib"], "the placed lines are not folded")
  assert(folded[4] == true and folded[9] == true and folded[base + 1] == nil, "the run's figure holds an ordinal")
  -- With no bytecode to name, the row keeps the lines placed, under the module's text.
  local plain = test.take_hits({}, {}, {}, {}, { ["internal.build.lib"] = reported }, { ["internal.build.lib"] = text },
    { ["internal.build.lib"] = placed })
  assert(plain == "internal.build.lib " .. text .. "\t4,9\n", plain)
  -- Later, a comment above the module's code: its text is another, its instructions one line lower.
  local now = { ["internal.build.lib"] = string.rep("e", 16) }
  local function lines_of(path: string): {integer}?, string
    if path == "internal.build.lib" then return { 5, 5, 10 }, "" end
    return nil, "no module of the projection"
  end
  local credited: mut {string:mut {integer:boolean}} = {}
  local stale: mut {string:string} = {}
  local kept = test.decode_hits(row, credited, now, stale, nil, lines_of, codes)
  local lib = assert(credited["internal.build.lib"], "a standing row's ordinals are credited no line")
  assert(lib[5] == true and lib[10] == true and lib[4] == nil and lib[9] == nil, "an ordinal is not placed at this run's line")
  assert(stale["internal.build.lib"] == nil, "a module whose ordinals were all placed is stale")
  assert(kept == row, kept)
  -- The line path, which an older tool's decoder is: the row names another text than the module's, even where
  -- the text is unchanged, so it is dropped as such and no ordinal is credited as a line.
  local lined: mut {string:mut {integer:boolean}} = {}
  local lined_stale: mut {string:string} = {}
  local _ = test.decode_hits(row, lined, { ["internal.build.lib"] = text }, lined_stale, nil, lines_of)
  assert(lined["internal.build.lib"] == nil and lined_stale["internal.build.lib"] == test_report.other_text,
    "a row of ordinals was read as lines")
  -- One past the instructions, or with nothing to place it by, is dropped, never put on a line, and why is said.
  local past: mut {string:mut {integer:boolean}} = {}
  local past_stale: mut {string:string} = {}
  local _ = test.decode_hits("internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 4) .. "\n",
    past, now, past_stale, nil, lines_of, codes)
  local some = assert(past["internal.build.lib"])
  local count = 0
  for _ in pairs(some) do
    count = count + 1
  end
  assert(some[5] == true and count == 1, "an ordinal past the instructions was credited")
  assert(past_stale["internal.build.lib"] == "were not placed at its lines: instruction 4 is past the module's 3",
    past_stale["internal.build.lib"])
  local gone: mut {string:mut {integer:boolean}} = {}
  local gone_stale: mut {string:string} = {}
  local _ = test.decode_hits(row, gone, now, gone_stale, nil, function(_: string): {integer}?, string
    return nil, "no module of the projection"
  end, codes)
  assert(gone["internal.build.lib"] == nil and gone_stale["internal.build.lib"] == "were not placed at its lines: no module of the " ..
      "projection", gone_stale["internal.build.lib"])
end

--- The rows of a suite hold the lines every test hits of the modules every test loads once a test, so the run that
--- stands on them folds each line it has met without reading it again, and is left what reading it left: the hits,
--- and why a module is stale, the last line folded deciding as it does where every line is read.
local function test_a_line_of_hits_met_again_is_folded_once_and_leaves_what_it_left()
  local code, text = string.rep("c", 16), string.rep("d", 16)
  local now = { ["internal.build.lib"] = string.rep("e", 16), ["internal.build.moved"] = text }
  local codes = { ["internal.build.lib"] = code }
  local asked = 0
  local function lines_of(_: string): {integer}?, string
    asked = asked + 1
    return { 5, 5, 10 }, ""
  end
  local base = lua_tail.ordinal_base
  local placed = "internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 3) .. "\n"
  local past = "internal.build.lib " .. code .. "\t" .. tostring(base + 4) .. "\n"
  local other = "internal.build.moved " .. string.rep("a", 16) .. "\t4\n"
  local rows = { placed .. other, past, placed .. other, placed }
  local function decoded(folded?: test.Folded): {string:mut {integer:boolean}}, {string:string}, {string}
    local hits: mut {string:mut {integer:boolean}} = {}
    local stale: mut {string:string} = {}
    local kept: mut {string} = {}
    for _, row in ipairs(rows) do
      kept[#kept + 1] = test.decode_hits(row, hits, now, stale, nil, lines_of, codes, folded)
    end
    return hits, stale, kept
  end
  local hits, stale, kept = decoded()
  assert(asked == 4, "each line of an import's ordinals asks for its lines: " .. tostring(asked))
  asked = 0
  local once_hits, once_stale, once_kept = decoded({})
  assert(asked == 2, "a line met again was read again: " .. tostring(asked))
  local lib, once_lib = assert(hits["internal.build.lib"]), assert(once_hits["internal.build.lib"])
  assert(lib[5] == true and lib[10] == true and once_lib[5] == true and once_lib[10] == true)
  assert(hits["internal.build.moved"] == nil and once_hits["internal.build.moved"] == nil)
  -- The line placed whole is folded after the one past the module's instructions, and leaves nothing: what that one
  -- left stays, as where both are read.
  assert(stale["internal.build.lib"] == "were not placed at its lines: instruction 4 is past the module's 3", stale["internal.build.lib"])
  assert(once_stale["internal.build.lib"] == stale["internal.build.lib"] and once_stale["internal.build.moved"] == test_report.other_text and
      stale["internal.build.moved"] == test_report.other_text, once_stale["internal.build.lib"])
  for index, row in ipairs(rows) do
    assert(kept[index] == row and once_kept[index] == row, "a row is kept as written: " .. tostring(index))
  end
  -- A line that left a module stale says so again where another line of the path has said otherwise since.
  local again: mut {string:string} = {}
  local folded: test.Folded = {}
  local _ = test.decode_hits(other, {}, now, again, nil, lines_of, codes, folded)
  again["internal.build.moved"] = "another line's word"
  local _ = test.decode_hits(other, {}, now, again, nil, lines_of, codes, folded)
  assert(again["internal.build.moved"] == test_report.other_text, again["internal.build.moved"])
end

--- A working database holding the executable lines `1..lines` of one module, and the module's hits of every other
--- line of them and of two lines it does not have.
local function coverage_of(lines: integer): Sqlite.Handle, {string:{integer:boolean}}
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  local numbers: mut {string} = {}
  local hit: mut {integer:boolean} = { [lines + 1] = true, [lines + 7] = true }
  for line = 1, lines do
    numbers[line] = tostring(line)
    if line % 2 == 1 then hit[line] = true end
  end
  assert(db:run("INSERT INTO executable (source_hash, lines) VALUES ('h', ?1)",
    { { text = table.concat(numbers, " ") } }))
  return db, { ["internal.build.lib"] = hit }
end

--- Writes the coverage of [`coverage_of`]'s module for the run `run`, returning the lines hit and the lines written.
local function write_module(db: Sqlite.Handle, hits: {string:{integer:boolean}}, run: integer): integer, integer
  local wrote = assert(test.write_module_coverage(db,
    function(visit: function(string, string): boolean, string): boolean, string
      return visit("internal.build.lib", "h")
    end,
    function(path: string): string return path .. ": its lines are not kept" end, hits, run))
  return wrote.hit, wrote.lines
end

--- A module's coverage is a row for each executable line, hit where a test hit it, and the counts returned are of
--- those rows: a line hit that the module does not have is no row and is not counted.
local function test_a_modules_coverage_counts_the_rows_written_and_those_hit()
  local db, hits = coverage_of(9)
  assert(db:exec("INSERT INTO coverage (ran_at_ns, path, line, hit) VALUES (7, 'core/a.c', 1, 1), (6, 'internal.build.lib', 1, 1)"))
  local hit, lines = write_module(db, hits, 7)
  assert(hit == 5 and lines == 9, tostring(hit) .. " of " .. tostring(lines))
  local rows = assert(assert(db:rows(
    "SELECT count(*), sum(hit), group_concat(line, ' ') FROM coverage WHERE ran_at_ns = 7 AND path = 'internal.build.lib' AND hit = 1"))[1]):as_texts()
  assert(rows[1] == "5" and rows[2] == "5" and rows[3] == "1 3 5 7 9", table.concat(rows, "|"))
  assert(db:close())
end

--- Four times the lines of a module cost about four times the time to write, and not sixteen: counting the lines hit
--- by spreading the module's lines again for each of them did.
local function test_four_times_a_modules_lines_cost_about_four_times_to_write()
  local small, small_hits = coverage_of(1000)
  local large, large_hits = coverage_of(4000)
  local run = 0
  local ok, why = Speed.within(function()
    run = run + 1
    local _, _ = write_module(small, small_hits, run)
  end, function()
    run = run + 1
    local _, _ = write_module(large, large_hits, run)
  end, 10)
  assert(ok, "four times the lines " .. why)
  assert(small:close())
  assert(large:close())
end

--- A test's row holds the modules of its load, then those of its test, each in the order of their paths, whatever
--- order the worker's tables give them in: the row is kept and shared as written.
local function test_a_row_of_hits_holds_its_modules_in_the_order_of_their_paths()
  local text = string.rep("d", 16)
  local texts = { ["internal.build.a"] = text, ["internal.build.b"] = text, ["internal.build.c"] = text, ["internal.build.a.z"] = text }
  local row = test.take_hits({}, {}, {}, {},
    { ["internal.build.c"] = { [1] = true }, ["internal.build.a"] = { [2] = true }, ["internal.build.b"] = { [3] = true }, ["internal.build.a.z"] = { [4] = true } },
    texts) .. test.take_hits({}, {}, {}, {}, { ["internal.build.b"] = { [9] = true }, ["internal.build.a"] = { [8] = true } }, texts)
  assert(row == "internal.build.a " .. text .. "\t2\n" .. "internal.build.a.z " .. text .. "\t4\n" .. "internal.build.b " .. text .. "\t3\n" ..
      "internal.build.c " .. text .. "\t1\n" .. "internal.build.a " .. text .. "\t8\n" .. "internal.build.b " .. text .. "\t9\n", row)
end

--- The hits of `files` modules of `lines` lines each, none of them a file that turns on the processor.
local function module_hits(files: integer, lines: integer): {string:{integer:boolean}}
  local hits: mut {string:mut {integer:boolean}} = {}
  for file = 1, files do
    local per_line: mut {integer:boolean} = {}
    for line = 1, lines do
      per_line[line] = true
    end
    hits["internal.build.module_" .. tostring(file)] = per_line
  end
  return hits
end

--- What the check of the processor's features reads of a worker's hits is the lines of the files that turn on the
--- processor, from its load and from its test, and it says of them what it says of every line the worker ran.
local function test_the_feature_check_reads_the_lines_of_the_files_that_turn_on_the_processor()
  local reaches: {dispatch_sites.Reach} = {
    { key = "core/crypto.c:aes", path = "core/crypto.c", lines = { 10, 11 }, why = "chooses AES by the processor" },
    { key = "core/crypto.c:sha", path = "core/crypto.c", lines = { 40 }, why = "chooses SHA by the processor" },
    { key = "core/vector.c:dot", path = "core/vector.c", lines = { 7 }, why = "chooses a dot product by the processor" },
  }
  local loading: mut {string:{integer:boolean}} = { ["core/crypto.c"] = { [3] = true, [11] = true }, ["internal.build.lib"] = { [10] = true } }
  local ran: mut {string:{integer:boolean}} = { ["core/crypto.c"] = { [40] = true }, ["core/other.c"] = { [7] = true } }
  local reached = test.reached(reaches, loading, ran)
  local crypto = assert(reached["core/crypto.c"])
  assert(crypto[3] == true and crypto[11] == true and crypto[40] == true, "a line of the load or of the test was left out")
  assert(reached["internal.build.lib"] == nil and reached["core/other.c"] == nil and reached["core/vector.c"] == nil,
    "a file that turns on nothing, or that the worker did not run, was read")
  local whole: mut {string:{integer:boolean}} = { ["core/crypto.c"] = { [3] = true, [11] = true, [40] = true },
    ["internal.build.lib"] = { [10] = true }, ["core/other.c"] = { [7] = true } }
  local said = dispatch_sites.failure(reaches, reached)
  assert(said == dispatch_sites.failure(reaches, whole) and said:find("core/crypto.c:aes", 1, true) ~= nil and
      said:find("core/crypto.c:sha", 1, true) ~= nil and said:find("core/vector.c", 1, true) == nil, said)
  assert(dispatch_sites.failure(reaches, test.reached(reaches, { ["internal.build.lib"] = { [10] = true } }, {})) == "")
end

--- Four times the modules a worker loaded cost the check no more: it folded every line of every one of them, for
--- each test, to read the lines of a few files of C.
local function test_the_feature_check_costs_no_more_for_the_modules_a_worker_loaded()
  local reaches: {dispatch_sites.Reach} = { { key = "core/crypto.c:aes", path = "core/crypto.c", lines = { 10 }, why = "" } }
  local few, many = module_hits(100, 200), module_hits(400, 200)
  local ok, why = Speed.within(function()
    local _ = test.reached(reaches, few, few)
  end, function()
    local _ = test.reached(reaches, many, many)
  end, 2)
  assert(ok, "four times the modules loaded " .. why)
end

--- The first progress line of a run that names the longest-running tests
--- points at where every test's time is; the later ones do not.
local function test_the_first_longest_running_line_says_where_every_tests_time_is()
  local first = test.longest_detail("a 31 s", false)
  assert(first:find("^longest running: a 31 s; every test's time: cosmic sql %-%-build \"select ") ~= nil, first)
  assert(first:find("from runs order by elapsed_ns desc", 1, true), first)
  assert(test.longest_detail("a 61 s", true) == "longest running: a 61 s")
end

--- A run past its deadline names its slowest tests, slowest first, ties by id, at most as many as asked.
local function test_the_slowest_tests_come_first_and_as_many_as_asked()
  local got = test.slowest({ ["a.tl t"] = 2500000000, ["b.tl u"] = 12340000000, ["c.tl v"] = 2500000000 }, 2)
  assert(got == "b.tl u 12.3 s, a.tl t 2.5 s", got)
  assert(test.slowest({}, 5) == "")
end

--- `--shard I/N` names one of N shares, from 1; nothing else does.
local function test_a_shard_is_one_of_n_shares_from_one()
  local shard = assert(test.shard("2/3"))
  assert(shard.index == 2 and shard.count == 3)
  shard = assert(test.shard("1/1"))
  assert(shard.index == 1 and shard.count == 1)
  for _, text in ipairs({ "0/2", "3/2", "1/0", "2", "/2", "1/", "-1/2", "1.5/2",
      "1/2/3", " 1/2", "99999999999999999999/99999999999999999999" }) do
    local refused, why = test.shard(text)
    assert(refused == nil and why:find("--shard must be I/N", 1, true) ~= nil, text)
  end
end

--- The N shares of one run's tests hold each test once, whatever order
--- they come in, spread every module's tests across them, and hold
--- about as many each. A test's share turns on its own id alone: a
--- test added moves no other test to another share, so a share of a
--- merge-queue entry holds the tests the same share of its base did.
local function test_the_shares_deal_each_test_once()
  local ids: mut {string} = {}
  for module = 1, 5 do
    for name = 1, module * 60 do
      ids[#ids + 1] = string.format("m%d test_%03d", module, name)
    end
  end
  local reversed: mut {string} = {}
  for i = #ids, 1, -1 do
    reversed[#reversed + 1] = support.nth(ids, i)
  end
  local added: mut {string} = { "m0 test_added" }
  for _, id in ipairs(ids) do
    added[#added + 1] = id
  end
  for count = 1, 4 do
    local held: mut {string:integer} = {}
    local sizes: mut {integer} = {}
    for index = 1, count do
      local dealt = test.dealt(ids, { index = index, count = count })
      local again = test.dealt(reversed, { index = index, count = count })
      local more = test.dealt(added, { index = index, count = count })
      local size = 0
      local modules: mut {string:boolean} = {}
      for id in pairs(dealt) do
        assert(again[id] == true, id .. " is dealt by the order the ids came in")
        assert(more[id] == true, id .. " moved to another share when a test was added")
        held[id] = (held[id] or 0) + 1
        size = size + 1
        modules[assert(id:match("^(%S+)"), id .. " names a module")] = true
      end
      for id in pairs(again) do
        assert(dealt[id] == true, id)
      end
      sizes[#sizes + 1] = size
      -- m1's sixty tests reach every share.
      assert(modules.m1, "share " .. tostring(index) .. " of " .. tostring(count) .. " holds none of m1") -- checked: map_field
    end
    for _, id in ipairs(ids) do
      assert(held[id] == 1, id .. " is in " .. tostring(held[id]) .. " of " .. tostring(count) .. " shares")
    end
    table.sort(sizes)
    -- 900 tests: each share within a fifth of an even deal.
    local even = #ids // count
    assert(support.nth(sizes, 1) >= even * 4 // 5 and support.nth(sizes, #sizes) <= even * 6 // 5,
      "shares of " .. tostring(count) .. " are uneven: " .. tostring(support.nth(sizes, 1)) .. " to " ..
        tostring(support.nth(sizes, #sizes)))
  end
end

--- The census says a key's harness parts as one word, which a report
--- compares whole (ci/report.tl) and reads as the rest of a
--- part, up to a space: two bumps of the epoch from one count say
--- a moved harness, as another timeout does.
local function test_the_census_says_each_bump_of_the_epoch_apart()
  local word = test_key.harness_word("8-072f7458", Clock.seconds(30))
  assert(word == "e8-072f7458-t" .. tostring(Clock.seconds(30)), word)
  assert(word:match("^%S+$") ~= nil and not word:find("[,;]"), word)
  assert(test_key.harness_word("8-3f9c2a1b", Clock.seconds(30)) ~= word, "two bumps from one count")
  assert(test_key.harness_word("8-072f7458", Clock.seconds(60)) ~= word, "another timeout")
end

local function test_a_selector_can_name_one_test_of_one_module()
  local path, file = "internal.build.test_test", "internal/build/test_test.tl"
  assert(test.selects("internal/build/test_test.tl:test_a", path, file, "test_a"))
  assert(test.selects("./internal/build/test_test.tl:test_a", path, file, "test_a"))
  assert(test.selects("internal.build.test_test:test_a", path, file, "test_a"))
  assert(not test.selects("internal/build/test_test.tl:test_a", path, file, "test_b"))
  assert(not test.selects("internal/build/test_test.tl:test_a", path, file, "test_ab"))
  assert(test.selects("internal/build/test_test.tl", path, file, "test_b"))
  -- A named test is looked for in one module, never under a directory.
  assert(not test.matches("build:test_a", path, file))
  assert(not test.matches(".:test_a", path, file))
  assert(test.matches("internal/build/test_test.tl:test_a", path, file))
  assert(test.selects("cosmic/hash_example.tl:hex_sha256", "cosmic.hash_example",
    "cosmic/hash_example.tl", "hex_sha256"))
  assert(test.selects("cosmic/hash_example.tl:Example.hex_sha256", "cosmic.hash_example",
    "cosmic/hash_example.tl", "hex_sha256"))
  assert(not test.selects("cosmic/hash_example.tl:Example.hex_sha256",
    "cosmic.hash_example", "cosmic/hash_example.tl", "digest"))
end

local function test_only_a_name_after_the_last_colon_names_a_test()
  assert(test.selects("a:b/c_test.tl:test_a", "a:b.c_test", "a:b/c_test.tl", "test_a"))
  assert(not test.selects("a:b/c_test.tl:test_a", "a:b.c_test", "a:b/c_test.tl", "test_b"))
  -- Anything else after the last `:` leaves the selector a path whole:
  -- each one selects the module it spells, and not another's.
  for _, whole in ipairs({ "C:\\dir\\x_test.tl", "a:b/c_test.tl", ":test_a",
      "x_test.tl:", "x_test.tl:Other.a", "x_test.tl:1a" }) do
    assert(test.selects(whole, "x_test", whole, "test_a"), whole)
    assert(not test.matches(whole, "x_test", "x_test.tl"), whole)
  end
end

local function test_a_refused_name_is_shown_the_nearest_names_first()
  local near = test.nearest("test_rows", { "test_b", "test_rows_escaped", "test_a",
    "test_row" })
  assert(table.concat(near, " ") == "test_rows_escaped test_row test_a test_b",
    table.concat(near, " "))
  local many: mut {string} = {}
  for i = 1, 12 do
    many[i] = string.format("test_%02d", i)
  end
  near = test.nearest("test_12x", many)
  assert(#near == 10 and near[1] == "test_12" and near[2] == "test_10", near[2])
end

--- `string.dump` of the Lua `source`, as a module's bytecode is stored.
local function dumped(source: string, strip: boolean): string
  return string.dump(assert(load(source)), strip) -- checked: not_assignable
end

--- The harness's digest, which every key holds, is what a worker runs and
--- the code that makes and reads a key, each by its bytecode stripped of
--- debug information; a closure store's address is salted by what writes
--- it and what that requires, by source and bytecode. So an edit to how a
--- key is computed, to how a verdict is looked up under one or kept
--- (internal.build.test_key) moves the digest when it changes the bytecode, and a
--- comment's does not; so does one to the worker, to the plan of its
--- sandbox or to cosmic's main, and one to the store's writer, its schema
--- or a module they require moves the address. One to a module of none of
--- them moves neither: not one to the runner (internal.build.test) or the types it
--- shares with the key's code (internal.build.test_state), nor one to
--- cosmic.removed, which a test is keyed by
--- only where its closure holds it, nor one to
--- cmd.cosmic.dispatch, or to what only it requires, since cosmic's main
--- starts a worker ahead of it (cmd/cosmic/main.tl), nor one to the
--- projection's writer, whose edits reach a store only through the rows
--- and orderings its address digests (internal/build/closure_store_test.tl holds
--- that), nor internal.build.harness_epoch, which every key holds beside the digest.
local function test_the_harness_holds_what_a_worker_runs_and_what_keys_it()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE modules (path TEXT, kind TEXT, source_hash BLOB, " ..
      "bytecode BLOB); CREATE TABLE imports (path TEXT, requires TEXT)"))
  local key_code = { "internal.build.test_key", "internal.build.stamp", "internal.build.declared_key", "internal.build.shared_verdicts",
    "internal.build.artifact", "internal.build.bind", "internal.build.harness_epoch", "internal.build.host_requires",
    "internal.build.host_names", "internal.build.lua_tail" }
  local imports: {{string}} = {
    { "internal.build.declared_key", "internal.build.artifact" }, { "internal.build.declared_key", "cosmic.fs" },
    { "internal.build.shared_verdicts", "internal.build.bind" }, { "internal.build.test_key", "internal.build.importer" },
    { "internal.build.test_key", "internal.build.harness_epoch" }, { "internal.build.test_key", "internal.build.test_report" },
    { "internal.build.test", "internal.build.test_key" },
    { "internal.build.shared_verdicts", "internal.build.harness_epoch" },
    { "internal.build.closure_store", "internal.build.schema" }, { "internal.build.closure_store", "cosmic.sqlite" },
    { "internal.build.shared_verdicts", "cosmic.sqlite" }, { "cosmic.sqlite", "cosmic.sys" },
    { "internal.build.host_requires", "internal.build.host_names" },
  }
  for _, row in ipairs(imports) do
    assert(db:run("INSERT INTO imports VALUES (?, ?)", { { text = row[1] }, { text = row[2] } }))
  end
  local others = { "internal.build.test_sandbox", "internal.build.test_policy",
    "internal.build.caches", "internal.build.zig_caches",
    "cosmic.child", "cosmic.child.hold", "cosmic.sandbox", "cosmic.sandbox.policy",
    "internal.build.closure_store", "internal.build.writer",
    "internal.build.test_report", "internal.build.schema", "internal.build.importer", "internal.build.syntax_analyzer", "cosmic.removed",
    "cosmic.sqlite", "cosmic.sys", "internal.build.test", "internal.build.test_state" }
  -- Each module's bytecode names what it requires, as a require by
  -- value leaves the name among its constants ([`test_key.value_imports`]).
  local named_in: mut {string:string} = {}
  for _, row in ipairs(imports) do
    named_in[support.nth(row, 1)] = (named_in[support.nth(row, 1)] or "") .. " " .. support.nth(row, 2)
  end
  local function set(name: string, source: string, bytecode: string)
    assert(db:run("DELETE FROM modules WHERE path = ?", { { text = name } }))
    assert(db:run("INSERT INTO modules VALUES (?, ?, ?, deflate(?))", { { text = name },
      { text = if name == "cmd.cosmic.main" then "main" else "module" end },
      { blob = Hash.hex_sha256(source) },
      { blob = dumped("return " .. string.format("%q", bytecode .. (named_in[name] or "")), false) } }))
  end
  for _, list in ipairs({ worker.loads, key_code, others }) do
    for _, name in ipairs(list) do
      set(name, "return 'a key'\n", "bytecode")
    end
  end
  -- A digest to each module the harness holds, and none else.
  local function each_named(modules: {string:string}, names: {string})
    local named: mut {string:boolean} = {}
    for _, name in ipairs(names) do
      named[name] = true
      assert(modules[name] ~= nil, name .. " has no digest of its own")
    end
    for name in pairs(modules) do
      assert(named[name] == true, name .. " is none of `names`")
    end
  end
  local before = assert(test_key.harness(db))
  each_named(before.modules, before.names)
  local function moves(name: string, source: string, bytecode: string): string
    set(name, source, bytecode)
    local edited = assert(test_key.harness(db))
    set(name, "return 'a key'\n", "bytecode")
    each_named(edited.modules, edited.names)
    local moved = false
    for other, digest in pairs(before.modules) do
      if edited.modules[other] ~= digest then
        assert(other == name, "an edit to " .. name .. " moved " .. other .. "'s digest")
        moved = true
      end
    end
    return (if moved then "harness" else "" end) ..
      (if edited.store_salt ~= before.store_salt then "store" else "" end)
  end
  local commented = "-- a comment, and a blank line after it\n\nreturn 'a key'\n"
  local function edited(name: string): string return moves(name, commented, "bytecode") end
  -- What the compiler made differently of a module's source.
  local function recompiled(name: string): string
    return moves(name, "return 'a key'\n", "other bytecode")
  end
  -- A comment moves no digest of the harness, whose bytecode is the same; another bytecode does.
  for _, name in ipairs({ "internal.build.test_key", "internal.build.stamp", "internal.build.declared_key", "internal.build.shared_verdicts",
      "internal.build.artifact", "internal.build.test_worker", "internal.build.test_sandbox", "internal.build.test_policy",
      "cmd.cosmic.main", "internal.build.confine", "internal.build.lua_tail",
      "internal.build.test_inputs", "cosmic.test", "internal.build.host_requires", "internal.build.host_names",
      "internal.build.caches", "internal.build.zig_caches" }) do
    assert(edited(name) == "", name .. " moved " .. edited(name))
    assert(recompiled(name) == "harness", name .. " recompiled moved " .. recompiled(name))
  end
  -- The runner is none of it: internal.build.test requires the key's code and the types
  -- they share, and an edit to it moves no digest.
  for _, name in ipairs({ "internal.build.importer", "internal.build.syntax_analyzer", "internal.build.writer",
      "internal.build.harness_epoch", "internal.build.test_report", "cosmic.removed", "internal.build.test",
      "internal.build.test_state" }) do
    assert(edited(name) == "", name .. " moved " .. edited(name))
  end
  for _, name in ipairs({ "cmd.cosmic.dispatch", "internal.build.clock", "internal.build.exit_status", "cmd.cosmic.cli",
      "cosmic.flags" }) do
    assert(edited(name) == "", name .. " moved " .. edited(name))
  end
  -- The writer's closure, what cosmic.sqlite requires among it: an
  -- edit to how it binds a blob can change a store's bytes while every
  -- row's digest stays. The key's code requires cosmic.sqlite too
  -- (internal.build.shared_verdicts), and with it what it requires.
  for _, name in ipairs({ "internal.build.closure_store", "internal.build.schema" }) do
    assert(edited(name) == "store", name .. " moved " .. edited(name))
  end
  for _, name in ipairs({ "cosmic.sqlite", "cosmic.sys" }) do
    assert(edited(name) == "store", name .. " moved " .. edited(name))
    assert(recompiled(name) == "harnessstore", name .. " recompiled moved " .. recompiled(name))
  end
  -- internal.build.bind reads the shared verdicts' rows; a closure store's writer
  -- binds its own.
  assert(edited("internal.build.bind") == "" and recompiled("internal.build.bind") == "harness",
    "internal.build.bind moved " .. edited("internal.build.bind"))
  -- What the compiler made of the same source moves each that holds it:
  -- a compiler whose codegen moved can change what a worker runs.
  local again = moves("cosmic.sqlite", "return 'a key'\n", "other bytecode")
  assert(again == "harnessstore", "a recompile moved " .. again)
  again = moves("internal.build.test_key", "return 'a key'\n", "other bytecode")
  assert(again == "harness", "a recompile moved " .. again)
  assert(moves("internal.build.test", "return 'a key'\n", "other bytecode") == "")
  assert(moves("internal.build.writer", "return 'a key'\n", "other bytecode") == "")
  assert(moves("internal.build.test_report", "return 'a key'\n", "other bytecode") == "")
  -- The harness's modules are named, and those it runs apart.
  local named: mut {string:boolean} = {}
  for _, name in ipairs(before.names) do
    named[name] = true
  end
  assert(named["internal.build.caches"] == true and named["internal.build.zig_caches"] == true and named["internal.build.test_key"] == true and
      named["internal.build.test"] == nil and named["internal.build.test_state"] == nil and
      named["internal.build.harness_epoch"] ~= true and named["internal.build.test_report"] ~= true)
  local runs: mut {string:boolean} = {}
  for _, name in ipairs(before.runs) do
    runs[name] = true
  end
  assert(runs["internal.build.test_sandbox"] == true and runs["internal.build.test_policy"] == true and runs["internal.build.test_worker"] == true and
      runs["internal.build.test_key"] ~= true)
  -- A module that makes a key and that the binary does not carry fails
  -- the harness, naming it.
  assert(db:exec("DELETE FROM modules WHERE path = 'internal.build.artifact'"))
  local none, why = test_key.harness(db)
  assert(none == nil and why:find("internal.build.artifact", 1, true) ~= nil, why)
  set("internal.build.artifact", "return 'a key'\n", "bytecode")
  -- So does one the store's writer requires.
  assert(db:exec("DELETE FROM modules WHERE path = 'cosmic.sqlite'"))
  none, why = test_key.harness(db)
  assert(none == nil and why:find("cosmic.sqlite", 1, true) ~= nil, why)
  local _, _ = db:close()
end

--- The key's code is walked over the requires each module makes by
--- value, as its bytecode names them: a `local type` require, which
--- Teal erases, leaves what it names out of the harness, and a require
--- inside a function keeps it in. cosmic.child and cosmic.sandbox are held
--- alone, their own requires not walked.
local function test_the_harness_walks_the_key_code_by_value()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE modules (path TEXT, kind TEXT, source_hash BLOB, " ..
      "bytecode BLOB); CREATE TABLE imports (path TEXT, requires TEXT)"))
  local sources: {string:string} = {
    ["internal.build.declared_key"] = 'local function later() return require("internal.build.artifact") end\n' ..
      'return later\n',
    ["internal.build.shared_verdicts"] = 'return require("cosmic.sqlite")\n',
    ["cosmic.child"] = 'return require("cosmic.time")\n',
  }
  local function add(name: string)
    local source = sources[name] or "return 1\n"
    assert(db:run("INSERT INTO modules VALUES (?, ?, ?, deflate(?))", { { text = name },
      { text = if name == "cmd.cosmic.main" then "main" else "module" end },
      { blob = Hash.hex_sha256(source) },
      { blob = dumped(source, true) } }))
  end
  for _, name in ipairs(worker.loads) do
    add(name)
  end
  for _, name in ipairs({ "internal.build.test_key", "internal.build.stamp", "internal.build.declared_key", "internal.build.shared_verdicts",
      "internal.build.host_requires", "internal.build.artifact", "internal.build.test_sandbox", "internal.build.test_policy",
      "internal.build.caches", "internal.build.zig_caches", "internal.build.closure_store", "internal.build.schema", "internal.build.lua_tail",
      "cosmic.child", "cosmic.child.hold", "cosmic.sandbox", "cosmic.sandbox.policy", "cosmic.time", "cosmic.sqlite", "cosmic.stream" }) do
    add(name)
  end
  -- internal.build.declared_key's edge to cosmic.stream is a `local type` one.
  for _, row in ipairs({ { "internal.build.declared_key", "cosmic.stream" },
      { "internal.build.declared_key", "internal.build.artifact" },
      { "internal.build.shared_verdicts", "cosmic.sqlite" },
      { "cosmic.child", "cosmic.time" } }) do
    assert(db:run("INSERT INTO imports VALUES (?, ?)",
      { { text = row[1] }, { text = row[2] } }))
  end
  local found = assert(test_key.harness(db))
  local _, _ = db:close()
  local named: mut {string:boolean} = {}
  for _, name in ipairs(found.names) do
    named[name] = true
  end
  assert(named["internal.build.artifact"] == true and named["cosmic.sqlite"] == true and named["cosmic.child"] == true)
  assert(named["cosmic.stream"] ~= true and named["cosmic.time"] ~= true)
end

--- A run keeps the coverage of the newest ten runs and drops that of the
--- rest, with the `test_runs` row nothing refers to any more.
local function test_coverage_is_kept_for_the_newest_ten_runs_only()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  for run = 1, 13 do
    assert(db:exec("INSERT INTO test_runs (ran_at_ns) VALUES (" .. tostring(run) .. ")"))
    assert(db:exec("INSERT INTO coverage (ran_at_ns, path, line, hit) VALUES (" .. tostring(run) ..
        ", 'a', 1, 1), (" .. tostring(run) .. ", 'a', 2, 0)"))
  end
  assert(test.prune_history(db, 100))
  local kept = assert(assert(db:rows(
    "SELECT min(ran_at_ns), max(ran_at_ns), count(DISTINCT ran_at_ns), count(*) FROM coverage"))[1]):as_texts()
  assert(kept[1] == "4" and kept[2] == "13" and kept[3] == "10" and kept[4] == "20",
    "coverage kept: " .. table.concat(kept, " "))
  local runs = assert(assert(db:rows("SELECT count(*), min(ran_at_ns) FROM test_runs"))[1]):as_texts()
  assert(runs[1] == "10" and runs[2] == "4", "test_runs kept: " .. table.concat(runs, " "))
  assert(db:close())
end

--- A run keeps each test's newest ten failures, whatever another test's
--- count.
local function test_failures_keep_each_tests_newest_ten()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  assert(test.record_failure(db, "a_test", "test_x", "boom", 1, "k", 1))
  for at = 2, 30 do
    assert(test.record_failure(db, "a_test", "test_y", "again", at, "k", at))
  end
  assert(test.prune_history(db, 100))
  local kept = assert(db:rows(
    "SELECT test, count(*), min(ran_at_ns), max(ran_at_ns) FROM failures GROUP BY test ORDER BY test"))
  assert(#kept == 2, "failures kept of " .. tostring(#kept) .. " tests")
  local x, y = assert(kept[1]):as_texts(), assert(kept[2]):as_texts()
  assert(table.concat(x, " ") == "test_x 1 1 1", "test_x kept: " .. table.concat(x, " "))
  assert(table.concat(y, " ") == "test_y 10 21 30", "test_y kept: " .. table.concat(y, " "))
  assert(db:close())
end

--- A module that declares loopback addresses requires `loopback` without
--- writing it, once where it writes it too; one that declares none, or
--- no policy at all, requires only what it writes.
local function test_declared_loopback_addresses_require_loopback()
  local function requirements(network: mut {string}, requires: mut {string}, declares: boolean): string
    local declared: PolicyRules.Declared = { line = 1, reads = {}, host = {}, env = {},
      network = network, tool = false, lua = false, nests = false, noexec = false,
      store = false, system = false, caches = {}, requires = requires }
    local m: plans.Module = { path = "net_test", file = "net_test.tl", kind = "test", source = "",
      source_hash = "", requires = {}, tests = { "test_listens" },
      inputs = if declares then declared else nil end }
    return table.concat(test_key.requirements(m), ",")
  end
  assert(requirements({ "127.0.0.1" }, {}, true) == "loopback")
  assert(requirements({ "127.0.0.1" }, { "loopback" }, true) == "loopback")
  assert(requirements({ "127.0.0.1" }, { "root" }, true) == "loopback,root")
  assert(requirements({}, { "root" }, true) == "root")
  assert(requirements({ "127.0.0.1" }, {}, false) == "")
end

--- A named file no test module is (a source with no test file of its own, or a test file that does not exist) is
--- refused naming the tests beside it that most likely test it: those named for it and those that require its module
--- first; a test named only like it where there is neither.
local function test_an_unmatched_file_names_the_tests_beside_it(tmp: string)
  local root = tmp .. "/tree"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/host_names.tl", "return {}\n"))
  assert(Fs.write(root .. "/suite/host_names_parse_test.tl", "local function test_a() assert(true) end\n"))
  assert(Fs.write(root .. "/suite/host_requires_test.tl", "local function test_a() assert(true) end\n"))
  assert(Fs.write(root .. "/suite/probes_test.tl",
    'local names = require("suite.host_names")\nlocal function test_a() assert(names) end\n'))
  assert(Fs.write(root .. "/suite/hostile_test.tl", "local function test_a() assert(true) end\n"))
  local near = table.concat(test.near("suite/host_names_test.tl", root), " ")
  assert(near == "suite/host_names_parse_test.tl suite/probes_test.tl", near)
  assert(table.concat(test.near("suite/host_names.tl", root), " ") == near)
  -- Where nothing is named for it or requires it, the tests that share its first word.
  assert(table.concat(test.near("suite/host_other.tl", root), " ") ==
      "suite/host_names_parse_test.tl suite/host_requires_test.tl")
  assert(#test.near("suite/nothing_like_it_test.tl", root) == 0)
  assert(#test.near("suite/_test.tl", root) == 0, "an empty stem named every test")
  assert(#test.near("suite.host_names", root) == 0, "a module name is no file to look beside")
  for index = 1, 7 do
    assert(Fs.write(root .. "/suite/many_" .. tostring(index) .. "_test.tl", "\n"))
  end
  assert(#test.near("suite/many.tl", root) == 7)
  assert(test.unmatched({ "suite/host_names_test.tl", "nowhere", "suite/many.tl" }, root) ==
      "test: no test module matches: suite/host_names_test.tl (tests nearby: suite/host_names_parse_test.tl, " ..
      "suite/probes_test.tl), nowhere, suite/many.tl (tests nearby: suite/many_1_test.tl, suite/many_2_test.tl, " ..
      "suite/many_3_test.tl, suite/many_4_test.tl, suite/many_5_test.tl and 2 more); name a file, a directory, a " ..
      "module, a test (test_x), or a test of a file (x_test.tl:test_x)")
end
