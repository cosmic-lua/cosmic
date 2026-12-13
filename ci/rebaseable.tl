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
---
--- A pull request's run reads it when the branch is pushed, and main can move after that. So rebaseable.yml reads it
--- again when the pull request's auto-merge is turned on or it enters the queue, with `--refuse`: a pull request that
--- no longer replays is taken out of the queue and its auto-merge turned off (`refuse`), before the queue drops it and
--- builds again every entry behind it. Each of the two asks is told in the job's failure, whether it took or not.
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Flags = require("cosmic.flags")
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
  --- [`Rebaseable.check`], and where it raises, the pull request taken out of the merge queue and its auto-merge
  --- turned off, so that the queue never tries it; then it raises as `check` did, saying so.
  refuse: function(c: Context): string
  --- The options `driver.tl rebaseable` takes, for its dispatch.
  spec: function(): {string:boolean | Flags.Option}
  --- `driver.tl rebaseable [--refuse]`, as its dispatch parsed it; a test passes the context.
  command: function(got: Flags.Parsed, context?: Context): integer
end

--- How many times it reads a pull request GitHub has not worked out yet, and how long it waits between.
local tries <const> = 4
local pause_s <const> = 3

--- What `check` reads of `.../pulls/<number>`.
local record Pull
  node_id?: string
  state: string
  mergeable?: boolean
  rebaseable?: boolean
end
local PULL <const> = Shape.record_of("Pull")

--- What `refuse` sends, by GraphQL, one request each, so that each answers for itself: REST has no call for either.
local dequeue_mutation <const> = [[
mutation($id: ID!) {
  dequeuePullRequest(input: { id: $id }) { clientMutationId }
}]]
local disable_mutation <const> = [[
mutation($id: ID!) {
  disablePullRequestAutoMerge(input: { pullRequestId: $id }) { clientMutationId }
}]]
local record RefuseVariables
  id: string
end
local record RefuseRequest
  query: string
  variables: RefuseVariables
end

--- What the run says of the pull request, for the log; the refusal where the queue could not land it, else nil; and
--- the pull request as last read.
local function judged(c: Rebaseable.Context): string, string?, Pull?
  local trouble = "GitHub has not worked out whether it replays onto main"
  local last: Pull? = nil
  for try = 1, tries do
    if try > 1 then c.sleep(pause_s) end
    local text, why = GithubApi.get(c.client, "repos/" .. c.repository .. "/pulls/" .. c.number)
    local pull, decode_trouble: Pull?, string = nil, why
    if text ~= nil then
      local decoded, failure = PULL:decode_into(text)
      pull = decoded
      if decoded == nil then decode_trouble = tostring(failure) end
    end
    if pull ~= nil then last = pull end
    if pull == nil then
      trouble = "reading it failed: " .. decode_trouble
    elseif pull.state ~= "open" then
      return "#" .. c.number .. " is " .. pull.state .. ": nothing to check", nil, pull
    elseif pull.mergeable == false then
      return "", "#" .. c.number .. " conflicts with main: bring main in (git merge origin/main), resolve it, and " ..
        "land the result as one commit on a new branch from origin/main, as doc/contributing.md says", pull
    elseif pull.rebaseable == true then
      return "#" .. c.number .. " replays onto main, as the merge queue lands it", nil, pull
    elseif pull.rebaseable == false then
      return "", "#" .. c.number .. " does not replay onto main: the merge queue rebases each commit of the branch " ..
        "onto main, and a merge of main that resolved a conflict cannot be replayed, so the queue would drop it. " ..
        "Put the change on a new branch from origin/main as one commit (git checkout -b <new> origin/main; " ..
        "git merge --squash <branch>; git commit) and open a pull request of it", pull
    end
  end
  return "#" .. c.number .. ": " .. trouble .. "; the merge queue will tell", nil, last
end

function Rebaseable.check(c: Rebaseable.Context): string
  local said, refusal, _ = judged(c)
  if refusal ~= nil then error(refusal, 0) end
  return said
end

--- What GraphQL answered `query` for the pull request `id`: "" where it did what was asked, else why not. A pull
--- request not in the queue, or without auto-merge, answers an error too; the job says it, as it cannot tell those
--- from a refusal.
local function sent(c: Rebaseable.Context, query: string, id: string): string
  local asked: RefuseRequest = { query = query, variables = { id = id } }
  local reply, trouble = GithubApi.request(c.client, "POST", "graphql", asked)
  if reply == nil then return trouble end
  if reply.status ~= 200 then
    return "GraphQL answered " .. tostring(reply.status) .. ": " .. reply.body
  end
  if reply.body:find('"errors"', 1, true) ~= nil then
    return "GraphQL answered errors: " .. reply.body
  end
  return ""
end

function Rebaseable.refuse(c: Rebaseable.Context): string
  local said, refusal, pull = judged(c)
  if refusal == nil then return said end
  local id = if pull ~= nil then pull.node_id else nil end
  if id == nil then
    error(refusal .. ". GitHub gave no node_id, so it is left in the merge queue, its auto-merge on", 0)
  end
  local dequeued = sent(c, dequeue_mutation, id)
  local disabled = sent(c, disable_mutation, id)
  local done = if dequeued == "" then "it is out of the merge queue" else "taking it out of the merge queue failed (" ..
      dequeued .. ")" end
  done = done .. (if disabled == "" then "; its auto-merge is off" else "; turning its auto-merge off failed (" ..
      disabled .. ")" end)
  error(refusal .. ". " .. done .. ". Turn auto-merge on for the new branch's pull request", 0)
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

function Rebaseable.spec(): {string:boolean | Flags.Option}
  return {
    ["--refuse"] = { about = "take a pull request that does not replay out of the merge queue and turn its auto-merge off" },
  }
end

function Rebaseable.command(got: Flags.Parsed, given?: Rebaseable.Context): integer
  local refusing = got.set["--refuse"] == true
  return StepEnv.run_command("rebaseable", got.words, function(): string
    local c = given or context(Env.all())
    return if refusing then Rebaseable.refuse(c) else Rebaseable.check(c) end
  end)
end

return Rebaseable
