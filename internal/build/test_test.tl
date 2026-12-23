--- `cosmic test`'s own pieces, held directly: how a failing test is
--- placed and named, what a run says of its progress and its slowest
--- tests, what it prunes, and what the harness's digest holds.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Speed = require("lang.speed")
local sys = require("cosmic.sys")
local raw_text = require("internal.cosmic.text")
local type PolicyRules = require("internal.build.policy_rules")
local type plans = require("internal.build.plans")
local test = require("internal.build.test")
local dispatch_sites = require("internal.build.dispatch_sites")
local lua_tail = require("internal.build.lua_tail")
local test_key = require("internal.build.test_key")
local work = require("internal.build.work")
local worker = require("internal.build.test_worker")
local support = require("internal.build.test_support_fixture")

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

--- The lines `runs` spells, the last of them `largest`, as a report's are read.
local function lines_of(runs: string, largest: integer): worker.Lines
  local _, count = raw_text.runs_end(runs, 1 << 24)
  return { runs = runs, largest = largest, count = assert(count, runs) }
end

--- The hits of `files` modules of `lines` lines each, none of them a file that turns on the processor.
local function module_hits(files: integer, lines: integer): {string:worker.Lines}
  local hits: mut {string:worker.Lines} = {}
  for file = 1, files do
    hits["internal.build.module_" .. tostring(file)] = lines_of("1+" .. tostring(lines - 1), lines)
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
  local loading: {string:worker.Lines} = { ["core/crypto.c"] = lines_of("3,11", 11), ["internal.build.lib"] = lines_of("10", 10) }
  local ran: {string:worker.Lines} = { ["core/crypto.c"] = lines_of("40", 40), ["core/other.c"] = lines_of("7", 7) }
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
  assert(dispatch_sites.failure(reaches, test.reached(reaches, { ["internal.build.lib"] = lines_of("10", 10) }, {})) == "")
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

--- A test's row of hits outlives the verdict that named its run while a pass kept with what the test read names it, and
--- the rows of that run's other tests do not.
local function test_the_hits_of_a_pass_kept_with_its_reads_outlive_its_verdict()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  assert(db:exec("INSERT INTO test_runs VALUES (1), (2); INSERT INTO hits_by_test VALUES (1, 'a_test test_x', 'x'), " ..
      "(1, 'a_test test_y', 'y'), (2, 'a_test test_x', 'x'), (2, 'a_test test_y', 'y'); " ..
      "INSERT INTO verdicts VALUES ('k', 1, 2, 100, 1), ('old', 1, 1, 1, 1); " ..
      "INSERT INTO observed_passes VALUES ('r', 'a_test test_x', 'm', 'd', 1, 1)"))
  assert(test.prune_history(db, 100))
  local kept: mut {string} = {}
  for _, row in ipairs(assert(db:rows("SELECT ran_at_ns || ' ' || test FROM hits_by_test ORDER BY ran_at_ns, test"))) do
    kept[#kept + 1] = row:text(1)
  end
  assert(table.concat(kept, ", ") == "1 a_test test_x, 2 a_test test_x, 2 a_test test_y", table.concat(kept, ", "))
  assert(db:close())
end

--- A test keeps its newest four passes with what they read, and the hits of those alone.
local function test_a_test_keeps_the_newest_four_passes_with_their_reads()
  local db = assert(Sqlite.open(":memory:", { writable = true }))
  for _, statement in ipairs(work.schema) do
    assert(db:exec(statement))
  end
  for run = 1, 6 do
    local at = tostring(run)
    assert(db:exec("INSERT INTO test_runs VALUES (" .. at .. "); INSERT INTO hits_by_test VALUES (" .. at ..
        ", 'a_test test_x', 'x'); INSERT INTO observed_passes VALUES ('r" .. at .. "', 'a_test test_x', 'm', 'd', " .. at .. ", 1)"))
  end
  assert(db:exec("INSERT INTO observed_passes VALUES ('other', 'a_test test_y', 'm', 'd', 1, 1)"))
  assert(test.prune_history(db, 100))
  local kept = assert(assert(db:rows("SELECT (SELECT group_concat(rest_key, ' ' ORDER BY rest_key) FROM observed_passes), " ..
      "(SELECT group_concat(ran_at_ns, ' ' ORDER BY ran_at_ns) FROM hits_by_test)"))[1]):as_texts()
  assert(kept[1] == "other r3 r4 r5 r6" and kept[2] == "3 4 5 6", table.concat(kept, ", "))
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

--- A worker's start refused for memory leaves as many workers as run, none where none does; a start that failed
--- otherwise is its test's own failure.
local function test_a_start_refused_for_memory_leaves_the_workers_that_run()
  local refused = Failure.of_errno(12, "Out of memory") -- ENOMEM on every system cosmic runs on
  assert(test.most_after(refused, 3) == 3)
  assert(test.most_after(refused, 0) == 0)
  assert(test.most_after(Failure.of_errno(sys.ENOENT, "No such file or directory"), 3) == nil)
  assert(test.most_after(Failure.new("child: start: no program"), 3) == nil)
end
