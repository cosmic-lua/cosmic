local SuiteOutput = require("internal.ci.suite_output")

--- [`SuiteOutput.read`], what it returns as two values.
local function both(text: string, code: integer): SuiteOutput.Figures, string
  local read = SuiteOutput.read(text, code)
  return read.figures, read.status
end

--- A sandboxed run's lines as internal/build/test.tl says them, --census asked.
local function test_a_passing_sandboxed_run()
  local figures, status = both("boot: 3 targets, 2344 ms\n" ..
      "test: sandbox: each worker is held to its inputs, the tree at /tree\n" ..
      "test: key parts: host kernel 0123456789abcdef, host aaaaaaaaaaaa, system \n" ..
      "test: census: no rows\n" ..
      "test: 1994 tests passed in 193 modules; 0 ran, 1994 stood, 2385 ms; sandboxed\n", 0)
  assert(status == "pass" and figures.ran == 0 and figures.stood == 1994 and figures.sandbox == "sandboxed", figures.sandbox)
end

--- Every optional count goes after `stood`, so one the summary adds
--- there leaves the rest read by place.
local function test_a_pass_with_every_optional_count()
  local figures = SuiteOutput.parse("test: 40 tests passed in 3 modules; 12 ran, 28 stood, " ..
      "3 skipped (this host could not check them), 2 run every time (no key holds them), " ..
      "20 of them on another checkout's verdict, 901 ms; unsandboxed (COSMIC_TEST_SANDBOX=0), " ..
      "sharing no verdicts\n")
  assert(figures.ran == 12 and figures.stood == 28)
  assert(figures.sandbox == "unsandboxed (COSMIC_TEST_SANDBOX=0), sharing no verdicts", figures.sandbox)
end

--- A count of one is written in the singular, so a summary holding a
--- single test, module or infrastructure error is read as well.
local function test_a_count_of_one_is_read_in_the_singular()
  local passed = SuiteOutput.parse("test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms; sandboxed\n")
  assert(passed.verdict == "pass" and passed.ran == 1 and passed.stood == 0)
  assert(SuiteOutput.parse("test: 1 of 1 test failed, 1 infrastructure error, 9 ms\n").verdict == "fail")
end

--- A failing run says its failures, then a summary with no ran or stood
--- count; the failures' own lines are not its summary.
local function test_a_failing_run()
  local failure = "test: FAIL  internal/build/x_test.tl: test_y (assertion failed!)\n"
  assert(SuiteOutput.parse(failure).verdict == nil)
  local figures, status = both(failure .. "test: 2 of 1994 tests failed, 1 infrastructure errors, 4100 ms; sandboxed\n", 1)
  assert(status == "fail" and figures.verdict == "fail" and figures.ran == nil and figures.stood == nil)
end

--- Timed out, or stopped before its summary: a status, no figures.
local function test_a_run_without_its_summary()
  local timed = SuiteOutput.parse("test: sandbox: each worker is held to its inputs\n")
  assert(timed.verdict == nil and timed.ran == nil)
  assert(SuiteOutput.status(timed, 124) == "timeout")
  assert(SuiteOutput.status(timed, 1) == "fail")
  assert(SuiteOutput.status(timed, 0) == "unreported")
  -- A summary cut short is no summary.
  assert(SuiteOutput.parse("test: 1994 tests passed in 193 mod").verdict == nil)
end

--- A suite the driver ended keeps nothing its output said: a summary
--- there is a test's own nested run's.
local function test_a_timed_out_suite_has_no_figures()
  local figures, status = both("test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms\n", 124)
  assert(status == "timeout" and figures.verdict == nil and figures.ran == nil and figures.stood == nil)
end

--- A suite that exited otherwise than 0 failed, though it said it passed:
--- its exit status decides. Its counts are still the suite's.
local function test_a_pass_that_exits_nonzero_is_a_failure()
  local summary <const> = "test: 10 tests passed in 2 modules; 4 ran, 6 stood, 30 ms; sandboxed\n"
  local figures, status = both(summary, 1)
  assert(status == "fail" and figures.ran == 4 and figures.stood == 6)
  local _, passed = both(summary, 0)
  assert(passed == "pass")
end

--- The last summary is the suite's: a test's own output may hold one.
local function test_the_last_summary_is_the_suites()
  local figures = SuiteOutput.parse(
    "test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms\r\n" ..
      "test: 10 tests passed in 2 modules; 4 ran, 6 stood, 30 ms; sandboxed\r\n")
  assert(figures.ran == 4 and figures.stood == 6 and figures.sandbox == "sandboxed")
end

--- A suite's skips are grouped by reason, a scratch path made one, a
--- module's line that counts its tests read as that many, and reported as
--- a table; a suite with none reports nothing.
local function test_skips_are_grouped_by_reason_for_the_summary()
  local text = table.concat({
    "test: SKIP  a.b_test test_x: no socket (/tmp/cosmic-test-pad/x/probe.sock: denied)",
    "test: SKIP  a.b_test test_y: no socket (/tmp/cosmic-test-pad/y/probe.sock: denied)",
    "test: SKIP  c.d_test test_z: nests: a worker | pipe",
    "test: SKIP  e.f_test: 4 tests, nests: a worker | pipe",
    "test: SKIP  3 tests in 2 modules, no socket (/tmp/cosmic-test-pad/z/probe.sock: denied)",
    "test: 2 tests passed in 3 modules; 2 ran, 0 stood, 7 skipped (this host could not check them), 9 ms; sandboxed",
  }, "\n") .. "\n"
  local skips = SuiteOutput.skips(text)
  assert(#skips == 2 and assert(skips[1]).count == 5 and assert(skips[1]).reason == "nests: a worker | pipe")
  local report = SuiteOutput.skip_report("local", text)
  assert(report:find("### Skipped tests: local (10)", 1, true), report)
  assert(report:find("| 5 | no socket (\\<dir\\>: denied) |", 1, true), report)
  assert(report:find("| 5 | nests: a worker \\| pipe |", 1, true), report)
  assert(SuiteOutput.skip_report("l", "test: SKIP  a b: a `x` *y*\n"):find("a \\`x\\` \\*y\\*", 1, true))
  assert(SuiteOutput.skip_report("local", "test: 1 test passed in 1 module\n") == "")
end
