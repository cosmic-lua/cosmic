--- The steps of a test run from its records to its jobs: opens the records, makes the recording, gathers what the
--- keys need, and finds which tests stand on a verdict ([`TestLookup.look_up_verdicts`]).

local Map = require("cosmic.map")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Env = require("cosmic.env")
local c_functions = require("internal.build.c_functions")
local importer = require("internal.build.importer")
local type Module = importer.Module
local plural = require("lang.plural")
local work = require("internal.build.work")
local shared_sqlite = require("internal.build.shared_sqlite")
local shared_verdicts = require("internal.build.shared_verdicts")
local test_sandbox = require("internal.build.test_sandbox")
local declared_key = require("internal.build.declared_key")
local hashing = require("internal.build.digest")
local host_names = require("internal.build.host_names")
local host_requires = require("internal.build.host_requires")
local test_key = require("internal.build.test_key")
local TestHits = require("internal.build.test_hits")
local type State = require("internal.build.test_state")
local logger = require("internal.build.logger")
local log = logger.log
-- A checkout's id and the census's digests are hashed through internal.build.digest,
-- as internal.build.declared_key's key material is.
local hex_sha256 = hashing.hex_sha256
local type Recording = State.Recording
local type Job = State.Job
local type Unmet = State.Unmet
local TestHistory = require("internal.build.test_history")
local TestFinish = require("internal.build.test_finish")
local TestSetup = require("internal.build.test_setup")
local type Run = TestSetup.Run

local record TestLookup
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
  local kept, keep_trouble = TestHistory.record_run(rec.records, m.path, name, true, "",
    Clock.now_ns(), key, stood.run_at_ns, stood.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.stand_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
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
      return TestFinish.instruction_lines_of(rec, path)
    end, TestFinish.codes_of(rec)) }
  local kept, keep_trouble = TestHistory.record_run(rec.records, m.path, name, true, "",
    Clock.now_ns(), key, rec.run_at_ns, elsewhere.elapsed_ns)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. keep_trouble
  end
  kept, keep_trouble = test_key.share_verdict(rec, found)
  if not kept then
    rec.errors[#rec.errors + 1] = id .. ": verdict: " .. keep_trouble
  end
end

--- Begins the verdict transaction and reads what earlier runs left in the records. Returns an exit code to stop with,
--- or nil to continue.
function TestLookup.open_records(ctx: Run): integer?
  local handle = assert(ctx.handle)
  -- Every verdict and every coverage row of this run lands together.
  local begun, begin_trouble = work.begin(handle)
  if not begun then
    return TestSetup.given_up(handle, begin_trouble)
  end
  local records_path = handle.dir .. "/build.db"
  local records = handle.db
  ctx.records_path, ctx.records = records_path, records
  local previous, previous_trouble = TestHistory.previous_runs(records)
  if previous == nil then
    local _, _ = work.rollback(handle)
    return TestSetup.given_up(handle, records_path .. ": " .. previous_trouble)
  end
  ctx.previous = previous
  local verdicts, verdicts_trouble = test_key.known_verdicts(records)
  if verdicts == nil then
    local _, _ = work.rollback(handle)
    return TestSetup.given_up(handle, records_path .. ": " .. verdicts_trouble)
  end
  ctx.verdicts = verdicts
  local epoch, epoch_trouble = test_key.epoch_of()
  if epoch == nil then
    local _, _ = work.rollback(handle)
    return TestSetup.given_up(handle, epoch_trouble)
  end
  ctx.epoch = epoch
  ctx.credited = {}
  return nil
end

--- Initializes the recording that holds every test's outcome, tallies, and coverage, and opens the verdicts shared
--- with other checkouts if they are used.
function TestLookup.make_recording(ctx: Run)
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
    origin = TestHistory.checkout_id(records, assert(ctx_root), ctx.run_at_ns),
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
  -- [`TestSetup.choose_sandbox`]).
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
function TestLookup.gather_key_inputs(ctx: Run): integer?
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
    return TestSetup.given_up(handle, trouble)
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
--- held run ([`TestSetup.choose_sandbox`]) fails a module if a requirement promised by the leg (COSMIC_TEST_PROMISES,
--- COSMIC_TEST_LEG) is n/a or skipped. Returns an exit code to stop with, or nil to continue.
function TestLookup.require_of_host(ctx: Run): integer?
  local rec = assert(ctx.rec)
  local host = test_key.ask_host(rec, assert(ctx.selected_modules), function(): host_requires.Sandbox
    local answer = ctx.sandbox_answer or TestSetup.sandbox_here()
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
    local names = Map.sorted_keys(needs)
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
    local saved, trouble = TestHistory.record_run(rec.records, m.path, name, false, "n/a: " .. unmet.why,
      Clock.now_ns(), "", rec.run_at_ns, 0)
    if not saved then rec.errors[#rec.errors + 1] = id .. ": record: " .. trouble end
    return
  end
  local job: Job = { m = m, name = name, id = id, unrun = true, started_ns = Clock.monotonic_ns() }
  if unmet.kind == "skipped" then
    local _ = TestFinish.finish(rec, job, nil, "", false, unmet.why)
  else
    local _ = TestFinish.finish(rec, job, nil, unmet.why)
  end
end

--- Keys and looks up each selected test. A test with a standing verdict here or in another checkout is credited or
--- shared, and the remaining tests become the run's jobs. Reports what the keys are made of and how many were looked
--- up.
function TestLookup.look_up_verdicts(ctx: Run)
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
    for _, name in ipairs(TestSetup.chosen_tests(selected_tests, m)) do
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
    if rec.unmet[m.path] == nil then tests = tests + #TestSetup.chosen_tests(selected_tests, m) end
  end
  -- Workers that would run on a sealed database instead run the whole program, because this program is not a portable
  -- artifact to take its database from.
  local unsealed = 0
  for _, m in ipairs(selected_modules) do
    local effective = rec.effective[m.path]
    if rec.unmet[m.path] == nil and rec.stores[m.path] ~= nil and effective ~= nil and
        not (effective.store or effective.tool) and not test_key.seals(rec, m) then
      unsealed = unsealed + #TestSetup.chosen_tests(selected_tests, m)
    end
  end
  if unsealed > 0 then
    log:say(keying .. plural.count(unsealed, "test") .. " run the whole program, not a sealed " ..
        "database of their closure: this program is not a portable artifact")
  end
  log:say(string.format(keying .. "%s keyed by their declared inputs in %.1f ms (%s read)",
    plural.count(tests, "test"), test_key.digests_of(rec).spent_ns / 1e6,
    plural.count(test_key.digests_of(rec).read, "file")))
  local unkeyed = Map.sorted_keys(rec.unkeyed)
  for _, path in ipairs(unkeyed) do
    log:say(keying .. path .. " has no key, so its tests run every time: " .. rec.unkeyed[path]!)
  end
end

return TestLookup
