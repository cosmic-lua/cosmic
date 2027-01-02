# Portable artifact fixtures

## Layout

`tool.tl` provides subcommands for writing fixture artifacts, extracting
manifest entries, corrupting core ranges, and related operations. Run it
as `cosmic test/portable/tool.tl SUBCOMMAND ARGS...`. `init.tl`
([`test.portable`]) is the reusable artifact reader and writer-input
helper for `tool.tl` and the [`internal/build/artifact.tl`] fixtures.

`internal/ci/fixtures` defines product assembly, transport validation,
the cross-language format contract, launcher construction and
regression, runtime construction and regression, self-rebuild, and
identity assertions. The pinned CI helpers in `internal/ci` assemble and
run them in isolated fixture projects.

## What each one covers

The driver's `format_test.tl` runs the cross-language format check. The
production Teal writer builds a prefix from `build.zig`'s generated
records and real cores. The production C decoder (`format_test.c`,
linked against [`core/portable.c`]) validates that prefix, and then the
test runs focused malformed-field mutations against it.

The driver's `launcher_setup.tl` compiles one native contract payload
per generated target and writes one launcher fixture. That fixture
contains a release prefix and a test prefix with synchronization hooks
compiled in. Each prefix is stored both raw and compressed beside the
target's decoder stub (`launcher.packed-*`). It also writes test
prefixes whose stub is a script that fails or writes the wrong bytes
(`launcher.stub-*`). `launcher_test.tl` tests the production portable
shell launcher. It covers cache leaf policy (mode, ownership, symlinks),
repair of a corrupted or malformed cached core, concurrent-publisher and
interruption races, caller descriptor preservation, descriptor
exhaustion, and payload exit and signal propagation. The generated
launcher uses POSIX shell builtins plus `uname`, `stat`, `id`, `mkdir`,
`chmod`, `mktemp`, `dd`, `head`, `ln`, `rm`, and either `sha256sum` or
`shasum`. The directory containing the cache leaf is the user's trust
boundary. The launcher rejects a linked leaf, an unexpected owner or
mode, and unexpected entries. A warm launch whose entry startup has
stamped runs no child process, and startup checks the leaf's and the
entry's modes. Any other launch stats the cached core and hashes it
unless startup's verified stamp still holds for it.
`COSMIC_PORTABLE_CACHE` is the public cache setting. The remaining
`COSMIC_PORTABLE_*` fields are a reserved launcher-to-core contract that
startup requires to be complete, adopts, and clears before Lua runs.
`launcher_packed_test.tl` covers the second stage, which decodes a
compressed core with the stub. It tests a damaged stub, frame, or stored
range, a stub that fails or writes the wrong bytes, a read-only cache,
races, and a signal or kill during decoding. This stage needs no utility
beyond the ones listed above.

The driver's `product_setup.tl` builds the per-host provenance bundle
from a booted tree. It copies portable Cosmic, extracts its exact prefix
and manifest (`tool.tl product-extract`), and uses those same local
portable bytes to build the `hello` and `second` standalone fixtures.
The bundle also carries every generated release target's raw core and
decoder stub. Extraction checks that each stored core occurs exactly once,
at its manifest range, in Cosmic and both applications, and decodes to its
raw core. It also checks that each stub matches the built stub.
`product_test.tl` verifies every recorded transported hash, exact prefix
reuse, the selected manifest range's stored digest, the decoded raw
core, and both applications. On the macOS host, it also runs strict
`codesign` verification on the raw core and the stub (a compressed range
is not a Mach-O). Normal CI runs these checks in independent x86 Linux,
ARM Linux, ARM macOS, and Alpine x86 Linux producers. The provenance
join in ci.yml's `ci` job compares the exact `cosmic` bytes that each
producer attests it ran: the three Linux producers, and macOS in the
daily or a manual run of main.

The driver's `runtime_setup.tl` assembles the runtime fixture directory
(`COSMIC_FIXTURE_RUNTIME`) from a booted checkout's prebuilt cores,
portable writer, and portable database, passed as arguments to
[`RuntimeSetup.build`]. It writes the complete artifacts
`runtime.release`/`.old`/`.new`/`.basis`/`.missing`/`.sanitized`/`.incompatible`
and one `runtime.corrupt-<target>` file per generated target, deriving
each file's retained-prefix hash and length alongside it. The
fixture-hook cores it copies in
(`portable-fixture/core/<target>/cosmic-core`) contain a deterministic
FIFO pause after descriptor validation and before SQLite opens the main
database. Ordinary release cores contain neither the hook code nor its
environment names. It also derives a fourth, launcher-unreachable
sanitized manifest entry that binds the real host sanitized core, and
copies `probe.tl`, `runtime_test.tl`, and `hello_main.tl` alongside the
generated `targets.tsv` for the fixtures that follow.

`runtime_test.tl` tests real Cosmic cores end to end against the
runtime's host-independent projection. It covers:

- the nine-phase startup-diagnostic sequence
- logical-path and occupied-descriptor reuse across absolute,
  `cwd`-relative, `PATH`, and symlink launches
- full `COSMIC_PORTABLE_*` environment scrubbing
- rejection of standard, equal, and unrepresentable private descriptor
  fields, and of a differing executing core
- a warm cache staying usable when a nonselected core range is corrupt,
  while a cold launch still rejects a corrupt selected range during
  extraction
- three atomic races at the FIFO pause: replace, unlink, and a pre-open
  mismatched replacement that fails instead of falling back to "no tree
  to boot"

Atomic replacement and unlink at that pause prove that both VFS and the
trusted [`internal.build.artifact`] prefix capability keep reading the
retained artifact descriptor. Writing that same inode in place remains
unsupported and is not presented as safe. The test finishes with
informational cold and warm entry-timing observations that set no
threshold.

`identity_test.tl` exercises the production retained-artifact route.
`test_identity_primary` builds two portable applications from the
retained prefix (`COSMIC_FIXTURE_RUNTIME`). It checks logical executable
paths, prefix reuse, suffix-only application edits, one shared cache
entry, unlink-and-rename-while-building races, and rejection of a
corrupt nonselected core before publishing an application. It also
reuses one work database across real release and sanitized cores, a
changed runtime basis, an unchanged repeat, a spoofed project database,
and a missing-runtime-identity refusal. Changed runtime contexts run,
while unchanged and application-only contexts stand. It finishes by
snapshotting the finished project under the shared process `TMPDIR` and
restoring that snapshot fresh (`check_transported`). This mirrors a
cross-host CI artifact hand-off, transported by copy rather than upload,
and proves that the transported project keeps its application database
content and produces byte-identical, executable application output. A
full CI run executes this complete identity proof independently on every
native host. Mutable developer state remains local to one runner.
Running and attesting the same immutable product bytes in all supported
platform environments establishes cross-platform support.

`self_rebuild_test.tl` archives a fresh `git archive HEAD` tree per case
(`COSMIC_FIXTURE_ROOT`) and places the fixture-only runtime
(`COSMIC_FIXTURE_RUNTIME`) as its tool in the build directory that
[`internal/build/paths.tl`] names. The tree holds only the test a case
runs (`embed_test.tl`), because the tool carries none and a rebuild
would compile every test. It uses the same fixture-only startup pause to
rename and unlink the artifact after descriptor adoption. In each case,
a deterministic Teal edit causes exactly one database-only rebuild and
re-entry
at the same logical portable path, checking the exact re-entered argv
and an ordinary environment value on arrival. The rebuilt file keeps the
retained prefix and cache entry count, while its bytes change. Under
`COSMIC_AUTO_BOOT=0`, the tool refuses a later core input edit
([`core/startup.h`]) with the `bin/zig build boot` remedy and touches
neither the artifact nor the cache. It also refuses three more cases
before reaching [`test.run`] or the artifact: an edited
[`vendor/lua/PIN`], an edited [`lang/check/init.tl`], and an edited
[`internal/build/launcher.tl`]. A final dependency-free case tests the
prefix comparison itself with an exact match, a too-short program, and a
single mutated byte.

The pinned CI driver owns full-suite execution, retained output, working
database snapshots, delayed boundaries, and artifact immutability
checks. Every full leg (scheduled and manual runs) builds the portable
product from a fresh tracked-source export and runs its regressions on
it. Every full Linux leg also runs the portable suite on it, as macOS
does in Sunday's run. A pull request, a train, and pushes to main do
not run the portable suite. `internal/ci` documents its isolated project
and command contracts.

[`core/portable.c`]: ../../core/portable.c
[`core/startup.h`]: ../../core/startup.h
[`internal.build.artifact`]: ../../internal/build/artifact.tl
[`internal/build/artifact.tl`]: ../../internal/build/artifact.tl
[`internal/build/launcher.tl`]: ../../internal/build/launcher.tl
[`internal/build/paths.tl`]: ../../internal/build/paths.tl
[`lang/check/init.tl`]: ../../lang/check/init.tl
[`RuntimeSetup.build`]: ../../internal/ci/runtime_setup.tl
[`test.portable`]: init.tl
[`test.run`]: ../../internal/build/test.tl
[`vendor/lua/PIN`]: ../../vendor/lua/PIN
