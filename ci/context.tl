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
end

function Context.required(name: string): string
  local value = Seams.calls().env_get(name)
  assert(value ~= nil and value ~= "", "missing required environment variable: " .. name)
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
