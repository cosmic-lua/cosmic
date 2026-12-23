--- A sandbox started by a program with the `nest` promise has the first
--- one's root beneath its own (core/sandbox_root.c's `enter_root`), where
--- the kernel still counts what is mounted. So a sysfs that the first one
--- shows whole has a part covered, or a program of the second could mount
--- a sysfs of its own. A sandboxed test worker shows no /sys, so this runs
--- not sandboxed (`COSMIC_TEST_SANDBOX=0 cosmic test`), and as root, as
--- .github/scripts/root-tests.sh, CI's one such run, does.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local searchable = require("internal.build.searchable")
local test_child = require("internal.build.test_child")
local testing = require("internal.cosmic.testing")
local ChildPolicy = require("internal.build.child_policy_fixture")

--- The temporary directory, which a start's root is built in; this program,
--- which the child runs; and `nests`, for the sandboxes it makes.
Test.policy{
  env = { "TMPDIR" },
  profiles = { "cosmic" },
  grants = { { calls = "nest" } },
  requires = { "nest", "root" },
}

--- Makes user and mount namespaces (CLONE_NEWUSER 0x10000000,
--- CLONE_NEWNS 0x20000), and those `more` names, with this process's user
--- mapped to root there.
local function unshared(more: integer)
  local uid, gid = sys.getuid(), sys.getgid()
  assert(testing.unshare(0x10000000 | 0x20000 | more))
  local steps: {{string}} = { { "setgroups", "deny" }, { "uid_map", "0 " .. tostring(uid) .. " 1\n" },
    { "gid_map", "0 " .. tostring(gid) .. " 1\n" } }
  for _, step in ipairs(steps) do
    local name, text = assert(step[1]), assert(step[2])
    local fd = assert(sys.open("/proc/self/" .. name, sys.O_WRONLY))
    assert(sys.write(fd, text) == #text, name)
    assert(sys.close(fd))
  end
end

--- The policy of a program that may start sandboxes and mount: `work`, and
--- the host's /sys whole where `shows` it.
local function mounting(work: string, shows: boolean): Sandbox.Policy
  local grants: mut {Sandbox.Grant} = { { path = work, letters = "r" }, { calls = "fork" }, { calls = "nest" } }
  if shows then grants[#grants + 1] = { path = "/sys", letters = "r" } end
  return { isolate = { "file" }, setup = { tmp = true }, grants = grants }
end

--- Starts a sandbox of its own that is not given /sys, on the words given,
--- where there are any, and there or here mounts a sysfs. A sysfs is of a
--- network namespace, so it makes one (CLONE_NEWNET 0x40000000); the mount is
--- read-only, nosuid, nodev and noexec (1, 2, 4, 8) as the host's may be.
test_child.register("mount a sysfs", function(words: {string}): integer
  if #words > 0 then
    local work = assert(sys.realpath("."))
    local started = Test.cosmic(words,
      { timeout_ns = Child.FOREVER, policy = mounting(work, false), cwd = work, stdout = "capture", stderr = "stdout" })
    local result, why = Child.run(started.argv, started.options)
    if result == nil then
      print("inner start: " .. tostring(why))
      return 1
    end
    print("inner " .. tostring(result.code) .. " " .. (result.stdout or ""))
    return 0
  end
  unshared(0x40000000)
  local got, why, errno = testing.mount("sysfs", "/tmp", "sysfs", 1 | 2 | 4 | 8)
  print("sysfs=" .. (if got then "ok" else tostring(errno) .. " " .. tostring(why) end))
  return 0
end)

--- The kernel mounts a sysfs in a user namespace only where one is mounted
--- already with nothing over it, and a sandbox started in one that shows
--- /sys has that one's root beneath its own (core/sandbox_root.c's
--- `enter_root`): so a sysfs there has a part covered, and a program not
--- given /sys cannot mount one.
local function test_a_sandbox_started_in_one_that_shows_sys_mounts_no_sysfs(tmp: string)
  local work = assert(sys.realpath(searchable.open(tmp)))
  local words = test_child.words(work, "cosmic.child_policy_nest_sysfs_test", "mount a sysfs")
  local function ran(more: {string}): string
    local all = { table.unpack(words) }
    table.move(more, 1, #more, #all + 1, all)
    local started = Test.cosmic(all,
      { timeout_ns = Child.FOREVER, policy = mounting(work, true), cwd = work, stdout = "capture", stderr = "stdout" })
    local result, why = Child.run(started.argv, started.options)
    if result == nil then
      assert(ChildPolicy.unsandboxable(tostring(why)), "the start was refused: " .. tostring(why))
      Test.skip(tostring(why), ChildPolicy.need(tostring(why)))
      return ""
    end
    assert(result.code == 0, tostring(result.code) .. ": " .. (result.stdout or ""))
    return result.stdout or ""
  end
  assert(Fs.status("/sys/kernel")!.exists, "this host shows no /sys")
  local here = ran({})
  if here ~= "sysfs=ok\n" then
    assert(here:find("sysfs=" .. tostring(sys.EPERM) .. " ", 1, true) == 1, here)
    -- `nest`, as the leg that promises it is the one that must not lose this test.
    Test.skip("a program shown this host's /sys may not mount a sysfs either; a container's often has parts covered",
      "nest")
  end
  local inner = ran(words)
  assert(inner:find("inner 0 sysfs=" .. tostring(sys.EPERM) .. " ", 1, true) == 1, inner)
end
