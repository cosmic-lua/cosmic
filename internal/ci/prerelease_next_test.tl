local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local GithubApiFake = require("internal.ci.github_api_fake")
local PrereleaseNext = require("internal.ci.prerelease_next")

--- 2026-11-24T12:00:00Z, in seconds since the epoch.
local noon <const> = 1795521600
local tip <const> = string.rep("b", 40)
local older <const> = string.rep("c", 40)

--- The commit of the run `id` where a test names no other.
local function sha_of(id: integer): string
  return string.format("%040x", id)
end

--- A run of ci.yml on main, as the API lists one: `day` and `hour` of its
--- creation, in 2026-11.
local record RunOf
  id: integer
  created: string
  event?: string
  status?: string
  conclusion?: string
  attempt?: integer
  sha?: string
  branch?: string
  path?: string
  repo?: string
  --- The event whose list of runs holds it, where that is not its own.
  listed?: string
end

local function run_json(run: RunOf): string
  local ended = run.conclusion or (if run.status == nil then "success" else nil end)
  return string.format('{"id":%d,"event":"%s","path":"%s","head_branch":"%s","head_sha":"%s",' ..
      '"head_repository":{"full_name":"%s"},"status":"%s","conclusion":%s,"run_attempt":%d,"created_at":"2026-11-%s:00Z"}',
    run.id, run.event or "workflow_dispatch", run.path or ".github/workflows/ci.yml", run.branch or "main",
    run.sha or sha_of(run.id), run.repo or "owner/repo", run.status or "completed",
    if ended == nil then "null" else '"' .. ended .. '"' end, run.attempt or 1, run.created)
end

--- What a test's GitHub holds.
local record World
  runs: {RunOf}
  --- The releases list's JSON, "[]" where nil.
  releases?: string
  --- The body of a GET of a path below the repository, before all else.
  answers?: {string:string}
  --- How main's tip compares with a run's commit, "ahead" where nil.
  main?: string
  --- Whether main never stood at a run's commit, as at one of a pull request's own.
  passed_by?: boolean
  --- How run 7's commit compares with `older`'s, "ahead" where nil. No
  --- other two commits are compared.
  head?: string
  --- The status of a POST, the one GitHub answers it with where nil.
  status?: integer
end

local function fake(world: World): GithubApiFake.Fake
  return GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
    if method ~= "GET" then
      return GithubApiFake.reply("", world.status or if path:find("/dispatches", 1, true) ~= nil then 204 else 201 end)
    end
    local answer = (world.answers or {})[path]
    if answer ~= nil then return GithubApiFake.reply(answer) end
    local event = path:match("^/actions/workflows/ci%.yml/runs%?branch=main&event=([%l_]+)&per_page=20$")
    if event ~= nil then
      local items: mut {string} = {}
      for _, run in ipairs(world.runs) do
        if (run.listed or run.event or "workflow_dispatch") == event then
          items[#items + 1] = run_json(run)
        end
      end
      return GithubApiFake.reply('{"workflow_runs":[' .. table.concat(items, ",") .. "]}")
    end
    local pushed = path:match("^/actions/workflows/ci%.yml/runs%?branch=main&event=push&head_sha=(%x+)&per_page=1$")
    if pushed ~= nil then
      return GithubApiFake.reply('{"workflow_runs":[' ..
          (if world.passed_by == true then "" else run_json({ id = 1, event = "push", created = "24T01:00", sha = pushed }) end) .. "]}")
    end
    if path == "/branches/main" then
      return GithubApiFake.reply('{"name":"main","commit":{"sha":"' .. tip .. '"}}')
    end
    if path == "/releases?per_page=100" then return GithubApiFake.reply(world.releases or "[]") end
    local from, to = path:match("^/compare/(%x+)%.%.%.(%x+)%?per_page=1$")
    if from ~= nil and to == tip then
      return GithubApiFake.reply('{"status":"' .. (world.main or "ahead") .. '"}')
    end
    if from == older and to == sha_of(7) then
      return GithubApiFake.reply('{"status":"' .. (world.head or "ahead") .. '"}')
    end
    if path:find("^/commits/") ~= nil then
      return GithubApiFake.reply('{"commit":{"committer":{"date":"2026-11-23T23:59:59Z"}}}')
    end
    return nil
  end, "repos/owner/repo")
end

--- What one run of the command did.
local record Did
  said: string
  --- What it wrote to the job's outputs, "" where nothing.
  output: string
  --- The requests that change something, each with its body.
  posts: string
end

local function context(client: GithubApi.Client, output: string): PrereleaseNext.Context
  return { client = client, repository = "owner/repo", output = output, now = noon }
end

local function did(tmp: string, world: World): Did
  local made = fake(world)
  local output = tmp .. "/output"
  assert(Fs.write(output, ""))
  local said = PrereleaseNext.next(context(made.client, output))
  local posts: mut {string} = {}
  for i, call in ipairs(made.calls) do
    if call:find("^GET ") == nil then posts[#posts + 1] = call .. " " .. assert(made.bodies[i]) end
  end
  return { said = said, output = (assert(Fs.read(output))), posts = table.concat(posts, "|") }
end

--- The message `next` fails with in `world`, having written nothing out.
local function refused(tmp: string, world: World): string
  local output = tmp .. "/output"
  assert(Fs.write(output, ""))
  local made = fake(world)
  local ok, why = pcall(PrereleaseNext.next, context(made.client, output))
  assert(not ok, "it passed")
  assert(assert(Fs.read(output)) == "", "an output was written")
  assert(PrereleaseNext.command({}, context(made.client, output)) == 1)
  return tostring(why)
end

local function has(text: string, part: string)
  assert(text:find(part, 1, true) ~= nil, "no " .. part .. " in: " .. text)
end

local dispatch <const> = 'POST /actions/workflows/ci.yml/dispatches {"ref":"refs/heads/main"}'
local function rerun(id: integer): string
  return "POST /actions/runs/" .. tostring(id) .. "/rerun-failed-jobs "
end

local green_push <const>: RunOf = { id = 90, event = "push", created = "24T11:50" }
local function release(commit: string, day: string, draft?: boolean): string
  return '{"tag_name":"' .. day .. "-" .. commit .. '","draft":' .. tostring(draft == true) .. ',"published_at":' ..
    (if draft == true then "null" else '"2026-11-24T00:00:00Z"' end) .. "}"
end

--- A full run is started on the branch where none started in six hours,
--- main moved and its newest push run that ended passed.
local function test_a_full_run_is_started_where_none_is_recent(tmp: string)
  local old: RunOf = { id = 7, created = "24T05:59" }
  local due: {string:{RunOf}} = {
    ["none is recent"] = { green_push, old },
    ["there is none"] = { green_push },
    ["one started six hours ago"] = { green_push, { id = 7, created = "24T06:00" } },
    ["a failed one is old"] = { green_push, { id = 7, created = "24T05:59", conclusion = "failure", attempt = 2 } },
    ["the recent one was cancelled"] = { green_push, { id = 8, created = "24T11:00", conclusion = "cancelled" }, old },
    ["the recent one timed out"] = { green_push, { id = 8, created = "24T11:00", conclusion = "timed_out" }, old },
    ["a push still runs"] = { { id = 91, event = "push", created = "24T11:58", status = "in_progress" }, green_push, old },
    ["a push was cancelled"] = { { id = 91, event = "push", created = "24T11:58", conclusion = "cancelled" }, green_push },
    ["a run of another branch is recent"] = { green_push, { id = 8, created = "24T11:00", branch = "Main" } },
  }
  for name, runs in pairs(due) do
    local done = did(tmp, { runs = runs })
    assert(done.posts == dispatch, name .. ": " .. done.said .. ": " .. done.posts)
    has(done.said, "a full run of main is started")
  end
end

local function test_no_full_run_is_started_where_none_is_due(tmp: string)
  local cases: {string:{RunOf}} = {
    ["run 7 of " .. sha_of(7) .. " started 359 minutes ago"] = { green_push, { id = 7, created = "24T06:01" } },
    ["run 8 of " .. sha_of(8) .. " started 60 minutes ago"] = { green_push,
      { id = 8, event = "schedule", created = "24T11:00", conclusion = "failure", attempt = 2 } },
    ["run 6 of " .. sha_of(6) .. " is queued"] = { green_push, { id = 6, created = "24T02:00", status = "queued" } },
    -- An hourly start finds main as it was: a second run of its tip shows nothing.
    ["run 5 of " .. tip .. " tested main's tip"] = { green_push,
      { id = 5, created = "24T01:00", sha = tip, conclusion = "cancelled" } },
    ["main's push run 92 of " .. sha_of(92) .. " ended failure"] = { green_push,
      { id = 92, event = "push", created = "24T11:55", conclusion = "failure" } },
    ["no push run of main has ended"] = {},
  }
  for why, runs in pairs(cases) do
    local done = did(tmp, { runs = runs })
    assert(done.posts == "", why .. ": " .. done.posts)
    has(done.said, "no full run is started: " .. why)
  end
end

--- What jobs of a run say: a failed job, one that timed out from 90 on.
local function jobs_path(id: integer): string
  return "/actions/runs/" .. tostring(id) .. "/jobs?filter=latest&per_page=100"
end
local function jobs_of(...: integer): string
  local items: mut {string} = {}
  for _, job in ipairs({ ... }) do
    items[#items + 1] = '{"id":' .. tostring(job) .. ',"conclusion":"' .. (if job >= 90 then "timed_out" else "failure" end) .. '"}'
  end
  return '{"jobs":[' .. table.concat(items, ",") .. "]}"
end
local function notes_path(job: integer): string
  return "/check-runs/" .. tostring(job) .. "/annotations?per_page=100"
end
local function notes_of(...: string): string
  local items: mut {string} = {}
  for _, message in ipairs({ ... }) do
    items[#items + 1] = '{"annotation_level":"failure","message":"' .. message .. '"}'
  end
  return "[" .. table.concat(items, ",") .. "]"
end

--- The newest full run's first failure runs again, whoever started it, and
--- no other run is started beside it. A second failure, an older run's or
--- one of more than a day ago does not.
local function test_a_failed_first_attempt_is_run_again_once(tmp: string)
  for _, event in ipairs({ "schedule", "workflow_dispatch" }) do
    local done = did(tmp, { runs = { green_push, { id = 7, event = event, created = "24T02:00", conclusion = "failure" },
      { id = 6, created = "24T01:00" } } })
    assert(done.posts == rerun(7), done.posts)
    has(done.said, "run 7 of " .. sha_of(7) .. " failed its first attempt: its failed jobs run again")
  end
  local left: {{RunOf}} = {
    { { id = 7, created = "24T11:00", conclusion = "failure", attempt = 2 } },
    { { id = 8, created = "24T11:00" }, { id = 7, created = "24T10:00", conclusion = "failure" } },
    { { id = 8, created = "24T11:00", conclusion = "cancelled" }, { id = 7, created = "24T10:00", conclusion = "failure" } },
    { { id = 7, created = "23T11:59", conclusion = "failure" } },
  }
  for i, runs in ipairs(left) do
    local done = did(tmp, { runs = runs })
    assert(done.posts == "", tostring(i) .. ": " .. done.posts)
  end
end

--- A first attempt that fails as the last failed full run did (every error
--- it says was said there) is not run again, and a new run is started once
--- one is due; one that says something new, or whose failed job says
--- nothing, is run again.
local function test_a_repeated_failure_is_not_run_again(tmp: string)
  local record Case
    jobs: string
    notes: string
    before: string
    again: boolean
  end
  local cases: {Case} = {
    { jobs = jobs_of(70), notes = notes_of("a", "b"), before = notes_of("b", "a", "c"), again = false },
    { jobs = jobs_of(70), notes = notes_of("new"), before = notes_of("a"), again = true },
    { jobs = jobs_of(70, 90), notes = notes_of("a"), before = notes_of("a"), again = true },
    { jobs = jobs_of(70), notes = notes_of(), before = notes_of("a"), again = true },
    { jobs = jobs_of(70), notes = notes_of("Process completed with exit code 1."),
      before = notes_of("Process completed with exit code 1.", "a"), again = true },
  }
  for i, case in ipairs(cases) do
    local answers: {string:string} = { [jobs_path(7)] = case.jobs, [notes_path(70)] = case.notes,
      [jobs_path(5)] = jobs_of(50), [notes_path(50)] = case.before }
    local done = did(tmp, { answers = answers, runs = { { id = 7, created = "24T06:30", conclusion = "failure" },
      { id = 6, created = "24T04:00" }, { id = 5, created = "22T02:00", conclusion = "failure", attempt = 2 }, green_push } })
    assert(done.posts == (if case.again then rerun(7) else "" end), tostring(i) .. ": " .. done.posts)
    if not case.again then
      has(done.said, "no full run is started")
      done = did(tmp, { answers = answers, runs = { { id = 7, created = "24T05:00", conclusion = "failure" },
        { id = 5, created = "22T02:00", conclusion = "failure", attempt = 2 }, green_push } })
      assert(done.posts == dispatch, done.posts)
    end
  end
end

--- The newest green full run of the last day is written out for `publish`
--- where no published release names its commit, whether or not a run is
--- started too. A draft of it is not a published one.
local function test_a_green_unpublished_run_is_written_out(tmp: string)
  local want = "run_id=7\nhead_sha=" .. sha_of(7) .. "\nrelease=20261123-" .. sha_of(7) .. "\n"
  local others = "," .. release(older, "20261101") .. ',{"tag_name":"vendor-libs-01","draft":false,"published_at":"2026-11-24T00:00:00Z"}'
  local draft = "[" .. release(sha_of(7), "20261123", true) .. others .. "]"
  local runs: {RunOf} = { green_push, { id = 9, created = "24T11:30", status = "in_progress" },
    { id = 8, created = "24T11:00", conclusion = "failure", attempt = 2 },
    { id = 7, event = "schedule", created = "24T05:00", attempt = 2 }, { id = 6, created = "24T04:00" } }
  for _, releases in ipairs({ "[]", draft }) do
    local done = did(tmp, { runs = runs, releases = releases })
    assert(done.output == want, done.output)
    has(done.said, "publish follows")
    assert(done.posts == "", done.posts)
  end
  local both = did(tmp, { runs = { green_push, { id = 7, created = "24T05:00" } } })
  assert(both.output == want and both.posts == dispatch, both.output .. both.posts)
  -- The newest of both events' runs, whichever list it is in.
  for _, event in ipairs({ "schedule", "workflow_dispatch" }) do
    local other = if event == "schedule" then "workflow_dispatch" else "schedule" end
    local newest = did(tmp, { runs = { { id = 7, event = event, created = "24T11:00" }, { id = 6, event = other, created = "24T10:00" } } })
    assert(newest.output == want, newest.output)
  end
  -- Published: nothing, though an older green run is not.
  local done = did(tmp, { runs = runs, releases = "[" .. release(sha_of(7), "20261123") .. others .. "]" })
  assert(done.output == "", done.output)
  has(done.said, "is published")
  -- More than a day old, of a push, or of no green run: nothing.
  local none: {RunOf} = { { id = 7, created = "23T12:00" }, green_push,
    { id = 7, event = "push", listed = "schedule", created = "24T11:00" },
    { id = 7, created = "24T11:00", status = "in_progress", conclusion = "success" }, { id = 7, created = "24T11:00", conclusion = "cancelled" } }
  for _, run in ipairs(none) do
    done = did(tmp, { runs = { run } })
    assert(done.output == "", done.output)
    has(done.said, "nothing to publish")
  end
end

--- A run whose commit main's history does not hold (one dispatched on a
--- tag or a branch named main), of another repository or another workflow
--- or that main holds and never stood at, fails the job, and writes nothing.
local function test_a_run_off_main_is_refused(tmp: string)
  local runs: {RunOf} = { { id = 7, created = "24T11:00" } }
  for _, status in ipairs({ "diverged", "behind" }) do
    has(refused(tmp, { runs = runs, main = status }), "not in main's history")
  end
  has(refused(tmp, { runs = runs, passed_by = true }), "no push moved main to this commit")
  has(refused(tmp, { runs = { { id = 7, created = "24T11:00", repo = "fork/repo" } } }), "is in fork/repo")
  has(refused(tmp, { runs = { { id = 7, created = "24T11:00", path = ".github/workflows/other.yml" } } }), "not of ci.yml")
  has(refused(tmp, { runs = { { id = 7, created = "24T11:00", sha = "main" } } }), "not a commit")
  -- A releases list that is no list says nothing of what is published.
  assert(refused(tmp, { runs = runs, releases = '{"message":"Bad credentials"}' }) ~= "")
end

--- A run of a commit older than a newest release's is skipped with a
--- warning on a line of its own, and writes nothing. A release whose
--- commit GitHub no longer holds is passed over with one.
local function test_a_commit_older_than_the_newest_release_is_skipped(tmp: string)
  local runs: {RunOf} = { { id = 7, created = "24T11:00" } }
  for _, status in ipairs({ "behind", "diverged", "identical" }) do
    local done = did(tmp, { runs = runs, head = status, releases = "[" .. release(older, "20261124") .. "]" })
    assert(done.output == "", done.output)
    has(done.said, "\n::warning::prerelease skipped: run 7 of ")
    has(done.said, "older than a newest release's, " .. older .. " (the commit is " .. status)
  end
  local gone = string.rep("e", 40)
  local made = fake({ runs = runs, releases = "[" .. release(gone, "20261124") .. "]" })
  local send = made.client.send
  made.client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    if request.url:find(gone, 1, true) ~= nil then return GithubApiFake.reply("", 404), "" end
    return send(request)
  end
  local said = PrereleaseNext.next(context(made.client, tmp .. "/gone"))
  has(said, "\n::warning::passed over")
  has(assert(Fs.read(tmp .. "/gone")), "run_id=7\n")
end

--- A refused start or re-run fails the command, naming the status, and
--- keeps no other step from being taken.
local function test_a_refused_request_keeps_no_step_back(tmp: string)
  local output = tmp .. "/output"
  local function fails(world: World): string, string
    assert(Fs.write(output, ""))
    local made = fake(world)
    local ok, why = pcall(PrereleaseNext.next, context(made.client, output))
    assert(not ok, "a refused request passed")
    return tostring(why), table.concat(made.calls, "|")
  end
  local why = fails({ status = 403, runs = { green_push, { id = 7, created = "24T05:00" } } })
  has(why, "dispatching ci.yml on main answered 403")
  has(assert(Fs.read(output)), "run_id=7\n")
  local calls: string
  why, calls = fails({ status = 403, runs = { green_push, { id = 8, created = "24T05:30", conclusion = "failure" },
    { id = 7, created = "24T05:00" } } })
  has(why, "re-running the failed jobs answered 403")
  has(why, "dispatching ci.yml on main answered 403")
  has(calls, "POST /actions/runs/8/rerun-failed-jobs|")
  has(assert(Fs.read(output)), "run_id=7\n")
  assert(PrereleaseNext.command({ "extra" }, context(fake({ runs = {} }).client, output)) == 1)
  assert(PrereleaseNext.command({}, context(fake({ runs = {} }).client, output)) == 0)
end
