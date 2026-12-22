--- The check of `ci/` on the pinned release that a run of `fix` or `check` over the whole of cosmic's own tree starts beside its own.
--- `ci/` is a part of the tree, which the tree's run checks as it does any other, but it runs in every CI job on the
--- release ci/cosmic-driver.pin names, from a copy of `ci/` staged outside the checkout
--- (.github/scripts/cosmic-driver.sh), since the release refuses cosmic's own tree as a project. A change in the tree
--- breaks it there: a stdlib API it uses, or a file of ci/bootstrap-files.txt the release runs standalone. So the run
--- stages `ci/` the same way and runs `check-islands` (ci/islands.tl) on the release, fetched and verified by its digest
--- the first time: it checks the bootstrap's files, and the release's own `fix --check` of the staged `ci/`.
---
--- It starts before the tree's own checks and runs beside them, with a build base of its own; [`PinnedCi.finish`] waits
--- for it. `COSMIC_BOOTSTRAP` is left out of the release's environment: it names another host in place of the pin's,
--- which is not the check.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local clock = require("internal.build.clock")
local paths = require("internal.build.paths")
local plural = require("internal.build.plural")
local sys = require("cosmic.sys")
local voice = require("internal.build.fix_voice")

local record PinnedCi
  --- The checks started, each with what it is called in a finding.
  record Started
    names: mut {string}
    handles: mut {Child.Handle}
    --- A check that could not start, in words: a finding.
    refused: mut {string}
    --- The lock on the checkout's own stage, held until the check ends, or nil.
    mut lock?: integer
    --- A stage of this run's own and the release's build directory for it, both removed when the check ends, or nil.
    mut scratch?: string
    mut scratch_build?: string
  end
end

--- How long [`PinnedCi.finish`] waits for the check, counted from when it starts to wait, not from the start: the tree's
--- own checks, beside which it runs, take up to 11 minutes cold. A cold fetch of the release and a cold build of `ci/`
--- take well under a minute.
local TIMEOUT_NS <const> = Clock.seconds(600)

--- Whether `root`, cosmic's own tree, holds the `ci/` driver this check runs.
function PinnedCi.applies(root: string): boolean
  local driver, _ = Fs.status(root .. "/ci/driver.tl")
  local bootstrap, _ = Fs.status(root .. "/bin/cosmic-bootstrap")
  return driver ~= nil and driver.exists and bootstrap ~= nil and bootstrap.exists
end

--- The build base the pinned release's check of `ci/` uses, made private (a base that others can write is refused), or nil
--- where there is none to name: inside COSMIC_BUILD_HOME where it is set, else in the user's cache.
local function pinned_base(env: {string:string}): string?
  local given = env["COSMIC_BUILD_HOME"] or ""
  local parent: string
  if given ~= "" then
    parent = given
  else
    local cache = env["XDG_CACHE_HOME"] or ""
    local home = env["HOME"] or ""
    if cache:sub(1, 1) == "/" then
      parent = cache
    elseif home:sub(1, 1) == "/" then
      parent = home .. "/.cache"
    else
      return nil
    end
  end
  local base = parent .. "/cosmic-pinned-ci"
  local made, _ = Fs.mkdirs(base, 448)
  if not made then return nil end
  return base
end

--- Where `root`'s `ci/` is staged beneath `base`: a directory of its own for each checkout, at the same path each run, since
--- the release keys its build directory by its project's path, so a run there builds on the last one's. Two runs of
--- `fix` in one checkout at once would each remove that stage under the other, so the stage's lock file, `.lock`
--- beside it, is held until the check ends: a run that finds it held stages in a fresh directory of its own, whose
--- build starts cold, and removes it when its check ends. The lock fd and that directory go in `started`.
function PinnedCi.stage_of(root: string, base: string, started: PinnedCi.Started): (string) | (nil, string)
  local stage = base .. "/stage-" .. Hash.hex_sha256(root):sub(1, 16)
  local fd, open_why = sys.open(stage .. ".lock", sys.O_RDWR | sys.O_CREAT | sys.O_NOFOLLOW, 0x180)
  if fd == nil then return nil, stage .. ".lock: " .. tostring(open_why) end
  local locked, _ = sys.flock(fd, "exclusive", 0)
  if locked then
    started.lock = fd
    return stage
  end
  local _, _ = sys.close(fd)
  local scratch, made_why = sys.mkdtemp(stage .. ".XXXXXX")
  if scratch == nil then return nil, stage .. ".XXXXXX: " .. tostring(made_why) end
  started.scratch = scratch
  local build, _ = paths.directory(scratch, { COSMIC_BUILD_HOME = base })
  started.scratch_build = build
  return scratch
end

--- Stages `root`'s `ci/` at `stage`, made afresh: `ci/` copied there, all but an `o/`.
local function staged(root: string, stage: string): (string) | (nil, string)
  local removed, remove_trouble = Fs.remove_tree(stage)
  if not removed then return nil, tostring(remove_trouble) end
  local made, make_trouble = Fs.mkdirs(stage .. "/ci", 448)
  if not made then return nil, tostring(make_trouble) end
  local names, list_trouble = Fs.list(root .. "/ci")
  if names == nil then return nil, tostring(list_trouble) end
  for _, name in ipairs(names) do
    if name ~= "o" then
      local copied, copy_trouble = Fs.copy_tree(root .. "/ci/" .. name, stage .. "/ci/" .. name)
      if not copied then return nil, tostring(copy_trouble) end
    end
  end
  return stage
end

--- Starts the check of `root .. "/ci"` on the pinned release. It mends nothing, so a mending run starts it too.
function PinnedCi.start(root: string): PinnedCi.Started
  local started: PinnedCi.Started = { names = {}, handles = {}, refused = {} }
  local name = "`check-islands` on the pinned release (ci/ staged as CI runs it)"
  local env = Env.all()
  env["COSMIC_BOOTSTRAP"] = nil
  -- Its own build base, apart from this tool's: a second tool finds a database another's writer made unreadable
  -- (internal/build/writer.tl), answers from empty ones, and fails every link, as the release did when two started together
  -- on a cold cache (queue run 45922217954).
  local base = pinned_base(env)
  if base == nil then
    started.refused[#started.refused + 1] = "ci/: " .. name .. " has no build base: set HOME or XDG_CACHE_HOME"
    return started
  end
  env["COSMIC_BUILD_HOME"] = base
  local place, place_trouble = PinnedCi.stage_of(root, base, started)
  local stage, stage_trouble: string?, string? = nil, place_trouble
  if place ~= nil then stage, stage_trouble = staged(root, place) end
  if stage == nil then
    local refusal = "ci/: could not stage ci/ for " .. name .. ": " .. tostring(stage_trouble)
    started.refused[#started.refused + 1] = refusal
    return started
  end
  -- In this process's group, so the interrupt that ends the run ends it too.
  local handle, why = Child.start({ root .. "/bin/cosmic-bootstrap", stage .. "/ci/driver.tl", "check-islands", root },
    { cwd = stage, env = env, stdout = "capture", stderr = "capture", timeout_ns = Child.FOREVER, process_group = false })
  if handle == nil then
    local refusal = "ci/: " .. name .. " did not start: " .. tostring(why)
    started.refused[#started.refused + 1] = refusal
    return started
  end
  started.names[#started.names + 1] = name
  started.handles[#started.handles + 1] = handle
  return started
end

--- How many lines of a failing check a finding shows; the rest are counted.
local SHOWN <const> = 30

--- The lines of `text`, a failing check's output, that a finding keeps: what it found, without its progress lines and the
--- links that do not resolve only because the build was refused, the other links last, at most [`SHOWN`] of them.
local function said(text: string): {string}
  local first: mut {string} = {}
  local links: mut {string} = {}
  for read in text:gmatch("[^\n]+") do
    -- The release's run speaks as `fix`, and as `check` once its pin has that verb ([`internal.build.fix_voice`]).
    local verb = read:match("^(%l+): ")
    local own = verb == "fix" or verb == "check"
    local rest = if own then read:match("^%l+: FAIL  (.*)$") else nil end
    local line = rest or read
    local noise = (rest == nil and own) or line:find("; fix that first)", 1, true) ~= nil
    if not noise then
      if line:find(": link: ", 1, true) ~= nil then
        links[#links + 1] = line
      else
        first[#first + 1] = line
      end
    end
  end
  local kept: mut {string} = {}
  local left = 0
  for _, group in ipairs({ first, links }) do
    for _, line in ipairs(group) do
      if #kept < SHOWN then kept[#kept + 1] = line else left = left + 1 end
    end
  end
  if #kept == 0 then
    kept[#kept + 1] = "(it said nothing but its progress; run it alone to see it)"
  end
  if left > 0 then
    kept[#kept + 1] = "... and " .. plural.count(left, "more line") .. "; run it alone to see them"
  end
  return kept
end

--- Waits for the check `started` and answers a finding where it failed, and the line that says it passed and how long
--- the run waited for it here. That wait is what it costs the run: it ran beside the tree's checks, and a time from its
--- start would be mostly those.
function PinnedCi.finish(started: PinnedCi.Started): {string}, {string}
  local waiting = Clock.monotonic_ns()
  local findings: mut {string} = {}
  local passed: mut {string} = {}
  for _, line in ipairs(started.refused) do
    findings[#findings + 1] = line
  end
  for i, handle in ipairs(started.handles) do
    local name = started.names[i] or "a check"
    local result, why = handle:wait(TIMEOUT_NS)
    if result == nil then
      findings[#findings + 1] = "ci/: " .. name .. " ended without a result: " .. tostring(why)
    elseif not result.ok then
      local ended = if result.timed_out then "ran past its " .. tostring(TIMEOUT_NS // 1000000000) .. " s"
        elseif result.code ~= nil then "exited " .. tostring(result.code)
        else "was ended by signal " .. tostring(result.signal) end
      local lines = said((result.stdout or "") .. "\n" .. (result.stderr or ""))
      findings[#findings + 1] = "ci/: " .. name .. " " .. ended .. ":\n  " ..
        table.concat(lines, "\n  ")
    end
  end
  local lock, scratch, scratch_build = started.lock, started.scratch, started.scratch_build
  if lock ~= nil then local _, _ = sys.close(lock) end
  if scratch ~= nil then local _, _ = Fs.remove_tree(scratch) end
  if scratch_build ~= nil then local _, _ = Fs.remove_tree(scratch_build) end
  started.lock, started.scratch, started.scratch_build = nil, nil, nil
  passed[#passed + 1] = voice.verb .. ": ci/ checked on the pinned release, staged as CI runs it, " ..
    "beside the tree's checks: the run waited " .. clock.took(waiting) .. " for it after its own"
  return findings, passed
end

return PinnedCi
