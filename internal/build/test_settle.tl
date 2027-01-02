--- The last steps of a test run: keeps or discards what it recorded, writes its coverage and digests, and prints its
--- report.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Bench = require("cosmic.bench")
local Fs = require("cosmic.fs")
local Findings = require("internal.build.findings")
local build_paths = require("internal.build.paths")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local clock = require("internal.build.clock")
local c_functions = require("internal.build.c_functions")
local Refusals = require("internal.build.refusals")
local exit_status = require("internal.build.exit_status")
local TerminalText = require("cosmic.terminal_text")
local plural = require("lang.plural")
local seconds = require("internal.build.seconds")
local work = require("internal.build.work")
local shared_verdicts = require("internal.build.shared_verdicts")
local test_report = require("internal.build.test_report")
local type_violations = require("internal.build.type_violations")
local hashing = require("internal.build.digest")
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
local text = bind.text
local TestHistory = require("internal.build.test_history")
local TestFinish = require("internal.build.test_finish")
local TestSetup = require("internal.build.test_setup")
local type Run = TestSetup.Run

local record TestSettle
end

--- A report that sorts its list receives a copy, never the mutable state that judges a run.
local function say_skips(rec: Recording)
  for _, line in ipairs(test_report.skips(rec.skips)) do
    log:say(line)
  end
  local unchecked = Array.copy(rec.unchecked)
  for _, line in ipairs(test_report.unchecked(unchecked)) do
    log:say(line)
  end
  for _, line in ipairs(test_report.deliberate(rec.deliberate)) do
    log:say(line)
  end
  local stopped = Array.copy(rec.stopped)
  for _, line in ipairs(test_report.stopped(stopped)) do
    log:say(line)
  end
  for _, line in ipairs(test_report.nas(rec.nas)) do
    log:say(line)
  end
end

--- Logs each failure in `failures`. If `path` is given, formats them with [`Findings.text`], writing all of them to
--- `path` if they are too long.
function TestSettle.say_failures(rec: Recording, failures: {string}, path?: string)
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
function TestSettle.cancel_records(ctx: Run)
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

--- Returns the violation named by `key` in `rec.violation_order`. internal/build/test_finish.tl's `take_violations`
--- records a key in `violation_order` and `violation_tests` only when it records the violation itself.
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
  local order = Array.copy(rec.violation_order)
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
      return TestFinish.instruction_lines_of(rec, path)
    end
    local function lines_in(row: string, path: string): {integer:boolean}?
      return TestHits.lines_in(row, path, rec.taking.identities, lines_of, TestFinish.codes_of(rec))
    end
    for _, m in ipairs(assert(ctx.selected_modules)) do
      -- A module whose requirement the host does not meet runs no test, and reaches nothing.
      local names: {string} = {}
      if rec.unmet[m.path] == nil then names = TestSetup.chosen_tests(selected_tests, m) end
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
function TestSettle.settle(ctx: Run)
  -- TODO: hold off a signal until the run's records are committed. The guard of internal/build/test.tl's `execute`
  -- closed as the last test ended, so a signal here ends the process before the commit, and what a failed test read
  -- when it last passed stays kept.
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
    function(path: string): {integer}?, string return TestFinish.instruction_lines_of(rec, path) end, TestFinish.codes_of(rec))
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
    local slowest = TestFinish.slowest(rec.ran_ns, 10)
    if slowest ~= "" then
      late = late .. "; slowest it ran: " .. slowest .. "; every test's time: " .. TestFinish.times_query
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
  local pruned, prune_trouble = TestHistory.prune_history(records, handle.run)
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
function TestSettle.report(ctx: Run): integer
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
    TestSettle.say_failures(rec, cascade.roots, build_paths.resolve(assert(ctx.root)).findings)
    local collapsed = Refusals.collapsed(cascade)
    if collapsed ~= nil then log:say("test: FAIL  " .. collapsed) end
    counted = Refusals.counted(cascade)
  end
  TestSettle.say_failures(rec, failures)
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

return TestSettle
