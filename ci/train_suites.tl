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
--- What HEAD changed since BASE, its merge base with main, may widen that:
---
--- - a change to what the core is built from runs the checked suite whole,
---   in three shares, whose C functions the gate joins (ci/unentered.tl);
--- - that, or a change to code for macOS, runs the macOS leg's suite too.
---
--- `Checked-share: 2/4 wide` asks for both, whatever changed: a train that
--- looks for the change that broke a wide one must run what failed there.
---
--- It writes `checked=<the checked job's matrix, as JSON>`, `join=run`
--- where that holds every share of the checked suite, `macos=run`, and
--- `alone=run` for main tested alone (ci/train.tl's branch, as $GITHUB_REF
--- names it), which stands on no saved verdict, to $GITHUB_OUTPUT. Where it cannot tell what changed, everything runs; where
--- HEAD names no share, as a train pushed with git alone, it writes no
--- `checked`, and ci.yml runs both suites whole.
local ChangedPaths = require("ci.changed_paths")
local Env = require("cosmic.env")
local Github = require("ci.github")

local record TrainSuites
  --- What a train runs of the slow suites, as its commits name it.
  record Share
    --- Which share of each, 0 for none named.
    number: integer
    --- Whether the checked suite runs whole, and macOS's too.
    wide: boolean
  end
  --- What a train's change asks for.
  record Reach
    --- The first path that reaches the core's build, "" for none.
    core: string
    --- The first path of code for macOS, "" for none.
    macos: string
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

--- What names macOS in code, as git's extended regular expression, and not
--- the word in a comment. Any match in a changed file counts, near the
--- change or not: it costs one macOS job, and a miss waits for the daily run.
local NAMES_MACOS <const> = "__APPLE__|on_macos|\"macos\"|[Dd]arwin[)*\"_]|_darwin|aarch64-macos|[Ss]eatbelt|sandbox-exec|codesign"
--- The test modules whose code under test takes a path only macOS takes, one a line.
local MACOS_TESTS <const> = "ci/darwin-tests.txt"
--- Not vendored code (all of it reaches the core), the workflows, or prose.
local NOT_CODE <const>: {string} = { ".", ":(exclude)vendor", ":(exclude).github", ":(exclude)*.md" }
--- The same in a path's own name.
local function named_for_macos(path: string): boolean
  local lower = path:lower()
  return path:sub(-3) ~= ".md" and
    (lower:find("darwin", 1, true) ~= nil or lower:find("macos", 1, true) ~= nil or lower:find("seatbelt", 1, true) ~= nil)
end

--- The files of the commit `rev` that are code for macOS: whose text names
--- it, or which [`MACOS_TESTS`] lists. Nil where git cannot say: some always
--- do, so a search that finds none has failed.
local function naming_macos(git: ChangedPaths.Git, rev: string): {string:boolean}?
  local argv: mut {string} = { "grep", "-l", "-z", "-I", "--full-name", "-E", "-e", NAMES_MACOS, rev, "--" }
  for _, pathspec in ipairs(NOT_CODE) do
    argv[#argv + 1] = pathspec
  end
  local ran = git(argv, 60)
  if not ran.ok then return nil end
  local found: mut {string:boolean} = {}
  for line in ran.output:gmatch("[^%z]+") do
    -- Each path follows the commit and a colon.
    found[line:sub(#rev + 2)] = true
  end
  local listed = git({ "show", rev .. ":" .. MACOS_TESTS }, 60)
  if not listed.ok then return nil end
  for line in listed.output:gmatch("[^\n]+") do
    found[line] = true
  end
  return found
end

--- What HEAD's change since `base` reaches; nil, and why, where git cannot say.
local function reached(git: ChangedPaths.Git, base: string): TrainSuites.Reach?, string
  if not Github.is_commit(base) then return nil, "no base on main" end
  if not git({ "fetch", "--quiet", "--no-tags", "--depth=1", "origin", base }, 60).ok then
    return nil, "could not fetch " .. base
  end
  local diffed = git({ "diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--" }, 60)
  if not diffed.ok then return nil, "could not list what changed since " .. base end
  local before, now = naming_macos(git, base), naming_macos(git, "HEAD")
  if before == nil or now == nil then return nil, "could not search for macOS code" end
  local core, macos = "", ""
  for path in diffed.output:gmatch("[^%z]+") do
    if core == "" and TrainSuites.builds_core(path) then core = path end
    if macos == "" and (before[path] == true or now[path] == true or named_for_macos(path)) then
      macos = path
    end
  end
  return { core = core, macos = if macos == "" then core else macos end }, ""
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
  local reach, why: TrainSuites.Reach?, string = { core = "", macos = "" }, ""
  -- Main alone changes nothing, so git need not say so.
  if not alone then
    reach, why = reached(git, env["BASE"] or "")
  end
  local share = TrainSuites.named(message.output)
  if reach == nil then
    host.print("the whole checked suite and macOS run: " .. why)
  elseif share.wide then
    host.print("the whole checked suite and macOS run: HEAD asks for them")
  elseif reach.core ~= "" then
    host.print("the whole checked suite and macOS run: " .. reach.core .. " changed")
  elseif reach.macos ~= "" then
    host.print("macOS runs: " .. reach.macos .. " changed")
  end
  if share.number == 0 then
    host.print("HEAD names no share of the checked suites: both run whole")
  else
    host.print("this train's share of the checked suites: " .. tostring(share.number) .. " of " .. tostring(SHARES))
  end
  local wide = share.wide or reach == nil or reach.core ~= ""
  local whole = share.number == 0 or wide
  if share.number ~= 0 then host.output("checked=" .. TrainSuites.matrix(share.number, whole)) end
  if whole then host.output("join=run") end
  if wide or (reach ~= nil and reach.macos ~= "") then host.output("macos=run") end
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
