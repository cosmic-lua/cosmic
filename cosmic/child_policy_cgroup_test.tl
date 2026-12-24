--- `limits.memory_bytes` and `limits.cpu_percent` ([`cosmic.child`]) hold all the processes of a sandbox together,
--- by a cgroup of its own that its settle ends and removes. The kernel's own verdict on live children.
---
--- They need a process in the cgroup /sys/fs/cgroup/cosmic-tests with nothing but cgroups beside it, which
--- .github/scripts/root-tests.sh makes in the container CI runs it in, and a worker that is root to make more.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{
  env = { "TMPDIR" },
  profiles = { "system" },
  grants = { { path = "/sys/fs/cgroup/cosmic-tests/cgroup.procs", letters = "r" } },
  requires = { "root", "nest", "path:/sys/fs/cgroup/cosmic-tests/cgroup.procs" },
}

--- 50 MB kept in memory by `tail`, whose reader waits for `seconds`.
local function held(seconds: integer): string
  return "head -c 50000000 /dev/zero | tail -c 50000000 | (sleep " .. tostring(seconds) .. "; cat >/dev/null)"
end

--- A policy of the host's programs under `limits`, isolated as `isolate` says.
local function policy(limits: Sandbox.Limits, ...: Sandbox.Isolate): Sandbox.Policy
  return { isolate = { ... }, limits = limits,
    grants = { { profile = "system" }, { profile = "programs" }, { calls = "fork" }, { path = "/", letters = "r" } } }
end

--- The cgroups of this process's children there are.
local function cgroups(): {string}
  local found: mut {string} = {}
  for _, name in ipairs(assert(Fs.list("/sys/fs/cgroup"))) do
    if name:find("^cosmic%-" .. tostring(sys.getpid()) .. "%-") ~= nil then
      found[#found + 1] = name
    end
  end
  return found
end

local function run(script: string, held_to: Sandbox.Policy): Child.Result
  return (assert(Child.run({ "/bin/sh", "-c", script }, { policy = held_to, cwd = "/", stdout = "capture",
    stderr = "stdout", timeout_ns = Clock.seconds(30) })))
end

local function test_two_processes_past_memory_bytes_together_end_the_sandbox()
  for _, under in ipairs({ policy({ memory_bytes = 80000000 }), policy({ memory_bytes = 80000000 }, "proc") }) do
    local one = run(held(0), under)
    assert(one.ok, tostring(one.signal) .. tostring(one.stdout))
    local two = run(held(20) .. " & " .. held(20) .. " & wait; echo lived", under)
    assert(two.signal == sys.SIGKILL and not two.timed_out and two.stdout == "", tostring(two.stdout))
    assert(two.remains == nil and #cgroups() == 0, tostring(two.remains))
  end
end

local function test_a_settle_ends_a_process_that_left_the_group()
  local ran = run("setsid sleep 60 >/dev/null 2>&1 & echo $!", policy({ memory_bytes = 80000000 }))
  assert(ran.ok and ran.remains == nil and #cgroups() == 0, tostring(ran.stdout) .. tostring(ran.remains))
  local pid = assert(math.tointeger(tonumber((assert(ran.stdout):gsub("%s+", "")))))
  -- One that has ended keeps its entry until its parent, which may be the system's init, reaps it, and is on its
  -- way out for a moment after it left the cgroup.
  local function lives(): boolean
    local status, _ = Fs.read("/proc/" .. tostring(pid) .. "/status")
    return status ~= nil and status:find("^Name:%s+sleep\n") ~= nil and status:find("\nState:%s+[ZX]") == nil
  end
  for _ = 1, 100 do
    if not lives() then return end
    Clock.sleep(Clock.ms(10))!
  end
  error("the process that left the group lives")
end

local function test_the_cgroup_holds_both_limits_once_the_start_returns()
  local h <close> = assert(Child.start({ "/bin/sh", "-c", "cat /proc/self/cgroup; sleep 20" },
    { policy = policy({ memory_bytes = 81920000, cpu_percent = 150 }), cwd = "/", stdout = "stream",
      timeout_ns = Clock.seconds(20) }))
  local name = assert(cgroups()[1])
  local said, why = assert(h.stdout_stream):read()
  assert(said is string and said:find("0::/" .. name .. "\n", 1, true) ~= nil, tostring(why))
  local function setting(file: string): string
    return (assert(Fs.read("/sys/fs/cgroup/" .. name .. "/" .. file)))
  end
  assert(setting("memory.max") == "81920000\n" and setting("memory.oom.group") == "1\n")
  assert(setting("cpu.max") == "150000 100000\n", setting("cpu.max"))
  assert(h:close())
  assert(#cgroups() == 0)
end

--- The child shares this process's memory until it executes its program, and the kernel ends all that share a victim's.
local function test_a_limit_too_small_to_start_in_ends_the_child_alone()
  local own_root: {Sandbox.Grant} = { { profile = "system" }, { profile = "programs" }, { calls = "fork" } }
  for _, bytes in ipairs({ 1, 500000 }) do
    local limits: Sandbox.Limits = { memory_bytes = bytes }
    for _, under in ipairs({ policy(limits), policy(limits, "proc"), { ...policy(limits), isolate = { "file" }, grants = own_root } }) do
      local ran = run(held(20), under)
      assert(ran.signal == sys.SIGKILL and not ran.timed_out, tostring(ran.signal))
      assert(ran.remains == nil and #cgroups() == 0, tostring(ran.remains))
    end
  end
end

--- The CPU limit would hold up the processes' own ending: at 1% of a processor, that of these takes seconds.
local function test_a_low_cpu_limit_does_not_hold_up_a_settle()
  local h <close> = assert(Child.start(
    { "/bin/sh", "-c", "i=0; while [ $i -lt 40 ]; do setsid sleep 60 & i=$((i+1)); done; wait" },
    { policy = policy({ cpu_percent = 800 }), cwd = "/", timeout_ns = Clock.seconds(30), grace_ns = 0 }))
  local dir = "/sys/fs/cgroup/" .. assert(cgroups()[1])
  local function living(): integer
    local _, lines = assert(Fs.read(dir .. "/cgroup.procs")):gsub("\n", "")
    return lines
  end
  while living() < 41 do Clock.sleep(Clock.ms(10))! end
  local fd = assert(sys.open(dir .. "/cpu.max", sys.O_WRONLY))
  assert(sys.write(fd, "1000 100000"))
  assert(sys.close(fd))
  assert(h:close())
  local ended = assert(h:wait())
  assert(ended.remains == nil and #cgroups() == 0, tostring(ended.remains))
end

--- The same cgroups bound at another place take the same writes.
local function test_a_grant_over_another_mount_of_the_cgroups_is_refused(tmp: string)
  local copy = tmp .. "/a copy"
  assert(Fs.mkdirs(copy))
  assert(assert(Child.run({ "/bin/mount", "--bind", "/sys/fs/cgroup", copy }, { timeout_ns = Clock.seconds(10) })).ok)
  local ran, why = Child.run({ "/bin/sh", "-c", "true" }, { cwd = "/", timeout_ns = Clock.seconds(10),
    policy = { isolate = { "file" }, limits = { cpu_percent = 50 },
      grants = { { path = tmp, letters = "rw" }, { profile = "system" }, { profile = "programs" } } } })
  assert(assert(Child.run({ "/bin/umount", copy }, { timeout_ns = Clock.seconds(10) })).ok)
  assert(ran == nil and why.message:find("reaches the cgroups at /.*/a copy,") ~= nil, tostring(why))
end

--- A grant of a path that is not there is found by the spawn itself, once the cgroup is made.
local function test_a_start_that_fails_leaves_no_cgroup()
  local limited = policy({ cpu_percent = 50 })
  local ran, why = Child.run({ "/bin/sh", "-c", "true" }, { cwd = "/", timeout_ns = Clock.seconds(5),
    policy = { ...limited, grants = { { path = "/nowhere", letters = "r" }, table.unpack(assert(limited.grants)) } } })
  assert(ran == nil and why.message:find("/nowhere", 1, true) ~= nil and #cgroups() == 0, tostring(why))
end
