--- Ending a sandboxed worker also ends an orphan it left in another group.

local Fake = require("cosmic.fake")
local Test = require("cosmic.test")
local fixture = require("internal.build.test_isolation_fixture")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_SANDBOX", "COSMIC_TEST_SANDBOX" },
  requires = { "sandbox", "path:/proc/thread-self/children" },
}

local function test_a_sandboxed_hung_workers_orphan_is_ended(tmp: string)
  local probe = assert(Fake.build(tmp .. "/fake", fixture.FAKE))
  fixture.hung_runs(tmp, probe, true)
end
