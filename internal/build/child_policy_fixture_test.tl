local Child = require("cosmic.child")
local ChildPolicy = require("internal.build.child_policy_fixture")
local Failure = require("cosmic.failure")
local Sandbox = require("cosmic.sandbox")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local function test_a_refusal_of_the_policy_itself_is_not_the_host_giving_no_sandbox()
  if Sandbox.on_macos() then
    Test.skip("a Seatbelt profile holds a child on macOS, which plans no layers")
  end
  -- `nest` with no isolate file: its remedy names Landlock, as a host's refusal does.
  local layers, why = Child.layers({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = { grants = { { calls = "nest" } } } })
  assert(layers == nil, "a nest with no isolate file was planned")
  local said = tostring(why)
  assert(said:find("sandbox: policy: calls \"nest\" needs isolate \"file\"", 1, true), said)
  assert(said:find("Landlock", 1, true), said)
  assert(not ChildPolicy.unsandboxable(said), said)
end

local function test_the_hosts_refusals_are_still_the_hosts()
  for _, said in ipairs({
      "child: start: sandbox: Landlock is not available here (Function not implemented)",
      "child: start: sandbox: this sandbox's user, mount, pid or network namespace was refused (Operation not permitted)",
      "child: start: sandbox: this sandbox's root could not be built (Permission denied)",
      "child: start: sandbox: this sandbox's root could not be built (Operation not permitted)",
  }) do
    assert(ChildPolicy.unsandboxable(said), said)
  end
end

local function test_a_root_that_fails_by_another_errno_is_not_the_host_giving_no_sandbox()
  for _, errno in ipairs({ sys.ENOENT, sys.ELOOP, sys.ENOTDIR }) do
    local said = "child: start: sandbox: this sandbox's root could not be built (" .. tostring(Failure.system(errno)) ..
      "): a path it binds, or a step of making its mount points, failed"
    assert(not ChildPolicy.unsandboxable(said), said)
  end
end
