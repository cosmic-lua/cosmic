--- `train`, which lands ready pull requests together on one tested
--- commit. It runs against a git and an API that answer from tables and
--- keep every call; no test runs the host's git.
local GithubApi = require("ci.github_api")
local Test = require("cosmic.test")
local Train = require("ci.train")

local ORIGIN <const> = "https://api.test/"
local REPO <const> = "repos/owner/repo/"
local MAIN <const> = "refs/remotes/origin/main"
local TRAIN_SHA <const> = "beef"

--- What the fakes answer and saw.
local record World
  --- The JSON a GET of a path below REPO answers.
  get: mut {string:string}
  --- The step's clock.
  mut now: integer
  --- What git answers for a command line: "!" and output for a failure.
  --- A command that needs no answer is in [`SILENT`]; any other fails the test.
  git: mut {string:string}
  api: mut {string}
  ran: mut {string}
  --- Each git command line with no answer.
  unknown: mut {string}
  --- The status of a write whose "METHOD path" is a key.
  status: mut {string:integer}
  --- The environment each push was given.
  pushes: mut {{string:string}}
end

--- The commands that change the checkout or a ref, and say nothing read.
local SILENT <const>: {string} = { "fetch --no-tags origin ", "checkout --quiet --detach --force " .. "refs/remotes/origin/main",
  "merge --squash ", "reset --quiet --hard HEAD", "commit --no-verify --quiet --cleanup=verbatim --author=", "push --no-verify " }

local function world(): World
  return { now = 1000, get = {}, git = {}, api = {}, ran = {}, unknown = {}, status = {}, pushes = {} }
end

local function context(w: World): Train.Context
  return {
    client = {
      base = "https://api.test",
      send = function(request: GithubApi.Request): GithubApi.Reply?, string
        local path = request.url:sub(#ORIGIN + #REPO + 1)
        if request.method == "GET" then
          local body = w.get[path]
          -- No comment is there unless the test puts one.
          if body == nil and path:find("^issues/%d+/comments%?per_page=100$") ~= nil then
            body = "[]"
          end
          if path == "collaborators/ann/permission" then body = '{"permission":"write"}' end
          if path == "collaborators/bob/permission" then body = '{"permission":"read"}' end
          -- No train was made by hand unless the test makes one.
          if body == nil and path == "git/matching-refs/heads/train/hand-" then body = "[]" end
          if path == "collaborators/gone/permission" then
            return { status = 404, headers = {}, body = "{}" }, ""
          end
          if path == "collaborators/boss/permission" then body = '{"permission":"admin"}' end
          assert(body ~= nil, "an unexpected GET: " .. path)
          return { status = 200, headers = {}, body = body }, ""
        end
        w.api[#w.api + 1] = request.method .. " " .. path .. " " .. (request.body or "")
        local status = 200
        if request.method == "POST" and path:find("/labels$") == nil then status = 201 end
        if request.method == "DELETE" and path:find("^issues/comments/") ~= nil then
          status = 204
        end
        return { status = w.status[request.method .. " " .. path] or status, headers = {}, body = "{}" }, ""
      end,
      fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
    },
    repository = "owner/repo", name = "run-77-1", most = 3, push_token = "app-token", now = w.now, writers = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      local line = table.concat(argv, " ")
      w.ran[#w.ran + 1] = line
      if env ~= nil then w.pushes[#w.pushes + 1] = env end
      local answer = w.git[line]
      if answer == nil then
        for _, start in ipairs(SILENT) do
          if line:sub(1, #start) == start then return { ok = true, output = "" } end
        end
        -- Outside the step's own pcall, which would take an error raised here.
        w.unknown[#w.unknown + 1] = line
        return { ok = false, output = "" }
      end
      if answer:sub(1, 1) == "!" then return { ok = false, output = answer:sub(2) } end
      return { ok = true, output = answer }
    end,
  }
end

--- One step, every git command of it one the test answers.
local function step(w: World): string
  local said = Train.step(context(w))
  assert(#w.unknown == 0, "git was asked: " .. table.concat(w.unknown, "\n"))
  return said
end

--- An open pull request, as JSON, its head `h<number>`.
local function pull(number: integer, ...: string): string
  local labels: mut {string} = {}
  for _, name in ipairs({ ... }) do
    labels[#labels + 1] = '{"name":"' .. name .. '"}'
  end
  return ('{"number":%d,"state":"open","title":"Fix %d","draft":false,"user":{"login":"ann","type":"User"},"labels":[%s],' ..
    '"head":{"ref":"b","sha":"aa%d","repo":{"full_name":"owner/repo"}},"base":{"ref":"main","sha":"m"}}'):format(
      number, number, table.concat(labels, ","), number)
end

local CHECK <const> = '{"check_runs":[{"status":"completed","conclusion":"%s","started_at":"2026-12-22T03:00:00Z","app":{"slug":"%s"}}]}'

--- The search of main for the commit that holds `number` at its head.
local function landed_line(number: integer): string
  return ("log --format=%%H --fixed-strings --grep=Landed-from: #%d at aa%d "):format(number, number) .. MAIN
end

--- The trains' own comment `id`, as JSON, saying `text`.
local function own(id: integer, text: string): string
  return ('{"id":%d,"user":{"login":"github-actions[bot]"},"body":"<!-- cosmic-train -->\\n%s"}'):format(id, text)
end

--- Makes the trains' comment on pull request `number` name its head as `state`.
local function stands(w: World, number: integer, state: string)
  w.get["issues/" .. tostring(number) .. "/comments?per_page=100"] =
    "[" .. own(8, "<!-- " .. state .. " aa" .. tostring(number) .. " -->\\nx") .. "]"
end

--- Makes `numbers` open pull requests labelled `labels`,
--- each with a passed gate and one commit that applies.
local function open(w: World, numbers: {integer}, ...: string)
  local items: mut {string} = {}
  for _, number in ipairs(numbers) do
    items[#items + 1] = pull(number, ...)
    local head = "aa" .. tostring(number)
    w.get["commits/" .. head .. "/check-runs?check_name=review-rehearsal&filter=latest&per_page=100"] = '{"check_runs":[]}'
    w.get["commits/" .. head .. "/check-runs?check_name=gate&filter=latest&per_page=100"] =
      CHECK:format("success", "github-actions")
    w.get["pulls/" .. tostring(number)] = pull(number)
    w.git["rev-parse refs/train/" .. tostring(number)] = head .. "\n"
    w.git["merge-base " .. MAIN .. " " .. head] = "base\n"
    w.git["rev-list --count --no-merges base.." .. head] = "1\n"
    w.git["log --reverse --no-merges --format=%b base.." .. head] = "Why.\n\nLanded-from: #9 at 99\n"
    w.git["log --reverse --no-merges --format=%an <%ae> base.." .. head] = "A <a@b>\n"
    w.git["diff --name-only --no-renames -z base " .. head] = "a.tl\0"
    w.git["merge-tree --write-tree --no-messages " .. MAIN .. " " .. head] = "tree" .. head .. "\n"
    w.git[landed_line(number)] = ""
  end
  w.git["rev-parse " .. MAIN .. "^{tree}"] = "maintree\n"
  w.git["diff --cached --quiet"] = "!"
  w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] = "[" .. table.concat(items, ",") .. "]"
end

--- Makes a train of `numbers` whose run of ci is `status`, `conclusion`, `attempt`.
local function train(w: World, numbers: {integer}, status: string, conclusion: string, attempt: integer)
  w.get["git/matching-refs/heads/train/run-"] = '[{"ref":"refs/heads/train/run-5-1","object":{"sha":"' .. TRAIN_SHA .. '"}}]'
  w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    ('{"workflow_runs":[{"id":3,"status":"%s","conclusion":%s,"run_attempt":%d}]}'):format(
      status, if conclusion == "" then "null" else '"' .. conclusion .. '"' end, attempt)
  w.get["commits/" .. TRAIN_SHA .. "/check-runs?check_name=ci&filter=latest&per_page=100"] =
    CHECK:format("success", "github-actions")
  local commits: mut {string} = {}
  for _, number in ipairs(numbers) do
    local commit = "c" .. tostring(number)
    commits[#commits + 1] = commit
    w.git["log -1 --format=%B " .. commit] = ("Fix (#%d)\n\nLanded-from: #9 at 99\n\nLanded-from: #%d at aa%d\n\n"):format(
      number, number, number)
  end
  w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = "!"
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = ""
  w.git["rev-list --reverse " .. MAIN .. ".." .. TRAIN_SHA] = table.concat(commits, "\n") .. "\n"
end

--- The place of the first line of `lines` that starts with `text`, nil for none.
local function at(lines: {string}, text: string): integer?
  for i, line in ipairs(lines) do
    if line:sub(1, #text) == text then return i end
  end
  return nil
end

local PUSH <const> = "push --no-verify "
local TO <const> = "https://github.com/owner/repo.git "
local NEW_TRAIN <const> = PUSH .. "--force-with-lease=refs/heads/train/run-77-1: " .. TO .. "HEAD:refs/heads/train/run-77-1"
local TO_MAIN <const> = PUSH .. TO .. TRAIN_SHA .. ":refs/heads/main"

local HAND_TO_MAIN <const> = PUSH .. "origin " .. TRAIN_SHA .. ":refs/heads/main"

--- The first train holds each ready pull request as one commit that names
--- it last, the security ones first, and its push alone holds the App's
--- token, outside the arguments.
local function test_a_train_is_built_of_the_ready_pull_requests()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2 })
  w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] = "[" .. pull(1) .. "," ..
    pull(2, "security") .. "," .. pull(3):gsub('"draft":false', '"draft":true') .. "]"
  w.git[landed_line(3)] = ""
  local said = step(w)
  assert(said == "not ready, it is a draft: #3\ntrain/run-77-1 holds 2: #2, #1", said)
  local first = assert(at(w.ran, "commit --no-verify --quiet --cleanup=verbatim --author=A <a@b> --message=Fix 2 (#2)\n\nWhy."))
  local message = assert(w.ran[first])
  assert(message:sub(-#"\n\nLanded-from: #2 at aa2\n") == "\n\nLanded-from: #2 at aa2\n", message)
  assert(w.ran[#w.ran] == NEW_TRAIN, w.ran[#w.ran])
  assert(#w.pushes == 1 and assert(w.pushes[1])["GIT_CONFIG_VALUE_0"] == "AUTHORIZATION: basic eC1hY2Nlc3MtdG9rZW46YXBwLXRva2Vu")
  local on = "<!-- cosmic-train -->\\nOn [`train/run-77-1`](https://github.com/owner/repo/actions/workflows/ci.yml" ..
    "?query=branch%3Atrain%2Frun-77-1), which holds #2, #1. It lands when the train's full tests pass."
  assert(#w.api == 2 and at(w.api, "POST issues/2/comments") == 1 and at(w.api, "POST issues/1/comments") == 2)
  assert(assert(w.api[1]):gsub("\\/", "/"):find(on, 1, true) ~= nil, w.api[1])
end

--- The trains' comment is edited in place, another's that quotes its mark
--- is left alone, and a train goes on where one cannot be told.
local function test_a_pull_request_holds_one_comment()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3 })
  w.get["issues/1/comments?per_page=100"] = "[" .. own(7, "x"):gsub("github%-actions%[bot%]", "someone") .. "," .. own(6, "x") .. "," .. own(8, "x") .. "]"
  w.status["POST issues/2/comments"] = 500
  assert(step(w):find("holds 3: #1, #2, #3", 1, true) ~= nil)
  assert(#w.api == 4 and at(w.api, 'PATCH issues/comments/8 {"body":"<!-- cosmic-train -->') == 1 and
      at(w.api, "DELETE issues/comments/6") == 2 and at(w.api, "POST issues/3/comments") == 4,
    table.concat(w.api, "|"))
end

--- One that is put off is told by a new comment, and the old one goes: an
--- edit would tell nobody.
local function test_one_put_off_is_told_anew()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1 })
  w.get["issues/1/comments?per_page=100"] = "[" .. own(8, "x") .. "]"
  -- Someone deleted it meanwhile.
  w.status["DELETE issues/comments/8"] = 404
  w.git["merge-tree --write-tree --no-messages " .. MAIN .. " aa1"] = "maintree\n"
  step(w)
  assert(#w.api == 2 and at(w.api, "POST issues/1/comments") == 1 and at(w.api, "DELETE issues/comments/8") == 2,
    table.concat(w.api, "|"))
end

--- A draft, a branch of a fork, a gate that has not passed and a gate
--- that another app reported stay out.
local function test_a_pull_request_that_is_not_ready_stays_out()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3, 4, 5 })
  local checks = "/check-runs?check_name=%s&filter=latest&per_page=100"
  w.get["commits/aa3" .. checks:format("gate")] = CHECK:format("failure", "github-actions")
  w.get["commits/aa3" .. checks:format("ci")] = '{"check_runs":[]}'
  w.get["commits/aa4" .. checks:format("gate")] = CHECK:format("success", "another-app")
  w.get["commits/aa4" .. checks:format("ci")] = '{"check_runs":[]}'
  w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] = "[" ..
    pull(1):gsub('"draft":false', '"draft":true') .. "," ..
    pull(2):gsub("owner/repo", "fork/repo") .. "," .. pull(3) .. "," .. pull(4) .. "," ..
    pull(5):gsub('"draft":false', '"draft":false,"locked":true') .. "]"
  local said = step(w)
  assert(said:find("no train", 1, true) ~= nil, said)
  assert(#w.pushes == 0 and #w.api == 0, said)
end

--- One that an App, or someone who may not push here, opened of a branch in
--- this repository waits for an approval of its very head by a person who may.
local function test_a_strangers_pull_request_waits_for_an_approval()
  local one <const> = '{"state":"%s","commit_id":"%s","user":{"login":"%s","type":"%s"}}'
  local review <const> = "[" .. one .. "]"
  local yes = one:format("APPROVED", "aa1", "ann", "User")
  local cases: {{string|boolean}} = {
    { review:format("APPROVED", "aa1", "ann", "User"), true },
    { review:format("COMMENTED", "aa1", "ann", "User"), false },
    { review:format("APPROVED", "older", "ann", "User"), false },
    { review:format("APPROVED", "aa1", "bob", "User"), false },
    { review:format("APPROVED", "aa1", "ann", "Bot"), false },
    { review:format("APPROVED", "aa1", "gone", "User"), false },
    { review:format("APPROVED", "aa1", "boss", "User"), true },
    -- The last word of each counts, and one who asks for changes stops it.
    { "[" .. yes .. "," .. one:format("CHANGES_REQUESTED", "aa1", "ann", "User") .. "]", false },
    { "[" .. one:format("CHANGES_REQUESTED", "aa1", "ann", "User") .. "," .. yes .. "]", true },
    { "[" .. yes .. "," .. one:format("CHANGES_REQUESTED", "older", "boss", "User") .. "]", false },
    { "[" .. yes .. "," .. one:format("COMMENTED", "aa1", "ann", "User") .. "]", true },
    { "[]", false },
  }
  for _, who in ipairs({ '{"login":"bob","type":"User"}', '{"login":"ann","type":"Bot"}', "null" }) do
    for i, case in ipairs(cases) do
      local w = world()
      w.get["git/matching-refs/heads/train/run-"] = "[]"
      open(w, { 1 })
      w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] =
        "[" .. pull(1):gsub('{"login":"ann","type":"User"}', who) .. "]"
      w.get["pulls/1/reviews?per_page=100"] = tostring(case[1])
      assert((step(w):find("holds 1: #1", 1, true) ~= nil) == case[2], who .. " case " .. tostring(i))
    end
  end
end

--- A head that was put off stays off, and a push or a deleted comment lets
--- it board; another's comment that says so holds nothing.
local function test_a_head_put_off_stays_off()
  local off <const> = own(8, "<!-- off aa1 -->\\nx")
  local cases: {{string|boolean}} = {
    { off, false },
    { own(7, "x") .. "," .. off, false },
    { off .. "," .. own(9, "x"), true },
    { own(8, "<!-- off older -->\\nx"), true },
    { own(8, "x\\n<!-- off aa1 -->\\n"), true },
    { off:gsub("github%-actions%[bot%]", "someone"), true },
    { "", true },
  }
  for i, case in ipairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["issues/1/comments?per_page=100"] = "[" .. tostring(case[1]) .. "]"
    assert((step(w):find("holds 1: #1", 1, true) ~= nil) == case[2], "case " .. tostring(i))
  end
end

--- A train that is running, or just pushed, is left alone.
local function test_a_running_train_is_left_alone()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "in_progress", "", 1)
  local said = step(w)
  assert(said == "train/run-5-1 is in its run 3: in_progress", said)
  assert(#w.pushes == 0 and #w.api == 0)
end

--- A step whose push moves main, as git then sees it.
local function moving(w: World): Train.Context
  local c = context(w)
  local git = c.git
  return {
    client = c.client, repository = c.repository, name = c.name, most = c.most, push_token = c.push_token, now = c.now, writers = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      if table.concat(argv, " ") == TO_MAIN then
        w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = ""
      end
      return git(argv, env)
    end,
  }
end

--- A train that passed moves main to its commit, never forced, and its
--- branch goes. Each open pull request whose very head main holds is
--- then closed, whichever step moved main: one that only quotes such a
--- line is not.
local function test_a_train_that_passed_lands()
  for _, already in ipairs({ false, true }) do
    local w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, "completed", "success", 1)
    if already then w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = "" end
    w.git[landed_line(1)] = "c1\n"
    w.get["issues/1/comments?per_page=100"] = "[" .. own(8, "x") .. "]"
    -- One that cannot be told is closed all the same.
    if already then w.status["PATCH issues/comments/8"] = 500 end
    w.git[landed_line(2)] = "c1\n"
    local said = Train.step(moving(w))
    assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
    assert(said:find("train/run-5-1 landed: beef\ntrain/run-77-1 holds 1: #2", 1, true) == 1, said)
    assert((at(w.ran, TO_MAIN) == nil) == already, table.concat(w.ran, "\n"))
    assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/train/run-5-1:beef " .. TO .. ":refs/heads/train/run-5-1") ~= nil)
    assert(#w.api == 3 and at(w.api, 'PATCH pulls/1 {"state":"closed"}') == 2 and
        at(w.api, 'PATCH issues/comments/8 {"body":"<!-- cosmic-train -->\\nLanded on main as c1."}') == 1 and
        at(w.api, "POST issues/2/comments") == 3, table.concat(w.api, "|"))
  end
end

--- Where main moved, the commit holds no passed `ci`, or a pull request
--- was withdrawn or pushed to while the train ran, nothing lands or
--- closes, and the next train is built.
local function test_a_train_that_may_not_land_is_built_again()
  local checks = "commits/" .. TRAIN_SHA .. "/check-runs?check_name=ci&filter=latest&per_page=100"
  local cases: {string:function(World)} = {
    ["no passed ci check"] = function(w: World)
      w.get[checks] = CHECK:format("failure", "github-actions")
    end,
    ["#1 was closed"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub('"open"', '"closed"')
    end,
    ["#1 was closed, pushed"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub("aa1", "newer")
    end,
    ["#1 was closed, pushed to"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub('"ref":"main"', '"ref":"x"')
    end,
    ["#1 was closed, pushed to or made a draft"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub('"draft":false', '"draft":true')
    end,
  }
  for why, change in pairs(cases) do
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, "completed", "success", 1)
    change(w)
    local said = step(w)
    assert(said:find("is built again: ", 1, true) ~= nil and said:find(why, 1, true) ~= nil, why .. ": " .. said)
    assert(said:find("train/run-77-1 holds 1: #1", 1, true) ~= nil, said)
    assert(at(w.ran, TO_MAIN) == nil and #w.api == 2, table.concat(w.ran, "\n"))
    assert(assert(w.api[1]):find("passed but did not land: " .. (if why:find("^#1") ~= nil then "#1 was closed" else "" end), 1, true) ~= nil)
  end
end

--- A train that main moved past is built again, whatever its run does.
local function test_a_train_main_moved_past_is_built_again()
  for _, ends in ipairs({ { "in_progress", "" }, { "completed", "failure" }, { "completed", "success" } }) do
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, assert(ends[1]), assert(ends[2]), 1)
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    local said = step(w)
    assert(said:find("train/run-5-1 is built again: main moved\ntrain/run-77-1 holds 1: #1", 1, true) == 1, said)
    assert(at(w.ran, TO_MAIN) == nil and #w.api == 2 and w.api[1]!:find("main moved without it", 1, true) ~= nil, table.concat(w.api, "|"))
  end
end

--- A push to main that GitHub refuses raises and keeps the train, so the
--- next step pushes it again.
local function test_a_refused_push_to_main_keeps_the_train()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "success", 1)
  w.git[TO_MAIN] = "!"
  local ok, why = pcall(function() step(w) end)
  assert(not ok and tostring(why):find("the push to main was refused", 1, true) ~= nil, tostring(why))
  assert(#w.api == 0 and w.ran[#w.ran]!:find("merge-base", 1, true) == 1, w.ran[#w.ran])
end

--- A train someone pushed a commit to is dropped, and the next built.
local function test_a_train_with_a_strange_commit_is_dropped()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "success", 1)
  w.git["log -1 --format=%B c1"] = "A fix\n\nLanded-from: #1 at aa1\n\nMore.\n"
  local said = step(w)
  assert(said:find("is dropped", 1, true) ~= nil and said:find("holds 1: #1", 1, true) ~= nil and at(w.ran, TO_MAIN) == nil, said)
end

--- The newest check decides: a cancelled or skipped one says nothing, and
--- `ci` is read only where there is no `gate`.
local function test_the_newest_gate_decides()
  local one <const> = '{"status":"completed","conclusion":"%s","started_at":"2026-12-22T0%d:00:00Z","app":{"slug":"github-actions"}}'
  local function checks(...: string): string
    local items: mut {string} = {}
    for hour, conclusion in ipairs({ ... }) do
      items[#items + 1] = one:format(conclusion, hour)
    end
    return '{"check_runs":[' .. table.concat(items, ",") .. "]}"
  end
  local cases: {{string|boolean}} = {
    { checks("success", "cancelled", "skipped"), checks(), true },
    { checks("failure", "success"), checks(), true },
    { checks("success", "failure"), checks(), false },
    { checks("failure"), checks("success"), false },
    { checks("cancelled"), checks("success"), true },
    { checks(), checks("success"), true },
  }
  for i, case in ipairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["commits/aa1/check-runs?check_name=gate&filter=latest&per_page=100"] = tostring(case[1])
    w.get["commits/aa1/check-runs?check_name=ci&filter=latest&per_page=100"] = tostring(case[2])
    assert((step(w):find("holds 1: #1", 1, true) ~= nil) == case[3], "case " .. tostring(i))
  end
end

--- A rehearsal of the weekly review that failed holds its pull request
--- back; one that passed does not, and most pull requests have none.
local function test_a_failed_rehearsal_stays_out()
  for _, conclusion in ipairs({ "failure", "success" }) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["commits/aa1/check-runs?check_name=review-rehearsal&filter=latest&per_page=100"] =
      CHECK:format(conclusion, "github-actions")
    assert((step(w):find("holds 1: #1", 1, true) ~= nil) == (conclusion == "success"), conclusion)
  end
end

--- Where no suspect can board, the others do.
local function test_a_suspect_that_cannot_board_starves_no_other()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2 })
  w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] = "[" .. pull(1) ..
    "," .. pull(2) .. "]"
  stands(w, 1, "suspect")
  w.git["merge-base " .. MAIN .. " aa1"] = "!"
  assert(step(w):find("holds 1: #2", 1, true) ~= nil)
end

--- A train whose push started no run waits half an hour, then is taken
--- apart as one that failed, so it is not built again and again.
local function test_a_train_with_no_run_is_taken_apart()
  for _, late in ipairs({ false, true }) do
    local w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, "queued", "", 1)
    w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
      '{"workflow_runs":[]}'
    -- The step's clock is 1000 s past the epoch.
    w.git["log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ beef"] =
      if late then "1969-12-31T23:40:00Z\n" else "1970-01-01T00:10:00Z\n" end
    local said = step(w)
    assert((said == "train/run-5-1 has no run of ci yet") == not late, said)
    assert((at(w.api, "POST issues/1/comments") ~= nil) == late, table.concat(w.api, "|"))
  end
end

--- The first failure runs the failed jobs again.
local function test_a_first_failure_runs_again()
  local w = world()
  open(w, { 1, 2 })
  train(w, { 1, 2 }, "completed", "failure", 1)
  step(w)
  assert(#w.api == 1 and at(w.api, "POST actions/runs/3/rerun-failed-jobs") == 1, table.concat(w.api, "|"))
  assert(#w.pushes == 0)
end

--- A run GitHub will not run again is taken as one that failed twice.
local function test_a_refused_rerun_is_a_second_failure()
  local w = world()
  open(w, { 1, 2 })
  train(w, { 1, 2 }, "completed", "startup_failure", 1)
  w.status["POST actions/runs/3/rerun-failed-jobs"] = 403
  assert(step(w):find("suspects (2)", 1, true) ~= nil)
  -- One GitHub failed to answer is asked again.
  w.status["POST actions/runs/3/rerun-failed-jobs"] = 502
  Test.raises(function() step(w) end, "answered 502")
end

--- The second makes the train's pull requests the only suspects, and the
--- next train the first half of them.
local function test_a_second_failure_halves_the_train()
  local w = world()
  open(w, { 1, 2, 3, 4 })
  stands(w, 4, "suspect")
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  local c = context(w)
  local send = c.client.send
  c.client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    -- What is said is read after it.
    for number = 1, 4 do
      local body = request.body or ""
      if request.method ~= "GET" and body:find("<!-- suspect aa" .. tostring(number) .. " -->", 1, true) ~= nil then
        stands(w, number, "suspect")
      elseif request.method == "PATCH" and number == 4 and request.url:find("comments/8", 1, true) ~= nil and
          body:find("Waits for", 1, true) ~= nil then
        w.get["issues/4/comments?per_page=100"] = "[" .. own(8, "Waits") .. "]"
      end
    end
    return send(request)
  end
  local said = Train.step(c)
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  for number = 1, 3 do
    local told = assert(w.api[number])
    assert(told:find("POST issues/" .. tostring(number) .. "/comments", 1, true) == 1 and
        told:find("<!-- suspect aa" .. tostring(number) .. " -->\\nOff [", 1, true) ~= nil and
        told:find("which failed. Smaller trains", 1, true) ~= nil, told)
  end
  assert(w.api[4] == 'PATCH issues/comments/8 {"body":"<!-- cosmic-train -->\\nWaits for the next train."}', w.api[4])
  -- One on the next train is a suspect still, for a train that is built anew.
  assert(assert(w.api[5]):find("<!-- suspect aa1 -->\\nOn [", 1, true) ~= nil and #w.api == 6, w.api[5])
  assert(said:find("train/run-77-1 holds 2: #1, #2", 1, true) ~= nil, said)
end

--- One locked since, which takes no comment, stops nothing: it waits.
local function test_one_locked_since_is_left_alone()
  for _, members in ipairs({ { 5 }, { 4, 5 } }) do
    local w = world()
    open(w, members)
    local listed <const> = "pulls?state=open&base=main&sort=created&direction=asc&per_page=100"
    w.get[listed] = assert(w.get[listed]):gsub('"number":5,', '"number":5,"locked":true,')
    assert(w.get[listed]!:find("locked", 1, true) ~= nil)
    train(w, members, "completed", "failure", 2)
    assert(step(w):find("train/run-77-1 holds 1: #5", 1, true) == nil)
    assert(at(w.api, "POST issues/5/comments") == nil, table.concat(w.api, "|"))
  end
end

--- One pushed to while its train of several ran is no suspect, and hears that it is off.
local function test_one_pushed_to_since_is_no_suspect()
  local w = world()
  open(w, { 1, 2 })
  train(w, { 1, 2 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  step(w)
  assert(assert(w.api[1]):find("POST issues/2/comments", 1, true) == 1 and assert(w.api[1]):find("<!-- suspect aa2 -->", 1, true) ~= nil)
  assert(assert(w.api[2]):find("POST issues/1/comments", 1, true) == 1 and
      assert(w.api[2]):find("failed with an older push", 1, true) ~= nil and w.api[2]!:find("suspect", 1, true) == nil, w.api[2])
end

--- One that fails alone is put off, and is told what failed: long
--- text is cut, and still valid where the cut falls in a character.
local function test_one_that_fails_alone_is_put_off()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":8,"conclusion":"failure"}]}'
  w.get["check-runs/8/annotations?per_page=100"] = '[{"annotation_level":"failure","message":"x_test test_y: no' ..
    ("é"):rep(3000) .. '"}]'
  step(w)
  local told = assert(w.api[1])
  assert(told:find("<!-- off aa1 -->", 1, true) ~= nil and #w.api == 2, told)
  assert(told:find("POST issues/1/comments", 1, true) == 1 and told:find("x_test test_y: no", 1, true) ~= nil and
      told:find("actions/runs/3", 1, true) ~= nil and told:find("(cut)", 1, true) ~= nil and #told < 5100, told)
end

--- Makes `numbers` a train by hand at `hand`, made at second 900, whose run is `status`, `conclusion`.
local function by_hand(w: World, name: string, numbers: {integer}, status: string, conclusion: string)
  train(w, numbers, status, conclusion, 1)
  w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/' .. name .. '","object":{"sha":"' .. TRAIN_SHA .. '"}}]'
  w.get["actions/workflows/ci.yml/runs?event=push&branch=" .. name .. "&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    assert(w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"])
  w.get["git/matching-refs/heads/train/run-"] = "[]"
end

--- [`Train.by_hand`] of `words`, with git's own credentials. A push of main
--- moves it, as git then sees it.
local function hand(w: World, ...: string): string
  local c = context(w)
  return Train.by_hand({
    client = c.client, repository = c.repository, name = "", most = 0, push_token = "", now = c.now, writers = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      if table.concat(argv, " ") == HAND_TO_MAIN then
        w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = ""
      end
      return c.git(argv, env)
    end,
  }, { ... })
end

--- By hand, one that changes a workflow file, and was put off for it, boards
--- on the running train, and is pushed to origin with no token.
local function test_a_train_is_built_by_hand()
  local w = world()
  open(w, { 1, 2 })
  stands(w, 1, "off")
  train(w, { 3 }, "in_progress", "", 1)
  w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
  w.git["diff --name-only --no-renames -z base aa1"] = ".github/workflows/ci.yml\0"
  local said = hand(w, "1", "#2")
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  assert(said:find("train/hand-1-2-1000 is pushed, on train/run-5-1. ", 1, true) == 1, said)
  assert(w.ran[#w.ran] == PUSH .. "origin HEAD:refs/heads/train/hand-1-2-1000" and #w.pushes == 0 and #w.api == 0, w.ran[#w.ran])
  -- It stands on none that main moved past.
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
  assert(hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed. ", 1, true) == 1)
  -- One put off for anything else stays off.
  stands(w, 2, "off")
  Test.raises(function() hand(w, "1", "2") end, "#2 was put off")
  w.get["issues/2/comments?per_page=100"] = "[]"
  -- One that is not ready, or conflicts, stops it, and nothing is said on it.
  w.git["merge-tree --write-tree --no-messages " .. MAIN .. " aa2"] = "!"
  w.git["diff --name-only --diff-filter=U"] = "a.tl\n"
  Test.raises(function() hand(w, "1", "2") end, "#2: This branch conflicts with main")
  w.get["pulls/2"] = pull(2):gsub('"draft":false', '"draft":true')
  Test.raises(function() hand(w, "1", "2") end, "#2 cannot board: it is a draft")
  assert(#w.api == 0)
end

--- By hand, main moves to a train that passed, never forced, and to no other.
local function test_a_train_lands_by_hand()
  local name <const> = "train/hand-1-2-900"
  local cases: {string:function(World)} = {
    [""] = function(_w: World) end,
    ["has not finished"] = function(w: World) by_hand(w, name, { 1, 2 }, "in_progress", "") end,
    ["failed: "] = function(w: World) by_hand(w, name, { 1, 2 }, "completed", "failure") end,
    ["stands on a train that has not landed (#4)"] = function(w: World)
      by_hand(w, name, { 4, 1, 2 }, "completed", "success")
    end,
    ["main moved"] = function(w: World)
      w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    end,
    ["#2 was closed, pushed to"] = function(w: World)
      w.get["pulls/2"] = pull(2):gsub("aa2", "newer")
    end,
    ["no passed ci check"] = function(w: World)
      w.get["commits/" .. TRAIN_SHA .. "/check-runs?check_name=ci&filter=latest&per_page=100"] = '{"check_runs":[]}'
    end,
  }
  for why, change in pairs(cases) do
    local w = world()
    open(w, { 1, 2 })
    by_hand(w, name, { 1, 2 }, "completed", "success")
    change(w)
    if why == "" then
      assert(hand(w, name):find(name .. " landed: beef", 1, true) == 1)
      assert(at(w.ran, HAND_TO_MAIN) ~= nil and #w.api == 0)
    else
      Test.raises(function() hand(w, name) end, why)
      assert(at(w.ran, HAND_TO_MAIN) == nil, why)
    end
  end
  Test.raises(function() hand(world(), "train/hand-x") end, "there is no train of this name")
end

--- The action builds no train while one made by hand is to land, and
--- waits neither for one that failed nor for one that stands on what will
--- not land.
local function test_a_train_made_by_hand_goes_first()
  local function first(name: string, members: {integer}, status: string, conclusion: string, also?: function(World)): boolean
    local w = world()
    open(w, { 1 })
    open(w, { 2 })
    by_hand(w, name, members, status, conclusion)
    if also ~= nil then also(w) end
    local said = step(w)
    local waited = said:find(name .. " goes first: no train", 1, true) ~= nil
    assert((said:find("holds 1: #2", 1, true) == nil) == waited, said)
    return waited
  end
  assert(first("train/hand-1-900", { 1 }, "in_progress", ""))
  assert(first("train/hand-1-900", { 1 }, "completed", "success"))
  assert(not first("train/hand-1-900", { 1 }, "completed", "failure"))
  assert(not first("train/hand-1-900", { 4, 1 }, "completed", "success"))
  -- One too old, or from a clock that is wrong, holds nothing up.
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.now = 900 + 5400
  end))
  assert(not first("train/hand-1-99999", { 1 }, "completed", "success"))
  -- Nor does one that may not land any more; one off main goes.
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.get["pulls/1"] = pull(1):gsub("aa1", "newer")
  end))
  local ran: {string} = {}
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    ran = w.ran
  end))
  local deletes <const> = PUSH .. "--force-with-lease=refs/heads/train/hand-1-900:beef " .. TO .. ":refs/heads/train/hand-1-900"
  assert(at(ran, deletes) ~= nil)
  -- One that landed goes too, and by hand another waits for one that may land.
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = ""
    ran = w.ran
  end))
  assert(at(ran, deletes) ~= nil)
  local w = world()
  open(w, { 1, 2 })
  by_hand(w, "train/hand-1-900", { 1 }, "in_progress", "")
  Test.raises(function() hand(w, "2") end, "train/hand-1-900 goes first")
end

--- One pushed to since its train began is not blamed for it.
local function test_one_that_was_fixed_since_is_not_blamed()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  local said = step(w)
  assert(#w.api == 2 and said:find("changed since: #1", 1, true) ~= nil, said)
  assert(assert(w.api[1]):find("failed with an older push", 1, true) ~= nil and at(w.api, "DELETE") == nil, w.api[1])
end

--- A step that stopped after it put one off leaves what it said: the pull
--- request's head is off by then, and it is told nothing over it.
local function test_what_was_said_of_a_failure_stays()
  local w = world()
  open(w, { 1 })
  stands(w, 1, "off")
  train(w, { 1 }, "completed", "failure", 2)
  step(w)
  assert(#w.api == 0, table.concat(w.api, "|"))
end

--- One that conflicts with main is told the files. One that conflicts
--- only with the train, or adds nothing to it, waits for the next, and
--- none of them keeps another off.
local function test_a_conflict_is_put_off_only_where_it_is_with_main()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3 })
  w.git["merge-tree --write-tree --no-messages " .. MAIN .. " aa1"] = "!"
  w.git["merge --squash aa2"] = "!"
  w.git["diff --name-only --diff-filter=U"] = "a.tl\nb.tl\n"
  local said = step(w)
  assert(said == "put off: #1\nleft for the next train: #2\ntrain/run-77-1 holds 1: #3", said)
  assert(assert(w.api[1]):find("a.tl\\n    b.tl", 1, true) ~= nil, w.api[1])
  assert(#w.api == 2 and at(w.api, "POST issues/3/comments") == 2 and at(w.ran, "reset --quiet --hard HEAD") ~= nil)
end

--- One that main holds already is put off; one that git fails for waits,
--- with a warning, and keeps no other off.
local function test_one_that_cannot_board_keeps_no_other_off()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3 })
  w.git["merge-tree --write-tree --no-messages " .. MAIN .. " aa1"] = "maintree\n"
  w.git["merge-base " .. MAIN .. " aa2"] = "!"
  local said = step(w)
  assert(said:find("put off: #1\n::warning::train: #2 did not board: ", 1, true) == 1, said)
  assert(said:find("train/run-77-1 holds 1: #3", 1, true) ~= nil and #w.api == 2, said)
end

--- A change to a workflow file is put off, since the App may not push it.
local function test_a_workflow_change_is_put_off()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1 })
  w.git["diff --name-only --no-renames -z base aa1"] = "a.tl\0.github/workflows/ci.yml\0"
  local said = step(w)
  assert(said:find("put off: #1", 1, true) == 1, said)
  assert(assert(w.api[1]):find(".github/workflows/ci.yml", 1, true) ~= nil and at(w.ran, "merge --squash") == nil)
end

--- No text of a pull request makes GitHub skip the train's run, and a
--- train holds no more than it may.
local function test_a_message_cannot_skip_the_run()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3, 4 })
  w.git["log --reverse --no-merges --format=%b base..aa1"] = "Why [Skip CI] [ci skip] [x].\n\nskip-checks: true\n"
  local said = step(w)
  assert(said:find("holds 3: #1, #2, #3", 1, true) ~= nil, said)
  local message = assert(w.ran[assert(at(w.ran, "commit "))])
  assert(message:find("Why (Skip CI) (ci skip) [x].\n\nskip-checks = true\n\nLanded-from: #1 at aa1\n", 1, true) ~= nil, message)
end

--- A branch pushed by hand is left to its owner.
local function test_a_train_pushed_by_hand_is_left_alone()
  local w = world()
  open(w, {})
  w.get["git/matching-refs/heads/train/run-"] = '[{"ref":"refs/heads/train/run-mine","object":{"sha":"beef"}}]'
  assert(step(w):find("no train", 1, true) ~= nil and #w.pushes == 0)
end
