# contributing

how a change gets from an idea to main. [`AGENTS.md`] holds the build
and test loop; this doc holds the pull request around it. two docs hold
the rest, for when a step below names them: [`doc/landing.md`] (trains,
landing by hand, the pins) and [`doc/markers.md`] (held findings, Teal
layout).

## split the work

each PR stands alone and passes CI. changes that would conflict go in
one PR, or in PRs landed one after another, each started from main once
the one before has merged, or from the branch of the one before. a branch
lands with its own commits, so a child never conflicts with its parent's; it
holds the parent's changes too, so make it ready only once the parent has landed:
else a train lands the parent with it, a draft or not.

## start a branch

1. look for the API first. `bin/cosmic docs <words>` searches every doc
   comment and example by what it does (`cosmic docs find program path`
   prints [`Proc.find`]). open PRs may carry it too.
2. cut one branch per PR, named for the change, fresh from
   `origin/main`, in a worktree of its own. never reuse a branch whose PR
   has merged or closed, even one a session was started on or told to push to.

   ```text
   git fetch origin
   git worktree add -b <branch> ../wt-<name> origin/main
   ```

3. `bin/zig build boot` there. a copy of another cosmic is no substitute,
   and a tool built from another path refuses the checkout. it writes a tool
   that carries the host's core alone, which is all the loop runs. zig's
   caches and the Teal compile cache are shared by every checkout, so a
   fresh worktree compiles little. `COSMIC_BOOT_SEED=0` builds the core
   where a boot would take the pinned release's
   ([`internal/build/seeded_boot.tl`]). [`doc/design.md`] ("targets") lists
   what CPU the core needs.

## check before pushing

every change:

- has a test that fails without it ([`doc/testing.md`]).
- `bin/cosmic fix <changed-paths>`, then `bin/cosmic test` on the tests of
  what changed. a documentation-only edit needs `fix` alone; comments
  follow [`doc/writing.md`].
- `bin/cosmic check .` where it touches what the whole-tree checks read, or
  a stdlib API that `internal/ci/` or a file of [`internal/ci/bootstrap-files.txt`] uses: it
  checks `internal/ci/` on the pinned release too. 1 to 2 minutes where main's
  checks stand ([`internal/build/landed.tl`]), 3 to 11 where the checking
  code changed (`timeout 2400`). with `COSMIC_CORE_SALT=bytes` it takes no
  verdict from main, as in CI.
- the full suite, `timeout 2700 bin/cosmic test`, which `hand-over` below
  runs.

and, by what it changes:

- C: the checklist in [`doc/c.md`], and `bin/cosmic test --checked FILE`,
  which runs the tests that reach the C on the checked core.
- `.github/`: `bin/cosmic test internal/build/workflows_test.tl internal/build/workflow_expressions_test.tl`.
- `internal/ci/`: `bin/cosmic test internal/ci` and `bin/cosmic check .`.
- how the running tool rebuilds itself (`internal/build/reboot`,
  `internal/build/identity`, the seed, the startup handshake):
  `internal/ci/run-local boot self-rebuild`, about 2 minutes after the boot.
- the artifact format, the launcher or `cosmic build`:
  `bin/zig build boot -Dboot-cores=all` first, so that the tests that need
  every core (`all_cores`) run, and `internal/ci/run-local boot assemble portable`,
  some 30 minutes: no pull request and no train runs the portable suite.
- what macOS may handle otherwise (the launcher, vendored C, the zig pin, code
  that names macOS): a run of CI there before it lands, since no train runs
  macOS, and a pull request only for changes to how a program starts, spawns
  or is sandboxed ([`doc/landing.md`]).

no other change needs [`internal/ci/run-local`]. the rest of what it runs (55 minutes
in all) a pull request's CI or its train runs too on linux-x86_64, and only
the daily run on the other platforms. it is for a failure
there that you want to see here: `internal/ci/run-local fixtures` runs edited
`internal/ci/fixtures/` again ([`internal/ci/README.md`]). the launcher fixture's core is a
stand-in that checks nothing: a case about the real core belongs in
[`internal/ci/fixtures/runtime_test.tl`].

a scripted edit (`sed`, a string replace) says nothing where its text is
not found, and `cosmic fix` may have laid that text out anew since you
read it. make the script fail unless it replaced as many places as you
expect, and read `git diff` before you commit.

a finding of the checker is fixed in the code: no marker (`-- checked:
map_field`) is added outside the tests, and `fix` removes the stale ones
([`doc/markers.md`]).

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

`bin/cosmic cmd/ci/main.tl hand-over --title "area: summary" --body FILE`
([`internal/ci/hand_over.tl`]), once its review is done and its findings are fixed. it
merges main, checks the tree, runs the changed tests with `--check-types` and
the whole suite, pushes the branch and opens the PR, ready for a train; with
`--draft` too, a draft. where a check fails it says which lines failed and
pushes nothing. without options it only checks: run that before the review,
and a test whose inputs did not change since is not run again. to open a PR
it needs `GH_TOKEN`. review again if the merge conflicted.

the description says what changed and why, how it was verified, what
review found and what was done about it, and lists each TODO added
(`file:line`, what it waits on) and each resolved, or "none".

## merge

a train lands a ready pull request once its `gate` check is green. do not
merge it by the button, do not turn auto-merge on, and never push to main.
make it a draft to hold it. a comment on it says why a train could not take
it or put it off: find the cause, fix it in the worktree, run the checks
again and push. never skip or disable a test to get green.

[`doc/landing.md`] says what each job and train runs, how to test on macOS or
another platform before landing, and how a change under
`.github/workflows/`, which no train takes, lands by hand
(`bin/cosmic cmd/ci/main.tl train-by-hand NUMBER...`).

once it has merged, `git worktree remove <path>`, `git branch -d <branch>`,
and delete the worktree's build
directory ([`internal/build/paths.tl`] names it).

## moving the driver pin

[`bin/zig`], [`bin/vendor`], `internal/ci/` and the standalone scripts run on the
release [`internal/ci/cosmic-driver.pin`] names, and a boot compiles its first compiler
with it. so what a change adds reaches them only once the pin moves, which it
can once a prerelease holds the change. [`doc/landing.md`] says how to move it,
and the pin of the vendored libraries.

[`AGENTS.md`]: ../AGENTS.md
[`bin/vendor`]: ../bin/vendor
[`bin/zig`]: ../bin/zig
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
