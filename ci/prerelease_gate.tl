--- What prerelease.yml's `gate` job does before `publish` checks out
--- the commit it would publish (`driver.tl prerelease-gate`). It runs
--- main's own ci/, and holds the run `publish` would publish from to the
--- branch main, not to a name: a run's `head_branch` is the name of the
--- ref it ran on, so a run dispatched on a tag named `main` shows
--- `main` too, and `publish` would then run that tag's ci/ with a
--- write token, and `attest` would sign its products as main's. So the
--- gate reads the run back from the API, holds it to a green full run
--- (schedule or workflow_dispatch) of this repository whose head is the
--- commit asked for, and holds that commit to the history of the branch
--- main: the commit the branch names (read from `branches/main`, which
--- no tag can answer), or one of its ancestors. Only then does it write
--- `run_id`, `head_sha` and `release` (the name the commit is released
--- under, for the step that stages it and holds no token) to
--- $GITHUB_OUTPUT, for `publish`; otherwise
--- it fails, and nothing is published.
---
--- A re-run of an old full run would pass all that: its commit is an
--- ancestor of main. So the gate holds the commit, too, to no older than
--- the newest release already published (a prerelease, or one promote.yml
--- promoted): that release's commit is it, or one of its ancestors.
--- Otherwise an old, perhaps vulnerable build would be published again,
--- and, of the newest release's day, promote.yml would make it the
--- latest release. Such a run is skipped, not failed: it writes no
--- outputs, so `publish` does not start, and says so in a warning, as
--- a run `sweep` named before a newer commit was published is no fault.
---
--- It reads REPOSITORY, RUN_ID, HEAD_SHA and GITHUB_OUTPUT from its
--- environment, with the client GH_TOKEN makes. A missing input, a
--- request GitHub refuses or one that gets no response fails the job.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Prerelease = require("ci.prerelease")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record PrereleaseGate
  --- What `gate` needs to hold the run to main.
  record Context
    client: GithubApi.Client
    repository: string
    --- The run `publish` would publish from, and its head commit.
    run_id: string
    head_sha: string
    --- The file the job's outputs go to.
    output: string
  end
end

--- What the gate reads of a run.
local record Repo
  full_name: string
end
local record RunAnswer
  id: integer
  event: string
  path: string
  head_branch: string
  status: string
  conclusion?: string
  head_sha: string
  head_repository: Repo
end
local RUN <const> = Shape.record_of("RunAnswer")

--- What the gate reads of the branch main.
local record Commit
  sha: string
end
local record BranchAnswer
  name: string
  commit: Commit
end
local BRANCH <const> = Shape.record_of("BranchAnswer")

--- What the gate reads of a comparison of two commits.
local record CompareAnswer
  status: string
end
local COMPARE <const> = Shape.record_of("CompareAnswer")

--- What the gate reads of a release in the releases list.
local record ReleaseItem
  tag_name: string
  draft: boolean
  published_at?: string
end
local RELEASES <const> = Shape.list(Shape.record_of("ReleaseItem").spec)

--- The commit of the newest published release on the first page of the
--- releases list (which lists the newest first), by its tag's day and
--- then the time it was published; nil where there is none. Only a tag
--- `<YYYYMMDD>-<commit>` names a release `publish` made (not
--- vendor-libs-*, nor next-*).
local function newest_published(c: PrereleaseGate.Context, repo: string): string?
  local releases = assert(Shape.decode_into(assert(GithubApi.get(c.client, repo .. "/releases?per_page=100")), RELEASES))
  local best_commit, best_day, best_at: string?, string, string = nil, "", ""
  for _, release in ipairs(releases) do
    local day, commit = release.tag_name:match("^(%d%d%d%d%d%d%d%d)%-(%x+)$")
    local at = release.published_at
    if day ~= nil and commit ~= nil and #commit == 40 and commit:find("[A-F]") == nil and
        not release.draft and at ~= nil and
        (day > best_day or (day == best_day and at > best_at)) then
      best_commit, best_day, best_at = commit, day, at
    end
  end
  return best_commit
end

--- The runs that test all four legs and so publish a prerelease.
local full_events <const>: {string:boolean} = { schedule = true, workflow_dispatch = true }

--- Holds `c`'s run to a green full run of main's history, and says what
--- it found, for the log; raises naming what fails.
function PrereleaseGate.gate(c: PrereleaseGate.Context): string
  assert(c.run_id:find("^%d+$") ~= nil, "RUN_ID is not a run id: " .. c.run_id)
  assert(c.head_sha:find("^%x+$") ~= nil and #c.head_sha == 40, "HEAD_SHA is not a commit: " .. c.head_sha)
  local repo = "repos/" .. c.repository
  local run = assert(RUN:decode_into((assert(GithubApi.get(c.client, repo .. "/actions/runs/" .. c.run_id)))))
  local named = "run " .. c.run_id .. " of " .. c.head_sha
  assert(tostring(run.id) == c.run_id, named .. ": GitHub answered run " .. tostring(run.id))
  assert(run.head_sha == c.head_sha, named .. ": the run's head is " .. run.head_sha)
  assert(run.head_repository.full_name == c.repository,
    named .. ": the run's head is in " .. run.head_repository.full_name .. ", not " .. c.repository)
  assert(run.path == ".github/workflows/ci.yml", named .. ": a run of " .. run.path .. ", not of ci.yml")
  assert(run.head_branch == "main", named .. ": a run of " .. run.head_branch .. ", not of main")
  assert(full_events[run.event] == true, named .. ": a " .. run.event .. " run, not a full run, publishes nothing")
  assert(run.status == "completed" and run.conclusion == "success",
    named .. ": the run is " .. run.status .. " " .. (run.conclusion or "") .. ", not a green one")
  local branch = assert(BRANCH:decode_into((assert(GithubApi.get(c.client, repo .. "/branches/main")))))
  assert(branch.name == "main", "branches/main answered " .. branch.name)
  local tip = branch.commit.sha
  assert(tip:find("^%x+$") ~= nil and #tip == 40, "branches/main answered no commit: " .. tip)
  if tip ~= c.head_sha then
    local text = assert(GithubApi.get(c.client, repo .. "/compare/" .. c.head_sha .. "..." .. tip .. "?per_page=1"))
    local compared = assert(COMPARE:decode_into(text))
    assert(compared.status == "ahead",
      named .. ": the commit is not in main's history (main " .. tip .. " is " .. compared.status .. " of it)")
  end
  local newest = newest_published(c, repo)
  if newest ~= nil and newest ~= c.head_sha then
    local text = assert(GithubApi.get(c.client, repo .. "/compare/" .. newest .. "..." .. c.head_sha .. "?per_page=1"))
    local compared = assert(COMPARE:decode_into(text))
    if compared.status ~= "ahead" then
      return "::warning::prerelease skipped: " .. named .. ": the commit is older than the newest release's, " ..
        newest .. " (the commit is " .. compared.status .. " of it); an old run publishes nothing"
    end
  end
  local release = Prerelease.release_name(c.client, c.repository, c.head_sha)
  assert(Fs.append(c.output, "run_id=" .. c.run_id .. "\nhead_sha=" .. c.head_sha .. "\nrelease=" .. release .. "\n"))
  return named .. " is a green full run of a commit in main's history (main is " .. tip ..
    "), no older than the newest release's: publish follows"
end

--- The context the job's environment `env` gives.
function PrereleaseGate.context(env: {string:string}): PrereleaseGate.Context
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    run_id = StepEnv.required(env, "RUN_ID"),
    head_sha = StepEnv.required(env, "HEAD_SHA"),
    output = StepEnv.required(env, "GITHUB_OUTPUT"),
  }
end

--- `driver.tl prerelease-gate`.
function PrereleaseGate.command(argv: {string}, context?: PrereleaseGate.Context): integer
  return StepEnv.run_command("prerelease-gate", argv, function(): string
    return PrereleaseGate.gate(context or PrereleaseGate.context(Env.all()))
  end)
end

return PrereleaseGate
