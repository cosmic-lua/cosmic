--- The CI driver's commands (cmd/ci/main.tl dispatches them), each by the
--- word the workflows and actions name it by after `cosmic-ci`
--- (driver_commands_test.tl holds those words to this table).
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

--- Each command: what it does and takes, for `cosmic-ci --help`, and
--- its handler, which gets the words after the command. A command that
--- takes options names them in `spec` and is run by `options`, given what
--- its line held; the rest take none, so a word that begins with "-" goes
--- after a "--": `identity-run`'s command line does.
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
  failures = { about = "say again what the job's failed commands said of why, at the end of its log",
    usage = "", handler = Failures.command },
  ["compiles-trim"] = { about = "trim the build cache to the compiles used since SINCE, and digest it",
    usage = "SINCE", handler = Compiles.trim_command },
  ["verdicts-trim"] = { about = "trim the test verdicts to those used since SINCE, and digest them",
    usage = "SINCE|whole", handler = Verdicts.trim_command },
  ["checks-seal"] = { about = "seal the tree checks' memo at PATH for a save: keep the rows used since SINCE, in one file",
    usage = "PATH [SINCE]", handler = ChecksSeal.command },
  ["ref-caches"] = { about = "fail a train's run whose own ref, GITHUB_REF, holds a cache, which only code a run of it ran could have saved",
    usage = "", handler = RefCaches.command },
  ["carry-find"] = { about = "name the green train's run that tested this commit, whose verdicts and compiles main's push takes",
    usage = "", handler = Carry.find_command },
  ["carry-join"] = { about = "join the caches the halves of LEG's suite uploaded on a train into DIR's first, and name them",
    usage = "LEG SHA DIR", handler = Carry.join_command },
  ["github-reach"] = { about = "fail where the pinned driver gets no answer from GitHub's API",
    usage = "", handler = GithubReach.command },
  ["zig-restat"] = { about = "take restored zig caches' new inodes into their manifests",
    usage = "", handler = ZigRestat.restat_command },
  ["zig-core-delta"] = { about = "lay the zig outputs of this core in DELTA over BUILD, or collect there what this run wrote over BUILD",
    usage = "apply|collect BUILD DELTA", handler = ZigCoreDelta.command },
  ["place-tree"] = { about = "move the checkout to a path that holds a space, with a link to it, or back",
    usage = "[restore]", handler = PlaceTree.command },
  ["merge-base"] = { about = "name the merge base of this commit with main",
    usage = "", handler = MergeBase.command },
  ["bench-old"] = { about = "fetch the commit or branch AGAINST names, the old side of bench.yml's compare",
    usage = "", handler = BenchOld.command },
  ["leg-host-id"] = { about = "name the leg's host, and its verdict cache, from its container or runner and its kernel",
    usage = "NAME IMAGE RUNNER STARTED", handler = HostId.command },
  ["leg-container"] = { about = "start a Linux leg's container on IMAGE and put leg-shell, which runs a step's script in it, on the job's PATH",
    usage = "start IMAGE | -- shell [--root] SCRIPT", handler = LegContainer.command },
  ["changed-paths"] = { about = "name the paths this pull request changed since its merge base with main, for a format check of those alone",
    usage = "", handler = ChangedPaths.command },
  runs = { about = "print CI's runs of the last days as CSV, a line each, from GitHub's API",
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
  ["prerelease-next"] = { about = "start a full run of main or retry a failed one where due, and name a green one of main's history to publish",
    usage = "", handler = PrereleaseNext.command },
  ["probe-branches"] = { about = "each day, delete the claude/probe-* branches last pushed over a day ago",
    usage = "", handler = ProbeBranches.command },
  ["release-promote"] = { about = "each Monday, make the newest prerelease the latest release",
    usage = "", handler = ReleasePromote.command },
  ["unentered-join"] = { about = "fail for a C function none of a suite's shares entered, from each share's list",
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
  ["zig-copy"] = { about = "publish this project's copy of the zig release bin/zig.pin names, where there is none yet",
    usage = "", handler = ZigCopy.command },
  ["identity-run"] = { about = "run a command with a Claude access token, traded for the job's GitHub OIDC token and kept fresh in a file, for agent-eval.yml",
    usage = "-- EXECUTABLE [ARG...]", handler = Identity.command },
  ["hand-over"] = { about = "merge main into this branch, check it, run its tests, and with --title and --body push it and open its pull request, ready for a train",
    usage = "[--title TITLE --body FILE [--draft]]", spec = HandOver.spec(),
    options = function(got: Flags.Parsed): integer return HandOver.command(got) end },
  failed = { about = "say what the failed jobs of a run of ci.yml said failed, and which tests main's newest full run failed too, from GitHub's API",
    usage = "RUN", handler = function(words: {string}): integer return Failed.command(words) end },
}

DriverCommands.commands = commands

return DriverCommands
