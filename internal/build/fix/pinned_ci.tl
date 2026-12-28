--- Runs the `internal/ci/` check on the pinned release alongside a full `fix` or `check` of cosmic's own tree. The
--- tree's own run checks `internal/ci/` like any other directory. However, every CI job runs `internal/ci/` on the
--- release named in internal/ci/cosmic-driver.pin, using a copy staged outside the checkout (internal/ci/stage.tl)
--- because that release refuses cosmic's own tree as a project. A tree change can break `internal/ci/` on that
--- release, such as a stdlib API change or a change to a file in internal/ci/bootstrap-files.txt that the release
--- runs standalone. This module stages `internal/ci/` the same way and runs `check-islands` (internal/ci/islands.tl)
--- on the pinned release, fetching and verifying the release by digest on first use. That command checks the
--- bootstrap files and runs the release's own `check` on the staged `internal/ci/`.
---
--- The check starts before the tree's own checks and runs alongside them with its own build base. [`PinnedCi.finish`]
--- waits for it. `COSMIC_BOOTSTRAP` is omitted from the release's environment because it names another host instead
--- of the pinned release.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local clock = require("internal.build.clock")
local paths = require("internal.build.paths")
local plural = require("lang.plural")
local sys = require("cosmic.sys")
local voice = require("internal.build.fix_voice")

local record PinnedCi
  --- The started checks, with each check's name for findings.
  record Started
    names: mut {string}
    handles: mut {Child.Handle}
    --- Findings for checks that could not start.
    refused: mut {string}
    --- The lock on the checkout's own stage, held until the check ends, or nil.
    mut lock?: integer
    --- A per-run stage and the release's build directory for it, both removed when the check ends, or nil.
    mut scratch?: string
    mut scratch_build?: string
  end
end

--- Maximum time [`PinnedCi.finish`] waits for the check, measured from when waiting begins rather than when the check
--- started. The tree's own checks run alongside it and can take up to 11 minutes cold, while a cold fetch of the
--- release and a cold build of `internal/ci/` take well under a minute.
local TIMEOUT_NS <const> = Clock.seconds(600)

--- Returns true if `root` (cosmic's own tree) contains the `internal/ci/` driver that this check runs.
function PinnedCi.applies(root: string): boolean
  local driver, _ = Fs.status(root .. "/cmd/ci/main.tl")
  local bootstrap, _ = Fs.status(root .. "/bin/cosmic-bootstrap")
  return driver ~= nil and driver.exists and bootstrap ~= nil and bootstrap.exists
end

--- Returns the build base for the pinned release's check of `internal/ci/`, or nil if there is no directory to put it
--- in or it cannot be made. A new base is made private (mode 0700). An existing one keeps its mode, which is not
--- checked here. Places it inside COSMIC_BUILD_HOME if set, otherwise in the user's cache.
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

--- Returns the directory beneath `base` where `root`'s `internal/ci/` is staged. Each checkout gets a fixed path
--- across runs because the release keys its build directory by project path, letting each run reuse the previous
--- build.
---
--- To prevent two concurrent `fix` runs in the same checkout from deleting each other's stage, a `.lock` file beside
--- the stage is held until the check ends. If the lock is already held, this run stages in a fresh directory of its
--- own (starting with a cold build) and removes it when the check ends. Stores the lock fd and that directory in
--- `started`.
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

--- Stages the CI driver of `root` in a fresh `stage` directory by copying `cmd/ci/` and `internal/ci/`.
local function staged(root: string, stage: string): (string) | (nil, string)
  local removed, remove_trouble = Fs.remove_tree(stage)
  if not removed then return nil, tostring(remove_trouble) end
  local made, make_trouble = Fs.mkdirs(stage, 448)
  if not made then return nil, tostring(make_trouble) end
  for _, name in ipairs({ "cmd", "internal" }) do
    local parent, parent_trouble = Fs.mkdirs(stage .. "/" .. name)
    if not parent then return nil, tostring(parent_trouble) end
    local copied, copy_trouble = Fs.copy_tree(root .. "/" .. name .. "/ci", stage .. "/" .. name .. "/ci")
    if not copied then return nil, tostring(copy_trouble) end
  end
  return stage
end

--- Starts the check of `root .. "/internal/ci"` on the pinned release. It mends nothing, so a mending run starts it too.
function PinnedCi.start(root: string): PinnedCi.Started
  local started: PinnedCi.Started = { names = {}, handles = {}, refused = {} }
  local name = "`check-islands` on the pinned release (internal/ci/ staged as CI runs it)"
  local env = Env.all()
  env["COSMIC_BOOTSTRAP"] = nil
  -- Use a build base separate from this tool's. A second tool finds a database made unreadable by another tool's
  -- writer (internal/build/writer.tl), uses empty databases, and fails every link. This happened in the release when
  -- two tools started together on a cold cache (queue run 45922217954).
  local base = pinned_base(env)
  if base == nil then
    started.refused[#started.refused + 1] = "internal/ci/: " .. name .. " has no build base: set HOME or XDG_CACHE_HOME"
    return started
  end
  env["COSMIC_BUILD_HOME"] = base
  local place, place_trouble = PinnedCi.stage_of(root, base, started)
  local stage, stage_trouble: string?, string? = nil, place_trouble
  if place ~= nil then stage, stage_trouble = staged(root, place) end
  if stage == nil then
    local refusal = "internal/ci/: could not stage internal/ci/ for " .. name .. ": " .. tostring(stage_trouble)
    started.refused[#started.refused + 1] = refusal
    return started
  end
  -- Keep the child in this process group so an interrupt that ends the run also ends the child.
  local handle, why = Child.start({ root .. "/bin/cosmic-bootstrap", stage .. "/cmd/ci/main.tl", "check-islands", root },
    { cwd = stage, env = env, stdout = "capture", stderr = "capture", timeout_ns = Child.FOREVER, process_group = false })
  if handle == nil then
    local refusal = "internal/ci/: " .. name .. " did not start: " .. tostring(why)
    started.refused[#started.refused + 1] = refusal
    return started
  end
  started.names[#started.names + 1] = name
  started.handles[#started.handles + 1] = handle
  return started
end

--- Maximum number of output lines from a failing check shown in a finding; remaining lines are counted.
local SHOWN <const> = 30

--- Returns up to [`SHOWN`] lines from a failing check's output (`text`) for a finding. Drops progress lines and link
--- errors caused only by a refused build, and places remaining link errors last.
local function said(text: string): {string}
  local first: mut {string} = {}
  local links: mut {string} = {}
  for read in text:gmatch("[^\n]+") do
    local own = read:sub(1, 7) == "check: "
    local rest = if own then read:match("^check: FAIL  (.*)$") else nil end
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

--- Waits for the check `started`. Returns a finding for each part that did not start or that failed, and the line
--- that says the check was made and how long the run waited for it here. The line is returned after a failure too, so
--- the caller decides whether to print it. Only this wait is reported, because it is what the check costs the run:
--- the check ran alongside the tree's checks, so the time from its start would mostly reflect those.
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
      findings[#findings + 1] = "internal/ci/: " .. name .. " ended without a result: " .. tostring(why)
    elseif not result.ok then
      local ended = if result.timed_out then "ran past its " .. tostring(TIMEOUT_NS // 1000000000) .. " s"
        elseif result.code ~= nil then "exited " .. tostring(result.code)
        else "was ended by signal " .. tostring(result.signal) end
      local lines = said((result.stdout or "") .. "\n" .. (result.stderr or ""))
      findings[#findings + 1] = "internal/ci/: " .. name .. " " .. ended .. ":\n  " ..
        table.concat(lines, "\n  ")
    end
  end
  local lock, scratch, scratch_build = started.lock, started.scratch, started.scratch_build
  if lock ~= nil then local _, _ = sys.close(lock) end
  if scratch ~= nil then local _, _ = Fs.remove_tree(scratch) end
  if scratch_build ~= nil then local _, _ = Fs.remove_tree(scratch_build) end
  started.lock, started.scratch, started.scratch_build = nil, nil, nil
  passed[#passed + 1] = voice.verb .. ": internal/ci/ checked on the pinned release, staged as CI runs it, " ..
    "beside the tree's checks: the run waited " .. clock.took(waiting) .. " for it after its own"
  return findings, passed
end

return PinnedCi
