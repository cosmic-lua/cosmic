# landing and pins

This guide explains what happens to a pull request once it is open, and
how the pins move. [`doc/contributing.md`] holds what a change needs
before that.

## trains

main moves only to a commit whose `ci` check passed. Only a train push
reports `ci` before a commit lands. A train is a branch `train/N` on
main's tip that holds several reviewed changes, one merge commit each.
Pushing the train runs the train tests once for all of its changes
([`.github/workflows/ci.yml`]). When the tests pass, main moves to that
commit. GitHub then marks each pull request in the train as merged, so a
pull request that is closed did not land. train.yml builds and lands
trains from pull requests that are ready and have passing checks
([`internal/ci/train.tl`]). A push to any other branch runs no CI. The
checks run locally are the branch's checks.

A pull request runs four jobs:

- `check` runs `cosmic check` on what the pull request changed, with
  cross-file checks over the whole tree. It also runs the changed tests
  that the native suite does not cover
  ([`internal/ci/changed_tests.tl`]): the changed test modules with
  `--check-types` and with `COSMIC_TEST_SANDBOX=0`.
- `product` runs linux-x86_64's assemble and regressions, plus the
  checked-core tests that load what the pull request changed.
- `linux-x86_64-1of2` and `linux-x86_64-2of2` each run half of the
  native suite. They reuse main's verdicts and run only the tests the
  change reaches. Each job shows its own failures, regardless of what
  the other finds.

The final check on a pull request is named `gate`, not `ci`, because
these jobs are not enough to move main. A train takes a ready pull
request once `gate` passes. Open a pull request as ready if it was
reviewed before pushing; open it with `--draft` if it still needs
review.

The train workflow comments on a pull request only when a train fails or
cannot take it, and the comment explains why. If the workflow puts the
head commit off, push a fix and the pull request boards again. Joining a
train and landing leave no comment because the train's merge commit
names the pull request.

To keep a change from landing, make the pull request a draft again. The
next run of the train action drops that train unless one of these holds:

- the train holds suspects
- the action is looking for the failing change in the train
- the train stands on another train that still runs

The other pull requests then board the next train. Do not merge a pull
request with the GitHub button, and do not turn on auto-merge. You can
start a follow-up pull request from an open pull request's branch; once
the first pull request lands, the follow-up shows only its own changes.

main's history follows its first parents, with one merge commit per pull
request. Read it with `git log --first-parent`, and search it with
`git bisect start --first-parent`. To revert a pull request, run
`git revert -m 1` on its merge commit. Git still treats the original
commits as merged, so to land the change again, revert that revert
first.

A change under .github/workflows/ is put off with a comment because the
App that pushes trains cannot push workflow changes. Land it by hand
from a clone as someone who can push to main, with `GH_TOKEN` set
(`export GH_TOKEN=$(gh auth token)`):

    bin/cosmic cmd/ci train-by-hand 123 124
    bin/cosmic cmd/ci train-by-hand train/hand-123-124-1797912345

The first command builds a train from the ready, green pull requests you
list. If a train is already running, has no failed tests, and holds no
suspects from a failed train, the new train builds on top of it. The
command pushes the train to start its tests and prints the train name.

Once the tests pass, the second command moves main to the train commit,
never by force. It succeeds only when all of these hold:

- `ci` passed on that exact commit
- main has not moved to another commit
- each pull request in the train is open, is not a draft, and still
  holds the tested commit

If the command refuses, it says why; build the train again. Never push
to main in any other way, because GitHub does not stop an admin from
pushing an untested commit.

Land the train as soon as its tests pass and any train it stands on has
landed. Other trains wait about five minutes for it; if another train
lands first, you must build yours again. While your train's tests run,
no new train starts, but a train already running beside it still lands
if it passes.

If your train fails, the train action runs its failed jobs again once,
as soon as any train it stands on has landed. It skips the rerun if any
of these hold:

- one test failed in two jobs
- the tree does not build
- a pull request in the train received a new push since

Cancel that rerun to let other trains go before it ends.

On a failure, find the cause, fix it in your worktree, re-run the
checks, and push. Never skip or disable a test to get green.

Pushing to a pull request does not stop the train it is on. The tested
commit lands, and the pull request stays open for the remaining commits.
To stop a train that would land a fault, make the pull request a draft.

A train runs every Linux leg's native suite, linux-x86_64's assemble and
regressions, and the format check on touched files. For the checked
suite and the checked narrowing run, each train runs one quarter and the
next train runs the next quarter. If a change reaches the core's build,
the train runs the whole checked suite
([`internal/ci/train_suites.tl`]). The other legs' regressions and the
product suite (on Linux) run in the daily run and before a prerelease.

A pull request that changes how a program starts, spawns a child, or is
sandboxed, or a fuzz test with rules for macOS (the paths
[`.github/workflows/macos.yml`] lists), also runs
most of the native suite on macOS. That run takes up to 25 minutes, and no train
takes the pull request until it passes. If main itself fails on macOS,
wait for a fix, merge main, and push. Because no train runs macOS, any
other macOS-only failure turns main's next prerelease red after landing;
fix it or revert the change at once.

If a change touches other areas that macOS may handle differently, run
CI with macOS on your branch first. These areas include what the core is
built from (such as vendored code and the zig pin), code that names
macOS, the launcher, the product, and its fixtures. Start a manual run
from the Actions tab (`workflow_dispatch`) or with
`gh workflow run ci.yml --ref <branch> -f macos=true`. That runs what
main's daily run does. Without `macos`, a manual run on a branch skips
macOS.

While you work on a fix, run only the tests you need on a platform:
`gh workflow run tests.yml --ref <branch> -f platform=macos-aarch64 -f tests="cosmic/net_test.tl"`.
This takes about 5 minutes, with at most 30 minutes of tests. The other
platforms are `linux-aarch64`, `alpine-x86_64`, and `linux-x86_64`, for
a test that fails on one platform alone. Check the log to see how many
tests ran (`tests passed in`): a test that needs what the platform lacks
does not run, and the run still passes.

To read whole public test sets of XML, tar and zip with cosmic and with
Python, and compare the two, start `format-sets.yml` by hand:
`gh workflow run format-sets.yml --ref <branch>`.
`bin/cosmic test/format_sets/run.tl` does the same on your machine and
needs python3 and the network.

To time a change on Linux or macOS runners, start `bench.yml` by hand.
See [Performance](performance.md).

A train tests each change with the others in it, so a train can fail
even when each change passed alone. Every job runs unless two jobs fail
the same test, and each suite runs every test, so one run identifies
most failures.

How the train action isolates a failure depends on what broke:

- **Compile failure**: If the compiler refuses a file of the tree, each
  job ends at boot in minutes and names the file. The action builds each
  change in the train alone on top of the preceding changes and puts off
  the first one that does not build.
- **Test failure**: If tests fail, those tests alone run again on each
  change in the train (about 5 minutes). The first change that fails is
  put off with a comment, and the others ride the next train.
- **Unidentified failure**: If neither step names a culprit and the
  train fails again, the action halves the train until the failing
  change is alone. If one of the pull requests received a new push
  since, the rest first ride together once. Meanwhile, other pull
  requests land on a train of their own.

A breakage in one quarter of the checked suites can land with a train
that ran another quarter and fail a later train. When that happens, the
action tests main alone. If main also fails, nobody's change is put off.
The failed pull requests wait, a comment on them lists what main fails
and what landed since it last passed, and the pull request that repairs
main boards before them.

A change left out for a conflict, or for an error in code it did not
touch, collided with another change. Once that other change lands, merge
`origin/main` into the branch of the change that was left out, and fix
what the checks report. A flake or
a runner's loss is different: find its cause as described above.

## moving the driver pin

[`bin/zig`], [`bin/vendor`], `internal/ci/` and the standalone scripts
run on the release [`internal/ci/cosmic-driver.pin`] names, not on the
tree. A change reaches them only when the pin moves. The pin can move
only after the change merges and a prerelease carrying it is published.
main publishes a prerelease, `<YYYYMMDD>-<commit>`, from its daily
scheduled run and from a manual run of `ci` on main, not on each merge
([`.github/workflows/prerelease.yml`], [`internal/ci/README.md`]). A
green push starts a manual run if none started in the last two hours.
Because of that, the newest prerelease can be some hours behind main and
may name a later commit than the merge's own.

[`bin/zig`], [`bin/vendor`] and [`bin/verify-codesign`] each run their
Teal ([`internal/build/zig.tl`], ...) through [`bin/cosmic-bootstrap`].
[`bin/cosmic-bootstrap`] fetches the pinned release once and caches it
by digest. [`bin/cosmic`] asks [`internal/build/paths.tl`] for the build
directory the same way. Setting `COSMIC_BOOTSTRAP=<path>` makes
[`bin/cosmic-bootstrap`] use another cosmic instead for all of those
scripts and for CI's driver step. You can point it to the tree's own
tool in the build directory, whose path `bin/cosmic build` prints.
[`bin/cosmic`] itself is refused.

If a change adds what a `TODO:` waiting on the pin needs, or adds an API
those scripts use, open a follow-up once a prerelease holds it. Move the
pin to that prerelease with `cosmic release`, passing the commit main
merged the change as. A later release carries it too, and omitting
`--commit` picks the newest release:

```text
bin/cosmic release pin --commit <commit> internal/ci/cosmic-driver.pin
```

It writes the pin's three lines (commit, URL and SHA-256) only after the
downloaded binary matches the digest the release records. Then address
every `TODO:` that the release unblocks.
`bin/cosmic todos list '"cosmic-driver.pin"'` lists them. Otherwise, say
in the PR that the pin was left alone.

The pin is also the seed that a boot compiles the tool's compiler from.
A `build.zig` step runs the release's `cosmic compile` over the files in
[`internal/build/seed.txt`] ([`internal/build/seed.tl`] and what it
requires). The bridge ([`core/bridge.lua`]) loads the resulting Lua as
the boot's first stage. The first stage compiles the same files again
from the tree to form the second stage, applying the tree's own
generator to the tree's own source. The second stage compiles everything
up to [`internal.build.boot`].

The seed's source may use only what the pinned release parses. If the
seed refuses it, the boot fails with the file and line, and the pin must
move to a release that parses it. The guide examples in `doc/guides/`
are checked during boot with the seed's checker. An example cannot show
a checker rule or a language change until the pin moves to a release
that has it.

A change to what the generator in [`lang/codegen.tl`] writes also makes
the output differ from the seed. The bridge refuses that difference
unless the change adds `lang/SEED_DIFFERS` listing each seed source
whose Lua differs ([`lang/codegen.tl`], ...), one source path per line,
with no comments. A difference in an unlisted file still fails the boot,
and so does a listed file that does not differ. The pin move to a
release carrying the change empties the list and removes the file.

`COSMIC_BOOTSTRAP` sets the cosmic binary for the seed too. A seed other
than the pinned release is not held to listed files that do not differ.
Using the tree's own tool as the seed compiles every file the same way
as the second stage, so a standing entry would always fail. The pinned
boot (with `COSMIC_BOOTSTRAP` unset, as CI runs) still refuses an
unchanged listed file, which ensures the entry is removed at the pin
move. An unlisted difference fails the boot under any seed, because the
named tool can be older than the tree's generator.

[`.github/workflows/ci.yml`]: ../.github/workflows/ci.yml
[`.github/workflows/macos.yml`]: ../.github/workflows/macos.yml
[`.github/workflows/prerelease.yml`]: ../.github/workflows/prerelease.yml
[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/cosmic`]: ../bin/cosmic
[`bin/vendor`]: ../bin/vendor
[`bin/verify-codesign`]: ../bin/verify-codesign
[`bin/zig`]: ../bin/zig
[`core/bridge.lua`]: ../core/bridge.lua
[`doc/contributing.md`]: contributing.md
[`internal.build.boot`]: ../internal/build/boot.tl
[`internal/build/paths.tl`]: ../internal/build/paths.tl
[`internal/build/seed.tl`]: ../internal/build/seed.tl
[`internal/build/seed.txt`]: ../internal/build/seed.txt
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`internal/ci/changed_tests.tl`]: ../internal/ci/changed_tests.tl
[`internal/ci/cosmic-driver.pin`]: ../internal/ci/cosmic-driver.pin
[`internal/ci/README.md`]: ../internal/ci/README.md
[`internal/ci/train.tl`]: ../internal/ci/train.tl
[`internal/ci/train_suites.tl`]: ../internal/ci/train_suites.tl
[`lang/codegen.tl`]: ../lang/codegen.tl
