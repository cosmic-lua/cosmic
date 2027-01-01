--- The files of GitHub's pull requests ([`cosmic.github.srv`]), against a fake of GitHub.

local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Github = require("cosmic.github")
local GithubFiles = require("cosmic.github.srv")
local GithubPullsFixture = require("internal.build.github_pulls_fixture")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")

Test.policy{ loopback = { "127.0.0.1" } }

local type Fake = GithubPullsFixture.Fake

--- Runs `work` with the folder of the files that ask `fake`, and with the folder of its pull requests.
local function served(tmp: string, fake: Fake, work: function(at: string, pulls: string))
  Poll.run(function()
    local files = assert(GithubFiles.open({ path = tmp .. "/github.db", request = fake:requests() }))
    do
      local _served <close> = assert(Directory.serve(tmp .. "/files", files.at))
      work(tmp .. "/files", tmp .. "/files/o/r/pull")
    end
    assert(files.close())
  end)
end

local function object_in(path: string): {string: Json.Value}
  return assert(Json.decode_object(assert(Fs.read(path))))
end

local function same(got: any, wanted: string)
  local text = assert(Json.encode_any(got))
  assert(text == wanted, text)
end

--- Checks the fields of `object` that `names` has, with a space between two.
local function has(object: {string: Json.Value}, names: string, wanted: string)
  local out: mut {string} = {}
  for name in names:gmatch("%S+") do
    local value = object[name]
    out[#out + 1] = if value == nil then "null" else assert(Json.encode(value)) end
  end
  local text = table.concat(out, " ")
  assert(text == wanted, text)
end

local function test_a_pull_request_is_a_folder(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("sh: a shorter prompt")
  pull.body, pull.draft = "# Why\r\n\r\nIt is long.", true
  fake:say(pull, "one", "first\r\nsecond")
  fake:say(pull, "two", "", "APPROVED")
  fake:say(pull, "two", "good", "APPROVED")
  pull.checks[#pull.checks + 1] = { id = 11, name = "test", result = "FAILURE" }
  pull.checks[#pull.checks + 1] = { id = 12, name = "slow" }
  pull.checks[#pull.checks + 1] = { name = "status", result = "SUCCESS" }
  served(tmp, fake, function(at: string, pulls: string)
    assert(assert(Fs.read(at .. "/README")):find("^The pull requests of GitHub") ~= nil)
    local index = object_in(pulls .. "/index")
    has(index, "id state draft title by head", '"7001" "open" true "sh: a shorter prompt" "me" "topic"')
    local status = object_in(pulls .. "/7001/status")
    has(status, "merged mergeable commit", 'false true "' .. pull.commit .. '"')
    local checks = assert(Json.object_of(status["checks"]))
    has(checks, "failed pending passed", "1 1 1")
    assert(status["seen"] is string)
    same(Fs.read(pulls .. "/7001/title"), [["sh: a shorter prompt\n"]])
    same(Fs.read(pulls .. "/7001/body.md"), [["# Why\n\nIt is long."]])
    local said = assert(Json.decode_lines(assert(Fs.read(pulls .. "/7001/said"))))
    assert(#said == 2)
    local first, last = assert(Json.object_of(said[1])), assert(Json.object_of(said[2]))
    has(first, "by text", [["one" "first\nsecond"]])
    has(last, "by text review", [["two" "good" "approved"]])
    assert(assert(Fs.read(pulls .. "/7001/changes.diff")):find(pull.commit, 1, true) ~= nil)
    local lines = assert(Json.decode_lines(assert(Fs.read(pulls .. "/7001/checks/index"))))
    local failed, slow, state = assert(Json.object_of(lines[1])), assert(Json.object_of(lines[2])), assert(Json.object_of(lines[3]))
    has(failed, "id result", '"11" "failure"')
    has(slow, "id result state", '"12" null "in_progress"')
    has(state, "id name result", 'null "status" "success"')
    same(Fs.list(pulls .. "/7001/checks"), '["11","12","index"]')
    same(Fs.read(pulls .. "/7001/checks/11/log"), [["line\r\n"]])
    local _, why = Fs.read(pulls .. "/7001/checks/12/log")
    assert(tostring(why):find("the job has not ended", 1, true) ~= nil, tostring(why))
  end)
end

local function test_the_listings_have_what_the_person_gave_the_app(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("open")
  fake:pull("closed").state = "MERGED"
  served(tmp, fake, function(at: string, pulls: string)
    same(assert(Fs.list(at)), '["README","o","p","status"]')
    same(assert(Fs.list(at .. "/o")), '["r","two"]')
    same(Fs.list(at .. "/o/r"), '["pull"]')
    same(Fs.list(pulls), '["7001","index"]')
    -- The closed one still has its files.
    local status = object_in(pulls .. "/7002/status")
    has(status, "state merged", '"closed" true')
    same(object_in(at .. "/status")["login"], '"me"')
    for _, name in ipairs({ "o/r/pull/0", "o/r/pull/x", "o/r.git", "-o" }) do
      assert(Fs.stat(at .. "/" .. name) == nil, name)
    end
    local _, why = Fs.read(pulls .. "/9/title")
    assert(tostring(why):find("Could not resolve to a PullRequest with the number of 9.", 1, true) ~= nil, tostring(why))
  end)
end

local function test_what_is_read_is_15_seconds_old_at_most(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    same(Fs.read(pulls .. "/7001/title"), [["one\n"]])
    local asked = #fake.asked
    pull.title, pull.changed = "two", GithubPullsFixture.now()
    same(Fs.read(pulls .. "/7001/title"), [["one\n"]])
    same(#fake.asked - asked, "0")
    assert(Clock.sleep(Clock.seconds(16)))
    pull.changed = GithubPullsFixture.now()
    same(Fs.read(pulls .. "/7001/title"), [["two\n"]])
    -- What a list shows is also true for the folder, before the 15 seconds have passed.
    pull.title = "three"
    assert(Clock.sleep(Clock.seconds(1)))
    pull.changed = GithubPullsFixture.now()
    same(object_in(pulls .. "/index")["title"], '"three"')
    same(Fs.read(pulls .. "/7001/title"), [["three\n"]])
    -- One server of GitHub can be behind another.
    assert(Clock.sleep(Clock.seconds(16)))
    pull.title, pull.changed = "two", pull.at
    same(Fs.read(pulls .. "/7001/title"), [["three\n"]])
  end)
end

local function test_many_readers_make_one_request(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    local readers: mut {Poll.Task} = {}
    for i, name in ipairs({ "title", "body.md", "said", "status" }) do
      readers[i] = Poll.spawn(function()
        local text, why = Fs.read(pulls .. "/7001/" .. name)
        assert(text ~= nil or i == 1, tostring(why))
      end)
    end
    -- The others get the answer when the one that asked first is gone.
    assert(Clock.sleep(Clock.ms(50)))
    readers[1]!:cancel()
    for i = 2, #readers do
      assert(readers[i]!:join())
    end
    same(#fake.asked, "1")
    local diff = assert(Fs.read(pulls .. "/7001/changes.diff"))
    assert(Clock.sleep(Clock.seconds(20)))
    same(Fs.read(pulls .. "/7001/changes.diff"), assert(Json.encode(diff)))
    same(fake.asked, '["query","GET /repos/o/r/pulls/7001","query"]')
  end)
end

local function test_the_copy_is_read_while_github_cannot_be_reached(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("one")
  local seen = ""
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/index"))
    assert(Fs.list(pulls .. "/../../.."))
    seen = assert(Json.string_of(object_in(pulls .. "/7001/status")["seen"]))
  end)
  -- Also by a service that starts later.
  served(tmp, fake, function(_: string, pulls: string)
    assert(Clock.sleep(Clock.seconds(60)))
    for _, status in ipairs({ 0, 502 }) do
      fake.fails = status
      same(object_in(pulls .. "/7001/status")["seen"], assert(Json.encode(seen)))
      same(object_in(pulls .. "/index")["id"], '"7001"')
      assert(Fs.read(pulls .. "/8/title") == nil)
    end
    same(assert(Fs.list(pulls .. "/../../..")), '["README","o","p","status"]')
    -- An answer that refuses or that cannot be read is an answer.
    fake.fails = 200
    for _, name in ipairs({ "7001/title", "index" }) do
      local _, unread = Fs.read(pulls .. "/" .. name)
      assert(tostring(unread):find("Bad luck", 1, true) == nil and tostring(unread):find("no data", 1, true) ~= nil, tostring(unread))
    end
    fake.fails = 403
    local _, why = Fs.read(pulls .. "/7001/title")
    assert(tostring(why):find("Bad luck", 1, true) ~= nil, tostring(why))
    fake.fails = 401
    for _, name in ipairs({ "7001/title", "index", "../../../status" }) do
      local _, unsigned = Fs.read(pulls .. "/" .. name)
      assert(tostring(unsigned):find("write github.com to /mnt/factotum/signin", 1, true) ~= nil, tostring(unsigned))
    end
  end)
end

local function test_a_server_of_github_behind_the_list_is_read(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Clock.sleep(Clock.seconds(2)))
    pull.changed = GithubPullsFixture.now()
    assert(Fs.read(pulls .. "/index"))
    pull.changed = pull.at
    same(Fs.read(pulls .. "/7001/title"), [["one\n"]])
  end)
end

local function test_long_lists_come_in_pages(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  fake.page = 2
  for i = 1, 5 do
    local _ = fake:pull(("pull %d"):format(i))
  end
  local pull = assert(fake:find(7001))
  for i = 1, 5 do
    fake:say(pull, "one", ("text %d"):format(i))
  end
  for i = 1, 3 do
    pull.checks[#pull.checks + 1] = { id = i, name = ("check %d"):format(i), result = "SUCCESS" }
  end
  served(tmp, fake, function(_: string, pulls: string)
    same(#assert(Json.decode_lines(assert(Fs.read(pulls .. "/index")))), "5")
    same(#assert(Json.decode_lines(assert(Fs.read(pulls .. "/7001/said")))), "5")
    same(#assert(Json.decode_lines(assert(Fs.read(pulls .. "/7001/checks/index")))), "3")
  end)
end

local function test_all_but_the_checks_is_read_without_permission_for_them(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  fake.no_checks = true
  fake:pull("one").checks[1] = { id = 11, name = "test", result = "SUCCESS" }
  served(tmp, fake, function(_: string, pulls: string)
    same(Fs.read(pulls .. "/7001/title"), [["one\n"]])
    assert(object_in(pulls .. "/index")["checks"] == nil)
    local _, why = Fs.read(pulls .. "/7001/checks/index")
    assert(tostring(why):find("GitHub does not give the checks: Resource not accessible by integration", 1, true) ~= nil, tostring(why))
  end)
end

local function test_a_query_after_the_last_of_the_hour_is_limited()
  local reply: Http.Reply = { status = 200, body = '{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}', headers = {} }
  local opts: Github.Options = { timeout_ns = Clock.seconds(1), request = function(_: string, _: string, _: Http.RequestOptions): Http.Reply
    return reply
  end }
  local _, why = Github.graphql("t", "{viewer{login}}", {}, opts)
  assert(why!.code == 429, tostring(why))
end

local function test_a_query_without_a_token_is_not_signed_in()
  local opts: Github.Options = { timeout_ns = Clock.seconds(1), request = function(_: string, _: string, _: Http.RequestOptions): Http.Reply
    return { status = 403, body = '{"message":"API rate limit exceeded for 127.0.0.1."}', headers = { ["x-ratelimit-limit"] = "0" } }
  end }
  local _, why = Github.graphql("", "{viewer{login}}", {}, opts)
  assert(why!.code == 401 and why!.message:find("API rate limit exceeded", 1, true) ~= nil, tostring(why))
end
