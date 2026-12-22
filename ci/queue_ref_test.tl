--- [`QueueRef`]'s lookups against a fake API.
local GithubFake = require("ci.github_fake")
local QueueRef = require("ci.queue_ref")

local SHA <const> = "0123456789abcdef0123456789abcdef01234567"

--- A queue ref, or its branch, names its pull request and the commit its
--- entry was put on; nothing else does.
local function test_a_queue_ref_names_its_pull_request()
  local entry = assert(QueueRef.entry_of("refs/heads/gh-readonly-queue/main/pr-4196-" .. SHA))
  assert(entry.pr == "4196" and entry.on == SHA, entry.pr .. " " .. entry.on)
  assert(assert(QueueRef.entry_of("gh-readonly-queue/main/pr-7-" .. SHA)).pr == "7")
  for _, other in ipairs({ "refs/heads/main", "gh-readonly-queue/main/pr-x-" .. SHA,
      "gh-readonly-queue/main/pr-7-", "gh-readonly-queue/main/pr-7-abc", "claude/pr-7-" .. SHA, "" }) do
    assert(QueueRef.entry_of(other) == nil, other)
  end
end

--- A queue ref that holds a cache, or whose caches GitHub does not list,
--- fails the run; one that holds none passes; a step of no queue ref is
--- refused before it asks.
local function test_a_queue_ref_that_holds_a_cache_fails_the_run()
  local ref = "refs/heads/gh-readonly-queue/main/pr-41-" .. SHA
  local listing = "repos/o/r/actions/caches?ref=" .. ref .. "&per_page=1"
  local answers: {string:integer} = { ['{"total_count":0,"actions_caches":[]}'] = 0, ['{"total_count":1}'] = 1, ['{"total_count":2}'] = 1,
    ['{"actions_caches":[]}'] = 1, [""] = 1 }
  for answer, code in pairs(answers) do
    local fake = GithubFake.new(function(path: string, _nth: integer): string?
      if path == listing and answer ~= "" then return answer end
      return nil
    end)
    assert(QueueRef.ref_caches({ GITHUB_REF = ref, GITHUB_REPOSITORY = "o/r" }, fake.host) == code, answer)
  end
  local fake = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  assert(QueueRef.ref_caches({ GITHUB_REF = "refs/heads/main", GITHUB_REPOSITORY = "o/r" }, fake.host) == 2)
  assert(#fake.calls == 0)
end

--- `queue-head` names the entry's commits and the branch's head on the
--- summary; a lookup GitHub refuses is said and fails nothing; a step of
--- no queue ref or commits is refused before it asks.
local function test_queue_head_says_what_the_entry_tests()
  local ref = "refs/heads/gh-readonly-queue/main/pr-41-" .. SHA
  local sha, base = string.rep("b", 40), string.rep("a", 40)
  local given: mut {string:string} = { GITHUB_REF = ref, GITHUB_REPOSITORY = "o/r", SHA = sha, BASE_SHA = base }
  local fake = GithubFake.new(function(path: string, _nth: integer): string?
    if path == "repos/o/r/compare/" .. base .. "..." .. sha then
      return '{"commits":[{"sha":"' .. sha .. '","commit":{"message":"fix: a thing\\n\\nbody"}}]}'
    end
    if path == "repos/o/r/pulls/41" then
      return '{"head":{"sha":"' .. string.rep("c", 40) .. '"}}'
    end
    return nil
  end)
  assert(QueueRef.head(given, fake.host) == 0)
  local said = GithubFake.text(fake.printed)
  assert(said:find("pull request #41", 1, true) ~= nil, said)
  assert(said:find("tests bbbbbbbbbbbb fix: a thing", 1, true) ~= nil, said)
  assert(said:find("branch is at " .. string.rep("c", 40), 1, true) ~= nil, said)
  local quiet = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  assert(QueueRef.head(given, quiet.host) == 0)
  assert(GithubFake.text(quiet.printed):find("GitHub did not say", 1, true) ~= nil)
  given["SHA"] = "HEAD"
  assert(QueueRef.head(given, quiet.host) == 2)
end
