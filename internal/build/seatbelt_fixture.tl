--- What the tests of Seatbelt's hold on a program share: the skip off
--- macOS, the check there of the Teal a test gives a child, the system
--- log's account of what was denied, and the wait for a process to go.
--- Test support.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")

local record seatbelt_fixture
end

--- Ends the test where Seatbelt does not hold `held`.
--- @param held what Seatbelt holds in the test's subject, a child where nil
function seatbelt_fixture.macos_only(held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then
    Test.skip("Seatbelt holds " .. (held or "a child") .. " on macOS alone")
  end
end

--- Fails the test unless this program, started with `words`, exits 0.
local function accepted(words: {string})
  local started = Test.cosmic(words, {
    env = Test.environment(), stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, "the check of the Teal this test runs on macOS alone ended " ..
      (if result.timed_out then "at its 60 s" else "with code " .. tostring(result.code) .. ", signal " ..
          tostring(result.signal) end) .. ": " .. (result.stdout or ""))
end

--- Ends the test off macOS, as [`seatbelt_fixture.macos_only`] does, once
--- this program has checked `chunk`, which the test runs by `-e` on macOS: a
--- type error in it fails the test on every host. The test declares what
--- starting this program needs, and calls this before anything only macOS
--- can do.
--- @param chunk the Teal the test gives `-e`, whole
--- @param held what Seatbelt holds in the test's subject, a child where nil
function seatbelt_fixture.macos_only_chunk(chunk: string, held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then
    -- `-e` checks all of what it is given, then runs it: this returns first.
    accepted({ "-e", "if (...) == \"checked\" then return end " .. chunk, "checked" })
  end
  seatbelt_fixture.macos_only(held)
end

--- [`seatbelt_fixture.macos_only_chunk`] of a program the test runs by
--- `--standalone` on macOS.
--- @param path the program's file
--- @param held what Seatbelt holds in the test's subject, a child where nil
function seatbelt_fixture.macos_only_script(path: string, held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then accepted({ "check", "--standalone", path }) end
  seatbelt_fixture.macos_only(held)
end

--- Whether `pid` names no process now, waiting up to 5 s for it to go
--- (an orphan killed is reaped by launchd); where one does, false and which.
function seatbelt_fixture.goes(pid: integer): boolean, string
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  while true do
    local alive, _, errno = sys.kill(pid, 0)
    if not alive and errno == sys.ESRCH then return true, "" end
    if Clock.monotonic_ns() >= deadline then
      return false, "process " .. tostring(pid) .. " is there after 5 s"
    end
    assert(Clock.sleep(Clock.ms(20)))
  end
end

--- What Seatbelt denied lately, as the system's log names it, which says
--- what a profile lacks. The read is bounded to 4 s, well under the 10 s of the tests that call it, so
--- a check that fails on a busy runner still reports its own message.
--- @param window how far back `log show` reads, as its `--last` takes it; "1m" where nil
--- @return "\nlog: " and the last 60 lines of the log
function seatbelt_fixture.denials(window?: string): string
  local result, _ = Child.run({ "/usr/bin/log", "show", "--last", window or "1m", "--style", "compact",
    "--predicate", "eventMessage CONTAINS \"Sandbox: \"" },
    { stdout = "capture", stderr = "capture", stdin = "null", timeout_ns = Clock.seconds(4) })
  if result == nil or result.timed_out then return "\nlog: unread (`log show` took over 4 s)" end
  local lines: mut {string} = {}
  for line in (result.stdout or ""):gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  return "\nlog: " .. table.concat(lines, "\n", math.max(1, #lines - 60), #lines)
end

--- The reporting program the children run (internal/build/seatbelt_fake.tl), built into `tmp`, by its real path. A test
--- requires that module itself, so that its main is of the test's closure.
function seatbelt_fixture.program(tmp: string): string
  return (assert(sys.realpath(assert(Fake.build(tmp .. "/fake", "internal.build.seatbelt_fake")))))
end

return seatbelt_fixture
