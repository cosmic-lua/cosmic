--- A signal this process started ignoring stays ignored under a guard
--- ([`Signal.guard`]): the one case of cosmic.signal whose fixture
--- starts with SIGINT ignored, which only a shell's `trap '' INT` sets
--- up here.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")

--- The host's sh, which ignores SIGINT for the program it execs, and
--- the program itself, through its launcher. The launcher starts the
--- core its cache already holds, for which it runs the host's `uname`,
--- `stat` and `sha256sum`, each granted where a host has it, under /bin
--- or /usr/bin.
Test.policy{ profiles = { "cosmic" }, grants = {
  { path = "/bin/sh", letters = "r" }, { path = "/usr/bin/sh", letters = "r" },
  { path = "/bin/uname", letters = "r" }, { path = "/usr/bin/uname", letters = "r" },
  { path = "/bin/stat", letters = "r" }, { path = "/usr/bin/stat", letters = "r" },
  { path = "/bin/sha256sum", letters = "r" }, { path = "/usr/bin/sha256sum", letters = "r" },
  { path = "o/bin", letters = "rx" } } }

local function nested_cosmic_environment(): {string:string}
  local environment = Env.all()
  -- These hooks belong to the portable test's outer Cosmic startups. A
  -- nested fixture has no matching FIFO handshake and must not inherit them.
  environment.COSMIC_PORTABLE_STARTUP_TEST_READY = nil -- checked: map_field
  environment.COSMIC_PORTABLE_STARTUP_TEST_GO = nil -- checked: map_field
  return environment
end

--- A signal this process ignores -- `cosmic test &` from a script, whose
--- shell ignores SIGINT for it -- is not the guard's to catch.
local function test_guard_leaves_an_ignored_signal_ignored(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/ignoring.tl"
  assert(Fs.write(fixture, [[
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
return function(argv: {string}): integer
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local caught = guard:cancelled()
  assert(guard:close())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  assert(Fs.write((argv[1] or ""), tostring(caught)))
  return 0
end
]]))
  -- TODO: start the fixture with SIGINT ignored in cosmic, through
  -- [`Test.cosmic`], once cosmic.sys can set a signal's
  -- disposition, and move this case to cosmic/signal_tool_test.tl.
  local r = assert(Child.run({ "/bin/sh", "-c", "trap '' INT; exec \"$0\" \"$@\"",
    assert(Proc.executable()), fixture, report },
    { env = nested_cosmic_environment(), stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local got, _ = Fs.read(report)
  assert(got == "0", tostring(got))
end

--- A child starts with SIGINT and SIGTERM at their default, though this
--- process ignores them (`cosmic test &`): the process holds them in a
--- guard and passes them on, so a child that inherited the ignore would
--- shrug off what its parent passes, and a test that signals its own
--- process would find none delivered.
local function test_a_child_of_a_process_that_ignores_sigint_starts_with_it_at_its_default(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/parent.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
return function(argv: {string}): integer
  local r = assert(Child.run({ "/bin/sh", "-c", "kill -INT $$; exit 0" }, { timeout_ns = Child.FOREVER }))
  assert(Fs.write((argv[1] or ""), tostring(r.signal)))
  return 0
end
]]))
  local r = assert(Child.run({ "/bin/sh", "-c", "trap '' INT; exec \"$0\" \"$@\"",
    assert(Proc.executable()), fixture, report },
    { env = nested_cosmic_environment(), stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local got, _ = Fs.read(report)
  assert(got == "2", "the child's signal was " .. tostring(got))
end
