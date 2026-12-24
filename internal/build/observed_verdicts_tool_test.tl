--- End to end: a test that runs the program stands, where its key misses, on the pass it reached when the program's
--- modules it read were as they are now ([`internal.build.test_key`]'s `observed_lookup`), and its verdict is kept
--- under its key; and so does one of a checkout with no record of its own, as each of CI's is, on the pass and the
--- reads the shared verdicts hold. COSMIC_TEST_OBSERVED=0 runs it, as a failure under its key, a module it read that
--- moved, and a read of the program's own file (every module) do.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local support = require("internal.build.test_support_fixture")

--- The program itself, which its tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- Runs `sql` on the database at `path`.
local function edit(path: string, sql: string)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec(sql))
  assert(db:close())
end

--- A project of its own, whose tests run the program and share verdicts at `cache`, run in `env`.
local class Project
  root: string
  cache: string
  env: mut {string:string}

  --- What a run of the project's tests, or those of `file`, prints; `name` names the file it is kept in, and the run
  --- fails where `fails` says so.
  function run(self, name: string, fails?: boolean, file?: string): string
    local output = self.root .. "/../" .. name .. ".out"
    local opened = assert(Fs.open_write(output))
    local start = Test.cosmic({ "test", "--jobs", "1", file or "reads_test.tl" },
      { timeout_ns = Child.FOREVER, cwd = self.root, env = self.env, stdout = opened.fd, stderr = opened.fd })
    local result = assert(Child.run(start.argv, start.options))
    assert(opened:close())
    local text = assert(Fs.read(output))
    assert(result.ok == (fails ~= true), text)
    return text
  end
end

--- Runs `sql` on the run records of `project`, and drops the verdicts it shares across checkouts, so that no verdict
--- under a test's key is left but those `sql` leaves.
local function change(project: Project, sql: string)
  edit(support.build_dir(project.root) .. "/build.db", sql)
  for _, suffix in ipairs({ "", "-wal", "-shm" }) do
    local _, _ = Fs.remove(project.cache .. suffix)
  end
end

--- What `reads_test.tl` of a project holds: a test that starts the program, and one that reads the program's file.
local reads_source <const> = [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
Test.policy { profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }
local function test_starts_the_program()
  local started = Test.cosmic({ "help" },
    { stdout = "capture", stderr = "stdout", timeout_ns = 30000000000 })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 0, tostring(result.stdout))
end
local function test_reads_the_program_file()
  assert(Fs.read(assert(Proc.executable())))
end
]]

--- The project in `tmp` whose `reads_test.tl` is `source`. Each test below makes its own and starts the program a few
--- times: all the runs in one test took more than its 30 s on a loaded runner.
local function project_in(tmp: string, source: string): Project
  tmp = assert(Fs.absolute(tmp))
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/reads_test.tl", source))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  local cache = tmp .. "/cache/verdicts.db"
  env["COSMIC_VERDICT_CACHE"] = cache
  env["GITHUB_ACTIONS"] = nil
  env["COSMIC_TEST_OBSERVED"] = "1"
  return { root = root, cache = cache, env = env }
end

--- The test that starts the program, which fails where the file at `flag` is there: no key holds that file.
local function flagged_source(flag: string): string
  return (reads_source:gsub("local function test_reads_the_program_file.*", ""):gsub("local Proc = [^\n]*\n", "")
    :gsub("  local started", "  assert(not assert(Fs.status(\"" .. flag .. "\")).exists, \"flagged\")\n%0"))
end

local function test_a_test_stands_on_the_modules_it_read(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  -- Its key misses, as it would were a module it did not read edited.
  change(project, "DELETE FROM verdicts")
  local second = project:run("second")
  assert(second:find("1 ran, 1 stood", 1, true), second)
  assert(second:find("observed reads: 1 of 2 tests of the program stood", 1, true), second)
  assert(second:find("1 read every module: the worker: it opened the program's file (1)", 1, true), second)
  -- Kept under its key: a third run stands on that, as it would on any verdict.
  local third = project:run("third")
  assert(third:find("0 ran, 2 stood", 1, true) and not third:find("observed reads:", 1, true), third)
  -- A failure kept under its key is never stood over.
  change(project, "UPDATE verdicts SET passed = 0")
  local failed = project:run("failed")
  assert(failed:find("2 ran, 0 stood", 1, true), failed)
end

--- A pass a test may stand on by what it read keeps the lines the test hit, though no verdict names its run any more:
--- without them a run that stands on it tells a C function that only this test enters as one no test enters. One whose
--- lines are gone is not stood on.
local function test_a_pass_stands_only_with_the_lines_its_test_hit(tmp: string)
  local project = project_in(tmp, flagged_source(assert(Fs.absolute(tmp)) .. "/flag"))
  assert(Fs.write(project.root .. "/other_test.tl", "local function test_other()\n  assert(#\"a\" == 1)\nend\n"))
  local first = project:run("first")
  assert(first:find("1 ran, 0 stood", 1, true), first)
  -- As ten builds with no run of the test leave it: its verdict is dropped, and a run of another test prunes.
  change(project, "DELETE FROM verdicts")
  local _ = project:run("other", false, "other_test.tl")
  local second = project:run("second")
  assert(second:find("0 ran, 1 stood", 1, true), second)
  local records = support.build_dir(project.root) .. "/build.db"
  local db = assert(Sqlite.open(records))
  local hits = assert(db:rows("SELECT h.hits FROM hits_by_test h JOIN observed_passes o ON h.ran_at_ns = o.run_at_ns " ..
      "AND h.test = o.test JOIN verdicts v ON v.run_at_ns = o.run_at_ns"))
  assert(#hits == 1 and #hits[1]!:text(1) > 0, "the pass the second run stood on has no row of hits")
  assert(db:close())
  change(project, "DELETE FROM verdicts; DELETE FROM hits_by_test")
  local third = project:run("third")
  assert(third:find("1 ran, 0 stood", 1, true), third)
end

--- What a run tells `cosmic test --mutate` of a test that starts the program ([`internal.build.test_reached`]): the lines
--- it hit of a module the program carries and the test read nothing of, and that they are not known once it read every
--- module, though the shared verdicts still hold what it read before.
local function test_a_module_a_test_did_not_read_is_told_as_not_reached(tmp: string)
  local flag, reached = assert(Fs.absolute(tmp)) .. "/flag", assert(Fs.absolute(tmp)) .. "/reached"
  local project = project_in(tmp, (flagged_source(flag):gsub("  assert%(not assert%(Fs%.status%b()%)%.exists, \"flagged\"%)",
    "  if assert(Fs.status(\"" .. flag .. "\")).exists then\n    assert(Fs.read(assert(require(\"cosmic.proc\").executable())))\n  end")))
  assert(Fs.mkdirs(project.root .. "/internal/build"))
  assert(Fs.write(project.root .. "/internal/build/flow.tl", "local record flow\nend\n\nreturn flow\n"))
  project.env["COSMIC_TEST_REACHED_FILE"] = "internal/build/flow.tl"
  project.env["COSMIC_TEST_REACHED"] = reached
  local first = project:run("first")
  assert(first:find("1 ran, 0 stood", 1, true), first)
  assert(assert(Fs.read(reached)) == "reads_test.tl:test_starts_the_program\t\nend\n", assert(Fs.read(reached)))
  project.env["COSMIC_TEST_ALL"] = "1"
  assert(Fs.write(flag, ""))
  local _ = project:run("second")
  assert(assert(Fs.read(reached)) == "reads_test.tl:test_starts_the_program\t*\nend\n", assert(Fs.read(reached)))
end

local function test_a_test_runs_where_told_to_or_where_a_module_it_read_moved(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  change(project, "DELETE FROM verdicts")
  project.env["COSMIC_TEST_OBSERVED"] = "0"
  local off = project:run("off")
  assert(off:find("2 ran, 0 stood", 1, true), off)
  assert(off:find("observed reads: 1 of 2 tests of the program would have stood", 1, true), off)
  project.env["COSMIC_TEST_OBSERVED"] = "1"
  -- A module it read that moved: the digest of those it read is not what it was.
  change(project, "DELETE FROM verdicts; UPDATE observed_passes SET digest = 'moved'")
  local moved = project:run("moved")
  assert(moved:find("2 ran, 0 stood", 1, true), moved)
end

local function test_a_test_stands_on_what_another_checkout_read(tmp: string)
  local project = project_in(tmp, reads_source)
  local first = project:run("first")
  assert(first:find("2 ran, 0 stood", 1, true), first)
  -- A checkout with no record of its own, and a program that is another but for the modules the test read: the shared
  -- verdicts hold its pass under another key alone, and what it read then.
  local forgotten = "DELETE FROM verdicts; DELETE FROM observed_passes"
  local other_key = "UPDATE declared_v1 SET key = 'was ' || key; UPDATE observed_v1 SET verdict = 'was ' || verdict"
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  edit(project.cache, other_key)
  local shared = project:run("shared")
  assert(shared:find("1 ran, 1 stood", 1, true), shared)
  assert(shared:find("observed reads: 1 of 2 tests of the program stood", 1, true), shared)
  -- And hold it under this key from there on, so the next such checkout looks no reads up.
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  local again = project:run("again")
  assert(again:find("0 ran, 2 stood", 1, true) and not again:find("observed reads:", 1, true), again)
  -- Not where a module it read moved, which that run then keeps.
  edit(support.build_dir(project.root) .. "/build.db", forgotten)
  edit(project.cache, other_key .. "; UPDATE observed_v1 SET digest = 'moved'")
  local other = project:run("other")
  assert(other:find("2 ran, 0 stood", 1, true), other)
end

--- A run given COSMIC_TEST_LAUNCHER, as one a test starts is, takes no account of what its tests read while no such
--- reads are kept.
local function test_a_run_a_test_starts_keeps_no_reads(tmp: string)
  local project = project_in(tmp, flagged_source(assert(Fs.absolute(tmp)) .. "/flag"))
  -- Any seed: one of no program's is ignored.
  project.env["COSMIC_TEST_LAUNCHER"] = "x"
  project.env["COSMIC_TEST_OBSERVED"] = nil
  local first = project:run("first")
  assert(first:find("1 ran, 0 stood", 1, true), first)
  change(project, "DELETE FROM verdicts")
  local unasked = project:run("unasked")
  assert(unasked:find("1 ran, 0 stood", 1, true) and not unasked:find("observed reads:", 1, true), unasked)
end

--- A failure in a run given COSMIC_TEST_LAUNCHER forgets the pass an earlier run kept with what it read; `forget`
--- first drops that pass from one of the two places it is kept, so the other alone holds it.
local function check_forgets(tmp: string, forget: function(project: Project))
  local flag = assert(Fs.absolute(tmp)) .. "/flag"
  local project = project_in(tmp, flagged_source(flag))
  project.env["COSMIC_TEST_LAUNCHER"] = "x"
  local kept = project:run("kept")
  assert(kept:find("1 ran, 0 stood", 1, true), kept)
  assert(kept:find("; 1 that passed read ", 1, true), kept)
  -- Kept under another key, as before an edit to a module the test does not read: the failure's own names no pass.
  edit(project.cache, "UPDATE declared_v1 SET key = 'was ' || key; UPDATE observed_v1 SET verdict = 'was ' || verdict")
  forget(project)
  project.env["COSMIC_TEST_OBSERVED"] = nil
  project.env["COSMIC_TEST_ALL"] = "1"
  assert(Fs.write(flag, ""))
  local failed = project:run("failed", true)
  assert(failed:find("flagged", 1, true), failed)
  project.env["COSMIC_TEST_ALL"] = nil
  edit(support.build_dir(project.root) .. "/build.db", "DELETE FROM verdicts")
  project.env["COSMIC_TEST_OBSERVED"] = "1"
  local after = project:run("after", true)
  assert(after:find("flagged", 1, true), after)
end

local function test_a_nested_failure_forgets_what_this_checkout_kept(tmp: string)
  check_forgets(tmp, function(project: Project) edit(project.cache, "DELETE FROM observed_v1") end)
end

local function test_a_nested_failure_forgets_what_the_shared_verdicts_keep(tmp: string)
  check_forgets(tmp, function(project: Project)
    edit(support.build_dir(project.root) .. "/build.db", "DELETE FROM observed_passes")
  end)
end

--- A run rolled back after a failure forgets what the failed test read when it last passed: `fail` runs `project` so,
--- once a pass is kept with its reads and `flag`, which fails the test, is there. The tests are those of
--- [`flagged_source`] and `more`.
local function check_rolled_back(tmp: string, more: string, fail: function(project: Project, flag: string))
  local flag = assert(Fs.absolute(tmp)) .. "/flag"
  local project = project_in(tmp, flagged_source(flag) .. more)
  local kept = project:run("kept")
  assert(kept:find(" that passed read ", 1, true), kept)
  -- Its key misses, as it would were a module it did not read edited, and the shared verdicts hold nothing of it.
  change(project, "DELETE FROM verdicts")
  project.env["COSMIC_TEST_ALL"] = "1"
  assert(Fs.write(flag, ""))
  fail(project, flag)
  project.env["COSMIC_TEST_ALL"] = nil
  change(project, "DELETE FROM verdicts")
  assert(Fs.remove(flag .. ".hang"))
  local after = project:run("after", true)
  assert(after:find("flagged", 1, true), after)
end

--- A failing run whose records a trigger on `coverage_modules` keeps out of the database, raising as `refusal` says.
local function check_refused(tmp: string, refusal: string)
  check_rolled_back(tmp, "", function(project: Project, flag: string)
    assert(Fs.write(flag .. ".hang", ""))
    local records = support.build_dir(project.root) .. "/build.db"
    edit(records, "CREATE TRIGGER refuse BEFORE INSERT ON coverage_modules BEGIN SELECT RAISE(" .. refusal ..
        ", 'no coverage today'); END")
    local failed = project:run("failed", true)
    assert(failed:find("flagged", 1, true) and failed:find("no coverage today", 1, true), failed)
    edit(records, "DROP TRIGGER refuse")
  end)
end

local function test_a_run_that_could_not_keep_its_records_forgets_what_a_failure_read(tmp: string)
  check_refused(tmp, "ABORT")
end

--- As a full disk does, which takes the whole transaction with the statement.
local function test_a_run_whose_transaction_sqlite_ended_forgets_what_a_failure_read(tmp: string)
  check_refused(tmp, "ROLLBACK")
end

local function test_a_cancelled_run_forgets_what_a_failure_read(tmp: string)
  local hang = assert(Fs.absolute(tmp)) .. "/flag.hang"
  -- Jobs run singly and in order, so the failure is collected before this one starts.
  local waits = "local function test_z_waits()\n  if assert(Fs.status(\"" .. hang:sub(1, -#".hang" - 1) .. "\")).exists then\n" ..
    "    assert(Fs.write(\"" .. hang .. "\", \"\"))\n    while true do end\n  end\nend\n"
  check_rolled_back(tmp, waits, function(project: Project, _: string)
    local output = project.root .. "/../cancelled.out"
    local file = assert(Fs.open_write(output))
    local start = Test.cosmic({ "test", "--jobs", "1", "reads_test.tl" },
      { timeout_ns = Child.FOREVER, cwd = project.root, env = project.env, stdout = file.fd, stderr = file.fd })
    local handle <close> = assert(Child.start(start.argv, start.options))
    assert(file:close())
    local deadline = Clock.monotonic_ns() + Clock.seconds(20)
    while not assert(Fs.status(hang)).exists do
      assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
      local done, _ = Child.wait_any({ handle }, Clock.ms(10))
      assert(done == nil, assert(Fs.read(output)))
    end
    assert(handle:stop(sys.SIGTERM))
    local _ = assert(handle:wait(Clock.seconds(5)))
    local cancelled = assert(Fs.read(output))
    assert(cancelled:find("flagged", 1, true) and cancelled:find("test: cancelled", 1, true), cancelled)
  end)
end

--- A host cache may hold what another test's processes read to fill it.
local function test_a_test_that_declares_a_host_cache_stands_on_no_reads(tmp: string)
  local source = reads_source:gsub('letters = "rx" }', 'letters = "rx" }, { path = "/cache/bootstrap", letters = "rwxc" }')
    :gsub("local function test_reads_the_program_file.*", ""):gsub('local Fs = [^\n]*\nlocal Proc = [^\n]*\n', "")
  local project = project_in(tmp, source)
  local cached = project:run("cached")
  assert(cached:find("1 ran, 0 stood", 1, true), cached)
  change(project, "DELETE FROM verdicts")
  local cached_again = project:run("cached again")
  assert(cached_again:find("1 ran, 0 stood", 1, true), cached_again)
end
