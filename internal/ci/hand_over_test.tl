local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local GithubApi = require("internal.ci.github_api")
local GithubApiFake = require("internal.ci.github_api_fake")
local HandOver = require("internal.ci.hand_over")
local Test = require("cosmic.test")

--- Raises with both where `got` is not `want`.
local function same(got: string, want: string)
  assert(got == want, "got:\n" .. got .. "\nwanted:\n" .. want)
end

--- [`same`] of two lists, a line for each item.
local function same_list(got: {string}, want: {string})
  same(table.concat(got, "\n"), table.concat(want, "\n"))
end

local MERGING <const> = "git rev-parse --quiet --verify MERGE_HEAD"
local NO_PULL <const> = "GET pulls?state=open&base=main&head=o:topic%232"

--- A context whose commands print what `answers` holds for their line, and pass but for those of `failing`; the
--- lines run are added to `ran`.
local function context(logs: string, ran: mut {string}, answers: {string:string}, failing: {string:string},
                       client?: GithubApi.Client): HandOver.Context
  local known: {string:string} = { ["git branch --show-current"] = "topic#2\n", ["git rev-parse HEAD"] = "abc\n" }
  return { repository = "o/r", logs = logs,
    client = function(): GithubApi.Client
      return client or GithubApiFake.of({}).client
    end,
    run = function(argv: {string}): HandOver.Ran
      local line = table.concat(argv, " ")
      ran[#ran + 1] = line
      local wrong = failing[line] or (if line == MERGING then "" else nil end)
      if wrong ~= nil then return { ok = false, output = "", errors = wrong } end
      return { ok = true, output = answers[line] or known[line] or "", errors = "" }
    end }
end

local DIFF <const> = "git -c core.quotePath=false diff --name-only --diff-filter=d FETCH_HEAD...HEAD"
local TYPES <const> = "bin/cosmic test --check-types a_test.tl"
local UNSANDBOXED <const> = "env COSMIC_TEST_SANDBOX=0 COSMIC_TEST_PLATFORM=other bin/cosmic test --all a_test.tl"
local REMOTE <const> = "git ls-remote origin refs/heads/topic#2"
local HOLDS_REMOTE <const> = "git merge-base --is-ancestor def HEAD"
local ALL_PULLS <const> = "GET pulls?state=all&per_page=100&head=o:topic%232"

local function test_a_branch_is_checked_and_not_pushed(tmp: string)
  local ran: mut {string} = {}
  local said = HandOver.hand_over(context(tmp, ran,
    { [DIFF] = "a.tl\na_test.tl\ninternal/ci/fixtures/b_test.tl\ninternal/ci/testdata/c_test.tl\ntestdata/d_test.tl\n" }, {}))
  same(said, "topic#2 passed every check")
  same_list(ran, { "git branch --show-current", "git status --porcelain", MERGING, "git fetch --quiet origin main",
    "git merge --quiet --no-edit FETCH_HEAD", "git rev-parse HEAD", DIFF, "bin/cosmic check .", TYPES, UNSANDBOXED,
    "git status --porcelain",
    "bin/cosmic test --quiet" })
end

--- The changed tests and the tree are still checked, and the message says what did not run.
local function test_the_suite_can_be_left_to_the_pull_request(tmp: string)
  local got = assert(Flags.parse({ "--no-suite" }, 1, HandOver.spec()))
  local ran: mut {string} = {}
  assert(HandOver.command(got, context(tmp, ran, { [DIFF] = "a_test.tl\n" }, {})) == 0)
  same_list({ ran[#ran - 3]!, ran[#ran - 2]!, ran[#ran - 1]!, ran[#ran]! }, { "bin/cosmic check .", TYPES, UNSANDBOXED, "git status --porcelain" })
  same(HandOver.hand_over(context(tmp, {}, {}, {}), nil, true), "topic#2 passed its checks; the whole suite did not run here")
end

local function test_every_check_runs_and_each_failure_is_a_line(tmp: string)
  local ran: mut {string} = {}
  local passed, said = pcall(HandOver.hand_over, context(tmp, ran, { [DIFF] = "a_test.tl\n" }, {
    ["bin/cosmic check ."] = "noise\ncheck: FAIL  layout: a.tl\n",
    ["bin/cosmic test --quiet"] = "only\nthese\n",
  }), { title = "t", body = "b", draft = false })
  assert(not passed)
  same(tostring(said), "check failed; full log: " .. tmp .. "/check.log\n  check: FAIL  layout: a.tl\n" ..
      "suite failed; full log: " .. tmp .. "/suite.log\n  only\n  these")
  same((assert(Fs.read(tmp .. "/check.log"))), "\nnoise\ncheck: FAIL  layout: a.tl\n")
  same(ran[#ran]!, "bin/cosmic test --quiet")
end

--- A changed test that writes into the checkout is named as such, which a sandbox would have refused.
local function test_a_changed_test_that_writes_into_the_checkout_fails(tmp: string)
  local ran: mut {string} = {}
  local clean = context(tmp, ran, { [DIFF] = "a_test.tl\n" }, {})
  local c: HandOver.Context = { repository = clean.repository, logs = tmp, client = clean.client,
    run = function(argv: {string}): HandOver.Ran
      local before = ran[#ran]
      local got = clean.run(argv)
      return if before == UNSANDBOXED then { ok = true, output = "?? left.txt\n", errors = "" } else got end
    end }
  Test.raises(function() HandOver.hand_over(c) end, "a test may not write into it:\n?? left.txt")
end

--- Nothing is checked or pushed from a checkout that holds what the push would leave out, or off the change's branch.
local function test_a_checkout_that_cannot_be_handed_over_is_refused(tmp: string)
  for line, answer in pairs({ ["git status --porcelain"] = " M a.tl\n", ["git branch --show-current"] = "main\n" }) do
    local ran: mut {string} = {}
    Test.raises(function()
      HandOver.hand_over(context(tmp, ran, { [line] = answer }, {}), { title = "t", body = "b", draft = false })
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
  same(HandOver.hand_over(context(tmp, ran, {}, {}, fake.client), { title = "a: b", body = "why", draft = false }), "https://x/7")
  same(ran[#ran]!, "git push --quiet --set-upstream origin abc:refs/heads/topic#2")
  same_list(fake.calls, { NO_PULL, "POST pulls" })
  for _, field in ipairs({ '"title":"a: b"', '"body":"why"', '"head":"topic#2"', '"base":"main"', '"draft":false' }) do
    assert(fake.bodies[2]!:find(field, 1, true) ~= nil, field .. " is not in " .. fake.bodies[2]!)
  end
end

--- A branch of GitHub that the checkout lacks is replaced where a closed pull request left it, and refused before any
--- check otherwise.
local function test_a_branch_that_cannot_move_forward_is_replaced_or_refused_before_the_checks(tmp: string)
  local closed = '{"number":5,"state":"closed","head":{"sha":"def"}}'
  for pulls, replaced in pairs({
      ["[" .. closed .. "]"] = true,
      ["[]"] = false,
      ['[{"number":5,"state":"closed","head":{"sha":"123"}}]'] = false,
      ['[{"number":6,"state":"open","head":{"sha":"def"}},' .. closed .. "]"] = false,
      ["[" .. closed .. ',{"number":4,"state":"open","head":{"sha":"def"}}]'] = false,
  }) do
    local ran: mut {string} = {}
    local fake = GithubApiFake.new(function(method: string, path: string): GithubApi.Reply?
      if method .. " " .. path == ALL_PULLS then return GithubApiFake.reply(pulls) end
      return GithubApiFake.reply(if method == "GET" then "[]" else '{"number":7,"html_url":"https://x/7","draft":false}' end)
    end, "repos/o/r/")
    local passed, said = pcall(HandOver.hand_over, context(tmp, ran, { [REMOTE] = "def\trefs/heads/topic#2\n" },
      { [HOLDS_REMOTE] = "" }, fake.client), { title = "t", body = "b", draft = false })
    assert(passed == replaced, pulls .. ": " .. tostring(said))
    same(ran[#ran]!, if replaced then
      "git push --quiet --set-upstream --force-with-lease=refs/heads/topic#2:def origin abc:refs/heads/topic#2"
      else HOLDS_REMOTE end)
  end
end

--- A branch of GitHub that the checkout holds is moved forward, with no question to the API.
local function test_a_branch_that_moves_forward_is_pushed_plainly(tmp: string)
  local ran: mut {string} = {}
  local fake = GithubApiFake.new(function(method: string, _path: string): GithubApi.Reply?
    return GithubApiFake.reply(if method == "GET" then "[]" else '{"number":7,"html_url":"https://x/7","draft":false}' end)
  end, "repos/o/r/")
  HandOver.hand_over(context(tmp, ran, { [REMOTE] = "def\trefs/heads/topic#2\n" }, {}, fake.client),
    { title = "t", body = "b", draft = false })
  same(ran[#ran]!, "git push --quiet --set-upstream origin abc:refs/heads/topic#2")
  same(fake.calls[1]!, NO_PULL)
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
    Test.raises(function() HandOver.hand_over(c, { title = "t", body = "b", draft = false }) end, "changed while")
    assert(not table.concat(ran, "\n"):find("git push", 1, true))
  end
end

local function test_a_pull_request_that_is_refused_says_the_branch_is_pushed(tmp: string)
  local fake = GithubApiFake.new(function(): GithubApi.Reply? return nil end, "repos/o/r/")
  Test.raises(function()
    HandOver.hand_over(context(tmp, {}, {}, {}, fake.client), { title = "t", body = "b", draft = false })
  end, "is pushed, but its pull request was not opened")
end

local function test_a_push_that_fails_opens_nothing(tmp: string)
  local fake = GithubApiFake.of({}, "repos/o/r/")
  Test.raises(function()
    HandOver.hand_over(context(tmp, {}, {}, {
      ["git push --quiet --set-upstream origin abc:refs/heads/topic#2"] = "rejected" }, fake.client),
      { title = "t", body = "b", draft = false })
  end, "rejected")
  assert(#fake.calls == 0)
end

--- Past the most that run by themselves, the rest are counted.
local function test_changed_tests_past_the_most_are_counted(tmp: string)
  local listed: mut {string} = {}
  for n = 1, 32 do
    listed[n] = "t" .. tostring(n) .. "_test.tl"
  end
  local said = HandOver.hand_over(context(tmp, {}, { [DIFF] = table.concat(listed, "\n") }, {}))
  assert(said:find("not run by themselves: 2", 1, true) ~= nil, said)
end

--- The command's status, and the draft and the text its line gives.
local function test_the_command_says_whether_the_branch_was_handed_over(tmp: string)
  assert(Fs.write(tmp .. "/body.md", "from the file"))
  local got = assert(Flags.parse({ "--title", "a: b", "--body", tmp .. "/body.md", "--draft" }, 1, HandOver.spec()))
  local fake = GithubApiFake.new(function(method: string, _path: string): GithubApi.Reply?
    return GithubApiFake.reply(if method == "GET" then "[]" else '{"number":7,"html_url":"https://x/7","draft":true}' end)
  end, "repos/o/r/")
  assert(HandOver.command(got, context(tmp, {}, {}, {}, fake.client)) == 0)
  assert(fake.bodies[2]!:find('"body":"from the file"', 1, true) ~= nil and fake.bodies[2]!:find('"draft":true', 1, true) ~= nil)
  assert(HandOver.command(got, context(tmp, {}, {}, { ["bin/cosmic check ."] = "x" }, fake.client)) == 1)
  assert(#fake.calls == 2)
end

local function test_an_open_pull_request_gets_the_new_text(tmp: string)
  local fake = GithubApiFake.new(function(method: string, _path: string): GithubApi.Reply?
    if method == "GET" then
      return GithubApiFake.reply('[{"number":7,"html_url":"https://x/7","draft":true}]')
    end
    return GithubApiFake.reply('{"number":7,"html_url":"https://x/7","draft":true}')
  end, "repos/o/r/")
  local said = HandOver.hand_over(context(tmp, {}, {}, {}, fake.client), { title = "a: b", body = "why", draft = false })
  assert(said:find("^https://x/7 is a draft") ~= nil, said)
  same(fake.calls[2]!, "PATCH pulls/7")
end

local function test_a_title_needs_a_body(tmp: string)
  local got = assert(Flags.parse({ "--title", "a: b" }, 1, HandOver.spec()))
  local ran: mut {string} = {}
  assert(HandOver.command(got, context(tmp, ran, {}, {})) == 2)
  assert(#ran == 0)
end
