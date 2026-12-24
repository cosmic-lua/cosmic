--- A module's `timeout` in [`Test.policy`] is the longest its tests may run,
--- where it is longer than the run's own (`--timeout`, COSMIC_TEST_TIMEOUT).
--- It is no way to hold a test to less, and the verdict's key holds the
--- limit the test ran under. A slow host's COSMIC_TEST_SLOWDOWN multiplies
--- every limit. A module whose tests start this program has 30 s at least.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local nested_test_fixture = require("internal.build.nested_test_fixture")

--- The program itself, which its tests start. A test that runs `cosmic test`
--- takes minutes where the host is loaded.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  timeout = 180,
}

--- A project of three modules whose one test each sleeps two seconds:
--- one declares no timeout, one declares 100 seconds and one declares 1.
local function project(tmp: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  local function module(name: string, policy: string)
    local head = if policy == "" then "" else 'local Test = require("cosmic.test")\n' .. policy .. "\n" end
    assert(Fs.write(root .. "/suite/" .. name .. "_test.tl", head .. [[

local function test_sleeps()
  local _, _ = require("cosmic.clock").sleep(2000000000)
  assert(true)
end
]]))
  end
  module("plain", "")
  module("long", "Test.policy { timeout = 100 }")
  module("short", "Test.policy { timeout = 1 }")
  return root
end

--- Runs `cosmic test` with `words` in `root`, unsandboxed whatever this
--- run's switch, and returns what it said.
local function invoke(root: string, output: string, words: {string}, slowdown?: string): string
  return nested_test_fixture.run(words, { cwd = root, output = output, unset = { "COSMIC_TEST_ALL", "COSMIC_TEST_TIMEOUT" },
    set = { COSMIC_VERDICT_CACHE = "0", COSMIC_TEST_SLOWDOWN = slowdown or "1", TMPDIR = Fs.dirname(output) },
    timeout_ns = Clock.seconds(150) }).text
end

--- Under `--timeout 1` the module that declares no limit times out and the
--- module that declares 100 seconds does not. A module's limit only
--- lengthens the run's: the one that declares 1 second is held to the run's.
local function test_a_module_declares_a_longer_limit(tmp: string)
  local root = project(tmp)
  local text = invoke(root, tmp .. "/one.out", { "--timeout", "1" })
  assert(text:find("2 of 3 tests failed", 1, true), text)
  assert(text:find("test: FAIL  suite.plain_test test_sleeps: timed out after 1 s", 1, true), text)
  assert(text:find("test: FAIL  suite.short_test test_sleeps: timed out after 1 s", 1, true), text)
  assert(not text:find("FAIL  suite.long_test", 1, true), text)
end

--- The limit a test ran under is in its key. A module that declares 100
--- seconds ran under 100 whichever `--timeout` was lower, so a run with
--- another `--timeout` stands on its verdict; a module that declares
--- none, or fewer seconds than the run gives, ran under the run's, so the
--- same run does not stand on its verdict. The module that declares 1
--- second passes under the run's 5, which a limit that shortened would not.
local function test_the_limit_a_verdict_stood_under_is_in_its_key(tmp: string)
  local root = project(tmp)
  local first = invoke(root, tmp .. "/first.out", { "--timeout", "5" })
  assert(first:find("3 tests passed", 1, true), first)
  local second = invoke(root, tmp .. "/second.out", { "--timeout", "6" })
  assert(second:find("3 tests passed", 1, true), second)
  -- plain ran under 6 seconds where it ran under 5; long and short stood:
  -- long under its 100, short under the run's 6 -- which moved it too.
  assert(second:find("1 stood", 1, true), second)
  assert(second:find("2 ran", 1, true), second)
end

--- COSMIC_TEST_SLOWDOWN=3 makes every limit three times longer: under `--timeout 2`, a 6 s limit, each module's two
--- seconds pass. The key holds the limit times the slowdown, so under `--timeout 3` the modules held to the run's limit
--- run again, and the one that declares 100 seconds, 300 either way, stands.
local function test_a_slow_hosts_slowdown_multiplies_every_limit(tmp: string)
  local root = project(tmp)
  local slowed = invoke(root, tmp .. "/slowed.out", { "--timeout", "2" }, "3")
  assert(slowed:find("3 tests passed", 1, true), slowed)
  local longer = invoke(root, tmp .. "/longer.out", { "--timeout", "3" }, "3")
  assert(longer:find("3 tests passed", 1, true), longer)
  assert(longer:find("1 stood", 1, true), longer)
  assert(longer:find("2 ran", 1, true), longer)
end

--- A module whose tests start this program (`profiles = { "cosmic" }` gives it `lua`; `tool` too) is held to 30 s at least
--- ([`internal.build.test_key`]'s `starts_program_ns`): under `--timeout 1` its two seconds pass, where a module that starts
--- nothing times out.
local function test_a_module_that_starts_the_program_has_thirty_seconds_at_least(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  for name, policy in pairs({ starts = 'Test.policy { profiles = { "cosmic" } }', plain = "" }) do
    local head = if policy == "" then "" else 'local Test = require("cosmic.test")\n' .. policy .. "\n" end
    assert(Fs.write(root .. "/suite/" .. name .. "_test.tl", head .. [[

local function test_sleeps()
  local _, _ = require("cosmic.clock").sleep(2000000000)
  assert(true)
end
]]))
  end
  local text = invoke(root, tmp .. "/starts.out", { "--timeout", "1" })
  assert(text:find("1 of 2 tests failed", 1, true), text)
  assert(text:find("test: FAIL  suite.plain_test test_sleeps: timed out after 1 s", 1, true), text)
  assert(not text:find("FAIL  suite.starts_test", 1, true), text)
end

--- A fuzz property that runs out of time under FUZZ_ITERS is told what lengthens its deadline; a test is not.
local function test_a_fuzz_property_that_runs_out_is_told_what_lengthens_it(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/slow_test.tl", [[
local Fuzz = require("cosmic.fuzz")

local function test_sleeps()
  local _, _ = require("cosmic.clock").sleep(2000000000)
  assert(true)
end

local function fuzz_sleeps(): Fuzz.Target
  return Fuzz.target({ name = "sleeps", gen = function(_src: Fuzz.Source): string return "" end,
    check = function(_input: string): boolean, string
      local _, _ = require("cosmic.clock").sleep(2000000000)
      return true, ""
    end })
end
]]))
  local said = nested_test_fixture.run({ "--timeout", "1" }, { cwd = root, output = tmp .. "/slow.out",
    unset = { "COSMIC_TEST_ALL", "COSMIC_TEST_TIMEOUT", "FUZZ_SECONDS" },
    set = { COSMIC_VERDICT_CACHE = "0", COSMIC_TEST_SLOWDOWN = "1", TMPDIR = tmp, FUZZ_ITERS = "500" },
    timeout_ns = Clock.seconds(150) }).text
  assert(said:find("2 of 2 tests failed", 1, true), said)
  local _, hints = said:gsub("FUZZ_ITERS=500 lengthens no deadline: give a longer %-%-timeout SECONDS; with neither that nor COSMIC_TEST_TIMEOUT named, FUZZ_SECONDS=N", "")
  assert(hints == 1, said)
end

--- A test that runs out of time says where its processes waited: one that opens a FIFO no process writes waits in the
--- kernel at wait_for_partner, which the line says, with what it means. Only Linux has a /proc to read it from.
local function test_a_test_that_runs_out_says_where_it_waited(tmp: string)
  local names = assert(sys.uname())
  if names.sysname ~= "Linux" then Test.skip("only Linux says where a process waits in /proc") end
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/fifo_test.tl", [[

local function test_opens_a_fifo(tmp: string)
  assert(require("cosmic.sys").mkfifo(tmp .. "/pipe"))
  local _, _ = require("cosmic.fs").read(tmp .. "/pipe")
end
]]))
  local text = invoke(root, tmp .. "/fifo.out", { "--timeout", "1" })
  assert(text:find("test: FAIL  suite.fifo_test test_opens_a_fifo: timed out after 1 s", 1, true), text)
  assert(text:find("\n  as it ran out: ", 1, true), text)
  assert(text:find("waited in the kernel at wait_for_partner, opening a FIFO", 1, true), text)
end

--- The file `name` a test wrote in its own directory, somewhere below `dir`; nil where there is none yet.
local function written_below(dir: string, name: string): string?
  -- A directory that goes as it is walked fails the walk: the caller looks again.
  local paths, _ = Fs.walk(dir)
  for _, path in ipairs(paths or {}) do
    if Fs.basename(path) == name then return dir .. "/" .. path end
  end
  return nil
end

--- Runs a module of two tests under a limit of four seconds, and stops the runner for five once the second has begun,
--- which then prints more than a pipe or a socket holds: what the run said. `sandbox` is its COSMIC_TEST_SANDBOX. With
--- `prints`, the second prints without a pause until then, so the stop meets the runner as it reads.
local function stopped_runner(tmp: string, sandbox: string, prints: boolean): string
  local root, temp, output = tmp .. "/project", tmp .. "/temp", tmp .. "/run.out"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.mkdirs(temp))
  assert(Fs.mkdirs(root .. "/data"))
  assert(Fs.write(root .. "/data/file", ""))
  assert(Fs.write(root .. "/suite/prints_test.tl", ([[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

-- A module that reads a directory has its tests' directories on the host, where the runner's stop can be told.
Test.policy { grants = { { path = "data", letters = "r" } } }

local function test_a_first()
  assert(true)
end
local function test_b_prints(tmp: string)
  assert(Fs.write(tmp .. "/begun", ""))
  while not assert(Fs.status(tmp .. "/stopped")).exists do
    if PRINTS then print((("y"):rep(1023) .. "\n"):rep(1024)) else assert(Clock.sleep(Clock.ms(5))) end
  end
  -- The runner reads all there is and judges the deadline while this test still runs.
  assert(Clock.sleep(Clock.ms(300)))
  print((("x"):rep(1023) .. "\n"):rep(2048))
end
]]):gsub("PRINTS", tostring(prints)) .. ""))
  local env: mut {string:string} = Test.environment()
  env["COSMIC_TEST_ALL"], env["COSMIC_TEST_TIMEOUT"] = nil, nil
  env["COSMIC_VERDICT_CACHE"], env["COSMIC_TEST_SLOWDOWN"] = "0", "1"
  env["COSMIC_TEST_SANDBOX"], env["TMPDIR"] = sandbox, temp
  local opened = assert(Fs.open_write(output))
  local started = Test.cosmic({ "test", "--timeout", "4", "--jobs", "1" },
    { cwd = root, env = env, stdout = opened.fd, stderr = opened.fd, process_group = true, timeout_ns = Clock.seconds(60) })
  local runner <close> = assert(Child.start(started.argv, started.options))
  assert(opened:close())
  local begun: string? = nil
  local limit = Clock.monotonic_ns() + Clock.seconds(50)
  while begun == nil do
    assert(Clock.monotonic_ns() < limit and not assert(runner:try_wait()).finished, assert(Fs.read(output)))
    assert(Clock.sleep(Clock.ms(5)))
    begun = written_below(temp, "begun")
  end
  local darwin = assert(sys.uname()).sysname == "Darwin"
  -- SIGSTOP and SIGCONT, which the two number differently.
  assert(sys.kill(runner.pid, if darwin then 17 else 19 end))
  assert(Fs.write(Fs.dirname(begun!) .. "/stopped", ""))
  assert(Clock.sleep(Clock.seconds(5)))
  assert(sys.kill(runner.pid, if darwin then 19 else 18 end))
  assert(runner:wait())
  return assert(Fs.read(output))
end

--- The time in which the runner reads nothing is not a test's: one that has more to say than its pipe holds waits for
--- the runner. Unsandboxed, each test has a worker of its own.
local function test_the_time_the_runner_is_away_is_not_the_tests(tmp: string)
  local text = stopped_runner(tmp, "0", false)
  assert(text:find("2 tests passed", 1, true), text)
end

--- Asserts that `text`, what the run of [`stopped_runner`] said, has both tests pass in copies of one worker; skips the
--- test where the host forks none.
local function not_a_copys(text: string)
  if text:find("; sandboxed", 1, true) == nil then
    Test.skip("its run's workers ran unsandboxed, where none forks: this host nests no sandbox in this test's", "nest")
  end
  local abi, _ = confine.landlock_abi()
  if abi == nil or abi < 6 then
    Test.skip("a worker forks where Landlock scopes signals, from ABI 6", "landlock:6")
  end
  assert(text:find("2 tests ran in copies of 1 worker", 1, true), text)
  assert(text:find("2 tests passed", 1, true), text)
end

--- Nor is it that of a test run in a copy of a worker its module's tests share, whose runner reads a socket.
local function test_the_time_the_runner_is_away_is_not_a_copys(tmp: string)
  not_a_copys(stopped_runner(tmp, "", false))
end

--- Nor where the runner is stopped as it reads what the copy prints: that time is not the reading's.
local function test_the_time_the_runner_is_stopped_as_it_reads_is_not_a_copys(tmp: string)
  not_a_copys(stopped_runner(tmp, "", true))
end

--- A slowdown that is no whole number from 1 to 20 is refused before any test runs, and the run says why.
local function test_a_slowdown_that_is_no_whole_number_from_one_to_twenty_is_refused(tmp: string)
  local root = project(tmp)
  for _, given in ipairs({ "0", "1.5", "slow", "21" }) do
    local said = invoke(root, tmp .. "/refused.out", { "--timeout", "1" }, given)
    assert(said:find("COSMIC_TEST_SLOWDOWN must be", 1, true), said)
    assert(not said:find("test_sleeps", 1, true), said)
  end
end
