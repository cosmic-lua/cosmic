--- Paired, warm-cache artifact measurements, controlled by a fixed Cosmic.
---
--- `bin/perf <baseline> <candidate> <new-output-directory> [pairs] [workload]` keeps
--- executable copies, fixtures, commands, outputs and nanosecond observations.
--- It first measures the baseline against itself, then alternates A/B and B/A.
--- The sample count is fixed before observing any results; no adaptive repeat.
--- Run with no other builds or benchmarks on the host. This does not control
--- the OS page cache, measure peak RSS, or replace target/sandbox correctness CI.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local record Perf
  record Interval
    low: number?
    high: number?
    lower_bounded: boolean
    upper_bounded: boolean
  end
  record Distribution
    median: number
    p95: number
    low: number
    high: number
    p95_interval: Interval
  end
  record Pair
    a: number
    mut b: number
  end
end

--- The lowest and highest rank of a sign interval ([`ranks`]).
local record Ranks
  lower: integer
  upper: integer
end

local rank_cache: mut {string:Ranks} = {}

--- Relative binomial masses start at the mode, avoiding the underflow of
--- p^n at large n. Each outward recurrence decreases; normalizing their sum
--- gives both tails without subtracting a tiny probability from one.
local function ranks(n: integer, numerator: integer, denominator: integer,
                     tail_denominator: integer): integer, integer
  local key = tostring(n) .. ":" .. tostring(numerator) .. ":" .. tostring(denominator) .. ":" ..
    tostring(tail_denominator)
  local cached = rank_cache[key]
  if cached ~= nil then return cached.lower, cached.upper end
  local mode = ((n + 1) * numerator) // denominator
  -- The weights below the mode come from the mode down, and are put in rank order.
  local below: mut {number} = {}
  local weight = 1.0
  for k = mode, 1, -1 do
    weight = weight * k * (denominator - numerator) / ((n - k + 1) * numerator)
    below[#below + 1] = weight
  end
  local weights: mut {number} = {}
  for at = #below, 1, -1 do
    weights[#weights + 1] = assert(below[at])
  end
  weights[#weights + 1] = 1
  weight = 1.0
  for k = mode, n - 1 do
    weight = weight * (n - k) * numerator / ((k + 1) * (denominator - numerator))
    weights[#weights + 1] = weight
  end
  local total = 0.0
  for _, each in ipairs(weights) do
    total = total + each
  end
  local limit = total / tail_denominator
  local cumulative, lower, upper = 0.0, 0, n + 1
  for at, each in ipairs(weights) do
    cumulative = cumulative + each
    if cumulative > limit then break end
    lower = at
  end
  cumulative = 0
  for at = #weights, 1, -1 do
    cumulative = cumulative + assert(weights[at])
    if cumulative > limit then break end
    upper = at - 1
  end
  rank_cache[key] = { lower = lower, upper = upper }
  return lower, upper
end

local function interval(low: number?, high: number?): Perf.Interval
  assert(low == nil or (low == low and math.abs(low) < math.huge), "lower bound is not finite")
  assert(high == nil or (high == high and math.abs(high) < math.huge), "upper bound is not finite")
  return { low = low, high = high, lower_bounded = low ~= nil, upper_bounded = high ~= nil }
end

--- The observation of rank `at` in `sorted`, which must hold one there.
local function nth(sorted: {number}, at: integer): number
  local value = sorted[at]
  assert(value ~= nil, "no observation of rank " .. tostring(at))
  return value
end

--- Median with a 95% sign interval, and p95 with a 97.5% order-statistic
--- interval. The latter gives a joint 95% difference bound for two samples
--- by Bonferroni, even when observations within each pair are dependent.
function Perf.distribution(values: {number}): Perf.Distribution
  assert(#values >= 6, "at least six observations for a 95% median interval")
  local sorted: mut {number} = {}
  for _, value in ipairs(values) do
    assert(value == value and math.abs(value) < math.huge, "observations must be finite")
    sorted[#sorted + 1] = value
  end
  table.sort(sorted)
  local n = #sorted
  local middle = (n + 1) // 2
  local median = nth(sorted, middle)
  if n % 2 == 0 then median = median / 2 + nth(sorted, middle + 1) / 2 end
  local lower, upper = ranks(n, 1, 2, 40)
  local tail_lower, tail_upper = ranks(n, 19, 20, 80)
  return { median = median, p95 = nth(sorted, math.ceil(n * 0.95)),
    low = nth(sorted, lower), high = nth(sorted, upper),
    p95_interval = interval(sorted[tail_lower], sorted[tail_upper]) }
end

local record Reading
  a: Perf.Distribution
  b: Perf.Distribution
  delta: Perf.Distribution
  noise: number
  calibration: Perf.Distribution
  calibration_deviation: Perf.Distribution
  candidate_deviation: Perf.Distribution
  tail_delta: number
  tail_interval: Perf.Interval
  calibration_tail_delta: number
  calibration_tail_interval: Perf.Interval
  tail_noise: number?
  sample_count: integer
  calibration_count: integer
  status: string
  reasons: {string}
end

local function deviations(values: {number}, median: number): Perf.Distribution
  local out: mut {number} = {}
  for _, value in ipairs(values) do
    out[#out + 1] = math.abs(value - median)
  end
  return Perf.distribution(out)
end

local function difference(a: Perf.Interval, b: Perf.Interval): Perf.Interval
  local al, ah, bl, bh = a.low, a.high, b.low, b.high
  local low, high: number?, number?
  if bl ~= nil and ah ~= nil then low = bl - ah end
  if bh ~= nil and al ~= nil then high = bh - al end
  return interval(low, high)
end

local function radius(bounds: Perf.Interval): number?
  local low, high = bounds.low, bounds.high
  if low == nil or high == nil then return nil end
  return math.max(math.abs(low), math.abs(high))
end

--- A fixed-sample screen for detected slowdown, not an equivalence test.
--- A wholly positive median or tail interval cannot pass; each statistic's
--- own A/A uncertainty distinguishes regression from unresolved evidence.
function Perf.compare(calibration: {Perf.Pair}, samples: {Perf.Pair}): Reading
  local noise, a, b, deltas: mut {number}, mut {number}, mut {number}, mut {number} = {}, {}, {}, {}
  local ca, cb: mut {number}, mut {number} = {}, {}
  for _, pair in ipairs(calibration) do
    noise[#noise + 1], ca[#ca + 1], cb[#cb + 1] = pair.b - pair.a, pair.a, pair.b
  end
  for _, pair in ipairs(samples) do
    a[#a + 1], b[#b + 1] = pair.a, pair.b
    deltas[#deltas + 1] = pair.b - pair.a
  end
  local calibrated = Perf.distribution(noise)
  local resolution = math.max(math.abs(calibrated.low), math.abs(calibrated.high))
  local left, right, delta = Perf.distribution(a), Perf.distribution(b), Perf.distribution(deltas)
  local cleft, cright = Perf.distribution(ca), Perf.distribution(cb)
  local tail = difference(left.p95_interval, right.p95_interval)
  local ctail = difference(cleft.p95_interval, cright.p95_interval)
  local tail_resolution = radius(ctail)
  local calibration_deviation = deviations(noise, calibrated.median)
  local candidate_deviation = deviations(deltas, delta.median)
  local reasons: mut {string} = {}
  local median_unbiased = calibrated.low <= 0 and calibrated.high >= 0
  local ctl, cth, tl, th = ctail.low, ctail.high, tail.low, tail.high
  local tail_unbiased = ctl ~= nil and cth ~= nil and ctl <= 0 and cth >= 0
  local enough = #samples >= 200 and #calibration >= 200
  if not enough then reasons[#reasons + 1] = "exploratory_sample_count" end
  if tl == nil or th == nil or tail_resolution == nil then
    reasons[#reasons + 1] = "unbounded_tail_interval"
  end
  if not median_unbiased then reasons[#reasons + 1] = "biased_median_calibration" end
  if not tail_unbiased then reasons[#reasons + 1] = "biased_tail_calibration" end
  if delta.low > 0 then reasons[#reasons + 1] = "positive_median_interval" end
  if tl ~= nil and tl > 0 then reasons[#reasons + 1] = "positive_tail_interval" end
  -- Centered deviations share an estimated center: this remains a heuristic
  -- noise veto, not a confidence interval for population dispersion.
  if candidate_deviation.low > calibration_deviation.high then
    reasons[#reasons + 1] = "increased_dispersion"
  end
  local status = if #reasons == 0 then "pass" else "inconclusive" end
  if enough and ((median_unbiased and delta.low > resolution) or
      (tail_unbiased and tl ~= nil and tail_resolution ~= nil and tl > tail_resolution)) then
    status = "regression"
  end
  return { a = left, b = right, delta = delta, noise = resolution,
    calibration = calibrated, calibration_deviation = calibration_deviation,
    candidate_deviation = candidate_deviation, tail_delta = right.p95 - left.p95,
    tail_interval = tail, calibration_tail_delta = cright.p95 - cleft.p95,
    calibration_tail_interval = ctail, tail_noise = tail_resolution,
    sample_count = #samples, calibration_count = #calibration, status = status, reasons = reasons }
end

--- Require equal logical build histories, including discarded warmups. Physical
--- pages and timings are deliberately not part of this state comparison.
function Perf.check_history(a: {string}, b: {string})
  assert(#a == 6 and #b == 6, "missing build history counters")
  assert(a[5] == b[5] and a[6] == b[6], "unbalanced fixture build history")
end

--- The number in column `at` of a build history row.
local function counter(row: {string}, at: integer): number
  local value = tonumber(row[at])
  assert(value ~= nil, "build history counter " .. tostring(at) .. " is not a number")
  return value
end

--- Check the exact effect of a command outside its timed region. Reads and
--- compilation belong only to the deliberate leaf mutation workload.
function Perf.check_transition(before: {string}, after: {string}, builds?: boolean, change?: boolean)
  assert(#before == 6 and #after == 6, "missing build history counters")
  local delta = 0
  if builds == true then delta = 1 end
  assert(counter(after, 5) == counter(before, 5) + delta and
      counter(after, 6) == counter(before, 6) + delta, "unexpected build history transition")
  assert(after[4] == "PASS", "fixture build failed")
  if builds == true then
    assert(counter(after, 1) + counter(after, 2) == 6, "build lost fixture modules")
    if change == true then
      assert(counter(after, 1) > 0 and counter(after, 3) > 0, "leaf edit read/compiled no modules")
    else
      assert(after[1] == "0" and after[2] == "6" and after[3] == "0", "no-op read/compiled modules")
    end
  else
    for i = 1, 6 do
      assert(before[i] == after[i], "non-building command changed build counters")
    end
  end
end

local record Fixture
  binary: string
  root: string
  host: string
  portable: string
  host_tool: string
  mut logs: string
  mut output: string
  env: {string:string}
end

local record Workload
  name: string
  args: {string}
  batch: integer
  executable?: string
  change?: boolean
  builds?: boolean
  ran?: integer
  stood?: integer
end

local record Observation
  phase: string
  workload: string
  pair: integer
  label: string
  elapsed_ns: integer
  batch: integer
  argv: {string}
  cwd: string
  stdout: string
  stderr: string
  before: {string}
  after: {string}
  mut leaf_value?: integer
end

--- A value as the JSON files hold it: itself, and `null` where it is missing, which a record's missing field
--- would leave out (doc/performance.md: an unbounded side is `null`).
local function shown(value?: number): number | Json.Null
  if value == nil then return Json.null end
  return value
end

--- An [`Perf.Interval`] as the JSON files hold it.
local record IntervalJson
  low: number | Json.Null
  high: number | Json.Null
  lower_bounded: boolean
  upper_bounded: boolean
end

--- A [`Perf.Distribution`] as the JSON files hold it.
local record DistributionJson
  median: number
  p95: number
  low: number
  high: number
  p95_interval: IntervalJson
end

--- A [`Reading`] as the JSON files hold it.
local record ReadingJson
  a: DistributionJson
  b: DistributionJson
  delta: DistributionJson
  noise: number
  calibration: DistributionJson
  calibration_deviation: DistributionJson
  candidate_deviation: DistributionJson
  tail_delta: number
  tail_interval: IntervalJson
  calibration_tail_delta: number
  calibration_tail_interval: IntervalJson
  tail_noise: number | Json.Null
  sample_count: integer
  calibration_count: integer
  status: string
  reasons: {string}
end

local function interval_json(bounds: Perf.Interval): IntervalJson
  return { low = shown(bounds.low), high = shown(bounds.high),
    lower_bounded = bounds.lower_bounded, upper_bounded = bounds.upper_bounded }
end

local function distribution_json(d: Perf.Distribution): DistributionJson
  return { median = d.median, p95 = d.p95, low = d.low, high = d.high, p95_interval = interval_json(d.p95_interval) }
end

local function reading_json(r: Reading): ReadingJson
  return { a = distribution_json(r.a), b = distribution_json(r.b), delta = distribution_json(r.delta),
    noise = r.noise, calibration = distribution_json(r.calibration),
    calibration_deviation = distribution_json(r.calibration_deviation),
    candidate_deviation = distribution_json(r.candidate_deviation), tail_delta = r.tail_delta,
    tail_interval = interval_json(r.tail_interval), calibration_tail_delta = r.calibration_tail_delta,
    calibration_tail_interval = interval_json(r.calibration_tail_interval), tail_noise = shown(r.tail_noise),
    sample_count = r.sample_count, calibration_count = r.calibration_count, status = r.status,
    reasons = r.reasons }
end

--- What `command` keeps when a command does not run or does not succeed.
local record Failure
  argv: {string}
  trouble?: string
  result?: Child.Result
end

--- The build history counters of a fixture before and after a command.
local record Counters
  before: {string}
  after: {string}
end

--- Writes `value` to `path` as compact JSON: this file runs on the pinned
--- release too (ci/bootstrap-files.txt), whose [`Json.EncodeOptions`] has
--- `pretty` and not the tree's `layout`, so it names neither.
local function save(path: string, value: any)
  assert(Fs.write(path, assert(Json.encode_any(value)) .. "\n"))
end

local function command(argv: {string}, fixture: Fixture): Child.Result
  local result, trouble = Child.run(argv, { cwd = fixture.root, env = fixture.env,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  if result == nil then
    if fixture.logs ~= "" then
      local failure: Failure = { argv = argv, trouble = tostring(trouble) }
      save(fixture.logs .. "/failure.json", failure)
    end
    error(trouble)
  end
  if not result.ok or result.truncated then
    if fixture.logs ~= "" then
      local failure: Failure = { argv = argv, result = result }
      save(fixture.logs .. "/failure.json", failure)
    end
    error(table.concat(argv, " ") .. ": " .. (result.stderr or "") .. (result.stdout or ""))
  end
  return result
end

local function leaf(fixture: Fixture, value: integer)
  assert(Fs.write(fixture.root .. "/leaf.tl", "local record Leaf end\n" ..
      "function Leaf.value(): integer return " .. tostring(value) .. " end\nreturn Leaf\n"))
  assert(Fs.set_mtime(fixture.root .. "/leaf.tl", 1000000000, value))
end

local function latest_build(fixture: Fixture): {string}
  local db = assert(Sqlite.open(fixture.output .. "/build.db"))
  local rows = assert(db:rows(
    "SELECT compiled, cached, read, verdict, run, (SELECT COUNT(*) FROM builds) FROM builds ORDER BY run DESC LIMIT 1"))
  assert(db:close())
  local row = rows[1]
  assert(#rows == 1 and row ~= nil and row:text(4) == "PASS", "missing successful build counters")
  -- The counters are integers and the verdict text, each said as text here.
  local cells: mut {string} = {}
  for i = 1, row:count() do
    cells[i] = row:as_text(i) or ""
  end
  return cells
end

--- Writes the sources of a new fixture at `root`, run by `binary`, and
--- returns it with the clock reading after which its sources are settled
--- ([`settled_fixture`] waits for it and builds). The four fixtures of a run
--- are written first and then built, so the run waits for settled sources
--- once, not once per fixture.
local function fixture_sources(binary: string, root: string): Fixture, integer
  assert(Fs.mkdirs(root .. "/cmd/noop"))
  local env: mut {string: string} = {}
  for name, value in pairs(Env.all()) do
    env[name] = value
  end
  for name in pairs(env) do
    if name:sub(1, 7) == "COSMIC_" then env[name] = nil end
  end
  env["COSMIC_TREE"] = root
  env["COSMIC_AUTO_BOOT"] = "0"
  env["COSMIC_BUILD_CACHE"] = "0"
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_PORTABLE_CACHE"] = root .. "/portable-cache"
  -- Beside the fixture, so its build directory, and the logs kept there,
  -- stay in the result directory rather than the user's cache.
  env["COSMIC_BUILD_HOME"] = root .. "-build"
  local f: Fixture = { binary = binary, root = root, host = root .. "/host",
    portable = root .. "/portable", host_tool = root .. "/host-tool",
    logs = "", output = "", env = env }
  -- Retained baselines predate the directory resolver. Ask each artifact
  -- for its own rule outside the measurements, selecting the legacy rule
  -- only when its store has no resolver module.
  local resolved = command({ binary, "-e", [[
local S = require("cosmic.store")
local E = require("cosmic.env")
local root = assert(E.get("COSMIC_TREE"))
local paths, _ = S.source("internal.build.paths")
if paths ~= nil then
  print(require("internal.build.paths").required(root))
else
  print(root .. "/o")
end
]] }, f)
  f.output = (resolved.stdout or ""):gsub("\n$", "")
  assert(f.output ~= "", "artifact named no generated directory")
  f.logs = f.output .. "/perf"
  assert(Fs.mkdirs(f.logs))
  leaf(f, 1)
  assert(Fs.write(root .. "/branch.tl", [[local Leaf = require("leaf")
local record Branch end
function Branch.value(): integer return Leaf.value() end
return Branch
]]))
  assert(Fs.write(root .. "/spare.tl", [[local record Spare end
function Spare.value(): integer return 7 end
return Spare
]]))
  assert(Fs.write(root .. "/branch_test.tl", [[local Branch = require("branch")
local function test_value() assert(Branch.value() > 0) end
]]))
  assert(Fs.write(root .. "/spare_test.tl", [[local Spare = require("spare")
local function test_value() assert(Spare.value() == 7) end
]]))
  assert(Fs.write(root .. "/cmd/noop/main.tl", [[local Branch = require("branch")
local Spare = require("spare")
return function(_argv: {string}): integer
  assert(Branch.value() > 0 and Spare.value() == 7)
  return 0
end
]]))
  -- Keep explicit modification times, but wait for the real change times
  -- before building: no-op samples must not include unsettled source reads.
  for _, path in ipairs({ "branch.tl", "spare.tl", "branch_test.tl", "spare_test.tl", "cmd/noop/main.tl" }) do
    assert(Fs.set_mtime(root .. "/" .. path, 1000000000))
  end
  -- These writes and timestamp updates have all finished: their change
  -- times are no later than this clock reading. Stage trusts metadata only
  -- after both times are two seconds old; wait outside every timed command.
  return f, Clock.now_ns() + Clock.seconds(2)
end

--- Waits until `deadline`, when the sources [`fixture_sources`] wrote for
--- `f` are settled, then builds and tests `f` and records what it is.
local function settled_fixture(f: Fixture, deadline: integer)
  local binary = f.binary
  while true do
    local remaining = deadline - Clock.now_ns() + 1
    if remaining <= 0 then break end
    assert(Clock.sleep(remaining))
  end
  local setup: mut {Child.Result} = {}
  setup[#setup + 1] = command({ binary, "build", "--host" }, f)
  assert(Fs.write(f.host, assert(Fs.read(f.output .. "/bin/noop")), 493))
  setup[#setup + 1] = command({ binary, "build" }, f)
  assert(Fs.write(f.portable, assert(Fs.read(f.output .. "/bin/noop")), 493))
  setup[#setup + 1] = command({ binary, "test" }, f)
  setup[#setup + 1] = command({ binary, "test" }, f)
  -- Produce a native tool from its own trusted core, preserving its database.
  -- This is setup, not part of a startup timing.
  local source = 'local A = require("internal.build.artifact") local F = require("cosmic.fs") ' ..
    "local bytes = assert(F.read(" .. Json.quote(binary) .. ")) " ..
    "local parts = assert(A.split(bytes)) local core = assert(A.trusted_core()) " ..
    "local program = assert(A.host_program(core, parts.database)) " ..
    "assert(F.write(" .. Json.quote(f.host_tool) .. ", program, 493))"
  setup[#setup + 1] = command({ binary, "-e", source }, f)
  save(f.logs .. "/setup.json", setup)
  local facts = [[
local A = require("internal.build.artifact")
local J = require("cosmic.json")
local H = require("cosmic.hash")
local S = require("cosmic.store")
local Sqlite = require("cosmic.sqlite")

local c = assert(A.trusted_core())
local basis = S.meta("runtime_basis") or ""
local boot = S.meta("boot_hash") or ""
local version = assert(J.encode(Sqlite.version))
local digest = assert(J.encode(H.hex_sha256(c.bytes)))
local runtime = assert(J.encode(basis))
local boot_hash = assert(J.encode(boot))
print('{"sqlite":' .. version .. ',"core_sha256":' .. digest .. ',"target":' .. tostring(c.target_id) ..
  ',"configuration":' .. tostring(c.configuration_id) .. ',"runtime_basis":' .. runtime ..
  ',"boot_hash":' .. boot_hash .. '}')
]]
  local information = command({ binary, "-e", facts }, f)
  assert(Fs.write(f.logs .. "/runtime.json", information.stdout or ""))
  local compiler = command({ binary, "sql", "--store",
    "SELECT key,CAST(value AS TEXT) AS identity FROM meta WHERE key IN ('compiler','compiled_by') ORDER BY key" }, f)
  assert(Fs.write(f.logs .. "/compiler.tsv", compiler.stdout or ""))
  local plans = command({ binary, "sql", "--store",
    "EXPLAIN QUERY PLAN SELECT path FROM imports WHERE requires='cosmic.sqlite'" }, f)
  assert(Fs.write(f.logs .. "/query-plan.txt", (plans.stdout or "") .. (plans.stderr or "")))
end

local function workloads(): {Workload}
  return {
    { name = "portable_startup", args = {}, batch = 5, executable = "portable" },
    { name = "host_startup", args = {}, batch = 5, executable = "host" },
    { name = "tool_startup", args = { "-e", "" }, batch = 5 },
    { name = "native_tool_startup", args = { "-e", "" }, batch = 5, executable = "host_tool" },
    { name = "first_require", args = { "-e", "assert(require('cosmic.sqlite'))" }, batch = 5 },
    { name = "require_closure", args = { "-e", "assert(require('cosmic.sqlite')) " ..
        "assert(require('cosmic.json')) assert(require('cosmic.child'))" }, batch = 5 },
    { name = "exact_docs", builds = true, args = { "docs", "Fs.read" }, batch = 1 },
    { name = "uses", builds = true, args = { "uses", "Fs.read" }, batch = 1 },
    { name = "reverse_imports", args = { "sql", "--store",
      "SELECT path FROM imports WHERE requires='cosmic.sqlite' ORDER BY path" }, batch = 1 },
    { name = "outgoing_uses", args = { "sql", "--store",
      "SELECT module,symbol,line FROM uses WHERE from_module='cosmic.sqlite' ORDER BY module,symbol,line" }, batch = 1 },
    { name = "embed_portable", builds = true, args = { "build" }, batch = 1 },
    { name = "embed_host", builds = true, args = { "build", "--host" }, batch = 1 },
    { name = "noop_test", builds = true, args = { "test" }, batch = 1, ran = 0, stood = 2 },
    { name = "full_fixture_test", builds = true, args = { "test" }, batch = 1, ran = 2, stood = 0 },
    { name = "leaf_edit_test", builds = true, args = { "test" }, batch = 1, change = true, ran = 1, stood = 1 },
  }
end

local function measure(f: Fixture, w: Workload, phase: string, pair: integer,
                       label: string, leaf_value: integer): Observation
  local executable = f.binary
  local w_executable = w.executable
  if w_executable == "portable" then
    executable = f.portable
  elseif w_executable == "host" then
    executable = f.host
  elseif w_executable == "host_tool" then
    executable = f.host_tool
  end
  local argv = { executable }
  for _, word in ipairs(w.args) do
    argv[#argv + 1] = word
  end
  if w.change == true then
    -- Both phases see the same new content, never an earlier verdict.
    leaf(f, leaf_value)
  end
  if w.name == "full_fixture_test" then
    local db = assert(Sqlite.open(f.output .. "/build.db", { writable = true }))
    assert(db:exec("DELETE FROM verdicts"))
    assert(db:close())
  end
  local before = latest_build(f)
  local result: Child.Result?
  local start = Clock.monotonic_ns()
  for _ = 1, w.batch do
    result = command(argv, f)
  end
  local elapsed = Clock.monotonic_ns() - start
  local last = assert(result, "a workload runs its command at least once")
  local stdout, stderr = last.stdout or "", last.stderr or ""
  local observation: Observation = { phase = phase, workload = w.name, pair = pair, label = label,
    elapsed_ns = elapsed, batch = w.batch, argv = argv, cwd = f.root,
    stdout = stdout, stderr = stderr, before = before, after = latest_build(f) }
  if w.change == true then observation.leaf_value = leaf_value end
  save(f.logs .. "/current.json", observation)
  if w.name == "exact_docs" then
    assert(stdout:find("Fs.read", 1, true), "docs did not return Fs.read")
  elseif w.name == "uses" then
    assert(stdout:find("cosmic/", 1, true) and stdout:find(".tl:", 1, true), "uses returned no locations")
  elseif w.name == "reverse_imports" then
    assert(stdout:find("cosmic.store", 1, true), "reverse imports omitted cosmic.store")
  elseif w.name == "outgoing_uses" then
    assert(stdout:find("cosmic.", 1, true), "outgoing uses returned no symbols")
  elseif w.name:find("startup", 1, true) or w.name:find("require", 1, true) then
    assert(stdout == "" and stderr == "", "startup/require unexpectedly produced output")
  end
  local w_ran = w.ran
  if w_ran ~= nil then
    local ran, stood = (stdout .. stderr):match("; (%d+) ran, (%d+) stood")
    assert(tonumber(ran) == w_ran and tonumber(stood) == w.stood,
      w.name .. ": unexpected test counters: " .. stdout .. stderr)
    assert(not (stdout .. stderr):find("test: SKIP", 1, true), "fixture skipped a test")
  end
  Perf.check_transition(before, observation.after, w.builds, w.change)
  local counters: Counters = { before = before, after = observation.after }
  save(f.logs .. "/counters.json", counters)
  return observation
end

local function run_pairs(a: Fixture, b: Fixture, w: Workload, phase: string,
                         count: integer, raw: mut {Observation}, offset: integer, mutation_offset: integer): {Perf.Pair}
  local paired: mut {Perf.Pair} = {}
  local observations: mut {Observation} = {}
  -- Three discarded warmups follow exactly the same preparation and checks.
  for i = 1, count + 3 do
    local first, second: Observation, Observation
    if i % 2 == 1 then
      first = measure(a, w, phase, offset + i, "a", mutation_offset + i)
      second = measure(b, w, phase, offset + i, "b", mutation_offset + i)
    else
      second = measure(b, w, phase, offset + i, "b", mutation_offset + i)
      first = measure(a, w, phase, offset + i, "a", mutation_offset + i)
    end
    observations[#observations + 1] = first
    observations[#observations + 1] = second
    save(a.logs .. "/" .. phase .. "-" .. w.name .. ".json", observations)
    Perf.check_history(first.before, second.before)
    Perf.check_history(first.after, second.after)
    if i > 3 then
      raw[#raw + 1] = first
      raw[#raw + 1] = second
      paired[#paired + 1] = { a = first.elapsed_ns / w.batch, b = second.elapsed_ns / w.batch }
    end
  end
  return paired
end

--- A benchmark input as retained in the output directory.
local record Artifact
  input: string
  retained: string
  sha256: string
  bytes: integer
end

--- One fixture directory and the retained artifact it runs.
local record Entry
  id: string
  phase: string
  label: string
  artifact_index: integer
  root: string
end

--- The controller process that ran the benchmark.
local record Controller
  path: string
  sha256: string
  pin?: string
end

--- What `metadata.json` records of a run.
local record Metadata
  cache: string
  sandbox: string
  cold_io: string
  peak_rss: string
  pairs: integer
  protocol: string
  adaptive_repeat: boolean
  exploratory: boolean
  host: sys.Uname
  cpu_features: {string}
  controller_sqlite: string
  cpuinfo?: string
  kernel?: string
  artifacts: {Artifact}
  controller: Controller
  script_sha256: string
  workload: string
  timer_overhead_ns: DistributionJson
  baseline_commit?: string
  candidate_commit?: string
  fixtures: {Entry}
  counter_columns: {string}
  mut supervisor_with_true_ns?: DistributionJson | string
end

--- The shared body of [`Perf.benchmark`] and [`Perf.rehearse`]: `count` sample pairs
--- after three discarded warmups, and `probes` timings of `/usr/bin/true`.
local function experiment(argv: {string}, count: integer, probes: integer, program: string): integer
  local selected: mut {Workload} = {}
  for _, w in ipairs(workloads()) do
    if argv[5] == nil or argv[5] == w.name then selected[#selected + 1] = w end
  end
  assert(#selected > 0, "unknown workload: " .. (argv[5] or ""))
  local given_output = assert(argv[3], "missing output directory")
  assert(not assert(Fs.status(given_output)).exists, "output directory must not already exist")
  assert(Fs.mkdirs(given_output))
  local output = assert(Fs.absolute(given_output))
  local binaries: mut {string} = {}
  local artifacts: mut {Artifact} = {}
  local cpuinfo, _ = Fs.read("/proc/cpuinfo")
  local kernel, _ = Fs.read("/proc/version")
  local controller = assert(Proc.executable())
  local script = assert(Fs.absolute(program))
  local pin_path = script:gsub("/internal/build/perf.tl$", "/ci/cosmic-driver.pin")
  local pin, _ = Fs.read(pin_path)
  local timer: mut {number} = {}
  for _ = 1, 100 do
    local start = Clock.monotonic_ns()
    timer[#timer + 1] = Clock.monotonic_ns() - start
  end
  for i = 1, 2 do
    local input = assert(Fs.absolute((assert(argv[i], "missing artifact"))))
    local bytes = assert(Fs.read(input))
    local retained = output .. "/artifact-" .. tostring(i)
    assert(Fs.write(retained, bytes, 493))
    binaries[#binaries + 1] = retained
    artifacts[#artifacts + 1] = { input = input, retained = retained, sha256 = Hash.hex_sha256(bytes), bytes = #bytes }
  end
  local manifest: {Entry} = {
    { id = "aa-a", phase = "aa", label = "a", artifact_index = 1, root = output .. "/aa-a" },
    { id = "aa-b", phase = "aa", label = "b", artifact_index = 1, root = output .. "/aa-b" },
    { id = "ab-a", phase = "ab", label = "a", artifact_index = 1, root = output .. "/ab-a" },
    { id = "ab-b", phase = "ab", label = "b", artifact_index = 2, root = output .. "/ab-b" },
  }
  local metadata: Metadata = { cache = "warm OS page cache, fresh process per command",
    sandbox = "unsandboxed fixtures; no shared compile or verdict cache",
    cold_io = "unmeasured", peak_rss = "unmeasured", pairs = count,
    protocol = "fixed-sample-v3", adaptive_repeat = false, exploratory = count < 200,
    host = assert(sys.uname()), cpu_features = sys.cpu_features(),
    controller_sqlite = Sqlite.version, cpuinfo = cpuinfo,
    kernel = kernel, artifacts = artifacts,
    controller = { path = controller, sha256 = Hash.hex_sha256((assert(Fs.read(controller)))), pin = pin },
    script_sha256 = Hash.hex_sha256((assert(Fs.read(script)))),
    workload = argv[5] or "all",
    timer_overhead_ns = distribution_json(Perf.distribution(timer)),
    baseline_commit = Env.read("COSMIC_PERF_BASELINE_COMMIT"),
    candidate_commit = Env.read("COSMIC_PERF_CANDIDATE_COMMIT"),
    fixtures = manifest,
    counter_columns = { "compiled", "cached", "read", "verdict", "run", "builds" } }
  save(output .. "/metadata.json", metadata)
  local fixtures: mut {Fixture} = {}
  local settled_at: mut {integer} = {}
  for _, entry in ipairs(manifest) do
    local binary = binaries[entry.artifact_index]
    assert(binary ~= nil, "the manifest names an artifact that was not retained")
    local f, at = fixture_sources(binary, entry.root)
    fixtures[#fixtures + 1] = f
    settled_at[#settled_at + 1] = at
  end
  for i, f in ipairs(fixtures) do
    settled_fixture(f, (assert(settled_at[i])))
  end
  local a, aa, parent, b = fixtures[1], fixtures[2], fixtures[3], fixtures[4]
  assert(a ~= nil and aa ~= nil and parent ~= nil and b ~= nil, "the manifest names four fixtures")
  local afacts = assert(Json.decode_object((assert(Fs.read(a.logs .. "/runtime.json")))))
  local bfacts = assert(Json.decode_object((assert(Fs.read(b.logs .. "/runtime.json")))))
  assert(rawequal(afacts["target"], bfacts["target"]) and
      rawequal(afacts["configuration"], bfacts["configuration"]),
    "baseline and candidate must use the same target/configuration")
  local has_true, _ = Fs.status("/usr/bin/true")
  if has_true ~= nil and has_true.exists then
    local supervisor: mut {number} = {}
    for _ = 1, probes do
      local start = Clock.monotonic_ns()
      command({ "/usr/bin/true" }, a)
      supervisor[#supervisor + 1] = Clock.monotonic_ns() - start
    end
    metadata.supervisor_with_true_ns = distribution_json(Perf.distribution(supervisor))
  else
    metadata.supervisor_with_true_ns = "unmeasured: /usr/bin/true unavailable"
  end
  save(output .. "/metadata.json", metadata)
  local raw: mut {Observation} = {}
  local summaries: mut {string:ReadingJson} = {}
  local failed = false
  local stride = ((count + 4) // 2) * 2
  for index, w in ipairs(selected) do
    -- All four histories match only at workload boundaries, not between
    -- phases. Independent pairs advance once each through the same inputs.
    local before = latest_build(a)
    for _, f in ipairs(fixtures) do
      Perf.check_history(before, latest_build(f))
    end
    local mutation_offset = 1000 + index * stride
    local calibration = run_pairs(a, aa, w, "aa", count, raw, index * stride * 2, mutation_offset)
    local samples = run_pairs(parent, b, w, "ab", count, raw, index * stride * 2 + stride, mutation_offset)
    local after = latest_build(a)
    for _, f in ipairs(fixtures) do
      Perf.check_history(after, latest_build(f))
    end
    local compared = Perf.compare(calibration, samples)
    summaries[w.name] = reading_json(compared)
    failed = failed or compared.status ~= "pass"
    save(output .. "/raw.json", raw)
    save(output .. "/summary.json", summaries)
    print(string.format("%s: %s; median %.3f -> %.3f ms; A/A resolution %.3f ms",
      w.name, compared.status, compared.a.median / 1e6, compared.b.median / 1e6, compared.noise / 1e6))
    if #compared.reasons > 0 then print(w.name .. ": " .. table.concat(compared.reasons, ", ")) end
  end
  if failed then return 2 end
  return 0
end

--- Run independently retained artifacts in new fixture directories. Status 1
--- means a command/counter failed; status 2 means a measured regression or an
--- unresolved comparison. Neither is a passing performance gate. `program` is
--- this script's own path.
function Perf.benchmark(argv: {string}, program: string): integer
  if argv[1] == nil or argv[2] == nil or argv[3] == nil or argv[6] ~= nil then
    print("usage: bin/perf <baseline> <candidate> <new-output-directory> [pairs=200] [workload]")
    return 1
  end
  local count: integer = 200
  local given_pairs = argv[4]
  if given_pairs ~= nil then
    local parsed = tonumber(given_pairs)
    assert(parsed ~= nil, "pairs must be a number")
    local whole = math.tointeger(parsed)
    assert(whole ~= nil and whole >= 30 and whole <= 2000, "pairs must be an integer from 30 to 2000")
    count = whole
  end
  return experiment(argv, count, 30, program)
end

--- The same preparation, history, order and counter checks as [`Perf.benchmark`],
--- for tests of the fixture lifecycle, whose elapsed times are ignored. The
--- pair count is `argv[4]` (required): six to 29, the fewest a median interval
--- takes and below the benchmark's minimum. It draws six supervisor probes. It
--- is no benchmark: only [`Perf.benchmark`] validates a count fit to compare.
function Perf.rehearse(argv: {string}, program: string): integer
  local count = math.tointeger(tonumber(argv[4]))
  assert(count ~= nil and count >= 6 and count < 30,
    "lifecycle pairs must be an integer from 6 to 29")
  return experiment(argv, count, 6, program)
end

--- The entry point: [`Perf.benchmark`] with this script's path, Lua's `arg[0]`.
function Perf.main(argv: {string}): integer
  return Perf.benchmark(argv, (assert(arg[0], "perf: no script path")))
end

return Perf
