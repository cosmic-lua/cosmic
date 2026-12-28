--- Which of the slow suites a train runs, for internal/ci/jobs.tl, which chooses
--- every job of a run.
---
--- The checked suite (the core built with sanitizers) and the checked
--- narrowing suite run the tests the native suites run, on slower builds.
--- A train runs one of [`SHARES`] shares of each, which its
--- commits name (`Checked-share: 2/4`, [`TrainSuites.line`]). Each train
--- takes the share after the one main's newest commit names, so as many
--- trains landed one after another run every test. The daily run runs both
--- whole.
---
--- Where HEAD changed what the core is built from since BASE, its merge base
--- with main, the checked suite runs whole, every share at once, whose C
--- functions the gate joins (internal/ci/unentered.tl). `Checked-share: 2/4 wide` asks
--- for that whatever changed: a train that looks for the change that broke a
--- wide one must run what failed there. No train runs macOS.
---
--- It writes `checked=<the checked job's matrix, as JSON>`, `join=run`
--- where that holds every share of the checked suite, and
--- `alone=run` for main tested alone (internal/ci/train.tl's branch, as $GITHUB_REF
--- names it), which stands on no saved verdict, to $GITHUB_OUTPUT. Where it
--- cannot tell what changed since $BASE, the checked suite runs whole; where
--- HEAD names no share, as a train pushed with git alone, both do.
local ChangedPaths = require("internal.ci.changed_paths")
local StepEnv = require("internal.ci.step_env")

local record TrainSuites
  --- What a train runs of the slow suites, as its commits name it.
  record Share
    --- Which share of each, 0 for none named.
    number: integer
    --- Whether the checked suite runs whole.
    wide: boolean
  end
end

--- How many shares the two suites are cut in, of which a train runs one.
local SHARES <const> = 4
--- How many the checked suite is cut in where all run at once. Of four, one
--- was the last job to end in 10 of 12 trains; by those trains' times, past six the native suites would be.
local WIDE_SHARES <const> = 6

--- The line of a train's commit that names its share, without its newline.
function TrainSuites.line(share: TrainSuites.Share): string
  local number = share.number
  assert(number >= 1 and number <= SHARES, "no share " .. tostring(number))
  return "Checked-share: " .. tostring(number) .. "/" .. tostring(SHARES) .. (if share.wide then " wide" else "" end)
end

--- The share the commit message `message` names: in its last line, or in the
--- one before `Landed-from:`. A line like it further up is a pull request's own text.
function TrainSuites.named(message: string): TrainSuites.Share
  local text = message:gsub("%s+$", ""):gsub("\nLanded%-from: [^\n]*$", "")
  local share, count, wide = ("\n" .. text):match("\nChecked%-share: (%d+)/(%d+)( ?%a*)$")
  local found = math.tointeger(tonumber(share)) or 0
  if tonumber(count) ~= SHARES or found < 1 or found > SHARES or (wide ~= "" and wide ~= " wide") then
    return { number = 0, wide = false }
  end
  return { number = found, wide = wide == " wide" }
end

--- The share after `share`, not wide; the first after none.
function TrainSuites.after(share: TrainSuites.Share): TrainSuites.Share
  return { number = share.number % SHARES + 1, wide = false }
end

--- What the core is built from besides core/ (internal/build/seeded_boot_test.tl compares): a path, or a directory, which
--- ends in `/` (internal/build/seeded_boot.tl's `c_inputs`).
local CORE <const>: {string} = { "patch/", "vendor/", "build.zig", "build.zig.zon", "bin/zig.pin",
  "internal/build/aws_lc.zig", "internal/build/vendor_libs.zig", "internal/build/wasm.zig", "internal/build/patch.tl" }

--- Whether the core, on any platform, is built from `path`.
function TrainSuites.builds_core(path: string): boolean
  if path:sub(1, 5) == "core/" then
    return path:sub(-3) ~= ".tl" and path:sub(1, 12) ~= "core/native/"
  end
  for _, name in ipairs(CORE) do
    if path == name or (name:sub(-1) == "/" and path:sub(1, #name) == name) then return true end
  end
  return false
end

--- The first path HEAD changed since `base` that the core is built from, ""
--- for none; nil, and why, where git cannot say.
local function core_changed(git: ChangedPaths.Git, base: string): string?, string
  if not ChangedPaths.is_commit(base) then return nil, "no base on main" end
  if not git({ "fetch", "--quiet", "--no-tags", "--depth=1", "origin", base }, 60).ok then
    return nil, "could not fetch " .. base
  end
  local diffed = git({ "diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--" }, 60)
  if not diffed.ok then return nil, "could not list what changed since " .. base end
  for path in diffed.output:gmatch("[^%z]+") do
    if TrainSuites.builds_core(path) then return path, "" end
  end
  return "", ""
end

--- One job of ci.yml's `checked` matrix, as JSON: the share `share` of `count`, dealt by
--- test module, or, for 0, the whole suite. A share that runs `beside` the
--- others is named otherwise than one alone: internal/ci/train.tl tells by its name
--- that only a wide train runs it.
local function job(phase: string, share: integer, count: integer, beside: boolean): string
  local worker = "linux-x86_64-checked" .. (if phase == "narrowing" then "-narrowing" else "" end)
  local name, shard = worker, ""
  if share > 0 then
    shard = tostring(share) .. "/" .. tostring(count)
    name = worker .. "-" .. (if beside then tostring(share) else shard:gsub("/", "of") end)
  end
  return ('{"name": "%s", "phase": "%s", "worker": "%s", "shard": "%s"}'):format(name, phase, worker, shard)
end

--- The `checked` job's matrix for the share `share`, with every share of the
--- checked suite at once where `whole`, or not. For a share of 0 the
--- narrowing suite runs whole too, as on a manual run of a branch.
function TrainSuites.matrix(share: integer, whole: boolean): string
  local jobs: mut {string} = {}
  for _, phase in ipairs({ "checked", "narrowing" }) do
    if share == 0 or (whole and phase == "checked") then
      local count = if phase == "checked" then WIDE_SHARES else SHARES end
      for each = 1, count do
        jobs[#jobs + 1] = job(phase, each, count, true)
      end
    else
      jobs[#jobs + 1] = job(phase, share, SHARES, false)
    end
  end
  return "[" .. table.concat(jobs, ", ") .. "]"
end

--- The `checked` job's matrix of the scheduled run and a manual run of main:
--- each suite one job, whose run checks the C functions, which a share cannot.
function TrainSuites.unshared(): string
  return "[" .. job("checked", 0, 0, false) .. ", " .. job("narrowing", 0, 0, false) .. "]"
end

--- The step, in `env`, with `git` and `step`'s outputs and lines: 0, or 1
--- where git cannot read HEAD.
function TrainSuites.choose(env: {string:string}, step: StepEnv.Step, git: ChangedPaths.Git): integer
  local message = git({ "log", "-1", "--format=%B", "HEAD" }, 60)
  if not message.ok then
    step.print("jobs: git cannot read HEAD")
    return 1
  end
  local alone = (env["GITHUB_REF"] or ""):find("^refs/heads/train/main%-") ~= nil
  local core, why: string?, string = "", ""
  -- Main alone changes nothing, so git need not say so.
  if not alone then
    core, why = core_changed(git, env["BASE"] or "")
  end
  local share = TrainSuites.named(message.output)
  if core == nil then
    step.print("the whole checked suite runs: " .. why)
  elseif share.wide then
    step.print("the whole checked suite runs: HEAD asks for it")
  elseif core ~= "" then
    step.print("the whole checked suite runs: " .. core .. " changed")
  end
  local whole = share.number == 0 or share.wide or core ~= ""
  if share.number == 0 then
    step.print("HEAD names no share of the checked suites: both run whole")
  else
    step.print("this train's share of the checked suites: " .. tostring(share.number) .. " of " .. tostring(SHARES))
  end
  step.output("checked=" .. TrainSuites.matrix(share.number, whole))
  if whole then step.output("join=run") end
  if alone then
    step.print("this is main alone, which runs every test")
    step.output("alone=run")
  end
  return 0
end

return TrainSuites
