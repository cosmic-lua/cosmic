--- Checks whether this host can run a test worker sandboxed (`available`). `cosmic test` asks once per run, before
--- starting a worker ([`internal.build.test`]'s `sandbox_here`).
---
--- `available` distinguishes two kinds of failure. A host limit (no sandbox on this platform, a root that cannot map
--- a user, a kernel that refuses a user namespace or lacks Landlock) lets the run continue unsandboxed. Any other
--- failure (a policy that cannot be made, a start that fails otherwise, an exit, a timeout) is a defect in the probe
--- or the harness and fails the run, never falling back to unsandboxed.
---
--- This module is not part of the test harness (internal/build/harness_epoch.tl). It decides whether a run is
--- sandboxed, not what a sandboxed worker is given ([`internal.build.test_sandbox`]'s `plan`) or how a worker is
--- judged. A wrong result fails loudly and never passes:
---
--- - If the probe wrongly reports yes, every worker is started under its policy ([`internal.build.test_policy`]) and
---   holds itself with [`internal.build.test_hold`]. If the host can do neither, the start or the worker fails, and
---   each test fails with it, naming why.
--- - If the probe wrongly reports no, the run is unsandboxed. A run that requires the sandbox
---   (`COSMIC_TEST_SANDBOX=1`) fails. Any other run keys its verdicts as unsandboxed, by what each test declares but
---   separate from a sandboxed run's verdicts, so no sandboxed run's key finds them, as on a host that cannot
---   sandbox.
---
--- So its code is left out of the harness's digests. cosmic.child, which starts the probe, is in the digests on its
--- own because it applies every worker's sandbox ([`internal.build.test_key`]'s `harness_alone`).

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local confine = require("internal.build.confine")
local test_hold = require("internal.build.test_hold")
local test_inputs = require("internal.build.test_inputs")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local Clock = require("cosmic.clock")

local record test_sandbox_probe
  --- Result of a sandbox probe: whether the host can sandbox (`ok`), why not (`why`, "" if it can), and whether a
  --- failure is a defect rather than a host limit (`broken`).
  record Answer
    ok: boolean
    why: string
    broken: boolean
  end
end

--- Creates and returns a fresh directory for probing the sandbox (`available`). The caller removes it. Returns nil
--- and an error message on failure.
function test_sandbox_probe.directory(): string?, string
  local made, trouble = Fs.mkdtemp("cosmic-sandbox-probe-")
  if made == nil then return nil, tostring(trouble) end
  local real, why = Fs.absolute(made)
  if real == nil then return nil, tostring(why) end
  return real, ""
end

--- Maximum time a probe's child may run, in nanoseconds.
local probe_timeout_ns <const> = Clock.seconds(30)

--- Returns the minimal policy for a worker that declares nothing ([`test_policy.worker`]) and runs `program` (the
--- core a start names). It is offline with `environment` as its whole environment, `scratch` writable at the worker's
--- scratch path, and only /proc, the devices, and `program` readable (none of the system's own paths).
local function least_policy(program: string, scratch: string,
                            environment: {string:string}): Sandbox.Policy
  local reads: mut {string} = {}
  for _, path in ipairs(confine.worker_unveil(nil, scratch).reads) do
    -- A policy's sandbox has a /proc of its own.
    if path ~= "/proc" then reads[#reads + 1] = path end
  end
  local effective: test_inputs.Effective = {
    files = {}, reads = {}, host = {}, env = {}, network = {}, tool = false, store = false,
  }
  local plan: test_sandbox.Plan = {
    reads = reads, writes = { scratch }, at = { [scratch] = test_sandbox.scratch },
    env = environment, over = 0, trouble = "", runs = { [program] = true },
    store = test_sandbox.held_store, own_scratch = false, why_shared = "",
  }
  local policy = test_policy.worker(plan, effective)
  return { ...policy, setup = { tmp = (policy.setup or {}).tmp, set_env = environment } }
end

--- Substrings in a failure message that identify a sandbox feature a host may lack or refuse, or a permission-refused
--- errno. Each names a step of the start (core/sandbox_root.c's `staged_message`). Any other EINVAL or ENOSPC is
--- treated as a defect, including a filter or root that could not be built: it may be cosmic's own bug, and no
--- message distinguishes it from a host whose root pivot_root(2) refuses to leave (an initramfs).
local host_limits <const>: {string} = {
  "Operation not permitted", "Permission denied", "not implemented", "Landlock is not available", "Landlock ABI",
  "network namespace was refused", "own /proc was refused", "this user namespace maps no ", "an idmapped mount of ",
}

--- Returns true if `trouble` names a host limit rather than a defect.
local function host_limit(trouble: string): boolean
  for _, word in ipairs(host_limits) do
    if trouble:find(word, 1, true) then return true end
  end
  return false
end

--- Classifies a refused start with error `trouble` and returns the failure answer, with `broken` set to true if it is
--- not a host limit. `seccomp` reports whether this host supports seccomp filters and why not
--- ([`confine.seccomp_available`]). It is called only for a bare EINVAL, which a kernel built without filters returns
--- on start.
function test_sandbox_probe.refused(trouble: string,
                                    seccomp: function(): boolean, string): test_sandbox_probe.Answer
  if host_limit(trouble) then
    return { ok = false, why = test_sandbox.refusal(trouble), broken = false }
  end
  if trouble:find("start: Invalid argument", 1, true) ~= nil then
    local filters, why = seccomp()
    if not filters then
      return { ok = false, why = "this host holds no child to a seccomp filter (" .. why .. ")", broken = false }
    end
  end
  return { ok = false, why = trouble, broken = true }
end

--- Runs `argv`, starting this program again with `fds` under `policy`, and waits for it. Returns false and a reason
--- if the process cannot be started, ends without exiting 0, or takes longer than the bound. Also reports whether the
--- failure is a defect (`broken`) rather than a host limit.
local function ran_under(argv: {string}, fds: {integer:integer | string},
                         policy: Sandbox.Policy): test_sandbox_probe.Answer
  local given: mut {integer:integer | string} = {}
  for number, fd in pairs(fds) do
    given[number] = fd
  end
  -- Use [`Child.start`] and `wait` instead of [`Child.run`], which would take the single signal guard a caller running
  -- tests in-process may hold. No process group is needed to end strays: its sandbox gives it its own pid namespace,
  -- which ends when it does.
  local handle, trouble = Child.start(argv, { timeout_ns = Child.FOREVER, policy = policy, fds = given, cwd = "/",
    stdin = "null", stdout = "capture", stderr = "stdout", process_group = false })
  if handle == nil then
    return test_sandbox_probe.refused(tostring(trouble), confine.seccomp_available)
  end
  -- After the timeout, `wait` ends the child and its pid namespace; `close` ensures cleanup if `wait` fails.
  local result, wait_trouble = handle:wait(probe_timeout_ns)
  if result == nil then
    local _, _ = handle:close()
    return { ok = false, why = tostring(wait_trouble), broken = true }
  end
  if result.timed_out then
    return { ok = false, why = "a sandboxed start of this program took 30 s", broken = true }
  end
  if not result.ok then
    local said = (result.stdout or ""):gsub("%s+$", "")
    local signal = result.signal
    return { ok = false, broken = not host_limit(said), why = "a sandboxed start of this program " ..
        (if signal ~= nil then ("was killed by signal " .. tostring(signal)) else
          ("exited " .. tostring(result.code)) end) .. (if said ~= "" then (": " .. said) else "" end) }
  end
  return { ok = true, why = "", broken = false }
end

--- Tests whether this host can run a worker sandboxed. It relaunches this program via `argv` with `env` and `fds` at
--- the probe entry, using `scratch` and the policy of a worker that declares nothing. The child holds itself to
--- running anything except this program, as a worker whose test does not declare `tool` does
--- ([`internal.build.test_hold`]).
---
--- Returns `ok = false` and a reason if sandboxing is unavailable; no worker then runs sandboxed and no verdict is
--- keyed by its declared inputs. `broken` is true if the failure is a defect rather than a host limit, in which case
--- the run fails.
function test_sandbox_probe.available(argv: {string}, env: {string:string}, fds: {integer:integer},
                                      scratch: string): test_sandbox_probe.Answer
  if not confine.sandbox_platform() then
    return { ok = false, why = "this platform has no sandbox to give a worker", broken = false }
  end
  local unmet = test_policy.unmet()
  if unmet ~= "" then return { ok = false, why = unmet, broken = false } end
  -- A command line leads with the executable ([`Proc.Relaunch`]'s `argv`, which the runner passes).
  local program = Array.at(argv, 1)
  local environment: mut {string:string} = {}
  for name, value in pairs(env) do
    environment[name] = value
  end
  -- The probe cannot write a coverage report when a test gathers coverage (core/coverage.c), and does not need to:
  -- this process, started through the same main, has already loaded every module the probe uses.
  environment["COSMIC_COVERAGE_CHILDREN"] = ""
  local policy = least_policy(program, scratch, environment)
  local hold, hold_trouble = test_hold.of(policy)
  if hold == nil then return { ok = false, why = hold_trouble, broken = true } end
  local text, text_trouble = test_hold.encode(hold)
  if text == nil then return { ok = false, why = text_trouble, broken = true } end
  local command: mut {string} = {}
  for i, word in ipairs(argv) do
    command[i] = word
  end
  -- Mirrors how a worker without `tool` holds itself ([`internal.build.test_hold`]): if that fails, no worker runs
  -- sandboxed because no key would cover what such a test runs. The program's own entry handles it
  -- (cmd/cosmic/main.tl) rather than a `-e` chunk, which a first run would wait to have checked.
  for _, word in ipairs({ "test", "--sandbox-probe", text }) do
    command[#command + 1] = word
  end
  return ran_under(command, fds, policy)
end

--- Policy path for a worker's private scratch directory without an `x` grant (`noexec`).
local noexec_place <const> = "/noexec"

--- Tests whether a worker with a writable grant without `x` at /noexec can write a file there and is prevented from
--- running it, as a module that declares `noexec` requires of its private scratch. Relaunches this program as
--- `available` does, under the policy of a worker that declares nothing plus that grant. Returns false and a reason
--- if the check fails.
local function noexec_works(): boolean, string
  local unmet = test_policy.unmet()
  if unmet ~= "" then return false, unmet end
  local launched, _ = Proc.relaunch()
  local start: Proc.Relaunch
  if launched == nil then
    local executable, trouble = Proc.executable()
    if executable == nil then return false, tostring(trouble) end
    start = { argv = { executable }, env = {}, fds = {} }
  else
    start = launched
  end
  local directory, directory_trouble = test_sandbox_probe.directory()
  if directory == nil then return false, directory_trouble end
  local least = least_policy(Array.at(start.argv, 1), directory, start.env)
  local made, made_trouble = Fs.mkdirs(directory .. "/noexec")
  if not made then
    local _, _ = Fs.remove_tree(directory)
    return false, tostring(made_trouble)
  end
  local grants: mut {Sandbox.Grant} = {}
  for _, grant in ipairs(least.grants or {}) do
    grants[#grants + 1] = grant
  end
  grants[#grants + 1] = { path = noexec_place, from = directory .. "/noexec", letters = "rwc" }
  local policy: Sandbox.Policy = { ...least, grants = grants }
  local command: mut {string} = {}
  for i, word in ipairs(start.argv) do
    command[i] = word
  end
  command[#command + 1] = "-e"
  command[#command + 1] = [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local path = "/noexec/probe"
local bytes = assert(Fs.read("/proc/self/exe"))
assert(Fs.write(path, bytes, 0x1c0))
assert(assert(Fs.read(path)) == bytes)
local ok, trouble, errno = sys.execve(path, { path, "-e", "os.exit(97)" }, {})
assert(not ok and errno == sys.EACCES, trouble)
]]
  local answer = ran_under(command, start.fds, policy)
  local _, _ = Fs.remove_tree(directory)
  if not answer.ok then return false, answer.why end
  return true, ""
end

--- Resolves a requested noexec scratch grant before the worker is keyed, setting `effective.noexec_ready` and, if
--- unavailable, `noexec_trouble`. The probe runs once per run and caches its result in `known`.
function test_sandbox_probe.resolve_noexec(effective: test_inputs.Effective, sandboxed: boolean,
                                           known: mut {string:string})
  effective.noexec_ready, effective.noexec_trouble = false, ""
  if effective.noexec ~= true then return end
  if not sandboxed then
    effective.noexec_trouble = "noexec scratch requires a Linux filesystem sandbox"
    return
  end
  local trouble = known["worker"]
  if trouble == nil then
    local ok, why = noexec_works()
    trouble = if ok then "" else "noexec scratch is unavailable: " .. why end
    known["worker"] = trouble
  end
  effective.noexec_ready, effective.noexec_trouble = trouble == "", trouble
end

return test_sandbox_probe
