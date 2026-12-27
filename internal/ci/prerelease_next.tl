--- What prerelease.yml's `next` job does each hour and after each run of
--- ci on main (`cosmic-ci prerelease-next`). It takes no event's word: it
--- reads main's newest runs, main's tip and the newest releases, so an
--- event GitHub never sends (a run the job's own token started or re-ran
--- fires none when it ends), one that comes late and two at once all lead
--- to the same step. Only a full run ([`MainBranch.FULL_EVENTS`]) tests all
--- four legs and is published, so it does what applies:
---
--- - the newest full run's first attempt failed: it re-runs the failed
---   jobs once, so one flaky test does not cost the prerelease. Not where
---   every failure was the newest earlier failed full run's too
---   ([`repeats`]): that one fails the same way each time;
--- - no jobs were re-run, no full run goes on or started in the last `window` seconds,
---   main's tip has had none, and main's newest push run passed: it starts
---   one, so a prerelease follows main within hours;
--- - the newest green full run is not published: it holds the run to main
---   ([`held`]) and writes `run_id`, `head_sha` and `release` (the name the
---   commit is released under, for the step that stages it and holds no
---   token) to $GITHUB_OUTPUT, which `publish` publishes from.
---
--- Nothing older than a day is re-run or published.
---
--- It reads REPOSITORY and GITHUB_OUTPUT from its environment, with the
--- client GH_TOKEN makes. A missing input, a request GitHub refuses or
--- one that gets no response fails the job.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local FailedJobs = require("internal.ci.failed_jobs")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local MainBranch = require("internal.ci.main_branch")
local Prerelease = require("internal.ci.prerelease")
local Report = require("internal.ci.report")
local Shape = require("cosmic.shape")
local StepEnv = require("internal.ci.step_env")
local String = require("cosmic.string")

local record PrereleaseNext
  --- What `next` needs to look at main and act on it.
  record Context
    client: GithubApi.Client
    repository: string
    --- The file the job's outputs go to.
    output: string
    --- The time, in seconds since the epoch.
    now: integer
  end
end

--- What is read of a run in a `.../runs` response.
local record Repo
  full_name: string
end
local record RunItem
  id: integer
  event: string
  path: string
  head_branch: string
  head_sha: string
  head_repository: Repo
  status: string
  conclusion?: string
  run_attempt: integer
  created_at: string
end
local record RunsAnswer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")

--- Six hours: at most four full runs a day are started here, beside the
--- daily one.
local window <const> = 6 * 3600

--- How old a run may be that is re-run or published, in seconds.
local horizon <const> = 24 * 3600

--- When `run` was created, in seconds since the epoch.
local function created(run: RunItem): integer
  return (assert(Report.seconds_of(run.created_at), "run " .. tostring(run.id) .. " was created at no time"))
end

--- Main's newest runs of ci.yml that `event` started, newest first.
local function runs_of(c: PrereleaseNext.Context, event: string): {RunItem}
  local text = assert(GithubApi.get(c.client, "repos/" .. c.repository ..
      "/actions/workflows/ci.yml/runs?branch=main&event=" .. event .. "&per_page=20"))
  local runs: mut {RunItem} = {}
  for _, run in ipairs(assert(RUNS:decode_into(text)).workflow_runs) do
    if run.head_branch == "main" and run.event == event then runs[#runs + 1] = run end
  end
  table.sort(runs, function(a: RunItem, b: RunItem): boolean return created(a) > created(b) end)
  return runs
end

--- Main's newest full runs, newest first.
local function full_runs(c: PrereleaseNext.Context): {RunItem}
  local runs: mut {RunItem} = {}
  for _, event in ipairs(MainBranch.FULL_EVENTS) do
    for _, run in ipairs(runs_of(c, event)) do
      runs[#runs + 1] = run
    end
  end
  table.sort(runs, function(a: RunItem, b: RunItem): boolean return created(a) > created(b) end)
  return runs
end

--- `run`, for the log.
local function named(run: RunItem): string
  return "run " .. tostring(run.id) .. " of " .. run.head_sha
end

--- Whether the failure of `full[1]` is one the next failed run of `full`
--- had: each of its failed jobs says what failed, and all of it was said
--- there too. False where there is no such run or a failed job said nothing.
local function repeats(c: PrereleaseNext.Context, full: {RunItem}): boolean
  for i, earlier in ipairs(full) do
    if i > 1 and earlier.conclusion == "failure" then
      local failed = FailedJobs.of(c.client, c.repository, assert(full[1]).id)
      if failed.bare or next(failed.messages) == nil then return false end
      local before = FailedJobs.of(c.client, c.repository, earlier.id).messages
      for message in pairs(failed.messages) do
        if before[message] ~= true then return false end
      end
      return true
    end
  end
  return false
end

--- Why no full run is started now, or nil where one is due. A failed one
--- keeps another from starting for the window too: only a full run tests
--- macOS, so a break there leaves every push green, and a run started
--- after each would fail the same way. One that was cancelled or timed out
--- does not, but main's tip gets no second run by itself: a run somebody
--- cancelled stays cancelled until main moves.
local function not_due(c: PrereleaseNext.Context, full: {RunItem}): string?
  local tip = MainBranch.tip(c.client, c.repository)
  for _, run in ipairs(full) do
    if run.status ~= "completed" then return named(run) .. " is " .. run.status end
    if run.head_sha == tip then return named(run) .. " tested main's tip" end
    local age = c.now - created(run)
    if run.conclusion ~= "cancelled" and run.conclusion ~= "timed_out" and age < window then
      return named(run) .. " started " .. String.counted(age // 60, "minute") .. " ago"
    end
  end
  for _, run in ipairs(runs_of(c, "push")) do
    if run.status == "completed" and run.conclusion ~= "cancelled" then
      if run.conclusion == "success" then return nil end
      return "main's push " .. named(run) .. " ended " .. (run.conclusion or "none")
    end
  end
  return "no push run of main has ended"
end

--- Re-runs the newest full run's failed jobs where that is due, and says
--- so; "" where it is not.
local function retried(c: PrereleaseNext.Context, full: {RunItem}): string
  local newest = full[1]
  if newest == nil or newest.conclusion ~= "failure" or newest.run_attempt ~= 1 or c.now - created(newest) >= horizon or
      repeats(c, full) then
    return ""
  end
  local reply = assert(GithubApi.request(c.client, "POST", "repos/" .. c.repository .. "/actions/runs/" ..
      tostring(newest.id) .. "/rerun-failed-jobs"))
  assert(reply.status == 201, "re-running the failed jobs answered " .. tostring(reply.status) .. ": " .. reply.body)
  return named(newest) .. " failed its first attempt: its failed jobs run again"
end

--- Starts a full run of main where one is due, and says what it did.
local function started(c: PrereleaseNext.Context, full: {RunItem}): string
  local why = not_due(c, full)
  if why ~= nil then return "no full run is started: " .. why end
  -- The full ref: a tag named main would answer the short name.
  local reply = assert(GithubApi.request(c.client, "POST", "repos/" .. c.repository .. "/actions/workflows/ci.yml/dispatches",
    { ref = "refs/heads/main" }))
  assert(reply.status == 204, "dispatching ci.yml on main answered " .. tostring(reply.status) .. ": " .. reply.body)
  return "a full run of main is started"
end

--- Holds `run`, a green full run, to the branch main, and writes it out
--- for `publish`; says what it found. A run's `head_branch` is the name of
--- the ref it ran on, so a run dispatched on a tag named `main` shows
--- `main` too, and `publish` would then run that tag's internal/ci/ with a write
--- token, and `attest` sign its products as main's: so the run's commit is
--- held to the history of the branch ([`MainBranch.holding`]), and a commit
--- off it raises. That history holds the commits of each pull request too,
--- which passed no train alone, so a push must have moved main to this one.
---
--- An old full run, re-run until it passed, would pass that, and an old,
--- perhaps vulnerable build would be published again, which promote.yml
--- could make the latest release. So the commit is held, too, to no older
--- than the newest releases already published ([`Prerelease.behind`]). One
--- that is older is skipped with a warning, not refused. `publish` checks
--- this again just before it un-drafts.
local function held(c: PrereleaseNext.Context, run: RunItem): string
  assert(run.head_repository.full_name == c.repository,
    named(run) .. ": the run's head is in " .. run.head_repository.full_name .. ", not " .. c.repository)
  assert(run.path == ".github/workflows/ci.yml", named(run) .. ": a run of " .. run.path .. ", not of ci.yml")
  local tip = MainBranch.holding(c.client, c.repository, run.head_sha, named(run))
  local pushes = assert(GithubApi.get(c.client, "repos/" .. c.repository ..
      "/actions/workflows/ci.yml/runs?branch=main&event=push&head_sha=" .. run.head_sha .. "&per_page=1"))
  local push = assert(RUNS:decode_into(pushes)).workflow_runs[1]
  assert(push ~= nil and push.head_sha == run.head_sha, named(run) .. ": no push moved main to this commit")
  local newest = Prerelease.behind(c.client, c.repository, run.head_sha)
  local behind = newest.behind
  if behind ~= nil then
    return "::warning::prerelease skipped: " .. named(run) .. ": the commit is older than a newest release's, " ..
      behind.commit .. " (the commit is " .. behind.status .. " of it); an old run publishes nothing"
  end
  local release = Prerelease.release_name(c.client, c.repository, run.head_sha)
  assert(Fs.append(c.output, "run_id=" .. tostring(run.id) .. "\nhead_sha=" .. run.head_sha .. "\nrelease=" .. release .. "\n"))
  return named(run) .. " is a green full run of a commit in main's history (main is " .. tip ..
    "), no older than the newest releases': publish follows" .. Prerelease.passed_over(newest.gone)
end

--- Names the newest green full run of the last day for `publish`, where
--- its commit is not published, and says so.
local function published(c: PrereleaseNext.Context, full: {RunItem}): string
  for _, run in ipairs(full) do
    if c.now - created(run) >= horizon then break end
    if run.status == "completed" and run.conclusion == "success" then
      if Prerelease.is_published(c.client, c.repository, run.head_sha) then
        return named(run) .. ", the newest green full run, is published"
      end
      return held(c, run)
    end
  end
  return "no full run of the last day passed: nothing to publish"
end

--- Does what is due next, and says what it did, for the log. Each step is
--- taken whether or not one before it failed, since the same request may
--- be refused each hour; then `next` raises, saying what each did.
function PrereleaseNext.next(c: PrereleaseNext.Context): string
  local full = full_runs(c)
  local said: mut {string} = {}
  local failed = false
  local function step(act: function(c: PrereleaseNext.Context, full: {RunItem}): string): string
    local ok, answer = pcall(act, c, full)
    local line = tostring(answer)
    failed = failed or not ok
    if line ~= "" then said[#said + 1] = line end
    return if ok then line else "" end
  end
  if step(retried) == "" then step(started) end
  step(published)
  local all = table.concat(said, "\n")
  if failed then error(all, 0) end
  return all
end

--- The context the job's environment `env` gives.
function PrereleaseNext.context(env: {string:string}): PrereleaseNext.Context
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    output = StepEnv.required(env, "GITHUB_OUTPUT"),
    now = Clock.now_ns() // 1000000000,
  }
end

--- `cosmic-ci prerelease-next`.
function PrereleaseNext.command(argv: {string}, context?: PrereleaseNext.Context): integer
  return StepEnv.run_command("prerelease-next", argv, function(): string
    return PrereleaseNext.next(context or PrereleaseNext.context(Env.all()))
  end)
end

return PrereleaseNext
