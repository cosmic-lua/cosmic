--- The old side of a compare of bench.yml (`cosmic-ci bench-old`): brings the commit AGAINST names on origin, a branch
--- or a whole commit id, into the checkout without its history, which a compare does not read, and writes `sha=` to
--- $GITHUB_OUTPUT. An AGAINST that is empty, no branch's name, or not on origin is refused, status 2.
local ChangedPaths = require("internal.ci.changed_paths")
local Descriptor = require("internal.ci.descriptor")
local Env = require("cosmic.env")
local StepEnv = require("internal.ci.step_env")

local record BenchOld
end

--- How long the fetch may take, and a read of the checkout, in seconds.
local FETCH_SECONDS <const> = 300
local LOCAL_SECONDS <const> = 30

--- The step, in `env`, with `git` and `step`'s outputs and lines.
function BenchOld.fetch(env: {string:string}, step: StepEnv.Step, git: ChangedPaths.Git): integer
  local function refused(why: string): integer
    local _, _ = Descriptor.put(Descriptor.stderr, "bench-old: " .. why .. "\n")
    return 2
  end
  local against = env["AGAINST"] or ""
  if against == "" then return refused("main has no commit it left main at: give `against`") end
  -- A whole commit id as it is, any other word as a branch, so that none is a refspec, a tag or an option.
  local want = if ChangedPaths.is_commit(against) then against else "refs/heads/" .. against end
  if want ~= against and not git({ "check-ref-format", want }, LOCAL_SECONDS).ok then
    return refused(against .. " is no branch's name nor a whole commit id")
  end
  if not git({ "fetch", "--quiet", "--no-tags", "--depth=1", "origin", want }, FETCH_SECONDS).ok then
    return refused("origin has no branch or whole commit id " .. against)
  end
  local sha = git({ "rev-parse", "--verify", "FETCH_HEAD^{commit}" }, LOCAL_SECONDS).output:match("^%x+") or ""
  if not ChangedPaths.is_commit(sha) then
    return refused("what origin gave for " .. against .. " is no commit")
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
