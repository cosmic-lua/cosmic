# contributing

how a change gets from an idea to main. [`AGENTS.md`] holds the build
and test loop; this doc holds the pull request around it.

## split the work

each PR stands alone and passes CI. changes that would conflict go in
one PR, or in PRs landed one after another, each started from main once
the one before has merged.

do not stack branches. each change lands as one squashed commit, so a
stacked child carries its parent's own commits, which duplicate or
conflict with the parent's squash.

## start a branch

1. look for the API first. `bin/cosmic docs <words>` searches every doc
   comment and example by what it does (`cosmic docs find program path`
   prints [`Proc.find`]). open PRs may carry it too.
2. cut one branch per PR, named for the change, fresh from
   `origin/main`. never reuse a branch whose PR has merged or closed, even one a
   session was started on or told to push to.
3. give it a worktree of its own:

   ```text
   git fetch origin
   git worktree add -b <branch> ../wt-<name> origin/main
   ```

   work from that worktree's root by absolute path, and keep `<branch>`
   the PR's branch name so `git push -u origin <branch>` pushes this
   worktree's commits.
4. `bin/zig build boot` there: the host's core, taken from a release
   where the tree's C is the pinned release's
   ([`internal/build/seeded_boot.tl`]; `COSMIC_BOOT_SEED=0` builds the core, and
   `pin` asks the network nothing), and the tree, which is all the loop below runs. Copying an existing cosmic
   executable is not a substitute. That tool carries the host's core
   alone; `cosmic build` of a portable program (`--host` needs none) runs
   `bin/zig build boot -Dboot-cores=all` itself, once, and goes on (with
   `COSMIC_AUTO_BOOT=0`, as CI sets, it refuses and names the boot), and
   the tests that need every core are reported skipped with `all_cores`. zig's caches and the Teal compile cache
   (`COSMIC_BUILD_CACHE` names another file, `0` none) are shared by
   every checkout, so a fresh worktree compiles little. A boot that
   builds the core with zig links the vendored libraries prebuilt by a
   full run where [`bin/vendor-libs.pin`] names bundles built from the same
   inputs ([`internal/build/vendor_libs.tl`]; `COSMIC_VENDOR_LIBS=0` compiles
   them). Each key's bundles are the release `vendor-libs-<key>`, which
   the first full run of that key publishes. After a change to those
   inputs lands and its full run publishes, move the pin with
   `bin/cosmic --standalone internal/build/patch.tl . "$(mktemp -d)" | bin/cosmic --standalone internal/build/vendor_libs.tl pin . -`. only
   the tree's own tool rebuilds or boots: another cosmic (a release) run
   in a stale tree refuses and exits 3. a tool built from another path
   (a worktree's copied build directory, a moved checkout) refuses the
   checkout: run `bin/zig build boot` there.

   on Linux the build runs the host's shipped core and the checked core,
   both built for the host's target, so the box's CPU needs what that
   target needs: x86-64-v3 on x86_64, Armv8.2-A with dot-product and
   half-precision floats on aarch64. [`doc/design.md`] ("targets") lists
   the features and the processors.

## check before pushing

- the change has a test that fails without it ([`doc/testing.md`]).
- `bin/cosmic fix <changed-paths>`, then `bin/cosmic test` on the tests of
  what changed, then the full suite, `timeout 2700 bin/cosmic test`
  ([`doc/testing.md`] says how long it takes).
- `bin/cosmic check .` when the change touches what the whole-tree
  checks read, or a stdlib API that `ci/` or a file of
  [`ci/bootstrap-files.txt`] uses: it also checks `ci/` on the pinned
  release, from a staged copy ([`internal/build/fix/pinned_ci.tl`]). in a
  fresh checkout it takes 1 to 2 minutes: a file, and the code that checks
  it, that are as they were at the merge base with `origin/main` are taken
  to have passed in CI, so its Teal layout and its C analysis are not run
  again ([`internal/build/landed.tl`]). where the checking code, the
  compiler or what the core declares changed, it is 3 to 11 minutes (`timeout 2400`). with `COSMIC_CORE_SALT=bytes` it takes
  no verdict from main, as in CI. what a check found of a file
  is kept by the file's content, and the checkouts whose `cosmic fix`
  is the same bytecode on a core of the same declarations (on CI, the same core) share it
  ([`internal/build/check_memo.tl`]). it says which of its checks it is on.
- a change under `.github/`: `bin/cosmic test internal/build/workflows_test.tl internal/build/workflow_expressions_test.tl`.
- a change to the artifact format, the launcher or `cosmic build`:
  `bin/zig build boot -Dboot-cores=all` first, so that the tool carries
  every core and the tests that need one (`all_cores`) run rather than
  skip, which a host-only tool reports.
- a change to C, `ci/`, the launcher, startup, the artifact format or a
  fixture: [`ci/run-local`] (`ci/run-local fixtures` to re-run edited
  fixtures), and for C the checklist in [`doc/c.md`]. a change to `ci/`
  also needs `bin/cosmic check .` at the root, which checks `ci/`
  with this tool and with the pinned release. its `fixtures/*_test.tl`
  run only under the CI driver. run as root, [`ci/run-local`] runs the driver as an
  unprivileged user (`COSMIC_CI_LOCAL_USER`), as CI's runners are. the
  launcher fixture's core is a stand-in that checks nothing: a case about
  the real core belongs in `runtime_test.tl`.
- a change to a harness module needs nothing recorded: every key holds
  the harness's code. see "changing the harness" in [`doc/testing.md`]
  for the `epoch` bump a change outside its code may need.
- a change to how the running tool rebuilds itself (`internal/build/reboot`,
  `internal/build/identity`, the seed, the startup handshake): `ci/run-local boot
  self-rebuild`. It boots a candidate and runs CI's self-rebuild fixtures
  on it, as only the full run-local does otherwise; about 2 minutes after the
  boot ([`ci/README.md`]).
- a scripted edit (`sed`, a string replace) says nothing where its text is
  not found, and `cosmic fix` may have laid that text out anew since you
  read it. make the script fail unless it replaced as many places as you
  expect, and read `git diff` before you commit.
- a documentation-only edit needs no test run, but still
  `bin/cosmic fix` on the doc. comments follow [`doc/writing.md`].

## markers only fall

the checker still finds things in the tree that a rewrite has not
removed yet. each is held where it occurs, by a marker: a trailing
comment on the line the finding is reported at, naming the stage and the
codes, as in `local x = t[k] -- checked: map_field`. the stages are
`scoped`, `declared`, `checked` and `untyped` (`-- untyped: call`, a call
the checker gave no function); a line may hold several, in the one
comment (`-- declared: float_key -- checked: map_field, nil_not_allowed`),
and `code*2` holds two findings of a code on a line. a line that ends
inside a long string cannot take a comment, so its marker is a comment
of its own on the line above, which begins `-- checked:` and holds the
line below it. [`internal/build/markers.tl`] has the rules.

- a finding with no marker for its code on its line is refused by the
  compile of the module (by the tree check in a `.d.tl` and under
  `testdata/`, which nothing compiles): fix the code. a marker is
  never the fix, and none is ever added.
- a new rule of the checker that finds existing code lands with that code
  fixed. a marker written by hand for it (`-- <stage>: <code>`) is
  refused against the merge base, which held none of its code, and no
  file of counts exists to take a row.
- a marker whose finding is gone is stale. `bin/cosmic fix` removes
  it from the files it is given, and `cosmic check` names it. run `fix .`
  after a change that removes findings elsewhere and commit what it wrote.
- the markers only fall. the tree check `ceilings`
  ([`internal/build/ceilings_base.tl`]) counts each file's markers of each code and
  refuses a file that holds more than it did at the merge base with
  main, so a marker cannot be added, and one that is written over a
  line that moved is not new. it reads the base with git alone (`git
  grep` and `git cat-file`), with no run of the checker. CI runs it in
  a pull request and a train, against the merge base with
  main, where it fails when no base
  can be found (the step that finds it says why: run the job again), and
  `bin/cosmic check .` runs it locally against `git merge-base HEAD
  origin/main`, saying so when there is no `origin/main` (`git fetch
  origin main`) or no git checkout. a file renamed with markers loses
  them: the key is the path.
- code that moves keeps its markers, since they are on its lines. a
  change that moves a finding to another line moves its marker, and a
  marker left behind is stale where the finding is no longer.

a code none of whose findings remain is closed by that alone: no list
names it. a marker for a code no file held a marker of at the merge base
is refused by the ratchet, which says the rule has no exceptions and to
fix the code, so taking a code's last marker closes it, and a new rule of
the checker starts closed.

The examples a reader copies (`*_example.tl`) hold their findings by
markers too: a marker is part of the text `cosmic docs` shows, and
`cosmic check .` refuses a finding with none and a marker whose
finding is gone. A code block of a guide holds none, since a reader copies
the block: a finding there is fixed, and so is one in a file under
`ci/testdata`.

## teal layout

`bin/cosmic fix <paths>` lays out every Teal file it is given
([`internal.build.fix.format`]), and `cosmic check` fails on a file that is not
laid out or that the formatter refuses (a syntax error, a layout that
is not the same file, or one that is not a fixed point). run `fix` on
the files you changed and commit what it wrote. the rules, which the
formatter holds and a reviewer need not:

- spacing follows the syntax. one space around binary operators and
  after a comma, none before; `:` has none before and one after. unary
  operators hug their operand, except `not`. calls and indexes close up.
  tables are `{ a = 1, 2 }`, empty `{}`. an attribute follows its name:
  `local x <const>`. strings, numbers and types keep their bytes.
- indentation is 2 columns per block. `end`, `else`, `elseif` and
  `until` line up with their opener.
- a continuation line indents from the innermost open bracket: 2 more
  than the line that opened it, 4 in an `if` or loop header or a
  function signature. a closing bracket that starts a line sits level
  with the line that opened it. outside brackets a statement continues
  2 in.
- one statement per line. a block stays on one line only if each body
  holds at most one statement, that statement is not a block, an `if`
  has at most two branches, and the whole ends by column 100. otherwise
  it opens fully. a `for` loop always opens, except in code written as
  it stands (an `if` expression, a declaration on one line): its body
  begins its own line. a marker comment (`-- checked: code`) stays on
  the line it was on, so when a block opens, put the marker on the line
  of its finding. the formatter adds no other break and removes none;
  it does not wrap a long line.
- a line that starts with a binary operator moves the operator to the
  end of the line before.
- a table has a trailing comma if and only if it closes on its own line.
- blank lines collapse to one. there is no trailing whitespace, and the
  file ends with exactly one newline.
- a comment on a line of code is one space after it. a comment on its
  own line takes the indent of the code after it, or keeps its column
  shifted with its statement.

## review

a second person or agent reviews the diff before it merges: a fresh
reader with the worktree path and `git diff origin/main...HEAD`, asked
to break the change. they look for a case it gets wrong, a test that
would pass without the fix, a rule of [`AGENTS.md`] broken, a gap with
no `TODO:`, and a comment that is wrong. every claim is checked against
the code, not the diff's story. each finding is marked BLOCKING or nit,
with a file and line.

fix every BLOCKING finding and each nit that is cheap and plainly
right. say in the PR description why any are left. re-run the checks, and
review again after a large fix.

## TODOs

the policy is in [`doc/writing.md`]
([todo comments](writing.md#todo-comments)): leave each TODO the moment it
is due. when the work is done, list every `TODO:` it added, with
`file:line` and what it waits on, in the summary and the PR description.
take the list from this, from the worktree root, and do not write "none"
from memory:

```text
bin/cosmic todos list $(git diff --name-only --diff-filter=d origin/main...HEAD)
```

the change's own TODOs are those with no commit yet or with a commit
listed by `git log origin/main..HEAD`. the ones it resolved are the
removed lines in `git diff origin/main...HEAD | grep '^-.*TODO:'`.

## open the PR

- if main has moved, `git fetch origin` and `git merge origin/main`,
  re-run the checks and the TODO listing, and review again if the
  merge conflicted. CI on a
  branch cut from an old main can fail on what main has since fixed.
- once its review is done and its findings are fixed,
  `bin/cosmic ci/driver.tl hand-over --title "area: summary" --body FILE`
  ([`ci/hand_over.tl`]) merges main, checks the tree, runs the changed tests with
  `--check-types` and the whole suite, pushes the branch and opens the PR, ready for
  a train; with `--draft` too, a draft. where a check fails it says which lines failed and pushes nothing.
  without options it only checks: run that before the review, and a test whose inputs did not change
  since is not run again. to open a PR it needs `GH_TOKEN`.
- title it `area: summary`.
- the description says what changed and why, how it was verified, what
  review found and what was done about it, and lists each TODO added
  (`file:line`, what it waits on) and each resolved, or "none".

## merge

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
a prerelease. no train runs macOS, so a failure only macOS shows
turns main's next prerelease red after the change lands; fix it, or revert the
change, at once. a change macOS may handle otherwise (what the core is
built from, vendored code and the zig pin among it, code that names macOS,
the sandbox, the launcher, the product or its fixtures) runs CI on its branch
first, with macOS: a manual run
(`workflow_dispatch` on the branch, from the Actions tab or
`gh workflow run ci.yml --ref <branch> -f macos=true`) runs what main's
daily run does. without `macos` a branch's manual run runs no macOS.
while you work on it, run only the tests you need there:
`gh workflow run tests.yml --ref <branch> -f platform=macos-aarch64 -f tests="cosmic/net_test.tl"`.
it takes some 5 minutes, and at most 30 of tests. `linux-aarch64`, `alpine-x86_64` and `linux-x86_64` are the
other platforms, for a test that fails on one of them alone. read
in its log how many tests ran (`tests passed in`): one that needs what the platform lacks does
not run, and the run is green.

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
has landed, bring main in as "open the PR" says and fix what the checks
report. a flake or a runner's loss is not this: find its cause as above.

a change to a file under .github/workflows/ lands by hand, since the App that
pushes the trains may not change one: put it on main as one commit, push that
as `train/<words>` (never `run-` or `main-`, and never a name used before), and once
that push's `ci` passed, push the very commit to main, unforced.

once it has merged, clean up:

```text
git worktree remove <path>
git branch -D <branch>
```

a squash merge leaves the branch looking unmerged, so `-D`. delete the
worktree's build directory too ([`internal/build/paths.tl`] names it).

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
the seed, which the bridge refuses unless the change adds [`lang/SEED_DIFFERS`]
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
[`.github/workflows/prerelease.yml`]: ../.github/workflows/prerelease.yml
[`AGENTS.md`]: ../AGENTS.md
[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/cosmic`]: ../bin/cosmic
[`bin/vendor-libs.pin`]: ../bin/vendor-libs.pin
[`bin/vendor`]: ../bin/vendor
[`bin/verify-codesign`]: ../bin/verify-codesign
[`bin/zig`]: ../bin/zig
[`ci/bootstrap-files.txt`]: ../ci/bootstrap-files.txt
[`ci/changed_tests.tl`]: ../ci/changed_tests.tl
[`ci/cosmic-driver.pin`]: ../ci/cosmic-driver.pin
[`ci/hand_over.tl`]: ../ci/hand_over.tl
[`ci/README.md`]: ../ci/README.md
[`ci/run-local`]: ../ci/run-local
[`ci/train.tl`]: ../ci/train.tl
[`ci/train_suites.tl`]: ../ci/train_suites.tl
[`core/bridge.lua`]: ../core/bridge.lua
[`doc/c.md`]: c.md
[`doc/design.md`]: design.md
[`doc/testing.md`]: testing.md
[`doc/writing.md`]: writing.md
[`internal.build.boot`]: ../internal/build/boot.tl
[`internal.build.fix.format`]: ../internal/build/fix/format.tl
[`internal/build/ceilings_base.tl`]: ../internal/build/ceilings_base.tl
[`internal/build/check_memo.tl`]: ../internal/build/check_memo.tl
[`internal/build/fix/pinned_ci.tl`]: ../internal/build/fix/pinned_ci.tl
[`internal/build/landed.tl`]: ../internal/build/landed.tl
[`internal/build/markers.tl`]: ../internal/build/markers.tl
[`internal/build/paths.tl`]: ../internal/build/paths.tl
[`internal/build/seed.tl`]: ../internal/build/seed.tl
[`internal/build/seed.txt`]: ../internal/build/seed.txt
[`internal/build/seeded_boot.tl`]: ../internal/build/seeded_boot.tl
[`internal/build/vendor_libs.tl`]: ../internal/build/vendor_libs.tl
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`lang/codegen.tl`]: ../lang/codegen.tl
[`lang/SEED_DIFFERS`]: ../lang/SEED_DIFFERS
[`Proc.find`]: ../cosmic/proc.tl
