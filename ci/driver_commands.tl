--- The CI driver's commands (ci/driver.tl dispatches them), each by the
--- word the workflows and actions name it by after `cosmic-ci`
--- (driver_commands_test.tl holds those words to this table).
local ChecksSeal = require("ci.checks_seal")
local Compiles = require("ci.compiles")
local Carry = require("ci.carry")
local CeilingsBase = require("ci.ceilings_base")
local ChangedPaths = require("ci.changed_paths")
local Context = require("ci.context")
local Failed = require("ci.failed")
local Failures = require("ci.failures")
local Find = require("ci.find")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Fuzz = require("ci.fuzz")
local HandOver = require("ci.hand_over")
local HostId = require("ci.host_id")
local GithubReach = require("ci.github_reach")
local Identity = require("ci.identity")
local Images = require("ci.images")
local Islands = require("ci.islands")
local Jobs = require("ci.jobs")
local Orchestration = require("ci.orchestration")
local PlaceTree = require("ci.place_tree")
local Prerelease = require("ci.prerelease")
local PrereleaseFollow = require("ci.prerelease_follow")
local PrereleaseGate = require("ci.prerelease_gate")
local PrereleaseSweep = require("ci.prerelease_sweep")
local ReleasePromote = require("ci.release_promote")
local Runner = require("ci.runner")
local Runs = require("ci.runs")
local Report = require("ci.report")
local State = require("ci.state")
local Train = require("ci.train")
local Unentered = require("ci.unentered")
local SuiteOutput = require("ci.suite_output")
local RefCaches = require("ci.ref_caches")
local Verdicts = require("ci.verdicts")
local ZigCopy = require("ci.zig_copy")
local ZigMirrors = require("ci.zig_mirrors")
local ZigPrune = require("ci.zig_prune")
local ZigRestat = require("ci.zig_restat")

local function run(argv: {string}): integer
  local phase, timeout_text, executable = argv[1], argv[2], argv[3]
  assert(phase and timeout_text and executable,
    "usage: driver.tl run PHASE TIMEOUT_NS -- EXECUTABLE [ARG...]")
  local timeout = math.tointeger(tonumber(timeout_text))
  assert(timeout ~= nil and timeout >= 0, "timeout must be a non-negative integer")
  local context = Context.read()
  local command: mut {string} = { executable }
  for index, argument in ipairs(argv) do
    if index >= 4 then command[#command + 1] = argument end
  end
  local runner: Runner.Context = { database = context.db, worker = context.worker,
    run = context.run, attempt = context.attempt, candidate = context.root }
  return Runner.operation(runner, phase, { argv = command, cwd = context.root,
    timeout_ns = timeout }).code
end

local function clean(value: string): string
  local without_pipes = value:gsub("|", "\\|")
  local one_line = without_pipes:gsub("[\r\n]", " ")
  return one_line
end

local function summarize(_argv: {string}): integer
  local db_path = Context.database()
  local lines: mut {string} = { "## Cosmic CI operations\n\n" }
  local database_exists = assert(Fs.status(db_path)).exists
  if not database_exists then
    lines[#lines + 1] =
      "Operation database unavailable: no operation ran (the self-check failed first).\n"
  else
    local db = State.open(db_path)
    local rows = assert(db:rows([[
      SELECT s.worker, s.run, s.attempt, s.phase,
             COALESCE(c.status, 'incomplete'),
             COALESCE(CAST(c.elapsed_ns / 1000000 AS TEXT), ''),
             COALESCE(CAST(c.exit_code AS TEXT), ''),
             COALESCE(CAST(c.signal AS TEXT), ''),
             COALESCE(c.detail, '')
        FROM operation_events s
        LEFT JOIN operation_events c ON c.start_id = s.id AND c.event = 'complete'
       WHERE s.event = 'start'
       ORDER BY s.id
    ]]))
    local suites = State.suite_rows(db)
    assert(db:close())
    lines[#lines + 1] = "| Worker | Run | Attempt | Phase | Status | ms | Exit | Signal | Detail |\n"
    lines[#lines + 1] = "|---|---|---|---|---:|---:|---:|---:|---|\n"
    for _, row in ipairs(rows) do
      local cells: mut {string} = {}
      for i = 1, 9 do
        cells[#cells + 1] = clean(row:as_text(i) or "")
      end
      lines[#lines + 1] = "| " .. table.concat(cells, " | ") .. " |\n"
    end
    -- Each suite's row (orchestration's `record_suite`), for a reader
    -- and for `report`, which reads the same rows from the uploaded
    -- database.
    if #suites > 0 then
      lines[#lines + 1] = "\n## Cosmic CI suites\n\n"
      lines[#lines + 1] = SuiteOutput.markdown(suites)
    end
  end
  Context.summarize(table.concat(lines))
  return 0
end

--- Each command: what it does and takes, for `driver.tl --help`, and
--- its handler, which gets the words after the command. A command that
--- takes options names them in `spec` and is run by `options`, given what
--- its line held; the rest take none, so a word that begins with "-" goes
--- after a "--": `run`'s command line does.
local record DriverCommands
  record Command
    about: string
    usage: string
    handler?: function({string}): integer
    spec?: {string:boolean | Flags.Option}
    options?: function(Flags.Parsed): integer
  end
  commands: {string:Command}
end

local type Command = DriverCommands.Command

local commands: {string:Command} = {
  run = { about = "run a command as one recorded operation of the phase",
    usage = "PHASE TIMEOUT_NS -- EXECUTABLE [ARG...]", handler = run },
  summarize = { about = "write the operations recorded so far as a table",
    usage = "", handler = summarize },
  failures = { about = "say again what the job's failed commands said of why, at the end of its log",
    usage = "", handler = Failures.command },
  ["compiles-trim"] = { about = "trim the build cache to the compiles used since SINCE, digest it, and count those RESTORED lacks",
    usage = "SINCE [RESTORED]", handler = Compiles.trim_command },
  ["verdicts-trim"] = { about = "trim the test verdicts to those used since SINCE, and digest them",
    usage = "SINCE|whole", handler = Verdicts.trim_command },
  ["checks-seal"] = { about = "seal the tree checks' memo at PATH for a save: keep the rows used since SINCE, in one file",
    usage = "PATH [SINCE]", handler = ChecksSeal.command },
  ["ref-caches"] = { about = "fail a train's run whose own ref, GITHUB_REF, holds a cache, which only code a run of it ran could have saved",
    usage = "", handler = RefCaches.command },
  ["carry-find"] = { about = "name the green train's run that tested this commit, whose verdicts and compiles main's push takes",
    usage = "", handler = Carry.find_command },
  ["carry-keys"] = { about = "name the caches a train's job of LEG uploaded, from the file it wrote",
    usage = "LEG SHA FILE", handler = Carry.keys_command },
  ["github-reach"] = { about = "fail where the pinned driver gets no answer from GitHub's API",
    usage = "", handler = GithubReach.command },
  ["zig-prune"] = { about = "remove the zig build outputs no manifest of a current step vouches for",
    usage = "", handler = ZigPrune.prune_command },
  ["zig-restat"] = { about = "take restored zig caches' new inodes into their manifests",
    usage = "", handler = ZigRestat.restat_command },
  ["ceilings-base"] = { about = "name the merge base of this commit with main, which the format check holds the markers to",
    usage = "", handler = CeilingsBase.ceilings_base_command },
  ["leg-host-id"] = { about = "name the leg's host, and its verdict cache, from its container or runner and its processor features",
    usage = "NAME IMAGE RUNNER STARTED", handler = HostId.command },
  ["changed-paths"] = { about = "name the paths this pull request changed since its merge base with main, for a format check of those alone",
    usage = "", handler = ChangedPaths.command },
  runs = { about = "print CI's runs of the last days as CSV, a line each, from GitHub's API",
    usage = "[options]", spec = Runs.spec(), options = Runs.command },
  jobs = { about = "choose the jobs this run of ci.yml has, from its event, its branch and a train's commits",
    usage = "", handler = Jobs.command },
  ["find-jobs"] = { about = "choose the commits of a failed train that this run of find.yml tests, from its branch's last commit",
    usage = "", handler = Find.command },
  ["place-tree"] = { about = "move the checkout to the path this commit and leg choose, or back",
    usage = "[--name | --restore]", spec = PlaceTree.spec(), options = PlaceTree.command },
  ["check-islands"] = { about = "type-check the files ci/bootstrap-files.txt lists, on the running driver, in the new grammar, each alone",
    usage = "[ROOT]", handler = Islands.command },
  platform = { about = "run one phase of this worker's platform job",
    usage = "PHASE [ARG]", handler = Orchestration.platform },
  provenance = { about = "check that every worker tested the same bytes",
    usage = "", handler = Orchestration.provenance },
  ["prerelease-stage"] = { about = "check every worker's product and stage the prerelease",
    usage = "", handler = Prerelease.stage_command },
  ["prerelease-publish"] = { about = "publish the staged prerelease, or verify the one there",
    usage = "", handler = Prerelease.publish_command },
  ["prerelease-vendor-libs"] = { about = "publish the vendor library bundles a full run packed, or verify the release of their key",
    usage = "", handler = Prerelease.vendor_libs_command },
  ["prerelease-follow"] = { about = "after a run of ci on main, start a full run or retry a failed one, so a prerelease follows main",
    usage = "", handler = PrereleaseFollow.command },
  ["prerelease-gate"] = { about = "hold the run publish would publish to a green full run of a commit in main's history",
    usage = "", handler = PrereleaseGate.command },
  ["prerelease-sweep"] = { about = "each hour, publish or retry the newest full run follow started, which fires no workflow_run",
    usage = "", handler = PrereleaseSweep.command },
  ["release-promote"] = { about = "each Monday, make the newest prerelease the latest release",
    usage = "", handler = ReleasePromote.command },
  ["unentered-join"] = { about = "fail for a C function none of the checked suite's shares entered, from each share's list",
    usage = "DIR", handler = Unentered.command },
  train = { about = "land the pull requests that are ready, several at once, on one tested commit, for train.yml",
    usage = "", handler = Train.command },
  ["train-by-hand"] = { about = "build a train of the pull requests NUMBER that change workflow files, or land the train NAME that passed",
    usage = "NUMBER... | NAME", handler = Train.by_hand_command },
  fuzz = { about = "fuzz every property on the checked core, for fuzz.yml",
    usage = "", handler = Fuzz.fuzz },
  ["fuzz-cancelled"] = { about = "say how far a cancelled fuzz run got",
    usage = "", handler = Fuzz.cancelled },
  ["image-build"] = { about = "build one of ci/images/ for one architecture",
    usage = "", handler = Images.build_command },
  ["image-publish"] = { about = "join one image's architectures under one tag",
    usage = "", handler = Images.publish_command },
  ["zig-copy"] = { about = "publish this project's copy of the zig release bin/zig.pin names, where there is none yet",
    usage = "", handler = ZigCopy.command },
  ["zig-mirrors"] = { about = "fail where internal/build/zig_fetch.tl's mirrors differ from those zig publishes",
    usage = "", handler = ZigMirrors.command },
  ["identity-run"] = { about = "run a command with a Claude access token, traded for the job's GitHub OIDC token and kept fresh in a file, for agent-eval.yml",
    usage = "-- EXECUTABLE [ARG...]", handler = Identity.command },
  ["hand-over"] = { about = "merge main into this branch, check it, run its tests, and with --title and --body push it and open its pull request, ready for a train",
    usage = "[--title TITLE --body FILE [--draft]]", spec = HandOver.spec(),
    options = function(got: Flags.Parsed): integer return HandOver.command(got) end },
  failed = { about = "say what the failed jobs of a run of ci.yml said failed, and which tests main's newest full run failed too, from GitHub's API",
    usage = "RUN", handler = function(words: {string}): integer return Failed.command(words) end },
  report = { about = "print CI's recent runs' times and suites, from GitHub's API",
    usage = "[options]", spec = Report.spec(), options = Report.command },
}

DriverCommands.commands = commands

return DriverCommands
