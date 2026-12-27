--- `cosmic-ci runs`: CI's runs created in the last days as CSV, newest
--- first, one line each: what a question about many runs (how long, how
--- many, which failed) is asked of with `cosmic sql`, where GitHub's own
--- lists are some 12 KB a run. The columns are [`Runs.COLUMNS`]. Of a run
--- that was run again only the last attempt is told: `seconds` is its time,
--- from its start to the run's last change, which for a completed run is
--- its end. With `--jobs`, at one request a run, a completed run also names
--- the slowest platform job that attempt ran, and the jobs that failed,
--- joined by ";", those it kept from the attempt before among them.
---
--- For a person, with gh: `export GH_TOKEN=$(gh auth token)`. It reads
--- GITHUB_REPOSITORY (else cosmic-lua/cosmic) and GITHUB_API_URL too.
local Clock = require("cosmic.clock")
local Csv = require("cosmic.csv")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local GithubApi = require("internal.ci.github_api")
local Report = require("internal.ci.report")
local Shape = require("cosmic.shape")
local Time = require("cosmic.time")
local Url = require("cosmic.url")

local record Runs
  record Options
    days: integer
    event?: string
    branch?: string
    workflow: string
    repository: string
    jobs: boolean
    client: GithubApi.Client
    --- The time, in nanoseconds since the epoch.
    now_ns: integer
  end
  --- The outcome of `cosmic-ci runs`: the exit status, and what it says on standard output and on standard error.
  record Answer
    code: integer
    out: string
    err: string
  end
  --- The columns of every run.
  COLUMNS: {string}
  --- Those `--jobs` adds.
  JOB_COLUMNS: {string}
end

Runs.COLUMNS = { "id", "event", "branch", "sha", "attempt", "conclusion", "created", "started", "ended", "seconds" }
Runs.JOB_COLUMNS = { "slowest", "slowest_seconds", "failed" }

--- What is read of a run.
local record RunItem
  id: integer
  event: string
  head_branch?: string
  head_sha: string
  run_attempt?: integer
  status: string
  conclusion?: string
  created_at: string
  run_started_at?: string
  updated_at: string
end
local record RunsAnswer
  total_count: integer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")

--- What is read of a job.
local record JobItem
  name: string
  conclusion?: string
  started_at?: string
  completed_at?: string
end
local record JobsAnswer
  jobs: {JobItem}
end
local JOBS <const> = Shape.record_of("JobsAnswer")

--- How long the pages of one day's runs may take, in seconds.
local LISTING <const> = 300

function Runs.spec(): {string:boolean | Flags.Option}
  return {
    ["--days"] = { value = "n", about = "how many days back, today (UTC) the first (1 to 90; 1)" },
    ["--event"] = { value = "event", about = "only the runs of one event (push, pull_request, schedule, ...)" },
    ["--branch"] = { value = "branch", about = "only the runs of one branch" },
    ["--workflow"] = { value = "file", about = "the workflow whose runs to list (ci.yml)" },
    ["--jobs"] = { about = "also name each run's slowest and failed jobs, at one request a run" },
  }
end

--- The runs created on `day` (UTC, `2026-12-22`). Raises where GitHub gives fewer
--- than it counts: it lists 1000 of a query at most.
local function runs_of(o: Runs.Options, day: string): {RunItem}
  local query = "per_page=100&created=" .. day
  local event, branch = o.event, o.branch
  if event ~= nil then query = query .. "&event=" .. event end
  if branch ~= nil then query = query .. "&branch=" .. Url.escape(branch) end
  local pages, why = GithubApi.pages(o.client, "repos/" .. o.repository .. "/actions/workflows/" .. o.workflow ..
      "/runs?" .. query, LISTING)
  if pages == nil then error(why, 0) end
  local found: mut {RunItem} = {}
  local seen: mut {integer:boolean} = {}
  local counted = 0
  for number, page in ipairs(pages) do
    local answer = assert(RUNS:decode_into(page))
    -- The first page's count: a run that starts while the rest are asked for
    -- is counted by them and is on none.
    if number == 1 then counted = answer.total_count end
    for _, run in ipairs(answer.workflow_runs) do
      -- A run that starts between two pages moves the last of one to the next.
      if seen[run.id] == nil then
        seen[run.id] = true
        found[#found + 1] = run
      end
    end
  end
  if #found < counted then
    error(("GitHub lists %d of the %d runs of %s; narrow them with --event or --branch"):format(#found, counted, day), 0)
  end
  return found
end

local function count_text(count: integer?): string
  return if count == nil then "" else tostring(count) end
end

--- The fields of `run` that `--jobs` adds.
local function job_fields(o: Runs.Options, run: RunItem): {string}
  if run.status ~= "completed" then return { "", "", "" } end
  local text, why = GithubApi.get(o.client, "repos/" .. o.repository .. "/actions/runs/" .. tostring(run.id) ..
      "/jobs?per_page=100")
  if text == nil then error(why, 0) end
  local from = Report.seconds_of(run.run_started_at) or 0
  local slowest_name, slowest_seconds = "", 0
  local failed: mut {string} = {}
  for _, job in ipairs(assert(JOBS:decode_into(text)).jobs) do
    local started, ended = Report.seconds_of(job.started_at), Report.seconds_of(job.completed_at)
    -- A job from before the attempt is one it kept.
    if started ~= nil and ended ~= nil and started >= from and job.conclusion ~= "skipped" and Report.is_platform_job(job.name) and
        (slowest_name == "" or ended - started > slowest_seconds) then
      slowest_name, slowest_seconds = job.name, ended - started
    end
    if job.conclusion == "failure" or job.conclusion == "timed_out" then
      failed[#failed + 1] = job.name
    end
  end
  return { slowest_name, if slowest_name == "" then "" else tostring(slowest_seconds) end, table.concat(failed, ";") }
end

--- The CSV `o` asks for. Raises where GitHub refuses a request.
function Runs.csv(o: Runs.Options): string
  local header: mut {string} = {}
  for _, column in ipairs(Runs.COLUMNS) do
    header[#header + 1] = column
  end
  if o.jobs then
    for _, column in ipairs(Runs.JOB_COLUMNS) do
      header[#header + 1] = column
    end
  end
  local rows: mut {{string}} = { header }
  for back = 0, o.days - 1 do
    local day = Time.format_rfc3339(o.now_ns - back * Clock.seconds(24 * 3600)):sub(1, 10)
    for _, run in ipairs(runs_of(o, day)) do
      local started = run.run_started_at or run.created_at
      local ended = if run.status == "completed" then run.updated_at else "" end
      local from, to = Report.seconds_of(started), Report.seconds_of(ended)
      local seconds = if from ~= nil and to ~= nil then to - from else nil end
      local row: mut {string} = { tostring(run.id), run.event, run.head_branch or "", run.head_sha,
        count_text(run.run_attempt), run.conclusion or run.status, run.created_at, started, ended, count_text(seconds) }
      if o.jobs then
        for _, field in ipairs(job_fields(o, run)) do
          row[#row + 1] = field
        end
      end
      rows[#rows + 1] = row
    end
  end
  return Csv.encode(rows)
end

--- The outcome of `cosmic-ci runs` for `got`, its line, in `env`, its
--- environment, at `now_ns`: the status, 0 with the CSV, 2 for a line it
--- cannot read, 1 where there is no token or GitHub failed. `client` stands
--- in for the live one `env` makes.
function Runs.answer(got: Flags.Parsed, env: {string:string}, now_ns: integer, client?: GithubApi.Client): Runs.Answer
  local function refuse(code: integer, why: string): Runs.Answer
    return { code = code, out = "", err = "cosmic-ci runs: " .. why .. "\n" }
  end
  if #got.words > 0 then return refuse(2, "takes no words: " .. got.words[1]!) end
  local days = math.tointeger(tonumber((got.values["--days"] or "1"):match("^%d+$")))
  if days == nil or days < 1 or days > 90 then
    return refuse(2, "--days must be a whole number from 1 to 90")
  end
  local event, branch, workflow = got.values["--event"], got.values["--branch"], got.values["--workflow"] or "ci.yml"
  if event ~= nil and event:find("^[%w_]+$") == nil then
    return refuse(2, "not an event's name: " .. event)
  end
  if workflow:find("^[%w_.-]+%.ya?ml$") == nil then
    return refuse(2, "not a workflow's file name: " .. workflow)
  end
  local repository = env["GITHUB_REPOSITORY"] or ""
  if repository == "" then repository = "cosmic-lua/cosmic" end
  local live, why = client, ""
  if live == nil then live, why = GithubApi.live(env) end
  if live == nil then return refuse(1, why) end
  local o: Runs.Options = { days = days, event = event, branch = branch, workflow = workflow, repository = repository,
    jobs = got.set["--jobs"] == true, client = live, now_ns = now_ns }
  local called, said = pcall(Runs.csv, o)
  if not called then return refuse(1, tostring(said)) end
  return { code = 0, out = said, err = "" }
end

--- `cosmic-ci runs [options]`, in this process's environment.
function Runs.command(got: Flags.Parsed): integer
  local answer = Runs.answer(got, Env.all(), Clock.now_ns())
  assert(Descriptor.put(Descriptor.stdout, answer.out))
  assert(Descriptor.put(Descriptor.stderr, answer.err))
  return answer.code
end

return Runs
