local Flags = require("cosmic.flags")
local GithubApi = require("ci.github_api")
local Rebaseable = require("ci.rebaseable")

local base <const> = "https://api.test"

--- A run context whose client answers each read of the pull request with the next of `pulls` (the last again once they
--- run out), recording each request as "METHOD path" and each wait as "sleep N".
--- A reply of "500" is a refusal, and one of "down" no reply at all, as a failed TLS handshake gives.
local function fake(...: string): Rebaseable.Context, {string}
  local pulls = { ... }
  local calls: mut {string} = {}
  local read = 0
  local client: GithubApi.Client = {
    base = base,
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local call = request.method .. " " .. request.url:sub(#base + 1)
      calls[#calls + 1] = call
      read = read + 1
      local body = pulls[read] or assert(pulls[#pulls])
      if body == "500" then return { status = 500, headers = {}, body = "{}" }, "" end
      if body == "down" then return nil, "TLS handshake failed" end
      return { status = 200, headers = {}, body = body }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }
  local c: Rebaseable.Context = { client = client, repository = "owner/repo", number = "4930",
    sleep = function(seconds: integer)
      local call = "sleep " .. tostring(seconds)
      calls[#calls + 1] = call
    end }
  return c, calls
end

--- `argv` as the driver's dispatch parses it for the command.
local function parsed(argv: {string}): Flags.Parsed
  local got, why = Flags.parse(argv, 1, Rebaseable.spec())
  return (assert(got, why))
end

local function pull(rebaseable: string, state?: string, mergeable?: string): string
  return '{"state":"' .. (state or "open") .. '","mergeable":' .. (mergeable or "true") .. ',"rebaseable":' ..
    rebaseable .. "}"
end

--- A branch whose commits replay onto main passes, read once.
local function test_a_branch_that_replays_passes()
  local c, calls = fake(pull("true"))
  local said = Rebaseable.check(c)
  assert(said:find("replays onto main", 1, true) ~= nil, said)
  assert(table.concat(calls, "|") == "GET /repos/owner/repo/pulls/4930", table.concat(calls, "|"))
end

--- A branch GitHub calls mergeable but not rebaseable (#4930: a merge of main that resolved a conflict) fails, and
--- the failure says how to land it.
local function test_a_branch_the_queue_cannot_replay_fails()
  local c, _ = fake(pull("false"))
  local ok, why = pcall(Rebaseable.check, c)
  assert(not ok)
  assert(tostring(why):find("#4930 does not replay onto main", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("git merge --squash", 1, true) ~= nil, tostring(why))
end

--- Where GitHub has not worked it out yet, it reads again after a wait, and takes the answer once it comes.
local function test_an_answer_not_worked_out_yet_is_read_again()
  local c, calls = fake(pull("null"), pull("false"))
  local ok, _ = pcall(Rebaseable.check, c)
  assert(not ok)
  assert(table.concat(calls, "|") == "GET /repos/owner/repo/pulls/4930|sleep 3|GET /repos/owner/repo/pulls/4930",
    table.concat(calls, "|"))
end

--- Where GitHub never works it out, the run goes on after its last read, and says so.
local function test_no_answer_lets_the_run_go_on()
  local c, calls = fake(pull("null"))
  local said = Rebaseable.check(c)
  assert(said:find("has not worked out", 1, true) ~= nil, said)
  assert(#calls == 7, table.concat(calls, "|"))
end

--- A closed pull request is not read again.
local function test_a_closed_pull_request_is_not_checked()
  local c, calls = fake(pull("null", "closed"))
  local said = Rebaseable.check(c)
  assert(said:find("is closed", 1, true) ~= nil, said)
  assert(#calls == 1, table.concat(calls, "|"))
end

--- A pull request in conflict with main is told so, not sent to a new branch for a merge it never made.
local function test_a_conflict_with_main_says_so()
  local c, _ = fake(pull("false", "open", "false"))
  local ok, why = pcall(Rebaseable.check, c)
  assert(not ok)
  assert(tostring(why):find("#4930 conflicts with main", 1, true) ~= nil, tostring(why))
end

--- A read GitHub refuses is made again, and a check that cannot be made fails nothing.
local function test_a_refused_read_is_read_again_and_fails_nothing()
  local c, calls = fake("500", pull("true"))
  local said = Rebaseable.check(c)
  assert(said:find("replays onto main", 1, true) ~= nil, said)
  assert(#calls == 3, table.concat(calls, "|"))
  local refused, _ = fake("500")
  local told = Rebaseable.check(refused)
  assert(told:find("reading it failed", 1, true) ~= nil, told)
end

--- Where no read gets any reply from GitHub, the check fails and names the pinned driver, so a pin that cannot reach
--- GitHub fails the pull request before the queue; one reply among the reads is enough to go on as before, and
--- `refuse` (rebaseable.yml) does not fail for it.
local function test_a_driver_that_never_reaches_github_fails()
  local c, calls = fake("down")
  local ok, why = pcall(Rebaseable.check, c)
  assert(not ok)
  assert(tostring(why):find("reached GitHub's API (GET repos/owner/repo/pulls/4930: TLS handshake failed)", 1, true) ~=
      nil, tostring(why))
  assert(tostring(why):find("ci/cosmic-driver.pin", 1, true) ~= nil, tostring(why))
  assert(table.concat(calls, "|"):find("sleep 10", 1, true) ~= nil, table.concat(calls, "|"))
  assert(#calls == 7, table.concat(calls, "|"))
  local down, _ = fake("down")
  assert(Rebaseable.command(parsed({}), down) == 1)
  local later, later_calls = fake(pull("null"), "down")
  local unsure = Rebaseable.check(later)
  assert(unsure:find("the merge queue will tell", 1, true) ~= nil, unsure)
  assert(table.concat(later_calls, "|"):find("sleep 3", 1, true) ~= nil, table.concat(later_calls, "|"))
  local once, _ = fake("down", pull("true"))
  local said = Rebaseable.check(once)
  assert(said:find("replays onto main", 1, true) ~= nil, said)
  local refused, _ = fake("down", "500")
  local told = Rebaseable.check(refused)
  assert(told:find("reading it failed: GET repos/owner/repo/pulls/4930: HTTP 500", 1, true) ~= nil, told)
  local refusing, _ = fake("down")
  local quiet = Rebaseable.refuse(refusing)
  assert(quiet:find("TLS handshake failed", 1, true) ~= nil, quiet)
end

--- The command exits 0 where the branch replays and 1 where it does not.
local function test_the_command_exits_by_the_answer()
  local passing, _ = fake(pull("true"))
  assert(Rebaseable.command(parsed({}), passing) == 0)
  local failing, _ = fake(pull("false"))
  assert(Rebaseable.command(parsed({}), failing) == 1)
end

--- With `--refuse`, a pull request that no longer replays is taken out of the queue and its auto-merge turned off, by
--- its node id, one request each, and the run still fails, saying so; one that replays is left as it is.
local function test_refuse_takes_a_branch_that_no_longer_replays_out_of_the_queue()
  local noded = '{"node_id":"PR_9","state":"open","mergeable":true,"rebaseable":false}'
  local c, calls = fake(noded, '{"data":{}}', '{"data":{}}')
  local ok, why = pcall(Rebaseable.refuse, c)
  assert(not ok)
  assert(tostring(why):find("does not replay onto main", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("it is out of the merge queue; its auto-merge is off", 1, true) ~= nil, tostring(why))
  assert(table.concat(calls, "|") == "GET /repos/owner/repo/pulls/4930|POST /graphql|POST /graphql",
    table.concat(calls, "|"))
  local passing, passed = fake(pull("true"))
  local said = Rebaseable.refuse(passing)
  assert(said:find("replays onto main", 1, true) ~= nil and #passed == 1, said)
  local conflicting, _ = fake('{"node_id":"PR_9","state":"open","mergeable":false,"rebaseable":false}', '{"data":{}}')
  local conflicted, conflict = pcall(Rebaseable.refuse, conflicting)
  assert(not conflicted and tostring(conflict):find("conflicts with main", 1, true) ~= nil, tostring(conflict))
  local by_flag, _ = fake(noded, '{"data":{}}')
  assert(Rebaseable.command(parsed({ "--refuse" }), by_flag) == 1)
  assert(Rebaseable.command(parsed({ "--refuse", "x" }), (fake(noded))) == 1)
end

--- Each ask GitHub refuses, by status or by a GraphQL `errors` answer, is told as failed, not as done; a pull request
--- with no node id is left as it is, saying so.
local function test_refuse_tells_an_ask_that_did_not_take()
  local noded = '{"node_id":"PR_9","state":"open","mergeable":true,"rebaseable":false}'
  local c, _ = fake(noded, '{"data":{"dequeuePullRequest":null},"errors":[{"message":"not accessible"}]}', "500")
  local ok, why = pcall(Rebaseable.refuse, c)
  assert(not ok)
  assert(tostring(why):find("taking it out of the merge queue failed (GraphQL answered errors", 1, true) ~= nil,
    tostring(why))
  assert(tostring(why):find("turning its auto-merge off failed (GraphQL answered 500", 1, true) ~= nil, tostring(why))
  local bare, calls = fake(pull("false"))
  local refused, told = pcall(Rebaseable.refuse, bare)
  assert(not refused and tostring(told):find("no node_id", 1, true) ~= nil and #calls == 1, tostring(told))
end
