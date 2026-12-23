local Sqlite = require("cosmic.sqlite")
local State = require("ci.state")
local SuiteOutput = require("ci.suite_output")

--- [`SuiteOutput.read`], what it returns as two values.
local function both(text: string, code: integer): SuiteOutput.Figures, string
  local read = SuiteOutput.read(text, code)
  return read.figures, read.status
end

local key_parts <const> = "test: key parts: host kernel 0123456789abcdef, host aaaaaaaaaaaa, " ..
  "system , runtime bbbbbbbbbbbb, compiler cccccccccccc, harness dddddddddddd, " ..
  "store eeeeeeeeeeee"

--- A sandboxed run's lines as internal/build/test.tl says them, --census asked.
local function test_a_passing_sandboxed_run()
  local figures = SuiteOutput.parse("boot: 3 targets, 2344 ms\n" ..
      "test: sandbox: each worker is held to its inputs, the tree at /tree\n" ..
      key_parts .. "\n" ..
      "test: 1994 tests keyed by their declared inputs in 12.5 ms (40 files read)\n" ..
      "test: coverage 71.2% (1/2 lines; informational, never a failure)\n" ..
      "test: 1994 tests passed in 193 modules; 0 ran, 1994 stood, 2385 ms; sandboxed\n")
  assert(figures.verdict == "pass" and figures.tests == 1994 and figures.modules == 193)
  assert(figures.ran == 0 and figures.stood == 1994 and figures.shared == 0)
  assert(figures.every == 0 and figures.failed == 0)
  assert(figures.elapsed_ms == 2385 and figures.sandbox == "sandboxed", figures.sandbox)
  local parts = assert(figures.parts)
  assert(parts["host kernel"] == "0123456789abcdef" and parts["host"] == "aaaaaaaaaaaa")
  assert(parts["system"] == "" and parts["runtime"] == "bbbbbbbbbbbb")
  assert(parts["compiler"] == "cccccccccccc" and parts["harness"] == "dddddddddddd")
  assert(parts["launcher"] == nil)
  assert(SuiteOutput.status(figures, 0) == "pass")
end

--- Every optional count goes after `stood`, so a figure the summary adds
--- there -- `skipped`, which no row keeps -- leaves the rest read by place.
local function test_a_pass_with_every_optional_count()
  local figures = SuiteOutput.parse("test: 40 tests passed in 3 modules; 12 ran, 28 stood, " ..
      "3 skipped (this host could not check them), 2 run every time (no key holds them), " ..
      "20 of them on another checkout's verdict, 901 ms; unsandboxed (COSMIC_TEST_SANDBOX=0), " ..
      "sharing no verdicts\n")
  assert(figures.ran == 12 and figures.stood == 28 and figures.every == 2)
  assert(figures.shared == 20 and figures.elapsed_ms == 901)
  assert(figures.sandbox == "unsandboxed (COSMIC_TEST_SANDBOX=0), sharing no verdicts",
    figures.sandbox)
  assert(figures.parts == nil)
end

--- A count of one is written in the singular, so a summary holding a
--- single test, module or infrastructure error is read as well.
local function test_a_count_of_one_is_read_in_the_singular()
  local passed = SuiteOutput.parse(
    "test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms; sandboxed\n")
  assert(passed.verdict == "pass" and passed.tests == 1 and passed.modules == 1)
  assert(passed.ran == 1 and passed.stood == 0)
  local failed = SuiteOutput.parse(
    "test: 1 of 1 test failed, 1 infrastructure error, 9 ms\n")
  assert(failed.verdict == "fail" and failed.tests == 1 and failed.errors == 1)
  local unmatched = SuiteOutput.parse(
    "test: shared verdicts: none of 1 test looked up stood, though x holds 1 row, " ..
      "0 of them of those tests: no other run reached them (host kernel 0123456789abcdef, " ..
      "host aaaaaaaaaaaa)\n")
  local unmatched_parts = assert(unmatched.parts)
  assert(unmatched_parts["host"] == "aaaaaaaaaaaa")
end

--- A failing run says its failures, then a summary with no ran or stood
--- count; the failures' own lines are not its summary.
local function test_a_failing_run()
  local figures = SuiteOutput.parse(key_parts .. "\n" ..
      "test: FAIL  internal/build/x_test.tl: test_y (assertion failed!)\n" ..
      "test: 2 of 1994 tests failed, 1 infrastructure errors, 4100 ms; sandboxed\n")
  assert(figures.verdict == "fail" and figures.failed == 2 and figures.tests == 1994)
  assert(figures.errors == 1 and figures.elapsed_ms == 4100 and figures.sandbox == "sandboxed")
  assert(figures.ran == nil and figures.stood == nil)
  local failed_parts = assert(figures.parts)
  assert(failed_parts["harness"] == "dddddddddddd")
  assert(SuiteOutput.status(figures, 1) == "fail")
  local bare = SuiteOutput.parse("test: 1 of 3 tests failed, 0 infrastructure errors, 9 ms\n")
  assert(bare.verdict == "fail" and bare.sandbox == "" and bare.not_run == nil)
  -- A bailing run's tail is no part of the sandbox's words.
  local bailed = SuiteOutput.parse("test: 1 of 3 tests failed, 0 infrastructure errors, 9 ms; " ..
      "sandboxed; 2 not run after the first failure\n")
  assert(bailed.verdict == "fail" and bailed.failed == 1 and bailed.sandbox == "sandboxed" and
      bailed.not_run == 2, tostring(bailed.sandbox))
  local bare_bailed = SuiteOutput.parse("test: 1 of 3 tests failed, 0 infrastructure errors, " ..
      "9 ms; 2 not run after the first failure\n")
  assert(bare_bailed.sandbox == "" and bare_bailed.not_run == 2)
  -- And a run past its deadline (`--deadline`), which stopped the same way.
  local late = SuiteOutput.parse("test: 1 of 3 tests failed, 0 infrastructure errors, " ..
      "9 ms; sandboxed; 2 not run after the deadline\n")
  assert(late.sandbox == "sandboxed" and late.not_run == 2, tostring(late.sandbox))
end

--- A run that stood on none of a cache's rows says its key parts in the
--- `unmatched` line in place of the `key parts` one.
local function test_the_unmatched_line_says_the_parts()
  local figures = SuiteOutput.parse("test: shared verdicts: none of 1994 tests looked up " ..
      "stood, though /c/checked.db holds 2000 rows, 1994 of them of those tests: none under " ..
      "the keys this run reached (host kernel 01, host 02, system 03, runtime 04, " ..
      "compiler 05, harness 06, launcher 07)\n" ..
      "test: 1994 tests passed in 193 modules; 1994 ran, 0 stood, 250000 ms; sandboxed\n")
  local parts = assert(figures.parts)
  assert(parts["runtime"] == "04" and parts["harness"] == "06" and parts["launcher"] == "07")
  assert(figures.ran == 1994 and figures.stood == 0)
end

--- Under `--census` a run says, after its key parts, what the verdict
--- cache held: each set of parts its rows name, and how many.
local function test_the_census_line_says_what_the_cache_held(tmp: string)
  local figures, status = both(key_parts .. "\n" ..
      "test: census: 1990 rows under host kernel 01, runtime bbbbbbbbbbbb, " ..
      "harness e2026-12-23-072f7458-t60000; 1 row under no parts named\n" ..
      "test: 1994 tests passed in 193 modules; 0 ran, 1994 stood, 2385 ms; sandboxed\n", 0)
  assert(status == "pass" and figures.stood == 1994)
  local held = SuiteOutput.held(assert(figures.held))
  assert(#held == 2 and assert(held[1]).rows == 1990 and assert(held[2]).rows == 1)
  assert(assert(held[1]).parts["runtime"] == "bbbbbbbbbbbb" and assert(held[1]).parts["harness"] == "e2026-12-23-072f7458-t60000")
  assert(assert(held[1]).parts["host kernel"] == "01" and next(assert(held[2]).parts) == nil)
  -- An empty cache, said so; a run that said nothing has none.
  local empty = SuiteOutput.parse("test: census: no rows\n")
  local empty_held = empty.held
  assert(empty_held == "" and #SuiteOutput.held(assert(empty_held)) == 0)
  assert(SuiteOutput.parse(key_parts .. "\n").held == nil)
  -- Timed out, it keeps the census, said before its tests ran.
  local timed = both("test: census: 3 rows under runtime r, harness h\n", 124)
  assert(timed.held == "3 rows under runtime r, harness h", timed.held)
  -- Kept in its row, and read back; a row from before the column has none.
  local path = tmp .. "/operations.db"
  State.suite(path, { worker = "w", run = "1", attempt = "1", phase = "build",
    suite = "local", status = "pass", held = figures.held })
  local db = assert(Sqlite.open(path))
  assert(assert(State.suite_rows(db)[1]).held == figures.held)
  assert(db:close())
  local old = tmp .. "/old.db"
  local handle = assert(Sqlite.open(old, { writable = true }))
  assert(handle:exec("CREATE TABLE suite_runs (id INTEGER PRIMARY KEY, worker TEXT, " ..
      "run TEXT, attempt TEXT, phase TEXT, suite TEXT, status TEXT, exit_code INTEGER, " ..
      "tests INTEGER, modules INTEGER, ran INTEGER, stood INTEGER, every INTEGER, " ..
      "assumed INTEGER, shared INTEGER, failed INTEGER, elapsed_ms INTEGER, sandbox TEXT, " ..
      "host_kernel TEXT, host TEXT, system TEXT, runtime TEXT, compiler TEXT, " ..
      "harness TEXT, launcher TEXT, program TEXT)"))
  assert(handle:exec("INSERT INTO suite_runs (worker, run, attempt, phase, suite, status, " ..
      "runtime) VALUES ('w', '1', '1', 'build', 'local', 'pass', 'r')"))
  local rows = State.suite_rows(handle)
  assert(#rows == 1 and assert(rows[1]).held == nil)
  local old_parts = assert(assert(rows[1]).parts)
  assert(old_parts["runtime"] == "r" and old_parts["store"] == nil)
  assert(handle:close())
  -- Written to again, it gains the columns it lacks.
  State.suite(old, { worker = "w", run = "2", attempt = "1", phase = "build",
    suite = "local", status = "pass", parts = { store = "s" } })
  handle = assert(Sqlite.open(old))
  rows = State.suite_rows(handle)
  assert(#rows == 2)
  assert(assert(assert(rows[2]).parts)["store"] == "s")
  assert(handle:close())
end

--- Timed out, or stopped before its summary: a status, no figures.
local function test_a_run_without_its_summary()
  local timed = SuiteOutput.parse("test: sandbox: each worker is held to its inputs\n")
  assert(timed.verdict == nil and timed.tests == nil and timed.parts == nil)
  assert(SuiteOutput.status(timed, 124) == "timeout")
  assert(SuiteOutput.status(timed, 1) == "fail")
  assert(SuiteOutput.status(SuiteOutput.parse(""), 0) == "unreported")
  -- A summary cut short is no summary.
  local cut = SuiteOutput.parse("test: 1994 tests passed in 193 mod")
  assert(cut.verdict == nil)
end

--- A suite the driver ended keeps its key parts and nothing its output
--- said after: a summary there is a test's own nested run's.
local function test_a_timed_out_suite_keeps_only_its_key_parts()
  local figures, status = both(key_parts .. "\n" ..
      "test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms\n", 124)
  assert(status == "timeout")
  assert(figures.verdict == nil and figures.tests == nil and figures.ran == nil)
  assert(figures.stood == nil and figures.elapsed_ms == nil)
  assert(assert(figures.parts)["runtime"] == "bbbbbbbbbbbb")
  local bare, bare_status = both("", 124)
  assert(bare_status == "timeout" and bare.parts == nil)
end

--- A suite that exited otherwise than 0 failed, though it said it passed:
--- its exit status decides. Its counts are still the suite's.
local function test_a_pass_that_exits_nonzero_is_a_failure()
  local figures, status = both(
    "test: 10 tests passed in 2 modules; 4 ran, 6 stood, 30 ms; sandboxed\n", 1)
  assert(status == "fail" and figures.ran == 4 and figures.stood == 6)
  local _, passed = both(
    "test: 10 tests passed in 2 modules; 4 ran, 6 stood, 30 ms; sandboxed\n", 0)
  assert(passed == "pass")
  local _, unreported = both("", 0)
  assert(unreported == "unreported")
  local _, failed = both("", 2)
  assert(failed == "fail")
end

--- The last summary is the suite's: a test's own output may hold one.
local function test_the_last_summary_is_the_suites()
  local figures = SuiteOutput.parse(
    "test: 1 test passed in 1 module; 1 ran, 0 stood, 3 ms\r\n" ..
      "test: 10 tests passed in 2 modules; 4 ran, 6 stood, 30 ms; sandboxed\r\n")
  assert(figures.tests == 10 and figures.stood == 6 and figures.sandbox == "sandboxed")
end

--- A row written and read back, and the summary's table of it.
local function test_rows_round_trip_into_the_summary_table(tmp: string)
  local path = tmp .. "/operations.db"
  local figures = SuiteOutput.parse(key_parts .. "\n" ..
      "test: 200 tests passed in 20 modules; 1 ran, 199 stood, 2385 ms; sandboxed\n")
  State.suite(path, { worker = "linux-x86_64", run = "7", attempt = "1", phase = "build",
    suite = "local", status = SuiteOutput.status(figures, 0), exit_code = 0,
    tests = figures.tests, modules = figures.modules, ran = figures.ran,
    stood = figures.stood, shared = figures.shared, every = figures.every,
    failed = figures.failed, elapsed_ms = figures.elapsed_ms,
    sandbox = figures.sandbox, parts = figures.parts })
  State.suite(path, { worker = "linux-x86_64", run = "7", attempt = "1", phase = "fixtures",
    suite = "fixture runtime|regression", status = "timeout", exit_code = 124 })
  local db = assert(Sqlite.open(path))
  local rows = State.suite_rows(db)
  assert(db:close())
  assert(#rows == 2)
  assert(assert(rows[1]).ran == 1 and assert(rows[1]).stood == 199 and assert(rows[1]).elapsed_ms == 2385)
  local first_parts, second_parts = assert(assert(rows[1]).parts), assert(assert(rows[2]).parts)
  assert(first_parts["runtime"] == "bbbbbbbbbbbb" and first_parts["system"] == "" and
      first_parts["store"] == "eeeeeeeeeeee")
  assert(assert(rows[2]).tests == nil and assert(rows[2]).exit_code == 124 and second_parts["runtime"] == nil)
  local text = SuiteOutput.markdown(rows)
  assert(text:find("| linux-x86_64 | build | local | pass | 0 | 200 | 1 | 199 | 99.5 | 0 | " ..
      "2385 | bbbbbbbbbbbb | dddddddddddd | cccccccccccc | eeeeeeeeeeee | aaaaaaaaaaaa |  | " ..
      "0123456789abcdef |",
    1, true), text)
  assert(text:find("| linux-x86_64 | fixtures | fixture runtime\\|regression | timeout | 124 " ..
      "|  |  |  |  |  |  |", 1, true), text)
  -- An operations database from before the table has no rows.
  local old = tmp .. "/old.db"
  local handle = assert(Sqlite.open(old, { writable = true }))
  assert(handle:exec("CREATE TABLE operation_events (id INTEGER PRIMARY KEY)"))
  assert(#State.suite_rows(handle) == 0)
  assert(handle:close())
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
    "test: 9 tests passed in 3 modules; 2 ran, 0 stood, 7 skipped (this host could not check them), 9 ms; sandboxed",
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
