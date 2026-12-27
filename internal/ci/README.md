# CI driver

The CI driver is one program, [`cmd/ci/main.tl`], whose modules, tests and data
files are in `internal/ci/`. Both are parts of cosmic's own tree: the root's
`bin/cosmic test` runs the tests and `bin/cosmic check .` checks them. The
tool carries neither ([internal/build/identity.tl](https://github.com/cosmic-lua/cosmic/blob/main/internal/build/identity.tl)'s
`not_carried`), so an edit of internal/ci/ alone changes no boot. `testdata/` holds
fixture input and is excluded from module and test discovery; `fixtures/` holds
the tests the driver places in a fixture project of its own
([`Orchestration.fixture_project`]), which the root's `test` skips but checks.
A module of internal/ci/ requires only `internal.ci.*` and `cosmic.*`, so the pinned release can
run the driver from a copy of cmd/ci/ and internal/ci/ alone.

The pinned host never tries to rebuild itself from the candidate. It runs the
driver from a staged copy, `$RUNNER_TEMP/ci-stage`, with cwd at the stage,
so the host's project is the stage (a real copy, not a link: the pin resolves
links, and refuses a project that holds `cosmic/`). Its working database lands
in the stage's build directory, outside the checkout, where
[internal/build/paths.tl](https://github.com/cosmic-lua/cosmic/blob/main/internal/build/paths.tl)
names it. The driver finds the checkout through `GITHUB_WORKSPACE`.

`bin/cosmic-bootstrap` downloads and verifies the pinned host, caching it by
digest under `$XDG_CACHE_HOME/cosmic/bootstrap`, and tries a failed download
again up to `COSMIC_BOOTSTRAP_ATTEMPTS` times (1 to 20, default 5); it first
copies a verified release from the cosmic cache `COSMIC_CACHE_SEED` names. Each run
hashes the cached binary against the pin again, a cache actions/cache restored
among them, and an entry point holds the cached release it runs to the digest it
is named by. CI sets `COSMIC_BOOTSTRAP_VERIFY`, which refuses a stand-in, and
links the result to a runner path
(`$RUNNER_TEMP/bin/cosmic-driver`, which CI then puts on `PATH` via
`GITHUB_PATH`). Each job does so through one step, the local
`.github/actions/cosmic-driver` action, which restores that cache and
runs [`internal/ci/stage.tl`], which stages internal/ci/ and writes a second
wrapper, `cosmic-ci`, that runs [`cmd/ci/main.tl`] there: CI runs `cosmic-ci ...`.
On a pull request and a train the gate, which runs after every other job, has
[`internal/ci/stage.tl`] stage only [`internal/ci/gate.tl`], its two commands, and what that requires.
`COSMIC_BOOTSTRAP` names another host in place of the pin's, as it does for
bin/zig; it is refused alongside `COSMIC_BOOTSTRAP_VERIFY`, which asks for the
pin's own.

The pinned release reads cosmic's grammar by default, and
the CI driver is put on the job's PATH by a two-line wrapper that runs the entry
point (below), so the release reads `internal/ci/`, the scripts `bin/cosmic-bootstrap` runs and the
ones `internal/build/zig.tl` runs on that release's binary (`internal/build/patch.tl`,
`internal/build/zig_fetch.tl`, `internal/build/retire.tl`, `internal/build/seeded_boot.tl`) in the checker's grammar, held to every rule and to
no ceiling. The `check-islands` command (`cosmic-ci
check-islands ROOT`, which `bin/cosmic check .` runs on a staged copy,
internal/build/fix/pinned_ci.tl) type-checks each of those scripts
alone on the running driver, runs none, and fails on a syntax error or any finding. It also runs the
release's check over the staged copy of `internal/ci/`, since the driver runs
on the release, and has the release compile the standard library's files
of `internal/build/seed.txt`, since an edit to one starts no boot that would.

Which files run standalone on the pinned release is [`internal/ci/bootstrap-files.txt`],
and it is enforced where the run happens, not found by reading the tree. What
holds, and what does not:

- `bin/cosmic-bootstrap` refuses `--standalone <file>` on a file of its checkout
  the list does not name, and the same under `COSMIC_STANDALONE=1` with `<file>`
  as the first word. The target and the checkout are compared as `cd -P` and
  `pwd -P` resolve them (a `..` after a linked directory is the physical one),
  a link in the file's name followed, so a link from outside does not get
  around it. A target whose directory cannot be resolved, `--standalone` with
  no file, and a checkout with no list are refused. A file outside the
  checkout is not held. The `sandbox` verb, which runs any program, is refused.
  A first word `<file>.tl` alone builds the tree around the file, which is how
  `eval/agent` runs its evals and CI runs [`cmd/ci/main.tl`] from its staged copy:
  allowed for a file under `eval/` and outside the checkout, refused for any
  other file of the checkout, internal/ci/ among them. The other verbs that take files
  or a project (`test`, `fix`, `build`, `lsp`, `compile`, `-e`)
  type-check what they read themselves or act on the project at the caller's
  working directory; nothing enforces the directory.
- With no argument it prints an entry point, not the release: a small script,
  one for each checkout path and release, at
  `$XDG_CACHE_HOME/cosmic/bootstrap/entry-<sha256>`, that makes the same check
  and then runs the release without fetching it again, and leaves no
  `COSMIC_BOOTSTRAP` variable in the release's environment. Entries accumulate
  there and are never pruned. `$(bin/cosmic-bootstrap)` in
  [`internal/ci/stage.tl`] (the `cosmic-driver` every job puts on its
  PATH) holds one, so a run by it is
  held. **The guard holds every caller that takes the documented paths.** It is
  convention, not enforcement, for anything else: `bin/cosmic-bootstrap
  --raw-path` prints the release's own path (its only caller is
  [`internal/ci/bootstrap_test.tl`], which reads and copies the binary), and the
  release's binary is reachable in the cache and to any process running on it.
  Deliberate use of the raw binary is a review matter.
- `check-islands` type-checks each listed file alone on the release, and
  runs none. It fails on a
  listed file that is gone, on a `internal/build/zig.tl` `standalone(` call that names a
  file the list lacks or does not name one in a string literal on its line, and
  on a list without `internal/build/paths.tl`. It also runs the release's check
  over all of `internal/ci/`, which the driver's tests, compiling only what they
  require, do not. `internal/build/ci_tree_test.tl` holds the list to
  [`internal/ci/strict-files.txt`].
- The list is read one way in shell, in [`Islands.paths`] and in
  `internal/build/ci_tree_test.tl` (which cannot require `internal/ci/`): one path a line, what a
  `#` starts dropped, white space trimmed from both ends.
- A refusal of a type error names the file, the list and the pinned release, and
  says to use only that release's APIs or move the pin.

What is not covered. A process running on the release can run its own binary
(`Proc.executable()`, `Proc.relaunch()`), so no wrapper or entry point can stop
it. The users of the binary's own path found by reading every `Proc.executable`,
`Proc.relaunch` and `Proc.relaunch_command` of `internal/ci/` and the tree's scripts are these; a new one is the
residual below:

- `internal/build/zig.tl`, which runs `internal/build/patch.tl`, `internal/build/zig_fetch.tl`,
  `internal/build/retire.tl` and `internal/build/seeded_boot.tl` that way: its `standalone(` calls are counted, and
  each file must be in the list.
- `internal/build/seeded_boot.tl`, which starts the release again to compile the
  seed (`Proc.relaunch`).
- `check-islands` ([`Islands.complaint`]), which checks the listed files.
- [`BuildPaths.directory`] in [`internal/ci/build_paths.tl`], which runs
  `internal/build/paths.tl` that way as the build directory's resolver (checked to be
  listed). [`BuildPaths.driver`] refuses a `--standalone` of its own.
- [`internal/ci/run_local.tl`], which starts only `internal/build/paths.tl` that way and cannot use
  internal/ci/'s modules: it runs standalone, which finds none.
- [`BuildPaths.driver`] itself, where the driver's command line is made
  (`Proc.relaunch_command`, or the cosmic [`internal/ci/launch.tl`] names for a host
  program of the driver): it starts nothing. Its callers that run a file
  standalone are listed above; [`internal/ci/cache_trim.tl`] runs a verb of cosmic's.
- `cosmic release get --cache` (`cmd/cosmic/help/release.tl`), which writes the verified binary
  into the bootstrap cache; it runs no file.
- [`internal/ci/launch.tl`], which a host program of the driver (a test's, built
  from the modules its run compiled) reads the cosmic it runs from: the
  text beside the program. A source run, as CI runs the driver, never
  reads it, so this changes nothing the release runs. The text is written
  by [`internal/ci/driver_fixture.tl`], a module only tests require, as the
  `Proc.executable()` of the test that places the program.
- Relaunches that run no file standalone (a project, a verb):
  [`internal/ci/orchestration.tl`] runs `cosmic test`, [`internal/ci/cache_trim.tl`]
  runs `cosmic cache trim`, and [`Islands.project`] checks `internal/ci/`. The
  `*_test.tl` files of `internal/ci/` start the driver on fixtures they write
  themselves, in directories of their own, outside every checkout.

A new site in `internal/ci/` that relaunches the driver on a file is the residual:
nothing catches it, and code review does. A type error in such a file is
caught, because all of `internal/ci/` is checked on the release; its run is not. Every
other file of the checkout reaches the release through the wrapper or the entry
point, or through code review.

## running the platform job locally

[`internal/ci/run-local`] runs the platform job's phases (`build` through `portable`) on
this machine, for its own target, with this checkout's own tool (the one
`bin/cosmic` runs) as the driver instead of the pinned release. It
snapshots the working tree, tracked and untracked files alike, into a
fresh candidate outside the checkout, removes the build directory the
last candidate built in, sets the variables a workflow job
would, and starts the candidates' zig cache from the
project cache every checkout shares (`COSMIC_ZIG_CACHE`, default
`~/.cache/cosmic/zig-project`). A state with no compiles starts
with a copy of the ones every checkout shares (`~/.cache/cosmic/build/cache.db`),
which as root must be where no other user can change them. The driver runs from a
copy of this checkout's `internal/ci/`, fixtures included, taken each time run-local
starts, so after one full run `internal/ci/run-local fixtures` re-runs edited
fixtures against the same products. A phase of a plain run that failed can be run
again by name too: it first removes what its last attempt left. Named phases run in the order given. Each phase's log is under
`$COSMIC_CI_LOCAL/logs/` (default `${TMPDIR:-/tmp}/cosmic-ci-local-<uid>/<key>`,
keyed by the checkout's path, so worktrees can run at once). Each run on
that default records its checkout in `<key>.source` beside its state, and
removes the state of every recorded checkout that is gone. A state with no
record, as each made before records were, stays until deleted. A run's
last line is `run-local: exit <status>`; a log without it is of a run cut
off. While it runs, a run keeps `running` in its state, which it removes
however it ends; a run killed outright (SIGKILL, out of memory, a container
restarted under it) leaves it, and the next run says why the last did not
end. A run holds its state to its end, so a second run on the same state is
refused, and names the process of the first.

What a run reached stands for the next run of the same checkout, though its candidate
is a fresh one. The state keeps the candidates' compiles, their zig cache
(`zig-build/`) and the suites' verdicts (`cache/verdicts/`). So a suite runs
only the tests that an edit since then reaches, as a pull request's does on
main's verdicts (`COSMIC_CI_EVENT=local`, [`internal/ci/orchestration.tl`]'s `stands`);
the unsandboxed fixtures run each time. On a host that
can sandbox no test (macOS, or a Linux that refuses namespaces) nothing holds
a test to what it declares, and every test runs on a new candidate. A `build` or `boot`
starts the zig cache again after a boot that was cut off or failed (a tree the
compiler refuses is no such failure), and past 4 GB.
`COSMIC_CI_EVENT= internal/ci/run-local` runs every test. On four cores a first run took
55 minutes, and the next, after an edit of `internal/ci/`, 20.

`boot` in place of `build` makes the candidate and boots it without the
native suite. A run for the later phases alone starts with it, such as
`internal/ci/run-local boot assemble fixtures`.

`internal/ci/run-local boot self-rebuild` runs only the self-rebuild regression
([`fixtures/self_rebuild_test.tl`]: a rename or unlink under a running tool,
refusals, a rebuild that fails and boots or does not, a rebuild by concurrent runs) on the tool the `boot` phase booted.
The `self-rebuild` phase makes what that fixture reads, the product, the hook
cores and the fixture runtime, and leaves out the format check, the launcher,
the checked suite and the other fixtures, which `assemble` and `fixtures`
still run. On four cores, with the zig caches warm, it takes about 2 minutes
(80 s of them the fixture); `internal/ci/run-local self-rebuild` runs it again on the
last candidate, for a fixture edit. It remakes the product and the runtime, so run `assemble` again before a later `fixtures` or `portable`. A change to `internal/build/reboot`,
`internal/build/identity`, the seed or the startup handshake can pass the suite
and `cosmic check` and still fail this fixture.

Like a pull request's CI, run-local sets `COSMIC_CI_FIXED_POINT=skip` unless the
caller sets it, so `fixtures` skips the fixed-point regression, its
slowest fixture. Any other value, such as `run`, runs it.

`COSMIC_CI_REQUIRE_SANDBOX=1` fails a leg that can sandbox no test worker.
ci.yml sets it on the Linux legs, whose container is given what the sandbox
needs; run-local leaves it unset, since many a development host refuses an
unprivileged user namespace (Ubuntu 24.04's
`kernel.apparmor_restrict_unprivileged_userns=1`, most containers), so the
suite runs there unsandboxed. Set it to hold a local run to the same.

Each leg also promises the host requirements internal/ci/capabilities.json
lists for it (a `requires` name of a test module's policy): the driver
gives every suite's `cosmic test` the list as `COSMIC_TEST_PROMISES` and
the leg's name (`COSMIC_WORKER`) as `COSMIC_TEST_LEG`, and that
run, held or not, fails a module whose promised requirement is absent. A worker that is no
leg's (provenance, fuzz) promises none; tailnet-interop.yml's gives its list itself; and `run-local` sets neither
variable, so a local run only reports. `bin/cosmic check .` fails a
requirement no leg promises.

Where `COSMIC_CI_REQUIRE_SANDBOX=1`, every phase's `cosmic test` runs each
worker sandboxed to its declared inputs (`COSMIC_TEST_SANDBOX=1`), under
a `cosmic.sandbox` policy (`internal/build/test_policy.tl`), as it does by default
wherever it can, and fails where none can be rather than run them
unsandboxed.

CI runs the driver unprivileged, and as root a permission a fixture expects
to be refused may be granted. So invoked as root, run-local runs the driver
as `$COSMIC_CI_LOCAL_USER` (default `$SUDO_USER` under sudo, else `daemon`;
an account whose user or group is an overflow id, 65534 as `nobody`'s or
65535, is refused, as a sandbox refuses it for its user), after handing it the state directory; the
checkout stays root's and must be readable by that user. Where that user cannot read the zig seed (`/root` is
private), run-local copies the seed to a directory of the run's own for it, so the build
stays warm; not where another user than root could change what the seed's path leads to, or it is a link.

## runner users

`macos-aarch64` runs every step as the unprivileged host runner user. The
three Linux legs run their actions (checkout, caches, uploads) on the host,
as the host runner user, and their `run:` steps in a container of the image
`internal/ci/images/` builds, which a step starts with the options spawn's sandbox
needs ([`internal/ci/leg_container.tl`]): each step runs there through the
`leg-shell` shell as an unprivileged `runner` user created, as root, with
the same uid as the host runner, so it owns what the actions wrote with no
hand-over. See `.github/workflows/ci.yml` and its leg actions
(`.github/actions/leg-*`) for the exact step order, and
"the workflow", below, for the container's options and why each is needed. A step's root has a cache of its own in there, which takes the
pinned release from the runner's (`COSMIC_CACHE_SEED`).

Orchestration copies `internal/ci/` once per fixture into a separate, external
fixture project, since each fixture needs a fresh working database; each runs
on the pinned host `Proc.executable()` returns. The checked-in pin
(`cosmic-driver.pin`) is the production trust root; local development may
preseed a temporary pin cache with a digest-verified locally built host, but
that does not establish release publication or immutability.

`platform` and `provenance` read their context from the environment
rather than from positional arguments: `GITHUB_WORKSPACE` (the candidate
checkout root), `RUNNER_TEMP`,
`COSMIC_WORKER` (the workflow sets this from `matrix.leg`, or to
`provenance` for the join, in ci.yml's `ci` job), and, for `platform` only,
`TARGET`. All driver state lives under `$RUNNER_TEMP/cosmic-ci/`, outside the candidate checkout: the platform work directory at
`$RUNNER_TEMP/cosmic-ci/platform`, and the provenance products directory at
`$RUNNER_TEMP/cosmic-ci/products`.

[`Runner.phase`] gives a platform or provenance phase's exit status. The
orchestration callback chooses its work and returns an integer. A returned
failure keeps its status without another diagnostic. An exception is exit
code 1, its full text written to stderr. A nested command or in-process step
that fails is named on stderr, with how it ended.

A command that fails says why again where a reader finds it
([`internal/ci/failures.tl`]): the lines of its output that say what failed
(a test's or the tree check's `FAIL`, a checker's, C compiler's, linker's
or git's error, an uncovered C function, a timeout) become `::error::`
annotations and a block of the job's summary page, and are kept in
`$RUNNER_TEMP/cosmic-ci/failures.txt`. A failed leg's step "say again what
failed" (`cosmic-ci failures`) prints them just before the tree is moved
back, so the log ends near the failure. The phases' build and check
commands, as a suite does, keep their output in files of
`$RUNNER_TEMP/cosmic-ci/said/`, which they say whole once they end. Each
such command, and each suite and fixture, is named while it runs, in a file of `running/` beside
`said/`, so a job cancelled or timed out under it still has the step
print the end of what that command said.

Each suite a platform phase runs -- the native (`local`) suite, the
checked and portable suites, and each fixture's `cosmic test` -- puts the
tests it skipped, by reason, on the job's summary page
([`internal/ci/suite_output.tl`] reads them from the suite's stdout). Every suite of the
tree is run with `--census`, so its log says its key parts and what the verdict
cache it restored held: each set of key parts the cache's rows were kept under,
and how many rows. A
fixture that builds a checkout does not share its verdicts. Product,
runtime, launcher and identity fixtures declare the artifacts they read;
their keys follow those contents. The noexec fixture does too on Linux;
its unsupported operation is omitted on macOS, where ordinary launcher
coverage remains.

A fixture can leave figures with [`Fixture.figure`]. The job log shows them,
each prefixed with the fixture's name, after the fixture runs. They appear
only when the fixture actually runs, not when its verdict stands.

## the commands

`cosmic-ci --help` says what each command does and takes. The header of its
module says how it works, what it reads from its environment and what it holds
itself to.

ci.yml, with its leg actions, runs:

- `platform`, `provenance`: [`internal/ci/orchestration.tl`]
- `failures`: [`internal/ci/failures.tl`]
- `compiles-trim`, `verdicts-trim`: [`internal/ci/compiles.tl`] and [`internal/ci/verdicts.tl`],
  over [`internal/ci/cache_trim.tl`]
- `checks-seal`: [`internal/ci/checks_seal.tl`]
- `carry-find`, `carry-join`: [`internal/ci/carry.tl`]
- `ref-caches`: [`internal/ci/ref_caches.tl`]
- `github-reach`: [`internal/ci/github_reach.tl`]
- `zig-restat` (fuzz.yml and tailnet-interop.yml run it too): [`internal/ci/zig_restat.tl`]
- `merge-base`: [`internal/ci/merge_base.tl`]
- `leg-host-id`: [`internal/ci/host_id.tl`]
- `changed-paths`: [`internal/ci/changed_paths.tl`]
- `jobs`: [`internal/ci/jobs.tl`], over [`internal/ci/train_suites.tl`]
- `unentered-join`: [`internal/ci/unentered.tl`]

The other workflows, by job, run:

- prerelease.yml `next`: `prerelease-next`, [`internal/ci/prerelease_next.tl`]
- prerelease.yml `publish`: `prerelease-stage` and `prerelease-publish`,
  [`internal/ci/prerelease.tl`]
- promote.yml `promote`: `release-promote`, [`internal/ci/release_promote.tl`]
- train.yml `train`: `train`, [`internal/ci/train.tl`]
- find.yml `choose` and `at`: `find-jobs`, [`internal/ci/find.tl`], and `platform`
- tests.yml `tests`: `platform`
- macos.yml `macos`: `platform`
- fuzz.yml `fuzz`: `fuzz`, [`internal/ci/fuzz.tl`]
- ci-images.yml: `image-build` and `image-publish`, [`internal/ci/images.tl`]
- zig-copy.yml `copy`: `zig-copy`, [`internal/ci/zig_copy.tl`]
- probe-branches.yml `sweep`: `probe-branches`, [`internal/ci/probe_branches.tl`]
- desktop.yml `desktop` and `site`: `platform`
- js.yml `js`: `platform`
- bench.yml `bench`: `merge-base`, `bench-old` ([`internal/ci/bench_old.tl`]) and `zig-restat`
- agent-eval.yml `eval`: `identity-run`, [`internal/ci/identity.tl`]

A person runs `failed` ([`internal/ci/failed.tl`]: what
the jobs of a red run said failed, and which tests main's newest full run
failed too), `hand-over` ([`internal/ci/hand_over.tl`]: check a branch, push it and open
its pull request) and `train-by-hand` ([`internal/ci/train.tl`]); `bin/cosmic check .` runs
`check-islands` ([`internal/ci/islands.tl`]).

## the workflow

`.github/workflows/ci.yml` says what each step does; this is why.

Its two leg jobs (`platform`, and `checked` with its two phases,
`checked` and `narrowing`) share their
first and last steps through three composite actions:
`.github/actions/leg-setup` (the container, the pinned zig, the zig
build outputs and the driver), `.github/actions/leg-verdicts` (the
host's name and main's verdicts) and
`.github/actions/leg-teardown` (a failed run's diagnostics, the container's
removal and the tree's move back). A composite action's status
functions see only its own steps, so leg-teardown reads the job's
status from an input (`job.status`).

### what runs where

A train gates what lands. main's push fills the caches the next runs
restore. The daily run and a manual run of main test all four legs whole,
macOS among them, for the prerelease. Any other branch's push runs nothing.

- **a push to a branch** that is no train runs no CI. A train tests every change
  before it lands, and the author's local checks (`bin/cosmic fix`,
  `bin/cosmic test`, [`internal/ci/run-local`]) are the branch's (the tree's
  `doc/contributing.md`). A **manual run** (`workflow_dispatch`) of a
  branch runs what main's daily run does but macOS, unless it asks for
  it (`-f macos=true`), and runs the checked and narrowing suites whole, in
  six and four shares. Its gate is named `gate`, not `ci`: nothing checks the
  caches its ref holds, so it lets no commit onto main.
- **a pull request** runs four jobs at once, and a gate named `gate`. `linux-x86_64-1of2` and
  `linux-x86_64-2of2` each boot the tree and run half of its native suite (`cosmic test --shard`), internal/ci/'s tests among
  it: whole, it was the last job to end in 39 of 41 runs. Neither half stops the other, so each shows all that failed
  in it. The gate fails for a C function neither half entered, as a whole run does, a red half or not
  (`unentered-join`, below); where a half ended before it could write its list, the gate cannot tell. `check`
  boots the tree too, checks the tree's
  format over the paths the pull request changed since its merge base with
  main (cosmic-ci changed-paths, `cosmic check --changed`, which lays out
  only those and makes every check spanning files, the markers held to
  that base among them, over the whole tree), and holds the core's Wuffs parsers
  to their compiler where one changed (`bin/wuffs-parsers --check`). It then
  runs what else a train or macOS alone would fail of the
  change's tests ([`internal/ci/changed_tests.tl`]): the test modules it changed,
  with `--check-types` (`changed-types`) and unsandboxed
  (`changed-unsandboxed`), at most 30 of them, and none where the paths
  changed are not known. `product` runs linux-x86_64's assemble and
  regressions, where a break in a train would stop every change in it, asks
  GitHub's API for an answer through the driver where the driver's pin moves
  (`cosmic-ci github-reach`), and runs the test modules that require the
  checked core and load a module the pull request changed, on the core that
  its boot built (`changed-core`): all of them where it changed what the core
  is built from, or the paths changed are not known. A draft runs the same check, and marking it ready runs
  nothing. The native
  suite stands on main's verdicts ([`internal/ci/orchestration.tl`]'s
  `standing_events`), so it runs only the tests the change reaches. It
  saves nothing. One that changes a path macos.yml lists runs the native suite of
  `macos-aarch64` too, in a run of its own (`macos`), which a train waits for.
  So does one that changes a path desktop.yml lists, for the browser tests of
  the desktop (`desktop`), or one that js.yml lists, for the check of the
  JavaScript modules (`js`) and of a page in Safari (`safari`).
- **a train** (a push to `train/**`) is a branch on main that holds several
  reviewed changes, one merge commit each. Main's ruleset takes only a commit
  whose `ci` check passed, and only a push's gate has that name. Once a
  train's passes, main moves to that very commit. It runs a pull request's `linux-x86_64-1of2`, `linux-x86_64-2of2` and `check`; the
  native suites of `linux-aarch64` and, in halves too (whole, one of the two ended last in 11 of 15 trains), `alpine-x86_64`; `product`
  (linux-x86_64's assemble and regressions, the self-rebuild one among
  them, and the fixed-point one, which a pull request leaves out); and both phases of the checked job.
  What only a whole leg runs is met after a change lands, on the daily run
  or a manual run, and holds up the prerelease: the portable suite, the comparison of the
  products, and the regressions on linux-aarch64 and alpine-x86_64. Their
  assemble runs first on main's push. linux-aarch64's assemble runs the modules of
  [`internal/ci/aarch64-linux-tests.txt`] on the checked core; a train runs them in
  that leg's native suite, on the release core.
  The gate fails for a C function neither half of a native suite entered, as on
  a pull request, but only once every other job passed.
  No train runs macOS: five macOS runners serve every run, and nothing would
  land while jobs waited for one. A failure only macOS shows is met by main's
  next full run, and holds up the prerelease too. A green push to main starts
  one where none started in six hours (`prerelease-next`), beside the
  daily one.
  Of the checked suite and the checked narrowing suite, which repeat the
  native suite's tests on slower builds, a train runs one share of four each
  (`linux-x86_64-checked-2of4`, `linux-x86_64-checked-narrowing-2of4`;
  `cosmic test --shard`). Its commits name the share
  (`Checked-share: 2/4`), the one after the share main's newest names, so any four trains
  that land one after another run every test, and a break lands at worst three
  trains before one shows it (`train` then tests main alone). Smaller trains
  that repeat a share add to that. Those look for a change at fault: they run the share that failed, not the next, and are
  `wide` (the whole checked suite) where what failed runs only so. The
  `jobs` job reads that line and what the train changed
  ([`internal/ci/train_suites.tl`]). A train that changes
  what the core is built from, or whose line ends in ` wide`, runs the whole checked suite, in
  six shares at once (`linux-x86_64-checked-1` to `-6`). A share
  cannot check the C functions alone: it writes the ones its tests did
  not enter (`COSMIC_TEST_UNENTERED`), and where a run holds every share the
  gate fails for one no share entered ([`internal/ci/unentered.tl`], `unentered-join`),
  as the daily run, which runs the suite whole, does. So a function whose last
  test another train removes is met by the daily run, or by the next train that
  changes the core. The native suite does not
  stand in for it: the checked core has some 170 functions that the
  release build inlines or leaves out. A train whose commits name no share
  runs both suites whole, in six and four shares, as a branch's manual run does. A train takes as long as its longest job. Main moves
  only to a train's commit, so its check of what changed holds main's whole
  tree. A test that fails stops no other (no `--bail`): the changes of a
  train are several, and one run of a suite names each to leave out.
  But where the compiler refuses a file of the tree, each job that builds ends
  at its boot, in minutes (`COSMIC_BOOT_WHOLE=1`), and the change at
  fault is looked for after that one run, as below, but each commit is only built. Any other failure has its failed
  jobs run again once, as it may be a flake. A flake seldom hits two machines,
  so where every test that failed did so in two jobs, the first failure counts.
  A train of several does not wait for its other jobs then: the next run of train.yml, which any
  run of ci that ends starts, cancels them.
  Then find.yml looks for the change at fault ([`internal/ci/find.tl`]): it runs the tests that failed, or those that two jobs failed,
  on main and on each of the train's commits, all at once, some 5 minutes. A change
  that a test fails with, and passes before, is put off, and the
  others ride the next train together. Where it names none, a first failure's
  jobs run again. Where that cancelled the first run, and the second fails other
  tests, those are looked for in the same way, once. After that the train is
  halved instead. A test that only a checked suite fails is run as that suite
  runs it.
  At most two trains go at once ([`internal/ci/train.tl`]). Where one is halved, the pull requests
  that were not on it ride one train, and a half of its own another, on top of
  that one; with no other to land, both halves go, each on main.
  Where none is halved, what became ready since the first train left, or found no room in it, goes in the second, on
  top of it, and need not wait for it to end. If the first does not land, the second is built again.
  While that is found out, a failed train that holds no suspects does not count as one of the two: the other pull requests ride
  a train of their own on main meanwhile, and it goes on where that one lands first. A second
  failed one does keep them waiting, as main may be at fault, and so does a second train, or one made by hand, that stands on the failed one while that may still pass.
- **a push to main** runs what fills the caches: a train's `check` and the native
  suites of `linux-x86_64`, `linux-aarch64` and `alpine-x86_64`, each whole. Each suite
  saves its leg's zig outputs, and its verdicts and compiles where `carry` saved
  none of the train's, and `check` the memo of the tree checks. Each suite job also assembles, so a train's `product`
  and checked jobs and the daily run find their cores built. What it runs that
  the train did not is those two legs' assemble. It publishes nothing.
- **the daily scheduled run** and **a manual run** of main (or one with
  `macos`) run all four legs whole (the native suite, the credential
  proofs, assemble, the regressions, the portable suite, the attestation and
  the product) and the `checked` job's two phases, each whole. The gate
  compares the four products (`COSMIC_CI_PRODUCTS=4`), which
  prerelease.yml publishes: a prerelease is tested on all four legs, and
  some hours behind main (`prerelease-next`). The daily run and a manual run stand on the
  verdicts main's pushes left, as a push does (`COSMIC_CI_EVENT`); a push
  keeps no row of the portable suite, so that suite runs nearly whole.
  macOS's leg and the checked suites stand on the last scheduled run's. Sunday's,
  the weekly run, stands on none, runs the fixed-point regression on every leg, and
  builds zig's caches cold. A manual run with `every_test` stands on none
  either, and one with `fixed_point` runs that regression too. macOS
  keys its verdicts by the tree's path, which is the same in each run
  ([`internal/ci/place_tree.tl`]).

Each job is a plain sequence of steps on one runner, and none waits on
another but the gate and, on main's push, the suites on `carry`. main's
caches are all that a pull request, a train or a daily run takes from another. Main's push
alone downloads another run's artifacts: main moves to the very commit a
green train tested, so its `carry` jobs join the halves of the verdicts and compiles
that train's suites uploaded (`carry-<job>`, kept a day) and save them as main's newest
caches, before main's suites start and stand on them ([`internal/ci/carry.tl`]).
A pull request made on the commit thus stands on them a minute or two after
main's run starts, not once it ends. (Main's runs go one at a time, so one may
first wait for the run before it.) Their names end in the commit, and main's
suites, which would add some 3 tests and 80 compiles, then save none of their
own. Where no train tested the commit, or `carry` fails, which fails no run,
main's suites run what does not stand, and save it. Where the train built the C
core on a vendor part main has no zig outputs of, its `product` uploads zig's
outputs too, and `carry-core` saves them under main's own hashes as `train-…`,
which pull requests and trains restore until main's linux-x86_64 suite has built and
saved its own, on nothing; main restores none of them. A pull request or a
train stands on what main's last push saved, and a
train's checked shares on what the last scheduled run saved. A row stands
only for a test whose key is the same, so a cache decides how many tests
stand, never whether one is right.

No train's run saves a cache, but a train may be pushed to again, and a
run restores its own ref's caches before main's; a cache there was saved
by code an earlier run of the ref ran, whose
archive a restore extracts over the checkout. So every job that restores
a cache waits on the `jobs` job, which restores none and fails a
train whose ref holds one (`cosmic-ci ref-caches`), and the
`ci` gate lists them again once every job has run, for a cache written
while the run ran. A cache GitHub evicted before the second listing goes
unseen.

The format check stands on the memo of the tree checks (the shared rows of
`internal/build/check_memo.tl`, in the cache directory). `cosmic-ci
checks-seal` ([`internal/ci/checks_seal.tl`]) keeps the rows the run used, in one file
with no write-ahead log, and main's push saves it
(`checks-linux-x86_64-<sha>`). The rows hold the layout of each file,
the results of the C check, the links, the markers, and the checks of the
projection.

`COSMIC_CI_SAVES` is `true` only for a push to main and the scheduled runs,
the only runs that save a cache, and only while a ruleset protects main. It
is decided in the top-level `env`. The driver does not read it (it is
`COSMIC_CI_*`, which a suite's workers are never given).

The `jobs` job chooses the jobs of a run (`cosmic-ci jobs`, [`internal/ci/jobs.tl`]):
the platform job's matrix (for a train a pull request's, `linux-aarch64`'s
suite and the halves of `alpine-x86_64`'s; for a push to main `check` and
the three Linux legs' suites, each whole; for the daily run and a manual run of main or with `macos` all four
legs whole; for another manual run every leg but macOS), the `checked` job's,
and how many products the gate compares. A pull request does not wait for
it, some 20 s: ci.yml spells its four jobs, and
internal/build/workflows_test.tl holds them to [`internal/ci/jobs.tl`]'s. Each entry
names the job (`name`), the host it is (`leg`: its caches, its verdicts,
`COSMIC_WORKER`), what of the leg it runs (`part`: `all`,
`suite`, `check` or `product`) and the share of the native suite (`shard`, `COSMIC_CI_SHARD`: `1/2`, or "" for all of it).

A newer push to a train supersedes its run, and a newer manual run a branch's, but every main run finishes and
main's pushes run
one at a time, in one concurrency group, so the caches they save land in
commit order.
macOS's rows and compiles come from the daily run alone, the only one that
runs its leg and saves. GitHub keeps one pending run per group and cancels it when a
third arrives, so a commit that lands while main is busy and another run
waits gets no run. The scheduled runs have a group of their own: pending
behind a push, the next push would cancel one. A manual run has a group per ref: it saves nothing, so in
main's group it could cancel a pending push, or be cancelled by one.
A train divides its own and main's runs by the number of changes it holds.

### the Linux legs' container

spawn's sandbox (`core/process.h`'s `Sandbox`) confines a test's child
in a new user namespace, where it mounts, unveils and goes offline. A
Linux leg's container needs these relaxations for it, and no more; a
probe, as uid 65534, of the ubuntu and alpine images on ubuntu-24.04
(x86_64) and the ubuntu image on ubuntu-24.04-arm (aarch64) found every
part (landlock, offline, unveil, unveil+offline, and a seccomp filter) held with all
of them, and each item says what failed without it:

1. The host's `kernel.apparmor_restrict_unprivileged_userns=1` (GitHub's
   hosts set it) withholds a new user namespace's capabilities from a
   process no AppArmor profile lets have them: with it on, no container
   option let any part that needs a namespace hold. [`internal/ci/leg_container.tl`]
   turns it off before the container starts.
2. Docker's default seccomp profile allows `unshare`, `mount`, `umount2`,
   `mount_setattr`, `open_tree` and `move_mount` (a root binds each path
   from a checked descriptor) only with `CAP_SYS_ADMIN`, and `pivot_root`
   to none, so a user namespace is refused with EPERM.
   [`internal/ci/leg_container.tl`] narrows `.github/seccomp/default.json` (moby's
   default at a pinned commit, checked by its sha256) to allow just
   those seven, not `seccomp=unconfined`, which drops every other rule.
   A sandbox started in a sandbox needs `chroot` too, which the default
   allows with `CAP_SYS_CHROOT`, one of Docker's own.
   The container holds no extra capability.
3. Docker's default AppArmor profile denies mount: with the narrowed
   seccomp profile alone, unveil still failed with EACCES. So
   [`internal/ci/leg_container.tl`] loads `cosmic-leg`, docker-default's rules with
   mount, umount, pivot_root and userns allowed, and starts the
   container under it; docker-default's other denials hold.
4. Docker's masked `/proc` paths keep a confined child from a procfs of
   its own, so the container starts with `systempaths=unconfined`.

The runner creates a job's `container:` before any step runs, so
neither the sysctl nor the profile could be set up for it; a step starts
the container instead, with `--init`, as the job's was (a process-group
kill leaves orphans, and the suite checks they are gone, not zombies
nobody collects). The runners are ephemeral VMs.

### the leg's host

Every declared-key verdict's key holds what of the host no file on it
tells (`COSMIC_HOST_ID`, `internal/build/declared_key.tl`'s `host_identity`): on
a Linux leg how its container is started (all of it
[`internal/ci/leg_container.tl`]'s, which is hashed) and
the engine's version; on macOS the runner's image label. What the host
has installed is named apart (`COSMIC_SYSTEM_ID`, `system_identity`),
which only the key of a module given the system's paths holds: a Linux
leg's image, the macOS runner's image version. Not ci.yml, whose every
edit would move them. The verdict cache is named by `COSMIC_HOST_ID`
(on a Linux leg, with the image), and also by the series of the
kernel's release ([`internal/ci/host_id.tl`]), as every key
holds it: `7.0` of both `7.0.0-1014-aws` and `7.0.0-1017-azure`, the
builds ubuntu-24.04 runners land on, so those runners share one cache
and their verdicts. A build or version string of one series is in
neither the name nor a key. The processor's
features are in neither the name nor a key, but for the key of a module
that declares `cpu_features` (doc/testing.md, "processor features"), so
runners of other processors restore one cache; the step logs the kernel,
the machine and the processor's model where /proc/cpuinfo names one, to show which differs. An edit to [`internal/ci/leg_container.tl`] moves every
Linux leg's `COSMIC_HOST_ID`, and so its verdicts, which an edit to
ci.yml does not.

### the caches

An entry is keyed by its content, saved by main's runs (`COSMIC_CI_SAVES`)
and restored by every run, the newest by prefix: a leg's verdicts (named
by its host, below) and its compiles and parses, each trimmed to the rows
the run used since its start and named by their digest
([`internal/ci/cache_trim.tl`]), so a run that reached only what it restored
saves nothing new; the zig build outputs, once per vendor and core part
and leg, and apart (`<vendor>part-`) where assemble failed
after the boot, so a red run still warms the next one; and the pinned zig and the driver's
bootstrap, by their pins. A restore decides only how many tests stand,
never whether a verdict or a compile is right: every row is keyed by its
own inputs.

The weekly run stands on no verdict, so a pass a flake left in main's
newest entry is checked again within a week; a run that fails a test
takes that test's row out of the entry it saves.

### artifacts

`portable-product-<job>` and
`platform-diagnostics-<job>` (named by the job, `matrix.name`, so the
jobs of one leg keep theirs apart) are kept seven days. The `ci` join reads
the products within the run, and prerelease.yml as the run completes;
a re-run of either job more than seven days later cannot download them.

For a question about many runs, `cosmic-ci runs` ([`internal/ci/runs.tl`]) prints one CSV
line for each run of the last days, which `cosmic sql` reads:

    bin/cosmic cmd/ci/main.tl runs --days 7 --event push > runs.csv
    bin/cosmic sql "SELECT conclusion, count(*), avg(seconds) FROM runs GROUP BY 1" runs.csv

A download that fails its job (the `ci` join's products and
prerelease.yml's) is tried
twice, because the artifact service fails a request now and then and a
failure fails a whole train. The first try tolerates failure. Where it
failed, a step removes the target directory and sleeps 30 seconds, and the
second try runs without that tolerance, so a failure of both fails the
job. The action retries its own requests and extractions a few seconds
apart; the pause is for an outage longer than that.

The removal matters because a pattern that matches one artifact extracts
into `path` itself, not a subdirectory, so the listing of one try can lay
out `path` differently from the other's.

A name that is absent fails the download. A pattern that matches nothing
succeeds (v8 logs "Total of 0 artifact(s)"), so there the second try
changes nothing and the consumer fails: `provenance` ("no product to compare") and `prerelease-stage` on the
products. A download that tolerates failure and has no second try is left
as it is.

`internal/build/workflows_test.tl` holds every workflow to this: a download that
fails its job is the second try of an earlier one with the same inputs,
the first tried once, with the clearing and sleeping step between them.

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
