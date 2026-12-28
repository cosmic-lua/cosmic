--- Builds the [`cosmic.sandbox`] policy for each sandboxed `cosmic test` worker. Each worker starts via
--- [`Child.start`] under its own policy with `isolate` set to "file" and its own /proc. The policy grants the tree at
--- /tree, the scratch directory with `rwxc`, the store (at o/cosmic.db, or at [`test_sandbox.held_store`] for a
--- worker held from running the program), the core, and what the module declares.
---
--- If nothing the module declares puts a host directory in the root ([`test_sandbox.Plan`]'s `own_scratch`), the
--- scratch directory is not a bind of the host's directory either. Instead, the worker creates it in the sandbox's
--- own /tmp (`tmp`, with "/tmp" granted `rwxc`). That gives a root of files alone and a private tmpfs, which holds a
--- unix socket the worker makes below Landlock ABI 9, or at any ABI for a worker that declares `nests` and has no
--- ruleset (core/sandbox_rules.c's `root_shows_no_socket`).
---
--- [`test_sandbox.plan`] computes the paths. This module turns those paths into grants and the rest of the
--- declaration into the policy's other fields. A module never runs less confined than it declares: options that a
--- policy cannot express (`isolate`, `limits`, ...) fail the build ([`Test.policy`]) instead of reaching here.
---
--- How a module's declaration maps to policy fields:
---
--- - `reads` and the closure's files become `r` grants at /tree. The core and the program become `rx`, o/bin becomes
---   `rx` for `tool`, the store at o/cosmic.db is granted via `from`, and a `host` path is granted at its own path.
--- - `system` becomes the "system" profile, using the policy's own paths instead of all of `/etc`.
--- - A host cache and the scratch directory (when it is on the host) become `rwxc` grants. The private noexec scratch
---   for `noexec` becomes a writable grant without `x` at /noexec.
--- - `nests` becomes the "nest" promise, and `network` becomes `loopback`. The worker's environment variables become
---   `set_env`, which is its whole environment ([`worker.invocation`] sets it).
--- - `lua` and `standalone` control how the worker restricts its test's processes (a hold on the store, not the
---   sandbox) and need no policy field.
---
--- A worker whose module does not declare `tool` then holds itself to this policy except for the runner's own read of
--- the store, which only startup needed. If its scratch directory is in the sandbox's own /tmp, it also holds itself
--- to that directory in place of /tmp ([`internal.build.test_hold`]).

local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local plural = require("lang.plural")
local test_inputs = require("internal.build.test_inputs")
local test_sandbox = require("internal.build.test_sandbox")

local record test_policy
end

--- The promises every worker starts with: all promises a test may make except `nest` ([`worker_promises`]).
-- TODO: hold a worker by the promises its module declares
-- ([`Test.policy`]'s `{ calls = ... }` grants) rather than all but `nest`, once the
-- tests declare them (see the TODO on [`Test.needs_of`]): until then no
-- test says what it makes, and the filter refuses only what no test is
-- meant to.
local base_promises <const>: {Sandbox.Promise} = { "fattr", "fork", "jit" }

--- The device grants given to a worker, as policy permission letters: `/dev/null`, `/dev/zero` and `/dev/full`
--- (writes fail with ENOSPC) are read-write; `/dev/urandom` is read-only.
local devices <const>: {string:string} = {
  ["/dev/null"] = "rw", ["/dev/zero"] = "rw", ["/dev/full"] = "rw", ["/dev/urandom"] = "r",
}

--- Returns why this process cannot start a worker under a policy, or "" if it can. A program under a policy never
--- runs as root, so a root process (on the host, or in a sandbox that maps only root) must map a user of its own for
--- the worker. That requires effective CAP_SETUID, CAP_SETGID and CAP_SETFCAP ([`confine.may_map_ids`]). If those
--- capabilities are missing, every start would fail, so the runner runs workers unsandboxed
--- ([`internal.build.test_sandbox_probe`]).
function test_policy.unmet(): string
  if sys.getuid() ~= 0 or confine.may_map_ids() then return "" end
  return "this process is root without CAP_SETUID, CAP_SETGID and CAP_SETFCAP in effect, " ..
    "so it cannot map the user a worker under a policy runs as (never root)"
end

--- Returns the promises for a worker: `base_promises`, plus `nest` if `nests` is true (for a module whose tests build
--- their own roots), and `setid` if `setid` is true (for a module whose tests create setuid or setgid files).
local function worker_promises(nests: boolean, setid: boolean): {Sandbox.Promise}
  local out: mut {Sandbox.Promise} = {}
  for _, promise in ipairs(base_promises) do
    out[#out + 1] = promise
  end
  if nests then out[#out + 1] = "nest" end
  if setid then out[#out + 1] = "setid" end
  return out
end

--- Returns `promises` as policy grants.
local function calls_of(promises: {Sandbox.Promise}): {Sandbox.Grant}
  local out: mut {Sandbox.Grant} = {}
  for _, promise in ipairs(promises) do
    out[#out + 1] = { calls = promise }
  end
  return out
end

--- The maximum number of open file descriptors a worker's policy allows when the runner's own hard limit is higher.
local MOST_OPEN_FILES <const> = 1048576

--- Returns the path-independent policy fields for a worker of `effective`. These stay the same regardless of the tree
--- location or other declarations; [`test_policy.worker`] adds the paths.
local function shape(effective: test_inputs.Effective): Sandbox.Policy
  local loopback: mut {string} = {}
  for address in pairs(effective.network) do
    loopback[#loopback + 1] = address
  end
  table.sort(loopback)
  -- A policy defaults to 1024 open file descriptors (soft and hard), whereas a default sandbox worker inherits the
  -- runner's limits. Give the worker the runner's hard limit for both soft and hard, because the core sets both alike
  -- and a worker cannot raise its soft limit past its hard limit. This limit is not part of a key, because the
  -- runner's own limit, which a default worker inherits, is not in the key either.
  local limits: Sandbox.Limits = {}
  local held, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
  if held ~= nil then limits.open_files = math.min(held.hard, MOST_OPEN_FILES) end
  local grants: mut {Sandbox.Grant} = {}
  if effective.system == true then
    grants[#grants + 1] = { profile = "system" }
    grants[#grants + 1] = { profile = "programs" }
  end
  for _, grant in ipairs(calls_of(worker_promises(effective.nests == true, effective.setid == true))) do
    grants[#grants + 1] = grant
  end
  for _, address in ipairs(loopback) do
    grants[#grants + 1] = { loopback = address }
  end
  return { isolate = { "file" }, grants = grants, limits = limits }
end

--- Returns the fixed part of every worker's policy as text for a verdict's key: the isolation mode and the base
--- promises every worker gets regardless of what its module declares. Changing either changes what every worker is
--- held to, so it is part of the runtime in the key ([`internal.build.test_key`]'s `runtime_of`). What a module
--- declares is already in its key through `effective`.
function test_policy.common(): string
  return "isolate file\npromises " .. table.concat(worker_promises(false, false), " ")
end

--- Returns the permission letters for a read of host path `path` mapped to `inside`: the device's letters if `inside`
--- is a device, `rx` if `path` is in `runs`, or `r` otherwise.
local function letters_of(path: string, inside: string, runs: {string:boolean}): string
  local device = devices[inside]
  if device ~= nil then return device end
  if runs[path] == true then return "rx" end
  return "r"
end

--- Returns the policy a worker for `effective` starts under, using the paths from `plan` ([`test_sandbox.plan`]). The
--- policy has no `set_env`, because the worker's environment is complete only once [`worker.invocation`] adds what
--- starts it.
function test_policy.worker(plan: test_sandbox.Plan, effective: test_inputs.Effective): Sandbox.Policy
  local policy = shape(effective)
  local at = plan.at
  local grants: mut {Sandbox.Grant} = {}
  -- The calls `shape` gives, then the paths.
  for _, grant in ipairs(policy.grants or {}) do
    grants[#grants + 1] = grant
  end
  for _, path in ipairs(plan.reads) do
    local inside = at[path] or path
    grants[#grants + 1] = { path = inside, from = if at[path] ~= nil then path else nil end,
      letters = letters_of(path, inside, plan.runs) }
  end
  local scratch: string? = nil
  for _, path in ipairs(plan.writes) do
    local inside = at[path] or path
    grants[#grants + 1] = { path = inside, from = if at[path] ~= nil then path else nil end, letters = "rwxc" }
    scratch = scratch or path
  end
  -- The private noexec scratch: a writable grant without `x`, which the
  -- root of `isolate` "file" mounts noexec ([`internal.build.test_key`]'s `policy_of` makes
  -- the directory it is bound from).
  if effective.noexec_ready == true and scratch ~= nil then
    grants[#grants + 1] = { path = "/noexec", from = scratch .. "/noexec", letters = "rwc" }
  end
  -- A worker whose root shows no host directory keeps its scratch directory in the sandbox's own /tmp (created by
  -- `tmp`). Like a host scratch directory, /tmp is granted `rwxc` so the test can run what it writes.
  local setup = policy.setup
  if plan.own_scratch then
    setup = { tmp = true }
    grants[#grants + 1] = { path = "/tmp", letters = "rwxc" }
  end
  return { ...policy, setup = setup, grants = grants }
end

--- Returns why a worker started under `policy` would hold more paths than a start takes, or "" if it does not. If
--- `policy` fails to merge, returns the merge error.
---
--- Counts paths the same way [`cosmic.child`]'s `unmet` does: the merged grants, tmp's directory if `isolate` is not
--- "file", the sandbox's /proc as one more under "file", and the two grants a sealed start adds (the core and the
--- database). Does not count the binds of live caps, which a start adds afterward.
function test_policy.held(policy: Sandbox.Policy): string
  local merged, why = Sandbox.union(policy)
  if merged == nil then return tostring(why) end
  return test_policy.held_merged(merged)
end

--- Returns the same result as [`test_policy.held`] for a policy already merged by [`Sandbox.union`]: why a worker
--- started under it would hold more paths than a start takes, or "" if it would not. The runner merges a worker's
--- policy once for both this function and [`internal.build.test_hold`]'s `of_merged`. `merged` is a worker's policy
--- as [`Sandbox.union`] returned it; an unmerged policy's profiles are not counted.
function test_policy.held_merged(merged: Sandbox.Policy): string
  local setup = merged.setup or {}
  local file = false
  for _, kind in ipairs(merged.isolate or {}) do
    if kind == "file" then file = true end
  end
  local held = #Sandbox.paths(merged)
  if setup.tmp == true and not file then held = held + 1 end
  if setup.database ~= nil then held = held + 2 end
  local most = confine.unveil_max - (if file then 1 else 0 end)
  if held <= most then return "" end
  return "too many paths for a start: " .. plural.count(held, "path") .. " held, limit is " ..
    tostring(most) .. (if file then " (the sandbox's /proc is one more)" else "" end) ..
    "; grant a directory above them instead"
end

return test_policy
