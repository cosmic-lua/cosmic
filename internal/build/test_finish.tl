--- What the runner makes of one finished test: its verdict, its message with each place in the source's lines, what it
--- hit, and the rows it records. Used by [`internal.build.test_pool`] and [`internal.build.test_lookup`].

local Child = require("cosmic.child")
local Doctest = require("internal.build.doctest")
local Clock = require("cosmic.clock")
local Coverage = require("cosmic.coverage")
local Fs = require("cosmic.fs")
local type test_inputs = require("internal.build.test_inputs")
local Sqlite = require("cosmic.sqlite")
local lua_tail = require("internal.build.lua_tail")
local progress = require("internal.build.progress")
local c_functions = require("internal.build.c_functions")
local dispatch_sites = require("internal.build.dispatch_sites")
local raw_text = require("internal.cosmic.text")
local test_names = require("lang.test_names")
local test_report = require("internal.build.test_report")
local test_sandbox = require("internal.build.test_sandbox")
local worker = require("internal.build.test_worker")
local test_key = require("internal.build.test_key")
local TestHits = require("internal.build.test_hits")
local type State = require("internal.build.test_state")
local logger = require("internal.build.logger")
local bind = require("internal.build.bind")
local type Recording = State.Recording
local type Job = State.Job
local text = bind.text
local TestHistory = require("internal.build.test_history")

local record TestFinish
  times_query: string
end

--- Returns the source line of each instruction in module `path` from this run's projection bytecode
--- ([`lua_tail.instruction_lines`]), cached in `rec`. Returns nil and an error message if the projection holds none
--- or the chunk cannot be read.
function TestFinish.instruction_lines_of(rec: Recording, path: string): {integer}?, string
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
function TestFinish.codes_of(rec: Recording): {string:string}
  local known = rec.codes
  if known ~= nil then return known end
  local basis = rec.basis
  if basis == nil then return {} end
  local made = TestHits.code_identities(basis.stripped)
  rec.codes = made
  return made
end

--- Number of loads whose hits `finish` remembers as taken. The workers of a few modules finish in turn.
local loads_kept <const> = 8

--- Returns the line each function in module `path` is defined on ([`lua_tail.defined_lines`]), as read by
--- [`instruction_lines_of`].
local function defined_lines_of(rec: Recording, path: string): {integer:integer}?, string
  local _, why = TestFinish.instruction_lines_of(rec, path)
  local known = rec.defined_lines[path]
  if known == nil then return nil, why end
  return known, ""
end

--- Returns `said` with each traceback frame that names a function in a numbered chunk (`function <module:ordinal>`,
--- with ordinal past [`lua_tail.ordinal_base`]: a pure store's import from `take` of [`internal.build.test_hits`])
--- rewritten to the module's file from `files` and the line where this run's text defines that function from
--- `defined_of`. This is for display only: no key holds the line. A frame that cannot be placed is left as it is. A
--- message has no position in such a chunk (`module:-1:`), which has no line information.
function TestFinish.placed_positions(said: string, files: {string:string},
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

--- Calls [`TestFinish.placed_positions`] with this run's modules and text.
local function placed_in(rec: Recording, said: string): string
  return TestFinish.placed_positions(said, rec.files, function(path: string): {integer:integer}?, string
    return defined_lines_of(rec, path)
  end)
end

--- Folds the violations reported by a finished worker into the run's violations by what they are and where they
--- occurred, adding the counts of violations already seen.
local function take_violations(rec: Recording, id: string, reported: worker.Report)
  for _, met in ipairs(reported.violations or {}) do
    met.at = placed_in(rec, met.at)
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
TestFinish.times_query = times_query

--- Returns the `count` slowest tests from `ran_ns` (id to nanoseconds), slowest first, formatted with seconds: "a.tl
--- t 12.3 s, b.tl u 9.0 s".
function TestFinish.slowest(ran_ns: {string:integer}, count: integer): string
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
function TestFinish.longest_detail(longest: string, said: boolean): string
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
function TestFinish.running_detail(rec: Recording, running: {Job}): string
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
    parts[#parts + 1] = TestFinish.longest_detail(longest, rec.timed)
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
function TestFinish.reached(reaches: {dispatch_sites.Reach}, load_hits: {string:worker.Lines},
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
  return dispatch_sites.failure(reaches, TestFinish.reached(reaches, reported.load_hits, reported.test_hits))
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
function TestFinish.finish(rec: Recording, job: Job, result: Child.Result?,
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
  local message = placed_in(rec, judged.message)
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
      rec.shown[id] = placed_in(rec, table.concat(own, "\n"))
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
      return TestFinish.instruction_lines_of(rec, path)
    end
    -- Workers for one module's tests share a single table of module-load hits ([`worker.decode`]). Take it once and
    -- reuse it as the common part of each test's row.
    local loading: State.LoadTaken? = nil
    for _, known in ipairs(rec.loads_taken) do
      if known.from == reported.load_hits then loading = known end
    end
    if loading == nil then
      local taken = TestHits.take(rec.taking, reported.load_hits, lines_of, TestFinish.codes_of(rec))
      loading = { from = reported.load_hits, row = table.concat(taken.rows), whole = taken.whole }
      -- A report with no load hits has its own table, which no other report shares.
      if next(reported.load_hits) ~= nil then
        if #rec.loads_taken >= loads_kept then table.remove(rec.loads_taken, 1) end
        rec.loads_taken[#rec.loads_taken + 1] = loading
      end
    end
    local tested = TestHits.take(rec.taking, reported.test_hits, lines_of, TestFinish.codes_of(rec))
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
  local saved, save_trouble = TestHistory.record_run(rec.records, job.m.path, job.name, kept_pass,
    message, ran_at_ns, recorded_key, rec.run_at_ns, elapsed)
  if not saved then
    rec.errors[#rec.errors + 1] = id .. ": record: " .. save_trouble
  end
  -- Recorded in the run's transaction, like `runs`. A run that ends in an error or is cancelled keeps no failure row,
  -- just as it keeps no row in `runs`.
  if not passed then
    local failed, fail_trouble = TestHistory.record_failure(rec.records, job.m.path, job.name, message,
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
      if shown ~= "" then rec.outputs[id] = placed_in(rec, shown) end
    end
  end
  return elapsed
end

return TestFinish
