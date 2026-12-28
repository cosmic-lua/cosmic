local GithubApi = require("internal.ci.github_api")
local GithubApiFake = require("internal.ci.github_api_fake")
local GithubReach = require("internal.ci.github_reach")
local StepFake = require("internal.ci.step_fake")

--- `github-reach` passes at the first answer, and fails where three
--- requests get none.
local function test_reach_fails_where_github_never_answers()
  local asked: mut {string} = {}
  local late = GithubApiFake.new(function(_method: string, path: string): GithubApi.Reply?
    asked[#asked + 1] = path
    return if #asked >= 2 then GithubApiFake.reply('{"resources":{}}') else nil end
  end)
  local step = StepFake.new()
  assert(GithubReach.reach(late.client, step.step) == 0, StepFake.text(step.printed))
  assert(#step.sleeps == 1 and table.concat(late.calls, "|") == "GET rate_limit|GET rate_limit", table.concat(late.calls, "|"))
  local never = GithubApiFake.new(function(_method: string, _path: string): GithubApi.Reply?
    return nil
  end)
  step = StepFake.new()
  assert(GithubReach.reach(never.client, step.step) == 1, StepFake.text(step.printed))
  assert(#step.sleeps == 2 and #never.calls == 3, table.concat(never.calls, "|"))
end
