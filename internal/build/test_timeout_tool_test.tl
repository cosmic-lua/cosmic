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

--- The program itself, which its tests start. A test that runs `cosmic test`
--- takes minutes where the host is loaded.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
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
  local fd = assert(Fs.open_write(output)):release()
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["COSMIC_VERDICT_CACHE"] = "0"
  env["COSMIC_TEST_ALL"] = nil
  env["COSMIC_TEST_TIMEOUT"] = nil
  env["COSMIC_TEST_SLOWDOWN"] = slowdown or "1"
  env["TMPDIR"] = Fs.dirname(output)
  local argv: mut {string} = { "test" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  local started = Test.cosmic(argv, {
    cwd = root, env = env, stdout = fd, stderr = fd,
    process_group = true, timeout_ns = Clock.seconds(150),
  })
  local result, trouble = Child.run(started.argv, started.options)
  assert(Fs.close(fd))
  assert(result ~= nil, trouble)
  return (assert(Fs.read(output)))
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

--- A slowdown that is no whole number from 1 to 20 is refused before any test runs, and the run says why.
local function test_a_slowdown_that_is_no_whole_number_from_one_to_twenty_is_refused(tmp: string)
  local root = project(tmp)
  for _, given in ipairs({ "0", "1.5", "slow", "21" }) do
    local said = invoke(root, tmp .. "/refused.out", { "--timeout", "1" }, given)
    assert(said:find("COSMIC_TEST_SLOWDOWN must be", 1, true), said)
    assert(not said:find("test_sleeps", 1, true), said)
  end
end
