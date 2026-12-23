--- `driver.tl failed RUN`: what the failed jobs of one run of ci.yml said
--- failed, each line once with the jobs that said it, and which tests
--- main's newest other full run failed too. Only a test is compared, by its
--- name: another line can be the same for two causes. A test that run of
--- main does not show may have been skipped there, as the daily run skips
--- the fixed-point regression. It reads the jobs' annotations
--- ([`ci.failures`] writes them), not their logs.
---
--- For a person, with gh: `export GH_TOKEN=$(gh auth token)`. It reads
--- GITHUB_REPOSITORY (else cosmic-lua/cosmic) and GITHUB_API_URL too.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local PrereleaseSweep = require("ci.prerelease_sweep")
local Report = require("ci.report")
local Shape = require("cosmic.shape")
local String = require("cosmic.string")

local record Failed
end

--- What is read of a run.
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
  --- Each failure, by the test it names or, where it names none, by its line.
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
local SILENT <const> = "cancelled, out of time, or failed with no line that says why"
local KEEPS <const> = "GitHub keeps 10 lines of a step, so "

--- The events whose runs of main run every leg (ci/jobs.tl).
local FULL_EVENTS <const>: {string:boolean} = { schedule = true, workflow_dispatch = true }

--- Lines any failed command of the kind ends with, which say nothing of its cause.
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

--- The test or bench `line` says failed, whose message can hold figures that
--- differ from run to run; nil where it names none.
local function test_of(line: string): string?
  return line:match("^test: FAIL  ([%w_%.]+_test [%w_]+)%f[^%w_]")
end

--- The job each other's failure fails too (ci.yml).
local JOINS <const>: {string:boolean} = { ci = true, gate = true }

--- Whether `name` is that job's. Where a run is cancelled before that job starts,
--- GitHub names it by the expression ci.yml chooses its name with.
local function is_join(name: string): boolean
  return JOINS[name] == true or name:find("'gate'$") ~= nil
end

local function said_by(failed: PrereleaseSweep.Failed): Said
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
    if not told and (not is_join(job.name) or #failed.jobs == 1) then
      said.silent[#said.silent + 1] = job.name
    end
  end
  return said
end

local function described(run: RunItem): string
  return tostring(run.id) .. " (" .. run.event .. " on " .. (run.head_branch or "no branch") .. ", " ..
    "attempt " .. tostring(run.run_attempt or 1) .. ", " .. (run.conclusion or run.status) .. ", " .. run.created_at .. ")"
end

--- Main's newest completed full run that is not `run`; nil where the newest
--- 50 of each event hold none that passed or failed.
local function main_run(client: GithubApi.Client, repository: string, run: RunItem): RunItem?
  local newest: RunItem? = nil
  local newest_at = 0
  for event in pairs(FULL_EVENTS) do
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

--- What `driver.tl failed` prints of the run `id` of `repository`. Raises
--- where GitHub refuses a request.
function Failed.report(client: GithubApi.Client, repository: string, id: integer): string
  local text = assert(GithubApi.get(client, "repos/" .. repository .. "/actions/runs/" .. tostring(id)))
  local run = assert(RUN:decode_into(text))
  local out: mut {string} = { "run " .. described(run) }
  local failed = PrereleaseSweep.failed_messages(client, repository, id)
  local ended = run.status == "completed"
  if #failed.jobs == 0 then
    out[#out + 1] = if not ended then "no job of it has failed yet"
      elseif run.conclusion == "success" then "no job of it failed"
      else "no job of it says why it did not pass" end
    return table.concat(out, "\n") .. "\n"
  end
  local here = said_by(failed)
  local main: RunItem? = nil
  if (run.path or ""):find("/ci%.yml$") == nil then
    out[#out + 1] = "it is no run of ci.yml, so main has no full run to compare it with"
  else
    main = main_run(client, repository, run)
    out[#out + 1] = if main == nil then "main has no full run to compare it with"
      else "main's newest full run: " .. described(main) end
  end
  local there: Said = { faults = {}, order = {}, silent = {}, full = {} }
  if main ~= nil and main.conclusion == "failure" then
    there = said_by(PrereleaseSweep.failed_messages(client, repository, main.id))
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
    out[#out + 1] = KEEPS .. "main's run may have failed more on: " .. table.concat(there.full, ", ")
  end
  if #here.order > 0 then
    out[#out + 1] = String.counted(#here.order, "failure") .. (if main ~= nil and tests > 0
      then (", %s among them; main's run shows %d of those failed too"):format(String.counted(tests, "test"), too) else "" end)
  end
  return table.concat(out, "\n") .. "\n"
end

--- The run `word` names, by its id or by the address of its page, or of a
--- job of it, in `repository`; nil where it names none, or one attempt of
--- it, as only the latest is read.
function Failed.run_id(word: string, repository: string): integer?
  local page = "https://github.com/" .. repository .. "/actions/runs/"
  local digits = if word:sub(1, #page) == page then word:sub(#page + 1):match("^%d+") else word:match("^%d+$") end
  if word:find("/attempts/", 1, true) ~= nil then return nil end
  return math.tointeger(tonumber(digits))
end

--- `driver.tl failed RUN`: 0 once it has said what failed, 2 for a line it
--- cannot read, 1 where there is no token or GitHub refused. `client`
--- stands in for the live one.
function Failed.command(words: {string}, client?: GithubApi.Client): integer
  local env = Env.all()
  local repository = env["GITHUB_REPOSITORY"] or ""
  if repository == "" then repository = "cosmic-lua/cosmic" end
  local id = if #words == 1 then Failed.run_id(words[1]!, repository) else nil end
  if id == nil then
    local _, _ = Fs.put(Fs.stderr, "driver.tl failed: takes one run of " .. repository ..
        ", by its id or its page's address; it reads the latest attempt\n")
    return 2
  end
  local called, answer = pcall(function(): string
    return Failed.report(client or assert(GithubApi.live(env)), repository, id)
  end)
  if not called then
    -- An assert puts its module and line before what GitHub refused.
    local why = tostring(answer):gsub("^[%w_.]+:%d+: ", "")
    local _, _ = Fs.put(Fs.stderr, "driver.tl failed: " .. why .. "\n")
    return 1
  end
  assert(Fs.put(Fs.stdout, answer))
  return 0
end

return Failed
