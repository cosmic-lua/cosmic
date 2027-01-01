# Iterating on cosmic

Every agent session loads this guide on every request, including cosmic
agent. Keep it short. Details live in:

- [`doc/contributing.md`]: the pull request and the checks a change
  needs.
- [`doc/landing.md`]: trains and the pins.
- [`doc/markers.md`]: held findings and layout.
- [`doc/testing.md`]: tests.
- [`doc/writing.md`]: prose, comments and TODOs.
- [`doc/c.md`]: the core's C.
- [`doc/design.md`]: the build.
- [`doc/guides/file-service.md`]: programs that serve files over 9P
  (modules `cosmic.X.srv`), at `/n/NAME` and `/mnt`.
- [`doc/decisions/`]: decisions, including
  [`doc/decisions/0001-friction-triage.md`].

## ground rules

- Use [`bin/zig`], the pinned compiler, never a system Zig.
- Use a worktree for each independent fix. Check `git status --short`
  before building or switching branches: untracked test files can enter
  a build.
- Keep `vendor/` unedited: a vendor change is a record under `patch/`.
  [`bin/vendor`] refetches a tree from its PIN.
- Workflows and `.github/actions/` are flow-style YAML
  ([`internal/build/flow.tl`]). After a change under `.github/`, run
  `bin/cosmic fix` and
  `bin/cosmic test internal/build/workflows_test.tl internal/build/workflow_expressions_test.tl`.
  Write any script longer than a line or two in Teal, either as a
  command in [`internal/ci/driver_commands.tl`] or as a file that
  `bin/cosmic-bootstrap --standalone` runs
  ([`internal/ci/bootstrap-files.txt`]). A job gets the pinned CI driver
  with `uses: ./.github/actions/cosmic-driver`.
- `internal/ci/` is part of the tree (modules `internal.ci.*`, which
  require only `internal.ci.*` and `cosmic.*`), but CI runs it from a
  staged copy on the pinned release. `bin/cosmic check .` (and
  `--changed`) at the root checks `internal/ci/` with this tool and with
  the pin, as CI does ([`internal/build/fix/pinned_ci.tl`]), because a
  stdlib change can break `internal/ci/` without editing it. Its tests
  run on the tree's tool: `bin/cosmic test internal/ci`.
  `internal/ci/fixtures/` runs only under the CI driver.
- Run the tool only as [`bin/cosmic`], from any directory. Never run it
  by its path in the build directory, except for the checked core's tool
  ([`doc/testing.md`]). If no tool exists yet, [`bin/cosmic`] boots
  first. `COSMIC_AUTO_BOOT=0` (which CI sets) refuses to boot and exits 3.
  A moved or copied checkout boots again.

## the build directory

Each worktree builds into its own directory outside the checkout
([`internal/build/paths.tl`]; `COSMIC_BUILD_HOME=/absolute/path` moves it). A
checkout's `o/` is stale and never read. Delete a worktree's build
directory with the worktree.

## the loop

1. Run `bin/zig build boot` in a fresh worktree (2 to 6 minutes cold).
   Before a change to the artifact format, the launcher or
   `cosmic build`, boot with `-Dboot-cores=all`
   ([`doc/contributing.md`]).
2. Edit, then run `bin/cosmic fix <changed-paths>`. It checks and builds
   as `cosmic test` does and rewrites the layout of the files it is
   given. Commit what it writes. It reports every checker finding in a
   file at once, each with its fix (findings past 8,000 bytes go in the
   file it names). Run `bin/cosmic fix <file>` on a new file before any
   test or boot. Before pushing a change to what the tree checks read,
   run `bin/cosmic check .`. Only a whole-tree check runs
   [`internal/build/tree_checks/`].
3. A tool older than the tree rebuilds itself when a verb runs (`fix`,
   `test`, `docs` and the rest). `--version`, `-e` and `-` do not
   rebuild; they note on stderr that the tool is older than its
   checkout. A change to the core's C, `build.zig`,
   [`internal/build/vendor_libs.zig`], the launcher, the artifact format
   or a vendored pin or patch boots first. A failed boot stops the
   command. Check its exit status and do not pipe it away.
4. Test what you changed: `bin/cosmic test <their *_test.tl files>`.
   Before pushing, run the full suite: `timeout 2700 bin/cosmic test`
   (about 8 minutes fresh; [`doc/testing.md`] has timings). A change to
   `internal/build/reboot`, `internal/build/identity`, the seed or the
   startup handshake also needs
   `internal/ci/run-local boot self-rebuild` (about 2 minutes after the
   boot; [`internal/ci/README.md`]). For a change to C, also run its
   tests on the checked core: `bin/cosmic test --checked FILE`. No
   change requires the full [`internal/ci/run-local`] (55 minutes).
5. Commit, push and open the pull request as [`doc/contributing.md`]
   says.

Only one `cosmic test`, rebuild or boot runs per checkout at a time.
Another waits, and a `timeout` counts the wait. Read-only verbs (`docs`,
`uses`, `sql`, `todos`, `bom`, `help`, `lsp`) never wait; if the lock is
held, they read the last build.

Look things up with the tool, not grep:
`bin/cosmic docs <symbol or words>`, `uses <symbol>`,
`sql '<statement>'`, `todos list <paths>`. Rename a member, field or
method with `bin/cosmic fix --rename String.trim=strip`, not a script.
It edits uses and links, and lists each line it leaves to you, such as
lines that run on the pinned release.

## held findings

Fix each checker finding in the code. A trailing marker such as
`-- checked: map_field` lets a finding stand. Only tests and a short
list of files may hold markers ([`doc/markers.md`]). `bin/cosmic fix`
removes stale markers from the files it is given; commit what it writes.
A guide's code block and `internal/ci/testdata` hold no markers, so a
finding there fails.

## tests

[`doc/testing.md`] holds the rules. The ones an agent needs most:

- A test is a top-level `local function test_*` in a `*_test.tl` file.
  Prefer a small case that fails for the bug over pinning incidental
  behavior.
- A test declares what it reads in `Test.policy { ... }` ([`Test.policy`]).
- A test that cannot check its subject here declares `requires` or calls
  `Test.skip(reason)`; it never returns early.
- A test asserts, or is listed as `NO ASSERT`.
- A timeout is a failure to investigate, not a limit to raise.

## comments and TODOs

Write a `TODO:` the moment one is due (a lesser fix, or a gap left
alone), naming what it waits on. A `TODO:` that waits on the pin says
"once internal/ci/cosmic-driver.pin names ...", word for word. List the
TODOs your change adds in the summary and the PR description, using
`bin/cosmic todos list <changed-paths>`. A comment says what the code
cannot: a reason, an invariant or a hazard ([`doc/writing.md`]).

Older comments and messages may break these rules. Do not copy their
style. In all text you write:

- Start a function's comment with its verb: "Returns", "Writes",
  "Checks". Do not start with "What", "Whether", "How" or "The one".
- Write "if" for a condition, "when" for an event and "because" for a
  reason, not "where", "as" or "for". Keep "where" for a place.
- Say what the function returns when it fails, and why it fails:
  "Returns nil and a Failure if the file cannot be read", not "or nil
  and why".
- Repeat the noun if "one", "it", "none", "what" or "that" could mean two
  things, or if the reader must look back for it.
- Use the exact verb ("returns", "lists", "accepts", "contains") and the
  usual term ("maximum", "defaults to", "already exists").

[Patterns to avoid](doc/writing.md#patterns-to-avoid) has examples.

## C

The core's C builds with warnings as errors, held to the (checked) items
of [`doc/c.md`]. Read it before writing C.

## bootstrap

[`bin/zig`], [`bin/vendor`], [`bin/verify-codesign`] and
[`bin/wuffs-parsers`] run on the release named in
[`internal/ci/cosmic-driver.pin`], not on the tree. A change reaches
them only when the pin moves (set `COSMIC_BOOTSTRAP=<path>` to run
another cosmic). A change that moves the pin also addresses the TODOs it
unblocks: run `bin/cosmic todos list '"cosmic-driver.pin"'`
([`doc/landing.md`]).

[`bin/cosmic`]: bin/cosmic
[`bin/vendor`]: bin/vendor
[`bin/verify-codesign`]: bin/verify-codesign
[`bin/wuffs-parsers`]: bin/wuffs-parsers
[`bin/zig`]: bin/zig
[`doc/c.md`]: doc/c.md
[`doc/contributing.md`]: doc/contributing.md
[`doc/decisions/0001-friction-triage.md`]: doc/decisions/0001-friction-triage.md
[`doc/decisions/`]: doc/decisions/README.md
[`doc/design.md`]: doc/design.md
[`doc/guides/file-service.md`]: doc/guides/file-service.md
[`doc/landing.md`]: doc/landing.md
[`doc/markers.md`]: doc/markers.md
[`doc/testing.md`]: doc/testing.md
[`doc/writing.md`]: doc/writing.md
[`internal/build/fix/pinned_ci.tl`]: internal/build/fix/pinned_ci.tl
[`internal/build/flow.tl`]: internal/build/flow.tl
[`internal/build/paths.tl`]: internal/build/paths.tl
[`internal/build/tree_checks/`]: internal/build/tree_checks/init.tl
[`internal/build/vendor_libs.zig`]: internal/build/vendor_libs.zig
[`internal/ci/bootstrap-files.txt`]: internal/ci/bootstrap-files.txt
[`internal/ci/cosmic-driver.pin`]: internal/ci/cosmic-driver.pin
[`internal/ci/driver_commands.tl`]: internal/ci/driver_commands.tl
[`internal/ci/README.md`]: internal/ci/README.md
[`internal/ci/run-local`]: internal/ci/run-local
[`Test.policy`]: cosmic/test.tl
