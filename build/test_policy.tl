--- The policy of each of `cosmic test`'s workers wherever they are
--- sandboxed: each starts by [`Child.start`] under a [`cosmic.sandbox`]
--- policy of its own that names the tree at /tree, the scratch directory
--- with `rwxc`, the store at o/cosmic.db, the core, and what the module
--- declares, with `isolate` "file" and a /proc of the sandbox's own.
--- Where nothing the module declares puts a directory of the host in the root
--- ([`test_sandbox.Plan`]'s `own_scratch`), the scratch directory is not a
--- bind of the host's either but a directory the worker makes in the
--- sandbox's own /tmp (`tmp`, with "/tmp" granted `rwxc`): a root of files
--- alone and a tmpfs of its own, which holds a unix socket the worker makes
--- below Landlock ABI 9, and, for a worker that declares `nests` and so has
--- no ruleset, at any ABI (core/sandbox_rules.c's `root_shows_no_socket`). The paths are
--- [`test_sandbox.plan`]'s; this module turns them into grants and the rest of the
--- declaration into the policy's other fields. A module never runs less
--- confined than it declares: what a policy has no word for (`isolate`,
--- `limits`, ...) fails the build ([`Test.policy`]) rather than reaching here.
---
--- What the declaration a policy stands for becomes:
---
--- - `reads` and the closure's files are `r` grants at /tree, the core and
---   the program `rx`, o/bin `rx` for `tool`, the store at o/cosmic.db a
---   grant by `from`, and a `host` path a grant at its own name;
--- - `system` is the profile "system", whose paths are the policy's, not
---   `/etc` whole;
--- - a host cache and the scratch directory (where that is the host's) are
---   `rwxc` grants, and the
---   private noexec scratch `noexec` asks for is a writable grant without
---   `x`, at /noexec;
--- - `nests` is the promise "nest", `network` is `loopback`, and the
---   variables a worker is given are its `set_env`, the policy being the
---   whole of its environment ([`worker.invocation`] sets it);
--- - `lua` and `standalone` say what the worker holds the processes of
---   its test to (a hold of the store, not of the sandbox) and need no
---   field.

---
--- Once it has attached its store, a worker whose module does not declare
--- `nests` holds itself, for good, by [`Sandbox.restrict`] to what its
--- module declares ([`test_policy.own`]): the store, which it reads
--- through the descriptors its runtime keeps, and the core, which only
--- a start must run, are the runner's own reads, granted to the start
--- alone ([`worker.run`]'s `--hold`).

local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local confine = require("build.confine")
local plural = require("build.plural")
local test_inputs = require("build.test_inputs")
local test_sandbox = require("build.test_sandbox")

local record test_policy
end

--- The promises every worker is started with: all that a test may make
--- but `nest` ([`worker_promises`]).
-- TODO: hold a worker by the promises its module declares
-- ([`Test.policy`]'s `{ calls = ... }` grants) rather than all but `nest`, once the
-- tests declare them (see the TODO on [`Test.needs_of`]): until then no
-- test says what it makes, and the filter refuses only what no test is
-- meant to.
local base_promises <const>: {Sandbox.Promise} = { "fattr", "fork", "jit" }

--- The devices a worker is given, as the policy's letters have them: the
--- bit bucket, zeros and `/dev/full` (a write there fails with ENOSPC) are
--- written as well as read; entropy only read.
local devices <const>: {string:string} = {
  ["/dev/null"] = "rw", ["/dev/zero"] = "rw", ["/dev/full"] = "rw", ["/dev/urandom"] = "r",
}

--- Why this process cannot start a worker under a policy, or "": a program
--- of a policy never runs as root, so a process that is root -- the
--- host's, or a sandbox's own, which maps root alone -- must map a user of
--- its own for it, which takes CAP_SETUID, CAP_SETGID and CAP_SETFCAP in
--- effect ([`confine.may_map_ids`]). Where it lacks them every start would
--- fail, so a run there runs its workers unsandboxed ([`build.test_sandbox_probe`]).
--- @return why, "" for nothing
function test_policy.unmet(): string
  if sys.getuid() ~= 0 or confine.may_map_ids() then return "" end
  return "this process is root without CAP_SETUID, CAP_SETGID and CAP_SETFCAP in effect, " ..
    "so it cannot map the user a worker under a policy runs as (never root)"
end

--- The promises of a worker: `base_promises`, and `nest` where its module
--- declares `nests`, whose tests build roots of their own.
local function worker_promises(nests?: boolean): {Sandbox.Promise}
  local out: mut {Sandbox.Promise} = {}
  for _, promise in ipairs(base_promises) do
    out[#out + 1] = promise
  end
  if nests == true then out[#out + 1] = "nest" end
  return out
end

--- `promises` as the grants that give them.
local function calls_of(promises: {Sandbox.Promise}): {Sandbox.Grant}
  local out: mut {Sandbox.Grant} = {}
  for _, promise in ipairs(promises) do
    out[#out + 1] = { calls = promise }
  end
  return out
end

--- The most descriptors a worker's policy lets it hold open, where the
--- runner's own hard limit is higher.
local MOST_OPEN_FILES <const> = 1048576

--- The fields of the policy of a worker of `effective` that name no path:
--- what is the same wherever the tree is and whatever is declared beside it
--- ([`test_policy.worker`] adds the paths).
local function shape(effective: test_inputs.Effective): Sandbox.Policy
  local loopback: mut {string} = {}
  for address in pairs(effective.network) do
    loopback[#loopback + 1] = address
  end
  table.sort(loopback)
  -- A policy's descriptors default to 1024, soft and hard, where a default
  -- sandbox's worker has the runner's limits: a test that holds more open
  -- is given the runner's hard limit, as both, since the core sets the two
  -- alike and a worker cannot raise its soft one past it. The limit is no
  -- part of a key, as the runner's own, which a default worker inherits,
  -- is none.
  local limits: Sandbox.Limits = {}
  local held, _ = sys.getrlimit(sys.RLIMIT_NOFILE)
  if held ~= nil then limits.open_files = math.min(held.hard, MOST_OPEN_FILES) end
  local grants: mut {Sandbox.Grant} = {}
  if effective.system == true then
    grants[#grants + 1] = { profile = "system" }
    grants[#grants + 1] = { profile = "programs" }
  end
  for _, grant in ipairs(calls_of(worker_promises(effective.nests))) do
    grants[#grants + 1] = grant
  end
  for _, address in ipairs(loopback) do
    grants[#grants + 1] = { loopback = address }
  end
  return { isolate = { "file" }, grants = grants, limits = limits }
end

--- The part of every worker's policy that is the same for all of them and
--- that a verdict's key holds: the isolation, the promises every worker
--- has, as text, whatever its module declares. A change to either is a
--- change to what every worker is held to, so it names the runtime the key holds ([`build.test`]'s `runtime`); what
--- a module declares is in its key already, by `effective`.
--- @return the text
function test_policy.common(): string
  return "isolate file\npromises " .. table.concat(worker_promises(false), " ")
end

--- The letters a read of the plan at host path `path` is granted: `rx` for
--- what the plan says is run (`runs`), what a device allows, else `r`.
local function letters_of(path: string, inside: string, runs: {string:boolean}): string
  local device = devices[inside]
  if device ~= nil then return device end
  if runs[path] == true then return "rx" end
  return "r"
end

--- The policy a worker of `effective` is started under, from the paths of
--- `plan` ([`test_sandbox.plan`]). It has no `set_env`: the worker's
--- environment is whole only once what starts it is added
--- ([`worker.invocation`]).
--- @param plan the worker's paths
--- @param effective what its module declares
--- @return the policy
function test_policy.worker(plan: test_sandbox.Plan, effective: test_inputs.Effective): Sandbox.Policy
  local policy = shape(effective)
  local unveil = assert(plan.sandbox.unveil)
  local at = unveil.at or {}
  local grants: mut {Sandbox.Grant} = {}
  -- The calls `shape` gives, then the paths.
  for _, grant in ipairs(policy.grants or {}) do
    grants[#grants + 1] = grant
  end
  for _, path in ipairs(unveil.reads) do
    local inside = at[path] or path
    grants[#grants + 1] = { path = inside, from = if at[path] ~= nil then path else nil end,
      letters = letters_of(path, inside, plan.runs) }
  end
  local scratch: string? = nil
  for _, path in ipairs(unveil.writes or {}) do
    local inside = at[path] or path
    grants[#grants + 1] = { path = inside, from = if at[path] ~= nil then path else nil end, letters = "rwxc" }
    scratch = scratch or path
  end
  -- The private noexec scratch: a writable grant without `x`, which the
  -- root of `isolate` "file" mounts noexec ([`build.test`]'s `launch` makes
  -- the directory it is bound from).
  if effective.noexec_ready == true and scratch ~= nil then
    grants[#grants + 1] = { path = "/noexec", from = scratch .. "/noexec", letters = "rwc" }
  end
  -- A worker whose root shows no directory of the host has its scratch
  -- directory in the sandbox's own /tmp, which `tmp` makes, granted
  -- `rwxc` as the host's directory is: its test may run what it writes.
  if plan.own_scratch then
    policy.setup = { tmp = true } -- checked: field_fixed
    grants[#grants + 1] = { path = "/tmp", letters = "rwxc" }
  end
  policy.grants = grants -- checked: field_fixed
  return policy
end

--- The words that stand for what a sandboxed worker holds itself to
--- once it has attached its store ([`worker.run`]'s `--hold`): each path
--- grant of `policy` at the name the worker has it, as its letters and
--- its path, but the store's at `store`, which the worker reads through
--- the descriptors its runtime keeps; "profile" and the name of each
--- profile; and "calls" and each promise but `nest`, which a process
--- cannot take for itself. What only a start gives -- `isolate`,
--- `setup`, `limits`, `loopback`, `env`, a grant's `from` -- the policy
--- the worker was started under holds already, and a restriction only
--- takes from that. The worker leaves out the core's `x`, or adds it,
--- by whether its module declares `tool`, since only it knows the names
--- it has the core by.
--- @param policy the policy of a worker ([`test_policy.worker`])
--- @param store the store the worker attaches, at the name it has it
--- @return the words, in the policy's order
function test_policy.own(policy: Sandbox.Policy, store?: string): {string}
  local words: mut {string} = {}
  for _, grant in ipairs(policy.grants or {}) do
    if grant is Sandbox.Path then
      if grant.path ~= store then
        words[#words + 1] = grant.letters
        words[#words + 1] = grant.path
      end
    elseif grant is Sandbox.Profile then
      words[#words + 1] = "profile"
      words[#words + 1] = grant.profile
    elseif grant is Sandbox.Calls then
      if grant.calls ~= "nest" then
        words[#words + 1] = "calls"
        words[#words + 1] = grant.calls
      end
    end
  end
  return words
end

--- Why a worker started on `policy` would hold more paths than a start
--- takes, or "". It counts as [`cosmic.child`]'s `unmet` does, the merged
--- grants, tmp's directory where `isolate` is not "file", and the sandbox's
--- /proc as one more under "file", and adds the two grants a sealed start
--- makes, the core and the database. It does not count the binds of live
--- caps, which a start adds after.
--- @param policy the policy of a worker
--- @return why, "" for nothing; the policy's merge trouble where it does not merge
function test_policy.held(policy: Sandbox.Policy): string
  local merged, why = Sandbox.union(policy)
  if merged == nil then return tostring(why) end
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
  return "past the most a start takes: " .. plural.count(held, "path") .. " held, the most is " ..
    tostring(most) .. (if file then " (the sandbox's /proc is one more)" else "" end) ..
    "; grant a directory above them instead"
end

return test_policy
