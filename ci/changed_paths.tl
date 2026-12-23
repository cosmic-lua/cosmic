--- The paths a pull request or a train changed since its
--- base on main, for its format check (ci.yml's platform leg on
--- linux-x86_64), which lays out only those and makes every check spanning
--- files over the whole tree (`cosmic check --changed`, through
--- ci's orchestration):
---
---     BASE=<commit> OUT=<file> cosmic-ci changed-paths
---
--- BASE is the tree's merge base with main (`ceilings-base`), whose tree the
--- train held to the check, as one holds every commit main moves to. `changed-paths` fetches that one
--- commit into the checkout (from origin, with the credentials
--- actions/checkout keeps), writes every path HEAD adds, changes or
--- removes since it to OUT, one a line, and `paths=<OUT>` to
--- $GITHUB_OUTPUT (standard output, for a run by hand). It also writes
--- `product=run` where a path is one that assemble and the regressions run
--- on (`product_paths`), or where it lists none: a pull request then runs
--- them. Where it cannot
--- -- no base, a fetch or a diff that fails, a path holding a line break,
--- more than LIMIT paths (400, past which the whole tree's check costs
--- about as much) -- it writes no paths, and the check covers the whole
--- tree. The fetch is cut off after FETCH_SECONDS (60, 0 for no limit). Past a missing
--- OUT or a LIMIT or FETCH_SECONDS that is no whole number, which fail
--- the step, it returns 0: a list not made costs time, never a result.
---
--- It runs the host's own `git`, through a [`ChangedPaths.Git`] a test
--- replaces with a recording of git's output (testdata/changed_paths, made
--- again by its record.sh).
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local String = require("cosmic.string")
local Proc = require("cosmic.proc")
local StepEnv = require("ci.step_env")

local record ChangedPaths
  --- What a run of git came to: whether it exited 0, and what it wrote to standard output.
  record Ran
    ok: boolean
    output: string
  end
  --- Runs `git` with `argv`, ended after `seconds` (never for 0), and returns whether it
  --- exited 0 and what it wrote to standard output. Where git cannot run,
  --- or runs out of time, it returns false.
  type Git = function(argv: {string}, seconds: integer): Ran
  --- [`ChangedPaths.Git`] for the host's `git`, found on `env`'s PATH,
  --- run in `env`.
  live_git: function(env: {string:string}): Git
  --- Whether `text` is a whole commit id.
  is_commit: function(text: string): boolean
  --- The step, in `env`, with `git` and `step`'s outputs and lines.
  changed_paths: function(env: {string:string}, step: StepEnv.Step, git: Git): integer
  --- The first of `listed`'s paths (each ended by a NUL) that assemble
  --- and the regressions run on, or nil where none is.
  reaching_product: function(listed: string): string?
  --- `driver.tl changed-paths`, in the process's environment.
  command: function(argv: {string}): integer
end

local whole <const> = StepEnv.whole

-- What assemble and the regressions run on that a pull request's other
-- steps hold too little of: the pinned driver, the fixtures, and what
-- sets them up. A path named here, or one under a directory named (ending
-- in `/`). Not the rest of the tree, which a train's `product` job
-- covers.
local product_paths <const>: {string} = {
  "ci/cosmic-driver.pin", ".github/workflows/ci.yml", "ci/jobs.tl", "ci/fixtures/", "ci/testdata/portable/", "ci/fixture.tl", "ci/orchestration.tl",
  "ci/artifact_row.tl", "ci/launch.tl", "ci/launcher_fixture.tl", "ci/launcher_setup.tl", "ci/product_setup.tl",
  "ci/runtime_setup.tl", "test/portable/", "bin/cosmic-bootstrap", "bin/zig", "bin/zig.pin", "build.zig",
  "internal/build/aws_lc.zig", "internal/build/vendor_libs.zig",
}

function ChangedPaths.is_commit(text: string): boolean
  return #text == 40 and text:match("^[0-9a-f]+$") ~= nil
end

function ChangedPaths.reaching_product(listed: string): string?
  for path in listed:gmatch("[^%z]+") do
    for _, name in ipairs(product_paths) do
      if path == name or (name:sub(-1) == "/" and path:sub(1, #name) == name) then return path end
    end
  end
  return nil
end

-- No test runs this, since no test runs the system's git: the tests hold
-- the argv through a recorded git, and finding git, the time limit and a
-- failed run read as false are met only in CI, where any of them going
-- wrong reads as the whole tree rather than a wrong list.
function ChangedPaths.live_git(env: {string:string}): ChangedPaths.Git
  local git, _ = Proc.find("git", env["PATH"] or "")
  return function(argv: {string}, seconds: integer): ChangedPaths.Ran
    if git == nil then return { ok = false, output = "" } end
    local words: mut {string} = { git }
    for _, word in ipairs(argv) do
      words[#words + 1] = word
    end
    local timeout_ns: integer? = nil
    if seconds > 0 then timeout_ns = Clock.seconds(seconds) end
    -- The driver runs from a staged copy of ci/, which is no repository: git runs in the checkout.
    local workspace = env["GITHUB_WORKSPACE"]
    local result, _ = Child.run(words, { env = env, stdin = "null", stdout = "capture",
      cwd = if workspace ~= nil and workspace ~= "" then workspace else nil end,
      timeout_ns = timeout_ns or Child.FOREVER })
    if result == nil or not result.ok then return { ok = false, output = "" } end
    return { ok = true, output = result.stdout or "" }
  end
end

function ChangedPaths.changed_paths(env: {string:string}, step: StepEnv.Step, git: ChangedPaths.Git): integer
  local out = env["OUT"]
  if out == nil or out == "" then
    local _, _ = Fs.put(Fs.stderr, "changed-paths: OUT names the file to write the paths to\n")
    return 2
  end
  -- A stale list must not outlive a refusal: a later step reads OUT.
  local _, _ = Fs.remove(out)
  local function whole_tree(reason: string): integer
    step.output("product=run")
    step.print("the format check covers the whole tree: " .. reason)
    return 0
  end
  local limit, why = whole(env, "LIMIT", 400)
  local wait: integer?
  if limit ~= nil then wait, why = whole(env, "FETCH_SECONDS", 60) end
  if limit == nil or wait == nil then
    local _, _ = Fs.put(Fs.stderr, "changed-paths: " .. why .. "\n")
    return 2
  end
  local base = env["BASE"] or ""
  if not ChangedPaths.is_commit(base) then return whole_tree("no base on main") end
  if not git({ "fetch", "--quiet", "--no-tags", "--depth=1", "origin", base }, wait).ok then
    return whole_tree("could not fetch " .. base)
  end
  local diffed = git({ "diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--" }, 0)
  if not diffed.ok then return whole_tree("could not list what changed since " .. base) end
  local listed = diffed.output
  -- One NUL ends each path, so a path holding a line break is one line
  -- too many.
  if listed:find("\n", 1, true) then return whole_tree("a path changed holds a line break") end
  local _, paths = listed:gsub("\0", "\n")
  if paths > limit then
    return whole_tree(String.counted(paths, "path") .. " changed, more than " .. tostring(limit))
  end
  local written, _ = Fs.write(out, (listed:gsub("\0", "\n")))
  if not written then
    return whole_tree("could not write " .. out)
  end
  step.output("paths=" .. out)
  step.print("the format check lays out the " .. String.counted(paths, "path") .. " changed since " .. base)
  local reached = ChangedPaths.reaching_product(listed)
  if reached ~= nil then
    step.output("product=run")
    step.print("a pull request runs assemble and the regressions: " .. reached .. " changed")
  end
  return 0
end

function ChangedPaths.command(_argv: {string}): integer
  local env = Env.all()
  return ChangedPaths.changed_paths(env, StepEnv.live(env), ChangedPaths.live_git(env))
end

return ChangedPaths
