--- The CI driver's commands, dispatched by cmd/ci/main.tl. Each command is keyed by the subcommand name used after
--- `cosmic-ci` in workflows and actions (checked by driver_commands_test.tl).
local ChecksSeal = require("internal.ci.checks_seal")
local Compiles = require("internal.ci.compiles")
local BenchOld = require("internal.ci.bench_old")
local Carry = require("internal.ci.carry")
local LegContainer = require("internal.ci.leg_container")
local MergeBase = require("internal.ci.merge_base")
local ChangedPaths = require("internal.ci.changed_paths")
local Failed = require("internal.ci.failed")
local Failures = require("internal.ci.failures")
local Find = require("internal.ci.find")
local Flags = require("cosmic.flags")
local Fuzz = require("internal.ci.fuzz")
local HandOver = require("internal.ci.hand_over")
local HostId = require("internal.ci.host_id")
local GithubReach = require("internal.ci.github_reach")
local Identity = require("internal.ci.identity")
local Images = require("internal.ci.images")
local Islands = require("internal.ci.islands")
local Jobs = require("internal.ci.jobs")
local Orchestration = require("internal.ci.orchestration")
local Prerelease = require("internal.ci.prerelease")
local PlaceTree = require("internal.ci.place_tree")
local PrereleaseNext = require("internal.ci.prerelease_next")
local ProbeBranches = require("internal.ci.probe_branches")
local ReleasePromote = require("internal.ci.release_promote")
local Runs = require("internal.ci.runs")
local Train = require("internal.ci.train")
local Unentered = require("internal.ci.unentered")
local RefCaches = require("internal.ci.ref_caches")
local Verdicts = require("internal.ci.verdicts")
local ZigCopy = require("internal.ci.zig_copy")
local ZigCoreDelta = require("internal.ci.zig_core_delta")
local ZigRestat = require("internal.ci.zig_restat")

--- Describes each command: its summary and usage for `cosmic-ci --help`, and its handler, which receives the
--- arguments after the command name. A command that takes options declares them in `spec` and runs through `options`
--- with the parsed arguments. Other commands take no options, so an argument starting with "-" must follow "--" (for
--- example, `identity-run`'s command line).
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
  failures = { about = "repeat what the job's failed commands reported at the end of its log",
    usage = "", handler = Failures.command },
  ["compiles-trim"] = { about = "trim the build cache to the compiles used since SINCE, and digest it",
    usage = "SINCE", handler = Compiles.trim_command },
  ["verdicts-trim"] = { about = "trim the test verdicts to those used since SINCE, and digest them",
    usage = "SINCE|whole", handler = Verdicts.trim_command },
  ["checks-seal"] = { about = "seal the tree checks' memo at PATH for a save: keep the rows used since SINCE, in one file",
    usage = "PATH [SINCE]", handler = ChecksSeal.command },
  ["ref-caches"] = { about = "fail a train run if GITHUB_REF holds a cache, which only its own run could have saved",
    usage = "", handler = RefCaches.command },
  ["carry-find"] = { about = "find the passing train run that tested this commit, whose verdicts and compiles main takes",
    usage = "", handler = Carry.find_command },
  ["carry-join"] = { about = "join the caches the halves of LEG's suite uploaded on a train into DIR's first, and list them",
    usage = "LEG SHA DIR", handler = Carry.join_command },
  ["github-reach"] = { about = "fail if the pinned driver cannot reach GitHub's API",
    usage = "", handler = GithubReach.command },
  ["zig-restat"] = { about = "update restored zig cache manifests with their new inodes",
    usage = "", handler = ZigRestat.restat_command },
  ["zig-core-delta"] = { about = "apply this core's zig outputs from DELTA onto BUILD, or collect what this run wrote to BUILD into DELTA",
    usage = "apply|collect BUILD DELTA", handler = ZigCoreDelta.command },
  ["place-tree"] = { about = "move the checkout to a path that holds a space, with a link to it, or back",
    usage = "[restore]", handler = PlaceTree.command },
  ["merge-base"] = { about = "name the merge base of this commit with main",
    usage = "", handler = MergeBase.command },
  ["bench-old"] = { about = "fetch the commit or branch in AGAINST as the old side of bench.yml's comparison",
    usage = "", handler = BenchOld.command },
  ["leg-host-id"] = { about = "print the leg's host and verdict cache from its container or runner and kernel",
    usage = "NAME IMAGE RUNNER STARTED", handler = HostId.command },
  ["leg-container"] = { about = "start a Linux leg's container on IMAGE and put leg-shell, which runs a step's script in it, on the job's PATH",
    usage = "start IMAGE | -- shell [--root] SCRIPT", handler = LegContainer.command },
  ["changed-paths"] = { about = "list the paths this pull request changed since its merge base with main, to format-check only those",
    usage = "", handler = ChangedPaths.command },
  runs = { about = "print recent CI runs from GitHub's API as CSV, one per line",
    usage = "[options]", spec = Runs.spec(), options = Runs.command },
  jobs = { about = "choose the jobs this run of ci.yml has, from its event, its branch and a train's commits",
    usage = "", handler = Jobs.command },
  ["find-jobs"] = { about = "choose the commits of a failed train that this run of find.yml tests, from its branch's last commit",
    usage = "", handler = Find.command },
  ["check-islands"] = { about = "type-check the files internal/ci/bootstrap-files.txt lists, on the running driver, in cosmic's grammar, each alone, and compile the seed's stdlib files",
    usage = "[ROOT]", handler = Islands.command },
  platform = { about = "run one phase of this worker's platform job",
    usage = "PHASE [checked]", handler = Orchestration.platform },
  provenance = { about = "check that every worker tested the same bytes",
    usage = "", handler = Orchestration.provenance },
  ["prerelease-stage"] = { about = "check every worker's product and stage the prerelease",
    usage = "", handler = Prerelease.stage_command },
  ["prerelease-publish"] = { about = "publish the staged prerelease, or verify the one there",
    usage = "", handler = Prerelease.publish_command },
  ["prerelease-next"] = { about = "start a full run of main or retry a failed one when due, and print a passing run from main's history to publish",
    usage = "", handler = PrereleaseNext.command },
  ["probe-branches"] = { about = "delete claude/probe-* branches last pushed over a day ago (daily)",
    usage = "", handler = ProbeBranches.command },
  ["release-promote"] = { about = "make the newest prerelease the latest release (each Monday)",
    usage = "", handler = ReleasePromote.command },
  ["unentered-join"] = { about = "fail for a C function that no share of a suite entered, from each share's list",
    usage = "DIR", handler = Unentered.command },
  train = { about = "land the pull requests that are ready, several at once, on one tested commit, for train.yml",
    usage = "", handler = Train.command },
  ["train-by-hand"] = { about = "build a train of the pull requests NUMBER that change workflow files, or land the train NAME that passed",
    usage = "NUMBER... | NAME", handler = Train.by_hand_command },
  fuzz = { about = "fuzz the properties of the tests SELECTOR names, or every one, on the checked core, for fuzz.yml",
    usage = "[SELECTOR...]", handler = Fuzz.fuzz },
  ["image-build"] = { about = "build one of internal/ci/images/ for one architecture",
    usage = "", handler = Images.build_command },
  ["image-publish"] = { about = "join one image's architectures under one tag",
    usage = "", handler = Images.publish_command },
  ["zig-copy"] = { about = "publish this project's copy of the zig release in bin/zig.pin if not yet published",
    usage = "", handler = ZigCopy.command },
  ["identity-run"] = { about = "run a command with a Claude access token, traded for the job's GitHub OIDC token and kept fresh in a file, for agent-eval.yml",
    usage = "-- EXECUTABLE [ARG...]", handler = Identity.command },
  ["hand-over"] = { about = "merge main into this branch, check it, run its tests, and with --title and --body push it and open its pull request, ready for a train",
    usage = "[--no-suite] [--title TITLE --body FILE [--draft]]", spec = HandOver.spec(),
    options = function(got: Flags.Parsed): integer return HandOver.command(got) end },
  failed = { about = "print what failed in a ci.yml run and which tests also failed in main's newest full run, from GitHub's API",
    usage = "RUN", handler = function(words: {string}): integer return Failed.command(words) end },
}

DriverCommands.commands = commands

return DriverCommands
