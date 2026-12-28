--- Which jobs a run of ci.yml has (its `jobs` job):
---
---     BASE=<commit> MACOS=<inputs.macos> cosmic-ci jobs
---
--- GITHUB_EVENT_NAME and GITHUB_REF name the kind of run. It writes to
--- $GITHUB_OUTPUT:
---
--- - `platform=` and `checked=`, the matrices of the jobs of those names, as
---   JSON. Main's push has no `checked`.
--- - `join=run` where the run holds every share of the checked suite, whose
---   C functions the gate joins (internal/ci/unentered.tl), as it does those of the
---   native suites' halves.
--- - `products=`, how many whole legs' products the gate compares.
---
--- A train's share of the checked suites is internal/ci/train_suites.tl's. A pull
--- request runs no `jobs`, which it would wait for: its four jobs are
--- [`Jobs.platform`]'s `pr`, which ci.yml spells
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
  --- The container its `run` steps run in as an unprivileged `runner`
  --- (internal/ci/leg_container.tl), pinned by digest: internal/ci/images/, which
  --- ci-images.yml builds. "" for none, on macOS.
  image: string
end

local UBUNTU <const> = "ghcr.io/cosmic-lua/cosmic-ci-ubuntu@sha256:947fe8ea3f96e963d1e922113e55324276db1d6a92908d8c79094f29a23c8d4a"
local ALPINE <const> = "ghcr.io/cosmic-lua/cosmic-ci-alpine@sha256:bfb230da47e113566e34d8b6a2fa1a7f60ac8b40be4e6a3212f08fcb743e9f72"

local X86_64 <const>: Leg = { name = "linux-x86_64", runner = "ubuntu-24.04", target = "x86_64-linux-musl", image = UBUNTU }
local AARCH64 <const>: Leg = { name = "linux-aarch64", runner = "ubuntu-24.04-arm", target = "aarch64-linux-musl", image = UBUNTU }
local ALPINE_X86_64 <const>: Leg = { name = "alpine-x86_64", runner = "ubuntu-24.04", target = "x86_64-linux-musl", image = ALPINE }
local MACOS <const>: Leg = { name = "macos-aarch64", runner = "macos-15", target = "aarch64-macos", image = "" }

--- One job of the platform matrix, as JSON. `leg` is the host it is (its
--- caches, its verdicts, COSMIC_WORKER), `part` what of the leg it runs:
--- `all`, `suite` (the native suite), `check` (the format check) or `product` (assemble and the regressions, and a pull request's
--- `changed-core`), `shard` (`I/N`) the share of the native suite it runs, "" for all of it.
local function part_of(leg: Leg, part: string, shard: string): string
  local name = if part == "all" or part == "suite" then leg.name else part end
  if shard ~= "" then name = name .. "-" .. shard:gsub("/", "of") end
  return ('{"name": "%s", "leg": "%s", "part": "%s", "shard": "%s", "runner": "%s", "target": "%s", "image": "%s"}'):format(
    name, leg.name, part, shard, leg.runner, leg.target, leg.image)
end

--- The entry of a job of the leg `name` in find.yml's matrix (internal/ci/find.tl), as JSON: its name is `job`, and it tests
--- `sha`. A checked suite's leg is a worker of its own on linux-x86_64's host, as in ci.yml's `checked`.
function Jobs.at(name: string, job: string, sha: string): string
  for _, leg in ipairs({ X86_64, AARCH64, ALPINE_X86_64 }) do
    if leg.name == name:gsub("%-checked.*$", "") then
      return ('{"name": "%s", "sha": "%s", "leg": "%s", "worker": "%s", "runner": "%s", "target": "%s", "image": "%s"}'):format(
        job, sha, leg.name, name, leg.runner, leg.target, leg.image)
    end
  end
  error("unknown Linux leg: " .. name)
end

--- The platform job's matrix on a run of `kind`: a pull request's (`pr`), whose
--- native suite, the longest job, is two at once, a
--- `train`'s, where alpine-x86_64's is too, main's `push`, every leg whole (`full`: the scheduled run, a
--- manual run of main and one that asks for macOS), or another manual run
--- (`dispatch`), which leaves macOS out.
function Jobs.platform(kind: string): string
  local jobs: mut {string} = {}
  if kind == "full" or kind == "dispatch" then
    for _, leg in ipairs({ X86_64, AARCH64, ALPINE_X86_64 }) do
      jobs[#jobs + 1] = part_of(leg, "all", "")
    end
    if kind == "full" then jobs[#jobs + 1] = part_of(MACOS, "all", "") end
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

--- The step, in `env`, with `git` and `step`'s outputs and lines: 0, or 1
--- where it cannot tell the run's jobs.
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

--- `cosmic-ci jobs`, in the process's environment.
function Jobs.command(_argv: {string}): integer
  local env = Env.all()
  return Jobs.choose(env, StepEnv.live(env), ChangedPaths.live_git(env))
end

return Jobs
