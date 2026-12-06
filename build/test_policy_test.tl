--- The policy path of `cosmic test`'s workers (build/test_policy.tl): what a
--- worker's declaration becomes in the policy it is started under, and
--- what a policy cannot say is refused, naming the field. The end to end
--- cases, a run of `cosmic test` under the policy, are in
--- build/test_policy_tool_test.tl.

local Fs = require("cosmic.fs")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local confine = require("build.confine")
local test_inputs = require("build.test_inputs")
local test_policy = require("build.test_policy")
local test_sandbox = require("build.test_sandbox")
local support = require("build.test_support_fixture")

--- An `Effective` that declares nothing.
local function effective(): test_inputs.Effective
  return { files = {}, reads = {}, host = {}, env = {}, network = {}, tool = false, store = false }
end

--- The plan of a worker that reads `reads`, writes `writes`, with `at`
--- giving the place a host path has in the sandbox and `runs` the reads
--- that are run.
local function plan_of(reads: {string}, writes: {string}, at: {string:string},
                       runs: {string}): test_sandbox.Plan
  local running: mut {string:boolean} = {}
  for _, path in ipairs(runs) do
    running[path] = true
  end
  return { sandbox = { unveil = { reads = reads, writes = writes, at = at }, offline = true },
    env = {}, over = 0, trouble = "", runs = running, own_scratch = false, why_shared = "" }
end

--- The grant of `policy` at `path`, or nil.
local function grant_at(policy: Sandbox.Policy, path: string): Sandbox.Path?
  for _, grant in ipairs(Sandbox.paths(policy)) do
    if grant.path == path then return grant end
  end
  return nil
end

--- The policy of a worker, or fails the test saying why not.
local function worker_of(plan: test_sandbox.Plan, inputs: test_inputs.Effective): Sandbox.Policy
  return test_policy.worker(plan, inputs)
end

--- A process that is root and may not map a user for a program (a container
--- without CAP_SETFCAP, a sandbox's own root) cannot start a worker under a
--- policy, which never runs as root, and says why; any other can.
local function test_only_a_root_that_may_not_map_cannot_start_a_policy()
  local why = test_policy.unmet()
  if sys.getuid() ~= 0 or confine.may_map_ids() then
    assert(why == "", why)
  else
    assert(why:find("CAP_SETFCAP", 1, true), why)
  end
end

--- What a worker reads of the tree is a read at its name in the sandbox,
--- bound from where the host has it; the core and the program are run;
--- the devices are written where a program takes them to be; its
--- scratch directory and each cache it declares are written, run and
--- created in; and the private noexec scratch is a writable grant without
--- `x`, which the root of `isolate` "file" mounts noexec.
local function test_each_path_of_the_plan_is_a_grant_with_the_letters_it_needs()
  local scratch = "/host/scratch"
  local inputs = effective()
  local plan = plan_of(
    { "/host/core", "/host/tree/a.tl", "/dev/null", "/dev/zero", "/dev/full", "/dev/urandom",
      "/host/etc/passwd" },
    { scratch, "/host/cache" },
    { [scratch] = test_sandbox.scratch, ["/host/tree/a.tl"] = "/tree/a.tl" },
    { "/host/core" })
  local policy = worker_of(plan, inputs)
  local function granted(path: string, letters: string, from?: string)
    local grant = grant_at(policy, path)
    assert(grant ~= nil, path .. " is not granted")
    assert(grant.letters == letters, path .. ": " .. grant.letters .. ", not " .. letters)
    assert(grant.from == from, path .. " from " .. tostring(grant.from))
  end
  granted("/host/core", "rx")
  granted("/tree/a.tl", "r", "/host/tree/a.tl")
  granted("/host/etc/passwd", "r")
  granted("/dev/null", "rw")
  granted("/dev/zero", "rw")
  granted("/dev/full", "rw")
  granted("/dev/urandom", "r")
  granted(test_sandbox.scratch, "rwxc", scratch)
  granted("/host/cache", "rwxc")
  assert(grant_at(policy, "/noexec") == nil, "no noexec scratch unless it is ready")
  inputs.noexec_ready = true
  policy = worker_of(plan, inputs)
  granted("/noexec", "rwc", scratch .. "/noexec")
end

--- A worker is held to the root of its own, a /proc of its own among it
--- (`isolate` "file"), and to the promises every worker has; `nest`
--- only where its module declares `nests`, since it gives up the ruleset
--- that holds the paths. The loopback addresses it declares are its
--- own, in order; the system, a profile.
local function test_the_declaration_beside_the_paths_is_the_policys_other_fields()
  local plan = plan_of({}, { "/host/scratch" }, { ["/host/scratch"] = test_sandbox.scratch }, {})
  local inputs = effective()
  local policy = worker_of(plan, inputs)
  assert(#assert(policy.isolate) == 1 and assert(policy.isolate)[1] == "file")
  local promises = Sandbox.calls(policy)
  assert(support.holds(promises, "fork") and support.holds(promises, "fattr") and
      support.holds(promises, "jit") and not support.holds(promises, "nest"),
    table.concat(promises, ","))
  assert(#Sandbox.profiles(policy) == 0 and #Sandbox.loopback(policy) == 0)
  policy = worker_of(plan, { ...inputs, nests = true, system = true, tool = true,
    network = { ["127.0.0.3"] = true, ["127.0.0.1"] = true } })
  promises = Sandbox.calls(policy)
  assert(support.holds(promises, "nest"), table.concat(promises, ","))
  assert(table.concat(Sandbox.profiles(policy), ",") == "system,programs", table.concat(Sandbox.profiles(policy), ","))
  local loopback = Sandbox.loopback(policy)
  assert(table.concat(loopback, " ") == "127.0.0.1 127.0.0.3", table.concat(loopback, " "))
  -- Whole, as a start takes it: merging it refuses nothing.
  local merged, why = Sandbox.union(policy)
  assert(merged ~= nil, tostring(why))
end

--- What every worker's policy has alike is text a key's runtime can hold:
--- the same each time, naming the isolation and the promises, and no
--- `nest`, which only a module that declares `nests` has.
local function test_what_every_policy_has_alike_is_text()
  local text = test_policy.common()
  assert(text == test_policy.common())
  assert(text:find("isolate file", 1, true) ~= nil and text:find("fork", 1, true) ~= nil and
      not text:find("nest", 1, true), text)
end

--- The paths a policy lets a worker run are those of its grants with `x`,
--- in the policy's order.
local function test_the_paths_a_policy_runs_are_its_grants_with_x()
  local policy: Sandbox.Policy = { grants = {
    { path = "/tree/a", letters = "r" }, { path = "/tree/b", letters = "rx" },
    { path = "/tree/c", letters = "rwxc" } } }
  local runs = assert(test_policy.runs(policy))
  assert(#runs == 2 and runs[1] == "/tree/b" and runs[2] == "/tree/c", table.concat(runs, " "))
end

--- A worker's policy gives it the descriptors the runner may hold, for a
--- test that raises its own limit past a policy's default.
local function test_a_workers_policy_has_the_runners_descriptor_limit()
  local shaped = test_policy.worker(plan_of({}, {}, {}, {}), effective())
  local held = sys.getrlimit(sys.RLIMIT_NOFILE)
  assert(shaped ~= nil and held ~= nil and assert(shaped.limits).open_files == math.min(held.hard, 1048576)) -- checked: compare_disjoint
end

--- A worker is refused for the paths its start would hold, counted as the
--- start counts them: /proc under `isolate` "file", tmp's directory, and
--- the core and database of a sealed start.
local function test_held_paths_are_counted_as_the_start_counts_them(tmp: string)
  local function many(count: integer): {Sandbox.Grant}
    local grants: mut {Sandbox.Grant} = {}
    for i = 1, count do
      grants[i] = { path = "/tree/f" .. tostring(i), letters = "r" }
    end
    return grants
  end
  local most = confine.unveil_max
  assert(test_policy.held({ grants = many(most) }) == "")
  assert(test_policy.held({ grants = many(most + 1) }):find("past the most", 1, true) ~= nil)
  -- /proc takes one under `isolate` "file".
  assert(test_policy.held({ isolate = { "file" }, grants = many(most - 1) }) == "")
  assert(test_policy.held({ isolate = { "file" }, grants = many(most) }):find("/proc", 1, true) ~= nil)
  -- A sealed start adds two.
  local database = tmp .. "/program.db"
  assert(Fs.write(database, "not read here"))
  local sealed: Sandbox.Policy = { grants = many(most - 2), setup = { database = { path = database } } }
  assert(test_policy.held(sealed) == "")
  local over: Sandbox.Policy = { grants = many(most - 1), setup = { database = { path = database } } }
  assert(test_policy.held(over):find("past the most", 1, true) ~= nil)
end

--- The checks of a policy merged once say what the checks that merge it themselves say: the runner merges a worker's
--- policy once for both ([`build.test_key`]'s `police`).
local function test_the_checks_of_a_merged_policy_are_those_of_the_policy()
  local function many(count: integer): {Sandbox.Grant}
    local grants: mut {Sandbox.Grant} = { { path = "/tree/run", letters = "rx" } }
    for i = 2, count do
      grants[#grants + 1] = { path = "/tree/f" .. tostring(i), letters = "r" }
    end
    return grants
  end
  local policies: {Sandbox.Policy} = { { grants = many(3) }, { isolate = { "file" }, grants = many(confine.unveil_max) },
    { grants = many(confine.unveil_max + 1), setup = { tmp = true } } }
  for _, policy in ipairs(policies) do
    local merged = assert(Sandbox.union(policy))
    assert(test_policy.held_merged(merged) == test_policy.held(policy))
    assert(table.concat(test_policy.runs_merged(merged), " ") == table.concat(assert(test_policy.runs(policy)), " "))
  end
end
