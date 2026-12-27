# cosmic

this document specifies the design. a part marked "intended" is not
built yet. everything else is built.

cosmic is a runtime for building correct, self-contained command-line
software. one file holds the language runtime, the compiler and type
checker, the formatter, the test runner, the standard library, and
the documentation. it works offline on Linux and macOS. programs
written for it ship the same way: one executable, built by cosmic,
that carries everything it needs.

the language is Teal, typed Lua. the runtime is Lua 5.5 in a C core.
the store is SQLite.

## promises

1. **no silent bugs.** types never lie. every fallible signature
   admits failure, and the checker has no escape hatch. untrusted
   data enters through a declared shape. documented behavior is
   verified behavior: every example in a doc runs. the parsers that
   face untrusted input are fuzzed.
2. **efficiency.** a builder with only the binary, human or agent,
   completes real work with less friction than on Python, Node, or
   Go. the measure is a fresh agent given the binary and nothing
   else, journaling what slowed it down.
3. **self-sufficiency.** everything needed and nothing to install.
   the same binary builds executables for every supported target,
   offline.

## principles

stated once, applied everywhere. a proposal that violates one of
these argues with the principle, not with the reviewer.

1. **size yields to consistent behavior across targets and to
   performance.** a bigger binary is paid once per download. a
   behavior that differs by OS is paid on every run, and so is a hot
   path left slow to save bytes. intended: growth is named in the size
   report, never silent.
2. **position is the manifest.** `*_test.tl` is a test, `cmd/<name>/`
   is a binary, and the root is the module root. whether a file can
   be reached from outside its own directory is a question of
   position, not of its name. a directory's own entry file is the
   one path outside code may import. every sibling beside it is
   reachable only from within that directory. there is no list to
   maintain, and none to go stale.
3. **honest returns.** `(T) | (nil, Failure)` for a value, `(true) |
   (nil, Failure)` for an effect, two slots and nothing in a third. a
   nil first value is the failure, so `e!` takes either, and `false`
   is a value.
   a [`cosmic.failure`] keeps the words, the path where there is one,
   the errno where a system call failed, and a `kind` (`other`,
   `system`, `parse`, `library`, `timeout`, `cancelled`, `mismatch`, `closed`), so a caller
   acts on the cause and never matches the words. a call that asks
   whether something is there returns that as a value ([`Fs.status`]'s
   `exists`, [`Store.holds`]), not as a failure. the stdlib moves to this
   shape a module at a time; a module not yet moved returns `T?,
   string` and `boolean, string`, which the checks on callers hold as
   well. intended: one operation is one function, with no twin beside
   it that raises or that returns a classified record
   ([`Proc.find`]'s failure carries the errno a shell's 126 and 127
   tell apart). the raw binding table [`cosmic.sys`] is
   the one exception to the two slots: its C calls add the errno in a
   third slot. a stand-in that a module stores into that table in a
   binding's place returns as the binding does. every other Teal
   function over the table folds its values back to two. a function a
   module exports returns one value, a failure pair, or a record. it
   never returns a bare tuple, whose later slots a caller drops as
   quietly as a reason. a throw or exit carries a trailing reason and
   is exceptional by construction.
4. **no escape hatch in the type layer.** casts are foreclosed.
   `any` lives only where untrusted data enters, and a shape validator
   turns it into a record.
5. **the least tree that keeps its promises.** a module exists when
   the tier order pulls it and it earns its place.
6. **status comes from running the check, never from a version
   number.** enforcement is a property of the host. intended: anything
   that can be half-enforced reports per section as `full`,
   `degraded`, or `skipped`. the report is what a conformance cell
   observed, not what an ABI probe returned.
7. **pinned bootstrap seeds; offline builds once cached.** source
   inputs are in the repository. a fresh clone acquires the cosmic
   release and the zig tarball that their pins name. it verifies their
   digests and caches them. the build needs no network once both are
   present.
8. **docs are always right.** a disagreement between doc and code is
   fixed in the code. every example runs or says why not. tests
   run because they are defined. a gate's verdict is its exit code. an
   error-site hint beats a gotcha doc, and a gotcha doc beats guide
   prose.
9. **obviously simple, correct, and essential.** a reader sees it,
   never derives it. a line of code proves itself on sight, and a
   sentence of prose is believed on the first read. something that is
   merely true but needs tracing to trust has not met the bar, in
   code or in prose. it is a thing to rewrite, not to comment further.

## targets

Linux on x86_64 and aarch64, statically linked against musl. macOS
on aarch64 against libSystem. libSystem cannot be linked statically,
but it is always present, so the one-file property holds on both.
Windows runs the Linux binary under WSL2. Intel Macs are not a target.
Apple has named macOS 26 the last release for them, and no runner can
test them without Rosetta.

The x86_64 core is built for x86-64-v3. So the CPU needs AVX2, FMA,
BMI1 and BMI2, F16C, LZCNT and MOVBE, and the kernel must enable AVX
state. That is Intel Haswell (2013) or AMD Excavator (2015) or newer
mainstream cores. It is not Atom-class or AVX-less Pentium and Celeron
parts, which are still sold without AVX2. It buys wide vectors and
fused multiply-add in the numeric kernels, the vector search above
all. It needs no runtime dispatch, and leaves one core and one set of
bytes to verify. On an older CPU the core dies with SIGILL. The
launcher does not read the CPU's flags: that would cost every start,
to name what only a CPU from before 2013 lacks.

The aarch64 Linux core is built for Armv8.2-A with the dot-product and
half-precision floating-point extensions. It also takes what Armv8.1-A
brought: LSE atomics, rounding doubling multiply-add and CRC32. The CPU
needs all of them. That is Arm Cortex-A55 and A75 (2017) or newer, and
Neoverse N1 and newer (AWS Graviton2 and later, Ampere Altra, the Arm
runners GitHub hosts). It is also the Raspberry Pi 5 (Cortex-A76). It
is not Cortex-A53, A57, A72 or A73. So it is not the Raspberry Pi 3
and 4, AWS Graviton1 or other boards from before 2017. It buys `sdot`
for the integer kernels, native half-precision arithmetic and
single-instruction atomics, with no runtime dispatch. The model is the
generic Armv8 one with those features added. So the code is not
scheduled for one chip, and the optional cryptographic extensions stay
off. An older CPU stops the core with SIGILL, as on x86_64. The
aarch64 macOS core stays at Apple M1, the oldest Apple silicon Mac.
The host tools the build runs stay at each architecture's baseline.
Their bytes key the build's caches across runners.

every release binary carries the core for all three targets, so any
host builds any target offline with nothing fetched. each core is
stored as one zstd frame beside a small decoder stub for its target,
about 40% of the raw size. the POSIX launcher selects one by `uname`.
it extracts and verifies the core, and decodes the frame with the stub
on a cold start. it retains the artifact descriptor and executes a
cached copy of the raw core. a program `cosmic build` writes has the
same portable prefix and its own database suffix. `cosmic build
--host` writes the running core itself instead, with the program's
database appended. that program starts with no launcher, and runs
only where that core does. `cosmic pack` takes the launcher out of a
portable program, keeping the other cores beside the host one, and
puts it back, byte for byte.

a target exists when three things hold. zig links it. a CI lane runs
its full suite on it. intended: the sandbox conformance matrix runs on
it. nothing ships that nothing has run. a BSD that meets the three is
a target. the syscall table and launcher are POSIX, so the work is the
lane, not another executable format writer.

## the stack

```
kernel                               Linux; macOS
  libc                               musl, static, from the zig pin (Linux)
                                     libSystem (macOS)
    malloc                           mimalloc, vendored, patched (Linux)
    lua 5.5                          vendored, patched (patch/)
    sqlite3, its ext/misc functions  vendored, patched (patch/)
    wuffs                            vendored, patched (patch/)
    aws-lc                           vendored, patched (patch/)
    zstd, sha1dc                     vendored pristine
    regex                            the core's own C, a Pike VM
    syscall table                    C, one function per syscall
  cosmic binary
    modules in a sqlite database     the only module source
    teal compiler + checker          the tree's own source, seeded by the pinned release
    cosmic.* stdlib in teal          typed wrappers, honest returns
    docs                             rows in the same database
    Mozilla's CA roots               DER rows, once for every core
    three system cores, one for wasm  manifest ranges before the database
```

### toolchain

the host language is C. Lua, SQLite, and the small libraries are the
C they ship as. one pinned zig is the compiler and the build for the
C core. `zig cc` cross-compiles all three targets from a Linux lane.
`build.zig` owns the C build graph: release and checked cores, the two
links that embed the coverage map, fixture programs, installation and
the boot bridge. [`internal/build/vendor_libs.zig`]
holds the vendored libraries' source lists, flags and targets.

A fourth core is for WebAssembly: wasm32-wasi with wasm exceptions. Every
portable program carries it, compressed, beside the other three, but no
launcher starts it: `cosmic build --arch wasi-wasm32` and `cosmic pack`
write a wasm module of it with the program's database in its memory
([`internal/build/wasm_program.tl`]). It leaves out the C that needs a
socket, a terminal or the kernel's sandbox, and
in [`core/wasm/system.c`] a call of it fails with `ENOSYS`. [`internal/build/wasm.zig`]
says what it leaves out and which flags it needs. Its cryptography is
AWS-LC's portable C, written to take no branch or index from a secret;
an engine that compiles wasm promises no such thing of the code it
makes, so its timing is held to less there than in a native core.

In a page nothing may block, so the wasm core's main function runs in a
coroutine and a wait leaves it. `cosmic_wasm_start` and `cosmic_wasm_resume`
return -1 while the program waits, and the host reads what it waits for from
the record `cosmic_wasm_waiting` ([`core/wasm/entry.c`]). [`cosmic.poll`] can so
wait in the main function and in its own tasks; in another coroutine, or
under a call of C, it raises. A host with none of this calls `_start`, where
a wait blocks. [`core/wasm/host.mjs`] is the host for a web worker and for Node. A
program opens a stream by the path `/dev/url/` and a URL (a WebSocket is
built in), and [`cosmic.net`] and [`cosmic.http`] open one, `tcp:<host>:<port>`
or `tls:<host>:<port>`, where they would dial: the page says where it leads,
and the TLS is the page's. For `tls:` there is `fetched` of
[`core/wasm/worker_http.mjs`], which has `fetch` make the request, in a
page and at Cloudflare. A browser hides where a redirect leads, so in a page it
follows one to find out, and the program then goes there by its own rules. A
request with a key or a body that is led elsewhere fails. [`Net.listen`] opens
`listen:<host>:<port>:<backlog>`, a port of a loopback that the programs of one
host share: they reach it by `tcp:` and a loopback address, and the page by the
host's `connect`, so a web server runs there unchanged. Its connections know no
peer's port or user, and close both directions or neither. `PrivateFiles` keeps files in the browser's private storage.
`SharedFiles` puts the databases among them in shared memory, with their locks, for programs in several workers.
A tree of files that is one database there, as on any other system, is [`cosmic.volume`]. A mounted volume takes the
place of the file functions of `cosmic.sys` for its paths ([`internal/cosmic/volume_calls.tl`]), so that every module
above them reads and writes it, and with none mounted those functions are the core's own.
SQLite makes its file calls in C, so a mounted volume gives it a VFS that asks the same functions ([`core/volume_vfs.c`]):
a database can be a file of a volume, with SQLite's locks taken on a file of the system beside the volume's own. A program
that [`cosmic.child`] starts mounts its parent's volumes before its main module runs, from a variable of its environment.
A program can also answer for the files of a directory itself ([`cosmic.directory`]). They are mounted as a volume's are
([`internal/cosmic/mounted_files.tl`]), and each call asks the program that serves on a connection of its own
([`internal/cosmic/served_files.tl`]): a unix socket, or in a page a port of the loopback. A stream is that connection's
descriptor itself, so a wait on it is a wait of the system, and its server sees a reader end.
A large program need not come whole before it starts: `cosmic pack --page`
lays its database out in parts, what a start loads first
([`internal/build/page_parts.tl`]), and `PartedBytes` loads each part when
SQLite reads a page of it. The order comes from the program's own import graph
and not from a run, so nothing runs a program to pack it.

A page can also offer a file whose bytes it makes when a program asks
(`Host.offer`). To open it opens a stream, and an open, a read or a write
pauses the program inside that call until the page answers, in any coroutine
and under C, by JSPI (`WebAssembly.Suspending`). The whole program stands
still meanwhile, its tasks too, and a shell hears no Ctrl-C, so a page must answer soon. A browser without
JSPI has `Host.PAUSES` false, and its page offers no such file.
`Host.offer_numbers` puts a directory with such a file for each port, which
it does not list, as each opening of one is a connection.

That host has processes too. A program asks it for one by the files under
`/dev/process/` ([`core/wasm/process.c`]), so a host with none answers
`ENOSYS` and the module needs no import of its own. A child is another
instance of the core in the same worker, on another cosmic database, and it
shares its parent's files, pipes and locks. Only one runs at a time: a
child runs while the others wait, so nothing stops one that computes. With the
option `workers`, in a page whose headers keep it apart from others, each has a
worker of its own instead: it makes its calls of the host by shared memory, for
which its thread stands still, so all go on at once, a page offers its files in
any browser, and a signal ends one that computes. A call that the host answers
at once takes some 3 µs, as each looks for the other's word for a moment before
its thread sleeps, and a program reads its own database with none. The worker of
one that ended runs the next. A signal
ends one that waits, or wakes one that guards against it ([`cosmic/signal.tl`]), but
for one that runs elsewhere, which it ends. A sleep in C, as SQLite's for a lock, pauses the program by JSPI, so that the lock's holder runs;
without JSPI, or in a program that a page starts by itself (js/core.js), it lets no other run. As one that computes stops all, the page may run
a child elsewhere (the host's `away`): the desktop gives each program of a
shell, and each that an agent starts, a web worker and a copy of the files
of its own, and can end it as it computes. The host joins its standard
streams, its status and its policy to those of the start. A pipe
takes 64 MB that nobody has read, then refuses more. A
file has the mode it was given, as Linux keeps one for root, and nobody is
held to it but a start, which needs a mode that lets it. A start with other credentials or a terminal is
refused.

A start with a policy is held to it by the host, since each file, stream,
program and signal is a call of the host's ([`cosmic/sandbox/page.tl`], and
`Policy` in host.mjs). What starts from a held program has its policies too, and
a call needs the leave of each. The host holds `path` grants of `rwxc`,
`at_most`, `connect`, and `fork` and `fattr` of `calls`; the start refuses a
policy with anything it cannot hold, as `isolate`, `limits` and `credential`. A
file is held by its real path, not by its inode as on Linux. A name in
`connect` is held as the program gives it, and where it leads is the page's, so
a held program reaches a host only by a scheme that the page marks `direct`:
one that follows no redirect. All programs of a host run the same core, whose
memory is their own: a policy bounds what a program reaches, not the time and
the memory it takes.

`cosmic test` runs there with the same worker. A test that needs what no
page has, as a socket, a named pipe or a signal it watches, is skipped and
says which: either a probe finds it absent before the test starts, or the
test fails after a call that answered `ENOSYS`, and the worker reports the
call and what the test said ([`internal/build/test_worker.tl`]). A call that
cosmic goes on without, as `copy_file_range`, counts only where the test's
failure says that the call is absent.

`PrivateFiles` holds a pool of files that are open from the start, because
the browser opens one only asynchronously and SQLite cannot wait. A log makes
a change of several names one step, so a closed tab or a loss of power leaves
the old state or the new. Each block is sealed with
XChaCha20-Poly1305 and bound to its pool, file and place. What this does not
hide or notice: how many files there are and how long, an older copy of a
file or of a part put back, and a file cut short. Other code of the same origin is trusted.
[`core/wasm/host_check.mjs`] stops it at random points and checks what is left.
[`core/wasm/page_check.mjs`] runs a page of `cosmic pack --page` in Safari, Firefox and Chrome:
cosmic checks and runs a program there, whose files are kept over a reload.

The same host runs a web server as a Worker at Cloudflare
([`core/wasm/worker.mjs`]). One Durable Object holds the program and gives it
each request at the port it listens at. The program's files under `/data` are
rows of the object's own SQLite. What the program writes waits in memory until
the program waits or something it says goes out, and then goes in place in one
transaction. So an answer never tells of what is not kept, a stop at any moment
leaves the files as they were at one, and a sync costs nothing. An object that nobody asks is
dropped from memory, with no signal, and costs nothing until the next request
starts it: so the host sets no timer for a wait that has no end. No clock moves
there while the thread is held, so a sleep under a call of C is over at once.
With `COPIES` as `near` there is an object for each Cloudflare location that a
request comes in at, made near it, and `/data` is in memory. A program in the
Worker itself would start anew too often: a start takes more than the 10 ms of
CPU that the free plan gives a request.
A D1 database or a KV namespace that the Worker is given is answered at
`https://stores.internal` ([`core/wasm/worker_stores.mjs`]) in the words of
Cloudflare's own API, so [`cosmic.cloudflare.d1`] and [`cosmic.cloudflare.kv`]
are the same in a Worker and on a server. Each start has a new key for it, so
an address that a visitor has the program fetch reaches no store.
A deploy ([`cosmic.cloudflare`]) keeps no record of what it put there: a record can be lost or
wrong, and two people have two. It asks Cloudflare each time, finds a store by
its name, and leaves on each Worker a tag with its app and on each version the
hash of its content. So it changes only what differs, sees what somebody changed
or took back by hand, and never touches a Worker that is not the app's. It deletes nothing unless a line names it.
None of this needs JSPI. [`core/wasm/worker_check.mjs`] runs it in Cloudflare's
own runtime, and stops that while it answers.

zig's bundled musl is the libc on Linux, and its libSystem stubs are
the link target on macOS. the zig pin is therefore the libc pin. a
file names the zig version and the sha256 of each host's tarball.
[`bin/zig`] hands off to [`internal/build/zig.tl`]. the pinned bootstrap
cosmic runs that file standalone to fetch zig into a cache, verify it,
and exec it. the fetch is [`internal/build/zig_fetch.tl`]'s, run standalone in
turn on a cache miss. so what downloads and unpacks stays out of the
import closure of internal/build/zig.tl, which the C checks require. the fetch
tries this project's own copy of the release first, then
ziglang.org, retrying in rounds. the sha256 is what is trusted, so
either will do.
`build.zig` compares `builtin.zig_version` against the pin at
comptime and refuses any other version by name. the `.zon` manifest's
minimum-version field is not enforced for a root package, and nothing
relies on it. CI runs the same script, so the pinned bytes are the
only zig anything runs.

the three shipped images are built ReleaseFast with `.strip = true`.
that is what makes a build byte-identical across build paths, on ELF
and Mach-O alike. debug info carries the absolute path, and a
content-derived Mach-O UUID follows it.

every lane builds one more core for its own host, in ReleaseSafe with
`sanitize_c = .full`. that is undefined-behavior checking with a
message and a trace rather than a bare trap. this checked core is
built for the host's shipped target, not the host's own libc: static
musl on Linux and libSystem on macOS. so the checks run over the libc
that ships, and its floats are the release core's. (a glibc host's
libm chose FMA variants by the processor, and rounded a last bit
apart.) every runner of an architecture builds its checked core for
the same target, whichever libc the runner has. its bytes still carry
the path it was built at (below). glibc's headers would have added
null-argument and `_FORTIFY_SOURCE` checks, which musl's lack. a
`TODO:` above the checked core in `build.zig` for each says how a
header the checked build force-includes would recover them.

`bin/zig build sanitized` stages the tree as a boot does, on the host's
release core. the checked core then assembles the tool that embeds it, the
build directory's `sanitized/bin/cosmic`, beside the release cores a
boot would carry: the host's alone, or every one under
`-Dboot-cores=all`, which CI passes. the scheduled
runs, a manual run and main's push build that checked artifact on every platform
leg, and verify its embedded core bytes. a train does both on
linux-x86_64 alone. the `checked` job on linux-x86_64's host runs the
test suite on the checked core under a 2100-second limit, with full
undefined-behavior checking and coverage collection enabled: whole on the
scheduled runs and a manual one, one share of four on a train that leaves the
core's build alone ([`internal/ci/train_suites.tl`]), and not on main's push. main's
weekly run and a manual one with `every_test` run
every test. the others run only the tests whose sandboxed verdict does
not stand from an earlier run ([`internal/ci/orchestration.tl`]'s
`stands`).

`bin/zig build sanitized -Daddress-sanitizer=<runtime>` builds the checked
core with AddressSanitizer too, on x86_64 Linux. zig ships no runtime for
it, so the core links clang's, and glibc with it. the weekly fuzz run
uses that core, and no release takes a byte from it
([0005](decisions/0005-memory-safety-lane.md)). intended: a `cosmic-debug` asset,
the sanitized build, is published beside the release. it waits for a
way to distribute one fat, cross-platform debug build. being unstripped, it
is then built at one fixed path on every runner, so no runner's path
is in its bytes.

the C layer is POSIX plus a declared platform seam. there is no
signalfd, inotify, epoll, or procfs outside modules guarded as
Linux-only.

### the line between C and Teal

the core is a syscall table plus a few vendored libraries. anything
with a policy in it is Teal, stored once in the database and shared
by every target.

native, per target:

- the Lua VM and SQLite.
- AWS-LC, which serves TLS and also hashing, HMAC, authenticated
  encryption, X25519, ML-KEM, big-integer arithmetic, and Ed25519,
  P-256 ECDSA, RSA and ML-DSA signatures.
- sha1dc for SHA-1 with collision detection, as git names objects.
- Wuffs to read deflate, zlib, xz, bzip2, PNG, JPEG, GIF and WebP and
  to hash CRC-32. its C is generated from a language whose compiler proves that
  no index leaves its bounds. it has no encoders.
- the core's own compressors: deflate ([`core/deflate.c`]), which writes
  zlib, gzip, zip and PNG, xz ([`core/xz.c`]) and bzip2
  ([`core/bzip2.c`]).
- zstd both ways.
- mimalloc as the Linux cores' malloc: zig's libc malloc keeps every
  page it has used, and mimalloc returns freed pages to the kernel.
- the core's own regex engine ([`cosmic.regex`]).
- scrypt, its own C, for passwords ([`cosmic.password`]).
- the syscall table, the database VFS and the entry.

measured stripped on x86_64 musl: Lua 360 KB, SQLite with the flags
below 1.1 MB, FTS5 another 222 KB. Lua and SQLite
together in one static binary take 1.4 MB. three carried cores were
on the order of 6 MB per shipped binary with Mbed TLS, before any
Teal. AWS-LC adds 2 to 3 MB to each core
([`doc/performance/aws-lc.md`]).
intended: the size report carries that per component.

the syscall table is one C function per syscall, with the same
signature on Linux and macOS. it is written by hand in one strict
shape in an annotated header, and each entry names its arity. there
are two headers in the same grammar:

- [`core/syscalls.h`] for the public table, [`cosmic.sys`].
- [`core/process.h`] for the raw process table,
  [`internal.cosmic.process`]: the calls that start, feed and reap a
  child, hold a process to a sandbox, watch signals, look up accounts
  and relaunch. only cosmic's own tree may require it. in the standard library,
  [`cosmic.child`], [`cosmic.proc`], [`cosmic.poll`], [`cosmic.signal`],
  [`cosmic.sandbox`] and [`cosmic.http.h1`] do. in internal/build, what
  starts, holds or runs a test's worker does, with
  [`internal/build/compile_fanout.tl`]. so do tests, their fixtures and
  their fakes.

the annotation grammar is LuaCATS: `---@param`, `---@return`,
`---@class`, `---@field`. the cosmopolitan fork's `definitions.lua`
proved that grammar on this exact job. the Teal declaration and the
doc row for each function are generated from its header when the core
first runs over the tree. the generator refuses, by name, a function
whose annotation is incomplete. it also refuses one whose parameter
count disagrees with the arity, or whose returns are not one value or
the fallible three. so a binding cannot exist without its type, and
the C surface cannot grow without a diff in one of those headers. the
tables the modules are opened with are filled from those same
entries. each is an X-macro that [`core/syscalls.c`] expands again,
so there is no second list to drift from them.

argument-shape errors raise. runtime failures return plain values:
`nil, err, errno` for a value and `false, err, errno` for an effect.
that errno in a third slot belongs to these two tables alone. it is
the one exception to the two slots of honest returns. a Teal function
over a binding reads the errno where it needs one, and returns in two
slots itself. in cosmic's own modules the build refuses a fallible
Teal function that declares a third slot. the one exception is a
stand-in stored into the table itself, which returns as the binding
it replaces.

intended: `posix` is a reserved name of a different kind, not of
privacy but of scope. a module lives under `cosmic.posix.` when its
whole job is exposing a POSIX standard's own vocabulary directly:
names and numeric codes, rather than cosmic's own abstraction over
it. `posix.errno` and `posix.signal` are to be the first two. the
built modules nearest them are [`cosmic.errno`] and [`cosmic.signal`],
which are not under `cosmic.posix.`. a module that
instead builds an abstraction on top of a standard call stays where it
is: `fs` over `open`, `poll` over `poll(2)`.

nothing is borrowed from the libc where semantics are observable:
regex, DNS resolution, anything locale-shaped. musl and libSystem
agree on `open`. they do not agree on `regcomp`'s corners or
`getaddrinfo`'s ordering. the regex engine is the core's own C
(core/regex.c), compiled the same on both OSes ([`cosmic.regex`]). it
is a Pike VM: it runs every pattern in time linear in the text, so an
untrusted pattern cannot make it backtrack for ever. musl's
TRE-derived engine was the plan. it was not taken: it matches POSIX
leftmost-longest, its backreferences backtrack, and it has no named
groups. the core's engine reads RE2's syntax and matches leftmost-first,
as Perl does, without backreferences or lookaround. DNS is a stub
resolver in Teal ([`internal.cosmic.resolver`]), the same on every target, in place of
each libc's `getaddrinfo`. it waits through [`cosmic.poll`], and reads
`/etc/resolv.conf`, `/etc/nsswitch.conf` and `/etc/hosts`. on macOS configd writes that
`resolv.conf` for the default resolver, so a server a VPN gives for one
domain alone is not asked. a lookup that names its own servers reads
none of that but the hosts file: the sandbox's network relay asks the servers its
starter read once, so neither its policy nor its Seatbelt profile
grants the rest ([`internal.cosmic.relay_start`]).

Teal by default: filesystem policy (walk, find, atomic write), child
processes above spawn and wait, sandbox policy over raw enforcement
syscalls, URL, SSE, tar, the zip directory, and the whole artifact
build. C only when two things hold. a benchmark on a real scenario
says the Teal is too slow, and a fuzzed, vendorable C implementation
exists.

- DNS and HTTP are Teal, over [`cosmic.net`].
- JSON is read by the core's own reader, written in Wuffs
  ([`core/jsontape.wuffs`]), on the first half: every program that talks
  to a service parses it. it reads RFC 8259, unless a caller names JSON5
  for the one read, and keeps 64-bit integers exact. it writes tokens on
  a tape of 16 KB, as often as a text fills it, and the core's C makes
  the Lua values, so that no document stands beside them however large
  the text is. it takes about the time that yyjson, a library it
  replaced, took: 0.86 to 1.13 of it, over 13 documents.
  [`core/shortest.c`] finds each float's shortest digits, for JSON and
  for Lua's `tostring`.
- The Protocol Buffers wire format moved to C on both halves. take an
  845-byte message of a hundred fields. a decoder written by hand on the
  Teal reader took 180 µs, and takes 35 µs on the core's. the same
  message written field by field took 75 µs, and takes 25 µs. the bytes
  are read in Wuffs ([`core/protobuf.wuffs`]), for the proof alone, as a
  loop in C is about as fast: it reads inside the bytes, and each length
  it finds fits in them. the core's own C indexes those fields, returns
  each by its number and type ([`cosmic.protobuf`]) and writes, and what
  it writes is held to the bytes the reference implementation writes. A
  varint whose tenth byte holds more than the 64th bit is refused.
- XML is read by the core's own reader, written in Wuffs
  ([`core/xml.wuffs`]), on both halves: the text comes from anywhere, and
  Teal would take a loop over every byte of it. it finds whole tokens. the
  core's own C ([`core/xml.c`]) keeps the open elements and the
  namespaces, and appends the events, all under one `lua_pcall`. it
  replaced expat, a large library whose faults were mostly in document
  types: the reader passes over a document type that names a file, and
  refuses one that holds declarations. so no text can expand, and no
  limit on expansion is needed.
- the tokens of HTML (its tags, text and comments) are found by the
  core's own Wuffs ([`core/tags.wuffs`]), on both halves: a page comes
  from anywhere, and it is read a byte at a time by rules with some 80
  states and 2,125 named characters. every text has tokens, so nothing
  is refused. the tree they make is Teal's to build
  ([`cosmic.html.tree`]), by the HTML standard's own steps, and Teal
  says how the text after a tag is read. its limit is on work, not on
  size or depth: those steps can take time that grows with the square
  of the text, and a real page takes under one step a byte.
  [`cosmic.html.markdown`] writes that tree as Markdown, in Teal: it
  reads no bytes of the page's own syntax, and it escapes every word.
- JSON's fractured layout ([`Json.TextLayout`]) is the core's own C
  on the first half alone, a pass over every byte of a large text.
  written in Teal, the layout took 3.1 s on a 10 MB document, and a
  `text:find('[%[{"%],:}]', i)` loop over the same text took 0.47 s,
  nearly twice the whole layout in C, which takes 0.26 s. Teal that
  does a token's work at each byte reads about 3 MB/s, so measure
  before writing such a pass in Teal. the tree's JSON fuzz tests hold
  the C to its rules ([`cosmic.json`]'s fuzz test runs the layout).
- the lexer's common tokens ([`core/lexer.c`]) are the core's own C on
  the first half alone, for the reason above: names, operators,
  brackets, plain strings, decimal integers and line comments. a whole
  `cosmic check .` lexes each file several times. [`lang.lexer`] reads
  every other token and makes every error. over 1.8 MB of the tree's
  source, lexing took 159 ms in Teal and takes 64 ms. the lexer's fuzz
  test checks that the tokens of both tile any source.
- the Huffman code of HTTP/2 header text is the core's own, written in
  Wuffs ([`core/hpack.wuffs`]), for the reason above and because the
  first half holds too: a peer writes those bytes before it signs in.
  a connection's first 8 header fields took 69 us to read in Teal and
  take 11 us. Teal keeps the header tables and every limit. the Wuffs
  compiler proves each index and each sum in bounds. [`doc/c.md`] says
  how such a file is kept.
- the plain chunks of a chunked HTTP/1.1 body, those that need no
  judgement, are joined by the core's own Wuffs ([`core/chunks.wuffs`]),
  for the same reasons. 64 chunks of 1 KiB took 205 us to read in Teal
  and take 40 us. Teal reads every other chunk, makes every refusal and
  keeps every limit.
- the header lines of an HTTP/1.1 head that need no judgement are read in
  Wuffs too ([`core/fields.wuffs`]), for the proof alone: C read them
  about as fast. Teal reads every other line and makes every refusal.
- git's deltas ([`core/delta.wuffs`]) are applied in Wuffs for the same
  two reasons: a remote's pack holds one for every second object or so,
  and nobody has checked it yet. a delta of a 60 KiB file, in 3,000
  small steps, took 715 us in Teal and takes 42 us; a pack of 25 MB with
  4,100 deltas took 2.5 s to index and takes 1.7 s. Teal keeps the limit
  on a result's size and the walk from a delta to its base.
- DNS messages are read in Wuffs ([`core/dns.wuffs`]): a name server, or
  anyone on the network with multicast DNS, writes them. a response of
  157 bytes with four addresses took 50 us to read in Teal and takes
  11 us; one of 2,784 bytes with 60 took 870 us and takes 114 us. C makes
  the tables, and Teal writes messages.

the benchmark harness, not taste, moves a module across the line in
either direction.

### the lua surface

the global environment holds Lua's pure libraries and nothing that
reaches outside the process: `string`, `table`, `math`, `utf8`,
`coroutine`, and the base functions minus `dofile` and `loadfile`.
`math.floor` and `math.ceil` return an integer or raise: Lua's return a
float where no integer equals the result. `table.sort` with a comparator
sorts a copy and writes it back: a comparator that changes the list is
given only what the list held, and one that raises leaves the list as it
was.
`package` keeps `loaded`, `preload`, and `searchers`, and the one
searcher reads the database. `path`, `cpath`, `loadlib`, and
`searchpath` do not exist. reading or writing one raises an error that
says what to write instead, as the checker refuses it. so does a
`require` of `io`, `os`, or `debug`. `io`, `os`, and `debug` are not
globals.

files, standard streams, environment, time, and processes are
[`cosmic.fs`], [`cosmic.env`], [`cosmic.clock`], [`cosmic.time`], and
[`cosmic.proc`]. all of them are over the syscall table, so the same
call behaves the same on both OSes and the sandbox has one door.
`print` writes through the syscall table, and `fs` writes to a stream
without a newline. [`cosmic.errors`] exposes a traceback for error
reporting. the coverage collector is a C hook behind a private
binding, and `debug` itself is never opened.

a name that is missing raises an error naming the module that replaces
it. reading `io`, `os` or `debug` returns a stand-in table, so
`if os then` is true. the first field used raises, naming the
replacement for that very field, at the site that used it. `cosmic
docs <name>` (`cosmic docs os.exit`) shows the same text.
[`cosmic.removed`] is the one place the map from a removed name to its
replacement lives.

the compiler is the modules of `lang/` and the pipeline that drives
them (below). it reaches outside the pure libraries nowhere: it opens
no file, reads no variable and runs no code it compiles. the checker
resolves the types of a `require` through the declarations of the
tree it is handed. the build supplies them from the staged tree, which
is a build reading its inputs. before the checker exists, at boot, a
short Lua bridge, [`core/bridge.lua`], resolves `require` from the
tree's files. the boot reads the bridge from the tree, as it reads the
seed's compiler.

Lua is built with `LUA_USE_POSIX` on both OSes and no compatibility
defines. so assigning an undeclared global is a compile error, and
nothing can `dlopen`.

the raw C modules behind [`internal.cosmic.store`] and
[`internal.cosmic.sqlite`] have no requireable name for anything
outside them. the searcher hands each to its Teal wrapper,
[`cosmic.store`] and [`cosmic.sqlite`], as the loader's second
argument. it does so only when the wrapper is loaded, trusted, from
the binary's own database. nothing else ever calls `require` and gets
one back. [`internal.cosmic.errors`] is the same shape behind
[`cosmic.errors`]. it is preloaded unconditionally rather than passed
as an argument, since a traceback carries less risk than a raw
database handle.

`internal` is a reserved name. a path under `internal.cosmic.` never
satisfies an ordinary `require`, for any caller. that is stronger than
positional privacy. it is where every raw C binding belongs that is
not itself the public surface, not only these three. the process table
behind [`cosmic.child`] and [`cosmic.proc`] is the same shape. so are
the hash table behind [`cosmic.hash`] and the cipher table behind
[`cosmic.cipher`]. `internal` means not declared or documented for a
program to use. it does not mean unreachable.

Teal modules live there too, as `internal/cosmic/<name>.tl`: the
machinery cosmic's own modules share and a user should not see. They
are ordinary modules, with rows, closures and tests of their own.
`internal.cosmic.<name>` reaches one at runtime by name, like any
module of `cosmic.*`. but they are not documented and are no part of
the public API. each export is still held to be used. Only cosmic's
own `cosmic/`, `internal/build/`, `cmd/`, `test/` and tests may require one. a
project tree's module that requires a Teal one is refused
([`internal.build.positions`]).

A caller that asks `package.searchers` for a raw wrapper by hand is
handed its raw table too. that is no escalation, since that table
reaches nothing its wrapper does not. what keeps a raw call off the
public surface is that nothing names it: no type, no doc row. and
nothing the checker accepts reaches it by accident.

[`internal.cosmic.testing`] is the one exception. its six namespace
calls (`mount`, `umount2`, `pivot_root`, `unshare`, `setns`, `chroot`)
are real in every core, and have no [`cosmic.sys`] wrapper, because the sandbox
tests need them on every core. They grant nothing a program could not
do by starting `mount` or `unshare`. the kernel, and the filter of any
sandbox the caller is in, are what refuse them. Its `hold_waits` is real
too, for [`cosmic.clock.testing`]: it swaps the functions that read a
clock or wait, in the caller's own Lua state alone.

### the database

`require` reads the database and nothing else. a `.tl` on disk is
input to the build, never to the runtime. one database holds:

- **modules**: import path, source hash, Teal source and bytecode,
  kind (module, test, example, main), and the test or example names
  the compile step found. the Lua tl generated on the way stays in
  the working database: nothing that reads a shipped file loads it.
  the bytecode is stored as `string.dump` wrote it, so a start loads
  it without inflating it. the source is stored raw-deflated, as a
  declaration's source is. the core loads the bytecode as it is, in
  its searcher and in [`Store.bytecode`]. it inflates what an older
  build stored deflated, which it tells apart by its first byte. only
  two things read the source, and each inflates it: an uncaught
  error's line, and [`Store.source`] (a checker typing another tree,
  the self-rebuild reading the compiler). every [`cosmic.sqlite`]
  handle knows `inflate(X)`, which reads the source back in a query,
  and `chunk(X)`, which reads the bytecode, however it is stored.
- **stubs**: the tool's alone, one per standard-library module. a stub
  is the module's source with every function body left out, and every
  other token it keeps where it was (internal.build.syntax_stub), raw-deflated. a
  module that returns a record it declares keeps only the statements
  that record's type names. so code and requires that only bodies read
  are left out too. a project's checker reads a module's stub in place
  of its source. that types it the same in a fraction of the time, and
  loads fewer modules. cosmic's own build refuses a stub whose type
  differs from its source's.
- **places**: the tool's alone. it holds where each standard-library
  module declares its types and their members, by dotted symbol, as
  lines and columns of the source `modules` holds
  (internal/build/syntax_places.tl). `cosmic lsp` resolves a go to definition
  of a `cosmic.*` symbol in a project from it, with the module's text
  written below the build directory.
- **members**: the tool's alone. it holds what each standard-library
  module declares its types to have (internal/build/syntax_members.tl), with
  the doc comment of each member. `cosmic lsp` completes the members
  of a `cosmic.*` type in a project from it.
- **docs**: one row per symbol a module declares at its top level. that
  is the module itself, each function, each record, enum or alias,
  every field and value under it, and each documented value. a row
  holds the symbol's kind, its declaration as the source wrote it, and
  where it sits. it also holds its doc comment: the run of comment
  lines directly above it, leaders stripped. every function is here,
  documented or not, so `cosmic docs` can always say where one lives.
  an FTS5 index, `docs_fts`, serves `cosmic docs` when the query is
  words rather than a name. It stems its words (`porter`). it weighs a
  word in a symbol's name above one in its signature, and that above
  one in its prose. a query that no member matches whole falls back to
  the members that carry some of its words.
- **uses**: one row per place a module refers to another module's
  symbol through a top-level require alias (`Fs.read(...)` under
  `local Fs = require("cosmic.fs")`). it is resolved against the name
  the other module returns. `cosmic uses Fs.read` lists them. a
  `require` of the module is a row too, with no symbol, and `cosmic
  uses cosmic.fs` lists those.
- **links**: one row per link in a module's comments that resolves
  ([`internal/build/link_index.tl`]). a row holds what the link names (a
  symbol, a file, or a heading of one) and where it is. A parse keeps
  each link as written. it is resolved as the database is written,
  when every module is known, from the files the build found, never from
  the disk. `cosmic uses` lists links beside the uses, marked `link`,
  and lists them for a file's path too. `cosmic docs` counts them on a
  page.
- **examples**: one row per worked example. an example is a
  `kind = "example"` module's own top-level `function
  Example.<name>()`. it is found the same structural way `docs` finds
  `function Fs.read(...)`. it ships against only the module its file
  name pairs with ([`cosmic/fs_example.tl`] ships against
  [`cosmic.fs`]). A module's examples may be split by topic.
  `<module>_<topic>_example.tl` pairs with the longest module or
  declaration, not a test, that its name less `_example` starts with,
  followed by `_`. so `cosmic/json_yaml_example.tl` ships against
  `cosmic.json`, and `cosmic/jsonx_example.tl` against nothing.
  `<name>` is a free label, not a symbol. which real symbol an example
  is FOR is never decided here, nor at ship time. `cosmic docs
  Fs.read` decides it at read time, over `examples_fts`. that is an
  external-content FTS5 index the same shape as `docs_fts`. an example
  calls the real function it demonstrates, so the symbol's own name is
  already in its code. it is tokenized the same way a query for it is,
  and a phrase match finds it. a boundary check narrows the match
  afterward, since FTS5 splits `_`. otherwise `Fs.hex` would also
  match an example that only ever calls `Fs.hex_sha256`. This is
  looser than a build-time join on purpose. more than one example can
  be FOR one symbol, in whatever order its file declares them. one
  example that calls two functions together serves for both, and
  neither needs to name the other. An example is documentation twice
  over. its own doc comment, read the same way `docs` reads one, says
  what it is for. its body says how: it compiles and runs like any
  other test. that is one assertion mechanism for code, not a second,
  output-diffing one that only doc guides need.
- **payload**: for an embed-built executable, the project's static
  files. those are the files under its own `cmd/<name>/static/`, and
  those under `static/` that it holds none of at the same path. the
  columns:
  - `program` is "" in a program's database. (a projection names the
    program a row is for.) a program that deploys Workers
    ([`cosmic.cloudflare`]) has rows of `worker` too, the wasm module of each
    program that its source names, by name, as zstd, and those of `cosmic`
    for the scripts beside them.
  - `path` is relative to that `static/`.
  - `data` is the file. `sha256` is its digest in lowercase hex, and
    `type` its Content-Type.
  - `gzip` is the gzip of `data` when that is worth sending, else NULL.
  - `zstd` is its zstd at level 19 under the same rule, else NULL. the
    rule: a compressible type, over 1 KiB, at least 10% smaller.

  [`cosmic.web.static`] chooses among them by the request's
  Accept-Encoding. A program reads only its own build's payload, so no
  reader tolerates a table without `zstd`.
- **ca_roots**: Mozilla's CA bundle, one DER certificate a row.
  [`core/trust.c`] reads it from the binary's own database alone.
- **ca_revoked**: the certificates Mozilla's OneCRL revokes
  (`vendor/onecrl`), by issuer and serial number or by subject and
  key. [`core/trust.c`] refuses them anywhere in a chain.
- **zoneinfo**: the IANA time zone database (`vendor/tzdata`), one
  TZif file per zone name. these are the only zone rules
  [`cosmic.time`] reads. a host's own zone files are never read, so a
  zone name means the same rules everywhere. A boot reads the table
  from the tree, and a Teal-only rebuild carries the running binary's
  rows over. `cosmic build` copies it into every executable it writes.
  It keeps a rowid, written in name order. a WITHOUT ROWID row lives
  in an index page, where a zone file past about a kilobyte spills
  into overflow pages, and the table would take two thirds more room.
- **web_assets**: the browser-side files [`cosmic.web`] serves under
  `/_web/` (`vendor/htmx`, `vendor/htmx-ext-sse`). each has one row,
  with its SHA-256 and its SHA-384 as base64 (the value of an
  `integrity` attribute), hashed at boot. A boot reads them from the
  tree, and a Teal-only rebuild carries the running binary's rows
  over. `cosmic build` copies them into each executable whose modules
  require [`cosmic.web.htmx`].
  [`Store.web_asset`] reads one.
- **the compiler**: no row of its own. the modules of `lang/` are
  modules of the tree like the rest. the `compiler` meta row is the
  identity of the checker that compiled the tool. a tool older than
  its tree compares it to decide to rebuild.
- **decls**: every declaration the tree holds, generated or written.
  so a checker building another tree against this binary can type
  what it requires. Two rows are no module: `lang.prelude` and
  `lang.stdlib`. they are the text of [`lang/prelude.d.tl`] and of
  [`lang/stdlib.d.tl`], the globals the checker types a project
  against ([`internal/build/checker_declarations.tl`]).
- **catalog**: the errors a program can meet. there is one row per
  literal `return nil, ...` or `return false, ...` message under a
  top-level function or under a function it returns, naming the
  documented method or the top-level function. an FTS5 index over it,
  `catalog_fts`, is where an uncaught error's message is looked up first.
  a message no row fits that ends with one of [`cosmic.errno`]'s gets
  what that field's comment says to check. a
  row's own text prints as guidance. a row with none prints one line
  naming the function the message came from and `cosmic docs
  <symbol>`, which shows its doc comment. where functions share a
  message, the line names three of them at most and counts the rest,
  and leaves `cosmic docs` out. the runtime also prints the Teal line
  the error was raised on. tl's generated Lua keeps the line numbers of
  the Teal it came from. so the line a Lua error names is a line of the
  module's own source, read straight out of `modules`.

A module has one type source. A `foo.d.tl` is the declaration of a
module whose code is C. it says so with the line `--- @kind binding`
in its leading comment, and has no `foo.tl`. a build refuses a
`.d.tl` that names no kind. ([`lang/prelude.d.tl`] and
[`lang/stdlib.d.tl`], the globals, say `--- @kind language`, which no
other file may.) A `foo.tl` is its own declaration, its written
record. A build refuses a `foo.d.tl` beside a `foo.tl`, naming both
files. The declaration remains in `decls`.

`ca_roots`, `ca_revoked` and `zoneinfo` go stale on upstream's
schedule, not the code's. so `cosmic pack --refresh` ([`cmd/cosmic/refresh.tl`])
writes a copy of a binary, the tool or any executable `cosmic build`
wrote, with any of them replaced from a newer release. the release is
fetched from NSS (Mozilla's root store), OneCRL or PyPI, or read from
a file. it splits the artifact at its database
([`artifact.split`]). it replaces the rows with the same functions a
boot fills them with, and records the release in `components`. it
puts the database back behind the same head, byte for byte. The
binary it reads is never written.

tables use natural keys. narrow rows use `WITHOUT ROWID`. `docs`,
`catalog` and `examples` have the rowids FTS5 joins against.
`ca_roots` and `zoneinfo` use rowid tables for their size. `modules`
has a separate path index, so a name lookup need not read unrelated
bytecode and source overflow pages. every producer inserts rows in a
deterministic order. a rowid is not an identity across builds.

everything a build does on one host lives in a second database beside
it, `build.db`, the working database. it holds:

- the tree as it was last read, staged whole before anything
  transforms it.
- what a stat said about each file, so an unchanged file is never read
  again.
- one row per run, saying what was staged, read, and compiled.
- records, meaning test verdicts and coverage.

it never ships: it moves by host, and a shipped file must not.

all three targets are little-endian 64-bit, so one bytecode column
serves them all. a test verifies that each raw core loads it. it keeps
line information, so a runtime error names its line. the bytecode
header check is the safety net. target-specific bytes live only in
manifest ranges, outside the database.

the binary is a versioned portable artifact (version 3). it is a POSIX
shell launcher, aligned stored ranges (each release core compressed,
with the decoder stub of its target), a fixed manifest, one SQLite
database, a sha256 of every byte ahead of it, and a fixed trailer.
[The portable runtime implementation
guide](guides/internal/portable-runtime.md) follows those bytes
through startup, project embedding, self-rebuild, and CI.

the manifest is the sole authority for target/configuration, byte
range, and sha256. each 104-byte entry has a kind: a core, or the
decoder stub of a core. it also has a codec (raw or zstd), the stored
range (offset, length, sha256), and the core it decodes to (length,
sha256). the core's length and digest are its identity. the cache
entry is named for them. the stamp, the runtime identity, a verdict's
key and the launcher's environment hold them. a raw entry's two are
equal. a reader of version 3 refuses versions 1 and 2 by name.

a start never reads the digest of the whole file: it would cost more
than the start. `cosmic pack` and `cosmic bom <file>` check it before
they copy a file or list what it holds, so a damaged database or a
damaged core of another system is refused there and not copied on.
`cosmic build` and [`Store.host_program`] copy parts of the program
that runs without it: `cosmic pack` with no file tells whether that
program is whole. the digest finds damage, not a forger, who can write
the digest too.

the launcher retains an open descriptor before executing the selected
core. startup validates the complete manifest and trailer against
that same descriptor. the runtime's VFS reads only the validated
database range from the retained descriptor. it never reopens the
logical pathname, so rename, unlink, and atomic replacement after
adoption cannot mix files. the last partial range is hashed over its
real length, never zero-padded.

a cold launch of a compressed core first cuts the stub out of the
descriptor. the stub is the only reader that relies on the
descriptor's offset, which is 0 until then. the launcher checks the
stub's length and digest, and runs it as `stub <descriptor> <offset>
<stored length> <length>`. the stub reads its range with `pread`. it
accepts exactly one frame that names its content size and a checksum,
with a window of at most 8 MiB. it writes the core only once the whole
frame has been decoded and its checksum holds. the launcher reads its
exit status and removes it. it checks the output's length and digest
as it does a raw core's. the stub is private, mode 0500, in the
validated leaf. a `noexec` cache fails there, with a diagnostic that
names it. a program `cosmic build` writes shares the prefix, and so
the compressed cores. the runtime's own readers never decode.
`trusted_prefix` hashes each stored range against its stored digest.
`trusted_core` (for `cosmic build --host` and [`Store.host_program`])
reads the running cached core and hashes it again. `trusted_database`
(for [`Store.own_database`]) reads the database range of the retained
artifact, so a portable program can make a host program of itself; it
checks no digest, as the file's own covers every byte of the file.

the database is read-only, and the runtime never writes it. it is
opened with `immutable=1`, so SQLite skips locks and staleness checks
on a file no one else can change. mutable state lives in an ordinary
file. a program that ships a dataset it updates copies it out once
with `VACUUM INTO`. or it attaches the embedded database read-only
beside a writable one, and queries across both.

the launcher's cache leaf is untrusted until two things hold: its
kind, owner, mode, and contents meet the cache policy, and the core's
length and digest match the manifest. its parent directory is the
user's trust boundary. a cold launch writes and publishes a verified
core atomically. a warm launch checks the entry's kind, owner, mode,
and length. it hashes the entry, unless a verified stamp beside it
still holds. startup writes the stamp after hashing the entry. the
stamp records the entry's size, inode, and modification and change
seconds, once a second has passed since it last changed. so any later
write to the entry voids it. startup trusts the same stamp, and
otherwise hashes the core it runs from. the stamp guards against
accidental damage, not against the entry's owner, who controls the
cache anyway.

the launcher selects the platform forms of `stat`, `ln`, and the
SHA-256 utility. these are supported-system interfaces. they are no
claim that POSIX specifies every invoked utility and flag. the
launcher reserves the whole `COSMIC_PORTABLE_*` prefix for its
descriptor handoff. startup requires the complete handoff, validates
it, and adopts the descriptors. before Teal runs, it clears every name
under the prefix except `COSMIC_PORTABLE_CACHE`, for both portable and
native startup. `COSMIC_PORTABLE_CACHE` alone is public configuration.

ordinary artifacts have exactly three release cores (and their three
stubs) and the core for wasm (which has no stub), and select configuration 1. the checked artifact retains
those required release entries. it adds one raw configuration-2 core
for the real build host, 38 to 50 MB with its debug information,
which compression would only slow. its private launcher selects only
that entry. a host-only boot stores every entry raw: the host's core,
and a placeholder per other target. target/configuration/kind triples are
unique across the manifest. system identities are unique in the
selected configuration. the production decoder's required-release
mask is unchanged.

a project's projected module database, `cosmic.db` in its build
directory, is read ahead of the binary's. when cosmic runs or tests a
project, `require` resolves from the project's database first and the
binary's second. `cosmic.*` is the exception: the binary resolves it
first. the checker is served the same way while the project builds.
it types a `cosmic.*` name that the project's stage does not hold
from the source and the declarations the binary carries as rows. so a
project imports the standard library with its types, and with nothing
of cosmic's tree on disk. the importer refuses a project tree that
holds a `cosmic/` directory or an import path under `cosmic.`, naming
the path. so a project cannot shadow the standard library, by
accident or on purpose. that is how the tool builds and tests a tree
other than its own.

inside cosmic's own tree, every run first compares the boot hash with
the one the running binary carries. the boot hash is a fingerprint of
everything the tool is made of: `internal/build/`, `core/`, `cosmic/`, `cmd/`,
`patch/`, `lang/`, each vendored tree's `PIN`, `build.zig` and the zig
wrapper. it leaves out the Teal tests among them, which no binary
carries. so an edit to a test rebuilds no tool, and only a test may
require one. a vendored tree is a function of its pin and its patch
records, and is never edited in place. so those are its inputs, and
the tree is not walked. on a mismatch the tool rebuilds itself, as
below, or refuses with exit 3 when it cannot. raw cores remain build
outputs under the build directory's `core/`. the working database
carries the compiler source needed for a later database-only rebuild.

sqlite is load-bearing at boot, so its sharp edges are the runtime's
problem, and are fixed first. a typo'd or overlong parameter table
never binds NULL silently. TEXT and BLOB are distinguishable at the
Lua boundary. a closed handle fails the same way from every method.
the build is single-threaded, so SQLite compiles with
`SQLITE_THREADSAFE=0`. it compiles without extension loading, shared
cache, double-quoted strings, or deprecated interfaces. it compiles
with the `dbstat` virtual table, so `cosmic sql` can say what every
table in a database costs in pages and bytes.

### the build

the build is a cosmic program reading the tree by position into the
database: compile, check, record, embed. `build.zig` owns the C.
`bin/zig build` first patches the vendored trees, in Teal (below).
`zig build` then installs them under the build directory's `vendor/`,
and produces the core for each target. `zig build boot` builds the
host's core alone unless given `-Dboot-cores=all`, and puts a
placeholder script where each other core goes.

a plain `bin/zig build boot` first asks git a question. is the tree's
C the C of the pinned release? where it is, the boot takes that
release's core, installs the patched trees and runs the bridge itself,
with no zig ([`internal/build/seeded_boot.tl`]). a core is a function of its C
alone, and the tool written is the same bytes either way.

`zig build boot` bridges. it runs the fresh host core over `internal/build/` to
compile the importer, with the compiler built from the checker,
`lang/`, in two stages (below). it writes `cosmic.db` and one portable
[`bin/cosmic`], each in the build directory. the tool carries
`carried.db`: that projection without the tree's own tests and
examples, and with the docs, uses and examples of the public standard
library alone. `cosmic test` and a lookup inside the tree read the
rest from the projection, `cosmic.db`. a release has no use for them.
which modules those are is a row of the database, `public_modules`.
the projection records it, and a query of a public source asks it.
they are the modules any module may require, by position: of the
standard library for cosmic's own tree, and of a project for its own.

a program `cosmic build` writes carries the same of its project, for
its users. that is the docs, uses, links and examples of the modules
any module may require, by position, and its guides
([`internal/build/embed.tl`]). a fresh clone and CI run `boot`. a developer
runs `bin/cosmic build` the other hundred times a day.

the modules of the build:

- [`internal.build.work`] stages inputs and manages the working database.
- [`internal.build.identity`] defines input policy, fingerprints and semantic
  identities.
- [`internal.build.derivation`] writes generated inputs and analysis rows, and
  [`internal.build.parse_derive`] the rows of a parse.
- [`internal.build.pipeline`] defines compilation and acceptance.
- [`internal.build.importer`] coordinates parses, compiles and cache lookups.
  its `compile_tree` owns the shared caches through derivation,
  identity selection and compilation. the caller controls the
  transaction and publication.
- [`internal.build.writer`] publishes deterministic projections. it fills an
  attached in-memory schema, including its signature, inside the
  transaction that staged and compiled the inputs. after committing,
  it takes the publication lock and vacuums only those frozen rows
  into the file. another build may commit while it waits, without
  changing what it publishes.

reporting and cache placement stay outside the compiler's semantic
closure, so changes to them do not invalidate every compile.

cosmic builds itself, so the tool is also an artifact of the tree, and
a stale tool is the bug to design against. `boot` stores two
fingerprints in the binary it produces. one is over everything the
tool is made of. the other is over what the C core is built from.
every run in cosmic's own tree fingerprints the tree first.

a run of the tree's own tool elsewhere, in a project, checks the tool
against the checkout it was built from. it checks once a process,
before a file run or any verb but `sql` and the bare ones
([`internal.build.reboot.checkout_exit`]). `lsp` checks as it starts, and over
standard input and output again before each message that stages the
project. it goes on unchecked while another
run holds that checkout's rebuild lock or database. a copy of the
tool, or a tool whose checkout is gone, is checked against nothing.

only the tree's own tool in its build directory rebuilds itself
([`internal.build.reboot.own_tool`]). a stale release or an externally copied
tool refuses with exit 3. when only Teal differs, the tree's tool
compiles the tree and projects the database. it combines the database
with the exact retained portable prefix, before re-entering the
command. retained descriptors keep the running artifact available
across rename and unlink. when the C core's inputs differ, only zig
can build it. so the tree's tool runs `bin/zig build boot` and
re-enters. under `COSMIC_AUTO_BOOT=0` it refuses with exit 3 instead.
a rebuild or a boot that the checker refuses writes no tool, unless it
refused only files the tool carries none of
([`internal.build.refusals.uncarried_only`]): tests and test support
(`*_test.tl`, `test/`), a script at the root, and an app under `cmd/`
but `cmd/cosmic/` ([`internal.build.identity.apart_from_tool`]). it then says the
refusals and writes the tool. a run of a refused file fails. a boot
under `COSMIC_BOOT_WHOLE=1`, as each CI job's is, writes no tool from a
tree with any refused file.

a run of named test files (`cosmic test x_test.tl`) compiles less of a
tree whose compiler moved, since half of the tree is its tests. the boot
leaves the tests out (`COSMIC_BOOT_TESTS=0`), and writes the tool a boot
of the whole tree writes, byte for byte, since the tool carries no test.
the run then compiles the tests it was named, and leaves the others out
where more than [`internal.build.importer.few`] of them wait. it has
every module that is no test, since what the tool carries and the tree
lacks counts as a library's. both keep a test that a link names, so that
the link is written as in the whole tree. nothing takes either for the
whole tree. a part is written to `cosmic.part.db`, whose `meta` row
`part` counts what it lacks, and the writer refuses it as `cosmic.db`.
it leaves no run stamp. so the next run that needs the whole tree
compiles the rest. `check` and `fix` always compile the whole tree,
since they say which files the new checker refuses.

semantic identities keep different kinds of reuse separate:

- the compile identity ([`internal.build.code_identity`]) holds the
  modules that decide generated code, stored analysis and acceptance,
  the checker's among them. it also holds Lua's pin and patches and the
  declarations of the language. module keys carry it.
  importer coordination, diagnostic presentation and general
  standard-library plumbing stay outside it.
- the analyzer identity keys stored parses
  ([`internal.build.importer.analyzer_identity`]). it holds the runtime basis,
  and the source of every module a parse runs. those modules are found
  by walking `require` from the derivation and the parse
  ([`internal.build.parse_derive`]): the lexer, the parser, the readers of the
  syntax tree and the statements that write their rows. it is not the
  whole compiler identity. it holds nothing of the checker, which no
  module of that walk requires. so an edit that only a compile runs
  (internal.build.plans, lang/check/, [`internal.build.driver`]) parses nothing again.
  an edit to the lexer or the parser parses every source again.
- the writer identity holds the code and core image that determine a
  projection's bytes, including its standard-library dependencies. the
  projection records which compiler and writer produced it, so a
  self-rebuild can settle on its own code.
- the runtime basis holds Lua's pin and patches and the declarations
  of the language.
  startup combines it with the validated target, configuration and
  exact core digest, to identify the running runtime. every test
  verdict holds that runtime identity.

a row compiled by another compiler is never mistaken for this one's.
a sandboxed test's key holds what the compiler made, rather than its
identity. that is the bytecode and rows of the store of the test's
import closure, and the harness's epoch. beside them is a digest of
the harness's modules by their stripped bytecode. so a compiler that
compiles the harness otherwise runs every test. and an edit to the
importer that compiles every module as before runs again only the
tests whose closure holds or reads the compiler
([`internal/build/declared_key.tl`]).

the C stage is hermetic and checked. `build.zig` runs with both of
zig's caches, keyed by content, in the user's cosmic cache directory.
they are `zig-project` and `zig-global`, under `~/.cache/cosmic` by
default, and every checkout shares them. `COSMIC_ZIG_CACHE` and
`COSMIC_ZIG_GLOBAL_CACHE` move them. with no cache directory at all,
they fall back to the build directory. the build directory and those
caches are the only things to delete.

the applier's output replaces the vendor directory the core compiles
from, whole. it is never one file beside a pristine tree, because a
quoted `#include` finds the neighbor first, and a half-applied patch
builds green.

a provenance gate in CI asserts that no bytes from outside the tree
and the pinned zig reach any production output. four platform lanes
independently build the complete portable product, execute those
exact bytes, and attest its hash. the provenance join requires all
four products and attestations to agree. zig opens a few host paths
to probe the native target, even for a cross build. so the gate judges
outputs, not opens.

the trust chain has exactly two seeds that the tree being built did
not build, and they are named here:

- the earlier cosmic release that [`internal/ci/cosmic-driver.pin`] names,
  fetched and verified by the POSIX sh [`bin/cosmic-bootstrap`].
- the zig tarball that [`bin/zig.pin`] verifies.

everything else is vendored or built from them.

[`internal/build/zig.tl`] and [`internal/build/rebuild_lock.tl`] serialize rebuilds on
the same lock file. they take flock first, then SQLite's transaction,
where the two lock kinds are independent. the SQLite half excludes
older tools that take only that lock, including a checkout visited
during a bisect. a child boot proceeds under its parent's handed lock
only when the handoff names the same device and inode. a verb that
only reads (`reads` in [`cmd/cosmic/verb_spec.tl`]) never waits on either
lock. where another run holds one, the verb rebuilds no tool and
writes no projection, and reads what is there.

[`internal/build/patch.tl`] and [`internal/build/zig_fetch.tl`] each use a persistent
gate while sweeping scratch directories and creating a new wrapper,
with the wrapper's owner file locked. the gate is released before
patching or downloading. the owner lock remains held through
publication and cleanup. a sweep removes a wrapper only after locking
its existing owner file. wrappers without one, and PID-only
directories, are left alone. publication moves the payload alone,
keeping ownership files out of the cached product.

the target build architecture is fast, incremental, and reproducible.
a module whose key stands is read back from the working database,
rather than compiled again. the shipped database is a projection of
that one, written only when what it is a function of moved. a test
whose verdict stands is not run again.

where the kernel can, each worker runs sandboxed to its test's
declared inputs. it does so by default on Linux. its verdict is keyed
by those inputs:

- the closure's sources, the declared paths' contents, the declared
  variables' values, and the declaration.
- the modules the running program carries and the tree lacks: in a
  project, the standard library. their declarations too, for a worker
  that runs on the program's own database.
- the core, the test harness's epoch and the worker's timeout.
- the host's kernel, processor and user.
- what the host has installed, only where the test declares the
  system's own paths. no worker is given those otherwise.

the key is digested before the test runs, and none of it names where
the tree is. verdicts are shared by that key alone, through a database
under the cosmic cache directory. so a fresh worktree runs only what
no checkout has already run.

a test reaches no network but loopback addresses of 127/8. it declares
them, and its worker serves them offline, on a loopback of its own,
keyed like any input. the build's analysis of [`Test.policy`] refuses
any other host, `::1` and `localhost` among them. (`policy` checks the
declaration's shape. the build checks its values.) a test that reads a
link out of the tree, which no key holds, runs every time.

an unsandboxed run (macOS, `COSMIC_TEST_SANDBOX=0`) is keyed by
declared inputs, as a sandboxed run is. it is also keyed by where the
tree is, which its workers see. it trusts the declarations that a
sandboxed run elsewhere enforces. it keeps its verdicts apart from
sandboxed ones. it shares them only through a file that
`COSMIC_VERDICT_CACHE` names, as CI's macOS leg does. each test that
does run runs in a process of its own.

- *incremental*: a module row is keyed by the content hash of its
  source, the hashes of its import closure, and the compiler
  identity. a test verdict adds three more things. the first is the
  runtime identity. the second is a digest of the zones and CA roots
  the running binary carries, which `cosmic pack --refresh` replaces without
  moving that identity. the third is the inputs the test declares
  ([`internal/build/declared_key.tl`]). an unchanged key is a stat. a changed
  one recompiles and re-records only what depended on it.

  no path is in a module's key. so every checkout of a host shares its
  compiles through `$XDG_CACHE_HOME/cosmic/build/cache.db`
  (`~/.cache/cosmic/build/cache.db`) ([`internal/build/shared_compiles.tl`]).
  `COSMIC_BUILD_CACHE` moves it, and `0` turns it off. a compile is
  keyed there by the module's key. it is also keyed by what else
  decides whether the compile is accepted. that is cosmic's own tree
  or not, a doc's extracted test or not, the module's file, and the
  names the checker strips. a fresh worktree compiles only what no sibling has.

  it parses only what no sibling has, too. a source's parse is shared
  under the analyzer that made it and the source's hash. a boot names
  its analyzer from the tree's sources, before it parses one
  ([`internal/build/importer.tl`]'s `tree_code`).

  the boot bridge's own compiles share the file too, in a table of
  their own ([`core/bridge.lua`]). they are the compiler's, and every
  module it loads up to [`internal.build.boot`]. they are keyed by the
  compiler, the core that runs it, the bridge, the headers of `core/`,
  and each file an earlier boot read, or looked for, to compile them. a boot of a tree in which none of those has
  changed compiles nothing in the bridge. an edit to any one of them
  compiles it all again.
- *fast*: compile and check run in one process, in one transaction,
  against declarations already in the database. sometimes a build has
  many sources to parse or modules to compile: a boot, or the first
  build after a change to the checker. there, where the host can fork
  and the shared compiles are on, the build makes them in copies of
  that process. it starts one copy a processor, up to eight, and up to
  the memory the host says it has (four where it does not say). each
  copy holds the tree as it was read. a copy keeps what it made in a
  file of its own, and writes nothing else. the build takes each parse
  and each compile where it would have made one
  ([`internal/build/compile_fanout.tl`]).

  a copy reports at once a module it cannot compile. so no copy
  compiles what requires that module, and the build reports it while
  the copies run. a run of a file stops at the first module the file
  needs that does not build. once that module is settled, the run
  tells its copies to compile no more. a copy still running after
  fifteen minutes is ended, and the build does its work. the bytes
  written are the same. `COSMIC_COMPILE_COPIES=1` parses and compiles
  in the one process.

  `cosmic fix` copies itself the same way, to lay out, lower and check
  the files its memo lacks. it takes each copy's results as its own. a
  copy that does not end well leaves its files to the one process. the
  results are the same either way.

  each test runs in a worker: the same core relaunched directly, never
  through the launcher. one more worker than the processors runs at a
  time. each has a fresh temporary directory, captured streams, and a
  deadline. past the deadline, its whole process group is ended.
  sometimes a sandbox holds the worker, so that all it can write is the
  one directory it puts back between tests. there, one worker loads a
  module once and runs each of its tests in a copy of itself (a fork),
  one after another. so a test's process is its own, and the module's
  load is paid once ([`doc/testing.md`], "one worker for a module's
  tests").

  the worker reads its import closure's store, never the working build
  database. it reports what it read, what it hit, and its verdict over
  a pipe. the build process alone records those results in the working
  database. a test that exits, crashes, or hangs fails by itself. on
  Linux the runner is a child subreaper, and it also ends what a dead
  worker's descendants left behind.
- *reproducible*: the shipped database is a host-neutral projection of
  the working database into a fresh schema, filled in one transaction.
  every table but those named above is `WITHOUT ROWID` on a natural
  key, and the file is produced by `VACUUM INTO`. target identity comes
  from the selected, validated manifest entry. it is absent from
  database rows. `bin/zig build cores` cross-compiles every target
  from any host. so the complete artifact, its database and both test
  applications are byte-identical, whichever host produced them. four
  CI platform lanes independently produce and execute the complete
  artifact. the provenance join proves their bytes agree.

the four platform lanes are Linux x86_64, Linux aarch64 on an arm
runner, macOS aarch64 on an arm Mac runner, and x86_64 Linux with
additional offline Alpine checks. each independently builds the
complete product, runs it, and uploads the executed bytes. the
provenance join, in the job ci requires, compares the four products
and their attestations.

#### what a verdict's key leaves out

CI's Linux legs stand on shared verdicts of sandboxed runs. those are
keyed by each test's declared inputs ([`internal/build/declared_key.tl`]),
which the sandbox holds the test to. they are also keyed by the host's
identity: its kernel, processor, user and capabilities. what the host
has installed is keyed only for a module that declares `system` or a
host directory. a module that declares `system` is the only one whose
worker is given /usr, /bin, /lib and /etc. what is installed is the
host's package database, the system it says it is, and the image
`COSMIC_SYSTEM_ID` names. what that key still leaves out is in the
`TODO:`s on `host_identity` and `system_identity` there, and in
[`internal/ci/orchestration.tl`]'s `stands`.

the macOS leg has no sandbox. it stands on shared verdicts keyed the
same way, as every unsandboxed run is, and nothing holds its workers
to them. a Linux leg's sandbox holds the same test to them, under the
same declaration and closure. the gap is what reads something only on
macOS. the macOS image, beyond the sealed system volume, is named by
`COSMIC_SYSTEM_ID`. any other unsandboxed run is keyed the same way.
it shares nothing unless `COSMIC_VERDICT_CACHE` names a file.

what the declared key leaves out, each with a `TODO:` where its fix
goes:

- *the clock*: a test whose verdict turns on the date stands on a
  verdict reached another day. CI's scheduled run, which stands on
  nothing, runs it weekly.
- *what the host has installed*: for a test that declares `system`,
  what the system's own paths hold is keyed by three things. they are
  the package database, the system the host says it is, and the image
  `COSMIC_SYSTEM_ID` names. it is not keyed by a walk of their files,
  which took minutes on a fresh CI runner's image (`system_identity`).
  so a file changed or added beneath them outside the package manager
  is not seen, unless the host names it in `COSMIC_SYSTEM_ID`. such a
  file is a package built from source into /usr/local, say, or a
  container image's own layers. on macOS, nothing keys what a
  developer's Mac installs beyond the sealed system volume. the runs
  keyed so are CI's, whose image the variable names.
- *the program's own modules*: a worker whose module does not declare
  `store` is given the store of its import closure alone, at its build
  directory's `cosmic.db`. that store is [`internal/build/closure_store.tl`]'s
  `write`, kept under the build directory's `stores/` by the address
  its key holds. `require` refuses the worker a module of the tree
  outside the closure ([`internal/build/test_worker.tl`]'s `hold_requires`).
  nothing else in the worker holds a lookup in the store to the
  closure.

  A worker whose module declares neither `store` nor `tool` also runs
  on a sealed database of that closure, in the program's place
  ([`internal/build/test_key.tl`]'s `sealed_for`). a `nests` module is among
  them. so what the worker, and every process it starts, reads of the
  program is what its key holds.

  That leaves ways past it. Any other worker runs the program, whose
  own database holds every module of the tree. [`Store.bytecode`],
  [`Store.source`], [`Store.requires`], [`Store.databases()`],
  [`Store.meta`] and a searcher called by hand read it with no key to
  hold them ([`internal/build/test_key.tl`], `seals`). some modules the program
  carries are no module of the tree: in a project's tree, the standard
  library's. neither mechanism holds those. the runtime's identity
  names the core and the pins, not those modules
  ([`internal/build/test_worker.tl`], the TODO on `refusal`). An unsandboxed run
  narrows none of it.

the processor is keyed, for good, by the features a core chooses code
by, alone (`dispatched` in [`internal/build/declared_key.tl`]). they are AWS-LC's AES, SHA and
carry-less multiply instructions, Wuffs' vector checksums, and the VNNI instructions of the core's own int8
vector search. no Linux core links a libm that dispatches. every one,
the checked core too, is static musl. the rest of /proc/cpuinfo's
flags, its model and its microcode choose no code a test runs. keying
them split hosted runners of one leg for nothing.
[`internal/build/dispatched_features_test.tl`] fails when the tree comes to ask
the processor anything else.

no run keys a verdict by what its test was seen to read. a sandboxed
test that reads what it does not declare finds nothing there, and
fails with its own error. what a declared key rests on beside the
list above:

- *the tree's location*, by rule ([`internal/build/key_parts.tl`], above
  `tree_name`). a test may not turn on where the tree is, nor where the
  program is. a worker no sandbox holds (the macOS leg, or
  `COSMIC_TEST_SANDBOX=0`) sees the tree where it is, rather than at
  /tree. so its key holds the tree's path whole
  ([`internal/build/declared_key.tl`]'s [`Spec.tree`]). CI moves its checkout,
  and the tool with it, to a path with a space
  ([`internal/ci/place_tree.tl`]), other than /tree and a user's
  own. so a test that breaks the rule fails where one of them breaks it.
- *a stat's times and inode*, by rule ([`internal/build/test_key.tl`], above
  `declared_of`). a key holds a file of the tree by its contents. so a
  test must not depend on the times, inode, device, link count or
  owner of a file it did not make. a test that needs them makes its
  own files in its temporary directory, and sets them. intended: a
  worker's hold returns fixed times and inode for a stat of the tree,
  which takes C and a boot. nothing enforces the rule now.
- *the binary's data tables* ([`internal/build/test_key.tl`], in its
  `runtime_of`). a refresh changes `zoneinfo` and `ca_roots` without
  the runtime identity. so every verdict is keyed on a digest of them
  ([`schema.tables_digest`]). it is computed from the running binary's
  own rows as `cosmic test` starts.

#### the meta rows a key holds

a program's database and a projection (`o/cosmic.db`) each carry a
`meta` table: one row per key, written by the build. a key of a test
that runs the program, or that declares the projection, holds these
rows, but for the ones [`internal/build/meta_keys.tl`] leaves out. some
rows move with any edit to the tree, not with what the program does:
`boot_hash`, a digest of every file of the tool's trees but their
tests, and the projection's `projected` and `projected_code`, the
signatures of the whole projection (a tool carries `projected` only
where an older writer wrote its database). they are
left out whole (`tree_wide`). `built_from` names the checkout's path;
it is left out but where it is "/tree", the root a sandboxed worker
sees (`placed`). so an edit that moves no other row of the projection
does not run again every test that declares `o/cosmic.db`. an edit to a
module or a test still does: the projection holds every module's rows,
the tests' too.

the registry names each left-out row with every module that quotes its
name, tests and fixtures apart, and why none of those reads can turn a
verdict. [`internal/build/declared_key.tl`] takes the rows it leaves
out from it, for the program and the projection alike. every other row
is held. the tree check "left-out meta readers"
([`internal/build/tree_checks/readers.tl`]) refuses a module that quotes a
left-out row's name and is not among its readers, and a listed reader
that no longer quotes it. so a new reader of `boot_hash` cannot make a
verdict turn on it unseen: the check stops it until the registry names
it and says why, or holds the row. a read through a name the code
computes is not seen; for the rows a worker is not always given,
`meta_readers` (in the same file, over [`internal/build/key_parts.tl`]'s
map) refuses one of [`Store.meta`].

the sandbox module is built ([`cosmic.sandbox`]). `cosmic test` runs
each worker sandboxed where the kernel can (above), so a test cannot
reach the network by accident. it says how it holds the workers as it
starts (`test: sandbox: ...`). CI requires the fence: where
`COSMIC_CI_REQUIRE_SANDBOX=1`, `cosmic test` fails where no sandbox
can hold a worker, rather than run it unsandboxed. intended: `cosmic build` and `cosmic test` fence their own
processes with the sandbox core, so a build cannot read outside its
tree. intended: the sandbox's conformance matrix runs on every lane
("the sandbox", below).

### vendored sources

`vendor/<name>/` holds the files the build reads from the upstream
archive its `PIN` names, never edited. `PIN` gives the version, the
url, the archive's sha256, and globs for which files are kept.
[`bin/vendor`] runs [`internal/build/vendor.tl`] with `cosmic --standalone`. it
fetches the archive with [`cosmic.http`] and verifies its sha256. where
the `PIN` names a `signature` and its `signer`, `gpgv` must find that the
key in `vendor/keys/` made it. it unpacks the archive with
[`cosmic.archive`], and rewrites the tree to exactly the kept files. it needs no `curl`, `tar` or `unzip`. it runs
from any directory, since a standalone run loads nothing of the tree
but the one file.
to move a tree to another release, set its `PIN`'s version, url,
signature and strip, set its digest to zeros, and run `bin/vendor <name>`: it refuses
the download and names the digest it got, which goes in the `PIN` once it
is held against what upstream publishes. this works for a release asset
too. the old digest left in place would match a cached download of the
old release, where both files have one name.

`patch/<name>/` holds records. each is an exact `find`, a `replace`,
and a `note` saying why it exists. `bin/zig build` runs
[`internal/build/patch.tl`] standalone on the bootstrap cosmic before zig. it
writes each patched copy whole into zig's project cache, and hands
zig their manifest. the directory is named by a hash of the patched
tree as written. so it is the same path from every checkout, and
across edits to the applier or the records that write the same bytes.
zig keys a C object by its source's path, so it compiles a vendored
file once for all of them. a record whose anchor does not match fails
the build by name.

vendored: Lua 5.5, the SQLite amalgamation and eight of its ext/misc
extensions, Wuffs, zstd, sha1dc, mimalloc, AWS-LC,
Mozilla's CA bundle, the IANA time zone database's compiled
`zoneinfo`, and tl. no library's own configure step runs:
[`internal/build/vendor_libs.zig`] names each one's sources and
defines.

zstd's decoder is also built apart from the core, as `cosmic-unzstd`.
it is a small static program ([`core/unzstd.c`]) for each target,
installed in the build directory beside that target's core
(`core/<target>/cosmic-unzstd`). It decodes one zstd frame read from a
range of an inherited descriptor. it takes the frame's decoded length,
so it can never write more than the length it is told. It is built at
the architecture's baseline CPU. the macOS one carries the ad-hoc
signature zig's linker writes, which CI verifies as it does the
core's. Every release artifact carries it, stored raw, beside the
compressed core it restores.

each tree keeps its upstream license file (`vendor/<name>/COPYING`,
`LICENSE`, `LICENSE.md`).

each PIN also names its component's SPDX license, and the notices a
copy must travel with (`license`, `notice`). some of what the build
links is not vendored: zig's runtime, musl, and the license the
standard library's declarations inherit from tl. each has a record of
the same grammar under `internal/build/bom/`. the tool's database carries them
as a bill of materials ([`internal/build/bom.tl`]). every executable `cosmic
build` writes carries the same rows. `cosmic bom` prints them, their
notices, or a CycloneDX document. a pin with no license fails the
build.

### teal

the checker and compiler are the tree's own source, `lang/`, and the
language is cosmic's own. it reads Teal's syntax where that serves. it
breaks with Teal where Teal or a Lua idiom costs soundness, simplicity
or speed. `cosmic docs <code>` gives the rule behind any error the
checker reports. there is one checker. code written for Teal's own
checker is rewritten to this grammar by hand, by the checker's
findings ([`doc/guides/project.md`]).

the pieces are small modules. each decides one thing, and the rest ask
it:

- [`lang/lexer.tl`] and [`lang/parser.tl`] read a file into the syntax
  tree of [`lang/ast.tl`]. they recover after an error, so that one
  file reports many. [`lang/scopes.tl`] resolves each name to its
  binding.
- [`lang/declarations.tl`] lowers to [`lang/types.tl`] the types a
  file writes. it also lowers the declarations of other modules: their
  `.d.tl`, or their own record, class, interface and enum
  declarations. [`lang/relation.tl`] says when one type stands for
  another, and [`lang/generics.tl`] binds a generic's parameters.
- [`lang/check/init.tl`] types each expression and statement.
  [`lang/flow.tl`] decides reachability: which statements end their
  block, and so which narrowings survive an `if`.
  [`lang/check_codes.tl`] lists every code an error can carry.
  [`lang/truthy.tl`] holds the rules for conditions.
- [`lang/codegen.tl`] writes the Lua, one file at a time, from the
  tree and what the checker concluded. [`lang/fact_wraps.tl`] adds the
  checks of a checked run (below).
- [`internal/build/pipeline.tl`] and [`internal/build/driver.tl`] drive them over a
  tree. each module's declarations come first, in the order its
  requires give. then comes its body, its errors judged against the
  markers (above), then its Lua and bytecode.
  [`internal/build/compile_grammar.tl`] is the same for `cosmic compile` and a
  lone file.

the Lua standard library's declarations are not in the checker. they
are [`lang/stdlib.d.tl`], the typing the checker takes without proof.
[`lang/prelude.d.tl`] holds the names of the language itself (`any`,
`thread`, `userdata`). both are written in cosmic's grammar from tl's
declarations. the tl license travels in the bill of materials, as
[`internal/build/bom/tl.pin`]. auditing or changing one is an edit of that file
and touches no checker logic. the binary carries both as rows of
`decls` ([`internal/build/checker_declarations.tl`]). so a project is typed
against the declarations of the tool that builds it. `cosmic docs`
does not show them. it indexes the tree's modules, and these are
neither.

the boot compiles the checker once with the pinned release
([`internal/ci/cosmic-driver.pin`]), as a seed. a `build.zig` step runs
`bin/cosmic-bootstrap compile` over the files [`internal/build/seed.txt`]
lists, and zig caches the Lua it writes. the bridge
([`core/bridge.lua`]) loads that Lua as stage one. stage one compiles
the same files again from the tree, to stage two. stage two is the
tree's own generator applied to the tree's own source. so the tool
never depends on the pin's emitter. stage two builds the rest of the
tree.

the boot checks that the first stage equals the second wherever the
generator writes what the release's does. it fails, naming the files,
unless `lang/SEED_DIFFERS` lists them (one path a line) as declared to
differ: a generator change ahead of the pin. a file listed that does
not differ fails too, unless `COSMIC_BOOTSTRAP` names the seed instead
of the pin. the sources that are not the standard library's (but the entry,
[`internal/build/seed.tl`]) are in the compiler's identity, and so in
every compile's key. they are also in the tool's image hash, so an
edit to one boots the tool. a file of the standard library that the
seed lists is not, so an edit to its code only rebuilds the tool: the
running tool compiles the file, and the new tool writes itself once
more.

the grammar is Teal's, made smaller and explicit.

- a declaration is `local record R`, `local class C`, `local interface
  I`, `local enum E` or `type X = require("m")`. an enum is of
  strings, or `local enum E: integer` of named integers. the name of
  an integer enum is also the table of them, with `E.of(n): E?` and
  `E.name(v): string`. a module returns one of them, or a local
  declared with its type.
- `e!`, written on a name, a call or an index, is `must(e)`: the
  value of a call that answers `T` or `nil, Failure`, or a raise with
  the reason; on a value that may be nil, the value. It raises at nil
  alone, so a `false` passes: `Json.decode(text)!` may be `false`.
- an optional type is `T?`, and an optional field `name?: T`.
  `T | nil` is refused.
- a field is fixed unless declared `mut`. a collection parameter is a
  view unless declared `mut {T}`.
- there are no casts (`as`) and no `goto` but a continue. a `;` may
  end a statement, as in Lua, and `cosmic fix` deletes it.
- there is no `setmetatable`: a class's methods are written as
  methods, and the compiler writes its metatable. the one exception is
  the weak table `setmetatable({}, { __mode = "k" })`, the `mut` map
  its place declares. the collector drops its entries when it likes,
  so a read of it is always optional.
- there is no `global` and no `#!` first line.
- there is no `a and b or c` for a choice: `if ... then ... else ...
  end` is an expression. a throwaway chunk of `cosmic -e` (or
  `cosmic -`) is let off this one.
- there is no call with a string argument without parentheses.
- `pcall` is typed, and its alternatives are told apart by a test of its
  first value. what a coroutine yields and returns is `any`,
  and nothing is sent in: its body reads the locals around it.

a call can return several lists (`(true, R) | (false, E)`,
`(T) | (nil, E)`). its lists are told apart by a position that is
`true` in one and `false` in the other. or they are told apart by a
position that is `nil` in one and never nil in the other. an
optional, `any`, a type variable with no bound, or a union with one,
may be nil. a bounded type variable never is, `T is Some` among them.
a test of any local of `local v, why = f()` for its truth or against
`nil`, `true` or `false` narrows the others.

such a call is no statement, and is given to no single name that
nothing reads (`local _ = f()`, `failure_ignored`). its values are
bound, or they are discarded on purpose with
`local _, _ = f()`. a `<close>` local is never nil, for the same
reason. `assert(f())` gives the values of one list: the list whose
first value is never nil or false, where every other list's is `nil` or
`false`. the failure a library returns is a
[`cosmic.failure`]. it holds its message, the path it concerns and its
errno, apart, with `tostring` for its text. a type changes only by a
guard: `is` of a class or a tagged union, or a validator ([`cosmic.shape`]). `any` is legal only where untrusted
data enters. `{any: any}` is the type of a table nothing is known of.
every table is one, it is read alone and never `mut`, and each key and
value read of it is `any`. so `v is {any: any}` tests untrusted data
for a table, and proves nothing else.

two uses of a generic declaration are related by how its body uses
each type parameter. [`lang/relation.tl`] reads that from the fields,
methods and listed interfaces. a parameter is covariant where it is
only read out, and contravariant where it is only taken in. it is
invariant where it is read and written (a `mut` field, a `mut`
collection, a map's key), or not used at all. a tag type
such as `Tagged<Meters>` means it by its name. nothing declares
it.

the rules the checker holds, each with its own codes, are these.

- nil is its own type, in no other. an index read of a map or an
  array may be nil, and arrays are dense.
- a condition is a boolean or an optional.
- `or` and `and` return what they say.
- a local is assigned before it is read. that includes a read by a
  function that names it and may run first.
- a place is a local, or a path of fixed fields, `a.b.c`. a test
  narrows a place. it stays narrowed until something drops the fact:
  an assignment, a write that may reach it, or code that may run. a
  function literal begins without the facts of the places that can
  change before it runs. a local that any function assigns is never
  narrowed.
- `never` is the bottom type, the type of a call that does not
  return. code after such a call is unreachable.
- a function type stands for another when its parameters accept what
  the other's do, and its returns are subtypes of the other's. a tail
  (`T...`) in the other's returns takes any number of values. a
  function with several overloads is a value only where a function type
  is declared for it, which picks the first overload that fits.
- a record, class or interface is below an interface it lists. it is
  also below an interface whose fields it has, each of exactly the
  type the interface declares (a function field's receiver its own),
  `mut` and omittable alike. one that lists an interface has each field
  of it that it leaves out (a class each but a method), and may
  declare a fixed field, which is only read, with a type below the
  interface's. two records,
  or two classes, are two types, whatever their fields.
- a table literal of named items with no type given is a record of
  its own. its fields have the types of its values, and are `mut`
  where the program writes them through its local. it is below a
  declared record that is not a class, and has no methods and no
  array part, when two things hold. each field it gives is below the
  declared one (exactly, and `mut`, for a `mut` one). each field it
  lacks is fixed and optional or nilable. it is also below a map
  `{string: V}` that is not `mut`.
- a type parameter has at most one bound, which its argument meets:
  - an interface.
  - `Ordered`: a number type, a string type, or a class that declares
    `__lt` and `__le`. `<` compares its values.
  - `Numeric`: `integer` or `number`, whose arithmetic returns its own
    type.
  - `Key`: a type a map is keyed by.
  - `Some`: a type that is never nil.

  a type parameter keys a map only where `Key` or an interface bounds
  it.
- a record is not a map.
- an enum is a set of strings. it is below an enum, or a union of
  string literal types, that holds each of its strings. (`"circle"` is
  the type of that one string.) a union of enums is told apart by
  `is`.
- a test of a place against a string narrows it to that literal where
  the test holds, and to its other strings where it fails. so a chain
  over every string ends a function.
- a record that is not a class is tested by `is` only where the
  run-time Lua can tell it apart. that is as the one table a value may
  be, by the tag of a tagged union, which `is` then reads, or by a
  required field only that record of the union declares.
- there is no implicit conversion. `integer` is not concatenated
  without `tostring`, and a number does not compare with a string.
- the error-slot discipline of the third principle
  ([`internal/build/syntax_contracts.tl`]) holds the tree's functions that
  return `T?, string`, or a failure record as one of their lists
  (`(T) | (nil, Failure)`), to the checks on their callers. a statement
  may not drop a `Failure?` that a function returns alone.

an error carries a `code`, and the places and values it is about. its
message is written from them. each code has a row in the catalog
([`internal/build/error_catalog.tl`]) with the rule, why the language holds it
and the fix. so `cosmic docs <code>` shows it. a refusal of a form the
old grammar wrote carries the fix that says how to write it now
([`internal/build/removed_fix.tl`]). a rule that refuses more lands with its
code and its row together.

the tree is held to the rules by markers. a stage of the checker may
still make a finding in the tree. the stages are `scoped`, `declared`,
`checked`, and `untyped` (for the calls whose callee the checker could
not type). such a finding is held where it occurs, by a trailing
comment such as `-- checked: map_field` ([`internal/build/markers.tl`]). the
tests hold any, where they pass a wrong value on purpose, and a few files
hold the codes [`internal/build/marked_files.tl`] names, with the reason. a
marker in any other file is refused. a module is refused
for a finding with no marker. a tree check fails for a marker whose
finding is gone, and `cosmic fix` removes such a marker. a project outside the tree has no markers: every error
refuses.

a build refuses a Teal `global` declaration in every source it holds:
modules, tests, examples, guide examples and `.d.tl` files. the forms
are `global x`, `global function`, `global record`, `global
interface`, `global enum`, `global type`, and a `function f()` with no
local `f` in scope, which writes a global. a module's compile key
holds its kind, its source, what it names of the modules it requires
([`internal.build.compile_reads`]), and the compiler's identity. a global reaches other modules by none of
those. so a cached compile could stand after the module that declares
the global changed. everything a module sees comes through a
`require`, which the key covers. a Lua runtime trick the checker
cannot see, `local _ENV = ...`, is refused. a file run by `cosmic
--standalone` is checked and refused on a type error. its compile is
cached by content hash, like any compile.

the same holds for what a `require` names. the build reads a module's
dependencies from the literal names handed to `require("m")` and to
`pcall(require, "m")`, anywhere in the file. (`pcall(require, "m")` is
the probe for a module that may be absent.) a dependency is carried
into a built program, held in a test's closure and covered by its
key. a `require` whose name is computed, `require(name)` or
`pcall(require, name)`, names no module the build can see. so the
parser refuses it (`computed_require`). to choose between modules,
require each by its literal name and pick from a table. this holds for
`cosmic.*` and C modules as for a project's. a literal name that no
database holds is no edge, and a probe of it returns false when it
runs. a `.d.tl` file imports only with `local type T = require("m")`,
whose name is a literal already.

`require` is a special form. the build reads only a direct call by its
name, `require("m")`, and `pcall(require, "m")` with `require` as
pcall's first argument. a parenthesised literal counts as a literal.
Any other use of the name is refused (`require_value`): kept in a
variable, in parentheses, or passed to another call. so a load of a
module the build cannot see has no spelling in checked code.

A chunk built by `load` gets, by default, an environment of its own,
loaded as text. it holds the base functions that share no state with
the host (not `collectgarbage` or `warn`). it holds copies of the pure
libraries, without `string.dump`, `math.random` and `math.randomseed`.
so a chunk that writes into `string` changes its copy. it holds no
`require`, `package`, `_G` or `_ENV`, and no metatable leads back to
the globals. Method calls on strings go through the real metatable to
the host's own `string`, which the chunk cannot change.

Nor can the chunk spell the class forms of the compiler's Lua:
`{ ... } @ C`, and `@v`, which reads a metatable whatever
`__metatable` says. `load` refuses the mode that reads them. only
[`internal.cosmic.compiled`] passes that mode, for the Lua the
compiler writes. A program that runs a chunk needing the globals
passes them as its environment, through [`internal.cosmic.globals`].
only the tool and its tests may require that module. (the tree check
`requirers` lists who does.) A module that is no test may read
`package` only if the tree check `package_readers` names it. so the
searchers and the table of loaded modules are no way around the
build's edges. The type checker is a second barrier: `_G`, `_ENV` and
`debug` have no declaration. the barrier the build relies on is the
first.

`: never` is a flag on a function type. a helper that only raises or
exits declares it (`error`, [`Proc.exit`], a module's `spec_error`). a
call of one ends its block. so code below an `if x == nil then fail()
end` guard sees `x` narrowed. nothing infers the flag from a body. a
declaration that returns anyway is a bug in the declaration.

a checked test run (`cosmic test --check-types`) finds where the
checker's conclusions are false. it compiles the tree with a call of a
hook at each read of a place a test narrowed (`if x then`, `~= nil`,
`is`, `type()`, `assert`). the call carries the place, the kinds the
test took out, and the classes and tags it told apart. the hook raises
"fact violated at file:y:x" for a value the fact is false of. that
fails the test, and is kept as a row of `type_violations`. a
checked run also checks the kind of the value at typed parameters, and
at the greater part of returns and of writes of a record's field
([`lang.boundary_checks`]). the programs the checker accepts that the run
fails are its holes, found by real runs ([`doc/testing.md`] has the
rest). the known holes are in the [soundness
record](guides/internal/soundness.md), each with a program. the run
changes the Lua. so its compiler has an identity of its own
([`internal.build.importer`]'s `checked_tool`) in every compile key. its
projection is written aside (`cosmic.checked.db`). the tree's
projection, the tool and every executable `cosmic build` writes never
carry a check.

the spirit is consistent, strong, explicit typing. it is the same
shape the languages that hold it converged on: the top type inert
until narrowed, no casts, the escape hatch in one greppable region,
boundaries decoded through declared shapes. a runtime-checked cast is
closed to Teal, because Lua erases record types. so shapes construct
their records rather than asserting them. there is no planned `cosmic
check` verb: compilation performs checking. `cosmic fix` reads and
checks the files it is given, and writes each Teal file in the layout
of [`internal.build.fix.format`].

### the runtime

one Lua state, one thread, coroutines over `poll`. every blocking
binding takes a timeout, and can be driven from one event loop, which
is Teal over the `poll` binding. [`Server.serve`] and the requests of
[`cosmic.http`] are coroutine-driven. CPU parallelism is by process,
through `child`.

the C layer is re-entrant, which costs discipline, not code. it has
no static buffers, and no process-global state outside the entry.
every binding takes its context explicitly. SQLite is opened per
connection, and never shared across a boundary that could later be a
thread. one state per OS thread with message passing stays open, as a
later addition that rewrites no bindings.

### tls

AWS-LC, vendored whole and built by [`internal/build/vendor_libs.zig`] from
its own source lists and its pre-generated assembly
([`internal/build/aws_lc.zig`]), with no CMake. it serves TLS with post-quantum key exchange. cosmic pins its
own policy (`tls_policy` and the lists beside it in [`core/tls.c`]), rather than take
AWS-LC's defaults, which a vendor bump could change unseen. by default
a connection takes TLS 1.3 and the hybrid ML-KEM groups only
(`COSMIC_TLS_HYBRID_GROUPS`), so a recorded session stays closed to a
future quantum computer; a peer with neither is refused, and the error
names `classical = true`. that option, on a [`cosmic.http`] request or
a [`cosmic.tls`] configuration, also takes TLS 1.2 and the classical
groups after the hybrid ones (`COSMIC_TLS_GROUPS`). the client keys its
connection reuse on the groups and versions, so a classical request
never shares a strict one's connection. only 256-bit ciphers are taken
(`COSMIC_TLS13_CIPHERS`), and TLS 1.2 is held to ECDHE with AES-256-GCM
or ChaCha20-Poly1305 (`COSMIC_TLS12_CIPHERS`): AWS-LC's default list
also takes static RSA, which has no forward secrecy, CBC and AES-128.
no SHA-1 signature algorithm is offered or taken. a server takes
its own order of groups and TLS 1.2 suites over the client's, so a
client that lists a classical group first still gets a hybrid one where
it offers one. a TLS 1.3 suite follows the client's order. its libcrypto
is C. its libssl is C++,
compiled with no exceptions, RTTI or guarded statics, so no C++
runtime is linked.

libcrypto serves digests and HMAC through the EVP API: MD5 and SHA-1 (named `unsafe-md5` and `unsafe-sha1`), and
the SHA-2 and SHA-3 sizes. the library seeds its own generator from
the OS. [`cosmic.hash`] is the Teal face of it. the raw
[`internal.cosmic.hash`] table's `digest`, `hmac` and streaming hasher
are the bindings. every SQLite handle knows the same functions, so a
query hashes in place.

libcrypto serves authenticated encryption (ChaCha20-Poly1305) through
its EVP_AEAD API. [`cosmic.cipher`] is over the raw
[`internal.cosmic.cipher`] table. [`cosmic.key`] agrees on X25519
secrets over the same table.

the TLS client under [`cosmic.http`] (TLS 1.3, and 1.2 with
`classical`) is [`cosmic.net`]'s. its client
and server use libssl directly ([`core/tls.c`]), with session tickets
and the session cache off, so no session resumes. this is chosen, not
left over. measured with a P-256 certificate and X25519MLKEM768, a
resumed TLS 1.3 handshake costs the server about 5% less than a full
one: it skips the certificate and one signature, opens a ticket, and
still agrees on a fresh key. tickets would add a ticket key, sealed
with AES-128 by default, below the 256-bit suites taken, whose theft
lets an attacker forge any client's resumption, pose as the server to
a client that resumes, and, in TLS 1.2, read recorded sessions until
the key rotates. a client certificate would not be checked again for
up to 7 days, since each resumption renews the ticket. 0-RTT would add
replayable requests. an RSA certificate, slow to sign, or an ML-DSA
one, large to send, is the case to measure again.

in the checked core, AWS-LC allocates on the counted heap
([`core/testing_checked.c`] defines the library's `OPENSSL_memory_*`
hooks), so a walk of every allocation failure refuses the library's
allocations too.

Mozilla's root bundle ships in the binary's own database, one row per
certificate. it is identical on every machine, and only a pinned bump
moves it. the core parses it once. a TLS connection, a proxy's
too, verifies against the roots of the authorities that issue for most of
the web ([`Http.minimal_roots`]), or against the whole bundle where the
program, its build (`--roots`) or `COSMIC_CA_ROOTS` says "mozilla". `SSL_CERT_FILE` adds certificates
for the corporate-proxy case, without making per-machine trust the
default.

signatures come from AWS-LC. [`cosmic.key`] is the Teal face of them, and
the raw [`internal.cosmic.sign`] table holds the bindings. an Ed25519, RSA
or ML-DSA key is read once, into an opaque value that signs from then on.
for Ed25519 that value holds the seed and its public key together, and no
binding takes a public key to sign with: two signatures of one message
under one seed and two public keys give the secret away.

[`cosmic.bigint`] is arithmetic on integers of thousands of bits. it
is over AWS-LC's BIGNUM, the one its RSA and ECC use, and the raw
[`internal.cosmic.bigint`] table holds the bindings. Its arithmetic
for secrets calls the library's functions that take a constant time,
which no public header declares. [`core/bigint.c`] reads them from
`crypto/fipsmodule/bn/internal.h`, a header of the library's sources,
which `build.zig` puts on the include path of the core's own C.

### the sandbox

an opt-in library and the toolchain's own fence. default-deny for
user scripts is not promised. hard containment of a script is the
host's job. the module makes it one call when a caller wants it
in-process.

[the threat model](threat_model.md) says what the sandbox promises, what
it trusts and where it is known to fall short.

the policy model is what Landlock plus seccomp on Linux and Seatbelt
on macOS both enforce:

- read, write, and exec under paths.
- network none, loopback, or all.
- TCP connect and bind by port.
- new processes allowed or denied.
- inherited by children, and never liftable.

on Linux, Landlock carries the path and port rules, and seccomp
carries the rest. (today `spawn`'s `grants` hold paths. its
`offline` namespace holds the network, the same on every kernel.)
`network none` denies `socket` for the internet families, because
Landlock sees no UDP below ABI 10. `no new processes` denies `clone`. it
does not deny `execve`, because that would refuse the box its own
launch, and a self-replacing exec is not a new process. every denial
returns one errno on both OSes, chosen once, whatever kernel
mechanism produced it.

per-host network rules are not in the kernel's part of the core.
Landlock's port rule has no address. so "only the proxy's port"
reaches any host on that port, and no Landlock ABI or seccomp filter
can close it. a policy's `{ connect = "host:port" }` grants hold
per-host rules instead, on both OSes. a child's start runs a network
relay that connects only to the hosts they grant ([`Child.start`]). a
`{ credential = "NAME", host = "host" }` grant has the relay make a
program's requests to one host itself, with a secret the program does not
hold. for that host alone it ends the program's own TLS, with a certificate
made for the start, and never for the host of a `connect` grant. a caller who needs
more takes the Linux extension below, or a container.

on Linux, a grant covers every file beneath its path, and Landlock
only adds access, so no rule takes one file out of a granted
directory. a cosmic child's core confines itself at boot to its
policy without the `rx` its start gave the core's own file, unless the
policy runs that file again. a host program beneath a directory its
child is granted, such as a scratch directory, is still read through
that grant, with the modules and database the program carries. this
is a known limit. place a host program outside the directories its
children are granted. on macOS the core's Seatbelt profile grants the
core `r` at boot wherever it lies, so a child there always reads its
own program.

Linux extensions may only deny what the core allows, never allow what
the core denies. they are a loopback-only network namespace, seccomp
syscall lists, a private mount namespace, and abstract socket
scoping. the scope holds a connect or send to an abstract name, not a
bind: a held program with no network namespace of its own may bind a
socket pair to a free name, which takes it from a host service that
binds it later, and learns which names are taken (core/promises.c). a
`nest` start has no Landlock domain, so no scope. the filter lets it
make a unix socket only in a network namespace of its own (`offline`),
and the start refuses to hand it one that could still connect or send.
intended: macOS reports them `skipped` by name. intended:
every section reports `full`, `degraded`, or `skipped` from a
conformance cell that ran, never from an ABI number. a Landlock ABI
below 3 cannot restrict truncate. gVisor has no Landlock at all. a
healthy ABI 7 has been seen to misenforce one right on one host. none
of these is an error.

intended: one conformance matrix runs under the same declared policy
on every CI lane, and fails on any cell that differs. its cells are:
read inside and outside, create, unlink, rename across the boundary,
symlink escape before and after restriction, truncate, UDP under
`none`, allowed and denied ports, bind, and a new process.
equivalence is a test, not a claim.

### the command line

verbs, with a bare path meaning run: `cosmic build`, `cosmic test`,
`cosmic fix`, `cosmic docs`. `cosmic file.tl` runs a file.

`-e` is the one-liner. `cosmic -e '<chunk>'` runs a chunk of Teal
against the standard library, with no tree. The chunk is checked as a
file is. so a type error exits 4, the status of code that did not
compile, with the checker's messages, and nothing runs. the chunk
takes the library by `require("cosmic.json")`, as a file does, with
nothing pre-bound. it may also require the tool's own modules, which
only the tool's one-liner may require. the words after it are its
`...`.

`build` builds the tree, and writes an executable for each
`cmd/<name>/` in it. so a library tree builds too, and a tree with
binaries ships from the one verb. every verb takes paths to narrow
it, with these exceptions:

- `uses` takes paths after its symbol.
- `docs` takes words to search for.
- `sql` takes one statement, and names its database by option, since
  a statement already says which rows it reads.
- `bom` and `pack` take a program's file.
- `cache clean` takes the names of caches.
- `help` takes a verb.

a verb's exit code is its verdict, and its stdout is its result
alone. its stderr says what went wrong. a run that passed ends there
in a summary of how it went. (`test`'s summary is its result, last on
stdout.) a file run, `--standalone` and `-e` are programs, not verbs.
they print only what they print, and exit with what they return, or
4 where the file did not compile. `cosmic help` prints an index with a
line per verb. `cosmic help <verb>` prints that verb's full text and
options. `cosmic help exit` prints the exit codes and summaries. there
are no other stock-interpreter flags, and no argv[0] personality.
[the command-line guide](guides/command-line.md) runs each of these.

from a project, `docs` and `uses` cover the project's own code and the
public standard library. that is `cosmic.*` less `internal`, tests,
and what a closed directory keeps to itself: what a builder reads,
never the build that made the binary. inside cosmic's own tree they
cover everything.

`fix` rather than `format`, because there is one verb and not two. it
parses, and applies whatever structural rewrites the lint has earned.
it renders the result rather than splicing it, so a fix reads the same
as source nothing touched. `cosmic check` writes nothing, and fails
on anything `fix` would have changed.

### the repository

```
README.md           what cosmic is and the one command to build it
bin/zig             POSIX sh: hand off to internal/build/zig.tl, which fetches, verifies, execs the pinned zig
bin/zig.pin         version and per-host sha256; build.zig reads it
bin/vendor          POSIX sh: hand off to internal/build/vendor.tl, which refetches vendor/<name>/
bin/cosmic-bootstrap POSIX sh: fetch, verify, cache the cosmic internal/ci/cosmic-driver.pin names
build.zig           the C build; build.zig.zon names the package
vendor/<name>/      the upstream files the build reads, unedited, with a PIN
vendor/keys/        the OpenPGP keys of the upstreams whose signature a PIN names
patch/<name>/       exact find/replace records, each with a note
core/               C: entry, locator, VFS, store, sqlite, surface, boot
core/syscalls.h     the annotated header cosmic.sys's .d.tl and doc rows derive from
core/process.h      the same for the raw internal.cosmic.process table
core/bridge.lua     the boot bridge: its compile of the seed's files and of the build, by hand
lang/               the Teal checker and compiler: lexer, parser, scopes, types, flow, code generator
cosmic/             the standard library; entry files are public, siblings not
cmd/cosmic/         the binary: its main, dispatch and verbs (closed)
internal/build/     the importer, checker driver, embed (cosmic/, lang/ never import it)
doc/                prose
bin/cosmic          the stable way to run the tree's tool, wherever the build directory is
```

the build directory, which internal/build/paths.tl names, is outside the tree.
it is `$XDG_CACHE_HOME/cosmic/trees/<sha256 of the canonical root>`,
or under the absolute base that `COSMIC_BUILD_HOME` names. it holds
cosmic.db, carried.db, build.db, stores/, bin/, core/ and the rebuild
lock. nothing falls back to a checkout's `o/`, which the build never
reads.

[`cmd/cosmic/verb_help.tl`] says how to load the help of each verb of `cosmic`
(cmd/cosmic/help/<verb>.tl) and its place in `cosmic help`, and
[`cmd/cosmic/verb_list.tl`] how to load its spec ([`cmd/cosmic/verb_spec.tl`]). a verb's
code is cmd/cosmic/<verb>.tl: its command line, parsed once, and its run.
a library the verb calls, such as internal/build/embed.tl, stays in internal/build/ and
takes typed options, never argv.

a module path is singular: [`cosmic.doc`], not `cosmic.docs`. a module
that grows past one file becomes a directory of the same name, so the
rule reaches those directories too. a CLI verb is an exception, as in
`cosmic docs`: a verb names an action, not a thing. intended: other
directories singular too. today some are plural, such as doc/guides,
doc/decisions and internal/build/reads.

every module path is lowercase. no name is spelled differently
because of what it is. reachability is a question of position
instead. a directory's own entry file is the one path outside code
may import. every sibling beside it is reachable only from within
that directory. [`cosmic/fs.tl`] is `require("cosmic.fs")`, public.

a module too large for one file becomes a directory of the same name,
with an `init.tl` as its entry. that is the ordinary way Lua already
resolves `require("cosmic.sandbox")` to [`cosmic/sandbox/init.tl`]. a
sibling beside it, [`cosmic/sandbox/policy.tl`], compiles as
[`cosmic.sandbox.policy`]. the checker refuses an import of it from any
file outside `cosmic/sandbox/`.
the same rule applies everywhere in the tree, not only under
`cosmic/`. a nested directory with no `init.tl` has no entry, so
nothing in it is reachable from outside it. a top-level directory
with none, as `cosmic/` and `internal/build/` are, is a namespace whose every
file is a flat module of its own.

in cosmic's own tree the library (`cosmic/` and `lang/`) is the
bottom layer: a module of it requires only the library, so the
standard library never depends on the tool that builds it. a
program's directory has no `init.tl`, so it is closed: `internal/build/`
cannot require it either.

two more rules hold in every project:

- a module whose path has an `internal` directory,
  `app/internal/store.tl`, may be required only by modules under
  `app/`, as in Go. (a top-level `internal/` is the project's own.)
  that rule stands in the closed-directory rule's place for the
  module.
- a module of a closed directory is open to every importer when the
  doc block that opens it holds the line `--- @public`. that is how
  [`cosmic.http.server`] and many others are open. the line
  `--- @tree` opens it to the modules of its own tree alone, as
  [`cosmic/relay/address.tl`] is: `cosmic docs cosmic` leaves it out, a
  bare `cosmic docs` in the tree lists it, and a project may not
  require it.

a module says in the same way, with the line `--- @computes`, that it
only computes. it then requires only modules that say it too and an
audited list of the C bindings, and uses no global that reaches a file,
a process or the loader. each module answers for its own text, so the
claim holds of all that it reaches, and [`cosmic.html`], [`cosmic.url`],
[`cosmic.cbor`], [`cosmic.dns`] and the other readers of untrusted
bytes are held to it. the claim is about code. a function that a caller
passes in does what the caller's code does, and a memory fault in the C
below is not contained: only a sandbox holds what a process may do.
the rule is in [`internal.build.computes`].

test support is a file of the top-level `test/` directory. in
cosmic's own tree, a test or test support may be required only by a
test or test support, since the tool carries neither. a module of the
library (`cosmic/` and `lang/`) requires only the library, so the
library never requires the tool. one place does not fit the directory
rule. it is a stated exception, with a `TODO:` in
[`internal/build/positions.tl`]: `internal/cosmic/` is internal to the tree
root, since the tool and its tests are the library's implementation
too.

that is the position rule again, rather than a list to maintain. it
names places (the binary the tool is, and the tests that check it),
never modules. so a new file under `internal/build/`, or a new test, needs no
entry anywhere. a project tree may hold no `cosmic`-prefixed path at
all, unless it is cosmic's own tree. so a project can never place
itself as a false sibling, to claim another module's private surface.

entry-point reachability is settled. whether an exported function's
own name is capitalized by convention, `fs.Read` rather than
`fs.read`, is a readability question. it is not yet decided, and the
checker does not enforce it either way.

positional reachability is a compile-time check over statically
written imports. it says nothing about a value already held by a
script that walks a table's fields at runtime. that is why
[`cosmic.sqlite`] and [`cosmic.store`] keep their own stronger
mechanism, no requireable name at all. they keep it on top of this
rule, rather than instead of it.

### the surface

the tier order is a reading order for what to write, not a size
target. a name marked intended is no module yet.

- **core**: [`cosmic.fs`], [`cosmic.child`], [`cosmic.env`],
  [`cosmic.proc`], [`cosmic.hash`], [`cosmic.sqlite`], [`cosmic.json`],
  [`cosmic.time`], [`cosmic.rand`], [`cosmic.flags`],
  [`cosmic.string`], [`cosmic.errno`], [`cosmic.errors`],
  [`cosmic.log`], [`cosmic.test`], [`cosmic.coverage`], [`cosmic.doc`]
  and [`cosmic.shape`]. the checker and the syntax tree are
  [`lang/check/init.tl`] and [`lang/ast.tl`], and the Teal compiler is the
  rest of `lang/`. the formatter is [`internal.build.fix.format`], and embedding
  is [`internal/build/embed.tl`].
- **second**: [`cosmic.http`], [`cosmic.net`], [`cosmic.dns`],
  [`cosmic.zip`], [`cosmic.tar`], [`cosmic.compress`],
  [`cosmic.codec`], [`cosmic.image`], [`cosmic.bigint`], [`cosmic.url`],
  [`cosmic.sandbox`], [`cosmic.signal`], [`cosmic.poll`],
  [`cosmic.directory`], [`cosmic.stream`], [`cosmic.template`] and [`cosmic.volume`]. SSE is
  [`cosmic.web.sse`]. a UUID is [`Rand.uuid`]. a fetch is the `cosmic
  fetch` verb over [`cosmic.http`]. intended: `re`, `ip`, `ksuid`,
  `fd`, `tty`, `ansi`, `user`, `host`, `deep`, `graph`, `fuzzy` and
  `literal`.
- **later, if pulled**: namespaces and egress proxying beyond what
  the sandbox core needs, `shm`, `instrument`, `html`, `css`, `js`.
  of these, `html` is built ([`cosmic.html`]).

a module for a file format names a function that reads it by what the
function takes. `read` takes a path ([`CsvFile.read`]), and stands in a
module of its own, so that the decoder only computes. `decode` takes the
text or bytes themselves ([`Csv.decode`], [`X509.decode`]). `parse` is for
a syntax rather than a file's format: a URL, a date, a diff.

the open questions are the records of [decisions/](decisions/README.md)
with the status `proposed`.

[`artifact.split`]: ../internal/build/artifact.tl
[`bin/cosmic-bootstrap`]: ../bin/cosmic-bootstrap
[`bin/cosmic`]: ../bin/cosmic
[`bin/vendor`]: ../bin/vendor
[`bin/zig.pin`]: ../bin/zig.pin
[`bin/zig`]: ../bin/zig
[`internal/build/compile_fanout.tl`]: ../internal/build/compile_fanout.tl
[`internal/build/seeded_boot.tl`]: ../internal/build/seeded_boot.tl
[`internal.build.boot`]: ../internal/build/boot.tl
[`internal.build.driver`]: ../internal/build/driver.tl
[`internal.build.parse_derive`]: ../internal/build/parse_derive.tl
[`internal.build.derivation`]: ../internal/build/derivation.tl
[`internal.build.code_identity`]: ../internal/build/code_identity.tl
[`internal.build.identity`]: ../internal/build/identity.tl
[`internal.build.importer.analyzer_identity`]: ../internal/build/importer.tl
[`internal.build.importer`]: ../internal/build/importer.tl
[`internal.build.positions`]: ../internal/build/positions.tl
[`internal.build.reboot.own_tool`]: ../internal/build/reboot.tl
[`internal.build.reboot.checkout_exit`]: ../internal/build/reboot.tl
[`internal.build.test_worker`]: ../internal/build/test_worker.tl
[`internal.build.fix.format`]: ../internal/build/fix/format.tl
[`internal.build.work`]: ../internal/build/work.tl
[`internal.build.writer`]: ../internal/build/writer.tl
[`internal/build/bom.tl`]: ../internal/build/bom.tl
[`internal/build/bom/tl.pin`]: ../internal/build/bom/tl.pin
[`internal/build/checker_declarations.tl`]: ../internal/build/checker_declarations.tl
[`internal/build/closure_store.tl`]: ../internal/build/closure_store.tl
[`internal/build/compile_grammar.tl`]: ../internal/build/compile_grammar.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/build/dispatched_features_test.tl`]: ../internal/build/dispatched_features_test.tl
[`internal/build/driver.tl`]: ../internal/build/driver.tl
[`internal/build/error_catalog.tl`]: ../internal/build/error_catalog.tl
[`internal/build/identity.tl`]: ../internal/build/identity.tl
[`internal/build/importer.tl`]: ../internal/build/importer.tl
[`internal/build/key_parts.tl`]: ../internal/build/key_parts.tl
[`internal/build/link_index.tl`]: ../internal/build/link_index.tl
[`internal/build/meta_keys.tl`]: ../internal/build/meta_keys.tl
[`internal/build/page_parts.tl`]: ../internal/build/page_parts.tl
[`internal/build/patch.tl`]: ../internal/build/patch.tl
[`internal/build/pipeline.tl`]: ../internal/build/pipeline.tl
[`internal/build/rebuild_lock.tl`]: ../internal/build/rebuild_lock.tl
[`cmd/cosmic/refresh.tl`]: ../cmd/cosmic/refresh.tl
[`internal/build/removed_fix.tl`]: ../internal/build/removed_fix.tl
[`internal/build/seed.txt`]: ../internal/build/seed.txt
[`internal/build/shared_compiles.tl`]: ../internal/build/shared_compiles.tl
[`internal/build/syntax_contracts.tl`]: ../internal/build/syntax_contracts.tl
[`internal/build/test.tl`]: ../internal/build/test.tl
[`internal/build/test_key.tl`]: ../internal/build/test_key.tl
[`internal/build/test_worker.tl`]: ../internal/build/test_worker.tl
[`internal/build/tree_checks/readers.tl`]: ../internal/build/tree_checks/readers.tl
[`internal/build/vendor.tl`]: ../internal/build/vendor.tl
[`cmd/cosmic/verb_help.tl`]: ../cmd/cosmic/verb_help.tl
[`cmd/cosmic/verb_list.tl`]: ../cmd/cosmic/verb_list.tl
[`cmd/cosmic/verb_spec.tl`]: ../cmd/cosmic/verb_spec.tl
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`internal/build/zig_fetch.tl`]: ../internal/build/zig_fetch.tl
[`internal/ci/cosmic-driver.pin`]: ../internal/ci/cosmic-driver.pin
[`internal/ci/orchestration.tl`]: ../internal/ci/orchestration.tl
[`internal/ci/train_suites.tl`]: ../internal/ci/train_suites.tl
[`internal/ci/place_tree.tl`]: ../internal/ci/place_tree.tl
[`core/bigint.c`]: ../core/bigint.c
[`core/bridge.lua`]: ../core/bridge.lua
[`core/bzip2.c`]: ../core/bzip2.c
[`core/deflate.c`]: ../core/deflate.c
[`core/xz.c`]: ../core/xz.c
[`core/trust.c`]: ../core/trust.c
[`core/unzstd.c`]: ../core/unzstd.c
[`core/process.h`]: ../core/process.h
[`core/syscalls.c`]: ../core/syscalls.c
[`core/syscalls.h`]: ../core/syscalls.h
[`core/testing_checked.c`]: ../core/testing_checked.c
[`core/tls.c`]: ../core/tls.c
[`cosmic.archive`]: ../cosmic/archive.tl
[`cosmic.child`]: ../cosmic/child/init.tl
[`cosmic.cipher`]: ../cosmic/cipher.tl
[`cosmic.clock`]: ../cosmic/clock.tl
[`cosmic.env`]: ../cosmic/env.tl
[`cosmic.errors`]: ../cosmic/errors.tl
[`cosmic.fs`]: ../cosmic/fs.tl
[`cosmic.bigint`]: ../cosmic/bigint.tl
[`cosmic.hash`]: ../cosmic/hash.tl
[`cosmic.http`]: ../cosmic/http/init.tl
[`internal.cosmic.cipher`]: ../internal/cosmic/cipher.d.tl
[`internal.cosmic.errors`]: ../internal/cosmic/errors.d.tl
[`internal.cosmic.bigint`]: ../internal/cosmic/bigint.d.tl
[`internal.cosmic.hash`]: ../internal/cosmic/hash.d.tl
[`internal.cosmic.sign`]: ../internal/cosmic/sign.d.tl
[`internal.cosmic.process`]: ../core/process.h
[`internal.cosmic.sqlite`]: ../internal/cosmic/sqlite.d.tl
[`internal.cosmic.store`]: ../internal/cosmic/store.d.tl
[`internal.cosmic.testing`]: ../internal/cosmic/testing.d.tl
[`cosmic.proc`]: ../cosmic/proc.tl
[`cosmic.removed`]: ../cosmic/removed.tl
[`cosmic.key`]: ../cosmic/key.tl
[`cosmic.sqlite`]: ../cosmic/sqlite.tl
[`cosmic.store`]: ../cosmic/store.tl
[`cosmic.sys`]: ../core/syscalls.h
[`cosmic.time`]: ../cosmic/time.tl
[`cosmic.web`]: ../cosmic/web/init.tl
[`cosmic/fs.tl`]: ../cosmic/fs.tl
[`cosmic/fs_example.tl`]: ../cosmic/fs_example.tl
[`doc/testing.md`]: testing.md
[`lang/ast.tl`]: ../lang/ast.tl
[`lang/check/init.tl`]: ../lang/check/init.tl
[`lang/check_codes.tl`]: ../lang/check_codes.tl
[`lang/codegen.tl`]: ../lang/codegen.tl
[`lang/declarations.tl`]: ../lang/declarations.tl
[`lang/fact_wraps.tl`]: ../lang/fact_wraps.tl
[`lang/flow.tl`]: ../lang/flow.tl
[`lang/generics.tl`]: ../lang/generics.tl
[`lang/lexer.tl`]: ../lang/lexer.tl
[`lang/parser.tl`]: ../lang/parser.tl
[`lang/relation.tl`]: ../lang/relation.tl
[`lang/scopes.tl`]: ../lang/scopes.tl
[`lang/truthy.tl`]: ../lang/truthy.tl
[`lang/types.tl`]: ../lang/types.tl
[`lang/prelude.d.tl`]: ../lang/prelude.d.tl
[`lang/stdlib.d.tl`]: ../lang/stdlib.d.tl
[`Proc.exit`]: ../cosmic/proc.tl
[`schema.tables_digest`]: ../internal/build/schema.tl
[`Server.serve`]: ../cosmic/http/server.tl
[`Spec.tree`]: ../internal/build/declared_key.tl
[`Store.bytecode`]: ../cosmic/store.tl
[`Store.databases()`]: ../cosmic/store.tl
[`Store.meta`]: ../cosmic/store.tl
[`Store.requires`]: ../cosmic/store.tl
[`Store.source`]: ../cosmic/store.tl
[`Store.web_asset`]: ../cosmic/store.tl
[`Test.policy`]: ../cosmic/test.tl

[`Child.start`]: ../cosmic/child/init.tl
[`core/chunks.wuffs`]: ../core/chunks.wuffs
[`core/delta.wuffs`]: ../core/delta.wuffs
[`core/dns.wuffs`]: ../core/dns.wuffs
[`core/fields.wuffs`]: ../core/fields.wuffs
[`core/hpack.wuffs`]: ../core/hpack.wuffs
[`core/jsontape.wuffs`]: ../core/jsontape.wuffs
[`core/lexer.c`]: ../core/lexer.c
[`core/protobuf.wuffs`]: ../core/protobuf.wuffs
[`core/shortest.c`]: ../core/shortest.c
[`core/tags.wuffs`]: ../core/tags.wuffs
[`core/volume_vfs.c`]: ../core/volume_vfs.c
[`core/wasm/entry.c`]: ../core/wasm/entry.c
[`core/wasm/host.mjs`]: ../core/wasm/host.mjs
[`core/wasm/host_check.mjs`]: ../core/wasm/host_check.mjs
[`core/wasm/page_check.mjs`]: ../core/wasm/page_check.mjs
[`core/wasm/process.c`]: ../core/wasm/process.c
[`core/wasm/system.c`]: ../core/wasm/system.c
[`core/wasm/worker.mjs`]: ../core/wasm/worker.mjs
[`core/wasm/worker_check.mjs`]: ../core/wasm/worker_check.mjs
[`core/wasm/worker_http.mjs`]: ../core/wasm/worker_http.mjs
[`core/wasm/worker_stores.mjs`]: ../core/wasm/worker_stores.mjs
[`core/xml.c`]: ../core/xml.c
[`core/xml.wuffs`]: ../core/xml.wuffs
[`cosmic.cbor`]: ../cosmic/cbor.tl
[`cosmic.clock.testing`]: ../cosmic/clock/testing.tl
[`cosmic.cloudflare.d1`]: ../cosmic/cloudflare/d1.tl
[`cosmic.cloudflare.kv`]: ../cosmic/cloudflare/kv.tl
[`cosmic.cloudflare`]: ../cosmic/cloudflare/init.tl
[`cosmic.codec`]: ../cosmic/codec.tl
[`cosmic.compress`]: ../cosmic/compress.tl
[`cosmic.coverage`]: ../cosmic/coverage.tl
[`cosmic.directory`]: ../cosmic/directory.tl
[`cosmic.dns`]: ../cosmic/dns.tl
[`cosmic.doc`]: ../cosmic/doc/init.tl
[`cosmic.errno`]: ../cosmic/errno.tl
[`cosmic.failure`]: ../cosmic/failure.tl
[`cosmic.flags`]: ../cosmic/flags.tl
[`cosmic.html.markdown`]: ../cosmic/html/markdown.tl
[`cosmic.html.tree`]: ../cosmic/html/tree.tl
[`cosmic.html`]: ../cosmic/html.tl
[`cosmic.http.h1`]: ../cosmic/http/h1.tl
[`cosmic.http.server`]: ../cosmic/http/server.tl
[`cosmic.image`]: ../cosmic/image.tl
[`cosmic.json`]: ../cosmic/json.tl
[`cosmic.log`]: ../cosmic/log.tl
[`cosmic.net`]: ../cosmic/net.tl
[`cosmic.password`]: ../cosmic/password.tl
[`cosmic.poll`]: ../cosmic/poll.tl
[`cosmic.protobuf`]: ../cosmic/protobuf/init.tl
[`cosmic.rand`]: ../cosmic/rand.tl
[`cosmic.regex`]: ../cosmic/regex.tl
[`cosmic.sandbox.policy`]: ../cosmic/sandbox/policy.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`cosmic.shape`]: ../cosmic/shape.tl
[`cosmic.signal`]: ../cosmic/signal.tl
[`cosmic.stream`]: ../cosmic/stream.tl
[`cosmic.string`]: ../cosmic/string.tl
[`cosmic.tar`]: ../cosmic/tar.tl
[`cosmic.template`]: ../cosmic/template/init.tl
[`cosmic.test`]: ../cosmic/test.tl
[`cosmic.tls`]: ../cosmic/tls.tl
[`cosmic.url`]: ../cosmic/url.tl
[`cosmic.volume`]: ../cosmic/volume.tl
[`cosmic.web.htmx`]: ../cosmic/web/htmx.tl
[`cosmic.web.sse`]: ../cosmic/web/sse.tl
[`cosmic.web.static`]: ../cosmic/web/static.tl
[`cosmic.zip`]: ../cosmic/zip.tl
[`cosmic/relay/address.tl`]: ../cosmic/relay/address.tl
[`cosmic/sandbox/init.tl`]: ../cosmic/sandbox/init.tl
[`cosmic/sandbox/page.tl`]: ../cosmic/sandbox/page.tl
[`cosmic/sandbox/policy.tl`]: ../cosmic/sandbox/policy.tl
[`cosmic/signal.tl`]: ../cosmic/signal.tl
[`Csv.decode`]: ../cosmic/csv.tl
[`CsvFile.read`]: ../cosmic/csv/file.tl
[`doc/c.md`]: c.md
[`doc/guides/project.md`]: guides/project.md
[`doc/performance/aws-lc.md`]: performance/aws-lc.md
[`Fs.status`]: ../cosmic/fs.tl
[`Http.minimal_roots`]: ../cosmic/http/init.tl
[`internal.build.compile_reads`]: ../internal/build/compile_reads.tl
[`internal.build.computes`]: ../internal/build/computes.tl
[`internal.build.identity.apart_from_tool`]: ../internal/build/identity.tl
[`internal.build.importer.few`]: ../internal/build/importer.tl
[`internal.build.pipeline`]: ../internal/build/pipeline.tl
[`internal.build.refusals.uncarried_only`]: ../internal/build/refusals.tl
[`internal.cosmic.compiled`]: ../internal/cosmic/compiled.d.tl
[`internal.cosmic.globals`]: ../internal/cosmic/globals.d.tl
[`internal.cosmic.relay_start`]: ../internal/cosmic/relay_start.tl
[`internal.cosmic.resolver`]: ../internal/cosmic/resolver.tl
[`internal/build/aws_lc.zig`]: ../internal/build/aws_lc.zig
[`internal/build/embed.tl`]: ../internal/build/embed.tl
[`internal/build/marked_files.tl`]: ../internal/build/marked_files.tl
[`internal/build/markers.tl`]: ../internal/build/markers.tl
[`internal/build/positions.tl`]: ../internal/build/positions.tl
[`internal/build/seed.tl`]: ../internal/build/seed.tl
[`internal/build/vendor_libs.zig`]: ../internal/build/vendor_libs.zig
[`internal/build/wasm.zig`]: ../internal/build/wasm.zig
[`internal/build/wasm_program.tl`]: ../internal/build/wasm_program.tl
[`internal/cosmic/mounted_files.tl`]: ../internal/cosmic/mounted_files.tl
[`internal/cosmic/served_files.tl`]: ../internal/cosmic/served_files.tl
[`internal/cosmic/volume_calls.tl`]: ../internal/cosmic/volume_calls.tl
[`Json.TextLayout`]: ../cosmic/json.tl
[`lang.boundary_checks`]: ../lang/boundary_checks.tl
[`lang.lexer`]: ../lang/lexer.tl
[`Net.listen`]: ../cosmic/net.tl
[`Proc.find`]: ../cosmic/proc.tl
[`Rand.uuid`]: ../cosmic/rand.tl
[`Store.holds`]: ../cosmic/store.tl
[`Store.host_program`]: ../cosmic/store.tl
[`Store.own_database`]: ../cosmic/store.tl
[`X509.decode`]: ../cosmic/x509.tl
