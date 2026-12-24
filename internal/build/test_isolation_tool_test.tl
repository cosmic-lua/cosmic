--- The cases of internal/build/test_isolation_test.tl that run `cosmic test` on
--- a project of their own. Each test runs in a worker process of its
--- own: a test that hangs is ended at its deadline, one that ends its
--- process fails by itself, and neither takes the rest of the run with
--- it. What a test prints is shown only when it fails. They declare
--- `tool` because they start this program.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local test_key = require("internal.build.test_key")
local Fake = require("cosmic.fake")
local Test = require("cosmic.test")

--- A worker a test starts, to hang or exit, and /proc, where what a
--- hung one left running would be found; the program itself, which the
--- tests start, and roots of their own for its sandboxed workers
--- (`nests`); and the variables `unsandboxed` reads, which hold a run
--- to sandboxing.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
}

local fixture = require("internal.build.test_isolation_fixture")
local environment, invoke, project = fixture.environment, fixture.invoke, fixture.project

--- A hung or exiting worker fails alone while the other worker finishes.
local function test_a_hung_or_exiting_test_fails_alone(tmp: string)
  fixture.hung_runs(tmp, nil, false)
end

--- A run whose starter ignores SIGHUP, as `nohup` does, gives its tests the signal as any other run does.
local function test_a_run_that_ignores_a_hangup_gives_its_tests_the_signals_default(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/hangup_test.tl", [[
local sys = require("cosmic.sys")
local function test_a_hangup_ends_a_process()
  assert(sys.disposition(sys.SIGHUP) == "default")
end
]]))
  local was = assert(sys.disposition(sys.SIGHUP, "ignore"))
  local output = tmp .. "/run.out"
  local result = invoke(root, output, {}, environment())
  assert(sys.disposition(sys.SIGHUP, if was == "ignore" then "ignore" else "default" end))
  assert(result.ok, assert(Fs.read(output)))
end

--- An unsandboxed worker still running keeps what it left running
--- after the process that started it ended, which the runner adopts,
--- while another worker ends. `late` is orphaned to the runner from a
--- worker that started nothing in a group of its own, and so adopts
--- nothing itself; it is told to finish only after the other worker has
--- ended. Started two at a time in the order of their paths, `then`
--- starts only once `ends` has ended and the runner has ended the
--- strays it would.
local function test_a_running_workers_orphan_outlives_another_worker(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", fixture.FAKE))
  local root = tmp .. "/project"
  local shared = tmp .. "/shared"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(root .. "/bin"))
  assert(Fs.mkdirs(shared))
  assert(Fake.place(probe, root .. "/bin/probe"))
  assert(Fake.place(probe, shared .. "/late"))
  local await = [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local function await(path: string, seconds: integer)
  local deadline = Clock.monotonic_ns() + seconds * 1000 * 1000 * 1000
  while not assert(Fs.status(path)).exists do
    assert(Clock.monotonic_ns() < deadline, "waited for " .. path)
    local _, _ = sys.nanosleep(5 * 1000 * 1000)
  end
end
]]
  local function place(name: string, source: string)
    local text = source:gsub("SHARED", function(): string return shared end)
    assert(Fs.write(root .. "/suite/" .. name, text))
  end
  local function write(name: string, body: string) place(name, await .. body) end
  write("orphans_test.tl", [[
local Child = require("cosmic.child")

local function test_orphans()
  -- In this worker's group, as `late` is, and so no subreaper made.
  local r = assert(Child.run({ "bin/probe", "start", "SHARED/late", "late" },
    { process_group = false, timeout_ns = Clock.seconds(30) }))
  assert(r.ok)
  assert(Fs.write("SHARED/ready", ""))
  await("SHARED/then", 30)
  assert(Fs.write("SHARED/go", ""))
  await("SHARED/done", 10)
end
]])
  write("ends_test.tl", [[
local function test_ends()
  await("SHARED/ready", 30)
end
]])
  place("then_test.tl", [[
local Fs = require("cosmic.fs")
local function test_then()
  assert(Fs.write("SHARED/then", ""))
end
]])
  local output = tmp .. "/run.out"
  local result = invoke(root, output, { "--jobs", "2" })
  local text = assert(Fs.read(output))
  assert(result.ok, text)
  assert(assert(Fs.status(shared .. "/done")).exists, text)
end

local function test_limits_must_be_positive_whole_numbers(tmp: string)
  local root = project(tmp, "unused")
  local output = tmp .. "/limits.out"
  local result = invoke(root, output, { "--timeout", "0", "suite/fine_test.tl" })
  assert(result.code == 2, assert(Fs.read(output)))
  assert(assert(Fs.read(output)):find("--timeout must be a positive whole number", 1, true))
  result = invoke(root, output, { "--jobs", "x", "suite/fine_test.tl" })
  assert(result.code == 2, assert(Fs.read(output)))
  local env = environment()
  env["COSMIC_TEST_TIMEOUT"] = "soon"
  result = invoke(root, output, { "suite/fine_test.tl" }, env)
  assert(result.code == 2, assert(Fs.read(output)))
  assert(assert(Fs.read(output)):find("COSMIC_TEST_TIMEOUT must be", 1, true))
  -- Only that it parses matters: generous for a slow host's run of
  -- fine_test, and short of this test's own deadline, so a hang there is
  -- told by the nested run.
  env["COSMIC_TEST_TIMEOUT"] = "20"
  result = invoke(root, output, { "suite/fine_test.tl" }, env)
  assert(result.ok, assert(Fs.read(output)))
  -- A deadline named no longer than FUZZ_SECONDS would end a fuzz test
  -- before it reports, and is refused with the deadline that fits.
  env["FUZZ_SECONDS"] = "20"
  result = invoke(root, output, { "suite/fine_test.tl" }, env)
  assert(result.code == 2, assert(Fs.read(output)))
  local said = assert(Fs.read(output))
  assert(said:find("COSMIC_TEST_TIMEOUT=20 is no longer than FUZZ_SECONDS=20", 1, true), said)
  assert(said:find("give --timeout 200", 1, true), said)
  -- Unnamed, the deadline is ten times FUZZ_SECONDS.
  env["COSMIC_TEST_TIMEOUT"] = nil
  result = invoke(root, output, { "suite/fine_test.tl" }, env)
  assert(result.ok, assert(Fs.read(output)))
end

--- The runner removes a passing test's directory, the real one behind
--- the link included, and leaves a failing test's to look at.
local function test_a_passing_tests_directory_is_removed(tmp: string)
  local root = tmp .. "/project"
  local temp = tmp .. "/temp"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(temp))
  assert(Fs.write(root .. "/suite/left_test.tl", [[
local Fs = require("cosmic.fs")
local function test_passes(tmp: string)
  assert(Fs.write(tmp .. "/kept", "x"))
end
local function test_fails(tmp: string)
  assert(Fs.write(tmp .. "/kept", "x"))
  error("fails")
end
]]))
  local env = environment()
  env["TMPDIR"] = temp
  local output = tmp .. "/left.out"
  local result = invoke(root, output, { "suite/left_test.tl" }, env)
  local text = assert(Fs.read(output))
  assert(not result.ok, text)
  assert(text:find("1 of 2 tests failed", 1, true), text)
  assert(text:find("its directory is kept: " .. assert(Fs.absolute(temp)) .. "/cosmic-test-",
    1, true), text)
  local left: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(temp)))) do
    if name:sub(1, 12) == "cosmic-test-" and name:sub(1, 21) ~= "cosmic-test-children-" then
      left[#left + 1] = name
    end
  end
  assert(#left == 1, table.concat(left, ", "))
  local scratch = temp .. "/" .. left[1]
  assert(assert(Fs.read(scratch .. "/real/kept")) == "x")
  assert(assert(sys.lstat(scratch .. "/tmp")).kind == "link")
end

--- A run cancelled by SIGTERM ends every worker it had running and
--- removes each one's directory: a test it ended never finished, so
--- nothing in its directory is left to look at.
local function test_a_cancelled_run_removes_its_ended_workers_directories(tmp: string)
  local root = tmp .. "/project"
  local temp = tmp .. "/temp"
  local marks = tmp .. "/marks"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(temp))
  assert(Fs.mkdirs(marks))
  assert(Fs.write(root .. "/suite/held_test.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
Test.policy { env = { "MARKS" } }
local function hold(tmp: string, name: string)
  assert(Fs.write(tmp .. "/kept", "x"))
  assert(Fs.write(assert(Env.get("MARKS")) .. "/" .. name, "x"))
  while true do end
end
local function test_first(tmp: string) hold(tmp, "first") end
local function test_second(tmp: string) hold(tmp, "second") end
]]))
  local env = environment()
  env["TMPDIR"] = temp
  env["MARKS"] = marks
  local output = tmp .. "/cancelled.out"
  local file = assert(Fs.open_write(output))
  local held = Test.cosmic(
    { "test", "--jobs", "2", "--timeout", "60", "suite/held_test.tl" },
    { timeout_ns = Child.FOREVER, cwd = root, env = env, stdout = file.fd, stderr = file.fd })
  local runner, trouble = Child.start(held.argv, held.options)
  assert(file:close())
  local handle <close> = assert(runner, trouble)
  local deadline = Clock.monotonic_ns() + Clock.seconds(30)
  while not (assert(Fs.status(marks .. "/first")).exists and assert(Fs.status(marks .. "/second")).exists) do
    assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
    -- Leaves the runner running, as a timed `wait` would not.
    local done, _ = Child.wait_any({ handle }, Clock.ms(50))
    assert(done == nil, "the runner ended before its tests started\n" .. assert(Fs.read(output)))
  end
  assert(handle:stop(sys.SIGTERM))
  local result = assert(handle:wait(Clock.seconds(30)))
  local text = assert(Fs.read(output))
  assert(not result.timed_out and result.signal == sys.SIGTERM, text)
  assert(text:find("test: cancelled; every running test was ended", 1, true), text)
  local left: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(temp)))) do
    if name:sub(1, 12) == "cosmic-test-" and name:sub(1, 21) ~= "cosmic-test-children-" then
      left[#left + 1] = name
    end
  end
  assert(#left == 0, table.concat(left, ", ") .. "\n" .. text)
end

--- A run cancelled after a test failed names that test's directory,
--- which it keeps, as a finished run's report does.
local function test_a_cancelled_run_names_a_failed_tests_directory(tmp: string)
  local root = tmp .. "/project"
  local temp = tmp .. "/temp"
  local marks = tmp .. "/marks"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(temp))
  assert(Fs.mkdirs(marks))
  -- One job at a time: the held test starts only once the failed one's
  -- result is collected.
  assert(Fs.write(root .. "/suite/failed_test.tl", [[
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
Test.policy { env = { "MARKS" } }
local function test_a_fails(tmp: string)
  assert(Fs.write(tmp .. "/kept", "x"))
  error("fails")
end
local function test_b_holds()
  assert(Fs.write(assert(Env.get("MARKS")) .. "/held", "x"))
  while true do end
end
]]))
  local env = environment()
  env["TMPDIR"] = temp
  env["MARKS"] = marks
  local output = tmp .. "/cancelled.out"
  local opened = assert(Fs.open_write(output))
  local failed = Test.cosmic(
    { "test", "--jobs", "1", "--timeout", "60", "suite/failed_test.tl" },
    { timeout_ns = Child.FOREVER, cwd = root, env = env, stdout = opened.fd, stderr = opened.fd })
  local runner, trouble = Child.start(failed.argv, failed.options)
  assert(opened:close())
  local handle <close> = assert(runner, trouble)
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  while not assert(Fs.status(marks .. "/held")).exists do
    assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
    local done, _ = Child.wait_any({ handle }, Clock.ms(50))
    assert(done == nil, "the runner ended before its tests started\n" .. assert(Fs.read(output)))
  end
  assert(handle:stop(sys.SIGTERM))
  local result = assert(handle:wait(Clock.seconds(5)))
  local text = assert(Fs.read(output))
  assert(not result.timed_out and result.signal == sys.SIGTERM, text)
  assert(text:find("test: cancelled; every running test was ended", 1, true), text)
  assert(text:find("test: FAIL  suite.failed_test test_a_fails: ", 1, true), text)
  local named = text:match("its directory is kept: ([^\n]+)/real")
  assert(named ~= nil and named:find(assert(Fs.absolute(temp)) .. "/cosmic-test-", 1, true) == 1,
    text)
  assert(assert(Fs.read(named .. "/real/kept")) == "x", text)
end

--- A fixture runtime's startup hooks pause one startup for a handshake;
--- a worker inheriting them would pause too, with nobody to release it.
--- The handshake's own variables never reach a run this program starts
--- ([`Test.cosmic`] drops them, and the core clears any
--- other of their prefix as it starts), so the filter's case for them
--- is the second half's. The first holds the rest of the filter end to
--- end: its suite declares the variables, so the run's own filter
--- ([`test_key.worker_environment`]), not the declaration, is what drops how
--- the run was started (OLDPWD, SHLVL).
local function test_workers_start_without_the_startup_hooks(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/hooks_test.tl", [[
local Env = require("cosmic.env")
local Test = require("cosmic.test")
Test.policy { env = { "OLDPWD", "SHLVL", "KEPT_BY_THE_WORKER" } }
local function test_no_hooks()
  assert(Env.get("OLDPWD") == nil and Env.get("SHLVL") == nil)
  assert(Env.get("KEPT_BY_THE_WORKER") == "yes")
end
]]))
  local env = environment()
  env["OLDPWD"] = "/elsewhere"
  env["SHLVL"] = "3"
  env["KEPT_BY_THE_WORKER"] = "yes"
  local output = tmp .. "/hooks.out"
  local result = invoke(root, output, { "suite/hooks_test.tl" }, env)
  assert(result.ok, assert(Fs.read(output)))
  local kept = test_key.worker_environment({ COSMIC_PORTABLE_STARTUP_TEST_GO = "x",
    COSMIC_PORTABLE_CACHE = "c", PATH = "p", COSMIC_REBOOTED = "1", COSMIC_REBOOTED_PROCESS = "42", COSMIC_REBOOTED_TOOL = "/t",
    OLDPWD = "/elsewhere",
    _ = "/usr/bin/timeout", SHLVL = "2", COSMIC_BUILD_CACHE = "/shared/cache.db",
    COSMIC_VERDICT_CACHE = "/shared/verdicts.db", COSMIC_TEST_NO_SHARED = "1", COSMIC_TEST_BAIL = "1",
    COSMIC_TEST_CHECK_TYPES = "1", COSMIC_TEST_TYPES = "1",
    COSMIC_REBUILD_LOCK_HANDED = "/tree/o/rebuild.lock" })
  assert(kept["COSMIC_PORTABLE_STARTUP_TEST_GO"] == nil)
  -- Nor a rebuild lock handed to the run: what a test starts holds none
  -- of the run's (internal.build.rebuild_lock).
  assert(kept["COSMIC_REBUILD_LOCK_HANDED"] == nil)
  -- Nor whether this run stands on shared verdicts: a `cosmic test` a
  -- test starts says that for itself.
  assert(kept["COSMIC_TEST_NO_SHARED"] == nil and kept["COSMIC_TEST_BAIL"] == nil)
  -- Nor whether it was a checked one, and its workers told to report.
  assert(kept["COSMIC_TEST_CHECK_TYPES"] == nil and kept["COSMIC_TEST_TYPES"] == nil)
  -- Neither cache every checkout shares is a worker's, unless its test
  -- names one for what it starts.
  assert(kept["COSMIC_BUILD_CACHE"] == "0" and kept["COSMIC_VERDICT_CACHE"] == "0")
  -- How this run was started -- after a tool rebuilt itself, from a
  -- shell that was elsewhere before, or from a script rather than a
  -- terminal (the shell's depth) -- is no worker's to see.
  assert(kept["COSMIC_REBOOTED"] == nil and kept["COSMIC_REBOOTED_PROCESS"] == nil and
      kept["COSMIC_REBOOTED_TOOL"] == nil)
  assert(kept["OLDPWD"] == nil and kept["_"] == nil)
  assert(kept["SHLVL"] == nil)
  assert(kept["COSMIC_PORTABLE_CACHE"] == "c" and kept["PATH"] == "p")
end
