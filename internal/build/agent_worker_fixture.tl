--- The worker set of the tests that run `cosmic agent worker` of the program under test. Test support.

local Test = require("cosmic.test")
local Worker = require("cosmic.agent.worker")

local record agent_worker_fixture
end

--- Returns a worker set that runs `cosmic agent worker` of this program, as the agent starts it. Its first snippet
--- finishes in about 60 ms. By contrast, a child of a test module ([`internal.build.test_child`]) takes 1.3 s because
--- it checks its `-e` chunk and loads the module first.
function agent_worker_fixture.set(): Worker.Set
  local started = Test.cosmic({ "agent", "worker" }, { env = Test.environment(), timeout_ns = -1 })
  return Worker.new(started.argv, started.options)
end

return agent_worker_fixture
