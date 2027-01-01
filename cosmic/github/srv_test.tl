--- The files of GitHub's pull requests ([`cosmic.github.srv`]), against a fake of GitHub.

local Clock = require("cosmic.clock")
local Conversations = require("cosmic.service.conversations")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Github = require("cosmic.github")
local GithubFiles = require("cosmic.github.srv")
local GithubPullsFixture = require("internal.build.github_pulls_fixture")
local type Http = require("cosmic.http")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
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
    same(assert(Fs.list(at)), '["README","event","o","p","status"]')
    same(assert(Fs.list(at .. "/o")), '["r","two"]')
    same(Fs.list(at .. "/o/r"), '["pull"]')
    same(Fs.list(pulls), '["7001","event","index","new"]')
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
    same(assert(Fs.list(pulls .. "/../../..")), '["README","event","o","p","status"]')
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

--- Opens `new` and `draft`, and returns the answer.
local function begun(pulls: string, draft: string): string
  local fd = assert(sys.open(pulls .. "/new", sys.O_RDWR))
  assert(sys.write(fd, draft))
  local answer = assert(sys.read(fd, 100))
  assert(sys.close(fd))
  return answer
end

--- Checks that a write of `text` to `path` fails with `words`.
local function refuses(path: string, text: string, words: string)
  local done, why = Fs.append(path, text)
  assert(done == nil and tostring(why):find(words, 1, true) ~= nil, ("%s: %s"):format(text, tostring(why)))
end

local function test_a_pull_request_is_made_and_changed(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  served(tmp, fake, function(_: string, pulls: string)
    same(begun(pulls, '{"head":"fix","title":"A fix","draft":true}'), [["7001\n"]])
    local pull = assert(fake:find(7001))
    assert(pull.head == "fix" and pull.base == "main" and pull.draft and pull.body == "")
    -- The listing and the files have it at once, with no more questions.
    local asked = #fake.asked
    same(Fs.list(pulls), '["7001","event","index","new"]')
    same(Fs.read(pulls .. "/7001/ctl"), [["state open\ndraft\n"]])
    assert(Fs.write(pulls .. "/7001/title", "A better fix\n"))
    same(Fs.read(pulls .. "/7001/title"), [["A better fix\n"]])
    assert(Fs.write(pulls .. "/7001/body.md", "# Why\n\nNo reason.\n"))
    same(Fs.read(pulls .. "/7001/body.md"), [["# Why\n\nNo reason.\n"]])
    assert(Fs.append(pulls .. "/7001/said", "    code\nwords\n\n"))
    assert(Fs.append(pulls .. "/7001/said", " \n"))
    has(object_in(pulls .. "/7001/said"), "by text", [["me" "    code\nwords"]])
    for _, line in ipairs({ "ready", "state closed", "state open", "draft" }) do
      assert(Fs.append(pulls .. "/7001/ctl", line .. "\n"))
      assert(assert(Fs.read(pulls .. "/7001/ctl")):find(line, 1, true) ~= nil, line)
    end
    same(#fake.asked - asked, "7")
  end)
end

local function test_what_github_refuses_fails_in_its_words(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    refuses(pulls .. "/new", '{"head":"topic","title":"two"}', "A pull request already exists for o:topic.")
    refuses(pulls .. "/new", '{"head":"topic"}', "title")
    refuses(pulls .. "/new", '{"head":"x","title":"two","darft":true}', "darft")
    local done, why = Fs.write(pulls .. "/7001/title", "\n")
    assert(done == nil and tostring(why):find("Title can't be blank", 1, true) ~= nil, tostring(why))
    refuses(pulls .. "/7001/ctl", "close\n", "no such command. Use draft, merge, ready, rerun or state")
    refuses(pulls .. "/9/said", "hello", "Could not resolve to a PullRequest with the number of 9.")
    same(#fake.pulls, "1")
    -- There is no queue for what could not be sent.
    assert(Fs.read(pulls .. "/7001/said"))
    fake.fails = 0
    refuses(pulls .. "/7001/said", "hello", "no connection")
    fake.fails = nil
    same(#pull.texts, "0")
    fake.fails = 401
    refuses(pulls .. "/7001/said", "hello", "write github.com to /mnt/factotum/signin")
  end)
end

local function test_merge_can_name_the_commit(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull, other = fake:pull("one"), fake:pull("two")
  pull.commit = "abcdef" .. ("0"):rep(34)
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/7001/status"))
    local pushed = "123456" .. ("0"):rep(34)
    pull.commit = pushed
    refuses(pulls .. "/7001/ctl", "merge abcdef\n", "the newest commit is " .. pushed .. ", not abcdef")
    assert(pull.state == "OPEN")
    assert(Fs.append(pulls .. "/7001/ctl", "merge 1234\n"))
    has(object_in(pulls .. "/7001/status"), "state merged", '"closed" true')
    refuses(pulls .. "/7001/ctl", "state open\n", "Could not open the pull request.")
    assert(Fs.append(pulls .. "/7002/ctl", "merge\n"))
    assert(other.state == "MERGED")
    same(Fs.read(pulls .. "/index"), '""')
  end)
end

local function test_rerun_runs_each_failed_run_once(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    refuses(pulls .. "/7001/ctl", "rerun\n", "no job of GitHub Actions has failed")
    for i, result in ipairs({ "FAILURE", "SUCCESS", "TIMED_OUT" }) do
      pull.checks[#pull.checks + 1] = { id = i, name = result, result = result }
    end
    assert(Fs.append(pulls .. "/7001/ctl", "rerun\n"))
    local posts: mut {string} = {}
    for _, line in ipairs(fake.asked) do
      if line:find("^POST") ~= nil then posts[#posts + 1] = line end
    end
    same(posts, '["POST /repos/o/r/actions/runs/900/rerun-failed-jobs"]')
  end)
end

local function test_a_change_overtakes_an_older_question(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/7001/title"))
    assert(Clock.sleep(Clock.seconds(14)))
    -- All of this is in one second, so the times of GitHub do not say what is newer.
    pull.changed = GithubPullsFixture.now()
    fake.way = Clock.ms(500)
    local lister = Poll.spawn(function() assert(Fs.read(pulls .. "/index")) end)
    assert(Clock.sleep(Clock.ms(50)))
    assert(Fs.append(pulls .. "/7001/said", "hello"))
    assert(lister:join())
    has(object_in(pulls .. "/7001/said"), "text", '"hello"')
  end)
end

local function test_a_change_that_github_has_is_told_after_a_lost_answer(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/index"))
    fake.loses = true
    refuses(pulls .. "/7001/ctl", "state closed\n", "the connection was lost")
    same(Fs.read(pulls .. "/index"), '""')
    same(Fs.read(pulls .. "/7001/ctl"), [["state closed\nready\n"]])
    fake.loses = true
    refuses(pulls .. "/new", '{"head":"fix","title":"two"}', "the connection was lost")
    has(object_in(pulls .. "/index"), "id title", '"7002" "two"')
    -- The change is done, and only the rest of a long conversation is missing.
    fake.page = 1
    fake:say(pull, "one", "1")
    fake.answers, fake.fails = 1, 0
    assert(Fs.append(pulls .. "/7001/said", "2"))
    fake.fails = nil
    same(#assert(Json.decode_lines(assert(Fs.read(pulls .. "/7001/said")))), "2")
    same(#pull.texts, "2")
  end)
end

local function test_a_read_after_a_lost_answer_does_not_take_an_older_one(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/7001/title"))
    fake.way = Clock.ms(500)
    local lister = Poll.spawn(function() assert(Fs.read(pulls .. "/index")) end)
    assert(Clock.sleep(Clock.ms(50)))
    fake.loses = true
    refuses(pulls .. "/7001/ctl", "state closed\n", "the connection was lost")
    same(Fs.read(pulls .. "/index"), '""')
    assert(lister:join())
  end)
end

local function test_a_change_under_way_is_kept_as_the_files_close(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/7001/title"))
    local _ = Poll.spawn(function() local _, _ = Fs.append(pulls .. "/7001/ctl", "draft\n") end)
    assert(Clock.sleep(Clock.ms(50)))
  end)
  served(tmp, fake, function(_: string, pulls: string)
    same(Fs.read(pulls .. "/7001/ctl"), [["state open\ndraft\n"]])
  end)
end

local function test_a_program_that_ends_does_not_stop_its_change(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local _ = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    assert(Fs.read(pulls .. "/7001/title"))
    local writer = Poll.spawn(function() local _, _ = Fs.append(pulls .. "/7001/ctl", "draft\n") end)
    assert(Clock.sleep(Clock.ms(50)))
    writer:cancel()
    assert(Clock.sleep(Clock.ms(200)))
    same(Fs.read(pulls .. "/7001/ctl"), [["state open\ndraft\n"]])
  end)
end

--- Opens `event` in the folder `at`. The function that it returns gives the next line, or "" if none comes in `seconds`.
local function listener(at: string): Fs.File, function(seconds: integer): string
  local file = assert(Fs.open_read(at .. "/event"))
  local lines: mut {string} = {}
  local more = Poll.notifier()
  local _ = Poll.spawn(function()
    while true do
      local line, why = file:read(4096)
      if line == false or (line == nil and why.kind == "cancelled") then return end
      local text = if line ~= nil then line else tostring(why) end
      lines[#lines + 1] = text
      more:notify_all()
      if line == nil then return end
    end
  end)
  return file, function(seconds: integer): string
    if #lines == 0 then local _, _ = more:wait(Clock.seconds(seconds)) end
    return table.remove(lines, 1) or ""
  end
end

--- Checks that `line` of `event` has `op` and, in the fields `names`, `wanted`.
local function tells(line: string, names: string, wanted: string)
  has(assert(Json.decode_object(line), line), names, wanted)
end

local function test_it_is_a_service_with_conversations(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  served(tmp, fake, function(_: string, pulls: string)
    Conversations.check(pulls, '{"head":"fix","title":"A fix","body":"Why."}')
  end)
end

local function test_event_tells_what_others_do(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    local file, next_line = listener(pulls)
    local _file <close> = file
    -- Nothing of what was before.
    assert(next_line(61) == "")
    local function changed(change: function())
      assert(Clock.sleep(Clock.seconds(1)))
      change()
      pull.changed = GithubPullsFixture.now()
    end
    changed(function() fake:say(pull, "one", "hello") end)
    tells(next_line(61), "op id repo by text", '"said" "7001" "o/r" "one" "hello"')
    -- The next read of the file has it, although the last one is not 15 seconds old.
    has(object_in(pulls .. "/7001/said"), "text", '"hello"')
    changed(function() fake:say(pull, "two", "good", "APPROVED") end)
    tells(next_line(61), "op by review", '"said" "two" "approved"')
    changed(function()
      pull.title, pull.draft, pull.commit = "two", true, ("c"):rep(40)
      pull.checks[#pull.checks + 1] = { id = 1, name = "test" }
    end)
    tells(next_line(61), "op commit", '"pushed" "' .. pull.commit .. '"')
    tells(next_line(61), "op", '"edited"')
    tells(next_line(61), "op", '"draft"')
    -- The end of a check does not change `updatedAt`.
    pull.checks[#pull.checks + 1] = { id = 2, name = "other", result = "FAILURE" }
    tells(next_line(61), "op checks", [["checks" {"failed":1,"passed":0,"pending":1}]])
    table.remove(pull.checks, 1)
    tells(next_line(61), "op checks", [["checks" {"failed":1,"passed":0,"pending":0}]])
    changed(function() pull.draft, pull.state = false, "MERGED" end)
    tells(next_line(61), "op", '"ready"')
    tells(next_line(61), "op merged", '"closed" true')
    changed(function() pull.state = "OPEN" end)
    tells(next_line(61), "op", '"open"')
    assert(Clock.sleep(Clock.minutes(1)))
    fake:pull("new").checks[1] = { id = 3, name = "test", result = "FAILURE" }
    tells(next_line(61), "op id", '"new" "7002"')
    tells(next_line(61), "op id checks", [["checks" "7002" {"failed":1,"passed":0,"pending":0}]])
    assert(next_line(61) == "")
  end)
end

local function test_event_of_one_pull_request_tells_of_that_alone(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull, other = fake:pull("one"), fake:pull("two")
  pull.state = "CLOSED"
  served(tmp, fake, function(at: string, pulls: string)
    local file, next_line = listener(pulls .. "/7001")
    local _file <close> = file
    local all, next_of_all = listener(at)
    local _all <close> = all
    fake:say(other, "one", "not for it")
    tells(next_of_all(61), "op id", '"said" "7002"')
    -- It is closed, so no list has it.
    fake:say(pull, "one", "hello")
    tells(next_line(61), "op text", '"said" "hello"')
    tells(next_of_all(61), "op text", '"said" "hello"')
    assert(Fs.append(pulls .. "/7001/ctl", "state open\n"))
    tells(next_line(1), "op", '"open"')
    local _, why = Fs.open_read(pulls .. "/9/event")
    assert(tostring(why):find("Could not resolve to a PullRequest", 1, true) ~= nil, tostring(why))
  end)
end

local function test_github_is_asked_seldom_and_only_for_an_event(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    local file, next_line = listener(pulls)
    local other = listener(pulls)
    same(#fake.asked, "1")
    assert(Clock.sleep(Clock.minutes(10) + Clock.seconds(30)))
    local often = #fake.asked
    assert(often >= 10 and often <= 12, tostring(often))
    assert(Clock.sleep(Clock.minutes(20)))
    same(#fake.asked - often, "4")
    fake:say(pull, "one", "hello")
    tells(next_line(301), "op", '"said"')
    local before = #fake.asked
    assert(Clock.sleep(Clock.minutes(5) + Clock.seconds(1)))
    assert(#fake.asked - before >= 4, tostring(#fake.asked - before))
    assert(file:close())
    assert(other:close())
    before = #fake.asked
    assert(Clock.sleep(Clock.minutes(20)))
    same(#fake.asked - before, "0")
  end)
end

local function test_event_goes_on_without_a_network_and_fails_without_a_sign_in(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    local file, next_line = listener(pulls)
    local _file <close> = file
    fake.fails = 0
    assert(next_line(180) == "")
    fake.fails = nil
    fake:say(pull, "one", "hello")
    tells(next_line(61), "op", '"said"')
    fake.fails = 401
    local why = next_line(61)
    assert(why:find("write github.com to /mnt/factotum/signin", 1, true) ~= nil, why)
  end)
end

local function test_a_change_here_brings_the_next_question_forward(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  served(tmp, fake, function(_: string, pulls: string)
    local file, next_line = listener(pulls)
    local _file <close> = file
    -- The next question is 4 minutes away.
    assert(Clock.sleep(Clock.minutes(20)))
    assert(Fs.append(pulls .. "/7001/said", "Good?"))
    tells(next_line(1), "op", '"said"')
    fake:say(pull, "one", "Yes.")
    tells(next_line(61), "op text", '"said" "Yes."')
    pull.checks[1] = { id = 1, name = "test", result = "FAILURE" }
    tells(next_line(61), "op", '"checks"')
    assert(Clock.sleep(Clock.minutes(20)))
    assert(Fs.append(pulls .. "/7001/ctl", "rerun\n"))
    pull.checks[1] = { id = 1, name = "test", result = "SUCCESS" }
    pull.checks[#pull.checks + 1] = { id = 2, name = "other", result = "FAILURE" }
    pull.checks[#pull.checks + 1] = { id = 3, name = "third", result = "FAILURE" }
    tells(next_line(61), "op", '"checks"')
  end)
end

local function test_a_read_of_event_tells_of_a_refusal_once_and_while_it_lasts(tmp: string)
  local _time <close> = Testing.hold()
  local fake = GithubPullsFixture.new()
  local pull = fake:pull("one")
  Poll.run(function()
    local files = assert(GithubFiles.open({ path = tmp .. "/github.db", request = fake:requests() }))
    local opens = assert(assert(files.at("o/r/pull/event", "me")).open)
    local event = assert(opens({ reads = true, writes = false, appends = false, empties = false }))
    local read = assert(event.read)
    fake.fails = 404
    local nothing, why = read(0, 99)
    assert(nothing == nil and tostring(why):find("Bad luck", 1, true) ~= nil, tostring(why))
    -- GitHub refuses again, and then it does not.
    assert(Clock.sleep(Clock.seconds(61)))
    fake.fails = nil
    fake:say(pull, "one", "hello")
    assert(Clock.sleep(Clock.seconds(61)))
    local first = assert(read(0, 9))
    -- Each read whose reply was lost has it again.
    assert(#first == 9 and read(0, 9) == first)
    tells(first .. assert(read(9, 4096)), "op text", '"said" "hello"')
    -- The second refusal is forgotten, so the next read waits for a change.
    local told = ""
    local reader = Poll.spawn(function() told = read(500, 4096)! end)
    assert(Clock.sleep(Clock.seconds(1)))
    fake:say(pull, "one", "again")
    assert(reader:join())
    tells(told, "op text", '"said" "again"')
    assert(assert(event.close)(true))
    assert(files.close())
  end)
end

local function test_a_query_without_a_token_is_not_signed_in()
  local opts: Github.Options = { timeout_ns = Clock.seconds(1), request = function(_: string, _: string, _: Http.RequestOptions): Http.Reply
    return { status = 403, body = '{"message":"API rate limit exceeded for 127.0.0.1."}', headers = { ["x-ratelimit-limit"] = "0" } }
  end }
  local _, why = Github.graphql("", "{viewer{login}}", {}, opts)
  assert(why!.code == 401 and why!.message:find("API rate limit exceeded", 1, true) ~= nil, tostring(why))
end

--- A web page and an app refuse a database with a write-ahead log that others can open too.
local function test_the_copy_is_for_one_service_alone(tmp: string)
  local fake = GithubPullsFixture.new()
  served(tmp, fake, function(_: string, _: string)
    local other = assert(Sqlite.open(tmp .. "/github.db", { busy_timeout_ns = 0 }))
    local row, why = other:one("SELECT count(*) FROM pulls")
    assert(row == nil and why ~= nil and why.code == Sqlite.BUSY, tostring(why))
    local _, _ = other:close()
  end)
end
