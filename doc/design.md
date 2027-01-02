# cosmic

This document specifies the design. A part marked "intended" is not
built yet. Everything else is built.

cosmic is a runtime for building correct, self-contained command-line
software. One file holds the language runtime, the compiler and type
checker, the formatter, the test runner, the standard library, and the
documentation. It works offline on Linux and macOS. Programs written for
it ship the same way: one executable, built by cosmic, that carries
everything it needs.

The language is Teal, typed Lua. The runtime is Lua 5.5 in a C core. The
store is SQLite.

## promises

1. **No silent bugs.** Types never lie. Every fallible signature admits
   failure, and the checker has no escape hatch. Untrusted data enters
   through a declared shape. Documented behavior is verified behavior.
   Every example in a doc runs. The parsers that face untrusted input
   are fuzzed.
2. **Efficiency.** A builder with only the binary, human or agent,
   completes real work with less friction than on Python, Node, or Go.
   The measure is a fresh agent given the binary and nothing else,
   journaling what slowed it down.
3. **Self-sufficiency.** Everything needed and nothing to install. The
   same binary builds executables for every supported target, offline.

## principles

Stated once, applied everywhere. A proposal that violates one of these
argues with the principle, not with the reviewer.

1. **Size yields to consistent behavior across targets and to
   performance.** A bigger binary is paid once per download. A behavior
   that differs by OS is paid on every run, and so is a hot path left
   slow to save bytes. Intended: growth is named in the size report,
   never silent.
2. **Position is the manifest.** `*_test.tl` is a test, `cmd/<name>/` is
   a binary, and the root is the module root. Whether a file can be
   reached from outside its own directory is a question of position, not
   of its name. A directory's own entry file is the one path outside
   code may import. Every sibling beside it is reachable only from
   within that directory. There is no list to maintain, and none to go
   stale.
3. **Honest returns.** `(T) | (nil, Failure)` for a value,
   `(true) | (nil, Failure)` for an effect, two slots and nothing in a
   third. A nil first value is the failure, so `e!` takes either, and
   `false` is a value. A [`cosmic.failure`] holds the message, the path
   where there is one, the errno where a system call failed, and a
   `kind` (`other`, `system`, `parse`, `library`, `timeout`,
   `cancelled`, `mismatch`, `closed`). A caller acts on the cause and
   never matches the message text. A call that asks whether something is
   there returns that as a value ([`Fs.status`]'s `exists`,
   [`Store.holds`]), not as a failure. The stdlib moves to this shape
   one module at a time. A module not yet moved returns `T?, string` and
   `boolean, string`, which the checks on callers hold as well.
   Intended: one operation is one function, with no twin beside it that
   raises or returns a classified record ([`Proc.find`]'s failure
   carries the errno a shell's 126 and 127 tell apart). The raw binding
   table [`cosmic.sys`] is the one exception to the two slots: its C
   calls add the errno in a third slot. A stand-in that a module stores
   into that table in a binding's place returns as the binding does.
   Every other Teal function over the table folds its values back to
   two. A function a module exports returns one value, a failure pair,
   or a record. It never returns a bare tuple, whose later slots a
   caller drops as quietly as a reason. Raising or exiting carries a
   trailing reason and is exceptional by construction.
4. **No escape hatch in the type layer.** Casts are not allowed. `any`
   lives only where untrusted data enters, and a shape validator turns
   it into a record.
5. **The least tree that keeps its promises.** A module exists when the
   tier order pulls it and it earns its place.
6. **Status comes from running the check, never from a version number.**
   Enforcement is a property of the host. Intended: anything that can be
   half-enforced reports per section as `full`, `degraded`, or
   `skipped`. The report is what a conformance cell observed, not what
   an ABI probe returned.
7. **Pinned bootstrap seeds; offline builds once cached.** Source inputs
   are in the repository. A fresh clone acquires the cosmic release and
   the zig tarball that their pins name. It verifies their digests and
   caches them. The build needs no network once both are present.
8. **Docs are always right.** A disagreement between doc and code is
   fixed in the code. Every example runs or says why not. Tests run
   because they are defined. A gate's verdict is its exit code. An
   error-site hint beats a gotcha doc, and a gotcha doc beats guide
   prose.
9. **Obviously simple, correct, and essential.** A reader sees it, never
   derives it. A line of code proves itself on sight, and a sentence of
   prose is believed on the first read. Something that is merely true
   but needs tracing to trust has not met the bar, in code or in prose.
   It is a thing to rewrite, not to comment further.

## targets

Linux on x86_64 and aarch64, statically linked against musl. macOS on
aarch64 against libSystem. libSystem cannot be linked statically, but it
is always present, so the one-file property holds on both. Windows runs
the Linux binary under WSL2. Intel Macs are not a target. Apple has
named macOS 26 the last release for them, and no runner can test them
without Rosetta.

The x86_64 core is built for x86-64-v3. So the CPU needs AVX2, FMA, BMI1
and BMI2, F16C, LZCNT and MOVBE, and the kernel must enable AVX state.
That is Intel Haswell (2013) or AMD Excavator (2015) or newer mainstream
cores. It is not Atom-class or AVX-less Pentium and Celeron parts, which
are still sold without AVX2. This gives wide vectors and fused
multiply-add in the numeric kernels, especially vector search. It needs
no runtime dispatch, and leaves one core and one set of bytes to verify.
On an older CPU the core dies with SIGILL. The launcher does not read
the CPU's flags. That check would add cost to every start to report what
only a CPU from before 2013 lacks.

The aarch64 Linux core is built for Armv8.2-A with the dot-product and
half-precision floating-point extensions. It also takes what Armv8.1-A
brought: LSE atomics, rounding doubling multiply-add and CRC32. The CPU
needs all of them. That is Arm Cortex-A55 and A75 (2017) or newer, and
Neoverse N1 and newer (AWS Graviton2 and later, Ampere Altra, the Arm
runners GitHub hosts). It is also the Raspberry Pi 5 (Cortex-A76). It is
not Cortex-A53, A57, A72 or A73. So it is not the Raspberry Pi 3 and 4,
AWS Graviton1 or other boards from before 2017. This gives `sdot` for
the integer kernels, native half-precision arithmetic and
single-instruction atomics, with no runtime dispatch. The model is the
generic Armv8 one with those features added. So the code is not
scheduled for one chip, and the optional cryptographic extensions stay
off. An older CPU stops the core with SIGILL, as on x86_64. The aarch64
macOS core stays at Apple M1, the oldest Apple silicon Mac. The host
tools the build runs stay at each architecture's baseline. Their bytes
key the build's caches across runners.

Every release binary carries the core for all three targets, so any host
builds any target offline with nothing fetched. Each core is stored as
one zstd frame beside a small decoder stub for its target, about 40% of
the raw size. The POSIX launcher selects one by `uname`. It extracts and
verifies the core, and decodes the frame with the stub on a cold start.
It retains the artifact descriptor and executes a cached copy of the raw
core. A program `cosmic build` writes has the same portable prefix and
its own database suffix. `cosmic build --host` writes the running core
itself instead, with the program's database appended. That program
starts with no launcher, and runs only where that core does.
`cosmic pack` takes the launcher out of a portable program, keeping the
other cores beside the host one, and puts it back, byte for byte.

A target exists when three things hold:

- zig links it.
- A CI lane runs its full suite on it.
- Intended: the sandbox conformance matrix runs on it.

Nothing ships that nothing has run. A BSD that meets these three
conditions is a target. The syscall table and launcher are POSIX, so the
work is the CI lane, not another executable format writer.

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

The host language is C. Lua, SQLite, and the small libraries stay in the
C they ship as. One pinned zig is the compiler and the build for the C
core. `zig cc` cross-compiles all three targets from a Linux lane.
`build.zig` owns the C build graph: release and checked cores, the two
links that embed the coverage map, fixture programs, installation, and
the boot bridge. [`internal/build/vendor_libs.zig`] holds the vendored
libraries' source lists, flags, and targets.

A fourth core is for WebAssembly: wasm32-wasi with wasm exceptions.
Every portable program carries it, compressed, beside the other three,
but no launcher starts it. Instead, `cosmic build --arch wasi-wasm32`
and `cosmic pack` write a wasm module from it with the program's
database in its memory ([`internal/build/wasm_program.tl`]). It omits
the C code that needs a socket, a terminal, or the kernel's sandbox. In
[`core/wasm/system.c`], calling any of those fails with `ENOSYS`.
[`internal/build/wasm.zig`] lists what it omits and which flags it
needs. Its cryptography is AWS-LC's portable C, written to take no
branch or index from a secret. A wasm engine makes no such guarantee for
the code it compiles, so timing guarantees are weaker there than in a
native core.

In a browser page, nothing may block. The wasm core runs its main
function in a coroutine and yields on a wait. `cosmic_wasm_start` and
`cosmic_wasm_resume` return -1 while the program waits, and the host
reads what it waits for from `cosmic_wasm_waiting`
([`core/wasm/entry.c`]). [`cosmic.poll`] can wait this way in the main
function and in its own tasks. In another coroutine, or under a C call,
the host pauses the program with JSPI or holds its worker, and the wait
raises where the host can do neither. A host without this mechanism calls `_start`, where a wait
blocks.

[`core/wasm/host.mjs`] is the host for a web worker and for Node. A
program opens a stream by opening `/dev/url/` followed by a URL
(WebSocket support is built in). [`cosmic.net`] and [`cosmic.http`] open
`tcp:<host>:<port>` or `tls:<host>:<port>` where they would dial. The
page decides where the stream leads and handles TLS. For `tls:`,
`fetched` in [`core/wasm/worker_http.mjs`] uses `fetch` to make the
request in a page and at Cloudflare. Because a browser hides a redirect
target, `fetched` follows the redirect in a page to find the target, and
the program then follows it by its own rules. A redirected request that
carries a key or a body fails. [`Net.listen`] opens
`listen:<host>:<port>:<backlog>`, a loopback port shared by the programs
of one host. Programs reach it with `tcp:` and a loopback address, and
the page reaches it through the host's `connect`, so a web server runs
unchanged. Its connections do not report the peer's port or user, and
they close both directions together.
The socket file of a program that listens at a path is a plain file that
names a port of this loopback, past those of an address. Any other Unix
socket opens `unix:<path>`, and the path may be a link to it. The page
puts one at a path (`offer_socket`), where a program finds it as a
file too. [`core/wasm/services.mjs`] does that in `/srv` with the
services of `cosmic machine --page`.

`PrivateFiles` stores files in the browser's private storage.
`SharedFiles` puts databases from those files in shared memory, along
with their locks, so programs in separate workers can share them.
[`cosmic.volume`] stores a tree of files in one database, both there and
on other systems. A mounted volume replaces the file functions of
`cosmic.sys` for its paths ([`internal/cosmic/volume_calls.tl`]), so
every module above them reads and writes the volume. When no volume is
mounted, those functions are the core's own. Because SQLite makes its
file calls in C, a mounted volume provides a VFS that calls the same
functions ([`core/volume_vfs.c`]). A database can therefore live inside
a volume, with SQLite's locks taken on a system file beside the volume's
own. A program started by [`cosmic.child`] mounts its parent's volumes
from an environment variable before its main module runs.

A mount is a name for the files of a volume, those that a program
serves, or a directory of the system. [`Directory.bind`] and
[`Directory.unmount`] ([`cosmic.directory`]) change the names of a program
and of those that it starts, and a bind on `/` leaves only what is in
one directory. Several mounts at one directory are a union: each lookup
asks them in turn for the first part of the path beneath it, so a name
that one of them gets later is there at once. The databases that are
open keep the names from before the first such change: SQLite and the
volumes look theirs up in that older list.

In a page and its app, the host holds what starts under a new root to
its mounts. The program that starts it writes them as a policy
([`internal/cosmic/reach.tl`]), and the host refuses each other file and
address. Where a directory of a server's files is mounted, the host
sends the server a limit ahead of what the program says, and the server
keeps the connection to that directory
([`internal/cosmic/ninep_parts.tl`]). So a program cannot ask for more.

A program can also serve the files of a directory itself
([`cosmic.directory`]). They are mounted as a volume's are
([`internal/cosmic/mounted_files.tl`]). In that program the calls run
its functions. Another program asks them over 9P2000.L, on one
connection for all its tasks: a unix socket, or in a page a loopback
port ([`internal/cosmic/ninep_client.tl`],
[`internal/cosmic/ninep_server.tl`]). The requests that a call needs go
together, so a small read is one trip. A task that waits for a reply is
parked, and a read can wait for as long as the server has nothing to
say. A client and a server that agree on the version `9P2000.L.cosmic`
differ from the standard. A refusal carries the words of the function
that refused. The server says which files are steady: once such a file
is open, it changes only by who has it open. An open to read asks for
the beginning of the file at once, by a read at the offset -1, which the
server refuses for a file that is neither steady nor of a disk. The server also
answers plain 9P2000 (Styx), for the clients of Plan 9, of Inferno and of
most Go programs. A web server
can give the same files to other computers, as the bytes of a WebSocket
([`internal/cosmic/ninep_websocket.tl`]).

A program can serve a whole volume in the same way
([`internal/cosmic/volume_server.tl`]). The programs that it starts then
open no database and need no key: they make, link and change files by
asking ([`internal/cosmic/disk_files.tl`]). Nothing of a file is kept in
them, as others change it too. Only what wants the whole file at once,
as [`Fs.read`] and a `cat` in the shell do, gets the bytes of a small one with the open. The server gives a link as it is, and the
client follows it by its own names.

[`Fs.write`] and [`Fs.save`] send a whole file in one message, and the
server puts it in the place of the old one. A file that is too long for
one message takes the calls that a file of the system takes.

For a server that is far away, the program that mounts can keep what it
reads ([`Directory.mount`] with `cache`,
[`internal/cosmic/cache_tree.tl`]). The cache is between the far disk and
the programs here, and it serves them as a disk itself. It asks ahead for
the folders and small files that a walk comes to. A volume tells its
clients which files changed, in the reply to a request that waits, and
the cache forgets those. So does [`cosmic.fs.srv`], which has the system
watch each folder that was asked for
([`internal/cosmic/name_watch.tl`]). Any other server is asked at each
look and each open.

The server also keeps the locks of files and those that SQLite takes of a
database, by a Tlock. So all programs that have the volume, and the one
that serves it, can share a database there. A lock belongs to an open
file, and goes with it or with its program. On a computer, the programs
also take SQLite's locks at a file of the system, in a folder beside the
volume's file, whose path they get with the socket's. Who reads asks for a
lock only there, which is no message, and the memory that a write-ahead log needs is beside that
file. So programs share a database in write-ahead mode, and a read of pages
that the program still has asks the server nothing. Who writes needs the server's lock too: the
system frees the locks of a program that was killed, and the server may
still have a last write of it to do. A program of another computer, which
comes by the service `disk` of a machine, cannot take the locks at that
file. The server takes them for it ([`internal/cosmic/volume_tree.tl`]), so
it can use a database, but not one in write-ahead mode that a program of
the machine has open. A page has only the server's locks,
and no such log. While SQLite holds a lock, the
client reads a database ahead, because nobody else can write it. SQLite's
calls cannot wait for a task, so they have a connection of their own. The
program that serves must not hold its thread at a lock, as `db:exec` does:
the other program lets go of it by a message that only a task here can
take. `db:run` and `db:transact` let the tasks run.
`cosmic machine FILE` opens its disk `exclusive` and
gives it to its programs so, in a page and in an app too, and no
program gets its key. It also serves
the snapshots of the disk, as the service `dump` at `/dev/machine`, because no other program can open
them: views in the same connection show each one
([`internal/cosmic/volume_history.tl`]). An `ATTACH` needs a
whole path where tasks write meanwhile, as the current directory is asked
for on the tasks' connection. In a page, only
a program that opens a database there with `exclusive` can have a
write-ahead log for it. No other program can have the volume's file open:
the server would not see its locks.

It tells of changes too, for [`cosmic.watch`]. Each watch has one more
connection to it, with a question that the server answers
once its volume has changed. The program then asks for the marks of the
files that it watches, as it does with a volume of its own.

A client can give `cosmic machine` a person's API keys
([`internal/cosmic/machine_keys.tl`]). The machine's programs reach
https hosts through its proxy on the loopback. The program sends
`key:HOST` in an authorization header, and the machine makes that
request again with the key, as a sandbox's relay does for a `credential`
grant.

On a computer, the person's own keys are a service,
[`cosmic.factotum.srv`], with the database
`~/.config/cosmic/keys.db`. `cosmic machine` runs it, and gives it a
proxy of the same kind, which asks the database at each connection. All
programs of the machine have the variables of that proxy. A machine that
gets keys from its client starts another proxy, which has both kinds of
keys and does not go through the first one. A machine with a name
(`--name`) has a database of its own in its directory, and not the
person's. The service also signs the
person in to GitHub by OAuth's device flow, when a program writes the
host to its file `signin`. It renews the token when a connection needs
it, in a transaction, so that only one process renews.

An app runs the same service for its machine with `--keys FILE`, on a
database that is always encrypted, because the machine's programs may
be able to read the file. The app writes the key of the database to the
machine's input, after the key of the disk.

The client can also name services that the person signs in to
([`internal/cosmic/machine_sign_ins.tl`]). A program then makes the
sign-in by OAuth's device flow, and the machine takes the token out of
the service's answer, keeps it as the key for the service's host, and
renews it. The client stores what the machine tells it, for the next
machine.

[`cosmic.watch`] waits for files to change, with one queue of the system
([`core/watch.c`]): inotify on Linux, a kqueue on macOS, and in a page a
stream that the host fills. A mounted volume adds its files to the same
queue. The system tells of a write to the volume's log, whoever makes
it, and [`internal/cosmic/volume_calls.tl`] then compares each watched
file's time of change, which moves on with every change. No queue of the
system can hold a connection, so a watcher waits for those of served
volumes beside it ([`internal/cosmic/watch_also.tl`]).

A database that [`cosmic.sqlite`] opens with a key has another VFS under
SQLite ([`core/sealed_vfs.c`]). It seals each page, and each frame of
the log and the journal, as it goes to disk, bound to its place. A
volume passes its key on and knows no more of it. A child gets the keys
of its parent's volumes through a pipe, because others can read an
environment. In a page, [`core/wasm/passkey.mjs`] makes such a key from
a passkey, and the page gives it to the program.

A page keeps a person's API keys outside of its host
([`core/wasm/keys.mjs`]). A program sends `key:HOST` in an authorization
header. `Keys` asks `cosmic machine --keys`, in a host of its own, for
the key of each such request before the browser makes it
([`cosmic.factotum.page`]). That program runs the same service as on a
computer, and the page leads its programs to the service's files. So the
programs, whose memory the page saves, never share a host with a key.
The database is in a store of its own. It is encrypted if the page is
locked, with a key that the page derives from that of the passkey. The
program starts at the first use, and not while there are no keys.

A large program does not need to download in full before it starts.
`cosmic pack --page` splits its database into parts, placing what
startup loads first ([`internal/build/page_parts.tl`]), and
`PartedBytes` loads each part when SQLite reads a page from it. The
order comes from the program's import graph rather than a profiling run,
so packing never runs the program.

With `--app`, the page also gets a service worker
([`core/wasm/app/offline.js`]) and a list of the SHA-256 of every file
that `--online` does not leave out.
Each load asks the network for that list and the page, and takes each
file from what the browser keeps under its digest, so it also works
without a network. The program's index names the digest of each part, and
a part is asked for with it, so the service worker never mixes parts of
two versions. Over a slow network this is also
the fastest reload, because no kept file is asked about.

A page can also offer a virtual file whose bytes it generates on demand
(`Host.offer`). Opening it opens a stream. An open, read, or write
pauses the program inside that call until the page responds, in any
coroutine and under C, using JSPI (`WebAssembly.Suspending`). The whole
program pauses, including its tasks, and a shell receives no Ctrl-C, so
the page must respond quickly. In a browser without JSPI, `Host.PAUSES`
is false and the page cannot offer such files. `Host.offer_numbers`
provides a directory with one such file per port. It does not list those
files, because each open starts a connection.

The host supports processes too. A program requests one through files
under `/dev/process/` ([`core/wasm/process.c`]), so a host without
processes returns `ENOSYS` and the module needs no extra imports. A
child is another instance of the core in the same worker, running on
another cosmic database and sharing its parent's files, pipes, and
locks. Only one instance runs at a time: a child runs while the others
wait, so nothing can preempt a busy process. With the `workers` option,
in a page whose headers isolate it from others, each process gets its
own worker instead. It calls the host over shared memory while its
thread blocks. Processes then run in parallel, a page can offer files in
any browser, and a signal can stop a busy process. A call that the host
answers at once takes about 3 µs, because the host and the program each
look for the other's word for a moment before their thread sleeps.
Reading the program's own database needs no host call. A process keeps
its shared lock of up to 16 other SQLite databases between two reads,
as a lease. A read then calls the host only for pages that it does not
hold: to take the lock and look for a journal is about twenty calls. A
database whose bytes several pages share has no lease. The host takes a lease back by
itself when another process asks to write
([`core/wasm/leases.c`]). When a process
ends, its worker runs the next one. A signal stops a waiting process or
wakes one that catches it ([`cosmic/signal.tl`]), except for a process
running elsewhere, which it always stops.

A sleep in C, such as SQLite waiting for a lock, pauses the program with
JSPI, so the process that holds the lock can run. Without JSPI, or in a
program that a page starts by itself (js/core.js), the sleep blocks all
other processes. Because a busy process blocks all others, the page can
run a child elsewhere with the host's `away` option. The desktop gives
each shell program and each agent-started program its own web worker and
copy of the files, and can stop it while it runs. The host connects its
standard streams, exit status, and policy to the start request. A pipe
buffers up to 64 MB of unread data before refusing writes. A file keeps
the mode it was given, as Linux does for root. Mode bits are enforced
only when starting a program, which requires execute permission.
Starting a process with different credentials or a terminal is refused.

When a program starts with a policy, the host enforces it because every
file, stream, process, and signal goes through the host
([`cosmic/sandbox/page.tl`], and `Policy` in host.mjs). Any child
started by a restricted program inherits its policies, and every call
must be allowed by all of them. The host enforces `path` grants
(`rwxc`), `at_most`, `connect`, and the `fork` and `fattr` entries of
`calls`. Starting a program fails if its policy includes anything the
host cannot enforce, such as `isolate`, `limits`, or `credential`. Files
are checked by real path rather than by inode as on Linux. A name in
`connect` is checked as the program gives it, while the page decides
where it leads. A restricted program therefore reaches a host only
through a scheme that the page marks `direct` (one that follows no
redirect). All programs on a host run the same core, and each has its
own memory. A policy limits what a program can reach, not the time or
memory it uses.

`cosmic test` runs in a page too, with the same test worker code
([`internal/build/test_worker.tl`]). A test that needs a feature absent
from a page, such as a socket, a named pipe, or a watched signal,
is skipped with the reason. Either a probe detects the missing feature
before the test starts, or the test fails after a call returns `ENOSYS`,
and the worker reports the call and the test message
([`internal/build/test_worker.tl`]). A call that cosmic can fall back
from, such as `copy_file_range`, triggers a skip only when the test's
failure message says the call is absent.

`PrivateFiles` keeps a pool of files open from startup because the
browser only opens files asynchronously and SQLite cannot wait. A log
makes multi-file changes atomic, so a closed tab or power loss leaves
either the old state or the new. A write reserves its space in the
browser's quota before it is accepted and is refused when the quota is
full, so accepted bytes can be committed, and files can still be read,
changed, and removed. The journal of a database reserves 1 MiB with its
first write and keeps them, because SQLite needs a journal to remove what
fills a disk. A volume deletes a large file in several transactions, each
with a short journal. Reserved space that no commit used is zeros at the end of a
file. A database in shared memory (`SharedFiles`) reserves only at the
commit. Each block is sealed with XChaCha20-Poly1305 and bound to its
pool, file, and offset. This does
not hide or detect file counts, file lengths, rollback to an older copy
of a file or block, or file truncation. Other code in the same origin is
trusted.

`Disk` ([`core/wasm/disk.mjs`]) is a second store, for one database that
one program has for itself ([`Volume.open`] with `exclusive`). The keys
of a page are in one. The program that will own a page's other storage
is to use it too.
SQLite keeps a write-ahead log there, which needs no shared memory with
one owner. That log says which commits are whole, so the store has none
of its own, and no cipher either: the volume's key seals the pages. It
gathers the pages of a commit into one write of
the log. In Chromium, a small file is written in 1.8 ms, against 3.6 ms in
`PrivateFiles`, and one of 256 kB in 7 ms, against 14.

[`core/wasm/host_check.mjs`] interrupts both stores at random points and
verifies the remaining state.
[`core/wasm/page_check.mjs`] runs a `cosmic pack --page` page in Safari,
Firefox, and Chrome, where cosmic checks and runs a program whose files
persist across a reload, where a worker that writes to a `Disk` is ended
at random moments, and where the app starts with its server stopped.

A reload ends every worker of a page. `Host.save` writes the whole
machine into the pool first, and `Host.resume` goes on from there in the
next page. A program that waits has nothing on the stack of wasm, since
its Lua coroutine has yielded, so its linear memory is all of it. The
host adds what it holds for the programs: descriptors, pipes, locks,
connections within the page, and files in memory. A program that comes
to no wait within 2 s after the others is ended: one that computes,
or waits in another coroutine or under a call of C. A connection that
leaves the page is reset. An image is used once, only by the same cosmic
in a page that grants the same, and is gone as soon as a file of a
mounted pool changes: a program that went on from an older one would
hold what the files do not, or repeat its random numbers. It is sealed
with AES-GCM, which browsers do in machine code, by a key derived from
the pool's.

An app that may start no process, as on a phone, runs programs with the
native host ([`core/native/host.h`]). `bin/zig build native-host`
translates the wasm core to C with wabt's wasm2c
([`internal/build/native_host.zig`]) and compiles it with the host, as
`cosmic-host` for this machine and for macOS, and as the library that an
app links, for iOS too. A boot does not build it, and a pull request
builds `native-host-here`: the program for its machine alone.
Each program is an instance of the core in a thread of its own, and all
are in one process of the system. The host answers the same calls as
host.mjs, with the system's files, pipes and sockets. Its table of
processes, its record locks, its loopback ports and its policies are its
own, because the system sees one process. A stopped program ends at its
next access of memory, whose size is then 0. The host has no `tls:`
scheme, so cosmic speaks TLS itself over `tcp:`. Both hosts pass the
cases of [`core/wasm/host_cases.json`]; [`core/native/host_check.tl`]
runs them in the native one.

`cosmic_host_save` writes the native host's programs to a file, and
`cosmic_host_resume` goes on with them in a later process, as a page
does over a reload ([`core/native/image.c`]). It checks that the core,
the program's words and the policies are the same, and that each file
that a program has open is as it was. A file with no name any more is in
the image. The image holds the programs' memory, with any key that is
there, so it is sealed with XChaCha20-Poly1305 by a key that the app
keeps ([`core/native/seal.c`]).

Both hosts keep programs and pipes in code of their own. One kernel in C
is to take its place ([`core/kernel/kernel.h`]), compiled to wasm for a
page and into an app. So far only its tests use it. Each boot runs them.

The same host runs a web server as a Cloudflare Worker
([`core/wasm/worker.mjs`]). One Durable Object holds the program and
forwards each request to its listening port. Files under `/data` are
stored as rows in the object's SQLite database. Writes stay in memory
until the program waits or sends output, and then commit in one
transaction. A response therefore never reports unsaved data, stopping
at any moment leaves a consistent state, and syncs cost nothing. An idle
object is evicted from memory with no signal and costs nothing until the
next request starts it, so the host sets no timer for an open-ended
wait. The clock does not advance while the thread runs, so a sleep
inside a C call returns at once. With `COPIES` set to `near`, Cloudflare
creates an object near each location that receives requests, and `/data`
stays in memory. Running the program directly in the Worker would
cold-start too often, because startup takes more than the 10 ms of CPU
time that the free plan allows per request.

A D1 database or KV namespace bound to the Worker is served at
`https://stores.internal` ([`core/wasm/worker_stores.mjs`]) using
Cloudflare's own API format, so [`cosmic.cloudflare.d1`] and
[`cosmic.cloudflare.kv`] work the same way in a Worker and on a server.
Each start generates a new key for that endpoint, so a URL supplied by a
visitor cannot reach a store. A deploy ([`cosmic.cloudflare`]) keeps no
local state file, because local state can be lost, go stale, or diverge
between two people. Instead, it queries Cloudflare each time, finds
stores by name, tags each Worker with its app, and records the content
hash on each version. It updates only what differs, detects manual
changes or rollbacks, and never touches a Worker outside the app. It
deletes nothing unless a line names it. None of this needs JSPI.
[`core/wasm/worker_check.mjs`] tests this in Cloudflare's own runtime
and stops the runtime mid-response.

zig's bundled musl is the libc on Linux, and its libSystem stubs are the
link target on macOS. The zig pin is therefore the libc pin. A file
lists the zig version and the sha256 of each host's tarball. [`bin/zig`]
hands off to [`internal/build/zig.tl`]. The pinned bootstrap cosmic runs
that file standalone to fetch zig into a cache, verify it, and exec it.
On a cache miss, it runs [`internal/build/zig_fetch.tl`] standalone to
do the fetch. That keeps download and unpack code out of the import
closure of internal/build/zig.tl, which the C checks require. The fetch
tries this project's own copy of the release first, then ziglang.org,
retrying in rounds. Because the sha256 is what is trusted, either source
works. `build.zig` compares `builtin.zig_version` against the pin at
comptime and refuses any other version by name. The `.zon` manifest's
minimum-version field is not enforced for a root package, and nothing
relies on it. CI runs the same script, so nothing runs any zig other
than the pinned bytes.

The three shipped images are built ReleaseFast with `.strip = true`.
That makes a build byte-identical across build paths on both ELF and
Mach-O. Debug info carries the absolute path, and a content-derived
Mach-O UUID depends on it.

Every lane builds one more core for its own host, in ReleaseSafe with
`sanitize_c = .full`. That enables undefined-behavior checking with a
message and a stack trace instead of a bare trap. This checked core
targets the host's shipped target rather than the host's own libc:
static musl on Linux and libSystem on macOS. The checks therefore run
against the shipped libc, and its floating-point results match the
release core. (A glibc host's libm chooses FMA variants by processor and
can round the last bit differently.) Every runner of an architecture
builds its checked core for the same target, regardless of the runner's
libc. Its bytes still carry the build path (see below). glibc's headers
would add null-argument and `_FORTIFY_SOURCE` checks, which musl's
headers lack. A `TODO:` above the checked core in `build.zig` for each
check explains how a force-included header would recover them.

`bin/zig build sanitized` stages the tree as a boot does, using the
host's release core. The checked core then assembles
`sanitized/bin/cosmic` in the build directory, embedding itself beside
the release cores a boot carries: the host's alone, or all of them under
`-Dboot-cores=all`, which CI passes. Scheduled runs, manual runs, and
pushes to main build that checked artifact on every platform leg and
verify its embedded core bytes. A train does both on linux-x86_64 alone.
The `checked` job on linux-x86_64 runs the test suite on the checked
core under a 2100-second limit, with full undefined-behavior checking
and coverage collection enabled. It runs the whole suite on scheduled
and manual runs, one quarter on a train that does not touch the core's
build ([`internal/ci/train_suites.tl`]), and nothing on a push to main.
main's weekly run and a manual run with `every_test` run every test. The
others run only tests whose sandboxed verdict does not stand from an
earlier run ([`internal/ci/orchestration.tl`]'s `stands`).

`bin/zig build sanitized -Daddress-sanitizer=<runtime>` also builds the
checked core with AddressSanitizer on x86_64 Linux. zig ships no runtime
for it, so the core links clang's runtime and glibc. The weekly fuzz run
uses that core, and no release takes a byte from it
([0005](decisions/0005-memory-safety-lane.md)). Intended: a
`cosmic-debug` asset (the sanitized build) is published beside the
release. It waits for a way to distribute one fat, cross-platform debug
build. Because it is unstripped, every runner builds it at one fixed
path so no runner's path appears in its bytes.

The C layer is POSIX plus a declared platform seam. There is no
signalfd, epoll, or procfs outside modules guarded as Linux-only, and
inotify has a kqueue beside it in one file ([`core/watch.c`]).

### the line between C and Teal

The core is a syscall table plus a few vendored libraries. Anything with
a policy in it is Teal, stored once in the database and shared by every
target.

Native, per target:

- The Lua VM and SQLite.
- AWS-LC for TLS, hashing, HMAC, authenticated encryption, X25519,
  ML-KEM, big-integer arithmetic, and Ed25519, P-256 ECDSA, RSA and
  ML-DSA signatures.
- sha1dc for SHA-1 with collision detection, as git names objects.
- Wuffs to read deflate, zlib, xz, bzip2, PNG, JPEG, GIF and WebP and to
  hash CRC-32. Its C is generated from a language whose compiler proves
  that no index leaves its bounds. It has no encoders.
- The core's own compressors: deflate ([`core/deflate.c`]), which writes
  zlib, gzip, zip and PNG; xz ([`core/xz.c`]); and bzip2
  ([`core/bzip2.c`]).
- zstd both ways.
- mimalloc as the Linux cores' malloc: zig's libc malloc keeps every
  page it has used, and mimalloc returns freed pages to the kernel.
- The core's own regex engine ([`cosmic.regex`]).
- scrypt, its own C, for passwords ([`cosmic.password`]).
- The syscall table, the database VFS and the entry.

Measured stripped on x86_64 musl: Lua is 360 KB, SQLite with the flags
below is 1.1 MB, and FTS5 is another 222 KB. Lua and SQLite together in
one static binary take 1.4 MB. Three carried cores were on the order of
6 MB per shipped binary with Mbed TLS, before any Teal. AWS-LC adds 2 to
3 MB to each core ([`doc/performance/aws-lc.md`]). Intended: the size
report carries that per component.

The syscall table is one C function per syscall, with the same signature
on Linux and macOS. It is written by hand in one strict shape in an
annotated header, and each entry names its arity. There are two headers
in the same grammar:

- [`core/syscalls.h`] for the public table, [`cosmic.sys`].
- [`core/process.h`] for the raw process table,
  [`internal.cosmic.process`]: the calls that start, feed and reap a
  child, hold a process to a sandbox, watch signals, look up accounts
  and relaunch. Only cosmic's own tree may require it. In the standard
  library, [`cosmic.child`], [`cosmic.proc`], [`cosmic.poll`],
  [`cosmic.signal`], [`cosmic.sandbox`] and [`cosmic.http.h1`] do. In
  internal/build, the modules that start, hold or run a test's worker
  do, along with [`internal/build/compile_fanout.tl`]. So do tests,
  their fixtures and their fakes.

The annotation grammar is LuaCATS: `---@param`, `---@return`,
`---@class`, `---@field`. The cosmopolitan fork's `definitions.lua`
proved that grammar on this exact job. The Teal declaration and the doc
row for each function are generated from its header when the core first
runs over the tree. The generator refuses, by name, a function whose
annotation is incomplete. It also refuses one whose parameter count
disagrees with the arity, or whose returns are not one value or the
fallible three. A binding cannot exist without its type, and the C
surface cannot grow without a diff in one of those headers. The module
tables are filled from those same entries. Each entry is an X-macro that
[`core/syscalls.c`] expands, so there is no second list to drift from
them.

Argument-shape errors raise. Runtime failures return plain values:
`nil, err, errno` for a value and `false, err, errno` for an effect.
That errno in a third slot belongs to these two tables alone. It is the
one exception to the two slots of honest returns. A Teal function over a
binding reads the errno where it needs one, and returns in two slots
itself. In cosmic's own modules, the build refuses a fallible Teal
function that declares a third slot. The one exception is a stand-in
stored into the table itself, which returns as the binding it replaces.

Intended: `posix` is a reserved name of a different kind, not of privacy
but of scope. A module lives under `cosmic.posix.` when its whole job is
exposing a POSIX standard's vocabulary directly: names and numeric
codes, rather than cosmic's own abstraction over it. `posix.errno` and
`posix.signal` are to be the first two. The built modules nearest them
are [`cosmic.errno`] and [`cosmic.signal`], which are not under
`cosmic.posix.`. A module that builds an abstraction on top of a
standard call stays where it is: `fs` over `open`, `poll` over
`poll(2)`.

Nothing is borrowed from the libc where semantics are observable: regex,
DNS resolution, anything locale-shaped. musl and libSystem agree on
`open`. They do not agree on `regcomp`'s corners or `getaddrinfo`'s
ordering.

The regex engine is the core's own C (core/regex.c), compiled the same
on both OSes ([`cosmic.regex`]). It is a Pike VM. It runs every pattern
in time linear in the text, so an untrusted pattern cannot make it
backtrack forever. The core does not use musl's TRE-derived engine
because it matches POSIX leftmost-longest, its backreferences backtrack,
and it has no named groups. The core's engine reads RE2's syntax and
matches leftmost-first, as Perl does, without backreferences or
lookaround.

DNS is a stub resolver in Teal ([`internal.cosmic.resolver`]), the same
on every target, in place of each libc's `getaddrinfo`. It waits through
[`cosmic.poll`], and reads `/etc/resolv.conf`, `/etc/nsswitch.conf` and
`/etc/hosts`. On macOS, configd writes that `resolv.conf` for the
default resolver, so a server a VPN gives for one domain alone is not
asked. A lookup that names its own servers reads only the hosts file.
The sandbox's network relay asks the servers its starter read once, so
neither its policy nor its Seatbelt profile grants the other files
([`internal.cosmic.relay_start`]).

Write features in Teal by default. Filesystem policy (walk, find, atomic
write), child processes above spawn and wait, sandbox policy over raw
enforcement syscalls, URL, SSE, tar, the zip directory, and the whole
artifact build are all in Teal. Use C only when two conditions hold: a
benchmark on a real scenario shows that Teal is too slow, and a fuzzed,
vendorable C implementation exists.

- DNS and HTTP are in Teal, over [`cosmic.net`].
- The core's Wuffs reader ([`core/jsontape.wuffs`]) parses JSON on the
  first condition: every program that talks to a service parses JSON. It
  reads RFC 8259 by default, supports JSON5 when a caller requests it
  for a single read, and keeps 64-bit integers exact. It writes tokens
  to a 16 KB tape as often as the input fills it. The core's C builds
  the Lua values from that tape, so no second copy of the document
  stands beside those values, however large the text is. It runs in 0.86
  to 1.13 times the time of yyjson over 13 documents. [`core/shortest.c`] finds each float's
  shortest digits for JSON and Lua's `tostring`.
- The Protocol Buffers wire format uses C on both conditions. On an
  845-byte message with a hundred fields, a hand-written decoder takes
  180 µs on the Teal reader and 35 µs on the core's reader. Writing
  the same message field by field takes 75 µs in Teal and 25 µs in C.
  Wuffs ([`core/protobuf.wuffs`]) reads the bytes for the bounds proof
  alone, since a C loop is about as fast: every read stays inside the
  input and each parsed length fits in it. The core's C indexes those
  fields, returns each by number and type ([`cosmic.protobuf`]), and
  encodes messages. Its output is tested against the bytes that the
  reference implementation writes. The reader refuses a varint whose tenth byte holds more than
  the 64th bit.
- The core's Wuffs reader ([`core/xml.wuffs`]) parses XML on both
  conditions: input comes from anywhere, and Teal would loop over every
  byte. It finds whole tokens. The core's C ([`core/xml.c`]) tracks open
  elements and namespaces and appends events, all under one `lua_pcall`.
  The reader skips a document type that names a file and refuses one
  that holds declarations. Because no text can expand, no expansion
  limit is needed.
- The core's Wuffs tokenizer ([`core/tags.wuffs`]) finds HTML tokens
  (tags, text, and comments) on both conditions: a page comes from
  anywhere, and tokenization reads a byte at a time across about 80
  states and 2,125 named characters. Every input produces tokens, so the
  tokenizer refuses nothing. Teal builds the tree ([`cosmic.html.tree`])
  following the HTML standard's steps and tells the tokenizer how to
  read text after a tag. Its limit is on work rather than size or depth:
  those steps can take quadratic time, while a real page takes under one
  step per byte. [`cosmic.html.markdown`] writes that tree as Markdown
  in Teal. It reads no bytes of the page's syntax and escapes every
  word.
- JSON's fractured layout ([`Json.TextLayout`]) uses the core's C on the
  first condition alone, because it passes over every byte of a large
  text. On a 10 MB document, the layout takes 3.1 s in Teal and 0.26 s
  in C. Even a `text:find('[%[{"%],:}]', i)` loop over that text takes
  0.47 s, nearly twice the whole layout in C. Teal that does a token's
  work at each byte runs at about 3 MB/s, so measure before writing such
  a pass in Teal. The tree's JSON fuzz tests hold the C to its rules
  ([`cosmic.json`]'s fuzz test runs the layout).
- The core's C ([`core/lexer.c`]) reads the lexer's common tokens:
  names, operators, brackets, plain strings, decimal integers, and line
  comments. It does so on the first condition alone, for the same
  reason. A full
  `cosmic check .` lexes each file several times. [`lang.lexer`] reads
  every other token and produces every error. Over 1.8 MB of the tree's
  source, lexing takes 159 ms in Teal and 64 ms with C. The lexer's fuzz
  test checks that the tokens from both tile any source.
- The core's Wuffs decoder ([`core/hpack.wuffs`]) handles the Huffman
  code of HTTP/2 header text on both conditions: it is hot, and a peer
  writes those bytes before signing in. Reading a connection's first 8
  header fields takes 69 us in Teal and 11 us in Wuffs. Teal keeps the
  header tables and every limit. The Wuffs compiler proves each index
  and each sum in bounds. [`doc/c.md`] explains how such a file is
  maintained.
- The core's Wuffs code ([`core/chunks.wuffs`]) joins the plain chunks
  of a chunked HTTP/1.1 body that need no judgement, for the same
  reasons. Reading 64 chunks of 1 KiB takes 205 us in Teal and 40 us in
  Wuffs. Teal reads every other chunk, makes every refusal, and keeps
  every limit.
- Wuffs ([`core/fields.wuffs`]) also reads the HTTP/1.1 header lines
  that need no judgement, for the bounds proof alone, since C reads them
  about as fast. Teal reads every other line and makes every refusal.
- Wuffs ([`core/delta.wuffs`]) applies Git deltas for the same two
  reasons: a remote pack holds one for about every second object, and
  nobody has checked it yet. Applying a delta to a 60 KiB file in 3,000
  small steps takes 715 us in Teal and 42 us in Wuffs. Indexing a 25 MB
  pack with 4,100 deltas takes 2.5 s in Teal and 1.7 s with Wuffs. Teal
  keeps the limit on a result's size and the walk from a delta to its
  base.
- Wuffs ([`core/dns.wuffs`]) reads DNS messages, because a name server
  or anyone on the network with multicast DNS writes them. Reading a
  157-byte response with four addresses takes 50 us in Teal and 11 us in
  Wuffs. Reading a 2,784-byte response with 60 addresses takes 870 us in
  Teal and 114 us in Wuffs. C builds the tables, and Teal writes
  messages.

the benchmark harness, not taste, moves a module across the line in
either direction.

### the lua surface

The global environment holds Lua's pure libraries and nothing that
reaches outside the process: `string`, `table`, `math`, `utf8`,
`coroutine`, and the base functions minus `dofile` and `loadfile`.
`math.floor` and `math.ceil` return an integer or raise. Standard Lua
returns a float when no integer equals the result. `table.sort` with a
comparator sorts a copy and writes it back. A comparator that modifies
the list sees only what the list held, and a comparator that raises
leaves the list as it was. `package` keeps `loaded`, `preload`, and
`searchers`, and its single searcher reads the database. `path`,
`cpath`, `loadlib`, and `searchpath` do not exist. Reading or writing
any of them raises an error that says what to use instead, and the
checker refuses them. A `require` of `io`, `os`, or `debug` does the
same. `io`, `os`, and `debug` are not globals.

Files, standard streams, environment, time, and processes live in
[`cosmic.fs`], [`cosmic.env`], [`cosmic.clock`], [`cosmic.time`], and
[`cosmic.proc`]. All of them go through the syscall table, so the same
call behaves the same on both OSes and the sandbox has one entry point.
`print` writes through the syscall table, and `fs` writes to a stream
without a newline. [`cosmic.errors`] exposes a traceback for error
reporting. The coverage collector is a C hook behind a private binding,
and `debug` itself is never opened.

A missing name raises an error that names its replacement module.
Reading `io`, `os`, or `debug` returns a stand-in table, so `if os then`
is true. Using a field on that table raises at the use site and names
the replacement for that field. `cosmic docs <name>`
(`cosmic docs os.exit`) shows the same text. [`cosmic.removed`] holds
the map from each removed name to its replacement.

The compiler is the modules of `lang/` and the pipeline that drives them
(below). It never reaches outside the pure libraries. It opens no file,
reads no variable, and runs no code it compiles. The checker resolves
the types of a `require` through the declarations of the tree it
receives. The build supplies those declarations from the staged tree,
which is a build reading its inputs. At boot, before the checker exists,
a short Lua bridge ([`core/bridge.lua`]) resolves `require` from the
tree's files. Boot reads the bridge from the tree, as it reads the
seed's compiler.

Lua is built with `LUA_USE_POSIX` on both OSes and no compatibility
defines. Assigning an undeclared global is a compile error, and nothing
can `dlopen`.

The raw C modules behind [`internal.cosmic.store`] and
[`internal.cosmic.sqlite`] have no requireable name for anything outside
them. The searcher passes each to its Teal wrapper ([`cosmic.store`] and
[`cosmic.sqlite`]) as the loader's second argument. It does so only when
the wrapper is loaded as trusted code from the binary's own database.
Nothing else can call `require` and get one back.
[`internal.cosmic.errors`] has the same shape behind [`cosmic.errors`].
It is preloaded unconditionally rather than passed as an argument,
because a traceback carries less risk than a raw database handle.

`internal` is a reserved name. A path under `internal.cosmic.` never
satisfies an ordinary `require`, for any caller. That is stronger than
positional privacy. Every raw C binding that is not part of the public
surface belongs there, not only these three. The process table behind
[`cosmic.child`] and [`cosmic.proc`] has the same shape, as do the hash
table behind [`cosmic.hash`] and the cipher table behind
[`cosmic.cipher`]. `internal` means not declared or documented for a
program to use. It does not mean unreachable.

Teal modules live there too, as `internal/cosmic/<name>.tl`. They hold
machinery that cosmic's own modules share and that users do not see.
They are ordinary modules with their own rows, closures, and tests.
`internal.cosmic.<name>` reaches one at runtime by name, like any module
of `cosmic.*`, but they are undocumented and are not part of the public
API. Each export must still be used. Only cosmic's own `cosmic/`,
`internal/build/`, `cmd/`, `test/`, and tests may require one. A project
tree's module that requires an internal Teal module is refused
([`lang.positions`]).

A caller that queries `package.searchers` for a raw wrapper by hand
receives its raw table too. That is not an escalation, because the raw
table reaches nothing its wrapper does not. What keeps a raw call off
the public surface is that nothing names it: it has no type and no doc
row, and nothing the checker accepts reaches it by accident.

[`internal.cosmic.testing`] is the one exception. Its six namespace
calls (`mount`, `umount2`, `pivot_root`, `unshare`, `setns`, `chroot`)
are real in every core and have no [`cosmic.sys`] wrapper, because the
sandbox tests need them on every core. They grant nothing a program
could not do by starting `mount` or `unshare`. The kernel and the filter
of any active sandbox refuse them. Its `hold_waits` is real too, for
[`cosmic.clock.testing`]. It swaps the functions that read a clock or
wait, in the caller's own Lua state alone.

### the database

`require` reads the database and nothing else. A `.tl` file on disk is
input to the build, never to the runtime. One database holds:

- **modules**: import path, source hash, Teal source and bytecode, kind
  (module, test, example, main), and the test or example names found
  during compilation. The Lua tl generates stays in the working
  database; nothing that reads a shipped file loads it. Bytecode is
  stored as `string.dump` writes it, so startup loads it without
  inflating it. Source is stored raw-deflated, like a declaration's
  source. The core loads bytecode directly in its searcher and in
  [`Store.bytecode`]. If an older build stored bytecode deflated, the
  core detects that from its first byte and inflates it. Only two things
  read the source, and both inflate it: an uncaught error's source line,
  and [`Store.source`] (used by a checker typing another tree and by the
  self-rebuild reading the compiler). Every [`cosmic.sqlite`] handle
  provides `inflate(X)` to read source in a query and `chunk(X)` to read
  bytecode however it is stored.
- **stubs**: the tool's alone, one per standard-library module. A stub
  is the module's source with every function body removed and every
  other token kept in place (internal.build.syntax_stub), stored
  raw-deflated. A module that returns a record it declares keeps only
  the statements that the record's type names, so code and requires used
  only by bodies are omitted too. A project's checker reads a module's
  stub instead of its source. That produces the same types in a fraction
  of the time and loads fewer modules. cosmic's own build refuses a stub
  whose type differs from its source's.
- **places**: the tool's alone. It records where each standard-library
  module declares its types and their members, by dotted symbol, as line
  and column positions in the source stored in `modules`
  (internal/build/syntax_places.tl). `cosmic lsp` uses it to resolve
  go-to-definition for a `cosmic.*` symbol in a project, with the
  module's text written below the build directory.
- **members**: the tool's alone. It holds the members that each
  standard-library module declares on its types
  (internal/build/syntax_members.tl), along with each member's doc
  comment. `cosmic lsp` uses it to complete members of a `cosmic.*` type
  in a project.
- **docs**: one row per symbol a module declares at its top level: the
  module itself, each function, each record, enum, or alias, every field
  and value under it, and each documented value. A row holds the
  symbol's kind, its declaration as written in source, and its location.
  It also holds its doc comment, which is the run of comment lines
  directly above it with leaders stripped. Every function is included,
  documented or not, so `cosmic docs` can always show where it lives. An
  FTS5 index, `docs_fts`, serves `cosmic docs` when the query is words
  rather than a name. It stems words with `porter`, ranking a match in a
  symbol's name above its signature, and its signature above its prose.
  If no member matches all query words, the search falls back to members
  that match some of them.
- **uses**: one row per place a module refers to another module's symbol
  through a top-level require alias (`Fs.read(...)` under
  `local Fs = require("cosmic.fs")`). Each row resolves against the name
  the other module returns, and `cosmic uses Fs.read` lists them. A
  `require` of the module is also a row, with no symbol, and
  `cosmic uses cosmic.fs` lists those.
- **links**: one row per link in a module's comments that resolves
  ([`internal/build/link_index.tl`]). A row holds what the link names (a
  symbol, a file, or a heading in a file) and where it sits. Parsing
  keeps each link as written. Links resolve when the database is written
  and every module is known, using the files the build found rather than
  the disk. `cosmic uses` lists links beside uses, marked `link`, and
  lists them for a file's path too. `cosmic docs` counts them on a page.
- **examples**: one row per worked example. An example is a top-level
  `function Example.<name>()` in a `kind = "example"` module, found the
  same structural way `docs` finds `function Fs.read(...)`. It ships
  only with the module its file name pairs with
  ([`cosmic/fs_example.tl`] ships with [`cosmic.fs`]). A module's
  examples may be split by topic. `<module>_<topic>_example.tl` pairs
  with the longest non-test module or declaration that its name without
  `_example` starts with, followed by `_`. For example,
  `cosmic/json_yaml_example.tl` ships with `cosmic.json`, and
  `cosmic/jsonx_example.tl` ships with nothing. `<name>` is a free
  label, not a symbol. Which symbol an example demonstrates is decided
  at read time by `cosmic docs Fs.read` over `examples_fts`, an
  external-content FTS5 index with the same shape as `docs_fts`. Because
  an example calls the function it demonstrates, the symbol's name is
  already in its code. Both the code and the query are tokenized the
  same way, and a phrase match finds the symbol. A boundary check
  narrows the match afterward because FTS5 splits on `_`; otherwise
  `Fs.hex` would also match an example that only calls `Fs.hex_sha256`.
  This lookup is looser than a build-time join on purpose. More than one
  example can cover one symbol in the order its file declares them, and
  one example that calls two functions serves both. An example is
  documentation twice over. Its doc comment, read the same way `docs`
  reads one, says what it is for. Its body shows how, and compiles and
  runs like any other test. That gives code one assertion mechanism
  rather than a second, output-diffing one that only doc guides need.
- **payload**: for an embed-built executable, the project's static
  files. These are the files under its own `cmd/<name>/static/`, plus
  any files under `static/` that do not exist at the same path in
  `cmd/<name>/static/`. The columns:
  - `program` is "" in a program's database (a projection names the
    program a row is for). A program that deploys Workers
    ([`cosmic.cloudflare`]) also has `worker` rows containing the
    zstd-compressed wasm module of each program its source names, by
    name, and those of `cosmic` for the scripts beside them.
  - `path` is relative to that `static/` directory.
  - `data` is the file. `sha256` is its digest in lowercase hex, and
    `type` is its Content-Type.
  - `gzip` is the gzip of `data` when compression is worth sending, else
    NULL.
  - `zstd` is the level-19 zstd of `data` under the same rule, else
    NULL. Compression is worth sending when the type is compressible,
    the file is over 1 KiB, and the result is at least 10% smaller.

  [`cosmic.web.static`] chooses among them using the request's
  Accept-Encoding. A program reads only its own build's payload, so no
  reader tolerates a table without `zstd`.
- **ca_roots**: Mozilla's CA bundle, one DER certificate per row.
  [`core/trust.c`] reads it from the binary's own database alone.
- **ca_revoked**: the certificates Mozilla's OneCRL revokes
  (`vendor/onecrl`), by issuer and serial number or by subject and key.
  [`core/trust.c`] refuses them anywhere in a chain.
- **zoneinfo**: the IANA time zone database (`vendor/tzdata`), one TZif
  file per zone name. These are the only zone rules [`cosmic.time`]
  reads. A host's own zone files are never read, so a zone name means
  the same rules everywhere. Boot reads the table from the tree, and a
  Teal-only rebuild carries the running binary's rows over.
  `cosmic build` copies it into every executable it writes. The table
  keeps a rowid and is written in name order. A WITHOUT ROWID row lives
  in an index page, where a zone file over about a kilobyte spills into
  overflow pages and makes the table take two thirds more room.
- **web_assets**: the browser-side files [`cosmic.web`] serves under
  `/_web/` (`vendor/htmx`, `vendor/htmx-ext-sse`). Each has one row with
  its SHA-256 and base64 SHA-384 (the value of an `integrity`
  attribute), hashed at boot. Boot reads them from the tree, and a
  Teal-only rebuild carries the running binary's rows over.
  `cosmic build` copies them into each executable whose modules require
  [`cosmic.web.htmx`]. [`Store.web_asset`] reads one.
- **the compiler**: no row of its own. The modules of `lang/` are
  modules of the tree like the rest. The `compiler` meta row holds the
  identity of the checker that compiled the tool. A tool older than its
  tree compares this row to decide whether to rebuild.
- **decls**: every declaration the tree holds, generated or written, so
  a checker building another tree against this binary can type what it
  requires. Two rows are not modules: `lang.prelude` and `lang.stdlib`.
  They hold the text of [`lang/prelude.d.tl`] and [`lang/stdlib.d.tl`],
  the globals the checker types a project against
  ([`lang/checker_declarations.tl`]).
- **catalog**: the errors a program can meet. There is one row per
  literal `return nil, ...` or `return false, ...` message under a
  top-level function or a function it returns, naming the documented
  method or top-level function. An uncaught error's message is looked up
  first in `catalog_fts`, an FTS5 index over this table. If no row
  matches and the message ends with one of [`cosmic.errno`]'s messages,
  the guidance comes from that field's comment. A row with its own text
  prints that text as guidance. A row without guidance text prints one
  line naming the function the message came from and `cosmic docs
  <symbol>`, which shows its doc comment. Where functions share a
  message, the line names three of them at most, counts the rest, and
  leaves `cosmic docs` out. The runtime also prints the Teal line where
  the error was raised. tl's generated Lua keeps the line numbers of the
  Teal source, so the line a Lua error names is a line of the module's
  own source, read straight from `modules`.

A module has one type source. A `foo.d.tl` is the declaration of a
module whose code is C. It marks itself with `--- @kind binding` in its
leading comment and has no `foo.tl`. A build refuses a `.d.tl` that
names no kind. The globals, [`lang/prelude.d.tl`] and
[`lang/stdlib.d.tl`], use `--- @kind language`, which no other file may
use. A `foo.tl` is its own declaration, its written record. A build
refuses a `foo.d.tl` beside a `foo.tl`, naming both files. The
declaration remains in `decls`.

`ca_roots`, `ca_revoked`, and `zoneinfo` go stale on upstream's
schedule, not the code's. `cosmic pack --refresh`
([`cmd/cosmic/refresh.tl`]) writes a copy of a binary (the tool or any
executable `cosmic build` wrote) with any of those tables replaced from
a newer release. The command fetches the release from NSS (Mozilla's
root store), OneCRL, or PyPI, or reads it from a file. It splits the
artifact at its database ([`artifact.split`]), replaces the rows with
the same functions a boot uses, and records the release in `components`.
It then puts the database back behind the same head, byte for byte. It
never writes to the binary it reads.

Tables use natural keys. Narrow rows use `WITHOUT ROWID`. `docs`,
`catalog`, and `examples` have the rowids FTS5 joins against. `ca_roots`
and `zoneinfo` use rowid tables for their size. `modules` has a separate
path index, so a name lookup does not read unrelated bytecode and source
overflow pages. Every producer inserts rows in a deterministic order. A
rowid is not an identity across builds.

Everything a build does on one host lives in a second database beside
it, `build.db`, the working database. It holds:

- the tree as it was last read, staged whole before anything transforms
  it.
- the stat result for each file, so an unchanged file is never read
  again.
- one row per run, saying what was staged, read, and compiled.
- records, meaning test verdicts and coverage.

It never ships. It varies by host, and a shipped file must not.

All three targets are little-endian 64-bit, so one bytecode column
serves them all. A test verifies that each raw core loads the bytecode.
The bytecode keeps line information, so a runtime error names its line.
The bytecode header check is the safety net. Target-specific bytes live
only in manifest ranges, outside the database.

The binary is a versioned portable artifact (version 3). It contains, in
order:

- a POSIX shell launcher
- aligned stored ranges (each release core compressed, with the decoder
  stub of its target)
- a fixed manifest
- one SQLite database
- a sha256 of every byte ahead of it
- a fixed trailer

[The portable runtime implementation
guide](guides/internal/portable-runtime.md) follows those bytes through
startup, project embedding, self-rebuild, and CI.

The manifest is the sole authority for target/configuration, byte range,
and sha256. Each 104-byte entry has a kind: a core or the decoder stub
of a core. It also records a codec (raw or zstd), the stored range
(offset, length, sha256), and the core it decodes to (length, sha256).
The core's length and digest are its identity, and the cache entry is
named for them. The stamp, the runtime identity, a verdict's key, and
the launcher's environment hold them. For a raw entry, the stored and
decoded length and digest are equal. A reader of version 3 refuses
versions 1 and 2 by name.

Startup never reads the digest of the whole file because that would cost
more than starting the program. `cosmic pack` and `cosmic bom <file>`
check the digest before copying a file or listing its contents. This
refuses a damaged database or a damaged core for another system instead
of copying it on. `cosmic build` and [`Store.host_program`] copy parts
of the running program without checking the digest. Running
`cosmic pack` with no file reports whether the running program is whole.
The digest detects damage, not a forger, who can write the digest too.

The launcher retains an open descriptor before executing the selected
core. Startup validates the complete manifest and trailer against that
same descriptor. The runtime's VFS reads only the validated database
range from the retained descriptor. It never reopens the logical
pathname, so rename, unlink, and atomic replacement after adoption
cannot mix files. The last partial range is hashed over its real length,
never zero-padded.

A cold launch of a compressed core first cuts the stub out of the
descriptor. The stub is the only reader that relies on the descriptor's
offset, which is 0 until then. The launcher checks the stub's length and
digest, and runs it as `stub <descriptor> <offset>
<stored length> <length>`. The stub reads its range with `pread`. It
accepts exactly one frame that names its content size and a checksum,
with a window of at most 8 MiB. It writes the core only after decoding
the whole frame and verifying its checksum. The launcher reads the
stub's exit status and removes the stub. The launcher checks the
output's length and digest, as it does for a raw core. The stub is
private (mode 0500) in the validated leaf. A `noexec` cache fails there
with a diagnostic that names it. A program `cosmic build` writes shares
the prefix and its compressed cores. The runtime's own readers never
decode. `trusted_prefix` hashes each stored range against its stored
digest. `trusted_core` (for `cosmic build --host` and
[`Store.host_program`]) reads the running cached core and hashes it
again. `trusted_database` (for [`Store.own_database`]) reads the
database range of the retained artifact so a portable program can make a
host program of itself. It checks no digest because the file's own
digest covers every byte of the file.

The database is read-only, and the runtime never writes it. The runtime
opens it with `immutable=1`, so SQLite skips locks and staleness checks
on a file no one else can change. Mutable state lives in an ordinary
file. A program that ships a dataset it updates copies the dataset out
once with `VACUUM INTO`, or attaches the embedded database read-only
beside a writable one and queries across both.

The launcher's cache leaf is untrusted until two things hold: its kind,
owner, mode, and contents meet the cache policy, and the core's length
and digest match the manifest. Its parent directory is the user's trust
boundary. A cold launch writes and publishes a verified core atomically.
A warm launch checks the entry's kind, owner, mode, and length. It
hashes the entry unless a verified stamp beside it still holds. Startup
writes the stamp after hashing the entry, once a second has passed since
the entry last changed. The stamp records the entry's size, inode, and
modification and change seconds, so any later write to the entry voids
the stamp. Startup trusts the same stamp, and otherwise hashes the core
it runs from. The stamp guards against accidental damage, not against
the entry's owner, who controls the cache anyway.

The launcher selects the platform forms of `stat`, `ln`, and the SHA-256
utility. These are supported-system interfaces. They are no claim that
POSIX specifies every invoked utility and flag. The launcher reserves
the whole `COSMIC_PORTABLE_*` prefix for its descriptor handoff. Startup
requires the complete handoff, validates it, and adopts the descriptors.
Before Teal runs, startup clears every name under the prefix except
`COSMIC_PORTABLE_CACHE`, for both portable and native startup.
`COSMIC_PORTABLE_CACHE` alone is public configuration.

Ordinary artifacts contain exactly three release cores (with their three
stubs) and the core for wasm (with no stub), and select configuration 1.
The checked artifact retains those required release entries. It adds one
raw configuration-2 core for the real build host, 38 to 50 MB with its
debug information, which compression would only slow. Its private
launcher selects only that entry. A host-only boot stores every entry
raw: the host's core and a placeholder for each other target.
Target/configuration/kind triples are unique across the manifest. System
identities are unique in the selected configuration. The production
decoder's required-release mask is unchanged.

A project's projected module database, `cosmic.db` in its build
directory, is read ahead of the binary's. When cosmic runs or tests a
project, `require` resolves from the project's database first and the
binary's second. `cosmic.*` is the exception, and the binary resolves it
first. The checker uses the same order while the project builds. It
types a `cosmic.*` name that the project's stage does not hold from the
source and declarations the binary carries as rows. This lets a project
import the standard library with its types and with nothing of cosmic's
tree on disk. The importer refuses a project tree that holds a `cosmic/`
directory or an import path under `cosmic.`, naming the path. A project
cannot shadow the standard library, by accident or on purpose. That is
how the tool builds and tests a tree other than its own.

Inside cosmic's own tree, every run first compares the boot hash with
the one the running binary carries. The boot hash is a fingerprint of
everything the tool is made of: `internal/build/`, `core/`, `cosmic/`,
`cmd/`, `patch/`, `lang/`, each vendored tree's `PIN`, `build.zig`, and
the zig wrapper. It leaves out the Teal tests, which no binary carries.
An edit to a test rebuilds no tool, and only a test may require another
test. A vendored tree is a function of its pin and its patch records,
and is never edited in place. Those files are its inputs, so the
vendored tree is not walked. On a mismatch, the tool rebuilds itself, as
below, or refuses with exit 3 when it cannot. Raw cores remain build
outputs under the build directory's `core/`. The working database
carries the compiler source needed for a later database-only rebuild.

SQLite is load-bearing at boot, so the runtime fixes its sharp edges
first. A misspelled or overlong parameter table never binds NULL
silently. TEXT and BLOB are distinguishable at the Lua boundary. A
closed handle fails the same way from every method. The build is
single-threaded, so SQLite compiles with `SQLITE_THREADSAFE=0`. It
compiles without extension loading, shared cache, double-quoted strings,
or deprecated interfaces. It compiles with the `dbstat` virtual table,
so `cosmic sql` can report what every table in a database costs in pages
and bytes.

### the build

The build is a cosmic program that reads the tree by position into the
database to compile, check, record, and embed. `build.zig` owns the C.
`bin/zig build` first patches the vendored trees in Teal (below).
`zig build` then installs them under the build directory's `vendor/` and
produces the core for each target. `zig build boot` builds only the
host's core unless given `-Dboot-cores=all`, and puts a placeholder
script where each other core goes.

A plain `bin/zig build boot` first asks git whether the tree's C matches
the pinned release's C. If it matches, the boot takes that release's
core, installs the patched trees, and runs the bridge without zig
([`internal/build/seeded_boot.tl`]). A core depends only on its C, so
the resulting tool has the same bytes either way.

`zig build boot` bridges. It runs the fresh host core over
`internal/build/` to compile the importer, using the compiler built from
the checker in `lang/` in two stages (below). It writes `cosmic.db` and
one portable [`bin/cosmic`] in the build directory. The tool carries
`carried.db`: that projection without the tree's own tests and examples,
keeping only the docs, uses, and examples of the public standard
library. `cosmic test` and lookups inside the tree read the rest from
`cosmic.db`. A release does not need them. The `public_modules` row in
the database lists those modules. The projection records it, and a query
for a public source reads it. Those modules are the ones any module may
require by position: the standard library for cosmic's own tree, and a
project's own modules for a project.

A program written by `cosmic build` carries the same information for its
project's users: the docs, uses, links, and examples of the modules any
module may require by position, plus its guides
([`internal/build/embed.tl`]). A fresh clone and CI run `boot`.
Developers run `bin/cosmic build` the rest of the time.

The modules of the build:

- [`internal.build.work`] stages inputs and manages the working
  database.
- [`internal.build.identity`] defines input policy, fingerprints, and
  semantic identities.
- [`internal.build.derivation`] writes generated inputs and analysis
  rows. [`internal.build.parse_derive`] writes parse rows.
- [`internal.build.pipeline`] defines compilation and acceptance.
- [`internal.build.importer`] coordinates parses, compiles, and cache
  lookups. Its `compile_tree` owns the shared caches through derivation,
  identity selection, and compilation. The caller controls the
  transaction and publication.
- [`internal.build.writer`] publishes deterministic projections. It
  fills an attached in-memory schema, including its signature, inside
  the transaction that staged and compiled the inputs. After committing,
  it takes the publication lock and vacuums only those frozen rows into
  the file. Another build may commit while it waits without changing
  what it publishes.

Reporting and cache placement stay outside the compiler's semantic
closure, so changes to them do not invalidate every compile.

cosmic builds itself, so the tool is also an artifact of the tree, and
the build is designed to prevent a stale tool. `boot` stores two
fingerprints in the binary it produces. One covers everything the tool
is made of. The other covers everything the C core is built from. Every
run in cosmic's own tree fingerprints the tree first.

When you run the tree's own tool in another project, it checks itself
against the checkout it was built from. It checks once per process,
before a file run or any verb except `sql` and the bare verbs
([`internal.build.reboot.checkout_exit`]). `lsp` checks when it starts
and, when it serves over standard input and output, checks again before
each message that stages the project. If another run holds that
checkout's rebuild lock or database, the tool continues without
checking. A copied tool, or a tool whose checkout is gone, skips this
check.

Only the tree's own tool in its build directory rebuilds itself
([`internal.build.reboot.own_tool`]). A stale release or an externally
copied tool refuses to run and exits with status 3. If only Teal files
differ, the tree's tool compiles the tree and projects the database. It
combines the database with the exact retained portable prefix before
re-entering the command. Retained descriptors keep the running artifact
available across rename and unlink. If the C core's inputs differ, only
zig can build it, so the tree's tool runs `bin/zig build boot` and
re-enters. Under `COSMIC_AUTO_BOOT=0`, it refuses and exits with status
3 instead.

A rebuild or boot that the checker refuses writes no tool, unless the
checker refused only files that the tool does not carry
([`internal.build.refusals.uncarried_only`]): tests and test support
(`*_test.tl`, `test/`), a script at the root, or an app under `cmd/`
other than `cmd/cosmic/` ([`internal.build.identity.apart_from_tool`]).
In that case, it reports the refusals and writes the tool, and running a
refused file fails. Under `COSMIC_BOOT_WHOLE=1`, which every CI job
sets, a boot writes no tool if the tree has any refused file.

Running named test files (`cosmic test x_test.tl`) compiles less of a
tree after a compiler change, because half of the tree is tests. The
boot leaves tests out (`COSMIC_BOOT_TESTS=0`) and writes the same tool
bytes as a whole-tree boot, because the tool carries no tests. The run
then compiles the named tests and leaves out the rest when more than
[`internal.build.importer.few`] tests wait. It includes every non-test
module, because anything the tool carries and the tree lacks counts as a
library module. Both keep any test that a link names, so the link is
written the same way as in the whole tree. Neither is mistaken for the
whole tree. A partial build writes to `cosmic.part.db`, records the
count of missing items in the `meta` row `part`, and leaves no run
stamp. The writer refuses to publish it as `cosmic.db`. Because there is
no run stamp, the next run that needs the whole tree compiles the rest.
`check` and `fix` always compile the whole tree, because they report
every file the new checker refuses.

Semantic identities keep different kinds of reuse separate:

- The compile identity ([`internal.build.code_identity`]) holds the
  modules that determine generated code, stored analysis, and
  acceptance, including the checker. It also holds Lua's pin and patches
  and the language declarations. Module keys carry it. Importer
  coordination, diagnostic presentation, and general standard-library
  plumbing stay outside it.
- The analyzer identity keys stored parses
  ([`internal.build.importer.analyzer_identity`]). It holds the runtime
  basis and the source of every module a parse runs. The build finds
  those modules by walking `require` from the derivation and the parse
  ([`internal.build.parse_derive`]): the lexer, the parser, the syntax
  tree readers, and the statements that write their rows. It is not the
  whole compiler identity and holds nothing of the checker, which no
  module in that walk requires. An edit that only a compile runs
  (internal.build.plans, lang/check/, [`lang.driver`])
  triggers no re-parsing. An edit to the lexer or parser parses every
  source again.
- The writer identity holds the code and core image that determine a
  projection's bytes, including its standard-library dependencies. The
  projection records which compiler and writer produced it, so a
  self-rebuild can settle on its own code.
- The runtime basis holds Lua's pin and patches and the language
  declarations. Startup combines it with the validated target,
  configuration, and exact core digest to identify the running runtime.
  Every test verdict holds that runtime identity.

A row compiled by another compiler is never mistaken for one compiled by
the current compiler. A sandboxed test's key holds the compiler's output
rather than the compiler's identity: the bytecode and store rows of the
test's import closure, plus the harness's epoch. Beside them is a digest
of the harness's modules by their stripped bytecode. A compiler that
compiles the harness differently runs every test. An edit to the
importer that compiles every module to the same output re-runs only the
tests whose closure holds or reads the compiler
([`internal/build/declared_key.tl`]).

The C stage is hermetic and checked. `build.zig` runs with both of zig's
caches, keyed by content, in the user's cosmic cache directory. They are
`zig-project` and `zig-global`, under `~/.cache/cosmic` by default, and
every checkout shares them. `COSMIC_ZIG_CACHE` and
`COSMIC_ZIG_GLOBAL_CACHE` move them. If no cache directory is available,
they fall back to the build directory. The build directory and those
caches are the only things to delete.

The patch applier replaces the entire vendor directory that the core
compiles from. It never places a single patched file beside a pristine
tree, because a quoted `#include` finds the neighboring file first and a
half-applied patch still builds.

A provenance gate in CI asserts that no bytes from outside the tree and
the pinned zig reach any production output. Four platform lanes
independently build the complete portable product, execute those exact
bytes, and attest its hash. The provenance join requires all four
products and attestations to agree. Because zig opens a few host paths
to probe the native target even during a cross build, the gate judges
outputs rather than file opens.

The trust chain has exactly two seeds that the tree does not build
itself:

- The earlier cosmic release named in [`internal/ci/cosmic-driver.pin`],
  fetched and verified by the POSIX sh script [`bin/cosmic-bootstrap`].
- The zig tarball verified by [`bin/zig.pin`].

Everything else is vendored or built from those two seeds.

[`internal/build/zig.tl`] and [`internal/build/rebuild_lock.tl`]
serialize rebuilds on the same lock file. They take flock first and then
SQLite's transaction lock, because the two lock kinds are independent.
The SQLite lock excludes older tools that take only that lock, including
checkouts visited during a bisect. A child boot proceeds under its
parent's handed lock only when the handoff names the same device and
inode. A read-only verb (`reads` in [`cmd/cosmic/verb_spec.tl`]) never
waits on either lock. If another run holds a lock, the verb rebuilds no
tool, writes no projection, and reads what is already there.

[`internal/build/patch.tl`] and [`internal/build/zig_fetch.tl`] each use
a persistent gate while sweeping scratch directories and creating a new
wrapper with the wrapper's owner file locked. They release the gate
before patching or downloading, while keeping the owner lock held
through publication and cleanup. A sweep removes a wrapper only after
locking its existing owner file. It leaves alone wrappers without an
owner file and PID-only directories. Publication moves only the payload,
keeping ownership files out of the cached product.

The target build architecture is fast, incremental, and reproducible. If
a module's key is unchanged, the build reads it back from the working
database instead of compiling it again. The shipped database is a
projection of the working database, written only when its inputs change.
If a test's verdict is still valid, the test does not run again.

Where the kernel supports it, each worker runs sandboxed to its test's
declared inputs. This is the default on Linux. The verdict key covers
those inputs:

- The closure's sources, the contents of declared paths, the values of
  declared variables, and the declaration itself.
- The modules the running program carries and the tree lacks (in a
  project, the standard library), plus their declarations for a worker
  that runs on the program's own database.
- The core, the test harness's epoch, and the worker's timeout.
- The host's kernel, processor, and user.
- What the host has installed, only when the test declares the system's
  own paths. Otherwise, no worker receives those paths.

The build digests the key before the test runs, and nothing in the key
names the tree's location. Verdicts are shared by that key alone through
a database under the cosmic cache directory, so a fresh worktree runs
only tests that no checkout has already run.

A test can reach only loopback addresses in 127/8. The test declares
those addresses, and its worker serves them offline on its own loopback,
keyed like any other input. The build's analysis of [`Test.policy`]
refuses any other host, including `::1` and `localhost`. (`policy`
checks the declaration's shape, and the build checks its values.) A test
that reads a link pointing outside the tree runs every time, because no
key covers it.

An unsandboxed run (macOS, `COSMIC_TEST_SANDBOX=0`) is keyed by declared
inputs like a sandboxed run, plus the tree's location, which its workers
can see. It trusts the declarations that a sandboxed run enforces
elsewhere and keeps its verdicts separate from sandboxed ones. It shares
verdicts only through the file named by `COSMIC_VERDICT_CACHE`, as CI's
macOS leg does. Each test that runs executes in its own process.

- *incremental*: A module row is keyed by the content hash of its
  source, the hashes of its import closure, and the compiler identity. A
  test verdict adds three more inputs: the runtime identity, a digest of
  the zones and CA roots the running binary carries (which
  `cosmic pack --refresh` replaces without changing the runtime
  identity), and the inputs the test declares
  ([`internal/build/declared_key.tl`]). An unchanged key requires only a
  stat. A changed key recompiles and re-records only what depends on it.

  No path appears in a module's key, so every checkout on a host shares
  its compiles through `$XDG_CACHE_HOME/cosmic/build/cache.db`
  (`~/.cache/cosmic/build/cache.db`)
  ([`internal/build/shared_compiles.tl`]). `COSMIC_BUILD_CACHE` moves
  this cache, and `0` turns it off. Each cached compile is keyed by the
  module's key plus the other inputs that decide acceptance: whether the
  tree is cosmic's own tree, whether the module is a doc's extracted
  test, the module's file, and the names the checker strips. A fresh
  worktree compiles only what no sibling checkout has compiled.

  A fresh worktree also parses only what no sibling checkout has parsed.
  A source's parse is shared under the analyzer that produced it and the
  source's hash. A boot derives its analyzer from the tree's sources
  before parsing any file ([`internal/build/importer.tl`]'s
  `tree_code`).

  The boot bridge's own compiles share the same cache file in a separate
  table ([`core/bridge.lua`]). These are the compiler and every module
  it loads up to [`internal.build.boot`]. They are keyed by the
  compiler, the core that runs it, the bridge, the headers of `core/`,
  and each file an earlier boot read or looked for to compile them. If
  none of those changed, a boot compiles nothing in the bridge. An edit
  to any one of them recompiles all of them.
- *fast*: Compilation and checking run in one process, in one
  transaction, against declarations already in the database. When a
  build has many sources to parse or modules to compile (such as a boot
  or the first build after a checker change), the build forks copies of
  that process if the host supports fork and shared compiles are on. It
  starts one copy per processor, up to eight, bounded by the host's
  reported memory (or four when the host does not report memory). Each
  copy holds the tree as read, writes its results only to its own file,
  and writes nothing else. The build reads each parse and compile from
  those files instead of computing them inline
  ([`internal/build/compile_fanout.tl`]).

  A copy immediately reports any module it cannot compile, so no copy
  compiles modules that require it, and the build reports the error
  while the copies run. Running a file stops at the first required
  module that fails to build; once that module is settled, the run tells
  its copies to stop compiling. If a copy is still running after fifteen
  minutes, the build stops it and does its work. The output bytes are
  identical. `COSMIC_COMPILE_COPIES=1` parses and compiles in the single
  process.

  `cosmic fix` forks the same way to lay out, lower, and check the files
  missing from its memo, and collects each copy's results as its own. If
  a copy fails, the main process handles its files. The results are the
  same either way.

  Each test runs in a worker: the same core relaunched directly, never
  through the launcher. The runner runs one more worker than the number
  of processors at a time. Each worker gets a fresh temporary directory,
  captured streams, and a deadline. Past the deadline, the runner
  terminates the worker's entire process group. When a sandbox restricts
  the worker to a single writable directory that it resets between
  tests, one worker loads a module once and runs each of its tests in a
  forked copy, one after another. Each test gets its own process, and
  the module loads only once ([`doc/testing.md`], "one worker for a
  module's tests").

  The worker reads its import closure's store, never the working build
  database. It reports what it read, what it hit, and its verdict over a
  pipe. Only the build process records those results in the working
  database. A test that exits, crashes, or hangs fails on its own. On
  Linux, the runner is a child subreaper and terminates any descendants
  a dead worker leaves behind.
- *reproducible*: The shipped database is a host-neutral projection of
  the working database into a fresh schema, filled in one transaction.
  Every table except those named above is `WITHOUT ROWID` on a natural
  key, and `VACUUM INTO` produces the file. Target identity comes from
  the selected, validated manifest entry and is absent from database
  rows. `bin/zig build cores` cross-compiles every target from any host,
  so the complete artifact, its database, and both test applications are
  byte-identical regardless of which host produced them. Four CI
  platform lanes independently produce and execute the complete
  artifact, and the provenance join proves their bytes agree.

The four platform lanes are Linux x86_64, Linux aarch64 on an arm
runner, macOS aarch64 on an arm Mac runner, and x86_64 Linux with
additional offline Alpine checks. Each lane independently builds the
complete product, runs it, and uploads the executed bytes. The
provenance join, in ci.yml's `ci` job, compares the four products and
their attestations.

#### what a verdict's key leaves out

CI's Linux legs stand on shared verdicts of sandboxed runs. Those
verdicts are keyed by each test's declared inputs
([`internal/build/declared_key.tl`]), which the sandbox holds the test
to. They are also keyed by the host's identity: its kernel, processor,
user and capabilities. What the host has installed is keyed only for a
module that declares `system` or a host directory. Only a module that
declares `system` gets /usr, /bin, /lib and /etc in its worker. The
installed state is the host's package database, the system the host says
it is, and the image `COSMIC_SYSTEM_ID` names. What that key still
leaves out is in the `TODO:`s on `host_identity` and `system_identity`
in that file, and in [`internal/ci/orchestration.tl`]'s `stands`.

The macOS leg has no sandbox. It stands on shared verdicts keyed the
same way as every unsandboxed run, and nothing holds its workers to
those inputs. A Linux leg's sandbox holds the same test to those inputs,
under the same declaration and closure. The gap is code that reads
something only on macOS. `COSMIC_SYSTEM_ID` names the macOS image beyond
the sealed system volume. Any other unsandboxed run is keyed the same
way. It shares no verdicts unless `COSMIC_VERDICT_CACHE` names a file.

What the declared key leaves out, each with a `TODO:` where its fix
goes:

- *the clock*: A test whose verdict depends on the date stands on a
  verdict reached on another day. CI's scheduled run stands on nothing
  and runs the test weekly.
- *what the host has installed*: For a test that declares `system`, the
  contents of the system's own paths are keyed by three things: the
  package database, the system the host says it is, and the image
  `COSMIC_SYSTEM_ID` names. They are not keyed by walking their files,
  which takes minutes on a fresh CI runner's image (`system_identity`).
  A file changed or added beneath those paths outside the package
  manager is not seen unless the host names it in `COSMIC_SYSTEM_ID`.
  Examples are a package built from source into /usr/local or a
  container image's own layers. On macOS, nothing keys what a
  developer's Mac installs beyond the sealed system volume. Only CI runs
  are keyed this way, because `COSMIC_SYSTEM_ID` names their image.
- *the program's own modules*: A worker whose module does not declare
  `store` receives the store of its import closure alone, at its build
  directory's `cosmic.db`. [`internal/build/closure_store.tl`]'s `write`
  creates that store and keeps it under the build directory's `stores/`
  by the address its key holds. `require` refuses the worker any module
  of the tree outside the closure ([`internal/build/test_worker.tl`]'s
  `hold_requires`). Nothing else in the worker restricts a store lookup
  to the closure.

  A worker whose module declares neither `store` nor `tool` also runs on
  a sealed database of that closure in place of the program
  ([`internal/build/test_key.tl`]'s `sealed_for`). A `nests` module is
  among them. What the worker and every process it starts read from the
  program is therefore limited to what its key holds.

  That leaves ways past the limit. Any other worker runs the program,
  whose own database holds every module of the tree. [`Store.bytecode`],
  [`Store.source`], [`Store.requires`], [`Store.databases()`],
  [`Store.meta`] and a searcher called by hand read that database
  without a key to restrict them ([`internal/build/test_key.tl`],
  `seals`). Some modules the program carries are not modules of the
  tree, such as the standard library's modules in a project's tree.
  Neither mechanism restricts those. The runtime's identity names the
  core and the pins, not those modules
  ([`internal/build/test_worker.tl`], the TODO on `refusal`). An
  unsandboxed run restricts none of this.

The processor is permanently keyed only by the features a core uses to
choose code (`dispatched` in [`internal/build/declared_key.tl`]). Those
features are AWS-LC's AES, SHA and carry-less multiply instructions,
Wuffs' vector checksums, and the VNNI instructions of the core's own
int8 vector search. No Linux core links a libm that dispatches. Every
Linux core, including the checked core, is static musl. The rest of
/proc/cpuinfo's flags, its model and its microcode select no code that a
test runs. Keying them splits hosted runners of one leg for no reason.
[`internal/build/dispatched_features_test.tl`] fails if the tree checks
any other processor feature.

No run keys a verdict by what its test was observed to read. A sandboxed
test that reads an undeclared path finds nothing there and fails with
its own error. A declared key also rests on these rules and inputs:

- *the tree's location*, by rule ([`internal/build/key_parts.tl`], above
  `tree_name`). A test must not depend on where the tree or the program
  is located. An unsandboxed worker (the macOS leg, or
  `COSMIC_TEST_SANDBOX=0`) sees the tree at its real path rather than at
  /tree, so its key holds the full tree path
  ([`internal/build/declared_key.tl`]'s [`Spec.tree`]). CI moves its
  checkout and the tool to a path with a space
  ([`internal/ci/place_tree.tl`]), different from both /tree and a
  user's own path. A test that breaks the rule fails when one of those
  paths triggers it.
- *a stat's times and inode*, by rule ([`internal/build/test_key.tl`],
  above `declared_of`). A key holds a file of the tree by its contents.
  A test must not depend on the times, inode, device, link count or
  owner of a file it did not make. A test that needs those fields makes
  its own files in its temporary directory and sets them. Intended: a
  worker's sandbox returns fixed times and inode for a stat of the tree,
  which requires C changes and a boot. Nothing enforces the rule now.
- *the binary's data tables* ([`internal/build/test_key.tl`], in
  `runtime_of`). A refresh changes `zoneinfo` and `ca_roots` without
  changing the runtime identity. Every verdict is therefore keyed on a
  digest of those tables ([`schema.tables_digest`]), computed from the
  running binary's own rows when `cosmic test` starts.

#### the meta rows a key holds

A program's database and a projection (`o/cosmic.db`) each carry a
`meta` table with one row per key, written by the build. The key of a
test that runs the program or declares the projection holds these rows,
except the ones [`internal/build/meta_keys.tl`] leaves out. Some rows
change with any edit to the tree rather than with what the program does.
Those rows are `boot_hash` (a digest of every file in the tool's trees
except their tests), `projected`, and `projected_code` (the signatures
of the whole projection). A tool carries `projected` only when an older
writer wrote its database. These rows are left out whole (`tree_wide`).
`built_from` names the checkout's path. It is left out except when it is
"/tree", the root a sandboxed worker sees (`placed`). Because of this,
an edit that changes no other row of the projection does not run every
test that declares `o/cosmic.db` again. An edit to a module or a test
still does, because the projection holds every module's rows, including
the tests'.

The registry lists each left-out row, every module that quotes its name
(apart from tests and fixtures), and why none of those reads can affect
a verdict. [`internal/build/declared_key.tl`] takes the rows it leaves
out from that registry, for both the program and the projection. Every
other row is held. The tree check "left-out meta readers"
([`internal/build/tree_checks/readers.tl`]) refuses a module that quotes
a left-out row's name without being listed as a reader. It also refuses
a listed reader that does not quote the name. A new reader of
`boot_hash` therefore cannot affect a verdict unseen. The check stops it
until the registry lists the reader and states why it is safe, or until
the key holds the row. A read through a computed name is not detected.
For the rows a worker is not always given, `meta_readers` (in the same
file, over [`internal/build/key_parts.tl`]'s map) refuses a read through
[`Store.meta`].

The sandbox module is built ([`cosmic.sandbox`]). `cosmic test` runs
each worker sandboxed where the kernel supports it (above), so a test
cannot reach the network by accident. It reports how it holds the
workers as it starts (`test: sandbox: ...`). CI requires the sandbox:
when `COSMIC_CI_REQUIRE_SANDBOX=1`, `cosmic test` fails if no sandbox
can hold a worker, rather than running it unsandboxed. Intended:
`cosmic build` and `cosmic test` fence their own processes with the
sandbox core, so a build cannot read outside its tree. Intended: the
sandbox's conformance matrix runs on every lane ("the sandbox", below).

### vendored sources

`vendor/<name>/` holds the unedited files that the build reads from the
upstream archive named in its `PIN`. `PIN` gives the version, the url,
the archive's sha256, and globs for which files are kept. [`bin/vendor`]
runs [`internal/build/vendor.tl`] with `cosmic --standalone`. It fetches
the archive with [`cosmic.http`] and verifies its sha256. When the `PIN`
names a `signature` and its `signer`, `gpgv` verifies that the key in
`vendor/keys/` made the signature. It unpacks the archive with
[`cosmic.archive`] and rewrites the tree to exactly the kept files. It
needs no `curl`, `tar` or `unzip`. It runs from any directory, because a
standalone run loads nothing from the tree except that one file.

To move a tree to another release, set its `PIN`'s version, url,
signature and strip, set its digest to zeros, and run
`bin/vendor <name>`. The command refuses the download and prints the
digest it received. Put that digest in the `PIN` after checking it
against what upstream publishes. This works for a release asset too.
Leaving the old digest in place would match a cached download of the old
release when both files share one name.

`patch/<name>/` holds records. Each record has an exact `find`, a
`replace`, and a `note` saying why it exists. `bin/zig build` runs
[`internal/build/patch.tl`] standalone on the bootstrap cosmic before
zig. It writes each patched copy whole into zig's project cache and
hands zig their manifest. The directory is named by a hash of the
patched tree as written. The path is therefore the same from every
checkout, and across edits to the applier or the records that write the
same bytes. zig keys a C object by its source's path, so it compiles a
vendored file once for all of them. A record whose anchor does not match
fails the build by name.

Vendored: Lua 5.5, the SQLite amalgamation and eight of its ext/misc
extensions, Wuffs, zstd, sha1dc, mimalloc, AWS-LC, Mozilla's CA bundle,
the IANA time zone database's compiled `zoneinfo`, and tl. No library's
own configure step runs. [`internal/build/vendor_libs.zig`] lists each
library's sources and defines.

zstd's decoder is also built apart from the core, as `cosmic-unzstd`. It
is a small static program ([`core/unzstd.c`]) for each target, installed
in the build directory beside that target's core
(`core/<target>/cosmic-unzstd`). It decodes one zstd frame read from a
range of an inherited descriptor. It takes the frame's decoded length,
so it can never write more than the length it is told. It is built for
the architecture's baseline CPU. The macOS binary carries the ad-hoc
signature zig's linker writes, which CI verifies as it does the core's.
Every release artifact carries `cosmic-unzstd`, stored raw, beside the
compressed core it restores.

Each tree keeps its upstream license file (`vendor/<name>/COPYING`,
`LICENSE`, `LICENSE.md`).

Each PIN also names its component's SPDX license and the notices a copy
must travel with (`license`, `notice`). Some components the build links
are not vendored: zig's runtime, musl, and the license the standard
library's declarations inherit from tl. Each has a record of the same
grammar under `internal/build/bom/`. The tool's database carries them as
a bill of materials ([`internal/build/bom.tl`]). Every executable that
`cosmic build` writes carries the same rows. `cosmic bom` prints the
rows, their notices, or a CycloneDX document. A PIN with no license
fails the build.

### teal

The checker and compiler are the tree's own source, `lang/`, and the
language is cosmic's own. It reads Teal's syntax where that serves. It
breaks with Teal where Teal or a Lua idiom costs soundness, simplicity
or speed. `cosmic docs <code>` gives the rule behind any error the
checker reports. There is one checker. Rewrite code written for Teal's
own checker to this grammar by hand, following the checker's findings
([`doc/guides/project.md`]).

The pieces are small modules. Each decides one thing, and the rest ask
it:

- [`lang/lexer.tl`] and [`lang/parser.tl`] read a file into the syntax
  tree of [`lang/ast.tl`]. They recover after an error, so that one file
  reports many. [`lang/scopes.tl`] resolves each name to its binding.
- [`lang/declarations.tl`] lowers the types written in a file to the
  types of [`lang/types.tl`]. It also lowers the declarations of other
  modules: their `.d.tl`, or their own record, class, interface and enum
  declarations. [`lang/relation.tl`] says when one type stands for
  another, and [`lang/generics.tl`] binds a generic's parameters.
- [`lang/check/init.tl`] types each expression and statement.
  [`lang/flow.tl`] decides reachability: which statements end their
  block, and so which narrowings survive an `if`.
  [`lang/check_codes.tl`] lists every code an error can carry.
  [`lang/truthy.tl`] holds the rules for conditions.
- [`lang/codegen.tl`] writes the Lua, one file at a time, from the tree
  and what the checker concludes. [`lang/fact_wraps.tl`] adds the checks
  of a checked run (below).
- [`internal/build/pipeline.tl`] and [`lang/driver.tl`] drive
  them over a tree. Each module's declarations come first, in the order
  its requires give. Then comes its body, with its errors judged against
  the markers (above), and then its Lua and bytecode.
  [`lang/compile_grammar.tl`] does the same for
  `cosmic compile` and a lone file.

The Lua standard library's declarations are not in the checker. They are
in [`lang/stdlib.d.tl`], the typing the checker takes without proof.
[`lang/prelude.d.tl`] holds the names of the language itself (`any`,
`thread`, `userdata`). Both are written in cosmic's grammar from tl's
declarations. The tl license travels in the bill of materials, as
[`internal/build/bom/tl.pin`]. Auditing or changing one is an edit of
that file and touches no checker logic. The binary carries both as rows
of `decls` ([`lang/checker_declarations.tl`]), so a project is
typed against the declarations of the tool that builds it. `cosmic docs`
does not show them. It indexes the tree's modules, and neither file is a
module.

The boot compiles the checker once with the pinned release
([`internal/ci/cosmic-driver.pin`]), as a seed. A `build.zig` step runs
`bin/cosmic-bootstrap compile` over the files
[`internal/build/seed.txt`] lists, and zig caches the Lua it writes. The
bridge ([`core/bridge.lua`]) loads that Lua as stage one. Stage one
compiles the same files again from the tree, to stage two. Stage two is
the tree's own generator applied to the tree's own source, so the tool
never depends on the pin's emitter. Stage two builds the rest of the
tree.

The boot checks that the first stage equals the second wherever the
generator writes what the release's generator does. It fails, listing
the files, unless `lang/SEED_DIFFERS` lists them (one path per line) as
declared to differ because of a generator change ahead of the pin. A
listed file that does not differ fails too, unless `COSMIC_BOOTSTRAP`
names the seed instead of the pin. The seed sources outside the standard
library, except the entry [`internal/build/seed.tl`], are in the
compiler's identity, and so in every compile's key. They are also in the
tool's image hash, so an edit to one boots the tool. A standard library
file that the seed lists is not, so an edit to its code only rebuilds
the tool. The running tool compiles the file, and the new tool writes
itself once more.

The grammar is Teal's, made smaller and explicit.

- A declaration is `local record R`, `local class C`,
  `local interface I`, `local enum E` or `type X = require("m")`. An
  enum holds strings, or `local enum E: integer` holds named integers.
  The name of an integer enum is also the table of its values, with
  `E.of(n): E?` and `E.name(v): string`. A module returns one of them,
  or a local declared with its type.
- `e!`, written on a name, a call or an index, is `must(e)`. On a call
  that returns `T` or `nil, Failure`, it returns the value or raises
  with the reason. On a value that may be nil, it returns the value. It
  raises at nil alone, so `false` passes: `Json.decode(text)!` may be
  `false`.
- An optional type is `T?`, and an optional field `name?: T`. `T | nil`
  is refused.
- A field is fixed unless declared `mut`. A collection parameter is a
  view unless declared `mut {T}`.
- There are no casts (`as`) and no `goto` except a continue. A `;` may
  end a statement, as in Lua, and `cosmic fix` deletes it.
- There is no `setmetatable`. You write a class's methods as methods,
  and the compiler writes its metatable. The one exception is the weak
  table `setmetatable({}, { __mode = "k" })`, which has the `mut` map
  type its place declares. The collector drops its entries when it
  likes, so a read of it is always optional.
- There is no `global` and no `#!` first line.
- There is no `a and b or c` for a choice.
  `if ... then ... else ... end` is an expression. A throwaway chunk of
  `cosmic -e` (or `cosmic -`) is exempt from this rule.
- There is no call with a string argument without parentheses.
- `pcall` is typed, and its alternatives are told apart by a test of its
  first value. What a coroutine yields and returns is `any`, and nothing
  is sent in: its body reads the locals around it.

A call can return several lists (`(true, R) | (false, E)`,
`(T) | (nil, E)`). A position tells its lists apart when it is `true` in
one and `false` in the other. A position also tells them apart when it
is `nil` in one and never nil in the other. An optional, `any`, a type
variable with no bound, or a union with one, may be nil. A bounded type
variable is never nil, including `T is Some`. A test of any local of
`local v, why = f()` for its truth or against `nil`, `true` or `false`
narrows the others.

Such a call cannot be a statement, and cannot be assigned to a single
unused name (`local _ = f()`, `failure_ignored`). Bind its values, or
discard them on purpose with `local _, _ = f()`. A `<close>` local is
never nil, for the same reason. `assert(f())` gives the values of one
list: the list whose first value is never nil or false, where every
other list's first value is `nil` or `false`. The failure a library
returns is a [`cosmic.failure`]. It holds its message, the path it
concerns and its errno separately, with `tostring` for its text. A type
changes only by a guard: `is` of a class or a tagged union, or a
validator ([`cosmic.shape`]). `any` is legal only where untrusted data
enters. `{any: any}` is the type of a table nothing is known of. Every
table is a `{any: any}`. It is read-only and never `mut`, and each key
and value read from it is `any`. So `v is {any: any}` tests untrusted
data for a table, and proves nothing else.

Two uses of a generic declaration are related by how its body uses each
type parameter. [`lang/relation.tl`] reads that from the fields, methods
and listed interfaces. A parameter is covariant where it is only read
out, and contravariant where it is only taken in. It is invariant where
it is read and written (a `mut` field, a `mut` collection, a map's key),
or not used at all. A tag type such as `Tagged<Meters>` is invariant
because its body does not use the parameter. Nothing declares variance.

The rules the checker holds, each with its own codes, are these.

- Nil is its own type, in no other. An index read of a map or an array
  may be nil, and arrays are dense.
- A condition is a boolean or an optional.
- `or` and `and` return what they say.
- A local is assigned before it is read. That includes a read by a
  function that names it and may run first.
- A place is a local, or a path of fixed fields, `a.b.c`. A test narrows
  a place. The place stays narrowed until something drops the fact: an
  assignment, a write that may reach it, or code that may run. A
  function literal begins without the facts of the places that can
  change before it runs. A local that any function assigns is never
  narrowed.
- `never` is the bottom type, the type of a call that does not return.
  Code after such a call is unreachable.
- A function type stands for another when its parameters accept what the
  other's do, and its returns are subtypes of the other's. A tail
  (`T...`) in the other's returns takes any number of values. A function
  with several overloads is a value only where a function type is
  declared for it, which picks the first overload that fits.
- A record, class or interface is below an interface it lists. It is
  also below an interface whose fields it has, each of the exact type
  the interface declares (with a function field's receiver as its own),
  `mut` and omittable alike. A type that lists an interface has each
  field of it that it leaves out (a class has each except a method), and
  may declare a fixed field, which is read-only, with a type below the
  interface's. Two records, or two classes, are two types, whatever
  their fields.
- A table literal of named items with no type given is a record of its
  own. Its fields have the types of its values, and are `mut` where the
  program writes them through its local. It is below a declared record
  that is not a class, and has no methods and no array part, when two
  things hold: each field it gives is below the declared one (exact and
  `mut` for a `mut` field), and each field it lacks is fixed and
  optional or nilable. It is also below a map `{string: V}` that is not
  `mut`.
- A type parameter has at most one bound, which its argument meets:
  - An interface.
  - `Ordered`: a number type, a string type, or a class that declares
    `__lt` and `__le`. `<` compares its values.
  - `Numeric`: `integer` or `number`, whose arithmetic returns its own
    type.
  - `Key`: a type a map is keyed by.
  - `Some`: a type that is never nil.

  A type parameter keys a map only where `Key` or an interface bounds
  it.
- A record is not a map.
- An enum is a set of strings. It is below an enum, or a union of string
  literal types, that holds each of its strings. (`"circle"` is the type
  of that one string.) A union of enums is told apart by `is`.
- A test of a place against a string narrows the place to that literal
  where the test holds, and to its other strings where the test fails.
  So a chain over every string ends a function.
- A record that is not a class is tested by `is` only where the run-time
  Lua can tell it apart. That holds when the record is the only table a
  value may be, when a tagged union's tag identifies it (which `is` then
  reads), or when only that record of the union declares a required
  field.
- There is no implicit conversion. `integer` is not concatenated without
  `tostring`, and a number does not compare with a string.
- The error-slot discipline of the third principle
  ([`lang/syntax_contracts.tl`]) holds the tree's functions
  that return `T?, string`, or a failure record as one of their lists
  (`(T) | (nil, Failure)`), to the checks on their callers. A statement
  may not drop a `Failure?` that a function returns alone.

An error carries a `code`, and the places and values it is about. Its
message is written from them. Each code has a row in the catalog
([`internal/build/error_catalog.tl`]) with the rule, why the language
holds it and the fix, which `cosmic docs <code>` shows. A refusal of a
form the old grammar wrote carries the fix that says how to write it now
([`lang/removed_fix.tl`]). A rule that refuses more lands with
its code and its row together.

The tree is held to the rules by markers. A stage of the checker may
still make a finding in the tree. The stages are `scoped`, `declared`,
`checked`, and `untyped` (for the calls whose callee the checker could
not type). Such a finding is held where it occurs, by a trailing comment
such as `-- checked: map_field` ([`lang/markers.tl`]). The
tests hold any, where they pass a wrong value on purpose, and a few
files hold the codes [`internal/build/marked_files.tl`] lists, with the
reason. A marker in any other file is refused. A module is refused for a
finding with no marker. A tree check fails for a marker whose finding is
gone, and `cosmic fix` removes such a marker. A project outside the tree
has no markers, so every error refuses its module.

A build refuses a Teal `global` declaration in every source it holds:
modules, tests, examples, guide examples and `.d.tl` files. The forms
are `global x`, `global function`, `global record`, `global interface`,
`global enum`, `global type`, and a `function f()` with no local `f` in
scope, which writes a global. A module's compile key holds its kind, its
source, what it names of the modules it requires
([`internal.build.compile_reads`]), and the compiler's identity. A
global reaches other modules by none of those, so a cached compile could
stand after the module that declares the global changes. Everything a
module sees comes through a `require`, which the key covers. A Lua
runtime trick the checker cannot see, `local _ENV = ...`, is refused. A
file run by `cosmic --standalone` is checked and refused on a type
error. Its compile is cached by content hash, like any compile.

The same holds for what a `require` names. The build reads a module's
dependencies from the literal names handed to `require("m")` and to
`pcall(require, "m")`, anywhere in the file. (`pcall(require, "m")` is
the probe for a module that may be absent.) A dependency is carried into
a built program, held in a test's closure and covered by its key. A
`require` whose name is computed, `require(name)` or
`pcall(require, name)`, names no module the build can see, so the parser
refuses it (`computed_require`). To choose between modules, require each
by its literal name and pick from a table. This holds for `cosmic.*` and
C modules as well as a project's modules. A literal name that no
database holds is no edge, and a probe of it returns false when it runs.
A `.d.tl` file imports only with `local type T = require("m")`, whose
name is a literal already.

[`cosmic.load`] is the one way for a program to run a Teal file that the
build does not see. It is no `require`: the program names the type that
the file must return, the checker checks the file, and the program gets
a value of that type or a failure ([`internal.cosmic.loading`]).
[`cosmic.teal`] only checks. The checker is modules of `lang/`, which
the library requires as any other, so a built program that requires one
of the two carries it, with the whole standard library for the file to
require, and no other program does. Nothing that a build carries, keys
or lists depends on a file loaded so.

`require` is a special form. The build reads only a direct call by its
name, `require("m")`, and `pcall(require, "m")` with `require` as
pcall's first argument. A parenthesised literal counts as a literal. Any
other use of the name is refused (`require_value`): kept in a variable,
in parentheses, or passed to another call. So a load of a module the
build cannot see has no spelling in checked code.

A chunk built by `load` gets, by default, an environment of its own,
loaded as text. It holds the base functions that share no state with the
host (not `collectgarbage` or `warn`). It holds copies of the pure
libraries, without `string.dump`, `math.random` and `math.randomseed`,
so a chunk that writes into `string` changes its copy. It holds no
`require`, `package`, `_G` or `_ENV`, and no metatable leads back to the
globals. Method calls on strings go through the real metatable to the
host's own `string`, which the chunk cannot change.

Nor can the chunk spell the class forms of the compiler's Lua:
`{ ... } @ C`, and `@v`, which reads a metatable whatever `__metatable`
says. `load` refuses the mode that reads them. Only
[`internal.cosmic.compiled`] passes that mode, for the Lua the compiler
writes. A program that runs a chunk needing the globals passes them as
its environment, through [`internal.cosmic.globals`]. Only the tool and
its tests may require that module. (The tree check `requirers` lists who
does.) A non-test module may read `package` only if the tree check
`package_readers` lists it. So the searchers and the table of loaded
modules are no way around the build's edges. The type checker is a
second barrier: `_G`, `_ENV` and `debug` have no declaration. The
barrier the build relies on is the first.

`: never` is a flag on a function type. A helper that only raises or
exits declares it (`error`, [`Proc.exit`], a module's `spec_error`). A
call of one ends its block, so code below an
`if x == nil then fail() end` guard sees `x` narrowed. Nothing infers
the flag from a body. A declaration that returns anyway is a bug in the
declaration.

A checked test run (`cosmic test --check-types`) finds where the
checker's conclusions are false. It compiles the tree with a call of a
hook at each read of a place a test narrowed (`if x then`, `~= nil`,
`is`, `type()`, `assert`). The call carries the place, the kinds the
test took out, and the classes and tags it told apart. The hook raises
"fact violated at file:y:x" for a value the fact is false of. That fails
the test, and is kept as a row of `type_violations`. A checked run also
checks the kind of the value at typed parameters, and at most returns
and writes of a record's field ([`lang.boundary_checks`]). The programs
the checker accepts that the run fails are its holes, found by real runs
([`doc/testing.md`] has the rest). The known holes are in the [soundness
record](guides/internal/soundness.md), each with a program. The run
changes the Lua, so its compiler has an identity of its own
([`internal.build.importer`]'s `checked_tool`) in every compile key. Its
projection is written aside (`cosmic.checked.db`). The tree's
projection, the tool and every executable `cosmic build` writes never
carry a check.

The spirit is consistent, strong, explicit typing. It is the same shape
the languages that hold it converged on: the top type inert until
narrowed, no casts, the escape hatch in one greppable region, boundaries
decoded through declared shapes. A runtime-checked cast is not possible
in Teal because Lua erases record types, so shapes construct their
records rather than asserting them. Compilation performs the
checking. `cosmic check` reports what `cosmic fix` would find or change,
and writes nothing. `cosmic fix` reads and checks the
files it is given, and writes each Teal file in the layout of
[`internal.build.fix.format`].

### the runtime

cosmic uses one Lua state on one thread, with coroutines over `poll`.
Every blocking binding takes a timeout and can run from one event loop,
written in Teal over the `poll` binding. [`Server.serve`] and
[`cosmic.http`] requests are coroutine-driven. CPU parallelism uses
processes, through `child`.

The C layer is re-entrant, which costs discipline, not code. It has no
static buffers and no process-global state outside the entry. Every
binding takes its context explicitly. Each connection opens its own
SQLite handle and never shares it across a boundary that could later be
a thread. One state per OS thread with message passing stays open as a
later addition that rewrites no bindings.

### tls

AWS-LC is vendored whole and built by [`internal/build/vendor_libs.zig`]
from its own source lists and pre-generated assembly
([`internal/build/aws_lc.zig`]), with no CMake. It provides TLS with
post-quantum key exchange. Its libcrypto is C. Its libssl is C++,
compiled with no exceptions, RTTI, or guarded statics, so no C++ runtime
is linked.

cosmic pins its own policy (`tls_policy` and the lists beside it in
[`core/tls.c`]) instead of using AWS-LC's defaults, which a vendor bump
could change unseen. By default, a connection accepts only TLS 1.3 and
the hybrid ML-KEM groups (`COSMIC_TLS_HYBRID_GROUPS`), so a recorded
session stays closed to a future quantum computer. A peer with neither
is refused, and the error names `classical = true`. Setting
`classical = true` on a [`cosmic.http`] request or a [`cosmic.tls`]
configuration also accepts TLS 1.2 and the classical groups after the
hybrid ones (`COSMIC_TLS_GROUPS`). The client keys connection reuse on
the groups and versions, so a classical request never shares a strict
connection. Only 256-bit ciphers are accepted (`COSMIC_TLS13_CIPHERS`).
TLS 1.2 allows only ECDHE with AES-256-GCM or ChaCha20-Poly1305
(`COSMIC_TLS12_CIPHERS`). AWS-LC's default list also allows static RSA,
which has no forward secrecy, as well as CBC and AES-128. No SHA-1
signature algorithm is offered or accepted. A server uses its own order
of groups and TLS 1.2 suites over the client's. A client that lists a
classical group first still gets a hybrid group when it offers one. TLS
1.3 suites follow the client's order.

libcrypto provides digests and HMAC through the EVP API: MD5 and SHA-1
(named `unsafe-md5` and `unsafe-sha1`), and the SHA-2 and SHA-3 sizes.
The library seeds its own generator from the OS. [`cosmic.hash`] is the
Teal interface to it, built over the `digest`, `hmac`, and streaming
hasher bindings in [`internal.cosmic.hash`]. Every SQLite handle
provides the same functions, so a query can hash in place.

libcrypto provides authenticated encryption (ChaCha20-Poly1305) through
its EVP_AEAD API. [`cosmic.cipher`] wraps the raw
[`internal.cosmic.cipher`] table. [`cosmic.key`] agrees on X25519
secrets over the same table.

The TLS client under [`cosmic.http`] (TLS 1.3, and 1.2 with `classical`)
comes from [`cosmic.net`]. Both client and server use libssl directly
([`core/tls.c`]) with session tickets and the session cache disabled, so
no session resumes. This is intentional:

- Measured with a P-256 certificate and X25519MLKEM768, a resumed TLS
  1.3 handshake costs the server only about 5% less than a full one. It
  skips the certificate and one signature, opens a ticket, and still
  agrees on a fresh key.
- Tickets add a ticket key, sealed with AES-128 by default, which is
  below the 256-bit suites accepted. If stolen, that key lets an
  attacker forge any client's resumption, pose as the server to a
  resuming client, and read recorded TLS 1.2 sessions until the key
  rotates.
- With tickets, a client certificate would not be checked again for up
  to 7 days, because each resumption renews the ticket.
- 0-RTT would add replayable requests.

An RSA certificate (slow to sign) or an ML-DSA certificate (large to
send) is the case to measure again.

In the checked core, AWS-LC allocates on the counted heap.
[`core/testing_checked.c`] defines the library's `OPENSSL_memory_*`
hooks, so a walk of every allocation failure refuses the library's
allocations too.

Mozilla's root bundle ships in the binary's own database, one row per
certificate. It is identical on every machine, and only a pinned bump
updates it. The core parses it once. By default, a TLS connection
(including a proxy connection) verifies against the roots of the
authorities that issue for most of the web ([`Http.minimal_roots`]). It
verifies against the whole bundle when the program, its build
(`--roots`), or `COSMIC_CA_ROOTS` specifies "mozilla". `SSL_CERT_FILE`
adds certificates for corporate proxies without making per-machine trust
the default.

Signatures come from AWS-LC. [`cosmic.key`] is the Teal interface, and
the raw [`internal.cosmic.sign`] table holds the bindings. An Ed25519,
RSA, or ML-DSA key is read once into an opaque value that signs from
then on. For Ed25519, that value holds the seed and its public key
together, and no binding accepts a separate public key for signing. Two
signatures of one message under one seed and two public keys reveal the
secret.

[`cosmic.bigint`] provides arithmetic on integers of thousands of bits.
It uses AWS-LC's BIGNUM (the same implementation used by RSA and ECC),
with bindings in the raw [`internal.cosmic.bigint`] table. Arithmetic on
secrets calls AWS-LC's constant-time functions, which no public header
declares. [`core/bigint.c`] includes them from
`crypto/fipsmodule/bn/internal.h`, which `build.zig` adds to the core C
include path.

### the sandbox

The sandbox is an opt-in library and the toolchain's own fence. It does
not promise default-deny for user scripts. Hard containment of a script
is the host's job. The module makes sandboxing one call when a caller
wants it in-process.

See [the threat model](threat_model.md) for what the sandbox promises,
what it trusts, and where it is known to fall short.

The policy model covers what Landlock plus seccomp on Linux and Seatbelt
on macOS both enforce:

- read, write, and exec under paths.
- network none, loopback, or all.
- TCP connect and bind by port.
- new processes allowed or denied.
- inherited by children, and never liftable.

On Linux, Landlock enforces the path and port rules, and seccomp
enforces the rest. Currently, `spawn`'s `grants` hold paths, and its
`offline` namespace holds the network, the same on every kernel.
`network none` denies `socket` for the internet families, because
Landlock sees no UDP below ABI 10. `no new processes` denies `clone`. It
does not deny `execve`, because that would block the sandbox's own
launch, and a self-replacing exec is not a new process. Every denial
returns one errno on both OSes, chosen once, regardless of which kernel
mechanism produced it.

Per-host network rules are not in the kernel's part of the core.
Landlock's port rule has no address, so "only the proxy's port" reaches
any host on that port, and no Landlock ABI or seccomp filter can close
it. A policy's `{ connect = "host:port" }` grants hold per-host rules
instead, on both OSes. Starting a child runs a network relay that
connects only to the granted hosts ([`Child.start`]). A
`{ credential = "NAME", host = "host" }` grant tells the relay to send
the program's requests to that host itself, using a secret the program
does not hold. For that host alone, the relay terminates the program's
TLS with a certificate made for that child start, and never for the host
of a `connect` grant. A caller who needs more uses the Linux extensions
below or a container.

On Linux, a grant covers every file beneath its path, and Landlock only
adds access. No rule can exclude one file from a granted directory. At
boot, a cosmic child's core confines itself to its policy without the
`rx` access given to the core's own file at start, unless the policy
runs that file again. If a host program sits beneath a directory granted
to its child, such as a scratch directory, the child can still read the
host program along with its modules and database. This is a known limit.
Place a host program outside the directories granted to its children. On
macOS, the core's Seatbelt profile grants the core `r` at boot wherever
it sits, so a child on macOS can always read its own program.

Linux extensions can only deny what the core allows, never allow what
the core denies. They are a loopback-only network namespace, seccomp
syscall lists, a private mount namespace, and abstract socket scoping.
The scope restricts connect or send to an abstract name, not bind. A
confined program without its own network namespace can bind a socket
pair to a free name, taking it from a host service that binds it later,
and can learn which names are taken (core/promises.c). A `nest` start
has no Landlock domain, so it has no scope. The filter lets it create a
unix socket only in its own network namespace (`offline`), and the start
refuses to hand it a socket that could still connect or send.

Intended: macOS reports Linux extensions as `skipped` by name. Intended:
every section reports `full`, `degraded`, or `skipped` from a
conformance cell that ran, never from an ABI number. A Landlock ABI
below 3 cannot restrict truncate. gVisor has no Landlock at all. A
healthy ABI 7 has been seen to misenforce one right on one host. None of
these is an error.

Intended: one conformance matrix runs under the same declared policy on
every CI lane and fails on any cell that differs. Its cells are: read
inside and outside, create, unlink, rename across the boundary, symlink
escape before and after restriction, truncate, UDP under `none`, allowed
and denied ports, bind, and a new process. Equivalence is a test, not a
claim.

### the command line

Commands use verbs, with a bare path meaning run: `cosmic build`,
`cosmic test`, `cosmic fix`, `cosmic docs`. `cosmic file.tl` runs a
file.

`-e` runs a one-liner. `cosmic -e '<chunk>'` runs a chunk of Teal
against the standard library, with no tree. cosmic checks the chunk as
it checks a file. A type error exits 4, the status for code that did not
compile, prints the checker's messages, and runs nothing. The chunk
loads the library with `require("cosmic.json")`, as a file does, with
nothing pre-bound. It may also require the tool's own modules, which
only the tool's one-liner may require. The words after the chunk are its
`...`.

`build` builds the tree and writes an executable for each `cmd/<name>/`
in it. A library tree builds too, and a tree with binaries ships from
the one verb. Every verb takes paths to narrow its scope, with these
exceptions:

- `uses` takes paths after its symbol.
- `docs` takes words to search for.
- `sql` takes one statement and names its database by option, since a
  statement already says which rows it reads.
- `bom` and `pack` take a program's file.
- `cache clean` takes the names of caches.
- `help` takes a verb.

A verb's exit code is its verdict, and its stdout is its result alone.
Its stderr says what went wrong. A passing run ends on stderr with a
summary of how it went (`test` prints its summary last on stdout, as its
result). A file run, `--standalone` and `-e` are programs, not verbs.
They print only their own output, and exit with what they return, or 4
when the file did not compile. `cosmic help` prints an index with a line
per verb. `cosmic help <verb>` prints that verb's full text and options.
`cosmic help exit` prints the exit codes and summaries. There are no
other stock-interpreter flags and no argv[0] personality. Each of these
runs in [the command-line guide](guides/command-line.md).

From a project, `docs` and `uses` cover the project's own code and the
public standard library. That is `cosmic.*` less `internal`, tests, and
what a closed directory keeps to itself: what a builder reads, never the
build that made the binary. Inside cosmic's own tree, they cover
everything.

The verb is `fix` rather than `format`, because there is one verb and
not two. It parses the source and applies whatever structural rewrites
the lint has earned. It renders the result rather than splicing it, so a
fix reads the same as untouched source. `cosmic check` writes nothing
and fails on anything `fix` would have changed.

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

The build directory, which internal/build/paths.tl names, is outside the
tree. It is
`$XDG_CACHE_HOME/cosmic/trees/<sha256 of the canonical root>`, or under
the absolute base that `COSMIC_BUILD_HOME` names. It holds cosmic.db,
carried.db, build.db, stores/, bin/, core/ and the rebuild lock. Nothing
falls back to a checkout's `o/`, which the build never reads.

[`cmd/cosmic/verb_help.tl`] says how to load the help of each verb of
`cosmic` (cmd/cosmic/help/<verb>.tl) and its place in `cosmic help`.
[`cmd/cosmic/verb_list.tl`] says how to load its spec
([`cmd/cosmic/verb_spec.tl`]). A verb's code is cmd/cosmic/<verb>.tl:
its command line, parsed once, and its run. A library that the verb
calls, such as internal/build/embed.tl, stays in internal/build/ and
takes typed options, never argv.

A module path is singular: [`cosmic.doc`], not `cosmic.docs`. A module
that grows past one file becomes a directory of the same name, so the
rule reaches those directories too. A CLI verb is an exception, as in
`cosmic docs`, because a verb names an action, not a thing. Intended:
other directories are singular too. Today some are plural, such as
doc/guides, doc/decisions and internal/build/reads.

Every module path is lowercase. No name is spelled differently because
of what it is. Reachability is a question of position instead. A
directory's own entry file is the one path outside code may import.
Every sibling beside it is reachable only from within that directory.
[`cosmic/fs.tl`] is `require("cosmic.fs")`, which is public.

A module too large for one file becomes a directory of the same name,
with an `init.tl` as its entry. That is the ordinary way Lua resolves
`require("cosmic.sandbox")` to [`cosmic/sandbox/init.tl`]. A sibling
beside it, [`cosmic/sandbox/policy.tl`], compiles as
[`cosmic.sandbox.policy`]. The checker refuses an import of it from any
file outside `cosmic/sandbox/`. The same rule applies everywhere in the
tree, not only under `cosmic/`. A nested directory with no `init.tl` has
no entry, so nothing in it is reachable from outside it. A top-level
directory with no `init.tl`, such as `cosmic/` and `internal/build/`, is
a namespace where every file is a flat module of its own.

In cosmic's own tree, the library (`cosmic/` and `lang/`) is the bottom
layer. A library module requires only the library, so the standard
library never depends on the tool that builds it. A program's directory
has no `init.tl`, so it is closed. `internal/build/` cannot require it
either.

Two more rules hold in every project:

- A module whose path has an `internal` directory, such as
  `app/internal/store.tl`, may be required only by modules under `app/`,
  as in Go. (A top-level `internal/` is the project's own.) That rule
  replaces the closed-directory rule for the module.
- A module of a closed directory is open to every importer when its
  opening doc block holds the line `--- @public`. That is how
  [`cosmic.http.server`] and many others are open. The line `--- @tree`
  opens it to the modules of its own tree alone, as
  [`cosmic/relay/address.tl`] is. `cosmic docs cosmic` leaves it out, a
  bare `cosmic docs` in the tree lists it, and a project may not require
  it.

A module declares in the same way, with the line `--- @computes`, that
it only computes. It then requires only modules that also declare
`--- @computes` and an audited list of the C bindings, and uses no
global that reaches a file, a process or the loader. Each module is
responsible for its own text, so the claim holds for all that it
reaches. [`cosmic.html`], [`cosmic.url`], [`cosmic.cbor`],
[`cosmic.dns`] and the other readers of untrusted bytes are held to it.
The claim is about code. A function that a caller passes in does what
the caller's code does, and a memory fault in the C below is not
contained. Only a sandbox limits what a process may do. The rule is in
[`lang.computes`].

Test support is a file in the top-level `test/` directory. In cosmic's
own tree, a test or test support may be required only by a test or test
support, since the tool carries neither. A module of the library
(`cosmic/` and `lang/`) requires only the library, so the library never
requires the tool. One place does not fit the directory rule. It is a
stated exception, with a `TODO:` in
[`lang/positions.tl`]: `internal/cosmic/` is internal to the tree
root, since the tool and its tests are the library's implementation too.

That is the position rule again, rather than a list to maintain. It
lists places (the binary the tool is, and the tests that check it),
never modules. A new file under `internal/build/`, or a new test, needs
no entry anywhere. A project tree may hold no `cosmic`-prefixed path at
all, unless it is cosmic's own tree. A project can never place itself as
a false sibling to claim another module's private surface.

Entry-point reachability is settled. Whether an exported function's own
name is capitalized by convention, `fs.Read` rather than `fs.read`, is a
readability question. It is not yet decided, and the checker does not
enforce it either way.

Positional reachability is a compile-time check over statically written
imports. It says nothing about a value already held by a script that
walks a table's fields at runtime. That is why [`cosmic.sqlite`] and
[`cosmic.store`] keep their own stronger mechanism: no requireable name
at all. They keep it on top of this rule, rather than instead of it.

### the surface

The tier order is a reading order for what to write, not a size target.
A name marked intended is not a module yet.

- **core**: [`cosmic.fs`], [`cosmic.child`], [`cosmic.env`],
  [`cosmic.proc`], [`cosmic.hash`], [`cosmic.sqlite`], [`cosmic.json`],
  [`cosmic.time`], [`cosmic.rand`], [`cosmic.flags`], [`cosmic.string`],
  [`cosmic.errno`], [`cosmic.errors`], [`cosmic.log`], [`cosmic.test`],
  [`cosmic.coverage`], [`cosmic.doc`] and [`cosmic.shape`]. The checker
  and the syntax tree are [`lang/check/init.tl`] and [`lang/ast.tl`],
  and the Teal compiler is the rest of `lang/`. The formatter is
  [`internal.build.fix.format`], and embedding is
  [`internal/build/embed.tl`].
- **second**: [`cosmic.http`], [`cosmic.net`], [`cosmic.dns`],
  [`cosmic.zip`], [`cosmic.tar`], [`cosmic.compress`], [`cosmic.codec`],
  [`cosmic.image`], [`cosmic.bigint`], [`cosmic.url`],
  [`cosmic.sandbox`], [`cosmic.signal`], [`cosmic.poll`],
  [`cosmic.directory`], [`cosmic.service`], [`cosmic.stream`],
  [`cosmic.template`], [`cosmic.volume`] and [`cosmic.browser`]. SSE is
  [`cosmic.web.sse`]. A UUID is [`Rand.uuid`], and a short
  id that a person or a model names again is [`Rand.id`]. A fetch is the
  `cosmic fetch` verb over [`cosmic.http`]. Intended: `re`, `ip`,
  `ksuid`, `fd`, `tty`, `ansi`, `user`, `host`, `deep`, `graph`, `fuzzy`
  and `literal`.
- **later, if pulled**: namespaces and egress proxying beyond what the
  sandbox core needs, `shm`, `instrument`, `html`, `css`, `js`. Of
  these, `html` is built ([`cosmic.html`]).

A module for a file format names a reading function by what the function
takes. `read` takes a path ([`CsvFile.read`]) and stands in a module of
its own, so that the decoder only computes. `decode` takes the text or
bytes themselves ([`Csv.decode`], [`X509.decode`]). `parse` is for a
syntax rather than a file's format: a URL, a date, a diff.

The open questions are the records of [decisions/](decisions/README.md)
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
[`lang.driver`]: ../lang/driver.tl
[`internal.build.parse_derive`]: ../internal/build/parse_derive.tl
[`internal.build.derivation`]: ../internal/build/derivation.tl
[`internal.build.code_identity`]: ../internal/build/code_identity.tl
[`internal.build.identity`]: ../internal/build/identity.tl
[`internal.build.importer.analyzer_identity`]: ../internal/build/importer.tl
[`internal.build.importer`]: ../internal/build/importer.tl
[`lang.positions`]: ../lang/positions.tl
[`internal.build.reboot.own_tool`]: ../internal/build/reboot.tl
[`internal.build.reboot.checkout_exit`]: ../internal/build/reboot.tl
[`internal.build.test_worker`]: ../internal/build/test_worker.tl
[`internal.build.fix.format`]: ../internal/build/fix/format.tl
[`internal.build.work`]: ../internal/build/work.tl
[`internal.build.writer`]: ../internal/build/writer.tl
[`internal/build/bom.tl`]: ../internal/build/bom.tl
[`internal/build/bom/tl.pin`]: ../internal/build/bom/tl.pin
[`lang/checker_declarations.tl`]: ../lang/checker_declarations.tl
[`internal/build/closure_store.tl`]: ../internal/build/closure_store.tl
[`lang/compile_grammar.tl`]: ../lang/compile_grammar.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/build/dispatched_features_test.tl`]: ../internal/build/dispatched_features_test.tl
[`lang/driver.tl`]: ../lang/driver.tl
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
[`lang/removed_fix.tl`]: ../lang/removed_fix.tl
[`internal/build/seed.txt`]: ../internal/build/seed.txt
[`internal/build/shared_compiles.tl`]: ../internal/build/shared_compiles.tl
[`lang/syntax_contracts.tl`]: ../lang/syntax_contracts.tl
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
[`cosmic.browser`]: ../cosmic/browser.tl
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
[`core/kernel/kernel.h`]: ../core/kernel/kernel.h
[`core/lexer.c`]: ../core/lexer.c
[`core/native/host.h`]: ../core/native/host.h
[`core/native/host_check.tl`]: ../core/native/host_check.tl
[`core/native/image.c`]: ../core/native/image.c
[`core/native/seal.c`]: ../core/native/seal.c
[`core/protobuf.wuffs`]: ../core/protobuf.wuffs
[`core/sealed_vfs.c`]: ../core/sealed_vfs.c
[`core/shortest.c`]: ../core/shortest.c
[`core/tags.wuffs`]: ../core/tags.wuffs
[`core/volume_vfs.c`]: ../core/volume_vfs.c
[`core/wasm/app/offline.js`]: ../core/wasm/app/offline.js
[`core/wasm/disk.mjs`]: ../core/wasm/disk.mjs
[`core/wasm/entry.c`]: ../core/wasm/entry.c
[`core/wasm/host.mjs`]: ../core/wasm/host.mjs
[`core/wasm/host_cases.json`]: ../core/wasm/host_cases.json
[`core/wasm/host_check.mjs`]: ../core/wasm/host_check.mjs
[`core/wasm/keys.mjs`]: ../core/wasm/keys.mjs
[`core/wasm/leases.c`]: ../core/wasm/leases.c
[`core/wasm/page_check.mjs`]: ../core/wasm/page_check.mjs
[`core/wasm/passkey.mjs`]: ../core/wasm/passkey.mjs
[`core/wasm/process.c`]: ../core/wasm/process.c
[`core/wasm/services.mjs`]: ../core/wasm/services.mjs
[`core/wasm/system.c`]: ../core/wasm/system.c
[`core/wasm/worker.mjs`]: ../core/wasm/worker.mjs
[`core/wasm/worker_check.mjs`]: ../core/wasm/worker_check.mjs
[`core/wasm/worker_http.mjs`]: ../core/wasm/worker_http.mjs
[`core/wasm/worker_stores.mjs`]: ../core/wasm/worker_stores.mjs
[`core/watch.c`]: ../core/watch.c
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
[`cosmic.factotum.page`]: ../cosmic/factotum/page.tl
[`cosmic.factotum.srv`]: ../cosmic/factotum/srv.tl
[`cosmic.failure`]: ../cosmic/failure.tl
[`cosmic.flags`]: ../cosmic/flags.tl
[`cosmic.fs.srv`]: ../cosmic/fs/srv.tl
[`cosmic.html.markdown`]: ../cosmic/html/markdown.tl
[`cosmic.html.tree`]: ../cosmic/html/tree.tl
[`cosmic.html`]: ../cosmic/html.tl
[`cosmic.http.h1`]: ../cosmic/http/h1.tl
[`cosmic.http.server`]: ../cosmic/http/server.tl
[`cosmic.image`]: ../cosmic/image.tl
[`cosmic.json`]: ../cosmic/json.tl
[`cosmic.load`]: ../cosmic/load.tl
[`cosmic.log`]: ../cosmic/log.tl
[`cosmic.net`]: ../cosmic/net.tl
[`cosmic.password`]: ../cosmic/password.tl
[`cosmic.poll`]: ../cosmic/poll.tl
[`cosmic.protobuf`]: ../cosmic/protobuf/init.tl
[`cosmic.rand`]: ../cosmic/rand.tl
[`cosmic.regex`]: ../cosmic/regex.tl
[`cosmic.sandbox.policy`]: ../cosmic/sandbox/policy.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`cosmic.service`]: ../cosmic/service.tl
[`cosmic.shape`]: ../cosmic/shape.tl
[`cosmic.signal`]: ../cosmic/signal.tl
[`cosmic.stream`]: ../cosmic/stream.tl
[`cosmic.string`]: ../cosmic/string.tl
[`cosmic.tar`]: ../cosmic/tar.tl
[`cosmic.teal`]: ../cosmic/teal.tl
[`cosmic.template`]: ../cosmic/template/init.tl
[`cosmic.test`]: ../cosmic/test.tl
[`cosmic.tls`]: ../cosmic/tls.tl
[`cosmic.url`]: ../cosmic/url.tl
[`cosmic.volume`]: ../cosmic/volume.tl
[`cosmic.watch`]: ../cosmic/watch.tl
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
[`Directory.bind`]: ../cosmic/directory.tl
[`Directory.mount`]: ../cosmic/directory.tl
[`Directory.unmount`]: ../cosmic/directory.tl
[`doc/c.md`]: c.md
[`doc/guides/project.md`]: guides/project.md
[`doc/performance/aws-lc.md`]: performance/aws-lc.md
[`Fs.read`]: ../cosmic/fs.tl
[`Fs.save`]: ../cosmic/fs.tl
[`Fs.status`]: ../cosmic/fs.tl
[`Fs.write`]: ../cosmic/fs.tl
[`Http.minimal_roots`]: ../cosmic/http/init.tl
[`internal.build.compile_reads`]: ../internal/build/compile_reads.tl
[`internal.build.identity.apart_from_tool`]: ../internal/build/identity.tl
[`internal.build.importer.few`]: ../internal/build/importer.tl
[`internal.build.pipeline`]: ../internal/build/pipeline.tl
[`internal.build.refusals.uncarried_only`]: ../internal/build/refusals.tl
[`internal.cosmic.compiled`]: ../internal/cosmic/compiled.d.tl
[`internal.cosmic.globals`]: ../internal/cosmic/globals.d.tl
[`internal.cosmic.loading`]: ../internal/cosmic/loading.tl
[`internal.cosmic.relay_start`]: ../internal/cosmic/relay_start.tl
[`internal.cosmic.resolver`]: ../internal/cosmic/resolver.tl
[`internal/build/aws_lc.zig`]: ../internal/build/aws_lc.zig
[`internal/build/embed.tl`]: ../internal/build/embed.tl
[`internal/build/marked_files.tl`]: ../internal/build/marked_files.tl
[`internal/build/native_host.zig`]: ../internal/build/native_host.zig
[`internal/build/seed.tl`]: ../internal/build/seed.tl
[`internal/build/vendor_libs.zig`]: ../internal/build/vendor_libs.zig
[`internal/build/wasm.zig`]: ../internal/build/wasm.zig
[`internal/build/wasm_program.tl`]: ../internal/build/wasm_program.tl
[`internal/cosmic/cache_tree.tl`]: ../internal/cosmic/cache_tree.tl
[`internal/cosmic/disk_files.tl`]: ../internal/cosmic/disk_files.tl
[`internal/cosmic/machine_keys.tl`]: ../internal/cosmic/machine_keys.tl
[`internal/cosmic/machine_sign_ins.tl`]: ../internal/cosmic/machine_sign_ins.tl
[`internal/cosmic/mounted_files.tl`]: ../internal/cosmic/mounted_files.tl
[`internal/cosmic/name_watch.tl`]: ../internal/cosmic/name_watch.tl
[`internal/cosmic/ninep_client.tl`]: ../internal/cosmic/ninep_client.tl
[`internal/cosmic/ninep_parts.tl`]: ../internal/cosmic/ninep_parts.tl
[`internal/cosmic/ninep_server.tl`]: ../internal/cosmic/ninep_server.tl
[`internal/cosmic/ninep_websocket.tl`]: ../internal/cosmic/ninep_websocket.tl
[`internal/cosmic/reach.tl`]: ../internal/cosmic/reach.tl
[`internal/cosmic/volume_calls.tl`]: ../internal/cosmic/volume_calls.tl
[`internal/cosmic/volume_history.tl`]: ../internal/cosmic/volume_history.tl
[`internal/cosmic/volume_server.tl`]: ../internal/cosmic/volume_server.tl
[`internal/cosmic/volume_tree.tl`]: ../internal/cosmic/volume_tree.tl
[`internal/cosmic/watch_also.tl`]: ../internal/cosmic/watch_also.tl
[`Json.TextLayout`]: ../cosmic/json.tl
[`lang.boundary_checks`]: ../lang/boundary_checks.tl
[`lang.computes`]: ../lang/computes.tl
[`lang.lexer`]: ../lang/lexer.tl
[`lang/markers.tl`]: ../lang/markers.tl
[`lang/positions.tl`]: ../lang/positions.tl
[`Net.listen`]: ../cosmic/net.tl
[`Proc.find`]: ../cosmic/proc.tl
[`Rand.id`]: ../cosmic/rand.tl
[`Rand.uuid`]: ../cosmic/rand.tl
[`Store.holds`]: ../cosmic/store.tl
[`Store.host_program`]: ../cosmic/store.tl
[`Store.own_database`]: ../cosmic/store.tl
[`Volume.open`]: ../cosmic/volume.tl
[`X509.decode`]: ../cosmic/x509.tl
