--- `cosmic-ci github-reach`: checks whether the pinned driver can reach GitHub's API. ci.yml runs it on pull requests
--- that update the driver pin.
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local GithubApi = require("internal.ci.github_api")
local StepEnv = require("internal.ci.step_env")

local record GithubReach
end

--- Sends up to three requests through `client`, ten seconds apart, and returns 0 if any succeeds, or 1 otherwise.
function GithubReach.reach(client: GithubApi.Client, step: StepEnv.Step): integer
  for try = 1, 3 do
    if try > 1 then step.sleep(10) end
    local answer, why = GithubApi.object(client, "GET", "rate_limit", nil, 30)
    if answer ~= nil then
      step.print("github-reach: GitHub's API responds to the pinned driver")
      return 0
    end
    step.print("lookup failed: " .. why)
  end
  step.print("github-reach: none of the pinned driver's 3 requests to GitHub's API succeeded")
  return 1
end

function GithubReach.command(_argv: {string}): integer
  local env = Env.all()
  local client, why = GithubApi.live(env)
  if client == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "github-reach: " .. why .. "\n")
    return 1
  end
  return GithubReach.reach(client, StepEnv.live(env))
end

return GithubReach
