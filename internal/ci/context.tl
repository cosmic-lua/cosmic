local Descriptor = require("internal.ci.descriptor")
local Fs = require("cosmic.fs")
local Seams = require("internal.ci.seams")
local StepEnv = require("internal.ci.step_env")
local State = require("internal.ci.state")

-- Every driver subcommand reads its context from the environment, not from
-- positional arguments: the workflow sets GITHUB_WORKSPACE, RUNNER_TEMP
-- and COSMIC_WORKER once per job (TARGET once per `platform` job), rather
-- than on every step.
local record Context
  --- The driver's own directory ([`Context.directory`]).
  state: string
  root: string
  worker: string
  work: string
  products: string
  --- Environment variable names accepted by [`Context.variable`], [`Context.given`] and [`Context.required`], so a
  --- misspelt name is a checker error. These belong to the driver rather than [`Env.Name`], because [`Env.Name`]
  --- comes from the pinned release's library and only gains new names when the pin moves.
  enum Variable
    --- "skip" leaves the checked suite to another leg.
    "COSMIC_CI_CHECKED_SUITE"
    --- "skip" leaves the fixed-point regression out.
    "COSMIC_CI_FIXED_POINT"
    --- "skip" leaves the portable suite out of the `portable` phase.
    "COSMIC_CI_PORTABLE_SUITE"
    --- "skip" leaves the layout check to another job.
    "COSMIC_CI_FORMAT"
    --- The file that lists the paths the layout check is narrowed to.
    "COSMIC_CI_FORMAT_CHANGED"
    --- The test modules `platform named-suite` runs, with spaces between.
    "COSMIC_CI_NAMED_TESTS"
    --- "1" keys a leg's unsandboxed workers by what their tests declare.
    "COSMIC_CI_DECLARED_KEYS"
    --- The run's event, as its suites take it (internal.ci.orchestration's `stands`).
    "COSMIC_CI_EVENT"
    --- How many legs' products the provenance join expects.
    "COSMIC_CI_PRODUCTS"
    --- "1" makes an unheld sandbox a failure.
    "COSMIC_CI_REQUIRE_SANDBOX"
    --- "skip" leaves out the product's boot of the tree.
    "COSMIC_CI_SELF_BOOT"
    --- `I/N`, the share of its suite this job runs, "" for all of it.
    "COSMIC_CI_SHARD"
    --- The directories whose tests the native suite is, with spaces between; "" for every test.
    "COSMIC_CI_SUITE_DIRECTORIES"
    --- For the driver's own tests: "true" fails the replay of a log.
    "COSMIC_CI_SELFTEST_REPLAY_FAILURE"
    --- Arguments `platform named-suite` passes to `cosmic test`, separated by spaces, if COSMIC_CI_NAMED_TESTS names
    --- nothing.
    "COSMIC_CI_TEST_WORDS"
    --- The project cache that a local run copies from.
    "COSMIC_ZIG_CACHE_FROM"
    --- The directory CI restored zig's project cache under.
    "COSMIC_ZIG_CACHE_SEED"
    --- zig's global cache.
    "COSMIC_ZIG_GLOBAL_CACHE"
    --- The name of the leg, or of the job if it is not a leg.
    "COSMIC_WORKER"
    "GITHUB_SHA"
    "GITHUB_WORKSPACE"
    "RUNNER_TEMP"
    --- The zig target a platform job builds.
    "TARGET"
  end
end

--- Returns the environment variable `name`, or nil if it is unset or empty.
function Context.variable(name: Context.Variable): string?
  local value = Seams.calls().env_get(name)
  if value == "" then return nil end
  return value
end

--- Returns variable `name` from the environment table `env`, or nil if it is unset or empty.
function Context.given(env: {string:string}, name: Context.Variable): string?
  local value = env[name]
  if value == "" then return nil end
  return value
end

--- Returns the environment variable `name`. Raises if `name` is unset or empty.
function Context.required(name: Context.Variable): string
  local value = Context.variable(name)
  assert(value ~= nil, "missing required environment variable: " .. name)
  return value
end
local required = Context.required

-- All driver state lives under $RUNNER_TEMP/cosmic-ci/: what its commands
-- said, the platform work directory, and the provenance products
-- directory. `read` resolves the scratch directory as an external path
-- (outside the candidate, symlinks rejected) before creating anything
-- there, so a RUNNER_TEMP inside the candidate is refused without leaving
-- anything behind. The parent it checks against is RUNNER_TEMP itself,
-- which always exists in CI.
function Context.directory(): string
  return required("RUNNER_TEMP") .. "/cosmic-ci"
end

function Context.read(): Context
  -- Resolved, not asserted canonical: the workspace is the runner's own
  -- path, and the self-check's scratch sits behind a symlink on macOS.
  local root = State.canonical_directory(required("GITHUB_WORKSPACE"))
  local agents_exists = assert(Fs.status(root .. "/AGENTS.md")).exists
  assert(agents_exists, "GITHUB_WORKSPACE is not a candidate checkout root")
  local state = State.external_path(Context.directory(), root)
  assert(Fs.mkdirs(state))
  return {
    state = state,
    root = root,
    worker = required("COSMIC_WORKER"),
    work = State.external_path(state .. "/platform", root),
    products = state .. "/products",
  }
end

function Context.target(): string
  return required("TARGET")
end

--- Appends `text` to the run's summary page ([`StepEnv.summary`]), or writes `text` to stdout if the step has no
--- summary page. Returns true if `text` went to the summary page.
function Context.summarize(text: string): boolean
  local seams = Seams.calls()
  local paged = true
  local env: {string:string} = { GITHUB_STEP_SUMMARY = seams.env_get("GITHUB_STEP_SUMMARY") or "" }
  assert(StepEnv.summary(env, text, function(unpaged: string)
    paged = false
    assert(seams.fs_put(Descriptor.stdout, unpaged))
  end))
  return paged
end

return Context
