--- The plan a worker is given under a policy (internal/build/test_policy.tl and
--- internal/build/test_sandbox.tl) where this program is a portable artifact, whose
--- relaunch names the artifact a plan grants: one case starts this program
--- by a name with ".." in it, and so declares `tool`. A run that is no
--- portable artifact counts them not applicable. The plans any program is
--- given are in `test_policy_plan_test.tl`.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local TestInputsFixture = require("internal.build.test_inputs_fixture")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local support = require("internal.build.test_support_fixture")

--- A portable artifact, and the program itself, which the case that starts
--- it runs through its launcher. The launcher starts the core its cache
--- already holds, for which it runs the host's `sh`, `uname`, `stat` and
--- `sha256sum`, each granted where a host has it, under /bin or /usr/bin.
Test.policy{
  profiles = { "cosmic" },
  requires = { "portable" },
  grants = {
    { path = "/bin/sh", letters = "r" }, { path = "/usr/bin/sh", letters = "r" },
    { path = "/bin/uname", letters = "r" }, { path = "/usr/bin/uname", letters = "r" },
    { path = "/bin/stat", letters = "r" }, { path = "/usr/bin/stat", letters = "r" },
    { path = "/bin/sha256sum", letters = "r" }, { path = "/usr/bin/sha256sum", letters = "r" },
    { path = "o/bin", letters = "rx" } },
}

local scratch_in = support.scratch_in

--- A tree tested by a tool of another tree (ci/, run by ../o/bin/cosmic) is
--- started by a name with ".." in it: [`Proc.executable`] keeps it as given,
--- and so does the artifact path of the relaunch. A grant may not name
--- "..", so the plan names the program, and the artifact a worker that
--- nests or declares `lua` with `store` reads, where it resolves, and tells
--- the worker that name.
local function test_a_program_started_by_a_name_with_dots_is_granted_where_it_is(tmp: string)
  local script = [[
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local test_inputs = require("internal.build.test_inputs")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local root = assert(sys.getenv("ROOT"))
local scratch = assert(sys.getenv("SCRATCH"))
local artifact = assert(sys.getenv("ARTIFACT"))
local record Case
  name: string
  inputs: test_inputs.Effective
end
local function declared(tool: boolean, nests: boolean, lua: boolean, store: boolean): test_inputs.Effective
  return { files = {}, reads = {}, host = {}, env = {}, network = {}, tool = tool, store = store,
    system = true, nests = nests, lua = lua }
end
local function holds(list: {string}, value: string): boolean
  for _, each in ipairs(list) do
    if each == value then return true end
  end
  return false
end
local cases: {Case} = {
  { name = "tool", inputs = declared(true, false, false, false) },
  { name = "nests store", inputs = declared(false, true, false, true) },
  { name = "lua store", inputs = declared(false, false, true, true) },
}
for _, case in ipairs(cases) do
  local plan = test_sandbox.plan(root, scratch, case.inputs, {}, nil)
  local policy = test_policy.worker(plan, case.inputs)
  local verdict = Sandbox.check(policy)
  assert(verdict.ok, case.name .. ": " .. verdict.why)
  if case.name ~= "tool" then
    local unveil = assert(plan.sandbox.unveil)
    assert(plan.program == artifact, case.name .. " is told " .. tostring(plan.program))
    assert(holds(unveil.reads, artifact), case.name)
  end
  print("ok")
end
]]
  local artifact = assert(Test.relaunch().artifact, "a portable artifact relaunches as its artifact")
  assert(Fs.mkdirs(tmp .. "/beside/ci"))
  assert(Fs.symlink(artifact, tmp .. "/beside/cosmic"))
  local started = Test.cosmic({ "-e", script })
  local root, scratch = tmp .. "/beside/ci", scratch_in(tmp)
  local env = started.options.env or {}
  env.ROOT, env.SCRATCH, env.PATH = root, scratch, "/usr/bin:/bin" -- checked: map_field*3
  env.ARTIFACT = artifact -- checked: map_field
  local options = { ...started.options, env = env, stdout = "capture", stderr = "capture",
    timeout_ns = Clock.seconds(60), cwd = tmp .. "/beside/ci", fds = nil }
  -- The launcher names the artifact by where it was started from: $PWD/$0.
  started.argv = { "../cosmic", "-e", script }
  local result, trouble = Child.run(started.argv, options)
  assert(result ~= nil, tostring(trouble))
  assert(result.code == 0, tostring(result.stderr) .. tostring(result.stdout))
  assert(tostring(result.stdout):find("^ok\nok\nok\n$"), tostring(result.stdout) .. tostring(result.stderr))
end

--- A worker whose module declares `nests` has no descriptor of the program
--- handed it and so would read the artifact by its path, which holds every
--- module of the tree: a plan for the policy grants the real one only where
--- the module declares `store` (keyed on the whole projection), `tool` has
--- o/bin anyway, and any other runs on a sealed database
--- ([`internal.build.test_key`]'s `sealed_for`) and is given no artifact at all.
local function test_a_plan_for_a_nesting_worker_grants_the_artifact_only_with_store(tmp: string)
  local artifact = assert(Test.relaunch().artifact, "a portable artifact relaunches as its artifact")
  local root, scratch = tmp .. "/root", scratch_in(tmp)
  assert(Fs.mkdirs(support.build_dir(root) .. "/bin"))
  assert(Fs.write(support.build_dir(root) .. "/cosmic.db", "x"))
  local bare = TestInputsFixture.effective({})
  bare.nests = true
  local storing = TestInputsFixture.effective({})
  storing.nests, storing.store = true, true
  local plain = test_sandbox.plan(root, scratch, bare, {})
  local with = test_sandbox.plan(root, scratch, storing, {})
  assert(with.trouble == "", with.trouble)
  assert(support.holds(assert(with.sandbox.unveil).reads, artifact), table.concat(assert(with.sandbox.unveil).reads, " "))
  assert(with.runs[artifact] ~= true, "the artifact is read, not run")
  assert(not support.holds(assert(plain.sandbox.unveil).reads, artifact),
    table.concat(assert(plain.sandbox.unveil).reads, " "))
  assert(test_policy.worker(plain, bare) ~= nil) -- checked: compare_disjoint
  assert(test_policy.worker(with, storing) ~= nil) -- checked: compare_disjoint
end
