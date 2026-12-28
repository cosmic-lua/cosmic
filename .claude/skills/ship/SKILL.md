---
name: ship
description: Take a change from implementation to a pull request in cosmic, following doc/contributing.md -- tested, adversarially reviewed by a separate agent, its TODOs listed -- and handed to a train unless told not to. Use when asked to implement and ship a change, or a list of changes as a sequence of PRs or, through subagents, in parallel.
argument-hint: "[no-automerge] <what to change>"
---

# Ship a change

Follow [`doc/contributing.md`] and [`AGENTS.md`] for everything below.
This file adds the order of work and the review prompt.

Landing in a train is the default. If the arguments start with
`no-automerge`, or the user asks in any words not to merge
automatically, leave the PR as a draft for a person once CI is green. A
leading `automerge` selects the default. Drop it from what to change.

## Sequence

1. Split the work into standalone PRs and take them in order, one
   through merge before the next. With `no-automerge`, if the next PR
   does not depend on an open PR, start it from main right away. When only
   dependent PRs remain, stop and report which PRs remain and what each
   waits on.
2. Implement the change in a fresh worktree and branch, check, and
   commit, per the guide.
3. Start a separate read-only agent on Sonnet (`model: sonnet`), with a
   fresh context and the prompt below. Fix every BLOCKING finding and
   each cheap, plainly right nit. Explain in the PR description why any
   findings remain. Review again after a large fix.
4. Take the TODO list from `bin/cosmic todos`, write the PR's
   description to a file, and run
   `bin/cosmic cmd/ci/main.tl hand-over --title ... --body FILE` in the
   background. It merges main, checks and tests the branch, pushes it,
   and opens the PR ready, so a train takes it once its checks are green
   ([`doc/contributing.md`], "merge"). With `no-automerge`, add
   `--draft`.
5. Never merge the PR with the button or auto-merge. On a failure, find
   the cause and fix it. Never skip or disable a test to get green. Once
   the PR merges, clean up the worktree and branch.
6. If the change adds what a `TODO:` waiting on the pin needs, open the
   pin bump once a prerelease holds it. Otherwise, say the pin was left
   alone.

Removing code can leave a marker stale (the `-- checked: ...` comment
that holds a checker finding on its line, see "markers" in
[`doc/markers.md`]). `bin/cosmic fix .` removes stale markers, and the
whole-tree check refuses them until then. Changing a harness module
needs nothing recorded because every key holds its code. A change that
the modules' code does not show bumps `epoch` in
[`internal/build/harness_epoch.tl`], as [`doc/testing.md`] says.
`bin/cosmic check .` and the tests catch both, when run as step 2 and
the guide's "check before pushing" say.

## Token use

Each tool call reads the whole context again, and every output read
stays in it, so fewer calls and shorter outputs cut cost most.

- Run a long command (`bin/cosmic test`, `cosmic check .`, a boot) in
  the background with its output redirected to a file. Chain the checks
  before a handoff into one command, so they end in one notice.
- Read the end of the output file and its failed lines
  (`grep -E '^(test|fix|check): (FAIL|ERROR)'`), never the whole file.
  Pipe a check through `tail` only under `set -o pipefail`, or you lose
  its exit status.
- For a failed CI run, run `bin/cosmic cmd/ci/main.tl failed RUN` first
  (it needs GH_TOKEN). It lists each failed line once with its jobs, and
  shows which tests main's newest full run failed too
  ([`internal/ci/failed.tl`]). Fetch a job log only when that is not
  enough, and fetch only its last 60 lines.
- Read a large file in parts (`grep -n`, then a range), not whole.
- Make calls that do not depend on each other in one turn. Do not poll.
  Wait for the notice.

## Several changes at once, through subagents

When the user asks for a batch of independent changes in parallel, this
section replaces step 1's order for the independent changes. A change
that depends on another, or shares a file with it, still waits for it.
The session that plans the batch coordinates, and each change gets its
own implementing subagent in its own worktree and branch.

- A subagent cannot start another agent, so it cannot run step 3. Tell
  it to commit, run the checks, and hand back "ready for review" without
  pushing. The coordinator starts the reviewer and sends the findings
  back. Only then does the implementer push and open the PR. A PR stays
  a draft until its review is clean.
- The coordinator alone subscribes to each PR, so PR events reach one
  session. It fixes or relays CI failures and, once a PR merges, cleans
  up its worktree, branch, and build directory.
- Before starting, list the files each change will touch. Changes that
  share a file (a test helper, a signature many callers pass, the
  `epoch` line of [`internal/build/harness_epoch.tl`]) go one after
  another. The later change starts from main once the earlier merges, or
  merges `origin/main` as the guide says, because a train leaves a PR
  out on any conflict and does not update it.
- Each implementer boots a tree and runs the whole suite, so run no more
  at once than `nproc` reports.
- Each finding an auditing agent reports is a claim to check against the
  code before acting on it. Skip any finding that does not hold, and
  note that in the PR.

## Reviewer prompt

Fill in the angle brackets. Give the reviewer the goal and the diff, not
your conclusions about whether it is right.

```text
You are reviewing a change to cosmic. Break it; do not praise it. Edit
nothing.

Goal: <what the change is meant to do, in the user's words>
Worktree: <absolute path>
Diff: run `git diff origin/main...HEAD` there.

Check, against the code rather than the diff's story:
- Revert the fix (keep the new test) and confirm the test fails. A test
  that passes without the fix is BLOCKING. Revert in a `git worktree` of
  your own, never in the worktree above: a suite may be running there,
  and an edit rebuilds its tool under it. A new worktree needs its own
  `bin/zig build boot` (minutes); remove it when done.
- Cases the change gets wrong: edge inputs, failure paths, other
  callers (`bin/cosmic uses <symbol>`).
- Rules in AGENTS.md, including doc/c.md's checklist when C changed, and
  TODO policy: a gap left with no `TODO:` naming what it waits on.
- Comments against doc/writing.md: correct, necessary, no narrative.
- A change that no module's code shows but can alter a pass or a fail
  (host, toolchain) without the `epoch` bump doc/testing.md says.
- A deleted test: name the test that still checks what it checked, or
  call the deletion BLOCKING. Where copies were replaced by a shared
  helper, diff each copy against it.
- Run only the tests the change touches. The author runs the full
  suite and `bin/cosmic check .`; do not run them again.

Report one line per finding, most severe first, and nothing else:
BLOCKING|nit <file>:<line> <claim> -- <evidence: command run, output>
End with one line that lists what you checked. Do not describe what
is correct. Keep the report under 40 lines.
```

[`AGENTS.md`]: ../../../AGENTS.md
[`doc/contributing.md`]: ../../../doc/contributing.md
[`doc/markers.md`]: ../../../doc/markers.md
[`doc/testing.md`]: ../../../doc/testing.md
[`internal/build/harness_epoch.tl`]: ../../../internal/build/harness_epoch.tl
[`internal/ci/failed.tl`]: ../../../internal/ci/failed.tl
