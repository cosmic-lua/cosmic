# landing and pins

what happens to a pull request once it is open, and how the pins move.
[`doc/contributing.md`] holds what a change needs before that.

## trains

main moves only to a commit whose `ci` check passed, and only a train's
push reports one before the commit lands. a train is a branch `train/N`
on main's tip that holds several reviewed changes, one commit each. its
push runs the train's tests once for all of them ([`.github/workflows/ci.yml`]);
when they pass, main moves to that very commit, and each pull request in
it is closed. train.yml builds and lands the trains, from the pull requests
that are ready and whose checks passed ([`ci/train.tl`]). a push to any other branch runs no CI: the checks above, run
locally, are the branch's.

a pull request runs four jobs. `check` runs `cosmic check` of what it
changed, with the checks spanning files over the whole tree, the root
caller's tests, the proof of [`ci/run-local`] as root where that changed, and what of the change's tests the native suite does not say
([`ci/changed_tests.tl`]): the test modules it changed with `--check-types` and
with `COSMIC_TEST_SANDBOX=0`. `product` runs linux-x86_64's assemble and
regressions, and those tests of the checked core that load what the change changed.
`linux-x86_64-1of2` and `linux-x86_64-2of2` run a half each of the native suite, which stands on main's verdicts and
so runs only the tests the change reaches. each shows its own failures, whatever the other found. its last check is named `gate`,
not `ci`, since these jobs are not enough to move main. a train takes a pull
request that is ready once `gate` is green, so one that was reviewed before its push is
opened ready; one still to be reviewed is opened with `--draft`. the trains comment on it only
where one failed or could not take it, or main was merged into it, and the
comment says why. where it puts the head off, push a fix, and it boards
again. joining a train and landing leave no comment: the train's commit names the
pull request, and the action closes it once main holds it. make it a draft again to keep a change from landing: the next step of the train action then drops its train, unless it holds suspects, the change at fault in it is looked for or it stands on another train that still runs, and the others board the next. do not merge it by the button, and do not turn auto-merge
on. start a next PR that depends on this one only once it has landed.

a change under .github/workflows/ is put off with a comment, since the App that
pushes a train may not push one. land it by hand, from a clone, as someone who may
push to main; `GH_TOKEN` holds a token (`export GH_TOKEN=$(gh auth token)`):

    bin/cosmic ci/driver.tl train-by-hand 123 124
    bin/cosmic ci/driver.tl train-by-hand train/hand-123-124-1797912345

the first builds a train of the ready, green pull requests it names, on the
running train if no test of it has failed and it holds no suspects of a failed one, pushes it, which starts its tests, and prints
its name. the second, once they passed, moves main to it: only where `ci`
passed on that very commit, main did not move to anything else, and each pull request in it
is open, no draft and still holds the commit that was tested, and never by force. where it refuses, it says why; build the train
again. never push to main in any other way: GitHub does not stop an
admin's push of an untested commit. land it as soon as it passed and the train it
stands on, if any, landed: the others wait for it some five minutes more, and one that
lands first means that yours is to be built again. while its tests run no new train
starts, but one that already runs beside it lands if it passes. where it fails, the train action runs its failed jobs
again once, as soon as the train it stands on, if any, landed, unless one test failed in two jobs, the tree does not build or a pull request in it was pushed to since;
cancel that run to let others go before it ends. the next train
closes its pull requests.

on a failure, find the cause, fix it in the worktree, re-run the checks
and push. never skip or disable a test to get green.

a push to a pull request does not stop the train it is on: the tested commit
lands, and the pull request stays open for the rest. the action merges
main into its branch then, and says so in a comment: fetch the branch before
the next push. to stop a train that would land a fault, make the
pull request a draft.

a train runs every Linux leg's native suite, linux-x86_64's
assemble and regressions, the root caller's tests, and the format check of
what its changes touched. of the checked suite and the checked narrowing run
it runs one share of four, the next train the next, and the whole checked
suite where a change reaches the core's build ([`ci/train_suites.tl`]). the
other legs' regressions and the product suite run in the daily run and before
a prerelease. a pull request that changes how a program
starts, spawns a child or is sandboxed (the paths
[`.github/workflows/macos.yml`] lists) also runs the native suite on macOS,
about 25 minutes, and no train takes it until that passed. where main itself
fails there, wait for its fix, merge main and push. no train runs
macOS, so another failure only macOS shows turns main's next prerelease red
after the change lands; fix it, or revert the change, at once. what else
macOS may handle otherwise (what the core is built from, vendored code and
the zig pin among it, code that names macOS, the launcher, the product or its
fixtures) runs CI on its branch first, with macOS: a manual run
(`workflow_dispatch` on the branch, from the Actions tab or
`gh workflow run ci.yml --ref <branch> -f macos=true`) runs what main's
daily run does. without `macos` a branch's manual run runs no macOS.
while you work on it, run only the tests you need there:
`gh workflow run tests.yml --ref <branch> -f platform=macos-aarch64 -f tests="cosmic/net_test.tl"`.
it takes some 5 minutes, and at most 30 of tests. `linux-aarch64`, `alpine-x86_64` and `linux-x86_64` are the
other platforms, for a test that fails on one of them alone. read
in its log how many tests ran (`tests passed in`): one that needs what the platform lacks does
not run, and the run is green.

To read whole public test sets of XML, tar and zip with cosmic and with
Python, and compare the two, start `format-sets.yml` by hand:
`gh workflow run format-sets.yml --ref <branch>`. `bin/cosmic test/format_sets/run.tl`
does the same on your machine, and needs python3 and the network.

to time a change on Linux or macOS runners, start `bench.yml` by hand: see
[Performance](performance.md).

a train tests each change with the others in it, so it can fail where each
change passed alone. every job runs, unless two failed the same test, and a suite runs every
test, so one run names most failures. but where the compiler refuses a
file of the tree, each job ends at its boot, in minutes, and names the file: each change of
the train is then built alone on the ones before it, and the first one that does not build is put off. where tests failed,
they alone run again on each change of the train, in some 5 minutes, and the first one they
fail with is put off, with a comment; the others ride the next train. where that names none and the train fails again, it is halved until the change that
fails is alone; where one of them was pushed to since, the rest first ride together once. the other pull requests land meanwhile, on a train of their own. a break in a share of the checked suites may land with a train that ran
another share, and fail a later one: main is then tested alone, and where it
fails too, nobody's change is put off. the failed pull requests wait, a comment on them
says what main fails and what landed since it last passed, and the one that
repairs main boards before them. a change left out for a conflict, or for
an error in code it did not touch, has met another change: once that one
has landed, merge `origin/main` into its branch and fix what the checks
report. a flake or a runner's loss is not this: find its cause as above.

## moving the vendored libraries' pin

a boot that builds the core with zig links the vendored libraries prebuilt by a
full run where [`bin/vendor-libs.pin`] names bundles built from the same
inputs ([`internal/build/vendor_libs.tl`]; `COSMIC_VENDOR_LIBS=0` compiles
them). each key's bundles are the release `vendor-libs-<key>`, which
the first full run of that key publishes. after a change to those
inputs lands and its full run publishes, move the pin with
`bin/cosmic --standalone internal/build/patch.tl . "$(mktemp -d)" | bin/cosmic --standalone internal/build/vendor_libs.tl pin . -`.

## moving the driver pin

[`bin/zig`], [`bin/vendor`], `ci/` and the standalone scripts run on the
release [`ci/cosmic-driver.pin`] names, not on the tree. what a change
adds reaches them only once the pin moves, and it can only move after
the change merges and a prerelease that holds it is published. main
publishes one, `<YYYYMMDD>-<commit>`, from its daily scheduled run and
from a manual run of `ci` on main, not from each merge
([`.github/workflows/prerelease.yml`], [`ci/README.md`]). a green push
starts a manual run where none started in the last six hours, so the
newest is some hours behind main, and it may name a later commit than
the merge's own.

[`bin/zig`], [`bin/vendor`] and [`bin/verify-codesign`] each run their
Teal ([`internal/build/zig.tl`], ...) through [`bin/cosmic-bootstrap`], which
fetches that release once and caches it by digest. [`bin/cosmic`] asks
[`internal/build/paths.tl`] for the build directory the same way.
`COSMIC_BOOTSTRAP=<path>` makes [`bin/cosmic-bootstrap`] use another
cosmic instead, such as the tree's own tool (by its path in the build
directory, which `bin/cosmic build` prints; [`bin/cosmic`] itself is
refused), for all of them and for CI's driver step alike.

when a change adds what a `TODO:` waiting on the pin needs, or API those
scripts would use, open a follow-up once a prerelease holds it. move
the pin to it with `cosmic release`, giving the commit main merged it as
(a later release carries it too; with no `--commit` it takes the
newest):

```text
bin/cosmic release pin --commit <commit> ci/cosmic-driver.pin
```

it writes the pin's three lines (commit, URL and SHA-256) only once the
binary it downloads has the digest the release records. then take up
every `TODO:` the release unblocks, which
`bin/cosmic todos list '"cosmic-driver.pin"'` lists. otherwise say in the PR
that the pin was left alone.

the pin is also the seed a boot compiles the tool's compiler from: a
`build.zig` step runs the release's `cosmic compile` over the
files of [`internal/build/seed.txt`] ([`internal/build/seed.tl`] and what it requires), and the
bridge ([`core/bridge.lua`]) loads the Lua it writes as the boot's first
stage. The first stage compiles the same files again from the tree (the
second stage, the tree's own generator applied to the tree's own source), and
the second stage compiles everything up to [`internal.build.boot`]. The seed's source
may use only what that release parses; a boot whose seed refuses it fails
naming the file and line, and the pin must move to a release that parses it.
the guide examples in `doc/guides/` are checked while the tool boots, with
the seed's checker, so an example cannot show a checker rule or a language
change until the pin moves to a release that has it.
a change to what the generator in [`lang/codegen.tl`] writes also differs from
the seed, which the bridge refuses unless the change adds `lang/SEED_DIFFERS`
naming, one a line, each seed source whose Lua differs ([`lang/codegen.tl`], ...):
source paths, no comments. a difference in a file not listed still fails the
boot, as does a listed file that does not differ; the pin move that takes a
release carrying the change empties the list and removes the file.
`COSMIC_BOOTSTRAP` names another cosmic for the seed too. a seed that is not
the pinned release is not held to a listed file that does not differ: the
tree's own tool as the seed compiles every file as the second stage does, so
a standing entry would always fail, and the pinned boot (unset
`COSMIC_BOOTSTRAP`, as CI boots) still refuses it, which removes the entry at
the pin move. a difference not listed fails the boot under any seed, since
the tool named can be older than the tree's generator.

[`.github/workflows/ci.yml`]: ../.github/workflows/ci.yml
[`.github/workflows/macos.yml`]: ../.github/workflows/macos.yml
[`.github/workflows/prerelease.yml`]: ../.github/workflows/prerelease.yml
[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/cosmic`]: ../bin/cosmic
[`bin/vendor-libs.pin`]: ../bin/vendor-libs.pin
[`bin/vendor`]: ../bin/vendor
[`bin/verify-codesign`]: ../bin/verify-codesign
[`bin/zig`]: ../bin/zig
[`ci/changed_tests.tl`]: ../ci/changed_tests.tl
[`ci/cosmic-driver.pin`]: ../ci/cosmic-driver.pin
[`ci/README.md`]: ../ci/README.md
[`ci/run-local`]: ../ci/run-local
[`ci/train.tl`]: ../ci/train.tl
[`ci/train_suites.tl`]: ../ci/train_suites.tl
[`core/bridge.lua`]: ../core/bridge.lua
[`doc/contributing.md`]: contributing.md
[`internal.build.boot`]: ../internal/build/boot.tl
[`internal/build/paths.tl`]: ../internal/build/paths.tl
[`internal/build/seed.tl`]: ../internal/build/seed.tl
[`internal/build/seed.txt`]: ../internal/build/seed.txt
[`internal/build/vendor_libs.tl`]: ../internal/build/vendor_libs.tl
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`lang/codegen.tl`]: ../lang/codegen.tl
