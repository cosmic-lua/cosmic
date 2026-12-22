--- `driver.tl failed RUN`: what the failed jobs of one run of ci.yml said
--- failed, each line once with the jobs that said it, and whether main's
--- newest other full run failed it too. A failure main has too is not the
--- change's. What only Sunday's run tests (the fixed-point regression) no
--- other full run can fail. It reads the jobs' annotations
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
end
local RUN <const> = Shape.record_of("RunItem")
local record RunsAnswer
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunsAnswer")

--- One thing that failed: the first line that said so, and the jobs that did.
local record Fault
  line: string
  jobs: mut {string}
end

--- What the jobs of one run said, by [`key`], and in the order they said it.
local record Said
  faults: mut {string:Fault}
  order: mut {string}
  --- The failed jobs that said nothing of why.
  silent: mut {string}
  --- The jobs that said as many lines as GitHub keeps of a step.
  full: mut {string}
end

--- GitHub keeps 10 annotations of a step.
local KEPT <const> = 10

--- The events whose runs of main run every suite (ci/jobs.tl).
local FULL_EVENTS <const>: {string:boolean} = { schedule = true, workflow_dispatch = true }

--- Lines any failed command of the kind ends with, which say nothing of its cause:
--- two runs that share one need not share a failure.
local GENERAL <const>: {string} = {
  "^error: process exited with code %d+$",
  "^error: the compiler refuses the tree, so this job ends before its tests$",
  "^cosmic: boot: the tree did not build, so no tool is written from it$",
}

local function general(line: string): boolean
  for _, pattern in ipairs(GENERAL) do
    if line:find(pattern) ~= nil then return true end
  end
  return false
end

--- What `line` says failed: a test's name, as its message can hold figures
--- that differ from run to run, else the line.
local function key(line: string): string
  return line:match("^test: FAIL  [%w_%.]+_test test_[%w_]+") or line
end

local function said_by(failed: PrereleaseSweep.Failed): Said
  local said: Said = { faults = {}, order = {}, silent = {}, full = {} }
  for _, job in ipairs(failed.jobs) do
    local told = false
    for _, line in ipairs(job.said) do
      if not general(line) then
        told = true
        local name = key(line)
        local fault = said.faults[name]
        if fault == nil then
          said.faults[name] = { line = line, jobs = { job.name } }
          said.order[#said.order + 1] = name
        elseif fault.jobs[#fault.jobs] ~= job.name then
          fault.jobs[#fault.jobs + 1] = job.name
        end
      end
    end
    if #job.said >= KEPT then said.full[#said.full + 1] = job.name end
    -- The join fails whenever another job does.
    if not told and (Report.is_platform_job(job.name) or #failed.jobs == 1) then
      said.silent[#said.silent + 1] = job.name
    end
  end
  return said
end

local function described(run: RunItem): string
  return tostring(run.id) .. " (" .. run.event .. " on " .. (run.head_branch or "no branch") .. ", " ..
    (run.conclusion or run.status) .. ", " .. run.created_at .. ")"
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
  if #failed.jobs == 0 then
    out[#out + 1] = if run.status == "completed" then "no job of it failed" else "no job of it has failed yet" end
    return table.concat(out, "\n") .. "\n"
  end
  local here = said_by(failed)
  local main = main_run(client, repository, run)
  local there: Said = { faults = {}, order = {}, silent = {}, full = {} }
  local passed: {string:boolean} = {}
  if main == nil then
    out[#out + 1] = "main has no full run to compare it with"
  else
    out[#out + 1] = "main's newest full run: " .. described(main)
    if main.conclusion == "failure" then
      local main_failed = PrereleaseSweep.failed_messages(client, repository, main.id)
      there, passed = said_by(main_failed), main_failed.passed
    end
  end
  local too = 0
  for _, name in ipairs(here.order) do
    local fault = assert(here.faults[name])
    out[#out + 1] = "\n" .. fault.line .. "\n  failed on: " .. table.concat(fault.jobs, ", ")
    local same = there.faults[name]
    if same ~= nil then
      too = too + 1
      out[#out + 1] = "  main: failed too, on " .. table.concat(same.jobs, ", ")
    elseif main ~= nil then
      local clear = main.conclusion == "success"
      for _, job in ipairs(fault.jobs) do
        clear = clear or passed[job] == true
      end
      out[#out + 1] = if clear then "  main: did not fail" else "  main: unknown, that run did not say" end
    end
  end
  out[#out + 1] = ""
  if #here.silent > 0 then
    out[#out + 1] = "ended with no line that says why (read the log): " .. table.concat(here.silent, ", ")
  end
  if #here.full > 0 then
    out[#out + 1] = "GitHub keeps " .. tostring(KEPT) .. " lines of a step, so more may have failed on: " ..
      table.concat(here.full, ", ")
  end
  out[#out + 1] = String.counted(#here.order, "failure") .. ", " .. tostring(too) .. " of them on main too"
  return table.concat(out, "\n") .. "\n"
end

--- The run `word` names, by its id or by the address of its page or of a
--- job of it; nil where it names none.
function Failed.run_id(word: string): integer?
  return math.tointeger(tonumber(word:match("^%d+$") or word:match("^https://.*/actions/runs/(%d+)")))
end

--- `driver.tl failed RUN`: 0 once it has said what failed, 2 for a line it
--- cannot read, 1 where there is no token or GitHub refused. `client`
--- stands in for the live one.
function Failed.command(words: {string}, client?: GithubApi.Client): integer
  local id = if #words == 1 then Failed.run_id(words[1]!) else nil end
  if id == nil then
    local _, _ = Fs.put(Fs.stderr, "driver.tl failed: takes one run, by its id or its page's address\n")
    return 2
  end
  local env = Env.all()
  local repository = env["GITHUB_REPOSITORY"] or ""
  if repository == "" then repository = "cosmic-lua/cosmic" end
  local called, answer = pcall(function(): string
    return Failed.report(client or assert(GithubApi.live(env)), repository, id)
  end)
  if not called then
    local _, _ = Fs.put(Fs.stderr, "driver.tl failed: " .. tostring(answer) .. "\n")
    return 1
  end
  assert(Fs.put(Fs.stdout, answer))
  return 0
end

return Failed
