local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local results = require("internal.build.results")
local Sqlite = require("cosmic.sqlite")

local TIMING <const>: results.Timing = { target_ms = 50, best_of = 3 }

local function test_a_bench_round_keeps_each_arm_by_its_binary(tmp: string)
  local old, new = tmp .. "/old", tmp .. "/new"
  assert(Fs.write(old, "old bytes"))
  assert(Fs.write(new, "new bytes"))
  local db = assert(results.open(results.path(tmp)))
  local id = assert(results.keep_bench(db, { started_ns = 42, timing = TIMING, arms = {
    { name = "old", path = old, samples = {
      { bench = "a_test.tl:bench_x", rep = 2, ns_per_op = 20.5, n = 8, bytes = 0 },
      { bench = "a_test.tl:bench_x", rep = 1, ns_per_op = 10.0, n = 8, bytes = 0 } } },
    { name = "new", path = new, samples = { { bench = "a_test.tl:bench_x", rep = 1, ns_per_op = 5.0, n = 16,
      bytes = 64 } } } } }))
  assert(id == "bench-42", id)
  local samples = assert(results.bench_samples(db, id, "old"))
  assert(#samples == 2 and samples[1]!.rep == 1 and samples[1]!.ns_per_op == 10.0 and samples[2]!.ns_per_op == 20.5)
  local newer = assert(results.bench_samples(db, id, "new"))
  assert(#newer == 1 and newer[1]!.n == 16 and newer[1]!.bytes == 64)
  local arms = assert(db:rows("SELECT name, binary FROM arms WHERE round = ?1 ORDER BY name", { { text = id } }))
  assert(arms[2]!:text(1) == "old" and arms[2]!:text(2) == Hash.hex_sha256("old bytes"))
  local round = assert(db:rows("SELECT started_ns, finished_ns FROM rounds WHERE id = ?1", { { text = id } }))
  assert(round[1]!:integer(1) == 42 and round[1]!:integer(2) >= 42)
  local timing = assert(results.bench_timing(db, id))
  assert(timing.target_ms == 50 and timing.best_of == 3)
  local untimed, untimed_why = results.bench_timing(db, "bench-1")
  assert(untimed == nil and untimed_why:find("does not say how it timed", 1, true) ~= nil, untimed_why)
  local _, _ = db:close()
end

-- A round's files are narrowed to those the benches asked for load, and are all of them where it does not say.
local function test_a_rounds_files_are_those_its_benches_load(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(tmp)))
  local id = assert(results.keep_bench(db, { started_ns = 1, timing = TIMING,
    arms = { { name = "this", path = binary, samples = {} } },
    files = { ["a.tl"] = "aa", ["b.tl"] = "bb", ["both.tl"] = "cc" },
    loads = { ["a_test.tl"] = { "a.tl", "both.tl" }, ["b_test.tl"] = { "b.tl", "both.tl" } } }))
  local function named(benches?: {string}): string
    local paths: mut {string} = {}
    for path in pairs(assert(results.bench_files(db, id, benches))) do
      paths[#paths + 1] = path
    end
    table.sort(paths)
    return table.concat(paths, " ")
  end
  assert(named() == "a.tl b.tl both.tl", named())
  assert(named({ "a_test.tl:bench_x", "a_test.tl:bench_y" }) == "a.tl both.tl", named({ "a_test.tl:bench_x" }))
  assert(named({ "a_test.tl:bench_x", "c_test.tl:bench_z" }) == "a.tl b.tl both.tl")
  local _, _ = db:close()
end

-- A round is kept whole or not at all: a second round of the same start keeps nothing.
local function test_a_round_that_cannot_be_kept_keeps_nothing(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(tmp)))
  local round: results.Round = { started_ns = 7, timing = TIMING, arms = { { name = "this", path = binary, samples = {
    { bench = "a_test.tl:bench_x", rep = 1, ns_per_op = 1.0, n = 1, bytes = 0 } } } } }
  assert(results.keep_bench(db, round))
  local id, why = results.keep_bench(db, round)
  assert(id == nil and tostring(why):find("UNIQUE", 1, true) ~= nil, tostring(why))
  local count = assert(db:rows("SELECT count(*) FROM bench_runs"))
  assert(count[1]!:integer(1) == 1)
  local missing, missing_why = results.keep_bench(db, { started_ns = 8, timing = TIMING, arms = {
    { name = "this", path = tmp .. "/absent", samples = {} } } })
  assert(missing == nil and tostring(missing_why):find("/absent", 1, true) ~= nil, tostring(missing_why))
  local _, _ = db:close()
end

-- The shared tables are a database an eval's rounds can live in too: what only a bench keeps is in a table of its own.
local function test_the_shared_tables_hold_a_round_of_any_kind(tmp: string)
  local db = assert(Sqlite.open(tmp .. "/any.db", { writable = true }))
  assert(db:exec(results.SHARED))
  assert(db:run("INSERT INTO rounds (id, started_ns) VALUES ('eval-1', 1)"))
  assert(db:run("INSERT INTO arms (round, name, binary, path) VALUES ('eval-1', 'cosmic', 'ab', '/bin/cosmic')"))
  local tables = assert(db:rows("SELECT name FROM sqlite_schema WHERE type = 'table' ORDER BY name"))
  assert(#tables == 2 and tables[1]!:text(1) == "arms" and tables[2]!:text(1) == "rounds")
  local _, _ = db:close()
end

-- A test run keeps each test's time under its binary, and one test's times read back across rounds, newest first.
local function test_a_test_round_keeps_each_tests_time(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(tmp)))
  local first = assert(results.keep_tests(db, { started_ns = 10, arm = "this", path = binary, times = {
    { path = "a_test.tl", test = "test_x", ns = 500, outcome = "pass" }, { path = "a_test.tl", test = "test_y", ns = 7, outcome = "pass" } } }))
  assert(first == "tests-10", first)
  assert(results.keep_tests(db, { started_ns = 20, arm = "checked", path = binary, times = {
    { path = "a_test.tl", test = "test_x", ns = 900, outcome = "pass" } } }))
  local times = assert(results.test_times(db, "a_test.tl", "test_x"))
  assert(#times == 2 and times[1]!.round == "tests-20" and times[1]!.arm == "checked" and times[1]!.ns == 900)
  assert(times[1]!.outcome == "pass")
  assert(times[2]!.ns == 500 and times[2]!.binary == Hash.hex_sha256("bytes") and times[2]!.started_ns == 10)
  local _, _ = db:close()
end

-- Keeping a round drops the oldest of its own kind past results.KEEP, with their rows, and no other kind's.
local function test_keeping_a_round_drops_only_its_own_kind(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(tmp)))
  assert(db:run("INSERT INTO rounds (id, started_ns) VALUES ('eval-0', 0)"))
  local keep_tests, keep_bench = assert(results.KEEP["tests"]), assert(results.KEEP["bench"])
  for i = 1, keep_bench + 2 do
    assert(results.keep_bench(db, { started_ns = i, timing = TIMING, arms = { { name = "this", path = binary, samples = {
      { bench = "a_test.tl:bench_x", rep = 1, ns_per_op = 1.0, n = 1, bytes = 0 } } } } }))
  end
  for i = 1, keep_tests + 3 do
    assert(results.keep_tests(db, { started_ns = i, arm = "this", path = binary, times = {
      { path = "a_test.tl", test = "test_x", ns = i, outcome = "pass" } } }))
  end
  local times = assert(results.test_times(db, "a_test.tl", "test_x"))
  assert(#times == keep_tests and times[1]!.ns == keep_tests + 3 and times[#times]!.ns == 4)
  local count = function(sql: string): integer return assert(db:rows(sql))[1]!:integer(1) end
  assert(count("SELECT count(*) FROM rounds WHERE id LIKE 'bench-%'") == keep_bench)
  assert(count("SELECT count(*) FROM rounds WHERE id LIKE 'tests-%'") == keep_tests)
  assert(count("SELECT count(*) FROM rounds WHERE id = 'eval-0'") == 1)
  assert(count("SELECT count(*) FROM arms WHERE round LIKE 'tests-%'") == keep_tests)
  assert(count("SELECT count(*) FROM tests") == 1 and count("SELECT count(*) FROM test_runs") == keep_tests)
  assert(count("SELECT count(*) FROM bench_runs") == keep_bench)
  assert(count("SELECT count(*) FROM bench_rounds") == keep_bench)
  local _, _ = db:close()
end

-- Keeping a round prunes its kind to its newest results.KEEP, and a binary is hashed once while it stays as it is.
local function test_keeping_a_round_drops_the_oldest_past_the_limit(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(tmp)))
  local keep = assert(results.KEEP["tests"])
  for i = 1, keep + 3 do
    assert(results.keep_tests(db, { started_ns = i, arm = "this", path = binary, times = {} }))
  end
  local oldest = assert(db:rows("SELECT count(*), min(started_ns) FROM rounds"))
  local hashed = assert(db:rows("SELECT count(*), min(sha256) FROM binaries"))
  assert(hashed[1]!:integer(1) == 1 and hashed[1]!:text(2) == Hash.hex_sha256("bytes"))
  assert(oldest[1]!:integer(1) == keep and oldest[1]!:integer(2) == 4)
  local _, _ = db:close()
end

-- keep_in opens the store in a build directory, keeps the round and names the store; a store it cannot open is said.
local function test_keep_in_keeps_a_round_in_a_directorys_store(tmp: string)
  local binary = tmp .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local round: results.TestRound = { started_ns = 7, arm = "this", path = binary, times = {} }
  local id, path = results.keep_in(tmp, results.keep_tests, round)
  assert(id == "tests-7" and path == results.path(tmp), tostring(path))
  local db = assert(results.open(path))
  assert(assert(db:rows("SELECT count(*) FROM rounds WHERE id = 'tests-7'"))[1]!:integer(1) == 1)
  local _, _ = db:close()
  local missing, why = results.keep_in(tmp .. "/absent", results.keep_tests, round)
  assert(missing == nil and why:find(tmp .. "/absent/results.db", 1, true) ~= nil, why)
  local refused, refused_why = results.keep_in(tmp, results.keep_tests,
    { started_ns = 8, arm = "this", path = tmp .. "/no-binary", times = {} })
  assert(refused == nil and refused_why:find(tmp .. "/no-binary", 1, true) ~= nil, refused_why)
  db = assert(results.open(path))
  assert(assert(db:rows("SELECT count(*) FROM rounds WHERE id = 'tests-8'"))[1]!:integer(1) == 0)
  local _, _ = db:close()
end

--- Keeping the times of a whole run of the tree, 12000 tests, in a store that already holds rounds.
local function bench_keep_a_whole_runs_test_times(b: Bench.B)
  local binary = b.dir .. "/cosmic"
  assert(Fs.write(binary, "bytes"))
  local db = assert(results.open(results.path(b.dir)))
  local times: mut {results.TestTime} = {}
  for i = 1, 12000 do
    times[i] = { path = "dir/m" .. tostring(i // 10) .. "_test.tl", test = "test_" .. tostring(i), ns = i,
      outcome = "pass" }
  end
  assert(results.keep_tests(db, { started_ns = 1, arm = "this", path = binary, times = times }))
  b.reset()
  for i = 1, b.n do
    assert(results.keep_tests(db, { started_ns = 1 + i, arm = "this", path = binary, times = times }))
  end
  local _, _ = db:close()
end
