--- A start in a root of its own, its child given a user of its own or not,
--- that then cannot make this process dumpable, or not, as it was: the
--- checked core's fault point "restore_dumpable" stands for that, so this
--- module requires `checked`, and `nest`, as an unveiled child gets a root
--- of its own.

local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local root_fixture = require("internal.build.root_fixture")
local testing = require("internal.cosmic.testing")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.syscalls_tool_fake")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { calls = "nest" } },
  requires = { "checked", "nest" },
}

local process = require("internal.cosmic.process")

--- The pids of this thread's children; nil where /proc does not list them.
local function children(): string?
  local fd = sys.open("/proc/thread-self/children", sys.O_RDONLY)
  if fd == nil then return nil end
  local listed = sys.read(fd, 65536)
  assert(sys.close(fd))
  return listed or ""
end

--- How many directories of a start's root are in TMPDIR.
local function roots(): integer
  local count = 0
  for name in pairs((assert(sys.readdir(assert(Env.get("TMPDIR")))))) do
    if name:find("^cosmic%-root%-") ~= nil then count = count + 1 end
  end
  return count
end

--- The start of a program that would run 30 s, given `user` where one is
--- named, fails where this process cannot be restored, its init and program
--- ended and reaped. Where `starts`, the same start with no fault runs it.
local function leaves_no_child(tmp: string, starts: boolean, user?: integer)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  assert(sys.chmod(probe, 0x1ed))
  if starts then
    local running, refused = process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/",
      sandbox = { unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } }, user = user, group = user } })
    if running == nil then
      Test.skip("the kernel refused the unveiled start: " .. tostring(refused))
    else
      assert(sys.kill(running, sys.SIGKILL))
      assert(process.waitpid(running, false))
    end
  end
  local children_before, roots_before = children(), roots()
  if children_before == nil then Test.skip("/proc lists no children") end
  testing.fail_at("restore_dumpable")
  local pid, why, errno = process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/",
    sandbox = { unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } }, user = user, group = user } })
  assert(not testing.fail_at(), "the start never restored this process: " .. tostring(why))
  assert(pid == nil and errno == sys.EPERM and
    why:find("dumpable flag could not be put back: ", 1, true) ~= nil, tostring(pid) .. " " .. tostring(why))
  assert(#process.sandbox_inits() == 0, "an init was recorded for a start that failed")
  assert(children() == children_before, "a child was left: " .. tostring(children()))
  assert(roots() == roots_before, "the start left its root's directory")
end

local function test_a_start_that_cannot_restore_this_process_leaves_no_child(tmp: string)
  leaves_no_child(tmp, true, nil)
end

--- A caller that may not map the child's user starts no program, and fails
--- the same: only root of a namespace that maps it (this module run as root,
--- unsandboxed) has one to end here.
local function test_a_start_with_a_user_that_cannot_restore_this_process_leaves_no_child(tmp: string)
  leaves_no_child(tmp, false, if sys.getuid() == 65533 then 65531 else 65533 end)
end

--- A sandbox the failed start could not wait for, as one stuck in the
--- kernel, is recorded, and a later wait reaps its program and its init.
local function test_a_failed_start_that_outlasts_its_wait_is_reaped_later(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.syscalls_tool_fake"))
  local able, refused = process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/",
    sandbox = { unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } } } })
  if able == nil then
    Test.skip("the kernel refused the unveiled start: " .. tostring(refused))
  else
    assert(sys.kill(able, sys.SIGKILL))
    assert(process.waitpid(able, false))
  end
  local before = children()
  local waited = assert(process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/" }))
  testing.fail_at("abandon_start")
  local pid, why = process.spawn({ path = probe, argv = { probe, "sleep", "30000" }, cwd = "/",
    sandbox = { unveil = root_fixture.of { reads = { probe, "/proc", "/dev/null" } } } })
  assert(not testing.fail_at(), "the start never restored this process: " .. tostring(why))
  assert(pid == nil, "the start did not fail")
  local recorded = #process.sandbox_inits()
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  while #process.sandbox_inits() > 0 and Clock.monotonic_ns() < deadline do
    assert(process.waitpid(waited, true))
    assert(Clock.sleep(Clock.ms(5)))
  end
  local left = #process.sandbox_inits()
  assert(sys.kill(waited, sys.SIGKILL))
  assert(process.waitpid(waited, false))
  assert(recorded == 1, "the failed start's init was not recorded")
  assert(left == 0, "the init was never reaped")
  assert(children() == before, "a child was left: " .. tostring(children()))
end
