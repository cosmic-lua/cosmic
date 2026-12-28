--- Projects and assertions shared by the runner's deadline isolation tests.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Fake = require("cosmic.fake")
-- Required so the fake's main module is in each test's closure.
local _ = require("internal.build.test_isolation_fake")
local confine = require("internal.build.confine")
local nested_test_fixture = require("internal.build.nested_test_fixture")

local record fixture
  --- The fake's main module (internal/build/test_isolation_fake.tl), used by a test to build the `probe` passed to
  --- [`fixture.project`].
  FAKE: string
end

fixture.FAKE = "internal.build.test_isolation_fake"

--- Returns the environment for a `cosmic test` run started by these tests, with workers unsandboxed
--- (`COSMIC_TEST_SANDBOX=0`). These tests check the runner's own handling of what a worker reads from and leaves on
--- the host, which a sandbox would block it from reaching.
function fixture.environment(): mut {string:string}
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  return env
end

function fixture.invoke(root: string, output: string, args: {string},
                        env?: {string:string}): Child.Result
  return nested_test_fixture.run(args, { cwd = root, env = env, output = output, timeout_ns = Clock.seconds(60) }).result
end

--- Skips the test if the run that produced `text` could not fork a worker on this host.
function fixture.needs_forks(text: string)
  if text:find("; sandboxed", 1, true) == nil then
    Test.skip("workers ran unsandboxed, where none forks: this host cannot nest a sandbox inside this test's", "nest")
  end
  local abi, _ = confine.landlock_abi()
  if abi == nil or abi < 6 then
    Test.skip("a worker forks only when Landlock scopes signals (ABI 6 or later)", "landlock:6")
  end
end

--- Creates a project under `tmp` with three tests and returns its root path: a hung test, a test that exits its own
--- process after printing, and a quiet test that passes. When `probe` is given, places it at bin/probe and the hung
--- test starts it in its own process group (which ending the worker's group does not reach), marked with `marker`,
--- and keeps it running. Without `probe`, the hung test spins without starting any child.
function fixture.project(tmp: string, marker: string, probe?: string): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  if probe ~= nil then
    assert(Fs.mkdirs(root .. "/bin"))
    assert(Fake.place(probe, root .. "/bin/probe"))
  end
  local hang = [[
local Child = require("cosmic.child")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy { grants = { { path = "bin/probe", letters = "rx" } } }

local held: mut {Child.Handle} = {}
local function test_hangs()
  table.insert(held, (assert(Child.start({ "bin/probe", "sleep-forever", "MARKER" }, { timeout_ns = Child.FOREVER }))))
  -- Still running a moment on, so what is found gone below was there:
  -- a probe that never started, or ended at once, fails this instead
  -- of timing out.
  local _, _ = sys.nanosleep(100 * 1000 * 1000)
  local state = assert(assert(held[1]):try_wait())
  assert(not state.finished, "the probe is not running")
  while true do end
end
]]
  if probe == nil then hang = "local function test_hangs() while true do end end\n" end
  assert(Fs.write(root .. "/suite/hang_test.tl", (hang:gsub("MARKER", marker))))
  assert(Fs.write(root .. "/suite/exits_test.tl", [[
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local function test_exits()
  local _, _ = Fs.stdout:write("said something\n")
  Proc.exit(0)
end
]]))
  assert(Fs.write(root .. "/suite/fine_test.tl", [[
local Fs = require("cosmic.fs")
local function test_fine()
  local _, _ = Fs.stdout:write("quiet\n")
end
]]))
  return root
end

--- Returns the PIDs listed in /proc whose command line contains `marker`, covering every process visible in this
--- process's PID namespace and those beneath it.
local function running(marker: string): {string}
  local found: mut {string} = {}
  local names, _ = Fs.list("/proc")
  for _, name in ipairs(names or {}) do
    if name:match("^%d+$") ~= nil then
      local read, _ = Fs.read("/proc/" .. name .. "/cmdline")
      local line = read or ""
      if line:find(marker, 1, true) ~= nil then found[#found + 1] = name end
    end
  end
  return found
end

--- Checks deadline isolation in the selected worker mode. With `probe`, the hung
--- worker also leaves an orphan in its own group: its caller requires the
--- kernel's children list, which lets the runner find and end that orphan.
function fixture.hung_runs(tmp: string, probe: string?, sandbox_workers: boolean)
  -- Reason the sandboxed case ran unsandboxed; if set, skips the test after that case checks the unsandboxed
  -- behavior. Workers nest inside this test's own sandbox, which a host may refuse: the kernel lets root nest
  -- sandboxes only two deep (core/sandbox_root.c's `map_ids`). CI's unprivileged runners nest them.
  local unsandboxed: string? = nil
  for _, mode in ipairs({ if sandbox_workers then "" else "0" end }) do
    local marker = "cosmic-hang-" .. tostring(Clock.monotonic_ns())
    local here = tmp .. "/mode" .. mode
    local root = fixture.project(here, marker, probe)
    local output = here .. "/run.out"
    -- Failing tests keep their temporary directories here.
    local env = fixture.environment()
    env["TMPDIR"] = here .. "/temp"
    env["COSMIC_TEST_SANDBOX"] = mode
    assert(Fs.mkdirs(assert(env["TMPDIR"])))
    local started = Clock.monotonic_ns()
    -- Every test's deadline counts from its worker's start, so the two
    -- that end on their own must load and finish inside it too: two
    -- seconds leaves a slow host room inside this test's own deadline.
    local result = fixture.invoke(root, output, { "--timeout", "2", "--jobs", "2" }, env)
    local text = assert(Fs.read(output))
    assert(not result.ok, text)
    assert(Clock.monotonic_ns() - started < Clock.seconds(30), text)
    assert(text:find("suite.hang_test test_hangs: timed out after 2 s", 1, true), text)
    assert(text:find("suite.exits_test test_exits: the test process exited with status 0 " ..
        "before it reported", 1, true), text)
    assert(text:find("  | said something", 1, true), text)
    assert(not text:find("quiet", 1, true), text)
    assert(text:find("2 of 3 tests failed", 1, true), text)
    local sandboxed = text:find("; sandboxed", 1, true) ~= nil
    if mode == "0" then
      assert(not sandboxed, text)
    elseif not sandboxed and assert(sys.uname()).sysname == "Linux" then
      unsandboxed = confine.unsandboxed_reason(text)
    end
    assert(text:find(if sandboxed then "its pid namespace was ended" else "its process group was ended" end,
      1, true), text)
    -- When the runner can find what a dead worker left behind (Linux), the process the hung test left running is gone
    -- too.
    if probe ~= nil then
      local left = running(marker)
      assert(#left == 0, mode .. ": left running: " .. table.concat(left, " "))
    end
  end
  if unsandboxed ~= nil then Test.skip(unsandboxed) end
end

return fixture
