--- [`ProbeBranches.sweep`] against a fake API.
local GithubApi = require("internal.ci.github_api")
local GithubApiFake = require("internal.ci.github_api_fake")
local ProbeBranches = require("internal.ci.probe_branches")

--- 2026-12-23T12:00:00Z.
local NOW <const> = 1798027200

local LISTING <const> = "GET /git/matching-refs/heads/claude/probe-?per_page=100"

local function refs(names: {string}): GithubApi.Reply
  local out: mut {string} = {}
  for i, name in ipairs(names) do
    out[i] = '{"ref":"' .. name .. '","object":{"sha":"' .. string.rep(tostring(i), 40) .. '","type":"commit"}}'
  end
  return GithubApiFake.reply("[" .. table.concat(out, ",") .. "]")
end

local function pushes_of(name: string): string
  return "GET /activity?per_page=1&ref=refs/heads/claude/" .. name
end

local function pushed(at: string): GithubApi.Reply
  return GithubApiFake.reply('[{"ref":"any","timestamp":"' .. at .. '","activity_type":"push"}]')
end

local function sweep(answers: {string: GithubApi.Reply}): (boolean, string, {string})
  local fake = GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
    return answers[method .. " " .. path]
  end, "repos/o/r")
  local ok, said = pcall(ProbeBranches.sweep, { client = fake.client, repository = "o/r", now = NOW })
  local deletes: mut {string} = {}
  for _, call in ipairs(fake.calls) do
    if call:sub(1, 7) == "DELETE " then deletes[#deletes + 1] = call end
  end
  return ok, tostring(said), deletes
end

local GONE <const> = GithubApiFake.reply("", 204)

local function test_only_a_probe_pushed_over_a_day_ago_is_deleted()
  local ok, said, deletes = sweep({
    [LISTING] = refs({ "refs/heads/claude/probe-old", "refs/heads/claude/probe-new", "refs/heads/claude/probe-silent" }),
    [pushes_of("probe-old")] = pushed("2026-12-22T11:59:59Z"),
    [pushes_of("probe-new")] = pushed("2026-12-22T12:00:00Z"),
    [pushes_of("probe-silent")] = GithubApiFake.reply("[]"),
    ["DELETE /git/refs/heads/claude/probe-old"] = GONE,
  })
  assert(ok and table.concat(deletes, ",") == "DELETE /git/refs/heads/claude/probe-old", said)
  assert(said == "deleted refs/heads/claude/probe-old, which was at " .. string.rep("1", 40) .. "\n" ..
      "kept refs/heads/claude/probe-silent: GitHub does not say when it was pushed", said)
  ok, said = sweep({ [LISTING] = refs({}) })
  assert(ok and said == "no probe branch to delete", said)
end

--- One that GitHub does not delete, or does not tell of, fails the job
--- once the others are done.
local function test_a_refusal_fails_after_the_rest()
  local ok, said, deletes = sweep({
    [LISTING] = refs({ "refs/heads/claude/probe-held", "refs/heads/claude/probe-dark",
      "refs/heads/claude/probe-odd", "refs/heads/claude/probe-old" }),
    [pushes_of("probe-odd")] = GithubApiFake.reply('[{"timestamp":7}]'),
    [pushes_of("probe-held")] = pushed("2026-12-01T00:00:00Z"),
    [pushes_of("probe-old")] = pushed("2026-12-01T00:00:00Z"),
    ["DELETE /git/refs/heads/claude/probe-held"] = GithubApiFake.reply('{"message":"Protected"}', 422),
    ["DELETE /git/refs/heads/claude/probe-old"] = GONE,
  })
  assert(not ok and #deletes == 2, said)
  assert(said:find("probe-held: HTTP 422: Protected", 1, true) ~= nil and said:find("probe-dark: HTTP 404", 1, true) ~= nil and
      said:find("probe-odd: ", 1, true) ~= nil and
      said:find("deleted refs/heads/claude/probe-old", 1, true) ~= nil, said)
end

--- A branch of another name in GitHub's answer stops the job before it
--- deletes any.
local function test_a_branch_that_is_no_probe_is_never_deleted()
  local ok, said, deletes = sweep({
    [LISTING] = refs({ "refs/heads/claude/probe-old", "refs/heads/main" }),
    [pushes_of("probe-old")] = pushed("2026-12-01T00:00:00Z"),
    ["DELETE /git/refs/heads/claude/probe-old"] = GONE,
  })
  assert(not ok and #deletes == 0 and said:find("refs/heads/main, which is not a probe branch", 1, true) ~= nil, said)
end

--- `#` ends a URL's path and `%` starts an escape, so the request for such
--- a name would reach another branch.
local function test_a_name_that_a_url_reads_otherwise_is_kept()
  for _, name in ipairs({ "a#b", "a%62", "x/%2e%2e/%2e%2e/main", "x/y", "a?b", "" }) do
    local ok, said, deletes = sweep({ [LISTING] = refs({ "refs/heads/claude/probe-" .. name }) })
    assert(ok and #deletes == 0 and said:find("kept refs/heads/claude/probe-" .. name .. ": delete it by hand", 1, true) == 1, said)
  end
end

--- One a person deleted meanwhile is no failure.
local function test_a_branch_already_gone_is_no_failure()
  local ok, said = sweep({
    [LISTING] = refs({ "refs/heads/claude/probe-old" }),
    [pushes_of("probe-old")] = pushed("2026-12-01T00:00:00Z"),
    ["DELETE /git/refs/heads/claude/probe-old"] = GithubApiFake.reply('{"message":"Reference does not exist"}', 422),
  })
  assert(ok and said == "no probe branch to delete", said)
end
