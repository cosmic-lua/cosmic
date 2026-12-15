--- `cosmic test`'s sandboxed worker (internal/build/test_sandbox.tl) for a module
--- that declares `system`, and a process such a module's test confines
--- (internal.build.confine's `confine`): the cases of
--- internal/build/test_sandbox_test.tl and internal/build/confine_test.tl
--- that look for the system's own paths, which only a worker given them
--- has to give, and so the ones that declare them themselves. The cases
--- that need a file of the host are in
--- internal/build/test_sandbox_system_confined_test.tl and
--- internal/build/test_sandbox_system_hint_test.tl.

local Sandbox = require("cosmic.sandbox")
local Fs = require("cosmic.fs")
local test_inputs = require("internal.build.test_inputs")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local Test = require("cosmic.test")
local support = require("internal.build.test_support_fixture")

--- The system's own paths, which the plan looks for where the host has
--- them, beside what it gives every worker; `nests`, since the plan reads
--- the root a worker's process would confine.
Test.policy{
  profiles = { "system", "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/dev/urandom", letters = "r" }, { calls = "nest" } },
}

--- A worker whose module declares `system` is given the system's own
--- paths by its policy's profile "system", which is no path of its plan.
local function test_a_module_that_declares_system_is_given_the_system_profile(tmp: string)
  local root, scratch = tmp .. "/root", tmp .. "/scratch"
  -- Laid out as internal.build.test_key's `scratch` lays one out.
  for _, dir in ipairs({ root .. "/o", scratch .. "/real" }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.symlink("real", scratch .. "/tmp"))
  assert(Fs.write(root .. "/o/cosmic.db", "x"))
  local inputs: test_inputs.Effective = { files = {}, reads = {}, host = {}, env = {},
    network = {}, tool = false, store = false, system = true }
  local plan = test_sandbox.plan(root, scratch, inputs, {})
  assert(plan.trouble == "", plan.trouble)
  assert(not support.holds(assert(plan.sandbox.unveil).reads, "/usr"))
  local policy = assert(test_policy.worker(plan, inputs))
  assert(support.holds(Sandbox.profiles(policy), "system"))
end
