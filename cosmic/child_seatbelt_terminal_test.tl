--- [`Child.start_on_pty`] on macOS (core/sandbox_rules.c's trampoline, cosmic/sandbox/seatbelt.tl's
--- terminal rules): a child started on a pty has it as its controlling
--- terminal, under a policy or not. The child is a fake
--- (internal/build/seatbelt_fake.tl) that reports what it can do with its
--- terminal. They run on macOS alone.
---
--- The trampoline's TIOCSCTTY runs only where the slave's
--- open did not already acquire it, which a fresh pty's does, so no test
--- reaches it; the open's acquisition is what these tests show.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Poll = require("cosmic.poll")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")
-- The fake's main, in this test's closure.
local _ = require("internal.build.seatbelt_fake")

--- The system's own paths and the temporary directory.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

--- How a run ended, for the message of a failed assertion.
local function describe(result: Child.Result): string
  return "code " .. tostring(result.code) .. ", signal " .. tostring(result.signal) ..
    ", timed out " .. tostring(result.timed_out)
end

--- The reporting program, built into `tmp`, by its real path.
local function report_program(tmp: string): string
  return (assert(sys.realpath(assert(Fake.build(tmp .. "/fake", "internal.build.seatbelt_fake")))))
end

--- What `binary` reports of its terminal when started on a pty of its own
--- with the standard `streams` on it, under `policy` where given, and how it
--- ended.
local function on_pty(binary: string, streams: {integer}, policy?: Sandbox.Policy): string, Child.Result
  local on: mut {integer:boolean} = {}
  for _, number in ipairs(streams) do
    on[number] = true
  end
  local opts: Child.Options = { policy = policy, timeout_ns = Clock.seconds(5),
    stdin = if on[0] ~= true then "null" else nil end, stderr = if on[2] ~= true then "null" else nil end }
  local started = assert(Child.start_on_pty({ binary, "terminal" }, opts, { streams = streams, keep_slave = true }))
  -- Darwin drops what a slave wrote and the master had not read when the
  -- slave's last descriptor closes, which a child that writes and exits at
  -- once would cause: this holds the slave until all is read.
  local said: string = ""
  local function read_some(wait_ns: integer): boolean
    local ready, _ = Poll.readable(started.master, wait_ns)
    if not ready then return false end
    local data, _ = sys.read(started.master, 4096)
    if data == nil then return false end
    if data == "" then return false end
    said = said .. data
    return true
  end
  local result: Child.Result?
  while result == nil do
    local done, _ = Child.wait_any({ started.child }, Clock.ms(1))
    if done ~= nil then
      result = assert(done:wait())
    else
      read_some(Clock.ms(50))
    end
  end
  while read_some(Clock.ms(200)) do end
  assert(sys.close(started.slave))
  assert(sys.close(started.master))
  return (said:gsub("\r", "")), result
end

--- A policy that runs `binary` and grants nothing else.
local function running(binary: string): Sandbox.Policy
  return { grants = { { profile = "system" }, { path = binary, letters = "rx" } } }
end

--- Asserts that `said` holds the Lua pattern `pattern`, showing all of it
--- otherwise.
local function holds(said: string, pattern: string)
  assert(said:find(pattern), "missing " .. pattern .. " in " .. string.format("%q", said))
end

--- A policy's child started on a pty has it as its controlling terminal:
--- /dev/tty opens and is the terminal its stdin is on, ttyname names the
--- slave, and an ioctl succeeds through either, as the profile grants them.
local function test_a_policy_child_on_a_pty_has_it_as_its_controlling_terminal(tmp: string)
  SeatbeltFixture.macos_only()
  local binary = report_program(tmp)
  local said, result = on_pty(binary, { 0, 1, 2 }, running(binary))
  assert(result.code == 0, describe(result) .. string.format(" %q", said))
  holds(said, "ttyname=/dev/ttys%d+")
  holds(said, "devtty=ok")
  holds(said, "\nioctl=ok")
  holds(said, "ttyioctl=ok")
  holds(said, "controlling=stdin")
end

--- The terminal is the pty's alone: where stdin is not on it the child has
--- none, so /dev/tty is refused it as for any policy's child.
local function test_a_policy_child_with_stdin_off_the_pty_has_no_controlling_terminal(tmp: string)
  SeatbeltFixture.macos_only()
  local binary = report_program(tmp)
  local said, result = on_pty(binary, { 1 }, running(binary))
  assert(result.code == 0, describe(result) .. string.format(" %q", said))
  -- EPERM, which the profile gives where it has no /dev/tty rule; with the
  -- rule and no terminal it would be ENXIO.
  holds(said, "devtty=fail errno=1 ")
end

--- A start with no policy gets the pty as its controlling terminal on macOS
--- too, through the same steps of the trampoline.
local function test_a_child_without_a_policy_on_a_pty_has_it_as_its_controlling_terminal(tmp: string)
  SeatbeltFixture.macos_only()
  local binary = report_program(tmp)
  local said, result = on_pty(binary, { 0, 1, 2 })
  assert(result.code == 0, describe(result) .. string.format(" %q", said))
  holds(said, "ttyname=/dev/ttys%d+")
  holds(said, "devtty=ok")
  holds(said, "\nioctl=ok")
  holds(said, "ttyioctl=ok")
  holds(said, "controlling=stdin")
end

--- A policy child cannot change its slave's mode (the terminal's rules grant
--- its data and ioctls, not its attributes), though it reads and writes it.
local function test_a_policy_child_cannot_chmod_its_slave_but_uses_it(tmp: string)
  SeatbeltFixture.macos_only()
  local binary = report_program(tmp)
  local said, result = on_pty(binary, { 0, 1, 2 }, running(binary))
  assert(result.code == 0, describe(result) .. string.format(" %q", said))
  holds(said, "slave=ok")
  holds(said, "chmod=fail errno=1 ")
  local plain = on_pty(binary, { 0, 1, 2 })
  holds(plain, "chmod=ok")
end
