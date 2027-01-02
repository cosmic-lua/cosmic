# contributing

How a change gets from an idea to main. [`AGENTS.md`] covers the build
and test loop. This doc covers the pull request around it. Two other
docs hold the rest when a step below refers to them: [`doc/landing.md`]
(trains, landing by hand, the pins) and [`doc/markers.md`] (held
findings, Teal layout).

## split the work

Each PR stands alone and passes CI. Put changes that would conflict in
one PR, or land them in sequence. Start each later PR from main after
the previous one merges, or from the previous PR's branch. A branch
lands with its own commits, so a child branch never conflicts with its
parent's commits. Because the child holds the parent's changes too, mark
it ready only after the parent has landed. Otherwise a train lands the
parent with it, whether the parent is a draft or not.

## start a branch

1. Look for the API first. `bin/cosmic docs <words>` searches every doc
   comment and example by what it does (`cosmic docs find program path`
   prints [`Proc.find`]). Open PRs may carry it too.
2. Cut one branch per PR, named for the change, fresh from `origin/main`
   in its own worktree. Never reuse a branch whose PR has merged or
   closed, even if a session started on it or was told to push to it.

   ```text
   git fetch origin
   git worktree add -b <branch> ../wt-<name> origin/main
   ```

3. Run `bin/zig build boot` there. A copy of another cosmic is no
   substitute, and a tool built from another path refuses the checkout.
   The boot writes a tool that carries only the host's core, which is
   all the loop runs. All checkouts share Zig's caches and the Teal compile
   cache, so a fresh worktree compiles little. Set `COSMIC_BOOT_SEED=0`
   to build the core when a boot would take the pinned release's core
   ([`internal/build/seeded_boot.tl`]). [`doc/design.md`] ("targets")
   lists what CPU the core needs.

## check before pushing

For every change:

- Add a test that fails without the change ([`doc/testing.md`]).
- Run `bin/cosmic fix <changed-paths>`, then `bin/cosmic test` on the
  tests for what changed. A documentation-only edit needs `fix` alone.
  Comments follow [`doc/writing.md`].
- Run `bin/cosmic check .` when the change touches what the whole-tree
  checks read, or a stdlib API used by `internal/ci/` or a file in
  [`internal/ci/bootstrap-files.txt`]. It checks `internal/ci/` on the
  pinned release too. It takes 1 to 2 minutes when main's checks stand
  ([`internal/build/landed.tl`]), and 3 to 11 minutes when the checking
  code changed (`timeout 2400`). With `COSMIC_CORE_SALT=bytes`, it takes
  no verdict from main, as in CI.
- Run the full suite with `timeout 2700 bin/cosmic test`, which
  `hand-over` below runs.

Also, depending on what you change:

- C: Follow the checklist in [`doc/c.md`], and run
  `bin/cosmic test --checked FILE` to run the tests that reach the C on
  the checked core.
- What a macOS profile grants ([`cosmic/sandbox/seatbelt.tl`], the
  "system" and "programs" paths in [`cosmic/sandbox/policy.tl`]): Run
  `bin/cosmic internal/build/write_xcrun_cases.tl NAME` on a Mac. It
  runs the real git, python3, make and cc under a policy. No test does.
  It also records this Mac's answers as the case `NAME` of
  `testdata/xcrun/cases.json`: discard that if you wanted only the check.
- `.github/`: Run
  `bin/cosmic test internal/build/workflows_test.tl internal/build/workflow_expressions_test.tl`.
- `internal/ci/`: Run `bin/cosmic test internal/ci` and
  `bin/cosmic check .`.
- How the running tool rebuilds itself (`internal/build/reboot`,
  `internal/build/identity`, the seed, the startup handshake): Run
  `internal/ci/run-local boot self-rebuild` (about 2 minutes after the
  boot).
- The artifact format, the launcher, or `cosmic build`: Run
  `bin/zig build boot -Dboot-cores=all` first so tests that need every
  core (`all_cores`) run. Then run
  `internal/ci/run-local boot assemble portable` (about 30 minutes).
  Neither pull requests nor trains run the portable suite.
- Anything macOS may handle differently (the launcher, vendored C, the
  zig pin, code that names macOS): Run CI on macOS before landing. No
  train runs macOS, and a pull request runs macOS only for changes to
  how a program starts, spawns, or is sandboxed ([`doc/landing.md`]).

No other change needs [`internal/ci/run-local`]. Pull request CI or a
train runs the rest of it (55 minutes in all) on linux-x86_64, and only
the daily run covers the other platforms. Use [`internal/ci/run-local`] to
reproduce a failure from CI locally. `internal/ci/run-local fixtures` reruns edited
`internal/ci/fixtures/` ([`internal/ci/README.md`]). The launcher
fixture's core is a stand-in that checks nothing. Put cases about the
real core in [`internal/ci/fixtures/runtime_test.tl`].

A scripted edit (`sed` or a string replace) stays silent when its target
text is not found, and `cosmic fix` may have reformatted that text since
you read it. Make the script fail unless it replaces the exact number of
places you expect, and read `git diff` before you commit.

Fix checker findings in the code. Do not add markers
(`-- checked: map_field`) outside tests. `fix` removes stale markers
([`doc/markers.md`]).

## review

A second person or agent reviews the diff before it merges. Give a fresh
reader the worktree path and `git diff origin/main...HEAD`, and ask them
to break the change. They look for:

- a case the change gets wrong,
- a test that would pass without the fix,
- a broken [`AGENTS.md`] rule,
- a gap with no `TODO:`, and
- a wrong comment.

The reviewer checks every claim against the code, not the diff's story,
and marks each finding BLOCKING or nit with a file and line.

Fix every BLOCKING finding and every nit that is cheap and plainly
right. State in the PR description why you left any others. Re-run the
checks, and review again after a large fix.

## TODOs

The policy is in [`doc/writing.md`] ([todo
comments](writing.md#todo-comments)): leave each TODO the moment it is
due. When the work is done, list every `TODO:` it added, with
`file:line` and what it waits on, in the summary and the PR description.
Run this command from the worktree root to get the list. Do not write
"none" from memory:

```text
bin/cosmic todos list $(git diff --name-only --diff-filter=d origin/main...HEAD)
```

The change's own TODOs are those with no commit yet or with a commit
listed by `git log origin/main..HEAD`. The ones it resolved are the
removed lines in `git diff origin/main...HEAD | grep '^-.*TODO:'`.

## open the PR

Once the review is done and its findings are fixed, run
`bin/cosmic cmd/ci hand-over --title "area: summary" --body FILE`
([`internal/ci/hand_over.tl`]). It merges main, checks the tree, runs
the changed tests with `--check-types` and again unsandboxed, runs the
whole suite, pushes the branch, and opens a PR ready for a train. Add
`--draft` to open a draft PR. Before the checks, this form refuses a
branch whose copy on GitHub holds commits yours lacks. If a closed PR
left that copy there and no PR from the branch is open, the push
replaces it instead. If a check fails, it says
which lines failed and pushes nothing. Without `--title` and `--body`,
it only checks. Run that before the review. `--no-suite` leaves the
whole suite to the PR's own checks. A test whose inputs did not change
does not run again, except unsandboxed. It needs `GH_TOKEN` to open a
PR. If the merge conflicted, review again.

The PR description covers:

- what changed and why
- how you verified it
- what the review found and what you did about it
- each TODO added (`file:line`, what it waits on) and each resolved, or
  "none"

## merge

A train lands a ready pull request once its `gate` check is green. Do
not merge it with the button, do not turn auto-merge on, and never push
to main. Make it a draft to hold it. If a train cannot take the PR or
puts it off, a comment on the PR says why. Find the cause, fix it in the
worktree, run the checks again, and push. Never skip or disable a test
to get green.

[`doc/landing.md`] says what each job and train runs, and how to test on
macOS or another platform before landing. No train takes a change under
`.github/workflows/`. [`doc/landing.md`] also says how to land one by
hand (`bin/cosmic cmd/ci train-by-hand NUMBER...`).

Once the PR merges, run `git worktree remove <path>` and
`git branch -d <branch>`, and delete the worktree's build directory
([`internal/build/paths.tl`] names it).

## moving the driver pin

[`bin/zig`], [`bin/vendor`], `internal/ci/`, and the standalone scripts
run on the release that [`internal/ci/cosmic-driver.pin`] names. A boot
also compiles its first compiler with that release. A change reaches
them only after the pin moves, which can happen once a prerelease holds
the change. [`doc/landing.md`] says how to move the driver pin and the
vendored libraries pin.

[`AGENTS.md`]: ../AGENTS.md
[`bin/vendor`]: ../bin/vendor
[`bin/zig`]: ../bin/zig
[`cosmic/sandbox/policy.tl`]: ../cosmic/sandbox/policy.tl
[`cosmic/sandbox/seatbelt.tl`]: ../cosmic/sandbox/seatbelt.tl
[`doc/c.md`]: c.md
[`doc/design.md`]: design.md
[`doc/landing.md`]: landing.md
[`doc/markers.md`]: markers.md
[`doc/testing.md`]: testing.md
[`doc/writing.md`]: writing.md
[`internal/build/landed.tl`]: ../internal/build/landed.tl
[`internal/build/paths.tl`]: ../internal/build/paths.tl
[`internal/build/seeded_boot.tl`]: ../internal/build/seeded_boot.tl
[`internal/ci/bootstrap-files.txt`]: ../internal/ci/bootstrap-files.txt
[`internal/ci/cosmic-driver.pin`]: ../internal/ci/cosmic-driver.pin
[`internal/ci/fixtures/runtime_test.tl`]: ../internal/ci/fixtures/runtime_test.tl
[`internal/ci/hand_over.tl`]: ../internal/ci/hand_over.tl
[`internal/ci/README.md`]: ../internal/ci/README.md
[`internal/ci/run-local`]: ../internal/ci/run-local
[`Proc.find`]: ../cosmic/proc.tl
