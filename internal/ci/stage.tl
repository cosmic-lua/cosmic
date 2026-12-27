--- Puts the pinned CI driver on a job's PATH. The cosmic-driver action (.github/actions/cosmic-driver) runs this from
--- the checkout's root, and ci.yml's `jobs` and its gate on a train run it alone, with no cache restored:
---
---     COSMIC_BOOTSTRAP_VERIFY=1 XDG_CACHE_HOME="$RUNNER_TEMP/cache" bin/cosmic-bootstrap --standalone internal/ci/stage.tl [zig-cache | gate]
---
--- bin/cosmic-bootstrap fetched and verified the pinned release into that cache, where bin/zig finds it again. This
--- writes two wrappers, two lines each, of the entry point that it prints: `cosmic-driver` runs that, and
--- `cosmic-ci <command>` runs cmd/ci/main.tl on it. Both are parts of the checkout's tree, so the
--- pin runs the driver from a copy of cmd/ci/ and internal/ci/ alone, $RUNNER_TEMP/ci-stage, made again each time
--- (internal/build/fix/pinned_ci.tl checks the same copy locally).
---
--- `zig-cache` also points the job's later steps at the caches the platform job restores.
--- `gate`, for the job that runs after every other, stages internal/ci/gate.tl and the modules of internal/ci/ it requires alone, and
--- `cosmic-ci <command>` runs that: the pin compiles all that is staged, some 6 s for the whole of internal/ci/.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record Stage
end

--- `text` as one word of a shell.
local function quoted(text: string): string
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

--- Copies the module file `name` of internal/ci/, and each one of internal/ci/ that it requires, to `to`, once.
local function stage_module(name: string, to: string)
  local target = to .. "/" .. name
  if assert(Fs.status(target)).exists then return end
  local text = assert(Fs.read("internal/ci/" .. name))
  assert(Fs.write(target, text))
  for module in text:gmatch('require%("internal%.ci%.([%l%d_]+)"%)') do
    stage_module(module .. ".tl", to)
  end
end

--- The variables that point a job's later steps at its caches, under `temp`.
local function caches(temp: string): string
  return table.concat({
    "XDG_CACHE_HOME=" .. temp .. "/cache",
    -- zig's global cache -- libc, compiler-rt and its standard library, keyed by content -- is used where
    -- actions/cache restored it, outside the checkout, as its project cache is (the seed, below).
    "COSMIC_ZIG_GLOBAL_CACHE=" .. temp .. "/zig-build/zig-global",
    -- Where leg-setup restored the zig-build cache, whose zig-cache the driver's builds use in place.
    "COSMIC_ZIG_CACHE_SEED=" .. temp .. "/zig-build",
    -- The test verdicts every checkout shares (internal/build/shared_verdicts.tl), keyed by what each test declares
    -- (internal/build/declared_key.tl), kept in a cache of their own that ci.yml restores before the leg's suites and
    -- saves after them, each leg its own, trimmed to what the run reached where it passed (internal/ci/verdicts.tl). Whether a
    -- suite stands on them is internal/ci/orchestration.tl's (`stands`): every leg does, in a push's run and a pull request's --
    -- the Linux legs sandboxed, the macOS leg keyed by declared inputs unenforced, as the tree's tool and pinned driver
    -- key every unsandboxed run -- and none in a manual or scheduled run. The portable suite stands on this file too
    -- (`suite_verdicts`).
    "COSMIC_VERDICT_CACHE=" .. temp .. "/verdicts/verdicts.db",
    -- The compiles and parses every build of the leg shares (internal/build/shared_compiles.tl), in a cache of their own
    -- that is restored before the leg's builds and saved after them, trimmed to what the run used; the fixtures, which
    -- check what a fresh tree compiles, share none (internal/ci/orchestration.tl's `fixture`), but for the self-rebuild and
    -- fixed-point cases that take back a copy of it (`seed_compiles`).
    "COSMIC_BUILD_CACHE=" .. temp .. "/build-cache/cache.db",
  }, "\n") .. "\n"
end

function Stage.main(argv: {string}): integer
  local mode = argv[1] or ""
  if argv[2] ~= nil or (mode ~= "" and mode ~= "zig-cache" and mode ~= "gate") then
    error("usage: stage.tl [zig-cache | gate]", 0)
  end
  local temp = assert(Env.get("RUNNER_TEMP"), "RUNNER_TEMP is not set")
  local found = assert(Child.run({ "/bin/sh", "bin/cosmic-bootstrap" }, { stdout = "capture", timeout_ns = Clock.minutes(10) }))
  assert(found.ok, "bin/cosmic-bootstrap names no entry point")
  local driver = (found.stdout or ""):gsub("\n$", "")
  local bin = temp .. "/bin"
  assert(Fs.mkdirs(bin))
  for _, wrapper in ipairs({ "cosmic-driver", "cosmic-ci" }) do
    local there, _ = sys.lstat(bin .. "/" .. wrapper)
    assert(there == nil, bin .. "/" .. wrapper .. " exists already")
  end
  -- The pin's project is the directory it runs in, with the links in its path resolved, and a project that holds
  -- cosmic/ is refused: so a real copy, not a link, of the driver's directories alone, at a path that does
  -- not change, since the pin keys its build directory by it.
  local stage = temp .. "/ci-stage"
  assert(Fs.remove_tree(stage))
  local program = "cmd/ci/main.tl"
  if mode == "gate" then
    program = "internal/ci/gate.tl"
    assert(Fs.mkdirs(stage .. "/internal/ci"))
    stage_module("gate.tl", stage .. "/internal/ci")
  else
    for _, name in ipairs({ "cmd", "internal" }) do
      assert(Fs.mkdirs(stage .. "/" .. name))
      assert(Fs.copy_tree(name .. "/ci", stage .. "/" .. name .. "/ci"))
    end
  end
  -- Wrappers, not links, so the path of the entry point is one a shell reads once, quoted.
  assert(Fs.write(bin .. "/cosmic-driver", "#!/bin/sh\nexec " .. quoted(driver) .. " \"$@\"\n", 0x1ed))
  assert(Fs.write(bin .. "/cosmic-ci", "#!/bin/sh\ncd " .. quoted(stage) .. " && exec " .. quoted(driver) .. " " .. program ..
      " \"$@\"\n", 0x1ed))
  assert(Fs.append((assert(Env.get("GITHUB_PATH"), "GITHUB_PATH is not set")), bin .. "\n"))
  if mode == "zig-cache" then
    assert(Fs.append((assert(Env.get("GITHUB_ENV"), "GITHUB_ENV is not set")), caches(temp)))
  end
  return 0
end

return Stage
