--- [`internal.build.test_hits`]: a test's row of hits, written, placed and read back.

local type plans = require("internal.build.plans")
local type test_state = require("internal.build.test_state")
local lua_tail = require("internal.build.lua_tail")
local test_report = require("internal.build.test_report")
local worker = require("internal.build.test_worker")
local TestHits = require("internal.build.test_hits")

--- Each line of a row goes to `packed_out` too, packed as the shared verdicts keep it, a run's first as its
--- distance from the line before, and a line packed once is looked up after.
local function test_a_rows_lines_are_packed_once_as_the_shared_verdicts_keep_them()
  local packs: mut {string:string} = {}
  local packed_out: mut {string} = {}
  local texts = { ["internal.build.a"] = "0123abcd" }
  local row = TestHits.take_hits({}, {}, {}, {},
    { ["internal.build.a"] = { [3] = true, [4] = true, [5] = true, [9] = true } },
    texts, nil, nil, nil, packs, packed_out) ..
    TestHits.take_hits({}, {}, {}, {}, { ["internal.build.b"] = { [2] = true } }, texts, nil, nil, nil, packs,
      packed_out)
  assert(row == "internal.build.a 0123abcd\t3+2,9\ninternal.build.b -\t2\n", row)
  local packed = table.concat(packed_out)
  assert(packed == "internal.build.a 0123abcd\t3+2,4\ninternal.build.b -\t2\n", packed)
  packs["internal.build.b -\t2\n"] = "held\n"
  local again: mut {string} = {}
  local _ = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.b"] = { [2] = true } }, texts, nil, nil, nil, packs,
    again)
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
  local row = TestHits.take_hits(hits, { ["core"] = {} }, folded, spelled,
    { ["internal.build.a"] = loaded, ["core"] = { [9] = true } }, texts) ..
    TestHits.take_hits(hits, { ["core"] = {} }, folded, spelled, { ["internal.build.a"] = { [7] = true } }, texts)
  assert(row == "internal.build.a 0123abcd\t1,3\ninternal.build.a 0123abcd\t7\n", row)
  local taken = assert(hits["internal.build.a"], "internal.build.a is taken")
  assert(taken[1] == true and taken[3] == true and taken[7] == true)
  assert(hits["core"] == nil)
  taken[1] = nil
  row = TestHits.take_hits(hits, {}, folded, spelled, { ["internal.build.a"] = loaded }, texts)
  local retaken = hits["internal.build.a"]
  assert(row == "internal.build.a 0123abcd\t1,3\n" and retaken ~= nil and retaken[1] == nil, "a taken table is folded once")
  local again = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = loaded }, texts)
  assert(again == row)
  -- A path that is no module of the run (the core's C) names no text: the key holds it.
  assert(TestHits.take_hits({}, {}, {}, {}, { ["core/a.c"] = { [2] = true } }, texts) == "core/a.c -\t2\n")
end

--- A test's lines as its report wrote them are spelled as written, the row the same as of the lines sorted.
local function test_a_tests_lines_as_its_report_wrote_them_spell_its_row()
  local texts = { ["internal.build.a"] = "0123abcd" }
  local report: worker.Report = { loaded = true, passed = true, message = "", elapsed_ns = 1, load_hits = {},
    test_hits = { ["internal.build.a"] = { [7] = true, [2] = true, [30] = true, [31] = true } }, modules = {} }
  local back = assert(worker.decode(worker.encode(report)))
  local tested = assert(back.test_hits["internal.build.a"], "the report has lines of internal.build.a")
  local runs = assert(back.test_runs, "the report's lines come with their text")
  local sorted = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts)
  local given = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts, nil, nil, runs)
  assert(sorted == "internal.build.a 0123abcd\t2,7,30+1\n" and given == sorted, given)
  -- The text is taken as given: the row is the report's.
  local taken = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts, nil, nil,
    { ["internal.build.a"] = "2,7,30+1" })
  assert(taken == sorted, taken)
  -- Lines placed elsewhere than reported, of a module no code names, are spelled sorted.
  local placed = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts,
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
  local row = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.a"] = tested }, texts)
  assert(row == "internal.build.a " .. named .. "\t2+3,9,11+1\n", row)
  local function read(encoded: string): string
    local hits: mut {string:mut {integer:boolean}} = {}
    local _ = TestHits.decode_hits(encoded, hits, texts, {})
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
  local same = TestHits.place_hits(plain, modules, lines_of, placed, unplaced)
  assert(same.hits == plain and same.whole, "hits with no ordinal were made again")
  local loaded: {integer:boolean} = { [base + 1] = true, [base + 3] = true }
  local hits: {string:{integer:boolean}} = { ["internal.build.lib"] = loaded, ["internal.build.lib_test"] = { [2] = true } }
  local placing = TestHits.place_hits(hits, modules, lines_of, placed, unplaced)
  local out = placing.hits
  assert(placing.whole, "hits every one of which was placed are said not to be")
  local lib = assert(out["internal.build.lib"], "the library's hits are dropped")
  assert(lib[4] == true and lib[9] == true and lib[base + 1] == nil and lib[1] == nil, "an ordinal is not placed at its line")
  assert(out["internal.build.lib_test"] == hits["internal.build.lib_test"], "the test's own lines were made again")
  local again = TestHits.place_hits({ ["internal.build.lib"] = loaded }, modules, lines_of, placed, unplaced).hits
  assert(again["internal.build.lib"] == lib and asked == 1, "the same table of hits was placed twice")
  assert(next(unplaced) == nil)
  local past_hits: {integer:boolean} = { [base + 4] = true, [5] = true }
  local past = TestHits.place_hits({ ["internal.build.lib"] = past_hits }, modules, lines_of, placed, unplaced)
  local kept = assert(past.hits["internal.build.lib"])
  assert(not past.whole, "hits some of which were dropped are said to be whole")
  -- The same table again, remembered placed, is still said not to be whole: its test keeps no verdict either.
  assert(not TestHits.place_hits({ ["internal.build.lib"] = past_hits }, modules, lines_of, placed, unplaced).whole,
    "a remembered table some of whose hits were dropped is said to be whole")
  assert(kept[5] == true and kept[4] == nil and kept[9] == nil, "an ordinal past the instructions was put on a line")
  assert(unplaced["internal.build.lib"] ~= nil, "an ordinal past the instructions was dropped unsaid")
  local gone = TestHits.place_hits({ ["internal.build.gone"] = { [base + 1] = true } }, modules, lines_of, placed,
    unplaced)
  assert(next(assert(gone.hits["internal.build.gone"])) == nil and unplaced["internal.build.gone"] == "no module of the projection")
  assert(not gone.whole)
  -- The run says so, a line each, with why, and that no verdict of a test that reached them is kept.
  local said = TestHits.unplaced_errors(unplaced)
  assert(#said == 2 and said[1] == "coverage: the hits of internal.build.gone are not placed at its lines: no module of " ..
      "the projection; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(said[2] == "coverage: the hits of internal.build.lib are not placed at its lines: instruction 4 is past the " ..
      "module's 3; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(#TestHits.unplaced_errors({}) == 0)
  -- A chunk the test numbers itself is no module of the run, and its lines are kept as no module's are.
  local own: {string:{integer:boolean}} = { ["m"] = { [base + 1] = true } }
  local own_out = TestHits.place_hits(own, modules, lines_of, placed, unplaced)
  assert(own_out.hits == own and own_out.whole and unplaced["m"] == nil)
  -- The largest line a report read alone says whether any is an ordinal: one under the base leaves the table as it
  -- is, and one past it has the table placed.
  local fresh: mut {string:mut {test_state.Placed}} = {}
  local said_plain: {string:{integer:boolean}} = { ["internal.build.lib"] = { [base + 1] = true } }
  local by_text = TestHits.place_hits(said_plain, modules, lines_of, fresh, unplaced, { ["internal.build.lib"] = 2 })
  assert(by_text.hits == said_plain and next(fresh) == nil, "lines whose largest is under the base were walked")
  local said_past: {string:{integer:boolean}} = { ["internal.build.lib"] = { [base + 1] = true, [2] = true } }
  local by_run = TestHits.place_hits(said_past, modules, lines_of, fresh, unplaced,
    { ["internal.build.lib"] = base + 1 })
  assert(assert(by_run.hits["internal.build.lib"])[4] == true and by_run.whole, "ordinals under the largest are not placed")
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
  local texts = TestHits.identities({ module("internal.build.moved", string.rep("b", 64)),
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
    local _ = TestHits.decode_hits(assert(full_rows[at]), want_hits, texts, want_stale, not_owned)
    local stale: mut {string:string} = {}
    local got = TestHits.decode_kept(row, met, hits, texts, stale, not_owned)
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
    local back = TestHits.decode_hits(got, back_hits, texts, back_stale, not_owned)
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
  local _ = TestHits.decode_kept(same .. "1,1,5\n" .. "core/b.c -\t3\n", met, again, texts, {}, not_owned)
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
  local texts = TestHits.identities({ module("internal.build.moved", string.rep("b", 64)),
    module("internal.build.same", string.rep("c", 64)) })
  assert(texts["internal.build.same"] == string.rep("c", 16), texts["internal.build.same"])
  local row = "internal.build.moved " .. string.rep("a", 16) .. "\t4,5\n" ..
    "internal.build.same " .. string.rep("c", 16) .. "\t1,2\n" ..
    "core/a.c -\t9\n" .. "core/b.c\t8\n" ..
    "internal.build.old\t3\n"
  local hits: mut {string:mut {integer:boolean}} = {}
  local stale: mut {string:string} = {}
  local kept = TestHits.decode_hits(row, hits, texts, stale)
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
  local _ = TestHits.decode_hits("internal.build.same\t1,2\n", {}, texts, before)
  assert(before["internal.build.same"] == test_report.other_text, "a row naming no text credits no module")
  -- A path may hold a space: only a last word of 16 hex digits (or "-") is a text.
  local spaced = TestHits.identities({ module("suite.he lper", string.rep("d", 64)) })
  local old_spaced: mut {string:string} = {}
  local old_hits: mut {string:mut {integer:boolean}} = {}
  local _ = TestHits.decode_hits("suite.he lper\t3\n", old_hits, spaced, old_spaced)
  assert(old_spaced["suite.he lper"] == test_report.other_text and old_hits["suite.he lper"] == nil and old_hits["suite.he"] == nil,
    "an old row of a path with a space was read as naming a text")
  local new_hits: mut {string:mut {integer:boolean}} = {}
  local _ = TestHits.decode_hits("suite.he lper " .. string.rep("d", 16) .. "\t3\n", new_hits, spaced, {})
  assert(assert(new_hits["suite.he lper"])[3] == true, "a row of a path with a space naming its text is credited")
  assert(kept == row, "the row is kept as written, so a run standing on it drops the same lines: " .. kept)
  -- A share keeps no line of the core's C another project owns.
  local unowned_kept = TestHits.decode_hits(row, {}, texts, {}, { ["core/a.c"] = {}, ["core/b.c"] = {} })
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
  local row = TestHits.take_hits(hits, {}, {}, {},
    { ["internal.build.lib"] = reported, ["internal.build.lib_test"] = { [2] = true } },
    { ["internal.build.lib"] = text, ["internal.build.lib_test"] = text }, { ["internal.build.lib"] = placed }, codes)
  assert(row == "internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 3) .. "\n" ..
      "internal.build.lib_test " .. text .. "\t2\n", row)
  local folded = assert(hits["internal.build.lib"], "the placed lines are not folded")
  assert(folded[4] == true and folded[9] == true and folded[base + 1] == nil, "the run's figure holds an ordinal")
  -- With no bytecode to name, the row keeps the lines placed, under the module's text.
  local plain = TestHits.take_hits({}, {}, {}, {}, { ["internal.build.lib"] = reported },
    { ["internal.build.lib"] = text },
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
  local kept = TestHits.decode_hits(row, credited, now, stale, nil, lines_of, codes)
  local lib = assert(credited["internal.build.lib"], "a standing row's ordinals are credited no line")
  assert(lib[5] == true and lib[10] == true and lib[4] == nil and lib[9] == nil, "an ordinal is not placed at this run's line")
  assert(stale["internal.build.lib"] == nil, "a module whose ordinals were all placed is stale")
  assert(kept == row, kept)
  -- The line path, which an older tool's decoder is: the row names another text than the module's, even where
  -- the text is unchanged, so it is dropped as such and no ordinal is credited as a line.
  local lined: mut {string:mut {integer:boolean}} = {}
  local lined_stale: mut {string:string} = {}
  local _ = TestHits.decode_hits(row, lined, { ["internal.build.lib"] = text }, lined_stale, nil, lines_of)
  assert(lined["internal.build.lib"] == nil and lined_stale["internal.build.lib"] == test_report.other_text,
    "a row of ordinals was read as lines")
  -- One past the instructions, or with nothing to place it by, is dropped, never put on a line, and why is said.
  local past: mut {string:mut {integer:boolean}} = {}
  local past_stale: mut {string:string} = {}
  local _ = TestHits.decode_hits(
    "internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 4) .. "\n",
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
  local _ = TestHits.decode_hits(row, gone, now, gone_stale, nil, function(_: string): {integer}?, string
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
  local function decoded(folded?: TestHits.Folded): {string:mut {integer:boolean}}, {string:string}, {string}
    local hits: mut {string:mut {integer:boolean}} = {}
    local stale: mut {string:string} = {}
    local kept: mut {string} = {}
    for _, row in ipairs(rows) do
      kept[#kept + 1] = TestHits.decode_hits(row, hits, now, stale, nil, lines_of, codes, folded)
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
  local folded: TestHits.Folded = {}
  local _ = TestHits.decode_hits(other, {}, now, again, nil, lines_of, codes, folded)
  again["internal.build.moved"] = "another line's word"
  local _ = TestHits.decode_hits(other, {}, now, again, nil, lines_of, codes, folded)
  assert(again["internal.build.moved"] == test_report.other_text, again["internal.build.moved"])
end

--- A test's row holds the modules of its load, then those of its test, each in the order of their paths, whatever
--- order the worker's tables give them in: the row is kept and shared as written.
local function test_a_row_of_hits_holds_its_modules_in_the_order_of_their_paths()
  local text = string.rep("d", 16)
  local texts = { ["internal.build.a"] = text, ["internal.build.b"] = text, ["internal.build.c"] = text, ["internal.build.a.z"] = text }
  local row = TestHits.take_hits({}, {}, {}, {},
    { ["internal.build.c"] = { [1] = true }, ["internal.build.a"] = { [2] = true }, ["internal.build.b"] = { [3] = true }, ["internal.build.a.z"] = { [4] = true } },
    texts) .. TestHits.take_hits({}, {}, {}, {},
      { ["internal.build.b"] = { [9] = true }, ["internal.build.a"] = { [8] = true } }, texts)
  assert(row == "internal.build.a " .. text .. "\t2\n" .. "internal.build.a.z " .. text .. "\t4\n" .. "internal.build.b " .. text .. "\t3\n" ..
      "internal.build.c " .. text .. "\t1\n" .. "internal.build.a " .. text .. "\t8\n" .. "internal.build.b " .. text .. "\t9\n", row)
end
