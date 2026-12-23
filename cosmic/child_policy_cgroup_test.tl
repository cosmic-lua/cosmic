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
  local comm, _ = Fs.read("/proc/" .. tostring(pid) .. "/comm")
  assert(comm ~= "sleep\n", "the process that left the group lives")
end

local function test_the_cgroup_holds_both_limits_from_the_first_instruction()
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

--- A grant of a path that is not there is found by the spawn itself, once the cgroup is made.
local function test_a_start_that_fails_leaves_no_cgroup()
  local limited = policy({ cpu_percent = 50 })
  local ran, why = Child.run({ "/bin/sh", "-c", "true" }, { cwd = "/", timeout_ns = Clock.seconds(5),
    policy = { ...limited, grants = { { path = "/nowhere", letters = "r" }, table.unpack(assert(limited.grants)) } } })
  assert(ran == nil and why.message:find("/nowhere", 1, true) ~= nil and #cgroups() == 0, tostring(why))
end
