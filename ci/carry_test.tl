--- [`Carry`]'s steps against a fake API and a recorded step.
local Carry = require("ci.carry")
local GithubApi = require("ci.github_api")
local GithubApiFake = require("ci.github_api_fake")
local StepFake = require("ci.step_fake")

local SHA <const> = ("ab12"):rep(10)
local ENV <const>: {string:string} = { GITHUB_SHA = SHA, GITHUB_REPOSITORY = "o/r" }
local LISTING <const> = "repos/o/r/actions/workflows/ci.yml/runs?head_sha=" .. SHA .. "&event=push&status=success&per_page=100"

--- A run as GitHub lists it: a green train's of SHA, but for what `other` replaces.
local function run_of(id: integer, other?: {string:string}): string
  local said = other or {}
  return ('{"id":%d,"event":"%s","head_branch":"%s","head_sha":"%s","conclusion":"%s","head_repository":{"full_name":"%s"}}'):format(
    id, said["event"] or "push", said["branch"] or "train/run-1-1", said["sha"] or SHA, said["conclusion"] or "success",
    said["home"] or "o/r")
end

--- What `find` outputs where GitHub lists `runs`, or answers `body`.
local function found(runs: {string}, body?: string): string
  local fake = GithubApiFake.new(function(_method: string, path: string): GithubApi.Reply?
    if path == LISTING then
      return GithubApiFake.reply(body or '{"workflow_runs":[' .. table.concat(runs, ",") .. "]}")
    end
    return nil
  end)
  local step = StepFake.new()
  assert(Carry.find(ENV, step.step, fake.client) == 0)
  assert(#fake.calls == 1 and #step.printed == 1)
  return StepFake.text(step.outputs)
end

--- Only a green run of a train's push, in this repository, of this very commit is taken; the newest where there are more.
local function test_find_takes_a_green_trains_run_of_the_commit()
  assert(found({ run_of(7) }) == "run=7\n")
  assert(found({ run_of(9), run_of(7) }) == "run=9\n")
  local others: {{string:string}} = {
    { branch = "main" }, { branch = "find/1-1" }, { branch = "a/train/1" }, { event = "workflow_dispatch" },
    { conclusion = "failure" }, { sha = ("cd34"):rep(10) }, { home = "fork/r" },
  }
  for _, other in ipairs(others) do
    assert(found({ run_of(3, other) }) == "")
    assert(found({ run_of(3, other), run_of(7) }) == "run=7\n")
  end
end

--- A lookup that finds nothing, or fails, names no run and fails no job.
local function test_a_lookup_that_fails_names_no_run()
  assert(found({}) == "")
  assert(found({}, "not json") == "")
  assert(found({}, "{}") == "")
  local refused = GithubApiFake.new(function(_method: string, _path: string): GithubApi.Reply?
    return GithubApiFake.reply('{"message":"no"}', 503)
  end)
  for _, client in ipairs({ refused.client }) do
    local step = StepFake.new()
    assert(Carry.find(ENV, step.step, client) == 0 and #step.outputs == 0)
    assert(assert(step.printed[1]):find("every test runs again", 1, true) ~= nil)
  end
  local step = StepFake.new()
  assert(Carry.find(ENV, step.step, nil, "no token") == 0 and #step.outputs == 0)
  assert(step.printed[1] == "carry-find: no token; every test runs again")
end

--- What `keys` outputs for linux-x86_64 where the train's job wrote `text`.
local function keys(text: string): string
  local step = StepFake.new()
  assert(Carry.keys("linux-x86_64", text, step.step) == 0)
  return StepFake.text(step.outputs)
end

--- Each cache is named only as its own kind, of the job's own leg, ended by a digest: a name is a whole line, so no text
--- of the file writes another output.
local function test_keys_names_only_the_legs_own_caches()
  local verdicts, compiles = "verdicts-linux-x86_64-f265e97c-0de7cf39-25769502", "compiles-linux-x86_64-0123abcd"
  assert(keys(verdicts .. "\n" .. compiles .. "\n") == "verdicts=" .. verdicts .. "\ncompiles=" .. compiles .. "\n")
  assert(keys(compiles .. "\n") == "compiles=" .. compiles .. "\n")
  for _, text in ipairs({ "", "verdicts-linux-aarch64-0123\n", "verdicts-linux-x86_64-\n", "verdicts-linux-x86_64-0123-\n",
      "verdicts-linux-x86_64-0123 x\n", "checks-linux-x86_64-0123\n", "x" .. verdicts .. "\n", "run=7\n" }) do
    assert(keys(text) == "", text)
  end
end

--- The command refuses words it does not take, and a train that wrote no names fails no job.
local function test_the_command_takes_a_leg_and_a_file()
  assert(Carry.keys_command({ "linux-x86_64" }) == 2)
  assert(Carry.keys_command({}) == 2)
end
