--- What a test run keeps of earlier runs in the working database: one row for each result, the failures' messages,
--- the tests that ran before, and how many runs of each are kept. Used by [`internal.build.test`].

local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local hashing = require("internal.build.digest")
local bind = require("internal.build.bind")
-- A checkout's id is hashed through internal.build.digest,
-- as internal.build.declared_key's key material is.
local hex_sha256 = hashing.hex_sha256
local text = bind.text

local record TestHistory
end

function TestHistory.record_run(handle: Sqlite.Handle, path: string, name: string,
                                passed: boolean, message: string, ran_at_ns: integer,
                                key: string, run_at_ns: integer, elapsed: integer): boolean, string
  local answered, answer_why = handle:run(
    "INSERT OR REPLACE INTO runs (path, test, passed, message, ran_at_ns, " ..
      "key, run_at_ns, elapsed_ns) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
    { text(path), text(name), { integer = if passed then 1 else 0 end }, text(message),
      { integer = ran_at_ns }, text(key), { integer = run_at_ns }, { integer = elapsed } })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- Records a failure of test `name` in `path` in `failures`. Unlike a `runs` row, a later run does not replace this
--- row, so a test that failed once and then passed still keeps its failure and message. `key` is the same value
--- `runs` holds.
function TestHistory.record_failure(handle: Sqlite.Handle, path: string, name: string, message: string,
                                    ran_at_ns: integer, key: string, run_at_ns: integer): boolean, string
  local kept, why = handle:run(
    "INSERT OR REPLACE INTO failures (path, test, message, ran_at_ns, key, run_at_ns) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    { text(path), text(name), text(message), { integer = ran_at_ns }, text(key), { integer = run_at_ns } })
  if not kept then return false, tostring(why) end
  return true, ""
end

--- Returns every test that has a `runs` row, keyed by "path name" (each test that ran or stood here before).
function TestHistory.previous_runs(handle: Sqlite.Handle): {string:boolean}?, string
  local rows, trouble = handle:rows("SELECT path, test FROM runs")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string:boolean} = {}
  for _, row in ipairs(rows) do
    out[row:text(1) .. " " .. row:text(2)] = true
  end
  return out, ""
end

--- Number of runs a verdict is kept after the last run that relied on it.
local kept_runs = 10

--- Number of newest `test_runs` for which a `coverage` snapshot is kept.
local kept_snapshots = 10

--- Number of newest `failures` rows kept per test, so a run where every test fails drops no other test's history.
local kept_failures = 10

--- Number of each test's newest passes kept in `observed_passes`, each with its row of hits (about 25 KB). This is
--- enough to go back and forth between a few branches, where every edit to what a key holds beside the program adds
--- another pass.
local kept_passes = 4

--- Drops old history rows from the database:
---
--- - every verdict no run has relied on lately
--- - each test's `observed_passes` except its newest `kept_passes`
--- - `hits_by_test` rows credited only by dropped verdicts and not needed for any test to stand on by what it read
---   (`observed_passes`)
--- - every `coverage` snapshot older than the newest `kept_snapshots` runs
--- - any `test_runs` row no table references
--- - every `failures` row older than its test's newest `kept_failures`
---
--- A standing verdict's rows are never dropped out from under it. Only a verdict already gone can lose them.
function TestHistory.prune_history(handle: Sqlite.Handle, run: integer): boolean, string
  local dropped, drop_trouble = handle:run(
    "DELETE FROM verdicts WHERE seen < ?1", { { integer = run - kept_runs } })
  if not dropped then
    return false, tostring(drop_trouble)
  end
  local pruned_passes, passes_trouble = handle:exec(
    "DELETE FROM observed_passes WHERE rest_key IN (SELECT rest_key FROM (SELECT rest_key, row_number() OVER " ..
      "(PARTITION BY test ORDER BY run_at_ns DESC, rest_key) AS newer FROM observed_passes) WHERE newer > " ..
      tostring(kept_passes) .. ")")
  if not pruned_passes then
    return false, tostring(passes_trouble)
  end
  local pruned_credits, credits_trouble = handle:exec(
    "DELETE FROM hits_by_test WHERE ran_at_ns NOT IN (SELECT run_at_ns FROM verdicts) " ..
      "AND (ran_at_ns, test) NOT IN (SELECT run_at_ns, test FROM observed_passes)")
  if not pruned_credits then
    return false, tostring(credits_trouble)
  end
  -- Delete by range, not `NOT IN`: the key leads with `ran_at_ns`, so this reads only the rows it drops and no kept
  -- snapshots. Query the oldest kept run separately, because with a subquery in WHERE, SQLite gathers the key of
  -- every row to drop before dropping any.
  local oldest, oldest_trouble = handle:one(
    "SELECT coalesce(min(ran_at_ns), 0) FROM (SELECT ran_at_ns FROM test_runs ORDER BY ran_at_ns DESC LIMIT " ..
      tostring(kept_snapshots) .. ")")
  if oldest == nil then return false, tostring(oldest_trouble) end
  local pruned_snapshots, snapshots_trouble = handle:run(
    "DELETE FROM coverage_modules WHERE ran_at_ns < ?1", { { integer = oldest:integer(1) } })
  if not pruned_snapshots then
    return false, tostring(snapshots_trouble)
  end
  -- Each table's key leads with `ran_at_ns`, so each run is one lookup.
  local pruned_runs, runs_trouble = handle:exec(
    "DELETE FROM test_runs WHERE NOT EXISTS (SELECT 1 FROM coverage_modules c WHERE c.ran_at_ns = test_runs.ran_at_ns) " ..
      "AND NOT EXISTS (SELECT 1 FROM hits_by_test h WHERE h.ran_at_ns = test_runs.ran_at_ns)")
  if not pruned_runs then return false, tostring(runs_trouble) end
  local pruned_failures, failures_trouble = handle:exec(
    "DELETE FROM failures WHERE (path, test, ran_at_ns) IN (SELECT path, test, ran_at_ns FROM " ..
      "(SELECT path, test, ran_at_ns, row_number() OVER " ..
      "(PARTITION BY path, test ORDER BY ran_at_ns DESC) AS newer FROM failures) WHERE newer > " ..
      tostring(kept_failures) .. ")")
  if not pruned_failures then return false, tostring(failures_trouble) end
  return true, ""
end

--- Returns the id that identifies this checkout among the shared rows. It is created the first time build.db is asked
--- for one and kept in `meta`, so a checkout made again at the same path, or one whose o/ is removed, is a different
--- checkout.
function TestHistory.checkout_id(records: Sqlite.Handle, root: string, now_ns: integer): string
  local rows, _ = records:rows("SELECT value FROM meta WHERE key = 'checkout'")
  if rows ~= nil and rows[1] ~= nil then return rows[1]:text(1) end
  local made = hex_sha256(root .. "\0" .. tostring(now_ns) .. "\0" ..
      tostring(Clock.monotonic_ns()) .. "\0" .. tostring(function() end))
  local _, _ = records:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('checkout', ?1)",
    { text(made) })
  return made
end

return TestHistory
