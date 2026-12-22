--- What `driver.tl failed` says of a run: each failure once, with the jobs
--- that said it and main's state.
local Failed = require("ci.failed")
local GithubApi = require("ci.github_api")
local Json = require("cosmic.json")

local RUNS <const> = "repos/o/r/actions/workflows/ci.yml/runs?branch=main&event="
local PAGE <const> = "&status=completed&per_page=50"

--- A client that answers the paths `answers` names, and refuses any other.
local function client_of(answers: {string:string}): GithubApi.Client
  return { base = "https://api.test",
    fetch = function(_url: string, _path: string): boolean, string return false, "no download" end,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local body = answers[(request.url:gsub("^https://api%.test/", ""))]
      if body == nil then
        return { status = 404, headers = {}, body = '{"message":"Not Found"}' }, ""
      end
      return { status = 200, headers = {}, body = body }, ""
    end }
end

local function run_json(id: integer, event: string, conclusion: string, hour: integer): string
  return assert(Json.encode_any({ id = id, path = ".github/workflows/ci.yml", event = event, head_branch = "main", status = "completed", run_attempt = 2, conclusion = conclusion,
    created_at = ("2026-12-22T%02d:00:00Z"):format(hour) }))
end

--- One job of a run: `said` is nil where it passed.
local record Job
  id: integer
  name: string
  said?: {string}
end

--- Puts the jobs of the run `id` and what they said in `answers`.
local function jobs(answers: mut {string:string}, id: integer, listed: {Job})
  local items: mut {string} = {}
  for _, job in ipairs(listed) do
    local said = job.said
    items[#items + 1] = assert(Json.encode_any({ id = job.id, name = job.name,
      conclusion = if said == nil then "success" else "failure" end }))
    if said ~= nil then
      local notes: mut {string} = { '{"annotation_level":"failure","message":"Process completed with exit code 1."}' }
      for _, line in ipairs(said) do
        notes[#notes + 1] = assert(Json.encode_any({ annotation_level = "failure", title = "suite", message = line }))
      end
      answers["repos/o/r/check-runs/" .. tostring(job.id) .. "/annotations?per_page=100"] = "[" .. table.concat(notes, ",") .. "]"
    end
  end
  answers["repos/o/r/actions/runs/" .. tostring(id) .. "/jobs?filter=latest&per_page=100"] =
    '{"jobs":[' .. table.concat(items, ",") .. "]}"
end

local function main_runs(answers: mut {string:string}, scheduled: {string}, by_hand: {string})
  answers[RUNS .. "schedule" .. PAGE] = '{"workflow_runs":[' .. table.concat(scheduled, ",") .. "]}"
  answers[RUNS .. "workflow_dispatch" .. PAGE] = '{"workflow_runs":[' .. table.concat(by_hand, ",") .. "]}"
end

local function has(text: string, needle: string)
  assert(text:find(needle, 1, true) ~= nil, "the report lacks " .. needle .. ":\n" .. text)
end

--- A failed run 7, whose jobs fail the test c in two places with other
--- figures, the test d in one, and a finding in another.
local function failed_run(): mut {string:string}
  local answers: mut {string:string} = { ["repos/o/r/actions/runs/7"] = run_json(7, "push", "failure", 9) }
  jobs(answers, 7, {
    { id = 71, name = "linux-x86_64", said = { "test: FAIL  a.b_test test_c: took 12 ms", "test: FAIL  a.b_test test_d: no" } },
    { id = 72, name = "alpine-x86_64", said = { "test: FAIL  a.b_test test_c: took 15 ms" } },
    { id = 73, name = "check", said = { "error: process exited with code 4", "a.tl:1:2: no (unused)", "a.tl:9:2: no (unused)" } },
    { id = 74, name = "product", said = { "error: process exited with code 4",
      "cosmic: boot: the tree did not build, so no tool is written from it", "error: 1 compilation errors",
      "error: the compiler refuses the tree, so this job ends before its tests" } },
    { id = 75, name = "linux-aarch64" },
    { id = 76, name = "ci", said = {} },
  })
  return answers
end

--- Main's newest full run is the newer of the two events', a cancelled
--- one and the run asked of passed over. What it failed is main's too,
--- by the test's name and not its message; nothing is said of main for a
--- line that names no test, though main says the same. Where main's run
--- says less than it failed, that is said.
local function test_each_failure_is_said_once_with_mains_state()
  local answers = failed_run()
  main_runs(answers, { run_json(5, "schedule", "failure", 6), run_json(7, "schedule", "failure", 9) },
    { run_json(6, "workflow_dispatch", "cancelled", 8), run_json(4, "workflow_dispatch", "success", 5) })
  jobs(answers, 5, {
    { id = 51, name = "macos-aarch64", said = { "test: FAIL  a.b_test test_c: took 99 ms", "error: process exited with code 4" } },
    { id = 52, name = "linux-x86_64" },
    { id = 53, name = "linux-aarch64", said = { "a.tl:1:2: no (unused)" } },
    { id = 54, name = "alpine-x86_64", said = {} },
    { id = 55, name = "gate", said = {} },
  })
  local text = Failed.report(client_of(answers), "o/r", 7)
  has(text, "main's newest full run: 5 (schedule on main, attempt 2, failure, 2026-12-22T06:00:00Z)\n")
  has(text, "test: FAIL  a.b_test test_c: took 12 ms\n  failed on: linux-x86_64, alpine-x86_64\n  main: failed too, on macos-aarch64\n")
  has(text, "test: FAIL  a.b_test test_d: no\n  failed on: linux-x86_64\n  main: that run does not show it failed\n")
  has(text, "a.tl:1:2: no (unused)\n  failed on: check\n\na.tl:9:2: no (unused)\n  failed on: check\n\n")
  has(text, "\ncancelled, out of time, or failed with no line that says why (read the log): product\n")
  has(text, "\nin main's run, cancelled, out of time, or failed with no line that says why: alpine-x86_64\n")
  answers["repos/o/r/actions/runs/5/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":51,"name":"macos-aarch64","conclusion":"cancelled"}]}'
  has(Failed.report(client_of(answers), "o/r", 7), "\nin main's run, cancelled, out of time, or failed with no line that says why: macos-aarch64\n")
  has(text, "4 failures, 2 tests among them; main's run shows 1 of those failed too\n")
  assert(text:find("took 15 ms", 1, true) == nil and text:find("exited with code", 1, true) == nil, text)
end

--- A full run of main that passed shows no failure, and its jobs are not read.
local function test_a_green_main_shows_no_failure()
  local answers = failed_run()
  main_runs(answers, {}, { run_json(6, "workflow_dispatch", "success", 8) })
  local text = Failed.report(client_of(answers), "o/r", 7)
  has(text, "test_d: no\n  failed on: linux-x86_64\n  main: that run does not show it failed\n")
  has(text, "4 failures, 2 tests among them; main's run shows 0 of those failed too\n")
end

local function test_a_main_with_no_full_run_is_said()
  local answers = failed_run()
  main_runs(answers, {}, {})
  local text = Failed.report(client_of(answers), "o/r", 7)
  has(text, "main has no full run to compare it with\n")
  assert(text:find("  main:", 1, true) == nil, text)
end

--- GitHub keeps ten annotations of a step, so ten lines may not be all.
local function test_a_full_list_is_said_to_be_cut()
  local answers: mut {string:string} = { ["repos/o/r/actions/runs/7"] = run_json(7, "push", "failure", 9) }
  local lines: mut {string} = {}
  for i = 1, 10 do
    lines[i] = "test: FAIL  a.b_test test_n" .. tostring(i) .. ": no"
  end
  jobs(answers, 7, { { id = 71, name = "linux-x86_64", said = lines } })
  main_runs(answers, {}, {})
  local text = Failed.report(client_of(answers), "o/r", 7)
  has(text, "so more may have failed on: linux-x86_64\n")
  jobs(answers, 5, { { id = 51, name = "macos-aarch64", said = lines } })
  main_runs(answers, { run_json(5, "schedule", "failure", 6) }, {})
  has(Failed.report(client_of(answers), "o/r", 7), "so main's run may have failed more on: macos-aarch64\n")
end

local function test_a_run_that_failed_nothing_asks_no_more()
  local answers: mut {string:string} = { ["repos/o/r/actions/runs/7"] = run_json(7, "push", "success", 9) }
  jobs(answers, 7, { { id = 71, name = "linux-x86_64" } })
  has(Failed.report(client_of(answers), "o/r", 7), "no job of it failed\n")
end

--- The job that chooses the others is no join: where it fails and says
--- nothing, it is named.
local function test_a_silent_first_job_is_named()
  local answers = failed_run()
  jobs(answers, 7, { { id = 71, name = "jobs", said = {} },
    { id = 72, name = "github.event_name == 'push' && 'ci' || 'gate'", said = {} } })
  main_runs(answers, {}, {})
  has(Failed.report(client_of(answers), "o/r", 7), "\ncancelled, out of time, or failed with no line that says why (read the log): jobs\n")
  jobs(answers, 7, { { id = 71, name = "jobs" }, { id = 72, name = "ci", said = {} } })
  has(Failed.report(client_of(answers), "o/r", 7), "(read the log): ci\n")
end

--- A job that still runs has not ended, and a run that no job explains did not pass.
local function test_a_run_that_did_not_end_well_is_not_said_to_be_clean()
  local answers: mut {string:string} = { ["repos/o/r/actions/runs/7"] =
      '{"id":7,"event":"push","path":".github/workflows/ci.yml","status":"in_progress","conclusion":null,"created_at":"2026-12-22T09:00:00Z"}' }
  main_runs(answers, {}, {})
  answers["repos/o/r/actions/runs/7/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":71,"name":"check","conclusion":null}]}'
  has(Failed.report(client_of(answers), "o/r", 7), "\nstill running, cancelled, out of time, or failed with no line that says why (read the log): check\n")
  answers["repos/o/r/actions/runs/7"] = run_json(7, "push", "startup_failure", 9)
  jobs(answers, 7, {})
  has(Failed.report(client_of(answers), "o/r", 7), "no job of it says why it did not pass\n")
  answers["repos/o/r/actions/runs/7"] = run_json(7, "push", "cancelled", 9)
  answers["repos/o/r/actions/runs/7/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":71,"name":"check","conclusion":"cancelled"}]}'
  has(Failed.report(client_of(answers), "o/r", 7), "\ncancelled, out of time, or failed with no line that says why (read the log): check\n")
end

--- Main's full runs are ci.yml's, so another workflow's run is compared with none.
local function test_a_run_of_another_workflow_is_not_compared()
  local answers = failed_run()
  answers["repos/o/r/actions/runs/7"] = (assert(answers["repos/o/r/actions/runs/7"]):gsub("ci%.yml", "find.yml"))
  local text = Failed.report(client_of(answers), "o/r", 7)
  has(text, "it is no run of ci.yml")
  has(text, "4 failures\n")
end

local function test_a_run_is_named_by_its_id_or_its_page()
  assert(Failed.run_id("51169750062", "o/r") == 51169750062)
  assert(Failed.run_id("https://github.com/o/r/actions/runs/12/job/34?pr=5", "o/r") == 12)
  for _, word in ipairs({ "5169x", "https://github.com/o/r/pull/12", "https://github.com/o/other/actions/runs/12",
      "https://github.com/o/r/actions/runs/12/attempts/1" }) do
    assert(Failed.run_id(word, "o/r") == nil, word)
  end
  assert(Failed.command({}) == 2 and Failed.command({ "7", "8" }) == 2 and Failed.command({ "x" }) == 2)
  -- GitHub's refusal is the command's failure.
  assert(Failed.command({ "7" }, client_of({})) == 1)
end
