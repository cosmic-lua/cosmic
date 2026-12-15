--- The plan a worker is given under a policy (internal/build/test_policy.tl and
--- internal/build/test_sandbox.tl), made and read without starting a worker: what it
--- leaves to the policy, how it is rebound to another scratch directory,
--- and when the worker has a scratch directory of its own. They need no
--- sandbox and start no program, so they run wherever the program does; the
--- runs under a policy are in `test_policy_tool_test.tl`, and the plans for
--- a portable artifact in `test_policy_plan_portable_tool_test.tl`.

local type Sandbox = require("cosmic.sandbox")
local TestInputsFixture = require("internal.build.test_inputs_fixture")
local Fs = require("cosmic.fs")
local test_inputs = require("internal.build.test_inputs")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local support = require("internal.build.test_support_fixture")

local scratch_in = support.scratch_in

--- A plan leaves to the policy what a policy has of its own: no /proc of the
--- host's, which the sandbox replaces with its own, and no system paths,
--- which the profile "system" gives; the program and its core are the
--- reads that are run, and a worker that declares `tool` runs o/bin.
local function test_a_plan_for_the_policy_leaves_the_system_and_proc_to_the_policy(tmp: string)
  local root, scratch = tmp .. "/root", scratch_in(tmp)
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  local inputs = TestInputsFixture.effective({})
  inputs.system, inputs.tool = true, true
  inputs.host = { "/proc", "/dev/urandom" }
  local policy = test_sandbox.plan(root, scratch, inputs, {})
  assert(policy.trouble == "", policy.trouble)
  local reads = assert(policy.sandbox.unveil).reads
  assert(not support.holds(reads, "/proc") and not support.holds(reads, "/usr") and not support.holds(reads, "/etc"),
    table.concat(reads, " "))
  assert(support.holds(reads, "/dev/urandom") and support.holds(reads, "/dev/null"))
  assert(policy.sandbox.user == nil, "a policy chooses the user")
  assert(policy.runs[support.build_dir(root) .. "/bin"] == true)
end

--- A path of the tree the module declares it reads is run only where it
--- declares it runs it too (a grant of "rx"): the plan runs a declared
--- run, a file of the closure among them, and reads every other path.
local function test_a_plan_runs_only_the_paths_of_the_tree_declared_run(tmp: string)
  local root, scratch = tmp .. "/root", scratch_in(tmp)
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  assert(Fs.mkdirs(root .. "/data"))
  assert(Fs.mkdirs(root .. "/bin"))
  for _, file in ipairs({ "data/tool.sh", "bin/run.sh", "a.sh" }) do
    assert(Fs.write(root .. "/" .. file, "#!/bin/sh\n"))
    assert(Fs.chmod(root .. "/" .. file, 0x1ed))
  end
  local inputs = TestInputsFixture.effective({ "a.sh" })
  for _, path in ipairs({ "data", "bin/run.sh", "a.sh" }) do
    inputs.reads[#inputs.reads + 1] = path
  end
  inputs.runs = { "bin/run.sh", "a.sh" }
  local plan = test_sandbox.plan(root, scratch, inputs, {})
  assert(plan.trouble == "", plan.trouble)
  local reads = assert(plan.sandbox.unveil).reads
  assert(support.holds(reads, root .. "/data") and support.holds(reads, root .. "/bin/run.sh"),
    table.concat(reads, " "))
  assert(plan.runs[root .. "/data"] ~= true, "a declared read is not run")
  assert(plan.runs[root .. "/bin/run.sh"] == true, "a declared run is run")
  assert(plan.runs[root .. "/a.sh"] == true, "a file of the closure declared run is run")
end

--- The plan of one module made once a run is rebound to the scratch
--- directory of each later worker ([`test_sandbox.rebind`]): the plan made
--- afresh for that directory, whatever the scratch directory is the
--- plan's path of, and a copy that shares nothing with the first.
local function test_a_plan_rebound_to_another_scratch_is_the_plan_made_for_it(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  assert(Fs.write(root .. "/a.tl", "x"))
  for _, own in ipairs({ true, false }) do
    local inputs = TestInputsFixture.effective({ "a.tl" })
    -- A cache the module declares makes its scratch directory a bind of the host's.
    if not own then inputs.tool = true end
    local suffix = tostring(own)
    local first, second = scratch_in(tmp .. "/one" .. suffix), scratch_in(tmp .. "/two" .. suffix)
    local made = test_sandbox.plan(root, first, inputs, {})
    assert(made.trouble == "", made.trouble)
    local rebound = test_sandbox.rebind(made, first, second, inputs)
    local fresh = test_sandbox.plan(root, second, inputs, {})
    assert(rebound.trouble == "" and rebound.own_scratch == fresh.own_scratch)
    local function same(a: {string}, b: {string}, what: string)
      assert(table.concat(a, " ") == table.concat(b, " "), what .. ": " .. table.concat(a, " ") ..
          " is not " .. table.concat(b, " "))
    end
    same(assert(rebound.sandbox.unveil).reads, assert(fresh.sandbox.unveil).reads, "reads")
    same((assert(rebound.sandbox.unveil).writes or {}), (assert(fresh.sandbox.unveil).writes or {}), "writes")
    for path, inside in pairs((assert(fresh.sandbox.unveil).at or {})) do
      assert((assert(rebound.sandbox.unveil).at or {})[path] == inside, path)
    end
    for path in pairs((assert(rebound.sandbox.unveil).at or {})) do
      assert((assert(fresh.sandbox.unveil).at or {})[path] ~= nil, path)
    end
    for path in pairs(fresh.runs) do
      assert(rebound.runs[path] == true, path)
    end
    assert(not support.holds((assert(rebound.sandbox.unveil).writes or {}), first))
    -- Changing the copy leaves the plan it came from alone.
    table.insert(assert(rebound.sandbox.unveil).reads, "/changed") -- checked: overload_none
    rebound.env.CHANGED = "yes" -- checked: map_field
    assert(not support.holds(assert(made.sandbox.unveil).reads, "/changed") and made.env["CHANGED"] == nil)
  end
end

--- A worker whose module declares nothing that puts a directory of the host
--- in its root -- no `system`, `tool`, host cache or `noexec`, no
--- directory among its `reads` or `host` -- has its scratch directory in the
--- sandbox's own /tmp, and so a root of files alone: its policy has `tmp`, "/tmp"
--- granted `rwxc` and no grant of a host directory, and its plan binds none.
--- Any of those declarations gives the plan the host's directory, and says which.
local function test_a_plan_gives_a_scratch_of_its_own_only_where_no_host_directory_is_declared(tmp: string)
  local root, scratch = tmp .. "/root", scratch_in(tmp)
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.mkdirs(root .. "/data"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  assert(Fs.write(root .. "/file.txt", "x"))
  local function planned(inputs: test_inputs.Effective): test_sandbox.Plan
    local made = test_sandbox.plan(root, scratch, inputs, {})
    assert(made.trouble == "", made.trouble)
    return made
  end
  local bare = TestInputsFixture.effective({})
  local own = planned(bare)
  assert(own.own_scratch and own.why_shared == "", own.why_shared)
  assert(#(assert(own.sandbox.unveil).writes or {}) == 0 and (assert(own.sandbox.unveil).at or {})[scratch] == nil)
  local policy = assert(test_policy.worker(own, bare))
  assert(assert(policy.setup).tmp == true)
  local tmp_grant: Sandbox.Path? = nil
  for _, grant in ipairs(Sandbox.paths(policy)) do
    local from = grant.from
    assert(from == nil or from ~= scratch, "a bind of the host's scratch directory")
    if grant.path == "/tmp" then tmp_grant = grant end
  end
  assert(tmp_grant ~= nil and tmp_grant.letters == "rwxc")
  -- A module that nests has no Landlock ruleset, and its root alone holds its
  -- sockets: a scratch directory of its own too.
  local nests = TestInputsFixture.effective({})
  nests.nests = true
  assert(planned(nests).own_scratch)
  -- A file read is no directory.
  local file = { ...TestInputsFixture.effective({}), reads = { "file.txt" } }
  assert(planned(file).own_scratch)
  -- Each declaration that puts a directory in the root keeps the host's.
  local function shared(change: function(test_inputs.Effective): test_inputs.Effective, word: string)
    local inputs = change(TestInputsFixture.effective({}))
    local made = planned(inputs)
    assert(not made.own_scratch and made.why_shared:find(word, 1, true) ~= nil, word .. ": " .. made.why_shared)
    assert((assert(made.sandbox.unveil).writes or {})[1] == scratch)
    local held = assert(test_policy.worker(made, inputs))
    assert((held.setup or {}).tmp == nil, word)
  end
  shared(function(inputs: test_inputs.Effective): test_inputs.Effective
    return { ...inputs, system = true }
  end,
    "`system`")
  shared(function(inputs: test_inputs.Effective): test_inputs.Effective
    return { ...inputs, tool = true }
  end,
    "`tool`")
  shared(function(inputs: test_inputs.Effective): test_inputs.Effective
    return { ...inputs, reads = { "data" } }
  end, root .. "/data")
  shared(function(inputs: test_inputs.Effective): test_inputs.Effective
    return { ...inputs, host = { "/dev" } }
  end,
    "/dev")
end
