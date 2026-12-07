--- Fails a pull request's run of ci where the merge queue could not land its branch (`driver.tl rebaseable`). The queue
--- merges by rebase: it replays each commit of the branch onto main. A branch that merged main and resolved a conflict
--- in that merge holds a commit the replay cannot make, so the queue drops the entry (MERGE_CONFLICT) although GitHub
--- calls the pull request mergeable. GitHub works out whether the replay applies (the pull request's `rebaseable`); this
--- reads it, so the failure shows on the pull request and not in the queue.
---
--- GitHub works it out in the background, after a push or a read asks for it: where it says nothing yet (null), or the
--- read fails, it reads again, `tries` times in all, `pause_s` seconds apart, and then lets the run go on, saying so:
--- the queue still judges the branch, so a check that cannot be made fails nothing. A pull request in conflict with main
--- (`mergeable` false) is not rebaseable either; it is told apart, as it needs a merge, not a new branch. It reads the
--- pull request from REPOSITORY and NUMBER, with the client GH_TOKEN makes.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local GithubApi = require("ci.github_api")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record Rebaseable
  --- The pull request a run checks, and how it waits.
  record Context
    client: GithubApi.Client
    repository: string
    number: string
    --- Waits `seconds`; a test passes one that only counts.
    sleep: function(seconds: integer)
  end
  --- What the run says of the pull request, for the log; raises where the queue could not land it.
  check: function(c: Context): string
  --- `driver.tl rebaseable`; a test passes the context.
  command: function(argv: {string}, context?: Context): integer
end

--- How many times it reads a pull request GitHub has not worked out yet, and how long it waits between.
local tries <const> = 4
local pause_s <const> = 3

--- What `check` reads of `.../pulls/<number>`.
local record Pull
  state: string
  mergeable?: boolean
  rebaseable?: boolean
end
local PULL <const> = Shape.record_of("Pull")

function Rebaseable.check(c: Rebaseable.Context): string
  local trouble = "GitHub has not worked out whether it replays onto main"
  for try = 1, tries do
    if try > 1 then c.sleep(pause_s) end
    local text, why = GithubApi.get(c.client, "repos/" .. c.repository .. "/pulls/" .. c.number)
    local pull, decode_trouble: Pull?, string = nil, why
    if text ~= nil then
      local decoded, failure = PULL:decode_into(text)
      pull = decoded
      if decoded == nil then decode_trouble = tostring(failure) end
    end
    if pull == nil then
      trouble = "reading it failed: " .. decode_trouble
    elseif pull.state ~= "open" then
      return "#" .. c.number .. " is " .. pull.state .. ": nothing to check"
    elseif pull.mergeable == false then
      error("#" .. c.number .. " conflicts with main: bring main in (git merge origin/main), resolve it, and land " ..
          "the result as one commit on a new branch from origin/main, as doc/contributing.md says")
    elseif pull.rebaseable == true then
      return "#" .. c.number .. " replays onto main, as the merge queue lands it"
    elseif pull.rebaseable == false then
      error("#" .. c.number .. " does not replay onto main: the merge queue rebases each commit of the branch onto " ..
          "main, and a merge of main that resolved a conflict cannot be replayed, so the queue would drop it. " ..
          "Put the change on a new branch from origin/main as one commit (git checkout -b <new> origin/main; " ..
          "git merge --squash <branch>; git commit) and open a pull request of it")
    end
  end
  return "#" .. c.number .. ": " .. trouble .. "; the merge queue will tell"
end

--- The context the job's environment `env` gives.
local function context(env: {string:string}): Rebaseable.Context
  return {
    client = assert(GithubApi.live(env)),
    repository = StepEnv.required(env, "REPOSITORY"),
    number = StepEnv.required(env, "NUMBER"),
    sleep = function(seconds: integer)
      local _, _ = Clock.sleep(Clock.seconds(seconds))
    end,
  }
end

function Rebaseable.command(argv: {string}, given?: Rebaseable.Context): integer
  return StepEnv.run_command("rebaseable", argv, function(): string
    return Rebaseable.check(given or context(Env.all()))
  end)
end

return Rebaseable
