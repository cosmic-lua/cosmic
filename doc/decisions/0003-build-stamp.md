# 0003 a program names its build in its database

status: accepted

## context

A program made by `cosmic build` cannot say which commit it was built
from. whilp/tools needs that: every tool has a `version` command, its
autoupdate compares that string with a release tag, and a page reloads
when the build changes. Its `bin/build` gets the string by rewriting a
source file, kit/build_info.tl, with `sed` before each build and putting
it back after. That needs a lock so two builds do not clash, and a build
killed hard leaves the stamped file behind, ready to be committed by
mistake.

cosmic names its own releases `YYYYMMDD-<commit>`: the UTC day of the
commit's committer date, a hyphen, and the commit. A program needs to
name its build the same way, without a source file that changes at build
time.

Three facts shape the answer:

- An artifact is cores, then one SQLite database, then a trailer
  (internal/build/artifact.tl). The database already carries a `meta`
  table, which [`embed.database`] fills with `compiler`,
  `runtime_basis`, `main` and `ca_roots_default`.
- Test verdicts are keyed by the code identity hash (#5048) over the
  projection, not over a built program's database. A value in the source
  would change that hash on every commit and rerun every test. A value
  in the program's own database changes nothing that a key reads.
- cosmic.git reads a repository with no git binary: [`Git.open`],
  [`Repo:head`], [`Repo:commit_info`] and [`Repo:status`].

## decision

1. **`cosmic build --stamp` writes the stamp into each program's
   database.** It is one row of the program database's `meta` table with
   key `commit_stamp` and value `YYYYMMDD-<commit>` or
   `YYYYMMDD-<commit>+modified`. The `stamp_*` rows are the build's own
   identities. The commit is the full 40 hexadecimal digits. The day is
   the UTC day of the committer date, not the day in the committer's own
   time zone. No source file is written, so there is no lock and nothing
   to put back.
2. **The build reads git through cosmic.git, once per build.** The build
   opens the repository that holds the project root with
   `Git.open(root, { plain = true })`. Plain mode ignores GIT_DIR
   because a git hook sets it, which would make the worktree the project
   root instead of the repository's top. The build reads HEAD and its
   commit, then runs `status` once, and once in each submodule under the
   project root that is checked out at its commit. Every program of that
   build carries the same stamp. A program built with `--host` or
   `--arch`, and the copy written to `-o`, carry the same database and
   so the same stamp.
3. **`+modified` means the files built may not be the commit's.** The
   build sets `+modified` when any of these holds:

   - `status` shows a change under the project root: staged, unstaged,
     unmerged, untracked (not ignored), or a file whose change
     cosmic.git cannot tell (`filtered`). The build reads the tree from
     disk, not from git, so an untracked file under the root can be
     built.
   - A file the build reads is missing or does not hold the commit's
     bytes, whatever `status` says of it. This includes an ignored
     source, a file marked `--assume-unchanged` or `--skip-worktree`, a
     file a sparse checkout left out, and a file a link leads to, inside
     or outside the repository.
   - A submodule the build reads violates the same rules against the
     commit the project's commit records for it, or is not checked out
     at that commit.
   - The checkout is clean, but nothing shows that what it builds is the
     commit's: either git writes its sources with other line ends
     (`eol=crlf`), or the build reads through a link to an absolute
     path.

   Three things do not count:

   - an ignored file the build does not read (`*.log`, `.env`)
   - a program an earlier build wrote under the `-o` directory
   - a change outside the project root that no link leads the build to
4. **`--stamp` fails where it cannot stamp.** Outside a git checkout, in
   a repository with no commit, or when git cannot be read, the build
   fails with a message that names the cause and says to build without
   `--stamp`. A stamp the user asked for is never left out with only a
   warning.
5. **The reader is [`Store.stamp()`] in cosmic.store.** It returns the
   stamp of the running program, or nil when the program was built
   without `--stamp`, or when the code runs from source or as a test:

   ```text
   record Store.Stamp
     commit: string    -- 40 hex digits
     day: string       -- YYYYMMDD, UTC
     modified: boolean
     version: string   -- YYYYMMDD-<commit>[+modified], the row as written
   end
   function Store.stamp(): Store.Stamp?
   ```

   It reads the row from the program's own database alone (core/store.c,
   as `ca_roots_default`), so a database searched ahead of it, such as a
   project's projection, cannot name another commit. A program that
   wants a word for "no stamp", such as `unstamped`, writes it itself.
   cosmic.store is already responsible for the program's own database
   ([`Store.own_database`], [`Store.meta`]).
6. **cosmic's own tree refuses `--stamp`.** Its program is the tool that
   `bin/zig build boot` makes. Releases keep their names from
   internal/ci/prerelease.tl, which writes the name in the released
   tool's `meta` as `released_as`, not `commit_stamp`. Otherwise,
   [`Store.stamp()`] in a program run from source by a release would
   return cosmic's commit as the program's. `cosmic --version` prints
   the SHA-256 of the executable, then that name.

## rejected alternatives

- **Rewrite a source file at build time** (what whilp/tools does). It
  needs a lock, can leak a stamped file into a commit, and changes the
  code identity hash on every commit, which reruns every test.
- **`--define name=value`, read with a generic `Proc.defined(name)`.**
  It is more general, but every program then reads git itself and
  invents the version format. The one need today is the version. A
  generic define can come later, as its own row, if a second need
  appears.
- **A new module, cosmic.build, for the reader.** One function does not
  earn a module (principle 5, the least tree).
- **The reader in cosmic.proc, beside Proc.relaunch** (the plan review's
  pick). cosmic.proc is part of the test harness, which may reach only
  the few `cosmic.*` modules that internal/build/harness_epoch.tl lists.
  Only cosmic.store holds the raw store. Putting the reader in
  cosmic.proc would either pull cosmic.store and SQLite into the harness
  and every verdict key, or grant the raw store to cosmic.proc. The raw
  store can attach a database and change what `require` loads.
- **Read git with the git binary.** cosmic is self-sufficient (promise
  3). A build must not need a tool that is not installed. cosmic.git
  reads the same files.
- **Stamp every build made in a git checkout, with no flag.** There is
  no flag to forget, but every build pays for `status`, including test
  fixture builds. On main e1c1095, `status` takes about 9 ms on
  whilp/tools (481 files) and about 80 ms on cosmic (5,076 files). Will
  chose the flag (2026-12-20) so no build gets slower unless it asks.
- **Stamp nothing, with a warning, outside git.** A warning is easy to
  miss, and it produces a program with no version when the builder asked
  for one. Failing moves the error to the build (shift errors left).
- **Three rows (`stamp_commit`, `stamp_day`, `stamp_modified`).** One
  row in the format every reader wants is simpler to write and to read,
  and [`Store.stamp`] parses it into its parts.

## consequences

- A build with `--stamp` takes one `status` more: it reads the index,
  stats every tracked file, and walks the worktree for untracked files.
  From a clean tree it also hashes each file the build reads. Like
  `git status`, it may refresh the stat data in the index. When `status`
  shows no change, the build also runs `status` in each submodule under
  the project root that is checked out at its commit. It also reads the
  file list of each submodule in the repository that is checked out at
  its commit.
- Two builds of one commit from a clean tree are byte-identical, stamp
  included. Two builds of different commits differ in the stamp row, and
  in nothing else that the commit does not change.
- No verdict key, projection or code identity hash reads the row, so a
  new commit reruns no test that it would not rerun today. A test of the
  stamp builds a program in a temporary git repository and runs it.
- After the next pin, whilp/tools drops the lock, the copy and the `sed`
  from bin/build and passes `--stamp`. kit/version.tl reads
  [`Store.stamp()`] and keeps `unstamped` for its own nil case.
  kit/build_info.tl goes away.
- Todo build-bom-names-project-in-embedded-rows can read the same row to
  name a program's version.

[`embed.database`]: ../../internal/build/embed.tl
[`Git.open`]: ../../cosmic/git.tl
[`Repo:commit_info`]: ../../internal/cosmic/git_types.tl
[`Repo:head`]: ../../internal/cosmic/git_types.tl
[`Repo:status`]: ../../internal/cosmic/git_types.tl
[`Store.meta`]: ../../cosmic/store.tl
[`Store.own_database`]: ../../cosmic/store.tl
[`Store.stamp()`]: ../../cosmic/store.tl
[`Store.stamp`]: ../../cosmic/store.tl
