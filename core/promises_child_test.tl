--- `spawn`'s `promises` (core/process.h) on a live child: the kernel's own
--- verdict on the filter core/promises.c builds, which core/promises_test.tl
--- can only judge against an interpreter of its own. The child is a fake
--- built from internal/build/promises_child_fake.tl: this program's own static
--- core, which starts under the basics and runs the case its args name,
--- so a call the filter refuses shows as a case that fails, with the
--- filter's errno.
--- Where the platform has no seccomp filter they are not applicable and
--- where this host gives none they are skipped (`requires`); a container that
--- already filters more than this allows skips each itself (Test.skip).
--- The refusals of what no start could keep, which need no filter, are
--- core/promises_refused_test.tl's.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
local type raw_process = require("internal.cosmic.process")
-- Required, so the module whose loader is handed the raw table is of this
-- test's import closure, and the store has it to hand it from.
local type _ = require("cosmic.child")

--- /proc: the child reads its own status for its filter.
Test.policy{
  profiles = { "proc" },
  requires = { "seccomp", "proc" },
}

local process = require("internal.cosmic.process")
-- Required, so the fake's main is of this test's closure.
local _ = require("internal.build.promises_child_fake")

--- `program` and the case `args` it runs, as its argv.
local function argv_of(program: string, args: {string}): {string}
  local argv: mut {string} = { program }
  for _, word in ipairs(args) do argv[#argv + 1] = word end
  return argv
end

--- What a case left on stdout and stderr, and how its program ended.
local record Outcome
  code: integer
  signal: integer
  said: string
end

--- Runs the case `args` in a fake held to `promises`, in a directory of
--- `tmp`'s: its output and how it ended. Skips the test where the kernel
--- gives no seccomp filter, which only the start can tell.
local function under(tmp: string, promises: {string}, args: {string}, probe?: string): Outcome
  local program = probe or assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local path = tmp .. "/said"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid, trouble = process.spawn({ path = program, argv = argv_of(program, args), stdout = output,
    stderr = output, sandbox = { promises = promises } })
  if pid == nil then
    local _, _ = sys.close(output)
    Test.skip("the kernel gives no seccomp filter: " .. tostring(trouble))
  end
  local status = assert(process.waitpid(assert(pid), false))
  local _, _ = sys.close(output)
  local got, _ = Fs.read(path)
  return { code = status.code, signal = status.signal, said = (got) or "" }
end

local PROMISE_SETS: {{string}} = {
  {}, { "fork" }, { "jit" }, { "fattr" }, { "fork", "jit", "fattr" },
}

--- A child with no `jit` runs held to PR_SET_MDWE, which spawn sets on the
--- address space its exec gives it (core/exec_mdwe.c), and one with `jit`
--- is not -- unless this worker is held already, which every process it
--- starts then is. This worker itself is never held by the start of a child.
local function test_a_child_with_no_jit_is_held_to_mdwe(tmp: string)
  local own, why = process.mdwe()
  if own == nil then Test.skip("the kernel has no PR_SET_MDWE: " .. why) end
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  for _, promises in ipairs(PROMISE_SETS) do
    local jit = false
    for _, promise in ipairs(promises) do jit = jit or promise == "jit" end
    local ran = under(tmp, promises, { "mdwe" }, probe)
    local held = if jit and own == 0 then "mdwe 0\n" else "mdwe 1\n" end
    assert(ran.code == 0 and ran.said == held, table.concat(promises, " ") .. ": " .. ran.said)
  end
  assert(process.mdwe() == own, "starting a child changed this worker's own setting")
end

--- A program the child cannot execute fails the start as one with no
--- `jit` fails it without the program core/exec_mdwe.c runs first: the
--- start's own failure, with the exec's errno.
local function test_an_exec_that_fails_after_the_mdwe_program_fails_the_start(tmp: string)
  local plain = tmp .. "/plain"
  assert(Fs.write(plain, "not a program\n"))
  assert(sys.chmod(plain, 420))
  local sets: {{string}} = { {}, { "jit" } }
  for _, promises in ipairs(sets) do
    local pid, trouble, errno = process.spawn({ path = plain, argv = { plain }, sandbox = { promises = promises } })
    assert(pid == nil and errno == sys.EACCES, table.concat(promises, " ") .. ": " .. tostring(trouble))
  end
end

local function test_the_static_core_runs_under_the_basics(tmp: string)
  for _, promises in ipairs(PROMISE_SETS) do
    local outcome = under(tmp, promises, { "basics", tmp })
    assert(outcome.code == 0, "a core under the basics ends with " .. tostring(outcome.code) .. ": " .. outcome.said)
    assert(outcome.said:find("hello\nworld\nagain\n", 1, true) == 1, outcome.said)
    assert(outcome.said:find("Seccomp:\t2\nNoNewPrivs:\t1\n", 1, true) ~= nil, outcome.said)
    assert(assert(Fs.status(tmp .. "/fifo")).exists, "mknod of a fifo is a basic")
    assert(Fs.remove(tmp .. "/f"))
    assert(Fs.remove(tmp .. "/fifo"))
    assert(Fs.remove_tree(tmp .. "/d"))
  end
end

local function test_a_signal_to_itself_ends_it_and_to_another_is_refused(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local own = under(tmp, {}, { "signal", "TERM" }, probe)
  assert(own.signal == sys.SIGTERM, "its own pid is a signal it may send: " .. own.said)
  -- Another process, one of this test's own: the filter refuses it with EPERM, and it lives.
  local sleeper = assert(process.spawn({ path = probe, argv = { probe, "sleep-forever" } }))
  local other = under(tmp, {}, { "signal", "KILL", tostring(sleeper) }, probe)
  local there, _ = sys.kill(sleeper, 0)
  assert(there, "the other process is still there")
  assert(sys.kill(sleeper, sys.SIGKILL))
  assert(assert(process.waitpid(sleeper, false)).signal == sys.SIGKILL)
  assert(other.code == 1 and other.said:find("not permitted", 1, true) ~= nil,
    "refused with EPERM: " .. tostring(other.code) .. " " .. other.said)
end

local function test_a_child_forks_only_with_fork(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local without = under(tmp, {}, { "run", probe, "print", "inner" }, probe)
  assert(without.code == 127 and without.said == "", "a clone is refused: " .. tostring(without.code) .. " " .. without.said)
  for _, promises in ipairs({ { "fork" }, { "fork", "jit" }, { "fork", "jit", "fattr" } }) do
    local with = under(tmp, promises, { "run", probe, "print", "inner" }, probe)
    assert(with.code == 0 and with.said == "inner\n", "forks: " .. tostring(with.code) .. " " .. with.said)
  end
  -- What it starts is held as it is: a grandchild has the filter too.
  local grandchild = under(tmp, { "fork" }, { "run", probe, "status-field", "Seccomp" }, probe)
  assert(grandchild.code == 0 and grandchild.said == "Seccomp:\t2\n", grandchild.said)
end

local function test_the_mode_of_a_file_changes_only_with_fattr(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local file = tmp .. "/target"
  assert(Fs.write(file, "x", 420))
  local without = under(tmp, { "fork", "jit" }, { "chmod", file, "600" }, probe)
  assert(without.code == 1 and without.said:find("not permitted", 1, true) ~= nil,
    "chmod is refused: " .. tostring(without.code) .. " " .. without.said)
  assert(assert(sys.stat(file)).mode & 0xfff == 420)
  local with = under(tmp, { "fattr" }, { "chmod", file, "600" }, probe)
  assert(with.code == 0, with.said)
  assert(assert(sys.stat(file)).mode & 0xfff == 384)
  -- Never a bit that gives its owner's authority to a program: setuid, setgid.
  for _, bits in ipairs({ "4755", "2755" }) do
    local special = under(tmp, { "fattr" }, { "chmod", file, bits }, probe)
    assert(special.code == 1 and special.said:find("not permitted", 1, true) ~= nil,
      bits .. " is refused: " .. tostring(special.code) .. " " .. special.said)
    assert(assert(sys.stat(file)).mode & 0xfff == 384)
  end
  -- The sticky bit gives none: a directory's keeps others from replacing a file in it (internal/build/launcher.tl).
  local dir = tmp .. "/sticky"
  assert(Fs.mkdirs(dir))
  local sticky = under(tmp, { "fattr" }, { "chmod", dir, "1700" }, probe)
  assert(sticky.code == 0, sticky.said)
  assert(assert(sys.stat(dir)).mode & 0xfff == 0x3c0)
end

local function test_no_socket_is_made_but_a_socketpair(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  for _, promises in ipairs(PROMISE_SETS) do
    local inet = under(tmp, promises, { "connect-tcp", "127.0.0.1", "9" }, probe)
    assert(inet.said:find("not permitted", 1, true) ~= nil, "an inet socket is refused: " .. inet.said)
    local unix = under(tmp, promises, { "connect", tmp .. "/none.sock" }, probe)
    assert(unix.said:find("not permitted", 1, true) ~= nil, "a unix socket is refused too: " .. unix.said)
  end
  -- A child given no filter of its own reaches the network stack and fails
  -- on its own, unless this worker is itself held by a filter (as one
  -- under the policy path is), which every process it starts has too.
  local plain = assert(sys.open(tmp .. "/plain", sys.O_CREAT | sys.O_RDWR, 420))
  local pid = assert(process.spawn({ path = probe, argv = { probe, "connect-tcp", "127.0.0.1", "9" }, stdout = plain,
    stderr = plain }))
  assert(assert(process.waitpid(pid, false)).code == 0)
  local _, _ = sys.close(plain)
  local said = assert(Fs.read(tmp .. "/plain"))
  local own = assert(Fs.read("/proc/self/status")):match("\nSeccomp:%s*(%d+)") == "2"
  assert((said:find("not permitted", 1, true) ~= nil) == own,
    (if own then "the worker's own filter holds what it starts: " else "unfiltered: " end) .. said)
end

--- Whether this process has CAP_SYS_RESOURCE in its permitted set, which
--- a child it starts without a user namespace of its own has too.
local function holds_resource_capability(): boolean
  local status = assert(Fs.read("/proc/self/status"))
  local permitted = assert(status:match("CapPrm:%s*(%x+)"), status)
  return (assert(math.tointeger(tonumber(permitted, 16))) >> 24) & 1 == 1
end

local function test_a_child_that_cannot_raise_a_hard_limit_sets_its_own_limits(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local lowers = under(tmp, {}, { "setrlimit", "nofile", "64" }, probe)
  local raises = under(tmp, {}, { "set-twice", "nofile", "64", "128" }, probe)
  if holds_resource_capability() then
    -- A child that can raise a hard limit keeps the filter's refusal.
    assert(lowers.code == 1 and lowers.said:find("not permitted", 1, true) ~= nil, lowers.said)
    assert(raises.code == 1 and raises.said:find("not permitted", 1, true) ~= nil, raises.said)
    return
  end
  assert(lowers.code == 0 and lowers.said == "set\n", "it lowers its limits: " .. lowers.said)
  -- The first is let through, and the kernel refuses the raised hard limit.
  assert(raises.code == 1 and raises.said:find("set\n", 1, true) == 1 and
      raises.said:find("not permitted", 1, true) ~= nil, "it raises none: " .. raises.said)
  -- Never another's, which the filter holds to the process itself.
  local other = under(tmp, {}, { "rlimit", "nofile" }, probe)
  assert(other.code == 0, other.said)
end

--- How many seccomp filters `probe` reports when started with `sandbox`:
--- nil when the start is refused.
local function filters(tmp: string, probe: string, sandbox?: raw_process.Sandbox): integer?
  local path = tmp .. "/filters"
  local output = assert(sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420))
  local pid = process.spawn({ path = probe, argv = { probe, "status-field", "Seccomp_filters" },
    stdout = output, stderr = output, sandbox = sandbox })
  if pid == nil then
    local _, _ = sys.close(output)
    return nil
  end
  assert(assert(process.waitpid(pid, false)).code == 0)
  local _, _ = sys.close(output)
  local said = assert(Fs.read(path))
  return math.tointeger(said:match("Seccomp_filters:\t(%d+)")) or error(said)
end

--- The filter stacks on those the process already runs under: a child has
--- one more than this worker inherits, which a container's runtime may
--- have installed.
local function test_the_filter_stacks_on_an_inherited_one(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  under(tmp, {}, { "status-field", "Seccomp" }, probe) -- skips where the kernel gives no filter
  local inherited = assert(filters(tmp, probe, nil))
  local held = assert(filters(tmp, probe, { promises = {} }))
  assert(held == inherited + 1, "filters: " .. tostring(inherited) .. " inherited, " .. tostring(held) .. " held")
end

--- No grants, no Landlock domain, so no scope: the filter keeps its signal
--- calls to the starting pid, on every ABI.
local function test_promises_without_grants_keep_the_filter_to_the_starting_pid(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.promises_child_fake"))
  local outcome = under(tmp, { "fork" }, { "run", probe, "signal", "TERM" }, probe)
  assert(outcome.code == 1 and outcome.said:find("not permitted", 1, true) ~= nil,
    "its own pid only: " .. tostring(outcome.code) .. " " .. outcome.said)
end
