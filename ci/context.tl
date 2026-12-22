local Fs = require("cosmic.fs")
local Seams = require("ci.seams")
local StepEnv = require("ci.step_env")
local State = require("ci.state")

-- Every driver subcommand reads its context from the environment, not from
-- positional arguments: the workflow sets GITHUB_WORKSPACE, GITHUB_RUN_ID,
-- GITHUB_RUN_ATTEMPT, RUNNER_TEMP and COSMIC_WORKER once per job (TARGET
-- once per `platform` job), rather than on every step.
local record Context
  db: string
  root: string
  run: string
  attempt: string
  worker: string
  work: string
  products: string
  --- The variables [`Context.variable`], [`Context.given`] and
  --- [`Context.required`] take by name, so that a misspelt one is a checker
  --- error. They are the driver's, not
  --- [`Env.Name`]'s: that enum is the library's, and the driver runs on the
  --- pinned release's, which holds a name added there only once the pin moves.
  enum Variable
    --- `I/N`, the share of the checked suite this job runs.
    "COSMIC_CI_CHECKED_SHARD"
    --- "skip" leaves the checked suite to another leg.
    "COSMIC_CI_CHECKED_SUITE"
    --- "skip" leaves the fixed-point regression out.
    "COSMIC_CI_FIXED_POINT"
    --- "skip" leaves the layout check to another job.
    "COSMIC_CI_FORMAT"
    --- The file that lists the paths the layout check is narrowed to.
    "COSMIC_CI_FORMAT_CHANGED"
    --- The test modules `platform named-suite` runs, with spaces between.
    "COSMIC_CI_NAMED_TESTS"
    --- `I/N`, the share of the checked narrowing run this job runs.
    "COSMIC_CI_NARROWING_SHARD"
    --- "skip" leaves out the suite on the portable artifact.
    "COSMIC_CI_PORTABLE_SUITE"
    --- "1" keys a leg's unsandboxed workers by what their tests declare.
    "COSMIC_CI_DECLARED_KEYS"
    --- The run's event, as its suites take it (ci.orchestration's `stands`).
    "COSMIC_CI_EVENT"
    --- "run" gives the fixtures lanes of their own.
    "COSMIC_CI_FIXTURE_BUDGET"
    --- How many legs' products the provenance join expects.
    "COSMIC_CI_PRODUCTS"
    --- "1" makes an unheld sandbox a failure.
    "COSMIC_CI_REQUIRE_SANDBOX"
    --- "skip" leaves out the product's boot of the tree.
    "COSMIC_CI_SELF_BOOT"
    --- For the driver's own tests: "true" fails the replay of a log.
    "COSMIC_CI_SELFTEST_REPLAY_FAILURE"
    --- What `platform named-suite` gives `cosmic test`, with spaces between, where COSMIC_CI_NAMED_TESTS names nothing.
    "COSMIC_CI_TEST_WORDS"
    --- The project cache a local run's is copied from.
    "COSMIC_ZIG_CACHE_FROM"
    --- The directory CI restored zig's project cache under.
    "COSMIC_ZIG_CACHE_SEED"
    --- zig's global cache.
    "COSMIC_ZIG_GLOBAL_CACHE"
    --- The name of the leg, or of the job that is no leg.
    "COSMIC_WORKER"
    "GITHUB_RUN_ATTEMPT"
    "GITHUB_RUN_ID"
    "GITHUB_SHA"
    "GITHUB_WORKSPACE"
    "RUNNER_TEMP"
    --- The zig target a platform job builds.
    "TARGET"
  end
end

--- The environment variable `name`, or nil when it is unset or empty.
function Context.variable(name: Context.Variable): string?
  local value = Seams.calls().env_get(name)
  if value == "" then return nil end
  return value
end

--- The variable `name` of `env`, an environment held as a table, or nil when it is unset or empty.
function Context.given(env: {string:string}, name: Context.Variable): string?
  local value = env[name]
  if value == "" then return nil end
  return value
end

--- The environment variable `name`, which must be set and not empty.
function Context.required(name: Context.Variable): string
  local value = Context.variable(name)
  assert(value ~= nil, "missing required environment variable: " .. name)
  return value
end
local required = Context.required

-- All driver state lives under $RUNNER_TEMP/cosmic-ci/: the operations
-- database, the platform work directory, and the provenance products
-- directory. `read` resolves the scratch directory as an external path
-- (outside the candidate, symlinks rejected) before creating anything
-- there, so a RUNNER_TEMP inside the candidate is refused without leaving
-- anything behind. The parent it checks against is RUNNER_TEMP itself,
-- which always exists in CI.
local function scratch_path(): string
  return required("RUNNER_TEMP") .. "/cosmic-ci"
end

function Context.read(): Context
  -- Resolved, not asserted canonical: the workspace is the runner's own
  -- path, and the self-check's scratch sits behind a symlink on macOS.
  local root = State.canonical_directory(required("GITHUB_WORKSPACE"))
  local agents_exists = assert(Fs.status(root .. "/AGENTS.md")).exists
  assert(agents_exists, "GITHUB_WORKSPACE is not a candidate checkout root")
  local scratch = State.external_path(scratch_path(), root)
  assert(Fs.mkdirs(scratch))
  return {
    db = State.external_path(scratch .. "/operations.db", root),
    root = root,
    run = required("GITHUB_RUN_ID"),
    attempt = required("GITHUB_RUN_ATTEMPT"),
    worker = required("COSMIC_WORKER"),
    work = State.external_path(scratch .. "/platform", root),
    products = scratch .. "/products",
  }
end

function Context.target(): string
  return required("TARGET")
end

-- `summarize` runs whenever the driver bootstrapped (`if: always()`),
-- including after a failed self-check, so it must not depend on the full
-- candidate/worker contract Context.read() enforces -- it only reads the
-- operations database, so it needs nothing but RUNNER_TEMP.
function Context.database(): string
  return scratch_path() .. "/operations.db"
end

--- Appends `text` to the run's summary page ([`StepEnv.summary`]), or
--- writes it to stdout when the step has none: true where it went to the
--- page.
function Context.summarize(text: string): boolean
  local seams = Seams.calls()
  local paged = true
  local env: {string:string} = { GITHUB_STEP_SUMMARY = seams.env_get("GITHUB_STEP_SUMMARY") or "" }
  assert(StepEnv.summary(env, text, function(unpaged: string)
    paged = false
    assert(seams.fs_put(Fs.stdout, unpaged))
  end))
  return paged
end

return Context
