# portable runtime implementation

<!-- policy: env = { "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD", "COSMIC_PORTABLE_CORE_SHA256" }, profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } -->

Cosmic ships one file that starts on every supported host. An ordinary release
artifact contains a POSIX shell launcher, three release cores stored zstd
compressed, the decoder stub that restores each, a core for wasm, a manifest, a SQLite database,
a digest and a fixed trailer. A checked artifact adds one configuration-2 core for its
build host, stored raw. This guide follows those bytes from
the build graph to a running program. [The design](../../design.md) defines the
format and trust rules; this guide explains where the implementation enforces
them.

The implementation passes control through four narrow stages:

1. Zig builds the native cores and Teal boot assembles the portable artifact.
2. The shell launcher selects and caches one core without reading the database.
3. C startup validates the artifact and retains its descriptors before Lua runs.
4. The immutable SQLite VFS exposes the validated database to the module store.

Each handoff limits what the next stage must trust. The build graph produces raw
inputs. Teal assembles the format. C checks the shell's selection against the
artifact. SQLite reads only the validated database range.

## build the raw inputs

[`build.zig`](../../../build.zig) owns native compilation. Its `cores` step builds
the same C sources for `x86_64-linux-musl`, `aarch64-linux-musl`, and
`aarch64-macos`, and a small static decoder stub for each of them
(`core/<target>/cosmic-unzstd`, from [`core/unzstd.c`]) at the architecture's
baseline CPU. It builds the core for wasm too ([`internal/build/wasm.zig`]), which
no launcher starts and so has no stub: `cosmic build --arch wasi-wasm32` writes
a program from it. It also writes `targets.tsv` in the build directory, and
`cores.tsv`, the same records and the one for wasm. Each record gives a stable
numeric identity, configuration, target name, and `uname` pair.

The generated records are the authority shared by Zig, the artifact writer,
the launcher, and tests. A release build requires all three release records.
The `sanitized` step adds one configuration-2 core for the build host. That
checked core is a test artifact, not a shipped target.

The `boot` step runs the new host core in bridge mode. It loads the bridge,
[`core/bridge.lua`], and the vendored Teal compiler from the staged tree, then calls
[`internal.build.boot`](../../../internal/build/boot.tl). This is the path that works when no older
Cosmic executable exists.

## separate working and shipped state

Boot opens the build directory's `build.db` through [`internal.build.work`](../../../internal/build/work.tl). This is a
mutable working database. It holds staged source, parsed forms, compiled
modules, test verdicts, coverage, and recent build records. Raw cores remain
files under the build directory's `core/`; they are never database rows.

[`internal.build.importer`](../../../internal/build/importer.tl) derives generated modules and
compiles the staged tree. [`internal.build.writer`](../../../internal/build/writer.tl) projects the
result into the build directory's `cosmic.db`, a fresh host-neutral database. The projection has a
smaller schema, deterministic insertion order, natural keys, and no working
history. In cosmic's own tree, the database the tool carries is
`carried.db`, which [`writer.carried`] derives from the projection by leaving
out the tree's own tests and examples, and every row about one, and every
docs, uses and examples row but the public standard library's.

The writer hashes the planned modules, declarations, build identities, main
module, and format name. It stores that signature inside the projection. A
later write skips work only when the file at the output path carries the same
signature. A side record in `build.db` cannot make a replaced output look
current.

[`cosmic.store`](../../../cosmic/store.tl) exposes these identities: each
attached database is searched first, then the running binary's own, which
carries the `meta` of the projection it was built from. This example runs
with the guide:

```teal
local Store = require("cosmic.store")

assert(Store.meta("writer") ~= nil)
assert(Store.meta("runtime_basis") ~= nil)
print("projection identities: present")
```

```output
projection identities: present
```

The database stays host-neutral. The selected system and core identity come
from the validated manifest. `runtime_basis` comes from the projection and
covers the Lua and Teal pins and patches. Together they prevent a test verdict
from one runtime context from standing in another.

## write the portable layout

[`internal.build.artifact`](../../../internal/build/artifact.tl) parses `cores.tsv`, reads each raw
core, and renders launcher arms with
[`internal.build.launcher`](../../../internal/build/launcher.tl). A release writes each core as one
zstd frame ([`Compress.encode`]) beside the decoder stub built for its target. It
aligns every stored range, hashes the exact bytes, and writes one fixed-size
manifest entry per range. An entry has a kind (a core, or the stub of a
target's core) and a codec (raw or zstd). It names the stored bytes by offset,
length and digest, and the core they decode to by length and digest: the
core's length and digest are its identity everywhere else, the cache entry's
name among them. Unused manifest space is zero. A host-only boot, the checked
core and a `cosmic build --host` program store their cores raw.

[`artifact.program`] appends a projected database, a digest and a fixed trailer to
the shared prefix:

The regions appear in this order; their sizes are not to scale:

| Region | Role |
| --- | --- |
| Shell launcher | Select a generated target and prepare a verified core. |
| Aligned stored ranges | Hold each core's stored bytes (a zstd frame, or the raw core) and its decoder stub. |
| 4 KiB manifest | Bind identities to stored offsets, lengths and digests, and to the cores they decode to. |
| SQLite database | Hold the host-neutral module projection. |
| SHA-256 digest | Name every byte ahead of it, so that damage to any part is found. |
| Fixed trailer | Locate the manifest and database and bind the file size. |

Manifest and trailer offsets are relative to the whole file. Integer range
checks happen before addition. Stored ranges cannot overlap. Identities (target,
configuration and kind) must be unique, and a compressed core needs a stub of
its target, but for the one for wasm. Artifacts of versions 1 and 2, written by releases before this
format, are refused by name: `artifact format version 2; this release reads version 3`.
The database must begin with the SQLite header.
[`core/portable.c`](../../../core/portable.c) checks these rules again before the
runtime trusts a range.

No start reads the digest. A start checks the core it runs against the manifest,
and a hash of the whole file would cost more than the start does. So a program
runs with damage to its database or to another system's core, and nothing says so.
[`artifact.intact`] checks the digest for the verbs that copy a file or list what it
holds: `cosmic pack` and `cosmic bom <file>` refuse a damaged one, with its
name and `the file is damaged: its bytes do not match the digest it carries`. The
digest finds damage, not intent: whoever can change the file can write its
digest too.

The running build receives a private capability for its validated artifact.
[`internal.build.artifact.trusted_prefix`] reads the reusable prefix through that
capability and never reopens the executable pathname. This tested example
observes the prefix's shell header and manifest marker:

```teal
local artifact = require("internal.build.artifact")

local prefix = assert(artifact.trusted_prefix())
assert(prefix:sub(1, 10) == "#!/bin/sh\n")
assert(prefix:find("CosmicM1", 1, true) ~= nil)
print("retained portable prefix: valid")
```

```output
retained portable prefix: valid
```

The stronger retention guarantee comes from
[`core/store.c`](../../../core/store.c), which rehashes every manifest stored range,
core or stub, against its stored digest before returning retained prefix
bytes. `runtime_test.tl` and `self_rebuild_test.tl` exercise that guarantee
across rename, unlink, replacement, and database-only rebuilds.

## select and cache one core

The generated shell in [`internal.build.launcher`](../../../internal/build/launcher.tl) maps
the OS and machine (`/proc/sys/kernel`'s `ostype` and `arch`, or
`uname -sm`) to a generated release record. It reads no CPU flags: a CPU
older than the core's build (x86-64-v3, or Armv8.2-A with dot-product and
half-precision floats) stops the core with SIGILL. It opens the artifact
before changing the cache. The cache parent is the user's trust boundary.

A warm start runs no child process. Where the cache leaf is the default one
under HOME (`$HOME/.cache/cosmic/cores`, or `$HOME/Library/Caches/cosmic/cores`
on macOS; `XDG_CACHE_HOME=$HOME/.cache` names it too), it and the entry are
this user's, the leaf has the sticky bit, neither is a symbolic link, and
startup's verified stamp stands beside an entry no newer than it, the shell
execs the core at once: on Linux the file it opened, through
`/proc/self/fd`, and on macOS, whose kernel refuses that, the entry by name.
In a sticky leaf no one else can rename or remove this user's entry. A leaf
named any other way may be another user's to write, and another user who can
write a leaf can add a hard link to a file this user owns there, which no
builtin can see, so such a leaf always takes the full path. The launcher makes
the leaf sticky (`mkdir -m 1700`), and gives the bit to a default leaf that
lacks it. Startup then
checks what the shell's builtins cannot see: the leaf is this user's (or
root's) and no group or others can write it, and the entry is owned so
and is mode 0500. A leaf that fails is refused; an entry that fails is
removed with its stamp, so the next launch extracts it again. Any other
start takes the full path: it validates the cache leaf's kind, owner,
mode, and contents, and repairs what it can.

On a cold start, the launcher copies the selected manifest range to a private
temporary file, verifies its SHA-256 digest (which a short copy fails too),
sets its mode, and publishes it atomically. It then tells startup, with
`COSMIC_PORTABLE_CORE_HASHED=1`, that it hashed the entry it hands over, so
startup does not hash it again; startup takes that word only with the
launcher's descriptors, never on a start by path. A symlink, unexpected entry, wrong owner or mode, or
short core is repaired, or stops the launch when the cache is read-only.

Startup dates the entry's stamp at most once a day, so the stamp says when the
core was last started. `cosmic test` removes a core whose stamp is thirty
days old and that no process runs
([`internal.build.launcher_cores`](../../../internal/build/launcher_cores.tl)).

A compressed core takes a second stage first. The launcher cuts the target's
decoder stub out of the artifact descriptor it holds, before anything else reads
it, into a private `.stub.*` file; checks its digest; sets mode 0500
and runs it as `stub <descriptor> <offset> <stored length> <length>`, its
output going to the staging file of the core. The stub ([`core/unzstd.c`])
reads the range with `pread`, accepts one zstd frame that names its size and
checksum, and writes nothing until the whole frame has been decoded and
verified. The launcher
reads its exit status (no pipeline hides it), removes the stub, and checks the
staged core's digest as for a raw one. A stub that fails, writes
the wrong bytes or cannot run (a `noexec` cache, which it names) stops the
launch, and a signal removes the stub as it does any staged file (the shell
holds its trap while the stub runs, so the signal takes effect when the stub
returns).

A warm core is hashed until it has been verified and left alone: once startup
has hashed an entry and a second has passed since the entry last changed,
startup writes `.verified-<entry>` beside it, recording the entry's size,
inode, and modification and change seconds. While the entry still matches its
stamp, neither the launcher nor startup hashes it. Any write to the entry moves
its times, so the stamp no longer holds for a damaged core, and the entry
is newer than its stamp. The launcher's warm start runs only an entry no
newer than its stamp, so the full path hashes a damaged one before it
runs and repairs it. A write that sets the old modification time back, or lands in
the second the stamp was written where the shell's `test` compares whole
seconds (BusyBox, and bash 3.2, macOS's `/bin/sh`), still reaches the warm start:
startup hashes the entry, removes it and its stamp, and exits 2 with
`cache entry <entry> digest differs from the manifest; removed it: run
again to extract it`, and the next start extracts it again.

A warm start with a verified stamp runs no utility: the OS and machine come
from `/proc/sys/kernel` on Linux and from bash's `OSTYPE` and `HOSTTYPE` on
an Apple silicon Mac, and the checks are the shell's own `test`. Elsewhere it
runs `uname`, and a leaf that does not start warm runs one `stat` for both the
cache leaf and the entry. Neither hashes anything, and the umask changes only in the
child that creates the cache leaf.

On supported hosts the launcher also checks whether the verified cache entry
is executable before invoking the shell's `exec` builtin, so a noexec cache
gets a stable portable diagnostic. The final `exec` failure remains a backstop
for other denials; the preflight does not claim to predict every `execve`
failure.

The launcher reserves two unused descriptors: one for the complete artifact
and one for the selected core. It passes their numbers, the selected identity,
ranges, and digests in a bounded `COSMIC_PORTABLE_*` environment.
`COSMIC_PORTABLE_CACHE` is the only public setting in that namespace.

The launcher executes the core as `<core> --artifact <artifact> <args...>`.
With the private contract in its environment, the core also takes
`--artifact=<artifact>` as one argument, since a `#!` line hands its
interpreter one argument at most: a script whose first line is
`#!<core> --artifact=<artifact>`, started with the contract in its environment
and its descriptors open, runs as the launcher would run it. Either way the
runtime's own arguments begin with the artifact path. Without the contract the
joined form is not taken, so a host program's first argument stays its own.

The kernel reads only the start of a `#!` line, `#!` and ` --artifact=`
included: 255 bytes on Linux since 5.1, 127 before. A cut interpreter path
fails to execute, but a cut argument is passed on short and the program still
runs, so startup refuses a joined path that does not name the file the
artifact descriptor holds. The interpreter path ends at the first space, so a
core at a path with one cannot be named this way; a link to the core or the
artifact at a short path can.

## validate before Lua starts

[`core/startup.c`](../../../core/startup.c) consumes the private launch contract.
It rejects a missing, partial, or malformed field, then clears the private
environment names before Lua runs. The manifest decoder separately rejects
duplicate target and configuration identities.

Startup decodes the trailer and complete manifest from the retained artifact
descriptor. It proves that the selected entry matches the core compiled for
this process. It hashes the retained core descriptor, unless a stamp that
holds or the launcher's word says it was hashed, and compares its device and
inode with the executing image. The shell's choice is a request, not
authority.

Startup keeps the artifact descriptor for the process lifetime. Rename,
unlink, or atomic replacement of the logical pathname cannot change the bytes
used by this process. Editing the same inode in place is unsupported. Failures
name the violated contract, close adopted descriptors, and exit before the
module store opens.

A running program can start itself again without its launcher.
[`Proc.relaunch`] describes the exact process: the physical core it is running,
`--artifact` with its logical path, its retained artifact descriptor and a new
descriptor on its core, and the private contract naming both, filled from the
manifest entry startup already validated. The child's startup checks that
contract like any other, so a relaunch cannot land on a different core: a
checked build relaunches as a checked build, and `cosmic test` workers run
under the runtime identity their verdicts are recorded for.

Lua never reads through the retained artifact descriptor: every binding that
takes a descriptor refuses it ([`core/check.h`]'s `cosmic_checkfd`), as does an
open that reaches it through `/proc/<pid>/fd` or `/dev/fd`, and `spawn` hands
it on only as its child's artifact descriptor, as [`Proc.relaunch`] does, and
only from a process that may still run its own core.

## expose one immutable database

[`core/vfs.c`](../../../core/vfs.c) registers a small SQLite virtual file system.
Its only main file is the validated database range on the retained artifact
descriptor. Reads outside that range fail. The logical executable path is an
opaque SQLite key; the VFS never reopens it. The first open consumes the
registration, so no later connection reaches the range, raw SQL's `ATTACH`
naming the path through the VFS included.

SQLite opens the range read-only with `immutable=1`. The runtime creates no
journal beside the artifact. [`core/store.c`](../../../core/store.c) installs the
database as the last module source and derives runtime metadata from validated
startup context plus the projection's `runtime_basis`.

This immutable shipped database is distinct from the build directory's `build.db`. The latter is
ordinary mutable developer state and can have SQLite journals. Investigation
of delayed cold-journal materialization for that working database remains a
follow-up. It has no established cause or fix, and does not change the
portable artifact's immutable database contract.

## run a core against a database of its own

A program is a core plus a database. The portable artifact and the host
program carry the database in their own file; the split form keeps it apart.
A bare native core started as `core --database <path> [program args]` opens
the file at `<path>` as the program's database and runs the module its `main`
meta row names, with the arguments that follow the path. The option is taken
only as the first argument, and only by a bare core: a launcher's private
environment is read first, and a host program's own first argument stays its
own. A bare core has no program arguments of its own but `--boot`, so nothing
else claims it.

There is no manifest, launcher or artifact descriptor. [`core/main.c`](../../../core/main.c)
opens the path once, checks that it is a regular file, and has SQLite read that
descriptor, whole and immutable, through [`core/vfs.c`](../../../core/vfs.c):
SQLite never opens the path again, so a path swapped after the check reaches
nothing. It installs the database in the store's last
slot, so reserved names and the `main` meta row resolve from it exactly as
they do from an embedded database. `require` finds that database's modules
alone, [`Store.databases()`] holds it alone, [`Store.requires`] reads it, and
[`Store.attach`] still searches a new database ahead of it.

The bytecode of an attached database, or of a module [`Store.seal`] is given as
`extra`, is loaded as it is found: nothing checks it, and Lua has no bytecode
verifier. So each takes `unchecked_bytecode = true`
(`Store.attach(path, { unchecked_bytecode = true })`) and raises naming the
option without it, and a project build refuses an attach without that literal
option, a seal with `extra`, and either function read as a value (an alias, a
table field, an argument), as it refuses `package`. That gate holds a program
the checker reads; it is not a boundary against code that is not checked, which
can call the public functions itself.
The gate covers loading into the program itself: a database run as its own
sandboxed process is the user's choice to launch.

The runtime's identity is the database's `meta` rows and the core hashing
itself. The writer records the digest of the core the database is for in
`core_sha256` (the core's sha256 in hex, as `Store.meta("host_image")` names
it for a running core). Startup hashes the core it is, compares the two, and
refuses a mismatch, so a database never runs on another core. `host_image` is
that digest, `runtime` is made of it and the database's `runtime_basis` as
for a portable artifact, `runtime_context` is `database-v1`, and `artifact` is
the database's absolute path, links resolved.

Every refusal exits 2 with `cosmic: --database <path>: <reason>` and falls
back to nothing: a path that cannot be opened, that is not a regular file, a
file SQLite does not read as a database, a database with no `main` row, one
that records no `core_sha256` or a malformed one, and one written for another
core.

[`Proc.relaunch`] from such a process is the core, `--database` and the
database's absolute path, with no environment and no descriptors to hand on,
so a child started from it by [`Child.start`] runs on the same database. The
retained descriptor of a split start is its core, which every binding that
takes a descriptor refuses as it does a portable artifact's.

The database must not change while the core runs: `immutable=1` tells SQLite
never to look at the file again, so a rewrite in place gives stale or corrupt
pages. Replace the file by renaming a new one over it instead. `core_sha256`
is a compatibility check, not authentication: anyone who can write the
database can write the digest too, and a database the user names is trusted
as an artifact the user chooses to run is, raw bindings included.

Nothing in the process protects the database file: it is an ordinary file the
program may read like any other, by design, since its modules are the
program's own. What confines it is the sandbox's, which a policy names
separately; the core only reads it.

## build a project with the same prefix

`cosmic build` ([`cmd/cosmic/build.tl`](../../../cmd/cosmic/build.tl)) calls
[`internal.build.embed`](../../../internal/build/embed.tl). It stages and
compiles the project into its build directory's `cosmic.db`. The projection copies
needed standard-library modules, then adds project modules, files, and a main
entry.

The output database contains no raw cores. [`embed.tree`] obtains the exact
retained prefix and calls [`artifact.program`] for each application. Applications
built together share launcher, core, and manifest bytes while their database
suffixes differ. Output appears only after the complete database and program
are written. A library tree with no `cmd/<name>/main.tl` produces no executable.

`cosmic build --host` writes a host program instead: the running core's exact
bytes at the start of the file, zero-filled to the core alignment, one manifest
entry naming that core at offset 0, the database, the digest, and a trailer whose magic is
`CosmicH1`. The kernel executes it directly. At startup the core finds its own
trailer through its executable, checks the same structure the portable decoder
does, and opens the database range; no launcher, cache, or private environment
is involved. It hashes its own core only when something asks for the runtime
identity that digest is part of, and reports none if the manifest names another
digest: the kernel ran these bytes, so a check at startup would prove nothing a
changed image could not also claim. A host program runs only where its core
does, and cannot supply the portable prefix, so `cosmic build` from one writes
host programs only (`--host`), and refuses to write a portable one, unless it
keeps a prefix (`cosmic pack`, below).

`cosmic pack` moves a program between the two layouts. `--without launcher`
writes a host program that keeps one more range, the portable prefix less its
own core's stored range: the manifest's second entry, of kind 3 (kept), raw,
right behind the core's padding, with the manifest after it. Startup checks
that range's place and padding and never reads it. `--with launcher` puts the
host core back into that prefix, compressed again at the release level where
the kept manifest stores it compressed, checks the frame against the kept
digest, and appends the database and a portable trailer: the portable
program it was made from, byte for byte. Where the frame differs (another
zstd), it lays the prefix out again from its parts, a program of the same
cores. `--without <system>` puts a placeholder ([`artifact.placeholder`]) in
that core's place, as a host-only boot does, since startup needs an entry for
every release target. `cosmic build` from such a host program makes portable programs of the kept
prefix, its host core put back and every range checked against its digest
([`artifact.portable_prefix`]).

## rebuild without replacing cores

Running a Teal file, `cosmic test`, and the verbs `fix`, `docs`, `uses`,
`todos`, `bom`, `pack` and `help` compare fingerprints in cosmic's own tree through
[`internal.build.reboot`](../../../internal/build/reboot.tl) before going on. A Teal-only change can
reuse the validated prefix. The rebuild projects a new database, combines it
with that prefix, atomically replaces the logical artifact, and re-executes the
original arguments and environment once.

The logical artifact is the path returned by [`Proc.executable()`]. Running a
copy outside the checkout rewrites that copy; it does not redirect the rebuild
to the tree's own tool in its build directory. A read-only logical path
therefore fails. Rename and unlink remain supported because the running
process reads the retained descriptor.

A marker rejects a second rebuild loop. A core-input change cannot reuse the
prefix, so the tool runs `bin/zig build boot` itself and re-enters the command
(or, under `COSMIC_AUTO_BOOT=0`, exits 3 with the instruction to). This keeps a
database-only rebuild fast without claiming old native code matches new C,
Zig, or vendor inputs. Retained-descriptor access also lets a database-only
rebuild finish after the starting artifact is renamed or unlinked.

`bin/zig build boot -Dboot-cores=all` writes the portable artifact above, every
release core behind the launcher, each compressed beside its decoder stub, which
is what CI verifies and what a release is. A bare `bin/zig build boot` builds
the host's core alone and writes the same layout with a placeholder where each
other core goes: a script that says the tool was booted for its host alone and
exits 1 ([`artifact.placeholder`]), an entry of the manifest like any, so the
core accepts it (it requires a core for every target) and runs as it does from
any artifact. It runs every verb the same, and a rebuild reuses its prefix, so
it stays what it is, and a boot it starts is a bare one when its prefix holds a
placeholder ([`artifact.host_only`]) and `-Dboot-cores=all` when not. What needs
another target's core does not get a placeholder's. `cosmic build` of a portable
program, which would run on this host alone and say nothing of it (`--host` is
all such a tool writes), runs `bin/zig build boot -Dboot-cores=all` in the
checkout the tool was built from and re-enters the command on the tool of every
core that boot wrote ([`reboot.every_core_into`]); where the tool does not boot
(`COSMIC_AUTO_BOOT=0`, a copy outside its checkout's build directory, another
run holding the checkout) it refuses and names that boot. The tests of a
portable program declare `all_cores` and are skipped, saying so.

## test identity and transport

[`internal.build.test`](../../../internal/build/test.tl) keys a verdict by what the test declares,
before it runs ([`internal/build/declared_key.tl`](../../../internal/build/declared_key.tl)): its
import closure, the inputs its [`Test.policy`] names and their contents and
values, the core and runtime identity, and the host. Sandboxed, where the
kernel allows it, a worker sees only those inputs, so a test that reads what it
does not declare fails rather than standing on a verdict; a test that reaches
the network beyond loopback has no key and runs every time. An unchanged application database cannot hide a
changed core or runtime basis. Verdict and coverage history live only in
`build.db` and are bounded.

The fixtures under [`internal/ci/fixtures`](../../../internal/ci/fixtures/), run by the pinned CI
driver in isolated projects (see [`ci`](../../../internal/ci/)'s own README), with
`format_test.c` and the helpers under [`test/portable`](../../../test/portable/),
divide the runtime contract into observable boundaries:

- `format_test.tl` and `format_test.c` reject malformed lengths, offsets,
  identities, kinds, codecs, overlap, padding, versions, and database headers.
- `launcher_test.tl` covers cache policy, digest failures, descriptor
  pressure, signals, and publication races.
- `launcher_packed_test.tl` runs compressed payloads through the second
  stage: a damaged stub or frame, a stub that fails or writes the wrong
  bytes, a read-only cache, races, signals and a kill during decoding.
- `unzstd_test.tl` runs the decoder stub on its own.
- `runtime_test.tl` covers retained descriptors, replacement and unlink,
  immutable database reads, and mismatch rejection.
- `self_rebuild_test.tl` proves one re-entry, exact prefix reuse, and
  core-change refusal.
- `identity_test.tl` moves one working database through release and
  checked contexts and proves which verdicts run or stand.
- the pinned CI driver ([`internal/ci/orchestration.tl`]) snapshots the raw working
  database as each suite ends. Integrity checks use
  disposable copies, so inspection cannot recover or alter captured bytes.

[`.github/workflows/ci.yml`](../../../.github/workflows/ci.yml) builds and tests
the release product independently on Linux x86-64, Linux ARM64, macOS ARM64, and
Alpine x86-64 -- the last running as a job container on an Ubuntu runner,
building and testing natively on musl/BusyBox like every other leg. A
train on Linux x86-64, and every leg of the daily or a manual run of
main, runs the runtime fixtures, identity proof, and
delayed database boundaries, and a job of its own on the Linux x86-64 leg's
host runs the checked core's suite beside them. Each producer records the
product hash before and after execution; the provenance join requires every
uploaded `cosmic` file (three, or four with macOS's) to match those
attestations and each other.

These lanes express the support rule: a target exists only when Zig builds it,
its native runner executes the suite, and the portable boundary tests pass.

## trust boundaries and limits

- Generated target records authorize identities. Host strings alone do not.
- The cache parent belongs to the user. The cache leaf is checked every start.
- C validates the shell handoff against retained bytes and compiled identity.
- A retained descriptor, not a pathname, identifies the running artifact.
- The VFS exposes only the validated database range and never writes it.
- The working database is mutable local state. It never ships.
- Atomic replacement after adoption is supported. In-place mutation is not.
- Release artifacts select configuration 1. Checked artifacts select their
  single configuration-2 host entry and exist for tests.

These divisions keep failures local. The shell can refuse an unsafe cache
without parsing SQLite. Startup can reject a forged handoff without trusting
the shell. SQLite can read an immutable range without knowing the portable
format. The build can replace a database suffix without rebuilding native
cores.

## check the contract from inside

The contract above is observable from any program the artifact runs, so
the guide checks it here rather than only in shell fixtures. Every
identity key comes from the validated startup context, the artifact
path is the one the launcher was given, and none of the private launcher
names survive into the environment:

```teal
local Env = require("cosmic.env")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")

assert(Store.meta("host") ~= nil and Store.meta("host") ~= "", "host")
assert(Store.meta("host_image") ~= nil and Store.meta("host_image") ~= "", "host_image")
assert(Store.meta("runtime") ~= nil and Store.meta("runtime") ~= "", "runtime")
assert(Store.meta("runtime_basis") ~= nil and Store.meta("runtime_basis") ~= "", "runtime_basis")
assert(Store.meta("runtime_context") == "portable-v1")
assert(Store.meta("artifact") == assert(Proc.executable()))
for _, name in ipairs({ "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD",
                        "COSMIC_PORTABLE_CORE_SHA256" }) do
  assert(Env.get(name) == nil, name .. " escaped startup")
end
print("identity: from the validated artifact")
```

```output
identity: from the validated artifact
```

The manifest entry selected for this host names exactly the bytes this
process runs. `host_image` is the digest of the running core, so the
core entry carrying that digest is the selected one, and decoding its range
back out of the artifact file (a zstd frame, for a release) gives the same
digest:

```teal
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local fixture = require("test.portable")

local path = assert(Proc.executable())
local artifact = assert(fixture.read(path))
local running = assert(Store.meta("host_image"))
local selected: fixture.Entry? = nil
for _, entry in ipairs(artifact.entries) do
  if entry.kind == 1 and Codec.hex(entry.digest) == running then
    assert(selected == nil, "two manifest entries carry the running digest")
    selected = entry
  end
end
assert(selected ~= nil, "no manifest entry carries the running digest")
local bytes = assert(Fs.read(path))
local stored = bytes:sub(selected.offset + 1, selected.offset + selected.stored_length)
assert(Hash.hex_sha256(stored) == Codec.hex(selected.stored_digest))
local core = assert(fixture.core_of(artifact, selected))
assert(#core == selected.length and Hash.hex_sha256(core) == running)
print("manifest: names the running core")
```

```output
manifest: names the running core
```

[`artifact.host_only`]: ../../../internal/build/artifact.tl
[`artifact.intact`]: ../../../internal/build/artifact.tl
[`artifact.placeholder`]: ../../../internal/build/artifact.tl
[`artifact.portable_prefix`]: ../../../internal/build/artifact.tl
[`artifact.program`]: ../../../internal/build/artifact.tl
[`Child.start`]: ../../../cosmic/child/init.tl
[`Compress.encode`]: ../../../cosmic/compress.tl
[`core/bridge.lua`]: ../../../core/bridge.lua
[`core/check.h`]: ../../../core/check.h
[`core/unzstd.c`]: ../../../core/unzstd.c
[`embed.tree`]: ../../../internal/build/embed.tl
[`internal.build.artifact.trusted_prefix`]: ../../../internal/build/artifact.tl
[`internal/build/wasm.zig`]: ../../../internal/build/wasm.zig
[`internal/ci/orchestration.tl`]: ../../../internal/ci/orchestration.tl
[`Proc.executable()`]: ../../../cosmic/proc.tl
[`Proc.relaunch`]: ../../../cosmic/proc.tl
[`reboot.every_core_into`]: ../../../internal/build/reboot.tl
[`Store.attach`]: ../../../cosmic/store.tl
[`Store.databases()`]: ../../../cosmic/store.tl
[`Store.requires`]: ../../../cosmic/store.tl
[`Store.seal`]: ../../../cosmic/store.tl
[`Test.policy`]: ../../../cosmic/test.tl
[`writer.carried`]: ../../../internal/build/writer.tl
