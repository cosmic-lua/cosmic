--- `train`, which lands ready pull requests together on one tested
--- commit. It runs against a git and an API that answer from tables and
--- keep every call; no test runs the host's git.
local Failures = require("ci.failures")
local GithubApi = require("ci.github_api")
local GithubApiFake = require("ci.github_api_fake")
local Test = require("cosmic.test")
local Train = require("ci.train")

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
  "checkout --quiet --detach --force mainsha", "checkout --quiet --detach --force headsha",
  "checkout --quiet --detach --force beef",
  "merge --squash ", "reset --quiet --hard HEAD", "commit --no-verify --quiet --cleanup=verbatim --author=",
  "commit --no-verify --quiet --allow-empty --author=whilpbot[bot] <whilpbot[bot]@users.noreply.github.com> --message=", "push --no-verify " }

--- The search of main for the newest share a train landed with.
local NEWEST_SHARE <const> = "log --max-count=50 --format=%H%n%B%x00 --grep=^Checked-share:  "

local function world(): World
  return { now = 1000, get = {}, git = { ["rev-parse " .. MAIN] = "mainsha\n", ["rev-parse HEAD"] = "headsha\n", [NEWEST_SHARE .. MAIN] =
      -- The newest only quotes one, in a pull request's own text.
      "ab\nQuote\n\nChecked-share: 1/4\n\nWhy.\n\nLanded-from: #8 at 88\n\0\ncd\nFix 9 (#9)\n\nChecked-share: 3/4\nLanded-from: #9 at 99\n\0\n" }, api = {}, ran = {}, unknown = {}, status = {}, pushes = {} }
end

local function context(w: World): Train.Context
  return {
    client = GithubApiFake.new(function(method: string, path: string, sent: string): GithubApi.Reply?
      if method == "GET" then
        local body = w.get[path]
        -- No comment is there unless the test puts one.
        if body == nil and path:find("^issues/%d+/comments%?per_page=100$") ~= nil then
          body = "[]"
        end
        if path == "collaborators/ann/permission" then body = '{"permission":"write"}' end
        if path == "collaborators/bob/permission" then body = '{"permission":"read"}' end
        if path == "collaborators/boss/permission" then body = '{"permission":"admin"}' end
        if path == "collaborators/gone/permission" then return nil end
        -- No train was made by hand unless the test makes one.
        if body == nil and path == "git/matching-refs/heads/train/hand-" then body = "[]" end
        if body == nil and path == "git/matching-refs/heads/train/main-" then body = "[]" end
        -- Nor asked whose change failed one.
        if body == nil and path:find("^git/matching%-refs/heads/find/") ~= nil then body = "[]" end
        assert(body ~= nil, "an unexpected GET: " .. path)
        return GithubApiFake.reply(body)
      end
      w.api[#w.api + 1] = method .. " " .. path .. " " .. sent
      local status = 200
      if method == "POST" and path:find("/labels$") == nil then status = 201 end
      if method == "DELETE" and path:find("^issues/comments/") ~= nil then status = 204 end
      return GithubApiFake.reply("{}", w.status[method .. " " .. path] or status)
    end, REPO).client,
    repository = "owner/repo", name = "run-77-1", most = 3, push_token = "app-token", now = w.now, writers = {}, broken = {},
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

--- The search of main for the commits that hold a head of `number`.
local function landed_line(number: integer): string
  return ("log --format=%%H --fixed-strings --grep=Landed-from: #%d at  "):format(number) .. MAIN
end

--- The search of main for a commit that takes `c1` back.
local REVERTS <const> = "log --format=%H --fixed-strings --grep=This reverts commit c1 c1.." .. MAIN

local EPOCH_FILE <const> = "internal/build/harness_epoch.tl"

--- The search of a branch's own commits for a bump of the harness's epoch.
local function bumps_of(head: string): string
  return "log --full-history --cc --format=%x00%H --unified=0 base.." .. head .. " -- " .. EPOCH_FILE
end

--- The trains' own comment `id`, as JSON, saying `text`.
local function own(id: integer, text: string): string
  return ('{"id":%d,"user":{"login":"github-actions[bot]"},"body":"<!-- cosmic-train -->\\n%s"}'):format(id, text)
end

--- Makes the trains' comment on pull request `number` name its head as `state`, with `more` after it.
local function stands(w: World, number: integer, state: string, more?: string)
  w.get["issues/" .. tostring(number) .. "/comments?per_page=100"] =
    "[" .. own(8, "<!-- " .. state .. " aa" .. tostring(number) .. (if more ~= nil then " " .. more else "" end) .. " -->\\nx") .. "]"
end

--- Makes `numbers` open pull requests labelled `labels`,
--- each with a passed gate and one commit that applies.
local function open(w: World, numbers: {integer}, ...: string)
  local items: mut {string} = {}
  for _, number in ipairs(numbers) do
    items[#items + 1] = pull(number, ...)
    local head = "aa" .. tostring(number)
    w.get["commits/" .. head .. "/check-runs?check_name=gate&filter=latest&per_page=100"] =
      CHECK:format("success", "github-actions")
    w.get["commits/" .. head .. "/check-runs?check_name=macos&filter=latest&per_page=100"] = '{"check_runs":[]}'
    w.get["pulls/" .. tostring(number)] = pull(number)
    w.git["rev-parse refs/train/" .. tostring(number)] = head .. "\n"
    w.git["merge-base " .. MAIN .. " " .. head] = "base\n"
    w.git["rev-list --count --no-merges base.." .. head] = "1\n"
    w.git["log --reverse --no-merges --format=%b base.." .. head] = "Why.\n\nLanded-from: #9 at 99\n"
    w.git["log --reverse --no-merges --format=%an <%ae> base.." .. head] = "A <a@b>\n"
    w.git["diff --name-only --no-renames -z base " .. head] = "a.tl\0"
    w.git[bumps_of(head)] = ""
    w.git["merge-tree --write-tree --no-messages --name-only " .. MAIN .. " " .. head] = "7ee" .. head .. "\n"
    w.git[landed_line(number)] = ""
  end
  w.git["rev-parse " .. MAIN .. "^{tree}"] = "3a17ee\n"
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
  -- The jobs of a failed run say nothing unless the test has them say it.
  w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[]}'
  w.git["log -1 --format=%B " .. TRAIN_SHA] = "Fix (#1)\n\nChecked-share: 2/4\nLanded-from: #1 at aa1\n"
  w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = "!"
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = ""
  w.git["merge-base " .. MAIN .. " " .. TRAIN_SHA] = "mainsha\n"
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
  -- The share follows the one main landed last.
  local ends <const> = "\n\nLanded-from: #9 at 99\n\nChecked-share: 4/4\nLanded-from: #2 at aa2\n"
  assert(message:sub(-#ends) == ends, message)
  assert(w.ran[#w.ran] == NEW_TRAIN, w.ran[#w.ran])
  assert(#w.pushes == 1 and assert(w.pushes[1])["GIT_CONFIG_VALUE_0"] == "AUTHORIZATION: basic eC1hY2Nlc3MtdG9rZW46YXBwLXRva2Vu")
  assert(#w.api == 0, "one whose owner need not act was told: " .. table.concat(w.api, "|"))
end

--- What put an older head off goes once the pull request boards: the trains' own comments, never another's that quotes
--- their mark. A train goes on where one cannot be taken off.
local function test_one_that_boards_loses_the_trains_comments()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3 })
  w.get["issues/1/comments?per_page=100"] = "[" .. own(7, "x"):gsub("github%-actions%[bot%]", "someone") .. "," .. own(6, "x") .. "," ..
    own(8, "<!-- off 0de -->\\nx") .. "]"
  w.get["issues/2/comments?per_page=100"] = "[" .. own(5, "x") .. "]"
  w.status["DELETE issues/comments/5"] = 500
  assert(step(w):find("holds 3: #1, #2, #3", 1, true) ~= nil)
  assert(#w.api == 3 and at(w.api, "DELETE issues/comments/6") == 1 and at(w.api, "DELETE issues/comments/8") == 2 and
      at(w.api, "DELETE issues/comments/5") == 3,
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
  w.git["merge-tree --write-tree --no-messages --name-only " .. MAIN .. " aa1"] = "3a17ee\n"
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
  local checks = "/check-runs?check_name=gate&filter=latest&per_page=100"
  w.get["commits/aa3" .. checks] = CHECK:format("failure", "github-actions")
  w.get["commits/aa4" .. checks] = CHECK:format("success", "another-app")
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

--- A step whose push moves main to `sha`, the train's, as git then sees it.
local function moving(w: World, sha?: string): Train.Context
  local to = sha or TRAIN_SHA
  local c = context(w)
  local git = c.git
  return {
    client = c.client, repository = c.repository, name = c.name, most = c.most, push_token = c.push_token, now = c.now, writers = {}, broken = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      if table.concat(argv, " ") == PUSH .. TO .. to .. ":refs/heads/main" then
        w.git["merge-base --is-ancestor " .. to .. " " .. MAIN] = ""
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
    w.git[REVERTS] = ""
    w.get["issues/1/comments?per_page=100"] = "[" .. own(8, "x") .. "]"
    -- One whose comment cannot be taken off is closed all the same.
    if already then w.status["DELETE issues/comments/8"] = 500 end
    w.git[landed_line(2)] = "c1\n"
    local said = Train.step(moving(w))
    assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
    assert(said:find("train/run-5-1 landed: beef\ntrain/run-77-1 holds 1: #2", 1, true) == 1, said)
    assert((at(w.ran, TO_MAIN) == nil) == already, table.concat(w.ran, "\n"))
    assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/train/run-5-1:beef " .. TO .. ":refs/heads/train/run-5-1") ~= nil)
    assert(#w.api == 2 and at(w.api, 'PATCH pulls/1 {"state":"closed"}') == 2 and
        at(w.api, "DELETE issues/comments/8") == 1, table.concat(w.api, "|"))
  end
end

--- Where main moved, the commit holds no passed `ci`, or a pull request
--- was withdrawn or force-pushed while the train ran, nothing lands or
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
    ["#1 no longer holds"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub("aa1", "bb1")
      w.git["merge-base --is-ancestor aa1 bb1"] = "!"
    end,
    ["#1 was closed or"] = function(w: World)
      w.get["pulls/1"] = pull(1):gsub('"ref":"main"', '"ref":"x"')
    end,
    ["#1 was closed or made a draft"] = function(w: World)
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
    assert(at(w.ran, TO_MAIN) == nil and #w.api == 0, table.concat(w.ran, "\n"))
  end
end

--- A world whose train of #1 passed, and #1 was pushed to since: main holds its older head aa1 as c1.
local function pushed_since(): World
  local w = world()
  open(w, { 1, 2 })
  train(w, { 1 }, "completed", "success", 1)
  local list = "pulls?state=open&base=main&sort=created&direction=asc&per_page=100"
  w.get[list] = (w.get[list] or ""):gsub("aa1", "bb1")
  w.get["pulls/1"] = pull(1):gsub("aa1", "bb1")
  w.git["merge-base --is-ancestor aa1 bb1"] = ""
  w.git[landed_line(1)] = "c1\n"
  w.git["merge-base --is-ancestor c1 bb1"] = "!"
  w.git[REVERTS] = ""
  w.git["rev-parse c1^{tree}"] = "def\n"
  w.git["commit-tree def -p c1 -p aa1 -m joined"] = "joined\n"
  w.git["merge-tree --write-tree --no-messages --name-only bb1 joined"] = "abc\n"
  w.git["commit-tree abc -p bb1 -p c1 -m Merge main, which holds #1 up to aa1"] = "caught\n"
  return w
end

local CAUGHT_UP <const> = PUSH .. TO .. "caught:refs/heads/b"

--- A push on top of the tested commit stops no train: that commit lands, and the
--- pull request stays open for the rest, with main merged into its branch, told anew.
local function test_a_push_since_does_not_stop_a_train()
  local w = pushed_since()
  local said = Train.step(moving(w))
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  assert(said:find("train/run-5-1 landed: beef\ntrain/run-77-1 holds 1: #2", 1, true) == 1, said)
  assert(at(w.ran, TO_MAIN) ~= nil and at(w.ran, CAUGHT_UP) ~= nil, table.concat(w.ran, "\n"))
  assert(at(w.api, "PATCH pulls/1 ") == nil, table.concat(w.api, "|"))
  local told = w.api[assert(at(w.api, "POST issues/1/comments"))] or ""
  assert(told:find("holds this pull request up to aa1, as c1. What was pushed since stays open", 1, true) ~= nil, told)
end

--- A fetch that fails says nothing of the branch, so the step stops and the train stays for the next.
local function test_a_failed_fetch_keeps_the_train()
  local w = pushed_since()
  w.git["fetch --no-tags origin bb1"] = "!"
  Test.raises(function() Train.step(moving(w)) end, "git fetch --no-tags origin bb1 failed")
  assert(at(w.ran, PUSH) == nil and #w.api == 0, table.concat(w.ran, "\n"))
  -- Once the train landed, it keeps the pull request alone from boarding, and is tried again.
  w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = ""
  local said = Train.step(moving(w))
  assert(said:find("train/run-77-1 holds 1: #2", 1, true) ~= nil and at(w.ran, CAUGHT_UP) == nil, said)
end

--- What the branch holds beyond that decides: nothing more closes it, a conflict or a refused push puts it off, a
--- branch pushed to again is left to the next step, and so is one git fails for.
local function test_what_was_pushed_since_may_not_merge()
  local merge = "merge-tree --write-tree --no-messages --name-only bb1 joined"
  local cases: {string:function(World)} = {
    ['PATCH pulls/1 {"state":"closed"}'] = function(w: World) w.git[merge] = "def\n" end,
    ["What was pushed since conflicts with main"] = function(w: World)
      w.git[merge] = "!abc\nx.tl\ny.tl\n"
    end,
    ["into this branch, for what was pushed since, failed"] = function(w: World)
      w.git[CAUGHT_UP] = "!"
      w.git["ls-remote origin refs/heads/b"] = "bb1\trefs/heads/b\n"
    end,
    [""] = function(w: World)
      w.git[CAUGHT_UP] = "!"
      w.git["ls-remote origin refs/heads/b"] = "cc1\trefs/heads/b\n"
    end,
    ["PATCH pulls/9"] = function(w: World)
      w.get["issues/1/comments?per_page=100"] = "[" .. own(8, "<!-- off bb1 -->\\nx") .. "]"
    end,
    [" "] = function(w: World) w.git["rev-parse c1^{tree}"] = "!" end,
  }
  for want, change in pairs(cases) do
    local w = pushed_since()
    change(w)
    local said = Train.step(moving(w))
    assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
    assert(said:find("train/run-77-1 holds 1: #2", 1, true) ~= nil, said)
    local calls = table.concat(w.api, "|")
    if want == "PATCH pulls/9" then
      assert(at(w.ran, CAUGHT_UP) == nil and calls:find("s/1", 1, true) == nil, "one off is left alone: " .. calls)
    elseif want:find("%S") ~= nil then
      assert(calls:find(want, 1, true) ~= nil, want .. ": " .. calls)
    else
      assert(calls:find("s/1", 1, true) == nil, calls)
    end
    assert((calls:find("<!-- off bb1 -->", 1, true) ~= nil) == (want:find("push", 1, true) ~= nil), calls)
  end
end

--- One whose branch holds main's commits of its older heads boards as any other, also where main reverted one since,
--- and its commit does not say again what landed. One whose branch dropped such a head boards as before too, and so
--- does one that adds merges alone.
local function test_the_rest_of_one_that_landed_boards()
  for _, case in ipairs({ "kept", "reverted", "dropped", "merges" }) do
    local w = world()
    open(w, { 1 })
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    w.git[landed_line(1)] = "c2\nc1\n"
    w.git["log -1 --format=%B c1"] = "Fix 1 (#1)\n\nLanded-from: #1 at 0a1\n"
    w.git["log -1 --format=%B c2"] = "Fix 1 (#1)\n\nLanded-from: #1 at 0a2\n"
    for i, head in ipairs({ "0a1", "0a2" }) do
      w.git["merge-base --is-ancestor " .. head .. " aa1"] = if case == "dropped" then "!" else "" end
      w.git["merge-base --is-ancestor c" .. tostring(i) .. " aa1"] = ""
    end
    w.git[REVERTS] = if case == "reverted" then "c3\n" else "" end
    w.git[(REVERTS:gsub("c1", "c2"))] = ""
    local rest <const> = "base..aa1 ^0a2 ^0a1"
    w.git[bumps_of("aa1 ^0a2 ^0a1")] = ""
    w.git["log --reverse --no-merges --format=%an <%ae> " .. rest] = "B <b@b>\n"
    w.git["rev-list --count --no-merges " .. rest] = if case == "merges" then "0\n" else "1\n" end
    w.git["log --reverse --no-merges --format=%b " .. rest] = "The rest.\n"
    local said = step(w)
    assert(said == "train/run-77-1 holds 1: #1", case .. ": " .. said)
    local made = w.ran[assert(at(w.ran, "commit --no-verify --quiet --cleanup=verbatim"))] or ""
    local new = case == "kept" or case == "reverted"
    assert((made:find("The rest.", 1, true) ~= nil) == new and (made:find("--author=B ", 1, true) ~= nil) == new, case .. ": " .. made)
  end
end

--- Main took the change back since, so its commit of it stands for nothing: the branch boards as it is, and is not
--- merged with that commit, which would take the change out of it.
local function test_one_that_main_reverted_is_not_merged()
  local w = world()
  open(w, { 1 })
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  w.git[landed_line(1)] = "c1\n"
  w.git["log -1 --format=%B c1"] = "Fix 1 (#1)\n\nLanded-from: #1 at 0a1\n"
  w.git["merge-base --is-ancestor 0a1 aa1"] = ""
  w.git["merge-base --is-ancestor c1 aa1"] = "!"
  w.git[REVERTS] = "c2\n"
  local said = step(w)
  assert(said == "train/run-77-1 holds 1: #1", said)
  assert(at(w.ran, "commit-tree") == nil, table.concat(w.ran, "\n"))
end

--- A train that main moved past is built again, whatever its run does, and
--- a run that goes on is cancelled; one GitHub will not cancel stops nothing.
local function test_a_train_main_moved_past_is_built_again()
  for i, ends in ipairs({ { "in_progress", "" }, { "in_progress", "" }, { "queued", "" }, { "completed", "failure" }, { "completed", "success" } }) do
    local w = world()
    w.status["POST actions/runs/3/cancel"] = if i == 1 then 202 elseif i == 2 then 409 else 500 end
    open(w, { 1 })
    train(w, { 1 }, assert(ends[1]), assert(ends[2]), 1)
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    local said = step(w)
    assert(said:find("train/run-5-1 is built again: main moved\ntrain/run-77-1 holds 1: #1", 1, true) == 1, said)
    local cancels = at(w.api, "POST actions/runs/3/cancel")
    assert((cancels ~= nil) == (ends[1] ~= "completed"), table.concat(w.api, "|"))
    assert(at(w.ran, TO_MAIN) == nil and #w.api == (if cancels ~= nil then 1 else 0 end), table.concat(w.api, "|"))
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
  train(w, { 1 }, "in_progress", "", 1)
  w.git["log -1 --format=%B c1"] = "A fix\n\nLanded-from: #1 at aa1\n\nMore.\n"
  local said = step(w)
  assert(said:find("is dropped", 1, true) ~= nil and said:find("holds 1: #1", 1, true) ~= nil and at(w.ran, TO_MAIN) == nil, said)
  assert(at(w.api, "POST actions/runs/3/cancel") ~= nil, table.concat(w.api, "|"))
end

--- The newest check decides: a cancelled or skipped one says nothing.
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
    { checks("success", "cancelled", "skipped"), true },
    { checks("failure", "success"), true },
    { checks("success", "failure"), false },
    { checks("cancelled"), false },
    { checks(), false },
  }
  for i, case in ipairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["commits/aa1/check-runs?check_name=gate&filter=latest&per_page=100"] = tostring(case[1])
    assert((step(w):find("holds 1: #1", 1, true) ~= nil) == case[2], "case " .. tostring(i))
  end
end

--- A head with a check of macOS boards once the newest passed; one that was cancelled, or still runs, did not.
local function test_a_check_of_macos_must_have_passed()
  local one <const> = '{"status":"%s","conclusion":%s,"started_at":"2026-12-22T0%d:00:00Z","app":{"slug":"github-actions"}}'
  local passed, failed = one:format("completed", '"success"', 1), one:format("completed", '"failure"', 1)
  local cases: {{string|boolean}} = {
    { "", true },
    { passed, true },
    { failed, false },
    { failed .. "," .. one:format("completed", '"success"', 2), true },
    { passed .. "," .. one:format("completed", '"cancelled"', 2), false },
    { passed .. "," .. one:format("in_progress", "null", 2), false },
    { passed .. "," .. one:format("completed", '"skipped"', 2), true },
    { failed:gsub("github%-actions", "another-app"), true },
  }
  for i, case in ipairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["commits/aa1/check-runs?check_name=macos&filter=latest&per_page=100"] = '{"check_runs":[' .. tostring(case[1]) .. "]}"
    local said = step(w)
    assert((said:find("holds 1: #1", 1, true) ~= nil) == case[2], "case " .. tostring(i))
    assert((said:find("its macOS check has not passed", 1, true) == nil) == case[2], "case " .. tostring(i) .. ": " .. said)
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
    assert((said == "train/run-5-1 has no run of ci yet") == (not late), said)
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

--- The second makes the train's pull requests suspects, and the next trains
--- a half of them each.
local function test_a_second_failure_halves_the_train()
  local w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  local c = context(w)
  local send = c.client.send
  c.client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    -- What is said is read after it.
    for number = 1, 3 do
      local body = request.body or ""
      if request.method ~= "GET" and body:find("<!-- suspect aa" .. tostring(number) .. " 2 run-5-1 -->", 1, true) ~= nil then
        stands(w, number, "suspect", "2 run-5-1")
      end
    end
    return send(request)
  end
  local said = Train.step(c)
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  for number = 1, 3 do
    local told = assert(w.api[number])
    assert(told:find("POST issues/" .. tostring(number) .. "/comments", 1, true) == 1 and
        told:find("<!-- suspect aa" .. tostring(number) .. " 2 run-5-1 -->\\nOff [", 1, true) ~= nil and
        told:find("which failed. Smaller trains", 1, true) ~= nil, told)
  end
  -- Those on the next trains stay suspects, for a train that is built anew.
  assert(#w.api == 3, w.api[4])
  assert(said:find("train/run-77-1 holds 2: #1, #2\ntrain/run-77-1-2 holds 1: #3", 1, true) ~= nil, said)
  -- It runs the share the failed one ran, not main's next, so the tests that failed run again.
  local first = assert(at(w.ran, "commit --no-verify --quiet --cleanup=verbatim --author=A <a@b> --message=Fix 1 (#1)"))
  assert(assert(w.ran[first]):find("\n\nChecked-share: 2/4\nLanded-from: #1 at aa1\n", 1, true) ~= nil, w.ran[first])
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

--- One pushed to while its train of several ran is no suspect, and hears
--- that it is off. The rest are not halved, and run what the failed one ran.
local function test_one_pushed_to_since_is_no_suspect()
  local w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  step(w)
  for i, number in ipairs({ 2, 3 }) do
    local told = assert(w.api[i])
    assert(told:find("POST issues/" .. tostring(number) .. "/comments", 1, true) == 1 and
        told:find("<!-- suspect aa" .. tostring(number) .. " 2whole run-5-1 -->", 1, true) ~= nil and
        told:find("Another of its changes was pushed to since", 1, true) ~= nil, told)
  end
  for _, call in ipairs(w.api) do
    assert(call:find("issues/1/comments", 1, true) == nil, call)
  end
  -- A second push halves them.
  w = world()
  open(w, { 1, 2, 3 })
  stands(w, 2, "suspect", "2whole")
  stands(w, 3, "suspect", "2whole")
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  step(w)
  assert(assert(w.api[1]):find("<!-- suspect aa2 2 run-5-1 -->", 1, true) ~= nil, w.api[1])
  for _, more in ipairs({ "2whole", "2widewhole", "2", "" }) do
    w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1, 2, 3 })
    stands(w, 2, "suspect", if more ~= "" then more else nil end)
    -- All ride only where each says so.
    stands(w, 3, "suspect", if more == "" then "2whole" else more end)
    local said = step(w)
    assert(said:find(if #more < 2 then "holds 1: #2" else "holds 2: #2, #3" end, 1, true) ~= nil, said)
    local message = assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --cleanup=verbatim --author=A <a@b> --message=Fix 2"))])
    assert(message:find("\nChecked-share: 2/4" .. (if more == "2widewhole" then " wide" else "" end) .. "\n", 1, true) ~= nil, message)
  end
end

--- Where another job failed each test that one did, none runs
--- again: a train is taken apart at once, and a lone pull request waits for main
--- alone. The gate's word, what is no test and what one job alone says are no such proof.
local function test_a_test_two_jobs_fail_is_not_run_again()
  local c <const> = "test: FAIL  a.b_test test_c: no"
  local late <const> = "test: FAIL  a.b_test test_c: after 12 ms"
  local lost <const>: {string} = {}
  local record Case
    --- What linux-x86_64 says, then each other failed job, by its name.
    says: {string}
    others: {string:{string}}
    again: boolean
  end
  local cases: {Case} = {
    { says = { c }, others = { ["linux-aarch64"] = { late }, ci = lost }, again = false },
    { says = { c }, others = { ["linux-x86_64-checked-2of4"] = { late } }, again = false },
    { says = { c, "test: FAIL  a.d_test test_e: no" }, others = { ["linux-aarch64"] = { c }, ["alpine-x86_64"] = { "test: FAIL  a.d_test test_e: no" } }, again = false },
    -- A flake of one job alone would hide it too.
    { says = { c }, others = { ["linux-aarch64"] = { "test: FAIL  a.d_test test_e: no", c } }, again = true },
    { says = { c }, others = { ["linux-aarch64"] = { "error: no", c } }, again = true },
    { says = { c }, others = { ["linux-aarch64"] = { "test: FAIL  a.b_test test_cc: no" } }, again = true },
    { says = { c }, others = { ["linux-aarch64"] = { "test: FAIL  a.d_test test_c: no" } }, again = true },
    { says = { c }, others = { ci = { c } }, again = true },
    { says = { c, late }, others = {}, again = true },
    { says = { "test: FAIL  a.b_test: no such module" }, others = { ["linux-aarch64"] = { "test: FAIL  a.b_test: no such module" } }, again = true },
    { says = { c }, others = { ["linux-aarch64"] = lost }, again = true },
    -- A third that lost its runner would hide that main fails the test too.
    { says = { c }, others = { ["linux-aarch64"] = { c }, ["alpine-x86_64"] = lost }, again = true },
  }
  for i, case in ipairs(cases) do
    for _, members in ipairs({ { 1, 2 }, { 1 } }) do
      local w = world()
      open(w, members)
      train(w, members, "completed", "failure", 1)
      local jobs: mut {string} = {}
      local function job(name: string, says: {string})
        local id = tostring(8 + #jobs)
        jobs[#jobs + 1] = '{"id":' .. id .. ',"name":"' .. name .. '","conclusion":"failure"}'
        local notes: mut {string} = {}
        for _, message in ipairs(says) do
          notes[#notes + 1] = '{"annotation_level":"failure","message":"' .. message .. '"}'
        end
        w.get["check-runs/" .. id .. "/annotations?per_page=100"] = "[" .. table.concat(notes, ",") .. "]"
      end
      job("linux-x86_64", case.says)
      for name, says in pairs(case.others) do
        job(name, says)
      end
      w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[' .. table.concat(jobs, ",") .. "]}"
      local said = step(w)
      local where = "case " .. tostring(i) .. ": " .. said
      assert((at(w.api, "POST actions/runs/3/rerun-failed-jobs") ~= nil) == case.again, where)
      local next_step = if #members == 1 then "train/main-77-1 runs main alone first" else "find/5-1 tests each of its changes" end
      assert((said:find(next_step, 1, true) ~= nil) == (not case.again), where)
    end
  end
end

--- A failed job `id` named `name` of run `run`, whose annotations are `messages`.
local function failed_job(w: World, run: integer, id: integer, name: string, messages: {string}, title?: string)
  -- The gate fails with any other.
  w.get["actions/runs/" .. tostring(run) .. "/jobs?filter=latest&per_page=100"] = '{"jobs":[' ..
    (if name == "ci" then "" else '{"id":99,"name":"ci","conclusion":"failure"},' end) ..
    ('{"id":%d,"name":"%s","conclusion":"failure"},{"id":98,"name":"product","conclusion":"success"}]}'):format(id, name)
  w.get["check-runs/99/annotations?per_page=100"] = "[]"
  local notes: mut {string} = {}
  for _, message in ipairs(messages) do
    notes[#notes + 1] = '{"annotation_level":"failure","title":"' .. (title or "local suite") .. '","message":"' .. message .. '"}'
  end
  w.get["check-runs/" .. tostring(id) .. "/annotations?per_page=100"] = "[" .. table.concat(notes, ",") .. "]"
end

--- A train whose tree holds a file the compiler refuses has the change at fault looked for once one job
--- says so, and a lone pull request is put off with no run of main alone. One of suspects is
--- halved, and they run the share it ran, no wider, though a macOS job failed.
--- A test that prints what such a boot says is a test that failed.
local function test_a_train_that_does_not_build_is_searched_at_once()
  local line <const> = "cosmic: cosmic/a_test.tl: the compiler refused it"
  for i, members in ipairs({ { 1, 2 }, { 1 }, { 1, 2 }, { 1, 2 } }) do
    local w = world()
    open(w, members)
    -- The fourth is still in its run: one job is enough.
    train(w, members, if i == 4 then "in_progress" else "completed" end, if i == 4 then "" else "failure" end, 1)
    failed_job(w, 3, 8, "macos-aarch64", { line }, "core build and boot: the tree does not build")
    if i == 3 then
      stands(w, 1, "suspect", "2")
      stands(w, 2, "suspect", "2")
    end
    local said = step(w)
    assert(at(w.api, "POST actions/runs/3/rerun-failed-jobs") == nil, said)
    local asks = w.ran[at(w.ran, "commit --no-verify --quiet --allow-empty") or 0] or ""
    if i == 1 or i == 4 then
      assert(said:find("train/run-5-1 failed: find/5-1 tests each of its changes", 1, true) == 1, said)
      assert(asks:find("\nTest: none, only the build\nAt: main mainsha\nAt: #1 c1\n", 1, true) ~= nil, asks)
      assert((at(w.api, "POST actions/runs/3/cancel") ~= nil) == (i == 4) and #w.api == (if i == 4 then 1 else 0 end), table.concat(w.api, "|"))
    else
      assert(said:find("train/run-5-1 does not build: ", 1, true) == 1 and asks == "", said)
      local told = assert(w.api[1])
      assert(told:find(if i == 3 then "<!-- suspect aa1 2 run-5-1 -->" else "<!-- off aa1 -->" end, 1, true) ~= nil, told)
    end
  end
  local w = world()
  open(w, { 1, 2 })
  train(w, { 1, 2 }, "completed", "failure", 1)
  failed_job(w, 3, 8, "product", { line, "cosmic: boot: the tree did not build, so no tool is written from it" })
  step(w)
  assert(#w.api == 1 and at(w.api, "POST actions/runs/3/rerun-failed-jobs") == 1, table.concat(w.api, "|"))
end

local ASKS <const> = "f1d"
local ASKED <const> = "Find what broke train/run-5-1\n\nLeg: linux-x86_64\nTest: a.b_test test_c\n" ..
  "At: main mainsha\nAt: #1 c1\nAt: #2 c2\nAt: #3 c3\n"
local SEARCH_RUN <const> = "actions/workflows/find.yml/runs?event=push&branch=find/5-1&head_sha=" .. ASKS .. "&per_page=1"

--- A failed train of #1 to #3 whose search `find/5-1` ended in run 6, where the tests fail at each point of
--- `fails` and pass at the others.
local function search(fails: {string:boolean}, attempt: integer): World
  local w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1, 2, 3 }, "completed", "failure", attempt)
  w.git["merge-base " .. MAIN .. " beef"] = "mainsha\n"
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  w.get["git/matching-refs/heads/find/5-1"] = '[{"ref":"refs/heads/find/5-1","object":{"sha":"' .. ASKS .. '"}},' ..
    '{"ref":"refs/heads/find/5-12","object":{"sha":"0dd"}}]'
  w.get["git/matching-refs/heads/find/"] = '[{"ref":"refs/heads/find/5-1","object":{"sha":"' .. ASKS .. '"}}]'
  w.git["log -1 --format=%B " .. ASKS] = (ASKED:gsub("mainsha", "ab"))
  w.get[SEARCH_RUN] = '{"workflow_runs":[{"id":6,"status":"completed","conclusion":"failure","run_attempt":1}]}'
  w.get["actions/runs/3/attempts/1"] = '{"id":3,"status":"completed","conclusion":"cancelled","run_attempt":1}'
  local jobs: mut {string} = {}
  for i, name in ipairs({ "0 main", "1 #1", "2 #2", "3 #3" }) do
    local bad = fails[name] == true
    jobs[i] = ('{"id":%d,"name":"%s","conclusion":"%s"}'):format(60 + i, name, if bad then "failure" else "success" end)
    if bad then
      w.get["check-runs/" .. tostring(60 + i) .. "/annotations?per_page=100"] =
        '[{"annotation_level":"failure","message":"test: FAIL  a.b_test test_c: no"}]'
    end
  end
  w.get["actions/runs/6/jobs?filter=latest&per_page=100"] = '{"jobs":[' .. table.concat(jobs, ",") .. "]}"
  return w
end

--- A train that failed for good asks at once which of its changes did it, and waits for the answer.
local function test_a_failed_train_asks_which_change_did_it()
  local w = search({}, 2)
  w.get["git/matching-refs/heads/find/5-1"] = '[{"ref":"refs/heads/find/5-12","object":{"sha":"0dd"}}]'
  w.get["git/matching-refs/heads/find/"] = "[]"
  local said = step(w)
  assert(said:find("train/run-5-1 failed: find/5-1 tests each of its changes", 1, true) == 1, said)
  local made = assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --allow-empty"))])
  assert(made:sub(-#ASKED) == ASKED, made)
  assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/find/5-1: " .. TO .. "HEAD:refs/heads/find/5-1") ~= nil and #w.api == 0)
  -- One of a checked suite is searched for as well, with no run of main alone first.
  w = search({}, 2)
  failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
  w.get["git/matching-refs/heads/find/5-1"] = "[]"
  w.get["git/matching-refs/heads/find/"] = "[]"
  said = step(w)
  assert(said:find("train/run-5-1 failed: find/5-1 tests each of its changes", 1, true) == 1, said)
  assert(assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --allow-empty"))]):find("\nLeg: linux-x86_64-checked\n", 1, true) ~= nil)
  for status, says in pairs({ ["in_progress"] = "are tested in the run 6: in_progress", [""] = "find/5-1 has no run yet" }) do
    w = search({}, 2)
    w.get[SEARCH_RUN] = if status == "" then '{"workflow_runs":[]}'
      else '{"workflow_runs":[{"id":6,"status":"in_progress","conclusion":null,"run_attempt":1}]}' end
    w.git["log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ " .. ASKS] = "1970-01-01T00:10:00Z\n"
    said = step(w)
    assert(said:find(says, 1, true) ~= nil and #w.api == 0 and #w.pushes == 0, said)
  end
end

--- The change at fault is put off, and the others board the next train at once, though main moved meanwhile.
local function test_the_change_at_fault_leaves_alone()
  for _, moved in ipairs({ false, true }) do
    local w = search({ ["2 #2"] = true, ["3 #3"] = true }, 1 + (if moved then 1 else 0 end))
    if moved then w.git["merge-base --is-ancestor " .. MAIN .. " beef"] = "!" end
    -- Two jobs fail the test, so the first failure counts.
    w.get["actions/runs/3/jobs?filter=latest&per_page=100"] =
      '{"jobs":[{"id":8,"name":"linux-x86_64","conclusion":"failure"},{"id":9,"name":"linux-aarch64","conclusion":"failure"}]}'
    -- The other test they fail is nobody's: the search did not see it fail.
    w.get["check-runs/8/annotations?per_page=100"] = '[{"annotation_level":"failure","message":"test: FAIL  a.b_test test_c: no"},' ..
      '{"annotation_level":"failure","message":"test: FAIL  a.b_test test_cc: no"}]'
    w.get["check-runs/9/annotations?per_page=100"] = assert(w.get["check-runs/8/annotations?per_page=100"])
    local said = step(w)
    assert(said:find("train/run-5-1 failed: put off, since the tests fail from it on: #2", 1, true) == 1, said)
    local told = assert(w.api[1])
    assert(told:find("POST issues/2/comments", 1, true) == 1 and told:find("<!-- off aa2 -->", 1, true) ~= nil and
        told:find("actions/runs/6", 1, true) ~= nil and told:find("a.b_test test_c:", 1, true) ~= nil and told:find("test_cc", 1, true) == nil, told)
    for _, call in ipairs(w.api) do
      assert(call:find("suspect", 1, true) == nil and call:find("rerun", 1, true) == nil, call)
    end
    assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/find/5-1:" .. ASKS .. " " .. TO .. ":refs/heads/find/5-1") ~= nil,
      table.concat(w.ran, "\n"))
  end
end

--- The change the tree does not build with is put off, with what the compiler said; where the search names none, the
--- train is halved, though main moved.
local function test_the_change_that_breaks_the_build_leaves_alone()
  for _, case in ipairs({ "found", "none", "moved" }) do
    local w = search(if case == "found" then { ["2 #2"] = true, ["3 #3"] = true } else {} end, 1)
    w.git["log -1 --format=%B " .. ASKS] = (ASKED:gsub("mainsha", "ab"):gsub("Test: [^\n]*", "Test: none, only the build"))
    failed_job(w, 3, 8, "linux-x86_64", { "cosmic: cosmic/a.tl: the compiler refused it" }, "boot: the tree does not build")
    for _, id in ipairs({ "62", "63" }) do
      if case == "found" then
        w.get["check-runs/" .. id .. "/annotations?per_page=100"] =
          '[{"annotation_level":"failure","title":"boot: the tree does not build","message":"cosmic: cosmic/a.tl: the compiler refused it"}]'
      end
    end
    if case == "moved" then w.git["merge-base --is-ancestor " .. MAIN .. " beef"] = "!" end
    local said = step(w)
    local want = if case == "found" then "does not build: put off, since the tree does not build from it on: #2"
      else "does not build: its pull requests are suspects (3)" end
    assert(said:find("train/run-5-1 " .. want, 1, true) == 1, said)
    if case == "found" then
      local told = assert(w.api[1])
      assert(told:find("POST issues/2/comments", 1, true) == 1 and told:find("<!-- off aa2 -->", 1, true) ~= nil and
          told:find("the commit before it builds", 1, true) ~= nil and told:find("cosmic/a.tl: the compiler refused it", 1, true) ~= nil, told)
      assert(table.concat(w.api, "|"):find("suspect", 1, true) == nil)
    end
  end
end

--- A step that stopped after it put the change off says so once; one pushed to since is told, and not put off.
local function test_the_change_at_fault_is_told_once()
  local w = search({ ["2 #2"] = true, ["3 #3"] = true }, 2)
  stands(w, 2, "off")
  step(w)
  for _, call in ipairs(w.api) do
    assert(call:find("issues/2/comments", 1, true) == nil, call)
  end
  w = search({ ["1 #1"] = true, ["2 #2"] = true, ["3 #3"] = true }, 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  step(w)
  local told = assert(w.api[1])
  assert(told:find("POST issues/1/comments", 1, true) == 1 and told:find("An older push of this change failed", 1, true) ~= nil and
      told:find("<!-- off", 1, true) == nil, told)
end

--- One that holds a pull request which was closed or made a draft is dropped at once, whether it runs, runs again or
--- failed, and the others board the next train. One that the list misses is asked for, and suspects and a search run to the end.
local function test_a_train_that_lost_a_pull_request_is_dropped_at_once()
  local list = "pulls?state=open&base=main&sort=created&direction=asc&per_page=100"
  -- A search is waited for and read; where it names nobody, no job runs again for one that cannot land.
  for state, says in pairs({ found = "failed: put off, since the tests fail from it on: #2", pending = "failed: its changes are tested in the run 6",
      nobody = "is built again: #1 was closed", again = "is built again: #1 was closed", twice = "is built again: #1 was closed",
      checked = "is built again: #1 was closed", unbuilt = "is built again: #1 was closed" }) do
    local w = search(if state == "found" then { ["2 #2"] = true, ["3 #3"] = true } else {} end, if state == "found" or state == "twice" or state == "checked" then 2 else 1 end)
    if state == "checked" then
      failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
    end
    if state == "unbuilt" then
      w.git["log -1 --format=%B " .. ASKS] = (ASKED:gsub("mainsha", "ab"):gsub("Test: [^\n]*", "Test: none, only the build"))
      failed_job(w, 3, 8, "linux-x86_64", { "cosmic: cosmic/a.tl: the compiler refused it" }, "boot: the tree does not build")
    end
    if state == "nobody" then train(w, { 1, 2, 3 }, "completed", "cancelled", 1) end
    if state == "again" then train(w, { 1, 2, 3 }, "in_progress", "", 2) end
    if state == "pending" then
      w.get[SEARCH_RUN] = '{"workflow_runs":[{"id":6,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
    end
    w.get["pulls/1"] = pull(1):gsub('"draft":false', '"draft":true')
    w.get[list] = "[" .. w.get["pulls/1"]! .. "," .. pull(2) .. "," .. pull(3) .. "]"
    local said = step(w)
    assert(said:find("train/run-5-1 " .. says, 1, true) == 1 and at(w.api, "POST actions/runs/3/rerun-failed-jobs") == nil, state .. ": " .. said)
  end
  for name, attempt in pairs({ draft = 1, closed = 2, failed = 2, missed = 1, suspect = 1 }) do
    local w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, if name == "failed" then "completed" else "in_progress" end, if name == "failed" then "failure" else "" end, attempt)
    if name == "suspect" then stands(w, 2, "suspect", "2 run-4-1") end
    w.status["POST actions/runs/3/cancel"] = 202
    if name == "draft" or name == "failed" or name == "suspect" then
      w.get["pulls/1"] = pull(1):gsub('"draft":false', '"draft":true')
      w.get[list] = "[" .. w.get["pulls/1"]! .. "," .. pull(2) .. "]"
    else
      if name == "closed" then w.get["pulls/1"] = pull(1):gsub('"open"', '"closed"') end
      w.get[list] = "[" .. pull(2) .. "]"
    end
    local said = step(w)
    if name ~= "missed" and name ~= "suspect" then
      assert(said:find("train/run-5-1 is built again: #1 was closed or made a draft\n", 1, true) == 1 and
          said:find("\ntrain/run-77-1 holds 1: #2", 1, true) ~= nil, name .. ": " .. said)
      assert((at(w.api, "POST actions/runs/3/cancel") == nil) == (name == "failed"))
    else
      assert(said:find("train/run-5-1 is in its run 3: in_progress", 1, true) == 1 and at(w.api, "POST actions/runs/3/cancel") == nil, name .. ": " .. said)
    end
  end
end

--- One put off as the train's last, whose branch a stopped step left, makes no suspects of the others.
local function test_a_train_whose_last_change_was_put_off_is_taken_up()
  local w = search({ ["3 #3"] = true }, 2)
  stands(w, 3, "off")
  assert(step(w):find("put off, since the tests fail from it on: #3", 1, true) ~= nil)
  for _, call in ipairs(w.api) do
    assert(call:find("suspect", 1, true) == nil and call:find("issues/3/comments", 1, true) == nil, call)
  end
end

--- A train that main moved past after its search named nobody is built again where it failed once, or main is at fault.
--- One that failed twice is halved, and runs its second attempt to the end: it would fail the next train too.
local function test_a_searched_train_main_moved_past_is_built_again()
  for status, says in pairs({ once = "is built again: main moved", main = "is built again: main moved",
      twice = "failed: its pull requests are suspects (3)", in_progress = "is in its run 3: in_progress" }) do
    local w = search(if status == "main" then { ["0 main"] = true, ["1 #1"] = true, ["2 #2"] = true, ["3 #3"] = true } else {} end,
      if status == "once" then 1 else 2 end)
    if status == "in_progress" then train(w, { 1, 2, 3 }, status, "", 2) end
    w.git["merge-base --is-ancestor " .. MAIN .. " beef"] = "!"
    local said = step(w)
    assert(said:find("train/run-5-1 " .. says, 1, true) == 1, said)
    assert(at(w.api, "POST actions/runs/3/rerun-failed-jobs") == nil, said)
  end
  -- One whose run is still being cancelled for the search keeps it.
  local w = search({ ["2 #2"] = true, ["3 #3"] = true }, 1)
  train(w, { 1, 2, 3 }, "in_progress", "", 1)
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  w.git["merge-base --is-ancestor " .. MAIN .. " beef"] = "!"
  local said = step(w)
  assert(said:find("train/run-5-1 failed: its run is cancelled", 1, true) == 1, said)
end

--- Where no change is at fault, a first failure is run again, a second one halved; where main fails the
--- test too, main is tested alone, so that nobody is blamed.
local function test_a_search_that_finds_no_change()
  local w = search({}, 2)
  assert(step(w):find("suspects (3)", 1, true) ~= nil)
  w = search({ ["0 main"] = true, ["1 #1"] = true, ["2 #2"] = true, ["3 #3"] = true }, 2)
  local said = step(w)
  assert(said:find("train/run-5-1 failed: train/main-77-1 runs main alone first", 1, true) == 1, said)
  w = search({}, 1)
  w.get["actions/runs/3/jobs?filter=latest&per_page=100"] =
    '{"jobs":[{"id":8,"name":"linux-x86_64","conclusion":"failure"},{"id":9,"name":"linux-aarch64","conclusion":"failure"}]}'
  w.get["check-runs/9/annotations?per_page=100"] = assert(w.get["check-runs/8/annotations?per_page=100"])
  said = step(w)
  assert(said:find("its failed jobs run again", 1, true) ~= nil and at(w.api, "POST actions/runs/3/rerun-failed-jobs") == 1, said)
end

--- Where a search cut the first attempt short, and the second fails a test that it did not ask about, a second search
--- asks about that alone before anyone is halved. What it names is put off; where it names nobody, or the first attempt
--- ran whole, so that it passed the test, the train is halved.
local function test_what_the_second_attempt_fails_besides_is_asked_too()
  local again <const> = "find/5-1-again"
  local function failed_more(attempt: integer): World
    local w = search({}, attempt)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no", "test: FAIL  a.d_test test_e: no" })
    return w
  end
  local function leaves(w: World)
    w.get["pulls/1"] = pull(1):gsub('"draft":false', '"draft":true')
    w.get["pulls?state=open&base=main&sort=created&direction=asc&per_page=100"] = "[" .. w.get["pulls/1"]! .. "," .. pull(2) .. "," .. pull(3) .. "]"
  end
  local w = failed_more(2)
  local said = step(w)
  assert(said:find("train/run-5-1 failed: " .. again .. " tests each of its changes", 1, true) == 1, said)
  local wanted = ASKED:gsub("a.b_test test_c", "a.d_test test_e")
  local made = assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --allow-empty"))])
  assert(made:sub(-#wanted) == wanted, made)
  assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/" .. again .. ": " .. TO .. "HEAD:refs/heads/" .. again) ~= nil and
      #w.api == 0 and #w.pushes == 1, table.concat(w.ran, "\n"))
  for _, case in ipairs({ "waits", "found", "none", "main", "waits, left", "none, left" }) do
    local waits = case:find("waits", 1, true) == 1
    w = failed_more(2)
    if case:find("left", 1, true) ~= nil then leaves(w) end
    w.get["git/matching-refs/heads/" .. again] = '[{"ref":"refs/heads/' .. again .. '","object":{"sha":"a5a"}}]'
    w.get["git/matching-refs/heads/find/"] = '[{"ref":"refs/heads/find/5-1","object":{"sha":"' .. ASKS .. '"}},' ..
      '{"ref":"refs/heads/' .. again .. '","object":{"sha":"a5a"}}]'
    w.git["log -1 --format=%B a5a"] = wanted:gsub("mainsha", "ab")
    w.get["actions/workflows/find.yml/runs?event=push&branch=" .. again .. "&head_sha=a5a&per_page=1"] =
      '{"workflow_runs":[{"id":7,"status":"' .. (if waits then "in_progress" else "completed" end) .. '","conclusion":null,"run_attempt":1}]}'
    local bad = if case == "found" or case == "main" then "failure" else "success" end
    local first = if case == "main" then "failure" else "success" end
    w.get["actions/runs/7/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":71,"name":"0 main","conclusion":"' .. first .. '"},' ..
      '{"id":72,"name":"1 #1","conclusion":"' .. first .. '"},{"id":73,"name":"2 #2","conclusion":"' .. bad .. '"},' ..
      '{"id":74,"name":"3 #3","conclusion":"' .. bad .. '"}]}'
    for _, id in ipairs({ "71", "72", "73", "74" }) do
      w.get["check-runs/" .. id .. "/annotations?per_page=100"] =
        '[{"annotation_level":"failure","message":"test: FAIL  a.d_test test_e: no"}]'
    end
    said = step(w)
    local says <const>: {string:string} = { main = "train/main-77-1 runs main alone first", waits = "are tested in the run 7: in_progress",
      found = "put off, since the tests fail from it on: #2", none = "suspects (3)",
      ["waits, left"] = "are tested in the run 7: in_progress", ["none, left"] = "is built again: #1 was closed or made a draft" }
    assert(said:find(assert(says[case]), 1, true) ~= nil, case .. ": " .. said)
    -- Both searches end with their train, not before.
    for name, sha in pairs({ ["find/5-1"] = ASKS, [again] = "a5a" }) do
      local ends = PUSH .. "--force-with-lease=refs/heads/" .. name .. ":" .. sha .. " " .. TO .. ":refs/heads/" .. name
      assert((at(w.ran, ends) ~= nil) == (not waits and case ~= "main"), case .. ": " .. table.concat(w.ran, "\n"))
    end
  end
  -- One that a pull request left starts no second search.
  w = failed_more(2)
  leaves(w)
  said = step(w)
  assert(said:find("train/run-5-1 is built again: #1 was closed or made a draft", 1, true) == 1 and
      at(w.ran, "commit --no-verify --quiet --allow-empty") == nil, said)
  w = failed_more(2)
  w.get["actions/runs/3/attempts/1"] = '{"id":3,"status":"completed","conclusion":"failure","run_attempt":1}'
  said = step(w)
  assert(said:find("suspects (3)", 1, true) ~= nil, said)
  -- A first attempt runs again as before.
  w = failed_more(1)
  w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":8,"name":"linux-x86_64","conclusion":"failure"}]}'
  said = step(w)
  assert(said:find("its failed jobs run again", 1, true) ~= nil, said)
end

--- Suspects are halved with no search, which could not tell them apart before.
local function test_suspects_are_not_searched_again()
  local w = search({ ["2 #2"] = true, ["3 #3"] = true }, 2)
  for number = 1, 3 do
    stands(w, number, "suspect", "2")
  end
  assert(step(w):find("suspects (3)", 1, true) ~= nil)
end

local ALONE <const> = "a10e"
local MADE <const> = "log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ " .. ALONE
local ALONE_RUN <const> = "actions/workflows/ci.yml/runs?event=push&branch=train/main-6-1&head_sha=" .. ALONE .. "&per_page=1"
--- The jobs of the run of main alone.
local MAINS_JOBS <const> = "actions/runs/4/jobs?filter=latest&per_page=100"
local MAIN_ALONE <const> = PUSH .. "--force-with-lease=refs/heads/train/main-77-1: " .. TO .. "HEAD:refs/heads/train/main-77-1"

--- Makes `train/main-6-1`, main alone with the share line `share`, whose run 4 of ci is `status`, `conclusion`, `attempt`.
local function main_alone(w: World, share: string, status: string, conclusion: string, attempt: integer)
  w.get["git/matching-refs/heads/train/main-"] = '[{"ref":"refs/heads/train/main-6-1","object":{"sha":"' .. ALONE .. '"}}]'
  w.git["rev-parse " .. ALONE .. "^"] = "mainsha\n"
  w.git["rev-parse " .. MAIN] = "mainsha\n"
  w.git[MADE] = "1970-01-01T00:10:00Z\n"
  w.git["log -1 --format=%B " .. ALONE] = "Test main alone\n\nChecked-share: " .. share .. "\n"
  w.get[ALONE_RUN] = ('{"workflow_runs":[{"id":4,"status":"%s","conclusion":%s,"updated_at":"1970-01-01T00:15:00Z","run_attempt":%d}]}'):format(
    status, if conclusion == "" then "null" else '"' .. conclusion .. '"' end, attempt)
end

--- One that fails alone, and several that fail in the checked suites alone
--- and name no test to search for, wait for a run of main alone, of the same
--- share; several that fail elsewhere are halved with none.
local function test_main_is_tested_alone_before_one_is_blamed()
  local cases: {{members: {integer}, job: string, alone: boolean}} = {
    { members = { 1 }, job = "linux-x86_64", alone = true },
    { members = { 1, 2 }, job = "linux-x86_64-checked-2of4", alone = true },
    { members = { 1, 2 }, job = "linux-x86_64-checked-narrowing-2of4", alone = true },
    { members = { 1, 2 }, job = "linux-x86_64", alone = false },
  }
  for i, case in ipairs(cases) do
    local w = world()
    open(w, case.members)
    train(w, case.members, "completed", "failure", 2)
    failed_job(w, 3, 8, case.job, { if case.alone then "test: FAIL  a.b_test: no such module" else "error: no" end })
    local said = step(w)
    local where = "case " .. tostring(i) .. ": " .. said
    if case.alone then
      assert(said == "train/run-5-1 failed: train/main-77-1 runs main alone first", where)
      assert(at(w.ran, "commit --no-verify --quiet --allow-empty --author=whilpbot[bot] <whilpbot[bot]@users.noreply.github.com> --message=Test main alone, which train/run-5-1 failed on\n\nChecked-share: 2/4") ~= nil, where)
      local pushed = assert(at(w.ran, MAIN_ALONE), where)
      assert(at(w.ran, "checkout --quiet --detach --force mainsha") == pushed - 2, where)
      assert(#w.api == 0 and #w.pushes == 1, where)
    else
      assert(said:find("suspects (2)", 1, true) ~= nil and at(w.ran, MAIN_ALONE) == nil, where)
    end
  end
end

--- While main alone is in its run the train waits; a run of another share,
--- of another main than the train's, or an old one says nothing.
local function test_a_failed_train_waits_for_the_run_of_main_alone()
  local function after(prepare: function(w: World)): string
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, "completed", "failure", 2)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
    main_alone(w, "2/4", "in_progress", "", 1)
    prepare(w)
    local said = step(w)
    -- The run of a main that nobody waits for is cancelled.
    local gone = w.git["rev-parse " .. ALONE .. "^"] == "older\n"
    assert(#w.api == (if gone then 1 else 0 end) and (not gone or w.api[1] == "POST actions/runs/4/cancel "), table.concat(w.api, "|"))
    return said
  end
  local waits = after(function(_w: World) end)
  assert(waits == "train/run-5-1 failed: main alone is in its run 4: in_progress", waits)
  local old = after(function(w: World)
    w.git[MADE] = "1969-12-31T20:00:00Z\n"
    w.get[ALONE_RUN] = assert(w.get[ALONE_RUN]):gsub("1970%-01%-01T00:15", "1969-12-31T20:00")
  end)
  assert(old == waits, old)
  local begins = after(function(w: World) w.get[ALONE_RUN] = '{"workflow_runs":[]}' end)
  assert(begins == "train/run-5-1 failed: train/main-6-1 has no run of ci yet", begins)
  local others: {function(w: World)} = {
    function(w: World) main_alone(w, "1/4", "in_progress", "", 1) end,
    function(w: World) w.git["rev-parse " .. ALONE .. "^"] = "older\n" end,
    -- One that is old is waited for while it runs.
    function(w: World)
      main_alone(w, "2/4", "completed", "failure", 1)
      w.get[ALONE_RUN] = assert(w.get[ALONE_RUN]):gsub("1970%-01%-01T00:15", "1969-12-31T20:00")
    end,
    -- One that ran less than the train did.
    function(w: World)
      failed_job(w, 3, 8, "linux-x86_64-checked-1", { "test: FAIL  a.b_test test_c: no" })
    end,
  }
  for _, prepare in ipairs(others) do
    local said = after(prepare)
    assert(said:find("train/main-77-1 runs main alone first", 1, true) ~= nil, said)
  end
end

--- Where main alone fails all that the train failed, whatever else each
--- message holds, its pull requests are held and nobody is blamed; the
--- owner of the first alone is told anew where a comment is there, with what landed since main last
--- passed. The rest board without them.
local function test_a_broken_main_puts_nobody_off()
  local w = world()
  open(w, { 1, 2, 3 })
  w.get["issues/2/comments?per_page=100"] = "[" .. own(8, "x") .. "]"
  train(w, { 1, 2 }, "completed", "failure", 2)
  failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test: took 3 s" })
  main_alone(w, "2/4", "completed", "failure", 1)
  failed_job(w, 4, 9, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test: took 4 s", "test: FAIL  a.b_test test_d: no" })
  w.git["log --max-count=50 --format=%H%n%B%x00 --grep=^Checked-share: 2/4 " .. MAIN] =
    "ff\nQuote\n\nChecked-share: 2/4\n\nWhy.\n\nLanded-from: #6 at 66\n\0\n01d\nFix 5 (#5)\n\nChecked-share: 2/4 wide\nLanded-from: #5 at 55\n\0\n"
  w.git["log --max-count=50 --format=%s 01d.." .. MAIN] = "Break it (#7)\n"
  local c = context(w)
  local send = c.client.send
  c.client.send = function(request: GithubApi.Request): GithubApi.Reply?, string
    -- What is said is read after it.
    for number = 1, 2 do
      if (request.body or ""):find("<!-- held aa" .. tostring(number) .. " " .. ALONE .. " -->", 1, true) ~= nil then
        stands(w, number, "held", ALONE)
      end
    end
    return send(request)
  end
  local said = Train.step(c)
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  local first, second = (assert(w.api[1]):gsub("\\/", "/")), assert(w.api[2])
  assert(first:find("POST issues/1/comments", 1, true) == 1 and second:find("PATCH issues/comments/8", 1, true) == 1,
    first .. second)
  assert(first:find("failed as main does without this change: https://github.com/owner/repo/actions/runs/4", 1, true) ~= nil and
      first:find("test_d", 1, true) ~= nil and first:find("Break it (#7)", 1, true) ~= nil and first:find("at 01d", 1, true) ~= nil, first)
  assert(said:find("main fails the same tests alone", 1, true) ~= nil and
      said:find("not ready, main fails the same tests: #1", 1, true) ~= nil and
      said:find("train/run-77-1 holds 1: #3", 1, true) ~= nil, said)
  assert(at(w.ran, PUSH .. "--force-with-lease=refs/heads/train/main-6-1:") == nil, "main alone goes while it speaks for main")
end

--- Where a search blames no change, as main fails the test too, a run of main alone that fails the same holds them all.
local function test_a_search_that_blames_no_change_puts_nobody_off()
  local w = search({ ["0 main"] = true, ["1 #1"] = true, ["2 #2"] = true, ["3 #3"] = true }, 2)
  failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
  main_alone(w, "2/4", "completed", "failure", 1)
  failed_job(w, 4, 9, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
  w.git["log --max-count=50 --format=%H%n%B%x00 --grep=^Checked-share: 2/4 " .. MAIN] = ""
  local said = step(w)
  assert(said:find("main fails the same tests alone", 1, true) ~= nil, said)
  for number = 1, 3 do
    assert(at(w.api, "POST issues/" .. tostring(number) .. "/comments") ~= nil and
        assert(w.api[number]):find("<!-- held aa", 1, true) ~= nil, table.concat(w.api, "|"))
  end
end

--- Where the train fails a test main alone does not, or main alone passed,
--- the change is at fault.
local function test_a_failure_main_does_not_have_is_the_changes()
  for _, main_too in ipairs({ true, false }) do
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, "completed", "failure", 2)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no", "test: FAIL  a.b_test test_new: no" })
    main_alone(w, "2/4", "completed", if main_too then "failure" else "success" end, 1)
    if main_too then failed_job(w, 4, 9, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" }) end
    assert(step(w):find("put off, since it fails alone: #1", 1, true) ~= nil)
    assert(assert(w.api[1]):find("<!-- off aa1 -->", 1, true) ~= nil, w.api[1])
  end
end

--- Where a run's list may be longer than GitHub shows, a failure that main
--- alone shares holds the train; with none in common nobody can tell.
local function test_a_list_that_is_cut_short_blames_nobody_for_the_rest()
  for _, shared in ipairs({ true, false }) do
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, "completed", "failure", 2)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_1: no", "test: FAIL  a.b_test test_z: no" })
    main_alone(w, "2/4", "completed", "failure", 2)
    local ten: mut {string} = {}
    for i = 1, 10 do
      ten[i] = "test: FAIL  a.b_test test_" .. (if shared then "" else "x" end) .. tostring(i) .. ": no"
    end
    failed_job(w, 4, 9, "linux-x86_64", ten)
    local said = step(w)
    assert(assert(w.api[1]):find(if shared then "<!-- held aa1 " .. ALONE else "<!-- off aa1 -->" end, 1, true) ~= nil, said)
    assert((assert(w.api[1]):find("could not be tested whole", 1, true) ~= nil) == (not shared), w.api[1])
  end
end

--- A run of main alone that gave no whole answer for the job the train
--- failed in has its failed jobs run again once; then, as where its push
--- started none, the change is put off and the comment says that main
--- could not be compared. Two that say nothing twice are the same failure.
local function test_main_alone_that_gives_no_answer_runs_again_once()
  local c <const> = '"test: FAIL  a.b_test test_c: no"'
  local record Case
    --- What the train's failed job says, and main alone's jobs, as [name, conclusion, message].
    says: string
    --- What its runner says besides.
    also?: string
    --- That job, linux-x86_64 where not given.
    job?: string
    jobs: {{string}}
    --- The mark the first and the second attempt give, "" for the jobs run again.
    marks: {string}
    note: boolean
  end
  local cases: {Case} = {
    -- The runner was lost, or the job never ran.
    { says = c, jobs = { { "linux-x86_64", "cancelled", "" } }, marks = { "", "off" }, note = true },
    { says = c, jobs = { { "linux-x86_64", "failure", "" } }, marks = { "", "off" }, note = true },
    { says = c, jobs = { { "linux-x86_64", "failure", '"The process /usr/bin/git failed"' } }, marks = { "", "off" }, note = true },
    { says = c, jobs = { { "train ref", "failure", '"error: no"' } }, marks = { "", "off" }, note = true },
    { says = c, jobs = { { "linux-x86_64", "skipped", "" }, { "train ref", "failure", '"error: no"' } }, marks = { "", "off" }, note = true },
    -- Another job of main alone failed; this one answered.
    { says = c, jobs = { { "linux-x86_64", "success", "" }, { "check", "failure", '"error: no"' } }, marks = { "off", "off" }, note = false },
    { says = c, jobs = { { "linux-x86_64", "failure", (c:gsub("test_c", "test_d")) } }, marks = { "off", "off" }, note = false },
    { says = c, also = "The hosted runner lost communication with the server.", jobs = { { "linux-x86_64", "failure", c } }, marks = { "held", "held" }, note = false },
    { says = c, jobs = { { "linux-x86_64", "failure", c }, { "check", "cancelled", "" } }, marks = { "", "held" }, note = false },
    -- The gate alone failed, for a C function no share entered.
    { says = '"core/x.c:f: a C function no test enters"', job = "ci", jobs = { { "linux-x86_64", "failure", c }, { "ci", "failure", c } },
      marks = { "off", "off" }, note = false },
    -- Said by nobody, main's own gate fails with its other job, or by itself.
    { says = "", job = "ci", jobs = { { "alpine-x86_64", "failure", c }, { "ci", "failure", "" } }, marks = { "", "off" }, note = true },
    { says = "", job = "ci", jobs = { { "ci", "failure", "" } }, marks = { "held", "held" }, note = false },
    -- The train's job was ended by the clock.
    { says = "", jobs = { { "linux-x86_64", "cancelled", "" } }, marks = { "", "held" }, note = false },
    { says = "", jobs = { { "train ref", "failure", '"error: no"' } }, marks = { "", "off" }, note = true },
    { says = "", jobs = { { "linux-x86_64", "failure", c } }, marks = { "held", "held" }, note = false },
    { says = "", jobs = { { "linux-x86_64", "success", "" }, { "check", "cancelled", "" } }, marks = { "off", "off" }, note = false },
  }
  for i, case in ipairs(cases) do
    for attempt, mark in ipairs(case.marks) do
      local w = world()
      open(w, { 1 })
      train(w, { 1 }, "completed", "failure", 2)
      failed_job(w, 3, 8, case.job or "linux-x86_64", if case.says == "" then {} else { (case.says:gsub('"', "")), case.also or "Process completed with exit code 1." } end)
      main_alone(w, "2/4", "completed", "failure", attempt)
      -- Only a wide train is held to what the gate joins.
      if case.job ~= nil then main_alone(w, "2/4 wide", "completed", "failure", attempt) end
      local jobs: mut {string} = {}
      for id, job in ipairs(case.jobs) do
        jobs[id] = ('{"id":%d,"name":"%s","conclusion":"%s"}'):format(40 + id, assert(job[1]), assert(job[2]))
        w.get["check-runs/" .. tostring(40 + id) .. "/annotations?per_page=100"] =
          if job[3] == "" then "[]" else '[{"annotation_level":"failure","message":' .. assert(job[3]) .. "}]" end
      end
      w.get[MAINS_JOBS] = '{"jobs":[' .. table.concat(jobs, ",") .. "]}"
      local said = step(w)
      local where = "case " .. tostring(i) .. " attempt " .. tostring(attempt) .. ": " .. said .. table.concat(w.api, "|")
      if mark == "" then
        assert(#w.api == 1 and at(w.api, "POST actions/runs/4/rerun-failed-jobs") == 1 and #w.pushes == 0, where)
        assert(said:find("its failed jobs run again", 1, true) ~= nil, where)
      else
        local told = assert(w.api[1], where)
        assert(told:find("<!-- " .. mark .. " aa1 ", 1, true) ~= nil, where)
        assert((told:find("Main alone could not be tested whole", 1, true) ~= nil) == case.note, where)
      end
    end
  end
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  main_alone(w, "2/4", "completed", "failure", 1)
  w.get[ALONE_RUN] = '{"workflow_runs":[]}'
  w.git[MADE] = "1969-12-31T23:40:00Z\n"
  step(w)
  local told = assert(w.api[1])
  assert(told:find("<!-- off aa1 -->", 1, true) ~= nil and told:find("its push started no run of ci", 1, true) ~= nil, told)
end

--- A compiler's line is the same failure in another checkout.
local function test_a_path_of_the_checkout_tells_no_failure_apart()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  failed_job(w, 3, 8, "linux-x86_64", { "/home/runner/work/cosmic/f13bdf/core/read.c:42:34: error: no" })
  main_alone(w, "2/4", "completed", "failure", 1)
  failed_job(w, 4, 9, "linux-x86_64", { "/home/runner/work/cosmic/742/core/read.c:40:34: error: no" })
  step(w)
  assert(assert(w.api[1]):find("<!-- held aa1 ", 1, true) ~= nil, w.api[1])
end

--- A held mark goes on the very head that failed, and on none that takes no comment.
local function test_only_the_head_that_failed_is_held()
  local w = world()
  open(w, { 1, 2, 3 })
  local listed <const> = "pulls?state=open&base=main&sort=created&direction=asc&per_page=100"
  w.get[listed] = assert(w.get[listed]):gsub('"number":2,', '"number":2,"locked":true,')
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test: no such module" })
  main_alone(w, "2/4", "completed", "failure", 1)
  failed_job(w, 4, 9, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test: no such module" })
  w.git["log --max-count=50 --format=%H%n%B%x00 --grep=^Checked-share: 2/4 " .. MAIN] = ""
  step(w)
  local held: mut {string} = {}
  for _, call in ipairs(w.api) do
    if call:find("<!-- held ", 1, true) ~= nil then
      held[#held + 1] = call:match("issues/%d+") or call
    end
  end
  assert(table.concat(held, " ") == "issues/3", table.concat(w.api, "|"))
end

--- One pushed to since its lone train failed costs no run of main alone.
local function test_a_stale_head_asks_nothing_of_main()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  local said = step(w)
  assert(said:find("changed since: #1", 1, true) ~= nil and at(w.ran, MAIN_ALONE) == nil, said)
end

--- A train that names no share is halved as before; a wide one that fails
--- elsewhere stays wide.
local function test_a_train_keeps_what_its_share_says()
  for message, mark in pairs({ ["Fix\n\nLanded-from: #1 at aa1\n"] = "0wide", ["Fix\n\nChecked-share: 2/4 wide\nLanded-from: #1 at aa1\n"] = "2wide" }) do
    local w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, "completed", "failure", 2)
    w.git["log -1 --format=%B " .. TRAIN_SHA] = message
    failed_job(w, 3, 8, if mark == "0wide" then "linux-x86_64-checked-2" else "linux-x86_64" end, { "error: no" })
    step(w)
    assert(assert(w.api[1]):find("<!-- suspect aa1 " .. mark .. " run-5-1 -->", 1, true) ~= nil, w.api[1])
  end
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1 })
  stands(w, 1, "suspect", "0wide")
  step(w)
  local made = assert(w.ran[assert(at(w.ran, "commit --no-verify"))])
  assert(made:find("\nChecked-share: 4/4 wide\n", 1, true) ~= nil, made)
end

--- Where a job failed that only a wide train is sure to run, main alone
--- and the smaller trains are wide, whatever they change.
local function test_what_failed_wide_is_looked_for_wide()
  local cases: {string:boolean} = { ["linux-x86_64-checked-1"] = true,
    ["linux-x86_64-checked-2"] = true, ["linux-x86_64-checked-3"] = true, ["linux-x86_64-checked-4"] = true,
    ["linux-x86_64-checked-6"] = true, ["ci"] = true,
    ["linux-x86_64-checked-2of4"] = false, ["linux-x86_64"] = false }
  for job, wide in pairs(cases) do
    local line = "Checked-share: 2/4" .. (if wide then " wide" else "" end)
    local w = world()
    open(w, { 1 })
    train(w, { 1 }, "completed", "failure", 2)
    failed_job(w, 3, 8, job, { "error: no" })
    step(w)
    local made = assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --allow-empty"))])
    assert(made:sub(-#line) == line, job .. ": " .. made)
    -- Main alone does not fail so.
    w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, "completed", "failure", 2)
    failed_job(w, 3, 8, job, { "error: no" })
    main_alone(w, (line:gsub("^Checked%-share: ", "")), "completed", "success", 1)
    step(w)
    assert(assert(w.api[1]):find("<!-- suspect aa1 2" .. (if wide then "wide" else "" end) .. " run-5-1 -->", 1, true) ~= nil, w.api[1])
    -- The next train of them says so too.
    w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1, 2 })
    stands(w, 1, "suspect", "2" .. (if wide then "wide" else "" end))
    step(w)
    local first = assert(w.ran[assert(at(w.ran, "commit --no-verify --quiet --cleanup=verbatim --author=A <a@b> --message=Fix 1"))])
    assert(first:find("\n" .. line .. "\nLanded-from: #1 at aa1\n", 1, true) ~= nil, first)
  end
end

--- One held already is told in the comment it has, and a failure outside the
--- shares names no commits.
local function test_one_held_again_is_not_told_anew()
  local w = world()
  open(w, { 1 })
  stands(w, 1, "held", "0ld")
  train(w, { 1 }, "completed", "failure", 2)
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  main_alone(w, "2/4", "completed", "failure", 1)
  failed_job(w, 4, 9, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
  step(w)
  local told = assert(w.api[1])
  assert(told:find("PATCH issues/comments/8", 1, true) == 1 and told:find("<!-- held aa1 " .. ALONE .. " -->", 1, true) ~= nil and
      told:find("What landed since", 1, true) == nil, told)
end

--- Once main moved, or the run of main alone is three hours old, its branch
--- goes and what it held boards.
local function test_what_a_broken_main_held_boards_again()
  local cases: {{key: string, answer: string}} = {
    { key = "rev-parse " .. MAIN, answer = "moved\n" }, { key = ALONE_RUN, answer = "" },
    { key = "", answer = "" }, { key = "success", answer = "" },
  }
  for _, case in ipairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    stands(w, 1, "held", ALONE)
    main_alone(w, "2/4", "completed", "failure", 1)
    if case.key == ALONE_RUN then
      w.get[ALONE_RUN] = assert(w.get[ALONE_RUN]):gsub("1970%-01%-01T00:15", "1969-12-31T20:00")
    elseif case.key == "success" then
      -- It passed when it ran again: it holds nothing, and still speaks.
      main_alone(w, "2/4", "completed", "success", 2)
    elseif case.key ~= "" then
      -- Main moved past it while its run went on, which is cancelled.
      main_alone(w, "2/4", "in_progress", "", 1)
      w.git[case.key] = case.answer
    end
    local said = step(w)
    assert((at(w.api, "POST actions/runs/4/cancel") ~= nil) == (case.answer ~= ""), table.concat(w.api, "|"))
    local gone = at(w.ran, PUSH .. "--force-with-lease=refs/heads/train/main-6-1:" .. ALONE .. " " .. TO .. ":refs/heads/train/main-6-1") ~= nil
    assert(gone == (case.key ~= "" and case.key ~= "success") and (said:find("holds 1: #1", 1, true) ~= nil) == (case.key ~= ""), case.key .. ": " .. said)
  end
end

--- One that fails alone is put off, and is told what failed: long
--- text is cut, and still valid where the cut falls in a character.
local function test_one_that_fails_alone_is_put_off()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  main_alone(w, "2/4", "completed", "success", 1)
  w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":8,"conclusion":"failure"}]}'
  w.get["check-runs/8/annotations?per_page=100"] = '[{"annotation_level":"failure","message":"x_test test_y: no' ..
    ("é"):rep(3000) .. '"}]'
  step(w)
  local told = assert(w.api[1])
  assert(told:find("<!-- off aa1 -->", 1, true) ~= nil and #w.api == 1, told)
  assert(told:find("POST issues/1/comments", 1, true) == 1 and told:find("x_test test_y: no", 1, true) ~= nil and
      told:find("actions/runs/3", 1, true) ~= nil and told:find("(cut)", 1, true) ~= nil and #told < 5100, told)
end

--- Makes `numbers` a train by hand at `hand`, made at second 900, whose run is `status`, `conclusion`.
local function by_hand(w: World, name: string, numbers: {integer}, status: string, conclusion: string, attempt?: integer)
  train(w, numbers, status, conclusion, attempt or 1)
  w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/' .. name .. '","object":{"sha":"' .. TRAIN_SHA .. '"}}]'
  w.get["actions/workflows/ci.yml/runs?event=push&branch=" .. name .. "&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    assert(w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"])
  w.get["git/matching-refs/heads/train/run-"] = "[]"
end

--- Makes the run of the train by hand `name` at `sha` one that passed at second `ended`,
--- where main's own run began at second `main`, or is not there yet for -1.
local function hand_passed(w: World, name: string, sha: string, ended: integer, main: integer)
  local function time(seconds: integer): string
    return ("1970-01-01T00:%02d:%02dZ"):format(seconds // 60, seconds % 60)
  end
  w.get["actions/workflows/ci.yml/runs?event=push&branch=" .. name .. "&head_sha=" .. sha .. "&per_page=1"] =
    '{"workflow_runs":[{"id":4,"status":"completed","conclusion":"success","updated_at":"' .. time(ended) .. '","run_attempt":1}]}'
  w.git["rev-parse " .. MAIN] = "ma1n\n"
  w.get["actions/workflows/ci.yml/runs?event=push&branch=main&head_sha=ma1n&per_page=1"] = if main < 0 then '{"workflow_runs":[]}'
    else '{"workflow_runs":[{"id":5,"status":"in_progress","conclusion":null,"created_at":"' .. time(main) .. '","run_attempt":1}]}' end
end

--- [`Train.by_hand`] of `words`, with git's own credentials. A push of main
--- moves it, as git then sees it.
local function hand(w: World, ...: string): string
  local c = context(w)
  return Train.by_hand({
    client = c.client, repository = c.repository, name = "", most = 0, push_token = "", now = c.now, writers = {}, broken = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      if table.concat(argv, " ") == HAND_TO_MAIN then
        w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " " .. MAIN] = ""
      end
      return c.git(argv, env)
    end,
  }, { ... })
end

local NEXT_SHA <const> = "f00d"
local ON <const> = "merge-base --is-ancestor "

--- Makes a second train, `train/run-5-1-2`, of `numbers`, beside [`train`]'s of
--- `lower`: on top of it, or on main as it is. Its run 4 is `status`, `conclusion`.
local function second(w: World, lower: {integer}, numbers: {integer}, on_top: boolean, status: string, conclusion: string)
  train(w, lower, "in_progress", "", 1)
  local one <const> = '{"ref":"refs/heads/train/run-5-1","object":{"sha":"' .. TRAIN_SHA .. '"}}'
  local two <const> = '{"ref":"refs/heads/train/run-5-1-2","object":{"sha":"' .. NEXT_SHA .. '"}}'
  -- A train is met after the one it stands on, whatever GitHub's order.
  w.get["git/matching-refs/heads/train/run-"] = "[" .. (if on_top then two .. "," .. one else one .. "," .. two end) .. "]"
  w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1-2&head_sha=" .. NEXT_SHA .. "&per_page=1"] =
    ('{"workflow_runs":[{"id":4,"status":"%s","conclusion":%s,"run_attempt":2}]}'):format(status,
      if conclusion == "" then "null" else '"' .. conclusion .. '"' end)
  w.get["actions/runs/4/jobs?filter=latest&per_page=100"] = '{"jobs":[]}'
  w.git[ON .. TRAIN_SHA .. " " .. NEXT_SHA] = if on_top then "" else "!" end
  w.git[ON .. NEXT_SHA .. " " .. TRAIN_SHA] = "!"
  w.git[ON .. NEXT_SHA .. " " .. MAIN] = "!"
  w.git[ON .. MAIN .. " " .. NEXT_SHA] = ""
  w.git["merge-base " .. MAIN .. " " .. NEXT_SHA] = "mainsha\n"
  w.git["log -1 --format=%B " .. NEXT_SHA] = "Fix\n\nChecked-share: 2/4\nLanded-from: #9 at aa9\n"
  local commits: mut {string} = {}
  for _, number in ipairs(lower) do
    if on_top then commits[#commits + 1] = "c" .. tostring(number) end
  end
  for _, number in ipairs(numbers) do
    commits[#commits + 1] = "d" .. tostring(number)
    w.git["log -1 --format=%B d" .. tostring(number)] = ("Fix\n\nLanded-from: #%d at aa%d\n"):format(number, number)
  end
  w.git["rev-list --reverse " .. MAIN .. ".." .. NEXT_SHA] = table.concat(commits, "\n") .. "\n"
end

--- By hand, one that changes a workflow file, and was put off for it, boards
--- on the running train, and is pushed to origin with no token.
local function test_a_train_is_built_by_hand()
  local w = world()
  open(w, { 1, 2 })
  stands(w, 1, "off")
  train(w, { 3 }, "in_progress", "", 1)
  w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
  -- Its share follows that of the train it stands on, or main's.
  w.git[NEWEST_SHARE .. TRAIN_SHA] = "ab\nFix 3 (#3)\n\nChecked-share: 1/4\nLanded-from: #3 at aa3\n\0\n"
  w.git["diff --name-only --no-renames -z base aa1"] = ".github/workflows/ci.yml\0"
  local said = hand(w, "1", "#2")
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  assert(said:find("train/hand-1-2-1000 is pushed, on train/run-5-1. ", 1, true) == 1, said)
  assert(w.ran[#w.ran] == PUSH .. "origin HEAD:refs/heads/train/hand-1-2-1000" and #w.pushes == 0 and #w.api == 0, w.ran[#w.ran])
  assert(assert(w.ran[assert(at(w.ran, "commit "))]):find("\nChecked-share: 2/4\nLanded-from: #1 at aa1\n", 1, true) ~= nil)
  -- It stands on none that main moved past.
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
  assert(hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed. ", 1, true) == 1)
  -- Nor on one that failed for good, which it would fail with; nor on one that failed once, beside which another goes.
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = ""
  train(w, { 3 }, "completed", "failure", 2)
  assert(hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed. ", 1, true) == 1)
  train(w, { 3 }, "completed", "failure", 1)
  assert(hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed. ", 1, true) == 1)
  -- Nor on one that still runs, of which a job named the test that failed.
  for _, attempt in ipairs({ 1, 2 }) do
    for line, on in pairs({ ["test: FAIL  a_test  test_b"] = false, ["The hosted runner lost communication with the server."] = true }) do
      train(w, { 3 }, "in_progress", "", attempt)
      failed_job(w, 3, 8, "check", { line })
      assert((hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed, on train/run-5-1. ", 1, true) == 1) == (on and attempt == 1), line)
    end
  end
  -- One that runs again, or will, may yet land.
  Test.raises(function() hand(w, "3") end, "#3 is on train/run-5-1: wait until that one is over")
  train(w, { 3 }, "completed", "failure", 1)
  Test.raises(function() hand(w, "3") end, "#3 is on train/run-5-1: wait until that one is over")
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
  -- Nor on one of suspects.
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = ""
  train(w, { 3 }, "in_progress", "", 1)
  stands(w, 3, "suspect", "2 run-4-1")
  assert(hand(w, "1", "2"):find("train/hand-1-2-1000 is pushed. ", 1, true) == 1)
  -- Which may yet land, so none that it holds goes by hand.
  Test.raises(function() hand(w, "3") end, "#3 is on train/run-5-1: wait until that one is over")
  -- Of a train on another, its own pull requests, the last, say so.
  second(w, { 1 }, { 3 }, true, "in_progress", "")
  assert(hand(w, "2"):find("train/hand-2-1000 is pushed, on train/run-5-1. ", 1, true) == 1)
  Test.raises(function() hand(w, "3") end, "#3 is on train/run-5-1-2: wait")
  train(w, { 3 }, "in_progress", "", 1)
  w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
  -- One put off for anything else stays off.
  stands(w, 2, "off")
  Test.raises(function() hand(w, "1", "2") end, "#2 was put off")
  w.get["issues/2/comments?per_page=100"] = "[]"
  -- One that is not ready, or conflicts, stops it, and nothing is said on it.
  w.git["merge-tree --write-tree --no-messages --name-only " .. MAIN .. " aa2"] = "!abc\na.tl\n"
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
    ["#2 no longer holds"] = function(w: World)
      w.get["pulls/2"] = pull(2):gsub("aa2", "newer")
      w.git["merge-base --is-ancestor aa2 newer"] = "!"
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
  assert(not first("train/hand-1-900", { 1 }, "completed", "cancelled"))
  -- One that passed and that nobody lands holds the others for some minutes alone, from when main came to what it stands on.
  for _, case in ipairs({ { passed = 960, main = 0, sits = false }, { passed = 959, main = 0, sits = true },
      { passed = 0, main = 960, sits = false }, { passed = 0, main = 959, sits = true }, { passed = 0, main = -1, sits = false } }) do
    local held = first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
      hand_passed(w, "train/hand-1-900", TRAIN_SHA, case.passed, case.main)
      w.now = 960 + 299
    end)
    assert(held ~= case.sits, tostring(case.passed) .. " " .. tostring(case.main))
  end
  assert(not first("train/hand-1-900", { 4, 1 }, "completed", "success"))
  -- One too old, or from a clock that is wrong, holds nothing up.
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.now = 900 + 5400
  end))
  assert(not first("train/hand-1-99999", { 1 }, "completed", "success"))
  -- Nor does one that may not land any more; one off main goes.
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.get["pulls/1"] = pull(1):gsub("aa1", "newer")
    w.git["merge-base --is-ancestor aa1 newer"] = "!"
  end))
  local ran: {string} = {}
  local asked: {string} = {}
  assert(not first("train/hand-1-900", { 1 }, "completed", "success", function(w: World)
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    ran = w.ran
  end))
  assert(not first("train/hand-1-900", { 1 }, "in_progress", "", function(w: World)
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    asked = w.api
  end))
  assert(at(asked, "POST actions/runs/3/cancel") ~= nil)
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

--- A train made by hand that failed its first attempt has its failed jobs run again by the action, and goes first
--- meanwhile; one whose failure is no flake, or that failed again, holds nothing up.
local function test_a_failed_train_made_by_hand_runs_again_and_goes_first()
  local again <const> = "POST actions/runs/3/rerun-failed-jobs"
  local flake <const> = '[{"annotation_level":"failure","message":"test: FAIL  x_test test_y: no"}]'
  for case, given in pairs({
      ["a flake"] = { jobs = '{"id":8,"name":"a","conclusion":"failure"}', notes = flake, attempt = 1, status = 201, first = true, asked = true },
      ["a failure in two jobs"] = { jobs = '{"id":8,"name":"a","conclusion":"failure"},{"id":8,"name":"b","conclusion":"failure"}',
          notes = flake, attempt = 1, status = 201, first = false, asked = false },
      ["a tree that does not build"] = { jobs = '{"id":8,"name":"a","conclusion":"failure"}',
          notes = '[{"annotation_level":"failure","title":"boot' .. Failures.UNBUILT .. '","message":"a.tl:1:1: no"}]',
          attempt = 1, status = 201, first = false, asked = false },
      ["a second failure"] = { jobs = "", notes = "[]", attempt = 2, status = 201, first = false, asked = false },
      ["one GitHub will not run again"] = { jobs = "", notes = "[]", attempt = 1, status = 403, first = false, asked = true },
  }) do
    local w = world()
    open(w, { 1, 2 })
    by_hand(w, "train/hand-1-900", { 1 }, "completed", "failure", given.attempt)
    w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[' .. given.jobs .. ']}'
    w.get["check-runs/8/annotations?per_page=100"] = given.notes
    w.status[again] = given.status
    local said = step(w)
    assert((said:find("train/hand-1-900 goes first: no train", 1, true) ~= nil) == given.first, case .. ": " .. said)
    assert((at(w.api, again) ~= nil) == given.asked, case .. ": " .. table.concat(w.api, "|"))
  end
  -- What was pushed on top since may be the fix: neither the failure nor its second attempt holds that up.
  for attempt, status in ipairs({ "completed", "in_progress" }) do
    local w = world()
    open(w, { 1, 2 })
    by_hand(w, "train/hand-1-900", { 1 }, status, if status == "completed" then "failure" else "" end, attempt)
    w.get["pulls/1"] = pull(1):gsub("aa1", "newer")
    local said = step(w)
    assert(said:find("goes first", 1, true) == nil and at(w.api, again) == nil, status .. ": " .. said)
  end
  -- Also beside two trains of the action's, where it builds none.
  local w = world()
  second(w, { 3 }, { 4 }, true, "in_progress", "")
  open(w, { 1, 3, 4 })
  local kept: mut {string:string} = {}
  for path, answer in pairs(w.get) do
    if path:find("train/run-", 1, true) ~= nil then kept[path] = answer end
  end
  by_hand(w, "train/hand-1-900", { 1 }, "completed", "failure")
  for path, answer in pairs(kept) do
    w.get[path] = answer
  end
  local said = step(w)
  assert(at(w.api, again) ~= nil and #w.pushes == 0, said .. table.concat(w.api, "|"))
  -- By hand, a failed one keeps nobody from building the next.
  w = world()
  open(w, { 1, 2 })
  by_hand(w, "train/hand-1-900", { 1 }, "completed", "failure")
  assert(hand(w, "2"):find("train/hand-2-1000 is pushed", 1, true) == 1 and at(w.api, again) == nil)
end

--- The context of `w`, where `pushes` makes another train as soon as a commit's message ends in `line`.
local function meanwhile(w: World, line: string, pushes: function()): Train.Context
  local c = context(w)
  return {
    client = c.client, repository = c.repository, name = c.name, most = c.most, push_token = c.push_token, now = c.now, writers = {}, broken = {},
    git = function(argv: {string}, env?: {string:string}): Train.Ran
      if argv[1] == "commit" and assert(argv[#argv]):sub(-#line) == line then pushes() end
      return c.git(argv, env)
    end,
  }
end

--- A train of the other kind that is pushed while one is built, after it was looked for, would land in its place or
--- never: the action builds none beside one made by hand, and by hand it is built again, on the action's.
local function test_a_train_pushed_while_another_is_built_is_met()
  local w = world()
  open(w, { 1, 2, 3 })
  stands(w, 3, "suspect", "2 run-4-1")
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  local said = Train.step(meanwhile(w, "Landed-from: #2 at aa2\n", function()
    by_hand(w, "train/hand-1-900", { 1 }, "in_progress", "")
  end))
  assert(said == "train/hand-1-900 goes first: no train of #1, #2" and #w.pushes == 0, said)

  -- So it is where that one was put on the train that this one goes on.
  w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1 }, "in_progress", "", 1)
  w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
  said = Train.step(meanwhile(w, "Landed-from: #3 at aa3\n", function()
    w.git["log -1 --format=%B d2"] = "Fix (#2)\n\nLanded-from: #2 at aa2\n"
    w.git["rev-list --reverse " .. MAIN .. "..f00d"] = "c1\nd2\n"
    w.git["merge-base --is-ancestor f00d " .. MAIN] = "!"
    w.git["merge-base --is-ancestor " .. MAIN .. " f00d"] = ""
    w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " f00d"] = ""
    w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/train/hand-2-900","object":{"sha":"f00d"}}]'
    w.get["actions/workflows/ci.yml/runs?event=push&branch=train/hand-2-900&head_sha=f00d&per_page=1"] =
      '{"workflow_runs":[{"id":4,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
  end))
  assert(said:find("\ntrain/hand-2-900 goes first: no train of #2, #3", 1, true) ~= nil and #w.pushes == 0, said)

  w = world()
  open(w, { 1 })
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  w.git[NEWEST_SHARE .. TRAIN_SHA] = "ab\nFix 3 (#3)\n\nChecked-share: 1/4\nLanded-from: #3 at aa3\n\0\n"
  said = Train.by_hand(meanwhile(w, "Landed-from: #1 at aa1\n", function()
    train(w, { 3 }, "in_progress", "", 1)
  end), { "1" })
  assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
  assert(said:find("train/hand-1-1000 is pushed, on train/run-5-1. ", 1, true) == 1, said)
  assert(#w.pushes == 1 and assert(w.ran[#w.ran]):find("HEAD:refs/heads/train/hand-1-1000", 1, true) ~= nil, w.ran[#w.ran])
end

--- A train that passed overtakes one made by hand whose run goes on, or that passed and
--- nobody landed, but not one that passed just now. It lands before one that stands on it.
local function test_a_train_that_passed_waits_only_for_one_made_by_hand_that_passed()
  for _, case in ipairs({ "runs", "passed", "sits", "stands on it" }) do
    local waits = case == "passed"
    local w = world()
    open(w, { 1, 2 })
    by_hand(w, "train/hand-2-900", { 1 }, "in_progress", "")
    train(w, { 1 }, "completed", "success", 1)
    w.git["log -1 --format=%B d2"] = "Fix (#2)\n\nLanded-from: #2 at aa2\n"
    w.git["rev-list --reverse " .. MAIN .. "..f00d"] = if case == "stands on it" then "c1\nd2\n" else "d2\n" end
    w.git["merge-base --is-ancestor f00d " .. MAIN] = "!"
    w.git["merge-base --is-ancestor " .. MAIN .. " f00d"] = ""
    w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/train/hand-2-900","object":{"sha":"f00d"}}]'
    hand_passed(w, "train/hand-2-900", "f00d", 960, 0)
    if case == "runs" then
      w.get["actions/workflows/ci.yml/runs?event=push&branch=train/hand-2-900&head_sha=f00d&per_page=1"] =
        '{"workflow_runs":[{"id":4,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
    end
    w.now = if case == "sits" then 1300 else 1000 end
    local said = Train.step(moving(w))
    assert((said:find("train/run-5-1 passed, and train/hand-2-900 goes first", 1, true) == 1) == waits, case .. ": " .. said)
    assert((at(w.ran, TO_MAIN) ~= nil) == (not waits), case .. ": " .. table.concat(w.ran, "\n"))
  end
end

--- One made by hand on a train that then failed is not overtaken while that may still pass: no other train begins,
--- until its own run failed too. One made by hand on another holds nothing here.
local function test_one_made_by_hand_on_a_failed_train_holds_the_others()
  for _, case in ipairs({ "runs again", "first failure", "hand passed", "hand failed", "failed for good", "beside" }) do
    local waits = case == "runs again" or case == "first failure" or case == "hand passed"
    local w = world()
    open(w, { 1, 2, 3 })
    by_hand(w, "train/hand-2-900", { 1 }, "in_progress", "")
    local ended = case == "first failure" or case == "failed for good"
    train(w, { 1 }, if ended then "completed" else "in_progress" end, if ended then "failure" else "" end, if case == "first failure" then 1 else 2 end)
    if case == "failed for good" then
      failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
      main_alone(w, "2/4", "in_progress", "", 1)
    end
    w.git["log -1 --format=%B d2"] = "Fix (#2)\n\nLanded-from: #2 at aa2\n"
    w.git["rev-list --reverse " .. MAIN .. "..f00d"] = "c1\nd2\n"
    w.git["merge-base --is-ancestor f00d " .. MAIN] = "!"
    w.git["merge-base --is-ancestor " .. MAIN .. " f00d"] = ""
    w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " f00d"] = if case == "beside" then "!" else "" end
    w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/train/hand-2-900","object":{"sha":"f00d"}}]'
    w.get["actions/workflows/ci.yml/runs?event=push&branch=train/hand-2-900&head_sha=f00d&per_page=1"] =
      if case ~= "hand failed" then '{"workflow_runs":[{"id":4,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
        else '{"workflow_runs":[{"id":4,"status":"completed","conclusion":"failure","run_attempt":1}]}' end
    if case == "hand passed" then hand_passed(w, "train/hand-2-900", "f00d", 0, 0) end
    local said = step(w)
    assert((said:find("train/run-77-1 holds 2: #2, #3", 1, true) == nil) == waits and #w.pushes == (if waits then 0 else 1 end), case .. ": " .. said)
  end
end

--- The line that deletes the branch `name`, which stood at `sha`.
local function deletes(name: string, sha: string): string
  return PUSH .. "--force-with-lease=refs/heads/" .. name .. ":" .. sha .. " " .. TO .. ":refs/heads/" .. name
end

--- Once two jobs failed one test, the change at fault is looked for before the others end, and the run is cancelled;
--- one job's word, a lone pull request, a second attempt and suspects wait for the end.
local function test_two_jobs_that_agree_end_the_run()
  local record Case
    members: {integer}
    second: string
    attempt: integer
    suspects?: boolean
    asks: boolean
  end
  local c <const> = "test: FAIL  a.b_test test_c: no"
  local cases: {Case} = {
    { members = { 1, 2 }, second = c, attempt = 1, asks = true },
    { members = { 1, 2 }, second = "test: FAIL  a.b_test test_d: no", attempt = 1, asks = false },
    { members = { 1 }, second = c, attempt = 1, asks = false },
    { members = { 1, 2 }, second = c, attempt = 2, asks = false },
    { members = { 1, 2 }, second = c, attempt = 1, suspects = true, asks = false },
  }
  for i, case in ipairs(cases) do
    local w = world()
    open(w, case.members)
    train(w, case.members, "in_progress", "", case.attempt)
    if case.suspects == true then
      for _, number in ipairs(case.members) do
        stands(w, number, "suspect", "2")
      end
    end
    w.get["actions/runs/3/jobs?filter=latest&per_page=100"] = '{"jobs":[{"id":7,"name":"check","conclusion":null},' ..
      '{"id":8,"name":"linux-x86_64","conclusion":"failure"},{"id":9,"name":"linux-aarch64","conclusion":"failure"}]}'
    for id, message in pairs({ ["8"] = c, ["9"] = case.second }) do
      w.get["check-runs/" .. id .. "/annotations?per_page=100"] = '[{"annotation_level":"failure","message":"' .. message .. '"}]'
    end
    local said = step(w)
    local where = "case " .. tostring(i) .. ": " .. said
    assert((said:find("find/5-1 tests each of its changes", 1, true) ~= nil) == case.asks, where)
    assert((at(w.api, "POST actions/runs/3/cancel") ~= nil) == case.asks and #w.pushes == (if case.asks then 1 else 0 end), where)
  end
end

--- A run that was cancelled for its search is read by it: the change at fault is put off, and where none is, or main
--- fails too, the jobs run again, since the cancelled ones said nothing.
local function test_a_run_cancelled_for_its_search()
  for name, says in pairs({ ["2 #2"] = "put off, since the tests fail from it on: #2", [""] = "its failed jobs run again", ["0 main"] = "its failed jobs run again" }) do
    local fails: mut {string:boolean} = {}
    local from = false
    for _, point in ipairs({ "0 main", "1 #1", "2 #2", "3 #3" }) do
      from = from or point == name
      fails[point] = from
    end
    local w = search(fails, 1)
    train(w, { 1, 2, 3 }, "completed", "cancelled", 1)
    w.get["actions/runs/3/jobs?filter=latest&per_page=100"] =
      '{"jobs":[{"id":8,"name":"linux-x86_64","conclusion":"failure"},{"id":9,"name":"alpine-x86_64","conclusion":"cancelled"}]}'
    local said = step(w)
    assert(said:find(says, 1, true) ~= nil, name .. ": " .. said)
  end
end

--- Where the search of a cancelled run never started, the jobs run again.
local function test_a_cancelled_run_with_no_search_runs_again()
  local w = search({}, 1)
  train(w, { 1, 2, 3 }, "completed", "cancelled", 1)
  w.get[SEARCH_RUN] = '{"workflow_runs":[]}'
  w.git["log -1 --format=%cd --date=format-local:%Y-%m-%dT%H:%M:%SZ " .. ASKS] = "1969-12-31T23:40:00Z\n"
  local said = step(w)
  assert(said:find("its failed jobs run again", 1, true) ~= nil, said)
end

--- A search whose train is over ends with it, though two trains go: its run is cancelled and its branch deleted.
local function test_a_search_nobody_waits_for_ends()
  local w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1 }, "in_progress", "", 1)
  second(w, { 1 }, { 2 }, true, "in_progress", "")
  w.get["git/matching-refs/heads/find/"] = '[{"ref":"refs/heads/find/4-1","object":{"sha":"' .. ASKS .. '"}}]'
  w.get["actions/workflows/find.yml/runs?event=push&branch=find/4-1&head_sha=" .. ASKS .. "&per_page=1"] =
    '{"workflow_runs":[{"id":6,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
  step(w)
  assert(#w.api == 1 and at(w.api, "POST actions/runs/6/cancel") == 1, table.concat(w.api, "|"))
  assert(at(w.ran, deletes("find/4-1", ASKS)) ~= nil and #w.pushes == 1, table.concat(w.ran, "\n"))
end

--- Suspects hold up no other: the others go on one train, and half the
--- suspects of one failed train on another, on top of it.
local function test_others_board_beside_suspects()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3, 4, 5 })
  stands(w, 1, "suspect", "2 run-4-1")
  stands(w, 2, "suspect", "2 run-4-1")
  stands(w, 5, "suspect", "1 run-3-1")
  local said = step(w)
  assert(said == "waits for the suspects of run-4-1: #5\ntrain/run-77-1 holds 2: #3, #4\n" ..
      "train/run-77-1-2 holds 1: #1, on train/run-77-1", said)
  assert(assert(w.ran[assert(at(w.ran, "commit "))]):find("\nChecked-share: 4/4\nLanded-from: #3", 1, true) ~= nil)
  -- The suspects run the share that failed.
  local last = 0
  for i, line in ipairs(w.ran) do
    if line:find("^commit ") ~= nil then last = i end
  end
  assert(w.ran[last]!:find("\nChecked-share: 2/4\nLanded-from: #1 at aa1\n", 1, true) ~= nil, w.ran[last])
  assert(at(w.ran, "checkout --quiet --detach --force headsha") ~= nil)
  assert(#w.pushes == 2 and w.ran[#w.ran] == PUSH .. "--force-with-lease=refs/heads/train/run-77-1-2: " .. TO .. "HEAD:refs/heads/train/run-77-1-2", w.ran[#w.ran])
  assert(#w.api == 0, "a suspect that boards lost its mark: " .. table.concat(w.api, "|"))
end

--- With only suspects, both halves go, each on main.
local function test_both_halves_go_at_once()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3, 4 })
  for number = 1, 4 do
    stands(w, number, "suspect", "2 run-4-1")
  end
  local said = step(w)
  assert(said == "train/run-77-1 holds 2: #1, #2\ntrain/run-77-1-2 holds 2: #3, #4", said)
  assert(at(w.ran, "checkout --quiet --detach --force headsha") == nil and #w.pushes == 2)
end

--- While both trains go nothing is built, and no pull request is read.
local function test_two_trains_are_left_alone()
  local w = world()
  open(w, { 1, 2, 3 })
  -- The one on top failed, which says nothing until the other landed.
  second(w, { 1 }, { 2 }, true, "completed", "failure")
  w.get["commits/aa3/check-runs?check_name=gate&filter=latest&per_page=100"] = nil
  local said = step(w)
  assert(said == "train/run-5-1 is in its run 3: in_progress\ntrain/run-5-1-2 stands on train/run-5-1, which goes on", said)
  assert(#w.api == 0 and #w.pushes == 0)
end

--- Where the lower train did not land, the one on top is dropped, before
--- the other's branch goes. Its suspects stay so.
local function test_a_train_on_one_that_failed_is_dropped()
  local w = world()
  open(w, { 1, 2, 3 })
  stands(w, 3, "suspect", "2 run-4-1")
  second(w, { 1, 2 }, { 3 }, true, "in_progress", "")
  train(w, { 1, 2 }, "completed", "failure", 2)
  second(w, { 1, 2 }, { 3 }, true, "in_progress", "")
  w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    '{"workflow_runs":[{"id":3,"status":"completed","conclusion":"failure","run_attempt":2}]}'
  local said = step(w)
  assert(said:find("suspects (2)\ntrain/run-5-1-2 is built again: train/run-5-1 did not land", 1, true) ~= nil, said)
  local upper, lower = assert(at(w.ran, deletes("train/run-5-1-2", NEXT_SHA))), assert(at(w.ran, deletes("train/run-5-1", TRAIN_SHA)))
  assert(upper < lower and at(w.api, "POST actions/runs/4/cancel") ~= nil, table.concat(w.api, "|"))
  for _, line in ipairs(w.api) do
    assert(line:find("issues/comments/8", 1, true) == nil or line:find("<!-- suspect aa3 2 run-4-1 -->", 1, true) ~= nil, line)
  end
end

--- Once the lower train landed, the one on top is judged as any other, and
--- the next is built beside it.
local function test_a_train_on_one_that_landed_goes_on()
  for _, ends in ipairs({ { "in_progress", "" }, { "completed", "success" } }) do
    local w = world()
    open(w, { 1, 2, 3 })
    stands(w, 2, "suspect", "2 run-4-1")
    second(w, { 1 }, { 2 }, true, assert(ends[1]), assert(ends[2]))
    w.git[ON .. TRAIN_SHA .. " " .. MAIN] = ""
    w.git["rev-list --reverse " .. MAIN .. ".." .. NEXT_SHA] = "d2\n"
    w.get["commits/" .. NEXT_SHA .. "/check-runs?check_name=ci&filter=latest&per_page=100"] = CHECK:format("success", "github-actions")
    w.git[landed_line(1)] = ""
    local said = Train.step(moving(w, NEXT_SHA))
    assert(#w.unknown == 0, table.concat(w.unknown, "\n"))
    if ends[2] == "success" then
      assert(said:find("train/run-5-1 landed: beef\ntrain/run-5-1-2 landed: f00d\n", 1, true) == 1, said)
    else
      assert(said:find("train/run-5-1 landed: beef\ntrain/run-5-1-2 is in its run 4: in_progress\n", 1, true) == 1, said)
      -- 2 is aboard it already.
      assert(said:find("train/run-77-1 holds 2: #1, #3", 1, true) ~= nil and said:find("#2", 1, true) == nil, said)
    end
  end
end

--- Makes the going [`train`] hold suspects of the failed train `run-4-1`.
local function going(w: World, numbers: {integer}, suspects: boolean)
  train(w, numbers, "in_progress", "", 1)
  for _, number in ipairs(numbers) do
    if suspects then stands(w, number, "suspect", "2 run-4-1") end
  end
end

--- A step fills the free place beside one train that goes, though none
--- ended: with suspects on top of a train of others, or with either beside
--- one of suspects. None that is aboard boards twice.
local function test_a_free_place_is_filled()
  local w = world()
  open(w, { 1, 2, 3, 4 })
  going(w, { 1 }, false)
  stands(w, 2, "suspect", "2 run-4-1")
  stands(w, 3, "suspect", "2 run-4-1")
  w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
  local said = step(w)
  assert(said == "train/run-5-1 is in its run 3: in_progress\n" ..
      "train/run-77-1 holds 1: #2, on train/run-5-1", said)
  assert(at(w.ran, "checkout --quiet --detach --force " .. TRAIN_SHA) ~= nil and #w.pushes == 1)
  -- With no suspects others go on top, with the share after the first's; none on one that failed once.
  for _, attempt in ipairs({ 1, 2 }) do
    w = world()
    open(w, { 1, 2, 3 })
    train(w, { 1 }, "in_progress", "", attempt)
    w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
    said = step(w)
    assert((said:find("\ntrain/run-77-1 holds 2: #2, #3, on train/run-5-1", 1, true) ~= nil) == (attempt == 1) and #w.pushes == 1, said)
  end
  -- Nor beside one made by hand that stands on the same train.
  for _, on in ipairs({ true, false }) do
    w = world()
    open(w, { 1, 2, 3 })
    by_hand(w, "train/hand-2-900", { 1 }, "in_progress", "")
    train(w, { 1 }, "in_progress", "", 1)
    w.git["checkout --quiet --detach --force " .. TRAIN_SHA] = ""
    w.git["log -1 --format=%B d2"] = "Fix (#2)\n\nLanded-from: #2 at aa2\n"
    w.git["rev-list --reverse " .. MAIN .. "..f00d"] = "c1\nd2\n"
    w.git["merge-base --is-ancestor f00d " .. MAIN] = "!"
    w.git["merge-base --is-ancestor " .. MAIN .. " f00d"] = ""
    w.git["merge-base --is-ancestor " .. TRAIN_SHA .. " f00d"] = if on then "" else "!" end
    w.get["git/matching-refs/heads/train/hand-"] = '[{"ref":"refs/heads/train/hand-2-900","object":{"sha":"f00d"}}]'
    w.get["actions/workflows/ci.yml/runs?event=push&branch=train/hand-2-900&head_sha=f00d&per_page=1"] =
      '{"workflow_runs":[{"id":4,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
    said = step(w)
    assert((said:find("\ntrain/hand-2-900 goes first: no train on train/run-5-1", 1, true) ~= nil) == on and
        #w.pushes == (if on then 0 else 1 end), said)
  end
  -- What the first has no room for goes on top of it at once.
  w = world()
  open(w, { 1, 2, 3, 4 })
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  w.git["checkout --quiet --detach --force headsha"] = ""
  said = step(w)
  assert(said:find("train/run-77-1 holds 3: #1, #2, #3\ntrain/run-77-1-2 holds 1: #4, on train/run-77-1", 1, true) ~= nil and #w.pushes == 2, said)
  local shares: mut {string} = {}
  for _, line in ipairs(w.ran) do
    local share = line:match("Checked%-share: (%d)")
    if share ~= nil and line:find("^commit") ~= nil then shares[#shares + 1] = share end
  end
  assert(table.concat(shares, " ") == "4 4 4 1", table.concat(shares, " "))
  -- Not on top of one that failed once, which may well not land.
  w = world()
  open(w, { 1, 2, 3 })
  train(w, { 1 }, "in_progress", "", 2)
  stands(w, 2, "suspect", "2 run-4-1")
  stands(w, 3, "suspect", "2 run-4-1")
  said = step(w)
  assert(said:find("\ntrain/run-77-1 holds 1: #2", 1, true) ~= nil and said:find(", on ", 1, true) == nil, said)
  w = world()
  open(w, { 1, 2, 3, 4 })
  going(w, { 1 }, true)
  stands(w, 2, "suspect", "2 run-4-1")
  said = step(w)
  assert(said:find("\ntrain/run-77-1 holds 2: #3, #4", 1, true) ~= nil and #w.pushes == 1, said)
  -- With none but suspects, the other half goes whole.
  w = world()
  open(w, { 1, 2, 3 })
  going(w, { 1 }, true)
  stands(w, 2, "suspect", "2 run-4-1")
  stands(w, 3, "suspect", "2 run-4-1")
  said = step(w)
  assert(said:find("\ntrain/run-77-1 holds 2: #2, #3", 1, true) ~= nil and #w.pushes == 1, said)
end

--- One that failed keeps no other waiting, whatever the step still waits for: the others board on main. A second train
--- that goes, or that failed too, does.
local function test_others_board_beside_one_that_failed()
  for i, ends in ipairs({ { "in_progress", "", "2" }, { "completed", "failure", "1" }, { "completed", "failure", "2" } }) do
    local w = world()
    open(w, { 1, 2, 3 })
    train(w, { 1 }, assert(ends[1]), assert(ends[2]), assert(math.tointeger(tonumber(ends[3]))))
    failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
    if i == 3 then main_alone(w, "2/4", "in_progress", "", 1) end
    local said = step(w)
    assert(said:find("train/run-5-1 ", 1, true) == 1 and said:find("\ntrain/run-77-1 holds 2: #2, #3", 1, true) ~= nil and
        said:find(", on ", 1, true) == nil, tostring(i) .. ": " .. said)
    assert(at(w.ran, deletes("train/run-5-1", TRAIN_SHA)) == nil and #w.pushes == 1, table.concat(w.ran, "\n"))
  end
  -- While its change at fault is looked for: after its run, as that is cancelled, and where it does not build. Main moved or not.
  for _, status in ipairs({ "completed", "in_progress", "unbuilt" }) do
    for _, moved in ipairs({ false, true }) do
      local w = search({}, if status == "completed" then 2 else 1 end)
      open(w, { 1, 2, 3, 4 })
      if status == "in_progress" then
        train(w, { 1, 2, 3 }, status, "", 1)
        failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
      elseif status == "unbuilt" then
        failed_job(w, 3, 8, "linux-x86_64", { "cosmic: cosmic/a.tl: the compiler refused it" }, "boot: the tree does not build")
      end
      if moved then w.git["merge-base --is-ancestor " .. MAIN .. " beef"] = "!" end
      w.get[SEARCH_RUN] = '{"workflow_runs":[{"id":6,"status":"in_progress","conclusion":null,"run_attempt":1}]}'
      local said = step(w)
      assert(said:find("train/run-5-1 failed: its changes are tested in the run 6", 1, true) == 1 and
          said:find("\ntrain/run-77-1 holds 1: #4", 1, true) ~= nil and #w.pushes == 1, status .. ": " .. said)
    end
  end
  -- One of suspects that failed still counts: no more than two go.
  do
    local w = world()
    open(w, { 1, 2, 3, 4 })
    second(w, { 1 }, { 2 }, false, "in_progress", "")
    stands(w, 2, "suspect", "2 run-4-1")
    stands(w, 4, "suspect", "2 run-4-1")
    assert(step(w):find("train/run-77-1", 1, true) == nil and #w.pushes == 0)
  end
  for _, attempt in ipairs({ 1, 2 }) do
    local w = world()
    open(w, { 1, 2, 3, 4 })
    second(w, { 1 }, { 2 }, false, "in_progress", "")
    for branch, times in pairs({ ["run-5-1&head_sha=" .. TRAIN_SHA] = 2, ["run-5-1-2&head_sha=" .. NEXT_SHA] = attempt }) do
      local runs = "actions/workflows/ci.yml/runs?event=push&branch=train/" .. branch .. "&per_page=1"
      w.get[runs] = assert(w.get[runs]):gsub('"run_attempt":%d', '"run_attempt":' .. tostring(times))
    end
    if attempt == 1 then w.git["checkout --quiet --detach --force " .. NEXT_SHA] = "" end
    stands(w, 4, "suspect", "2 run-4-1")
    local said = step(w)
    assert((said:find("\nwaits for the train that goes: #3\n", 1, true) ~= nil) == (attempt == 2) and said:find("\ntrain/run-77-1 holds 1: #4", 1, true) ~= nil, said)
    assert((said:find("#4, on train/run-5-1-2", 1, true) ~= nil) == (attempt == 1) and #w.pushes == 1, said)
  end
end

--- What stands on a train that failed, but is kept to find what is at fault, is ended, so that its pull requests and the
--- others board on main; not while that train may still pass. None goes on top of one that failed a test already.
local function test_what_stands_on_a_failed_train_ends_with_it()
  for _, case in ipairs({ "runs again", "main moved", "for good" }) do
    local w = world()
    open(w, { 1, 2, 3 })
    second(w, { 1 }, { 2 }, true, "in_progress", "")
    train(w, { 1 }, if case == "for good" then "completed" else "in_progress" end, if case == "for good" then "failure" else "" end, 2)
    w.get["git/matching-refs/heads/train/run-"] = '[{"ref":"refs/heads/train/run-5-1","object":{"sha":"' .. TRAIN_SHA ..
      '"}},{"ref":"refs/heads/train/run-5-1-2","object":{"sha":"' .. NEXT_SHA .. '"}}]'
    if case == "for good" then
      failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test test_c: no" })
      main_alone(w, "2/4", "in_progress", "", 1)
    elseif case == "main moved" then
      w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    end
    local said = step(w)
    local ends = case ~= "runs again"
    assert((said:find("\ntrain/run-5-1-2 is built again: train/run-5-1 will not land\n", 1, true) ~= nil) == ends, case .. ": " .. said)
    assert((said:find("\ntrain/run-77-1 holds 2: #2, #3", 1, true) ~= nil) == ends and
        (at(w.ran, deletes("train/run-5-1-2", NEXT_SHA)) ~= nil) == ends and at(w.ran, deletes("train/run-5-1", TRAIN_SHA)) == nil, case .. ": " .. said)
  end
  for _, numbers in ipairs({ { 1 }, { 1, 2 } }) do
    local w = world()
    open(w, { 1, 2, 3 })
    train(w, numbers, "in_progress", "", 1)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test test_c: no" })
    local said = step(w)
    assert(said:find("waits for the train that goes: #3", 1, true) ~= nil and #w.pushes == 0, said)
  end
end

--- One that failed goes on where main moved, as another landed beside it: what it fails still names who is at fault.
local function test_one_that_failed_outlives_main()
  for _, status in ipairs({ "in_progress", "completed" }) do
    local w = world()
    open(w, { 1, 2 })
    train(w, { 1, 2 }, status, if status == "completed" then "failure" else "" end, 2)
    failed_job(w, 3, 8, "linux-x86_64-checked-2of4", { "test: FAIL  a.b_test: no such module" })
    w.git["merge-base --is-ancestor " .. MAIN .. " " .. TRAIN_SHA] = "!"
    main_alone(w, "2/4", "completed", "success", 1)
    local said = step(w)
    assert(said:find("main moved", 1, true) == nil, said)
    assert(said:find(if status == "completed" then "suspects (2)" else "train/run-5-1 is in its run 3: in_progress" end, 1, true) ~= nil, said)
  end
end

--- One that fails alone, on a main that moved since, is judged by the main
--- it stands on, whose run stays while the train waits for it.
local function test_a_suspect_main_moved_past_is_judged_by_its_own_main()
  local function past(): World
    local w = world()
    open(w, { 1 })
    stands(w, 1, "suspect", "2 run-4-1")
    train(w, { 1 }, "completed", "failure", 2)
    failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test  test_c: no" })
    w.git[ON .. MAIN .. " " .. TRAIN_SHA] = "!"
    w.git["merge-base " .. MAIN .. " " .. TRAIN_SHA] = "older\n"
    w.git["checkout --quiet --detach --force older"] = ""
    return w
  end
  local w = past()
  local said = step(w)
  assert(said:find("train/main-77-1 runs main alone first", 1, true) ~= nil and at(w.ran, "checkout --quiet --detach --force older") ~= nil, said)
  w = past()
  main_alone(w, "2/4", "in_progress", "", 1)
  w.git["rev-parse " .. ALONE .. "^"] = "older\n"
  said = step(w)
  assert(said:find("main alone is in its run 4", 1, true) ~= nil and #w.pushes == 0 and #w.api == 0, said)
  -- Main as it was failed the same: the head is not told to wait for a main that moved already.
  main_alone(w, "2/4", "completed", "failure", 2)
  w.git["rev-parse " .. ALONE .. "^"] = "older\n"
  failed_job(w, 4, 9, "linux-x86_64", { "test: FAIL  a.b_test  test_c: no" })
  step(w)
  assert(assert(w.api[1]):find("Main moved since, so this head boards the next train.", 1, true) ~= nil and
      w.api[1]!:find("PATCH", 1, true) == 1, w.api[1])
  -- One held by a step that stopped before the branch went is judged again, not built again.
  w = past()
  main_alone(w, "2/4", "in_progress", "", 1)
  w.git["rev-parse " .. ALONE .. "^"] = "older\n"
  stands(w, 1, "held", ALONE)
  assert(step(w):find("main alone is in its run 4", 1, true) ~= nil and #w.api == 0, table.concat(w.api, "|"))
  -- What was said of one that is off stays, where the step stopped before the branch went.
  w = past()
  main_alone(w, "2/4", "completed", "success", 1)
  w.git["rev-parse " .. ALONE .. "^"] = "older\n"
  stands(w, 1, "off")
  said = step(w)
  assert(said:find("put off, since it fails alone: #1", 1, true) ~= nil and #w.api == 0, table.concat(w.api, "|"))
end

--- One that a broken main held is held no more once it boards, so its train
--- is dropped as any other where main moves past it.
local function test_one_that_boards_is_held_no_more()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1 })
  stands(w, 1, "held", "0ld")
  step(w)
  assert(#w.api == 1 and at(w.api, "DELETE issues/comments/8") == 1, w.api[1])
end

--- Two trains that need main alone in one step make two branches of it.
local function test_two_runs_of_main_alone_take_two_names()
  local w = world()
  open(w, { 1, 2 })
  second(w, { 1 }, { 2 }, false, "completed", "failure")
  train(w, { 1 }, "completed", "failure", 2)
  second(w, { 1 }, { 2 }, false, "completed", "failure")
  w.git["log -1 --format=%B " .. NEXT_SHA] = "Fix\n\nChecked-share: 3/4\nLanded-from: #2 at aa2\n"
  w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    '{"workflow_runs":[{"id":3,"status":"completed","conclusion":"failure","run_attempt":2}]}'
  failed_job(w, 3, 8, "linux-x86_64", { "test: FAIL  a.b_test  test_c: no" })
  failed_job(w, 4, 9, "linux-x86_64", { "test: FAIL  a.b_test  test_c: no" })
  local said = step(w)
  assert(said:find("train/main-77-1 runs main alone first\n", 1, true) ~= nil and
      said:find("train/main-77-1-2 runs main alone first", 1, true) ~= nil and #w.pushes == 2, said)
end

--- A step that stopped as it took a train apart is taken up: who was told
--- to ride whole still does, and the old suspects are still cleared.
local function test_a_train_taken_apart_in_part_is_taken_up()
  local w = world()
  open(w, { 1, 2, 3, 4 })
  train(w, { 1, 2, 3 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  stands(w, 2, "suspect", "2whole run-5-1")
  stands(w, 3, "suspect", "2 run-4-1")
  stands(w, 4, "suspect", "2 run-4-1")
  step(w)
  assert(at(w.api, "DELETE issues/comments/8") == 1, w.api[1])
  for i, number in ipairs({ 2, 3 }) do
    assert(assert(w.api[i + 1]):find("<!-- suspect aa" .. tostring(number) .. " 2whole run-5-1 -->", 1, true) ~= nil, w.api[i + 1])
  end
end

--- A train of suspects that main moved past goes on: what it fails is
--- taken apart, and what passed is a suspect no more.
local function test_suspects_main_moved_past_go_on()
  local function after(status: string, conclusion: string): World, string
    local w = world()
    open(w, { 1, 2 })
    stands(w, 1, "suspect", "2 run-4-1")
    stands(w, 2, "suspect", "2 run-4-1")
    train(w, { 1, 2 }, status, conclusion, 2)
    w.git[ON .. MAIN .. " " .. TRAIN_SHA] = "!"
    w.git["merge-base " .. MAIN .. " " .. TRAIN_SHA] = "older\n"
    return w, step(w)
  end
  local w, said = after("in_progress", "")
  assert(said == "train/run-5-1 is in its run 3: in_progress" and #w.api == 0 and #w.pushes == 0, said)
  w, said = after("completed", "failure")
  assert(said:find("train/run-5-1 failed: its pull requests are suspects (2)", 1, true) == 1, said)
  assert(assert(w.api[1]):find("<!-- suspect aa1 2 run-5-1 -->", 1, true) ~= nil, w.api[1])
  w, said = after("completed", "success")
  assert(said:find("passed, and is built again: main moved", 1, true) ~= nil and at(w.ran, TO_MAIN) == nil, said)
  assert(at(w.api, "DELETE issues/comments/8") == 1, w.api[1])
end

--- A half that fails clears the suspects it was split from, but for those
--- on the other train, and no suspect of another failure.
local function test_a_half_that_fails_clears_only_its_own()
  local w = world()
  open(w, { 1, 2, 3, 4, 5 })
  for number = 1, 5 do
    stands(w, number, "suspect", if number == 5 then "1 run-3-1" else "2 run-4-1" end)
  end
  second(w, { 1, 2 }, { 3 }, false, "in_progress", "")
  w.get["actions/workflows/ci.yml/runs?event=push&branch=train/run-5-1&head_sha=" .. TRAIN_SHA .. "&per_page=1"] =
    '{"workflow_runs":[{"id":3,"status":"completed","conclusion":"failure","run_attempt":2}]}'
  local said = step(w)
  assert(said:find("train/run-5-1-2 is in its run 4: in_progress", 1, true) ~= nil and said:find("suspects (2)", 1, true) ~= nil, said)
  local cleared: mut {string} = {}
  for _, line in ipairs(w.api) do
    if line:find("DELETE issues/comments/8", 1, true) == 1 then cleared[#cleared + 1] = line end
  end
  assert(#cleared == 1 and #w.api >= 3,
    table.concat(w.api, "|"))
end

--- One pushed to since its train began is not blamed for it.
local function test_one_that_was_fixed_since_is_not_blamed()
  local w = world()
  open(w, { 1 })
  train(w, { 1 }, "completed", "failure", 2)
  w.git["log -1 --format=%B c1"] = "Fix (#1)\n\nLanded-from: #1 at 0de\n"
  -- What the trains said of the older head goes.
  w.get["issues/1/comments?per_page=100"] = "[" .. own(8, "<!-- suspect 0de 2 run-4-1 -->\\nx") .. "]"
  local said = step(w)
  assert(at(w.api, "DELETE issues/comments/8") == 1 and said:find("changed since: #1", 1, true) ~= nil, said)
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
  w.git["merge-tree --write-tree --no-messages --name-only " .. MAIN .. " aa1"] = "!abc\na.tl\nb.tl\n"
  w.git["merge --squash aa2"] = "!"
  local said = step(w)
  assert(said == "put off: #1\nleft for the next train: #2\ntrain/run-77-1 holds 1: #3", said)
  assert(assert(w.api[1]):find("a.tl\\n    b.tl", 1, true) ~= nil, w.api[1])
  assert(#w.api == 1 and at(w.ran, "reset --quiet --hard HEAD") ~= nil)
end

--- GitHub runs no checks on one that conflicts with main and says nothing, so the train tells its owner, once a head, whoever that
--- is. One that merges, or was pushed to since the list was read, is told nothing.
local function test_a_conflict_no_check_tells_of_is_put_off()
  local list <const> = "pulls?state=open&base=main&sort=created&direction=asc&per_page=100"
  local merge <const> = "merge-tree --write-tree --no-messages --name-only " .. MAIN .. " aa1"
  local cases: {string:function(World)} = {
    ["a conflict"] = function(_: World) end,
    ["a conflict of a stranger's"] = function(w: World)
      w.get[list] = (w.get[list] or ""):gsub('"ann"', '"bob"')
    end,
    ["a conflict in no file"] = function(w: World) w.git[merge] = "!abc\n" end,
    ["a merge"] = function(w: World) w.git[merge] = "abc\n" end,
    ["one put off"] = function(w: World) stands(w, 1, "off") end,
    ["one pushed to"] = function(w: World) w.git["rev-parse refs/train/1"] = "bb1\n" end,
  }
  for case, change in pairs(cases) do
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.get["commits/aa1/check-runs?check_name=gate&filter=latest&per_page=100"] = '{"check_runs":[]}'
    w.git[merge] = "!abc\na.tl\nb.tl\n"
    change(w)
    local said = step(w)
    local clean = case == "a merge" or case == "one pushed to"
    local why = if clean then "its checks have not passed" else "it conflicts with main" end
    assert(said:find("not ready, " .. why .. ": #1", 1, true) == 1, case .. ": " .. said)
    local calls = table.concat(w.api, "|")
    if case:find("^a conflict") ~= nil then
      local files = if case == "a conflict in no file" then "(git names no file" else "a.tl\\n    b.tl" end
      assert(#w.api == 1 and calls:find("POST issues/1/comments", 1, true) == 1 and calls:find("<!-- off aa1 -->", 1, true) ~= nil and
          calls:find("conflicts with main, in:\\n\\n    " .. files, 1, true) ~= nil, case .. ": " .. calls)
    else
      assert(#w.api == 0, case .. ": " .. calls)
    end
  end
end

--- A branch that bumped the harness's epoch before it held main's bump boards only with a token of neither.
local function test_a_bump_that_met_mains_keeps_neither_value()
  local function epoch_file(token: string): string
    return 'harness_epoch.epoch = "' .. token .. '" -- on a conflict\n'
  end
  -- Whether a branch that set the token `bumped`, on top of main's bump where `after`, and ends on `kept`, boards.
  -- Main holds "main".
  local function boards(bumped: string, kept: string, after?: boolean): boolean
    local w = world()
    w.get["git/matching-refs/heads/train/run-"] = "[]"
    open(w, { 1 })
    w.git[bumps_of("aa1")] = "\0c0de\n\n@@ -1 +1 @@\n-" .. epoch_file("before") .. "+" .. epoch_file(bumped)
    w.git["show " .. MAIN .. ":" .. EPOCH_FILE] = epoch_file("main")
    w.git["show 7eeaa1:" .. EPOCH_FILE] = epoch_file(kept)
    w.git['log --max-count=1 --format=%H -S"main" ' .. MAIN .. " -- " .. EPOCH_FILE] = "ab1e\n"
    w.git["merge-base --is-ancestor ab1e c0de"] = if after == true then "" else "!" end
    local said = step(w)
    if said:find("holds 1: #1", 1, true) ~= nil then return true end
    assert(said:find("put off: #1", 1, true) == 1, said)
    assert(assert(w.api[1]):find("harness_epoch_test.tl", 1, true) ~= nil, w.api[1])
    return false
  end
  assert(not boards("own", "own"), "it kept its own")
  assert(not boards("own", "main"), "it kept main's")
  assert(boards("own", "fresh"), "it drew a fresh one")
  -- On top of main's bump: one kept, and one taken back.
  assert(boards("own", "own", true) and boards("own", "main", true))
  -- A bump that landed with another change, whose commits this branch holds, is not this one's while main ends on it.
  assert(boards("main", "main"))
end

--- One that main holds already is put off; one that git fails for waits,
--- with a warning, and keeps no other off.
local function test_one_that_cannot_board_keeps_no_other_off()
  local w = world()
  w.get["git/matching-refs/heads/train/run-"] = "[]"
  open(w, { 1, 2, 3 })
  w.git["merge-tree --write-tree --no-messages --name-only " .. MAIN .. " aa1"] = "3a17ee\n"
  w.git["merge-base " .. MAIN .. " aa2"] = "!"
  local said = step(w)
  assert(said:find("put off: #1\n::warning::train: #2 did not board: ", 1, true) == 1, said)
  assert(said:find("train/run-77-1 holds 1: #3", 1, true) ~= nil and #w.api == 1, said)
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
  assert(message:find("Why (Skip CI) (ci skip) [x].\n\nskip-checks = true\n\nChecked-share: 4/4\nLanded-from: #1 at aa1\n", 1, true) ~= nil, message)
end

--- A branch pushed by hand is left to its owner.
local function test_a_train_pushed_by_hand_is_left_alone()
  local w = world()
  open(w, {})
  w.get["git/matching-refs/heads/train/run-"] = '[{"ref":"refs/heads/train/run-mine","object":{"sha":"beef"}}]'
  assert(step(w):find("no train", 1, true) ~= nil and #w.pushes == 0)
end
