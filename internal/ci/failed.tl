--- `cosmic-ci failed RUN` reports the failure lines from the failed jobs of one ci.yml run, listing each line once
--- with the jobs that reported it, and marks tests that also failed in main's newest other full run. Only tests are
--- compared (by name), because another line can match two different causes. A test absent from that run of main may
--- have been skipped there. For example, the daily run skips the fixed-point regression. The command reads the jobs'
--- annotations written by [`internal.ci.failures`], not their logs.
---
--- For interactive use with gh, run `export GH_TOKEN=$(gh auth token)`. The command also reads GITHUB_REPOSITORY
--- (defaults to cosmic-lua/cosmic) and GITHUB_API_URL.
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local GithubApi = require("internal.ci.github_api")
local MainBranch = require("internal.ci.main_branch")
local FailedJobs = require("internal.ci.failed_jobs")
local Report = require("internal.ci.report")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")

local record Failed
end

--- Fields read from a workflow run.
local record RunItem
  id: integer
  event: string
  head_branch?: string
  status: string
  conclusion?: string
  created_at: string
  run_attempt?: integer
  --- The workflow's file, from the repository's root.
  path?: string
end
local RUN <const> = Shape.record_of("RunItem")
local record RunsAnswer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")

--- One thing that failed: the first line that said so, the test it names,
--- if any, and the jobs that said it.
local record Fault
  line: string
  test?: string
  jobs: mut {string}
end

--- What the failed jobs of one run said.
local record Said
  --- Each failure, keyed by the test it names, or by its line if it names no test.
  faults: mut {string:Fault}
  --- The keys of `faults`, in the order the jobs said them.
  order: mut {string}
  --- The jobs that failed and said nothing of why, were cancelled, ran out of time, or have not ended.
  silent: mut {string}
  --- The jobs that said as many lines as GitHub keeps of a step.
  full: mut {string}
end

--- GitHub keeps 10 annotations of a step.
local KEPT <const> = 10
--- What is true of each job of [`Said`]'s `silent` that has ended.
local SILENT <const> = "cancelled, timed out, or failed with no line that says why"
local KEEPS <const> = "GitHub keeps 10 lines of a step, so "

--- Generic trailing lines from failed commands that say nothing about the cause.
local GENERAL <const>: {string} = {
  "^error: process exited with code %d+$",
  "^error: %d+ compilation errors$",
  "^error: the compiler refuses the tree, so this job ends before its tests$",
  "^cosmic: boot: the tree did not build, so no tool is written from it$",
}

local function general(line: string): boolean
  for _, pattern in ipairs(GENERAL) do
    if line:find(pattern) ~= nil then return true end
  end
  return false
end

--- Returns the test or bench named as failed in `line` (whose message may contain figures that differ from run to
--- run), or nil if `line` names no test.
local function test_of(line: string): string?
  return line:match("^test: FAIL  ([%w_%.]+_test [%w_]+)%f[^%w_]")
end

local function said_by(failed: FailedJobs.Run): Said
  local said: Said = { faults = {}, order = {}, silent = {}, full = {} }
  for _, job in ipairs(failed.jobs) do
    local told = false
    for _, line in ipairs(job.said) do
      if not general(line) then
        told = true
        local test = test_of(line)
        local name = test or line
        local fault = said.faults[name]
        if fault == nil then
          said.faults[name] = { line = line, test = test, jobs = { job.name } }
          said.order[#said.order + 1] = name
        elseif fault.jobs[#fault.jobs] ~= job.name then
          fault.jobs[#fault.jobs + 1] = job.name
        end
      end
    end
    if #job.said >= KEPT then said.full[#said.full + 1] = job.name end
    if not told and (not Report.is_join(job.name) or #failed.jobs == 1) then
      said.silent[#said.silent + 1] = job.name
    end
  end
  return said
end

local function described(run: RunItem): string
  return tostring(run.id) .. " (" .. run.event .. " on " .. (run.head_branch or "no branch") .. ", " ..
    "attempt " .. tostring(run.run_attempt or 1) .. ", " .. (run.conclusion or run.status) .. ", " .. run.created_at .. ")"
end

--- Returns main's newest completed full run other than `run`, or nil if the newest 50 runs of each event include no
--- run that passed or failed.
local function main_run(client: GithubApi.Client, repository: string, run: RunItem): RunItem?
  local newest: RunItem? = nil
  local newest_at = 0
  for _, event in ipairs(MainBranch.FULL_EVENTS) do
    local text = assert(GithubApi.get(client, "repos/" .. repository .. "/actions/workflows/ci.yml/runs?branch=main" ..
        "&event=" .. event .. "&status=completed&per_page=50"))
    for _, each in ipairs(assert(RUNS:decode_into(text)).workflow_runs) do
      local at = Report.seconds_of(each.created_at) or 0
      if each.id ~= run.id and (each.conclusion == "success" or each.conclusion == "failure") and at > newest_at then
        newest, newest_at = each, at
      end
    end
  end
  return newest
end

--- Returns what `cosmic-ci failed` prints for run `id` in `repository`. Raises if GitHub refuses a request.
function Failed.report(client: GithubApi.Client, repository: string, id: integer): string
  local text = assert(GithubApi.get(client, "repos/" .. repository .. "/actions/runs/" .. tostring(id)))
  local run = assert(RUN:decode_into(text))
  local out: mut {string} = { "run " .. described(run) }
  local failed = FailedJobs.of(client, repository, id)
  local ended = run.status == "completed"
  if #failed.jobs == 0 then
    out[#out + 1] = if not ended then "no job has failed yet"
      elseif run.conclusion == "success" then "no job failed"
      else "no job reported why it failed" end
    return table.concat(out, "\n") .. "\n"
  end
  local here = said_by(failed)
  local main: RunItem? = nil
  if (run.path or ""):find("/ci%.yml$") == nil then
    out[#out + 1] = "this is not a ci.yml run, so there is no full run on main to compare it with"
  else
    main = main_run(client, repository, run)
    out[#out + 1] = if main == nil then "main has no full run to compare it with"
      else "main's newest full run: " .. described(main) end
  end
  local there: Said = { faults = {}, order = {}, silent = {}, full = {} }
  if main ~= nil and main.conclusion == "failure" then
    there = said_by(FailedJobs.of(client, repository, main.id))
  end
  local tests, too = 0, 0
  for _, name in ipairs(here.order) do
    local fault = assert(here.faults[name])
    out[#out + 1] = "\n" .. fault.line .. "\n  failed on: " .. table.concat(fault.jobs, ", ")
    if fault.test ~= nil then tests = tests + 1 end
    local same = if fault.test ~= nil then there.faults[name] else nil end
    if same ~= nil then
      too = too + 1
      out[#out + 1] = "  main: failed too, on " .. table.concat(same.jobs, ", ")
    elseif main ~= nil and fault.test ~= nil then
      out[#out + 1] = "  main: that run does not show it failed"
    end
  end
  out[#out + 1] = ""
  if #here.silent > 0 then
    out[#out + 1] = (if ended then "" else "still running, " end) .. SILENT .. " (read the log): " .. table.concat(here.silent, ", ")
  end
  if #here.full > 0 then
    out[#out + 1] = KEEPS .. "more may have failed on: " .. table.concat(here.full, ", ")
  end
  if #there.silent > 0 then
    out[#out + 1] = "in main's run, " .. SILENT .. ": " .. table.concat(there.silent, ", ")
  end
  if #there.full > 0 then
    out[#out + 1] = KEEPS .. "main's run may have more failures on: " .. table.concat(there.full, ", ")
  end
  if #here.order > 0 then
    out[#out + 1] = String.counted(#here.order, "failure") .. (if main ~= nil and tests > 0
      then (", %s among them; main's run shows %d of those failed too"):format(String.counted(tests, "test"), too) else "" end)
  end
  return table.concat(out, "\n") .. "\n"
end

--- Returns the run id that `word` names in `repository`, given as an id, a run page address, or a job page address.
--- Returns nil if `word` does not name a run or names a specific attempt, because only the latest attempt is read.
function Failed.run_id(word: string, repository: string): integer?
  local page = "https://github.com/" .. repository .. "/actions/runs/"
  local digits = if word:sub(1, #page) == page then word:sub(#page + 1):match("^%d+") else word:match("^%d+$") end
  if word:find("/attempts/", 1, true) ~= nil then return nil end
  return math.tointeger(tonumber(digits))
end

--- Runs `cosmic-ci failed RUN`. Returns 0 after printing what failed, 2 if the command line is invalid, or 1 if there
--- is no token or GitHub refuses a request. `client` replaces the live client.
function Failed.command(words: {string}, client?: GithubApi.Client): integer
  local env = Env.all()
  local repository = env["GITHUB_REPOSITORY"] or ""
  if repository == "" then repository = "cosmic-lua/cosmic" end
  local id = if #words == 1 then Failed.run_id(words[1]!, repository) else nil end
  if id == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "cosmic-ci failed: takes one run of " .. repository ..
        ", by its id or its page's address; it reads the latest attempt\n")
    return 2
  end
  local called, answer = pcall(function(): string
    return Failed.report(client or assert(GithubApi.live(env)), repository, id)
  end)
  if not called then
    -- An assert puts its module and line before what GitHub refused.
    local why = tostring(answer):gsub("^[%w_.]+:%d+: ", "")
    local _, _ = Descriptor.put(Descriptor.stderr, "cosmic-ci failed: " .. why .. "\n")
    return 1
  end
  assert(Descriptor.put(Descriptor.stdout, answer))
  return 0
end

return Failed
