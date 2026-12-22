local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local PrereleaseGate = require("ci.prerelease_gate")

local base <const> = "https://api.test/repos/owner/repo"
local head <const> = string.rep("a", 40)
local tip <const> = string.rep("b", 40)
local older <const> = string.rep("c", 40)
--- The commit the gate names a release of, as the API answers `commits/<sha>`.
local committed <const> = '{"commit":{"committer":{"date":"2026-12-19T23:59:59Z"}}}'
local releases_path <const> = "/releases?per_page=100"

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

--- The releases list's first page, holding a published release of
--- `commit` (none where nil) after a draft, a vendor bundle's release and
--- a release of `older` on a later day than the draft's.
local function releases_of(commit?: string): string
  local items: mut {string} = {
    '{"tag_name":"20991231-' .. tip .. '","draft":true}',
    '{"tag_name":"vendor-libs-0123","draft":false,"published_at":"2026-12-20T00:00:00Z"}',
  }
  if commit ~= nil then
    items[#items + 1] = '{"tag_name":"20261219-' .. commit .. '","draft":false,"published_at":"2026-12-19T09:00:00Z"}'
  end
  items[#items + 1] = '{"tag_name":"20261101-' .. older .. '","draft":false,"published_at":"2026-12-19T10:00:00Z"}'
  return "[" .. table.concat(items, ",") .. "]"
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
    [releases_path] = releases_of(head),
    ["/compare/" .. older .. "..." .. head .. "?per_page=1"] = '{"status":"ahead"}',
    ["/commits/" .. head] = committed,
  })
  local said = PrereleaseGate.gate(context(client, output))
  assert(said:find("publish follows", 1, true), said)
  assert(assert(Fs.read(output)) == "run_id=7\nhead_sha=" .. head .. "\nrelease=20261219-" .. head .. "\n")
  assert(table.concat(calls, "|") == "GET /actions/runs/7|GET /branches/main|GET /compare/" ..
      head .. "..." .. tip .. "?per_page=1|GET " .. releases_path .. "|GET /compare/" .. older .. "..." ..
      head .. "?per_page=1|GET /commits/" .. head, table.concat(calls, "|"))
  -- The tip itself, already a newest release's, needs no comparison with
  -- that release, nor with main.
  local at_tip = tmp .. "/tip"
  client, calls = fake({ ["/actions/runs/7"] = run_of(tip, "schedule", "success"), ["/branches/main"] = branch_at(tip),
    [releases_path] = releases_of(tip), ["/compare/" .. older .. "..." .. tip .. "?per_page=1"] = '{"status":"ahead"}',
    ["/commits/" .. tip] = committed })
  PrereleaseGate.gate(context(client, at_tip, tip))
  assert(#calls == 5 and not table.concat(calls, "|"):find(tip .. "..." .. tip, 1, true), table.concat(calls, "|"))
  assert(assert(Fs.read(at_tip)) == "run_id=7\nhead_sha=" .. tip .. "\nrelease=20261219-" .. tip .. "\n")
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

--- A re-run of an old full run of main passes every check above, but its
--- commit is older than the newest release's: the gate refuses it, so no
--- old build is published again. A commit the newest release's is behind
--- passes, and so does a repository with no release yet.
local function test_a_commit_older_than_the_newest_release_is_refused(tmp: string)
  local output = tmp .. "/output"
  local function answers(status: string, releases: string): mut {string:string}
    return {
      ["/actions/runs/7"] = run_of(head, "workflow_dispatch", "success"),
      ["/branches/main"] = branch_at(tip),
      ["/compare/" .. head .. "..." .. tip .. "?per_page=1"] = '{"status":"ahead"}',
      [releases_path] = releases,
      ["/commits/" .. head] = committed,
      ["/compare/" .. older .. "..." .. head .. "?per_page=1"] = '{"status":"' .. status .. '"}',
    }
  end
  for _, status in ipairs({ "behind", "diverged", "identical" }) do
    local client = fake(answers(status, releases_of()))
    local said = PrereleaseGate.gate(context(client, output))
    assert(said:find("^::warning::prerelease skipped: ") ~= nil, said)
    assert(said:find("older than a newest release's, " .. older, 1, true), said)
    assert(PrereleaseGate.command({}, context(client, output)) == 0)
  end
  assert(not assert(Fs.status(output)).exists, "an output was written")
  -- A promoted release counts, and a draft GitHub sends with a null
  -- publish time does not.
  local promoted = '[{"tag_name":"20991231-' .. tip .. '","draft":true,"published_at":null},' ..
    '{"tag_name":"20261101-' .. older .. '","draft":false,"prerelease":false,"published_at":"2026-12-19T10:00:00Z"}]'
  local said = PrereleaseGate.gate(context(fake(answers("behind", promoted)), output))
  assert(said:find(older, 1, true) ~= nil and not said:find(tip, 1, true), said)
  assert(not assert(Fs.status(output)).exists, "an output was written")
  -- A releases list GitHub does not send, or one that is no list, fails
  -- the gate rather than letting the run through.
  for _, releases in ipairs({ "", '{"message":"Bad credentials"}' }) do
    local fields = answers("ahead", releases)
    if releases == "" then fields[releases_path] = nil end
    local ok, why = pcall(PrereleaseGate.gate, context(fake(fields), output))
    assert(not ok, "a missing releases list passed: " .. releases)
    assert(tostring(why) ~= "", tostring(why))
  end
  assert(not assert(Fs.status(output)).exists, "an output was written")
  -- A tag's day need not grow along history: each release of the two
  -- newest days counts, so `older`, of a day before `head`'s release's
  -- but newer by history, refuses `head`. A third day's is not asked.
  local third = string.rep("e", 40)
  local days = '[{"tag_name":"20261219-' .. head .. '","draft":false,"published_at":"2026-12-19T09:00:00Z"},' ..
    '{"tag_name":"20261218-' .. older .. '","draft":false,"published_at":"2026-12-19T10:00:00Z"},' ..
    '{"tag_name":"20261101-' .. third .. '","draft":false,"published_at":"2026-11-01T10:00:00Z"}]'
  local client, calls = fake(answers("behind", days))
  said = PrereleaseGate.gate(context(client, output))
  assert(said:find("^::warning::prerelease skipped: ") ~= nil and said:find(older, 1, true) ~= nil, said)
  assert(not table.concat(calls, "|"):find(third, 1, true), table.concat(calls, "|"))
  assert(not assert(Fs.status(output)).exists, "an output was written")
  -- A commit newer than the newest release's passes.
  client = fake(answers("ahead", releases_of()))
  PrereleaseGate.gate(context(client, tmp .. "/ahead"))
  assert(assert(Fs.read(tmp .. "/ahead")) == "run_id=7\nhead_sha=" .. head .. "\nrelease=20261219-" .. head .. "\n")
  -- No release yet: nothing to compare.
  client, calls = fake(answers("behind", "[]"))
  PrereleaseGate.gate(context(client, tmp .. "/none"))
  assert(#calls == 5, table.concat(calls, "|"))
end

--- A release of a newest day whose commit the repository no longer holds
--- blocks nothing: it is passed over and named, and the other releases
--- still count. A compare that fails for a commit GitHub does hold, or
--- for any other reason, still fails the gate.
local function test_a_release_whose_commit_is_gone_is_passed_over(tmp: string)
  local output = tmp .. "/output"
  local lost = string.rep("e", 40)
  -- Two days of lost releases do not hide the days below them.
  local releases = '[{"tag_name":"20261220-' .. lost .. '","draft":false,"published_at":"2026-12-20T09:00:00Z"},' ..
    '{"tag_name":"20261219-' .. string.rep("d", 40) .. '","draft":false,"published_at":"2026-12-19T09:00:00Z"},' ..
    '{"tag_name":"20261101-' .. older .. '","draft":false,"published_at":"2026-11-01T10:00:00Z"}]'
  local function answers(status: string): mut {string:string}
    return {
      ["/actions/runs/7"] = run_of(head, "workflow_dispatch", "success"),
      ["/branches/main"] = branch_at(head),
      [releases_path] = releases,
      ["/commits/" .. head] = committed,
      ["/compare/" .. older .. "..." .. head .. "?per_page=1"] = '{"status":"' .. status .. '"}',
    }
  end
  local said = PrereleaseGate.gate(context(fake(answers("behind")), output))
  assert(said:find("older than a newest release's, " .. older, 1, true), said)
  assert(not assert(Fs.status(output)).exists, "an output was written")
  -- A commit GitHub holds, but does not compare.
  local held = answers("ahead")
  held["/commits/" .. lost] = committed
  local ok, why = pcall(PrereleaseGate.gate, context(fake(held), output))
  assert(not ok and tostring(why):find("/compare/" .. lost, 1, true) ~= nil and
      tostring(why):find("404", 1, true) ~= nil, tostring(why))
  -- A compare, or the look at the commit, that a server error answers.
  for _, failing in ipairs({ "/compare/" .. lost, "/commits/" .. lost }) do
    local client = fake(answers("ahead"))
    local send = client.send
    client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
      if request.url:find(failing, 1, true) ~= nil then
        return { status = 502, headers = {}, body = "" }, ""
      end
      return send(request)
    end
    ok, why = pcall(PrereleaseGate.gate, context(client, output))
    assert(not ok and tostring(why):find("502", 1, true) ~= nil, failing .. ": " .. tostring(why))
  end
  assert(not assert(Fs.status(output)).exists, "an output was written")
  said = PrereleaseGate.gate(context(fake(answers("ahead")), output))
  assert(said:find("\n::warning::passed over", 1, true) ~= nil and said:find("the releases of " .. lost, 1, true) ~= nil and said:find("publish follows", 1, true) ~= nil, said)
  assert(assert(Fs.read(output)):find("head_sha=" .. head, 1, true) ~= nil)
end

--- `main-history` holds HEAD_SHA to main's history, as the gate does,
--- and fails where it is off main.
local function test_main_history_holds_the_head_to_mains_history()
  local answers = { ["/branches/main"] = branch_at(tip),
    ["/compare/" .. head .. "..." .. tip .. "?per_page=1"] = '{"status":"ahead"}' }
  local code = -1
  assert(Env.with("REPOSITORY", "owner/repo", function()
    assert(Env.with("HEAD_SHA", head, function()
      code = PrereleaseGate.history_command({}, (fake(answers)))
      assert(code == 0, "a commit in main's history was refused")
      answers["/compare/" .. head .. "..." .. tip .. "?per_page=1"] = '{"status":"diverged"}'
      code = PrereleaseGate.history_command({}, (fake(answers)))
      assert(code == 1, "a commit off main passed")
    end))
    assert(Env.with("HEAD_SHA", nil, function()
      assert(PrereleaseGate.history_command({}, (fake(answers))) == 1, "no HEAD_SHA passed")
    end))
  end))
  local ok, why = pcall(PrereleaseGate.in_history, fake(answers), "owner/repo", "main", "named")
  assert(not ok and tostring(why):find("not a commit", 1, true) ~= nil, tostring(why))
end
