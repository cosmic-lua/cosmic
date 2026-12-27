--- The check that a train's ref holds no cache ([`RefCaches.check`]).
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local GithubApi = require("internal.ci.github_api")
local StepEnv = require("internal.ci.step_env")
local String = require("cosmic.string")
local Shape = require("cosmic.shape")

local record RefCaches
end

--- How long one lookup may take, in seconds.
local LOOKUP_SECONDS <const> = 30

--- What a listing of caches is read for.
local record CacheList
  total_count?: any
end
local CACHE_LIST <const> = Shape.record_of("CacheList")

--- How many caches `ref` holds in `repository`; nil where GitHub does
--- not say.
local function caches_of(client: GithubApi.Client, step: StepEnv.Step, repository: string, ref: string): integer?
  local text, why = GithubApi.object(client, "GET", "repos/" .. repository .. "/actions/caches?ref=" .. ref ..
      "&per_page=1", nil, LOOKUP_SECONDS)
  if text == nil then
    step.print("lookup failed: " .. why)
    return nil
  end
  local listed, _ = CACHE_LIST:decode_into(text)
  if listed == nil then return nil end
  local total = listed.total_count
  if total is integer then return total end
  return nil
end

--- `cosmic-ci ref-caches`: fails a train's run whose own ref,
--- GITHUB_REF in GITHUB_REPOSITORY, holds a cache. No train's run saves
--- one (only main's push and scheduled runs do), but a train is pushed to
--- again, and a run restores its own ref's caches before main's. So a
--- cache there was saved by code an earlier run of the ref ran, which
--- chose what its archive holds, and a restore extracts that over the
--- job's checkout. ci.yml's `jobs` job runs this and restores
--- nothing, every job that restores a cache waits on it, and the gate
--- (`ci`) runs it again once every job has run. 1 where the ref holds one
--- or GitHub does not say, 2 where the step names no branch other than
--- main or no repository, else 0. With a nil `client` it asks nothing and
--- is 1, for the reason `absent` gives ([`GithubApi.live`] returns the two).
function RefCaches.check(env: {string:string}, step: StepEnv.Step, client?: GithubApi.Client, absent?: string): integer
  local ref, repository = env["GITHUB_REF"] or "", env["GITHUB_REPOSITORY"] or ""
  if ref == "refs/heads/main" or not ref:match("^refs/heads/[%w._/-]+$") or
      not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Descriptor.put(Descriptor.stderr, "ref-caches: GITHUB_REF and GITHUB_REPOSITORY must name a branch other than main " ..
        "and a repository\n")
    return 2
  end
  if client == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "ref-caches: " .. (absent or "no client") .. "\n")
    return 1
  end
  local count = caches_of(client, step, repository, ref)
  if count == nil then
    local _, _ = Descriptor.put(Descriptor.stderr, "ref-caches: GitHub did not say which caches " .. ref ..
        " holds; this run stands on none it cannot vouch for\n")
    return 1
  end
  if count > 0 then
    local _, _ = Descriptor.put(Descriptor.stderr, "ref-caches: " .. ref .. " holds " .. String.counted(count, "cache") ..
        ", which no train's run saves: code a run of this ref ran saved it, so this run takes none of its caches; " ..
        "push the train again under a name no run has had\n")
    return 1
  end
  step.print("ref-caches: " .. ref .. " holds no cache of its own")
  return 0
end

function RefCaches.command(_argv: {string}): integer
  local env = Env.all()
  local client, absent = GithubApi.live(env)
  return RefCaches.check(env, StepEnv.live(env), client, absent)
end

return RefCaches
