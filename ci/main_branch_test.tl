local GithubApi = require("ci.github_api")
local MainBranch = require("ci.main_branch")

local sha <const> = string.rep("a", 40)
local tip <const> = string.rep("b", 40)

--- A client that answers `branch` for the branch main and `compare` for a
--- comparison, each a 404 where nil.
local function client(branch?: string, compare?: string): GithubApi.Client
  return {
    base = "https://api.test",
    send = function(request: GithubApi.Request): GithubApi.Reply?, string
      local body = if request.url:find("/branches/main$") ~= nil then branch else compare end
      if body == nil then
        return { status = 404, headers = {}, body = '{"message":"Not Found"}' }, ""
      end
      return { status = 200, headers = {}, body = body }, ""
    end,
    fetch = function(_url: string, _to: string): boolean, string return false, "no fetch" end,
  }
end

local function branch_of(name: string, commit: string): string
  return '{"name":"' .. name .. '","commit":{"sha":"' .. commit .. '"}}'
end

--- For the tip and for an ancestor of it, main's tip is returned.
local function test_the_tip_and_its_ancestors_are_held()
  assert(MainBranch.holding(client(branch_of("main", tip)), "o/r", tip, "it") == tip)
  assert(MainBranch.holding(client(branch_of("main", tip), '{"status":"ahead"}'), "o/r", sha, "it") == tip)
end

--- The error names the commit's holder, or the read of main that failed.
local function test_any_other_answer_raises()
  local ahead <const> = '{"status":"ahead"}'
  local function refused(said: string, asked: GithubApi.Client, commit?: string)
    local ok, why = pcall(MainBranch.holding, asked, "o/r", commit or sha, "it")
    assert(not ok and tostring(why):find(said, 1, true) ~= nil, said .. ": " .. tostring(why))
  end
  refused("it: not a commit: main", client(branch_of("main", tip), ahead), "main")
  refused("404", client(nil, ahead))
  refused("branches/main answered other", client(branch_of("other", tip), ahead))
  refused("branches/main answered no commit: main", client(branch_of("main", "main"), ahead))
  refused("it: GitHub does not compare the commit with main", client(branch_of("main", tip)))
  refused("it: the commit is not in main's history", client(branch_of("main", tip), '{"status":"diverged"}'))
  refused("it: the commit is not in main's history", client(branch_of("main", tip), '{"status":"behind"}'))
end
