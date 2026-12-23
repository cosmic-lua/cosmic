local BuildPaths = require("ci.build_paths")
local Capabilities = require("ci.capabilities")
local ChangedTests = require("ci.changed_tests")
local Clock = require("cosmic.clock")
local ContextEnv = require("ci.context")
local Env = require("cosmic.env")
local Failures = require("ci.failures")
local Fixture = require("ci.fixture")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Launch = require("ci.launch")
local LauncherSetup = require("ci.launcher_setup")
local Maps = require("ci.maps")
local ProductSetup = require("ci.product_setup")
local Archive = require("cosmic.archive")
local ArtifactRow = require("ci.artifact_row")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Proc = require("cosmic.proc")
local Runner = require("ci.runner")
local RunNames = require("ci.run_names")
local RuntimeSetup = require("ci.runtime_setup")
local State = require("ci.state")
local SuiteOutput = require("ci.suite_output")
local TreeWrites = require("ci.tree_writes")
local ZigRestat = require("ci.zig_restat")
local String = require("cosmic.string")

local record Orchestration
  --- A unit of fixture work for [`run_groups`]. `run` does it whole in this
  --- process, in order with the rest (the serial path). `start` spawns it
  --- ([`Runner.spawn`]) for the lanes; once it has ended `finish` is
  --- given its reaped outcome, replays its retained log whole and records
  --- it, and returns its status; `abandon` is given the outcome of a group
  --- stopped before it ended, and replays what it logged.
  record Group
    name: string
    run: function(): integer
    start: function(): Runner.Running
    finish: function(outcome: Runner.Outcome): integer
    abandon: function(outcome: Runner.Outcome)
  end
  stands: function(env: {string:string}): boolean
  --- A gating suite's `cosmic test` words and its environment.
  record SuiteRun
    words: {string}
    env: {string:string}
  end
  --- How many lanes of fixtures, high and low, the environment asks for; nil where it asks none.
  record Lanes
    high?: integer
    low?: integer
  end
  test_words: function(env: {string:string}): {string}
  deadlined: function(env: {string:string}, timeout_ns: integer, margin_ns: integer): {string:string}
  shares: function(env: {string:string}): {string:string}
  sandboxed_fixtures: function(): {string:boolean}
  noexec_fixture: function(target: string): boolean
  fixture: function(env: {string:string}, tmpdir: string, compiles: string,
    verdicts?: string): {string:string}
  fixture_run: function(source: string, env: {string:string}, tmpdir: string,
    compiles: string): {string:string}
  say_figures: function(name: string, directory: string, to?: integer): integer
  fixture_project: function(driver: string, work: string, group?: string): string
  forget_run: function(env: {string:string}): {string:string}
  suite_run: function(extra?: {string:string}): SuiteRun
  suite_verdicts: function(env: {string:string}, name: string): string
  darwin_modules: function(text: string): {string}
  darwin_words: function(words: {string}, modules: {string}): {string}?
  native_ran_every: function(text: string, code: integer): boolean
  replay: function(out: string, err: string, to_out?: integer, to_err?: integer): boolean
  ended_line: function(phase: string, outcome: Runner.Outcome): string
  fixture_lanes: function(env: {string:string}, cpus: integer): Lanes
  run_groups: function(high: Orchestration.Group, low: {Orchestration.Group},
    lanes: boolean): integer
  --- `group`, named as running from its start until it finishes or is
  --- abandoned ([`Failures.begin`]), and a failed run's lines kept
  --- ([`Failures.keep`]) as `phase`'s. `files` returns the files its
  --- output goes to.
  watched_group: function(group: Orchestration.Group, phase: string,
    files: function(): (string, string)): Orchestration.Group
end

local given, named = ContextEnv.given, ContextEnv.variable

local function mkdir(path: string) assert(Fs.mkdirs(path)) end

--- Sets `path`'s mode, as a step's `boolean, string`.
local function chmodded(path: string, mode: integer): boolean, string
  local changed, why = Fs.chmod(path, mode)
  if not changed then return false, tostring(why) end
  return true, ""
end

local function read(path: string): string return (assert(Fs.read(path))) end

--- The file at `path`, "" where there is none.
local function read_or_empty(path: string): string
  if assert(Fs.status(path)).exists then return read(path) end
  return ""
end
local function hash(path: string): string return Hash.hex_sha256(read(path)) end
local function write(path: string, data: string) assert(Fs.write(path, data)) end
--- The events whose run a suite may stand on verdicts in (`stands`): a
--- push, main's or a train's, and a pull request's run, which restore main's
--- verdicts (.github/actions/leg-verdicts' "restore test verdicts") and so run only what the
--- change moved from what main's last run reached. ci.yml gives main's daily scheduled
--- run and a manual run `push` as well; the weekly run and a manual run
--- with `every_test` are the backstop, running every test.
--- A pull request's suites stand on main's verdicts as a train's do, so
--- they run only the tests its change reaches, and a failure a train
--- would meet shows on the pull request first.
---
--- `local` is ci/run-local's: it stands on the verdicts its own last runs of the checkout reached, keyed by
--- declaration as the tree's tool keys them (COSMIC_CI_DECLARED_KEYS=1).
local standing_events: {string:boolean} = { push = true, pull_request = true, ["local"] = true }

--- Whether a suite in `env` stands on verdicts other runs reached, keyed
--- by what its tests declare (internal/build/declared_key.tl) and shared through
--- COSMIC_VERDICT_CACHE, which ci.yml restores per leg. It does when
--- both hold:
---
--- The leg keys by declaration. Its workers are sandboxed and required
--- to be (COSMIC_CI_REQUIRE_SANDBOX=1, the Linux legs), or they are keyed
--- by what they declare without a sandbox (COSMIC_CI_DECLARED_KEYS=1, the
--- macOS leg), as every unsandboxed run of the tree's tool is.
--- Nothing holds a macOS worker to its declaration, but a Linux leg's
--- sandbox holds the same test under the same declaration and closure,
--- so a declaration that lies fails there before it merges. Only what
--- reads something only on macOS is the gap (internal/build/test_key.tl's
--- `prepare`), which the darwin suite covers for the modules
--- ci/darwin-tests.txt lists ([`darwin_words`]).
---
--- The run's event (COSMIC_CI_EVENT) is in `standing_events`: a push,
--- main's as much as a train's, or a pull request's. Each
--- restores the newest cache main saved of its leg, host and host
--- features (.github/actions/leg-verdicts' "name the leg's host").
---
--- ci.yml gives the daily scheduled run and a manual run `push` too.
--- The weekly scheduled run and a manual run with `every_test` keep
--- their own event, so they run every test (`--all`) and stand on
--- nothing another run reached (COSMIC_TEST_NO_SHARED=1). So no gating
--- run runs every test: a pass no key is responsible for, such as a
--- test that turns on the clock or a flaky one, is caught only by the
--- weekly run. When that run fails, GitHub tells only whoever last
--- edited its cron line (the TODO on ci.yml's `schedule`).
-- TODO: share a Linux leg's verdicts across its runners only once the
-- key holds what a host's package database does not say (the TODO on
-- internal/build/declared_key.tl's `system_identity`). Today they are keyed by
-- the leg's container as ci.yml names it (COSMIC_HOST_ID: a hash of
-- .github/scripts/leg-container.sh and the seccomp profile, which hold
-- every option and host setting it starts with, and the engine's
-- version; COSMIC_SYSTEM_ID: the image reference). A change inside an
-- image under the same reference, or on the runner beneath it, is not
-- keyed. The macOS leg's
-- image names itself (COSMIC_SYSTEM_ID, host_id.tl),
-- which every module given the system's paths is keyed by.
---
--- A change to the test harness needs no run of its own: every key holds
--- a digest of the harness's code (internal/build/declared_key.tl), so a verdict
--- reached under other code is not looked up, and such a change runs every
--- test whichever run it is in.
---
function Orchestration.stands(env: {string:string}): boolean
  return (given(env, "COSMIC_CI_REQUIRE_SANDBOX") == "1" or given(env, "COSMIC_CI_DECLARED_KEYS") == "1") and
    standing_events[given(env, "COSMIC_CI_EVENT") or ""] == true
end

--- Sets `env` for a suite that stands on nothing another run reached
--- (COSMIC_TEST_NO_SHARED=1) where it does not stand on verdicts
--- (`stands`).
function Orchestration.shares(env: {string:string}): {string:string}
  if not Orchestration.stands(env) then return Maps.with(env, { COSMIC_TEST_NO_SHARED = "1" }) end
  return env
end

--- A suite's `cosmic test` words in `env`: `--all` where it stands on
--- nothing (`stands`). Never `--bail`: a train holds several changes, and
--- each failure names one to leave out. The
--- suites run the tree's own tool, which parses the flag, never the
--- pinned release the driver itself runs on.
function Orchestration.test_words(env: {string:string}): {string}
  local words: mut {string} = { "test" }
  if not Orchestration.stands(env) then words[#words + 1] = "--all" end
  return words
end

--- Sets `env`, a suite's, to the requirements the leg it runs on
--- promises (ci/capabilities.json): COSMIC_TEST_PROMISES, their list, and
--- COSMIC_TEST_LEG, the leg's name: the leg's `cosmic test` fails a
--- module for lacking one. The leg is COSMIC_WORKER's; a worker that is no
--- leg's (the provenance join, fuzz.yml) promises nothing, and a
--- variable the environment already sets is the caller's.
function Orchestration.promise(env: {string:string}): {string:string}
  local worker = given(env, "COSMIC_WORKER") or ""
  local promised = Capabilities.legs()[worker]
  if promised == nil or env["COSMIC_TEST_PROMISES"] ~= nil then return env end
  return Maps.with(env, { COSMIC_TEST_PROMISES = table.concat(promised, ","), COSMIC_TEST_LEG = worker })
end

--- `env`, the portable suite's, with `portable` among the requirements its
--- leg promises (COSMIC_TEST_PROMISES), where it promises any
--- ([`promise`]): that suite runs a portable artifact on every leg, so the
--- leg's run fails a module that requires one and finds it n/a, rather
--- than count it so. No leg promises it in ci/capabilities.json, which
--- every suite of the leg is given: the tree's tool, which the native
--- suite runs, is a portable artifact too, but the other suites' programs
--- are not all held to be one. internal/build/tree_checks/build.tl's `unpromised`
--- knows this suite promises it.
function Orchestration.portable_promise(env: {string:string}): {string:string}
  local promised = env["COSMIC_TEST_PROMISES"]
  if promised == nil then return env end
  local list: mut {string} = {}
  for listed in promised:gmatch("[^,]+") do
    local name = listed:match("^%s*(.-)%s*$") or listed
    if name == "portable" then return env end
    list[#list + 1] = name
  end
  list[#list + 1] = "portable"
  return Maps.with(env, { COSMIC_TEST_PROMISES = table.concat(list, ",") })
end

--- How many times slower than the reference host (a four-core x86-64
--- runner, linux-x86_64's) each leg runs a test, by COSMIC_WORKER's name,
--- which its suites are given as COSMIC_TEST_SLOWDOWN: each test's limit,
--- 10 s or its module's own, is that many times longer there
--- (internal/build/test_key.tl's `timeout_ns_of`). The legs not named are 1. Sized
--- from the timeouts the merge queue met in November and December 2026:
--- tests of 1 to 3 s on linux-x86_64 (internal.build.importer_store_test,
--- ci.github_api_test, ci.fixture_test, internal.build.test_coverage_test's four-times
--- forms) ran past 10 s on a loaded macos-aarch64 or linux-aarch64
--- runner. A test that grows past its limit still fails on
--- linux-x86_64 and locally first, where the factor is 1. The checked
--- legs give their own limit instead (`checked_suite_test_timeout_s`).
local slowdowns <const>: {string:string} = {
  ["macos-aarch64"] = "3",
  ["linux-aarch64"] = "3",
}

--- Sets `env`, a suite's, to its leg's slowdown ([`slowdowns`]) as
--- COSMIC_TEST_SLOWDOWN, unless it names one already, or the leg has none.
function Orchestration.slowdown(env: {string:string}): {string:string}
  local times = slowdowns[given(env, "COSMIC_WORKER") or ""]
  if times == nil or env["COSMIC_TEST_SLOWDOWN"] ~= nil then return env end
  return Maps.with(env, { COSMIC_TEST_SLOWDOWN = times })
end

--- The environment every operation runs in: the driver's own, with
--- FUZZ_ITERS=0, so a suite checks each fuzz property's corpus of kept
--- failures but draws no inputs of its own. Drawing is fuzz.yml's, each
--- night with a seed of its own: a check that gates a change gives the
--- same verdict on every run, and one that searches runs where a find blocks
--- nobody's merge. [`suite_run`] then removes what names the run from a
--- gating suite's copy ([`forget_run`]).
local function environment(extra?: {string:string}): {string:string}
  local all = Maps.with(Maps.with(Env.all(), { FUZZ_ITERS = "0" }), extra or {})
  -- What follows is decided on the leg's environment, `extra`
  -- included, which may name the leg itself ([`suite_run`], a test's).
  -- Where it does not stand on verdicts (`stands`), a suite stands on
  -- none another run reached, only on what it runs itself.
  all = Orchestration.shares(all)
  -- Where the leg is given what spawn's sandbox needs, every suite runs
  -- each worker sandboxed (internal/build/test_sandbox.tl), as `cosmic test`
  -- does by default wherever it can, and fails where it cannot rather
  -- than run them unsandboxed.
  if given(all, "COSMIC_CI_REQUIRE_SANDBOX") == "1" then
    all = Maps.with(all, { COSMIC_TEST_SANDBOX = "1" })
  end
  return Orchestration.slowdown(Orchestration.promise(all))
end

--- Whether `name` says which run, runner or job this is, or is a switch
--- the driver alone reads ([`ci.run_names`], run_names.json).
local function names_the_run(name: string): boolean
  local listed = RunNames.names()
  for _, kept in ipairs(listed.kept) do
    if name == kept then return false end
  end
  for _, exact in ipairs(listed.exact) do
    if name == exact then return true end
  end
  for _, prefix in ipairs(listed.prefixes) do
    if String.starts_with(name, prefix) then return true end
  end
  return false
end

--- Removes from `env`, a gating suite's, every variable that names the
--- run ([`names_the_run`]). A test is keyed by every variable its worker
--- is given, so one that moves each run (GITHUB_RUN_ID, GITHUB_SHA,
--- RUNNER_NAME, COSMIC_CI_SCOPE, ...) would keep a test that declared it
--- from standing on any earlier run's verdict. No tree test reads one, so none is given one,
--- and what a key holds is still what the worker gets. The driver
--- decides what the suite does (`stands`, [`test_words`], `shares`) before
--- this, from the environment it was given.
function Orchestration.forget_run(env: {string:string}): {string:string}
  local names: mut {string} = {}
  for name in pairs(env) do
    if names_the_run(name) then names[#names + 1] = name end
  end
  return Maps.without(env, names)
end

--- A gating suite's `cosmic test` words and environment, `extra` added
--- to [`environment()`]'s: `--all` and nothing shared where it stands on
--- no verdict (`stands`, `shares`), decided on the driver's own
--- environment, which then forgets the run ([`forget_run`]).
function Orchestration.suite_run(extra?: {string:string}): Orchestration.SuiteRun
  local values = environment(extra)
  local words = Orchestration.test_words(values)
  return { words = words, env = Orchestration.forget_run(values) }
end

--- The shared verdict cache (COSMIC_VERDICT_CACHE) the suite `name`
--- keeps and stands on, given `env`, the driver's: `<name>.db` beside
--- the one `env` names, in the directory ci.yml's verdict cache saves
--- and restores, so it rides along. "0", none, where `env` names no
--- absolute path or turns the cache off.
---
--- The portable suite has no file of its own: it keeps the native
--- suite's, `env`'s. The portable artifact carries the cores the tree's
--- tool does, from its build directory's core/ (`ProductSetup`), and a
--- key holds what runs the core wherever a worker is started by a launcher
--- (internal/build/declared_key.tl's `launcher_identity`): a test that runs the
--- program (`tool`) or opens the store (`store`) is keyed by the
--- artifact it ran under, so it reruns under the portable build. A
--- worker run on a sealed database of its closure never sees an
--- artifact (internal/build/test_key.tl's `seals`); its key holds the core and the
--- sealed inputs in the launcher's place, so the same key under either
--- artifact stands for the same run, and the portable suite stands on
--- the native suite's verdict rather than run the test twice, where the
--- two give their workers the same environment ([`suite_env`]). A test
--- module that reads the launcher or artifact without being
--- unsealed fails `cosmic check .` (internal/build/tree_checks/build.tl's
--- `sealed_launch`).
---
--- Nor is the checked suite's file either's (`checked`): the local
--- suite's rows would crowd the checked suite's toward the file's bound,
--- and the checked suite's census (`--census`) counts only its own
--- suite's rows when the file is its own. The checked narrowing run's
--- (`narrowing`) is another: its rows are keyed by the checked
--- compile, share no key with the others, and the tool bounds that
--- name at 16384 rows, the checked suite's (internal/build/shared_verdicts.tl's
--- `rows_kept`).
function Orchestration.suite_verdicts(env: {string:string}, name: string): string
  local shared = env["COSMIC_VERDICT_CACHE"] or ""
  if shared:sub(1, 1) ~= "/" then return "0" end
  if name == "portable" then return shared end
  return assert(shared:match("^(.*)/[^/]*$")) .. "/" .. name .. ".db"
end

--- Where the native and the portable suite keep the cores a portable cosmic extracts (COSMIC_PORTABLE_CACHE): one place
--- under `work`, the leg's. A worker is keyed by each variable it is given pinned (internal/build/test_inputs.tl's
--- `pinned_env`), this one by whether it names a place, not which (internal/build/declared_key.tl's `cache_places`), so a suite
--- that named none would key every test apart from the other's and stand on none of its verdicts. The cache is
--- content-addressed (internal/build/caches.tl), so sharing it changes no verdict. It does change what the portable suite's
--- start meets: the native tool's launcher has extracted the same cores there first, so the portable artifact verifies
--- an entry and the portable boundary's read-only run reads it; a cold extraction is the launcher fixtures'
--- (phase_fixtures).
function Orchestration.suite_cores(work: string): string
  return work .. "/suite-cores"
end

--- What the gating suite `name` ("local" or "portable") adds to the environment of its run under `work`, given `env`,
--- the driver's: the same cores cache for both ([`suite_cores`]), and the portable suite's verdict cache, the native
--- suite's file ([`suite_verdicts`]), so that where `env` names one the two hand their workers the same variables.
function Orchestration.suite_env(name: string, work: string, env: {string:string}): {string:string}
  assert(name == "local" or name == "portable", "suite_env: no gating suite " .. name)
  local out: mut {string:string} = { COSMIC_PORTABLE_CACHE = Orchestration.suite_cores(work) }
  if name == "portable" then
    out["COSMIC_VERDICT_CACHE"] = Orchestration.suite_verdicts(env, "portable")
  end
  return out
end

--- `words`, a suite's `cosmic test` line, with `--census` after `test`, for the key parts its row says.
local function with_census(words: {string}): {string}
  local out: mut {string} = {}
  for at, word in ipairs(words) do
    out[#out + 1] = word
    if at == 1 then out[#out + 1] = "--census" end
  end
  return out
end

--- Where share `share` (`I/N`) of the checked suite writes the C
--- functions its tests did not enter, under `temp` (RUNNER_TEMP):
--- `checked-unentered/share-I.txt`, which ci.yml's `checked` uploads for
--- the `ci` gate's join. Nil for a whole run, or with no `temp`.
function Orchestration.checked_unentered(share?: string, temp?: string): string?
  if share == nil or temp == nil then return nil end
  local index = share:match("^(%d+)/%d+$")
  if index == nil then return nil end
  return temp .. "/checked-unentered/share-" .. index .. ".txt"
end

--- `words`, a suite's command, run as the share `share` (`I/N`) of its
--- tests (`cosmic test --shard`); `words` itself where `share` is nil or
--- empty.
function Orchestration.with_share(words: {string}, share?: string): {string}
  if share == nil or share == "" then return words end
  local out: mut {string} = {}
  for _, word in ipairs(words) do
    out[#out + 1] = word
  end
  out[#out + 1] = "--shard"
  out[#out + 1] = share
  return out
end

local record Context
  db: string
  worker: string
  run: string
  attempt: string
  root: string
  driver: string
  --- The platform phase running (`platform`'s PHASE), which a suite's
  --- row names; nil outside a platform phase.
  phase?: string
end

local function request_for(c: Context, command: {string}, timeout: integer,
                           cwd?: string, env?: {string:string}, output?: string,
                           error_output?: string): Runner.Context, Runner.Request
  local runner: Runner.Context = { database = c.db, worker = c.worker,
    run = c.run, attempt = c.attempt, candidate = c.root }
  local child_environment: mut {string:string} = {}
  for name, value in pairs(env or environment()) do
    child_environment[name] = value
  end
  -- bin/zig shares one project cache among checkouts unless told otherwise
  -- (internal/build/zig.tl). A candidate uses the zig-cache under
  -- COSMIC_ZIG_CACHE_SEED where CI restored it or ci/run-local keeps it, else keeps its own in
  -- its build directory. zig keys what it
  -- compiles by its own cache's path too, and CI puts the checkout at a
  -- path of the commit's own (ci/place_tree.tl), whose build
  -- directory is new with it, so a cache there would never be reused:
  -- CI saves the seed's as it stands.
  if (child_environment["COSMIC_ZIG_CACHE"] or "") == "" then
    local seed = named("COSMIC_ZIG_CACHE_SEED")
    child_environment["COSMIC_ZIG_CACHE"] = if seed then seed .. "/zig-cache" else BuildPaths.directory(c.root, child_environment) .. "/zig-cache" end
  end
  -- The driver boots the candidate itself; a tool that finds its core
  -- stale is a fault to report, not one to boot past (internal/build/reboot.tl).
  if not child_environment["COSMIC_AUTO_BOOT"] then
    child_environment["COSMIC_AUTO_BOOT"] = "0"
  end
  return runner, { argv = command, cwd = cwd or c.root,
    env = child_environment, timeout_ns = timeout,
    output = output, error = error_output }
end

local function operation(c: Context, phase: string, command: {string},
                         timeout: integer, cwd?: string, env?: {string:string}, output?: string,
                         error_output?: string): integer
  local runner, request = request_for(c, command, timeout, cwd, env, output, error_output)
  return Runner.operation(runner, phase, request).code
end

--- What a failed command's own output may not say: that it timed out,
--- did not start, was ended by a signal, or left members of its group
--- alive, as a line Failures.pick keeps.
function Orchestration.ended_line(phase: string, outcome: Runner.Outcome): string
  if outcome.status == "exit" and outcome.trouble == nil then return "" end
  local trouble = outcome.trouble
  return "\nerror: " .. phase .. ": " .. outcome.status .. (if trouble ~= nil then ": " .. trouble else "" end) .. "\n"
end
local ended_line = Orchestration.ended_line

-- Work done in this process, recorded as an operation as a command is.
local function step(c: Context, phase: string,
                    work: function(): boolean, string): integer
  local runner: Runner.Context = { database = c.db, worker = c.worker,
    run = c.run, attempt = c.attempt, candidate = c.root }
  return Runner.step(runner, phase, work).code
end

--- Says a retained log whole, stdout then stderr (to `to_out` and `to_err`,
--- the process's own by default), as `logged` does after its command. False,
--- with the trouble said on stderr, when it could not.
function Orchestration.replay(out: string, err: string, to_out?: integer,
                              to_err?: integer): boolean
  local replay_ok = named("COSMIC_CI_SELFTEST_REPLAY_FAILURE") ~= "true"
  if replay_ok then
    local out_ok, _ = Fs.put(to_out or Fs.stdout, read(out))
    replay_ok = out_ok == true
    if replay_ok then
      local err_ok, _ = Fs.put(to_err or Fs.stderr, read(err))
      replay_ok = err_ok == true
    end
  end
  if not replay_ok then
    local _, _ = Fs.put(Fs.stderr, "could not replay retained output\n")
  end
  return replay_ok
end

local replay = Orchestration.replay

--- Says the figures a fixture called `name` left in `directory`
--- ([`Fixture.figures_variable`]), one line each, `name: line`, to `to`
--- (stderr by default), and how many. A figure that cannot be said fails
--- nothing: the log is for reading.
function Orchestration.say_figures(name: string, directory: string, to?: integer): integer
  local said = 0
  for _, line in ipairs(Fixture.figure_lines(directory)) do
    local _, _ = Fs.put(to or Fs.stderr, name .. ": " .. line .. "\n")
    said = said + 1
  end
  return said
end

--- The share of its bound, in percent, from which a fixture's time is
--- warned of: below the bound, so the growth shows on a run that passes.
local bound_warn_percent <const> = 75

--- What a fixture called `name` that took `elapsed_ns` of its bound
--- `bound_ns` says of that: a line naming both and the share, and from
--- `bound_warn_percent` a second line, a warning GitHub shows on the
--- run's page (`::warning::`). Whole seconds, the share rounded down.
--- `kind` names what ran, "fixture" by default ("suite" for a suite).
function Orchestration.bound_lines(name: string, elapsed_ns: integer, bound_ns: integer,
                                   kind?: string): {string}
  assert(bound_ns > 0, "a fixture's bound is more than nothing")
  local what = kind or "fixture"
  local second = Clock.seconds(1)
  local share = elapsed_ns * 100 // bound_ns
  local said = tostring(elapsed_ns // second) .. " s of its " .. tostring(bound_ns // second) ..
    " s bound (" .. tostring(share) .. "%)"
  local lines: mut {string} = { what .. ": " .. name .. ": took " .. said }
  if share >= bound_warn_percent then
    lines[#lines + 1] = "::warning::" .. what .. " " .. name .. " took " .. said ..
      "; it fails at its bound, so make it cheaper or raise the bound before it does"
  end
  return lines
end

--- Says [`Orchestration.bound_lines`] on stderr, and puts a warning on
--- the run's summary page too. Fails nothing: the log is for reading.
local function say_bound(name: string, started_ns: integer, bound_ns: integer, kind?: string)
  local lines = Orchestration.bound_lines(name, Clock.monotonic_ns() - started_ns, bound_ns, kind)
  for _, line in ipairs(lines) do
    local _, _ = Fs.put(Fs.stderr, line .. "\n")
  end
  local warning = lines[2]
  if warning ~= nil then
    local _, _ = pcall(ContextEnv.summarize, warning:gsub("^::warning::", "") .. "\n")
  end
end

--- Runs `request` as `phase` ([`Runner.operation`]), named as running
--- while it does ([`Failures.during`]): its output goes to `out` and `err`.
local function named_operation(runner: Runner.Context, phase: string, request: Runner.Request, out: string,
                               err: string): Runner.Outcome
  local outcome: Runner.Outcome? = nil
  Failures.during(phase, out, err, function()
    outcome = Runner.operation(runner, phase, request)
  end)
  return assert(outcome)
end

local function logged(c: Context, phase: string, command: {string}, out: string,
                      err: string, timeout: integer, cwd?: string, env?: {string:string}): integer
  local runner, request = request_for(c, command, timeout, cwd, env, out, err)
  local outcome = named_operation(runner, phase, request, out, err)
  local replay_ok = replay(out, err)
  if outcome.code ~= 0 then
    Failures.keep(phase, read_or_empty(out) .. "\n" .. read_or_empty(err) .. ended_line(phase, outcome))
    return outcome.code
  end
  assert(replay_ok, "could not replay retained output")
  return outcome.code
end

--- How many commands this process has kept the output of in files of
--- `said/`, which names the next one's.
local record SaidFiles
  mut count: integer
end
local said_files: SaidFiles = { count = 0 }

--- What bin/zig exits with where the tree's checker refused the tree (internal/build/zig.tl's `refused_status`, which
--- this project cannot require), or the pinned release's refused internal/build/zig.tl: a tree that does not build.
local TREE_REFUSED <const> = 4

--- Runs `command`, its output kept in files beside the operations
--- database and said whole when it ends, as `logged` says a suite's, so a
--- failure's lines that say why are said again (Failures.keep).
local function watched(c: Context, phase: string, command: {string},
                       timeout: integer, cwd?: string, env?: {string:string}): integer
  local directory = (c.db:gsub("/[^/]*$", "")) .. "/said"
  mkdir(directory)
  said_files.count = said_files.count + 1
  local stem = directory .. "/" .. tostring(said_files.count)
  local out, err = stem .. ".out", stem .. ".err"
  local runner, request = request_for(c, command, timeout, cwd, env, out, err)
  local outcome = named_operation(runner, phase, request, out, err)
  -- What the log could not be given fails nothing: the command's own
  -- status decides the step.
  local _ = replay(out, err)
  if outcome.code ~= 0 then
    Failures.keep(phase, read_or_empty(out) .. "\n" .. read_or_empty(err) .. ended_line(phase, outcome),
      outcome.code == TREE_REFUSED and String.ends_with(command[1] or "", "/bin/zig"))
  end
  return outcome.code
end

--- What [`Failures.begin`] named a watched group's run by, while it runs.
local record Named
  mut running?: string
end

function Orchestration.watched_group(group: Orchestration.Group, phase: string,
                                     files: function(): (string, string)): Orchestration.Group
  local held: Named = {}
  local function done()
    local name = held.running
    if name ~= nil then
      held.running = nil
      Failures.done(name)
    end
  end
  return {
    name = group.name,
    run = group.run,
    start = function(): Runner.Running
      -- Named before it starts, so no moment of its run goes unnamed.
      local out, err = files()
      held.running = Failures.begin(phase, out, err)
      local ran, running = pcall(group.start)
      if not ran then
        done()
        error(running, 0)
      end
      return running
    end,
    finish = function(outcome: Runner.Outcome): integer
      done()
      if outcome.code ~= 0 then
        local out, err = files()
        Failures.keep(phase, read_or_empty(out) .. "\n" .. read_or_empty(err) .. ended_line(phase, outcome))
      end
      return group.finish(outcome)
    end,
    abandon = function(outcome: Runner.Outcome)
      done()
      group.abandon(outcome)
    end,
  }
end

local function checked(c: Context, phase: string, command: {string},
                       timeout?: integer, cwd?: string, env?: {string:string}): integer
  return watched(c, phase, command, timeout or 0, cwd, env)
end

--- Records the suite `name`'s row (State.suite): how it ended, `code`,
--- and what its stdout, the file `out`, said of it (SuiteOutput). A row
--- that cannot be written is said on stderr and fails nothing: the
--- suite's own status decides the leg.
local function record_suite(c: Context, name: string, code: integer, out: string)
  local called, trouble = pcall(function(): boolean
    local said = read_or_empty(out)
    local reading = SuiteOutput.read(said, code)
    local figures, status = reading.figures, reading.status
    State.suite(State.external_path(c.db, c.root), {
      worker = c.worker, run = c.run, attempt = c.attempt,
      phase = c.phase or "", suite = name,
      status = status, exit_code = code,
      tests = figures.tests, modules = figures.modules, ran = figures.ran,
      stood = figures.stood, every = figures.every,
      shared = figures.shared, failed = figures.failed,
      elapsed_ms = figures.elapsed_ms, sandbox = figures.sandbox,
      parts = figures.parts, held = figures.held })
    -- The skips go to the job's summary page, and fail nothing.
    local skips = SuiteOutput.skip_report(name, said)
    if skips ~= "" then ContextEnv.summarize(skips) end
    return true
  end)
  if not called then
    local _, _ = Fs.put(Fs.stderr, name .. " suite: row not recorded: " .. tostring(trouble) .. "\n")
  end
end

local function capture_small(c: Context, phase: string, command: {string},
                             path: string, timeout: integer, cwd?: string): integer
  return operation(c, phase, command, timeout, cwd, environment(), path)
end

-- Whole-project guards include compilation and test-runner overhead. The
-- direct children inside them have the shorter bounds defined by fixture.tl.
local product_test_timeout_ns <const> = Clock.seconds(60)
local format_test_timeout_ns <const> = Clock.seconds(300)
-- The sandboxed fixtures ([`sandboxed_fixtures`]) take 6 to 28 s where
-- they run, under ci/run-local on a loaded four-core host (launcher 6 s,
-- runtime 10 s, identity 28 s), and 4 to 6 s where their verdicts stand;
-- each bound is several times that.
-- A fixture's limit per test where its spec names none: the runtime,
-- launcher, product, format and unzstd fixtures start cores and wait on
-- them (ci/process.tl's 20 and 30 s bounds), longer than a suite's test
-- runs under the runner's default 10 s.
local fixture_test_timeout_s <const> = "30"
local launcher_test_timeout_ns <const> = Clock.seconds(60)
local launcher_noexec_test_timeout_ns <const> = Clock.seconds(60)
local launcher_packed_test_timeout_ns <const> = Clock.seconds(90)
local self_rebuild_test_timeout_ns <const> = Clock.seconds(400)
-- A self-rebuild test rebuilds the tool from the leg's compiles ([`seed_compiles`]) and runs it, past the fixtures'
-- default 30 s per test (`fixture_test_timeout_s`). The bound is above the longest two of a case's own, one after the
-- other (`rebuild_timeout_ns` and `rerun_timeout_ns` in fixtures/self_rebuild_test.tl, 150 and 90 s), so a hung step is
-- ended, and named, by its own. COSMIC_TEST_SLOWDOWN (3 on the aarch64 legs) scales it past the fixture's 400 s there;
-- the case's own still end first.
local self_rebuild_per_test_timeout_s <const> = "270"
-- Each fixed-point test rebuilds the product twice from a fresh tree without its tests (fixtures/fixed_point_test.tl
-- says why). Four settles compile that tree (970 modules on December 23, 2026) cold: both of the compiler case's and
-- one of each identity case's; every other rebuild takes back what its edit leaves alone. So the file ends about when
-- the compiler case does. Those settles' cost follows the tree, so these bounds can be passed again. Each fixture says
-- its time against its bound, and warns from 75% of it ([`Orchestration.bound_lines`]), so the growth shows on a run
-- that passes.
local fixed_point_test_timeout_ns <const> = Clock.seconds(440)
local fixed_point_per_test_timeout_s <const> = "340"
--- The whole suite on the checked core: see [`checked_suite`]'s comment
--- for what it takes. It bounds the suite run whole, as ci.yml's `checked` job and ci/run-local's assemble run it.
--- Sized from main's dispatch run of 7 November 2026 (42360832601), where the 8637 tests took 1415 s with no verdict
--- standing, against an earlier bound of 1500 s sized from 800 to 1114 s in October; counting a pure store's imports
--- by instruction (cosmic-lua/cosmic#3629) costs about a tenth more on the checked core, about 1585 s. The bound is
--- 2100 s, 1.3 times that, inside the job's 60 minutes with its boot and build. The run starts no test past 1860 s
--- (`checked_margin_ns` before the bound, [`Orchestration.deadlined`]), 1.17 times that.
local checked_suite_timeout_ns <const> = Clock.seconds(2100)
-- Each test's bound on the checked core: the release suites' (below)
-- scaled by how much slower the checked core runs a test, about 2.9
-- times over the suite and 5.5 times for a compile-heavy module
-- (internal/build/shape_specs_test.tl, about 3 s a test on the release core, past
-- the release suites' 10 s on CI's checked job when no verdict stood),
-- and doubled for a loaded runner.
local checked_suite_test_timeout_s <const> = "120"

--- The whole suite on a checked run ([`phase_checked_narrowing`]), in ci.yml's
--- `checked` job (phase `narrowing`); a test 120 s at most, as on the checked core. The whole run
--- took 726 to 861 s on CI's runner where no verdict stood (the merge queue's
--- runs of 23 October 2026), and by November 1276 and 1289 s, past its deadline
--- (the bound less `checked_margin_ns`, 1260 s; #4241, #4245). The bound is
--- 1500 s; a train and a manual run of a branch run the suite in three
--- shares (COSMIC_CI_NARROWING_SHARD), each well within it, and the scheduled
--- run and a manual run of main whole.
local checked_narrowing_timeout_ns <const> = Clock.seconds(1500)
local checked_narrowing_test_timeout_s <const> = "120"

-- A boot the product drives from another path compiles no C again (it
-- compiles from copies in zig's cache, build.zig's `Own`), only the tree:
-- about 110 s for the whole fixture in a local run on four cores, loaded.
-- Where no verdict stood, main's runs of 8 December 2026 (48023316390,
-- 48019209054) took 124-321 s for the whole fixture (linux-x86_64 321,
-- alpine 229, macOS 215, linux-aarch64 194), nearly all of it in its one
-- self-boot test, which a train never runs.
-- The runtime fixture took 3-18 s on every leg and in eight merge-queue
-- runs, so its bound is 2.5x that.
-- Over 39 runs of main from 8 to 16 December 2026 (two of them the weekly
-- scheduled run), the self-driven fixture took 115-257 s on every leg
-- (linux-x86_64 130-257, alpine 137-228, macOS 129-228, linux-aarch64
-- 115-218). Nearly all of it is the one test's boot, bounded at 360 s
-- (fixtures/self_driven_test.tl's `boot_timeout_ns`), 1.4 times the
-- slowest; the test's bound is 60 s past that, so the boot's own bound,
-- which names the boot, ends a hung one first, and the fixture's 60 s
-- past the test's. COSMIC_TEST_SLOWDOWN (3 on the aarch64 legs) scales
-- the test's bound past the fixture's there; the boot's still ends first.
-- The same test then boots that tree with a refused file, which compiles
-- one module and no C (18 s in a local run), bounded at 120 s: its bound
-- and the fixture's hold both.
-- The product's install of zig (`install_timeout_ns` there, 420 s) runs beside that test, on a worker of its own.
local self_driven_test_timeout_ns <const> = Clock.seconds(600)
local self_driven_per_test_timeout_s <const> = "540"
local runtime_test_timeout_ns <const> = Clock.seconds(45)
-- The sandbox probe starts six trivial children; its bound is the
-- tree's own load, which a booted tree has already paid.
local sandbox_probe_timeout_ns <const> = Clock.seconds(60)
local identity_test_timeout_ns <const> = Clock.seconds(120)
-- The identity suite builds the primary project, rebuilds it and runs it
-- transported; this bound is well past that, and inside the whole file's.
local identity_per_test_timeout_s <const> = "60"
-- The checked cosmic's first file in the tree after the checked build
-- ([`checked_suite`]). A boot names the analyzer as the tool it writes
-- does (internal/build/importer.tl's `tree_code`), so that file builds nothing
-- again: 0.3-0.7 s here. A reparse of every source would take 30-35 s by
-- the checked cosmic under ci/run-local on a 4-core host, once 41 s.
-- The bound is 120 s: a hang ends in two minutes, and a reparse still
-- passes, about three times the slowest seen. The step says its time
-- against it in the log, so a reparse (a quarter to a third of it) shows
-- there on a run that passes.
local checked_compile_timeout_ns <const> = Clock.seconds(120)

--- The bound of a skipping leg's checked run of its platform's tests
--- ([`platform_words`]): some 60 modules on macOS, under the sanitizer.
local checked_platform_timeout_ns <const> = Clock.seconds(900)

--- Each skipping leg's list, in the checkout, of the test modules that
--- take the platform-conditional C of its target, which the checked
--- suite (on linux-x86_64 alone) never takes; a target with none runs
--- no checked test on its leg.
local platform_lists <const>: {string:string} = {
  ["aarch64-macos"] = "ci/darwin-tests.txt",
  ["aarch64-linux-musl"] = "ci/aarch64-linux-tests.txt",
}

--- The `cosmic test` words of a skipping leg's checked run on `target`,
--- from the list under `root` that [`platform_lists`] names, nil where
--- it names none: `--all` over the list's modules, with macOS's
--- received-channel regressions first. The job that assembles the
--- leg's product runs them.
function Orchestration.platform_words(target: string, root: string): {string}?
  local list = platform_lists[target]
  if list == nil then return nil end
  local words: mut {string} = { "test", "--all" }
  if target == "aarch64-macos" then words[#words + 1] = "core/socket_sigpipe_checked_test.tl" end
  local modules = Orchestration.darwin_modules(read(root .. "/" .. list))
  assert(#modules > 0, list .. " names no test module")
  for _, module in ipairs(modules) do
    words[#words + 1] = module
  end
  return words
end

-- A whole `cosmic test` run of every test, sandboxed, is what a change to
-- core/ runs, as no verdict stands for it, and what a run whose keys
-- moved (the harness, the runtime) runs. Its time follows the runner and
-- the number of tests: with about 10500 tests, a passing linux-x86_64
-- suite took about 690 s. The bound is 1.6 times the slowest
-- passing run, rounded up. A train's job runs one suite; a full leg runs
-- two (macOS three, with the darwin suite), so a leg whose suites all
-- neared it would meet the job's 60 minutes first: the bound is for one
-- slow suite, not all. Each test gets far less than the whole run, so a
-- test that hangs is ended and named by the runner, not hidden under a
-- cancelled run. Each suite says its time against the bound, and warns
-- from 75% of it ([`Orchestration.bound_lines`]), so its growth is seen
-- before a run meets it.
local suite_timeout_ns <const> = Clock.seconds(1200)

--- `env`, a suite's, with the deadline its `cosmic test` stops starting
--- tests at (COSMIC_TEST_DEADLINE, internal/build/test.tl): `margin_ns` before
--- `timeout_ns`, the bound the driver ends it at. The tests running then
--- finish and the run keeps the verdicts it reached, so a suite of main's
--- that runs out of time (every key moved, and nothing stood) leaves the
--- next run something to stand on; ended by the bound, it would keep
--- none. A train's or a pull request's run saves none.
--- The margin holds the longest a test in flight may take and the run's
--- settling.
function Orchestration.deadlined(env: {string:string}, timeout_ns: integer,
                                 margin_ns: integer): {string:string}
  return Maps.with(env, { COSMIC_TEST_DEADLINE = tostring((timeout_ns - margin_ns) // Clock.seconds(1)) })
end

--- What a release suite's deadline leaves before its bound: a test's
--- own limit may be 180 s (`timeout` in its module's Test.policy, the
--- largest in the tree), and the run then settles in some 30 s.
local suite_margin_ns <const> = Clock.seconds(210)

--- Bounds on what [`phase_named_suite`] runs, within find.yml's job's limit and tests.yml's.
local named_timeout_ns <const> = Clock.seconds(900)
local given_timeout_ns <const> = Clock.seconds(1800)
--- The bound on each run of a pull request's changed tests ([`changed_run`]).
local changed_timeout_ns <const> = Clock.seconds(600)
--- The checked suites' margin: their tests are slower, and so is settling.
local checked_margin_ns <const> = Clock.seconds(240)

--- Copies the modules of `source` to `destination`. Where `data`
--- (the driver's namespace, ci/) it copies the JSON files beside them
--- that the modules read too, and leaves the rest there (directories,
--- docs and lists) and the namespace's own tests (its `*_test.tl`),
--- which no fixture runs or requires: the fixture's run builds every
--- module of its project, and those tests are about half of that build
--- ([`ci.fixture.driver_project`] leaves them out too); else every entry
--- must be a module.
local function copy_flat_dir(source: string, destination: string, data: boolean)
  local names: mut {string} = {}
  for _, name in ipairs((assert(Fs.list(source)))) do
    local module = name:match("%.tl$") ~= nil and not (data and name:match("_test%.tl$") ~= nil)
    local wanted = (module or (data and name:match("%.json$") ~= nil)) and
      assert(Fs.stat(source .. "/" .. name)).kind == "file"
    assert(wanted or data, "invalid fixture source entry: " .. name)
    if wanted then names[#names + 1] = name end
  end
  mkdir(destination)
  for _, name in ipairs(names) do
    write(destination .. "/" .. name, read(source .. "/" .. name))
  end
end

--- The fixture project beneath `work`, made afresh from the namespace of
--- `driver` (ci/driver.tl) and the fixtures beside it: the shared one, or
--- where `group` is given (a fixture's source name) the group's own, so
--- groups running at once never remove one another's. Its build
--- directory goes with it ([`BuildPaths.driven`]): that is outside the
--- project, named by its path, so the fixture before at the same path
--- would otherwise leave its build and what [`place`] put there.
function Orchestration.fixture_project(driver: string, work: string, group?: string): string
  local project = work .. "/fixture-project" .. (if group then "-" .. group else "" end)
  local driver_namespace = Fs.dirname(driver)
  local fixtures_source = driver_namespace .. "/fixtures"
  assert(Fs.remove_tree(project))
  copy_flat_dir(driver_namespace, project .. "/ci", true)
  copy_flat_dir(fixtures_source, project .. "/fixtures", false)
  assert(Fs.remove_tree(BuildPaths.driven(project)))
  return project
end

--- The fixtures (ci/fixtures/<name>_test.tl) whose workers run
--- sandboxed, where the leg sandboxes its suites, and whose verdicts are
--- shared (`fixture`). Each declares with [`Test.policy`] every path it
--- reads of what [`place`] put at o/fixtures/<product|runtime|launcher|
--- format> of its project -- the product, the runtime setup's
--- directory, the launcher contract's or the format decoders' -- so
--- its key holds what each holds, not where the leg keeps it. Each is tied to the parts of the product the leg attests
--- ([`phase_attest`]) that it exercises: the product's `prefix`, its
--- launcher, manifest and cores, which [`fixture_test`] gives it, and
--- the content-keyed artifacts it runs, each by its bytes, so no fixture
--- stands on a verdict another launcher, core or artifact reached
--- (orchestration_test.tl holds these to the prefix). `product` checks
--- the whole product, and declares every file of it; the other fixtures run
--- artifacts of their own setup, and do not declare the product's
--- `cosmic`, whose database moves with every edit to the tool's code
--- though none of theirs runs it.
---
--- A fixture that declares `system` is keyed by what the system's
--- paths hold, a /bin/sh or uname changed under the same packages
--- moving its key; and on the macOS leg, whose workers no sandbox holds
--- (keyed by declaration all the same), by the fixture project's path, so a
--- verdict that turned on that path stands in no project elsewhere.
---
--- The rest run unsandboxed, as before, and share nothing: `format`,
--- `self_rebuild`, `fixed_point` and `self_driven` write a checkout and
--- build it, `format` and `self_driven` with zig and its caches on the host.
--- `launcher_noexec` declares private noexec scratch and runs on Linux
--- only; the ordinary launcher fixture still runs on every platform.
local SANDBOXED_FIXTURES <const>: {string:boolean} = {
  product = true, runtime = true, launcher = true, launcher_packed = true, launcher_noexec = true,
  identity = true,
}

function Orchestration.sandboxed_fixtures(): {string:boolean}
  return SANDBOXED_FIXTURES
end

--- Only the Linux legs can supply the launcher's private noexec grant.
--- Omission elsewhere is no passing noexec verdict.
function Orchestration.noexec_fixture(target: string): boolean
  return target == "x86_64-linux-musl" or target == "aarch64-linux-musl"
end

--- `env`, an operation's environment, made a fixture's `cosmic test`'s:
--- its temporary files under `tmpdir`.
---
--- Given `verdicts`, a fixture of [`sandboxed_fixtures`]: its workers run
--- as the leg's suites' do -- sandboxed where the leg requires it
--- (COSMIC_CI_REQUIRE_SANDBOX, `environment`), keyed by what they declare
--- where it keys by declaration (COSMIC_CI_DECLARED_KEYS) -- and it
--- stands on and keeps the verdicts of the file `verdicts` names,
--- `fixtures.db` beside the leg's `verdicts.db` ([`suite_verdicts`]),
--- which ci.yml restores and saves with them, and stands on none another
--- run reached where the leg's suites do not (`stands`). Its project is
--- made afresh each run ([`Orchestration.fixture_project`]), so what stands is only what
--- the shared file holds, under a key that holds what the fixture
--- declares it reads, the product's prefix among them.
---
--- Without, a fixture that writes a checkout or reads the host beyond
--- what a sandbox gives: its workers unsandboxed, and no verdict but one
--- it reaches itself. It reads the candidate and its products where
--- variables of `env` say (COSMIC_FIXTURE_*), which no key of its holds,
--- so it neither reads nor writes the shared verdicts, whatever the
--- event. Nor can a verdict of its own stand: its project, and its
--- build directory, is made afresh for each run, and it names the file it
--- runs, so none is assumed.
---
--- Its compiles and parses (COSMIC_BUILD_CACHE) are the file `compiles`
--- names, which the leg's fixtures share with one another and with
--- nothing else. Each is a project made afresh of the same sources, so
--- the first to run compiles it and the rest take that work back. It is
--- not the leg's cache, which ci.yml restores and saves
--- (ci/compiles.tl), so no fixture's rows are kept from one run
--- to the next, nor the boot's work taken back. A child a fixture starts
--- takes none ([`Fixture.environment`]): what a fresh tree compiles, and
--- what the tool built from it compiles again (fixed_point_test's
--- cold settles), it must compile and parse. The self-rebuild and fixed-point
--- cases' other rebuilds take a copy of the leg's ([`seed_compiles`]).
---
--- Where the leg promises (COSMIC_TEST_PROMISES), each COSMIC_FIXTURE_* variable `env` sets is promised too (`env:`
--- NAME): a fixture requires each it reads, and the leg's run fails one whose variable the driver did not set, rather
--- than finding it n/a, which a plain `cosmic test` in ci/ does.
function Orchestration.fixture(env: {string:string}, tmpdir: string,
                               compiles: string, verdicts?: string): {string:string}
  local made = Maps.with(env, { TMPDIR = tmpdir, COSMIC_BUILD_CACHE = compiles })
  local promised = env["COSMIC_TEST_PROMISES"]
  if promised ~= nil then
    local names: mut {string} = {}
    for name, value in pairs(env) do
      if String.starts_with(name, "COSMIC_FIXTURE_") and value ~= "" then
        names[#names + 1] = "env:" .. name
      end
    end
    table.sort(names)
    local list: mut {string} = {}
    if promised ~= "" then list[1] = promised end
    for _, name in ipairs(names) do
      list[#list + 1] = name
    end
    made = Maps.with(made, { COSMIC_TEST_PROMISES = table.concat(list, ",") })
  end
  if verdicts ~= nil then
    return Orchestration.shares(Maps.with(made, { COSMIC_VERDICT_CACHE = verdicts }))
  end
  -- Nor is it keyed by what it declares, on a leg whose suites are
  -- (COSMIC_CI_DECLARED_KEYS), by the pinned driver: it shares no verdict
  -- for a key to name. A release that keys every unsandboxed run by
  -- declaration keys it so anyway, and it shares nothing all the same
  -- (COSMIC_VERDICT_CACHE=0); it names each variable it reads.
  return Maps.with(made, { COSMIC_TEST_SANDBOX = "0", COSMIC_VERDICT_CACHE = "0", COSMIC_TEST_NO_SHARED = "1" })
end

--- The environment the fixture ci/fixtures/<source>_test.tl runs in,
--- made of `env`, the operation's (`environment`, its COSMIC_FIXTURE_*
--- among it), by `fixture`: one of [`sandboxed_fixtures`] keeps its
--- verdicts in `fixtures.db` beside the file COSMIC_VERDICT_CACHE of
--- `env` names ([`suite_verdicts`]), and must be given the product its
--- verdicts are keyed by what it declares of what [`fixture_test`] placed; any other shares none.
function Orchestration.fixture_run(source: string, env: {string:string}, tmpdir: string,
                                   compiles: string): {string:string}
  local sandboxed = SANDBOXED_FIXTURES[source] == true
  local verdicts: string? = nil
  if sandboxed then verdicts = Orchestration.suite_verdicts(env, "fixtures") end
  return Orchestration.fixture(env, tmpdir, compiles, verdicts)
end

--- What a sandboxed fixture reads of a setup's output, `from` (the
--- product, the runtime setup's directory, the launcher contract's, the
--- format decoders'), placed at `kind` under
--- `fixtures` of the build directory of the project it runs in: the fixture declares each path
--- it reads there with [`Test.policy`], a grant, so its
--- key holds what each holds, not where the leg keeps it. Only `only`, the
--- names beneath `from` it reads, are copied where it is given: a fixture
--- that reads the product's `prefix` alone is not given the product's
--- `cosmic` and `cosmic.db` to copy.
local record Placement
  kind: string
  from: string
  only?: {string}
end

--- Places each of `placements` in the `fixtures` directory of the
--- build directory the driver builds `project` in ([`Placement`],
--- [`BuildPaths.driven`]), which a fixture declares as `o/fixtures`. A
--- copy, so a fixture is free to run what it is placed without touching
--- the product the leg attests.
local function place(project: string, placements: {Placement})
  for _, placement in ipairs(placements) do
    assert(placement.kind:match("^[%w_]+$"), "invalid fixture placement")
    local where = BuildPaths.driven(project) .. "/fixtures/" .. placement.kind
    assert(Fs.mkdirs(Fs.dirname(where)))
    local only = placement.only
    if only == nil then
      assert(Fs.copy_tree(placement.from, where))
    else
      for _, name in ipairs(only) do
        local target = where .. "/" .. name
        assert(Fs.mkdirs(Fs.dirname(target)))
        local st = assert(Fs.stat(placement.from .. "/" .. name))
        assert(Fs.write(target, read(placement.from .. "/" .. name), st.mode & 0x1ff))
      end
    end
  end
end

local record FixtureSpec
  name: string
  source: string
  timeout_ns: integer
  extra: {string:string}
  placements?: {Placement}
  --- Work done in this process just before the fixture starts.
  setup?: function()
end

--- What a fixture's `cosmic test` is run with: made afresh by
--- [`prepare_fixture`].
local record Prepared
  project: string
  command: {string}
  env: {string:string}
  out: string
  err: string
  --- Where the fixture leaves its figures ([`Fixture.figures_variable`]).
  figures: string
end

--- What a fixture group has prepared, once it has started.
local record FixtureHeld
  mut prepared?: Prepared
  --- When its run was started ([`Clock.monotonic_ns`]).
  mut started_ns?: integer
end

--- Where the fixture `name` keeps its output and diagnostics, under `work`.
local function fixture_diagnostics(work: string, name: string): string
  return work .. "/fixture-test-diagnostics/" .. name
end

--- Makes the fixture `spec`'s project (a group's own where `group` is
--- given, [`Orchestration.fixture_project`]), places its inputs and its diagnostics
--- directory, and says what to run: `jobs` workers where given, else the
--- runner's default.
local function prepare_fixture(c: Context, work: string, spec: FixtureSpec,
                               group?: string, jobs?: integer): Prepared
  local name, source = spec.name, spec.source
  assert(name:match("^[%w-]+$"), "invalid fixture test name")
  assert(source:match("^[%w_]+$"), "invalid fixture test source")
  local setup = spec.setup
  if setup then setup() end
  local project = Orchestration.fixture_project(c.driver, work, group)
  place(project, spec.placements or {})
  local diagnostics = fixture_diagnostics(work, name)
  mkdir(diagnostics)
  mkdir(diagnostics .. "/tmp")
  mkdir(diagnostics .. "/figures")
  -- A work directory a run reuses holds an earlier attempt's figures, which
  -- would be said again if this attempt wrote none.
  for _, stale in ipairs((assert(Fs.list(diagnostics .. "/figures")))) do
    if stale:match("%.figure$") then assert(Fs.remove(diagnostics .. "/figures/" .. stale)) end
  end
  -- No --census: a fixture's run holds too few tests for its key parts
  -- to say much, and an unsandboxed one's are keyed by nothing.
  local own: mut {string:string} = { COSMIC_TEST_TIMEOUT = fixture_test_timeout_s }
  local placements = spec.placements or {}
  if #placements > 0 then
    -- Set only by this run, which placed them: a fixture that reads no
    -- variable but what was placed requires it, so a plain `cosmic test`
    -- in ci/ finds it n/a ([`Fixture.placed`]).
    local kinds: mut {string} = {}
    for _, placement in ipairs(placements) do
      kinds[#kinds + 1] = placement.kind
    end
    table.sort(kinds)
    own["COSMIC_FIXTURE_PLACED"] = table.concat(kinds, ",")
  end
  local env = environment(Maps.with(own, spec.extra))
  local command = { Launch.cosmic() or assert(Proc.executable()), "test" }
  if jobs then
    command[#command + 1] = "--jobs"
    command[#command + 1] = tostring(jobs)
  end
  command[#command + 1] = "fixtures/" .. source .. "_test.tl"
  return { project = project, command = command,
    out = diagnostics .. "/test.out", err = diagnostics .. "/test.err",
    figures = diagnostics .. "/figures",
    -- The path is part of the fixture's declared key, so it must be the same
    -- on every run: `work` is under $RUNNER_TEMP/cosmic-ci/platform.
    env = Maps.with(Orchestration.fixture_run(source, env, diagnostics .. "/tmp",
      work .. "/fixture-compiles.db"), { [Fixture.figures_variable] = diagnostics .. "/figures" }) }
end

local function fixture_run_spec(c: Context, work: string, spec: FixtureSpec): integer
  local prepared = prepare_fixture(c, work, spec)
  local started_ns = Clock.monotonic_ns()
  local status = logged(c, "fixture: " .. spec.name, prepared.command,
    prepared.out, prepared.err, spec.timeout_ns, prepared.project, prepared.env)
  say_bound(spec.name, started_ns, spec.timeout_ns)
  Orchestration.say_figures(spec.name, prepared.figures)
  record_suite(c, "fixture " .. spec.name, status, prepared.out)
  return status
end

local function fixture_test(c: Context, work: string, name: string,
                            source: string, timeout_ns: integer, extra: {string:string},
                            placements?: {Placement}): integer
  return fixture_run_spec(c, work, { name = name, source = source,
    timeout_ns = timeout_ns, extra = extra, placements = placements })
end

--- The fixture `spec` as a [`Orchestration.Group`] for [`run_groups`]. Its
--- project is its own (named for its source), and its `cosmic test` runs
--- `jobs` workers where given. Its log is retained in files and said whole
--- when the group ends, as `logged` says it, so the suite summary a reader
--- or [`record_suite`] parses is unbroken by another group's output.
local function fixture_group(c: Context, work: string, spec: FixtureSpec,
                             jobs?: integer): Orchestration.Group
  -- The preparation, once the group has started.
  local held: FixtureHeld = {}
  return Orchestration.watched_group({
    name = spec.name,
    run = function(): integer return fixture_run_spec(c, work, spec) end,
    start = function(): Runner.Running
      local made = prepare_fixture(c, work, spec, spec.source, jobs)
      held.prepared = made
      held.started_ns = Clock.monotonic_ns()
      local runner, request = request_for(c, made.command, spec.timeout_ns,
        made.project, made.env, made.out, made.err)
      return Runner.spawn(runner, "fixture: " .. spec.name, request)
    end,
    finish = function(outcome: Runner.Outcome): integer
      local made = assert(held.prepared, "fixture group finished before it started")
      local replay_ok = replay(made.out, made.err)
      if outcome.code == 0 then assert(replay_ok, "could not replay retained output") end
      say_bound(spec.name, assert(held.started_ns), spec.timeout_ns)
      Orchestration.say_figures(spec.name, made.figures)
      record_suite(c, "fixture " .. spec.name, outcome.code, made.out)
      return outcome.code
    end,
    abandon = function(_: Runner.Outcome)
      local begun = held.prepared
      if begun ~= nil then
        replay(begun.out, begun.err)
        Orchestration.say_figures(spec.name, begun.figures)
      end
    end,
  }, "fixture: " .. spec.name, function(): (string, string)
    local diagnostics = fixture_diagnostics(work, spec.name)
    return diagnostics .. "/test.out", diagnostics .. "/test.err"
  end)
end

--- The checked core, verified on every leg -- its manifest entry in the
--- checked artifact, read by `decoder` (the contract's
--- format-test-<target>), its range, and that the artifact runs it --
--- and its whole suite run where COSMIC_CI_CHECKED_SUITE is not `skip`.
local function checked_suite(c: Context, target: string, work: string,
                             decoder: string): integer
  local sanitized = BuildPaths.directory(c.root) .. "/sanitized"
  local targets_path = sanitized .. "/targets.tsv"
  local target_id: string? = nil
  local checked_target: string? = nil
  local target_records = read(targets_path)
  for line in target_records:gmatch("[^\n]+") do
    local id, configuration, name =
      line:match("^(%d+)\t(%d+)\t([^\t]+)\t[^\t]+")
    if configuration == "2" and name == "sanitized" then
      assert(not target_id, "multiple sanitized target records")
      target_id = id
    end
  end
  for line in target_records:gmatch("[^\n]+") do
    local id, configuration, name, target_name =
      line:match("^(%d+)\t(%d+)\t([^\t]+)\t([^\t]+)")
    if id == target_id and configuration == "1" and name == "release" then
      assert(not checked_target, "multiple checked target records")
      checked_target = target_name
    end
  end
  assert(target_id ~= nil and checked_target == target, "checked target mapping differs")
  local cosmic = sanitized .. "/bin/cosmic"
  local core = sanitized .. "/cosmic-core"
  local entry = work .. "/checked-entry.txt"
  -- The checked artifact's manifest entry, as the contract's decoder
  -- reads it (as ci/fixtures/product_test.tl reads the product's).
  local s = capture_small(c, "checked manifest entry",
    { decoder, "--inspect", cosmic }, entry, Clock.seconds(30))
  if s ~= 0 then return s end
  local found = Fixture.entry(Fixture.inspection(entry),
    assert(math.tointeger(tonumber(target_id))), 2)
  assert(found, "checked manifest entry is missing: " .. read(entry))
  local offset, length, digest = found.offset, found.length, found.digest
  assert(offset % 16384 == 0,
    "checked manifest entry is unaligned: " .. read(entry))
  local artifact = read(cosmic)
  local raw = read(core)
  assert(length == #raw and #digest == 64, "checked core length/digest invalid")
  local extracted = artifact:sub(offset + 1, offset + length)
  assert(#extracted == length and Hash.hex_sha256(extracted) == digest and
      extracted == raw, "checked core range differs")
  write(work .. "/checked.core", extracted)
  -- The checked core keeps its debug information but names no path of
  -- the run that built it (vendor_libs.zig's `debug_dir` and the generated
  -- map's `-g0`). The checked suite's verdicts are keyed by the core's
  -- image, its debug sections left out (internal/build/core_image.tl). A core
  -- that names the tree root (per commit in CI, place_tree.tl) or the
  -- map's zig-cache directory (new on every relink) in what it loads,
  -- such as an assert's __FILE__, would move every key each run and
  -- stand on none. These are plain finds over the core already read
  -- above, some 35 ms for 38 MB. The tree root may be named under the
  -- checkout's own zig cache (where one is in its build directory, whose vendored
  -- trees' paths the core's assert strings hold; internal/build/vendor_libs.zig's
  -- `debug_dir`), which is no path CI's builds name.
  -- TODO: hold each compile unit's DW_AT_comp_dir to "." here, reading
  -- the core's DWARF, once musl's is (the TODO beside internal/build/vendor_libs.zig's
  -- `debug_dir`): a unit naming the bare tree root is today told from
  -- musl's, which names whichever checkout first built libc, by nothing
  -- a find can see, so only a root followed by a path is refused. No
  -- key moves with a unit's comp_dir (the image leaves it out), so what
  -- this would add is only a checked core the same from every checkout.
  local cache = BuildPaths.directory(c.root) .. "/zig-cache/"
  local at = 1
  while true do
    local leak = raw:find(c.root .. "/", at, true)
    if not leak then break end
    assert(raw:sub(leak, leak + #cache - 1) == cache,
      "the checked core names a path under the tree root " .. c.root ..
        ": a compile lacks vendor_libs.zig's -fdebug-compilation-dir=.")
    at = leak + #cache
  end
  assert(not raw:find("/coverage_map.c", 1, true),
    "the checked core names its generated coverage map's path: " ..
      "the map compiles without build.zig's -g0")
  local expected = tostring(offset) .. "\t" .. tostring(length) .. "\t" .. digest .. "\n"
  -- That the checked artifact runs the checked core: its runtime
  -- context as a chunk run with no tree around it (`cosmic -e`) sees it,
  -- which builds nothing.
  local context = work .. "/checked-context.txt"
  s = capture_small(c, "checked runtime context", { cosmic, "-e",
    "local Store = require('cosmic.store') print(Store.meta('runtime_context'), " ..
      "Store.meta('host'), Store.meta('host_image'))" }, context, Clock.seconds(30))
  if s ~= 0 then return s end
  assert(read(context) == "portable-v1\t" .. target .. "\t" .. digest .. "\n",
    "checked artifact did not execute the checked raw core: " .. read(context))
  -- The suite on the checked core takes twenty minutes where nothing
  -- stands. Most of what it checks is the same on every platform, so the
  -- workflow runs it once, on linux-x86_64's host, beside the legs
  -- rather than after one of them (ci.yml's `checked`: phases `boot`,
  -- `checked-build` and this one). Every leg sets
  -- COSMIC_CI_CHECKED_SUITE=skip, and still builds and verifies the
  -- checked core above, which its fixtures use. macOS also runs the
  -- received-channel regressions: SIGPIPE protection on a channel
  -- whose option was cleared, and cleanup of oversized native rights.
  -- The core's platform-conditional C (__APPLE__, __aarch64__ in
  -- core/syscalls.c, promises.c, spawn.c, ...) the linux-x86_64 suite
  -- never takes runs under the sanitizer on its own leg: macOS's and
  -- aarch64 Linux's skipping legs run, with every test (`--all`), the
  -- modules their list names ([`platform_lists`]).
  if named("COSMIC_CI_CHECKED_SUITE") == "skip" then
    local _, _ = Fs.put(Fs.stderr, "checked suite: skipped on this leg " ..
        "(COSMIC_CI_CHECKED_SUITE=skip)\n")
    -- Such a leg keeps none of the suite's verdicts either, which the job
    -- that runs it keeps in a cache entry of its own. A file left in the
    -- leg's cache, none of whose rows a run reaches, would ride along
    -- whole in every save (ci/verdicts.tl).
    local stale = Orchestration.suite_verdicts(Env.all(), "checked")
    if stale ~= "0" and assert(Fs.status(stale)).exists then
      local removed, trouble = Fs.remove(stale)
      local _, _ = Fs.put(Fs.stderr, if removed then ("checked suite: removed this leg's " .. stale .. "\n") else
        ("checked suite: could not remove " .. stale .. ": " .. tostring(trouble) .. "\n") end)
    end
    local words = Orchestration.platform_words(target, c.root)
    if words == nil then return 0 end
    local argv: mut {string} = { cosmic }
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
    local diagnostics = work .. "/checked-diagnostics"
    mkdir(diagnostics)
    return logged(c, "checked platform tests", argv,
      diagnostics .. "/platform.out", diagnostics .. "/platform.err",
      checked_platform_timeout_ns, c.root, environment({ COSMIC_VERDICT_CACHE = "0" }))
  end
  -- The checked cosmic's first file in the tree, `tool.tl entry`, whose
  -- entry must be the decoder's, under a bound of its own in case it
  -- builds the tree again, so the suite's bound below times the suite.
  local compiled = work .. "/checked-compile.txt"
  local compile_began = Clock.monotonic_ns()
  s = capture_small(c, "checked tool entry", { cosmic,
    c.root .. "/test/portable/tool.tl", "entry", cosmic, target_id, "2" },
    compiled, checked_compile_timeout_ns)
  if s ~= 0 then return s end
  say_bound("checked tool entry", compile_began, checked_compile_timeout_ns, "step")
  assert(read(compiled) == expected,
    "the checked cosmic reads another manifest entry: " .. read(compiled))
  local diagnostics = work .. "/checked-diagnostics"
  mkdir(diagnostics)
  -- c.root/o is not cleared: the sanitized binary's runtime identity
  -- differs from the release one's, so no release verdict can stand.
  -- The bound is a little over a third above what the suite takes when
  -- no verdict stands: 271 s whole (248 to 285 over six main runs of
  -- September 2026) for 1948 tests on a 4-core host, each worker
  -- sandboxed, the checked core running each test about 2.9 times slower
  -- than the release core does; 3709 tests took 395 s locally on four
  -- cores in October 2026, and more than 600 s on CI's, in the merge
  -- queue; 7800 tests took 800 to 1114 s there, and 1700 to 1900 s on
  -- four cores here (see `checked_suite_timeout_ns`).
  -- Where its key holds, it stands on the last run's verdicts as the
  -- local suite does: a commit that moves neither the core nor the
  -- runner keys the checked core by the same digest, since its image
  -- names no path of the run (asserted above), and its debug sections,
  -- where musl's units still name one, are no part of the key
  -- (internal/build/core_image.tl). It keeps its verdicts in checked.db
  -- ([`suite_verdicts`]), and says which key parts a run that stands on
  -- none reached (`--census`, internal/build/test.tl).
  -- --all where it stands on no verdict (`stands`): CI is responsible for
  -- every test then, whatever its build directory holds.
  local checked_argv: mut {string} = { cosmic }
  local checked_run = Orchestration.suite_run({
    COSMIC_VERDICT_CACHE = Orchestration.suite_verdicts(Env.all(), "checked"),
    COSMIC_TEST_TIMEOUT = checked_suite_test_timeout_s })
  for _, word in ipairs(with_census(checked_run.words)) do
    checked_argv[#checked_argv + 1] = word
  end
  -- A train and a manual run of a branch run the suite in
  -- shares, each a job of its own (COSMIC_CI_CHECKED_SHARD, `I/N`;
  -- ci.yml's `checked`). A share cannot check the C functions alone,
  -- which only a whole run's tests all enter: it writes the ones its
  -- tests did not enter (COSMIC_TEST_UNENTERED, [`checked_unentered`]),
  -- and the `ci` gate fails for one no share entered
  -- (ci/unentered.tl). The scheduled run and a manual run of main
  -- run it whole.
  local share = named("COSMIC_CI_CHECKED_SHARD")
  local checked_env = Orchestration.deadlined(checked_run.env, checked_suite_timeout_ns, checked_margin_ns)
  local unentered = Orchestration.checked_unentered(share, named("RUNNER_TEMP"))
  if unentered ~= nil then
    assert(Fs.mkdirs(unentered:match("^(.*)/[^/]*$") or "."))
    checked_env = Maps.with(checked_env, { COSMIC_TEST_UNENTERED = unentered })
  end
  s = logged(c, "checked suite", Orchestration.with_share(checked_argv, share),
    diagnostics .. "/checked-test.out", diagnostics .. "/checked-test.err",
    checked_suite_timeout_ns, c.root, checked_env)
  record_suite(c, "checked", s, diagnostics .. "/checked-test.out")
  write(diagnostics .. "/checked-test.status", tostring(s) .. "\n")
  -- The suite's per-test times and verdicts (its `runs` rows), which
  -- the workflow uploads with the diagnostics when the leg fails: what
  -- a timeout here leaves to read, since the suite's output names no
  -- times, and what says which tests the checked core runs slowest.
  -- With its write-ahead log, which holds what a run committed and has
  -- not yet copied into the file.
  for _, name in ipairs({ "build.db", "build.db-wal" }) do
    if assert(Fs.status(BuildPaths.directory(c.root) .. "/" .. name)).exists then
      write(diagnostics .. "/" .. name, read(BuildPaths.directory(c.root) .. "/" .. name))
    end
  end
  return s
end

--- The status of a snapshot, kept where the function that takes it under `pcall` can set it.
local record Snapped
  mut status: integer
end

local function snapshot(c: Context, diagnostics: string, label: string,
                        cosmic: string): integer
  assert(label:match("^[%w-]+$"), "invalid snapshot label")
  local candidate = assert(Fs.absolute(c.root))
  local destination = assert(Fs.absolute(diagnostics))
  assert(destination ~= candidate and
      not String.starts_with(destination, candidate .. "/"),
    "snapshot path must be outside candidate checkout")
  local out = destination .. "/" .. label
  -- An earlier attempt's, where a phase is run again on the same work directory.
  assert(Fs.remove_tree(out))
  mkdir(out)
  -- The file, and beside it what SQLite reads with it: a rollback
  -- journal, or the write-ahead log the working database is kept in
  -- (internal/build/work.tl), which holds the commits not yet copied into the file.
  local sidecars <const> = { "build.db-journal", "build.db-wal" }
  write(out .. "/build.db", read(BuildPaths.directory(c.root) .. "/build.db"))
  for _, name in ipairs(sidecars) do
    if assert(Fs.status(BuildPaths.directory(c.root) .. "/" .. name)).exists then
      write(out .. "/" .. name, read(BuildPaths.directory(c.root) .. "/" .. name))
    end
  end
  local hashes = hash(out .. "/build.db") .. "  build.db\n"
  for _, name in ipairs(sidecars) do
    if assert(Fs.status(out .. "/" .. name)).exists then
      hashes = hashes .. hash(out .. "/" .. name) .. "  " .. name .. "\n"
    end
  end
  write(out .. "/hashes.sha256", hashes)
  State.external_path(Fs.temp_dir() .. "/probe", c.root)
  local inspect = assert(Fs.mkdtemp("cosmic-work-db-integrity-"))
  local integrity: Snapped = { status = 1 }
  local called, answer = pcall(function()
    write(inspect .. "/build.db", read(out .. "/build.db"))
    for _, name in ipairs(sidecars) do
      if assert(Fs.status(out .. "/" .. name)).exists then
        write(inspect .. "/" .. name, read(out .. "/" .. name))
      end
    end
    write(inspect .. "/work_db_integrity.tl",
      read(c.root .. "/ci/testdata/portable/work_db_integrity.tl"))
    integrity.status = logged(c, label .. " integrity",
      { cosmic, "work_db_integrity.tl", "--recover-copy", "build.db" },
      out .. "/integrity.out", out .. "/integrity.err", Clock.seconds(30), inspect)
  end)
  local removed, remove_trouble = Fs.remove_tree(inspect)
  assert(removed and not assert(Fs.status(inspect)).exists,
    "could not remove disposable integrity directory: " ..
      tostring(remove_trouble))
  if not called then error(answer) end
  return integrity.status
end

--- What a suite called `name` that met `suite_timeout_ns` says of it:
--- the whole run's bound, not a test's.
local function suite_timed_out(name: string): string
  return name .. " suite: timed out (status 124): it ran past its " ..
    tostring(suite_timeout_ns // Clock.seconds(1)) ..
    " s bound (suite_timeout_ns in ci/orchestration.tl), not past a test's\n"
end

--- What the tree at `root` holds ([`ci.tree_writes`]), less the build directory where it is under it (a fixture's tree):
--- nil and why where it cannot be walked, or the build directory cannot be named.
local function tree_now(root: string): {string: string}?, string
  local ok, built = pcall(BuildPaths.directory, root)
  if not ok or not built is string then
    return nil, "naming the build directory: " .. tostring(built)
  end
  return TreeWrites.snapshot(root, built)
end

--- Whether the suite `name` wrote into the checkout at `root`: 1, saying each path, where the tree changed from
--- `before`, which only an unsandboxed leg lets a test do; 0 where it did not, or where the tree could not be listed
--- (`trouble`), which is said and fails nothing.
local function tree_written(root: string, name: string, before: {string: string}?, trouble: string): integer
  local after, after_trouble = tree_now(root)
  if before == nil or after == nil then
    local _, _ = Fs.put(Fs.stderr, name .. " suite: could not tell what it wrote into the tree: " ..
        (if before == nil then trouble else after_trouble end) .. "\n")
    return 0
  end
  local changed = TreeWrites.changed(before, after)
  if #changed == 0 then return 0 end
  local _, _ = Fs.put(Fs.stderr, name .. " suite: a test wrote into the checkout, which a test may not " ..
      "(doc/testing.md); the Linux sandbox holds the tree read-only, so run its tests with COSMIC_TEST_SANDBOX=0 " ..
      "to find it:\n  " .. table.concat(changed, "\n  ") .. "\n")
  return 1
end

--- One suite of `c`'s candidate, run by `executable`, `env` added to
--- its environment.
local function suite(c: Context, name: string, executable: string,
                     diagnostics: string, env?: {string:string}): integer
  mkdir(diagnostics)
  local out = diagnostics .. "/" .. name .. "-test.out"
  local err = diagnostics .. "/" .. name .. "-test.err"
  local run = Orchestration.suite_run(env)
  local values = if name == "portable" then Orchestration.portable_promise(run.env) else run.env end
  -- What an earlier attempt left: its boundary would otherwise pass for this run's.
  assert(Fs.remove_tree(diagnostics .. "/" .. name .. "-boundary"))
  -- Its key parts said, as the checked suite's are, for its row.
  local words = with_census(run.words)
  local argv: mut {string} = { executable }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  -- What the tree holds before the suite, to tell what a test wrote into it ([`ci.tree_writes`]).
  local before, before_trouble = tree_now(c.root)
  local began = Clock.monotonic_ns()
  local status = logged(c, name .. " suite", argv, out, err,
    suite_timeout_ns, c.root, Orchestration.deadlined(values, suite_timeout_ns, suite_margin_ns))
  local wrote = tree_written(c.root, name, before, before_trouble)
  say_bound(name, began, suite_timeout_ns, "suite")
  record_suite(c, name, status, out)
  write(diagnostics .. "/" .. name .. "-test.status", tostring(status) .. "\n")
  local snapped: Snapped = { status = 1 }
  local snap_called, snap_answer = pcall(function()
    snapped.status = snapshot(c, diagnostics, name .. "-immediate", executable)
  end)
  local snapshot_status = snapped.status
  if not snap_called then
    local _, _ = Fs.put(Fs.stderr, tostring(snap_answer) .. "\n")
  end
  if status == 124 then
    local _, _ = Fs.put(Fs.stderr, suite_timed_out(name))
  elseif status ~= 0 then
    local _, _ = Fs.put(Fs.stderr,
      name .. " suite: failed (status " .. tostring(status) .. ")\n")
  end
  if status ~= 0 then return status end
  if wrote ~= 0 then return wrote end
  if snapshot_status ~= 0 then return snapshot_status end
  return 0
end

local function archive(c: Context, destination: string): integer
  assert(not assert(Fs.status(destination)).exists, "archive destination already exists: " .. destination)
  mkdir(destination)
  local tar = destination .. ".tar"
  local status = checked(c, "tracked source archive",
    { "/usr/bin/env", "git", "-C", c.root, "archive", "--output", tar, "HEAD" })
  if status ~= 0 then return status end
  status = step(c, "tracked source extract", function(): boolean, string
    local written, trouble = Archive.extract(tar, destination,
      { links = "create", filter = function(_path: string): boolean return true end })
    if written == nil then return false, tostring(trouble) end
    return true, ""
  end)
  assert(not assert(Fs.status(destination .. "/o")).exists, "tracked source archive holds o/")
  return status
end

local targets: {string:boolean} = {
  ["x86_64-linux-musl"] = true, ["aarch64-linux-musl"] = true, ["aarch64-macos"] = true }

--- The system each target's host program runs on, as `cosmic pack --arch` names it: the release asset
--- `cosmic-<system>` ([`ci.prerelease`]).
local host_systems <const>: {string:string} = {
  ["x86_64-linux-musl"] = "linux-x86_64", ["aarch64-linux-musl"] = "linux-aarch64", ["aarch64-macos"] = "macos-arm64" }

local record PlatformContext
  trailing?: string
  operation: Context
  root: string
  target: string
  work: string
  product: string
  contract: string
  runtime: string
  local_diagnostics: string
  portable_diagnostics: string
  fresh: string
end

--- The candidate's cores and boot, on a fresh checkout: the `build`
--- phase without its native suite. It is all the `boot` phase runs, for
--- a job that runs no native suite (ci.yml's `checked`,
--- `checked-narrowing` and `format`) and for `ci/run-local boot`.
local function boot(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  assert(not assert(Fs.status(BuildPaths.directory(root) .. "/build.db")).exists, "build requires fresh working database")
  -- zig's caches are used where CI restored them: its global cache
  -- (COSMIC_ZIG_GLOBAL_CACHE, internal/build/zig.tl) and the project cache, the
  -- zig-cache under COSMIC_ZIG_CACHE_SEED (see `operation`). A
  -- local run (ci/run-local) keeps its own there from run to run, and starts it, where there is none, as a copy of the
  -- project cache COSMIC_ZIG_CACHE_FROM names, a developer's shared one.
  local seed = named("COSMIC_ZIG_CACHE_SEED")
  local from = named("COSMIC_ZIG_CACHE_FROM")
  local cache = if seed then seed .. "/zig-cache" else nil end
  if seed ~= nil and from ~= nil and not assert(Fs.status(seed .. "/zig-cache")).exists and
      assert(Fs.status(from)).is_dir then
    local source: string = from
    local kept: string = seed
    local copied = step(c, "start zig-cache", function(): boolean, string
      -- Named only once whole: a copy cut off would hold manifests of outputs it lacks, which fail a build.
      local partial = kept .. "/zig-cache.partial"
      local cleared, unclear = Fs.remove_tree(partial)
      if not cleared then return false, tostring(unclear) end
      local copied_tree, copy_why = Fs.copy_tree(source, partial)
      if not copied_tree then return false, tostring(copy_why) end
      local named_it, unnamed = Fs.rename(partial, kept .. "/zig-cache")
      if not named_it then return false, tostring(unnamed) end
      return true, ""
    end)
    if copied ~= 0 then return copied end
  end
  -- A cache named but absent costs a cold compile of vendor/ and core/
  -- (minutes) and fails nothing, so say so where the log shows it.
  if cache ~= nil and not assert(Fs.status(cache)).is_dir then
    local _, _ = Fs.put(Fs.stderr, "build: no zig-cache at " .. cache ..
        "; compiling from nothing\n")
  end
  -- A restore or a copy gives every file of zig's caches a new inode,
  -- which zig 0.17 reads as a changed C source (ci/zig_restat.tl).
  if cache then
    local restat = ZigRestat.run(root, cache, named("COSMIC_ZIG_GLOBAL_CACHE"))
    local _, _ = Fs.put(Fs.stderr, restat.out .. restat.err)
  end
  -- What changes in CI's restored caches after this is what the build
  -- wrote, not the restat (.github/scripts/zig-core-delta.sh collect):
  -- a restat rewrites every manifest, which the next restore's restat
  -- would rewrite again.
  if seed then
    local marked, why = Fs.write(seed .. ".restored", "")
    if not marked then
      local _, _ = Fs.put(Fs.stderr, "build: could not mark " .. seed .. ".restored: " .. tostring(why) .. "\n")
    end
    -- The kernel stamps a ctime at its timer's tick (1 to 4 ms), and a
    -- file zig wrote in the marker's tick would read as no newer.
    local _, _ = Clock.sleep(Clock.ms(20))
  end
  -- Every core: what CI verifies is the tool that carries them all, the one
  -- a release is made of; a bare `boot` writes a tool of the host's core alone.
  -- A tree with a file the compiler refuses, be it a test alone, gets no tool
  -- (COSMIC_BOOT_WHOLE): the job cannot pass, so it ends here and not after its suite.
  local unfinished = (seed or "") .. ".unfinished"
  -- Left where a signal or a failure ends the build, whose cache ci/run-local then starts again.
  if seed then assert(Fs.write(unfinished, "")) end
  local s = checked(c, "core build and boot", { root .. "/bin/zig", "build", "cores", "boot", "-Dboot-cores=all" }, 0,
    nil, environment({ COSMIC_BOOT_WHOLE = "1" }))
  -- A tree the compiler refuses is refused once the cores are built (above), or before zig runs: the cache is whole.
  if seed and (s == 0 or s == TREE_REFUSED) then assert(Fs.remove(unfinished)) end
  return s
end

--- The list, in the checkout, of the test modules whose code takes a
--- path only macOS takes, each with why.
local darwin_list <const> = "ci/darwin-tests.txt"

--- The test modules `text`, a darwin list's, names: one path a line,
--- with what a `#` starts and blank lines left out.
function Orchestration.darwin_modules(text: string): {string}
  local modules: mut {string} = {}
  for line in text:gmatch("[^\n]+") do
    local path = String.trim((line:gsub("#.*$", "")))
    if path ~= "" then modules[#modules + 1] = path end
  end
  return modules
end

--- The `cosmic test` words of the darwin suite, given `words`, the
--- native suite's ([`test_words`]), and `modules`, the darwin list's
--- ([`darwin_modules`]): `--all` over those modules where the native
--- suite stands on verdicts, so none of them stands on one. A macOS verdict keyed by declarations
--- keeps standing after an input changes that only the macOS branch
--- reads and no declaration names: the leg's workers are unsandboxed,
--- and a Linux leg's sandbox never takes that branch. Nil on a run of every test already (the scheduled
--- run, the backstop).
function Orchestration.darwin_words(words: {string}, modules: {string}): {string}?
  if #modules == 0 then return nil end
  for _, word in ipairs(words) do
    if word == "--all" then return nil end
  end
  local out: mut {string} = { "test", "--all", "--census" }
  for _, module in ipairs(modules) do
    out[#out + 1] = module
  end
  return out
end

--- Whether the native suite whose stdout is `text` and exit status
--- `code` passed having run every test of the tree, none standing on a
--- verdict, as after a core change: then it ran
--- each listed module on this leg already. Not where it ran a share
--- (its summary names one) or chose no test at all.
function Orchestration.native_ran_every(text: string, code: integer): boolean
  local reading = SuiteOutput.read(text, code)
  local figures, status = reading.figures, reading.status
  return status == "pass" and figures.stood == 0 and (figures.ran or 0) > 0 and
    not (figures.sandbox or ""):find("shard", 1, true)
end

--- The darwin suite ([`darwin_words`]), on the macOS leg alone, on the
--- tree `boot` built, in the native suite's environment, with a row of
--- its own, "darwin", which says the listed modules ran -- or nothing,
--- said on stderr, where the native suite ran every test already
--- ([`native_ran_every`]). A phase of its
--- own, after `local-boundary`: it writes the working database, which
--- the boundary holds unchanged since the native suite.
local function phase_darwin_suite(p: PlatformContext): integer
  if p.target ~= "aarch64-macos" then return 0 end
  local c = p.operation
  local listed, trouble = Fs.read(c.root .. "/" .. darwin_list)
  if listed == nil then
    local _, _ = Fs.put(Fs.stderr, "darwin suite: cannot read " .. darwin_list .. ": " ..
        tostring(trouble) .. "\n")
    return 1
  end
  local darwin_run = Orchestration.suite_run(Orchestration.suite_env("local", p.work, Env.all()))
  local words = Orchestration.darwin_words(darwin_run.words, Orchestration.darwin_modules(listed))
  if words == nil then return 0 end
  local native = p.local_diagnostics .. "/local-test"
  if assert(Fs.status(native .. ".out")).exists and
      assert(Fs.status(native .. ".status")).exists then
    local code = math.tointeger(tonumber((read(native .. ".status"):gsub("%s+$", ""))))
    if code ~= nil and Orchestration.native_ran_every(read(native .. ".out"), code) then
      local _, _ = Fs.put(Fs.stderr, "darwin suite: the native suite ran every test here, none " ..
          "standing, so the listed modules ran on this leg already\n")
      return 0
    end
  end
  local values = darwin_run.env
  local argv: mut {string} = { BuildPaths.directory(p.root) .. "/bin/cosmic" }
  for _, word in ipairs(words) do
    argv[#argv + 1] = word
  end
  mkdir(p.local_diagnostics)
  local out = p.local_diagnostics .. "/darwin-test.out"
  local before, before_trouble = tree_now(c.root)
  local began = Clock.monotonic_ns()
  local status = logged(c, "darwin suite", argv, out,
    p.local_diagnostics .. "/darwin-test.err", suite_timeout_ns, c.root,
    Orchestration.deadlined(values, suite_timeout_ns, suite_margin_ns))
  local wrote = tree_written(c.root, "darwin", before, before_trouble)
  say_bound("darwin", began, suite_timeout_ns, "suite")
  record_suite(c, "darwin", status, out)
  if status == 124 then
    local _, _ = Fs.put(Fs.stderr, suite_timed_out("darwin"))
  elseif status ~= 0 then
    local _, _ = Fs.put(Fs.stderr, "darwin suite: failed (status " .. tostring(status) .. ")\n")
  end
  if status ~= 0 then return status end
  return wrote
end

--- `values`, the environment of a suite on the release core, without the promise of `checked`. The checked job's leg
--- promises it, the sanitized core's instruments, which a run on the release core lacks: a held run would fail every test
--- that requires it, where it should find it not applicable. The `checked` phase runs those on the core that has them.
local function release_promises(values: {string:string}): {string:string}
  local promised: mut {string} = {}
  for name in (values["COSMIC_TEST_PROMISES"] or ""):gmatch("[^,]+") do
    if name ~= "checked" then promised[#promised + 1] = name end
  end
  return Maps.with(values, { COSMIC_TEST_PROMISES = table.concat(promised, ",") })
end

--- 0 where the checked run `what`, whose stdout is the file `out`, carried checks, else 1, saying so. A run that prints no
--- "run-time types" line (the summary of a checked run) was not one: its modules carried no checks. Nor was one whose
--- compile wrote no check, however many of its tests stood: the line counts what the compile wrote (cache hits
--- included), not what the workers met.
local function carried_checks(what: string, out: string): integer
  local text = read(out)
  if text:find("test: run-time types:", 1, true) == nil then
    local _, _ = Fs.put(Fs.stderr, what .. ": the run reported nothing of the checks, so it carried none\n")
    return 1
  end
  local wraps, checks = text:match("test: run%-time types: (%d+) fact wraps? and (%d+) parameter checks? written")
  if wraps == nil or wraps == "0" or checks == "0" then
    local _, _ = Fs.put(Fs.stderr, what .. ": the compile wrote " ..
        String.counted(math.tointeger(tonumber(wraps or "0")) or 0, "fact wrap") .. " and " ..
        String.counted(math.tointeger(tonumber(checks or "0")) or 0, "parameter check") .. ", so the run carried none\n")
    return 1
  end
  return 0
end

--- The whole suite on a checked run (`cosmic test --check-types`), on the
--- linux-x86_64 target alone: each read the checker narrowed by a test is
--- written as a check of the test's fact, and a test that meets a read
--- whose fact is false fails there ("fact violated at <file>:<y>:<x>",
--- doc/testing.md's "checked narrowing"). A checked run stands on verdicts of its own, kept in `narrowing.db`
--- ([`suite_verdicts`]): where [`stands`] says it may, it runs the tests whose key moved, else every test
--- (`--all`). ci.yml runs it in the `checked` job's `narrowing` phase, after `boot`. It need make no check that some test enters
--- each C function (internal/build/test.tl): that check
--- is held on this core by the linux-x86_64 leg's whole native suite in every
--- run, since a checked run enters no C function a plain one does not:
--- the tests that run differently in a checked run only skip there.
--- A test that runs in a checked run and no plain one would end that, and this
--- phase must then make the check itself.
local function phase_checked_narrowing(p: PlatformContext): integer
  if p.target ~= "x86_64-linux-musl" then return 0 end
  local c = p.operation
  -- Its verdicts are in `narrowing.db`, a file of its own in the directory ci.yml saves and restores
  -- ([`suite_verdicts`]), on which the run stands where it may (`stands`) and which `--census` says the
  -- misses of.
  local run = Orchestration.suite_run({
    COSMIC_VERDICT_CACHE = Orchestration.suite_verdicts(Env.all(), "narrowing"),
    COSMIC_TEST_TIMEOUT = checked_narrowing_test_timeout_s })
  local argv: mut {string} = { BuildPaths.directory(p.root) .. "/bin/cosmic" }
  for at, word in ipairs(with_census(run.words)) do
    argv[#argv + 1] = word
    if at == 1 then argv[#argv + 1] = "--check-types" end
  end
  mkdir(p.local_diagnostics)
  local out = p.local_diagnostics .. "/checked-narrowing-test.out"
  local values = release_promises(run.env)
  -- A train and a manual run of a branch run it in shares, each a job of its own
  -- (COSMIC_CI_NARROWING_SHARD, `I/N`; ci.yml's `checked`, phase `narrowing`), as the checked suite's.
  local status = logged(c, "checked narrowing", Orchestration.with_share(argv, named("COSMIC_CI_NARROWING_SHARD")), out,
    p.local_diagnostics .. "/checked-narrowing-test.err", checked_narrowing_timeout_ns, c.root,
    Orchestration.deadlined(values, checked_narrowing_timeout_ns, checked_margin_ns))
  return if status == 0 then carried_checks("checked narrowing", out) else status end
end

--- The native suite, on the tree `boot` built: the `build` phase
--- without its boot, which ci.yml's legs run as steps of their own.
local function phase_local_suite(p: PlatformContext): integer
  return suite(p.operation, "local", BuildPaths.directory(p.root) .. "/bin/cosmic", p.local_diagnostics,
    Orchestration.suite_env("local", p.work, Env.all()))
end

--- The `cosmic test` words that run the test modules `text` names, with spaces between, each test again whatever
--- stood; nil where `exists` finds none of their files. A word that is no module's name raises.
function Orchestration.named_words(text: string, exists: function(path: string): boolean): {string}?
  local words: mut {string} = { "test", "--all" }
  for module in text:gmatch("%S+") do
    assert(module:find("^[%w_%.]+_test$") ~= nil, "COSMIC_CI_NAMED_TESTS names no test module: " .. module)
    local path = module:gsub("%.", "/") .. ".tl"
    if exists(path) then words[#words + 1] = path end
  end
  return if #words > 2 then words else nil end
end

--- The `cosmic test` words `text` gives, with spaces between, each test again whatever stood. `cosmic test` refuses
--- one that names nothing. An option raises, and so does no word at all: the run would be of the whole tree, or of nothing.
function Orchestration.given_words(text: string): {string}
  local words: mut {string} = { "test", "--all" }
  for word in text:gmatch("%S+") do
    assert(word:sub(1, 1) ~= "-", "COSMIC_CI_TEST_WORDS names no test with " .. word)
    words[#words + 1] = word
  end
  assert(#words > 2, "COSMIC_CI_TEST_WORDS names no test")
  return words
end

--- Some tests, as the native suite would run them: those COSMIC_CI_TEST_WORDS gives ([`Orchestration.given_words`],
--- tests.yml's), or else the modules COSMIC_CI_NAMED_TESTS names ([`Orchestration.named_words`]): find.yml's, at one
--- commit of a train (ci/find.tl). A module this commit does not hold yet fails nothing here. With neither set, it raises.
--- Where the worker is a checked suite's, they run as that one runs them: on the checked core, built here, or on a checked run.
local function phase_named_suite(p: PlatformContext): integer
  local c = p.operation
  local text, modules = named("COSMIC_CI_TEST_WORDS"), named("COSMIC_CI_NAMED_TESTS")
  local words = if modules == nil then Orchestration.given_words(text or "")
    else Orchestration.named_words(modules, function(path: string): boolean
      return assert(Fs.status(c.root .. "/" .. path)).exists
    end) end
  if words == nil then
    local _, _ = Fs.put(Fs.stderr, "named suite: this commit holds none of the modules\n")
    return 0
  end
  local core, types = c.worker == "linux-x86_64-checked", c.worker == "linux-x86_64-checked-narrowing"
  if core then
    local built = checked(c, "checked build", { p.root .. "/bin/zig", "build", "sanitized", "-Dboot-cores=all" })
    if built ~= 0 then return built end
  end
  local argv: mut {string} = { BuildPaths.directory(p.root) .. (if core then "/sanitized" else "" end) .. "/bin/cosmic" }
  for at, word in ipairs(words) do
    argv[#argv + 1] = word
    if at == 1 and types then argv[#argv + 1] = "--check-types" end
  end
  mkdir(p.local_diagnostics)
  local timeout = if modules == nil then given_timeout_ns else named_timeout_ns end
  local values = if core then { COSMIC_VERDICT_CACHE = "0", COSMIC_TEST_TIMEOUT = checked_suite_test_timeout_s }
    elseif types then Maps.with(Orchestration.suite_env("local", p.work, Env.all()), { COSMIC_TEST_TIMEOUT = checked_narrowing_test_timeout_s })
    else Orchestration.suite_env("local", p.work, Env.all()) end
  local env = Orchestration.suite_run(values).env
  return logged(c, "named suite", argv, p.local_diagnostics .. "/named-test.out", p.local_diagnostics .. "/named-test.err",
    timeout, c.root, Orchestration.deadlined(if types then release_promises(env) else env end, timeout,
      if core or types then checked_margin_ns else suite_margin_ns end))
end

--- The tests `pick` takes ([`ci.changed_tests`]) of the paths COSMIC_CI_FORMAT_CHANGED lists, over the projection of the
--- booted tree. Where the list cannot be read it takes them of `otherwise`, or none, said on stderr, where that is
--- nil. `what` names the run.
local function changed_tests(p: PlatformContext, what: string, otherwise: string?,
                             pick: function(db: Sqlite.Handle, listed: string): {string}): {string}
  local read_list, trouble = Fs.read(named("COSMIC_CI_FORMAT_CHANGED") or "")
  local listed = read_list or otherwise
  if listed == nil then
    local _, _ = Fs.put(Fs.stderr, what .. ": what changed is not known, so a train runs these first: " ..
        tostring(trouble) .. "\n")
    return {}
  end
  local db = assert(Sqlite.open(BuildPaths.directory(p.root) .. "/cosmic.db"))
  local files = pick(db, listed)
  assert(db:close())
  if #files == 0 then
    local _, _ = Fs.put(Fs.stderr, what .. ": this change reaches none\n")
  end
  return files
end

--- The test modules a pull request changed ([`ChangedTests.modules`]), for the run `what`.
local function changed_modules(p: PlatformContext, what: string): {string}
  return changed_tests(p, what, nil, function(db: Sqlite.Handle, listed: string): {string}
    local chosen = ChangedTests.modules(db, listed)
    if chosen.left_out > 0 then
      local _, _ = Fs.put(Fs.stderr, what .. ": " .. String.counted(chosen.left_out, "changed test module") ..
          " past the first " .. tostring(#chosen.files) .. " left to a train\n")
    end
    return chosen.files
  end)
end

--- Where the output of the run `what` goes, less its extension.
local function changed_stem(p: PlatformContext, what: string): string
  return p.local_diagnostics .. "/" .. what:gsub(" ", "-")
end

--- Runs `files` by `cosmic`, a path under the build directory, as `what`, with `flags` after `test --all`, in `env`.
local function changed_run(p: PlatformContext, what: string, cosmic: string, flags: {string}, files: {string},
                           env: {string:string}): integer
  local argv: mut {string} = { BuildPaths.directory(p.root) .. "/" .. cosmic, "test", "--all" }
  for _, words in ipairs({ flags, files }) do
    for _, word in ipairs(words) do
      argv[#argv + 1] = word
    end
  end
  mkdir(p.local_diagnostics)
  local stem = changed_stem(p, what)
  return logged(p.operation, what, argv, stem .. ".out", stem .. ".err", changed_timeout_ns, p.root,
    Orchestration.deadlined(env, changed_timeout_ns, checked_margin_ns))
end

--- The test modules a pull request changed, on a checked run, as a train's `checked-narrowing` phase runs them.
local function phase_changed_types(p: PlatformContext): integer
  local what = "changed tests with type checks"
  local files = changed_modules(p, what)
  if #files == 0 then return 0 end
  local run = Orchestration.suite_run(Maps.with(Orchestration.suite_env("local", p.work, Env.all()),
    { COSMIC_TEST_TIMEOUT = checked_narrowing_test_timeout_s }))
  local status = changed_run(p, what, "bin/cosmic", { "--check-types" }, files, run.env)
  return if status == 0 then carried_checks(what, changed_stem(p, what) .. ".out") else status end
end

--- The test modules a pull request changed, as the macOS leg runs them: unsandboxed, so a worker is given whole
--- stores and sees the host's files, by a run that stands in for a platform without what only Linux has
--- (COSMIC_TEST_PLATFORM), so that a module macOS does not run is n/a, under that leg's promises and test limits. A test
--- that asks which system it is on still takes its Linux branch. As on that leg, a test that writes into the checkout fails the run.
local function phase_changed_unsandboxed(p: PlatformContext): integer
  local what = "changed tests unsandboxed"
  local files = changed_modules(p, what)
  if #files == 0 then return 0 end
  local run = Orchestration.suite_run(Maps.with(Orchestration.suite_env("local", p.work, Env.all()),
    { COSMIC_WORKER = "macos-aarch64", COSMIC_CI_REQUIRE_SANDBOX = "0", COSMIC_TEST_SANDBOX = "0",
      COSMIC_TEST_PLATFORM = "other" }))
  local before, trouble = tree_now(p.root)
  local status = changed_run(p, what, "bin/cosmic", {}, files, run.env)
  local wrote = tree_written(p.root, what, before, trouble)
  return if status == 0 then wrote else status end
end

--- The test modules that need the checked core and load what a pull request changed ([`ChangedTests.checked`]), on that
--- core, which `assemble` built: all of them where what changed is not known, as for a change to the core. The run
--- promises what the checked job's leg does, so it fails where the core is not the checked one. A failure may be
--- main's: a train runs only a share of the checked suite.
local function phase_changed_core(p: PlatformContext): integer
  local what = "tests of the checked core"
  local files = changed_tests(p, what, "build.zig\n", ChangedTests.checked)
  if #files == 0 then return 0 end
  local run = Orchestration.suite_run({ COSMIC_WORKER = "linux-x86_64-checked", COSMIC_VERDICT_CACHE = "0",
    COSMIC_TEST_TIMEOUT = checked_suite_test_timeout_s })
  local status = changed_run(p, what, "sanitized/bin/cosmic", {}, files, run.env)
  if status ~= 0 then
    local _, _ = Fs.put(Fs.stderr, what .. ": where the change is not at fault, main may fail them alone: a train that " ..
        "leaves the core as it is runs a quarter of the checked suite\n")
  end
  return status
end

--- `boot`, then the native suite (`local-suite`): ci/run-local's first
--- phase.
local function phase_build(p: PlatformContext): integer
  local s = boot(p)
  if s ~= 0 then return s end
  return phase_local_suite(p)
end

--- What the `checked` phase reads, on a booted tree, where assemble
--- does not run first (ci.yml's `checked` job): the checked build, and
--- the target's format decoder where the format-contract fixture would
--- leave it in the contract. The decoder is only built here, not
--- checked: that is the fixture's, on every leg.
local function phase_checked_build(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local s = checked(c, "checked build", { root .. "/bin/zig", "build", "sanitized", "-Dboot-cores=all" })
  if s ~= 0 then return s end
  s = checked(c, "format decoder build", { root .. "/bin/zig", "build", "portable-format-" .. p.target })
  if s ~= 0 then return s end
  local format = p.contract .. "/format"
  local decoder = format .. "/format-test-" .. p.target
  assert(not assert(Fs.status(decoder)).exists, "format decoder already exists: " .. decoder)
  mkdir(format)
  write(decoder, read(BuildPaths.directory(root) .. "/portable-fixture/format/format-test-" .. p.target))
  return step(c, "format decoder mode", function(): boolean, string
    return chmodded(decoder, 0x1ed)
  end)
end

local function phase_local_boundary(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local local_d = p.local_diagnostics
  local s = snapshot(c, local_d, "local-boundary", BuildPaths.directory(root) .. "/bin/cosmic")
  if s ~= 0 then return s end
  assert(read(local_d .. "/local-immediate/hashes.sha256") == read(local_d .. "/local-boundary/hashes.sha256"), "local database changed across boundary")
  return 0
end

--- What the candidate's own sandbox (core/process.h's `Sandbox`) can
--- hold a child to on this worker, part by part, as
--- internal/build/sandbox_probe.tl finds it, written to the run's summary: whether
--- a test run here could be confined to its declared inputs at all.
--- Where COSMIC_CI_REQUIRE_SANDBOX=1 it fails when a part a confined test
--- needs did not hold: ci.yml gives each Linux leg what the sandbox needs
--- and sets it there, so a refusal means the leg lost it. Elsewhere (a
--- ci/run-local on a host that refuses a namespace) it only reports.
--- The report goes to the summary either way.
local function phase_sandbox(p: PlatformContext): integer
  local c = p.operation
  local report = p.work .. "/sandbox-probe.md"
  local s = capture_small(c, "sandbox probe", { BuildPaths.directory(p.root) .. "/bin/cosmic",
    "internal/build/sandbox_probe.tl" }, report, sandbox_probe_timeout_ns)
  if s ~= 0 then return s end
  local said = read(report)
  ContextEnv.summarize("## Sandbox probe (" .. c.worker .. ")\n\n" .. said .. "\n")
  assert(Fs.put(Fs.stdout, said))
  local refused = said:match("Confinement: %*%*unavailable%*%*[^\n]*")
  if (refused and named("COSMIC_CI_REQUIRE_SANDBOX") == "1") == true then
    assert(Fs.put(Fs.stderr, "sandbox: this worker cannot confine a test: " .. assert(refused) .. "\n"))
    return 1
  end
  return 0
end

--- The format check's command, below: `cosmic check .`, or, where
--- COSMIC_CI_FORMAT_CHANGED names a file, one path a line, of what a pull
--- request or a train changed since its merge base with main,
--- which a train checked (driver.tl changed-paths, ci.yml's platform leg),
--- `cosmic check --changed` of those paths, which lays out only them yet
--- makes every check spanning files over the whole tree, and lays out all
--- of it where a path named is part of what checks each file. A file that
--- cannot be read checks the whole tree.
local function format_command(root: string): {string}
  local command = { BuildPaths.directory(root) .. "/bin/cosmic", "check" }
  local listed = named("COSMIC_CI_FORMAT_CHANGED") or ""
  local text: string? = nil
  if listed ~= "" then
    local found, trouble = Fs.read(listed)
    text = found
    if found == nil then
      local _, _ = Fs.put(Fs.stderr, "format check: the whole tree, since what changed is not known: " ..
          tostring(trouble) .. "\n")
    end
  end
  if text == nil then
    command[#command + 1] = "."
    return command
  end
  command[#command + 1] = "--changed"
  command[#command + 1] = "--"
  for line in text:gmatch("[^\n]+") do
    command[#command + 1] = line
  end
  return command
end

--- The tree's format check (`cosmic check .`, which also builds and
--- type-checks the tree). It is the first thing assemble does, where a
--- tree formats and type-checks the same on every platform, so the
--- workflow runs it in a step of its own on one leg, linux-x86_64's, and
--- every leg's assemble skips it (COSMIC_CI_FORMAT=skip), as
--- COSMIC_CI_CHECKED_SUITE does the checked suite.
--- Where a native suite ran, `fix` writes the working database only
--- after its boundary was checked (`local-boundary`); a job that ran
--- none has no boundary to keep.
local function format_check(p: PlatformContext): integer
  if assert(Fs.status(p.local_diagnostics .. "/local-immediate/hashes.sha256")).exists then
    assert(assert(Fs.status(p.local_diagnostics .. "/local-boundary/hashes.sha256")).exists,
      "no local-boundary snapshot; run the local-boundary phase first")
  end
  if named("COSMIC_CI_FORMAT") == "skip" then
    local _, _ = Fs.put(Fs.stderr, "format check: skipped on this leg " ..
        "(COSMIC_CI_FORMAT=skip)\n")
    return 0
  end
  return checked(p.operation, "format check", format_command(p.root))
end

--- The release vendor libraries of every target, built and packed into
--- `<work>/vendor-libs` (internal/build/vendor_libs.tl's `pack`): a bundle per
--- target and the vendor-libs.pin naming them, which prerelease.yml
--- publishes as the release of their key. A full run's x86_64 Linux leg
--- runs it after `assemble`, which compiled them for every core, so
--- zig's cache already holds each. Beside them goes vendor-libs.source,
--- `commit <sha>` of the commit packed (GITHUB_SHA), which publishing holds
--- to the commit it publishes for (ci/prerelease.tl's vendor_assets), so
--- an artifact of another commit is never published under its key.
local function phase_vendor_libs(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local commit = named("GITHUB_SHA")
  if commit == nil or not commit:match("^" .. ("%x"):rep(40) .. "$") then
    local _, _ = Fs.put(Fs.stderr, "vendor library bundles: GITHUB_SHA names no commit to record\n")
    return 1
  end
  local built = p.work .. "/vendor-build"
  local s = checked(c, "vendor library build",
    { root .. "/bin/zig", "build", "vendor-libs", "--prefix", built })
  if s ~= 0 then return s end
  local out = p.work .. "/vendor-libs"
  s = checked(c, "vendor library bundles",
    { root .. "/bin/cosmic", "--standalone", root .. "/internal/build/vendor_libs.tl", "pack", root,
      built .. "/vendor-libs-manifest.tsv", built .. "/vendor-libs", out })
  if s ~= 0 then return s end
  write(out .. "/vendor-libs.source", "commit " .. commit .. "\n")
  return 0
end

--- The fixture runtime (`<work>/runtime`) from the product and the checked core: the hook cores' build, the sanitized
--- core beside them, and [`RuntimeSetup.build`]. Needs `zig build sanitized` to have run, and the product to stand.
local function build_runtime(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local work = p.work
  local s = checked(c, "hook-core build", { root .. "/bin/zig", "build", "portable-hook-cores", "--prefix", work .. "/prebuilt" })
  if s ~= 0 then return s end
  mkdir(work .. "/prebuilt/portable-fixture/sanitized")
  write(work .. "/prebuilt/portable-fixture/sanitized/cosmic-core", read(BuildPaths.directory(root) .. "/sanitized/cosmic-core"))
  assert(RuntimeSetup.build(root, work .. "/prebuilt", p.product .. "/cosmic",
    p.product .. "/cosmic.db", p.runtime, work .. "/runtime-setup") == p.runtime,
    "runtime setup returned the wrong output")
  return 0
end

--- Removes `names` of the work directory, what the phase `phase` makes, so that it can be run again, after a failure
--- or by hand, on the same work directory: each of its setups refuses an output that is there. The build directory of
--- the unpacked source ([`PlatformContext`]'s `fresh`) goes with the source.
local function clear(p: PlatformContext, phase: string, names: {string}): integer
  return step(p.operation, phase .. " clear", function(): boolean, string
    for _, name in ipairs(names) do
      local path = p.work .. "/" .. name
      if path == p.fresh then
        -- Even where the source is gone, as after a new `build`. The candidate's resolver names it, and resolves the
        -- path, which must be there.
        mkdir(path)
        local built, unbuilt = Fs.remove_tree(BuildPaths.directory(path, nil, p.root))
        if not built then return false, tostring(unbuilt) end
      end
      local removed, why = Fs.remove_tree(path)
      if not removed then return false, tostring(why) end
    end
    return true, ""
  end)
end

--- What `assemble` makes in the work directory.
local assembled <const>: {string} = { "product", "product-setup", "contract", "launcher-setup", "prebuilt", "runtime",
  "runtime-setup", "portable-source", "portable-source.tar", "portable-diagnostics" }

local function phase_assemble(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local target = p.target
  local work = p.work
  local product = p.product
  local contract = p.contract
  local portable_d = p.portable_diagnostics
  local fresh = p.fresh
  local s = format_check(p)
  if s ~= 0 then return s end
  s = clear(p, "assemble", assembled)
  if s ~= 0 then return s end
  s = checked(c, "codesign verification",
    { root .. "/bin/verify-codesign",
      BuildPaths.directory(root) .. "/core/aarch64-macos/cosmic-core" })
  if s ~= 0 then return s end
  s = checked(c, "stub codesign verification",
    { root .. "/bin/verify-codesign",
      BuildPaths.directory(root) .. "/core/aarch64-macos/cosmic-unzstd" })
  if s ~= 0 then return s end
  assert(ProductSetup.build(root, product, work .. "/product-setup") == product,
    "product setup returned the wrong product")
  write(work .. "/cosmic.before.sha256", hash(product .. "/cosmic") .. "\n")
  write(work .. "/product.before.sha256", read(product .. "/hashes.sha256"))
  s = fixture_test(c, work, "format-contract", "format",
    format_test_timeout_ns, {
      COSMIC_FIXTURE_ROOT = root,
      COSMIC_FIXTURE_BUILD = BuildPaths.directory(root),
      COSMIC_FIXTURE_FORMAT = contract .. "/format",
      COSMIC_FIXTURE_TARGET = target,
    })
  if s ~= 0 then return s end
  -- The zstd decode stub of this leg's target, run on the leg's own host
  -- (on macOS, the kernel then checks its signature as well).
  s = fixture_test(c, work, "unzstd-stub", "unzstd",
    format_test_timeout_ns, {
      COSMIC_FIXTURE_ROOT = root,
      COSMIC_FIXTURE_BUILD = BuildPaths.directory(root),
      COSMIC_FIXTURE_TARGET = target,
    })
  if s ~= 0 then return s end
  assert(LauncherSetup.build(root, contract .. "/launcher", target,
    work .. "/launcher-setup") == contract .. "/launcher",
    "launcher setup returned the wrong output")
  s = checked(c, "checked build", { root .. "/bin/zig", "build", "sanitized", "-Dboot-cores=all" })
  if s ~= 0 then return s end
  s = checked_suite(c, target, work, contract .. "/format/format-test-" .. target)
  if s ~= 0 then return s end
  s = build_runtime(p)
  if s ~= 0 then return s end
  s = fixture_test(c, work, "product-verification", "product",
    product_test_timeout_ns, {
      COSMIC_FIXTURE_TARGET = target,
      COSMIC_FIXTURE_CODESIGN = if target == "aarch64-macos" then "true" else "false" end,
    }, { { kind = "product", from = product },
      { kind = "format", from = contract .. "/format" } })
  if s ~= 0 then return s end
  s = checked(c, "selected format mutation", { contract .. "/format/format-test-" .. target, contract .. "/format/program" })
  if s ~= 0 then return s end
  s = archive(c, fresh)
  if s ~= 0 then return s end
  mkdir(portable_d)
  -- The suite runs this tool on `fresh`, a copy of the tree at another path than the checkout the product was built
  -- in, so the tool is put there as one built from `fresh` (the product but for that row; [`phase_attest`] holds it).
  write(portable_d .. "/cosmic-portable", ArtifactRow.with(read(product .. "/cosmic"),
    portable_d .. "/retarget.db", (assert(sys.realpath(fresh)))))
  s = step(c, "portable executable mode", function(): boolean, string
    return chmodded(portable_d .. "/cosmic-portable", 0x1ed)
  end)
  if s ~= 0 then return s end
  write(portable_d .. "/portable-artifact.before.sha256", hash(portable_d .. "/cosmic-portable") .. "\n")
  return 0
end

local function phase_portable(p: PlatformContext): integer
  local c = p.operation
  local portable_d = p.portable_diagnostics
  local fresh = p.fresh
  local executable = portable_d .. "/cosmic-portable"
  local portable_context: Context = { db = c.db, worker = c.worker, run = c.run,
    attempt = c.attempt, root = fresh, driver = c.driver, phase = c.phase }
  local s = 0
  -- The suite reruns the local suite's tests under the portable build,
  -- or, where it stands on verdicts, those whose key holds the artifact
  -- they ran under (below); the artifact carries the cores the tree's
  -- tool does (`ProductSetup`);
  -- each leg's launcher, runtime and identity fixtures still run the
  -- portable product's launcher (phase_fixtures). ci.yml runs it on
  -- every whole leg; COSMIC_CI_PORTABLE_SUITE=skip skips it (ci/run-local).
  -- A leg that skips it still checks the artifact unchanged since
  -- assemble (attest).
  if named("COSMIC_CI_PORTABLE_SUITE") == "skip" then
    local _, _ = Fs.put(Fs.stderr, "portable suite: skipped on this leg " ..
        "(COSMIC_CI_PORTABLE_SUITE=skip)\n")
  else
    -- Where the other suites stand on verdicts (`stands`), it stands on
    -- the local suite's ([`suite_verdicts`]), given the environment that
    -- one is ([`suite_env`]): a sealed worker's key is the same under
    -- either artifact, and every other worker's holds its launcher;
    -- elsewhere it runs every test, as they do.
    s = suite(portable_context, "portable", executable, portable_d,
      Orchestration.suite_env("portable", p.work, Env.all()))
  end
  local hash_called, hash_error = pcall(function(): boolean
    write(portable_d .. "/portable-artifact.after.sha256", hash(executable) .. "\n")
    assert(read(portable_d .. "/portable-artifact.before.sha256") ==
        read(portable_d .. "/portable-artifact.after.sha256"),
      "portable artifact changed")
    return true
  end)
  if not hash_called then
    local _, _ = Fs.put(Fs.stderr, tostring(hash_error) .. "\n")
  end
  if s ~= 0 then return s end
  if not hash_called then return 1 end
  return s
end

local function phase_portable_boundary(p: PlatformContext): integer
  local c = p.operation
  local portable_d = p.portable_diagnostics
  local fresh = p.fresh
  local portable_context: Context = { db = c.db, worker = c.worker, run = c.run,
    attempt = c.attempt, root = fresh, driver = c.driver, phase = c.phase }
  -- No suite ran (phase_portable), so no database and no cache of its
  -- to hold across the boundary.
  if named("COSMIC_CI_PORTABLE_SUITE") == "skip" then
    local _, _ = Fs.put(Fs.stderr, "portable boundary: skipped on this leg " ..
        "(COSMIC_CI_PORTABLE_SUITE=skip)\n")
    return 0
  end
  local s = snapshot(portable_context, portable_d, "portable-boundary",
    portable_d .. "/cosmic-portable")
  if s ~= 0 then return s end
  if p.trailing == "success" then
    assert(read(portable_d .. "/portable-immediate/hashes.sha256") == read(portable_d .. "/portable-boundary/hashes.sha256"), "portable database changed across boundary")
    local executable = portable_d .. "/cosmic-portable"
    local cache = Orchestration.suite_cores(p.work)
    local locked = step(portable_context, "portable cache read-only mode",
      function(): boolean, string return chmodded(cache, 0x140) end)
    if locked ~= 0 then return locked end
    local help = checked(portable_context, "read-only cache execution",
      { executable, "help" }, Clock.seconds(30), fresh, environment({ COSMIC_PORTABLE_CACHE = cache }))
    local restored = step(portable_context, "portable cache restore mode",
      function(): boolean, string return chmodded(cache, 0x1c0) end)
    if help ~= 0 then return help end
    if restored ~= 0 then return restored end
  end
  return 0
end

--- The candidate's tracked source, unpacked afresh at `destination`
--- from the `git archive` assemble made of it (`archive`, beside
--- `p.fresh`, where the portable suite has built since): the
--- tree a fixture that boots or rebuilds one copies
--- (COSMIC_FIXTURE_SOURCE, [`Fixture.source_tree`]), the one the product
--- was booted from.
local function fixture_source(p: PlatformContext, destination: string): integer
  return step(p.operation, "fixture source extract", function(): boolean, string
    assert(Fs.remove_tree(destination))
    mkdir(destination)
    local written, trouble = Archive.extract(p.fresh .. ".tar", destination,
      { links = "create", filter = function(_path: string): boolean return true end })
    if written == nil then return false, tostring(trouble) end
    return true, ""
  end)
end

--- Copies the leg's compiles and parses -- `env`'s COSMIC_BUILD_CACHE, or
--- the default file internal/build/shared_compiles.tl names where it names none --
--- to `destination`, which must not exist: the self-rebuild and
--- fixed-point fixtures' seed (COSMIC_FIXTURE_COMPILES). The leg's boot compiled the candidate
--- into that file, so a tool it built rebuilding itself from the
--- candidate's tree takes back every module it has not edited. A copy,
--- taken through SQLite since the file is in WAL mode, so the rows the
--- fixture's rebuilds write are never saved with the leg's. A row's
--- bytecode runs, so the file is held to what internal/build/shared_compiles.tl
--- holds it to before a build reads it: an absolute path, a file and
--- no link, it and its directory this user's and writable by no one
--- else. False and why
--- when the leg keeps no such file; a leg whose COSMIC_BUILD_CACHE is
--- `0` keeps none, and is refused rather than left to compile every
--- case cold.
function Orchestration.seed_compiles(env: {string:string},
                                     destination: string): boolean, string
  local source = env["COSMIC_BUILD_CACHE"] or ""
  if source == "0" then
    return false, "COSMIC_BUILD_CACHE=0: the leg keeps no compiles to seed " ..
      "the self-rebuild and fixed-point fixtures with; unset it, or name a file"
  end
  if source == "" then
    local dir, trouble = Fs.cache_dir("build", { environment = env, make = false })
    if dir == nil then return false, tostring(trouble) end
    source = dir .. "/cache.db"
  end
  if source:sub(1, 1) ~= "/" then
    return false, "COSMIC_BUILD_CACHE names no absolute path: " .. source
  end
  local held: {sys.Kind} = { "dir", "file" }
  for _, kind in ipairs(held) do
    local path = source
    if kind == "dir" then path = Fs.dirname(source) end
    -- A link to the directory is followed, as shared_compiles' `private`
    -- follows it; one to the file is not.
    local look = if kind == "file" then sys.lstat else sys.stat end
    local st, stat_trouble = look(path)
    if st == nil then return false, path .. ": " .. stat_trouble end
    if st.kind ~= kind then
      return false, path .. ": not a " .. (if kind == "dir" then "directory" else kind end)
    end
    if st.uid ~= sys.getuid() then return false, path .. ": owned by another user" end
    if st.mode & 0x12 ~= 0 then
      return false, path .. ": writable by its group or others"
    end
  end
  if assert(Fs.status(destination)).exists then
    return false, destination .. ": already exists"
  end
  local db, open_trouble = Sqlite.open(source)
  if db == nil then return false, source .. ": " .. open_trouble.message end
  local quoted = (destination:gsub("'", "''"))
  local copied, copy_trouble = db:exec("VACUUM INTO '" .. quoted .. "'")
  local _, _ = db:close()
  if not copied then return false, source .. ": " .. tostring(copy_trouble) end
  return true, ""
end

--- The workers of the two lanes the fixtures run in at once
--- ([`run_groups`]), high and low, when `env` asks for them
--- (COSMIC_CI_FIXTURE_BUDGET=run) and `cpus` allow two: the high lane's
--- `--jobs` is all processors but one, the low lane's one, so together they
--- never claim more workers than processors. Nil when the fixtures run one
--- after another, as they always did.
function Orchestration.fixture_lanes(env: {string:string}, cpus: integer): Orchestration.Lanes
  if given(env, "COSMIC_CI_FIXTURE_BUDGET") ~= "run" or cpus < 2 then return {} end
  return { high = cpus - 1, low = 1 }
end

--- Where the lanes of [`Orchestration.run_groups`] stand: the last group's
--- status and the index of the next low group to start.
local record Progress
  mut status: integer
  mut next_low: integer
end

--- Runs `high`, then each of `low`, one after another, and returns the first
--- nonzero status (0 for all well), the rest not started. With `lanes`, `high`
--- runs beside the low groups, which run in turn: whichever of the two
--- lanes' groups ends first is reaped and its log said whole, so output
--- never interleaves. Each group keeps the timeout it was spawned
--- with. A nonzero status, a timeout or an error in either lane stops the
--- other lane's group, process group included, and reaps it
--- ([`Runner.stop`]) before this returns or raises; no group is left
--- running or unobserved, and nothing is started after a failure. The caller
--- does what must follow every group (the product's checks, attest)
--- only on a 0.
function Orchestration.run_groups(high: Orchestration.Group,
                                  low: {Orchestration.Group}, lanes: boolean): integer
  if not lanes then
    local status = high.run()
    if status ~= 0 then return status end
    for _, group in ipairs(low) do
      status = group.run()
      if status ~= 0 then return status end
    end
    return 0
  end
  local active: mut {Runner.Running} = {}
  local owner: mut {Runner.Running:Orchestration.Group} = {}
  local in_low: mut {Runner.Running:boolean} = {}
  local function begin(group: Orchestration.Group, is_low: boolean)
    local running = group.start()
    active[#active + 1] = running
    owner[running] = group
    in_low[running] = is_low
  end
  local run: Progress = { status = 0, next_low = 1 }
  local ran, failure = pcall(function(): boolean
    begin(high, false)
    local first = low[1]
    if first ~= nil then
      begin(first, true)
      run.next_low = 2
    end
    while #active > 0 and run.status == 0 do
      local done = Runner.wait_any(active)
      for index, running in ipairs(active) do
        if running == done then
          table.remove(active, index)
          break
        end
      end
      local group = owner[done]
      run.status = assert(group).finish(Runner.reap(done))
      local following = low[run.next_low]
      if run.status == 0 and in_low[done] == true and following ~= nil then
        run.next_low = run.next_low + 1
        begin(following, true)
      end
    end
    return true
  end)
  for _, running in ipairs(active) do
    local outcome = Runner.stop(running)
    local abandoned, trouble = pcall(function(): boolean
      assert(owner[running]).abandon(outcome)
      return true
    end)
    if not abandoned and ran then ran, failure = false, trouble end
  end
  if not ran then error(failure, 0) end
  return run.status
end

--- Whether the self-driven fixture's boot of the tree by the product runs (`run`) or not (`skip`), given `env`, the
--- driver's: COSMIC_CI_SELF_BOOT, which ci.yml sets to `skip` on a pull request and a train; unset, `run`.
function Orchestration.self_boot(env: {string:string}): string
  local value = given(env, "COSMIC_CI_SELF_BOOT") or ""
  if value == "" then return "run" end
  assert(value == "run" or value == "skip", "COSMIC_CI_SELF_BOOT must be run or skip, not " .. value)
  return value
end

--- The self-rebuild regression alone, on the fixture source at `source` and the runtime `<work>/runtime`: the leg's compiles
--- seed, then the fixture. Where ci/run-local's `self-rebuild` phase and [`phase_fixtures`] meet.
local function self_rebuild_fixture(p: PlatformContext, source: string): integer
  local c = p.operation
  local work = p.work
  local runtime = p.runtime
  local compiles = work .. "/self-rebuild-compiles.db"
  local s = step(c, "self-rebuild compiles seed", function(): boolean, string
    if assert(Fs.status(compiles)).exists then assert(Fs.remove(compiles)) end
    return Orchestration.seed_compiles(Env.all(), compiles)
  end)
  if s ~= 0 then return s end
  return fixture_test(c, work, "self-rebuild-regression", "self_rebuild",
    self_rebuild_test_timeout_ns, {
      COSMIC_FIXTURE_SOURCE = source,
      COSMIC_FIXTURE_RUNTIME = runtime,
      COSMIC_FIXTURE_COMPILES = compiles,
      COSMIC_TEST_TIMEOUT = self_rebuild_per_test_timeout_s,
    })
end

local function phase_fixtures(p: PlatformContext): integer
  local c = p.operation
  local target = p.target
  local work = p.work
  local product = p.product
  local contract = p.contract
  local runtime = p.runtime
  local source = work .. "/fixture-source"
  local s = fixture_source(p, source)
  if s ~= 0 then return s end
  -- The self-rebuild regression: a rename, an unlink or a lock gone
  -- wrong under a running tool.
  s = self_rebuild_fixture(p, source)
  if s ~= 0 then return s end
  -- The fixed-point regression is the slowest fixture on every leg
  -- (`fixed_point_test_timeout_ns` says why), and what it checks, that the compiler compiles itself to
  -- itself, is the same on every platform. So no gating run runs it (ci.yml sets
  -- COSMIC_CI_FIXED_POINT=skip); main's Sunday scheduled run, and a
  -- dispatch with ci.yml's `fixed_point` input, run it on every leg.
  if named("COSMIC_CI_FIXED_POINT") == "skip" then
    local _, _ = Fs.put(Fs.stderr, "fixture: fixed-point-regression: skipped on this leg " ..
        "(COSMIC_CI_FIXED_POINT=skip)\n")
  else
    -- The leg's compiles, which its rebuilds take back but where a case compiles cold (fixtures/fixed_point_test.tl's
    -- `seeded_compiles`).
    local seed = work .. "/fixed-point-seed.db"
    s = step(c, "fixed-point compiles seed", function(): boolean, string
      if assert(Fs.status(seed)).exists then assert(Fs.remove(seed)) end
      return Orchestration.seed_compiles(Env.all(), seed)
    end)
    if s ~= 0 then return s end
    s = fixture_test(c, work, "fixed-point-regression", "fixed_point",
      fixed_point_test_timeout_ns, {
        COSMIC_FIXTURE_SOURCE = source,
        COSMIC_FIXTURE_PRODUCT = product,
        COSMIC_FIXTURE_COMPILES = seed,
        COSMIC_TEST_TIMEOUT = fixed_point_per_test_timeout_s,
      })
    if s ~= 0 then return s end
  end
  -- What is left is independent of one another: each fixture has a
  -- project of its own ([`fixture_group`]) and reads prepared inputs. Run
  -- one after another, the one-test self-driven fixture leaves the
  -- processors idle beside the small groups' tail (#2778); with
  -- COSMIC_CI_FIXTURE_BUDGET=run it runs beside them in a lane of
  -- processors - 1 workers, and they in one of 1, the total never more
  -- than the processors ([`fixture_lanes`]). Each keeps its own timeout.
  local lanes = Orchestration.fixture_lanes(Env.all(), Proc.cpu_count())
  local high_jobs, low_jobs = lanes.high, lanes.low
  local launcher_placements: {Placement} = {
    { kind = "product", from = product, only = { "prefix" } },
    { kind = "launcher", from = contract .. "/launcher" } }
  local high = fixture_group(c, work, { name = "self-driven-regression",
    source = "self_driven", timeout_ns = self_driven_test_timeout_ns, extra = {
      COSMIC_FIXTURE_SOURCE = source,
      COSMIC_FIXTURE_PRODUCT = product,
      COSMIC_FIXTURE_SELF_BOOT = Orchestration.self_boot(Env.all()),
      COSMIC_TEST_TIMEOUT = self_driven_per_test_timeout_s,
    } }, high_jobs)
  local low: mut {Orchestration.Group} = {}
  local function add(spec: FixtureSpec)
    table.insert(low, fixture_group(c, work, spec, low_jobs))
  end
  add({ name = "runtime-regression", source = "runtime",
    timeout_ns = runtime_test_timeout_ns, extra = {},
    placements = { { kind = "product", from = product, only = { "prefix" } },
      { kind = "runtime", from = runtime } } })
  add({ name = "launcher-regression", source = "launcher",
    timeout_ns = launcher_test_timeout_ns,
    extra = { COSMIC_FIXTURE_TARGET = target },
    placements = launcher_placements })
  add({ name = "launcher-packed-regression", source = "launcher_packed",
    timeout_ns = launcher_packed_test_timeout_ns,
    extra = { COSMIC_FIXTURE_TARGET = target },
    placements = launcher_placements })
  if Orchestration.noexec_fixture(target) then
    add({ name = "launcher-noexec-regression", source = "launcher_noexec",
      timeout_ns = launcher_noexec_test_timeout_ns,
      extra = { COSMIC_FIXTURE_TARGET = target },
      placements = launcher_placements })
  end
  add({ name = "identity-regression", source = "identity",
    timeout_ns = identity_test_timeout_ns,
    extra = { COSMIC_TEST_TIMEOUT = identity_per_test_timeout_s },
    placements = { { kind = "product", from = product, only = { "prefix" } },
      { kind = "runtime", from = runtime } } })
  s = Orchestration.run_groups(high, low, high_jobs ~= nil)
  if s ~= 0 then return s end
  -- The product fixture ran on these bytes in assemble
  -- (product-verification); run again on the same bytes and inputs, it
  -- would check nothing more than that none of them moved since.
  local changed = ProductSetup.changed(product,
    read(work .. "/product.before.sha256"))
  assert(changed == nil, "product mutated by fixtures: " .. tostring(changed))
  assert(hash(product .. "/cosmic") .. "\n" == read(work .. "/cosmic.before.sha256"), "product mutated by fixtures")
  return 0
end

--- What ci/run-local's `self-rebuild` phase runs: the self-rebuild regression and what it reads, without the rest of
--- `assemble` or `fixtures` (the format check, the launcher, the checked suite, the product's checks, the other
--- fixtures). It needs the booted tree (`build`), and runs the fixture on the tool that boot built. The checks it
--- leaves out are those of the other phases; a change to the product's bytes needs `assemble` and `fixtures` still.
local function phase_self_rebuild(p: PlatformContext): integer
  local c = p.operation
  local root = p.root
  local product = p.product
  local s = clear(p, "self-rebuild", { "product", "product-setup", "prebuilt", "runtime", "runtime-setup",
    "portable-source", "portable-source.tar", "fixture-source" })
  if s ~= 0 then return s end
  s = checked(c, "checked build", { root .. "/bin/zig", "build", "sanitized", "-Dboot-cores=all" })
  if s ~= 0 then return s end
  assert(ProductSetup.build(root, product, p.work .. "/product-setup") == product,
    "product setup returned the wrong product")
  s = build_runtime(p)
  if s ~= 0 then return s end
  s = archive(c, p.fresh)
  if s ~= 0 then return s end
  local source = p.work .. "/fixture-source"
  s = fixture_source(p, source)
  if s ~= 0 then return s end
  return self_rebuild_fixture(p, source)
end

local function phase_attest(p: PlatformContext): integer
  local work = p.work
  local product = p.product
  local portable_d = p.portable_diagnostics
  local before = read(work .. "/cosmic.before.sha256")
  local digest = hash(product .. "/cosmic") .. "\n"
  assert(before == digest, "executed artifact attestation differs")
  -- The suite ran the product put there as built from the tree it ran on ([`phase_assemble`]): the same bytes but
  -- for the row that says so.
  local executed = read(portable_d .. "/portable-artifact.before.sha256")
  assert(executed == read(portable_d .. "/portable-artifact.after.sha256"), "executed artifact attestation differs")
  assert(hash(portable_d .. "/cosmic-portable") .. "\n" == executed, "executed artifact attestation differs")
  -- What the lanes agree on, and what is attested, is the tool minus the row that names the checkout it was built
  -- in, which differs from a runner to a runner. It is released with a row that names the release added.
  local without = portable_d .. "/attest.db"
  local attested = Hash.hex_sha256(ArtifactRow.with(read(product .. "/cosmic"), without, nil))
  assert(Hash.hex_sha256(ArtifactRow.with(read(portable_d .. "/cosmic-portable"), without, nil)) == attested,
    "executed artifact attestation differs")
  write(product .. "/executed-cosmic.sha256", attested .. "  cosmic\n")
  return 0
end

--- The release carries, beside the portable tool, a host program for each system: the attested tool with its launcher
--- taken out (`cosmic pack --without launcher`), which the kernel runs with no shell or cache, and which keeps the
--- other cores. Each lane writes and runs its own system's after `attest`, and names its bytes in
--- `executed-host.sha256`. [`ci.prerelease`]'s stage holds the lanes to them, and releases them with one row more, the
--- release's name (`released_as`).
--- How long writing or running a host program may take: each is a second or two.
local host_timeout_ns <const> = Clock.seconds(120)

local function phase_host(p: PlatformContext): integer
  local c = p.operation
  local product = p.product
  local scratch = p.work .. "/host"
  mkdir(scratch)
  local system = assert(host_systems[p.target], "no host program system for " .. p.target)
  local name = "cosmic-" .. system
  local attested = read(product .. "/executed-cosmic.sha256"):match("^(%x+)  cosmic\n$")
  assert(attested ~= nil, "attest wrote no digest to pack from")
  -- The bytes the release holds but for its name: the tool without the row that names the checkout it was built in.
  local released = scratch .. "/cosmic"
  assert(Fs.write(released, ArtifactRow.with(read(product .. "/cosmic"), scratch .. "/without.db", nil), 0x1ed))
  assert(hash(released) == attested, "the released tool is not the attested bytes")
  local host = product .. "/" .. name
  local s = checked(c, "write " .. name,
    { released, "pack", released, "-o", host, "--without", "launcher", "--arch", system }, host_timeout_ns)
  if s ~= 0 then return s end
  local digest = hash(host)
  s = checked(c, "run " .. name, { host, "help" }, host_timeout_ns)
  if s ~= 0 then return s end
  assert(hash(host) == digest, name .. " changed as it ran")
  write(product .. "/executed-host.sha256", digest .. "  " .. name .. "\n")
  return 0
end

local function platform_impl(phase: string, p: PlatformContext): integer
  assert(targets[p.target] == true, "unsupported target")
  mkdir(p.work)
  if phase == "build" then
    return phase_build(p)
  elseif phase == "boot" then
    return boot(p)
  elseif phase == "local-suite" then
    return phase_local_suite(p)
  elseif phase == "named-suite" then
    return phase_named_suite(p)
  elseif phase == "changed-types" then
    return phase_changed_types(p)
  elseif phase == "changed-unsandboxed" then
    return phase_changed_unsandboxed(p)
  elseif phase == "changed-core" then
    return phase_changed_core(p)
  elseif phase == "local-boundary" then
    return phase_local_boundary(p)
  elseif phase == "checked-narrowing" then
    return phase_checked_narrowing(p)
  elseif phase == "darwin-suite" then
    return phase_darwin_suite(p)
  elseif phase == "format" then
    return format_check(p)
  elseif phase == "checked-build" then
    return phase_checked_build(p)
  -- Assemble's checked core, verified and (COSMIC_CI_CHECKED_SUITE) its
  -- suite run, alone, on a checked build already there: assemble's, or
  -- `checked-build`'s.
  elseif phase == "checked" then
    return checked_suite(p.operation, p.target, p.work,
      p.contract .. "/format/format-test-" .. p.target)
  elseif phase == "sandbox" then
    return phase_sandbox(p)
  elseif phase == "assemble" then
    return phase_assemble(p)
  elseif phase == "portable" then
    return phase_portable(p)
  elseif phase == "portable-boundary" then
    return phase_portable_boundary(p)
  elseif phase == "fixtures" then
    return phase_fixtures(p)
  elseif phase == "self-rebuild" then
    return phase_self_rebuild(p)
  elseif phase == "attest" then
    return phase_attest(p)
  elseif phase == "host" then
    return phase_host(p)
  elseif phase == "vendor-libs" then
    return phase_vendor_libs(p)
  end
  error("unknown platform phase: " .. phase)
end

--- Compares the bytes every `portable-product-<leg>` directory of
--- `products` says it executed, of which there must be `expected` (the
--- run's legs: ci.yml names how many, COSMIC_CI_PRODUCTS).
local function provenance_impl(c: Context, products: string, expected: integer): integer
  local entries = assert(Fs.list(products))
  local count = 0
  local baseline: string? = nil
  local hosts: mut {string:string} = {}
  for _, name in ipairs(entries) do
    if name:match("^portable%-product%-.+") then
      local p = products .. "/" .. name
      local att = p .. "/executed-cosmic.sha256"
      assert(assert(Fs.status(att)).exists and assert(Fs.status(p .. "/cosmic")).exists, "incomplete product: " .. p)
      local digest = read(att):match("^([0-9a-f]+)  cosmic\n$")
      assert(digest ~= nil and #digest == 64, "invalid attestation: " .. att)
      assert(Hash.hex_sha256(ArtifactRow.with(read(p .. "/cosmic"), p .. "/provenance.db", nil)) == digest,
        "changed artifact: " .. p)
      if baseline then
        assert(baseline == digest, "worker artifact hashes differ")
      else
        baseline = digest
      end
      -- The host program a leg wrote and ran (`host`), where it did: legs of one system must write the same bytes,
      -- as prerelease-stage requires later of a full run's.
      local host_att = p .. "/executed-host.sha256"
      if assert(Fs.status(host_att)).exists then
        local host_digest, host = read(host_att):match("^(%x+)  (cosmic%-[%w_%-]+)\n$")
        assert(host_digest ~= nil and host ~= nil and #host_digest == 64, "invalid host attestation: " .. host_att)
        assert(hash(p .. "/" .. host) == host_digest, "changed host program: " .. p .. "/" .. host)
        assert(hosts[host] == nil or hosts[host] == host_digest, "worker host programs differ: " .. host)
        hosts[host] = host_digest
      end
      count = count + 1
    end
  end
  assert(count > 0, "no product to compare")
  assert(count == expected, "expected " .. String.counted(expected, "product") .. ", found " .. tostring(count))
  return step(c, "provenance comparison", function(): boolean, string
    return true, ""
  end)
end

local function run_phase(c: Context, name: string, action: function(): integer): integer
  return Runner.phase({ database = c.db, worker = c.worker, run = c.run,
    attempt = c.attempt, candidate = c.root }, name, action)
end

function Orchestration.platform(a: {string}): integer
  local phase = assert(a[1], "usage: driver.tl platform PHASE [ARG]")
  local ctx = ContextEnv.read()
  local target = ContextEnv.target()
  local c: Context = { db = ctx.db, worker = ctx.worker, run = ctx.run,
    attempt = ctx.attempt, root = ctx.root, driver = assert(Fs.absolute(assert(Launch.driver()))),
    phase = phase }
  local p: PlatformContext = { trailing = a[2], operation = c, root = ctx.root,
    target = target, work = ctx.work, product = ctx.work .. "/product",
    contract = ctx.work .. "/contract", runtime = ctx.work .. "/runtime",
    local_diagnostics = ctx.work .. "/local-diagnostics",
    portable_diagnostics = ctx.work .. "/portable-diagnostics",
    fresh = ctx.work .. "/portable-source" }
  return run_phase(c, "platform: " .. phase, function(): integer
    return platform_impl(phase, p)
  end)
end

function Orchestration.provenance(_a: {string}): integer
  local ctx = ContextEnv.read()
  local c: Context = { db = ctx.db, worker = ctx.worker, run = ctx.run,
    attempt = ctx.attempt, root = ctx.root, driver = assert(Fs.absolute(assert(Launch.driver()))) }
  return run_phase(c, "provenance", function(): integer
    local expected = math.tointeger(tonumber(named("COSMIC_CI_PRODUCTS") or ""))
    assert(expected ~= nil and expected > 0, "invalid COSMIC_CI_PRODUCTS")
    return provenance_impl(c, ctx.products, expected)
  end)
end

return Orchestration
