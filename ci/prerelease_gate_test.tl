local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local PrereleaseGate = require("ci.prerelease_gate")

local base <const> = "https://api.test/repos/owner/repo"
local head <const> = string.rep("a", 40)
local tip <const> = string.rep("b", 40)

--- A client that answers each path below the repository from `answers`
--- (a 404 where none), and records each request as "METHOD path".
local function fake(answers: {string:string}): GithubApi.Client, {string}
  local calls: mut {string} = {}
  return {
    base = "https://api.test",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local path = request.url:sub(#base + 1)
      calls[#calls + 1] = request.method .. " " .. path
      local answer = answers[path]
      if request.method ~= "GET" or answer == nil then
        return { status = 404, headers = {}, body = '{"message":"Not Found"}' }, ""
      end
      return { status = 200, headers = {}, body = answer }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }, calls
end

--- A run of `sha` from `repo`, as the API answers `actions/runs/7`.
local function run_of(sha: string, event: string, conclusion: string, repo?: string): string
  return '{"id":7,"event":"' .. event .. '","path":".github/workflows/ci.yml","status":"completed","conclusion":"' ..
    conclusion .. '","head_sha":"' .. sha .. '","head_branch":"main","head_repository":{"full_name":"' ..
    (repo or "owner/repo") .. '"}}'
end

local function branch_at(sha: string): string
  return '{"name":"main","commit":{"sha":"' .. sha .. '"}}'
end

local function context(client: GithubApi.Client, output: string, sha?: string): PrereleaseGate.Context
  return { client = client, repository = "owner/repo", run_id = "7", head_sha = sha or head, output = output }
end

--- A green full run of a commit main's tip descends from is written out
--- for `publish`; main is read as the branch, and compared by its commit,
--- so a tag named main answers nothing.
local function test_a_run_of_a_commit_in_mains_history_is_written_out(tmp: string)
  local output = tmp .. "/output"
  local client, calls = fake({
    ["/actions/runs/7"] = run_of(head, "workflow_dispatch", "success"),
    ["/branches/main"] = branch_at(tip),
    ["/compare/" .. head .. "..." .. tip .. "?per_page=1"] = '{"status":"ahead"}',
  })
  local said = PrereleaseGate.gate(context(client, output))
  assert(said:find("publish follows", 1, true), said)
  assert(assert(Fs.read(output)) == "run_id=7\nhead_sha=" .. head .. "\n")
  assert(table.concat(calls, "|") == "GET /actions/runs/7|GET /branches/main|GET /compare/" ..
      head .. "..." .. tip .. "?per_page=1", table.concat(calls, "|"))
  -- The tip itself needs no comparison.
  local at_tip = tmp .. "/tip"
  client, calls = fake({ ["/actions/runs/7"] = run_of(tip, "schedule", "success"), ["/branches/main"] = branch_at(tip) })
  PrereleaseGate.gate(context(client, at_tip, tip))
  assert(#calls == 2, table.concat(calls, "|"))
  assert(assert(Fs.read(at_tip)) == "run_id=7\nhead_sha=" .. tip .. "\n")
end

--- A commit main's history does not hold (a run dispatched on a tag or a
--- branch named main, off main) fails the gate and writes nothing.
local function test_a_commit_off_main_is_refused(tmp: string)
  local output = tmp .. "/output"
  for _, status in ipairs({ "diverged", "behind" }) do
    local client = fake({
      ["/actions/runs/7"] = run_of(head, "workflow_dispatch", "success"),
      ["/branches/main"] = branch_at(tip),
      ["/compare/" .. head .. "..." .. tip .. "?per_page=1"] = '{"status":"' .. status .. '"}',
    })
    local ok, why = pcall(PrereleaseGate.gate, context(client, output))
    assert(not ok, status .. " passed")
    assert(tostring(why):find("not in main's history", 1, true), tostring(why))
    assert(PrereleaseGate.command({}, context(client, output)) == 1)
  end
  assert(not assert(Fs.status(output)).exists, "an output was written")
end

--- The run must be what the caller named: its head, a green full run of
--- this repository; otherwise nothing is written.
local function test_the_run_must_be_a_green_full_run_of_the_commit(tmp: string)
  local output = tmp .. "/output"
  local cases: {string:string} = {
    ["the run's head is"] = run_of(tip, "workflow_dispatch", "success"),
    ["not a full run"] = run_of(head, "push", "success"),
    ["not a green one"] = run_of(head, "schedule", "failure"),
    ["is in fork/repo"] = run_of(head, "schedule", "success", "fork/repo"),
    ["not of ci.yml"] = run_of(head, "schedule", "success"):gsub("ci%.yml", "other.yml"),
    ["not of main"] = run_of(head, "schedule", "success"):gsub('"head_branch":"main"', '"head_branch":"topic"'),
    ["is in_progress"] = run_of(head, "schedule", "success"):gsub('"completed"', '"in_progress"'),
    ["answered run 8"] = run_of(head, "schedule", "success"):gsub('"id":7', '"id":8'),
  }
  for said, answer in pairs(cases) do
    local client = fake({ ["/actions/runs/7"] = answer, ["/branches/main"] = branch_at(head) })
    local ok, why = pcall(PrereleaseGate.gate, context(client, output))
    assert(not ok, said .. ": passed")
    assert(tostring(why):find(said, 1, true) ~= nil, said .. ": " .. tostring(why))
  end
  local bad, why = pcall(PrereleaseGate.gate, context(fake({}), output, "main"))
  assert(not bad, "a branch name passed as a commit")
  assert(tostring(why):find("not a commit", 1, true) ~= nil, tostring(why))
  local named: PrereleaseGate.Context = { client = fake({}), repository = "owner/repo", run_id = "7 ",
    head_sha = head, output = output }
  bad, why = pcall(PrereleaseGate.gate, named)
  assert(not bad and tostring(why):find("not a run id", 1, true) ~= nil, tostring(why))
  -- A compare GitHub cannot answer (a commit it does not hold) refuses.
  local unknown = fake({ ["/actions/runs/7"] = run_of(head, "schedule", "success"), ["/branches/main"] = branch_at(tip) })
  bad, why = pcall(PrereleaseGate.gate, context(unknown, output))
  assert(not bad and tostring(why):find("404", 1, true) ~= nil, tostring(why))
  assert(not assert(Fs.status(output)).exists, "an output was written")
end
