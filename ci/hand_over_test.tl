local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local GithubApiFake = require("ci.github_api_fake")
local HandOver = require("ci.hand_over")
local Test = require("cosmic.test")

--- Raises with both where `got` is not `want`.
local function same(got: string, want: string)
  assert(got == want, "got:\n" .. got .. "\nwanted:\n" .. want)
end

--- [`same`] of two lists, a line for each item.
local function same_list(got: {string}, want: {string})
  same(table.concat(got, "\n"), table.concat(want, "\n"))
end

local NO_PULL <const> = "GET pulls?state=open&base=main&head=o:topic"

--- A context whose commands print what `answers` holds for their line, and pass but for those of `failing`; the
--- lines run are added to `ran`.
local function context(logs: string, ran: mut {string}, answers: {string:string}, failing: {string:string},
                       client?: GithubApi.Client): HandOver.Context
  local known: {string:string} = { ["git branch --show-current"] = "topic\n", ["git rev-parse HEAD"] = "abc\n" }
  return { repository = "o/r", logs = logs,
    client = function(): GithubApi.Client
      return (assert(client, "no pull request is asked for"))
    end,
    run = function(argv: {string}): HandOver.Ran
      local line = table.concat(argv, " ")
      ran[#ran + 1] = line
      local wrong = failing[line]
      if wrong ~= nil then return { ok = false, output = wrong } end
      return { ok = true, output = answers[line] or known[line] or "" }
    end }
end

local DIFF <const> = "git diff --name-only --diff-filter=d FETCH_HEAD...HEAD"
local TYPES <const> = "bin/cosmic test --check-types a_test.tl"

local function test_a_branch_is_checked_and_not_pushed(tmp: string)
  local ran: mut {string} = {}
  local said = HandOver.hand_over(context(tmp, ran,
    { [DIFF] = "a.tl\na_test.tl\nci/fixtures/b_test.tl\ntestdata/c_test.tl\n" }, {}))
  same(said, "topic passed every check")
  same_list(ran, { "git branch --show-current", "git status --porcelain", "git fetch --quiet origin main",
    "git merge --quiet --no-edit FETCH_HEAD", "git rev-parse HEAD", DIFF, "bin/cosmic check .", TYPES, "bin/cosmic test --quiet" })
end

local function test_every_check_runs_and_each_failure_is_a_line(tmp: string)
  local ran: mut {string} = {}
  local passed, said = pcall(HandOver.hand_over, context(tmp, ran, { [DIFF] = "a_test.tl\n" }, {
    ["bin/cosmic check ."] = "noise\ncheck: FAIL  layout: a.tl\n",
    ["bin/cosmic test --quiet"] = "only\nthese\n",
  }), { title = "t", body = "b" })
  assert(not passed)
  same(tostring(said), "check failed; all it said: " .. tmp .. "/check.log\n  check: FAIL  layout: a.tl\n" ..
      "suite failed; all it said: " .. tmp .. "/suite.log\n  only\n  these")
  same((assert(Fs.read(tmp .. "/check.log"))), "noise\ncheck: FAIL  layout: a.tl\n")
  same(ran[#ran]!, "bin/cosmic test --quiet")
end

--- Nothing is checked or pushed from a checkout that holds what the push would leave out, or off the change's branch.
local function test_a_checkout_that_cannot_be_handed_over_is_refused(tmp: string)
  for line, answer in pairs({ ["git status --porcelain"] = " M a.tl\n", ["git branch --show-current"] = "main\n" }) do
    local ran: mut {string} = {}
    Test.raises(function()
      HandOver.hand_over(context(tmp, ran, { [line] = answer }, {}), { title = "t", body = "b" })
    end)
    same(ran[#ran]!, line)
  end
end

local function test_a_merge_that_conflicts_is_undone(tmp: string)
  local ran: mut {string} = {}
  local passed, said = pcall(HandOver.hand_over, context(tmp, ran, {},
    { ["git merge --quiet --no-edit FETCH_HEAD"] = "CONFLICT (content): a.tl\n" }))
  assert(not passed and tostring(said):find("CONFLICT (content): a.tl", 1, true) ~= nil)
  same(ran[#ran]!, "git merge --abort")
end

--- A pull request is opened ready, since a train takes no draft.
local function test_a_branch_that_passed_is_pushed_and_opened_ready(tmp: string)
  local ran: mut {string} = {}
  local fake = GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
    if method .. " " .. path == NO_PULL then return GithubApiFake.reply("[]") end
    return GithubApiFake.reply('{"number":7,"html_url":"https://x/7","draft":false}', 201)
  end, "repos/o/r/")
  same(HandOver.hand_over(context(tmp, ran, {}, {}, fake.client), { title = "a: b", body = "why" }), "https://x/7")
  same(ran[#ran]!, "git push --quiet --set-upstream origin abc:refs/heads/topic")
  same_list(fake.calls, { NO_PULL, "POST pulls" })
  for _, field in ipairs({ '"title":"a: b"', '"body":"why"', '"head":"topic"', '"base":"main"', '"draft":false' }) do
    assert(fake.bodies[2]!:find(field, 1, true) ~= nil, field .. " is not in " .. fake.bodies[2]!)
  end
end

--- What is pushed is what was tested: a file written or a commit made while the checks ran stops it.
local function test_a_checkout_that_moved_under_the_checks_is_not_pushed(tmp: string)
  for line, answer in pairs({ ["git status --porcelain"] = " M a.tl\n", ["git rev-parse HEAD"] = "def\n" }) do
    local ran: mut {string} = {}
    local before = context(tmp, ran, {}, {})
    local after = context(tmp, ran, { [line] = answer }, {})
    local moved = false
    local c: HandOver.Context = { repository = before.repository, logs = tmp, client = before.client,
      run = function(argv: {string}): HandOver.Ran
        local got = (if moved then after else before end).run(argv)
        if argv[2] == "test" then moved = true end
        return got
      end }
    Test.raises(function() HandOver.hand_over(c, { title = "t", body = "b" }) end, "changed while")
    assert(not table.concat(ran, "\n"):find("git push", 1, true))
  end
end

local function test_an_open_pull_request_gets_the_new_text(tmp: string)
  local fake = GithubApiFake.new(function(method: string, _path: string): GithubApi.Reply?
    if method == "GET" then
      return GithubApiFake.reply('[{"number":7,"html_url":"https://x/7","draft":true}]')
    end
    return GithubApiFake.reply('{"number":7,"html_url":"https://x/7","draft":true}')
  end, "repos/o/r/")
  local said = HandOver.hand_over(context(tmp, {}, {}, {}, fake.client), { title = "a: b", body = "why" })
  assert(said:find("^https://x/7 is a draft") ~= nil, said)
  same(fake.calls[2]!, "PATCH pulls/7")
end

local function test_a_title_needs_a_body(tmp: string)
  local got = assert(Flags.parse({ "--title", "a: b" }, 1, HandOver.spec()))
  local ran: mut {string} = {}
  assert(HandOver.command(got, context(tmp, ran, {}, {})) == 2)
  assert(#ran == 0)
end
