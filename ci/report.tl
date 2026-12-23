-- `driver.tl report`: what CI's recent runs took and what their suites
-- ran, the figures that CI-speed decisions are made on. For the last N completed runs of ci.yml of one event
-- (push by default, main's), newest first, it reads
-- through GitHub's REST API (github_api.tl, with `GH_TOKEN` or
-- `GITHUB_TOKEN`) each run's jobs
-- and their steps' times and each leg's `ci-driver-<leg>` artifact, the
-- operations database whose `suite_runs` rows orchestration.tl wrote,
-- and prints per run:
--
-- - the wall time of its slowest platform job (started_at..completed_at,
--   which leaves out queueing), each leg's time and its slowest steps;
-- - each suite's row: ran, stood, the share that stood, elapsed;
-- - whether it qualifies: it moved neither the core nor what every key
--   holds of the harness (its epoch and the workers' timeout, which
--   `cosmic test` says as `harness e<epoch>-t<timeout ns>`, the epoch a
--   count and a token, internal/build/test.tl).
--   Its checked and native suites show that when their runtime and
--   harness key parts are among those the verdict cache it restored held,
--   as `cosmic test --census` says them. For a row from before the census
--   or whose restored rows name no parts, those of the run listed before
--   it stand in.
--
-- then the medians over the qualifying runs that succeeded. A run
-- older than `suite_runs`, or whose artifacts have expired, is reported
-- from its step times alone and qualifies for nothing.
-- Up to ten runs older than the last N are listed so that each of the N has
-- one before it, and fetched only until one has rows.
--
-- For a person, with gh: `export GH_TOKEN=$(gh auth token)`. It reads
-- GITHUB_REPOSITORY (else cosmic-lua/cosmic) and GITHUB_API_URL too.
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Shape = require("cosmic.shape")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local State = require("ci.state")
local SuiteOutput = require("ci.suite_output")
local Zip = require("cosmic.zip")
local String = require("cosmic.string")

local record Report
  record Step
    name: string
    seconds: integer
  end
  record Job
    name: string
    seconds?: integer
    steps: {Step}
  end
  record Run
    id: string
    event: string
    branch: string
    sha: string
    conclusion: string
    attempt: string
    mut jobs: mut {Job}
    suites: mut {State.SuiteRun}
    --- Each `ci-driver-` artifact that could not be had, and why.
    missing: mut {string}
    mut qualifies: boolean
    mut why: string
  end
  record Artifact
    name: string
    id: string
    created: integer
  end
  record Options
    runs: integer
    event: string
    branch?: string
    repo: string
    workflow: string
    client: GithubApi.Client
  end
  --- The outcome of `driver.tl report`: the exit status, and what it says on standard output and on standard error.
  record Answer
    code: integer
    out: string
    err: string
  end
  spec: function(): {string:Flags.Option}
end

--- The report text a run of [`Report.report`] under `pcall` came to.
local record Said
  mut text: string
end

--- What one suite reported in the runs a report compares: each figure's values, a value a run.
local record Series
  ms: mut {number}
  stood: mut {number}
  ran: mut {number}
end

--- What one leg's jobs took in the runs a report compares, a value a run.
local record Times
  seconds: mut {number}
end

--- `count` as text, "" where there is none.
local function count_text(count: integer?): string
  if count == nil then return "" end
  return tostring(count)
end

--- The jobs of ci.yml that test nothing, beside the join
--- ([`Report.is_join`]): the one that chooses the rest (ci/jobs.tl;
--- `train ref` until December 2026). Every other job of a run
--- is a job of the platform matrix, named by its leg (or,
--- on a pull request and a train, `check` or `product`, a part of linux-x86_64's)
--- or a job of the checked suite (`linux-x86_64-checked`, its shares, its
--- narrowing run), which run beside them.
local other_jobs <const>: {string:boolean} = { jobs = true, ["train ref"] = true }
--- The suites whose key parts decide whether a run qualifies: the
--- checked suite's and each leg's native one (orchestration.tl's
--- `record_suite` names them).
local deciding: {string:boolean} = { checked = true, ["local"] = true }
--- How many runs older than the N shown `report` lists, to find one to
--- compare the oldest shown with.
local lookback <const> = 10
--- How many of a leg's slowest steps a run's table names.
local slowest_steps <const> = 3

function Report.spec(): {string:Flags.Option}
  return {
    ["--runs"] = { value = "n", about = "how many completed runs to report (1 to 100; 10)" },
    ["--event"] = { value = "event", about = "the event whose runs to report (push)" },
    ["--branch"] = { value = "branch", about = "the branch whose runs to report (main for push)" },
    ["--repo"] = { value = "owner/name",
      about = "the repository ($GITHUB_REPOSITORY, else cosmic-lua/cosmic)" },
    ["--workflow"] = { value = "file", about = "the workflow whose runs to report (ci.yml)" },
  }
end

--- Seconds since 1970 of an ISO 8601 UTC time as GitHub writes one
--- ("2026-09-28T12:34:56Z"), or nil for anything else (JSON null).
function Report.seconds_of(value: any): integer?
  if not value is string then return nil end
  local y, mo, d, h, mi, s = value:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)")
  if not y then return nil end
  local year, month = math.tointeger(tonumber(y)), math.tointeger(tonumber(mo))
  local day = math.tointeger(tonumber(d))
  -- Days from the civil date (Howard Hinnant's days_from_civil).
  if assert(month) <= 2 then year = assert(year) - 1 end
  local era = assert(year) // 400
  local yoe = assert(year) - era * 400
  local mp = (assert(month) + 9) % 12
  local doy = (153 * mp + 2) // 5 + assert(day) - 1
  local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + assert(math.tointeger(tonumber(h))) * 3600 +
    assert(math.tointeger(tonumber(mi))) * 60 + assert(math.tointeger(tonumber(s)))
end

local function span(from: any, to: any): integer?
  local a, b = Report.seconds_of(from), Report.seconds_of(to)
  if a == nil or b == nil or b < a then return nil end
  return b - a
end

--- "13m 32s", "45s", or "-" for none.
function Report.duration(seconds: integer?): string
  if seconds == nil then return "-" end
  if seconds < 60 then return tostring(seconds) .. "s" end
  return string.format("%dm %02ds", seconds // 60, seconds % 60)
end

--- What [`Report.runs`] reads of a `.../runs` response; GitHub's
--- null is nil.
local record RunItem
  id: integer
  event: string
  head_branch?: string
  head_sha: string
  conclusion?: string
  run_attempt?: integer
end
local record RunsAnswer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")

--- What [`Report.jobs`] reads of a `.../runs/<id>/jobs` response. A
--- skipped job has no `steps`, and a skipped step no times.
local record StepItem
  name: string
  started_at?: string
  completed_at?: string
end
local record JobItem
  name: string
  started_at?: string
  completed_at?: string
  steps?: {StepItem}
end
local record JobsAnswer
  jobs: {JobItem}
end
local JOBS <const> = Shape.record_of("JobsAnswer")

--- What [`Report.driver_artifacts`] reads of a
--- `.../runs/<id>/artifacts` response.
local record ArtifactItem
  name: string
  id: integer
  created_at?: string
  expired?: boolean
end
local record ArtifactsAnswer
  artifacts: {ArtifactItem}
end
local ARTIFACTS <const> = Shape.record_of("ArtifactsAnswer")

--- The runs a `.../runs` response lists, in its order (newest
--- first), without their jobs or suites.
function Report.runs(text: string): {Report.Run}
  local answer, why = RUNS:decode_into(text)
  assert(answer ~= nil, "the runs list: " .. tostring(why))
  local out: mut {Report.Run} = {}
  for _, run in ipairs(answer.workflow_runs) do
    out[#out + 1] = { id = tostring(run.id), event = run.event,
      branch = run.head_branch or "", sha = run.head_sha,
      conclusion = run.conclusion or "", attempt = count_text(run.run_attempt),
      jobs = {}, suites = {}, missing = {}, qualifies = false, why = "" }
  end
  return out
end

--- The jobs a `.../runs/<id>/jobs` response lists, each with its
--- steps, slowest first.
function Report.jobs(text: string): {Report.Job}
  local answer, why = JOBS:decode_into(text)
  assert(answer ~= nil, "the jobs list: " .. tostring(why))
  local out: mut {Report.Job} = {}
  for _, job in ipairs(answer.jobs) do
    local steps: mut {Report.Step} = {}
    for _, step in ipairs(job.steps or {}) do
      local seconds = span(step.started_at, step.completed_at)
      if seconds then steps[#steps + 1] = { name = step.name, seconds = seconds } end
    end
    table.sort(steps, function(a: Report.Step, b: Report.Step): boolean
      return a.seconds > b.seconds
    end)
    out[#out + 1] = { name = job.name,
      seconds = span(job.started_at, job.completed_at), steps = steps }
  end
  return out
end

--- The `ci-driver-<leg>` artifacts a `.../runs/<id>/artifacts`
--- response lists that have not expired, sorted by name: of each name,
--- the newest (by `created_at`), which a run's latest attempt uploaded.
function Report.driver_artifacts(text: string): {Report.Artifact}
  local answer, why = ARTIFACTS:decode_into(text)
  assert(answer ~= nil, "the artifacts list: " .. tostring(why))
  local newest: mut {string:Report.Artifact} = {}
  local names: mut {string} = {}
  for _, artifact in ipairs(answer.artifacts) do
    local name, id = artifact.name, tostring(artifact.id)
    local created = Report.seconds_of(artifact.created_at) or 0
    if (name:match("^ci%-driver%-") and artifact.expired ~= true) == true then
      local held = newest[name]
      if held == nil then names[#names + 1] = name end
      if held == nil or created > held.created then
        newest[name] = { name = name, id = id, created = created }
      end
    end
  end
  table.sort(names)
  local out: mut {Report.Artifact} = {}
  for _, name in ipairs(names) do
    local artifact = newest[name]
    if artifact ~= nil then out[#out + 1] = artifact end
  end
  return out
end

--- Whether `name` names the join, the job that fails where any other does
--- (ci.yml). Where a run is cancelled before the join starts, GitHub names
--- it by the expression ci.yml chooses its name with.
function Report.is_join(name: string): boolean
  return name == "ci" or name == "gate" or name:find("'gate'$") ~= nil
end

--- Whether `name` is a platform leg's job, or one of the checked jobs',
--- which run beside the legs and can be a run's slowest: not the join, nor the choice of jobs.
function Report.is_platform_job(name: string): boolean
  return other_jobs[name] ~= true and not Report.is_join(name)
end

local function platform_jobs(run: Report.Run): {Report.Job}
  local out: mut {Report.Job} = {}
  for _, job in ipairs(run.jobs) do
    if Report.is_platform_job(job.name) then out[#out + 1] = job end
  end
  return out
end

--- The sum of a run's jobs' times, the join's included: what the run
--- cost in runner time.
function Report.runner_seconds(run: Report.Run): integer
  local sum = 0
  for _, job in ipairs(run.jobs) do
    sum = sum + (job.seconds or 0)
  end
  return sum
end

--- A run's slowest platform job, or nil where none has both times.
function Report.slowest(run: Report.Run): Report.Job?
  local slowest: Report.Job? = nil
  local slowest_seconds = 0
  for _, job in ipairs(platform_jobs(run)) do
    local seconds = job.seconds
    if seconds ~= nil and (slowest == nil or seconds > slowest_seconds) then
      slowest, slowest_seconds = job, seconds
    end
  end
  return slowest
end

local function deciding_rows(run: Report.Run): {string:State.SuiteRun}
  local rows: mut {string:State.SuiteRun} = {}
  for _, row in ipairs(run.suites) do
    if deciding[row.suite] == true then rows[row.worker .. " " .. row.suite] = row end
  end
  return rows
end

--- What `held`, a suite row's census of its restored cache (a census
--- line's list, [`SuiteOutput.held`]), says of `now`, the key parts the
--- row says. "matched", with the share of the cache's rows under its
--- runtime and harness; "unnamed", which tells nothing, where every row
--- held names no parts (a cache kept from before rows named them); else
--- "moved", with why.
local function matched_restored(now: {string:string}, held: string): string, string
  local groups = SuiteOutput.held(held)
  if #groups == 0 then return "moved", "the restored cache held no rows" end
  local rows, matched, named = 0, 0, false
  for _, group in ipairs(groups) do
    rows = rows + group.rows
    if next(group.parts) ~= nil then named = true end
    if group.parts["runtime"] == now["runtime"] and group.parts["harness"] == now["harness"] then
      matched = matched + group.rows
    end
  end
  if not named then return "unnamed", "" end
  if matched > 0 then
    return "matched", string.format("%d of %s", matched, String.counted(rows, "row"))
  end
  return "moved", string.format("runtime or harness not among the restored cache's " ..
      "(%s)", String.counted(rows, "row"))
end

--- Sets `qualifies` and `why` of each of the first `shown` of `runs`,
--- newest first. A run qualifies when each of its checked and native
--- suites keyed its tests by a runtime and harness part (the harness's
--- epoch and the workers' timeout) that rows of the verdict cache it
--- restored were keyed by too, as its census said them
--- (`cosmic test --census`, internal/build/test.tl): it moved neither the core
--- nor the harness from what the cache held. A row from before the
--- census, which says none, or whose restored rows name no parts, is
--- compared instead with the same leg's same suite in the next older
--- run of `runs` that has such rows and was not cancelled (a run that
--- stopped short, or kept no artifact, tells nothing of what the cache
--- held). That run is only the likeliest to have saved the cache this
--- one restored, not surely it. Runs past `shown` are only compared
--- against.
function Report.qualify(runs: {Report.Run}, shown?: integer)
  for i = 1, math.min(shown or #runs, #runs) do
    local run = runs[i]
    assert(run).qualifies, assert(run).why = false, ""
    local rows = deciding_rows(assert(run))
    local earlier: Report.Run? = nil
    for j = i + 1, #runs do
      if assert(runs[j]).conclusion ~= "cancelled" and next(deciding_rows(assert(runs[j]))) ~= nil then
        earlier = runs[j]
        break
      end
    end
    local keys: mut {string} = {}
    for key in pairs(rows) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    local by_census: mut {string} = {}
    local by_earlier, unnamed_held = 0, false
    local moved: mut {string} = {}
    for _, key in ipairs(keys) do
      local now = assert(rows[key]).parts or {}
      local held = assert(rows[key]).held
      local verdict, detail = "none", ""
      if held ~= nil then verdict, detail = matched_restored(now, held) end
      -- Said of a row compared with the earlier run for want of a census.
      local unnamed = ""
      if verdict == "unnamed" then unnamed = "restored rows name no parts, " end
      if (now["runtime"] or "") == "" or (now["harness"] or "") == "" then
        moved[#moved + 1] = key .. ": no key parts"
      elseif verdict == "matched" then
        by_census[#by_census + 1] = key .. ": " .. detail
      elseif verdict == "moved" then
        moved[#moved + 1] = key .. ": " .. detail
      elseif earlier == nil then
        if unnamed == "" then unnamed = "no census, " end
        moved[#moved + 1] = key .. ": " .. unnamed .. "and no earlier run with suite rows listed to compare"
      else
        local was = deciding_rows(earlier)[key]
        if was == nil then
          moved[#moved + 1] = key .. ": " .. unnamed .. "not in run " .. earlier.id
        else
          local held_since = true
          for _, part in ipairs({ "runtime", "harness" }) do
            if now[part] ~= (was.parts or {})[part] then
              moved[#moved + 1] = key .. ": " .. unnamed .. part .. " moved"
              held_since = false
            end
          end
          if held_since then
            by_earlier = by_earlier + 1
            unnamed_held = unnamed_held or unnamed ~= ""
          end
        end
      end
    end
    if #keys == 0 then
      assert(run).why = "no checked or native suite rows"
    elseif #moved > 0 then
      assert(run).why = table.concat(moved, "; ")
    else
      assert(run).qualifies = true
      local said: mut {string} = {}
      if #by_census > 0 then
        said[#said + 1] = "runtime and harness epoch and timeout among the restored cache's (" ..
          table.concat(by_census, "; ") .. ")"
      end
      if by_earlier > 0 then
        local earlier_id = ""
        if earlier ~= nil then earlier_id = earlier.id end
        said[#said + 1] = (if unnamed_held then "restored rows name no parts; " else "" end) ..
          "runtime and harness epoch and timeout held since run " .. earlier_id
      end
      assert(run).why = table.concat(said, "; ")
    end
  end
end

--- The median of `values`, or nil for none.
function Report.median(values: {number}): number?
  if #values == 0 then return nil end
  local sorted: mut {number} = {}
  for _, v in ipairs(values) do
    sorted[#sorted + 1] = v
  end
  table.sort(sorted)
  local middle = (#sorted + 1) // 2
  if #sorted % 2 == 1 then return sorted[middle] end
  return (assert(sorted[middle]) + assert(sorted[middle + 1])) / 2
end

local function whole(value: number?): integer?
  if value == nil then return nil end
  return math.floor(value + 0.5)
end

local function suite_table(rows: {State.SuiteRun}): string
  local lines: mut {string} = { "| Leg | Suite | Status | Tests | Ran | Stood | Stood % | ms |\n",
    "|---|---|---|---:|---:|---:|---:|---:|\n" }
  for _, row in ipairs(rows) do
    lines[#lines + 1] = string.format("| %s | %s | %s | %s | %s | %s | %s | %s |\n",
      row.worker, row.suite, row.status, count_text(row.tests),
      count_text(row.ran), count_text(row.stood), SuiteOutput.stood_percent(row),
      count_text(row.elapsed_ms))
  end
  return table.concat(lines)
end

--- `runs`, qualified (`qualify`), as the report's markdown.
function Report.render(runs: {Report.Run}, o: Report.Options): string
  local branch = o.branch
  local out: mut {string} = { string.format("# CI runs: %s, %s event%s, last %d\n",
    o.workflow, o.event, if branch ~= nil then (" on " .. branch) else "" end, #runs) }
  local qualifying: mut {Report.Run} = {}
  for _, run in ipairs(runs) do
    out[#out + 1] = string.format("\n## Run %s (%s, %s, attempt %s, %s)\n\n",
      run.id, run.conclusion, run.branch, run.attempt, run.sha:sub(1, 12))
    local slowest = Report.slowest(run)
    local wall = "-"
    if slowest ~= nil then
      wall = Report.duration(slowest.seconds) .. " (" .. slowest.name ..
        ", the slowest platform job)"
    end
    out[#out + 1] = "- Wall: " .. wall .. "\n"
    out[#out + 1] = "- Runner time: " .. Report.duration(Report.runner_seconds(run)) .. "\n"
    out[#out + 1] = "- Qualifies: " .. (if run.qualifies then "yes" else "no" end) ..
      " (" .. run.why .. ")\n"
    for _, missing in ipairs(run.missing) do
      out[#out + 1] = "- Not read: " .. missing .. "\n"
    end
    out[#out + 1] = "\n| Leg | Time | Slowest steps |\n|---|---:|---|\n"
    for _, job in ipairs(platform_jobs(run)) do
      local named: mut {string} = {}
      for i = 1, math.min(slowest_steps, #job.steps) do
        named[#named + 1] = assert(job.steps[i]).name .. " " .. Report.duration(assert(job.steps[i]).seconds)
      end
      out[#out + 1] = "| " .. job.name .. " | " .. Report.duration(job.seconds) ..
        " | " .. table.concat(named, "; ") .. " |\n"
    end
    if #run.suites > 0 then
      out[#out + 1] = "\n" .. suite_table(run.suites)
    else
      out[#out + 1] = "\nNo suite rows: the run predates them, or its " ..
        "ci-driver artifacts are gone.\n"
    end
    if run.qualifies and run.conclusion == "success" then qualifying[#qualifying + 1] = run end
  end
  out[#out + 1] = string.format("\n## Medians over %d qualifying successful runs of %d\n\n",
    #qualifying, #runs)
  if #qualifying == 0 then
    out[#out + 1] = "None qualifies.\n"
    return table.concat(out)
  end
  local walls: mut {number} = {}
  local runner: mut {number} = {}
  local legs: mut {string:Times} = {}
  local leg_names: mut {string} = {}
  local suites: mut {string:Series} = {}
  local suite_names: mut {string} = {}
  for _, run in ipairs(qualifying) do
    local slowest = Report.slowest(run)
    if slowest ~= nil then
      local wall = slowest.seconds
      if wall ~= nil then walls[#walls + 1] = wall end
    end
    runner[#runner + 1] = Report.runner_seconds(run)
    for _, job in ipairs(platform_jobs(run)) do
      local seconds = job.seconds
      if seconds then
        local held = legs[job.name]
        if held == nil then
          held = { seconds = {} }
          legs[job.name] = held
          leg_names[#leg_names + 1] = job.name
        end
        held.seconds[#held.seconds + 1] = seconds
      end
    end
    for _, row in ipairs(run.suites) do
      local key = row.worker .. " | " .. row.suite
      local found = suites[key]
      local series: Series
      if found == nil then
        series = { ms = {}, stood = {}, ran = {} }
        suites[key] = series
        suite_names[#suite_names + 1] = key
      else
        series = found
      end
      local elapsed_ms = row.elapsed_ms
      if elapsed_ms then series.ms[#series.ms + 1] = elapsed_ms end
      local row_ran = row.ran
      if row_ran then series.ran[#series.ran + 1] = row_ran end
      local percent = tonumber(SuiteOutput.stood_percent(row))
      if percent then series.stood[#series.stood + 1] = percent end
    end
  end
  table.sort(leg_names)
  table.sort(suite_names)
  out[#out + 1] = "- Wall: " .. Report.duration(whole(Report.median(walls))) .. "\n"
  out[#out + 1] = "- Runner time: " .. Report.duration(whole(Report.median(runner))) .. "\n"
  out[#out + 1] = "\n| Leg | Time |\n|---|---:|\n"
  for _, name in ipairs(leg_names) do
    out[#out + 1] = "| " .. name .. " | " .. Report.duration(whole(Report.median(assert(legs[name]).seconds))) .. " |\n"
  end
  out[#out + 1] = "\n| Leg | Suite | Ran | Stood % | ms |\n|---|---|---:|---:|---:|\n"
  for _, key in ipairs(suite_names) do
    local series = assert(suites[key])
    local stood = Report.median(series.stood)
    out[#out + 1] = "| " .. key .. " | " .. count_text(whole(Report.median(series.ran))) ..
      " | " .. (stood and string.format("%.1f", stood) or "") ..
      " | " .. count_text(whole(Report.median(series.ms))) .. " |\n"
  end
  return table.concat(out)
end

local function api(o: Report.Options, endpoint: string): string
  local text, why = GithubApi.get(o.client, endpoint)
  if text == nil then error(why, 0) end
  return text
end

--- The rows a read of an operations database came to, kept where the function that reads them under `pcall` can set them.
local record Read
  mut rows: {State.SuiteRun}
end

--- The suite rows of `bytes`, an operations database, or nil and why
--- they cannot be read.
local function rows_of(bytes: string, path: string): {State.SuiteRun}?, string
  local written, why = Fs.write(path, bytes)
  if not written then return nil, tostring(why) end
  local db, trouble = Sqlite.open(path)
  if db == nil then return nil, tostring(trouble) end
  local read: Read = { rows = {} }
  local called, raised = pcall(function()
    read.rows = State.suite_rows(db)
  end)
  local _, _ = db:close()
  if not called then return nil, tostring(raised) end
  return read.rows, ""
end

--- The operations database a `ci-driver-` artifact's zip, `zip`, holds,
--- or nil and why it holds none.
local function database_of(zip: string): string?, string
  local reader, why = Zip.open_string(zip)
  if reader == nil then return nil, tostring(why) end
  local listed, list_why = reader:entries()
  if listed == nil then
    local _, _ = reader:close()
    return nil, tostring(list_why)
  end
  local found: string? = nil
  local trouble = "no operations.db"
  for _, entry in ipairs(listed) do
    if entry.path == "operations.db" and entry.kind == "file" then
      local stream, opened = entry:open()
      if stream == nil then
        trouble = tostring(opened)
      else
        local bytes, read_trouble = Stream.read_all(stream)
        if bytes == nil then trouble = tostring(read_trouble) else found = bytes end
      end
    end
  end
  local _, _ = reader:close()
  if found == nil then return nil, trouble end
  return found, ""
end

--- A run's suite rows, read from each of its `ci-driver-` artifacts
--- (its latest attempt's, [`driver_artifacts`]), fetched by id through the
--- API and written under `scratch`. Each one that cannot be had is named
--- in the run's `missing` instead.
local function read_suites(o: Report.Options, run: Report.Run, scratch: string)
  local listed = api(o, "repos/" .. o.repo .. "/actions/runs/" .. run.id .. "/artifacts?per_page=100")
  for _, artifact in ipairs(Report.driver_artifacts(listed)) do
    local file = scratch .. "/" .. run.id .. "-" .. artifact.id .. ".zip"
    local downloaded, why = GithubApi.download(o.client, "repos/" .. o.repo ..
        "/actions/artifacts/" .. artifact.id .. "/zip", file)
    local zip: string? = nil
    if downloaded then
      local read, failure = Fs.read(file)
      zip, why = read, if read == nil then tostring(failure) else "" end
    end
    local rows: {State.SuiteRun}? = nil
    if zip ~= nil then
      local database: string?
      database, why = database_of(zip)
      if database ~= nil then
        rows, why = rows_of(database, scratch .. "/" .. run.id .. "-" .. artifact.id .. ".db")
      end
    end
    if rows == nil then
      run.missing[#run.missing + 1] = artifact.name .. ": " .. why
    else
      for _, row in ipairs(rows) do
        run.suites[#run.suites + 1] = row
      end
    end
  end
end

--- The report for `o`: each run fetched through the API, qualified and
--- rendered.
function Report.report(o: Report.Options): string
  -- Runs past the N shown are listed too, up to `lookback` of them, so
  -- the oldest shown has an earlier run to be compared with
  -- (`qualify`); each one's rows are fetched only while no earlier run
  -- has any.
  local listed = math.min(o.runs + lookback, 100)
  local query = "status=completed&per_page=" .. tostring(listed) .. "&event=" .. o.event
  local branch = o.branch
  if branch then query = query .. "&branch=" .. branch end
  local runs = Report.runs(api(o, "repos/" .. o.repo .. "/actions/workflows/" ..
      o.workflow .. "/runs?" .. query))
  local shown: mut {Report.Run} = {}
  for i, run in ipairs(runs) do
    if i > o.runs then break end
    shown[#shown + 1] = run
  end
  local scratch = assert(Fs.mkdtemp("cosmic-ci-report-"))
  local called, trouble = pcall(function(): boolean
    for _, run in ipairs(shown) do
      local fetched = Report.jobs(api(o, "repos/" .. o.repo .. "/actions/runs/" .. run.id ..
          "/jobs?per_page=100"))
      run.jobs = {}
      for _, job in ipairs(fetched) do
        run.jobs[#run.jobs + 1] = job
      end
      read_suites(o, run, scratch)
    end
    for i = #shown + 1, #runs do
      read_suites(o, assert(runs[i]), scratch)
      if assert(runs[i]).conclusion ~= "cancelled" and next(deciding_rows(assert(runs[i]))) ~= nil then
        break
      end
    end
    return true
  end)
  local removed, remove_trouble = Fs.remove_tree(scratch)
  if not called then error(trouble, 0) end
  assert(removed, tostring(remove_trouble))
  Report.qualify(runs, #shown)
  return Report.render(shown, o)
end

local function word(value: string): boolean
  return value:match("^[%w_.-]+$") ~= nil
end

--- A branch's name as the runs list takes it: `word`'s, and "/" between
--- them (feature/x, train/1), with no ".."
--- and no "/" at either end.
local function branch_name(value: string): boolean
  return value:match("^[%w_./-]+$") ~= nil and not value:find("..", 1, true) and
    value:sub(1, 1) ~= "/" and value:sub(-1) ~= "/"
end

--- The outcome of `driver.tl report` for `got`, its line, in `env`, its
--- environment: the status, 0 with the report, 2 for a line it cannot
--- read, 1 where there is no token or GitHub failed; and what it says on
--- stdout and on stderr. `client` stands in for the live one `env` makes.
function Report.answer(got: Flags.Parsed, env: {string:string},
                       client?: GithubApi.Client): Report.Answer
  local function refuse(why: string): Report.Answer
    return { code = 2, out = "", err = "driver.tl report: " .. why .. "\n" }
  end
  if #got.words > 0 then return refuse("takes no words: " .. assert(got.words[1])) end
  local runs = math.tointeger(tonumber(got.values["--runs"] or "10"))
  if runs == nil or runs < 1 or runs > 100 then
    return refuse("--runs must be a whole number from 1 to 100")
  end
  local event = got.values["--event"] or "push"
  local branch = got.values["--branch"]
  if branch == nil and event == "push" then branch = "main" end
  local repository = got.values["--repo"] or env["GITHUB_REPOSITORY"] or ""
  if repository == "" then repository = "cosmic-lua/cosmic" end
  local workflow = got.values["--workflow"] or "ci.yml"
  if branch ~= nil and not branch_name(branch) then
    return refuse("not a branch name: " .. branch)
  end
  for _, value in ipairs({ event, workflow }) do
    if not word(value) then return refuse("not a plain name: " .. value) end
  end
  if not repository:match("^[%w_.-]+/[%w_.-]+$") then
    return refuse("--repo must be owner/name: " .. repository)
  end
  if client == nil then
    local live, why = GithubApi.live(env)
    if live == nil then return { code = 1, out = "", err = "driver.tl report: " .. why .. "\n" } end
    client = live
  end
  local said: Said = { text = "" }
  local called, raised = pcall(function()
    said.text = Report.report({ runs = runs, event = event,
      branch = branch, repo = repository, workflow = workflow, client = client })
  end)
  if not called then
    return { code = 1, out = "", err = "driver.tl report: " .. tostring(raised) .. "\n" }
  end
  return { code = 0, out = said.text, err = "" }
end

--- `driver.tl report [options]`, in this process's environment.
function Report.command(got: Flags.Parsed): integer
  local answer = Report.answer(got, Env.all())
  if answer.out ~= "" then
    local _, _ = Fs.put(Fs.stdout, answer.out)
  end
  if answer.err ~= "" then
    local _, _ = Fs.put(Fs.stderr, answer.err)
  end
  return answer.code
end

return Report
