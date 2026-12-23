--- What probe-branches.yml's daily job does (`driver.tl probe-branches`):
--- it deletes the branches `claude/probe-*` that were last pushed over a
--- day ago. A thread pushes one to try a workflow on a hosted runner, and
--- a cloud session may not delete a branch itself.
---
--- It reads REPOSITORY from its environment, with the client GH_TOKEN makes.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local GithubApi = require("ci.github_api")
local Report = require("ci.report")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")
local Url = require("cosmic.url")

local record ProbeBranches
  record Context
    client: GithubApi.Client
    repository: string
    --- The time, in seconds since 1970.
    now: integer
  end
end

local PREFIX <const> = "refs/heads/claude/probe-"
local DAY <const> = 24 * 60 * 60

--- What is read of a branch, and of a push to it.
local record Target
  sha: string
end
local record Ref
  ref: string
  object: Target
end
local record Push
  timestamp: string
end
local REFS <const> = Shape.list(Shape.record_of("Ref").spec)
local PUSHES <const> = Shape.list(Shape.record_of("Push").spec)

--- Deletes each probe branch whose last push is over a day old, and says
--- which, with the commit each was at, so a person can push it back. The
--- push is what is timed, not the commit, which may be older than the
--- branch. A branch GitHub names no push of is kept. Raises, once it has
--- tried them all, where one could not be read or deleted.
function ProbeBranches.sweep(context: ProbeBranches.Context): string
  local client = context.client
  local base = "repos/" .. context.repository
  local lines: mut {string} = {}
  local failed: mut {string} = {}
  for _, page in ipairs((assert(GithubApi.pages(client, base .. "/git/matching-refs/heads/claude/probe-?per_page=100")))) do
    for _, branch in ipairs((assert(Shape.decode_into(page, REFS)))) do
      assert(branch.ref:sub(1, #PREFIX) == PREFIX, "GitHub lists " .. branch.ref .. ", which is no probe branch")
      local listing = base .. "/activity?per_page=1&ref=" .. Url.escape(branch.ref)
      local text, why = GithubApi.get(client, listing)
      if text == nil then
        failed[#failed + 1] = why
      else
        local newest = assert(Shape.decode_into(text, PUSHES))[1]
        local pushed = if newest ~= nil then Report.seconds_of(newest.timestamp) else nil end
        if pushed == nil then
          lines[#lines + 1] = "kept " .. branch.ref .. ": GitHub does not say when it was pushed"
        elseif context.now - pushed > DAY then
          local path = base .. "/git/" .. branch.ref
          local reply, trouble = GithubApi.request(client, "DELETE", path)
          if reply == nil then
            failed[#failed + 1] = trouble
          elseif reply.status ~= 204 then
            local refused = GithubApi.refused("DELETE", path, reply)
            failed[#failed + 1] = refused
          else
            lines[#lines + 1] = "deleted " .. branch.ref .. ", which was at " .. branch.object.sha
          end
        end
      end
    end
  end
  local said = table.concat(lines, "\n")
  if #failed > 0 then error(table.concat(failed, "\n") .. (if said ~= "" then "\n" .. said else "" end), 0) end
  return if said ~= "" then said else "no probe branch is over a day old" end
end

--- `driver.tl probe-branches`.
function ProbeBranches.command(argv: {string}, context?: ProbeBranches.Context): integer
  return StepEnv.run_command("probe-branches", argv, function(): string
    if context ~= nil then return ProbeBranches.sweep(context) end
    local env = Env.all()
    return ProbeBranches.sweep({ client = assert(GithubApi.live(env)),
      repository = StepEnv.required(env, "REPOSITORY"), now = Clock.now_ns() // Clock.seconds(1) })
  end)
end

return ProbeBranches
