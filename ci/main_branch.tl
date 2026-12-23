--- Which runs of ci.yml on main are full, for the commands that read
--- main's runs, and what GitHub's API says of the branch main of a repository, for the
--- commands that follow main and those that publish or promote a release:
--- each of the latter takes only a commit in main's history.
local GithubApi = require("ci.github_api")
local Shape = require("cosmic.shape")

local record MainBranch
  --- The events whose runs of ci.yml on main are full: they run every leg
  --- (ci/jobs.tl), so one that passes publishes a prerelease.
  FULL_EVENTS: {string}
end

MainBranch.FULL_EVENTS = { "schedule", "workflow_dispatch" }

--- Whether a run of `event` on main is full ([`MainBranch.FULL_EVENTS`]).
function MainBranch.is_full(event: string): boolean
  for _, each in ipairs(MainBranch.FULL_EVENTS) do
    if each == event then return true end
  end
  return false
end

--- What is read of the branch.
local record Commit
  sha: string
end
local record BranchAnswer
  name: string
  commit: Commit
end
local BRANCH <const> = Shape.record_of("BranchAnswer")

--- What is read of a comparison of two commits.
local record CompareAnswer
  status: string
end
local COMPARE <const> = Shape.record_of("CompareAnswer")

--- Whether `text` is a commit's 40 hex digits.
local function is_commit(text: string): boolean
  return #text == 40 and text:find("^%x+$") ~= nil
end

--- The commit the branch main names in `repository`, read from
--- `branches/main`, which no tag can answer. Raises where GitHub names none.
function MainBranch.tip(client: GithubApi.Client, repository: string): string
  local text = assert(GithubApi.get(client, "repos/" .. repository .. "/branches/main"))
  local branch = assert(BRANCH:decode_into(text))
  assert(branch.name == "main", "branches/main answered " .. branch.name)
  local tip = branch.commit.sha
  assert(is_commit(tip), "branches/main answered no commit: " .. tip)
  return tip
end

--- The commit the branch main names in `repository`, where `sha` is it
--- or one of its ancestors; raises otherwise, naming `named`, the thing
--- whose commit `sha` is, and where GitHub does not answer or holds no
--- commit `sha`. Main is compared by its commit ([`MainBranch.tip`]), so
--- a tag or a branch named main off main's history is refused.
function MainBranch.holding(client: GithubApi.Client, repository: string, sha: string, named: string): string
  assert(is_commit(sha), named .. ": not a commit: " .. sha)
  local tip = MainBranch.tip(client, repository)
  if tip ~= sha then
    local text, why = GithubApi.get(client, "repos/" .. repository .. "/compare/" .. sha .. "..." .. tip .. "?per_page=1")
    assert(text ~= nil, named .. ": GitHub does not compare the commit with main: " .. why)
    local compared = assert(COMPARE:decode_into(text))
    assert(compared.status == "ahead",
      named .. ": the commit is not in main's history (main " .. tip .. " is " .. compared.status .. " of it)")
  end
  return tip
end

return MainBranch
