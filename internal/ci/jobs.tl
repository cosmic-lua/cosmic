--- Chooses the jobs for a run of ci.yml (its `jobs` job):
---
---     BASE=<commit> MACOS=<inputs.macos> cosmic-ci jobs
---
--- GITHUB_EVENT_NAME and GITHUB_REF determine the kind of run. The command writes to $GITHUB_OUTPUT:
---
--- - `platform=` and `checked=`: the JSON matrices for the `platform` and `checked` jobs. A push to main has no
---   `checked`.
--- - `join=run`: set when the run holds every share of the checked suite. The gate joins its C functions
---   (internal/ci/unentered.tl), as it does for the halves of the native suites.
--- - `products=`: the number of legs whose products the gate compares.
---
--- internal/ci/train_suites.tl chooses a train's share of the checked suites. A pull request does not run `jobs`, to
--- avoid waiting for it. Its four jobs are [`Jobs.platform`] for `pr`, written directly in ci.yml
--- (internal/build/workflows_test.tl compares them).
local ChangedPaths = require("internal.ci.changed_paths")
local StepEnv = require("internal.ci.step_env")
local Env = require("cosmic.env")
local TrainSuites = require("internal.ci.train_suites")

local record Jobs
end

--- A host the platform job runs on.
local record Leg
  name: string
  runner: string
  target: string
  --- The container image that the leg's `run` steps run in as an unprivileged `runner`
  --- (internal/ci/leg_container.tl), pinned by digest. Defined in internal/ci/images/ and built by ci-images.yml. Set
  --- to "" on macOS (no container).
  image: string
end

local UBUNTU <const> = "ghcr.io/cosmic-lua/cosmic-ci-ubuntu@sha256:a9026b713d97da96e2dc245a59aad093c03ae52f120bfefa83c2758f9c8a7e44"
local ALPINE <const> = "ghcr.io/cosmic-lua/cosmic-ci-alpine@sha256:bfb230da47e113566e34d8b6a2fa1a7f60ac8b40be4e6a3212f08fcb743e9f72"

local X86_64 <const>: Leg = { name = "linux-x86_64", runner = "ubuntu-24.04", target = "x86_64-linux-musl", image = UBUNTU }
local AARCH64 <const>: Leg = { name = "linux-aarch64", runner = "ubuntu-24.04-arm", target = "aarch64-linux-musl", image = UBUNTU }
local ALPINE_X86_64 <const>: Leg = { name = "alpine-x86_64", runner = "ubuntu-24.04", target = "x86_64-linux-musl", image = ALPINE }
local MACOS <const>: Leg = { name = "macos-aarch64", runner = "macos-15", target = "aarch64-macos", image = "" }

--- Returns one job of the platform matrix as JSON. `leg` is the host (its caches, its verdicts, COSMIC_WORKER).
--- `part` selects what the job runs: `all`, `suite` (the native suite), `check` (the format check), or `product`
--- (assemble, the regressions, a pull request's `changed-core`, and on macOS the attestation and the product).
--- `shard` (`I/N`) is the share of the native suite to run, or "" for all of it. The job is named for its leg, its part,
--- or both on macOS.
local function part_of(leg: Leg, part: string, shard: string): string
  local name = if part == "all" or part == "suite" then leg.name
    elseif leg.name == MACOS.name then leg.name .. "-" .. part
    else part end
  if shard ~= "" then name = name .. "-" .. shard:gsub("/", "of") end
  return ('{"name": "%s", "leg": "%s", "part": "%s", "shard": "%s", "runner": "%s", "target": "%s", "image": "%s"}'):format(
    name, leg.name, part, shard, leg.runner, leg.target, leg.image)
end

--- Returns a JSON matrix entry for leg `name` in find.yml (internal/ci/find.tl), with job name `job` testing `sha`. A
--- checked suite's leg is its own worker on the linux-x86_64 host, as in ci.yml's `checked`.
function Jobs.at(name: string, job: string, sha: string): string
  for _, leg in ipairs({ X86_64, AARCH64, ALPINE_X86_64 }) do
    if leg.name == name:gsub("%-checked.*$", "") then
      return ('{"name": "%s", "sha": "%s", "leg": "%s", "worker": "%s", "runner": "%s", "target": "%s", "image": "%s"}'):format(
        job, sha, leg.name, name, leg.runner, leg.target, leg.image)
    end
  end
  error("unknown Linux leg: " .. name)
end

--- Returns the platform job's matrix for a run of `kind`:
---
--- - `pr`: a pull request, with the native suite (the longest job) split into two parallel jobs.
--- - `train`: a train run, with alpine-x86_64's native suite also split into two parallel jobs.
--- - `push`: a push to main.
--- - `full`: every leg whole, with macOS's split into two parallel jobs (the scheduled run, a manual run of main, or
---   a manual run that asks for macOS).
--- - `dispatch`: any other manual run, with every leg whole except macOS.
function Jobs.platform(kind: string): string
  local jobs: mut {string} = {}
  if kind == "full" or kind == "dispatch" then
    for _, leg in ipairs({ X86_64, AARCH64, ALPINE_X86_64 }) do
      jobs[#jobs + 1] = part_of(leg, "all", "")
    end
    if kind == "full" then
      jobs[#jobs + 1] = part_of(MACOS, "suite", "")
      jobs[#jobs + 1] = part_of(MACOS, "product", "")
    end
  else
    assert(kind == "pr" or kind == "train" or kind == "push", "unknown run kind: " .. kind)
    local shares: {string} = if kind == "push" then { "" } else { "1/2", "2/2" } end
    for _, shard in ipairs(shares) do
      jobs[#jobs + 1] = part_of(X86_64, "suite", shard)
    end
    jobs[#jobs + 1] = part_of(X86_64, "check", "")
    if kind ~= "push" then jobs[#jobs + 1] = part_of(X86_64, "product", "") end
    if kind ~= "pr" then
      jobs[#jobs + 1] = part_of(AARCH64, "suite", "")
      for _, shard in ipairs(shares) do
        jobs[#jobs + 1] = part_of(ALPINE_X86_64, "suite", shard)
      end
    end
  end
  return "[" .. table.concat(jobs, ", ") .. "]"
end

--- Runs the `jobs` step using `env`, `git`, and `step` for outputs and printed lines. Returns 0 on success, or 1 if
--- it cannot determine the run's jobs.
function Jobs.choose(env: {string:string}, step: StepEnv.Step, git: ChangedPaths.Git): integer
  local event = env["GITHUB_EVENT_NAME"] or ""
  local on_main = env["GITHUB_REF"] == "refs/heads/main"
  if event == "push" then
    step.output("platform=" .. Jobs.platform(if on_main then "push" else "train" end))
    return if on_main then 0 else TrainSuites.choose(env, step, git) end
  end
  if event ~= "schedule" and event ~= "workflow_dispatch" then
    step.print("jobs: no jobs for a run on " .. event)
    return 1
  end
  local whole = event == "schedule" or on_main
  local macos = whole or env["MACOS"] == "true"
  step.output("platform=" .. Jobs.platform(if macos then "full" else "dispatch" end))
  step.output("products=" .. (if macos then "4" else "3" end))
  step.output("checked=" .. (if whole then TrainSuites.unshared() else TrainSuites.matrix(0, true) end))
  if not whole then step.output("join=run") end
  return 0
end

--- Runs `cosmic-ci jobs` in the process's environment.
function Jobs.command(_argv: {string}): integer
  local env = Env.all()
  return Jobs.choose(env, StepEnv.live(env), ChangedPaths.live_git(env))
end

return Jobs
