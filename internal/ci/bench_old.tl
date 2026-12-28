--- Fetches the old side of a bench.yml comparison (`cosmic-ci bench-old`). It fetches the commit that AGAINST names
--- on origin (a branch or a full commit id) into the checkout without its history, which a comparison does not read,
--- and writes `sha=` to $GITHUB_OUTPUT. If AGAINST is empty, not a branch name, or not on origin, it exits with
--- status 2.
local ChangedPaths = require("internal.ci.changed_paths")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local StepEnv = require("internal.ci.step_env")

local record BenchOld
end

--- Timeouts in seconds for fetching from origin and reading the local checkout.
local FETCH_SECONDS <const> = 300
local LOCAL_SECONDS <const> = 30

--- Runs the bench-old step using `env`, `step`'s outputs and lines, and `git`. Returns the exit status.
function BenchOld.fetch(env: {string:string}, step: StepEnv.Step, git: ChangedPaths.Git): integer
  local function refused(why: string): integer
    local _, _ = Descriptor.put(Descriptor.stderr, "bench-old: " .. why .. "\n")
    return 2
  end
  local against = env["AGAINST"] or ""
  if against == "" then return refused("main has no base commit: give `against`") end
  -- Treat a full commit id as-is and any other value as a branch, so it cannot be a refspec, tag or option.
  local want = if ChangedPaths.is_commit(against) then against else "refs/heads/" .. against end
  if want ~= against and not git({ "check-ref-format", want }, LOCAL_SECONDS).ok then
    return refused(against .. " is not a branch name or a full commit id")
  end
  if not git({ "fetch", "--quiet", "--no-tags", "--depth=1", "origin", want }, FETCH_SECONDS).ok then
    return refused("origin has no branch or full commit id " .. against)
  end
  local sha = git({ "rev-parse", "--verify", "FETCH_HEAD^{commit}" }, LOCAL_SECONDS).output:match("^%x+") or ""
  if not ChangedPaths.is_commit(sha) then
    return refused("what origin gave for " .. against .. " is not a commit")
  end
  step.output("sha=" .. sha)
  for _, side in ipairs({ { "old", sha }, { "new", "HEAD" } }) do
    step.print(side[1]! .. ": " .. (git({ "log", "-1", "--format=%H %s", side[2]! }, LOCAL_SECONDS).output:gsub("\n$", "")))
  end
  return 0
end

function BenchOld.command(_argv: {string}): integer
  local env = Env.all()
  return BenchOld.fetch(env, StepEnv.live(env), ChangedPaths.live_git(env))
end

return BenchOld
