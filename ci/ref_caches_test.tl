--- [`RefCaches.check`] against a fake API.
local GithubFake = require("ci.github_fake")
local RefCaches = require("ci.ref_caches")

--- A train's ref that holds a cache, or whose caches GitHub does not list,
--- fails the run; one that holds none passes; a step that names main, no
--- branch or no repository is refused before it asks.
local function test_a_trains_ref_that_holds_a_cache_fails_the_run()
  local ref = "refs/heads/train/41"
  local listing = "repos/o/r/actions/caches?ref=" .. ref .. "&per_page=1"
  local answers: {string:integer} = { ['{"total_count":0,"actions_caches":[]}'] = 0, ['{"total_count":1}'] = 1, ['{"total_count":2}'] = 1,
    ['{"actions_caches":[]}'] = 1, [""] = 1 }
  for answer, code in pairs(answers) do
    local fake = GithubFake.new(function(path: string, _nth: integer): string?
      if path == listing and answer ~= "" then return answer end
      return nil
    end)
    assert(RefCaches.check({ GITHUB_REF = ref, GITHUB_REPOSITORY = "o/r" }, fake.host) == code, answer)
  end
  local fake = GithubFake.new(function(_path: string, _nth: integer): string? return nil end)
  for _, other in ipairs({ "refs/heads/main", "refs/tags/train/41", "refs/pull/1/merge", "train/41", "refs/heads/a&b", "" }) do
    assert(RefCaches.check({ GITHUB_REF = other, GITHUB_REPOSITORY = "o/r" }, fake.host) == 2, other)
  end
  assert(RefCaches.check({ GITHUB_REF = ref, GITHUB_REPOSITORY = "o" }, fake.host) == 2)
  assert(#fake.calls == 0)
end
