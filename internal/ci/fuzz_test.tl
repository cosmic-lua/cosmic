local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local DriverFixture = require("internal.ci.driver_fixture")
local Fs = require("cosmic.fs")
local Descriptor = require("internal.ci.descriptor")
local Fuzz = require("internal.ci.fuzz")
local Maps = require("internal.ci.maps")
local Seams = require("internal.ci.seams")
local Test = require("cosmic.test")

-- These tests start this program (the pinned driver's own cosmic, or a copy of it
-- as the bootstrap), which a worker on a sealed database does not have whole.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = {
    { path = "cmd/ci/", letters = "r" },
    { path = "internal/ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
    { path = "internal/ci/testdata/fuzz/", letters = "r" },
  },
  timeout = 300,
}

--- A number a closure shares with the test that made it.
local record Count
  mut value: integer
end

--- A yes or no a closure shares with the test that made it.
local record Flag
  mut value: boolean
end

local function write(path: string, data: string, mode?: integer)
  assert(Fs.mkdirs(Fs.dirname(path)))
  assert(Fs.write(path, data, mode))
end

local function read(path: string): string return (assert(Fs.read(path))) end

local function test_header_names_the_seed_and_iterations()
  assert(Fuzz.header("42", "2000") == "FUZZ_SEED=42 FUZZ_ITERS=2000\n\n" ..
      "A failure's report names the FUZZ_CASE that checks its input again," ..
      " and its iteration under this seed.\n")
end

--- A function returning `text` `size` bytes at a time, then "".
local function pieces(text: string, size: integer): function(): string
  local at: Count = { value = 1 }
  return function(): string
    local piece = text:sub(at.value, at.value + size - 1)
    at.value = at.value + size
    return piece
  end
end

--- What GNU grep, cut and head (coreutils 9.4, under LC_ALL=C)
--- make of the `n`th of [`outputs()`], kept
--- in testdata/fuzz/. It is the reference the driver's Teal must match;
--- a host's own tools may differ (BSD cut, on macOS, leaves a last line
--- unended). It was written by
---
---     grep '^test: FAIL' "$OUT" | cut -c1-300 | head -30 || true
---     echo
---     grep -v -e '^build:' -e '^test: ' "$OUT" | cut -c1-300 | head -60 || true
---
--- with `$OUT` each output in turn; change [`outputs()`] and they must be
--- written again.
local function expected(n: integer): string
  return (assert(Fs.read("internal/ci/testdata/fuzz/failure-" .. tostring(n) .. ".txt")))
end

--- Outputs where a line's length, its end, or a chunk's edge counts.
local function outputs(): {string}
  local many: mut {string} = {}
  for i = 1, 40 do
    many[#many + 1] = "test: FAIL " .. tostring(i) .. "\n"
  end
  for i = 1, 70 do
    many[#many + 1] = "report " .. tostring(i) .. "\n"
  end
  local wide: mut {string} = {}
  for i = 1, 45 do
    wide[#wide + 1] = tostring(i) .. string.rep("w", 70000)
  end
  return {
    "", "\n", "\n\n", "a", "a\n", "a\n\nb", "\nb",
    "build: PASS\ntest: PASS a\ntest: FAIL b\nreport one\n" ..
      "test: FAIL c\n\n" .. string.rep("x", 400) .. "\nlast",
    table.concat(many),
    string.rep("y", 200000) .. "\n" .. string.rep("short\n", 45),
    table.concat(wide, "\n"),
    table.concat(wide, "\n") .. "\n",
  }
end

local function test_failure_matches_the_shell_it_replaced()
  local prefix = "\nThe inputs are in the run's artifact whose name begins fuzz-inputs-7;" ..
    " once fixed, keep each in testdata/fuzz/<property>/ as its report says." ..
    "\n\n~~~~\n"
  for n, output in ipairs(outputs()) do
    local want = prefix .. expected(n) .. "~~~~\n"
    for _, size in ipairs({ 1, 7, 65536 }) do
      if size > 1 or #output < 10000 then
        local text = Fuzz.failure(pieces(output, size), "7")
        assert(text == want, "output " .. tostring(n) .. " in pieces of " ..
            tostring(size) .. " differs:\n" .. text .. "\nfrom:\n" .. want)
      end
    end
  end
end

local function test_failure_bounds_what_it_lists()
  local parts: mut {string} = {}
  for i = 1, 40 do
    parts[#parts + 1] = "test: FAIL " .. tostring(i) .. "\n"
  end
  for i = 1, 70 do
    parts[#parts + 1] = "report " .. tostring(i) .. "\n"
  end
  local text = Fuzz.failure(pieces(table.concat(parts), 5), "1")
  assert(text:find("test: FAIL 30\n\n", 1, true) ~= nil and
      not text:find("test: FAIL 31", 1, true), "failing lines were not bounded")
  assert(text:find("report 60\n~~~~\n", 1, true) ~= nil and
      not text:find("report 61", 1, true), "report lines were not bounded")
end

local function test_failure_lists_the_failing_summary()
  local text = Fuzz.failure(pieces("test: FAIL  a_test test_b: no\n" ..
      "test: 1 of 2 tests failed, 0 infrastructure errors, 9 ms\nreport\n", 7), "1")
  assert(text:find("test: 1 of 2 tests failed, 0 infrastructure errors, 9 ms\n", 1, true), text)
end

local function test_failure_stops_reading_once_it_has_its_lines()
  local read_after: Flag = { value = false }
  local served: Count = { value = 0 }
  local lines = string.rep("test: FAIL x\n", 30) .. string.rep("report\n", 60)
  local text = Fuzz.failure(function(): string
    served.value = served.value + 1
    if served.value == 1 then return lines end
    read_after.value = true
    return ""
  end, "1")
  assert(not read_after.value, "it read past the lines it keeps")
  assert(select(2, text:gsub("report\n", "")) == 60)
end

local function test_scan_keeps_every_slow_test_and_how_far_the_run_was()
  local output = "build: 1 modules\n" ..
    "test: slow: lang/c_fuzz_test.tl:test_c took 6 min 2 s\n" ..
    "test: running 184/225 tests, 38 min 13 s\n" ..
    "test: slow: lang/d_fuzz_test.tl:test_d took 21 min 0 s\n" ..
    "some report"
  local scanned = Fuzz.scan(pieces(output, 7))
  assert(#scanned.slow == 2 and scanned.slow[1] == "slow: lang/c_fuzz_test.tl:test_c took 6 min 2 s" and
      scanned.slow[2] == "slow: lang/d_fuzz_test.tl:test_d took 21 min 0 s", table.concat(scanned.slow, "|"))
  assert(scanned.running == "test: running 184/225 tests, 38 min 13 s")
  assert(#Fuzz.scan(pieces("test: PASS\n", 65536)).slow == 0)
end

local function test_scan_and_the_summary_keep_the_properties_a_run_stopped_early()
  local line = "test: fuzz: 2 properties stopped by FUZZ_SECONDS: a drew 70 of 10000 inputs, b drew 64 of 10000 inputs"
  local scanned = Fuzz.scan(pieces("test: PASS\n" .. line .. "\n", 5))
  assert(scanned.stopped == line, tostring(scanned.stopped))
  local text = Fuzz.slow_summary(scanned)
  assert(text:find("~~~~\n" .. line .. "\n~~~~\n", 1, true), text)
  assert(Fuzz.slow_summary(Fuzz.scan(pieces("test: PASS\n", 5))) == "")
end

local function test_scan_reads_a_line_that_names_what_stopped_whole()
  local long = "test: fuzz: 9 properties stopped by FUZZ_SECONDS: " .. ("x"):rep(600)
  local scanned = Fuzz.scan(pieces(long .. "\n", 65536))
  assert(scanned.stopped == long, "the line was cut at " .. tostring(#(scanned.stopped or "")))
end

local function test_scan_bounds_the_slow_tests_it_keeps()
  local lines: mut {string} = {}
  for i = 1, 100 do
    lines[i] = "test: slow: t" .. tostring(i) .. " took 6 min 0 s"
  end
  local scanned = Fuzz.scan(pieces(table.concat(lines, "\n") .. "\n", 65536))
  assert(#scanned.slow == 60 and scanned.slow[60] == "slow: t60 took 6 min 0 s")
end

--- Runs `work` with the checked core stood in for in this process: [`Fuzz.execute`]'s start of it is given to `core`,
--- which returns what the core says and the status it ends with.
local function with_core(core: function(argv: {string}, options: Child.Options): string, integer, work: function())
  local seams = Seams.calls()
  local run = seams.child_run
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    local given = assert(options)
    assert(assert(argv[1]):match("/o/sanitized/bin/cosmic$") ~= nil, argv[1])
    local says, code = core(argv, given)
    local out = given.stdout
    if out is integer then
      assert(given.stderr == "stdout", "the core's errors go elsewhere than its output")
      assert(Descriptor.put(out, says))
    else
      error("the core was given no file for its output")
    end
    return { code = code, ok = code == 0, timed_out = false, stdout = "", stderr = "", captured = {}, truncated = false }, ""
  end
  local ran, raised = pcall(work)
  seams.child_run = run
  if not ran then error(raised, 0) end
end

--- A core that says what it was given and ran with, and ends with `exit`.
local function telling(exit: integer): function({string}, Child.Options): string, integer
  return function(argv: {string}, options: Child.Options): string, integer
    local env = assert(options.env)
    local named: mut {string} = { "env:" }
    for _, name in ipairs({ "FUZZ_SEED", "FUZZ_ITERS", "COSMIC_AUTO_BOOT", "COSMIC_TEST_TIMEOUT", "TMPDIR",
        "FUZZ_SECONDS", "COSMIC_TEST_DEADLINE" }) do
      named[#named + 1] = env[name] or ""
    end
    return table.concat({ "args: " .. table.concat(argv, " ", 2), table.concat(named, " "),
      "cwd: " .. assert(Fs.absolute(assert(options.cwd))), "build: PASS", "test: FAIL ./build/a_fuzz_test.tl", "the report" }, "\n") .. "\n", exit
  end
end

--- A checkout whose checked core is `core`, a script where a test starts it.
local function fake_checkout(root: string, core?: string)
  write(root .. "/internal/build/paths.tl", "local record Paths end\nfunction Paths.main(argv: {string}): integer\n  print(assert(argv[1]) .. \"/o\")\n  return 0\nend\nreturn Paths\n")
  write(root .. "/AGENTS.md", "fixture\n")
  write(root .. "/o/sanitized/bin/cosmic", core or "fixture core\n", 0x1ed)
end

local function test_execute_runs_the_checked_core_on_every_property(tmp: string)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root)
  assert(Fs.mkdirs(temp))
  local log_fd = assert(Descriptor.open_write(tmp .. "/log"))
  local summary: mut {string} = {}
  local ended: Count = { value = -1 }
  with_core(telling(3), function()
    ended.value = Fuzz.execute({ root = root, temp = temp,
      env = { FUZZ_SEED = "9", FUZZ_ITERS = "5", PATH = "/usr/bin:/bin" },
      log = log_fd,
      summarize = function(text: string) summary[#summary + 1] = text end })
  end)
  local status = ended.value
  assert(Descriptor.close(log_fd))
  assert(status == 3, tostring(status))
  local out = read(temp .. "/fuzz.out")
  assert(out == read(tmp .. "/log"), "the log differs from the kept output")
  assert(out:find("args: test --fuzz-deep\n", 1, true), out)
  assert(out:find("env: 9 5 0 1200 " .. temp .. "/fuzz 120 9900\n", 1, true), out)
  assert(out:find("cwd: " .. assert(Fs.absolute(root)) .. "\n", 1, true), out)
  local exists = assert(Fs.status(temp .. "/fuzz")).is_dir
  assert(exists, "the scratch directory was not made")
  assert(#summary == 2 and summary[1] == Fuzz.header("9", "5") and
      summary[2] == Fuzz.failure(pieces(out, 65536), "9"), table.concat(summary))
  assert(assert(summary[2]):find("~~~~\ntest: FAIL ./build/a_fuzz_test.tl\n\n", 1, true))
end

local function test_execute_takes_the_seconds_and_the_tests_a_job_names(tmp: string)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root)
  assert(Fs.mkdirs(temp))
  local log_fd = assert(Descriptor.open_write(tmp .. "/log"))
  local ended: Count = { value = -1 }
  with_core(telling(0), function()
    ended.value = Fuzz.execute({ root = root, temp = temp, selectors = { "core", "lang/a_fuzz_test.tl" },
      env = { FUZZ_SECONDS = "7" }, log = log_fd,
      summarize = function(_text: string) end })
  end)
  local status = ended.value
  assert(Descriptor.close(log_fd))
  assert(status == 0)
  local out = read(temp .. "/fuzz.out")
  assert(out:find(temp .. "/fuzz 7 9900\n", 1, true), out)
  assert(out:find("args: test --fuzz-deep core lang/a_fuzz_test.tl\n", 1, true), out)
end

local function test_execute_passes_and_says_so_briefly(tmp: string)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root)
  assert(Fs.mkdirs(temp))
  local log_fd = assert(Descriptor.open_write(tmp .. "/log"))
  local summary: mut {string} = {}
  local ended: Count = { value = -1 }
  with_core(telling(0), function()
    ended.value = Fuzz.execute({ root = root, temp = temp, env = {}, log = log_fd,
      summarize = function(text: string) summary[#summary + 1] = text end })
  end)
  local status = ended.value
  assert(Descriptor.close(log_fd))
  assert(status == 0)
  assert(#summary == 1 and summary[1] == Fuzz.header("", ""))
end

local function test_execute_lists_the_tests_that_ran_long_whatever_the_status(tmp: string)
  for _, exit in ipairs({ 0, 3 }) do
    local root, temp = tmp .. "/checkout" .. tostring(exit), tmp .. "/runner-temp" .. tostring(exit)
    fake_checkout(root)
    assert(Fs.mkdirs(temp))
    local log_fd = assert(Descriptor.open_write(tmp .. "/log" .. tostring(exit)))
    local summary: mut {string} = {}
    local ended: Count = { value = -1 }
    with_core(function(_argv: {string}, _options: Child.Options): string, integer
      return "test: slow: lang/a_fuzz_test.tl:test_a took 7 min 1 s\ntest: FAIL b\n", exit
    end, function()
      ended.value = Fuzz.execute({ root = root, temp = temp, env = {}, log = log_fd,
        summarize = function(text: string) summary[#summary + 1] = text end })
    end)
    assert(Descriptor.close(log_fd))
    assert(ended.value == exit)
    local slow = assert(summary[2], "no slow tests listed: " .. table.concat(summary))
    assert(slow:find("~~~~\nslow: lang/a_fuzz_test.tl:test_a took 7 min 1 s\n~~~~\n", 1, true), slow)
    assert((#summary == 3) == (exit == 3), tostring(#summary))
  end
end

local function test_execute_raises_for_a_core_it_cannot_execute(tmp: string)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root)
  assert(Fs.chmod(root .. "/o/sanitized/bin/cosmic", 0x1a4))
  assert(Fs.mkdirs(temp))
  Test.raises(function()
    local _ = Fuzz.execute({ root = root, temp = temp, env = {}, log = Descriptor.stdout, summarize = function(_text: string)
    end })
  end, "o/sanitized/bin/cosmic")
end

--- A run that hangs is ended before the job is, and what it said until then is kept.
local function test_execute_says_a_run_was_ended_at_its_limit(tmp: string)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root, "#!/bin/sh\ntrap 'sleep 0.2; echo \"test: FAIL b\"; exit 130' TERM\n" ..
      "echo 'test: running 3/4 tests'\nwhile :; do sleep 0.1; done\n")
  assert(Fs.mkdirs(temp))
  local seams = Seams.calls()
  local run = seams.child_run
  local bound: Count = { value = 0 }
  seams.child_run = function(argv: {string}, options?: Child.Options): Child.Result?, string
    local given = assert(options)
    bound.value = given.timeout_ns
    return run(argv, { timeout_ns = Clock.seconds(1), grace_ns = given.grace_ns, process_group = given.process_group,
      cwd = given.cwd, env = given.env, stdout = given.stdout, stderr = given.stderr })
  end
  local log = assert(Descriptor.open_write(tmp .. "/log"))
  local summary: mut {string} = {}
  local called, status = pcall(Fuzz.execute, { root = root, temp = temp, env = { PATH = "/usr/bin:/bin" }, log = log,
    summarize = function(text: string) summary[#summary + 1] = text end })
  seams.child_run = run
  assert(Descriptor.close(log))
  assert(called and status == 124, tostring(status))
  assert(bound.value == Clock.minutes(180), tostring(bound.value))
  -- The shell may say between the two that its `sleep` was terminated.
  local said = read(tmp .. "/log")
  assert(said:sub(1, 24) == "test: running 3/4 tests\n" and said:sub(-13) == "test: FAIL b\n", said)
  local text = table.concat(summary)
  assert(text:find("Ended at its limit of 180 min. Progress when stopped:\n\n~~~~\ntest: running 3/4 tests\n", 1, true) ~= nil and
      text:find("test: FAIL b\n", 1, true) ~= nil, text)
end

--- The driver's commands read their context from the environment: the
--- driver runs in a project of its own, as orchestration_test's do, as
--- the program [`DriverFixture.placed`] builds.
local function driver_project(tmp: string): string, string
  local project = tmp .. "/driver-project"
  return DriverFixture.placed(project), project
end

local function test_driver_commands_read_the_environment(tmp: string)
  local driver, project = driver_project(tmp)
  local root, temp = tmp .. "/checkout", tmp .. "/runner-temp"
  fake_checkout(root, "#!/bin/sh\necho \"env: $FUZZ_SEED $FUZZ_ITERS $COSMIC_AUTO_BOOT $COSMIC_TEST_TIMEOUT \"\n" ..
      "echo 'test: FAIL ./build/a_fuzz_test.tl' >&2\nexit 1\n")
  assert(Fs.mkdirs(temp))
  local summary = tmp .. "/summary.md"
  -- The job's own GITHUB_* and RUNNER_TEMP, under CI, are replaced.
  local env = Maps.with(Env.all(), { GITHUB_WORKSPACE = root, RUNNER_TEMP = temp,
    GITHUB_STEP_SUMMARY = summary, FUZZ_SEED = "11", FUZZ_ITERS = "2" })
  local fuzz = assert(Child.run({ driver, "fuzz" },
    { timeout_ns = Child.FOREVER, cwd = project, env = env, stdout = "capture", stderr = "capture" }))
  assert(fuzz.code == 1, (fuzz.stdout or "") .. (fuzz.stderr or ""))
  assert((fuzz.stdout or ""):find("env: 11 2 0 1200 ", 1, true), fuzz.stdout)
  local text = read(summary)
  assert(text:sub(1, #Fuzz.header("11", "2")) == Fuzz.header("11", "2"))
  assert(text:find("fuzz-inputs-11;", 1, true), text)
end
