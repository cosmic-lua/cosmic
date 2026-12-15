--- A confined child's session, from core/syscalls_test.tl's sandbox
--- tests: the one of them that starts a host program, setsid, to run in
--- a session of its own, and so the one that grants a program of the host's.

local TestSandboxFixture = require("internal.build.test_sandbox_fixture")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_session_fake")
local test_child = require("internal.build.test_child")

--- What the session is tested on: /proc and the program itself, which it
--- starts again.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" } },
}

local type raw_process = require("cosmic.internal.process")
local process = require("cosmic.internal.process")

local function create(path: string): integer
  local fd, trouble = sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420)
  assert(fd ~= nil, trouble)
  return fd
end

--- Runs the child `name` of this module, with `args` after it, in this program, in `tmp`: what it
--- printed. The child starts a session of its own ([`sys.setsid`]) first, so a failure changes
--- nothing of the runner's.
local function in_own_session(tmp: string, name: string, args: {string}): string
  local report = create(tmp .. "/session")
  local started = Test.cosmic(test_child.words(tmp, "core.syscalls_session_test", name, args))
  local pid = assert(process.spawn({ path = assert(started.argv[1]), argv = started.argv, environment = started.options.env, cwd = tmp, stdout = report,
    stderr = report, fds = TestSandboxFixture.spawn_fds(started) }))
  local status = assert(process.waitpid(pid, false))
  local said = assert(sys.pread(report, 65536, 0))
  local _, _ = sys.close(report)
  assert(status.code == 0, said)
  return said
end

--- Reads `path` whole, or "" where it cannot be.
local function read(path: string): string
  local fd = sys.open(path, sys.O_RDONLY)
  if fd == nil then return "" end
  local text = sys.read(fd, 4096) or ""
  local _, _ = sys.close(fd)
  return text
end

--- The child that reports what a session of its own is: its process group is its own pid's, and a
--- second `setsid` is refused (the process leads its session now).
test_child.register("session", function(_args: {string}): integer
  local first, why = sys.setsid()
  local again, _, errno = sys.setsid()
  print(string.format("first %s group-is-pid %s again %s errno %s", tostring(first ~= nil), tostring(sys.getpgid(0) == sys.getpid()),
    tostring(again ~= nil), tostring(errno == sys.EPERM)))
  if first == nil then print(tostring(why)) end
  return 0
end)

--- The child that starts a confined child with the paths it reads, its one word, colon-joined,
--- the program first: the child's autogroup is its own session's, not its parent's.
test_child.register("autogroup", function(args: {string}): integer
  assert(sys.setsid())
  local reads: mut {string} = {}
  for path in (args[1] or ""):gmatch("[^:]+") do
    reads[#reads + 1] = path
  end
  local program = assert(reads[1])
  local before = read("/proc/self/autogroup")
  local sandbox: raw_process.Sandbox = { unveil = { reads = reads }, offline = true }
  local pid, trouble = process.spawn({ path = program, argv = { program, "autogroup" }, cwd = "/",
    sandbox = sandbox })
  if pid == nil then
    print("refused " .. tostring(trouble))
    return 0
  end
  local _, _ = process.waitpid(pid, false)
  if before == read("/proc/self/autogroup") then print("kept") else print("changed: " .. before) end
  return 0
end)

--- A confined child's autogroup is its own session's, not its parent's:
--- the nice it sets through its init's /proc/1/autogroup, and then
--- through /proc/self/autogroup, leaves its parent's session's as it
--- was. The init's is written first, and its own a fifth of a second
--- later: without CAP_SYS_ADMIN the kernel lets autogroups be reniced
--- once a tenth of a second, the whole system over (EAGAIN). /proc/1 is
--- open to the child only where it runs as root (its init is
--- undumpable, so owned by the namespace's root), so that half is
--- checked only in a run as root -- not CI's, which runs unprivileged,
--- nor ci/run-local's, as nobody. Run in a session of this test's own,
--- so a failure changes nothing of the runner's. The child is a
--- fake program built from internal/build/syscalls_session_fake.tl, given only itself, /proc and
--- /dev/null. Where the kernel has no autogroup there is nothing to check.
local function test_a_confined_child_s_autogroup_is_not_its_parent_s(tmp: string)
  if sys.stat("/proc/self/autogroup") == nil then Test.skip("this kernel has no autogroup") end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_session_fake"))
  local reads: mut {string} = { probe }
  for _, path in ipairs({ "/proc", "/dev/null" }) do
    if sys.stat(path) ~= nil then reads[#reads + 1] = path end
  end
  local said = in_own_session(tmp, "autogroup", { table.concat(reads, ":") })
  if said:find("^refused ") ~= nil then
    Test.skip("the child could not start: " .. said)
  end
  -- It set its own, where its /proc is its own and so writable, and, as
  -- root, its init's.
  assert(said:find("kept\n$") ~= nil, said)
  local own = confine.own_proc_given()
  assert(not own or said:find(" nice 19\n", 1, true) ~= nil, said)
  assert(not own or sys.getuid() ~= 0 or said:find("init-set\n", 1, true) ~= nil, said)
end

--- `setsid` makes a session whose leader is its own process group's: on every host, as this test
--- needs no host program.
local function test_setsid_starts_a_session_the_process_leads(tmp: string)
  local said = in_own_session(tmp, "session", {})
  assert(said:find("first true group-is-pid true again false errno true\n", 1, true) ~= nil, said)
end
