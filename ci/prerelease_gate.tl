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
--- the newest releases already published (a prerelease, or one promote.yml
--- promoted), those of the two newest tag days: each one's commit is it,
--- or one of its ancestors ([`PrereleaseGate.behind`]).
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
  --- A published release a commit is not ahead of: its commit, and how
  --- the commit compares with it (`behind`, `diverged`).
  record Behind
    commit: string
    status: string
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

--- A dated release: its commit, its tag's day and when it was published.
local record Dated
  commit: string
  day: string
  at: string
end

--- The dated releases published on the first page of the releases list
--- (which lists the newest first) of its two newest tag days, newest
--- first by day and then by the time each was published. Only a tag
--- `<YYYYMMDD>-<commit>` names a release `publish` made (not
--- vendor-libs-*). A tag's day is its commit's committer
--- date, which need not grow along history (a clock off near midnight,
--- a commit made one day and landed the next), so the newest by day is
--- not surely the newest by history: each of the two newest days' counts.
local function newest_published(c: GithubApi.Client, repo: string): {Dated}
  local releases = assert(Shape.decode_into(assert(GithubApi.get(c, repo .. "/releases?per_page=100")), RELEASES))
  local dated: mut {Dated} = {}
  for _, release in ipairs(releases) do
    local day, commit = release.tag_name:match("^(%d%d%d%d%d%d%d%d)%-(%x+)$")
    local at = release.published_at
    if day ~= nil and commit ~= nil and #commit == 40 and commit:find("[A-F]") == nil and
        not release.draft and at ~= nil then
      dated[#dated + 1] = { commit = commit, day = day, at = at }
    end
  end
  table.sort(dated, function(a: Dated, b: Dated): boolean
    if a.day ~= b.day then return a.day > b.day end
    return a.at > b.at
  end)
  local kept: mut {Dated} = {}
  local days = 0
  for _, release in ipairs(dated) do
    local last = kept[#kept]
    if last == nil or last.day ~= release.day then days = days + 1 end
    if days > 2 then break end
    kept[#kept + 1] = release
  end
  return kept
end

--- The newest of the releases of the two newest tag days on the first
--- page of `repository`'s releases list that `head` is neither the commit
--- of nor ahead of, or nil where `head` is no older than each: a build of
--- an older commit is not to be published past a newer one. Raises where
--- GitHub does not answer.
function PrereleaseGate.behind(client: GithubApi.Client, repository: string, head: string): PrereleaseGate.Behind?
  local repo = "repos/" .. repository
  local seen: mut {string:boolean} = {}
  for _, release in ipairs(newest_published(client, repo)) do
    if release.commit ~= head and seen[release.commit] == nil then
      seen[release.commit] = true
      local text = assert(GithubApi.get(client, repo .. "/compare/" .. release.commit .. "..." .. head .. "?per_page=1"))
      local compared = assert(COMPARE:decode_into(text))
      if compared.status ~= "ahead" then
        return { commit = release.commit, status = compared.status }
      end
    end
  end
  return nil
end

--- The commit the branch main names in `repository`, where `sha` is it
--- or one of its ancestors; raises otherwise, naming `named`. The branch
--- is read from `branches/main`, which no tag can answer, and compared
--- by its commit, so a tag or a branch named main off main's history
--- (whose run's `head_branch` is `main` too) is refused.
function PrereleaseGate.in_history(client: GithubApi.Client, repository: string, sha: string, named: string): string
  assert(sha:find("^%x+$") ~= nil and #sha == 40, "HEAD_SHA is not a commit: " .. sha)
  local repo = "repos/" .. repository
  local branch = assert(BRANCH:decode_into((assert(GithubApi.get(client, repo .. "/branches/main")))))
  assert(branch.name == "main", "branches/main answered " .. branch.name)
  local tip = branch.commit.sha
  assert(tip:find("^%x+$") ~= nil and #tip == 40, "branches/main answered no commit: " .. tip)
  if tip ~= sha then
    local text = assert(GithubApi.get(client, repo .. "/compare/" .. sha .. "..." .. tip .. "?per_page=1"))
    local compared = assert(COMPARE:decode_into(text))
    assert(compared.status == "ahead",
      named .. ": the commit is not in main's history (main " .. tip .. " is " .. compared.status .. " of it)")
  end
  return tip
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
  local tip = PrereleaseGate.in_history(c.client, c.repository, c.head_sha, named)
  local behind = PrereleaseGate.behind(c.client, c.repository, c.head_sha)
  if behind ~= nil then
    return "::warning::prerelease skipped: " .. named .. ": the commit is older than a newest release's, " ..
      behind.commit .. " (the commit is " .. behind.status .. " of it); an old run publishes nothing"
  end
  local release = Prerelease.release_name(c.client, c.repository, c.head_sha)
  assert(Fs.append(c.output, "run_id=" .. c.run_id .. "\nhead_sha=" .. c.head_sha .. "\nrelease=" .. release .. "\n"))
  return named .. " is a green full run of a commit in main's history (main is " .. tip ..
    "), no older than the newest releases': publish follows"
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

--- `driver.tl main-history`: holds HEAD_SHA, a commit a workflow_run
--- names as its triggering run's head (a run of a tag named main shows
--- `head_branch` main too), to main's history in REPOSITORY before a job
--- that writes acts on it ([`PrereleaseGate.in_history`]).
function PrereleaseGate.history_command(argv: {string}, client?: GithubApi.Client): integer
  return StepEnv.run_command("main-history", argv, function(): string
    local env = Env.all()
    local repository = StepEnv.required(env, "REPOSITORY")
    local sha = StepEnv.required(env, "HEAD_SHA")
    local tip = PrereleaseGate.in_history(client or assert(GithubApi.live(env)), repository, sha, sha)
    return sha .. " is in main's history (main is " .. tip .. ")"
  end)
end

--- `driver.tl prerelease-gate`.
function PrereleaseGate.command(argv: {string}, context?: PrereleaseGate.Context): integer
  return StepEnv.run_command("prerelease-gate", argv, function(): string
    return PrereleaseGate.gate(context or PrereleaseGate.context(Env.all()))
  end)
end

return PrereleaseGate
