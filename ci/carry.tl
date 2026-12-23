--- What a push to main takes from the train that tested its commit.
---
--- A train's `suite` jobs upload the verdicts and compiles their runs used
--- (`carry-<leg>`). Main then moves to the very commit the train tested, so
--- every test of main's push has the key it had on the train. Its run finds
--- the train's run (`carry-find`), and its `carry` jobs save what those jobs
--- uploaded as main's newest caches before a suite starts, under the names
--- the train's jobs gave them (`carry-keys`). Main's suites, and the pull
--- requests made on that commit meanwhile, then stand on them.
---
--- A run is taken only where it is a green run of ci.yml, for a push to a
--- branch `train/`, in this repository, of the commit itself: the jobs of
--- main's push run the same code. Its gate passed, so its ref held no cache
--- of its own when the gate looked (ci/ref_caches.tl).
---
--- Without it main's suites stand only on what main saved before, as they do
--- where no train tested the commit. So a lookup that fails names no run, and
--- fails no job.
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local GithubApi = require("ci.github_api")
local Shape = require("cosmic.shape")
local StepEnv = require("ci.step_env")

local record Carry
end

--- How long the lookup may take, in seconds.
local LOOKUP_SECONDS <const> = 30

--- The repository a run's branch is in.
local record HeadRepository
  full_name: string
end

--- What is read of a run.
local record RunItem
  id: integer
  event: string
  head_branch?: string
  head_sha: string
  conclusion?: string
  head_repository?: HeadRepository
end

local record RunList
  workflow_runs: {RunItem}
end
local RUNS <const> = Shape.record_of("RunList")

--- The step that names, as its output `run`, the newest green train's run
--- of GITHUB_SHA in GITHUB_REPOSITORY. It names none, and says why, where
--- there is none or GitHub does not say. With a nil `client` it asks
--- nothing, for the reason `absent` gives. Always 0.
function Carry.find(env: {string:string}, step: StepEnv.Step, client?: GithubApi.Client, absent?: string): integer
  local sha = StepEnv.required(env, "GITHUB_SHA")
  local repository = StepEnv.required(env, "GITHUB_REPOSITORY")
  if client == nil then
    step.print("carry-find: " .. (absent or "no client") .. "; main takes nothing")
    return 0
  end
  local text, why = GithubApi.get(client, "repos/" .. repository .. "/actions/workflows/ci.yml/runs?head_sha=" .. sha ..
      "&event=push&status=success&per_page=100", LOOKUP_SECONDS)
  local listed: RunList? = nil
  if text ~= nil then
    local decoded, trouble = RUNS:decode_into(text)
    listed, why = decoded, tostring(trouble)
  end
  if listed == nil then
    step.print("carry-find: GitHub did not say which runs tested " .. sha .. " (" .. why .. "); main takes nothing")
    return 0
  end
  for _, run in ipairs(listed.workflow_runs) do
    local home = run.head_repository
    if run.head_sha == sha and run.event == "push" and run.conclusion == "success" and
        (run.head_branch or ""):sub(1, 6) == "train/" and home ~= nil and home.full_name == repository then
      step.print("carry-find: " .. tostring(run.head_branch) .. " tested " .. sha .. " in run " .. tostring(run.id))
      step.output("run=" .. tostring(run.id))
      return 0
    end
  end
  step.print("carry-find: no train tested " .. sha .. "; main takes nothing")
  return 0
end

--- `driver.tl carry-find`, in the process's environment.
function Carry.find_command(_argv: {string}): integer
  local env = Env.all()
  local client, absent = GithubApi.live(env)
  return Carry.find(env, StepEnv.live(env), client, absent)
end

--- The step that names the caches a train's job of `leg` uploaded, from the
--- `text` of its `carry-keys` file: the outputs `verdicts` and `compiles`,
--- each only where the file names a cache of that kind and leg, whose name
--- ends in the commit `sha`. Main's suites tell by that end that they stand
--- on a train's, and save none of their own (ci.yml). Always 0.
function Carry.keys(leg: string, sha: string, text: string, step: StepEnv.Step): integer
  for _, kind in ipairs({ "verdicts", "compiles" }) do
    local prefix = kind .. "-" .. leg .. "-"
    local named = ""
    for line in text:gmatch("[^\n]+") do
      if line:sub(1, #prefix) == prefix and line:sub(#prefix + 1):match("^[%x-]*%x%-(%x+)$") == sha then
        named = line
      end
    end
    if named == "" then
      step.print("carry-keys: the train's " .. leg .. " names no cache of its " .. kind)
    else
      step.output(kind .. "=" .. named)
    end
  end
  return 0
end

--- `driver.tl carry-keys LEG SHA FILE`: 1 where the train's job left no such file.
function Carry.keys_command(argv: {string}): integer
  local leg, sha, path = argv[1], argv[2], argv[3]
  if leg == nil or sha == nil or path == nil or #argv ~= 3 then
    local _, _ = Fs.put(Fs.stderr, "carry-keys: name the leg, the commit and the file the train's job wrote\n")
    return 2
  end
  local step = StepEnv.live(Env.all())
  local text, why = Fs.read(path)
  if text == nil then
    step.print("carry-keys: " .. tostring(why))
    return 1
  end
  return Carry.keys(leg, sha, text, step)
end

return Carry
