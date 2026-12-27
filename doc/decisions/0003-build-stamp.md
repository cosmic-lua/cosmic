# 0003 a program names its build in its database

status: accepted

## context

A program made by `cosmic build` cannot say which commit it was built
from. whilp/tools needs that: every tool has a `version` command, its
autoupdate compares that string with a release tag, and a page reloads when
the build changes. Its `bin/build` gets the string by rewriting a source
file, kit/build_info.tl, with `sed` before each build and putting it back
after. That needs a lock so two builds do not clash, and a build killed
hard leaves the stamped file behind, ready to be committed by mistake.

cosmic names its own releases `YYYYMMDD-<commit>`: the UTC day of the
commit's committer date, a hyphen, and the commit. A program should be able
to name its build the same way, without a source file that changes at build
time.

Three facts shape the answer:

- An artifact is cores, then one SQLite database, then a trailer
  (internal/build/artifact.tl). The database already carries a `meta`
  table, which [`embed.database`] fills with `compiler`, `runtime_basis`,
  `main` and `ca_roots_default`.
- Test verdicts are keyed by the code identity hash (#5048) over the
  projection, not over a built program's database. A value in the source
  would change that hash on every commit and rerun every test; a value in
  the program's own database changes nothing that a key reads.
- cosmic.git reads a repository with no git binary: [`Git.open`],
  [`Repo:head`], [`Repo:commit_info`] and [`Repo:status`].

## decision

1. **`cosmic build --stamp` writes the stamp into each program's
   database.** It is one row of the program database's `meta` table, key
   `commit_stamp` (the `stamp_*` rows are the build's own identities), value `YYYYMMDD-<commit>` or `YYYYMMDD-<commit>+modified`. The
   commit is the full 40 hexadecimal digits. The day is the UTC day of the
   committer date, not the day in the committer's own time zone. No source
   file is written, so there is no lock and nothing to put back.
2. **Git is read through cosmic.git, once per build.** The build opens the
   repository that holds the project root (`Git.open(root, { plain = true })`, which
   reads no GIT_DIR: a git hook sets it, and the worktree would then be the
   project root, not the repository's top), reads HEAD and its commit, and
   runs `status` once, and once in each submodule under the project
   root that is checked out at its commit. Every program of that build
   carries the same stamp.
   A program built with `--host` or `--arch`, and the copy written to
   `-o`, carry the same database and so the same stamp.
3. **`+modified` means the files built may not be the commit's.** It is set
   when `status` shows any change under the project root: staged, unstaged,
   unmerged, untracked (not ignored), or a file whose change cosmic.git
   cannot tell (`filtered`). The build reads the tree from disk, not from
   git, so an untracked file under the root can be built. It is also set
   when a file the build reads does not hold the commit's bytes, or is
   gone, whatever `status` says of it: an ignored source, a file marked
   `--assume-unchanged` or `--skip-worktree`, one a sparse checkout left
   out, and one a link leads to, inside the repository or out of it.
   A submodule where the build looks is held to the same rules, against the
   commit the project's commit records for it; one the build reaches
   that is not checked out at that commit is `+modified`.
   Two clean checkouts are `+modified` for good, because nothing shows
   that what they build is the commit's: one whose sources git writes with
   other line ends (`eol=crlf`), and one with a link to an absolute path the
   build reads through. An ignored file the build
   does not read (`*.log`, `.env`) does not count, nor does a program an
   earlier build wrote under the `-o` directory, nor a change outside
   the project root that no link leads the build to.
4. **`--stamp` fails where it cannot stamp.** Outside a git checkout, in a
   repository with no commit, or when git cannot be read, the build fails
   with a message that names the cause and says to build without `--stamp`.
   A stamp the user asked for is never left out with only a warning.
5. **The reader is [`Store.stamp()`] in cosmic.store.** It returns the stamp of
   the running program, or nil when the program was built without
   `--stamp`, or when the code runs from source or as a test:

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
   project's projection, cannot name another commit. A program that wants a
   word for "no stamp", such as `unstamped`, writes it itself. cosmic.store
   already answers for the program's own database ([`Store.own_database`],
   [`Store.meta`]).
6. **cosmic's own tree refuses `--stamp`.** Its program is the tool that
   `bin/zig build boot` makes. Releases keep their names from
   internal/ci/prerelease.tl, which writes the name in the released tool's `meta` as
   `released_as`, not as `commit_stamp`: [`Store.stamp()`] in a program run from
   its source by a release would else name cosmic's commit as the program's.
   `cosmic --version` prints the SHA-256 of the executable, then that name.

## rejected alternatives

- **Rewrite a source file at build time** (what whilp/tools does). It needs
  a lock, can leak a stamped file into a commit, and changes the code
  identity hash on every commit, which reruns every test.
- **`--define name=value`, read with a generic `Proc.defined(name)`.** It is
  more general, but every program then reads git itself and invents the
  version format. The one need today is the version. A generic define can
  come later, as its own row, if a second need appears.
- **A new module, cosmic.build, for the reader.** One function does not earn
  a module (principle 5, the least tree).
- **The reader in cosmic.proc, beside Proc.relaunch** (the plan review's
  pick). cosmic.proc is part of the test harness, which may reach no
  `cosmic.*` module beyond the few internal/build/harness_epoch.tl names,
  and only cosmic.store is handed the raw store. The reader there would
  either pull cosmic.store and SQLite into the harness and every verdict
  key, or widen the raw store's grant (it can attach a database and so
  change what `require` loads) to cosmic.proc.
- **Read git with the git binary.** cosmic is self-sufficient (promise 3);
  a build must not need a tool that is not installed. cosmic.git reads the
  same files.
- **Stamp every build made in a git checkout, with no flag.** No flag to
  forget, but every build then pays for `status` (measured on main e1c1095:
  about 9 ms on whilp/tools with 481 files, about 80 ms on cosmic with
  5,076 files), test fixture builds included. Will chose the flag
  (2026-12-20): no build gets slower unless it asks.
- **Stamp nothing, with a warning, outside git.** A warning is easy to miss
  and gives a program that says it has no version where its builder asked
  for one. Failing moves the error to the build (shift errors left).
- **Three rows (`stamp_commit`, `stamp_day`, `stamp_modified`).** One row
  in the format every reader wants is simpler to write and to read, and
  [`Store.stamp`] parses it into its parts.

## consequences

- A build with `--stamp` takes one `status` more: it reads the index,
  stats every tracked file, and walks the worktree for untracked files.
  From a clean tree it also hashes each file the build reads.
  Like `git status`, it may refresh the stat data in the index. Where
  that shows no change, each submodule under the project root that is
  checked out at its commit takes a `status` too, and the list of files of
  each submodule of the repository, checked out at its commit, is read.
- Two builds of one commit from a clean tree are byte-identical, stamp
  included. Two builds of different commits differ in the stamp row, and
  in nothing else that the commit does not change.
- No verdict key, projection or code identity hash reads the row, so a new
  commit reruns no test that it would not rerun today. A test of the stamp
  builds a program in a temporary git repository and runs it.
- whilp/tools, after the next pin, drops the lock, the copy and the `sed`
  from bin/build and passes `--stamp`; kit/version.tl reads [`Store.stamp()`]
  and keeps `unstamped` for its own nil case; kit/build_info.tl goes away.
- Todo build-bom-names-project-in-embedded-rows can read the same row to
  name a program's version.

[`embed.database`]: ../../internal/build/embed.tl
[`Git.open`]: ../../cosmic/git.tl
[`Repo:commit_info`]: ../../cosmic/git.tl
[`Repo:head`]: ../../cosmic/git.tl
[`Repo:status`]: ../../cosmic/git.tl
[`Store.meta`]: ../../cosmic/store.tl
[`Store.own_database`]: ../../cosmic/store.tl
[`Store.stamp()`]: ../../cosmic/store.tl
[`Store.stamp`]: ../../cosmic/store.tl
