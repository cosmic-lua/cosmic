--- A merge-queue run's own ref: what it holds that no run should have
--- saved ([`QueueRef.ref_caches`]), and which commits it tests
--- ([`QueueRef.head`]).
local Fs = require("cosmic.fs")
local Env = require("cosmic.env")
local Github = require("ci.github")
local String = require("cosmic.string")
local Shape = require("cosmic.shape")

local record QueueRef
  --- A merge-queue entry, named by its ref ([`QueueRef.entry_of`]).
  record Entry
    pr: string
    on: string
  end
end

--- How long one lookup may take, in seconds.
local LOOKUP_SECONDS <const> = 30

--- The entry a merge-queue ref, `refs/heads/gh-readonly-queue/<base>/pr-<n>-<sha>`
--- or its branch alone, is of: `pr`, the pull request's number as text,
--- and `on`, `<sha>`, the commit the entry was put on (main's, or the
--- entry's ahead of it); nil for any other ref.
function QueueRef.entry_of(ref: string): QueueRef.Entry?
  local branch = ref:match("^refs/heads/(.*)$") or ref
  local pr, on = branch:match("^gh%-readonly%-queue/[%w._/-]-/pr%-(%d+)%-(%x+)$")
  if pr == nil or on == nil or not Github.is_commit(on) then return nil end
  return { pr = pr, on = on }
end

--- What a listing of caches is read for.
local record CacheList
  total_count?: any
end
local CACHE_LIST <const> = Shape.record_of("CacheList")

--- How many caches `ref` holds in `repository`; nil where GitHub does
--- not say.
local function caches_of(host: Github.Host, repository: string, ref: string): integer?
  local pages = Github.ask(host, "repos/" .. repository .. "/actions/caches?ref=" .. ref .. "&per_page=1", false,
    LOOKUP_SECONDS)
  local listed, _ = CACHE_LIST:decode_into((pages or {})[1] or "")
  if listed == nil then return nil end
  local total = listed.total_count
  if total is integer then return total end
  return nil
end

--- `driver.tl queue-ref-caches`: fails a merge-queue run whose own ref,
--- GITHUB_REF in GITHUB_REPOSITORY, holds a cache. No queue run saves one
--- (only main's push and scheduled runs do), but a queue ref's name comes
--- again where the same pull request is queued again on the same commit
--- of main, and a run restores its own ref's caches before main's. So a
--- cache there was saved by code the queue ran, perhaps an earlier head
--- that never merged, which chose what its archive holds, and a restore
--- extracts that over the job's checkout. ci.yml's `queue-ref` job runs
--- this and restores nothing, and every job that restores a cache waits
--- on it, and the `ci` gate runs it again once every job has run. 1
--- where the ref holds one or GitHub does not say, 2 where the step names
--- no queue ref or repository, else 0.
function QueueRef.ref_caches(env: {string:string}, host: Github.Host): integer
  local ref, repository = env["GITHUB_REF"] or "", env["GITHUB_REPOSITORY"] or ""
  if QueueRef.entry_of(ref) == nil or not ref:match("^refs/heads/") or
      not repository:match("^[%w._-]+/[%w._-]+$") then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: GITHUB_REF and GITHUB_REPOSITORY must name a merge-queue ref " ..
        "and a repository\n")
    return 2
  end
  local count = caches_of(host, repository, ref)
  if count == nil then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: GitHub did not say which caches " .. ref ..
        " holds; this run stands on none it cannot vouch for\n")
    return 1
  end
  if count > 0 then
    local _, _ = Fs.put(Fs.stderr, "queue-ref-caches: " .. ref .. " holds " .. String.counted(count, "cache") ..
        ", which no merge-queue run saves: a run of this ref saved it, so this run takes none of its caches; " ..
        "delete them (gh cache delete --ref " .. ref .. " --all) and queue the pull request again\n")
    return 1
  end
  host.print("queue-ref-caches: " .. ref .. " holds no cache of its own")
  return 0
end

function QueueRef.ref_caches_command(_argv: {string}): integer
  local env = Env.all()
  return QueueRef.ref_caches(env, Github.live(env))
end

--- What a lookup of a pull request is read for: the commit its branch is at.
local record PullHead
  sha: string
end
local record PullRow
  head: PullHead
end
local PULL_ROW <const> = Shape.record_of("PullRow")

--- What a comparison's commits are read for.
local record TriedMessage
  message: string
end
local record TriedCommit
  sha: string
  commit: TriedMessage
end
local record TriedRow
  commits: {TriedCommit}
end
local TRIED_ROW <const> = Shape.record_of("TriedRow")

--- `driver.tl queue-head`: says on the run's summary page which commits a
--- merge-queue run tests: the pull request the entry is of, the commit it was put on
--- (BASE_SHA, the entry ahead or main), the entry's commit (SHA) and the
--- commits between them, and the commit the pull request's branch is at now. A
--- run that tested an old copy of a branch (queue run 45399886139 held a
--- test two pushes old) then shows it at once: the commits it names are not
--- the branch's. A lookup that fails is said and does not fail the step: this
--- only reports. 2 where the step names no queue ref, repository or commits, else 0.
function QueueRef.head(env: {string:string}, host: Github.Host): integer
  local ref, repository = env["GITHUB_REF"] or "", env["GITHUB_REPOSITORY"] or ""
  local sha, base = env["SHA"] or "", env["BASE_SHA"] or ""
  local entry = QueueRef.entry_of(ref)
  if entry == nil or not repository:match("^[%w._-]+/[%w._-]+$") or not Github.is_commit(sha) or
      not Github.is_commit(base) then
    local _, _ = Fs.put(Fs.stderr, "queue-head: GITHUB_REF, GITHUB_REPOSITORY, SHA and BASE_SHA must name a merge-queue " ..
        "ref, a repository and two commits\n")
    return 2
  end
  local lines: mut {string} = { "merge-queue entry of pull request #" .. entry.pr .. ": commit " .. sha ..
      " on " .. base }
  local tried = Github.ask(host, "repos/" .. repository .. "/compare/" .. base .. "..." .. sha, false, LOOKUP_SECONDS)
  local compared, _ = TRIED_ROW:decode_into((tried or {})[1] or "")
  if compared == nil then
    lines[#lines + 1] = "the commits it tests: GitHub did not say"
  else
    for _, each in ipairs(compared.commits) do
      lines[#lines + 1] = "  tests " .. each.sha:sub(1, 12) .. " " .. (each.commit.message:match("^[^\n]*") or "")
    end
  end
  local pulls = Github.ask(host, "repos/" .. repository .. "/pulls/" .. entry.pr, false, LOOKUP_SECONDS)
  local pull, _ = PULL_ROW:decode_into((pulls or {})[1] or "")
  if pull == nil then
    lines[#lines + 1] = "the pull request's branch: GitHub did not say"
  else
    lines[#lines + 1] = "the pull request's branch is at " .. pull.head.sha
  end
  for _, line in ipairs(lines) do
    Github.say(host, line)
  end
  return 0
end

function QueueRef.head_command(_argv: {string}): integer
  local env = Env.all()
  return QueueRef.head(env, Github.live(env))
end

return QueueRef
