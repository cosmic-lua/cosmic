--- The results store: `results.db` in the build directory, the history of what timed runs found, kept apart from
--- `build.db` ([`internal.build.work`]), which is a cache that a change of its schema makes again from nothing.
---
--- A round is one run of a comparison or a timing. An arm is one binary a round ran, named by the lowercase hex sha256
--- of its bytes, so two rounds compare by what they ran and not by the name they gave it. `rounds` and `arms` are
--- shared: the agent evals keep their rounds in a database of the same shape (eval/runs.tl), with what only an eval has
--- in tables of its own (`eval_rounds`, `eval_arms`), as `bench_runs` is a bench's. Times are integer nanoseconds.
---
--- `cosmic test --bench` keeps a round of one arm, "this", with every timed batch of each bench a row of
--- `bench_runs`, and the sha256 of each source file its benches' modules load a row of [`bench_files`].
--- `cosmic test --bench --against` keeps a round of two arms, "old" and "new", with each round's best
--- batch of each side a row. `bench_rounds` says how a bench round timed: the least length of a batch, and whether
--- each sample was a batch of one child that timed them all, or the fastest of a child's batches, a child a sample.
--- A plain `cosmic test` keeps a round of one arm, "this" ("checked" for a checked run), with the time of each test
--- it ran a row of `test_runs`: [`results.test_times`] lists one test's times across rounds.
---
--- A round's kind is its id's prefix ("bench", "tests"). Each kind keeps its newest rounds ([`results.KEEP`]):
--- keeping one more drops the oldest, so the store does not grow without end. A test's file and name are a row of
--- `tests`, which each of its times names. `binaries` keeps each binary's sha256 by its path, device, inode, size
--- and change time, so a run hashes a binary it ran before no more.
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local artifact = require("internal.build.artifact")
local sys = require("cosmic.sys")

local record results
  --- The statements of the tables any kind of round shares: `rounds` and `arms`.
  SHARED: string
  --- The statements of `bench_runs`.
  BENCH: string
  --- The statements of `test_runs`.
  TESTS: string
  --- The rounds of each kind the store keeps: a full test round is a row for each test.
  KEEP: {string: integer}

  --- The time one test took in a run, and how it ended: "pass", "fail" or "skip".
  record TestTime
    --- The test file, as the run names it.
    path: string
    --- The test's name.
    test: string
    ns: integer
    outcome: string
  end

  --- A test run to keep: its arm's binary and the time of each test it ran.
  record TestRound
    started_ns: integer
    --- "this", or "checked" for a checked run.
    arm: string
    --- The path the binary was run as.
    path: string
    times: {TestTime}
  end

  --- One test's time in a round, as [`results.test_times`] lists it.
  record Timed
    round: string
    started_ns: integer
    --- The lowercase hex sha256 of the arm's binary.
    binary: string
    arm: string
    ns: integer
    outcome: string
  end

  --- One timed sample of a bench.
  record Sample
    --- The bench, as a bench run prints it: `<file>:<bench_name>`.
    bench: string
    --- Which sample of the bench this is, from 1.
    rep: integer
    ns_per_op: number
    --- The operations of the batch timed.
    n: integer
    --- The bytes one operation reads, 0 for none.
    bytes: integer
  end

  --- An arm of a bench round: what it ran and what that timed.
  record Arm
    name: string
    --- The path the binary was run as.
    path: string
    samples: {Sample}
  end

  --- How a bench round timed its samples: a row of `bench_rounds`.
  record Timing
    --- The least length of a batch, `--target-ms`.
    target_ms: integer
    --- 0 where every sample of a bench is one batch of one child, which timed them all (`cosmic test --bench`);
    --- else each sample is the fastest of as many batches of a child of its own (`--against`).
    best_of: integer
  end

  --- A bench round to keep.
  record Round
    started_ns: integer
    timing: Timing
    arms: {Arm}
    --- The lowercase hex sha256 of each source file the benches' modules load, by its path from the checkout's root:
    --- what a later compare with the round reads again to say what changed since. Nil where the round names none.
    files?: {string: string}
    --- The paths of `files` each test file's benches load, by the test file: what [`results.bench_files`] narrows
    --- `files` by. A file it does not name is taken to load every one.
    loads?: {string: {string}}
  end

  --- A results store, open.
  type Store = Sqlite.Handle
end

results.SHARED = [[
CREATE TABLE IF NOT EXISTS rounds (
  id TEXT PRIMARY KEY,
  started_ns INTEGER NOT NULL,
  finished_ns INTEGER,
  stopped TEXT
);
CREATE TABLE IF NOT EXISTS arms (
  round TEXT NOT NULL REFERENCES rounds (id),
  name TEXT NOT NULL,
  binary TEXT NOT NULL,
  path TEXT NOT NULL,
  PRIMARY KEY (round, name)
);
]]

results.BENCH = [[
CREATE TABLE IF NOT EXISTS bench_runs (
  round TEXT NOT NULL REFERENCES rounds (id),
  arm TEXT NOT NULL,
  bench TEXT NOT NULL,
  rep INTEGER NOT NULL,
  ns_per_op REAL NOT NULL,
  n INTEGER NOT NULL,
  bytes INTEGER NOT NULL,
  PRIMARY KEY (round, arm, bench, rep),
  FOREIGN KEY (round, arm) REFERENCES arms (round, name)
);
CREATE INDEX IF NOT EXISTS bench_runs_by_bench ON bench_runs (bench, round);
CREATE TABLE IF NOT EXISTS bench_rounds (
  round TEXT PRIMARY KEY REFERENCES rounds (id),
  target_ms INTEGER NOT NULL,
  best_of INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS bench_files (
  round TEXT NOT NULL REFERENCES rounds (id),
  path TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  PRIMARY KEY (round, path)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS bench_loads (
  round TEXT NOT NULL REFERENCES rounds (id),
  file TEXT NOT NULL,
  paths TEXT NOT NULL,
  PRIMARY KEY (round, file)
);
]]

results.TESTS = [[
CREATE TABLE IF NOT EXISTS tests (
  id INTEGER PRIMARY KEY,
  path TEXT NOT NULL,
  test TEXT NOT NULL,
  UNIQUE (path, test)
);
CREATE TABLE IF NOT EXISTS test_runs (
  test INTEGER NOT NULL REFERENCES tests (id),
  round TEXT NOT NULL REFERENCES rounds (id),
  arm TEXT NOT NULL,
  ns INTEGER NOT NULL,
  outcome TEXT NOT NULL,
  PRIMARY KEY (test, round, arm),
  FOREIGN KEY (round, arm) REFERENCES arms (round, name)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS test_runs_by_round ON test_runs (round);
CREATE TABLE IF NOT EXISTS binaries (
  path TEXT PRIMARY KEY,
  dev INTEGER NOT NULL,
  ino INTEGER NOT NULL,
  size INTEGER NOT NULL,
  mtime_ns INTEGER NOT NULL,
  sha256 TEXT NOT NULL
);
]]

results.KEEP = { bench = 100, tests = 30 }

--- The store's path in the build directory `dir`.
function results.path(dir: string): string
  return dir .. "/results.db"
end

--- Opens the store at `path`, made with its tables where it is new. Many processes may share it.
function results.open(path: string): (results.Store) | (nil, string)
  local db, why = Sqlite.open(path, { writable = true, wal = true, synchronous = "normal" })
  if db == nil then return nil, "results " .. path .. ": " .. tostring(why) end
  local made, made_why = db:exec(results.SHARED .. results.BENCH .. results.TESTS)
  if not made then
    local _, _ = db:close()
    return nil, "results " .. path .. ": " .. tostring(made_why)
  end
  return db
end

--- The lowercase hex sha256 of the binary at `path`, read from `binaries` where it holds the file as it is (its
--- device, inode, size and change time), else hashed and kept there; nil and why where it cannot be read.
local function binary_sha(db: results.Store, path: string): string?, string
  local st, st_why = sys.stat(path)
  if st == nil then return nil, path .. ": " .. tostring(st_why) end
  local mtime_ns = st.mtime * 1000000000 + st.mtime_ns
  local args: {Sqlite.Value} = { { text = path }, { integer = st.dev }, { integer = st.ino }, { integer = st.size },
    { integer = mtime_ns } }
  local rows, _ = db:rows("SELECT sha256 FROM binaries WHERE path = ?1 AND dev = ?2 AND ino = ?3 AND size = ?4 " ..
      "AND mtime_ns = ?5", args)
  if rows ~= nil and #rows == 1 then return rows[1]!:text(1), "" end
  -- Read only to name the binary, so a test that started this run is not told it read every module ([`artifact.copied`]).
  local hashed: string? = nil
  local why = ""
  local _ = artifact.copied(function(): boolean
    local digest, trouble = Hash.hex_file("sha256", path)
    hashed, why = digest, tostring(trouble)
    return digest ~= nil
  end)
  local sha = hashed
  if sha == nil then return nil, path .. ": " .. why end
  local _, _ = db:run("INSERT OR REPLACE INTO binaries (path, dev, ino, size, mtime_ns, sha256) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6)", { { text = path }, { integer = st.dev }, { integer = st.ino },
        { integer = st.size }, { integer = mtime_ns }, { text = sha } })
  return sha, ""
end

--- Drops the rounds of the kind `kind` but the newest `keep` by start, with their arms and rows, in the
--- transaction the caller holds; returns how many it dropped.
local function drop(db: results.Store, kind: string, keep: integer): (integer) | (nil, Failure)
  local doomed = "SELECT id FROM rounds WHERE substr(id, 1, ?1) = ?2 ORDER BY started_ns DESC, id DESC " ..
    "LIMIT -1 OFFSET ?3"
  local args: {Sqlite.Value} = { { integer = #kind + 1 }, { text = kind .. "-" }, { integer = keep } }
  local rows, rows_why = db:rows(doomed, args)
  if rows == nil then return nil, rows_why end
  if #rows == 0 then return 0 end
  for _, statement in ipairs({ "DELETE FROM bench_runs WHERE round IN (" .. doomed .. ")",
      "DELETE FROM bench_rounds WHERE round IN (" .. doomed .. ")",
      "DELETE FROM bench_files WHERE round IN (" .. doomed .. ")",
      "DELETE FROM bench_loads WHERE round IN (" .. doomed .. ")",
      "DELETE FROM test_runs WHERE round IN (" .. doomed .. ")",
      "DELETE FROM arms WHERE round IN (" .. doomed .. ")",
      "DELETE FROM rounds WHERE id IN (" .. doomed .. ")" }) do
    local ran, ran_why = db:run(statement, args)
    if not ran then return nil, ran_why end
  end
  return #rows
end

--- Keeps `round` in `db`, all or none, and returns its id: "bench-" and its start in nanoseconds. Each arm's binary
--- is named by the sha256 of the file at its path. The oldest bench rounds past [`results.KEEP`] go.
function results.keep_bench(db: results.Store, round: results.Round): (string) | (nil, string)
  local id = "bench-" .. tostring(round.started_ns)
  local shas: mut {string} = {}
  for _, arm in ipairs(round.arms) do
    local sha, why = binary_sha(db, arm.path)
    if sha == nil then
      return nil, "results: arm " .. arm.name .. ": " .. why
    end
    shas[#shas + 1] = sha
  end
  local ok, why = db:transact(function(): (true) | (nil, Failure)
    local noted, noted_why = db:run("INSERT INTO rounds (id, started_ns, finished_ns) VALUES (?1, ?2, ?3)",
      { { text = id }, { integer = round.started_ns }, { integer = Clock.now_ns() } })
    if not noted then return nil, noted_why end
    local timed, timed_why = db:run("INSERT INTO bench_rounds (round, target_ms, best_of) VALUES (?1, ?2, ?3)",
      { { text = id }, { integer = round.timing.target_ms }, { integer = round.timing.best_of } })
    if not timed then return nil, timed_why end
    local sample, sample_why = db:prepare("INSERT INTO bench_runs (round, arm, bench, rep, ns_per_op, n, bytes) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)")
    if sample == nil then return nil, sample_why end
    for i, arm in ipairs(round.arms) do
      local put, put_why = db:run("INSERT INTO arms (round, name, binary, path) VALUES (?1, ?2, ?3, ?4)",
        { { text = id }, { text = arm.name }, { text = assert(shas[i]) }, { text = arm.path } })
      if not put then
        sample:close()
        return nil, put_why
      end
      for _, s in ipairs(arm.samples) do
        local kept, kept_why = sample:run({ { text = id }, { text = arm.name }, { text = s.bench },
          { integer = s.rep }, { number = s.ns_per_op }, { integer = s.n }, { integer = s.bytes } })
        if not kept then
          sample:close()
          return nil, kept_why
        end
      end
    end
    sample:close()
    for path, sha in pairs(round.files or {}) do
      local put, put_why = db:run("INSERT INTO bench_files (round, path, sha256) VALUES (?1, ?2, ?3)",
        { { text = id }, { text = path }, { text = sha } })
      if not put then return nil, put_why end
    end
    -- One row a test file, its paths a line each: a row a path would be some ten thousand for a round of every bench.
    for file, paths in pairs(round.loads or {}) do
      local put, put_why = db:run("INSERT INTO bench_loads (round, file, paths) VALUES (?1, ?2, ?3)",
        { { text = id }, { text = file }, { text = table.concat(paths, "\n") } })
      if not put then return nil, put_why end
    end
    local _, drop_why = drop(db, "bench", results.KEEP["bench"] or 100)
    if drop_why ~= nil then return nil, drop_why end
    return true
  end)
  if not ok then return nil, "results: " .. tostring(why) end
  return id
end

--- Keeps the test run `round` in `db`, all or none, and returns its id: "tests-" and its start in nanoseconds. Its
--- arm's binary is named by its sha256 ([`binary_sha`]). The oldest test rounds past [`results.KEEP`] go with it.
function results.keep_tests(db: results.Store, round: results.TestRound): (string) | (nil, string)
  local id = "tests-" .. tostring(round.started_ns)
  local sha, sha_why = binary_sha(db, round.path)
  if sha == nil then return nil, "results: arm " .. round.arm .. ": " .. sha_why end
  local ok, why = db:transact(function(): (true) | (nil, Failure)
    local noted, noted_why = db:run("INSERT INTO rounds (id, started_ns, finished_ns) VALUES (?1, ?2, ?3)",
      { { text = id }, { integer = round.started_ns }, { integer = Clock.now_ns() } })
    if not noted then return nil, noted_why end
    local put, put_why = db:run("INSERT INTO arms (round, name, binary, path) VALUES (?1, ?2, ?3, ?4)",
      { { text = id }, { text = round.arm }, { text = sha }, { text = round.path } })
    if not put then return nil, put_why end
    -- Each test's id, read once: a whole run names thousands, most of them named before.
    local ids: mut {string: integer} = {}
    local known, known_why = db:rows("SELECT id, path, test FROM tests")
    if known == nil then return nil, known_why end
    for _, row in ipairs(known) do
      ids[row:text(2) .. "\0" .. row:text(3)] = row:integer(1)
    end
    local named, named_why = db:prepare("INSERT INTO tests (path, test) VALUES (?1, ?2) RETURNING id")
    if named == nil then return nil, named_why end
    local timed, timed_why = db:prepare("INSERT OR REPLACE INTO test_runs (test, round, arm, ns, outcome) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5)")
    if timed == nil then
      named:close()
      return nil, timed_why
    end
    for _, t in ipairs(round.times) do
      local key = t.path .. "\0" .. t.test
      local test_id = ids[key]
      if test_id == nil then
        local rows, rows_why = named:rows({ { text = t.path }, { text = t.test } })
        local row = if rows ~= nil then rows[1] else nil end
        if row == nil then
          named:close()
          timed:close()
          return nil, rows_why or Failure.new("no id for " .. t.path .. " " .. t.test)
        end
        test_id = row:integer(1)
        ids[key] = test_id
      end
      local kept, kept_why = timed:run({ { integer = test_id }, { text = id }, { text = round.arm },
        { integer = t.ns }, { text = t.outcome } })
      if not kept then
        named:close()
        timed:close()
        return nil, kept_why
      end
    end
    named:close()
    timed:close()
    local _, drop_why = drop(db, "tests", results.KEEP["tests"] or 30)
    if drop_why ~= nil then return nil, drop_why end
    return true
  end)
  if not ok then return nil, "results: " .. tostring(why) end
  return id
end

--- Opens the store in the build directory `dir`, keeps `round` there with `keeper` ([`results.keep_bench`],
--- [`results.keep_tests`]) and closes it; returns the round's id and the store's path, or nil and why.
function results.keep_in<R>(dir: string, keeper: function(results.Store, R): (string) | (nil, string),
                            round: R): (string, string) | (nil, string)
  local path = results.path(dir)
  local db, open_trouble = results.open(path)
  if db == nil then return nil, open_trouble end
  local id, trouble = keeper(db, round)
  local _, _ = db:close()
  if id == nil then return nil, trouble end
  return id, path
end

--- The times of the test `test` of `path` across the rounds the store keeps, newest first.
function results.test_times(db: results.Store, path: string, test: string): ({results.Timed}) | (nil, string)
  local rows, why = db:rows("SELECT t.round, r.started_ns, a.binary, t.arm, t.ns, t.outcome FROM tests n " ..
      "JOIN test_runs t ON t.test = n.id JOIN rounds r ON r.id = t.round " ..
      "JOIN arms a ON a.round = t.round AND a.name = t.arm " ..
      "WHERE n.path = ?1 AND n.test = ?2 ORDER BY r.started_ns DESC, t.arm", { { text = path }, { text = test } })
  if rows == nil then return nil, "results: " .. tostring(why) end
  local found: mut {results.Timed} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = { round = row:text(1), started_ns = row:integer(2), binary = row:text(3), arm = row:text(4),
      ns = row:integer(5), outcome = row:text(6) }
  end
  return found
end

--- How the bench round `round` timed its samples, or why that is not known: a round kept before rounds said has
--- no row.
function results.bench_timing(db: results.Store, round: string): (results.Timing) | (nil, string)
  local rows, why = db:rows("SELECT target_ms, best_of FROM bench_rounds WHERE round = ?1", { { text = round } })
  if rows == nil then return nil, "results: " .. tostring(why) end
  local row = rows[1]
  if row == nil then
    return nil, "results: round " .. round .. " does not say how it timed its benches"
  end
  return { target_ms = row:integer(1), best_of = row:integer(2) }
end

--- The sha256 of each source file the bench round `round` names, by path ([`results.Round`]'s `files`); empty for a
--- round that names none. With `benches`, only those the test files of these benches load; every one where the round
--- does not say what one of them loads, as a round kept before rounds said does not.
function results.bench_files(db: results.Store, round: string, benches?: {string}): ({string: string}) | (nil, string)
  local rows, why = db:rows("SELECT path, sha256 FROM bench_files WHERE round = ?1", { { text = round } })
  if rows == nil then return nil, "results: " .. tostring(why) end
  local found: mut {string: string} = {}
  for _, row in ipairs(rows) do
    found[row:text(1)] = row:text(2)
  end
  if benches == nil then return found end
  local loads, loads_why = db:rows("SELECT file, paths FROM bench_loads WHERE round = ?1", { { text = round } })
  if loads == nil then return nil, "results: " .. tostring(loads_why) end
  local loaded: mut {string: string} = {}
  for _, row in ipairs(loads) do
    loaded[row:text(1)] = row:text(2)
  end
  local narrowed: mut {string: string} = {}
  for _, bench in ipairs(benches) do
    local paths = loaded[bench:match("^(.+):[%w_]+$") or bench]
    if paths == nil then return found end
    for path in paths:gmatch("[^\n]+") do
      local sha = found[path]
      if sha ~= nil then narrowed[path] = sha end
    end
  end
  return narrowed
end

--- The samples of `arm` in the round `round`, in the order of their bench and rep.
function results.bench_samples(db: results.Store, round: string, arm: string): ({results.Sample}) | (nil, string)
  local rows, why = db:rows("SELECT bench, rep, ns_per_op, n, bytes FROM bench_runs WHERE round = ?1 AND arm = ?2 " ..
      "ORDER BY bench, rep", { { text = round }, { text = arm } })
  if rows == nil then return nil, "results: " .. tostring(why) end
  local found: mut {results.Sample} = {}
  for _, row in ipairs(rows) do
    found[#found + 1] = { bench = row:text(1), rep = row:integer(2), ns_per_op = row:number(3), n = row:integer(4),
      bytes = row:integer(5) }
  end
  return found
end

return results
