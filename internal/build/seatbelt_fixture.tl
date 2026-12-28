--- Shared test support for Seatbelt tests: skipping off macOS, checking the Teal code a test gives a child on
--- non-macOS hosts, reading Seatbelt denials from the system log, and waiting for a process to exit.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")

local record seatbelt_fixture
end

--- Skips the test if the host is not macOS, because Seatbelt holds `held` only on macOS. `held` describes what
--- Seatbelt holds in the test's subject, and defaults to "a child".
function seatbelt_fixture.macos_only(held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then
    Test.skip("Seatbelt holds " .. (held or "a child") .. " only on macOS")
  end
end

--- Fails the test unless this program, started with `words`, exits 0.
local function accepted(words: {string})
  local started = Test.cosmic(words, {
    env = Test.environment(), stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, "the Teal check for this macOS-only test ended " ..
      (if result.timed_out then "after 60 s" else "with code " .. tostring(result.code) .. ", signal " ..
          tostring(result.signal) end) .. ": " .. (result.stdout or ""))
end

--- Skips the test off macOS, like [`seatbelt_fixture.macos_only`], after type-checking `chunk` (the full Teal code
--- the test passes to `-e` on macOS). A type error in `chunk` fails the test on every host. The test declares what
--- starting this program needs, and calls this function before anything that only macOS can do. `held` describes what
--- Seatbelt holds in the test's subject, and defaults to "a child".
function seatbelt_fixture.macos_only_chunk(chunk: string, held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then
    -- `-e` checks all of what it is given, then runs it: this returns first.
    accepted({ "-e", "if (...) == \"checked\" then return end " .. chunk, "checked" })
  end
  seatbelt_fixture.macos_only(held)
end

--- Checks the `--standalone` program at `path` off macOS and then skips the test, like
--- [`seatbelt_fixture.macos_only_chunk`]. `held` describes what Seatbelt holds in the test's subject, and defaults to
--- "a child".
function seatbelt_fixture.macos_only_script(path: string, held?: string)
  if assert(sys.uname()).sysname ~= "Darwin" then accepted({ "check", "--standalone", path }) end
  seatbelt_fixture.macos_only(held)
end

--- Waits up to 5 s for process `pid` to exit (a killed orphan is reaped by launchd). Returns true and "" if the
--- process exits, or false and a message naming `pid` if it is still running.
function seatbelt_fixture.goes(pid: integer): boolean, string
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  while true do
    local alive, _, errno = sys.kill(pid, 0)
    if not alive and errno == sys.ESRCH then return true, "" end
    if Clock.monotonic_ns() >= deadline then
      return false, "process " .. tostring(pid) .. " is still running after 5 s"
    end
    assert(Clock.sleep(Clock.ms(20)))
  end
end

--- Returns "\nlog: " followed by the last 60 lines of recent Seatbelt denials from the system log, showing what a
--- profile lacks. `window` sets how far back `log show` reads (passed to `--last`) and defaults to "1m". The read
--- times out after 4 s, well under the 10 s timeout of calling tests, so a failing check on a busy runner still
--- reports its own message.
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

--- Builds the reporting program that children run (internal/build/seatbelt_fake.tl) into `tmp` and returns its real
--- path. A test requires that module itself so its main is in the test's closure.
function seatbelt_fixture.program(tmp: string): string
  return (assert(sys.realpath(assert(Fake.build(tmp .. "/fake", "internal.build.seatbelt_fake")))))
end

return seatbelt_fixture
