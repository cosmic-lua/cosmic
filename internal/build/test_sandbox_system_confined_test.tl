--- A process a test confines (internal.build.confine's `confine`) is given the system's
--- own paths, which only a worker given them has to give: the case of
--- internal/build/test_sandbox_test.tl and internal/build/confine_test.tl that looks for
--- /usr, and so declares the profile "system" itself. It needs a host with
--- a /usr (`requires`): /usr/bin/env stands for it, a directory being no
--- file a policy grants.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local confine = require("internal.build.confine")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")
local support = require("internal.build.test_support_fixture")
local Test = require("cosmic.test")

--- The system's own paths; `nests`, since a process it confines has a
--- root of its own; and `tool`: a process confined is given the program,
--- and the case starts it.
Test.policy{
  profiles = { "system", "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "/dev/urandom", letters = "r" },
    { path = "/usr/bin/env", letters = "r" }, { calls = "nest" } },
  requires = { "path:/usr/bin/env" },
}

--- A process a test confines is given the system's own paths beside
--- what the test declared, where its worker has them -- here, since this
--- module declares `system`. Where the kernel cannot confine it, it runs
--- unconfined, and sees /usr all the same.
local function test_a_confined_process_is_given_the_system_s_paths(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake"))
  local own = tmp .. "/own"
  assert(Fs.mkdirs(own))
  local code: support.Cell<integer> = {}
  local ran = confine.call(function() -- checked: not_assignable
    confine.confine({ reads = { probe } })
    local r = assert(Child.run({ probe, "present-or-3", "/usr" }, { timeout_ns = Child.FOREVER, env = {} }))
    confine.confine(nil)
    code.value = r.code
  end, nil, { own })
  assert(ran.ok, tostring(ran.produced))
  assert(code.value == 0, "the process did not see /usr: " .. tostring(code.value))
end
