--- The first steps of a test run ([`internal.build.test`]): holds the checkout, reads the tool's identities, asks
--- whether workers can be sandboxed, builds the tree, and chooses the tests. [`TestSetup.Run`] is what each step of
--- a run reads and fills.

local Map = require("cosmic.map")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Findings = require("internal.build.findings")
local build_paths = require("internal.build.paths")
local cache_lifetime = require("internal.build.cache_lifetime")
local scratch_sweep = require("internal.build.scratch_sweep")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local checked_reach = require("internal.build.checked_reach")
local clock = require("internal.build.clock")
local c_functions = require("internal.build.c_functions")
local importer = require("internal.build.importer")
local Refusals = require("internal.build.refusals")
local exit_status = require("internal.build.exit_status")
local type Module = importer.Module
local plural = require("lang.plural")
local reboot = require("internal.build.reboot")
local rebuild_lock = require("internal.build.rebuild_lock")
local launcher_cores = require("internal.build.launcher_cores")
local run_stamp = require("internal.build.run_stamp")
local tree = require("internal.build.tree")
local work = require("internal.build.work")
local writer = require("internal.build.writer")
local confine = require("internal.build.confine")
local shared_compiles = require("internal.build.shared_compiles")
local shared_verdicts = require("internal.build.shared_verdicts")
local test_names = require("lang.test_names")
local test_report = require("internal.build.test_report")
local test_sandbox = require("internal.build.test_sandbox")
local test_sandbox_probe = require("internal.build.test_sandbox_probe")
local identity = require("internal.build.identity")
local host_names = require("internal.build.host_names")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local TestHits = require("internal.build.test_hits")
local TestSelection = require("internal.build.test_selection")
local type State = require("internal.build.test_state")
local logger = require("internal.build.logger")
local log = logger.log
local type Recording = State.Recording
local type Job = State.Job

--- Benchmark options requested by `cosmic test --bench` ([`test.Options`]'s `bench`).
local record BenchAsk
  target_ns: integer
  rounds: integer
  json: boolean
end

--- What one run of the verb carries from phase to phase: each of
--- internal/build/test.tl's `run`'s phases fills the fields it owns, and reads only fields the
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
  --- What fell short of them, once the run's coverage is known ([`TestSettle.settle`]).
  mut shortfall?: test_report.Shortfall
  --- Whether the run shows what each passing test printed beneath it (`--show-output`).
  mut show_output?: boolean
  --- The absolute directory each worker writes its profile into (`--profile`, or the run's own `COSMIC_PROFILE`), or
  --- nil if none is set.
  mut profile?: string
  --- What `--bench` asks for, or nil if the run times nothing. Each bench's batches take at least `target_ns`,
  --- `rounds` of them are timed, and `json` prints a JSON object per bench in place of the table.
  mut bench?: BenchAsk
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
  --- ([`TestLookup.require_of_host`] probes later if a module needs it).
  mut sandbox_answer?: test_sandbox_probe.Answer
  --- The requirements this run's leg promises (COSMIC_TEST_PROMISES) and the leg's name (COSMIC_TEST_LEG, or "" if
  --- none is given). The run fails a module for lacking one ([`TestLookup.require_of_host`]). None if the run is neither held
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

  -- The records the run reads and writes ([`TestLookup.open_records`]).
  mut records_path?: string
  mut records?: Sqlite.Handle
  mut previous?: {string:boolean}
  mut verdicts?: {string:State.Verdict}
  mut epoch?: string
  mut credited?: TestHits.Credited

  -- What the run tallies and reports ([`TestLookup.make_recording`]).
  mut tally?: State.Tally
  mut failures?: mut {string}
  mut errors?: mut {string}
  mut hits?: Coverage.Tally
  mut by_test?: {string:{string}}
  mut native_lines?: Coverage.Hits
  mut rec?: Recording

  -- The tests that run ([`TestLookup.look_up_verdicts`]).
  mut jobs?: {Job}

  -- What the run says last ([`TestSettle.settle`]).
  mut total?: integer
  --- The C functions' prerequisites this host lacks, probed before any
  --- worker starts. Unknown results and missing promises retain coverage.
  mut c_unavailable?: {string: string}
  --- The text of the core's C as the run started ([`c_functions.texts`]), nil in a tree that is not held to it.
  mut c_texts?: {string: string}
  mut function_lines?: {string}
  mut cov_line?: string
end

local record TestSetup
  type BenchAsk = BenchAsk
  type Run = Run
end

--- Returns whether this host can run a worker sandboxed ([`test_sandbox_probe.available`]). If it cannot, the result
--- includes why not and whether that is a defect rather than a limit of the host.
function TestSetup.sandbox_here(): test_sandbox_probe.Answer
  local start, start_trouble = worker.program()
  if start == nil then
    return { ok = false, why = "the test runner cannot find itself: " .. start_trouble, broken = true }
  end
  local directory, trouble = test_sandbox_probe.directory()
  if directory == nil then
    return { ok = false, why = "could not create a probe directory: " .. trouble, broken = true }
  end
  local env = Map.copy(test_key.worker_view())
  for name, value in pairs(start.env) do
    env[name] = value
  end
  env["TMPDIR"] = test_sandbox.scratch
  local answer = test_sandbox_probe.available(start.argv, env, start.fds, directory)
  local _, _ = Fs.remove_tree(directory)
  return answer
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
function TestSetup.given_up(handle: work.Handle, trouble: string): integer
  local _, _ = work.close(handle)
  log:complain("test: " .. trouble)
  return 5
end

--- Takes the checkout: holds its rebuild lock, opens and stages its working database, and rebuilds a stale tool.
--- Returns the exit code to stop with, or nil to continue.
function TestSetup.hold_checkout(ctx: Run): integer?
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
    return TestSetup.given_up(handle, stage_trouble)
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
function TestSetup.read_identities(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Both identities are read before the project's database is attached ahead of the binary's. They name this binary,
  -- whereas a project's own projection carries the identities of whichever binary wrote it.
  local names = test_key.compiler_identity(ctx.own_tree == true)
  ctx.tool, ctx.compiled_by = names.tool, names.compiled_by
  local runtime, runtime_trouble = test_key.runtime_of()
  if runtime == nil then
    return TestSetup.given_up(handle, runtime_trouble)
  end
  ctx.identity, ctx.runtime = runtime.identity, runtime.runtime
  local harness, harness_trouble = test_key.binary_harness()
  if harness == nil then
    return TestSetup.given_up(handle, "the running binary's test harness: " .. harness_trouble)
  end
  ctx.harness = harness
  -- A checked run's modules carry checks that no tool may be built from and that the tree's own projection must not
  -- hold, so it writes its projection to a separate database.
  ctx.database = handle.dir .. (if ctx.checks == true then "/cosmic.checked.db" else "/cosmic.db" end)
  return nil
end

--- Decides whether workers run sandboxed and records that in the runtime used for verdict keys. Returns the exit code
--- to stop with, or nil to continue.
function TestSetup.choose_sandbox(ctx: Run): integer?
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
      return TestSetup.given_up(handle, "COSMIC_TEST_PROMISES: " .. promises_trouble)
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
    return TestSetup.given_up(handle, "this run started inside " .. holder .. "'s worker, which is confined by a " ..
        "Landlock ruleset. The kernel refuses mounts under Landlock, so workers cannot be " ..
        "sandboxed. Declare the grant { calls = \"nest\" } in its Test.policy, or run with " ..
        test_sandbox.switch .. "=0")
  end
  if sandbox_mode ~= "off" then
    local answer = TestSetup.sandbox_here()
    ctx.sandbox_answer = answer
    local why = answer.why
    sandboxed = answer.ok
    if answer.broken then
      -- Neither a limit of the host nor a sandbox: a run that went on
      -- unsandboxed would pass having confined nothing.
      return TestSetup.given_up(handle, "the sandbox probe failed: " .. why)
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
        return TestSetup.given_up(handle, held .. ", but no worker can be sandboxed here: " .. why)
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
function TestSetup.build_tree(ctx: Run): integer?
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
      return TestSetup.given_up(handle, commit_trouble)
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
      return TestSetup.given_up(handle, write_trouble)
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
function TestSetup.chosen_tests(selected_tests: {string:{string}}, m: Module): {string}
  return (assert(selected_tests[m.path], "a selected module has an entry in selected_tests"))
end

--- Selects the tests chosen by the selectors and the shard, requiring each selector to match. Returns an exit code to
--- stop with, or nil to continue.
function TestSetup.select_tests(ctx: Run): integer?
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
      for _, name in ipairs(TestSetup.chosen_tests(selected_tests, m)) do
        ids[#ids + 1] = m.path .. " " .. name
      end
    end
    local dealt = TestSelection.dealt(ids, shard)
    local kept: mut {Module} = {}
    for _, m in ipairs(selected_modules) do
      local names: mut {string} = {}
      for _, name in ipairs(TestSetup.chosen_tests(selected_tests, m)) do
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

return TestSetup
