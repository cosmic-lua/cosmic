--- Runs every test the tree defines that a stored verdict does not
--- already cover, each in a process of its own, and records each
--- verdict into the working database, `build.db`, which never ships
--- and is never carried in the projection, `cosmic.db`.
---
--- A test runs in a worker, [`internal.build.test_worker`]: this binary again,
--- started with the test's module, name, and temporary directory, in a
--- process group of its own, with its standard streams captured and a
--- deadline -- `--timeout SECONDS`, or `COSMIC_TEST_TIMEOUT`, 10 by
--- default and 120 for a checked run, or at least ten times
--- `FUZZ_SECONDS` where that is set, 30 at
--- least for a module whose tests start this program, times
--- `COSMIC_TEST_SLOWDOWN` on a host that says it is slower -- past which
--- the whole group is ended and the test fails.
--- Up to `--jobs N` workers run at once, one more than the processors by default.
--- A worker reports over a pipe what it hit and whether the test
--- passed; this process alone opens the build database and writes
--- the verdict. A test that exits, crashes, or hangs its process fails
--- by itself, and what it printed is shown only when it fails.
---
--- What makes a verdict's key, looks a verdict up under it and decides
--- what a worker is given is [`internal.build.test_key`], which internal/build/harness_epoch.tl
--- holds; this module is the runner around it -- the schedule, the history
--- and the coverage, the summary -- and an edit to it moves no digest of the
--- harness. The types the two share are [`internal.build.test_state`]'s.
---
--- A verdict is keyed by what its test was given rather than by what
--- it read: the digest of its declared inputs (below), computed before
--- it runs ([`internal.build.declared_key`]). While that key stands, a passing
--- verdict stands, and the test is not run again: the lines it hit in
--- the run that produced the verdict, loading its module included, are
--- credited to this one. Verdicts are kept by key, so an edit undone
--- finds its old verdict again. A failing verdict is never reused; the
--- test runs until it passes.
---
--- A sandboxed run's key names nothing of where the tree is, so every
--- checkout whose workers run sandboxed shares its passing verdicts too
--- ([`internal.build.shared_verdicts`]): a test no verdict of this checkout covers
--- stands on one another checkout of the same content reached, on
--- the terms it would on its own, and that verdict is then recorded here
--- as this run's.
---
--- A `local function test_*` at the top level of a `kind = "test"`
--- module is otherwise unreachable from outside the file it sits in:
--- [`internal.build.importer`] appends a generated `return { test_foo = test_foo,
--- ... }` to the module's COMPILED Lua, using the same names discovery
--- already found, so `require`ing the module hands this runner every
--- test as a table entry. The Teal source a test's author wrote is
--- never touched.
---
--- A test function receives one argument: the path of a fresh,
--- writable directory made just for it, reached through a symbolic
--- link -- `<scratch>/tmp`, a link to `<scratch>/real`, in a scratch
--- directory [`Fs.mkdtemp`] made -- so that code resolving one path with
--- [`Fs.absolute`] and not another compares them wrongly on every
--- platform, as it would under macOS's `/var`, a link to `/private/var`.
--- The runner removes the scratch directory once the test passes, and
--- leaves a failing test's behind, so its own files stay around to look
--- at -- but for a worker that has it in a tmpfs of its own, which makes the
--- directory itself ([`test_sandbox.Plan`]'s `own_scratch`) and leaves none
--- on the host: `COSMIC_TEST_SANDBOX=0` keeps one. A test that ignores the argument -- the ordinary shape, a bare
--- `assert()` -- is called with it anyway, and Lua drops an argument
--- nobody asked for.
---
--- A test's inputs are its default ones -- its module's import closure,
--- as source files, the corpora of the fuzz properties it names, and a
--- pinned environment -- and what its module declares in a top-level
--- `Test.policy { ... }` ([`cosmic.test`]): paths of the tree and the host,
--- variables, the network, the tool, the projection. A sandboxed test
--- that reads what its module does not declare finds nothing there, and
--- fails with its own error.
--- Each worker runs sandboxed to them, under a policy
--- ([`internal.build.test_policy`]) made of the paths [`internal.build.test_sandbox`] plans,
--- with the tree at /tree and its scratch directory beneath /tmp
--- ([`test_sandbox.scratch`]), and so does every
--- process it starts: a read of anything else finds nothing.
---
--- Where no worker can be started under a policy (macOS, a host refusing
--- user namespaces or Landlock, a root that cannot map the user a policy
--- runs as), or `COSMIC_TEST_SANDBOX=0` turns it off, the run says
--- so, and why, and runs each unsandboxed; with `COSMIC_TEST_SANDBOX=1`
--- or `COSMIC_CI_REQUIRE_SANDBOX=1` it fails
--- there instead. Such a run keys and stands as a sandboxed one does, by
--- declared inputs, and gives each worker the environment a sandbox
--- would; its worker sees the tree where it is, so its key holds that
--- path too. Nothing holds a worker to the rest of what it declares:
--- the run trusts the declaration, which a sandboxed run of the same
--- test on another host (CI's Linux legs) enforces. Its verdicts are
--- kept apart from sandboxed ones by a runtime of their own, so neither
--- stands for the other, and it shares them only through a file
--- `COSMIC_VERDICT_CACHE` names, never through the cache every
--- sandboxed checkout shares by default: it is held to nothing, so a
--- verdict it reached is another checkout's to trust only where it was
--- asked to (CI's macOS leg).
---
--- With `--check-types` (or `COSMIC_TEST_CHECK_TYPES=1`) the run compiles
--- the tree (of a run that names its tests, the modules those may load:
--- [`internal.build.checked_reach`]) with a check of each declared parameter,
--- return value and record field write ([`importer.compile`]'s `checks`), and ends with what the workers
--- reported: the values whose kind their declared type does not admit. A
--- checked run stands on verdicts of its own kind, held apart by a part of the
--- key that names the mode ([`internal.build.test_key`]); a test that meets any
--- violation keeps none, so it runs again and reports it again.
--- It changes a verdict only where a read's narrowing fact is false (the
--- test fails there, "fact violated"); every other check reports and fails
--- nothing, so a test passes or fails as it does without. The
--- tree's projection is left as it was, and the run's own is written beside
--- it, so no tool or executable is made of checked modules.
---
--- A test whose key holds a passing verdict, of this checkout or, by
--- that key alone, of another ([`internal.build.shared_verdicts`]), stands; any
--- other runs, and its verdict is kept only when its inputs still digest
--- to the same key once it has run. A test that declares loopback
--- addresses, the only network it may ([`cosmic.test`]), runs offline, as
--- every sandboxed test does, and is keyed. None is assumed, and `--all`
--- (or `COSMIC_TEST_ALL=1`) runs every test the run
--- chooses, whatever stands.

local Child = require("cosmic.child")
local Doctest = require("internal.build.doctest")
local Failure = require("cosmic.failure")
local Signal = require("cosmic.signal")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local type test_inputs = require("internal.build.test_inputs")
local build_paths = require("internal.build.paths")
local cache_lifetime = require("internal.build.cache_lifetime")
local scratch_sweep = require("internal.build.scratch_sweep")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local lua_tail = require("internal.build.lua_tail")
local sys = require("cosmic.sys")
local checked_reach = require("internal.build.checked_reach")
local clock = require("internal.build.clock")
local progress = require("internal.build.progress")
local c_functions = require("internal.build.c_functions")
local c_check = require("internal.build.c")
local dispatch_sites = require("internal.build.dispatch_sites")
local importer = require("internal.build.importer")
local Refusals = require("internal.build.refusals")
local exit_status = require("internal.build.exit_status")
local TerminalText = require("internal.build.terminal_text")
local type Module = importer.Module
local GrammarMode = require("internal.build.grammar_mode")
local plural = require("internal.build.plural")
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
local test_names = require("internal.build.test_names")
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
local results = require("internal.build.results")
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
  --- Runs the tests `options` choose, lets the rebuild lock go, and returns the exit status ([`cmd/cosmic/test.tl`]
  --- reads the command line into them).
  run: function(options: Options): integer
  --- How many tests this run ran, and how many it settled from a
  --- verdict that still stood ([`internal.build.test_state`]'s [`Tally`]).
  type Tally = State.Tally

  --- What `cosmic test --bench` asks of the run ([`test.Options`]'s `bench`).
  record BenchAsk
    target_ns: integer
    rounds: integer
    json: boolean
  end

  --- What the `test` verb ([`cmd/cosmic/test.tl`]) read from its command line and the environment, which
  --- [`test.run`] runs.
  record Options
    --- The command line, which a stale tool re-enters after rebuilding itself.
    argv: {string}
    --- The tree's root, absolute.
    root: string
    limits: State.Limits
    --- The options of the command line that set `limits`, for a run this one starts.
    limit_words: {string}
    --- What [`test_sandbox.mode`] answered.
    sandbox_mode: string
    --- The selectors, each as [`internal.build.test_selection`]'s `selector` spells it.
    selectors: {string}
    --- Whether a verdict that stands is run again all the same (`--all`, `--profile`, `--bench`, `--fuzz-deep`).
    forced: boolean
    --- Whether a verdict another checkout reached is looked up (not `--no-shared`).
    consult: boolean
    --- Whether a verdict is also looked up under the key of another host of
    --- the same rest but for its kernel (COSMIC_TEST_FOREIGN_KERNEL=1).
    accept_foreign: boolean
    census: boolean
    --- Whether the run compiles the tree with run-time checks and reports what they find (`--check-types`).
    checks: boolean
    --- Whether the run starts no job after the first failure (`--bail`).
    bail: boolean
    --- Whether the run lists what a passing test printed beneath it (`--show-output`).
    show_output: boolean
    shard?: TestSelection.Shard
    --- The coverage floors the run was given (`--min`, `--min-file`); nil for neither.
    floors?: test_report.Floors
    --- The directory, absolute, each worker writes its profile into; nil for none.
    profile?: string
    bench?: BenchAsk
    --- Whether `--fuzz-deep` asks for a deep fuzz run, of only the fuzz properties it selects.
    fuzz_deep?: boolean
    --- The case `FUZZ_CASE` names, which some property of the run must check; nil where it is unset.
    fuzz_case?: string
    --- Whether the run prints the tests it chooses and runs none (`--list`).
    list?: boolean
    --- Whether a run that passes says one line, and any other, one of no test included, its report on stderr (`--quiet`).
    quiet?: boolean
  end
end

--- The words of a failure a child's handle returned, "" for none.
local function words(why: Failure?): string
  if why == nil then return "" end
  return why.message
end

local text = bind.text

--- A run's key as `runs` holds it: its key, then, when it has one,
--- its shared key after a space.
local function run_key(key: string, shared: string?): string
  if shared == nil then return key end
  return key .. " " .. shared
end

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

--- Keeps a failure of the test `name` of `path` in `failures`, which a
--- later run of it does not replace as it replaces its `runs` row: so a
--- test that failed once and then passed is still named, with its message.
--- `key` is as `runs` holds it ([`run_key`]).
function test.record_failure(handle: Sqlite.Handle, path: string, name: string, message: string,
                             ran_at_ns: integer, key: string, run_at_ns: integer): boolean, string
  local kept, why = handle:run(
    "INSERT OR REPLACE INTO failures (path, test, message, ran_at_ns, key, run_at_ns) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    { text(path), text(name), text(message), { integer = ran_at_ns }, text(key), { integer = run_at_ns } })
  if not kept then return false, tostring(why) end
  return true, ""
end

--- Every test that has a `runs` row, by "path name": each that ran or
--- stood here before.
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

--- How many runs a verdict stays after the last one that relied on it.
local kept_runs = 10

--- How many of the newest `test_runs` a `coverage` snapshot is kept for.
local kept_snapshots = 10

--- How many of each test's newest `failures` rows are kept: per test,
--- so a run where every test fails drops no other test's history.
local kept_failures = 10

--- How many of each test's newest passes `observed_passes` keeps, each with its row of hits (some 25 KB): enough to go
--- back and forth between a few branches, where every edit to what a key holds beside the program makes another.
local kept_passes = 4

--- Drops every verdict no run has relied on lately, each test's `observed_passes` but the newest `kept_passes`, the
--- `hits_by_test` rows that only such verdicts credited (and the old `coverage_by_test` rows alike) and that no test
--- may stand on by what it read (`observed_passes`), every
--- `coverage` snapshot older than the newest `kept_snapshots` runs,
--- any `test_runs` row no table references any more, and every
--- `failures` row older than its test's newest `kept_failures`. A
--- standing verdict's rows are never dropped out
--- from under it: only a verdict already gone can lose them.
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
      "AND (ran_at_ns, test) NOT IN (SELECT run_at_ns, test FROM observed_passes); " ..
      "DELETE FROM coverage_by_test WHERE ran_at_ns NOT IN (SELECT run_at_ns FROM verdicts)")
  if not pruned_credits then
    return false, tostring(credits_trouble)
  end
  -- By range, not `NOT IN`: the key leads with `ran_at_ns`, so this reads
  -- the rows it drops, where `NOT IN` read every kept snapshot's as well,
  -- some two million rows a run. The oldest run kept is asked for on its
  -- own: with a subquery in its WHERE, SQLite gathers the key of every row
  -- it will drop in a temporary file before it drops one, some 35 MB.
  local oldest, oldest_trouble = handle:one(
    "SELECT coalesce(min(ran_at_ns), 0) FROM (SELECT ran_at_ns FROM test_runs ORDER BY ran_at_ns DESC LIMIT " ..
      tostring(kept_snapshots) .. ")")
  if oldest == nil then return false, tostring(oldest_trouble) end
  local pruned_snapshots, snapshots_trouble = handle:run(
    "DELETE FROM coverage WHERE ran_at_ns < ?1", { { integer = oldest:integer(1) } })
  if not pruned_snapshots then
    return false, tostring(snapshots_trouble)
  end
  -- Each table's key leads with `ran_at_ns`, so each run is one look in it.
  local pruned_runs, runs_trouble = handle:exec(
    "DELETE FROM test_runs WHERE NOT EXISTS (SELECT 1 FROM coverage c WHERE c.ran_at_ns = test_runs.ran_at_ns) " ..
      "AND NOT EXISTS (SELECT 1 FROM hits_by_test h WHERE h.ran_at_ns = test_runs.ran_at_ns) " ..
      "AND NOT EXISTS (SELECT 1 FROM coverage_by_test b WHERE b.ran_at_ns = test_runs.ran_at_ns)")
  if not pruned_runs then return false, tostring(runs_trouble) end
  local pruned_failures, failures_trouble = handle:exec(
    "DELETE FROM failures WHERE (path, test, ran_at_ns) IN (SELECT path, test, ran_at_ns FROM " ..
      "(SELECT path, test, ran_at_ns, row_number() OVER " ..
      "(PARTITION BY path, test ORDER BY ran_at_ns DESC) AS newer FROM failures) WHERE newer > " ..
      tostring(kept_failures) .. ")")
  if not pruned_failures then return false, tostring(failures_trouble) end
  return true, ""
end

--- What names this checkout among the shared rows: an id made the
--- first time its build.db is asked for one and kept in its `meta`,
--- so a checkout made again at the same path is another checkout, and
--- one whose o/ is removed is too.
local function checkout_id(records: Sqlite.Handle, root: string, now_ns: integer): string
  local rows, _ = records:rows("SELECT value FROM meta WHERE key = 'checkout'")
  if rows ~= nil and rows[1] ~= nil then return rows[1]:text(1) end
  local made = hex_sha256(root .. "\0" .. tostring(now_ns) .. "\0" ..
      tostring(Clock.monotonic_ns()) .. "\0" .. tostring({})) -- checked: literal_needs_type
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
    Clock.now_ns(), run_key(key, rec.shared_keys[key]), stood.run_at_ns, stood.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.stand_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
end

--- The source line of each instruction of the module `path` as this run's projection holds its bytecode
--- ([`lua_tail.instruction_lines`]), remembered in `rec`; nil and why where it holds none or the chunk is not read.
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
  if row == nil then return nil, "no module of the projection" end
  local lines, why = lua_tail.instruction_lines(row:blob(1), path)
  if lines == nil then return nil, why end
  local defines, defines_why = lua_tail.defined_lines(row:blob(1), path)
  if defines == nil then return nil, defines_why end
  rec.instruction_lines[path] = lines
  rec.defined_lines[path] = defines
  return lines, ""
end

--- `code_identities` ([`internal.build.test_hits`]) of this run's basis, remembered in `rec`; none where the run has no basis yet (it is
--- unsandboxed), which numbers no instruction.
local function codes_of(rec: Recording): {string:string}
  local known = rec.codes
  if known ~= nil then return known end
  local basis = rec.basis
  if basis == nil then return {} end
  local made = TestHits.code_identities(basis.stripped)
  rec.codes = made
  return made
end

--- Records one sandboxed test settled from the verdict another
--- checkout reached under its declared key (`found`, whose lookup says to
--- share it: [`test_key.lookup`]): as this run's own, with the lines that
--- run hit, so a later run of this checkout stands on it without the
--- shared cache. Its row is kept as the shared verdicts hold it
--- ([`internal.build.test_hits`]'s `decode_kept`), the lines of a module numbered in another text
--- among them, so a later run standing on it drops them and says so again.
local function share(rec: Recording, m: Module, name: string, id: string,
                     found: test_key.Lookup)
  local key, elsewhere = assert(found.key), assert(found.elsewhere)
  rec.tally.cached = rec.tally.cached + 1
  rec.tally.shared = rec.tally.shared + 1
  local taking = rec.taking
  rec.by_test[id] = { TestHits.decode_kept(elsewhere.kept, rec.shared_folded, taking.hits, taking.identities, rec.stale,
    taking.unowned, function(path: string): {integer}?, string
      return instruction_lines_of(rec, path)
    end, codes_of(rec)) }
  local kept, keep_trouble = record_run(rec.records, m.path, name, true, "",
    Clock.now_ns(), run_key(key, key), rec.run_at_ns, elsewhere.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.share_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
end

--- How many loads' hits `finish` remembers taken: the workers of a few modules finish in turn.
local loads_kept <const> = 8

--- The line each function of the module `path` is defined on ([`lua_tail.defined_lines`]), as
--- [`instruction_lines_of`] reads it.
local function defined_lines_of(rec: Recording, path: string): {integer:integer}?, string
  local _, why = instruction_lines_of(rec, path)
  local known = rec.defined_lines[path]
  if known == nil then return nil, why end
  return known, ""
end

--- `said` with each frame of a traceback that names a function of a numbered chunk (`function <module:ordinal>`, the
--- ordinal past [`lua_tail.ordinal_base`]: a pure store's import, `take` of [`internal.build.test_hits`]) said at
--- the module's file, by `files`, and the line this run's text defines that function on, by `defined_of`. For what is
--- shown alone: no key holds the line. A frame it cannot place is left as it is. A message says no position in such a
--- chunk (`module:-1:`), which has no line information.
function test.placed_positions(said: string, files: {string:string},
                               defined_of: function(string): {integer:integer}?, string): string
  return (said:gsub("<([%w_%.]+):(%d+)>", function(named: string, digits: string): string
    local ordinal = math.tointeger(tonumber(digits)) or 0
    local file = files[named]
    if ordinal > lua_tail.ordinal_base and file ~= nil then
      local defines, _ = defined_of(named)
      local line = if defines ~= nil then defines[ordinal - lua_tail.ordinal_base] else nil end
      -- A module made from a guide keeps its own name: the line is the generated source's, which
      -- [`doctest.in_doc`] says at the guide's.
      if line ~= nil and file:sub(-3) == ".md" then
        return "<" .. named .. ":" .. tostring(line) .. ">"
      end
      if line ~= nil then return "<" .. file .. ":" .. tostring(line) .. ">" end
    end
    return "<" .. named .. ":" .. digits .. ">"
  end))
end

--- `said`, a worker's output, without the lines a fuzz property printed for the runner under a case
--- ([`test_report.case_prefix`]), which are no words of the test's.
local function without_cases(said: string): string
  local prefix = test_report.case_prefix()
  if said:find(prefix, 1, true) == nil then return said end
  local out: mut {string} = {}
  for line in said:gmatch("[^\n]*\n?") do
    if line:sub(1, #prefix) ~= prefix then out[#out + 1] = line end
  end
  return table.concat(out)
end

--- [`test.placed_positions`] of this run's modules and text.
local function placed_positions(rec: Recording, said: string): string
  return test.placed_positions(said, rec.files, function(path: string): {integer:integer}?, string
    return defined_lines_of(rec, path)
  end)
end

--- Folds the violations a finished worker reported into the run's, by
--- what they are and where, adding the counts of the ones met before.
local function take_violations(rec: Recording, id: string, reported: worker.Report)
  for _, met in ipairs(reported.violations or {}) do
    met.at = placed_positions(rec, met.at)
    -- A frame a traceback names by its module's name, as the file it was
    -- read from, as a statement the compiler placed is.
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

--- Where every test's time is: the time each took when it last ran, a
--- standing verdict's that of the run that earned it.
local times_query <const> = "cosmic sql --build \"select path, test, elapsed_ns/1000000 as ms " ..
  "from runs order by elapsed_ns desc limit 20\""

--- The `count` slowest of `ran_ns`'s tests (id to nanoseconds), slowest
--- first, each with its seconds: "a.tl t 12.3 s, b.tl u 9.0 s".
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

--- What a progress line says of `longest`, the longest-running tests
--- ([`progress.longest`]), and, on the first such line of a run (`said`
--- false), where every test's time is: the line comes every half minute,
--- and the query is long.
function test.longest_detail(longest: string, said: boolean): string
  if said then return "longest running: " .. longest end
  return "longest running: " .. longest .. "; every test's time: " .. times_query
end

--- How long a test runs before its end is said on a line of its own.
local slow_ns <const> = Clock.minutes(5)
--- How many of the longest-running tests a progress line names.
local named <const> = 3

--- What a progress line adds to its count: how many tests have failed
--- (their reports come at the end of the run), and the longest-running
--- of `running`, each with how long it has run, so that a run that stops
--- moving names the tests that hold it.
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

--- Whether the tree's `path` is among what a sandboxed worker of `effective`
--- is given: a source file of its closure, or a declared read or beneath one.
local function in_sandbox(effective: test_inputs.Effective, path: string): boolean
  if effective.files[path] == true then return true end
  for _, read in ipairs(effective.reads) do
    local granted = read:gsub("/+$", "")
    if path == granted or path:sub(1, #granted + 1) == granted .. "/" then return true end
  end
  return false
end

--- What the failure `message` of a sandboxed test gains for a file of the
--- tree it says was not found: where the file is in the tree and the
--- sandbox lacks it, because the module did not declare it, the grant to
--- declare (one line each, led by a newline). A run that is not sandboxed
--- finds the file, and a path that is not in the tree is the test's own to
--- report.
local function tree_note(rec: Recording, job: Job, message: string): string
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
  -- A file of the tree it started and may not run: declared `r` alone, or not at all. One it may run already, or
  -- whose mode lets no one run it, is no grant's to mend. A path is read from the tree's root, as the test's is
  -- unless it started the child elsewhere.
  for _, said in ipairs(test_report.unstarted_relative_paths(message)) do
    local path = said
    while path:sub(1, 2) == "./" do path = path:sub(3) end
    local there_status, _ = Fs.status(rec.root .. "/" .. path)
    local stat = if there_status ~= nil then there_status.stat else nil end
    local runnable = stat ~= nil and stat.mode & 73 ~= 0
    local runs = false
    for _, granted in ipairs(effective.runs or {}) do
      local dir = granted:gsub("/+$", "")
      if path == dir or path:sub(1, #dir + 1) == dir .. "/" then runs = true end
    end
    if path ~= "" and runnable and not runs then
      lines[#lines + 1] = "\n  " .. test_report.run_hint(path, in_sandbox(effective, path))
    end
  end
  return table.concat(lines)
end

--- The lines a worker ran, in its load and in its test, of the files `reaches` names: all that
--- [`dispatch_sites.failure`] reads of its hits, and no line of another file.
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

--- Why `job`'s test fails for the core's C it entered, or "": it passed,
--- entered a function that turns on the processor's features
--- ([`internal.build.dispatch_sites`]), and its module does not declare
--- `cpu_features`, so its key holds none of them and its verdict would
--- stand on a host of another processor. The functions are those the
--- worker's hits name: the lines of the core's C the module's load and the
--- test ran, and those of the processes it started. Code a module runs as
--- it loads (a top-level search) is the module's as much as a test's.
--- Nothing is checked where the core observes
--- no C ([`Coverage.native_functions`] is empty), or for a test that reported
--- nothing, or in a tree that is not cosmic's own, whose C is not there to read
--- (unless COSMIC_TEST_DISPATCH_CHECK=1, for the runner's own tests).
-- TODO: hold a project outside cosmic's tree to it too, once the core
-- reports which of its C functions turn on the processor (the list is
-- derived from the core's C source and the audit, which only cosmic's own
-- tree has): today its tests that reach AES-NI, SHA-NI or the like without
-- `cpu_features` stand on a host of another processor.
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

--- What a fuzz property that ran past its deadline is told beside that: `FUZZ_ITERS` asks for inputs and lengthens no
--- deadline, which `FUZZ_SECONDS` does. "" for any other test, and where `FUZZ_SECONDS` is set, which the deadline
--- already follows.
local function deadline_hint(name: string): string
  local view = test_key.worker_view()
  local iters = view["FUZZ_ITERS"]
  if iters == nil or not test_names.is_fuzz(name) or view["FUZZ_SECONDS"] ~= nil then return "" end
  return "\n  FUZZ_ITERS=" .. iters .. " lengthens no deadline: give a longer --timeout SECONDS; with neither that nor " ..
    "COSMIC_TEST_TIMEOUT named, FUZZ_SECONDS=N draws for N s at most under ten times that"
end

--- Records one finished job: the verdict its worker reported, or a
--- failure that says why there is no report to go by
--- ([`test_key.judge`], which also says whether it checked, and
--- [`test_key.keep`], which keeps its verdict). Returns the test's time:
--- what its worker reported, or, with no report, the time since the job
--- started.
local function finish(rec: Recording, job: Job, result: Child.Result?,
                      trouble: string, refused?: boolean, unavailable?: string): integer
  rec.tally.ran = rec.tally.ran + 1
  local id = job.id
  local wall_ns = Clock.monotonic_ns() - assert(job.started_ns)
  if wall_ns >= slow_ns then
    -- Said when it ends, so that a run cut short still names the tests
    -- that took the time it spent.
    local _, _ = logger.summary("test", "slow: " .. id .. " took " .. progress.elapsed(wall_ns))
  end
  local judged = test_key.judge(rec, job, result, trouble, refused, unavailable)
  local reported, passed = judged.report, judged.passed
  -- What is shown and recorded of the message says a position in a pure store's import at its line.
  local message = placed_positions(rec, judged.message)
  if not passed and result ~= nil and result.timed_out then
    message = message .. deadline_hint(job.name)
  end
  -- A guide's example fails at a line of the module made from it: said at the guide's own line.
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
  -- A pass that made no call to `assert` is listed, a held run fails it,
  -- and no run keeps a verdict of it, so it is met again every run -- a
  -- standing verdict would hide it from the summary and from a held run
  -- that did not run it.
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
    -- What the runner reports on its own account (a stopped fuzz property, a case checked or skipped)
    -- is listed apart, so what is shown is the test's own.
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
  -- What the records keep: a skip is no pass, nor is a pass that made no call to `assert`.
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
    -- The workers of one module's tests report the one table of its load's hits ([`worker.decode`]), which is
    -- taken once and spells the same part of each test's row.
    local loading: State.LoadTaken? = nil
    for _, known in ipairs(rec.loads_taken) do
      if known.from == reported.load_hits then loading = known end
    end
    if loading == nil then
      local taken = TestHits.take(rec.taking, reported.load_hits, lines_of, codes_of(rec))
      loading = { from = reported.load_hits, row = table.concat(taken.rows), packed = table.concat(taken.packed),
        whole = taken.whole }
      -- A report with no hits of a load has a table of its own, which no other report shares.
      if next(reported.load_hits) ~= nil then
        if #rec.loads_taken >= loads_kept then table.remove(rec.loads_taken, 1) end
        rec.loads_taken[#rec.loads_taken + 1] = loading
      end
    end
    local tested = TestHits.take(rec.taking, reported.test_hits, lines_of, codes_of(rec))
    local rows: mut {string} = { loading.row }
    local packed: mut {string} = { loading.packed }
    for _, row in ipairs(tested.rows) do
      rows[#rows + 1] = row
    end
    for _, line in ipairs(tested.packed) do
      packed[#packed + 1] = line
    end
    rec.by_test[id], rec.packed_by_test[id] = rows, packed
    -- A row that lacks lines the test reached would credit too few to every run that stands on it, saying
    -- nothing: no verdict of it is kept, so the next run runs it again (and says why, as this one does).
    if not (loading.whole and tested.whole) then
      judged = { report = reported, passed = passed, message = message, skipped = judged.skipped,
        unchecked = judged.unchecked, deliberate = judged.deliberate, checked = false, clean = judged.clean }
    end
  end
  -- Keyed by what it was given: its declared inputs, as they were
  -- before it started -- and still are, or the verdict describes no
  -- one state of them, and is not kept.
  local key = job.declared
  -- One with no key -- it reaches a network beyond loopback -- is
  -- kept under none, and runs every time. What a process it starts
  -- reads, its sandbox holds to what its key holds
  -- ([`test_sandbox.Plan`]'s `held`); unsandboxed, nothing does, and the
  -- key trusts its declaration as it trusts the test's own.
  if key == nil and job.unrun ~= true then rec.tally.every = rec.tally.every + 1 end
  local ran_at_ns, recorded_key = Clock.now_ns(), run_key(key or "", key)
  if job.unrun ~= true then
    rec.ran_ns[id] = elapsed
    -- Only a test its worker reported on ran: one refused or that never started has no time to keep.
    if reported ~= nil then
      local outcome = if not passed then "fail" elseif skipped ~= "" then "skip" else "pass" end
      rec.ran_times[#rec.ran_times + 1] = { path = job.m.file, test = job.name, ns = elapsed, outcome = outcome }
    end
  end
  local saved, save_trouble = record_run(rec.records, job.m.path, job.name, kept_pass,
    message, ran_at_ns, recorded_key, rec.run_at_ns, elapsed)
  if not saved then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. save_trouble
  end
  -- In the run's transaction, as `runs` is: a run that ends in an error or is cancelled keeps no
  -- failure of it, as it keeps no row of `runs`.
  if not passed then
    local failed, fail_trouble = test.record_failure(rec.records, job.m.path, job.name, message,
      ran_at_ns, recorded_key, rec.run_at_ns)
    if not failed then rec.errors[#rec.errors + 1] = id .. ": record: " .. fail_trouble end
  end
  test_key.keep(rec, job, judged, elapsed)
  job.passed = passed
  if not passed then
    message = message .. tree_note(rec, job, message)
    local scratch = job.scratch
    if scratch ~= nil then
      message = message .. "\n  its directory is kept: " .. scratch .. "/real"
    elseif job.own_scratch == true then
      message = message .. "\n  its directory was a tmpfs of its worker's own, gone with it " ..
        "(" .. test_sandbox.switch .. "=0 keeps one on the host)"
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

--- Removes the scratch directory of each job in `jobs` whose test
--- finished and passed; a failing one's is left to look at, and one
--- still running is not finished. With `ended`, every job's goes: each
--- is a worker a cancelled run ended before its result was collected,
--- so nothing reports on it, pass or fail. A directory that cannot be
--- removed (a test left something in it it may not delete) is an error
--- of the run, naming the directory; [`Fs.remove_tree`] stops at the
--- first entry it cannot remove, so the rest of that directory stays
--- too.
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

--- Some tests of one module, to start together: with `fork`, by one worker that runs each in a copy of itself
--- where it can ([`test_key.prepare`]); otherwise the one test, by a worker of its own.
local record Unit
  jobs: {Job}
  fork: boolean
end

--- The most bytes kept of what one test printed, the newest: what [`cosmic.child`] keeps of a captured stream.
local output_limit <const> = 16 * 1024 * 1024

--- A worker that runs its module's tests in copies of itself ([`worker.run`]'s `--fork`), as the runner follows it.
local record Batch
  --- The job its worker was prepared for, which holds its handle; and its tests, in the order it runs them.
  lead: Job
  jobs: {Job}
  --- How many of `jobs` have their result.
  mut settled: integer
  --- The test whose copy is running, or nil between two.
  mut flying?: Job
  --- Where its records come ([`worker.Relay`]), and what has come of one not yet whole.
  reader: integer
  mut buffer: string
  --- What the test whose copy is running has printed so far, and how many bytes that is.
  mut printed: mut {string}
  mut printed_size: integer
  --- The directory of the host its worker has for its scratch, which each of its tests has in its turn; nil where
  --- the worker's scratch is its sandbox's own. It goes with the worker, unless the last test it ran failed: that
  --- test's is kept to look at, as a worker of its own would leave it.
  scratch?: string
  mut keep_scratch: boolean
  --- Whether it said it forks; whether it said it runs no more, and whether that was for a module no worker can
  --- fork for, whose other tests then each get a worker.
  mut forked: boolean
  mut retired: boolean
  mut unforkable: boolean
  --- The module's timeout, and when the worker itself is overdue: while it loads, and between two tests.
  timeout_ns: integer
  mut idle_deadline_ns: integer
end

--- One run of [`run_jobs`]: what is still to start and what runs, and what the run says of its forking workers.
local record JobRun
  rec: Recording
  guard?: Signal.Guard
  bail: boolean
  --- When the run stops starting jobs (`limits.deadline_ns`), or nil for never.
  stop_at?: integer
  --- The most workers that run at once: `limits.jobs`, until a start is refused for memory ([`put_back`]), and how
  --- many starts were.
  mut most: integer
  mut starved: integer
  --- How many starts of a worker were tried.
  mut starts: integer
  --- What this process spends on each worker between the tests: no other worker starts or is collected meanwhile.
  own: test_report.Spent
  --- When [`serve`]'s last wait ended: the time a worker's deadline is judged at.
  mut served_ns: integer
  --- How long the runner was away between the end of the wait before and that one's ([`missed_ns`]).
  mut away_ns: integer
  --- How much of the time since that wait went on reading the forking workers, which is not time away.
  mut reading_ns: integer
  --- The units still to start, in order, from `next_unit`: a module's tests together where there are several.
  pending: mut {Unit}
  mut next_unit: integer
  --- The workers of one test each, and the forking workers ([`Batch`]).
  mut running: mut {Job}
  mut batches: mut {Batch}
  --- The modules a worker said it cannot fork for, whose tests each get a worker for the rest of the run.
  unforkable_modules: mut {string:boolean}
  --- What the run says of its forking workers: how many tests ran in copies, of how many workers, how many of those
  --- retired, and why the first module that could not be forked for could not.
  mut copies: integer
  mut workers: integer
  mut retirements: integer
  mut refusals: integer
  mut first_refusal: string
  mut first_retirement: string
end

--- The units `jobs` start as, in order: a module's tests are dealt to as many workers as may run at once, so that they
--- run beside each other as they did when each had a worker, and a module of no more tests than that has a worker for
--- each. In a run of more modules than that, other modules' tests run beside them, and a worker is given `shared_least`
--- tests where its module has them: a worker's start costs the runner more than its tests' turn does.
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

--- Records `job`'s verdict, counting what recording it cost.
--- Keeps the profiles `job`'s worker relayed, now that it has ended as `result` says, in the run's profile
--- directory ([`worker.keep_relayed`]); a run error says what of them was lost. A worker ended unwaited, with no
--- result, keeps none.
local function keep_profiles(run: JobRun, job: Job, result: Child.Result?)
  local fd, dir = job.profile_fd, run.rec.profile
  if fd == nil or dir == nil or result == nil then return end
  local relayed = result.captured[fd]
  if relayed == nil or relayed == "" then return end
  local trouble = worker.keep_relayed(relayed, dir)
  if trouble ~= "" then
    run.rec.errors[#run.rec.errors + 1] = job.m.path .. ": its worker's profiles were not all kept: " .. trouble
  end
end

local function collect(run: JobRun, job: Job, result: Child.Result?, trouble: string)
  keep_profiles(run, job, result)
  local own = run.own
  local recording = Clock.monotonic_ns()
  own.tests_ns = own.tests_ns + finish(run.rec, job, result, trouble)
  own.ran = own.ran + 1
  own.recording_ns = own.recording_ns + (Clock.monotonic_ns() - recording)
end

--- Drops what `job`'s worker, which is over, leaves in memory: the job stays until the run ends, and the handle holds
--- all its worker wrote, the profile of every test of a forking one among it. One that starts again is planned again.
local function let_go(job: Job)
  job.handle, job.plan = nil, nil
end

--- Puts `left` back at the head of what is still to start: together again with `fork`, else a worker each.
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

--- The tests of `batch` that have no result yet.
local function unfinished(batch: Batch): {Job}
  local left: mut {Job} = {}
  for at = batch.settled + 1, #batch.jobs do
    left[#left + 1] = assert(batch.jobs[at])
  end
  return left
end

--- Whether the run stops the starting of jobs: a bailing run has seen a failure, or the clock passed the run's
--- deadline. What stopped it first is kept in `rec.stopped_by`.
local function bailing(run: JobRun): boolean
  local rec = run.rec
  -- Once stopped, the run stays stopped for what stopped it first.
  if rec.stopped_by ~= nil then return true end
  -- A failure recorded before any job starts (an unmet requirement, say) stops a bailing run as one a job makes does.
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

--- Why no worker can start in this process though none runs, for a start refused as `why` says: `id`'s. A process
--- that holds as many mappings as Linux allows is refused another however much memory is free, so it is told how
--- many it holds.
local function starved_alone(id: string, why: string): string
  local said = id .. ": its worker could not start, with no other running: " .. why
  local maps, most = Fs.read("/proc/self/maps"), Fs.read("/proc/sys/vm/max_map_count")
  if maps == nil or most == nil then return said end
  local _, held = maps:gsub("\n", "")
  return said .. " (the runner holds " .. plural.count(held, "mapping") .. " of the " .. most:gsub("%s+$", "") ..
    " that vm.max_map_count allows)"
end

--- Whether `refused` is a worker's start refused for memory (ENOMEM), which says nothing of `job`'s test: `unit` is
--- then put back, to start first. Fewer workers run from then on: as many as were running when it was refused,
--- whose ends give their memory back. With none running nothing will, so the run stops, on an error of its own.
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

--- Starts the worker `command` names. COSMIC_TEST_REFUSED_STARTS ("2-3") has the run's second and third starts refused
--- for memory instead, for the runner's own tests.
local function start_worker(run: JobRun, command: worker.Command): (Child.Handle) | (nil, Failure)
  run.starts = run.starts + 1
  local first, last = (Env.read("COSMIC_TEST_REFUSED_STARTS") or ""):match("^(%d+)%-(%d+)$")
  if first ~= nil and last ~= nil and run.starts >= assert(math.tointeger(tonumber(first))) and
      run.starts <= assert(math.tointeger(tonumber(last))) then
    return nil, Failure.of_errno(sys.ENOMEM, "Out of memory")
  end
  return Child.start(command.argv, command.options)
end

--- Starts one job's worker. False when it could not start, which is
--- recorded as that test's failure, unless `unit`, which it stands in, is
--- put back ([`put_back`]). What the worker is given is [`test_key.prepare`]'s.
local function launch(run: JobRun, unit: Unit, job: Job): boolean
  local rec = run.rec
  -- Set before anything can fail, since `finish` reckons the time from it.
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
    -- Its module's tests cannot share a worker: this one is the lead's own.
    run.running[#run.running + 1] = lead
    requeue(run, others, false)
    return
  end
  local started, deadline = assert(lead.started_ns), assert(lead.deadline_ns)
  for _, job in ipairs(others) do
    job.own_scratch, job.plan = lead.own_scratch, lead.plan
  end
  -- Its scratch directory is each test's in its turn, not the lead's.
  local scratch = lead.scratch
  lead.scratch = nil
  run.workers = run.workers + 1
  run.batches[#run.batches + 1] = { lead = lead, jobs = unit.jobs, settled = 0, reader = relay.reader, buffer = "",
    printed = {}, printed_size = 0, scratch = scratch, keep_scratch = false,
    forked = false, retired = false, unforkable = false, timeout_ns = deadline - started,
    idle_deadline_ns = deadline }
end

--- All the test whose copy is running has printed, the newest bytes of it where there are more than a captured
--- stream keeps, and none of it kept for the next.
local function printed_by(batch: Batch): string
  local whole = table.concat(batch.printed)
  batch.printed, batch.printed_size = {}, 0
  if #whole > output_limit then return whole:sub(-output_limit) end
  return whole
end

--- Ends `batch`, whose worker is gone or is ended here: the test whose copy ran fails by `ended` and `trouble`,
--- and the tests it did not reach start again, together with `fork`.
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
  -- A worker that ended having settled no test is followed by a worker for each, not by another like it, which
  -- could end the same way without end.
  requeue(run, unfinished(batch), fork and batch.settled > 0)
end

--- What a test or worker begun at `started_ns` is given beyond its limit where the runner was away for `away_ns` up to
--- `now`: starting, keying, recording and ending workers, or not scheduled. Nothing read its worker meanwhile, whose write of a
--- report or of a test's output waits once the pipe or socket is full. A test that hangs has that time too, since the
--- runner cannot tell them apart: it is ended that much later. The time it takes to read forking workers is not
--- away, or tests that print without end would put off each other's end.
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

--- When `batch` is ended: its flying test's deadline, or while none flies, its idle deadline.
local function deadline_of(batch: Batch): integer
  local flying = batch.flying
  return if flying ~= nil then assert(flying.deadline_ns) else batch.idle_deadline_ns end
end

--- Reads what `batch`'s worker has written, where `ready` (its reader polled readable, hung up or failed), and acts
--- on each whole record. False once the batch is over.
local function follow(run: JobRun, batch: Batch, ready: boolean): boolean
  local handle = assert(batch.lead.handle)
  local reading, recorded_ns = Clock.monotonic_ns(), run.own.recording_ns
  -- A worker that relays profiles writes them to a stream its handle captures, which nothing else reads while the
  -- worker runs: read it now, or a worker that has written a pipe's worth waits for it ([`worker.keep_relayed`]).
  if batch.lead.profile_fd ~= nil then local _, _ = handle:try_wait() end
  local chunks: mut {string} = { batch.buffer }
  local ended = false
  -- A worker that wrote nothing is not read: a read of 1 MiB sizes its buffer by fstat first, each tick, for each
  -- batch, which was most of the time the runner spent following them. One at its deadline is read all the same, so
  -- a record written after the poll is not lost to the timeout.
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
      -- A test that failed is the last its worker runs, and its directory is kept; one that passed leaves it
      -- to the next. A worker whose directory is the host's waits for that word before it empties it, since
      -- a test it saw pass may have failed here (one that made no call to `assert`, in a held run).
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
      broken = "its worker wrote what no worker writes: " .. (found.why or found.kind)
    end
  end
  batch.buffer = buffer:sub(at)
  run.reading_ns = run.reading_ns + (Clock.monotonic_ns() - reading) - (run.own.recording_ns - recorded_ns)
  if broken ~= "" then
    local _, _ = handle:close()
    over(run, batch, nil, broken, false)
    return false
  end
  if ended then
    local result, trouble = handle:wait()
    -- One that said it retires is followed by another; one that ended saying nothing, by a worker for each test.
    over(run, batch, result, words(trouble), batch.retired and not batch.unforkable)
    return false
  end
  local flying = batch.flying
  if run.served_ns >= deadline_of(batch) then
    -- Past its deadline: `wait(0)` ends it, and its namespace with it, once where it waits is read.
    if flying ~= nil then flying.waited = worker.waited(handle.pid) end
    local result, stop_trouble = handle:wait(0)
    if result == nil then local _, _ = handle:close() end
    local guard = run.guard
    if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
      -- The signal ended it first: it is one of the workers the cancelled run ended, reported on by none.
      return true
    end
    -- A worker that hung with no copy running is followed by a worker for each test, and the run says so.
    if flying == nil then
      run.rec.errors[#run.rec.errors + 1] = batch.lead.m.path .. ": its worker ran past the module's time with no " ..
        "test running, " .. (if batch.forked then "between two tests" else "loading the module" end) ..
        ", and was ended; each test left has a worker of its own"
    end
    over(run, batch, result, words(stop_trouble), flying ~= nil and batch.forked)
    return false
  end
  return true
end

--- Waits for the first of the running workers to end, a forking worker to write, or the earliest deadline (100 ms at
--- most, and 1 ms while a worker of one test runs, whose end a forking worker's write does not wake), then
--- collects each worker that ended or is past its deadline and follows each forking worker. Each deadline
--- moves by the time the runner was away ([`spare`]).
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
  -- A forking worker that relays profiles has its relay read only as it is followed (`follow`), which its
  -- writes do not wake: it is followed every 5 ms at most, so that its copies' profiles do not wait for a pipe.
  local most_ns = Clock.ms(100)
  for i, batch in ipairs(run.batches) do
    readers[i], wanted[i] = batch.reader, sys.POLLIN
    local deadline = deadline_of(batch)
    if deadline < earliest then earliest = deadline end
    if batch.lead.profile_fd ~= nil then most_ns = Clock.ms(5) end
  end
  -- A worker of one test is served by `wait_any` alone, its end and its captured streams, which a wait of no length
  -- does not serve: so beside forking workers, whose records wake no such wait, it waits a millisecond at most, and
  -- they are read after each.
  if #handles > 0 and #readers > 0 then most_ns = Clock.ms(1) end
  local left_ns = math.max(0, math.min(most_ns, earliest - waiting))
  local done: Child.Handle? = nil
  -- Why the wait failed, other than its time running out; "" for none.
  local trouble = ""
  -- The events of each reader, in the order of `run.batches`; nil where none were polled.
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
  -- A wait that took far longer than its length: the runner was not scheduled. A little longer is any wait's, and
  -- moving the deadlines by it would move the one just waited for out of reach, each time.
  local late_ns = served - waiting - left_ns
  if late_ns > Clock.ms(100) then
    spare(run, late_ns, served)
    away_ns = away_ns + late_ns
  end
  run.away_ns, run.served_ns = away_ns, served
  if #readers > 0 and polled == nil then
    -- Which readers to read once the wait is over: a poll that fails leaves every one to be read.
    local revents, _ = sys.poll(readers, wanted, 0)
    polled = revents
  end
  local still: mut {Job} = {}
  for _, job in ipairs(run.running) do
    local job_handle = job.handle
    local handle = assert(job_handle)
    if job_handle == done then
        -- Settled already, so this returns at once, with the Result or why
      -- its settle failed; what the settle left is the Result's `remains`.
      local result, why = handle:wait()
      collect(run, job, result, words(why))
      let_go(job)
    elseif trouble ~= "" then
      -- Supervision itself failed; end this worker and say why.
      local _, _ = handle:close()
      collect(run, job, nil, trouble)
      let_go(job)
    elseif run.served_ns >= assert(job.deadline_ns) then
      -- Past its deadline: `wait(0)` ends it, and says why when the
      -- guard's signal came first. `close` makes sure it is gone. Where it waits is read first.
      job.waited = worker.waited(handle.pid)
      local result, stop_trouble = handle:wait(0)
      if result == nil then local _, _ = handle:close() end
      if result == nil and guard ~= nil and guard:cancelled() ~= 0 then
        -- The signal ended it before its timeout could: it is one of
        -- the workers the cancelled run ended, reported on by none.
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
    -- An unsandboxed worker that is gone may have left processes of
    -- its own behind, outside the group its end reached. This process
    -- adopted them, and ends them before the next test starts and, on
    -- Linux, before what they could still write into is removed.
    -- A worker still running may have left some here too, orphaned
    -- when the process that started them ended, which its test may
    -- still be waiting on: those in the group it leads are spared,
    -- until its end ends them with its group. An orphan in a group
    -- the worker itself started is its own to adopt: starting one made
    -- it a subreaper ([`Child.start`]).
    -- A sandboxed worker leaves none: it is pid 2 of a pid namespace
    -- of its own, whose init ends when it does, ending everything
      -- left there, before `wait` returns for it. Nothing adopts them
    -- here, since no worker was started with a group.
    -- Two limits stand. A stray this process cannot end -- any on macOS,
    -- where none is adopted, and on Linux one that outlives SIGKILL by a
    -- second -- may write into a directory as it is removed: a removal
    -- that fails is an error of the run, naming the directory (`sweep`).
    -- And an orphan of a running worker that this process adopted, in a
    -- group or a session a descendant of the worker started, is ended
    -- with the strays.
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

--- Ends the workers still running when the run stops (only a cancelled run has any), reported on by none, and removes
--- what they leave.
local function end_left(run: JobRun)
  local rec, running = run.rec, run.running
  for _, batch in ipairs(run.batches) do
    local _, _ = sys.close(batch.reader)
    -- Ended with the run, its directory goes as a worker's does: the lead's again, for the sweep below. Not the
    -- one a failing test's message says is kept.
    if not batch.keep_scratch then batch.lead.scratch = batch.scratch end
    running[#running + 1] = batch.lead
  end
  for _, job in ipairs(running) do
    local handle = assert(job.handle)
    local closed, trouble = handle:close()
    -- Only a close that worked has settled the child: waiting after a failed one could block on a child
    -- that never ends, as a worker has no deadline.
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

--- Runs every job, `limits.jobs` at a time (fewer once a start is
--- refused for memory: [`put_back`]), each to its verdict or its
--- deadline. A SIGHUP, SIGINT or SIGTERM `guard` catches ends every worker
--- still running; the signal comes back as the return, for the caller
--- to be ended by it when the guard closes. Without a guard, a signal
--- acts as it would, and the return is 0.
---
--- The tests of one module that follow one another start as one worker, which runs each in a copy of itself where
--- it can ([`Batch`]): one worker, and so one test of the module, at a time, counted as one of `limits.jobs`. A
--- worker that retires (its test did not pass, or left something behind) is followed by another for the rest; one
--- that cannot fork for its module, or ends without saying why, by a worker for each test that is left. A test
--- whose copy was running when its worker ended fails as one whose worker ended before it reported.
---
--- With `bail`, a failure (any entry in `rec.failures`, one recorded
--- before the run included) stops the starting of jobs, and so does
--- `limits.deadline_ns` once the clock passes it. Those already running finish with their
--- own verdicts, and the jobs never started are counted in
--- `rec.not_run` and recorded as nothing. A forking worker is ended once the test it is running has its result.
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
  -- No test is left to collect: the workers still running are ended below, reported on by none.
  test_key.keep_waiting(rec)
  if cancelled == 0 and rec.tally.ran - ran_before < #jobs then
    rec.not_run = #jobs - (rec.tally.ran - ran_before)
  end
  if run.most > 0 and run.starved > 0 then
    local _, _ = logger.summary("test", "memory: " .. plural.count(run.starved, "worker's start", "workers' starts") ..
        " refused for memory and put back; at most " .. tostring(run.most) .. " ran at once after the last")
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

--- Whether this host can run a worker sandboxed
--- ([`test_sandbox_probe.available`]), and why not where it cannot, and
--- whether that is a defect rather than a limit of the host.
local function sandbox_here(): test_sandbox_probe.Answer
  local start, start_trouble = worker.program()
  if start == nil then
    return { ok = false, why = "the test runner cannot find itself: " .. start_trouble, broken = true }
  end
  local directory, trouble = test_sandbox_probe.directory()
  if directory == nil then
    return { ok = false, why = "a directory to try it in: " .. trouble, broken = true }
  end
  local env: mut {string:string} = {}
  for name, value in pairs(test_key.worker_view()) do
    env[name] = value
  end
  for name, value in pairs(start.env) do
    env[name] = value
  end
  env.TMPDIR = test_sandbox.scratch -- checked: map_field
  local answer = test_sandbox_probe.available(start.argv, env, start.fds, directory)
  local _, _ = Fs.remove_tree(directory)
  return answer
end

--- Reporting receives copies, never the mutable state that judges a run.
local function say_skips(rec: Recording)
  local skips: mut {string} = {}
  for i, skip in ipairs(rec.skips) do
    skips[i] = skip
  end
  for _, line in ipairs(test_report.skips(skips)) do
    log:say(line)
  end
  local unchecked: mut {string} = {}
  for i, id in ipairs(rec.unchecked) do
    unchecked[i] = id
  end
  for _, line in ipairs(test_report.unchecked(unchecked)) do
    log:say(line)
  end
  local deliberate: mut {string} = {}
  for i, reason in ipairs(rec.deliberate) do
    deliberate[i] = reason
  end
  for _, line in ipairs(test_report.deliberate(deliberate)) do
    log:say(line)
  end
  local stopped: mut {string} = {}
  for i, entry in ipairs(rec.stopped) do
    stopped[i] = entry
  end
  for _, line in ipairs(test_report.stopped(stopped)) do
    log:say(line)
  end
  local nas: mut {string} = {}
  for i, na in ipairs(rec.nas) do
    nas[i] = na
  end
  for _, line in ipairs(test_report.nas(nas)) do
    log:say(line)
  end
end

local function say_failures(rec: Recording, failures: {string})
  local snapshots: mut {test_report.Failure} = {}
  for _, failure in ipairs(failures) do
    local id = rec.failed[failure]
    snapshots[#snapshots + 1] = {
      -- A compile's refusal quotes the source it refused, and a test's failure may quote any text. What a test printed
      -- is shown as it printed it.
      message = TerminalText.lines(failure),
      rerun = if id ~= nil then rec.reruns[id] else nil end,
      printed = if id ~= nil then rec.outputs[id] else nil end,
    }
  end
  for _, line in ipairs(test_report.failures(snapshots, rec.rerun_prefix)) do
    log:say(line)
  end
end

--- Says what the tests that passed printed, each beneath its id, and that a
--- test which stood printed nothing: it was not run.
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
  --- Where the run's time went, said in its `time` line ([`test_report.time`]).
  spent: test_report.Spent
  --- The command line, which a stale tool re-enters after rebuilding itself.
  argv: {string}

  -- What the verb was told ([`test.Options`]).
  mut root?: string
  mut limits?: State.Limits
  mut shard?: TestSelection.Shard
  mut sandbox_mode?: string
  mut selectors?: {string}
  --- The selectors whose files' refusals the run fails for: `selectors`, or none, which is every refusal, where one is
  --- a test's name, since a file that did not compile may hold a test of that name ([`select_tests`]).
  mut judged_by?: {string}
  --- The compile's refusals this run fails for ([`importer.Result`]'s `refused`): those of the files
  --- `judged_by` chooses.
  mut refusals?: {string}
  --- How `refusals` are shown ([`internal.build.test_selection`]'s `cascade`).
  mut cascade?: Refusals.Cascade
  mut forced?: boolean
  mut consult?: boolean
  --- Whether a verdict is also looked up under the key of another host of
  --- the same rest but for its kernel (COSMIC_TEST_FOREIGN_KERNEL=1).
  mut accept_foreign?: boolean
  mut census?: boolean
  --- Whether the run compiles the tree with run-time checks and reports
  --- what they find (`--check-types`).
  mut checks?: boolean
  --- Whether the run starts no job after the first failure (`--bail`).
  mut bail?: boolean
  --- The coverage floors the run was given (`--min`, `--min-file`); nil for neither.
  mut floors?: test_report.Floors
  --- What fell short of them, once the run's coverage is known ([`settle`]).
  mut shortfall?: test_report.Shortfall
  --- Whether the run lists what a passing test printed beneath it (`--show-output`).
  mut show_output?: boolean
  --- The directory, absolute, each worker writes its profile into (`--profile`, or the run's own
  --- `COSMIC_PROFILE`); nil for none.
  mut profile?: string
  --- What `--bench` asks: each bench's batches take at least `target_ns` and `rounds` of them are timed, and
  --- `json` prints a JSON object per bench in place of the table; nil for a run that times nothing.
  mut bench?: test.BenchAsk
  --- Whether `--fuzz-deep` asks for a deep fuzz run, of only the fuzz properties it selects.
  mut fuzz_deep?: boolean
  --- The case `FUZZ_CASE` names, which some property must check; nil where it is unset.
  mut fuzz_case?: string
  --- Whether the run prints the tests it chooses and runs none (`--list`).
  mut list?: boolean
  --- What holds the lines a quiet run says (`--quiet`), nil for any other.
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
  --- What asking whether a worker can be sandboxed came to, or nil where
  --- the run was told not to ask ([`require_of_host`] asks then, if a
  --- module needs it).
  mut sandbox_answer?: test_sandbox_probe.Answer
  --- The requirements this run's leg promises (COSMIC_TEST_PROMISES), and
  --- the leg's name (COSMIC_TEST_LEG, "" where none is given): the run
  --- fails a module for lacking one ([`require_of_host`]). None where the run is
  --- neither held nor a leg's.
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
    log:say("test: removed the checkout of a compare against a commit (--against) that no compare used for " ..
        "thirty days")
  end
  for _, line in ipairs(report.troubles) do
    log:complain("test: pruning build directories: " .. line)
  end
end

--- Removes the cores the launcher keeps that no start has used for thirty days ([`internal.build.launcher_cores`]),
--- from the cache this program's own core runs from, saying so when it removes any. It fails no run.
local function prune_cores()
  local core, _ = sys.core_path()
  -- A core run from elsewhere, as a raw one of a build is, names no cache to look in.
  if core == nil or Fs.basename(core):find("^core%-") == nil then return end
  local removed = launcher_cores.retire(Fs.dirname(core), Fs.basename(core), Clock.now_ns() // Clock.seconds(1))
  if #removed > 0 then
    log:say("test: removed " .. plural.count(#removed, "cached core") .. " no start used for thirty days")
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

--- The checkout taken: its rebuild lock held, its working database
--- opened and staged, and a stale tool rebuilt. The exit code to stop
--- with, or nil to go on.
local function hold_checkout(ctx: Run): integer?
  local root = assert(ctx.root)
  -- One run per checkout at a time: this one holds the rebuild lock to
  -- its end, and one that finds another holding it waits for it, so
  -- two never write or sweep one another's closure stores, verdicts or
  -- projection. Taken before the working database is opened, since the
  -- holder may be waiting for that. A run a rebuild of the tool
  -- re-enters takes it again, the exec having let it go.
  local _, lock_trouble = rebuild_lock.hold(root, "test", "test")
  if lock_trouble ~= "" then
    log:complain("test: " .. lock_trouble)
    return 5
  end
  local began = Clock.monotonic_ns()
  ctx.started = began
  local deadline_s = assert(ctx.limits).deadline_s
  if deadline_s ~= nil then assert(ctx.limits).deadline_ns = began + Clock.seconds(deadline_s) end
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
    local _, _ = work.close(handle)
    log:complain("test: " .. stage_trouble)
    return 5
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
  -- Read here, just after the guard found the binary to be of the tree's staged text: an edit made while the tests run
  -- is not in the core whose lines they hit. A test of the runner, whose tree has no guard, stands a project in for
  -- cosmic's tree by copying the core's C under core/ (internal/build/sandboxed_verdicts_test.tl).
  if standing.own or Env.read("COSMIC_TEST_DISPATCH_CHECK") == "1" then
    ctx.c_texts = c_functions.texts(root, Coverage.native_functions())
  end
  return nil
end

--- What the running binary is, which every verdict is keyed by: its
--- compiler, runtime, data tables and harness. The exit code to stop
--- with, or nil to go on.
local function read_identities(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Both identities are read before the project's database is attached
  -- ahead of the binary's: they name this binary, and a project's own
  -- projection carries the ones of whichever binary wrote it.
  local names = test_key.compiler_identity(ctx.own_tree == true)
  ctx.tool, ctx.compiled_by = names.tool, names.compiled_by
  local runtime, runtime_trouble = test_key.runtime_of()
  if runtime == nil then
    local _, _ = work.close(handle)
    log:complain("test: " .. runtime_trouble)
    return 5
  end
  ctx.identity, ctx.runtime = runtime.identity, runtime.runtime
  local harness, harness_trouble = test_key.binary_harness()
  if harness == nil then
    local _, _ = work.close(handle)
    log:complain("test: the running binary's test harness: " .. harness_trouble)
    return 5
  end
  ctx.harness = harness
  -- A checked run's modules carry checks, which no tool may be made of
  -- nor the tree's own projection hold: it writes its projection aside.
  ctx.database = handle.dir .. (if ctx.checks == true then "/cosmic.checked.db" else "/cosmic.db" end)
  return nil
end

--- Whether the workers are sandboxed, which the runtime the keys hold
--- says. The exit code to stop with, or nil to go on.
local function choose_sandbox(ctx: Run): integer?
  local handle = assert(ctx.handle)
  local sandbox_mode = ctx.sandbox_mode
  -- A leg's run (COSMIC_TEST_LEG) reads the promises whether or not it is
  -- held: the macOS leg has no sandbox to hold its run to, and what it lost would
  -- otherwise be a skip no one reads. Any other run that is not held leaves
  -- them, since a project may set COSMIC_TEST_PROMISES for another reason.
  local promises: {string} = {}
  ctx.held = sandbox_mode == "on" or Env.read("COSMIC_CI_REQUIRE_SANDBOX") == "1"
  local leg = Env.read("COSMIC_TEST_LEG") or ""
  if ctx.held == true or leg ~= "" then
    local read, promises_trouble = host_names.read_promises(Env.read("COSMIC_TEST_PROMISES") or "")
    if read == nil then
      local _, _ = work.close(handle)
      log:complain("test: COSMIC_TEST_PROMISES: " .. promises_trouble)
      return 5
    end
    if #read.unknown > 0 then
      log:say("test: COSMIC_TEST_PROMISES: left out " .. table.concat(read.unknown, ", ") ..
          ", which this cosmic does not know and no module it runs can require")
    end
    promises = read.names
  end
  ctx.promises, ctx.leg = promises, leg
  -- Each worker runs sandboxed where the kernel can sandbox one, unless
  -- the switch turns it off. Either way each test is keyed by what it
  -- declares; unsandboxed, the run trusts that where a sandboxed run
  -- elsewhere enforces it. A verdict reached sandboxed is kept apart
  -- from one reached without, by a runtime of its own, so neither
  -- stands for the other. An unsandboxed run shares its verdicts only
  -- through a file COSMIC_VERDICT_CACHE names ([`shared_verdicts.chosen`]):
  -- no sandbox held what its tests read, so what it reached is another
  -- checkout's to stand on only where both were asked to.
  local unenforced = "each test is keyed by what it declares, which nothing holds it to"
  local sandboxed, sandbox_summary = false, ""
  -- A run started, however deep, in a worker a Landlock ruleset holds
  -- can sandbox none of its own, whose roots are made of mounts: it
  -- fails, naming what lets that worker's test nest one, rather than
  -- run them unsandboxed and pass having confined nothing.
  local holder = Env.read(confine.held_variable)
  if sandbox_mode ~= "off" and holder ~= nil and holder ~= "" then
    local _, _ = work.close(handle)
    log:complain("test: this run was started in " .. holder .. "'s worker, which a " ..
        "Landlock ruleset holds, under which the kernel refuses every mount, and so every " ..
        "worker's sandbox: declare the grant { calls = \"nest\" } in its Test.policy, or start the run with " ..
        test_sandbox.switch .. "=0")
    return 5
  end
  if sandbox_mode ~= "off" then
    local answer = sandbox_here()
    ctx.sandbox_answer = answer
    local why = answer.why
    sandboxed = answer.ok
    if answer.broken then
      -- Neither a limit of the host nor a sandbox: a run that went on
      -- unsandboxed would pass having confined nothing.
      local _, _ = work.close(handle)
      log:complain("test: the probe of whether workers can be sandboxed failed: " .. why)
      return 5
    end
    if sandboxed then
      ctx.runtime = test_key.sandboxed_runtime(assert(ctx.runtime), assert(ctx.harness).modules)
      sandbox_summary = "; sandboxed, under a policy"
      log:say("test: sandbox: each worker is held to its inputs, the tree at " ..
          test_sandbox.tree)
    else
      -- A run held to sandboxing fails where no worker can be, rather than
      -- run them without and pass having confined nothing.
      local held = if sandbox_mode == "on" then test_sandbox.switch .. "=1" elseif
        Env.read("COSMIC_CI_REQUIRE_SANDBOX") == "1" then "COSMIC_CI_REQUIRE_SANDBOX=1" else nil end
      if held ~= nil then
        local _, _ = work.close(handle)
        log:complain("test: " .. held .. ", but no worker can be sandboxed here: " .. why)
        return 5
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
  -- What names what a run says of its keys: the sandbox's, or, with no
  -- sandbox, the declarations'.
  ctx.keying = if sandboxed then "test: sandbox: " else "test: declared: " end
  return nil
end

--- The modules of `modules` whose tests a selector may choose. A fixture of the CI driver runs only where the driver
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

--- What says which modules a checked run compiles with its checks: those the tests its selectors choose may load
--- ([`internal.build.checked_reach`]). Nil, for every module, where the run is not checked or no selector narrows it.
local function checks_wanted(ctx: Run): importer.Wanted?
  local asked = assert(ctx.selectors)
  if ctx.checks ~= true or #asked == 0 then return nil end
  return function(db: Sqlite.Handle, modules: {Module}): {string:boolean}?, string
    local testy = testable(ctx, modules)
    local selectors = TestSelection.by_name(asked, modules, testy, {}, assert(ctx.root)) or asked
    local index = TestSelection.index(selectors)
    local chosen: mut {Module} = {}
    for _, m in ipairs(testy) do
      if #TestSelection.matching(index, m.path, m.file) > 0 then chosen[#chosen + 1] = m end
    end
    return checked_reach.of(db, modules, chosen)
  end
end

--- The tree compiled into the working database and its build said.
--- Where nothing a build reads has moved since the last whole build
--- ([`run_stamp.holds`]), the plan and the projection it left stand and
--- nothing is derived, compiled or written. A checked run always builds:
--- the stamp is of the unchecked projection.
--- The exit code to stop with, or nil to go on.
local function build_tree(ctx: Run): integer?
  local handle, staged, started = assert(ctx.handle), assert(ctx.staged), assert(ctx.started)
  local tool, database = GrammarMode.tool(assert(ctx.tool)), assert(ctx.database)
  local root, own = assert(ctx.root), ctx.own_tree == true
  local result: importer.Result? = nil
  if ctx.checks ~= true then
    local key = run_stamp.key(handle.db, root, own, tool, run_stamp.whole)
    if key ~= nil and run_stamp.holds(handle.dir, key, run_stamp.whole, database) then
      result = importer.last_build(handle.db, tool)
    end
  end
  if result ~= nil then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, result.cached, "PASS")
    -- The stage's rows are committed here, as a build's write commits them.
    local committed, commit_trouble = work.commit(handle)
    if not committed then
      local _, _ = work.close(handle)
      log:complain("test: " .. commit_trouble)
      return 5
    end
  else
    local outcome = importer.telling()
    local compiled, compile_trouble = importer.compile(handle, tool, false, shared_compiles.for_build(), ctx.checks, nil,
      outcome, checks_wanted(ctx))
    if compiled == nil then
      local _, _ = work.record(handle, clock.elapsed_ms(started), staged, 0, 0, "FAIL")
      local _, _ = work.close(handle)
      log:complain("test: " .. compile_trouble)
      return if outcome.refused then exit_status.uncompiled else 5 end
    end
    local written, write_trouble = writer.write_result(handle, database, compiled)
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, compiled.compiled,
      compiled.cached, if written then "PASS" else "FAIL" end)
    if not written then
      local _, _ = work.close(handle)
      log:complain("test: " .. write_trouble)
      return 5
    end
    -- Keyed over the plan this build made, as a lookup's build keys its own ([`internal.build.rebuild`]).
    local signed = writer.signed()
    if ctx.checks ~= true and signed.signature ~= "" and #compiled.left_out == 0 and #compiled.refused == 0 then
      local key = run_stamp.key_of(tool, run_stamp.whole, signed.rows, signed.links)
      if key ~= nil then run_stamp.mark(handle.dir, key, run_stamp.whole, signed.signature) end
    end
    result = compiled
  end
  ctx.result = result
  local parses = result.parses
  log:say(test_report.build({ modules = #result.modules, compiled = result.compiled,
    cached = result.cached, shared = result.shared, parsed = parses.parsed,
    shared_parses = parses.shared, files = staged.files, read = staged.read },
    clock.took(started)))
  return nil
end

--- The tests a selected module runs. The selection sets a module's entry
--- of `selected_tests` whenever it keeps the module, and drops both together.
local function chosen_tests(selected_tests: {string:{string}}, m: Module): {string}
  return (assert(selected_tests[m.path], "a selected module has an entry in selected_tests"))
end

--- The tests the selectors and the shard choose, each selector held to
--- matching one. The exit code to stop with, or nil to go on.
local function select_tests(ctx: Run): integer?
  local result, shard = assert(ctx.result), ctx.shard
  local testy = testable(ctx, result.modules)
  local asked = assert(ctx.selectors)
  local by_name = TestSelection.by_name(asked, result.modules, testy, result.refused, assert(ctx.root))
  local selectors = by_name or asked
  ctx.selectors = selectors
  ctx.judged_by = if by_name ~= nil then {} else asked end
  -- Each selector must match a test module on its own: one mistyped
  -- among good ones would otherwise narrow the run without a word, and
  -- one naming a test must find it there.
  local selected_modules: mut {Module} = {}
  -- The tests each selected module runs, by its module name.
  local selected_tests: mut {string:{string}} = {}
  local matched: mut {string:boolean} = {}
  local found: mut {string:boolean} = {}
  -- The module each selector matched, for a named test it lacks.
  local module_of: mut {string:Module} = {}
  local index = TestSelection.index(selectors)
  for _, m in ipairs(testy) do
    local matching = TestSelection.matching(index, m.path, m.file)
    for _, one in ipairs(matching) do
      matched[one.selector] = true
      module_of[one.selector] = m
      -- A test module with no test, once named, matches and has nothing to run: it is not a missing module.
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
      -- A module the compile refused (the new checker's) has no tests to match: its refusals say why, those it rests
      -- on first.
      local explained = TestSelection.explained(result.refused, result.refusal_roots or {}, unmatched)
      local refused = explained.matched
      local absent: mut {string} = {}
      for _, selector in ipairs(unmatched) do
        if refused[selector] ~= true then absent[#absent + 1] = selector end
      end
      if #absent > 0 then
        log:complain(TestSelection.unmatched(absent, assert(ctx.root), testy))
      end
      for _, line in ipairs(explained.lines) do
        log:complain(line)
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
  -- A share of the chosen tests (`--shard`), dealt over all of them
  -- ([`internal.build.test_selection`]'s `dealt`): the other shares, run elsewhere, run the rest.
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
  -- Whether this run chose every test of the tree: what only the whole
  -- suite covers is checked on such a run alone. A deep fuzz run or a
  -- bench run of the tree chooses only its fuzz properties or benches,
  -- so it is none (fuzz.yml's run failed on every C function the rest
  -- of the suite enters).
  ctx.whole = #selectors == 0 and shard == nil and ctx.fuzz_deep ~= true and ctx.bench == nil
  -- A share of the whole suite writes the C functions its tests did not
  -- enter where COSMIC_TEST_UNENTERED names a file: a function no share
  -- entered is one the whole suite does not, which a join of every
  -- share's file finds (CI's merge queue, ci/unentered.tl).
  local unentered_out = Env.read("COSMIC_TEST_UNENTERED") or ""
  ctx.unentered_out = if shard ~= nil and #selectors == 0 and unentered_out ~= "" then unentered_out else nil end
  -- Said after the sandbox, last on the summary line, whichever verdict.
  ctx.share_summary = if shard ~= nil then
    string.format("; shard %d of %d", shard.index, shard.count) else "" end
  return nil
end

--- The verdict transaction begun and what earlier runs left in the
--- records read. The exit code to stop with, or nil to go on.
local function open_records(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Every verdict and every coverage row of this run lands together.
  local begun, begin_trouble = work.begin(handle)
  if not begun then
    local _, _ = work.close(handle)
    log:complain("test: " .. begin_trouble)
    return 5
  end
  local records_path = handle.dir .. "/build.db"
  local records = handle.db
  ctx.records_path, ctx.records = records_path, records
  local previous, previous_trouble = previous_runs(records)
  if previous == nil then
    local _, _ = work.rollback(handle)
    local _, _ = work.close(handle)
    log:complain("test: " .. records_path .. ": " .. previous_trouble)
    return 5
  end
  ctx.previous = previous
  local verdicts, verdicts_trouble = test_key.known_verdicts(records)
  if verdicts == nil then
    local _, _ = work.rollback(handle)
    local _, _ = work.close(handle)
    log:complain("test: " .. records_path .. ": " .. verdicts_trouble)
    return 5
  end
  ctx.verdicts = verdicts
  local epoch, epoch_trouble = test_key.epoch_of()
  if epoch == nil then
    local _, _ = work.rollback(handle)
    local _, _ = work.close(handle)
    log:complain("test: " .. epoch_trouble)
    return 5
  end
  ctx.epoch = epoch
  ctx.credited = {}
  return nil
end

--- The recording every test's outcome is kept in, with the tallies and
--- coverage it reports, and the verdicts shared with other checkouts
--- opened where they are used.
local function make_recording(ctx: Run)
  local handle, records = assert(ctx.handle), assert(ctx.records)
  local limits, harness = assert(ctx.limits), assert(ctx.harness)
  ctx.tally = { ran = 0, cached = 0, shared = 0, every = 0,
    skipped = 0, unchecked = 0, na = 0 }
  local tally = assert(ctx.tally)
  local failures: mut {string} = {}
  local errors: mut {string} = {}
  ctx.failures, ctx.errors = failures, errors
  -- Every hit line of the run, and each test's own, which is what lets
  -- a later run credit a standing verdict's lines to it by name.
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
    -- What every key holds of the harness and the runtime, which
    -- [`test_key.begin`] sets below and is the only code that does.
    runtime = "", sandbox = false, epoch = "", timeout_ns = 0, slowdown = 1, store_salt = "", carried = {},
    run_at_ns = ctx.run_at_ns, run = handle.run, profile = ctx.profile,
    bench = if ask ~= nil then tostring(ask.target_ns) .. " " .. tostring(ask.rounds) else nil end,
    timings = if ask ~= nil then {} else nil end,
    checks = ctx.checks == true, files = {}, violations = {}, violation_order = {}, violation_tests = {},
    violations_dropped = 0, fact_wraps = assert(ctx.result).fact_wraps,
    parameter_checks = assert(ctx.result).parameter_checks, modules_unchecked = modules_unchecked, violation_met = {}, violators = {}, violator_ns = {},
    ran_ns = {}, ran_times = {}, failures = failures, errors = errors, outputs = {}, reruns = {},
    show_output = ctx.show_output == true, shown = {}, printed = 0,
    failed = {}, skips = {}, unchecked = {}, deliberate = {}, stopped = {}, cases_checked = 0, cases_skipped = {}, held = ctx.held == true, promises = ctx.promises or {}, leg = ctx.leg or "", nas = {}, unmet = {}, answered = {},
    taking = { hits = hits, unowned = unowned, identities = TestHits.identities(assert(ctx.result).modules), folded = {},
      unplaced = {} },
    by_test = by_test, packed_by_test = {}, stale = {}, timed = false, own_tree = ctx.own_tree == true, c_texts = ctx.c_texts,
    tally = tally, not_run = 0,
    owed = { kept = {}, used = {}, failed = {}, stores = {} }, shared_keys = {},
    consult_shared = ctx.consult == true,
    accept_foreign = ctx.accept_foreign == true and ctx.consult == true and ctx.sandboxed == true,
    origin = checkout_id(records, assert(ctx_root), ctx.run_at_ns),
    views = {}, caches = {}, unkeyed = {},
    forbiddable = {},
    closure_sets = {}, plans = {}, loads_taken = {}, shared_folded = {}, type_only = {}, declared_modules = {},
    instruction_lines = {}, defined_lines = {},
    closures = {}, tree_names = {}, effective = {},
    stores = {}, built = {}, store_digests = {}, store_kept = {}, store_names = {},
    store_bases = {}, store_owns = {}, store_bare = {}, store_mismatched = {}, sealed = {},
    sealed_written = 0, sealed_bytes = 0, sealed_ns = 0, sealed_reused = 0, sealed_reused_bytes = 0,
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
  -- The verdicts every checkout of the tree shares: one that stands
  -- here, run where another checkout reached it, is not run again.
  -- Without them the run goes on, and says so unless it was asked not
  -- to use them. An unsandboxed run reads and writes them only where
  -- COSMIC_VERDICT_CACHE names them (see [`choose_sandbox`]).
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

--- What every test's key is made of, read once before any test is
--- keyed ([`test_key.gather`]). The exit code to stop with, or nil to go
--- on.
local function gather_key_inputs(ctx: Run): integer?
  local handle = assert(ctx.handle)
  local rec = assert(ctx.rec)
  local trouble = test_key.gather(rec, {
    records = assert(ctx.records), records_path = assert(ctx.records_path),
    modules = assert(ctx.result).modules, selected = assert(ctx.selected_modules),
    whole = ctx.whole == true,
    database = assert(ctx.database), root = assert(ctx.root), own_tree = ctx.own_tree == true,
    identity = assert(ctx.identity), tool = assert(ctx.tool),
    compiled_by = assert(ctx.compiled_by),
    checks = ctx.checks == true,
  })
  if trouble ~= nil then
    local _, _ = work.rollback(handle)
    local _, _ = work.close(handle)
    log:complain("test: " .. trouble)
    return 5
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
              "without its checks: internal.build.checked_reach does not follow what reaches it; a run of the whole " ..
              "tree compiles every module with them")
          return 1
        end
      end
    end
  end
  return nil
end

--- Asks the host, once, for every requirement the selected modules declare
--- ([`test_key.ask_host`]), before any worker starts, and then, for a
--- whole run of cosmic's own tree, for what C coverage needs of it. A
--- leg's run and a held one ([`choose_sandbox`]) fail a module for an n/a or a
--- skip of a requirement the leg promises (COSMIC_TEST_PROMISES,
--- COSMIC_TEST_LEG).
--- The exit code to stop with, or nil to go on.
local function require_of_host(ctx: Run): integer?
  local rec = assert(ctx.rec)
  local host = test_key.ask_host(rec, assert(ctx.selected_modules), function(): host_requires.Sandbox
    local answer = ctx.sandbox_answer or sandbox_here()
    ctx.sandbox_answer = answer
    return { ok = answer.ok, why = answer.why, broken = answer.broken }
  end, ctx.promises or {}, ctx.leg or "", ctx.sandboxed == true, function(): string?, string
    return c_check.worker_zig(assert(ctx.root), Env.all(), ctx.sandboxed == true)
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

--- Settles the test `id` of a module whose requirements are not all
--- present ([`require_of_host`]) without starting a worker or keying it,
--- and keeps no verdict: a refused name fails it, an absence this host has
--- skips it, and one the platform never lacks marks it not applicable.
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

--- Each selected test keyed and looked up: a test whose verdict stands,
--- here or in another checkout, is credited or shared, and the rest
--- become the run's jobs. What the keys are made of and how many were
--- looked up is said.
local function look_up_verdicts(ctx: Run)
  local rec, selected_modules = assert(ctx.rec), assert(ctx.selected_modules)
  local selected_tests = assert(ctx.selected_tests)
  local verdicts, forced, consult, keying = assert(ctx.verdicts), ctx.forced, ctx.consult, assert(ctx.keying)
  local previous, credited, sandboxed = assert(ctx.previous), assert(ctx.credited), ctx.sandboxed
  local jobs: mut {Job} = {}
  ctx.jobs = jobs
  -- The tests looked up in the shared cache, and whether any was found:
  -- where none was, `unmatched` says why.
  local looked: mut {string:boolean} = {}
  local keyed_count, looked_count, found_count, ran_here = 0, 0, 0, 0
  -- The closure stores keying will write, written in copies of this process first, one on each processor.
  local keyable: mut {Module} = {}
  for _, m in ipairs(selected_modules) do
    if rec.unmet[m.path] == nil and #chosen_tests(selected_tests, m) > 0 then
      keyable[#keyable + 1] = m
    end
  end
  test_key.write_stores(rec, keyable)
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
          rec.shared_keys[assert(key)] = key
          stand(rec, credited, m, name, id, found)
        else
          share(rec, m, name, id, found)
        end
      end
    end
  end
  -- The digests the run's keys hold, which each row it keeps in the
  -- shared cache is stamped with ([`shared_verdicts.settle`]): made only
  -- where there is a cache to stamp or a census to say.
  local census_asked = ctx.census
  local parts: mut {{string}} = {}
  if rec.shared ~= nil or census_asked == true then
    parts = {
      -- As ci/host_id.tl names CI's verdict cache.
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
    -- What every closure store holds alike, by its bytes, which the key
    -- of every test whose module does not declare `store` holds within
    -- its store's digest: named so a run whose stores all moved says
    -- so rather than leaving it to the parts beside it.
    if rec.base_store ~= nil then
      table.insert(parts, { "store", test_key.base_store_digest(rec):sub(1, 12) })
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
    -- Last, so the parts above keep their places: the identity itself,
    -- which a gathering run keys other hosts' verdicts by
    -- ([`shared_verdicts.hosts_like`]), and the rest of it that is no
    -- feature.
    table.insert(parts, { "host identity", assert(rec.host) })
    table.insert(parts, { "host rest", assert(rec.host_rest) })
    rec.owed.parts = shared_verdicts.named(parts)
  end
  -- In a fresh checkout (as CI's is), where every keyed test was looked
  -- up in the shared cache, none ever ran or stood here, and none was
  -- found though the cache holds rows, say what every key holds, so two
  -- runs' lines say which part moved. An edit in a checkout says
  -- nothing: what it moved ran here before.
  -- Under `--census` (as CI's checked suite is, in a checkout the local
  -- suite already ran in), say it wherever none was found, and say the
  -- parts alone wherever the line would not be said. Then say the key
  -- parts the cache's rows name, as this run found them, so a report
  -- tells whether its own were among what CI restored
  -- (ci/report.tl's `qualify`).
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
  test_key.close_keying(rec, assert(ctx.records), #jobs > 0)
  local tests = 0
  for _, m in ipairs(selected_modules) do
    if rec.unmet[m.path] == nil then tests = tests + #chosen_tests(selected_tests, m) end
  end
  -- Workers that would run on a sealed database but run the whole
  -- program, as this one is no portable artifact to take its database from.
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
        "database of their closure: this program is no portable artifact")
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

--- What takes out the directory of a run's sealed databases when the scope
--- it is closed in ends, an error escaping it included ([`execute`]).
local class Removal
  rec: Recording

  function __close(self)
    test_key.drop_sealing(self.rec)
  end
end

--- Rolls back what `rec`'s run wrote and closes `handle`, keeping what its failed tests disprove: a tombstone for the
--- key of each, and no row of what each read when it last passed, which the rollback brings back and a later run whose
--- key moved would stand on. False and why where they are not kept.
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

--- An incomplete run contributes no passes or coverage, but its completed
--- failures disprove old passes. Keep only what they do ([`discard_run`]) after rolling
--- back the run, and remove only their keys from the shared cache.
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

--- The jobs run. The exit code to stop with, or nil to go on: 130 once
--- a signal has cancelled the run.
local function execute(ctx: Run): integer?
  local rec, jobs = assert(ctx.rec), assert(ctx.jobs)
  if #jobs > 0 then
    -- Nil only where the guard cannot be had (no descriptor left for
    -- its pipe): the run then goes unguarded, a signal acting as it
    -- would.
    -- Whatever ends the run, an error escaping it included, takes out
    -- the directory of its sealed databases.
    local _removing <close>: Removal = { rec = rec }
    local opened, _ = Signal.guard()
    if opened == nil then
      run_jobs(rec, jobs, assert(ctx.limits), nil, ctx.bail, ctx.spent)
    else
      -- A signal the guard caught ends this process when it closes,
      -- once the run is aborted; under a guard of its caller's (test's
      -- `run` called in-process), it is left to that one.
      local guard <close> = opened
      if run_jobs(rec, jobs, assert(ctx.limits), guard, ctx.bail, ctx.spent) ~= 0 then
        cancel_records(ctx)
        -- A test that failed before the signal keeps its directory,
        -- named as a finished run's report names it: the failures on
        -- stdout, as there (stderr for a quiet run), and the errors and the cancellation on stderr.
        say_failures(rec, assert(ctx.failures))
        for _, line in ipairs(assert(ctx.errors)) do
          log:complain("test: ERROR  " .. line)
        end
        -- The guard ends the process as it closes, before a hold of the run's would.
        local held = ctx.held_lines
        if held ~= nil then held:release() end
        log:complain("test: cancelled; every running test was ended")
        return 130
      end
    end
  else
    say_observed(rec)
  end
  return nil
end

--- The violation `key` of `rec.violation_order` names. [`take_violations`]
--- records a key in `violation_order` and `violation_tests` only as it
--- records the violation itself.
local function violation_of(rec: Recording, key: string): worker.Violation
  return (assert(rec.violations[key], "a key of violation_order has a violation"))
end

--- Keeps what a checked run's workers reported in the working database's
--- `type_violations`, one row to a distinct violation, replacing the last
--- checked run's: the table holds the latest report, which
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

--- The violations a checked run met, as [`type_violations`] reads them.
local function library_violation(rec: Recording): string
  local rows: mut {type_violations.Row} = {}
  for _, key in ipairs(rec.violation_order) do
    local met = assert(rec.violations[key])
    rows[#rows + 1] = { kind = met.kind, at = met.at, target = met.target, declared = met.declared,
      actual = met.actual, test = assert(rec.violation_tests[key]) }
  end
  return type_violations.library(rows)
end

--- The most violations a checked run lists beneath its summary.
local SAMPLE_VIOLATIONS <const> = 10

--- A checked run's report of the values that crossed a typed boundary as a
--- kind its declared type does not admit: how many, at how many distinct
--- places and boundaries, and the commonest. A parameter declared under
--- "cosmic/" fails the test that met it when the hook meets it
--- ([`internal.build.test_worker`]); this reports it, and every other row, and
--- changes no verdict itself.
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
  log:say(string.format("test: run-time types: %s, %d distinct, at %s (a parameter declared under cosmic/, " ..
      "or a return, a field write or a local in its code outside a test, fails the test that meets it; the rest are reported only)%s; all of them: cosmic sql --build 'SELECT * FROM " ..
      "type_violations'",
    plural.count(total, "violation"), distinct, plural.count(places, "place"),
    if rec.violations_dropped > 0 then string.format("; %s more went unrecorded",
      plural.count(rec.violations_dropped, "kind")) else "" end))
  log:say(string.format("test: run-time types: %s and %s written in the compile%s; %s stood on checked verdicts",
    plural.count(rec.fact_wraps, "fact wrap"), plural.count(rec.parameter_checks, "parameter check"),
    if rec.modules_unchecked > 0 then " (none in " .. plural.count(rec.modules_unchecked, "module") ..
        " these tests do not load)" else "" end,
    plural.count(rec.tally.cached, "test")))
  local tests, seconds = 0, 0
  for id, _ in pairs(rec.violators) do
    tests = tests + 1
    seconds = seconds + (rec.violator_ns[id] or 0)
  end
  if tests > 0 then
    log:say(string.format("test: run-time types: %s met one (%.1f s), which never stand on a checked verdict; " ..
        "cosmic sql --build 'SELECT * FROM type_violation_tests'", plural.count(tests, "test"), seconds / 1e9))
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

--- The executable lines of each file the snapshot of `coverage` that `run_at_ns` wrote holds, and how
--- many were hit: the figures a per-file floor holds the run to. A standing
--- verdict's lines are among them (`credit_hits` of [`internal.build.test_hits`]), so a run that stood
--- entirely on verdicts has the same figures as the runs that earned them,
--- but for a module whose lines have moved since (`stale`).
local function file_lines(handle: Sqlite.Handle, run_at_ns: integer): {test_report.FileLines}?, string
  local rows, trouble = handle:rows(
    "SELECT path, count(*), sum(hit) FROM coverage WHERE ran_at_ns = ?1 GROUP BY path",
    { { integer = run_at_ns } })
  if rows == nil then return nil, tostring(trouble) end
  local files: mut {test_report.FileLines} = {}
  for _, row in ipairs(rows) do
    files[#files + 1] = { path = row:text(1), lines = row:integer(2),
      hit = row:integer(3) }
  end
  return files, ""
end

--- Writes which lines of the module `asked` names each chosen test reached, from the rows of the tests that ran and of
--- those that stood, or says why it could not: the program that asked then takes every test to reach them all.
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

--- What the finished tests leave: their coverage and the history and
--- digests kept, the working database closed and the shared cache
--- settled. Everything it meets goes in `errors`, never an exit.
local function settle(ctx: Run)
  -- TODO: hold off a signal until the run's records are committed. The guard of [`execute`] closed as the last test ended,
  -- so a signal here ends the process before the commit, and what a failed test read when it last passed stays kept.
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
  if rec.sealed_reused > 0 then
    log:say(string.format("%s%s copied from those kept (%s)", ctx.keying,
      plural.count(rec.sealed_reused, "sealed database"), plural.count(rec.sealed_reused_bytes, "byte")))
  end
  ctx.total = tally.ran + tally.cached + tally.na

  local credited, credit_trouble = TestHits.credit_hits(records, assert(ctx.credited), hits, rec.taking.identities, rec.stale,
    function(path: string): {integer}?, string return instruction_lines_of(rec, path) end, codes_of(rec))
  if credited == nil then
    errors[#errors + 1] = "coverage credit: " .. credit_trouble
  end
  local credit = credited or ""
  -- A row of a test that ran keeps none of the lines it could not place, so the run that ran it says so.
  for _, said in ipairs(TestHits.unplaced_errors(rec.taking.unplaced)) do
    errors[#errors + 1] = said
  end

  -- A case that no property checked is a typo or the wrong file: the run that passed checked nothing of it, and
  -- fails as a failing test does, the line counting as one failure in the summary's figures. A shard sees only its
  -- own share of the properties, so only a run of the whole selection is held to it.
  local case = ctx.fuzz_case
  if case ~= nil and ctx.shard == nil and #failures == 0 and rec.not_run == 0 then
    local unmatched = test_report.case_unmatched(case, rec.cases_checked, rec.cases_skipped)
    if unmatched ~= "" then failures[#failures + 1] = unmatched end
  end
  -- Every C function must be one some test enters, in this run or in
  -- the run whose verdict stands for it: a standing verdict's hits are
  -- among those credited to it just above. Only a whole run of cosmic's
  -- own tree settles that: a run of chosen tests says nothing about the
  -- rest, and another project's tests owe nothing to the C underneath
  -- them. Every core cosmic tests with observes its own C.
  local function_lines: mut {string} = {}
  ctx.function_lines = function_lines
  local functions = Coverage.native_functions()
  if rec.not_run > 0 and rec.stopped_by == "the deadline" then
    -- A run cut short by its deadline fails as a failing test does, whatever the tests it ran said; the line
    -- counts as one failure in the summary's figures.
    local late = string.format("the run passed its deadline of %s: %s not started",
      plural.count(assert(assert(ctx.limits).deadline_s), "second"), plural.count(rec.not_run, "test"))
    local slowest = test.slowest(rec.ran_ns, 10)
    if slowest ~= "" then
      late = late .. "; slowest it ran: " .. slowest .. "; every test's time: " .. times_query
    end
    failures[#failures + 1] = late
  end
  if ctx.own_tree == true and rec.not_run > 0 then
    -- The tests not started are the ones that would have entered some.
    function_lines[1] = string.format("test: C functions not checked: %s not run " ..
        "after %s", plural.count(rec.not_run, "test"), rec.stopped_by or "the first failure")
  elseif ctx.own_tree == true and ctx.whole == true and #functions > 0 then
    -- A host whose name cannot be had is held to every function.
    local names, uname_trouble = sys.uname()
    if names == nil then errors[#errors + 1] = "uname: " .. uname_trouble end
    local entered = c_functions.tally(functions, hits, c_functions.sources(ctx.c_texts or {}),
      if names ~= nil then names.sysname else nil end, ctx.c_unavailable)
    for _, key in ipairs(entered.unentered) do
      failures[#failures + 1] = key .. ": a C function no test enters"
    end
    function_lines[1] = string.format("test: C functions %d/%d entered by a test (%d exempt, %d unavailable)",
      entered.entered, entered.total - entered.exempted - #entered.unavailable,
      entered.exempted, #entered.unavailable)
    for _, why in ipairs(entered.unavailable) do
      function_lines[#function_lines + 1] = "test: C function SKIP " .. why
    end
    -- An exemption a test entered is one this core no longer needs. The
    -- other core may still need it, so it is named here, never failed.
    if #entered.stale > 0 then
      table.insert(function_lines, "test: C exemptions a test entered on this core: " ..
          table.concat(entered.stale, ", "))
    end
  elseif ctx.own_tree == true and ctx.unentered_out ~= nil and #functions > 0 then
    -- A share's tests enter only some of them: it writes the ones they
    -- did not, and a join of every share's file fails for any function
    -- in all of them.
    local this_share = assert(ctx.shard)
    local names, uname_trouble = sys.uname()
    if names == nil then errors[#errors + 1] = "uname: " .. uname_trouble end
    local entered = c_functions.tally(functions, hits, c_functions.sources(ctx.c_texts or {}),
      if names ~= nil then names.sysname else nil end, ctx.c_unavailable)
    local out = assert(ctx.unentered_out)
    local listed = c_functions.share_list(this_share.index, this_share.count, entered)
    local wrote, write_trouble = Fs.write(out, listed)
    if not wrote then
      local said = "C functions: " .. out .. ": " .. tostring(write_trouble)
      errors[#errors + 1] = said
    end
    function_lines[1] = string.format("test: C functions %d/%d entered by shard %d of %d; " ..
        "the %s it did not enter are in %s, for the join of every share",
      entered.entered, entered.total - entered.exempted - #entered.unavailable, this_share.index, this_share.count,
      plural.count(#entered.unentered, "function"), out)
  elseif ctx.own_tree == true and #assert(ctx.selectors) == 0 and #functions > 0 and ctx.shard == nil then
    function_lines[1] = "test: C functions not checked: " ..
      (if ctx.fuzz_deep == true then "a deep fuzz run" else "a bench run" end) ..
      " runs only part of the suite, and only a whole run enters every one"
  elseif ctx.own_tree == true and #assert(ctx.selectors) == 0 and #functions > 0 then
    -- A share's tests enter only some of them; a whole run, which CI's
    -- merge queue makes on every leg, holds the core to all of them.
    function_lines[1] = string.format("test: C functions not checked: shard %d of %d " ..
        "runs part of the suite, and only a whole run enters every one",
      assert(ctx.shard).index, assert(ctx.shard).count)
  end

  -- Where every test stood here, the lines hit are those credited, so the snapshot follows from the credit's key, which
  -- holds each module's text, from the core, whose C lines are among them, and from the tool that says which lines are
  -- executable: the newest, where it is of the same, stands for this run's.
  local by_test = assert(ctx.by_test)
  local snapshot_key = if credit ~= "" and tally.ran == 0 and next(by_test) == nil then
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
    -- The hook raises at the first violation of a parameter of cosmic/, which a `pcall` in the code under test can
    -- swallow: the run fails all the same.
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
  -- What a sandboxed run hashed, for the next to look up by `lstat`.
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
  -- What this run reached is the shared cache's too, whether or not
  -- this checkout's own records took it: a passing verdict is one
  -- whatever went wrong with keeping it here.
  local shared = rec.shared
  if shared ~= nil then
    local settled, settle_trouble = shared_verdicts.settle(shared, rec.origin, rec.owed,
      Clock.now_ns())
    shared_verdicts.close(shared)
    if not settled then
      log:complain("test: shared verdicts: " .. shared.path .. ": " .. settle_trouble)
    end
  end

  -- A module [`importer.compile`] refused ran no tests at all; every
  -- other module still compiled and ran above, so this only turns the
  -- overall verdict to FAIL, counting one failure per refusal, rather
  -- than aborting the whole run the way an unrelated compile error still
  -- does. They are said ahead of the failures, the diagnostics the
  -- others rest on first ([`report`]).
  ctx.refusals = TestSelection.refusals_of(result.refused, assert(ctx.judged_by))
  ctx.cascade = TestSelection.cascade(result.refused, result.refusal_roots or {}, assert(ctx.judged_by))

  ctx.cov_line = test_report.coverage(cov_hit, cov_total, ctx.floors, rec.stale)
end

--- Says each place the run's coverage fell short of its floors.
local function say_shortfall(ctx: Run)
  local shortfall = ctx.shortfall
  if shortfall == nil then return end
  for _, line in ipairs(shortfall.lines) do
    log:say(line)
  end
end

--- What the run's summary line adds for a floor not met, after a "; ", or "".
local function floor_clause(ctx: Run): string
  local shortfall = ctx.shortfall
  if shortfall == nil or shortfall.clause == "" then return "" end
  return "; " .. shortfall.clause
end

--- The source files the modules of a round's benches load.
local record BenchFiles
  --- The sha256 of each, by its path from the root.
  files: {string: string}
  --- Those each test file loads, sorted.
  loads: {string: {string}}
end

--- The source files the modules of the benches `names` load: each bench's module's import closure
--- ([`State.Recording`]'s `closures`), a module made of another file (a guide's example, a template) by the file it is
--- made of. A file that cannot be read now is left out.
local function bench_files(ctx: Run, names: {string}): BenchFiles
  local by_path: mut {string: Module} = {}
  local by_file: mut {string: Module} = {}
  for _, m in ipairs(assert(ctx.result).modules) do
    by_path[m.path] = m
    by_file[m.file] = m
  end
  local root, closures = assert(ctx.root), assert(ctx.rec).closures
  local files: mut {string: string} = {}
  local loads: mut {string: {string}} = {}
  for _, name in ipairs(names) do
    local file = name:match("^(.+):[%w_]+$") or name
    local m = by_file[file]
    if m ~= nil and loads[file] == nil then
      local paths: mut {string} = {}
      for _, loaded in ipairs(closures[m.path] or { m.path }) do
        local other = by_path[loaded]
        if other ~= nil then
          if files[other.file] == nil then
            local whole = if other.file:sub(1, 1) == "/" then other.file else root .. "/" .. other.file end
            local sha, _ = Hash.hex_file("sha256", whole)
            if sha ~= nil then files[other.file] = sha end
          end
          if files[other.file] ~= nil then paths[#paths + 1] = other.file end
        end
      end
      table.sort(paths)
      loads[file] = paths
    end
  end
  return { files = files, loads = loads }
end

--- A bench run's result, on stdout, in the order of the benches' names: a line of each bench's fastest and median
--- ns per operation ([`Bench.line`]), or with `--json` a JSON object of each on a line of its own ([`Bench.record`]).
--- Each timed batch is kept in the results store ([`internal.build.results`]) as a round of one arm, "this", unless
--- COSMIC_TEST_BENCH_KEEP is "0": what failed to keep it, or "".
local function say_timings(ctx: Run): string
  local ask, timings = ctx.bench, assert(ctx.rec).timings
  if ask == nil or timings == nil then return "" end
  local kept: mut {results.Sample} = {}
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
    for rep, ns in ipairs(samples) do
      kept[#kept + 1] = { bench = name, rep = rep, ns_per_op = ns, n = timed.n, bytes = timed.bytes }
    end
  end
  if #lines > 0 then
    local _, _ = logger.out(table.concat(lines, "\n") .. "\n")
  end
  local handle = ctx.handle
  -- A child `--against` times keeps no round: the compare keeps its own.
  if #kept == 0 or handle == nil or Env.read("COSMIC_TEST_BENCH_KEEP") == "0" then return "" end
  local binary, binary_trouble = Proc.executable()
  if binary == nil then return "results: this cosmic's path: " .. tostring(binary_trouble) end
  local loaded = bench_files(ctx, names)
  local id, path = results.keep_in(handle.dir, results.keep_bench, { started_ns = ctx.run_at_ns,
    timing = { target_ms = ask.target_ns // 1000000, best_of = 0 },
    arms = { { name = "this", path = binary, samples = kept } }, files = loaded.files, loads = loaded.loads })
  if id == nil then return path end
  log:say("test: bench: kept round " .. id .. " in " .. path)
  return ""
end

--- Keeps the time of each test a run (not a bench run) ran in the results store ([`internal.build.results`]): a round
--- of one arm, "this", or "checked" for a checked run, so [`results.test_times`] finds a slow test across runs. A store
--- that cannot be written is said and is no failure of the run: the tests' verdicts stand without it.
local function keep_test_times(ctx: Run)
  local rec, handle = assert(ctx.rec), ctx.handle
  if ctx.bench ~= nil or handle == nil or #rec.ran_times == 0 then return end
  local binary, binary_trouble = Proc.executable()
  if binary == nil then
    log:complain("test: results: this cosmic's path: " .. tostring(binary_trouble))
    return
  end
  local id, trouble = results.keep_in(handle.dir, results.keep_tests, { started_ns = ctx.run_at_ns,
    arm = if ctx.checks == true then "checked" else "this" end, path = binary, times = rec.ran_times })
  if id == nil then log:complain("test: " .. trouble) end
end

--- The run's summary said, last on stdout, with the skips, failures and
--- errors that bear on it, and its exit code: 0 when every test passed.
local function report(ctx: Run): integer
  local rec, tally = assert(ctx.rec), assert(ctx.tally)
  local failures, errors = assert(ctx.failures), assert(ctx.errors)
  local total, started = assert(ctx.total), assert(ctx.started)
  local refused = assert(ctx.refusals)
  local unkept = say_timings(ctx)
  if unkept ~= "" then errors[#errors + 1] = unkept end
  keep_test_times(ctx)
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
      ran = tally.ran, cached = tally.cached, skipped = tally.skipped, unchecked = tally.unchecked, na = tally.na,
      every = tally.every, shared = tally.shared }
    local _, _ = log:say("test: " .. test_report.passed(counts,
      clock.took(started) .. assert(ctx.sandbox_summary) .. assert(ctx.share_summary) .. floor_clause(ctx)))
    -- A floor not met fails the run as a failing test does: status 1.
    if floor_clause(ctx) ~= "" then return 1 end
    -- A quiet run holds the lines above, and says one in their place; a run of no test says why there was none.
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
    say_failures(rec, cascade.roots)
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
  local _, _ = log:say("test: " .. test_report.failed(#failures + #refused, total + #refused,
    #errors, clock.took(started) .. assert(ctx.sandbox_summary) .. assert(ctx.share_summary) ..
      (if #errors == 0 then floor_clause(ctx) else "" end), rec.not_run, rec.stopped_by))
  -- A refused module outranks a failing test: the tests ran on a tree that did not compile. With no test failed, what
  -- went wrong is the run's own records.
  return if #refused > 0 then exit_status.uncompiled elseif #failures > 0 then 1 else 5 end
end

--- The exit code of a run that stopped at `code` after the compile: [`exit_status.uncompiled`] in place of a 1 where a
--- module the run is judged by ([`Run.judged_by`]) was refused, since a run that names none of the refused is not about
--- them. A run that looked for a test by its name says that files were refused, which nothing else has shown.
local function stopped_at(ctx: Run, code: integer): integer
  if code == 1 and #TestSelection.refusals_of(assert(ctx.result).refused, assert(ctx.judged_by)) > 0 then
    if #assert(ctx.judged_by) == 0 and #assert(ctx.selectors) > 0 then
      log:complain("test: some files did not compile, and a test in one of them is not found by its name: " ..
          "`cosmic check .` says why")
    end
    return exit_status.uncompiled
  end
  return code
end

--- Prints the tests [`select_tests`] chose on stdout, each as the selector that runs it, and returns the exit code: 0,
--- [`exit_status.uncompiled`] where a file the run is judged by ([`Run.judged_by`]) did not compile, whose tests the
--- list lacks.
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
  for _, line in ipairs(refused) do
    log:complain(line)
  end
  log:say("test: " .. plural.count(#lines, "test") .. " in " .. plural.count(#modules, "module") .. ", none run")
  return if #refused > 0 then exit_status.uncompiled else 0 end
end

--- Appends to `on_checked` each chosen test, as the selector that runs it, that is not applicable for want of the
--- checked core. One may lack another requirement too, for which the checked core then skips it.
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

--- Builds the tree at `options.root` and runs every test it
--- discovered that its selectors choose ([`internal.build.test_selection`]'s `matching`), printing its
--- summary and returning the exit code: 0
--- when every test passed. Each phase above does one part, in order,
--- and the first to return an exit code ends the run. The tests that only
--- the checked core can run are appended to `on_checked`.
local function run(options: test.Options, on_checked: mut {string}, held?: logger.Held): integer
  -- Captured once, up front, and threaded through everything below as
  -- this run's own identifier: see internal/build/work.tl for why a nanosecond
  -- timestamp, not an autoincrement id, identifies a run.
  local spent = test_report.unspent()
  local ctx: Run = {
    run_at_ns = Clock.now_ns(), argv = options.argv, spent = spent,
    root = options.root, limits = options.limits, shard = options.shard, sandbox_mode = options.sandbox_mode,
    selectors = options.selectors, forced = options.forced, consult = options.consult,
    accept_foreign = options.accept_foreign, census = options.census, checks = options.checks, bail = options.bail,
    floors = options.floors, show_output = options.show_output, profile = options.profile, bench = options.bench,
    fuzz_deep = options.fuzz_deep, fuzz_case = options.fuzz_case, list = options.list,
    held_lines = held,
  }
  local code = hold_checkout(ctx)
  if code ~= nil then return code end
  -- From the lock taken, as the summary's own time is: a wait for another run is neither's.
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

--- [`run`], then, of a run by hand that names files, what it found for the checked core alone ([`test_checked`]). A run
--- that fails stops before that.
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
    alone = options.quiet == true or options.limits.deadline_s ~= nil or options.checks or options.census or options.accept_foreign or options.list == true or
      options.fuzz_deep == true or options.fuzz_case ~= nil or options.bench ~= nil or options.profile ~= nil or
      options.shard ~= nil or options.floors ~= nil }
  if code ~= 0 or #on_checked == 0 or not test_checked.wanted(asked) then return code end
  return test_checked.run(asked, on_checked)
end

return test
