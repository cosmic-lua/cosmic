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
--- verdicts by key, and decides what each worker receives. This module is the runner around it, and an edit to it or to
--- its parts moves no digest of the harness. Its parts are the steps up to the chosen tests
--- ([`internal.build.test_setup`]), the verdicts that stand ([`internal.build.test_lookup`]), the workers
--- ([`internal.build.test_pool`]), one finished test ([`internal.build.test_finish`]), the history of runs
--- ([`internal.build.test_history`]), and the records and report at the end ([`internal.build.test_settle`]). The types
--- shared with [`internal.build.test_key`] live in [`internal.build.test_state`].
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

local Signal = require("cosmic.signal")
local Clock = require("cosmic.clock")
local Findings = require("internal.build.findings")
local build_paths = require("internal.build.paths")
local exit_status = require("internal.build.exit_status")
local plural = require("lang.plural")
local rebuild_lock = require("internal.build.rebuild_lock")
local work = require("internal.build.work")
local test_report = require("internal.build.test_report")
local test_checked = require("internal.build.test_checked")
local test_key = require("internal.build.test_key")
local TestSelection = require("internal.build.test_selection")
local type State = require("internal.build.test_state")
local TestPool = require("internal.build.test_pool")
local TestSetup = require("internal.build.test_setup")
local TestLookup = require("internal.build.test_lookup")
local TestSettle = require("internal.build.test_settle")
local type BenchAsk = TestSetup.BenchAsk
local type Run = TestSetup.Run

local logger = require("internal.build.logger")
local log = logger.log

local type Recording = State.Recording

local record test
  --- Runs the tests selected by `options`, releases the rebuild lock, and returns the exit status.
  --- [`cmd/cosmic/test.tl`] reads the command line into `options`.
  run: function(options: Options): integer
  --- The number of tests this run ran, and the number it settled from standing verdicts
  --- ([`internal.build.test_state`]'s [`Tally`]).
  type Tally = State.Tally
  --- Benchmark options requested by `cosmic test --bench` ([`test.Options`]'s `bench`).
  type BenchAsk = BenchAsk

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

--- Removes the directory of a run's sealed databases when its closing scope ends, including when an error escapes
--- ([`execute`]).
local class Removal
  rec: Recording

  function __close(self)
    test_key.drop_sealing(self.rec)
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
      TestPool.run_jobs(rec, jobs, assert(ctx.limits), nil, ctx.bail, ctx.spent)
    else
      -- When `guard` closes after the run aborts, a signal caught by `guard` ends this process. Under a caller's
      -- guard (when test's `run` is called in-process), handling the signal is left to the caller's guard.
      local guard <close> = opened
      if TestPool.run_jobs(rec, jobs, assert(ctx.limits), guard, ctx.bail, ctx.spent) ~= 0 then
        TestSettle.cancel_records(ctx)
        -- A test that failed before the signal keeps its directory and is reported just like in a finished run:
        -- failures on stdout (or stderr for a quiet run), and errors and the cancellation on stderr.
        TestSettle.say_failures(rec, assert(ctx.failures))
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
    TestPool.say_observed(rec)
  end
  return nil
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

--- Prints the tests [`TestSetup.select_tests`] chose on stdout, each as the selector that runs it. Returns 0, or
--- [`exit_status.uncompiled`] if a file the run is judged by ([`Run.judged_by`]) did not compile (its tests are
--- omitted from the list).
local function list_tests(ctx: Run): integer
  local _, _ = work.close(assert(ctx.handle))
  local modules, selected_tests = assert(ctx.selected_modules), assert(ctx.selected_tests)
  local lines: mut {string} = {}
  for _, m in ipairs(modules) do
    for _, name in ipairs(TestSetup.chosen_tests(selected_tests, m)) do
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
      for _, name in ipairs(TestSetup.chosen_tests(assert(ctx.selected_tests), m)) do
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
  local code = TestSetup.hold_checkout(ctx)
  if code ~= nil then return code end
  -- Starts after taking the lock, like the summary's own time: waiting for another run counts toward neither.
  local mark = assert(ctx.started)
  local phase <close> = Clock.phase("test building")
  code = TestSetup.read_identities(ctx)
  if code ~= nil then return code end
  if ctx.list ~= true then
    code = TestSetup.choose_sandbox(ctx)
    if code ~= nil then return code end
  end
  code = TestSetup.build_tree(ctx)
  if code ~= nil then return code end
  spent.building_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.building_ns
  phase:next("test keying")
  code = TestSetup.select_tests(ctx)
  if code ~= nil then return stopped_at(ctx, code) end
  if ctx.list == true then return list_tests(ctx) end
  code = TestLookup.open_records(ctx)
  if code ~= nil then return code end
  TestLookup.make_recording(ctx)
  code = TestLookup.require_of_host(ctx)
  if code ~= nil then return code end
  code = TestLookup.gather_key_inputs(ctx)
  if code ~= nil then return code end
  TestLookup.look_up_verdicts(ctx)
  spent.keying_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.keying_ns
  phase:next("test running")
  code = execute(ctx)
  if code ~= nil then return code end
  spent.running_ns = Clock.monotonic_ns() - mark
  mark = mark + spent.running_ns
  spent.workers = assert(ctx.limits).jobs
  phase:next("test settling")
  TestSettle.settle(ctx)
  append_checked(ctx, on_checked)
  spent.settling_ns = Clock.monotonic_ns() - mark
  phase:next("test reporting")
  return TestSettle.report(ctx)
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
