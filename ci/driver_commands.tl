--- The CI driver's commands (ci/driver.tl dispatches them), each by the
--- word the workflows and actions name it by after `cosmic-ci`
--- (driver_commands_test.tl holds those words to this table).
local ChecksSeal = require("ci.checks_seal")
local Compiles = require("ci.compiles")
local CeilingsBase = require("ci.ceilings_base")
local ChangedPaths = require("ci.changed_paths")
local Context = require("ci.context")
local Failures = require("ci.failures")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Fuzz = require("ci.fuzz")
local HostId = require("ci.host_id")
local Images = require("ci.images")
local ImagesPrune = require("ci.images_prune")
local Islands = require("ci.islands")
local Orchestration = require("ci.orchestration")
local PlaceTree = require("ci.place_tree")
local Prerelease = require("ci.prerelease")
local PrereleaseFollow = require("ci.prerelease_follow")
local PrereleaseGate = require("ci.prerelease_gate")
local PrereleaseSweep = require("ci.prerelease_sweep")
local ReleasePromote = require("ci.release_promote")
local Runner = require("ci.runner")
local Report = require("ci.report")
local Rebaseable = require("ci.rebaseable")
local Requeue = require("ci.requeue")
local Review = require("ci.review")
local ReviewOpen = require("ci.review_open")
local State = require("ci.state")
local Unentered = require("ci.unentered")
local SuiteOutput = require("ci.suite_output")
local QueueVerdicts = require("ci.queue_verdicts")
local Verdicts = require("ci.verdicts")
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
  ["queue-run"] = { about = "name the merge-queue run that tested SHA and uploaded ARTIFACT, the verdicts main's push takes",
    usage = "", handler = QueueVerdicts.find_command },
  ["queue-base-run"] = { about = "name the merge-queue run that tested SHA, a queue entry's base, or a commit before it that HEAD holds, " ..
      "and uploaded ARTIFACT, the verdicts the entry takes",
    usage = "", handler = QueueVerdicts.find_base_command },
  ["queue-ref-caches"] = { about = "fail a merge-queue run whose own ref, GITHUB_REF, holds a cache, which only code it ran could have saved",
    usage = "", handler = QueueVerdicts.ref_caches_command },
  ["queue-head"] = { about = "say which commits a merge-queue run tests (the entry's) and where its pull request's branch is",
    usage = "", handler = QueueVerdicts.head_command },
  ["queue-tried-run"] = { about = "name the failed merge-queue run of HEAD_REF's pull request that uploaded ARTIFACT, the verdicts its next try takes",
    usage = "", handler = QueueVerdicts.find_tried_command },
  ["verdicts-merge"] = { about = "merge the verdicts in FROM, the merge queue's, into those restored",
    usage = "FROM", handler = QueueVerdicts.merge_command },
  ["verdicts-name"] = { about = "write VERDICTS, the verdict cache the queue's verdicts in DIR belong in, beside them",
    usage = "DIR", handler = QueueVerdicts.name_command },
  ["verdicts-key"] = { about = "name the verdict cache of LEG the merge queue's verdicts in DIR belong in, for the relay's save",
    usage = "DIR LEG", handler = QueueVerdicts.key_command },
  ["main-newest"] = { about = "say whether main is still SHA, so main's push of it saves the caches the relay keeps",
    usage = "", handler = QueueVerdicts.newest_command },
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
  ["place-tree"] = { about = "move the checkout to the path this commit and leg choose, or back",
    usage = "[--name | --restore]", spec = PlaceTree.spec(), options = PlaceTree.command },
  ["check-islands"] = { about = "type-check the files ci/bootstrap-files.txt lists, on the running driver, in the new grammar, with --standalone --check",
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
  ["main-history"] = { about = "hold the commit a workflow_run names to main's history, before a job that writes acts on it",
    usage = "", handler = PrereleaseGate.history_command },
  ["prerelease-sweep"] = { about = "each hour, publish or retry the newest full run follow started, which fires no workflow_run",
    usage = "", handler = PrereleaseSweep.command },
  ["release-promote"] = { about = "each Monday, make the newest prerelease the latest release",
    usage = "", handler = ReleasePromote.command },
  ["unentered-join"] = { about = "fail for a C function none of the checked suite's shares entered, from each share's list",
    usage = "DIR", handler = Unentered.command },
  rebaseable = { about = "fail a pull request whose branch the merge queue's rebase could not land, as GitHub works it out; " ..
      "with --refuse, take it out of the queue and turn its auto-merge off",
    usage = "[--refuse]", spec = Rebaseable.spec(), options = Rebaseable.command },
  requeue = { about = "after a merge queue run that passed, put its pull request back in the queue where the queue dropped it",
    usage = "", handler = Requeue.command },
  fuzz = { about = "fuzz every property on the checked core, for fuzz.yml",
    usage = "", handler = Fuzz.fuzz },
  ["fuzz-cancelled"] = { about = "say how far a cancelled fuzz run got",
    usage = "", handler = Fuzz.cancelled },
  ["image-build"] = { about = "build one of ci/images/ for one architecture",
    usage = "", handler = Images.build_command },
  ["image-publish"] = { about = "join one image's architectures under one tag",
    usage = "", handler = Images.publish_command },
  ["image-prune"] = { about = "delete old versions of the CI images from GHCR, keeping the newest 20 builds and the pinned ones",
    usage = "", handler = ImagesPrune.command },
  ["zig-mirrors"] = { about = "fail where internal/build/zig_fetch.tl's mirrors differ from those zig publishes",
    usage = "", handler = ZigMirrors.command },
  review = { about = "run the weekly review's agent, for review.yml",
    usage = "", handler = Review.command },
  ["review-open"] = { about = "push and open as draft pull requests the fixes the weekly review packed, each held to what it may open",
    usage = "", handler = ReviewOpen.command },
  report = { about = "print CI's recent runs' times and suites, from GitHub's API",
    usage = "[options]", spec = Report.spec(), options = Report.command },
}

DriverCommands.commands = commands

return DriverCommands
