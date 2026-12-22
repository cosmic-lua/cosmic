--- What `driver.tl runs` prints of a few days' runs, each day's list
--- answered by a fake of GitHub's API.
local Flags = require("cosmic.flags")
local GithubApi = require("ci.github_api")
local Runs = require("ci.runs")
local Time = require("cosmic.time")

local NOW <const> = "2026-12-22T01:00:00Z"
local ENV <const>: {string:string} = { GITHUB_REPOSITORY = "o/r" }

--- What one line answered, and the paths it asked for.
local record Asked
  answer: Runs.Answer
  paths: {string}
end

--- `driver.tl runs args`, at `NOW`, of an API that answers the paths below `runs`' own that `answers` names.
local function runs(args: {string}, answers: {string:string}): Asked
  local paths: mut {string} = {}
  local client: GithubApi.Client = { base = "https://api.test",
    fetch = function(_url: string, _path: string): boolean, string return false, "no download" end,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local path = (request.url:gsub("^https://api%.test/repos/o/r/actions/", ""))
      paths[#paths + 1] = path
      local body = answers[path]
      if body == nil then
        return { status = 404, headers = {}, body = '{"message":"Not Found"}' }, ""
      end
      local more = answers[path .. "&page=2"] ~= nil
      return { status = 200, body = body,
        headers = if more then { link = "<" .. request.url .. '&page=2>; rel="next"' } else {} end }, ""
    end }
  local got = assert(Flags.parse(args, 1, Runs.spec()))
  return { answer = Runs.answer(got, ENV, (assert(Time.parse_rfc3339(NOW))), client), paths = paths }
end

local function run_json(id: integer, more: string): string
  return '{"id":' .. tostring(id) .. ',"event":"push","head_branch":"train/1","head_sha":"abc","created_at":"2026-12-22T00:10:00Z",' .. more .. "}"
end

local DONE <const> = '"run_attempt":2,"status":"completed","conclusion":"failure","run_started_at":"2026-12-22T00:20:00Z","updated_at":"2026-12-22T00:40:05Z"'
local GOING <const> = '"run_attempt":1,"status":"in_progress","conclusion":null,"run_started_at":"2026-12-22T00:10:00Z","updated_at":"2026-12-22T00:30:00Z"'

local function list(count: integer, items: {string}): string
  return '{"total_count":' .. tostring(count) .. ',"workflow_runs":[' .. table.concat(items, ",") .. "]}"
end

local TODAY <const> = "workflows/ci.yml/runs?per_page=100&created=2026-12-22"
local BEFORE <const> = "workflows/ci.yml/runs?per_page=100&created=2026-12-21"

--- Each day is asked for alone, as GitHub lists 1000 runs of a query at
--- most. A run on two pages is one line, one that starts between them is
--- not missed, a time is the last attempt's, and
--- a run that has not ended has no end.
local function test_each_run_of_the_days_is_one_line()
  local asked = runs({ "--days", "2" }, {
    [TODAY] = list(2, { run_json(3, GOING), run_json(2, DONE) }),
    [TODAY .. "&page=2"] = list(3, { run_json(2, DONE) }),
    [BEFORE] = list(1, { run_json(1, DONE) }),
  })
  assert(asked.answer.code == 0, asked.answer.err)
  assert(asked.answer.out == table.concat({
    "id,event,branch,sha,attempt,conclusion,created,started,ended,seconds",
    "3,push,train/1,abc,1,in_progress,2026-12-22T00:10:00Z,2026-12-22T00:10:00Z,,",
    "2,push,train/1,abc,2,failure,2026-12-22T00:10:00Z,2026-12-22T00:20:00Z,2026-12-22T00:40:05Z,1205",
    "1,push,train/1,abc,2,failure,2026-12-22T00:10:00Z,2026-12-22T00:20:00Z,2026-12-22T00:40:05Z,1205",
  }, "\n") .. "\n", asked.answer.out)
end

--- `--jobs` asks once for each run that ended: the slowest leaves out the
--- join, a skipped job and one kept from the attempt before, and the failed
--- hold the join and the job kept.
local function test_the_jobs_of_a_run_that_ended_are_named()
  local asked = runs({ "--jobs", "--event", "push", "--branch", "fix#1" }, {
    [TODAY .. "&event=push&branch=fix%231"] = list(2, { run_json(3, GOING), run_json(2, DONE) }),
    ["runs/2/jobs?per_page=100"] = '{"jobs":[' .. table.concat({
      '{"name":"matrix.name","conclusion":"skipped","started_at":"2026-12-22T00:30:00Z","completed_at":"2026-12-22T00:10:00Z"}',
      '{"name":"check","conclusion":"failure","started_at":"2026-12-22T00:20:00Z","completed_at":"2026-12-22T00:25:00Z"}',
      '{"name":"product","conclusion":"success","started_at":"2026-12-22T00:20:00Z","completed_at":"2026-12-22T00:27:00Z"}',
      '{"name":"linux-x86_64","conclusion":"success","started_at":"2026-12-22T00:10:00Z","completed_at":"2026-12-22T00:19:00Z"}',
      '{"name":"macos-aarch64","conclusion":"failure","started_at":"2026-12-22T00:10:00Z","completed_at":"2026-12-22T00:19:00Z"}',
      '{"name":"ci","conclusion":"failure","started_at":"2026-12-22T00:00:00Z","completed_at":"2026-12-22T00:40:00Z"}',
      '{"name":"linux-aarch64","conclusion":"timed_out","started_at":null,"completed_at":null}' }, ",") .. "]}",
  })
  assert(asked.answer.code == 0, asked.answer.err)
  local out = asked.answer.out
  assert(out:find(",seconds,slowest,slowest_seconds,failed\n3,", 1, true) ~= nil and out:find(",,,,\n2,", 1, true) ~= nil and
      out:sub(-#",1205,product,420,check;macos-aarch64;ci;linux-aarch64\n") == ",1205,product,420,check;macos-aarch64;ci;linux-aarch64\n", out)
  assert(#asked.paths == 2, table.concat(asked.paths, " "))
end

--- An attempt that ran the join alone has no slowest job: not the one it
--- skipped, which GitHub ends before it starts.
local function test_an_attempt_that_ran_no_platform_job_names_none()
  local asked = runs({ "--jobs" }, {
    [TODAY] = list(1, { run_json(2, DONE) }),
    ["runs/2/jobs?per_page=100"] =
      '{"jobs":[{"name":"matrix.name","conclusion":"skipped","started_at":"2026-12-22T00:30:00Z","completed_at":"2026-12-22T00:10:00Z"}]}',
  })
  assert(asked.answer.out:find("\n2,.*,1205,,,\n$") ~= nil, asked.answer.out)
end

--- A list GitHub cuts short is refused: its count would be taken for the day's.
local function test_a_list_cut_short_is_refused()
  local asked = runs({}, { [TODAY] = list(1200, { run_json(3, DONE) }) })
  assert(asked.answer.code == 1 and asked.answer.out == "" and
      asked.answer.err:find("GitHub lists 1 of the 1200 runs of 2026-12-22", 1, true) ~= nil, asked.answer.err)
end

local function test_a_bad_line_and_a_refusal_are_told_apart()
  for _, args in ipairs({ { "--days", "0" }, { "--days", "91" }, { "--days", "x" }, { "--days", "1e0" }, { "--event", "a&b" },
      { "--workflow", "../x.yml" }, { "--workflow", ".." }, { "word" } }) do
    assert(runs(args, {}).answer.code == 2, table.concat(args, " "))
  end
  local refused = runs({}, {}).answer
  assert(refused.code == 1 and refused.err:find("^driver%.tl runs: GET repos/.*HTTP 404: Not Found\n$") ~= nil, refused.err)
  local tokenless = Runs.answer(assert(Flags.parse({}, 1, Runs.spec())), ENV, 0)
  assert(tokenless.code == 1 and tokenless.err:find("no GitHub token", 1, true) ~= nil, tokenless.err)
end
