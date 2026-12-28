local Child = require("cosmic.child")
local ChildPolicy = require("internal.build.child_policy_fixture")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")

local function test_a_refusal_of_the_policy_itself_is_not_the_host_giving_no_sandbox()
  if Sandbox.on_macos() then
    Test.skip("a Seatbelt profile holds a child on macOS, which plans no layers")
  end
  -- `nest` with no isolate file: its remedy names Landlock, as a host's refusal does.
  local layers, why = Child.layers({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = { grants = { { calls = "nest" } } } })
  assert(layers == nil, "a nest with no isolate file was planned")
  local said = tostring(why)
  assert(said:find("sandbox: policy: calls \"nest\" requires isolate \"file\"", 1, true), said)
  assert(said:find("Landlock", 1, true), said)
  assert(not ChildPolicy.unsandboxable(said), said)
end

--- Each is the host's, and a skip for it names what a CI leg promised, so a leg that loses it fails. A Landlock too old
--- for one grant names the version, which no leg promises.
local function test_the_hosts_refusals_are_the_hosts_and_name_what_it_lacks()
  local needs: {string:string} = {
    ["child: start: Landlock is not available here (Function not implemented)"] = "landlock",
    ["child: start: Landlock ABI 9 is needed for a `u` grant (/tmp/s); this kernel gives 8: run a kernel"] = "landlock:9",
    ["child: start: Function not implemented: a policy is held by Landlock and seccomp, which only Linux gives"] = "sandbox",
    ["child: start: this sandbox's user, mount, pid or network namespace was refused (Operation not permitted)"] = "nest",
    ["child: start: this sandbox's root could not be built (Permission denied): it needs mounts in a user namespace of its own"] = "nest",
    ["child: start: an idmapped mount of /tmp/a was refused (Operation not permitted): it needs CAP_SYS_ADMIN here"] = "nest",
    ["child: start: this sandbox's own /proc was refused (Operation not permitted): a user namespace may mount a procfs " ..
      "only where all of it is visible"] = "own_proc",
  }
  for said, need in pairs(needs) do
    assert(ChildPolicy.unsandboxable(said), said)
    assert(ChildPolicy.need(said) == need, said .. ": " .. ChildPolicy.need(said))
  end
end

--- What core/sandbox_root.c says of an errno other than EPERM and EACCES;
--- cosmic/child_policy_isolate_test.tl has a live start's ELOOP.
local function test_a_root_that_fails_by_another_errno_is_not_the_host_giving_no_sandbox()
  local said = "child: start: this sandbox's root could not be built (No such file or directory): a path it binds, or a " ..
    "step of making its mount points, failed (a link beneath a bound path, a name too long, a path that went away " ..
    "since the start began)"
  assert(not ChildPolicy.unsandboxable(said), said)
end
