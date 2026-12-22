--- Which of the slow suites a train runs (ci.yml's `train-ref` job):
---
---     BASE=<commit> cosmic-ci train-suites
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
--- with main, the checked suite runs whole, in three shares, whose C
--- functions the gate joins (ci/unentered.tl). `Checked-share: 2/4 wide` asks
--- for that whatever changed: a train that looks for the change that broke a
--- wide one must run what failed there. No train runs macOS.
---
--- It writes `checked=<the checked job's matrix, as JSON>`, `join=run`
--- where that holds every share of the checked suite, and
--- `alone=run` for main tested alone (ci/train.tl's branch, as $GITHUB_REF
--- names it), which stands on no saved verdict, to $GITHUB_OUTPUT. Where it
--- cannot tell what changed, the checked suite runs whole; where HEAD names
--- no share, as a train pushed with git alone, it writes no `checked`, and
--- ci.yml runs both suites whole.
local ChangedPaths = require("ci.changed_paths")
local Env = require("cosmic.env")
local Github = require("ci.github")

local record TrainSuites
  --- What a train runs of the slow suites, as its commits name it.
  record Share
    --- Which share of each, 0 for none named.
    number: integer
    --- Whether the checked suite runs whole.
    wide: boolean
  end
end

--- How many shares the two suites are cut in.
local SHARES <const> = 4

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
  "internal/build/aws_lc.zig", "internal/build/patch.tl" }

--- Whether the core, on any platform, is built from `path`.
function TrainSuites.builds_core(path: string): boolean
  if path:sub(1, 5) == "core/" then return path:sub(-3) ~= ".tl" end
  for _, name in ipairs(CORE) do
    if path == name or (name:sub(-1) == "/" and path:sub(1, #name) == name) then return true end
  end
  return false
end

--- The first path HEAD changed since `base` that the core is built from, ""
--- for none; nil, and why, where git cannot say.
local function core_changed(git: ChangedPaths.Git, base: string): string?, string
  if not Github.is_commit(base) then return nil, "no base on main" end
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

--- One job of ci.yml's `checked` matrix, as JSON.
local function job(phase: string, share: integer, count: integer): string
  local worker = "linux-x86_64-checked" .. (if phase == "narrowing" then "-narrowing" else "" end)
  local name = worker .. "-" .. tostring(share) .. (if count == SHARES then "of" .. tostring(count) else "" end)
  return ('{"name": "%s", "phase": "%s", "worker": "%s", "shard": "%d/%d"}'):format(name, phase, worker, share, count)
end

--- The `checked` job's matrix for the share `share`, with the checked suite
--- `whole`, in the three shares a manual run has, or not.
function TrainSuites.matrix(share: integer, whole: boolean): string
  local jobs: mut {string} = {}
  if whole then
    for each = 1, 3 do
      jobs[#jobs + 1] = job("checked", each, 3)
    end
  else
    jobs[#jobs + 1] = job("checked", share, SHARES)
  end
  jobs[#jobs + 1] = job("narrowing", share, SHARES)
  return "[" .. table.concat(jobs, ", ") .. "]"
end

--- The step, in `env`, with `git` and `host`'s outputs and lines: 0, or 1
--- where git cannot read HEAD.
function TrainSuites.choose(env: {string:string}, host: Github.Host, git: ChangedPaths.Git): integer
  local message = git({ "log", "-1", "--format=%B", "HEAD" }, 60)
  if not message.ok then
    host.print("train-suites: git cannot read HEAD")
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
    host.print("the whole checked suite runs: " .. why)
  elseif share.wide then
    host.print("the whole checked suite runs: HEAD asks for it")
  elseif core ~= "" then
    host.print("the whole checked suite runs: " .. core .. " changed")
  end
  local whole = share.number == 0 or share.wide or core ~= ""
  if share.number == 0 then
    host.print("HEAD names no share of the checked suites: both run whole")
  else
    host.print("this train's share of the checked suites: " .. tostring(share.number) .. " of " .. tostring(SHARES))
    host.output("checked=" .. TrainSuites.matrix(share.number, whole))
  end
  if whole then host.output("join=run") end
  if alone then
    host.print("this is main alone, which runs every test")
    host.output("alone=run")
  end
  return 0
end

--- `driver.tl train-suites`, in the process's environment.
function TrainSuites.command(_argv: {string}): integer
  local env = Env.all()
  return TrainSuites.choose(env, Github.live(env), ChangedPaths.live_git(env))
end

return TrainSuites
