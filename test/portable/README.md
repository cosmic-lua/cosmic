# Portable artifact fixtures

## Layout

`tool.tl` provides subcommands for writing fixture artifacts, extracting
manifest entries, corrupting core ranges, and related operations. Run it as
`cosmic test/portable/tool.tl SUBCOMMAND ARGS...`. `init.tl` ([`test.portable`]) is
the reusable v2 artifact reader and writer-input helper used by `tool.tl` and
the [`internal/build/artifact.tl`] fixtures.

Product assembly, transport validation, the cross-language format contract,
launcher construction and regression, runtime construction and regression,
self-rebuild, and identity assertions are defined in `ci/fixtures`. The pinned
CI helpers in `ci` assemble and run them in isolated fixture
projects.

## What each one covers

The driver's `format_test.tl` is the cross-language format check: the
production Teal writer makes a prefix from `build.zig`'s generated records and
real cores, and the production C decoder (`format_test.c`, linked against
[`core/portable.c`]) validates it before a battery of focused malformed-field
mutations is tried against it.

The driver's `launcher_setup.tl` compiles one native contract payload per generated
target and writes one launcher fixture containing both a release prefix and
a test prefix with synchronization hooks compiled in, each stored raw and
stored compressed beside the target's decoder stub (`launcher.packed-*`), and
test prefixes whose stub is a script that fails or writes the wrong bytes
(`launcher.stub-*`). `launcher_test.tl`
is the focused integration coverage for the production portable shell
launcher: cache leaf policy (mode, ownership, symlinks), repair of a
corrupted or malformed cached core, concurrent-publisher and
interruption races, caller descriptor preservation, descriptor exhaustion,
and payload exit/signal propagation. The generated launcher uses POSIX
shell builtins plus `uname`, `stat`, `id`, `mkdir`, `chmod`, `mktemp`, `dd`,
`head`, `ln`, `rm`, and either `sha256sum` or `shasum`. The directory
containing the cache leaf is the user's trust boundary; the launcher
rejects a linked leaf, an unexpected owner or mode, and unexpected entries,
a warm launch whose entry startup has stamped runs no child process, and
startup checks the leaf's and the entry's modes; any other stats the cached
core and hashes it unless startup's verified stamp still holds for it. `COSMIC_PORTABLE_CACHE` is the public cache setting; the
remaining `COSMIC_PORTABLE_*` fields are a reserved launcher-to-core
contract that startup requires complete, adopts, and clears before Lua
runs. `launcher_packed_test.tl` covers the second stage that decodes a
compressed core with the stub: a damaged stub, frame or stored range, a stub
that fails or writes the wrong bytes, a read-only cache, races, a signal and a
kill during decoding. The launcher also
needs no utility for it beyond those above.

The driver's `product_setup.tl` makes the per-host provenance bundle
from a booted tree: it copies portable Cosmic, extracts its exact prefix and
manifest (`tool.tl product-extract`), and uses those same local portable bytes
to build the `hello` and `second` standalone fixtures. The bundle also carries
every generated release target's raw core and decoder stub; extraction checks
that each stored core occurs exactly once, at its manifest range, in Cosmic and
both applications, and decodes to its raw core, and that each stub is the one
built. `product_test.tl` verifies every recorded transported hash, exact prefix
reuse, the selected manifest range's stored digest, the raw core it decodes to,
and both applications; on the macOS host it also sends the raw core and the
stub to strict `codesign` verification (a compressed range is no Mach-O). Normal CI runs these checks in independent x86
Linux, ARM Linux, ARM macOS, and Alpine x86 Linux producers. The provenance
join, in ci.yml's `ci` job, compares the exact `cosmic` bytes each producer
of the run attests it ran: the three Linux ones, and macOS's in the daily or a
manual run of main.

The driver's `runtime_setup.tl` assembles the runtime fixture
directory (`COSMIC_FIXTURE_RUNTIME`) from a booted checkout's prebuilt cores,
portable writer, and portable database, which [`RuntimeSetup.build`] takes as
arguments: it writes the
`runtime.release`/`.old`/`.new`/`.basis`/`.missing`/`.sanitized`/
`.incompatible` complete artifacts and one `runtime.corrupt-<target>` file
per generated target, each with its retained-prefix hash and length
derived alongside it. The fixture-hook cores it copies in
(`portable-fixture/core/<target>/cosmic-core`) contain a deterministic FIFO
pause after descriptor validation and before SQLite opens the main
database; ordinary release cores contain neither the hook code nor its
environment names. It also derives a fourth, launcher-unreachable sanitized
manifest entry that binds the real host sanitized core, and copies
`probe.tl`, `runtime_test.tl`, and `hello_main.tl` alongside the
generated `targets.tsv` for the fixtures that follow it.

`runtime_test.tl` covers real Cosmic cores end to end against the
runtime's host-independent projection: the nine-phase startup-diagnostic
sequence; logical-path and occupied-descriptor reuse across absolute,
`cwd`-relative, `PATH`, and symlink launches; full `COSMIC_PORTABLE_*`
environment scrubbing; rejection of standard, equal, and unrepresentable
private descriptor fields and of a differing executing core; a warm cache
staying usable when a nonselected core range is corrupt while a cold launch
still rejects a corrupt selected range while extracting it; and three
atomic races at the FIFO pause -- replace, unlink, and a pre-open mismatched
replacement that must be rejected rather than falling back to "no tree to
boot". Atomic replacement and unlink at that pause prove both VFS and the
trusted [`internal.build.artifact`] prefix capability keep reading the retained
artifact descriptor; writing that same inode in place remains unsupported
and is deliberately not presented as safe. It finishes with informational
cold/warm entry-timing observations that set no threshold.

`identity_test.tl` exercises the production retained-artifact route.
`test_identity_primary` builds two portable applications from the retained
prefix (`COSMIC_FIXTURE_RUNTIME`), checks logical executable paths, prefix
reuse, suffix-only application edits, one shared cache entry,
unlink-and-rename-while-building races, and rejection of a corrupt
nonselected core before an application is published. It also uses one work
database successively with real release and sanitized cores, a changed
runtime basis, an unchanged repeat, a spoofed project database, and a
missing-runtime-identity refusal: changed runtime contexts run, while
unchanged and application-only contexts stand. It finishes by snapshotting
the finished project under the shared process `TMPDIR` and restoring that
snapshot fresh (`check_transported`) -- mirroring
a cross-host CI artifact hand-off, transported here by copy rather than
upload -- and proves the transported project keeps its application database
content and produces byte-identical, executable application output. A full
CI run (merge queue, main, or a manual run) runs this complete identity
proof independently on every native host.
Mutable developer state remains local to one runner; cross-platform support
is established by executing and attesting the same immutable product bytes
in all supported platform environments.

`self_rebuild_test.tl` archives a fresh `git archive HEAD` tree per case
(`COSMIC_FIXTURE_ROOT`) and places the fixture-only runtime
(`COSMIC_FIXTURE_RUNTIME`) as its tool, in the build directory its
[`internal/build/paths.tl`] names. Each child selects only
`embed_test.tl`, so unrelated tests remain untouched and cannot run. It uses
the same fixture-only startup pause to
rename and unlink the artifact after descriptor adoption. In each case a
deterministic Teal edit causes exactly one database-only rebuild and
re-entry at the same logical portable path, with the exact re-entered argv
and an ordinary environment value checked on arrival. The rebuilt file keeps
the retained prefix and cache entry count, and its bytes change. A subsequent
core input edit ([`core/startup.h`]) is refused, under `COSMIC_AUTO_BOOT=0`,
with the named `bin/zig build boot` remedy and touches neither the artifact
nor the cache. Three further cases -- an edited [`vendor/lua/PIN`], an
edited [`lang/check/init.tl`] and an edited [`internal/build/launcher.tl`] -- are refused
outright, before [`test.run`] or the artifact is ever reached. A last,
dependency-free case exercises the prefix comparison itself: an exact match, a
too-short program, and a single mutated byte.

The pinned CI driver owns full-suite execution, retained output, working
database snapshots, delayed boundaries, and artifact immutability checks.
In a full run every leg builds the portable product from a fresh
tracked-source export and runs its regressions on it; the portable suite
runs on `alpine-x86_64` (musl/BusyBox, in its job container), on
`linux-x86_64` too outside the merge queue, and on every leg of the
scheduled and a manual run (`COSMIC_CI_PORTABLE_SUITE` in ci.yml). Its isolated project and
command contracts are documented in `ci`.

[`core/portable.c`]: ../../core/portable.c
[`core/startup.h`]: ../../core/startup.h
[`internal.build.artifact`]: ../../internal/build/artifact.tl
[`internal/build/artifact.tl`]: ../../internal/build/artifact.tl
[`internal/build/launcher.tl`]: ../../internal/build/launcher.tl
[`internal/build/paths.tl`]: ../../internal/build/paths.tl
[`lang/check/init.tl`]: ../../lang/check/init.tl
[`RuntimeSetup.build`]: ../../ci/runtime_setup.tl
[`test.portable`]: init.tl
[`test.run`]: ../../internal/build/test.tl
[`vendor/lua/PIN`]: ../../vendor/lua/PIN
