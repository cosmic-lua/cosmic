--- Runs every test defined in the tree that is not already covered by a stored verdict, each in its own process.
--- Records each verdict in the working database, `build.db`, which never ships and is never carried in the
--- projection, `cosmic.db`.
---
--- Each test runs in a worker ([`internal.build.test_worker`]), which is this binary started with the test's module,
--- name, and temporary directory. Each worker runs in its own process group with captured standard streams and a
--- deadline; past the deadline, the runner ends the whole process group and the test fails. The deadline comes from
--- `--timeout SECONDS` or `COSMIC_TEST_TIMEOUT`: 10 by default, 120 for a checked run, at least ten times
--- `FUZZ_SECONDS` when `FUZZ_SECONDS` is set, and at least 30 for a module whose tests start this program, multiplied
--- by `COSMIC_TEST_SLOWDOWN` on a host that declares itself slower. Up to `--jobs N` workers run at once, defaulting
--- to one more than the number of processors. A worker reports over a pipe what it hit and whether the test passed.
--- Only this runner process opens the build database and writes verdicts. A test that exits, crashes, or hangs its
--- process fails on its own, and its output is shown only when it fails.
---
--- [`internal.build.test_key`], which internal/build/harness_epoch.tl holds, builds a verdict's key, looks up
--- verdicts by key, and decides what each worker receives. This module is the runner around it (scheduling, history,
--- coverage, and summary), and an edit to this module moves no digest of the harness. The types the two modules share
--- live in [`internal.build.test_state`].
---
--- A verdict is keyed by what the test is given rather than by what it reads. The key is the digest of the test's
--- declared inputs (below), computed before the test runs ([`internal.build.declared_key`]). While that key is
--- unchanged, a passing verdict still applies and the test does not run again. The lines the test hit when that
--- verdict was produced, including while loading its module, are credited to the current run. Verdicts are kept by
--- key, so undoing an edit finds the old verdict again. A failing verdict is never reused. A failing test runs until
--- it passes.
---
--- A sandboxed run's key does not include the tree's path, so every checkout with sandboxed workers shares its
--- passing verdicts ([`internal.build.shared_verdicts`]). If this checkout has no verdict for a test, it reuses a
--- verdict from another checkout with the same content, under the same rules. That verdict is then recorded in this
--- checkout as this run's verdict.
---
--- A `local function test_*` at the top level of a `kind = "test"` module cannot be reached from outside that file.
--- [`internal.build.importer`] appends a generated `return { test_foo = test_foo, ... }` to the module's compiled
--- Lua, using the names discovery found. Calling `require` on the module then gives this runner every test as a table
--- entry. The Teal source that the test's author wrote is never modified.
---
--- A test function receives one argument: the path to a fresh, writable directory made for it. That path goes through
--- a symbolic link (`<scratch>/tmp`, pointing to `<scratch>/real`, inside a scratch directory made by
--- [`Fs.mkdtemp`]), so code that resolves one path with [`Fs.absolute`] and not another compares them wrongly on
--- every platform, as it would under macOS's `/var` (a link to `/private/var`). The runner removes the scratch
--- directory once the test passes and leaves a failing test's directory behind so you can inspect its files. The
--- exception is a worker with its own tmpfs, which creates the directory itself ([`test_sandbox.Plan`]'s
--- `own_scratch`) and leaves no directory on the host; `COSMIC_TEST_SANDBOX=0` keeps one. A test that ignores the
--- argument (the ordinary shape, a bare `assert()`) is still called with it, and Lua drops the unused argument.
---
--- A test's inputs are its default inputs (its module's import closure as source files, the corpora of the fuzz
--- properties it names, and a pinned environment) plus what its module declares in a top-level `Test.policy { ... }`
--- ([`cosmic.test`]): paths of the tree and the host, variables, the network, the tool, and the projection. A
--- sandboxed test that reads anything its module does not declare finds nothing there and fails with its own error.
--- Each worker runs sandboxed to those inputs under a policy ([`internal.build.test_policy`]) built from the paths
--- [`internal.build.test_sandbox`] plans, with the tree at /tree and its scratch directory beneath /tmp
--- ([`test_sandbox.scratch`]). Every process the worker starts runs under the same policy, so reading anything else
--- finds nothing.
---
--- If no worker can start under a policy (on macOS, on a host refusing user namespaces or Landlock, or under a root
--- that cannot map the user a policy runs as), or if `COSMIC_TEST_SANDBOX=0` turns sandboxing off, the run reports
--- that and why, and runs each test unsandboxed. With `COSMIC_TEST_SANDBOX=1` or `COSMIC_CI_REQUIRE_SANDBOX=1`, the
--- run fails there instead. An unsandboxed run keys and reuses verdicts by declared inputs as a sandboxed run does,
--- and gives each worker the environment a sandbox would. Its worker sees the tree where it is, so its key holds that
--- path too. Nothing holds a worker to the rest of what it declares: the run trusts the declaration, which a
--- sandboxed run of the same test on another host (CI's Linux legs) enforces. Its verdicts are kept apart from
--- sandboxed verdicts by a runtime of their own, so neither stands for the other. It shares verdicts only through a
--- file named by `COSMIC_VERDICT_CACHE`, never through the cache every sandboxed checkout shares by default. Because
--- an unsandboxed worker is held to nothing, another checkout trusts its verdict only when asked to (CI's macOS leg).
---
--- With `--check-types` (or `COSMIC_TEST_CHECK_TYPES=1`), the run compiles the tree with checks on each declared
--- parameter, return value, and record field write ([`importer.compile`]'s `checks`). When a run names specific
--- tests, it compiles only the modules those tests may load ([`internal.build.checked_reach`]). At the end, the run
--- reports any values whose kind their declared type does not allow. A checked run uses verdicts of its own kind,
--- separated by a part of the key that names the mode ([`internal.build.test_key`]). A test that hits any violation
--- saves no verdict, so it runs again and reports the violation again. Type checking changes a verdict only when a
--- read's narrowing fact is false, in which case the test fails with "fact violated". Every other check reports
--- without failing, so tests pass or fail as they do without `--check-types`. The tree's projection is left
--- untouched, and the checked run writes its own projection beside it, so no tool or executable is built from checked
--- modules.
---
--- A test stands if its key has a passing verdict in this checkout or, by that key alone, in another checkout
--- ([`internal.build.shared_verdicts`]). Any other test runs, and its verdict is kept only if its inputs still digest
--- to the same key after it runs. A test that declares loopback addresses (the only network it may declare,
--- [`cosmic.test`]) runs offline like every sandboxed test and is keyed. No verdict is assumed, and `--all` (or
--- `COSMIC_TEST_ALL=1`) runs every test the run chooses, even if a verdict stands.

local Child = require("cosmic.child")
local Doctest = require("internal.build.doctest")
local Failure = require("cosmic.failure")
local Signal = require("cosmic.signal")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local type test_inputs = require("internal.build.test_inputs")
local Findings = require("internal.build.findings")
local build_paths = require("internal.build.paths")
local cache_lifetime = require("internal.build.cache_lifetime")
local scratch_sweep = require("internal.build.scratch_sweep")
local Sqlite = require("cosmic.sqlite")
local lua_tail = require("internal.build.lua_tail")
local sys = require("cosmic.sys")
local checked_reach = require("internal.build.checked_reach")
local clock = require("internal.build.clock")
local progress = require("internal.build.progress")
local c_functions = require("internal.build.c_functions")
local dispatch_sites = require("internal.build.dispatch_sites")
local importer = require("internal.build.importer")
local Refusals = require("internal.build.refusals")
local exit_status = require("internal.build.exit_status")
local TerminalText = require("cosmic.terminal_text")
local type Module = importer.Module
local plural = require("lang.plural")
local seconds = require("internal.build.seconds")
local reboot = require("internal.build.reboot")
local rebuild_lock = require("internal.build.rebuild_lock")
local launcher_cores = require("internal.build.launcher_cores")
local run_stamp = require("internal.build.run_stamp")
local tree = require("internal.build.tree")
local raw_text = require("internal.cosmic.text")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local confine = require("internal.build.confine")
local shared_compiles = require("internal.build.shared_compiles")
local shared_sqlite = require("internal.build.shared_sqlite")
local shared_verdicts = require("internal.build.shared_verdicts")
local test_names = require("lang.test_names")
local test_report = require("internal.build.test_report")
local type_violations = require("internal.build.type_violations")
local test_sandbox = require("internal.build.test_sandbox")
local test_sandbox_probe = require("internal.build.test_sandbox_probe")
local declared_key = require("internal.build.declared_key")
local hashing = require("internal.build.digest")
local identity = require("internal.build.identity")
local host_names = require("internal.build.host_names")
local host_requires = require("internal.build.host_requires")
local test_checked = require("internal.build.test_checked")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local TestCoverage = require("internal.build.test_coverage")
local TestReached = require("internal.build.test_reached")
local TestHits = require("internal.build.test_hits")
local TestSelection = require("internal.build.test_selection")
local type State = require("internal.build.test_state")

local logger = require("internal.build.logger")
local log = logger.log
local bind = require("internal.build.bind")

-- A checkout's id and the census's digests are hashed through internal.build.digest,
-- as internal.build.declared_key's key material is.
local hex_sha256 = hashing.hex_sha256

local type Recording = State.Recording
local type Job = State.Job
local type Unmet = State.Unmet

local record test
  --- Runs the tests selected by `options`, releases the rebuild lock, and returns the exit status.
  --- [`cmd/cosmic/test.tl`] reads the command line into `options`.
  run: function(options: Options): integer
  --- The number of tests this run ran, and the number it settled from standing verdicts
  --- ([`internal.build.test_state`]'s [`Tally`]).
  type Tally = State.Tally

  --- Benchmark options requested by `cosmic test --bench` ([`test.Options`]'s `bench`).
  record BenchAsk
    target_ns: integer
    rounds: integer
    json: boolean
  end

  --- Options that the `test` verb ([`cmd/cosmic/test.tl`]) reads from its command line and the environment for
  --- [`test.run`].
  record Options
    --- The command line, which a stale tool re-enters after rebuilding itself.
    argv: {string}
    --- The tree's root, absolute.
    root: string
    limits: State.Limits
    --- The command-line options that set `limits`, for a run that this run starts.
    limit_words: {string}
    --- The mode returned by [`test_sandbox.mode`].
    sandbox_mode: string
    --- The selectors, each as [`internal.build.test_selection`]'s `selector` spells it.
    selectors: {string}
    --- Whether tests with standing verdicts are run again (`--all`, `--profile`, `--bench`, `--fuzz-deep`).
    forced: boolean
    --- Whether to look up verdicts from other checkouts (not `--no-shared`).
    consult: boolean
    census: boolean
    --- Whether the run compiles the tree with run-time checks and reports what they find (`--check-types`).
    checks: boolean
    --- Whether the run starts no job after the first failure (`--bail`).
    bail: boolean
    --- Whether the run shows what a passing test printed beneath it (`--show-output`).
    show_output: boolean
    shard?: TestSelection.Shard
    --- The coverage floors given to the run (`--min`, `--min-file`), or nil if neither is set.
    floors?: test_report.Floors
    --- The absolute path of the directory each worker writes its profile into, or nil if none.
    profile?: string
    bench?: BenchAsk
    --- Whether `--fuzz-deep` asks for a deep fuzz run of only the selected fuzz properties.
    fuzz_deep?: boolean
    --- The case named by `FUZZ_CASE`, which some property in the run must check, or nil if `FUZZ_CASE` is unset.
    fuzz_case?: string
    --- Whether the run prints the tests it chooses and runs none (`--list`).
    list?: boolean
    --- Whether a passing run prints one line, and any other run (including one with no tests) prints its report on
    --- stderr (`--quiet`).
    quiet?: boolean
  end
end

--- Returns the message of a failure returned by a child's handle, or "" if `why` is nil.
local function words(why: Failure?): string
  if why == nil then return "" end
  return why.message
end

local text = bind.text

local function record_run(handle: Sqlite.Handle, path: string, name: string,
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
function test.record_failure(handle: Sqlite.Handle, path: string, name: string, message: string,
                             ran_at_ns: integer, key: string, run_at_ns: integer): boolean, string
  local kept, why = handle:run(
    "INSERT OR REPLACE INTO failures (path, test, message, ran_at_ns, key, run_at_ns) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    { text(path), text(name), text(message), { integer = ran_at_ns }, text(key), { integer = run_at_ns } })
  if not kept then return false, tostring(why) end
  return true, ""
end

--- Returns every test that has a `runs` row, keyed by "path name" (each test that ran or stood here before).
local function previous_runs(handle: Sqlite.Handle): {string:boolean}?, string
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
function test.prune_history(handle: Sqlite.Handle, run: integer): boolean, string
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
local function checkout_id(records: Sqlite.Handle, root: string, now_ns: integer): string
  local rows, _ = records:rows("SELECT value FROM meta WHERE key = 'checkout'")
  if rows ~= nil and rows[1] ~= nil then return rows[1]:text(1) end
  local made = hex_sha256(root .. "\0" .. tostring(now_ns) .. "\0" ..
      tostring(Clock.monotonic_ns()) .. "\0" .. tostring(function() end))
  local _, _ = records:run("INSERT OR REPLACE INTO meta (key, value) VALUES ('checkout', ?1)",
    { text(made) })
  return made
end

--- Records one test settled from its standing verdict (`found`, whose
--- lookup says it stands: [`test_key.lookup`]).
local function stand(rec: Recording, credited: TestHits.Credited, m: Module,
                     name: string, id: string, found: test_key.Lookup)
  local key, stood = assert(found.key), assert(found.own)
  rec.tally.cached = rec.tally.cached + 1
  local owed = credited[stood.run_at_ns] or {}
  credited[stood.run_at_ns] = owed
  owed[#owed + 1] = id
  local kept, keep_trouble = record_run(rec.records, m.path, name, true, "",
    Clock.now_ns(), key, stood.run_at_ns, stood.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.stand_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
end

--- Returns the source line of each instruction in module `path` from this run's projection bytecode
--- ([`lua_tail.instruction_lines`]), cached in `rec`. Returns nil and an error message if the projection holds none
--- or the chunk cannot be read.
local function instruction_lines_of(rec: Recording, path: string): {integer}?, string
  local known = rec.instruction_lines[path]
  if known ~= nil then return known, "" end
  local projection = rec.projection
  if projection == nil then return nil, "the run has no projection" end
  local opened, trouble = Sqlite.open(projection)
  if opened == nil then return nil, tostring(trouble) end
  local db: Sqlite.Handle = opened
  local rows, rows_trouble = db:rows("SELECT chunk(bytecode) FROM modules WHERE path = ?1", { text(path) })
  local _, _ = db:close()
  if rows == nil then return nil, projection .. ": " .. tostring(rows_trouble) end
  local row = rows[1]
  if row == nil then return nil, "module not in the projection" end
  local lines, why = lua_tail.instruction_lines(row:blob(1), path)
  if lines == nil then return nil, why end
  local defines, defines_why = lua_tail.defined_lines(row:blob(1), path)
  if defines == nil then return nil, defines_why end
  rec.instruction_lines[path] = lines
  rec.defined_lines[path] = defines
  return lines, ""
end

--- Returns `code_identities` ([`internal.build.test_hits`]) for this run's basis, cached in `rec`. Returns an empty
--- table if the run has no basis yet (it is unsandboxed), which numbers no instruction.
local function codes_of(rec: Recording): {string:string}
  local known = rec.codes
  if known ~= nil then return known end
  local basis = rec.basis
  if basis == nil then return {} end
  local made = TestHits.code_identities(basis.stripped)
  rec.codes = made
  return made
end

--- Records one sandboxed test settled from a verdict another checkout reached under its declared key (`found`, whose
--- [`test_key.lookup`] says to share it). It records the verdict as this run's own, with the lines that run hit, so a
--- later run of this checkout stands on it without the shared cache. Its row is kept as the shared verdicts hold it
--- ([`internal.build.test_hits`]'s `decode_hits`), including lines of a module numbered in another text, so a later
--- run standing on it drops them and reports that again.
local function share(rec: Recording, m: Module, name: string, id: string,
                     found: test_key.Lookup)
  local key, elsewhere = assert(found.key), assert(found.elsewhere)
  rec.tally.cached = rec.tally.cached + 1
  rec.tally.shared = rec.tally.shared + 1
  local taking = rec.taking
  rec.by_test[id] = { TestHits.decode_hits(elsewhere.kept, rec.shared_folded, taking.hits, taking.identities, rec.stale,
    taking.unowned, function(path: string): {integer}?, string
      return instruction_lines_of(rec, path)
    end, codes_of(rec)) }
  local kept, keep_trouble = record_run(rec.records, m.path, name, true, "",
    Clock.now_ns(), key, rec.run_at_ns, elsewhere.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.share_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
end

--- Number of loads whose hits `finish` remembers as taken. The workers of a few modules finish in turn.
local loads_kept <const> = 8

--- Returns the line each function in module `path` is defined on ([`lua_tail.defined_lines`]), as read by
--- [`instruction_lines_of`].
local function defined_lines_of(rec: Recording, path: string): {integer:integer}?, string
  local _, why = instruction_lines_of(rec, path)
  local known = rec.defined_lines[path]
  if known == nil then return nil, why end
  return known, ""
end

--- Returns `said` with each traceback frame that names a function in a numbered chunk (`function <module:ordinal>`,
--- with ordinal past [`lua_tail.ordinal_base`]: a pure store's import from `take` of [`internal.build.test_hits`])
--- rewritten to the module's file from `files` and the line where this run's text defines that function from
--- `defined_of`. This is for display only: no key holds the line. A frame that cannot be placed is left as it is. A
--- message has no position in such a chunk (`module:-1:`), which has no line information.
function test.placed_positions(said: string, files: {string:string},
                               defined_of: function(string): {integer:integer}?, string): string
  return (said:gsub("<([%w_%.]+):(%d+)>", function(named: string, digits: string): string
    local ordinal = math.tointeger(tonumber(digits)) or 0
    local file = files[named]
    if ordinal > lua_tail.ordinal_base and file ~= nil then
      local defines, _ = defined_of(named)
      local line = if defines ~= nil then defines[ordinal - lua_tail.ordinal_base] else nil end
      -- A module made from a guide keeps its own name: the line is in the generated source, which [`doctest.in_doc`]
      -- maps to the guide's line.
      if line ~= nil and file:sub(-3) == ".md" then
        return "<" .. named .. ":" .. tostring(line) .. ">"
      end
      if line ~= nil then return "<" .. file .. ":" .. tostring(line) .. ">" end
    end
    return "<" .. named .. ":" .. digits .. ">"
  end))
end

--- Returns worker output `said` without the lines a fuzz property printed for the runner under a case
--- ([`test_report.case_prefix`]), which are not part of the test's own output.
local function without_cases(said: string): string
  local prefix = test_report.case_prefix()
  if said:find(prefix, 1, true) == nil then return said end
  local out: mut {string} = {}
  for line in said:gmatch("[^\n]*\n?") do
    if line:sub(1, #prefix) ~= prefix then out[#out + 1] = line end
  end
  return table.concat(out)
end

--- Calls [`test.placed_positions`] with this run's modules and text.
local function placed_positions(rec: Recording, said: string): string
  return test.placed_positions(said, rec.files, function(path: string): {integer:integer}?, string
    return defined_lines_of(rec, path)
  end)
end

--- Folds the violations reported by a finished worker into the run's violations by what they are and where they
--- occurred, adding the counts of violations already seen.
local function take_violations(rec: Recording, id: string, reported: worker.Report)
  for _, met in ipairs(reported.violations or {}) do
    met.at = placed_positions(rec, met.at)
    -- Rewrite a traceback frame named by its module name to the file it was read from, matching statements placed by
    -- the compiler.
    local named, line = met.at:match("^([%w_%.]+):(%d+)$")
    local file: string? = nil
    if named ~= nil then file = rec.files[named] end
    if file ~= nil and line ~= nil then met.at = file .. ":" .. line end
    local key = table.concat({ met.kind, met.at, met.target, met.declared, met.actual }, "\t")
    local known = rec.violations[key]
    if known ~= nil then
      known.count = known.count + met.count
    else
      rec.violations[key] = { kind = met.kind, at = met.at, target = met.target,
        declared = met.declared, actual = met.actual, count = met.count }
      rec.violation_order[#rec.violation_order + 1] = key
      rec.violation_tests[key] = id
    end
    rec.violation_met[#rec.violation_met + 1] = { key = key, test = id, count = met.count }
    rec.violators[id] = (rec.violators[id] or 0) + met.count
  end
  local unrecorded = reported.dropped or 0
  if unrecorded > 0 then rec.violators[id] = (rec.violators[id] or 0) + unrecorded end
  rec.violations_dropped = rec.violations_dropped + unrecorded
end

--- Query that shows every test's time: how long each test took when it last ran, or for a standing verdict, the time
--- of the run that earned it.
local times_query <const> = "cosmic sql --build \"select path, test, elapsed_ns/1000000 as ms " ..
  "from runs order by elapsed_ns desc limit 20\""

--- Returns the `count` slowest tests from `ran_ns` (id to nanoseconds), slowest first, formatted with seconds: "a.tl
--- t 12.3 s, b.tl u 9.0 s".
function test.slowest(ran_ns: {string:integer}, count: integer): string
  local record Timed
    id: string
    ns: integer
  end
  local timed: mut {Timed} = {}
  for id, ns in pairs(ran_ns) do
    timed[#timed + 1] = { id = id, ns = ns }
  end
  table.sort(timed, function(a: Timed, b: Timed): boolean
    if a.ns ~= b.ns then return a.ns > b.ns end
    return a.id < b.id
  end)
  local out: mut {string} = {}
  for index, t in ipairs(timed) do
    if index > count then break end
    out[index] = string.format("%s %.1f s", t.id, t.ns / 1e9)
  end
  return table.concat(out, ", ")
end

--- Returns the progress-line text for `longest`, the longest-running tests ([`progress.longest`]). When `said` is
--- false (the first such line of a run), it also includes the query for every test's time. Later lines omit the query
--- because it is long and the line appears every half minute.
function test.longest_detail(longest: string, said: boolean): string
  if said then return "longest running: " .. longest end
  return "longest running: " .. longest .. "; every test's time: " .. times_query
end

--- Duration a test runs before its completion is printed on its own line.
local slow_ns <const> = Clock.minutes(5)
--- Number of longest-running tests listed in a progress line.
local named <const> = 3

--- Returns the detail a progress line adds to its count: the number of tests that have failed so far (their reports
--- come at the end of the run) and the longest-running tests in `running` with their elapsed times, so a stalled run
--- lists the tests holding it up.
local function running_detail(rec: Recording, running: {Job}): string
  local under_way: mut {progress.Running} = {}
  for i, job in ipairs(running) do
    under_way[i] = { name = job.id, started_ns = assert(job.started_ns) }
  end
  local parts: mut {string} = {}
  if #rec.failures > 0 then
    parts[1] = tostring(#rec.failures) .. " failed so far"
  end
  local longest = progress.longest(under_way, Clock.monotonic_ns(), named)
  if longest ~= "" then
    parts[#parts + 1] = test.longest_detail(longest, rec.timed)
    rec.timed = true
  end
  return table.concat(parts, "; ")
end

--- Returns true if `path` in the tree is available to a sandboxed worker with `effective`: a source file in its
--- closure, a declared read, or beneath a declared read.
local function in_sandbox(effective: test_inputs.Effective, path: string): boolean
  if effective.files[path] == true then return true end
  for _, read in ipairs(effective.reads) do
    local granted = read:gsub("/+$", "")
    if path == granted or path:sub(1, #granted + 1) == granted .. "/" then return true end
  end
  return false
end

--- Returns hints to append to the failure `message` of a sandboxed test (one line each, preceded by a newline). It
--- includes hints for refusals the module's policy may lift ([`test_report.refusal_hint`]), and the grant to declare
--- for any file reported as not found if that file exists in the tree and is missing from the sandbox because the
--- module did not declare it. An unsandboxed run finds the file, and a path not in the tree is left for the test to
--- report.
local function grant_note(rec: Recording, job: Job, message: string): string
  local effective = rec.effective[job.m.path]
  if not rec.sandbox or effective == nil then return "" end
  local lines: mut {string} = {}
  for _, said in ipairs(test_report.missing_relative_paths(message)) do
    local path = said
    while path:sub(1, 2) == "./" do path = path:sub(3) end
    local there_status, _ = Fs.status(rec.root .. "/" .. path)
    local there = there_status ~= nil and there_status.exists
    if path ~= "" and not in_sandbox(effective, path) and there == true then
      local hint = test_report.tree_hint(path)
      lines[#lines + 1] = "\n  " .. hint
    end
  end
  -- Suggest a grant for a tree file the test tried to start but cannot run (declared `r` only, or not declared at
  -- all). A file the test can already run, or whose mode allows no one to execute it, cannot be fixed by a grant.
  -- Paths are resolved from the tree's root, as the test's paths are unless it started the child elsewhere.
  for _, said in ipairs(test_report.unstarted_relative_paths(message)) do
    local path = said
    while path:sub(1, 2) == "./" do path = path:sub(3) end
    local there_status, _ = Fs.status(rec.root .. "/" .. path)
    local stat = if there_status ~= nil then there_status.stat else nil end
    local runnable = stat ~= nil and (stat.mode & 73) ~= 0
    local runs = false
    for _, granted in ipairs(effective.runs or {}) do
      local dir = granted:gsub("/+$", "")
      if path == dir or path:sub(1, #dir + 1) == dir .. "/" then runs = true end
    end
    if path ~= "" and runnable and not runs then
      lines[#lines + 1] = "\n  " .. test_report.run_hint(path, in_sandbox(effective, path))
    end
  end
  local refused = test_report.refusal_hint(message, next(effective.network) ~= nil, effective.setid == true)
  if refused ~= "" then lines[#lines + 1] = "\n  " .. refused end
  return table.concat(lines)
end

--- Returns the lines a worker ran during its load and test for the files listed in `reaches`: everything
--- [`dispatch_sites.failure`] reads from its hits, and no lines from other files.
function test.reached(reaches: {dispatch_sites.Reach}, load_hits: {string:worker.Lines},
                      test_hits: {string:worker.Lines}): {string:{integer:boolean}}
  local ran: mut {string:mut {integer:boolean}} = {}
  for _, each in ipairs(reaches) do
    local path = each.path
    if ran[path] == nil then
      for _, taken in ipairs({ load_hits, test_hits }) do
        local lines = taken[path]
        if lines ~= nil then
          local into = ran[path] or {}
          ran[path] = into
          local _ = raw_text.add_runs(into, lines.runs)
        end
      end
    end
  end
  return ran
end

--- Returns the failure message if `job`'s test entered core C code that requires `cpu_features`, or "" otherwise. It
--- fails when the test passed, entered a function that turns on processor features
--- ([`internal.build.dispatch_sites`]), and its module does not declare `cpu_features`. Without that declaration, its
--- key holds no processor features, so its verdict would stand on a host with another processor. The checked
--- functions are those named by the worker's hits: the core C lines run during module load, during the test, and in
--- processes the test started. Code a module runs as it loads (a top-level search) counts as the module's as much as
--- a test's. Nothing is checked if the core observes no C ([`Coverage.native_functions`] is empty), if the test
--- reported nothing, or in a tree that is not cosmic's own whose C source is not there to read (unless
--- COSMIC_TEST_DISPATCH_CHECK=1, for the runner's own tests).
-- TODO: apply this check to projects outside cosmic's tree too, once the core reports which of its C functions turn
-- on processor features (the list is derived from the core's C source and the audit, which only cosmic's own tree
-- has). Without this, external tests that reach AES-NI, SHA-NI or the like without `cpu_features` stand on a host
-- with another processor.
local function dispatch_failure(rec: Recording, job: Job, reported: worker.Report?): string
  local effective = rec.effective[job.m.path]
  local texts = rec.c_texts
  if texts == nil or reported == nil or effective == nil or effective.cpu_features == true then
    return ""
  end
  local reaches = rec.dispatched
  if reaches == nil then
    local functions = Coverage.native_functions()
    local sources = c_functions.sources(texts)
    reaches = dispatch_sites.reaching(c_functions.spans(functions, sources), sources)
    rec.dispatched = reaches
  end
  return dispatch_sites.failure(reaches, test.reached(reaches, reported.load_hits, reported.test_hits))
end

--- Returns a hint appended when a fuzz property runs past its deadline under `FUZZ_ITERS`, because `FUZZ_ITERS`
--- requests inputs without extending the deadline. Returns "" for any other test, or if `FUZZ_SECONDS` is set (the
--- user already knows about it).
local function deadline_hint(name: string): string
  local view = test_key.worker_view()
  local iters = view["FUZZ_ITERS"]
  if iters == nil or not test_names.is_fuzz(name) or view["FUZZ_SECONDS"] ~= nil then return "" end
  return "\n  FUZZ_ITERS=" .. iters .. " does not extend the deadline: pass a longer --timeout SECONDS; without that or " ..
    "COSMIC_TEST_TIMEOUT named, FUZZ_SECONDS=N draws for N s at most under ten times that"
end

--- Records one finished job using the verdict its worker reported, or a failure explaining why there is no report.
--- Uses [`test_key.judge`] to evaluate the result and whether it checked, and [`test_key.keep`] to keep the verdict.
--- Returns the test's elapsed time as reported by the worker, or the time since the job started if there is no
--- report.
local function finish(rec: Recording, job: Job, result: Child.Result?,
                      trouble: string, refused?: boolean, unavailable?: string): integer
  rec.tally.ran = rec.tally.ran + 1
  local id = job.id
  local wall_ns = Clock.monotonic_ns() - assert(job.started_ns)
  if wall_ns >= slow_ns then
    -- Log this when the test ends, so a run cut short still names the tests that took the time.
    local _, _ = logger.summary("test", "slow: " .. id .. " took " .. progress.elapsed(wall_ns))
  end
  local judged = test_key.judge(rec, job, result, trouble, refused, unavailable)
  local reported, passed = judged.report, judged.passed
  -- Both the shown and recorded message report positions in a pure store's import at their line.
  local message = placed_positions(rec, judged.message)
  if not passed and result ~= nil and result.timed_out then
    message = message .. deadline_hint(job.name)
  end
  -- A guide's example fails at a line in the generated module; report it at the guide's own line instead.
  if job.m.generated == true and job.m.file:sub(-3) == ".md" then
    message = Doctest.in_doc(job.m.source, job.m.path, job.m.file, message)
  end
  local feature_failure = if passed then dispatch_failure(rec, job, reported) else "" end
  if feature_failure ~= "" then
    passed, message = false, feature_failure
    judged = { report = reported, passed = false, message = feature_failure, skipped = judged.skipped,
      unchecked = judged.unchecked, deliberate = judged.deliberate, checked = judged.checked,
      clean = judged.clean }
  end
  local skipped, unchecked = judged.skipped, judged.unchecked
  if skipped ~= "" then
    rec.tally.skipped = rec.tally.skipped + 1
    rec.skips[#rec.skips + 1] = id .. ": " .. skipped
  end
  -- A pass that made no call to `assert` is listed, fails a held run, and never keeps a verdict, so every run
  -- encounters it again. A standing verdict would hide it from the summary and from a held run that did not run it.
  if unchecked then
    rec.tally.unchecked = rec.tally.unchecked + 1
    rec.unchecked[#rec.unchecked + 1] = id
  end
  local deliberate = judged.deliberate
  local printed = result and result.stdout
  if passed and printed ~= nil and printed ~= "" then
    local prefix, case_prefix = test_report.stopped_prefix(), test_report.case_prefix()
    local own: mut {string} = {}
    for line in printed:gmatch("[^\n]+") do
      if line:sub(1, #prefix) == prefix then
        table.insert(rec.stopped, line:sub(#prefix + 1))
      elseif line:sub(1, #case_prefix) == case_prefix then
        local said = line:sub(#case_prefix + 1)
        local other = said:match("^skipped (.*)$")
        if other ~= nil then
          table.insert(rec.cases_skipped, other)
        else
          rec.cases_checked = rec.cases_checked + 1
        end
      else
        own[#own + 1] = line
      end
    end
    -- Lines the runner emits itself (a stopped fuzz property, or a checked or skipped case) are separated out so only
    -- the test's own output is shown.
    if rec.show_output and #own > 0 then
      rec.shown[id] = placed_positions(rec, table.concat(own, "\n"))
    elseif #own > 0 then
      rec.printed = rec.printed + 1
    end
  end
  -- A test that said why it did not check keeps its verdict: its pass is a
  -- function of its key, and it is counted apart.
  if passed and deliberate ~= "" then
    table.insert(rec.deliberate, deliberate:match("^[^\n]+") or deliberate)
  end
  -- In the records, neither a skip nor a pass with no `assert` call counts as a pass.
  local kept_pass = passed and skipped == "" and not unchecked
  local elapsed = wall_ns
  if reported ~= nil then
    elapsed = reported.elapsed_ns
    local timings, timing = rec.timings, reported.timing
    if timings ~= nil and timing ~= nil and passed then
      timings[job.m.file .. ":" .. job.name] = timing
    end
    if rec.checks then
      take_violations(rec, id, reported)
      if rec.violators[id] ~= nil then rec.violator_ns[id] = elapsed end
    end
    local lines_of = function(path: string): {integer}?, string
      return instruction_lines_of(rec, path)
    end
    -- Workers for one module's tests share a single table of module-load hits ([`worker.decode`]). Take it once and
    -- reuse it as the common part of each test's row.
    local loading: State.LoadTaken? = nil
    for _, known in ipairs(rec.loads_taken) do
      if known.from == reported.load_hits then loading = known end
    end
    if loading == nil then
      local taken = TestHits.take(rec.taking, reported.load_hits, lines_of, codes_of(rec))
      loading = { from = reported.load_hits, row = table.concat(taken.rows), whole = taken.whole }
      -- A report with no load hits has its own table, which no other report shares.
      if next(reported.load_hits) ~= nil then
        if #rec.loads_taken >= loads_kept then table.remove(rec.loads_taken, 1) end
        rec.loads_taken[#rec.loads_taken + 1] = loading
      end
    end
    local tested = TestHits.take(rec.taking, reported.test_hits, lines_of, codes_of(rec))
    local rows: mut {string} = { loading.row }
    for _, row in ipairs(tested.rows) do
      rows[#rows + 1] = row
    end
    rec.by_test[id] = rows
    -- A row missing lines the test reached would silently credit too few lines to every run that reuses it. Keep no
    -- verdict for it, so the next run runs the test again and reports why, just as this run does.
    if not (loading.whole and tested.whole) then
      judged = { report = reported, passed = passed, message = message, skipped = judged.skipped,
        unchecked = judged.unchecked, deliberate = judged.deliberate, checked = false, clean = judged.clean }
    end
  end
  -- Keyed by the test's declared inputs as they were before it started. Those inputs must still be the same, or the
  -- verdict describes no single state of them and is not kept.
  local key = job.declared
  -- A test with no key (one that reaches a network beyond loopback) is recorded under no key and runs every time. The
  -- sandbox restricts what child processes read to what the key covers ([`test_sandbox.Plan`]'s `held`). Unsandboxed,
  -- nothing enforces that, and the key trusts the declaration just as it trusts the test's own.
  if key == nil and job.unrun ~= true then rec.tally.every = rec.tally.every + 1 end
  local ran_at_ns, recorded_key = Clock.now_ns(), key or ""
  if job.unrun ~= true then
    rec.ran_ns[id] = elapsed
  end
  local saved, save_trouble = record_run(rec.records, job.m.path, job.name, kept_pass,
    message, ran_at_ns, recorded_key, rec.run_at_ns, elapsed)
  if not saved then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. save_trouble
  end
  -- Recorded in the run's transaction, like `runs`. A run that ends in an error or is cancelled keeps no failure row,
  -- just as it keeps no row in `runs`.
  if not passed then
    local failed, fail_trouble = test.record_failure(rec.records, job.m.path, job.name, message,
      ran_at_ns, recorded_key, rec.run_at_ns)
    if not failed then rec.errors[#rec.errors + 1] = id .. ": record: " .. fail_trouble end
  end
  test_key.keep(rec, job, judged, elapsed)
  job.passed = passed
  if not passed then
    message = message .. grant_note(rec, job, message)
    local scratch = job.scratch
    if scratch ~= nil then
      message = message .. "\n  its directory is kept: " .. scratch .. "/real"
    elseif job.own_scratch == true then
      message = message .. "\n  its directory was a worker tmpfs and was removed with the worker " ..
        "(" .. test_sandbox.switch .. "=0 keeps it on the host)"
    end
    local failure = id .. ": " .. message
    rec.failures[#rec.failures + 1] = failure
    rec.failed[failure] = id
    rec.reruns[id] = job.m.file .. ":" .. job.name
    local stdout = result and result.stdout
    if result ~= nil and stdout ~= nil and stdout ~= "" then
      local shown = without_cases(stdout)
      if shown ~= "" then rec.outputs[id] = placed_positions(rec, shown) end
    end
  end
  return elapsed
end

--- Removes the scratch directory of each job in `jobs` whose test finished and passed. A failing test's directory is
--- left to inspect, and a running test is not finished. If `ended` is true, removes every job's directory: each is a
--- worker that a cancelled run ended before collecting its result, so nothing reports pass or fail. A directory that
--- cannot be removed (for example, if a test left an entry that cannot be deleted) adds a run error naming the
--- directory. [`Fs.remove_tree`] stops at the first entry it cannot remove, so the rest of that directory stays too.
local function sweep(rec: Recording, jobs: {Job}, ended?: boolean)
  for _, job in ipairs(jobs) do
    local scratch = job.scratch
    if (ended == true or job.passed == true) and scratch ~= nil then
      local gone, trouble = Fs.remove_tree(scratch)
      if not gone then
        local said = tostring(trouble)
        rec.errors[#rec.errors + 1] = job.id .. ": could not remove its directory: " .. said
      end
      job.scratch = nil
    end
  end
end

--- Tests from one module to start together. When `fork` is true, one worker runs each test in a copy of itself if it
--- can ([`test_key.prepare`]); otherwise, a single test runs in its own worker.
local record Unit
  jobs: {Job}
  fork: boolean
end

--- The maximum number of bytes kept from one test's output (the newest bytes), matching what [`cosmic.child`] keeps
--- of a captured stream.
local output_limit <const> = 16 * 1024 * 1024

--- Runner state for a worker that runs its module's tests in copies of itself ([`worker.run`]'s `--fork`).
local record Batch
  --- The job the worker was prepared for (holding its handle), and its tests in the order the worker runs them.
  lead: Job
  jobs: {Job}
  --- How many of `jobs` have their result.
  mut settled: integer
  --- The test whose copy is currently running, or nil between tests.
  mut flying?: Job
  --- The reader for incoming records ([`worker.Relay`]), and the partial data of a record not yet complete.
  reader: integer
  mut buffer: string
  --- What the test whose copy is running has printed so far, and how many bytes that is.
  mut printed: mut {string}
  mut printed_size: integer
  --- The host scratch directory shared by the worker's tests in turn, or nil if the worker uses its sandbox's own
  --- scratch directory. It is removed with the worker unless the last test failed, in which case it is kept to
  --- inspect just as a dedicated worker would leave it.
  scratch?: string
  mut keep_scratch: boolean
  --- Whether the worker reported that it forks, whether it reported that it will run no more tests, and whether it
  --- stopped because no worker can fork for this module (in which case the remaining tests each get their own
  --- worker).
  mut forked: boolean
  mut retired: boolean
  mut unforkable: boolean
  --- The module's timeout, and when the worker itself is overdue: while it loads, and between two tests.
  timeout_ns: integer
  mut idle_deadline_ns: integer
end

--- State for one run of [`run_jobs`]: units waiting to start, running workers, and what the run records about its
--- forking workers.
local record JobRun
  rec: Recording
  guard?: Signal.Guard
  bail: boolean
  --- Time when the run stops starting jobs (`limits.deadline_ns`), or nil if there is no deadline.
  stop_at?: integer
  --- The maximum number of workers that run at once (`limits.jobs`, until a start is refused for memory in
  --- [`put_back`]), and how many starts were refused.
  mut most: integer
  mut starved: integer
  --- How many starts of a worker were tried.
  mut starts: integer
  --- What this process spends on each worker between the tests: no other worker starts or is collected meanwhile.
  own: test_report.Spent
  --- When [`serve`]'s last wait ended: the time a worker's deadline is judged at.
  mut served_ns: integer
  --- How long the runner was away between the end of the previous wait and the last wait ([`missed_ns`]).
  mut away_ns: integer
  --- How much of the time since the last wait was spent reading from forking workers (not counted as time away).
  mut reading_ns: integer
  --- The units still to start, in order, starting at `next_unit`, grouping a module's tests together when there are
  --- several.
  pending: mut {Unit}
  mut next_unit: integer
  --- Single-test workers and forking workers ([`Batch`]).
  mut running: mut {Job}
  mut batches: mut {Batch}
  --- The modules a worker said it cannot fork for, whose tests each get a worker for the rest of the run.
  unforkable_modules: mut {string:boolean}
  --- Summary of forking workers: how many tests ran in copies, how many workers ran them, how many retired, and why
  --- the first unforkable module could not be forked.
  mut copies: integer
  mut workers: integer
  mut retirements: integer
  mut refusals: integer
  mut first_refusal: string
  mut first_retirement: string
end

--- Returns the units `jobs` start as, in order. A module's tests are split across as many workers as can run at once,
--- so they run beside each other as they would with one worker per test. A module with no more tests than that gets
--- one worker per test. In a run with more modules than that, other modules' tests run beside them, so a worker is
--- given `shared_least` tests if its module has that many, because starting a worker costs the runner more than
--- running its tests.
local function units_of(jobs: {Job}, limits: State.Limits): mut {Unit}
  local pending: mut {Unit} = {}
  local together: mut {Job} = {}
  local shared_least <const> = 8
  local modules = 0
  for at, job in ipairs(jobs) do
    local following = jobs[at + 1]
    if following == nil or following.m.path ~= job.m.path then modules = modules + 1 end
  end
  local crowded = modules > limits.jobs
  for at, job in ipairs(jobs) do
    together[#together + 1] = job
    local following = jobs[at + 1]
    if following == nil or following.m.path ~= job.m.path then
      local each = (#together + limits.jobs - 1) // limits.jobs
      if crowded then each = math.max(each, math.min(#together, shared_least)) end
      local hand: mut {Job} = {}
      for _, dealt in ipairs(together) do
        hand[#hand + 1] = dealt
        if #hand == each then
          table.insert(pending, { jobs = hand, fork = #hand > 1 })
          hand = {}
        end
      end
      if #hand > 0 then table.insert(pending, { jobs = hand, fork = #hand > 1 }) end
      together = {}
    end
  end
  return pending
end

--- Keeps the profiles relayed by `job`'s worker in the run's profile directory ([`worker.keep_relayed`]) now that it
--- has ended with `result`. Records a run error saying what was lost if saving fails. Keeps none for a worker that
--- ended unwaited, with no result.
local function keep_profiles(run: JobRun, job: Job, result: Child.Result?)
  local fd, dir = job.profile_fd, run.rec.profile
  if fd == nil or dir == nil or result == nil then return end
  local relayed = result.captured[fd]
  if relayed == nil or relayed == "" then return end
  local trouble = worker.keep_relayed(relayed, dir)
  if trouble ~= "" then
    run.rec.errors[#run.rec.errors + 1] = job.m.path .. ": could not keep all worker profiles: " .. trouble
  end
end

--- Records `job`'s verdict and adds the time that recording took to the run's.
local function collect(run: JobRun, job: Job, result: Child.Result?, trouble: string)
  keep_profiles(run, job, result)
  local own = run.own
  local recording = Clock.monotonic_ns()
  own.tests_ns = own.tests_ns + finish(run.rec, job, result, trouble)
  own.ran = own.ran + 1
  own.recording_ns = own.recording_ns + (Clock.monotonic_ns() - recording)
end

--- Drops `job.handle` and `job.plan` once `job`'s worker is over, to free their memory: the job stays until the run
--- ends, and the handle holds all output the worker wrote, including the profile of every test in a forking worker.
--- A job that starts again is planned again.
local function let_go(job: Job)
  job.handle, job.plan = nil, nil
end

--- Puts `left` back at the head of the pending units: together again if `fork` is true, or one worker per job
--- otherwise.
local function requeue(run: JobRun, left: {Job}, fork: boolean)
  if #left == 0 then return end
  if fork and #left > 1 then
    table.insert(run.pending, run.next_unit, { jobs = left, fork = true })
    return
  end
  for at = #left, 1, -1 do
    table.insert(run.pending, run.next_unit, { jobs = { assert(left[at]) }, fork = false })
  end
end

--- Returns the tests of `batch` that have no result yet.
local function unfinished(batch: Batch): {Job}
  local left: mut {Job} = {}
  for at = batch.settled + 1, #batch.jobs do
    left[#left + 1] = assert(batch.jobs[at])
  end
  return left
end

--- Returns true if the run stops starting jobs, either because a bailing run has seen a failure or because the clock
--- passed the run's deadline. Records what stopped it first in `rec.stopped_by`.
local function bailing(run: JobRun): boolean
  local rec = run.rec
  -- Once stopped, the run stays stopped for what stopped it first.
  if rec.stopped_by ~= nil then return true end
  -- A failure recorded before any job starts (such as an unmet requirement) stops a bailing run, just as a job
  -- failure does.
  if run.bail and #rec.failures > 0 then
    rec.stopped_by = "the first failure"
    return true
  end
  local stop_at = run.stop_at
  if stop_at ~= nil and Clock.monotonic_ns() >= stop_at then
    rec.stopped_by = "the deadline"
    return true
  end
  return false
end

--- Returns an error message explaining that `id`'s worker could not start (`why`) even with no other worker running.
--- A process that holds as many mappings as Linux allows is refused another regardless of free memory, so the message
--- includes how many mappings the runner holds.
local function starved_alone(id: string, why: string): string
  local said = id .. ": its worker could not start, with no other running: " .. why
  local maps, most = Fs.read("/proc/self/maps"), Fs.read("/proc/sys/vm/max_map_count")
  if maps == nil or most == nil then return said end
  local _, held = maps:gsub("\n", "")
  return said .. " (the runner holds " .. plural.count(held, "mapping") .. " of the " .. most:gsub("%s+$", "") ..
    " that vm.max_map_count allows)"
end

--- Returns true if `refused` is an ENOMEM failure (a worker start refused for memory, which says nothing about
--- `job`'s test). When true, puts `unit` back to start next and caps the worker count at the number currently
--- running, because those workers free memory when they end. If no worker is running, nothing will free memory, so
--- the run records an error and stops.
local function put_back(run: JobRun, unit: Unit, job: Job, refused: Failure): boolean
  if refused.errno ~= sys.ENOMEM then return false end
  local rec, most = run.rec, #run.running + #run.batches
  sweep(rec, { job }, true)
  table.insert(run.pending, run.next_unit, unit)
  run.starved = run.starved + 1
  run.most = most
  if most == 0 then
    local said = starved_alone(job.id, refused.message)
    rec.errors[#rec.errors + 1] = said
    rec.stopped_by = "a worker's start was refused for memory"
  end
  return true
end

--- Starts the worker `command` names. COSMIC_TEST_REFUSED_STARTS ("2-3") has the run's second and third starts
--- refused for memory instead, for the runner's own tests.
local function start_worker(run: JobRun, command: worker.Command): (Child.Handle) | (nil, Failure)
  run.starts = run.starts + 1
  local first, last = (Env.read("COSMIC_TEST_REFUSED_STARTS") or ""):match("^(%d+)%-(%d+)$")
  if first ~= nil and last ~= nil and run.starts >= assert(math.tointeger(tonumber(first))) and
      run.starts <= assert(math.tointeger(tonumber(last))) then
    return nil, Failure.of_errno(sys.ENOMEM, "Out of memory")
  end
  return Child.start(command.argv, command.options)
end

--- Starts the worker for `job` with what [`test_key.prepare`] builds. Returns false if the worker could not start;
--- that failure is recorded for the test unless [`put_back`] puts `unit` back in the queue.
local function launch(run: JobRun, unit: Unit, job: Job): boolean
  local rec = run.rec
  -- Set before anything can fail, because `finish` measures elapsed time from it.
  job.started_ns = Clock.monotonic_ns()
  local prepared = test_key.prepare(rec, job)
  local command = prepared.command
  if command == nil then
    local _ = finish(rec, job, nil, prepared.trouble, prepared.refused, prepared.unavailable)
    return false
  end
  local handle, start_trouble = start_worker(run, command)
  if handle == nil then
    if not put_back(run, unit, job, start_trouble) then
      local _ = finish(rec, job, nil, tostring(start_trouble))
    end
    return false
  end
  job.handle = handle
  job.profile_fd = command.profile_fd
  return true
end

--- Starts `unit`: its worker joins `running` or `batches`, or its failure to start is recorded.
local function start_unit(run: JobRun, unit: Unit)
  local rec = run.rec
  local lead = assert(unit.jobs[1], "a unit holds a job")
  if not unit.fork or #unit.jobs < 2 or run.unforkable_modules[lead.m.path] == true then
    requeue(run, unit.jobs, false)
    local alone = assert(run.pending[run.next_unit])
    local job = assert(alone.jobs[1], "a unit holds a job")
    run.next_unit = run.next_unit + 1
    if launch(run, alone, job) then run.running[#run.running + 1] = job end
    return
  end
  local names: mut {string} = {}
  for _, job in ipairs(unit.jobs) do
    names[#names + 1] = job.name
  end
  lead.started_ns = Clock.monotonic_ns()
  local prepared = test_key.prepare(rec, lead, names)
  local command, relay = prepared.command, prepared.relay
  local others: mut {Job} = {}
  for at = 2, #unit.jobs do
    others[#others + 1] = assert(unit.jobs[at])
  end
  if command == nil then
    local _ = finish(rec, lead, nil, prepared.trouble, prepared.refused, prepared.unavailable)
    requeue(run, others, false)
    return
  end
  local handle, start_trouble = start_worker(run, command)
  if relay ~= nil then local _, _ = sys.close(relay.writer) end
  if handle == nil then
    if relay ~= nil then local _, _ = sys.close(relay.reader) end
    if put_back(run, unit, lead, start_trouble) then return end
    local _ = finish(rec, lead, nil, tostring(start_trouble))
    requeue(run, others, false)
    return
  end
  lead.handle = handle
  lead.profile_fd = command.profile_fd
  if relay == nil then
    -- This module's tests cannot share a worker: this worker runs only `lead`.
    run.running[#run.running + 1] = lead
    requeue(run, others, false)
    return
  end
  local started, deadline = assert(lead.started_ns), assert(lead.deadline_ns)
  for _, job in ipairs(others) do
    job.own_scratch, job.plan = lead.own_scratch, lead.plan
  end
  -- The batch's scratch directory belongs to each test in turn, not to `lead`.
  local scratch = lead.scratch
  lead.scratch = nil
  run.workers = run.workers + 1
  run.batches[#run.batches + 1] = { lead = lead, jobs = unit.jobs, settled = 0, reader = relay.reader, buffer = "",
    printed = {}, printed_size = 0, scratch = scratch, keep_scratch = false,
    forked = false, retired = false, unforkable = false, timeout_ns = deadline - started,
    idle_deadline_ns = deadline }
end

--- Returns everything printed by the running test copy and clears the buffer for the next test. If the output exceeds
--- `output_limit`, returns only the newest `output_limit` bytes.
local function printed_by(batch: Batch): string
  local whole = table.concat(batch.printed)
  batch.printed, batch.printed_size = {}, 0
  if #whole > output_limit then return whole:sub(-output_limit) end
  return whole
end

--- Ends `batch` after its worker has exited or been stopped. Any running test copy fails with `ended` and `trouble`,
--- and the remaining tests are requeued with `fork`.
local function over(run: JobRun, batch: Batch, ended: Child.Result?, trouble: string, fork: boolean)
  keep_profiles(run, batch.lead, ended)
  local _, _ = sys.close(batch.reader)
  local flying = batch.flying
  if flying ~= nil then
    batch.flying = nil
    batch.settled = batch.settled + 1
    collect(run, flying, worker.unreported_result(ended, printed_by(batch)), trouble)
    batch.keep_scratch = flying.passed ~= true
  end
  for _, job in ipairs(batch.jobs) do
    let_go(job)
  end
  local scratch = batch.scratch
  if scratch ~= nil and not batch.keep_scratch then
    local gone, gone_trouble = Fs.remove_tree(scratch)
    if not gone then
      local said = tostring(gone_trouble)
      run.rec.errors[#run.rec.errors + 1] = batch.lead.id .. ": could not remove its worker's directory: " .. said
    end
  end
  if bailing(run) then return end
  -- If a worker exited without settling any test, run each remaining test in its own worker instead of starting
  -- another forking worker that could fail the same way forever.
  requeue(run, unfinished(batch), fork and batch.settled > 0)
end

--- Returns how much extra time to give a test or worker started at `started_ns` when the runner was away for
--- `away_ns` up to `now` (starting, keying, recording, ending workers, or not scheduled). While the runner is away,
--- nothing reads from the worker, so a worker writing a report or test output blocks once its pipe or socket fills. A
--- hung test gets this extension too, because the runner cannot tell it apart; it times out that much later. Time
--- spent reading from forking workers does not count as away time, or tests that print continuously would delay each
--- other's timeouts.
local function missed_ns(away_ns: integer, started_ns: integer, now: integer): integer
  return math.max(0, math.min(away_ns, now - started_ns))
end

--- Moves the deadline of each worker of `run` by what [`missed_ns`] gives it.
local function spare(run: JobRun, away_ns: integer, now: integer)
  for _, job in ipairs(run.running) do
    job.deadline_ns = assert(job.deadline_ns) + missed_ns(away_ns, assert(job.started_ns), now)
  end
  for _, batch in ipairs(run.batches) do
    local flying = batch.flying
    if flying ~= nil then
      flying.deadline_ns = assert(flying.deadline_ns) + missed_ns(away_ns, assert(flying.started_ns), now)
    else
      batch.idle_deadline_ns = batch.idle_deadline_ns +
        missed_ns(away_ns, batch.idle_deadline_ns - batch.timeout_ns, now)
    end
  end
end

--- Returns the deadline for `batch`: the running test's deadline, or the batch's idle deadline if no test is running.
local function deadline_of(batch: Batch): integer
  local flying = batch.flying
  return if flying ~= nil then assert(flying.deadline_ns) else batch.idle_deadline_ns end
end

--- Reads what `batch`'s worker has written if `ready` is true (its reader polled readable, hung up, or failed) and
--- acts on each complete record. Returns false once the batch is over.
local function follow(run: JobRun, batch: Batch, ready: boolean): boolean
  local handle = assert(batch.lead.handle)
  local reading, read_cpu_ns, recorded_ns = Clock.monotonic_ns(), Clock.cpu_ns(), run.own.recording_ns
  -- A worker that relays profiles writes them to a stream captured by its handle, and nothing else reads that stream
  -- while the worker runs. Drain it now, or a worker that fills the pipe blocks ([`worker.keep_relayed`]).
  if batch.lead.profile_fd ~= nil then local _, _ = handle:try_wait() end
  local chunks: mut {string} = { batch.buffer }
  local ended = false
  -- Skip reading a worker that wrote nothing: a 1 MiB read calls fstat to size its buffer on every tick for every
  -- batch, which otherwise takes most of the time spent following them. A batch at its deadline is still read so a
  -- record written after the poll is not lost to the timeout.
  if not ready and run.served_ns >= deadline_of(batch) then ready = true end
  while ready do
    local data, _ = sys.read(batch.reader, 1 << 20)
    if data == nil then break end
    if data == "" then
      ended = true
      break
    end
    chunks[#chunks + 1] = data
  end
  local buffer = table.concat(chunks)
  local at = 1
  local broken = ""
  while broken == "" do
    local found = worker.record_at(buffer, at)
    if found == nil then break end
    at = found.after
    local flying = batch.flying
    if found.kind == "forks" then
      batch.forked = true
    elseif found.kind == "unforkable" then
      batch.retired, batch.unforkable = true, true
      run.unforkable_modules[batch.lead.m.path] = true
      run.workers, run.refusals = run.workers - 1, run.refusals + 1
      if run.first_refusal == "" then
        run.first_refusal = batch.lead.m.path .. ": " .. (found.why or "")
      end
    elseif found.kind == "retire" then
      batch.retired = true
      run.retirements = run.retirements + 1
      if run.first_retirement == "" then
        run.first_retirement = batch.lead.m.path .. ": " .. (found.why or "")
      end
    elseif found.kind == "test" and flying == nil then
      local job = batch.jobs[batch.settled + 1]
      local started = found.started_ns
      if job == nil or job.name ~= found.name or started == nil then
        broken = "its worker started a test out of turn"
      else
        job.started_ns, job.deadline_ns = started, started + batch.timeout_ns + missed_ns(run.away_ns, started, run.served_ns)
        job.scratch = batch.scratch
        batch.flying = job
      end
    elseif found.kind == "output" and flying ~= nil then
      local data = found.output or ""
      batch.printed[#batch.printed + 1] = data
      batch.printed_size = batch.printed_size + #data
      if batch.printed_size > 2 * output_limit then
        local newest = table.concat(batch.printed):sub(-output_limit)
        batch.printed, batch.printed_size = { newest }, #newest
      end
    elseif found.kind == "result" and flying ~= nil then
      batch.flying = nil
      batch.settled = batch.settled + 1
      batch.idle_deadline_ns = Clock.monotonic_ns() + batch.timeout_ns
      run.copies = run.copies + 1
      collect(run, flying, worker.forked_result(found, printed_by(batch)), "")
      -- A failing test is the last its worker runs, and its scratch directory is kept; a passing test leaves the
      -- directory for the next test. A worker using a host scratch directory waits for this signal before emptying
      -- the directory, because a test that passed in the worker can still fail here (such as one that made no call to
      -- `assert` in a held run).
      batch.keep_scratch = flying.passed ~= true
      if flying.passed == true then flying.scratch = nil end
      if batch.scratch ~= nil then
        local _, _ = sys.write(batch.reader, if flying.passed == true then worker.go_on else worker.stop end)
      end
      if bailing(run) then
        local _, _ = handle:close()
        over(run, batch, nil, "", false)
        return false
      end
    else
      broken = "its worker wrote an unexpected message: " .. (found.why or found.kind)
    end
  end
  batch.buffer = buffer:sub(at)
  -- Cap `reading_ns` at the CPU time spent since this read began: a runner stopped or not scheduled while reading
  -- counts as away.
  run.reading_ns = run.reading_ns + math.min(Clock.cpu_ns() - read_cpu_ns,
    Clock.monotonic_ns() - reading - (run.own.recording_ns - recorded_ns))
  if broken ~= "" then
    local _, _ = handle:close()
    over(run, batch, nil, broken, false)
    return false
  end
  if ended then
    local result, trouble = handle:wait()
    -- A worker that reported retiring is followed by another forking worker; one that exited without saying so is
    -- followed by a separate worker for each remaining test.
    over(run, batch, result, words(trouble), batch.retired and not batch.unforkable)
    return false
  end
  local flying = batch.flying
  if run.served_ns >= deadline_of(batch) then
    -- Past its deadline: read what the worker is waiting on first, then `wait(0)` ends the worker and its namespace.
    if flying ~= nil then flying.waited = worker.waited(handle.pid) end
    local result, stop_trouble = handle:wait(0)
    if result == nil then local _, _ = handle:close() end
    local guard = run.guard
    if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
      -- The signal ended the worker first: it belongs to the cancelled run, so leave it unreported.
      return true
    end
    -- If the worker hung with no test copy running, record a run error and run each remaining test in its own worker.
    if flying == nil then
      run.rec.errors[#run.rec.errors + 1] = batch.lead.m.path .. ": its worker exceeded the module timeout with no " ..
        "test running, " .. (if batch.forked then "between two tests" else "loading the module" end) ..
        ", and was stopped; each remaining test runs in its own worker"
    end
    over(run, batch, result, words(stop_trouble), flying ~= nil and batch.forked)
    return false
  end
  return true
end

--- Waits for a running worker to exit, a forking worker to write, or the earliest deadline to arrive. The wait is at
--- most 100 ms, or 1 ms while a single-test worker is also running (because a forking worker's write does not wake
--- that wait). Then collects each worker that exited or passed its deadline, and follows each forking worker. Shifts
--- all deadlines by the time the runner was away ([`spare`]).
local function serve(run: JobRun)
  local rec, guard = run.rec, run.guard
  local waiting = Clock.monotonic_ns()
  local away_ns = math.max(0, waiting - run.served_ns - run.reading_ns)
  run.reading_ns = 0
  spare(run, away_ns, waiting)
  local earliest = math.maxinteger
  local handles: mut {Child.Handle} = {}
  for i, job in ipairs(run.running) do
    handles[i] = assert(job.handle)
    local deadline = assert(job.deadline_ns)
    if deadline < earliest then earliest = deadline end
  end
  local readers: mut {integer} = {}
  local wanted: mut {integer} = {}
  -- A forking worker's profile relay is drained only inside `follow`, and writes to that relay do not wake the wait.
  -- Cap the wait at 5 ms so test copies do not block on a full pipe.
  local most_ns = Clock.ms(100)
  for i, batch in ipairs(run.batches) do
    readers[i], wanted[i] = batch.reader, sys.POLLIN
    local deadline = deadline_of(batch)
    if deadline < earliest then earliest = deadline end
    if batch.lead.profile_fd ~= nil then most_ns = Clock.ms(5) end
  end
  -- `wait_any` alone serves a single-test worker's exit and captured streams, and a zero-length wait does not serve
  -- them. Because records from forking workers do not wake `wait_any`, it waits at most a millisecond when both run,
  -- and their records are read after each wait.
  if #handles > 0 and #readers > 0 then most_ns = Clock.ms(1) end
  local left_ns = math.max(0, math.min(most_ns, earliest - waiting))
  local done: Child.Handle? = nil
  -- Wait error message (excluding timeouts), or "" if the wait succeeded or timed out.
  local trouble = ""
  -- Poll events for each reader in `run.batches` order, or nil if no readers were polled.
  local polled: {integer}? = nil
  if #handles > 0 then
    local first, why = Child.wait_any(handles, left_ns)
    done = first
    if why ~= nil and why.kind ~= "timeout" then trouble = why.message end
  else
    -- A forking worker's record wakes the wait.
    local revents, _ = sys.poll(readers, wanted, (left_ns + 999999) // 1000000)
    polled = revents
  end
  local served = Clock.monotonic_ns()
  -- If the wait took much longer than requested, the runner was not scheduled. Ignore small overruns: every wait has
  -- them, and shifting deadlines for them would keep pushing the earliest deadline out of reach.
  local late_ns = served - waiting - left_ns
  if late_ns > Clock.ms(100) then
    spare(run, late_ns, served)
    away_ns = away_ns + late_ns
  end
  run.away_ns, run.served_ns = away_ns, served
  if #readers > 0 and polled == nil then
    -- Check which readers are ready after the wait; if the poll fails, read all of them.
    local revents, _ = sys.poll(readers, wanted, 0)
    polled = revents
  end
  local still: mut {Job} = {}
  for _, job in ipairs(run.running) do
    local job_handle = job.handle
    local handle = assert(job_handle)
    if job_handle == done then
      -- Already settled, so this returns at once with the Result or the settle error.
      -- What the settle left is in the Result's `remains`.
      local result, why = handle:wait()
      collect(run, job, result, words(why))
      let_go(job)
    elseif trouble ~= "" then
      -- Supervision itself failed; end this worker and say why.
      local _, _ = handle:close()
      collect(run, job, nil, trouble)
      let_go(job)
    elseif run.served_ns >= assert(job.deadline_ns) then
      -- Past its deadline: read what the worker is waiting on first, then `wait(0)` ends it (or reports if the
      -- guard's signal arrived first). `close` ensures it is gone.
      job.waited = worker.waited(handle.pid)
      local result, stop_trouble = handle:wait(0)
      if result == nil then local _, _ = handle:close() end
      if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
        -- The signal ended the worker before its timeout could: it belongs to the cancelled run, so leave it
        -- unreported.
        still[#still + 1] = job
      else
        collect(run, job, result, words(stop_trouble))
        let_go(job)
      end
    else
      still[#still + 1] = job
    end
  end
  if #still < #run.running then
    -- An unsandboxed worker that has exited may leave processes outside the process group ended with it. This runner
    -- adopts those processes and ends them before the next test starts and, on Linux, before removing directories
    -- they could still write into. A worker still running may also have orphans adopted by this runner when their
    -- parent exited, and its test may still be waiting on them. Orphans in the worker's own process group are spared
    -- until the worker exits and ends that group. An orphan in a group the worker itself started is adopted by the
    -- worker, because starting a group made the worker a subreaper ([`Child.start`]). A sandboxed worker leaves no
    -- strays: it runs as pid 2 in its own pid namespace, whose init exits with it and ends everything in the
    -- namespace before `wait` returns. In a sandboxed run this runner adopts nothing, because it starts no sandboxed
    -- worker with a process group.
    --
    -- Two limits remain. First, a stray this runner cannot end (any stray on macOS, where none is adopted, or a Linux
    -- process that outlives SIGKILL by a second) can write into a directory while it is being removed; a failed
    -- removal is recorded as a run error naming the directory (`sweep`). Second, an orphan of a running worker that
    -- this runner adopted in a group or session started by a descendant of the worker is ended with the strays.
    if not rec.sandbox then
      local groups: mut {integer} = {}
      for _, job in ipairs(still) do
        groups[#groups + 1] = assert(job.handle).pid
      end
      Child.end_strays(groups)
    end
    sweep(rec, run.running)
  end
  run.running = still
  local following: mut {Batch} = {}
  for i, batch in ipairs(run.batches) do
    if follow(run, batch, polled == nil or polled[i] ~= 0) then
      following[#following + 1] = batch
    end
  end
  run.batches = following
end

--- Ends any workers still running when the run stops (only a cancelled run has any) without reporting on them, and
--- removes what they leave behind.
local function end_left(run: JobRun)
  local rec, running = run.rec, run.running
  for _, batch in ipairs(run.batches) do
    local _, _ = sys.close(batch.reader)
    -- Return the batch's scratch directory to `batch.lead` so the sweep below removes it, unless a failing test kept
    -- it.
    if not batch.keep_scratch then batch.lead.scratch = batch.scratch end
    running[#running + 1] = batch.lead
  end
  for _, job in ipairs(running) do
    local handle = assert(job.handle)
    local closed, trouble = handle:close()
    -- Only a successful close settles the child: waiting after a failed close could block forever, because a worker
    -- has no deadline.
    local remains: string? = nil
    if closed then
      local settled, _ = handle:wait()
      if settled ~= nil then remains = settled.remains end
    end
    local scratch = job.scratch
    if (not closed or remains ~= nil) and scratch ~= nil then
      -- A member of its group may still be writing into it.
      local said = remains or tostring(trouble)
      rec.errors[#rec.errors + 1] = job.id .. ": its directory is kept: " .. scratch .. ": " .. said
      job.scratch = nil
    end
  end
  if not rec.sandbox then Child.end_strays() end
  -- Only a cancelled run ends here with workers running, none of them
  -- collected, so nothing reports on what is in their directories. A
  -- stray can race this removal as it can the one above.
  sweep(rec, running, true)
end

--- Says how many tests of the program stood, or would have, on the modules they read ([`test_key.observed_summary`]).
local function say_observed(rec: Recording)
  local observed = test_key.observed_summary(rec)
  if observed ~= nil then local _, _ = logger.summary("test", observed) end
end

--- Runs every job, `limits.jobs` at a time (fewer once a start is refused for memory: [`put_back`]), each to its
--- verdict or its deadline. If `guard` catches SIGHUP, SIGINT, or SIGTERM, every running worker is stopped and the
--- signal number is returned so the caller terminates with it when the guard closes. Without a guard, signals keep
--- their default behavior and the function returns 0.
---
--- Consecutive tests from the same module start in one worker that runs each test in a forked copy when it can
--- ([`Batch`]). That runs one worker (and one test of that module) at a time, counting as one slot of `limits.jobs`.
--- A worker that retires (because a test failed or left state behind) is replaced by another forking worker for the
--- remaining tests. A worker that cannot fork for its module, or exits without reporting why, is followed by a
--- separate worker for each remaining test. If a worker exits while a test copy is running, that test fails just as
--- if its worker exited before reporting.
---
--- With `bail`, any failure in `rec.failures` (including one recorded before the run) stops new jobs from starting.
--- Passing `limits.deadline_ns` does the same. Jobs already running finish with their own verdicts. Jobs that never
--- start are counted in `rec.not_run` and have no recorded result. A forking worker is stopped once its currently
--- running test finishes.
local function run_jobs(rec: Recording, jobs: {Job}, limits: State.Limits,
                        guard: Signal.Guard?, bail?: boolean, spent?: test_report.Spent): integer
  if #jobs == 0 then return 0 end
  local program, program_trouble = worker.program()
  if program == nil then
    rec.errors[#rec.errors + 1] = "the test runner cannot find itself: " .. program_trouble
    return 0
  end
  local ran_before = rec.tally.ran
  local run: JobRun = {
    rec = rec, guard = guard, bail = bail == true, own = spent or test_report.unspent(),
    served_ns = Clock.monotonic_ns(), away_ns = 0, reading_ns = 0,
    pending = units_of(jobs, limits), next_unit = 1, running = {}, batches = {}, unforkable_modules = {}, copies = 0,
    workers = 0, retirements = 0, refusals = 0, first_refusal = "", first_retirement = "", stop_at = limits.deadline_ns,
    most = limits.jobs, starved = 0, starts = 0,
  }
  local cancelled = 0
  local phase = progress.phase("test", "running", "test")
  while run.next_unit <= #run.pending or #run.running + #run.batches > 0 do
    while #run.running + #run.batches < run.most and run.next_unit <= #run.pending and not bailing(run) do
      -- The loop's own test holds `next_unit <= #pending`.
      local unit = assert(run.pending[run.next_unit], "next_unit is within pending")
      run.next_unit = run.next_unit + 1
      local starting = Clock.monotonic_ns()
      start_unit(run, unit)
      run.own.starting_ns = run.own.starting_ns + (Clock.monotonic_ns() - starting)
    end
    if #run.running + #run.batches == 0 then
      if bailing(run) then break end
      continue
    end
    if guard ~= nil then
      cancelled = guard:cancelled()
      if cancelled ~= 0 then break end
    end
    serve(run)
    phase.tick(rec.tally.ran - ran_before, #jobs, function(): string
      local busy: mut {Job} = {}
      for _, job in ipairs(run.running) do
        busy[#busy + 1] = job
      end
      for _, batch in ipairs(run.batches) do
        local flying = batch.flying
        if flying ~= nil then busy[#busy + 1] = flying end
      end
      return running_detail(rec, busy)
    end)
  end
  -- No test is left to collect. The workers still running are ended below and are not reported on.
  test_key.keep_waiting(rec)
  if cancelled == 0 and rec.tally.ran - ran_before < #jobs then
    rec.not_run = #jobs - (rec.tally.ran - ran_before)
  end
  if run.most > 0 and run.starved > 0 then
    local _, _ = logger.summary("test", "memory: " .. plural.count(run.starved, "worker's start", "workers' starts") ..
        " refused for memory and requeued; at most " .. tostring(run.most) .. " ran at once afterward")
  end
  if run.workers + run.refusals > 0 then
    local said = "forks: " .. plural.count(run.copies, "test") .. " ran in copies of " ..
      plural.count(run.workers, "worker") .. ", " .. tostring(run.retirements) .. " of which retired early" ..
      (if run.first_retirement ~= "" then " (the first, " .. run.first_retirement .. ")" else "" end)
    if run.refusals > 0 then
      said = said .. "; " .. plural.count(run.refusals, "module") .. " ran a worker for each test, since none could " ..
        "fork (" .. run.first_refusal .. ")"
    end
    local _, _ = logger.summary("test", said)
  end
  say_observed(rec)
  end_left(run)
  if guard == nil then return 0 end
  return guard:cancelled()
end

--- Returns whether this host can run a worker sandboxed ([`test_sandbox_probe.available`]). If it cannot, the result
--- includes why not and whether that is a defect rather than a limit of the host.
local function sandbox_here(): test_sandbox_probe.Answer
  local start, start_trouble = worker.program()
  if start == nil then
    return { ok = false, why = "the test runner cannot find itself: " .. start_trouble, broken = true }
  end
  local directory, trouble = test_sandbox_probe.directory()
  if directory == nil then
    return { ok = false, why = "could not create a probe directory: " .. trouble, broken = true }
  end
  local env: mut {string:string} = {}
  for name, value in pairs(test_key.worker_view()) do
    env[name] = value
  end
  for name, value in pairs(start.env) do
    env[name] = value
  end
  env["TMPDIR"] = test_sandbox.scratch
  local answer = test_sandbox_probe.available(start.argv, env, start.fds, directory)
  local _, _ = Fs.remove_tree(directory)
  return answer
end

--- A report that sorts its list receives a copy, never the mutable state that judges a run.
local function say_skips(rec: Recording)
  for _, line in ipairs(test_report.skips(rec.skips)) do
    log:say(line)
  end
  local unchecked: mut {string} = {}
  for i, id in ipairs(rec.unchecked) do
    unchecked[i] = id
  end
  for _, line in ipairs(test_report.unchecked(unchecked)) do
    log:say(line)
  end
  for _, line in ipairs(test_report.deliberate(rec.deliberate)) do
    log:say(line)
  end
  local stopped: mut {string} = {}
  for i, entry in ipairs(rec.stopped) do
    stopped[i] = entry
  end
  for _, line in ipairs(test_report.stopped(stopped)) do
    log:say(line)
  end
  for _, line in ipairs(test_report.nas(rec.nas)) do
    log:say(line)
  end
end

--- Logs each failure in `failures`. If `path` is given, formats them with [`Findings.text`], writing all of them to
--- `path` if they are too long.
local function say_failures(rec: Recording, failures: {string}, path?: string)
  local snapshots: mut {test_report.Failure} = {}
  for _, failure in ipairs(failures) do
    local id = rec.failed[failure]
    snapshots[#snapshots + 1] = {
      -- A compile's refusal quotes the source it refused, and a test's failure may quote any text. What a test
      -- printed is shown as it printed it.
      message = TerminalText.lines(failure),
      rerun = if id ~= nil then rec.reruns[id] else nil end,
      printed = if id ~= nil then rec.outputs[id] else nil end,
    }
  end
  if #snapshots == 0 then return end
  local told = table.concat(test_report.failures(snapshots, rec.rerun_prefix), "\n")
  log:say(if path == nil then told else Findings.text(told, path) end)
end

--- Logs what passing tests printed, each beneath its id, and notes that a test that stood printed nothing: it was not
--- run.
local function say_shown(rec: Recording, tally: State.Tally)
  if not rec.show_output then
    local unshown = test_report.unshown_note(rec.printed)
    if unshown ~= nil then log:say(unshown) end
    return
  end
  local shown: mut {test_report.Shown} = {}
  for id, printed in pairs(rec.shown) do
    shown[#shown + 1] = { id = id, printed = printed }
  end
  for _, line in ipairs(test_report.shown(shown)) do
    log:say(line)
  end
  local note = test_report.shown_note(tally.cached)
  if note ~= nil then log:say(note) end
end

--- What one run of the verb carries from phase to phase: each of
--- [`run`]'s phases fills the fields it owns, and reads only fields the
--- driver or an earlier phase has set.
local record Run
  run_at_ns: integer
  --- Where the run's time went, shown in its `time` line ([`test_report.time`]).
  spent: test_report.Spent
  --- The command line, which a stale tool re-enters after rebuilding itself.
  argv: {string}

  -- What the verb was told ([`test.Options`]).
  mut root?: string
  mut limits?: State.Limits
  mut shard?: TestSelection.Shard
  mut sandbox_mode?: string
  mut selectors?: {string}
  --- The selectors whose files' refusals fail the run: `selectors`, or none (meaning every refusal) if any selector
  --- is a test's name, because a file that did not compile may hold a test of that name ([`select_tests`]).
  mut judged_by?: {string}
  --- The compile's refusals this run fails for ([`importer.Result`]'s `refused`): those of the files
  --- `judged_by` chooses.
  mut refusals?: {string}
  --- How `refusals` are shown ([`internal.build.test_selection`]'s `cascade`).
  mut cascade?: Refusals.Cascade
  mut forced?: boolean
  mut consult?: boolean
  mut census?: boolean
  --- Whether the run compiles the tree with run-time checks and reports
  --- what they find (`--check-types`).
  mut checks?: boolean
  --- Whether the run starts no job after the first failure (`--bail`).
  mut bail?: boolean
  --- The coverage floors given to the run (`--min`, `--min-file`), or nil if neither was given.
  mut floors?: test_report.Floors
  --- What fell short of them, once the run's coverage is known ([`settle`]).
  mut shortfall?: test_report.Shortfall
  --- Whether the run shows what each passing test printed beneath it (`--show-output`).
  mut show_output?: boolean
  --- The absolute directory each worker writes its profile into (`--profile`, or the run's own `COSMIC_PROFILE`), or
  --- nil if none is set.
  mut profile?: string
  --- What `--bench` asks for, or nil if the run times nothing. Each bench's batches take at least `target_ns`,
  --- `rounds` of them are timed, and `json` prints a JSON object per bench in place of the table.
  mut bench?: test.BenchAsk
  --- Whether `--fuzz-deep` asks for a deep fuzz run, of only the fuzz properties it selects.
  mut fuzz_deep?: boolean
  --- The case `FUZZ_CASE` names, which some property must check, or nil if `FUZZ_CASE` is unset.
  mut fuzz_case?: string
  --- Whether the run prints the tests it chooses and runs none (`--list`).
  mut list?: boolean
  --- The held output lines of a quiet run (`--quiet`), or nil if the run is not quiet.
  mut held_lines?: logger.Held

  -- The checkout ([`hold_checkout`]).
  mut started?: integer
  mut own_tree?: boolean
  mut handle?: work.Handle
  mut staged?: work.Staged

  -- The binary's identities ([`read_identities`]).
  mut tool?: string
  mut compiled_by?: string
  mut identity?: string
  mut runtime?: string
  mut harness?: test_key.Harness
  mut database?: string

  -- The sandbox ([`choose_sandbox`]).
  --- The result of probing whether a worker can be sandboxed, or nil if the run was told not to probe
  --- ([`require_of_host`] probes later if a module needs it).
  mut sandbox_answer?: test_sandbox_probe.Answer
  --- The requirements this run's leg promises (COSMIC_TEST_PROMISES) and the leg's name (COSMIC_TEST_LEG, or "" if
  --- none is given). The run fails a module for lacking one ([`require_of_host`]). None if the run is neither held
  --- nor a leg's.
  mut promises?: {string}
  mut leg?: string
  --- Whether the run is held to the sandbox (COSMIC_TEST_SANDBOX=1
  --- or COSMIC_CI_REQUIRE_SANDBOX=1): it fails a test
  --- that made no call to `assert`.
  mut held?: boolean
  mut sandboxed?: boolean
  mut sandbox_summary?: string
  mut shares?: boolean
  mut keying?: string

  -- The built tree ([`build_tree`]).
  mut result?: importer.Result

  -- The tests chosen ([`select_tests`]).
  mut selected_modules?: {Module}
  mut selected_tests?: {string:{string}}
  mut whole?: boolean
  -- Where a share of the whole suite writes the C functions its tests
  -- did not enter (COSMIC_TEST_UNENTERED), for a join of every share.
  mut unentered_out?: string
  mut share_summary?: string

  -- The records the run reads and writes ([`open_records`]).
  mut records_path?: string
  mut records?: Sqlite.Handle
  mut previous?: {string:boolean}
  mut verdicts?: {string:State.Verdict}
  mut epoch?: string
  mut credited?: TestHits.Credited

  -- What the run tallies and reports ([`make_recording`]).
  mut tally?: State.Tally
  mut failures?: mut {string}
  mut errors?: mut {string}
  mut hits?: Coverage.Tally
  mut by_test?: {string:{string}}
  mut native_lines?: Coverage.Hits
  mut rec?: Recording

  -- The tests that run ([`look_up_verdicts`]).
  mut jobs?: {Job}

  -- What the run says last ([`settle`]).
  mut total?: integer
  --- The C functions' prerequisites this host lacks, probed before any
  --- worker starts. Unknown results and missing promises retain coverage.
  mut c_unavailable?: {string: string}
  --- The text of the core's C as the run started ([`c_functions.texts`]), nil in a tree that is not held to it.
  mut c_texts?: {string: string}
  mut function_lines?: {string}
  mut cov_line?: string
end

--- Removes the build directories no run has used for thirty days, or
--- whose checkout is gone ([`internal.build.cache_lifetime`]), saying so when it
--- removes any. It holds this checkout's rebuild lock, and fails no run.
local function prune_trees(root: string)
  local own, _ = build_paths.directory(root)
  if own == nil then return end
  local report = cache_lifetime.prune(own)
  if #report.removed > 0 then
    log:say("test: removed " .. plural.count(#report.removed, "build directory") ..
        " unused for thirty days or whose checkout is gone")
  end
  if #report.checkouts > 0 then
    log:say("test: removed a --against commit checkout unused for " ..
        "thirty days")
  end
  for _, line in ipairs(report.troubles) do
    log:complain("test: pruning build directories: " .. line)
  end
end

--- Removes cached cores unused for thirty days from the launcher cache that this program's own core runs from
--- ([`internal.build.launcher_cores`]). Logs a message when it removes any, and fails no run.
local function prune_cores()
  local core, _ = sys.core_path()
  -- A core run from elsewhere, such as a raw core from a build, has no cache to look in.
  if core == nil or Fs.basename(core):find("^core%-") == nil then return end
  local removed = launcher_cores.retire(Fs.dirname(core), Fs.basename(core), Clock.now_ns() // Clock.seconds(1))
  if #removed > 0 then
    log:say("test: removed " .. plural.count(#removed, "cached core") .. " unused for thirty days")
  end
end

--- Removes the scratch directories earlier runs left in the temporary
--- directory ([`internal.build.scratch_sweep`]), saying so when it removes any. It
--- fails no run.
local function prune_scratch()
  local report = scratch_sweep.prune()
  if report.removed > 0 then
    log:say("test: removed " .. plural.count(report.removed, "scratch directory", "scratch directories") ..
        " earlier runs left in " .. Fs.temp_dir())
  end
  for _, line in ipairs(report.troubles) do
    log:complain("test: pruning scratch directories: " .. line)
  end
end

--- Closes the working database, logs `trouble`, and returns the exit code for stopping a run.
local function given_up(handle: work.Handle, trouble: string): integer
  local _, _ = work.close(handle)
  log:complain("test: " .. trouble)
  return 5
end

--- Takes the checkout: holds its rebuild lock, opens and stages its working database, and rebuilds a stale tool.
--- Returns the exit code to stop with, or nil to continue.
local function hold_checkout(ctx: Run): integer?
  local root = assert(ctx.root)
  -- Only one run may use a checkout at a time. This run holds the rebuild lock until it finishes, and another run
  -- waits for it, so two runs never write or sweep each other's closure stores, verdicts or projection. Taken before
  -- the working database is opened, because the holder may be waiting for that. A run re-entered after a tool rebuild
  -- takes the lock again, because exec releases it.
  local _, lock_trouble = rebuild_lock.hold(root, "test", "test")
  if lock_trouble ~= "" then
    log:complain("test: " .. lock_trouble)
    return 5
  end
  local began = Clock.monotonic_ns()
  ctx.started = began
  local starts_for_ns = assert(ctx.limits).starts_for_ns
  if starts_for_ns ~= nil then assert(ctx.limits).deadline_ns = began + starts_for_ns end
  prune_trees(root)
  prune_cores()
  prune_scratch()
  local standing, standing_trouble = tree.standing(root)
  if standing == nil then
    log:complain("test: " .. standing_trouble)
    return 5
  end
  ctx.own_tree = standing.own
  local handle, open_trouble = work.open(root, nil, "test")
  if handle == nil then
    log:complain("test: " .. open_trouble)
    return 5
  end
  ctx.handle = handle
  local staged, stage_trouble = work.stage(handle, standing)
  if staged == nil then
    return given_up(handle, stage_trouble)
  end
  ctx.staged = staged

  -- A stale tool refuses, or rebuilds itself or has zig boot the core
  -- and re-enters this command line ([`reboot.guard`]).
  if standing.own then
    local code = reboot.guard(handle, root, ctx.argv)
    if code ~= nil then
      return code
    end
  end
  -- Read here, right after the guard confirms the binary matches the tree's staged text: an edit made while tests run
  -- is not in the core whose lines they hit. A runner test, whose tree has no guard, stands a project in for cosmic's
  -- tree by copying the core's C under core/ (internal/build/sandboxed_verdicts_test.tl).
  if standing.own or Env.read("COSMIC_TEST_DISPATCH_CHECK") == "1" then
    ctx.c_texts = c_functions.texts(root, Coverage.native_functions())
  end
  return nil
end

--- Reads the running binary's identities (compiler, runtime, data tables and harness), which key every verdict.
--- Returns the exit code to stop with, or nil to continue.
local function read_identities(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Both identities are read before the project's database is attached ahead of the binary's. They name this binary,
  -- whereas a project's own projection carries the identities of whichever binary wrote it.
  local names = test_key.compiler_identity(ctx.own_tree == true)
  ctx.tool, ctx.compiled_by = names.tool, names.compiled_by
  local runtime, runtime_trouble = test_key.runtime_of()
  if runtime == nil then
    return given_up(handle, runtime_trouble)
  end
  ctx.identity, ctx.runtime = runtime.identity, runtime.runtime
  local harness, harness_trouble = test_key.binary_harness()
  if harness == nil then
    return given_up(handle, "the running binary's test harness: " .. harness_trouble)
  end
  ctx.harness = harness
  -- A checked run's modules carry checks that no tool may be built from and that the tree's own projection must not
  -- hold, so it writes its projection to a separate database.
  ctx.database = handle.dir .. (if ctx.checks == true then "/cosmic.checked.db" else "/cosmic.db" end)
  return nil
end

--- Decides whether workers run sandboxed and records that in the runtime used for verdict keys. Returns the exit code
--- to stop with, or nil to continue.
local function choose_sandbox(ctx: Run): integer?
  local handle = assert(ctx.handle)
  local sandbox_mode = ctx.sandbox_mode
  -- A leg's run (COSMIC_TEST_LEG) reads the promises whether or not it is held: the macOS leg has no sandbox to hold
  -- its run to, and what it lost would otherwise be a skip no one reads. Any other unheld run ignores them, because a
  -- project may set COSMIC_TEST_PROMISES for another reason.
  local promises: {string} = {}
  ctx.held = sandbox_mode == "on" or Env.read("COSMIC_CI_REQUIRE_SANDBOX") == "1"
  local leg = Env.read("COSMIC_TEST_LEG") or ""
  if ctx.held == true or leg ~= "" then
    local read, promises_trouble = host_names.read_promises(Env.read("COSMIC_TEST_PROMISES") or "")
    if read == nil then
      return given_up(handle, "COSMIC_TEST_PROMISES: " .. promises_trouble)
    end
    if #read.unknown > 0 then
      log:say("test: COSMIC_TEST_PROMISES: left out " .. table.concat(read.unknown, ", ") ..
          ", which this cosmic does not know and no module it runs can require")
    end
    promises = read.names
  end
  ctx.promises, ctx.leg = promises, leg
  -- Each worker runs sandboxed if the kernel supports it, unless the switch turns sandboxing off. Either way, each
  -- test is keyed by its declared inputs; an unsandboxed run trusts those declarations, while a sandboxed run
  -- elsewhere enforces them. Sandboxed and unsandboxed verdicts use distinct runtimes, so neither stands for the
  -- other. An unsandboxed run shares its verdicts only through a file COSMIC_VERDICT_CACHE names
  -- ([`shared_verdicts.chosen`]). No sandbox confined what its tests read, so another checkout reuses those verdicts
  -- only if both runs were asked to.
  local unenforced = "each test is keyed by its declared inputs, which are not enforced"
  local sandboxed, sandbox_summary = false, ""
  -- A run started at any depth inside a Landlock-confined worker cannot sandbox its own workers, because their roots
  -- require mounts. Fail and name the grant that lets that worker's test nest a sandbox, rather than running workers
  -- unsandboxed and passing without confinement.
  local holder = Env.read(confine.held_variable)
  if sandbox_mode ~= "off" and holder ~= nil and holder ~= "" then
    return given_up(handle, "this run started inside " .. holder .. "'s worker, which is confined by a " ..
        "Landlock ruleset. The kernel refuses mounts under Landlock, so workers cannot be " ..
        "sandboxed. Declare the grant { calls = \"nest\" } in its Test.policy, or run with " ..
        test_sandbox.switch .. "=0")
  end
  if sandbox_mode ~= "off" then
    local answer = sandbox_here()
    ctx.sandbox_answer = answer
    local why = answer.why
    sandboxed = answer.ok
    if answer.broken then
      -- Neither a limit of the host nor a sandbox: a run that went on
      -- unsandboxed would pass having confined nothing.
      return given_up(handle, "the sandbox probe failed: " .. why)
    end
    if sandboxed then
      ctx.runtime = test_key.sandboxed_runtime(assert(ctx.runtime), assert(ctx.harness).modules)
      sandbox_summary = "; sandboxed, under a policy"
      log:say("test: sandbox: each worker is held to its inputs, the tree at " ..
          test_sandbox.tree)
    else
      -- A run held to sandboxing fails if workers cannot be sandboxed, rather than running them unsandboxed and
      -- passing without confinement.
      local held = if sandbox_mode == "on" then test_sandbox.switch .. "=1" elseif
        Env.read("COSMIC_CI_REQUIRE_SANDBOX") == "1" then "COSMIC_CI_REQUIRE_SANDBOX=1" else nil end
      if held ~= nil then
        return given_up(handle, held .. ", but no worker can be sandboxed here: " .. why)
      end
      -- The head line below holds `why`; the summary points back to it.
      sandbox_summary = "; unsandboxed, as no worker can be sandboxed here (see the head line)"
      log:say("test: running unsandboxed: no worker can be sandboxed here: " .. why .. "; " ..
          unenforced .. "; " .. test_sandbox.switch .. "=0 chooses this on purpose, " ..
          test_sandbox.switch .. "=1 makes it a failure")
    end
  else
    sandbox_summary = "; unsandboxed (" .. test_sandbox.switch .. "=0)"
    log:say("test: declared: workers run unsandboxed (" .. test_sandbox.switch .. "=0); " ..
        unenforced)
  end
  local shares = sandboxed or
    (shared_verdicts.chosen() and Env.read("COSMIC_TEST_NO_SHARED") ~= "unsandboxed")
  if not sandboxed then
    ctx.runtime = test_key.declared_runtime(assert(ctx.runtime))
    sandbox_summary = sandbox_summary .. ", keyed by declared inputs" ..
      (if shares then "" else ", sharing no verdicts" end)
  end
  ctx.sandboxed, ctx.sandbox_summary, ctx.shares = sandboxed, sandbox_summary, shares
  -- The log prefix for key messages: sandboxed when a sandbox is active, or declared otherwise.
  ctx.keying = if sandboxed then "test: sandbox: " else "test: declared: " end
  return nil
end

--- Returns the modules in `modules` whose tests a selector may choose. A CI driver fixture runs only where the driver
--- places it, never in the tree.
local function testable(ctx: Run, modules: {Module}): {Module}
  local testy: mut {Module} = {}
  for _, m in ipairs(modules) do
    if (m.kind == "test" or m.kind == "example") and not (ctx.own_tree == true and identity.is_driver_fixture(m.file)) then
      testy[#testy + 1] = m
    end
  end
  return testy
end

--- Returns a filter for the modules the run needs: those the selected tests may load
--- ([`internal.build.checked_reach`]). A checked run compiles them with checks; any other run compiles them and every
--- non-test module, leaving out other tests if they wait for a compiler that moved ([`importer.compile`]). It
--- compiles no less: the program carries the rest of cosmic's own tree, and what it carries that the tree lacks is
--- treated as a library ([`internal.build.test_key`]). Returns nil (every module) if no selector narrows the run; the
--- filter also returns nil if a selector matches no test, so a run over the whole tree reports it.
local function modules_wanted(ctx: Run): importer.Wanted?
  local asked = assert(ctx.selectors)
  if #asked == 0 then return nil end
  return function(db: Sqlite.Handle, modules: {Module}): {string:boolean}?, string
    local testy = testable(ctx, modules)
    local selectors = TestSelection.by_name(asked, modules, testy, {}, assert(ctx.root)) or asked
    local index = TestSelection.index(selectors)
    local chosen: mut {Module} = {}
    local met: mut {string:boolean} = {}
    for _, m in ipairs(testy) do
      local matching = TestSelection.matching(index, m.path, m.file)
      if #matching > 0 then chosen[#chosen + 1] = m end
      for _, one in ipairs(matching) do
        met[one.selector] = true
      end
    end
    for _, selector in ipairs(selectors) do
      if ctx.checks ~= true and met[selector] ~= true then return nil, "" end
    end
    local reached, reach_trouble = checked_reach.of(db, modules, chosen)
    if reached == nil then return nil, reach_trouble end
    if ctx.checks == true then return reached, "" end
    local others, others_trouble = importer.but_tests(db, modules)
    if others == nil then return nil, others_trouble end
    local needed: mut {string:boolean} = {}
    for _, set in ipairs({ reached, others }) do
      for path in pairs(set) do
        needed[path] = true
      end
    end
    return needed, ""
  end
end

--- Compiles the tree into the working database and logs the build. If nothing a build reads has moved since the last
--- whole build ([`run_stamp.holds`]), the previous plan and projection stand and nothing is derived, compiled or
--- written. A checked run always builds, because the stamp is for the unchecked projection. A run that leaves out
--- other tests ([`modules_wanted`]) writes the rest aside in the layout's `part` and leaves no stamp. Returns the
--- exit code to stop with, or nil to continue.
local function build_tree(ctx: Run): integer?
  local handle, staged, started = assert(ctx.handle), assert(ctx.staged), assert(ctx.started)
  local tool, database = assert(ctx.tool), assert(ctx.database)
  local own = ctx.own_tree == true
  local result: importer.Result? = nil
  if ctx.checks ~= true then
    local key = run_stamp.key(handle.db, own, tool, run_stamp.whole)
    if key ~= nil and run_stamp.holds(handle.dir, key, run_stamp.whole, database) then
      result = importer.last_build(handle.db, tool)
    end
  end
  if result ~= nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, result.cached, "PASS")
    -- The stage's rows are committed here, as a build's write commits them.
    local committed, commit_trouble = work.commit(handle)
    if not committed then
      return given_up(handle, commit_trouble)
    end
  else
    local outcome = importer.telling()
    local compiled, compile_trouble = importer.compile(handle, tool, false, shared_compiles.for_build(), ctx.checks, nil,
      outcome, modules_wanted(ctx))
    if compiled == nil then
      local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
      local _, _ = work.close(handle)
      log:complain("test: " .. compile_trouble)
      return if outcome.refused then exit_status.uncompiled else 5 end
    end
    if compiled.apart ~= nil then
      database = build_paths.under(handle.dir).part
      ctx.database = database
    end
    local written, write_trouble = writer.write_result(handle, database, compiled)
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, compiled.compiled,
      compiled.cached, if written then "PASS" else "FAIL" end)
    if not written then
      return given_up(handle, write_trouble)
    end
    -- Keyed over the plan this build made, as a lookup's build keys its own ([`internal.build.rebuild`]).
    local signed = writer.signed()
    if ctx.checks ~= true and signed.signature ~= "" and #compiled.left_out == 0 and #compiled.refused == 0 and
        compiled.apart == nil then
      local key = run_stamp.key_of(tool, run_stamp.whole, signed.rows, signed.links)
      if key ~= nil then run_stamp.mark(handle.dir, key, run_stamp.whole, signed.signature) end
    end
    result = compiled
  end
  ctx.result = result
  local parses, apart = result.parses, result.apart
  log:say(test_report.build({ modules = #result.modules, apart = if apart ~= nil then #apart else nil end,
    compiled = result.compiled, cached = result.cached, shared = result.shared, parsed = parses.parsed,
    shared_parses = parses.shared, files = staged.files, read = staged.read },
    clock.took(started)))
  return nil
end

--- Returns the tests a selected module runs. Selection sets a module's entry in `selected_tests` whenever it keeps
--- the module, and drops both together.
local function chosen_tests(selected_tests: {string:{string}}, m: Module): {string}
  return (assert(selected_tests[m.path], "a selected module has an entry in selected_tests"))
end

--- Selects the tests chosen by the selectors and the shard, requiring each selector to match. Returns an exit code to
--- stop with, or nil to continue.
local function select_tests(ctx: Run): integer?
  local result, shard = assert(ctx.result), ctx.shard
  local testy = testable(ctx, result.modules)
  local asked = assert(ctx.selectors)
  local by_name = TestSelection.by_name(asked, result.modules, testy, result.refused, assert(ctx.root))
  local selectors = by_name or asked
  ctx.selectors = selectors
  ctx.judged_by = if by_name ~= nil then {} else asked end
  -- Each selector must match a test module on its own. Otherwise, a mistyped selector among valid selectors would
  -- silently narrow the run. A selector that names a test must also find that test in the matched module.
  local selected_modules: mut {Module} = {}
  -- The tests each selected module runs, by its module name.
  local selected_tests: mut {string:{string}} = {}
  local matched: mut {string:boolean} = {}
  local found: mut {string:boolean} = {}
  -- The module each selector matched, used when a selector names a test the module lacks.
  local module_of: mut {string:Module} = {}
  local index = TestSelection.index(selectors)
  for _, m in ipairs(testy) do
    local matching = TestSelection.matching(index, m.path, m.file)
    for _, one in ipairs(matching) do
      matched[one.selector] = true
      module_of[one.selector] = m
      -- A named test module with no tests still matches and has nothing to run. It is not a missing module.
      if #m.tests == 0 then found[one.selector] = true end
    end
    if #m.tests > 0 then
      local chosen: mut {string} = {}
      for _, name in ipairs(m.tests) do
        local wanted = #selectors == 0
        for _, one in ipairs(matching) do
          if one.test == nil or one.test == name then
            found[one.selector] = true
            wanted = true
          end
        end
        -- A bench run chooses only benches, and a deep fuzz run only fuzz properties: the `fuzz_*` functions.
        local kind_wanted = if ctx.bench ~= nil then test_names.is_bench(name)
          elseif ctx.fuzz_deep == true then test_names.is_fuzz(name)
          else true end
        if wanted and kind_wanted then
          chosen[#chosen + 1] = name
        end
      end
      if #chosen > 0 then
        selected_modules[#selected_modules + 1] = m
        selected_tests[m.path] = chosen
      end
    end
  end
  local unmatched: mut {string} = {}
  local unfound: mut {string} = {}
  for _, selector in ipairs(selectors) do
    if matched[selector] ~= true then
      unmatched[#unmatched + 1] = selector
    elseif found[selector] ~= true then
      unfound[#unfound + 1] = selector
    end
  end
  if #unmatched > 0 or #unfound > 0 then
    local _, _ = work.close(assert(ctx.handle))
    if #unmatched > 0 then
      -- A module refused by the checker during compilation has no tests to match. Its refusals explain why, with the
      -- refusals it depends on listed first.
      local explained = TestSelection.explained(result.refused, result.refusal_roots or {}, unmatched)
      local refused = explained.matched
      local absent: mut {string} = {}
      for _, selector in ipairs(unmatched) do
        if refused[selector] ~= true then absent[#absent + 1] = selector end
      end
      if #absent > 0 then
        log:complain(TestSelection.unmatched(absent, assert(ctx.root), testy))
      end
      if #explained.lines > 0 then
        log:complain(Findings.text(table.concat(explained.lines, "\n"), build_paths.resolve(assert(ctx.root)).findings))
      end
      for _, selector in ipairs(unmatched) do
        if refused[selector] == true then
          log:complain("test: " .. selector .. " did not compile, so it has no tests to run")
        end
      end
    end
    for _, selector in ipairs(unfound) do
      local m = assert(module_of[selector])
      local name = assert(TestSelection.split(selector).test)
      local near = TestSelection.nearest(name, m.tests)
      log:complain("test: no test in " .. m.path .. " is named " .. name .. "; it has " ..
          table.concat(near, ", ") .. (if #m.tests > #near then ", ..." else "" end))
    end
    return 1
  end
  if ctx.fuzz_deep == true and #selected_modules == 0 then
    local _, _ = work.close(assert(ctx.handle))
    log:complain("test: --fuzz-deep: no fuzz property in " .. (if #selectors == 0 then "the tree" else table.concat(selectors, ", ") end) ..
        ": a fuzz property is a top-level `local function fuzz_*(): Fuzz.Target` of a *_test.tl file (cosmic docs cosmic.fuzz)")
    return 1
  end
  if ctx.bench ~= nil and #selected_modules == 0 then
    local _, _ = work.close(assert(ctx.handle))
    log:complain("test: --bench: no bench in " .. (if #selectors == 0 then "the tree" else table.concat(selectors, ", ") end) ..
        ": a bench is a top-level `local function bench_*(b: Bench.B)` of a *_test.tl file (cosmic docs cosmic.bench)")
    return 1
  end
  -- Keep only this shard's share of the chosen tests (`--shard`) using `dealt` in [`internal.build.test_selection`].
  -- Other shards run the remaining tests elsewhere.
  if shard ~= nil then
    local ids: mut {string} = {}
    for _, m in ipairs(selected_modules) do
      for _, name in ipairs(chosen_tests(selected_tests, m)) do
        ids[#ids + 1] = m.path .. " " .. name
      end
    end
    local dealt = TestSelection.dealt(ids, shard)
    local kept: mut {Module} = {}
    for _, m in ipairs(selected_modules) do
      local names: mut {string} = {}
      for _, name in ipairs(chosen_tests(selected_tests, m)) do
        if dealt[m.path .. " " .. name] == true then names[#names + 1] = name end
      end
      if #names > 0 then
        kept[#kept + 1] = m
        selected_tests[m.path] = names
      else
        selected_tests[m.path] = nil
      end
    end
    selected_modules = kept
  end
  ctx.selected_modules, ctx.selected_tests = selected_modules, selected_tests
  -- True if this run chose every test in the tree. Checks that require the whole suite run only on a whole-suite run.
  -- A deep fuzz or bench run chooses only fuzz properties or benches, so it is not a whole-suite run; treating it as
  -- one would fail on every C function entered only by the rest of the suite.
  ctx.whole = #selectors == 0 and shard == nil and ctx.fuzz_deep ~= true and ctx.bench == nil
  -- When running a shard of the whole suite and COSMIC_TEST_UNENTERED names a file, this run writes the C functions
  -- its tests did not enter to that file. A function no shard enters is unentered by the whole suite, which joining
  -- every shard's file finds (CI's merge queue, internal/ci/unentered.tl).
  local unentered_out = Env.read("COSMIC_TEST_UNENTERED") or ""
  ctx.unentered_out = if shard ~= nil and #selectors == 0 and unentered_out ~= "" then unentered_out else nil end
  -- Shown after the sandbox, last on the summary line, regardless of the verdict.
  ctx.share_summary = if shard ~= nil then
    string.format("; shard %d of %d", shard.index, shard.count) else "" end
  return nil
end

--- Begins the verdict transaction and reads what earlier runs left in the records. Returns an exit code to stop with,
--- or nil to continue.
local function open_records(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Every verdict and every coverage row of this run lands together.
  local begun, begin_trouble = work.begin(handle)
  if not begun then
    return given_up(handle, begin_trouble)
  end
  local records_path = handle.dir .. "/build.db"
  local records = handle.db
  ctx.records_path, ctx.records = records_path, records
  local previous, previous_trouble = previous_runs(records)
  if previous == nil then
    local _, _ = work.rollback(handle)
    return given_up(handle, records_path .. ": " .. previous_trouble)
  end
  ctx.previous = previous
  local verdicts, verdicts_trouble = test_key.known_verdicts(records)
  if verdicts == nil then
    local _, _ = work.rollback(handle)
    return given_up(handle, records_path .. ": " .. verdicts_trouble)
  end
  ctx.verdicts = verdicts
  local epoch, epoch_trouble = test_key.epoch_of()
  if epoch == nil then
    local _, _ = work.rollback(handle)
    return given_up(handle, epoch_trouble)
  end
  ctx.epoch = epoch
  ctx.credited = {}
  return nil
end

--- Initializes the recording that holds every test's outcome, tallies, and coverage, and opens the verdicts shared
--- with other checkouts if they are used.
local function make_recording(ctx: Run)
  local handle, records = assert(ctx.handle), assert(ctx.records)
  local limits, harness = assert(ctx.limits), assert(ctx.harness)
  ctx.tally = { ran = 0, cached = 0, shared = 0, every = 0,
    skipped = 0, unchecked = 0, na = 0 }
  local tally = assert(ctx.tally)
  local failures: mut {string} = {}
  local errors: mut {string} = {}
  ctx.failures, ctx.errors = failures, errors
  -- Every hit line of the run, and each test's own hit lines so a later run can credit a standing verdict's lines to
  -- that test by name.
  local hits: Coverage.Tally = {}
  local by_test: mut {string: {string}} = {}
  ctx.hits, ctx.by_test = hits, by_test
  -- The core's C is cosmic's own: another project's run neither owns
  -- nor tests it, and counting it would make its lines most of that
  -- project's figure.
  local native_lines: Coverage.Hits = {}
  local unowned: Coverage.Hits = {}
  if ctx.own_tree == true then
    native_lines = Coverage.native_lines()
  else
    unowned = Coverage.native_lines()
  end
  ctx.native_lines = native_lines
  local sandbox_mode = ctx.sandbox_mode
  local ctx_root = ctx.root
  local ask = ctx.bench
  local modules_unchecked = 0
  for _ in pairs(assert(ctx.result).unchecked or {}) do
    modules_unchecked = modules_unchecked + 1
  end
  local rec: Recording = {
    records = records, root = assert(ctx_root),
    -- Harness and runtime fields shared by every key. Only [`test_key.begin`] below sets them.
    runtime = "", sandbox = false, epoch = "", timeout_ns = 0, slowdown = 1, store_salt = "", carried = {},
    run_at_ns = ctx.run_at_ns, run = handle.run, profile = ctx.profile,
    bench = if ask ~= nil then tostring(ask.target_ns) .. " " .. tostring(ask.rounds) else nil end,
    timings = if ask ~= nil then {} else nil end,
    checks = ctx.checks == true, files = {}, violations = {}, violation_order = {}, violation_tests = {},
    violations_dropped = 0, fact_wraps = assert(ctx.result).fact_wraps,
    parameter_checks = assert(ctx.result).parameter_checks, modules_unchecked = modules_unchecked, violation_met = {}, violators = {}, violator_ns = {},
    ran_ns = {}, failures = failures, errors = errors, outputs = {}, reruns = {},
    show_output = ctx.show_output == true, shown = {}, printed = 0,
    failed = {}, skips = {}, unchecked = {}, deliberate = {}, stopped = {}, cases_checked = 0, cases_skipped = {}, held = ctx.held == true, promises = ctx.promises or {}, leg = ctx.leg or "", nas = {}, unmet = {}, answered = {},
    taking = { hits = hits, unowned = unowned, identities = TestHits.identities(assert(ctx.result).modules), folded = {},
      unplaced = {} },
    by_test = by_test, stale = {}, timed = false, own_tree = ctx.own_tree == true, c_texts = ctx.c_texts,
    tally = tally, not_run = 0,
    owed = { kept = {}, used = {}, failed = {} },
    origin = checkout_id(records, assert(ctx_root), ctx.run_at_ns),
    views = {}, caches = {}, unkeyed = {},
    forbiddable = {},
    closure_sets = {}, plans = {}, loads_taken = {}, shared_folded = {}, type_only = {}, declared_modules = {},
    instruction_lines = {}, defined_lines = {},
    closures = {}, tree_names = {}, effective = {},
    stores = {}, built = {}, store_owns = {}, store_bare = {},
    sealed = {},
    sealed_written = 0, sealed_bytes = 0, sealed_ns = 0,
    written = 0, written_bytes = 0, writing_ns = 0,
    rerun_prefix = (if sandbox_mode == "on" then (test_sandbox.switch .. "=1 ") elseif
      sandbox_mode == "off" then (test_sandbox.switch .. "=0 ") else "" end),
  }
  ctx.rec = rec
  for _, m in ipairs(assert(ctx.result).modules) do
    rec.files[m.path] = m.file
  end
  test_key.begin(rec, { runtime = assert(ctx.runtime), sandbox = ctx.sandboxed == true,
    epoch = assert(ctx.epoch), timeout_ns = limits.timeout_ns, slowdown = limits.slowdown, harness = harness,
    own_tree = ctx.own_tree == true })
  -- Shared verdicts across checkouts of the tree: a test with a standing verdict from another checkout is not run
  -- again. If the shared cache is unavailable, the run continues and reports that unless shared verdicts were
  -- disabled. An unsandboxed run reads and writes shared verdicts only if COSMIC_VERDICT_CACHE names the cache (see
  -- [`choose_sandbox`]).
  local cache_path, cache_trouble: string?, string = nil, ""
  if ctx.shares == true then
    cache_path, cache_trouble = shared_verdicts.location(nil, ctx.checks == true)
  end
  if cache_path ~= nil then
    rec.shared, cache_trouble = shared_verdicts.open(cache_path)
    if rec.shared == nil then
      cache_trouble = cache_trouble .. shared_sqlite.mend(cache_path, cache_trouble)
    end
  end
  if rec.shared == nil and cache_trouble ~= "" then
    log:complain("test: shared verdicts: " .. cache_trouble .. "; running without them")
  end
end

--- Reads the inputs that go into every test's key once before any test is keyed ([`test_key.gather`]). Returns an
--- exit code to stop with, or nil to continue.
local function gather_key_inputs(ctx: Run): integer?
  local handle = assert(ctx.handle)
  local rec = assert(ctx.rec)
  local trouble = test_key.gather(rec, {
    records = assert(ctx.records), records_path = assert(ctx.records_path),
    modules = assert(ctx.result).modules, apart = assert(ctx.result).apart or {},
    selected = assert(ctx.selected_modules), whole = ctx.whole == true,
    database = assert(ctx.database), root = assert(ctx.root), own_tree = ctx.own_tree == true,
    identity = assert(ctx.identity), tool = assert(ctx.tool),
    compiled_by = assert(ctx.compiled_by),
    checks = ctx.checks == true,
  })
  if trouble ~= nil then
    local _, _ = work.rollback(handle)
    return given_up(handle, trouble)
  end
  local unchecked = assert(ctx.result).unchecked
  if unchecked ~= nil then
    for _, m in ipairs(assert(ctx.selected_modules)) do
      local closure: {string} = rec.closures[m.path] or {}
      for _, name in ipairs(closure) do
        if unchecked[name] == true then
          local _, _ = work.rollback(handle)
          local _, _ = work.close(handle)
          log:complain("test: --check-types: " .. name .. ", which the tests of " .. m.path .. " may load, was compiled " ..
              "without checks because internal.build.checked_reach missed it; run the whole " ..
              "tree to compile every module with checks")
          return 1
        end
      end
    end
  end
  return nil
end

--- Asks the host once, before any worker starts, for every requirement declared by the selected modules
--- ([`test_key.ask_host`]). For a whole run of cosmic's own tree, also asks for what C coverage needs. A leg run or a
--- held run ([`choose_sandbox`]) fails a module if a requirement promised by the leg (COSMIC_TEST_PROMISES,
--- COSMIC_TEST_LEG) is n/a or skipped. Returns an exit code to stop with, or nil to continue.
local function require_of_host(ctx: Run): integer?
  local rec = assert(ctx.rec)
  local host = test_key.ask_host(rec, assert(ctx.selected_modules), function(): host_requires.Sandbox
    local answer = ctx.sandbox_answer or sandbox_here()
    ctx.sandbox_answer = answer
    return { ok = answer.ok, why = answer.why, broken = answer.broken }
  end, ctx.promises or {}, ctx.leg or "", ctx.sandboxed == true, function(): string?, string
    -- Loaded here, since only a run that calls zig needs it.
    return require("internal.build.c").worker_zig(assert(ctx.root), Env.all(), ctx.sandboxed == true)
  end)
  ctx.c_unavailable = {}
  if ctx.own_tree == true and (ctx.whole == true or ctx.unentered_out ~= nil) and host ~= nil then
    -- The probe below runs later, when `host` may have been assigned.
    local probed = host
    local needs: mut {string: boolean} = {}
    for _, name in pairs(c_functions.prerequisites()) do
      needs[name] = true
    end
    local names: mut {string} = {}
    for name in pairs(needs) do
      names[#names + 1] = name
    end
    table.sort(names)
    local asked, trouble = pcall(function()
      local answers = host_requires.answer(probed, names)
      ctx.c_unavailable = c_functions.unavailable(answers, ctx.promises)
      for _, answer in ipairs(answers) do
        if answer.kind == "refused" then
          rec.errors[#rec.errors + 1] = "C coverage requires " .. answer.name .. ": " .. answer.why
        elseif answer.kind ~= "present" then
          local why = "requires " .. answer.name .. ": " .. answer.why
          if host_names.promised(assert(ctx.promises), answer.name) then
            rec.failures[#rec.failures + 1] = "C coverage " .. why .. ": this run promises it"
          end
        end
      end
    end)
    if not asked then
      local message = "C coverage prerequisite probe: " .. tostring(trouble)
      rec.errors[#rec.errors + 1] = message
    end
  end
  return nil
end

--- Settles test `id` for a module with unmet requirements ([`require_of_host`]) without starting a worker or keying
--- it, and keeps no verdict. A refused name fails the test, a requirement this host lacks skips it, and one
--- the platform never has marks it not applicable.
local function settle_unmet(rec: Recording, m: Module, name: string, id: string,
                            unmet: Unmet)
  if unmet.kind == "na" then
    rec.tally.na = rec.tally.na + 1
    rec.nas[#rec.nas + 1] = id .. ": " .. unmet.why
    local saved, trouble = record_run(rec.records, m.path, name, false, "n/a: " .. unmet.why,
      Clock.now_ns(), "", rec.run_at_ns, 0)
    if not saved then rec.errors[#rec.errors + 1] = id .. ": record: " .. trouble end
    return
  end
  local job: Job = { m = m, name = name, id = id, unrun = true, started_ns = Clock.monotonic_ns() }
  if unmet.kind == "skipped" then
    local _ = finish(rec, job, nil, "", false, unmet.why)
  else
    local _ = finish(rec, job, nil, unmet.why)
  end
end

--- Keys and looks up each selected test. A test with a standing verdict here or in another checkout is credited or
--- shared, and the remaining tests become the run's jobs. Reports what the keys are made of and how many were looked
--- up.
local function look_up_verdicts(ctx: Run)
  local rec, selected_modules = assert(ctx.rec), assert(ctx.selected_modules)
  local selected_tests = assert(ctx.selected_tests)
  local verdicts, forced, consult, keying = assert(ctx.verdicts), ctx.forced, ctx.consult, assert(ctx.keying)
  local previous, credited, sandboxed = assert(ctx.previous), assert(ctx.credited), ctx.sandboxed
  local jobs: mut {Job} = {}
  ctx.jobs = jobs
  -- Tests looked up in the shared cache, and whether any was found. If none was found, `unmatched` explains why.
  local looked: mut {string:boolean} = {}
  local keyed_count, looked_count, found_count, ran_here = 0, 0, 0, 0
  for _, m in ipairs(selected_modules) do
    local unmet = rec.unmet[m.path]
    for _, name in ipairs(chosen_tests(selected_tests, m)) do
      local id = m.path .. " " .. name
      if unmet ~= nil then
        settle_unmet(rec, m, name, id, unmet)
      else
        -- Keyed, and looked up under its key ([`test_key.lookup`]): it
        -- runs, stands on this checkout's verdict, or on another's.
        local found = test_key.lookup(rec, m, id, verdicts, forced, consult)
        local key = found.key
        if key ~= nil then keyed_count = keyed_count + 1 end
        if found.asked then
          looked[id], looked_count = true, looked_count + 1
          if previous[id] == true then ran_here = ran_here + 1 end
          if found.elsewhere ~= nil then found_count = found_count + 1 end
        end
        if found.outcome == "run" then
          table.insert(jobs, test_key.job_of(found, m, name, id))
        elseif found.outcome == "stand" then
          stand(rec, credited, m, name, id, found)
        else
          share(rec, m, name, id, found)
        end
      end
    end
  end
  -- Digests held by the run's keys, stamped on each row saved in the shared cache ([`shared_verdicts.settle`]). Built
  -- only if there is a cache to stamp or a census to report.
  local census_asked = ctx.census
  local parts: mut {{string}} = {}
  if rec.shared ~= nil or census_asked == true then
    parts = {
      -- As internal/ci/host_id.tl names CI's verdict cache.
      { "host kernel", declared_key.host_kernel() },
      { "host", assert(rec.host):sub(1, 12) },
      { "system", (rec.system or ""):sub(1, 12) },
      { "runtime", hex_sha256(rec.runtime):sub(1, 12) },
      { "compiler", (rec.compiler or ""):sub(1, 12) },
      -- The key's harness parts, its epoch and timeout, as one word.
      { "harness", test_key.harness_word(rec.epoch, rec.timeout_ns * rec.slowdown) },
    }
    local launcher = rec.launcher
    if launcher ~= nil then table.insert(parts, { "launcher", launcher:sub(1, 12) }) end
    -- The part shared by every closure store's address, included in the store digest of every test whose module does
    -- not declare `store`. Named here so a run whose stores all moved says so, rather than leaving it to the other
    -- parts beside it.
    local base_store = rec.base_store
    if base_store ~= nil then
      table.insert(parts, { "store", base_store:sub(1, 12) })
    end
    if sandboxed ~= true then
      table.insert(parts, { "tree", hex_sha256(assert(ctx.root)):sub(1, 12) })
    end
    local runs_tool = false
    for _, m in ipairs(selected_modules) do
      local effective = rec.effective[m.path]
      if effective ~= nil and effective.tool then runs_tool = true end
    end
    if runs_tool then
      table.insert(parts, { "program", test_key.program_of(rec):sub(1, 12) })
    end
    rec.owed.parts = shared_verdicts.named(parts)
  end
  -- In a fresh checkout (such as CI), if every keyed test was looked up in the shared cache, none ran or stood here
  -- before, and none was found even though the cache holds rows, report what every key holds so comparing two runs
  -- shows which part moved. An edit in an existing checkout reports nothing, because what it moved ran here before.
  -- Under `--census` (such as CI's checked suite in a checkout where the local suite already ran), report
  -- this whenever none was found, and report the key parts alone if that line would not be printed. Then report
  -- the key parts recorded on the cache's rows as this run found them, so a reader can tell whether this run's key
  -- parts were among what CI restored.
  local shared = rec.shared
  if census_asked == true or (shared ~= nil and looked_count > 0 and
      looked_count == keyed_count and ran_here == 0 and found_count == 0) then
    local line: string? = nil
    if shared ~= nil and found_count == 0 then
      local census, _ = shared_verdicts.census(shared, looked)
      line = if census ~= nil then shared_verdicts.unmatched(shared.path, looked_count,
        census, parts) else nil end
    end
    if line == nil and census_asked == true then line = shared_verdicts.key_parts(parts) end
    if line ~= nil then log:say(line) end
    local rec_shared = rec.shared
    if census_asked == true and rec_shared ~= nil then
      local held, _ = shared_verdicts.held(rec_shared)
      if held ~= nil then log:say(shared_verdicts.census_line(held)) end
    end
  end
  local running: mut {Module} = {}
  for _, job in ipairs(jobs) do
    running[#running + 1] = job.m
  end
  test_key.write_stores(rec, running)
  test_key.close_keying(rec)
  local tests = 0
  for _, m in ipairs(selected_modules) do
    if rec.unmet[m.path] == nil then tests = tests + #chosen_tests(selected_tests, m) end
  end
  -- Workers that would run on a sealed database instead run the whole program, because this program is not a portable
  -- artifact to take its database from.
  local unsealed = 0
  for _, m in ipairs(selected_modules) do
    local effective = rec.effective[m.path]
    if rec.unmet[m.path] == nil and rec.stores[m.path] ~= nil and effective ~= nil and
        not (effective.store or effective.tool) and not test_key.seals(rec, m) then
      unsealed = unsealed + #chosen_tests(selected_tests, m)
    end
  end
  if unsealed > 0 then
    log:say(keying .. plural.count(unsealed, "test") .. " run the whole program, not a sealed " ..
        "database of their closure: this program is not a portable artifact")
  end
  log:say(string.format(keying .. "%s keyed by their declared inputs in %.1f ms (%s read)",
    plural.count(tests, "test"), test_key.digests_of(rec).spent_ns / 1e6,
    plural.count(test_key.digests_of(rec).read, "file")))
  local unkeyed: mut {string} = {}
  for path in pairs(rec.unkeyed) do
    unkeyed[#unkeyed + 1] = path
  end
  table.sort(unkeyed)
  for _, path in ipairs(unkeyed) do
    log:say(keying .. path .. " has no key, so its tests run every time: " .. rec.unkeyed[path]!)
  end
end

--- Removes the directory of a run's sealed databases when its closing scope ends, including when an error escapes
--- ([`execute`]).
local class Removal
  rec: Recording

  function __close(self)
    test_key.drop_sealing(self.rec)
  end
end

--- Rolls back what `rec`'s run wrote and closes `handle`, while keeping what its failed tests disprove: a tombstone
--- for each failed test's key, and no row of what each read when it last passed. The rollback restores those read
--- rows, and a later run whose key moved would otherwise stand on them. Returns false and an error message if they
--- are not kept.
local function discard_run(rec: Recording, handle: work.Handle): boolean, string
  local unread = rec.owed.unread or {}
  local ok, trouble = work.rollback(handle)
  if ok and #rec.owed.failed + #unread > 0 then
    ok, trouble = work.begin(handle)
    for _, key in ipairs(rec.owed.failed) do
      if ok then
        ok, trouble = test_key.record_verdict(rec.records, key, false, rec.run_at_ns, rec.run, 0)
      end
    end
    if ok then ok, trouble = test_key.forget_reads(rec.records, unread) end
  end
  if ok then return work.close(handle) end
  local _, _ = work.abort(handle)
  return false, trouble
end

--- Rolls back an incomplete run so it contributes no passes or coverage, while keeping what its completed failures
--- disprove ([`discard_run`]) and removing only their keys from the shared cache.
local function cancel_records(ctx: Run)
  local rec, handle = assert(ctx.rec), assert(ctx.handle)
  local ok, trouble = discard_run(rec, handle)
  if not ok then rec.errors[#rec.errors + 1] = "cancelled verdicts: " .. trouble end
  local shared = rec.shared
  if shared ~= nil then
    local invalidations: shared_verdicts.Owed = { kept = {}, used = {}, failed = rec.owed.failed,
      unread = rec.owed.unread }
    local settled, settle_trouble = shared_verdicts.settle(shared, rec.origin,
      invalidations, Clock.now_ns())
    shared_verdicts.close(shared)
    if not settled then
      rec.errors[#rec.errors + 1] = "cancelled shared verdicts: " .. shared.path .. ": " .. settle_trouble
    end
  end
end

--- Runs the jobs. Returns an exit code to stop with (130 if a signal cancelled the run), or nil to continue.
local function execute(ctx: Run): integer?
  local rec, jobs = assert(ctx.rec), assert(ctx.jobs)
  if #jobs > 0 then
    -- [`Signal.guard()`] returns nil only if the guard cannot be created (no descriptor left for its pipe); the run
    -- then proceeds unguarded and signals act normally. Whatever ends the run, including an escaping error, removes
    -- the directory of its sealed databases.
    local _removing <close>: Removal = { rec = rec }
    local opened, _ = Signal.guard()
    if opened == nil then
      run_jobs(rec, jobs, assert(ctx.limits), nil, ctx.bail, ctx.spent)
    else
      -- When `guard` closes after the run aborts, a signal caught by `guard` ends this process. Under a caller's
      -- guard (when test's `run` is called in-process), handling the signal is left to the caller's guard.
      local guard <close> = opened
      if run_jobs(rec, jobs, assert(ctx.limits), guard, ctx.bail, ctx.spent) ~= 0 then
        cancel_records(ctx)
        -- A test that failed before the signal keeps its directory and is reported just like in a finished run:
        -- failures on stdout (or stderr for a quiet run), and errors and the cancellation on stderr.
        say_failures(rec, assert(ctx.failures))
        for _, line in ipairs(assert(ctx.errors)) do
          log:complain("test: ERROR  " .. line)
        end
        -- `guard` ends the process when it closes, before the run's hold would release.
        local held = ctx.held_lines
        if held ~= nil then held:release() end
        log:complain("test: cancelled; all running tests were stopped")
        return 130
      end
    end
  else
    say_observed(rec)
  end
  return nil
end

--- Returns the violation named by `key` in `rec.violation_order`. [`take_violations`] records a key in
--- `violation_order` and `violation_tests` only when it records the violation itself.
local function violation_of(rec: Recording, key: string): worker.Violation
  return (assert(rec.violations[key], "a key of violation_order has a violation"))
end

--- Stores what a checked run's workers reported in the working database's `type_violations` table, one row per
--- distinct violation, replacing the previous checked run's rows. The table holds the latest report, which
--- `cosmic sql --build` reads.
local function keep_violations(records: Sqlite.Handle, rec: Recording,
                               run_at_ns: integer): boolean, string
  local cleared, clear_trouble = records:exec("DELETE FROM type_violations")
  if not cleared then return false, tostring(clear_trouble) end
  for _, key in ipairs(rec.violation_order) do
    local met = violation_of(rec, key)
    local saved, save_trouble = records:run(
      "INSERT INTO type_violations (ran_at_ns, kind, site, target, declared, actual, " ..
        "count, test) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
      { { integer = run_at_ns }, text(met.kind), text(met.at), text(met.target),
        text(met.declared), text(met.actual), { integer = met.count },
        text((assert(rec.violation_tests[key], "a key of violation_order has a test"))) })
    if not saved then return false, tostring(save_trouble) end
  end
  local cleared_tests, clear_tests_trouble = records:exec("DELETE FROM type_violation_tests")
  if not cleared_tests then return false, tostring(clear_tests_trouble) end
  for _, met in ipairs(rec.violation_met) do
    local row = assert(rec.violations[met.key])
    local saved, save_trouble = records:run(
      "INSERT OR REPLACE INTO type_violation_tests (test, kind, site, target, declared, actual, count) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
      { text(met.test), text(row.kind), text(row.at), text(row.target), text(row.declared),
        text(row.actual), { integer = met.count } })
    if not saved then return false, tostring(save_trouble) end
  end
  return true, ""
end

--- Returns the violations a checked run met, as [`type_violations`] reads them.
local function library_violation(rec: Recording): string
  local rows: mut {type_violations.Row} = {}
  for _, key in ipairs(rec.violation_order) do
    local met = assert(rec.violations[key])
    rows[#rows + 1] = { kind = met.kind, at = met.at, target = met.target, declared = met.declared,
      actual = met.actual, test = assert(rec.violation_tests[key]) }
  end
  return type_violations.library(rows)
end

--- The maximum number of violations a checked run lists beneath its summary.
local SAMPLE_VIOLATIONS <const> = 10

--- Reports the values in a checked run that crossed a typed boundary with a kind its declared type does not admit:
--- how many, at how many distinct places and boundaries, and the most common ones. A parameter declared under
--- "cosmic/" fails the test when the hook meets it ([`internal.build.test_worker`]); this function reports it along
--- with every other row and changes no verdict itself.
local function say_violations(rec: Recording)
  if not rec.checks then return end
  local total, places = 0, 0
  local seen: mut {string:boolean} = {}
  for _, key in ipairs(rec.violation_order) do
    local met = violation_of(rec, key)
    total = total + met.count
    if seen[met.at] ~= true then
      seen[met.at] = true
      places = places + 1
    end
  end
  local distinct = #rec.violation_order
  log:say(string.format("test: run-time types: %s, %d distinct, at %s (under cosmic/, a declared parameter " ..
      "or a return, field write, or local outside tests fails the test; the rest are reported only)%s; query: cosmic sql --build 'SELECT * FROM " ..
      "type_violations'",
    plural.count(total, "violation"), distinct, plural.count(places, "place"),
    if rec.violations_dropped > 0 then string.format("; %s more went unrecorded",
      plural.count(rec.violations_dropped, "kind")) else "" end))
  log:say(string.format("test: run-time types: %s and %s written in the compile%s; %s stood on checked verdicts",
    plural.count(rec.fact_wraps, "fact wrap"), plural.count(rec.parameter_checks, "parameter check"),
    if rec.modules_unchecked > 0 then " (none in " .. plural.count(rec.modules_unchecked, "module") ..
        " these tests do not load)" else "" end,
    plural.count(rec.tally.cached, "test")))
  local tests, violator_ns = 0, 0
  for id, _ in pairs(rec.violators) do
    tests = tests + 1
    violator_ns = violator_ns + (rec.violator_ns[id] or 0)
  end
  if tests > 0 then
    log:say(string.format("test: run-time types: %s met one (%.1f s), which never stand on a checked verdict; " ..
        "cosmic sql --build 'SELECT * FROM type_violation_tests'", plural.count(tests, "test"), violator_ns / 1e9))
  end
  local order: mut {string} = {}
  for i, key in ipairs(rec.violation_order) do
    order[i] = key
  end
  table.sort(order, function(a: string, b: string): boolean
    local ca, cb = violation_of(rec, a).count, violation_of(rec, b).count
    if ca ~= cb then return ca > cb end
    return a < b
  end)
  for i, key in ipairs(order) do
    if i > SAMPLE_VIOLATIONS then break end
    local met = violation_of(rec, key)
    log:say(string.format("test:   %s: %s declared %s got %s (%s)", met.at, met.target,
      met.declared, met.actual, plural.count(met.count, "time")))
  end
end

--- Returns each file's executable line count and hit count from the `coverage` snapshot written by `run_at_ns`, which
--- are the figures a per-file floor checks. A standing verdict's lines are included (`credit_hits` in
--- [`internal.build.test_hits`]), so a run that stood entirely on verdicts has the same figures as the runs that
--- earned them, except for a module whose lines have moved since (`stale`).
local function file_lines(handle: Sqlite.Handle, run_at_ns: integer): {test_report.FileLines}?, string
  local rows, trouble = handle:rows(
    "SELECT path, length(hit), length(hit) - length(replace(CAST(hit AS TEXT), '1', '')) FROM coverage_modules " ..
      "WHERE ran_at_ns = ?1 ORDER BY path",
    { { integer = run_at_ns } })
  if rows == nil then return nil, tostring(trouble) end
  local files: mut {test_report.FileLines} = {}
  for _, row in ipairs(rows) do
    files[#files + 1] = { path = row:text(1), lines = row:integer(2),
      hit = row:integer(3) }
  end
  return files, ""
end

--- Writes which lines of the module named by `asked` each chosen test reached, using rows from both tests that ran
--- and tests that stood. If it cannot write them, it reports why, and the program that asked then assumes every test
--- reached all lines.
local function write_reached(ctx: Run, asked: TestReached.Asked)
  local rec, records = assert(ctx.rec), assert(ctx.records)
  local by_test, selected_tests = assert(ctx.by_test), assert(ctx.selected_tests)
  local stood: mut {string:integer} = {}
  for run_at_ns, ids in pairs(assert(ctx.credited)) do
    for _, id in ipairs(ids) do
      stood[id] = run_at_ns
    end
  end
  local module: string? = nil
  -- The lines of each module that may copy the process of the test that runs them.
  local forks: mut {string:{integer}} = {}
  for _, m in ipairs(assert(ctx.result).modules) do
    if m.file == asked.file then module = m.path end
    local source, _ = Fs.read(assert(ctx.root) .. "/" .. m.file)
    local lines = TestReached.fork_lines(source or "")
    if #lines > 0 then forks[m.path] = lines end
  end
  local tests: mut {TestReached.Test} = {}
  if module ~= nil then
    local lines_of = function(path: string): {integer}?, string
      return instruction_lines_of(rec, path)
    end
    local function lines_in(row: string, path: string): {integer:boolean}?
      return TestHits.lines_in(row, path, rec.taking.identities, lines_of, codes_of(rec))
    end
    for _, m in ipairs(assert(ctx.selected_modules)) do
      -- A module whose requirement the host does not meet runs no test, and reaches nothing.
      local names: {string} = {}
      if rec.unmet[m.path] == nil then names = chosen_tests(selected_tests, m) end
      local forking: mut {string} = {}
      for _, path in ipairs(rec.closures[m.path] or {}) do
        if forks[path] ~= nil then forking[#forking + 1] = path end
      end
      for _, name in ipairs(names) do
        local id = m.path .. " " .. name
        local parts, run_at_ns = by_test[id], stood[id]
        local row: string? = if parts ~= nil then table.concat(parts) else nil end
        if row == nil and run_at_ns ~= nil then
          local kept, _ = records:one("SELECT hits FROM hits_by_test WHERE ran_at_ns = ?1 AND test = ?2",
            { { integer = run_at_ns }, text(id) })
          if kept ~= nil then row = kept:text(1) end
        end
        local lines: {integer:boolean}? = nil
        if row ~= nil and not test_key.may_turn_on(rec, m, id, module, asked.file) then
          lines = lines_in(row, module)
          for _, path in ipairs(forking) do
            local ran = lines_in(row, path)
            for _, line in ipairs(forks[path] or {}) do
              if ran == nil or ran[line] == true then lines = nil end
            end
          end
        end
        tests[#tests + 1] = { selector = TestReached.selector(m.file, name), lines = lines }
      end
    end
  end
  local wrote, why = Fs.write(asked.into, if module ~= nil then TestReached.encode(tests) else "" end)
  if not wrote then
    log:complain("test: the lines reached: " .. asked.into .. ": " .. tostring(why))
  end
end

--- Saves coverage, history and digests from the finished tests, closes the working database and settles the shared
--- cache. Appends any error it encounters to `errors` instead of exiting.
local function settle(ctx: Run)
  -- TODO: hold off a signal until the run's records are committed. The guard of [`execute`] closed as the last test
  -- ended, so a signal here ends the process before the commit, and what a failed test read when it last passed
  -- stays kept.
  local rec, records, tally = assert(ctx.rec), assert(ctx.records), assert(ctx.tally)
  local failures, errors = assert(ctx.failures), assert(ctx.errors)
  local hits, handle = assert(ctx.hits), assert(ctx.handle)
  local result = assert(ctx.result)
  test_key.sweep_others(rec)
  if rec.written > 0 then
    log:say(string.format("%s%s written (%s) in %.1f ms", ctx.keying,
      plural.count(rec.written, "closure store"), plural.count(rec.written_bytes, "byte"),
      rec.writing_ns / 1e6))
  end
  if rec.sealed_written > 0 then
    log:say(string.format("%s%s written (%s) in %.1f ms", ctx.keying,
      plural.count(rec.sealed_written, "sealed database"), plural.count(rec.sealed_bytes, "byte"),
      rec.sealed_ns / 1e6))
  end
  ctx.total = tally.ran + tally.cached + tally.na

  local credited, credit_trouble = TestHits.credit_hits(records, assert(ctx.credited), hits, rec.taking.identities, rec.stale,
    function(path: string): {integer}?, string return instruction_lines_of(rec, path) end, codes_of(rec))
  if credited == nil then
    errors[#errors + 1] = "coverage credit: " .. credit_trouble
  end
  local credit = credited or ""
  -- A row for a test that ran does not keep lines it could not place, so the run that ran it reports them.
  for _, said in ipairs(TestHits.unplaced_errors(rec.taking.unplaced)) do
    errors[#errors + 1] = said
  end

  -- A case that no property checked is a typo or the wrong file. A passing run checked nothing of that case, so it
  -- fails as a failing test does and counts as one failure in the summary. A shard sees only its own share of the
  -- properties, so only a run of the whole selection checks this.
  local case = ctx.fuzz_case
  if case ~= nil and ctx.shard == nil and #failures == 0 and rec.not_run == 0 then
    local unmatched = test_report.case_unmatched(case, rec.cases_checked, rec.cases_skipped)
    if unmatched ~= "" then failures[#failures + 1] = unmatched end
  end
  -- Some test must enter every C function, in this run or in the run whose verdict stands for it. A standing
  -- verdict's hits are already credited above. Only a whole run of cosmic's own tree checks this. A run of chosen
  -- tests says nothing about the rest, and another project's tests owe nothing to the C underneath them. Every core
  -- cosmic tests with observes its own C.
  local function_lines: mut {string} = {}
  ctx.function_lines = function_lines
  local functions = Coverage.native_functions()
  if rec.not_run > 0 and rec.stopped_by == "the deadline" then
    -- A run cut short by its deadline fails as a failing test does, no matter what the tests it ran reported. This
    -- line counts as one failure in the summary.
    local late = string.format("the run passed its deadline of %s: %s not started",
      seconds.shown(assert(assert(ctx.limits).starts_for_ns)), plural.count(rec.not_run, "test"))
    local slowest = test.slowest(rec.ran_ns, 10)
    if slowest ~= "" then
      late = late .. "; slowest it ran: " .. slowest .. "; every test's time: " .. times_query
    end
    failures[#failures + 1] = late
  end
  if ctx.own_tree == true and rec.not_run > 0 then
    -- The tests that did not start would have entered some of the C functions.
    function_lines[1] = string.format("test: C functions not checked: %s not run " ..
        "after %s", plural.count(rec.not_run, "test"), rec.stopped_by or "the first failure")
  elseif ctx.own_tree == true and ctx.whole == true and #functions > 0 then
    -- If the host name cannot be read, the run checks every function.
    local names, uname_trouble = sys.uname()
    if names == nil then errors[#errors + 1] = "uname: " .. uname_trouble end
    local entered = c_functions.tally(functions, hits, c_functions.sources(ctx.c_texts or {}),
      if names ~= nil then names.sysname else nil end, ctx.c_unavailable, Coverage.native_lines())
    for _, key in ipairs(entered.unentered) do
      failures[#failures + 1] = key .. ": a C function no test enters"
    end
    function_lines[1] = string.format("test: C functions %d/%d entered by a test (%d exempt, %d unavailable)",
      entered.entered, entered.total - entered.exempted - #entered.unavailable,
      entered.exempted, #entered.unavailable)
    for _, why in ipairs(entered.unavailable) do
      function_lines[#function_lines + 1] = "test: C function SKIP " .. why
    end
    -- This core does not need an exemption that a test entered. The other core may still need it, so it is listed
    -- here without failing the run.
    if #entered.stale > 0 then
      table.insert(function_lines, "test: C exemptions a test entered on this core: " ..
          table.concat(entered.stale, ", "))
    end
  elseif ctx.own_tree == true and ctx.unentered_out ~= nil and #functions > 0 then
    -- A shard's tests enter only some C functions. This shard writes the functions its tests did not enter, and
    -- joining every shard's file fails for any function listed in all of them.
    local this_share = assert(ctx.shard)
    local names, uname_trouble = sys.uname()
    if names == nil then errors[#errors + 1] = "uname: " .. uname_trouble end
    local entered = c_functions.tally(functions, hits, c_functions.sources(ctx.c_texts or {}),
      if names ~= nil then names.sysname else nil end, ctx.c_unavailable, Coverage.native_lines())
    local out = assert(ctx.unentered_out)
    local listed = c_functions.share_list(this_share.index, this_share.count, entered)
    local wrote, write_trouble = Fs.write(out, listed)
    if not wrote then
      local said = "C functions: " .. out .. ": " .. tostring(write_trouble)
      errors[#errors + 1] = said
    end
    function_lines[1] = string.format("test: C functions %d/%d entered by shard %d of %d; " ..
        "the %s not entered are in %s to combine across all shards",
      entered.entered, entered.total - entered.exempted - #entered.unavailable, this_share.index, this_share.count,
      plural.count(#entered.unentered, "function"), out)
  elseif ctx.own_tree == true and #assert(ctx.selectors) == 0 and #functions > 0 and ctx.shard == nil then
    function_lines[1] = "test: C functions not checked: " ..
      (if ctx.fuzz_deep == true then "a deep fuzz run" else "a bench run" end) ..
      " runs only part of the suite, and only a whole run enters every one"
  elseif ctx.own_tree == true and #assert(ctx.selectors) == 0 and #functions > 0 then
    -- A shard's tests enter only some C functions. A whole run, which CI's merge queue runs on every leg, holds the
    -- core to all of them.
    function_lines[1] = string.format("test: C functions not checked: shard %d of %d " ..
        "runs part of the suite, and only a whole run enters every one",
      assert(ctx.shard).index, assert(ctx.shard).count)
  end

  -- If every test stood in this run, the hit lines are the credited lines. The snapshot then depends on the credit
  -- key (which holds each module's text), the core (whose C lines are included) and the tool that says which lines
  -- are executable. If the newest snapshot matches that key, it stands for this run.
  local by_test = assert(ctx.by_test)
  -- A snapshot of part of the tree lacks lines from the omitted tests, so it cannot stand for another run.
  local snapshot_key = if credit ~= "" and result.apart == nil and tally.ran == 0 and next(by_test) == nil then
    hex_sha256("snapshot-v2\n" .. credit .. "\n" .. assert(ctx.runtime) .. "\n" .. (rec.compiler or "")) else "" end
  local snapshot = if snapshot_key ~= "" then TestCoverage.standing_snapshot(records, snapshot_key) else nil end
  local cov_trouble = ""
  if snapshot == nil then
    local wrote, write_trouble = TestCoverage.write_coverage(records, result.modules, assert(ctx.native_lines), hits,
      by_test, ctx.run_at_ns)
    cov_trouble = write_trouble
    if wrote == nil then
      errors[#errors + 1] = "coverage: " .. cov_trouble
    elseif snapshot_key ~= "" then
      TestCoverage.keep_snapshot(records, wrote, snapshot_key)
    end
    snapshot = wrote or { ran_at_ns = ctx.run_at_ns, hit = 0, lines = 0 }
  end
  local cov_hit, cov_total = snapshot.hit, snapshot.lines
  -- Before the working database closes: the per-file figures are its rows.
  local floors = ctx.floors
  if floors ~= nil and cov_trouble == "" then
    local files: {test_report.FileLines} = {}
    if floors.min_file ~= nil then
      local found, files_trouble = file_lines(records, snapshot.ran_at_ns)
      if found == nil then
        errors[#errors + 1] = "coverage: " .. files_trouble
      else
        files = found
      end
    end
    if rec.not_run > 0 then
      -- A run that stopped early (`--bail`, `--deadline`) reached only part of the lines.
      ctx.shortfall = { lines = { "test: coverage floor not judged: the run did not finish (" ..
          plural.count(rec.not_run, "test") .. " not started after " .. (rec.stopped_by or "the first failure") .. ")" },
        clause = "" }
    else
      ctx.shortfall = test_report.floor(cov_hit, cov_total, files, floors, rec.stale)
    end
  end
  if rec.checks then
    local kept, keep_trouble = keep_violations(records, rec, ctx.run_at_ns)
    -- The hook raises at the first violation of a cosmic/ parameter. A `pcall` in the code under test can swallow
    -- that error, but the run fails all the same.
    local violated = library_violation(rec)
    if not kept or violated ~= "" then
      errors[#errors + 1] = if not kept then "type violations: " .. keep_trouble else violated end
    end
  end
  -- Before the prune and the commit, whose failure would leave the rows of this run unread.
  local asked = TestReached.asked()
  if asked ~= nil then write_reached(ctx, asked) end
  local pruned, prune_trouble = test.prune_history(records, handle.run)
  if not pruned then
    errors[#errors + 1] = "prune: " .. prune_trouble
  end
  -- What a sandboxed run hashed, for the next run to look up by `lstat`.
  local kept_digests, digests_trouble = test_key.persist_digests(records, rec, ctx.whole)
  if not kept_digests then errors[#errors + 1] = "digests: " .. digests_trouble end
  local finished: boolean
  local finish_trouble: string
  if #errors == 0 then
    finished, finish_trouble = work.commit(handle)
    if finished then
      finished, finish_trouble = work.close(handle)
    else
      local discarded, discard_trouble = discard_run(rec, handle)
      if not discarded then finish_trouble = finish_trouble .. "; " .. discard_trouble end
    end
  else
    finished, finish_trouble = discard_run(rec, handle)
  end
  if not finished then
    errors[#errors + 1] = "close: " .. finish_trouble
  end
  -- Settle this run's results in the shared cache whether or not this checkout's own records saved them. A passing
  -- verdict is still valid even if saving it locally failed.
  local shared = rec.shared
  if shared ~= nil then
    local settled, settle_trouble = shared_verdicts.settle(shared, rec.origin, rec.owed,
      Clock.now_ns())
    shared_verdicts.close(shared)
    if not settled then
      log:complain("test: shared verdicts: " .. shared.path .. ": " .. settle_trouble)
    end
  end

  -- A module that [`importer.compile`] refused ran no tests. Every other module still compiled and ran above, so this
  -- only turns the overall verdict to FAIL, counting one failure per refusal, instead of aborting the whole run as an
  -- unrelated compile error does. [`report`] prints refusals ahead of failures, with the diagnostics that others
  -- depend on first.
  ctx.refusals = TestSelection.refusals_of(result.refused, assert(ctx.judged_by))
  ctx.cascade = TestSelection.cascade(result.refused, result.refusal_roots or {}, assert(ctx.judged_by))

  ctx.cov_line = test_report.coverage(cov_hit, cov_total, ctx.floors, rec.stale)
end

--- Prints each place where the run's coverage fell short of its floors.
local function say_shortfall(ctx: Run)
  local shortfall = ctx.shortfall
  if shortfall == nil then return end
  for _, line in ipairs(shortfall.lines) do
    log:say(line)
  end
end

--- Returns the clause added to the run's summary line for an unmet floor, prefixed with "; ", or "".
local function floor_clause(ctx: Run): string
  local shortfall = ctx.shortfall
  if shortfall == nil or shortfall.clause == "" then return "" end
  return "; " .. shortfall.clause
end

--- Prints a bench run's results on stdout, ordered by bench name. Each line shows a bench's fastest and median ns per
--- operation ([`Bench.line`]), or a JSON object per bench when `--json` is set ([`Bench.record`]).
local function say_timings(ctx: Run)
  local ask, timings = ctx.bench, assert(ctx.rec).timings
  if ask == nil or timings == nil then return end
  local names: mut {string} = {}
  local width = 0
  for name in pairs(timings) do
    names[#names + 1] = name
    width = math.max(width, #name)
  end
  table.sort(names)
  local lines: mut {string} = {}
  for _, name in ipairs(names) do
    local timed = assert(timings[name])
    local samples: mut {number} = {}
    for i, ns in ipairs(timed.batches) do
      samples[i] = ns / timed.n
    end
    local timing = Bench.timing(name, timed.n, samples, timed.bytes)
    lines[#lines + 1] = if ask.json then Bench.record(timing) else Bench.line(timing, width) end
  end
  if #lines > 0 then
    local _, _ = logger.out(table.concat(lines, "\n") .. "\n")
  end
end

--- Prints the run's summary last on stdout, along with its skips, failures and errors, and returns the exit code (0
--- when every test passed).
local function report(ctx: Run): integer
  local rec, tally = assert(ctx.rec), assert(ctx.tally)
  local failures, errors = assert(ctx.failures), assert(ctx.errors)
  local total, started = assert(ctx.total), assert(ctx.started)
  local refused = assert(ctx.refusals)
  say_timings(ctx)
  if #failures == 0 and #errors == 0 and #refused == 0 then
    if total == 0 then
      log:say("test: nothing to run: a test is a top-level `local function " ..
          "test_*` of a *_test.tl file, or a function of the `Example` " ..
          "record a *_example.tl file returns")
    end
    say_skips(rec)
    say_violations(rec)
    say_shown(rec, tally)
    log:say(assert(ctx.cov_line))
    say_shortfall(ctx)
    for _, function_line in ipairs(assert(ctx.function_lines)) do
      log:say(function_line)
    end
    log:say("test: " .. test_report.time(ctx.spent))
    local counts: test_report.Passed = { total = total, modules = #assert(ctx.selected_modules),
      ran = tally.ran - tally.skipped, cached = tally.cached, skipped = tally.skipped, unchecked = tally.unchecked, na = tally.na,
      every = tally.every, shared = tally.shared }
    log:say("test: " .. test_report.passed(counts,
      clock.took(started) .. assert(ctx.sandbox_summary) .. assert(ctx.share_summary) .. floor_clause(ctx)))
    -- A floor not met fails the run as a failing test does: status 1.
    if floor_clause(ctx) ~= "" then return 1 end
    -- A quiet run holds the lines above and prints one line in their place. A run with no tests prints why none ran.
    if ctx.held_lines ~= nil and total > 0 then
      local wrote, why = logger.settle("test: " .. test_report.quiet(counts))
      if not wrote then
        log:complain("test: --quiet: " .. why)
        return 5
      end
    end
    return 0
  end
  say_skips(rec)
  say_violations(rec)
  say_shown(rec, tally)
  local cascade = ctx.cascade
  local counted: string? = nil
  if cascade ~= nil then
    say_failures(rec, cascade.roots, build_paths.resolve(assert(ctx.root)).findings)
    local collapsed = Refusals.collapsed(cascade)
    if collapsed ~= nil then log:say("test: FAIL  " .. collapsed) end
    counted = Refusals.counted(cascade)
  end
  say_failures(rec, failures)
  for _, line in ipairs(errors) do
    log:say("test: ERROR  " .. assert(ctx.records_path) .. ": " .. line)
  end
  if #errors == 0 then
    log:say(assert(ctx.cov_line))
    say_shortfall(ctx)
    for _, function_line in ipairs(assert(ctx.function_lines)) do
      log:say(function_line)
    end
  end
  if counted ~= nil then log:say("test: " .. counted) end
  log:say("test: " .. test_report.time(ctx.spent))
  log:say("test: " .. test_report.failed(#failures + #refused, total + #refused,
    #errors, clock.took(started) .. assert(ctx.sandbox_summary) .. assert(ctx.share_summary) ..
      (if #errors == 0 then floor_clause(ctx) else "" end), rec.not_run, rec.stopped_by))
  -- A refused module outranks a failing test because the tests ran on a tree that did not compile. If no test failed,
  -- the error is in the run's own records.
  return if #refused > 0 then exit_status.uncompiled elseif #failures > 0 then 1 else 5 end
end

--- Returns the exit code for a run that stopped at `code` after compiling. Returns [`exit_status.uncompiled`] instead
--- of 1 if a module the run is judged by ([`Run.judged_by`]) was refused, because a run that names none of the
--- refused modules is not about them. If the run looked for a test by name, it reports that files were refused, which
--- nothing else has shown.
local function stopped_at(ctx: Run, code: integer): integer
  if code == 1 and #TestSelection.refusals_of(assert(ctx.result).refused, assert(ctx.judged_by)) > 0 then
    if #assert(ctx.judged_by) == 0 and #assert(ctx.selectors) > 0 then
      log:complain("test: some files did not compile, so tests in them are not found by name; " ..
          "run `cosmic check .` to see why")
    end
    return exit_status.uncompiled
  end
  return code
end

--- Prints the tests [`select_tests`] chose on stdout, each as the selector that runs it. Returns 0, or
--- [`exit_status.uncompiled`] if a file the run is judged by ([`Run.judged_by`]) did not compile (its tests are
--- omitted from the list).
local function list_tests(ctx: Run): integer
  local _, _ = work.close(assert(ctx.handle))
  local modules, selected_tests = assert(ctx.selected_modules), assert(ctx.selected_tests)
  local lines: mut {string} = {}
  for _, m in ipairs(modules) do
    for _, name in ipairs(chosen_tests(selected_tests, m)) do
      lines[#lines + 1] = m.file .. ":" .. name .. "\n"
    end
  end
  local _, _ = logger.out(table.concat(lines))
  local refused = TestSelection.refusals_of(assert(ctx.result).refused, assert(ctx.judged_by))
  if #refused > 0 then
    log:complain(Findings.text(table.concat(refused, "\n"), build_paths.resolve(assert(ctx.root)).findings))
  end
  log:say("test: " .. plural.count(#lines, "test") .. " in " .. plural.count(#modules, "module") .. ", none run")
  return if #refused > 0 then exit_status.uncompiled else 0 end
end

--- Appends to `on_checked` each chosen test (as the selector that runs it) that is not applicable because it requires
--- the checked core. A test may also lack another requirement, for which the checked core then skips it.
local function append_checked(ctx: Run, on_checked: mut {string})
  local rec = assert(ctx.rec)
  for _, m in ipairs(assert(ctx.selected_modules)) do
    local unmet = rec.unmet[m.path]
    if ctx.own_tree == true and unmet ~= nil and unmet.kind == "na" and unmet.why:find("requires checked:", 1, true) ~= nil then
      for _, name in ipairs(chosen_tests(assert(ctx.selected_tests), m)) do
        on_checked[#on_checked + 1] = m.file .. ":" .. name
      end
    end
  end
end

--- Builds the tree at `options.root` and runs every discovered test chosen by its selectors
--- ([`internal.build.test_selection`]'s `matching`). Prints the summary and returns the exit code (0 when every test
--- passed). Each phase above does one part, in order, and the first to return an exit code ends the run. Appends
--- tests that only the checked core can run to `on_checked`.
local function run(options: test.Options, on_checked: mut {string}, held?: logger.Held): integer
  -- Captured once, up front, and threaded through everything below as
  -- this run's own identifier: see internal/build/work.tl for why a nanosecond
  -- timestamp, not an autoincrement id, identifies a run.
  local spent = test_report.unspent()
  local ctx: Run = {
    run_at_ns = Clock.now_ns(), argv = options.argv, spent = spent,
    root = options.root, limits = options.limits, shard = options.shard, sandbox_mode = options.sandbox_mode,
    selectors = options.selectors, forced = options.forced, consult = options.consult,
    census = options.census, checks = options.checks, bail = options.bail,
    floors = options.floors, show_output = options.show_output, profile = options.profile, bench = options.bench,
    fuzz_deep = options.fuzz_deep, fuzz_case = options.fuzz_case, list = options.list,
    held_lines = held,
  }
  local code = hold_checkout(ctx)
  if code ~= nil then return code end
  -- Starts after taking the lock, like the summary's own time: waiting for another run counts toward neither.
  local mark = assert(ctx.started)
  local phase <close> = Clock.phase("test building")
  code = read_identities(ctx)
  if code ~= nil then return code end
  if ctx.list ~= true then
    code = choose_sandbox(ctx)
    if code ~= nil then return code end
  end
  code = build_tree(ctx)
  if code ~= nil then return code end
  spent.building_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.building_ns
  phase:next("test keying")
  code = select_tests(ctx)
  if code ~= nil then return stopped_at(ctx, code) end
  if ctx.list == true then return list_tests(ctx) end
  code = open_records(ctx)
  if code ~= nil then return code end
  make_recording(ctx)
  code = require_of_host(ctx)
  if code ~= nil then return code end
  code = gather_key_inputs(ctx)
  if code ~= nil then return code end
  look_up_verdicts(ctx)
  spent.keying_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.keying_ns
  phase:next("test running")
  code = execute(ctx)
  if code ~= nil then return code end
  spent.running_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.running_ns
  spent.workers = assert(ctx.limits).jobs
  phase:next("test settling")
  settle(ctx)
  append_checked(ctx, on_checked)
  spent.settling_ns = Clock.monotonic_ns() - mark
  phase:next("test reporting")
  return report(ctx)
end

--- Calls [`run`], and for a manual run that names files, also runs any tests found for the checked core alone
--- ([`test_checked`]). Stops before [`test_checked`] if [`run`] fails.
function test.run(options: test.Options): integer
  local on_checked: mut {string} = {}
  local code: integer
  if options.quiet == true then
    local held <close> = logger.hold()
    code = run(options, on_checked, held)
  else
    code = run(options, on_checked)
  end
  rebuild_lock.release()
  local asked: test_checked.Asked = { root = options.root, selectors = options.selectors, limit_words = options.limit_words,
    forced = options.forced, consult = options.consult, bail = options.bail, show_output = options.show_output,
    alone = options.quiet == true or options.limits.starts_for_ns ~= nil or options.checks or options.census or options.list == true or
      options.fuzz_deep == true or options.fuzz_case ~= nil or options.bench ~= nil or options.profile ~= nil or
      options.shard ~= nil or options.floors ~= nil }
  if code ~= 0 or #on_checked == 0 or not test_checked.wanted(asked) then return code end
  return test_checked.run(asked, on_checked)
end

return test
