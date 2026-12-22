--- The worker set of the tests that run `cosmic agent worker` of the program under test. Test support.

local Test = require("cosmic.test")
local Worker = require("cosmic.agent.worker")

local record agent_worker_fixture
end

--- A set whose worker is `cosmic agent worker` of this program, as the agent starts it. Its first snippet ends in about
--- 60 ms; a child of a test module ([`internal.build.test_child`]) took 1.3 s, checking its `-e` chunk and loading the
--- module first.
function agent_worker_fixture.set(): Worker.Set
  local started = Test.cosmic({ "agent", "worker" }, { env = Test.environment(), timeout_ns = -1 })
  return Worker.new(started.argv, started.options)
end

return agent_worker_fixture
