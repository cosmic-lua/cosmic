--- [`internal.build.test_hits`]: a test's row of hits, written, placed and read back.

local type plans = require("internal.build.plans")
local type test_state = require("internal.build.test_state")
local type worker = require("internal.build.test_worker")
local Test = require("cosmic.test")
local lua_tail = require("internal.build.lua_tail")
local test_report = require("internal.build.test_report")
local raw_text = require("internal.cosmic.text")
local TestHits = require("internal.build.test_hits")

--- A run that has taken nothing yet, its modules' texts `texts`, and `unowned` not its own.
local function run_of(texts: {string:string}, unowned?: {string:{integer:boolean}},
                      most?: integer): test_state.Taking
  return { hits = {}, unowned = unowned or {}, identities = texts, folded = {}, unplaced = {},
    extents = {}, held = 0, most = most or TestHits.most_lines }
end

--- `hits`, each module's lines as text, as a report's are read.
local function read(hits: {string:string}): {string:worker.Lines}
  local out: mut {string:worker.Lines} = {}
  for path, runs in pairs(hits) do
    local largest, count = raw_text.runs_end(runs, 1 << 24)
    out[path] = { runs = runs, largest = assert(largest, runs), count = assert(count, runs) }
  end
  return out
end

--- The reports of a run name no more lines together than it may hold: what would take it past them is not folded or
--- spelled, and the test it is of is not whole. The same lines again are none more.
local function test_the_lines_all_reports_name_together_are_bounded()
  local run = run_of({ ["a"] = "0123abcd" }, nil, 100)
  local function none(path: string): {integer}?, string
    error("the instructions of " .. path .. " were asked for")
  end
  assert(TestHits.take(run, read({ ["a"] = "1+59" }), none, {}).whole)
  assert(TestHits.take(run, read({ ["a"] = "1+58" }), none, {}).whole and run.held == 60, tostring(run.held))
  assert(TestHits.take(run, read({ ["made/up"] = "1+39" }), none, {}).whole and run.held == 100, tostring(run.held))
  for i = 1, 20 do
    local taken = TestHits.take(run, read({ ["many/" .. tostring(i)] = "1+1048575" }), none, {})
    assert(not taken.whole and taken.rows[1] == "", "report " .. tostring(i) .. " was taken")
    assert(run.hits["many/" .. tostring(i)] == nil, "report " .. tostring(i) .. " was spelled out")
  end
  local said = TestHits.unplaced_errors(run.unplaced)
  assert(#said == 20 and said[1]:find("name more than 100 lines together", 1, true) ~= nil, said[1])
end

--- No module's instructions, where none is numbered by instruction.
local function no_lines(path: string): {integer}?, string
  error("the instructions of " .. path .. " were asked for")
end

--- The row of a new run whose modules' texts are `texts`, of `hits`.
local function row_of(hits: {string:string}, texts: {string:string}): string
  return table.concat(TestHits.take(run_of(texts), read(hits), no_lines, {}).rows)
end

--- The lines of `path` in `hits`, as text; "" where none.
local function lines_in(hits: {string:mut {integer:boolean}}, path: string): string
  return raw_text.runs(hits[path] or {})
end

--- A worker's load hits and test hits of one module are two lines of its
--- row, each naming the module's text, the run's hits hold their union, and
--- a table taken before is not folded or spelled again. Each line comes packed too, as the shared verdicts keep it,
--- a run's first as its distance from the line before.
local function test_a_modules_load_and_test_hits_are_two_lines_of_its_row()
  local texts = { ["internal.build.a"] = "0123abcd" }
  local run = run_of(texts, { ["core"] = {} })
  local loaded = read({ ["internal.build.a"] = "1,3+2,9", ["core"] = "9" })
  local first = TestHits.take(run, loaded, no_lines, {})
  local tested = TestHits.take(run, read({ ["internal.build.a"] = "7" }), no_lines, {})
  assert(first.whole and #first.rows == 1 and first.rows[1] == "internal.build.a 0123abcd\t1,3+2,9\n", first.rows[1])
  assert(#first.packed == 1 and first.packed[1] == "internal.build.a 0123abcd\t1,2+2,4\n", first.packed[1])
  assert(tested.rows[1] == "internal.build.a 0123abcd\t7\n", tested.rows[1])
  assert(lines_in(run.hits, "internal.build.a") == "1,3+2,7,9", lines_in(run.hits, "internal.build.a"))
  assert(run.hits["core"] == nil)
  assert(run.hits["internal.build.a"])[1] = nil
  local again = TestHits.take(run, loaded, no_lines, {})
  assert(again.rows[1] == first.rows[1] and lines_in(run.hits, "internal.build.a") == "3+2,7,9", "a taken table is folded once")
  -- Another run folds the same table into its own hits.
  local other = run_of(texts, { ["core"] = {} })
  assert(TestHits.take(other, loaded, no_lines, {}).rows[1] == first.rows[1])
  assert(lines_in(other.hits, "internal.build.a") == "1,3+2,9", lines_in(other.hits, "internal.build.a"))
  -- A path that is no module of the run (the core's C) names no text: the key holds it.
  assert(row_of({ ["core/a.c"] = "2" }, texts) == "core/a.c -\t2\n")
end

--- A run of adjacent lines is spelled as its first, a `+` and how many follow, and read back as each of its lines; a
--- row of one number a line, as a binary before runs wrote it, and a row of distances read as they did.
local function test_a_run_of_adjacent_lines_is_spelled_as_one_and_read_as_each()
  local named = string.rep("a", 16)
  local texts = { ["internal.build.a"] = named }
  local row = TestHits.row_line(named, "internal.build.a", { [2] = true, [3] = true, [4] = true, [5] = true, [9] = true,
    [11] = true, [12] = true })
  assert(row == "internal.build.a " .. named .. "\t2+3,9,11+1\n", row)
  local function decoded(encoded: string): string
    local hits: mut {string:mut {integer:boolean}} = {}
    local _ = TestHits.decode_hits(encoded, hits, texts, {})
    local lines: mut {integer} = {}
    for line in pairs(hits["internal.build.a"] or {}) do
      lines[#lines + 1] = line
    end
    table.sort(lines)
    return table.concat(lines, ",")
  end
  assert(decoded(row) == "2,3,4,5,9,11,12", decoded(row))
  assert(decoded("internal.build.a " .. named .. "\t2,3,4,5,9\n") == "2,3,4,5,9", "a row of one number a line reads as it did")
  -- Distances: a run's first is its distance from the last line of the run before.
  assert(decoded("lines as distances\ninternal.build.a " .. named .. "\t2,1+2,4\n") == "2,3,4,5,9")
  assert(decoded("lines as distances\ninternal.build.a " .. named .. "\t2,1,1,1,4\n") == "2,3,4,5,9")
end

--- Every line of a report's text goes into the run's hits: what the core folds is what its `runs` spelled, and a text
--- that is no list of lines is an error.
local function test_the_lines_a_text_spells_are_the_ones_folded()
  local seed = 11
  for _ = 1, 300 do
    local set: mut {integer:boolean} = {}
    local largest = -1
    for _ = 1, 30 do
      seed = (seed * 1103515245 + 12345) % 2147483648
      local line = (seed >> 8) % 60
      set[line] = true
      largest = math.max(largest, line)
    end
    local spelled = raw_text.runs(set)
    local last, count = raw_text.runs_end(spelled, 1 << 24)
    local size = 0
    for _ in pairs(set) do
      size = size + 1
    end
    assert(last == largest and count == size, spelled)
    -- As many as it names, and not one fewer.
    assert(raw_text.runs_end(spelled, size) == largest and raw_text.runs_end(spelled, size - 1) == nil, spelled)
    local back: mut {integer:boolean} = {}
    assert(raw_text.add_runs(back, spelled) == nil)
    for line = -1, 61 do
      assert(back[line] == set[line], spelled .. ": " .. tostring(line))
    end
  end
  -- Past a base, the line put is the one placed there; the first that has none is told, and none of them is put.
  local at: mut {integer:boolean} = {}
  assert(raw_text.add_runs(at, "2,10+2,14", 9, { 4, 7, 4 }) == 14 and raw_text.runs(at) == "2,4,7", raw_text.runs(at))
  assert(raw_text.add_runs(at, "9+2", 9, { 5, 6 }) == nil and raw_text.runs(at) == "2,4+3,9", raw_text.runs(at))
  assert(raw_text.add_runs(at, "20+3", 9, {}) == 20 and raw_text.runs(at) == "2,4+3,9", raw_text.runs(at))
  for _, bad in ipairs({ "", "3,4", "4,3", "3,", "x" }) do
    Test.raises(function() local _ = raw_text.add_runs({}, bad) end, "not a list of lines")
  end
end

--- A worker given a pure store reports the lines of an imported module's numbered chunk as instruction ordinals
--- ([`lua_tail.numbered`]), folded at the source lines this run's text gives each instruction; a module's own lines
--- are left as they are, and an ordinal that cannot be placed is dropped and named, never put on another line.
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
  local run = run_of({ ["internal.build.lib"] = "0123abcd", ["internal.build.lib_test"] = "4567cdef", ["internal.build.gone"] = "89abcdef" })
  local loaded = read({ ["internal.build.lib"] = raw_text.runs({ [base + 1] = true, [base + 3] = true }),
    ["internal.build.lib_test"] = "2" })
  local taken = TestHits.take(run, loaded, lines_of, {})
  assert(taken.whole, "hits every one of which was placed are said not to be")
  assert(lines_in(run.hits, "internal.build.lib") == "4,9", lines_in(run.hits, "internal.build.lib"))
  assert(lines_in(run.hits, "internal.build.lib_test") == "2")
  -- With no bytecode to name, the row holds the lines placed, under the module's text.
  assert(taken.rows[1] == "internal.build.lib 0123abcd\t4,9\n", taken.rows[1])
  assert(TestHits.take(run, loaded, lines_of, {}).whole and asked == 1, "the same table of hits was placed twice")
  assert(next(run.unplaced) == nil)
  local past = read({ ["internal.build.lib"] = raw_text.runs({ [base + 4] = true, [5] = true }) })
  assert(not TestHits.take(run, past, lines_of, {}).whole, "hits some of which were dropped are said to be whole")
  -- The same table again is still said not to be whole: its test keeps no verdict either.
  assert(not TestHits.take(run, past, lines_of, {}).whole,
    "a remembered table some of whose hits were dropped is said to be whole")
  assert(lines_in(run.hits, "internal.build.lib") == "4+1,9", "an ordinal past the instructions was put on a line")
  assert(run.unplaced["internal.build.lib"] ~= nil, "an ordinal past the instructions was dropped unsaid")
  local gone = TestHits.take(run, read({ ["internal.build.gone"] = tostring(base + 1) }), lines_of, {})
  assert(lines_in(run.hits, "internal.build.gone") == "" and run.unplaced["internal.build.gone"] == "no module of the projection")
  assert(not gone.whole)
  -- The run says so, a line each, with why, and that no verdict of a test that reached them is kept.
  local said = TestHits.unplaced_errors(run.unplaced)
  assert(#said == 2 and said[1] == "coverage: the hits of internal.build.gone are not placed at its lines: no module of " ..
      "the projection; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(said[2] == "coverage: the hits of internal.build.lib are not placed at its lines: instruction 4 is past the " ..
      "module's 3; no verdict of a test that reached them is kept", table.concat(said, "\n"))
  assert(#TestHits.unplaced_errors({}) == 0)
  -- A chunk the test numbers itself is no module of the run, and its lines are kept as no module's are.
  local own = TestHits.take(run, read({ ["m"] = tostring(base + 1) }), lines_of, {})
  assert(own.whole and own.rows[1] == "m -\t" .. tostring(base + 1) .. "\n" and run.unplaced["m"] == nil)
  assert(assert(run.hits["m"])[base + 1] == true)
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
  local codes = { ["internal.build.lib"] = code }
  local run = run_of({ ["internal.build.lib"] = text, ["internal.build.lib_test"] = text })
  local row = table.concat(TestHits.take(run,
    read({ ["internal.build.lib"] = raw_text.runs({ [base + 1] = true, [base + 3] = true }), ["internal.build.lib_test"] = "2" }),
    function(_: string): {integer}?, string return { 4, 4, 9 }, "" end, codes).rows)
  assert(row == "internal.build.lib " .. code .. "\t" .. tostring(base + 1) .. "," .. tostring(base + 3) .. "\n" ..
      "internal.build.lib_test " .. text .. "\t2\n", row)
  assert(lines_in(run.hits, "internal.build.lib") == "4,9", "the run's figure holds an ordinal")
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
  local row = row_of({ ["internal.build.c"] = "1", ["internal.build.a"] = "2", ["internal.build.b"] = "3", ["internal.build.a.z"] = "4" },
    texts) .. row_of({ ["internal.build.b"] = "9", ["internal.build.a"] = "8" }, texts)
  assert(row == "internal.build.a " .. text .. "\t2\n" .. "internal.build.a.z " .. text .. "\t4\n" .. "internal.build.b " .. text .. "\t3\n" ..
      "internal.build.c " .. text .. "\t1\n" .. "internal.build.a " .. text .. "\t8\n" .. "internal.build.b " .. text .. "\t9\n", row)
end

--- One module's lines are read from a row, those of its load and of its test, whether the row writes lines or distances;
--- none where it names another text, and an empty set where it does not name the module.
local function test_the_lines_of_one_module_are_read_from_a_row()
  local texts = { ["a.b"] = "0123456789abcdef", ["a.bc"] = "1123456789abcdef" }
  local row = "a.b 0123456789abcdef\t1,3+2\na.bc 1123456789abcdef\t7\na.b 0123456789abcdef\t9\n"
  local function told(from: string, path: string, of: {string:string}): string
    local lines = TestHits.lines_in(from, path, of, no_lines, {})
    return if lines == nil then "unknown" else raw_text.runs(lines) end
  end
  assert(told(row, "a.b", texts) == "1,3+2,9", told(row, "a.b", texts))
  assert(told(row, "a.bc", texts) == "7" and told(row, "b", texts) == "")
  assert(told(row, "a.b", { ["a.b"] = "f123456789abcdef" }) == "unknown")
  assert(told("lines as distances\na.b 0123456789abcdef\t2,3+1\n", "a.b", texts) == "2,5+1")
end
