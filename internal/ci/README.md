# CI driver

The CI driver is one program, [`cmd/ci/main.tl`], whose modules, tests
and data files are in `internal/ci/`. Both are parts of cosmic's own
tree: the root's `bin/cosmic test` runs the tests and
`bin/cosmic check .` checks them. The tool carries neither
([internal/build/identity.tl](https://github.com/cosmic-lua/cosmic/blob/main/internal/build/identity.tl)'s
`not_carried`), so an edit of internal/ci/ alone changes no boot.
`testdata/` holds fixture input and is excluded from module and test
discovery. `fixtures/` holds the tests the driver places in a fixture
project of its own ([`Orchestration.fixture_project`]). The root's
`test` skips running them, but checks them. A module of internal/ci/
requires only `internal.ci.*` and `cosmic.*`, so the pinned release can
build the driver from a copy of cmd/ci/ and internal/ci/ alone.

The pinned host never tries to rebuild itself from the candidate. It
builds the driver from a staged copy at `$RUNNER_TEMP/ci-stage`, with
the working directory at the stage so that the stage is the host's
project. The stage is a real copy rather than a link, because the pin
resolves links and refuses a project that contains `cosmic/`. Its
working database lands in the stage's build directory, outside the
checkout, at the path
[internal/build/paths.tl](https://github.com/cosmic-lua/cosmic/blob/main/internal/build/paths.tl)
names. The driver finds the checkout through `GITHUB_WORKSPACE`.

`bin/cosmic-bootstrap` downloads and verifies the pinned host, and
caches it by digest under `$XDG_CACHE_HOME/cosmic/bootstrap`. It first
tries to copy a verified release from the cosmic cache named by
`COSMIC_CACHE_SEED`, and retries a failed download up to
`COSMIC_BOOTSTRAP_ATTEMPTS` times (1 to 20, default 5). Each run hashes
the cached binary against the pin again, including a binary restored by
actions/cache. An entry point also checks that the cached release it
runs matches the digest in its name. CI sets `COSMIC_BOOTSTRAP_VERIFY`,
which refuses a stand-in. Each job sets this up through one step, the
local `.github/actions/cosmic-driver` action. The action restores that
cache and runs [`internal/ci/stage.tl`], which stages the driver and
puts a wrapper on the job's `PATH` so CI can run `cosmic-ci ...`. The
job's first `cosmic-ci` call builds [`cmd/ci/main.tl`]'s program once,
and each later call runs that program. On a pull request and a train,
the gate runs after every other job. It has [`internal/ci/stage.tl`]
stage only [`internal/ci/gate.tl`], its two commands, and what they
require. `COSMIC_BOOTSTRAP` names another host in place of the pin's, as
it does for bin/zig. It is refused alongside `COSMIC_BOOTSTRAP_VERIFY`,
which requires the pinned host.

The pinned release reads cosmic's grammar by default, and the wrapper
builds the CI driver with the entry point (below). As a result, the
release reads `internal/ci/`, the scripts `bin/cosmic-bootstrap` runs,
and the scripts `internal/build/zig.tl` runs on that release's binary
(`internal/build/patch.tl`, `internal/build/zig_fetch.tl`,
`internal/build/retire.tl`, `internal/build/seeded_boot.tl`) in the
checker's grammar, held to every rule with no ceiling. The
`check-islands` command (`cosmic-ci check-islands ROOT`, which
`bin/cosmic check .` runs on a staged copy via
internal/build/fix/pinned_ci.tl) type-checks each of those scripts alone
on the running driver without running them. It fails on a syntax error
or any finding. It also runs the release's check over the staged copy of
`internal/ci/`, because the driver runs on the release. Finally, it has
the release compile the standard library files in
`internal/build/seed.txt`, because editing one does not trigger a boot
that would compile it.

The list of files allowed to run standalone on the pinned release is
[`internal/ci/bootstrap-files.txt`]. It is enforced where each run
happens rather than by scanning the tree. What holds, and what does not:

- `bin/cosmic-bootstrap` refuses `--standalone <file>` for any file in
  its checkout not named in the list, and does the same under
  `COSMIC_STANDALONE=1` with `<file>` as the first argument. It compares
  the target and the checkout as `cd -P` and `pwd -P` resolve them (so
  `..` after a linked directory resolves physically) and follows a link
  in the file's name, so a link from outside cannot bypass the check. It
  also refuses a target whose directory cannot be resolved,
  `--standalone` with no file, and a checkout with no list. A file
  outside the checkout is not held. The `sandbox` verb, which runs any
  program, is refused. Passing `<file>.tl` as the first argument builds
  the tree around that file, which is how `eval/agent` runs its evals,
  how the gate runs [`internal/ci/gate.tl`], and how
  `bin/cosmic check .` runs the driver from a staged copy. That form is
  allowed for a file under `eval/` or outside the checkout, and refused
  for any other file in the checkout, including internal/ci/. The other
  verbs that take files or a project (`test`, `fix`, `build`, `lsp`,
  `compile`, `-e`) type-check what they read or act on the project at
  the caller's working directory. Nothing enforces that directory.
- With no argument, `bin/cosmic-bootstrap` prints an entry point rather
  than the release path. The entry point is a small script, one per
  checkout path and release, at
  `$XDG_CACHE_HOME/cosmic/bootstrap/entry-<sha256>`. It performs the
  same check, runs the release without fetching it again, and removes
  `COSMIC_BOOTSTRAP` from the release's environment. Entries accumulate
  there and are never pruned. `$(bin/cosmic-bootstrap)` in
  [`internal/ci/stage.tl`] (which builds the driver and runs its verbs)
  uses this entry point, so runs through it are held. **The guard holds
  every caller that takes the documented paths.** For anything else it
  is convention, not enforcement: `bin/cosmic-bootstrap --raw-path`
  prints the release's own path (its only caller is
  [`internal/ci/bootstrap_test.tl`], which reads and copies the binary),
  and the release binary is reachable in the cache and from any process
  running on it. Deliberate use of the raw binary is a review matter.
- `check-islands` type-checks each listed file alone on the release
  without running it. It fails if a listed file is missing, if a
  `standalone(` call in `internal/build/zig.tl` names a file not in the
  list or does not pass a string literal on its line, or if the list
  omits `internal/build/paths.tl`. It also runs the release's check over
  all of `internal/ci/`, which the driver's tests do not cover because
  they compile only what they require. `internal/build/ci_tree_test.tl`
  holds the list to [`internal/ci/strict-files.txt`].
- Shell, [`Islands.paths`], and `internal/build/ci_tree_test.tl` (which
  cannot require `internal/ci/`) all parse the list the same way: one
  path per line, `#` comments stripped, and white space trimmed from
  both ends.
- A refusal of a type error names the file, the list and the pinned
  release, and says to use only that release's APIs or move the pin.

What is not covered: a process running on the release can run its own
binary (`Proc.executable()`, `Proc.relaunch()`), so no wrapper or entry
point can stop it. Every use of `Proc.executable`, `Proc.relaunch`, and
`Proc.relaunch_command` in `internal/ci/` and the tree's scripts is
listed below. Any new one is the residual described after the list:

- `internal/build/zig.tl` runs `internal/build/patch.tl`,
  `internal/build/zig_fetch.tl`, `internal/build/retire.tl` and
  `internal/build/seeded_boot.tl` that way. Its `standalone(` calls are
  counted, and each file must be in the list.
- `internal/build/seeded_boot.tl` restarts the release to compile the
  seed (`Proc.relaunch`).
- `internal/build/stage_wuffs_parsers.tl` runs
  `internal/build/write_wuffs_parsers.tl` in a project that it writes
  outside the checkout (`Proc.relaunch_command`).
- `check-islands` ([`Islands.complaint`]) checks the listed files.
- [`BuildPaths.directory`] in [`internal/ci/build_paths.tl`] runs
  `internal/build/paths.tl` that way to resolve the build directory
  (verified to be in the list). [`BuildPaths.driver`] refuses a
  `--standalone` of its own.
- [`internal/ci/run_local.tl`] starts only `internal/build/paths.tl`
  that way. It runs standalone, so it cannot use internal/ci/'s modules.
- [`BuildPaths.driver`] builds the driver's command line
  (`Proc.relaunch_command`, or the cosmic path from
  [`internal/ci/launch.tl`] for a host program of the driver) and starts
  nothing itself. Its callers that run a file standalone are listed
  above. [`internal/ci/cache_trim.tl`] runs a cosmic verb.
- `cosmic release get --cache` (`cmd/cosmic/help/release.tl`) writes the
  verified binary into the bootstrap cache and runs no file.
- [`internal/ci/launch.tl`] reads the cosmic path for the driver's
  program from the text beside the program. [`internal/ci/stage.tl`]
  writes the entry point there, so CI's driver runs through the entry
  point. For a test's program, built from the modules its run compiled,
  [`internal/ci/driver_fixture.tl`] (a module only tests require) writes
  the test's `Proc.executable()`. A source run never reads it.
- Relaunches that run no file standalone (a project or a verb):
  [`internal/ci/orchestration.tl`] runs `cosmic test`,
  [`internal/ci/cache_trim.tl`] runs `cosmic cache trim`, and
  [`Islands.project`] checks `internal/ci/`. The `*_test.tl` files in
  `internal/ci/` start the driver on fixtures they write in their own
  directories, outside every checkout.

A new site in `internal/ci/` that relaunches the driver on a file is the
residual risk: nothing catches it automatically, so code review must
catch it. A type error in such a file is still caught, because all of
`internal/ci/` is checked on the release, but its run is not. Every
other file in the checkout reaches the release through the wrapper, the
entry point, or code review.

## running the platform job locally

[`internal/ci/run-local`] runs the platform job's phases (`build`
through `portable`) on this machine, for its own target. It uses this
checkout's own tool (the one `bin/cosmic` runs) as the driver instead of
the pinned release. When it starts, it:

- snapshots the working tree, tracked and untracked files alike, into a
  fresh candidate outside the checkout
- removes the build directory the last candidate built in
- sets the environment variables a workflow job sets
- starts the candidates' zig cache from the shared project cache
  (`COSMIC_ZIG_CACHE`, default `~/.cache/cosmic/zig-project`)

A state with no compiles starts with a copy of the shared build cache
(`~/.cache/cosmic/build/cache.db`). When you run it as root, that
cache must be where no other user can change it. Each time run-local starts,
it copies this checkout's `internal/ci/` (including fixtures) and runs
the driver from that copy. After one full run,
`internal/ci/run-local fixtures` re-runs edited fixtures against the
same products. You can also run a failed phase of a plain run again by
name. The phase first removes what its last attempt left. Named phases run in
the order given.

Each phase writes its log under `$COSMIC_CI_LOCAL/logs/`. The default
state directory is `${TMPDIR:-/tmp}/cosmic-ci-local-<uid>/<key>`, keyed
by the checkout's path so worktrees can run at once. Each run using that
default records its checkout in `<key>.source` beside its state and
removes the state of every recorded checkout that is gone. A state with
no record stays until deleted. A run's last line is
`run-local: exit <status>`. A log without that line is from a run that
was cut off. While running, a run keeps `running` in its state and
removes it however the run ends. A run killed outright (SIGKILL, out of
memory, or a container restarted under it) leaves `running` behind, and
the next run reports why the last run did not end. A run holds its state
until it ends, so a second run on the same state is refused and names
the process of the first.

What a run reached stands for the next run of the same checkout, even
though its candidate is fresh. The state keeps the candidates' compiles,
their zig cache (`zig-build/`), and the suites' verdicts
(`cache/verdicts/`). A suite runs only the tests reached by an edit
since then, as a pull request's suite does on main's verdicts
(`COSMIC_CI_EVENT=local`, [`internal/ci/orchestration.tl`]'s `stands`).
Unsandboxed fixtures run each time. On a host that cannot sandbox any
test (macOS, or a Linux host that refuses namespaces), nothing holds a
test to what it declares, so every test runs on a new candidate. A
`build` or `boot` restarts the zig cache after a boot that was cut off
or failed (a tree the compiler refuses is not such a failure), and when
the cache exceeds 4 GB. Run `COSMIC_CI_EVENT= internal/ci/run-local` to
run every test. On four cores, a first run takes 55 minutes. A second
run after an edit to `internal/ci/` takes 20.

`boot` in place of `build` makes the candidate and boots it without the
native suite. Start a run for the later phases with `boot`, such as
`internal/ci/run-local boot assemble fixtures`.

`internal/ci/run-local boot self-rebuild` runs only the self-rebuild
regression ([`fixtures/self_rebuild_test.tl`]) on the tool the `boot`
phase booted. That fixture tests a rename or unlink under a running
tool, refusals, a rebuild that fails and boots or does not, and a
rebuild by concurrent runs. The `self-rebuild` phase builds what that
fixture reads: the product, the hook cores, and the fixture runtime. It
skips the format check, the launcher, the checked suite, and the other
fixtures, which `assemble` and `fixtures` still run. On four cores with
warm zig caches, it takes about 2 minutes (80 s for the fixture). Run
`internal/ci/run-local self-rebuild` to run it again on the last
candidate after a fixture edit. Because `self-rebuild` remakes the
product and the runtime, run `assemble` again before a later `fixtures`
or `portable`. A change to `internal/build/reboot`,
`internal/build/identity`, the seed, or the startup handshake can pass
the suite and `cosmic check` and still fail this fixture.

Like a pull request's CI, run-local sets `COSMIC_CI_FIXED_POINT=skip`
unless you set it. This makes `fixtures` skip the fixed-point
regression, its slowest fixture. Any other value, such as `run`, runs
that fixture.

`COSMIC_CI_REQUIRE_SANDBOX=1` fails a leg that cannot sandbox any test
worker. ci.yml sets it on the Linux legs because their container
provides what the sandbox needs. run-local leaves it unset because many
development hosts refuse unprivileged user namespaces (Ubuntu 24.04's
`kernel.apparmor_restrict_unprivileged_userns=1` and most containers),
so the suite runs unsandboxed there. Set `COSMIC_CI_REQUIRE_SANDBOX=1`
to require sandboxing in a local run.

Each leg also promises the host requirements that
internal/ci/capabilities.json lists for it (matching a `requires` name
in a test module's policy). The driver passes that list to every suite's
`cosmic test` as `COSMIC_TEST_PROMISES` and passes the leg's name
(`COSMIC_WORKER`) as `COSMIC_TEST_LEG`. Any run, sandboxed or not, fails
a module whose promised requirement is absent. Workers that are not legs
(provenance, fuzz) promise none. tailnet-interop.yml sets its own list.
`run-local` sets neither variable, so a local run only reports.
`bin/cosmic check .` fails a requirement that no leg promises.

When `COSMIC_CI_REQUIRE_SANDBOX=1` is set, every phase's `cosmic test`
runs each worker sandboxed to its declared inputs
(`COSMIC_TEST_SANDBOX=1`) under a `cosmic.sandbox` policy
(`internal/build/test_policy.tl`). This is also the default wherever
sandboxing is available, but with `COSMIC_CI_REQUIRE_SANDBOX=1` the run
fails instead of running unsandboxed when sandboxing is unavailable.

CI runs the driver unprivileged. As root, a permission that a fixture
expects to be refused may be granted. When invoked as root, run-local
hands the state directory to `$COSMIC_CI_LOCAL_USER` and runs the driver
as that user. The default is `$SUDO_USER` under sudo, or `daemon`
otherwise. An account whose user or group is an overflow id (65534 like
`nobody`, or 65535) is refused, because a sandbox also refuses it. The
checkout stays owned by root and must be readable by that user. If that
user cannot read the zig seed (for example, because `/root` is private),
run-local copies the seed to a directory of the run's own so the build
stays warm. It does not copy the seed if the seed is a link, or if any
user other than root can change what the seed's path leads to.

## runner users

`macos-aarch64` runs every step as the unprivileged host runner user.
The three Linux legs run their actions (checkout, caches, uploads) on
the host as the host runner user, and run their `run:` steps in a
container built from `internal/ci/images/`. Each step starts that
container with the options spawn's sandbox needs
([`internal/ci/leg_container.tl`]). Inside the container, each step runs
through `leg-shell` as an unprivileged `runner` user. Root creates that
user with the same uid as the host runner, so it owns what the actions
wrote without a hand-over. See `.github/workflows/ci.yml` and its leg actions
(`.github/actions/leg-*`) for the exact step order, and "the workflow"
below for the container's options and why each is needed. A step's root
has its own cache inside the container, which takes the pinned release
from the runner's cache (`COSMIC_CACHE_SEED`).

Orchestration copies `internal/ci/` once per fixture into a separate,
external fixture project because each fixture needs a fresh working
database. Each fixture runs on the pinned host that `Proc.executable()`
returns. The checked-in pin (`cosmic-driver.pin`) is the production
trust root. Local development may preseed a temporary pin cache with a
digest-verified locally built host, but that does not establish release
publication or immutability.

`platform` and `provenance` read their context from environment
variables rather than positional arguments:

- `GITHUB_WORKSPACE` (the candidate checkout root)
- `RUNNER_TEMP`
- `COSMIC_WORKER` (set by the workflow from `matrix.leg`, or to
  `provenance` for the join in ci.yml's `ci` job)
- `TARGET` (for `platform` only)

All driver state lives under `$RUNNER_TEMP/cosmic-ci/`, outside the
candidate checkout. The platform work directory is
`$RUNNER_TEMP/cosmic-ci/platform`, and the provenance products directory
is `$RUNNER_TEMP/cosmic-ci/products`.

[`Runner.phase`] returns a platform or provenance phase's exit status.
The orchestration callback chooses its work and returns an integer. A
returned failure keeps its status without another diagnostic. An
exception exits with code 1 and writes its full text to stderr. When a
nested command or in-process step fails, stderr names it and how it
ended.

When a command fails, [`internal/ci/failures.tl`] collects the output
lines that say what failed: a test's or tree check's `FAIL`, a checker,
C compiler, linker, or git error, an uncovered C function, or a timeout.
Those lines become `::error::` annotations and a block on the job's
summary page, and are kept in `$RUNNER_TEMP/cosmic-ci/failures.txt`. A
failed leg's "say again what failed" step (`cosmic-ci failures`) prints
them before the tree is moved back, so the log ends near the failure.
Like suites, the phases' build and check commands keep their output in
files under `$RUNNER_TEMP/cosmic-ci/said/` and print it whole when they
end. While each command, suite, or fixture runs, a file in `running/`
beside `said/` records its name. If a job is cancelled or times out
under it, the step still prints the end of that command's output.

Each suite that a platform phase runs (the native (`local`) suite, the
checked and portable suites, and each fixture's `cosmic test`) lists its
skipped tests by reason on the job's summary page.
[`internal/ci/suite_output.tl`] reads them from the suite's stdout.
Every suite of the tree runs with `--census`. Its log prints its key
parts and what the restored verdict cache held: each set of key parts
the cache's rows were kept under, and how many rows. A fixture that
builds a checkout does not share its verdicts. Product, runtime,
launcher, and identity fixtures declare the artifacts they read, and
their keys follow those contents. The noexec fixture does the same on
Linux. On macOS, its unsupported operation is omitted, while ordinary
launcher coverage remains.

A fixture can leave figures with [`Fixture.figure`]. The job log shows
them, each prefixed with the fixture's name, after the fixture runs.
They appear only when the fixture actually runs, not when its verdict
stands.

## the commands

`cosmic-ci --help` says what each command does and takes. The header of
its module says how it works, what it reads from its environment and
what it holds itself to.

ci.yml, with its leg actions, runs:

- `platform`, `provenance`: [`internal/ci/orchestration.tl`]
- `failures`: [`internal/ci/failures.tl`]
- `compiles-trim`, `verdicts-trim`: [`internal/ci/compiles.tl`] and
  [`internal/ci/verdicts.tl`], over [`internal/ci/cache_trim.tl`]
- `checks-seal`: [`internal/ci/checks_seal.tl`]
- `carry-find`, `carry-join`: [`internal/ci/carry.tl`]
- `ref-caches`: [`internal/ci/ref_caches.tl`]
- `github-reach`: [`internal/ci/github_reach.tl`]
- `zig-restat` (fuzz.yml and tailnet-interop.yml run it too):
  [`internal/ci/zig_restat.tl`]
- `merge-base`: [`internal/ci/merge_base.tl`]
- `leg-host-id`: [`internal/ci/host_id.tl`]
- `changed-paths`: [`internal/ci/changed_paths.tl`]
- `jobs`: [`internal/ci/jobs.tl`], over [`internal/ci/train_suites.tl`]
- `unentered-join`: [`internal/ci/unentered.tl`]

The other workflows, by job, run:

- prerelease.yml `next`: `prerelease-next`,
  [`internal/ci/prerelease_next.tl`]
- prerelease.yml `publish`: `prerelease-stage` and `prerelease-publish`,
  [`internal/ci/prerelease.tl`]
- promote.yml `promote`: `release-promote`,
  [`internal/ci/release_promote.tl`]
- train.yml `train`: `train`, [`internal/ci/train.tl`]
- find.yml `choose` and `at`: `find-jobs`, [`internal/ci/find.tl`], and
  `platform`
- tests.yml `tests`: `platform`
- macos.yml `macos`: `platform`
- fuzz.yml `fuzz`: `fuzz`, [`internal/ci/fuzz.tl`]
- ci-images.yml: `image-build` and `image-publish`,
  [`internal/ci/images.tl`]
- zig-copy.yml `copy`: `zig-copy`, [`internal/ci/zig_copy.tl`]
- probe-branches.yml `sweep`: `probe-branches`,
  [`internal/ci/probe_branches.tl`]
- js.yml `js`: `platform`
- native-host.yml `native-host`: `platform`
- bench.yml `bench`: `merge-base`, `bench-old`
  ([`internal/ci/bench_old.tl`]) and `zig-restat`
- agent-eval.yml `eval`: `identity-run`, [`internal/ci/identity.tl`]

Commands you run by hand:

- `failed` ([`internal/ci/failed.tl`]): lists what failed in a red run
  and which tests also failed in main's newest full run.
- `hand-over` ([`internal/ci/hand_over.tl`]): checks a branch, pushes it
  and opens its pull request.
- `train-by-hand` ([`internal/ci/train.tl`])

`bin/cosmic check .` runs `check-islands` ([`internal/ci/islands.tl`]).

## the workflow

`.github/workflows/ci.yml` says what each step does. This section
explains why.

Its two leg jobs (`platform`, and `checked` with its `checked` and
`narrowing` phases) share their first and last steps through three
composite actions:

- `.github/actions/leg-setup`: the container, the pinned zig, the zig
  build outputs and the driver.
- `.github/actions/leg-verdicts`: the host's name and main's verdicts.
- `.github/actions/leg-teardown`: a failed run's diagnostics, the
  container's removal and the tree's move back.

A composite action's status functions see only its own steps, so
leg-teardown reads the job's status from an input (`job.status`).

### what runs where

A train gates what lands. A push to main fills the caches that later
runs restore. The daily run and a manual run of main test all four legs,
including macOS, for the prerelease. A push to any other branch
runs nothing.

- **a push to a branch** that is not a train runs no CI. A train tests
  every change before it lands, and your local checks (`bin/cosmic fix`,
  `bin/cosmic test`, [`internal/ci/run-local`]) cover the branch (see
  `doc/contributing.md`). A **manual run** (`workflow_dispatch`) of a
  branch runs the same jobs as main's daily run except macOS, unless you
  pass `-f macos=true`. It runs the checked and narrowing suites whole,
  in six and four shares. Its gate is named `gate`, not `ci`. Nothing
  checks the caches its ref holds, so it lets no commit onto main.
- **a pull request** runs four jobs at once and a gate named `gate`.

  `linux-x86_64-1of2` and `linux-x86_64-2of2` each boot the tree and run
  half of the native suite (`cosmic test --shard`), including
  internal/ci/'s tests. When run whole, the native suite finished last
  in 39 of 41 runs. Neither half stops the other, so each shows all of
  its failures. The gate fails if neither half enters a C function, as a
  whole run does, even if a half is red (`unentered-join`, below). If a
  half ends before it can write its list, the gate cannot tell.

  `check` also boots the tree. It checks the format of the paths the
  pull request changed since its merge base with main (cosmic-ci
  changed-paths, `cosmic check --changed`). That lays out only those
  paths while running every cross-file check (including markers checked
  against that base) over the whole tree. If a Wuffs parser changed,
  `check` verifies the core's Wuffs parsers against their compiler
  (`bin/wuffs-parsers --check`). It then runs extra checks on the
  change's tests that would otherwise fail only on a train or macOS
  ([`internal/ci/changed_tests.tl`]): it runs the changed test modules
  with `--check-types` (`changed-types`) and unsandboxed
  (`changed-unsandboxed`), at most 30 of them, and none if the changed
  paths are unknown. Last, it runs the core for wasm in the runner's
  Node 24 (`core/wasm/host_check.mjs`).

  `product` runs linux-x86_64's assemble and regressions, where a break
  in a train would stop every change in the train. If the driver's pin
  moves, `product` checks GitHub's API through the driver
  (`cosmic-ci github-reach`). It also runs the test modules that require
  the checked core and load a module the pull request changed, on the
  core that its boot built (`changed-core`). If the pull request changes
  what the core is built from, or if the changed paths are unknown,
  `product` runs all of those modules.

  A draft pull request runs the same checks, and marking it ready runs
  nothing. The native suite stands on main's verdicts
  ([`internal/ci/orchestration.tl`]'s `standing_events`), so it runs
  only the tests the change reaches. It saves nothing. A pull request
  that changes a path macos.yml lists also runs the `macos-aarch64`
  native suite in its own run (`macos`), which a train waits for. That
  run leaves out the tests of `internal/build`, `internal/ci` and `eval`
  that darwin-tests.txt does not list (`COSMIC_CI_SUITE_DIRECTORIES`). A
  change to a path js.yml lists checks the JavaScript modules and a
  program as a Worker (`js`), and a page in Safari (`safari`). A change
  to a path native-host.yml lists builds the core's native host for Linux,
  compiles its own C for macOS and iOS, and runs its cases
  (`native-host`).
- **a train** (a push to `train/**`) is a branch on main that holds
  several reviewed changes, one merge commit each. Main's ruleset
  accepts only a commit whose `ci` check passed, and only a push's gate
  has that name. Once a train's `ci` check passes, main moves to that
  exact commit. A train runs:
  - `linux-x86_64-1of2`, `linux-x86_64-2of2` and `check`, as on a pull
    request.
  - The native suites of `linux-aarch64` and `alpine-x86_64`.
    `alpine-x86_64` runs in halves too, because when run whole, one of
    the two finished last in 11 of 15 trains.
  - `product`: linux-x86_64's assemble and regressions, including the
    self-rebuild regression and the fixed-point regression that a pull
    request leaves out.
  - Both phases of the checked job.

  Some checks run only on the daily run or a manual run,
  and hold up the prerelease: the portable suite, the comparison of the
  products, and the regressions on linux-aarch64 and alpine-x86_64. The
  assemble step for linux-aarch64 and alpine-x86_64 runs first on main's
  push. linux-aarch64's assemble runs the modules of
  [`internal/ci/aarch64-linux-tests.txt`] on the checked core, while a
  train runs them in that leg's native suite on the release core. As on
  a pull request, the gate fails if neither half of a native suite
  enters a C function, but only once every other job passes.

  No train runs macOS. Five macOS runners serve every run, so nothing
  would land while trains waited for one. A failure that appears only on
  macOS is caught by main's next full run and holds up the prerelease.
  Beside the daily run, a green push to main starts a full run if none
  started in the last two hours (`prerelease-next`).

  The checked suite and the checked narrowing suite repeat the native
  suite's tests on slower builds. A train runs one of four shares of
  each (`linux-x86_64-checked-2of4`,
  `linux-x86_64-checked-narrowing-2of4`; `cosmic test --shard`). Its
  commits name the share (`Checked-share: 2/4`), advancing from the
  share named by main's newest commit. Any four consecutive trains
  therefore run every test, and a break lands at most three trains
  before a train catches it (`train` then tests main alone). Smaller
  trains that repeat a share add to that delay. Those smaller trains
  look for a change at fault: they run the share that failed instead of
  the next one, and they use `wide` (the whole checked suite) if the
  failure happens only when the whole suite runs.

  The `jobs` job reads the `Checked-share` line and what the train
  changed ([`internal/ci/train_suites.tl`]). A train that changes what
  the core is built from, or whose line ends in ` wide`, runs the whole
  checked suite in six shares at once (`linux-x86_64-checked-1` to
  `-6`). A single share cannot check unentered C functions alone: each
  share writes the C functions its tests did not enter
  (`COSMIC_TEST_UNENTERED`), and when a run includes every share, the
  gate fails for any function no share entered
  ([`internal/ci/unentered.tl`], `unentered-join`), just as the daily
  run does on the whole suite. A function whose last test another train
  removes is therefore caught by the daily run or by the next train that
  changes the core. The native suite cannot stand in for it, because the
  checked core has about 170 functions that the release build inlines or
  leaves out. A train whose commits name no share runs both suites
  whole, in six and four shares, like a branch's manual run.

  A train takes as long as its longest job. Main moves only to a train's
  commit, so checking what each train changed keeps main's whole tree
  checked. A failing test stops no other test (no `--bail`): a train
  holds several changes, and one run of a suite names every change to
  leave out. If the compiler refuses a file in the tree, each job that
  builds stops at its boot in minutes (`COSMIC_BOOT_WHOLE=1`), and the
  search for the change at fault runs after that first run, but only
  builds each commit. Any other failure retries its failed jobs once,
  because it may be a flake. A flake seldom hits two machines, so if
  every failing test fails in two jobs, the first failure counts. A
  train with several changes does not wait for its remaining jobs then:
  the next run of train.yml, triggered whenever a ci run ends, cancels
  them.

  find.yml then looks for the change at fault ([`internal/ci/find.tl`]).
  It runs the failing tests (or those that failed in two jobs) on main
  and on each of the train's commits at once, in about 5 minutes. A
  change that causes a test to fail when it passed before is set aside,
  and the other changes ride the next train together. If find.yml
  identifies no change at fault, a first failure's jobs run again. If
  train.yml cancelled the first run for that search and the second run
  fails different tests, find.yml runs once more on those tests. After that, the train
  is halved instead. A test that fails only in a checked suite is run
  the same way that suite runs it.

  At most two trains run at once ([`internal/ci/train.tl`]). If a train
  is halved, pull requests that were not on it ride one train, and one
  half of the halved train rides another on top of it. If no other pull
  requests are waiting to land, both halves run, each on main. When no
  train is halved, changes that became ready after the first train
  started, or had no room in it, ride the second train on top of the
  first without waiting for the first to finish. If the first train does
  not land, the second is rebuilt. While that outcome is still being
  determined, a failed train that holds no suspects does not count
  toward the limit of two: other pull requests ride a train of their own
  on main meanwhile, and the failed train's check continues if that
  other train lands first. A second failed train does keep them waiting,
  because main may be at fault. A second train (or a hand-made train)
  that stands on the failed train also keeps them waiting while the
  failed train may still pass.
- **a push to main** runs the jobs that fill the caches: a train's
  `check` and the whole native suites of `linux-x86_64`, `linux-aarch64`
  and `alpine-x86_64`. Each suite saves its leg's zig outputs, plus its
  verdicts and compiles if `carry` saved none from the train. `check`
  saves the memo of the tree checks. Each suite job also runs assemble,
  so a train's `product` and checked jobs and the daily run find their
  cores already built. The only thing main's push runs that the train
  did not is assemble for `linux-aarch64` and `alpine-x86_64`. It
  publishes nothing.
- **the daily scheduled run** and **a manual run** of main (or a manual
  run with `macos`) run all four legs (the native suite, credential
  proofs, assemble, regressions, attestation and product) and both phases
  of the `checked` job whole. The Linux legs also run the portable suite:
  the native suite's tests again, on the product. A prerelease waits
  longest for macOS, so that leg skips the portable suite
  (`COSMIC_CI_PORTABLE_SUITE=skip`), except in Sunday's run, and runs as two parallel jobs. Only
  the job with the native suite saves its verdicts and compiles. The gate
  compares the four products (`COSMIC_CI_PRODUCTS=4`), which
  prerelease.yml publishes. A job of its own (`native-library`) builds the
  library of the native host for macOS and iOS, which prerelease.yml
  publishes beside them. A prerelease is tested on all four legs and
  is some hours behind main (`prerelease-next`).

  The daily run and manual runs stand on the verdicts left by main's
  pushes, as a push does (`COSMIC_CI_EVENT`). Because a push keeps no
  rows for the portable suite, that suite runs nearly whole. The macOS
  leg and the checked suites stand on the last scheduled run's verdicts.
  Sunday's weekly run stands on no verdicts, runs the fixed-point
  regression on every leg and builds zig's caches cold. A manual run
  with `every_test` also stands on no verdicts, and one with
  `fixed_point` runs the fixed-point regression too. macOS keys its
  verdicts by the tree's path, which is the same in every run
  ([`internal/ci/place_tree.tl`]).

- **the weekly run** is Sunday's: a net for what the other runs leave
  out. Beside that run of ci.yml, which also runs the portable suite on
  macOS and holds every Wuffs parser to its compiler, each workflow that
  tests cosmic some other way runs on main: native-host.yml, js.yml (the
  browsers and the Worker), mcp-conformance.yml, tailnet-interop.yml,
  ninefront.yml, format-sets.yml and fuzz.yml. Not agent-eval.yml, which
  spends money, or bench.yml, which compares two commits.

Each job is a plain sequence of steps on one runner. No job waits on
another, except the gate and, on a push to main, the suites waiting on
`carry`. A pull request, a train or a daily run takes only main's caches
from other runs.

Only a push to main downloads another run's artifacts. Because main
moves to the exact commit a green train tested, main's `carry` jobs join
the halves of the verdicts and compiles uploaded by that train's suites
(`carry-<job>`, kept for a day) and save them as main's newest caches
before main's suites start and stand on them ([`internal/ci/carry.tl`]).
A pull request based on that commit can then stand on those caches a
minute or two after main's run starts, rather than waiting for it to
finish. (Main's runs execute one at a time, so a run may first wait for
the previous one.) Those cache names end in the commit, and main's
suites, which would add about 3 tests and 80 compiles, save none of
their own. If no train tested the commit, or if `carry` fails (which
does not fail the run), main's suites run what does not stand and save
it.

If the train built the C core on a vendor part that main has no zig
outputs for, its `product` job also uploads zig's outputs. `carry-core`
saves them under main's own hashes as `train-…`, which pull requests
and trains restore until main's linux-x86_64 suite builds and saves its
own without restoring them. Main restores none of those `train-…`
caches. A pull request or a train stands on what main's last push saved,
and a train's checked shares stand on what the last scheduled run saved.
A row stands only for a test with the same key, so a cache decides how
many tests stand, never whether a test is right.

No train run saves a cache, but a train branch can be pushed to again,
and a run restores its own ref's caches before main's. A cache on that
ref was saved by code from an earlier run, and restoring it extracts its
archive over the checkout. Every job that restores a cache therefore
waits on the `jobs` job. `jobs` restores no cache and fails a train
whose ref holds one (`cosmic-ci ref-caches`). The `ci` gate lists the
ref's caches again after every job finishes to catch any cache written
during the run. A cache that GitHub evicts before the second listing
goes unseen.

The format check stands on the memo of the tree checks (the shared rows
of `internal/build/check_memo.tl`, in the cache directory).
`cosmic-ci checks-seal` ([`internal/ci/checks_seal.tl`]) keeps the rows
the run used, in one file with no write-ahead log, and main's push saves
it (`checks-linux-x86_64-<sha>`). The rows hold the layout of each file,
the results of the C check, the links, the markers, and the checks of
the projection.

`COSMIC_CI_SAVES` is `true` only for a push to main and the scheduled
runs, the only runs that save a cache, and only while a ruleset protects
main. It is decided in the top-level `env`. The driver does not read it
(it is `COSMIC_CI_*`, which a suite's workers are never given).

The `jobs` job chooses the jobs for a run (`cosmic-ci jobs`,
[`internal/ci/jobs.tl`]): the platform job's matrix, the `checked` job's
matrix and how many products the gate compares. The platform job's
matrix holds:

- For a train: a pull request's jobs, `linux-aarch64`'s suite and the
  halves of `alpine-x86_64`'s suite.
- For a push to main: `check` and the three Linux legs' suites, each
  whole.
- For the daily run and a manual run of main or with `macos`: the three
  Linux legs whole, and macOS's leg as two parallel jobs,
  `macos-aarch64` (the native suite) and `macos-aarch64-product`
  (assemble, regressions, attestation and product).
- For any other manual run: every leg except macOS.

A pull request does not wait about 20 s for `jobs`: ci.yml spells out
its four jobs directly, and internal/build/workflows_test.tl keeps them
matching [`internal/ci/jobs.tl`]. Each entry sets the job name (`name`),
the host (`leg`: its caches, its verdicts and `COSMIC_WORKER`), the part
of the leg to run (`part`: `all`, `suite`, `check` or `product`), and
the share of the native suite (`shard`, `COSMIC_CI_SHARD`: `1/2`, or ""
for all of it).

A newer push to a train supersedes its previous run, and a newer manual
run supersedes an earlier manual run on the same branch. Every run on
main finishes, and pushes to main run one at a time in one concurrency
group so their saved caches land in commit order. macOS's verdicts and
compiles come only from the daily run, which is the only run that both
runs macOS and saves caches. GitHub keeps at most one pending run per
concurrency group and cancels it when a third arrives, so a commit that
lands while main is busy and another run is already waiting gets no run.
Scheduled runs have their own group, because a scheduled run pending
behind a push would be cancelled by the next push. Manual runs have a
group per ref: they save nothing, so in main's group a manual run could
cancel a pending push or be cancelled by one. A train divides its own
runs and main's runs by the number of changes it holds.

### the Linux legs' container

spawn's sandbox (`core/process.h`'s `Sandbox`) confines a test's child
in a new user namespace, where it mounts, unveils and goes offline. A
Linux leg's container needs these four relaxations and no more. With all
four in place, every sandbox part (landlock, offline, unveil,
unveil+offline, and a seccomp filter) holds as uid 65534 on the ubuntu
and alpine images on ubuntu-24.04 (x86_64) and the ubuntu image on
ubuntu-24.04-arm (aarch64). Each item below states what fails without
it:

1. The host's `kernel.apparmor_restrict_unprivileged_userns=1` (set on
   GitHub's hosts) withholds a new user namespace's capabilities from a
   process that no AppArmor profile allows to have them. With it on, no
   container option lets any part that needs a namespace hold.
   [`internal/ci/leg_container.tl`] turns it off before the container
   starts.
2. Docker's default seccomp profile allows `unshare`, `mount`,
   `umount2`, `mount_setattr`, `open_tree` and `move_mount` (a root
   binds each path from a checked descriptor) only with `CAP_SYS_ADMIN`,
   and allows `pivot_root` to none. Without them, a user namespace fails
   with EPERM. [`internal/ci/leg_container.tl`] narrows
   `.github/seccomp/default.json` (moby's default at a pinned commit,
   checked by its sha256) to allow only those seven syscalls instead of
   using `seccomp=unconfined`, which drops every other rule. A sandbox
   started inside a sandbox also needs `chroot`, which the default
   allows with `CAP_SYS_CHROOT`, one of Docker's own capabilities. The
   container holds no extra capability.
3. Docker's default AppArmor profile denies mount. With the narrowed
   seccomp profile alone, unveil still fails with EACCES.
   [`internal/ci/leg_container.tl`] loads `cosmic-leg`, which starts
   from docker-default's rules and allows mount, umount, pivot_root and
   userns. It starts the container under `cosmic-leg`, so
   docker-default's other denials still hold.
4. Docker's masked `/proc` paths keep a confined child from mounting a
   procfs of its own, so the container starts with
   `systempaths=unconfined`.

The runner creates a job's `container:` before any step runs, so a step
cannot set up the sysctl or the AppArmor profile for it. A step starts
the container instead, with `--init`, because a process-group kill
leaves orphans and the suite checks that they are gone, not uncollected
zombies. The runners are ephemeral VMs.

### the leg's host

Every declared-key verdict's key holds host details that no file on the
host records (`COSMIC_HOST_ID`, `internal/build/declared_key.tl`'s
`host_identity`). On a Linux leg, this is the engine's version and how
the container starts (all in [`internal/ci/leg_container.tl`], which is
hashed). On macOS, it is the runner's image label. An edit to
[`internal/ci/leg_container.tl`] changes every Linux leg's
`COSMIC_HOST_ID` and its verdicts. ci.yml is not part of it, so an edit
to ci.yml does not.

What the host has installed is tracked apart (`COSMIC_SYSTEM_ID`,
`system_identity`): a Linux leg's image, or the macOS runner's image
version. Only the key of a module given the system's paths holds it.

The verdict cache is named by `COSMIC_HOST_ID` (on a Linux leg, with the
image) and by the kernel release series ([`internal/ci/host_id.tl`]),
which every key also holds. For example, `7.0.0-1014-aws` and
`7.0.0-1017-azure` (the builds ubuntu-24.04 runners land on) both map to
`7.0`, so those runners share one cache and their verdicts. A build or
version string within one series is in neither the cache name nor any
key.

Processor features are in neither the cache name nor a key, except for
the key of a module that declares `cpu_features` (doc/testing.md,
"processor features"). Runners with different processors therefore
restore one cache. The step logs the kernel, the machine and the
processor's model (where /proc/cpuinfo names one) to show which host
differs.

### the caches

Each cache entry is keyed by its content. Main's runs save entries
(`COSMIC_CI_SAVES`), and every run restores the newest entry by prefix:

- A leg's verdicts (named by its host, below), compiles and parses. Each
  is trimmed to the rows the run used since its start and named by their
  digest ([`internal/ci/cache_trim.tl`]), so a run that only hits
  restored rows saves nothing new.
- The zig build outputs, once per vendor, core part and leg. Outputs
  from a run where assemble fails after the boot are saved apart
  (`<vendor>part-`), so a red run still warms the next one.
- The pinned zig and the driver's bootstrap, keyed by their pins.

A restore decides only how many tests stand, never whether a verdict or
a compile is right, because every row is keyed by its own inputs.

The weekly run uses no cached verdicts, so a pass that a flake left in
main's newest entry is checked again within a week. A run that fails a
test removes that test's row from the entry it saves.

### artifacts

`portable-product-<job>` and `platform-diagnostics-<job>` are named by
the job (`matrix.name`) so the jobs of one leg keep their artifacts
apart. Both are kept for seven days. The `ci` join reads the products
within the run, and prerelease.yml reads them as the run completes. A
re-run of either job more than seven days later cannot download them.

To inspect many runs, `cosmic-ci runs` ([`internal/ci/runs.tl`]) prints
one CSV line per recent run, which `cosmic sql` reads:

    bin/cosmic cmd/ci runs --days 7 --event push > runs.csv
    bin/cosmic sql "SELECT conclusion, count(*), avg(seconds) FROM runs GROUP BY 1" runs.csv

A download that can fail its job (the `ci` join's products and
prerelease.yml's) is tried twice, because the artifact service
occasionally fails a request and stops the whole train. The first try
tolerates failure. If it fails, a step removes the target directory and
sleeps 30 seconds. The second try runs without that tolerance, so a
failure on both tries fails the job. The action retries its own requests
and extractions a few seconds apart; the 30-second pause covers an
outage longer than that.

Removing the target directory matters because a pattern that matches one
artifact extracts directly into `path` instead of a subdirectory. One
try can therefore lay out `path` differently from the other.

An absent artifact name fails the download. A pattern that matches
nothing succeeds (v8 logs "Total of 0 artifact(s)"), so the second try
changes nothing and the consumer fails instead: `provenance` ("no
product to compare") and `prerelease-stage` on the products. A download
that tolerates failure and has no second try stays as it is.

`internal/build/workflows_test.tl` enforces this rule across every
workflow: every download that can fail its job must follow an earlier
download with the same inputs, tried once, with the clearing and
sleeping step between them.

[`BuildPaths.directory`]: build_paths.tl
[`BuildPaths.driver`]: build_paths.tl
[`cmd/ci/main.tl`]: ../../cmd/ci/main.tl
[`Fixture.figure`]: fixture.tl
[`fixtures/self_rebuild_test.tl`]: fixtures/self_rebuild_test.tl
[`internal/ci/aarch64-linux-tests.txt`]: aarch64-linux-tests.txt
[`internal/ci/bench_old.tl`]: bench_old.tl
[`internal/ci/bootstrap-files.txt`]: bootstrap-files.txt
[`internal/ci/bootstrap_test.tl`]: bootstrap_test.tl
[`internal/ci/build_paths.tl`]: build_paths.tl
[`internal/ci/cache_trim.tl`]: cache_trim.tl
[`internal/ci/carry.tl`]: carry.tl
[`internal/ci/changed_paths.tl`]: changed_paths.tl
[`internal/ci/changed_tests.tl`]: changed_tests.tl
[`internal/ci/checks_seal.tl`]: checks_seal.tl
[`internal/ci/compiles.tl`]: compiles.tl
[`internal/ci/driver_fixture.tl`]: driver_fixture.tl
[`internal/ci/failed.tl`]: failed.tl
[`internal/ci/failures.tl`]: failures.tl
[`internal/ci/find.tl`]: find.tl
[`internal/ci/fuzz.tl`]: fuzz.tl
[`internal/ci/gate.tl`]: gate.tl
[`internal/ci/github_reach.tl`]: github_reach.tl
[`internal/ci/hand_over.tl`]: hand_over.tl
[`internal/ci/host_id.tl`]: host_id.tl
[`internal/ci/identity.tl`]: identity.tl
[`internal/ci/images.tl`]: images.tl
[`internal/ci/islands.tl`]: islands.tl
[`internal/ci/jobs.tl`]: jobs.tl
[`internal/ci/launch.tl`]: launch.tl
[`internal/ci/leg_container.tl`]: leg_container.tl
[`internal/ci/merge_base.tl`]: merge_base.tl
[`internal/ci/orchestration.tl`]: orchestration.tl
[`internal/ci/place_tree.tl`]: place_tree.tl
[`internal/ci/prerelease.tl`]: prerelease.tl
[`internal/ci/prerelease_next.tl`]: prerelease_next.tl
[`internal/ci/probe_branches.tl`]: probe_branches.tl
[`internal/ci/ref_caches.tl`]: ref_caches.tl
[`internal/ci/release_promote.tl`]: release_promote.tl
[`internal/ci/run-local`]: run-local
[`internal/ci/run_local.tl`]: run_local.tl
[`internal/ci/runs.tl`]: runs.tl
[`internal/ci/stage.tl`]: stage.tl
[`internal/ci/strict-files.txt`]: strict-files.txt
[`internal/ci/suite_output.tl`]: suite_output.tl
[`internal/ci/train.tl`]: train.tl
[`internal/ci/train_suites.tl`]: train_suites.tl
[`internal/ci/unentered.tl`]: unentered.tl
[`internal/ci/verdicts.tl`]: verdicts.tl
[`internal/ci/zig_copy.tl`]: zig_copy.tl
[`internal/ci/zig_restat.tl`]: zig_restat.tl
[`Islands.complaint`]: islands.tl
[`Islands.paths`]: islands.tl
[`Islands.project`]: islands.tl
[`Orchestration.fixture_project`]: orchestration.tl
[`Runner.phase`]: runner.tl
