# threat model

This document states what cosmic promises to hold against an attacker,
what it trusts to do so, and where each promise ends. It covers the
sandbox, services and keys, TLS, and the cache of test verdicts. [`doc/design.md`] explains
how each is built, and [`doc/crypto.md`] lists the algorithms.

## who attacks

- **A sandboxed program**: a program that [`cosmic.sandbox`] holds. It
  may run any code, such as a script a model wrote.
- **The network**: a server, a client, or anyone on the path between
  them. Whoever writes a file that cosmic parses has the same powers
  over the parser.
- **A wrong test**: a test that reads what it does not declare. It is a
  mistake more often than an attack, but it can leave a pass standing
  that is no longer true.

cosmic does not defend against:

- The user who runs cosmic, root on the host, or any other unsandboxed
  process of the same user.
- A fault in the kernel, in the hardware, or in a trusted part below.
- A program that exhausts resources its policy leaves unlimited. By
  default, CPU time, disk and memory are unlimited. Threads and
  processes are also unlimited unless `isolate` is set on Linux 5.17 or
  later. Where cosmic can create a cgroup for the sandbox,
  `limits.memory_bytes` and `limits.cpu_percent` bound all processes in
  the sandbox together. The relay that serves `connect` is outside both
  limits. Reserved huge pages of a file reached through a grant in a
  hugetlbfs mount, or through a descriptor handed to the sandbox, are
  also outside both limits (the filter refuses the others).

## the sandbox

A program started under a policy ([`Child.start`]) gets only what the
policy grants, except where the limits below allow more. If the host
cannot enforce a grant or a limit, the start fails.

- **Paths**: The program reads, writes, creates and executes files only
  at granted paths. Landlock enforces this on Linux, and Seatbelt on
  macOS.
- **System calls**: On Linux, a seccomp filter allows a fixed list of
  system calls and refuses the rest. `calls` grants add to that list. On
  macOS, Seatbelt refuses System V IPC calls.
- **Network**: The program has no network access without a grant. A
  `connect` grant opens the listed hosts and ports through a relay. When
  the relay resolves the name itself, it refuses any private, loopback
  or metadata address that no grant names as an address. A target routed
  by the caller (`routes`, `tailnet`) goes where the caller sends it,
  without address checks. With `ask_connect`, the relay may ask the
  caller about an ungranted target. A yes opens that host and port as a
  grant of the name does, and the same address checks hold.
- **Credentials**: A `credential` grant names one caller variable and
  one host. The program receives a placeholder. The relay sends the
  program's request over TLS to that host alone and puts the secret in
  the placeholder's place in an `Authorization`, `X-Api-Key` or
  `X-Goog-Api-Key` header
  ([`internal/cosmic/relay_credential.tl`]). The relay terminates the
  program's own TLS to that host with a certificate made for this start
  and its credential hosts. Only this program trusts the signing
  authority, and that authority's key is dropped at once
  ([`internal/cosmic/relay_certificate.tl`]). The relay follows no
  redirects and puts the placeholder back where a reply holds the
  secret. How a reply is cut into pieces tells the program nothing about
  the secret.
- **Environment and descriptors**: The program receives only the
  environment variables and descriptors passed at start. What a
  descriptor refers to is accessible regardless of the grants.
- **For good**: Any process the sandboxed program starts is held too,
  and no process in the sandbox can lift the hold.

[`Sandbox.restrict`] holds the calling process in the same way for the
parts of a policy that a running process can adopt. `cosmic file.tl`
runs a script unsandboxed: the sandbox is opt-in.

### known limits on both systems

- **The relay is the only check of a host.** No kernel rule names a
  host. Landlock's port rule has no address, and Seatbelt knows only
  `localhost` and `*`. Nothing in the kernel stops the relay from
  connecting elsewhere. Only the relay's own checks do
  ([`internal/cosmic/relay_server.tl`]).
- **A granted host is a way out.** A program can send everything it can
  read to a granted host. The relay checks the server name of a TLS
  connection, including in a second hello. The relay does not read
  encrypted data, such as a renegotiation or a `Host` header. It passes
  bytes that are not TLS, and refuses a TLS hello only where a server
  would find one by skipping those bytes as TLS records. As a result, it
  does not see an upgrade such as STARTTLS, and it cuts a plaintext
  connection whose bytes contain a whole hello at such a place.
- **A credential's host is trusted with the secret.** A program can do
  anything at that host that the secret allows, such as creating a new
  token there. If a host shows part of the secret, or another form of it
  besides its text or base64 (JSON escapes, hex), the program gets the
  secret. Grant a credential only to a host that does not show
  credentials it receives, as a debug page or a log does. Other programs
  of the caller's user can read the secret from the caller's
  environment.
- **An upstream proxy resolves names itself.** When the caller sets
  `https_proxy`, the relay connects to that proxy and cannot check the
  address a name resolves to. A grant of `*` can then reach hosts on the
  proxy's own network.
- **Reading can allow running.** A grant without `x` refuses to execute
  a file. A program can still map a file it reads and run the code in
  it, unless `isolate` file mounts the grant noexec.
- **The program's user is not its own.** The program runs as the
  caller's user, except for a root caller on Linux. Any unsandboxed
  process of that user can read the program's environment.
- **A start trusts the directory that holds its files.** While a start
  creates the relay program, the program for a `--closure`, `--modules`
  or `--database -` run, and the certificates, it keeps them in
  `$XDG_CACHE_HOME/cosmic/starts` (`~/.cache/cosmic/starts`), or in
  `/run/cosmic-sandbox-starts` for root. A program with write access
  there, to the rest of `~/.cache/cosmic`, or to the whole home
  directory can alter the relay or the program of a later start outside
  its own sandbox. When that directory cannot be used (no home, or a
  directory that another user owns or may write), the files go in TMPDIR, so a
  grant to write TMPDIR has the same risk
  ([`internal/cosmic/start_files.tl`]).

### known limits on Linux

- **Metadata shows.** Without `isolate` file, a program can learn that
  any path exists, along with its size, mode, times, and link target.
  Landlock does not govern `stat`, `readlink`, and similar calls.
  Landlock also governs neither inotify nor reading extended attributes
  by path, so without `isolate` file the program is denied both. The program can still read the
  extended attributes of any file it can open, including one with a `w`
  grant.
- **`fattr` is not restricted to a path.** Without `isolate` file, a
  program with `fattr` can change the mode, times, and attributes of any
  file its user owns. Landlock has no right for these operations.
- **A cap holds a name, not a file.** `at_most` restricts part of a
  granted directory and requires `isolate` file. The start refuses a
  second name for a capped file when it finds one, or when a directory
  it cannot read could hold one. It cannot inspect behind some overlay,
  FUSE, and network mounts (the `TODO:`s in
  [`cosmic/sandbox/mount_table.tl`]).
- **`jit` is not a boundary.** Without `jit`, a program can still run
  bytes it wrote by mapping a memfd twice. Doing so grants it no extra
  path, system call, or host.
- **`nest` gives up Landlock.** Only the program's own root restricts
  its paths. The start refuses to hand the program a socket that can
  still connect or send to a new address, or a directory, file, or
  device it could reopen with more rights (such as a terminal opened
  with O_PATH or a read-only file). The program can mount, but it cannot
  call `umount2` or `pivot_root`. As a result, bubblewrap and `isolate`
  file from a cosmic release before 2026-12-23 cannot start a sandbox
  inside it.
- **A handed pipe gives both ends.** A program running as the user who
  created a pipe can open the other end through `/proc/self/fd/N`,
  because Landlock does not govern unnamed pipes. `cosmic sandbox` and
  [`HeldRun.run`] give the program its own pipes for standard streams
  and copy between them and the caller's. A caller of [`Child.start`],
  or one that passes a pipe in `fds` or `--fd`, must hand over a pipe
  that no other process shares.
- **Abstract socket names are shared.** A program without a network
  namespace can bind a free abstract socket name before a host service
  does.
- **An older kernel restricts less.** Below Landlock ABI 10, the seccomp
  filter stands in for some rights. A socket handed to the program can
  then go ungoverned. The start does not fail unless `setup.whole` asks
  for that or the program has `nest`.
- **A newer kernel can add rights** that the ruleset does not name and
  therefore leaves allowed (the `TODO:` on `grants_handled` in
  [`core/sandbox_rules.c`]).

### known limits on macOS

- **Metadata always shows.** So do the names in `/`.
- **No namespaces.** `isolate`, `loopback`, `nest`, and the `limits`
  fields `processes`, `tmp_bytes`, `memory_bytes`, and `cpu_percent` are
  refused. A root caller is also refused.
- **A process can outlive the sandbox.** A process that leaves its
  process group is not ended with the program, though Seatbelt still
  holds it.
- **No named shared memory**, regardless of grants. A program can share
  memory with processes it starts (through an anonymous `mmap`) or
  through a file granted `rw`. System V IPC and POSIX `shm_open` and
  `sem_open` are refused for three reasons: the objects outlive the
  program, the host has few System V objects to give, and Seatbelt can
  allow System V only as a whole, including segments of the user's other
  programs. Because of this, PostgreSQL does not start inside a sandbox.
  Run it outside and grant its socket with `u`.
- **The relay's port is open to the host.** The relay listens on the
  host's loopback, and a token keeps other users out. A process of the
  same user can read the token.

## services and keys

A program can serve files to others over 9P ([`cosmic.directory`],
[`cosmic.service`]). What a service lets its callers do is its own
choice. cosmic decides who can connect, and keeps the secrets of keys
out of the files.

- **A service with a name**: [`Service.run`] listens at a Unix socket in
  `~/.local/state/cosmic/srv`, if the program names no other address.
  cosmic creates that directory with mode 0700, so no other user but root
  can connect. It refuses a parent directory that others own or can
  write. It does not check an `srv` that is there, and the socket has only
  the mode that the umask gives.
- **All files of a program**: [`cosmic.fs.srv`] gives who connects all
  that the program itself can do with files. That is as much as to run
  programs as its user.
  `cosmic machine --serve NAME` does this for a machine, as a service with
  that name.
- **The page**: `cosmic machine --page` gives a page only the services
  that `--service` names, and only after a sign-in with a key. The page
  makes the key from a passkey, and an app has its own. A new key needs
  the code that the command prints.
- **The person's keys**: [`cosmic.factotum.srv`] gives no secret back in
  any file. A program sends `key:HOST`, and a proxy on the loopback puts
  the key into an https request to that host alone. The proxy has a
  password, because every user of the computer can reach its port. A
  program can add a key, or start a sign-in, for a host that has none. It
  cannot replace or delete one through the files. A sign-in serves all
  hosts of its service, such as those of GitHub. The token for a Claude
  subscription, which has the host `claude.ai`, also goes to
  `api.anthropic.com`. If there is none, a program of the machine can add
  one of its own, and the Claude Code that `cosmic` starts then uses that
  account. Claude Code gets the proxy with the token, so its tools can use
  every key too.
- **Messages**: A client and a server of 9P take any bytes from the
  other side as data. A message that is not valid is refused.

Known limits:

- **Whoever connects has all of the service.** With the service of
  [`cosmic.child.srv`], a caller runs any program with the rights of the
  one who serves it. With [`cosmic.net.unix.srv`], a caller reaches each
  socket that the server can. With `cosmic serve agent`, a caller uses
  the person's keys and Claude account, reads the conversations there,
  and can have an agent change files in any folder that the sandbox
  takes as its working directory. With `claude/opus` there, no sandbox
  holds the tools.
- **The name of a caller is not checked, but for a process id.** `user`
  in [`Directory.At`] is what the client says. It counts only if every
  caller comes through a program that sets it, as
  `cosmic machine --page` does. A number is checked with the system,
  except in a page or an app.
- **`tcp://` is open.** A server at a plain TCP address checks nobody,
  and anyone on the path can read and change the data. Use a tailnet, a
  `wss://` address, or ssh. On a tailnet, the policy of the tailnet
  decides who connects.
- **Whoever can open the files of the key service can use every key.**
  The file `env` has the password of the proxy. The programs of a
  `cosmic machine` have these files, and so has each unsandboxed program
  of the same user. Such a program can do all at the host that the key
  allows. The proxy puts `*` in place of the key in an answer, also in
  base64. A host that shows a part of the key, or another form of it,
  gives that to the program.
- **The keys are not encrypted on disk.** `~/.config/cosmic/keys.db` has
  mode 0600. Any unsandboxed program of the same user can read it. So is
  it with the keys of a machine with a name, in
  `~/.local/state/cosmic/machines/NAME/keys.db`. The names of such a
  machine keep its programs from nothing: they have the user's rights.
- **Hidden names keep nobody out.** `bind`, `unmount` and `mount` change
  what a program finds by a path. A program that is not sandboxed can
  still connect to a socket by its path.

## TLS

A verified connection (the default) talks to a server that holds a key
for the requested name, and no one on the path can read or alter what is
sent.

- **Certificates:** The chain ends at a root cosmic trusts, names the
  host, and is not refused by Mozilla's distrust dates or OneCRL. The
  default roots are "minimal", the authorities that issue for most of
  the web ([`Http.minimal_roots`]).
- **Recordings:** The key exchange is a hybrid with ML-KEM, so a
  recorded session stays closed to a future quantum computer. A peer
  without hybrid support is refused unless `classical = true` is set.

Known limits:

- **The environment adds trust.** `SSL_CERT_FILE` adds roots, and
  `COSMIC_CA_ROOTS` widens the default to every root in Mozilla's store.
  Whoever sets the program's environment chooses what it trusts.
- **Some clients are classical by default:** [`cosmic.github`],
  [`cosmic.github_device`], the sign-in of [`cosmic.factotum.srv`], and [`cosmic.tailnet`] to its DERP relays. A
  recording of such a session is open to a future quantum computer when
  the server offers no hybrid.
- **A caller can turn checks off.** `verify = false` checks no chain and
  no name. A `pin` still holds.
- **Revocation is as old as the binary.** Roots, distrust dates, and
  OneCRL are built into the binary. Nothing asks a server about a
  certificate, so there is no OCSP, CRL, or certificate transparency
  check.
- **Keys stay in memory.** A key held in a Lua string is not wiped, so
  anyone who reads the process's memory can read it.

## test verdicts

`cosmic test` does not run a test again while an earlier pass stands. A
pass stands under a key, which is a digest of what the test can read
([`internal/build/declared_key.tl`]). When a sandbox holds the worker, a
test cannot read an undeclared file in the tree, so a change to any file
it reads changes its key.

CI relies on verdicts too. Only main's own runs save them, and the
native suite of each Linux leg must sandbox its workers or fail.

Known limits:

- **An unsandboxed run trusts the declaration.** An undeclared read
  succeeds there, and changing that file does not change the key. This
  applies on macOS, on a Linux host that cannot sandbox a worker, and
  under `COSMIC_TEST_SANDBOX=0`.
- **The key leaves some inputs out**, such as the clock and files
  installed outside the package manager. [The design's
  list](design.md#what-a-verdicts-key-leaves-out) lists each one.
- **A flaky pass stands.** Of CI's scheduled runs, only the weekly run
  ignores cached verdicts, and a flaky test can pass there too.
- **The cache file is trusted.** A row holds no evidence. Whoever can
  write the file can plant a pass.

## what is trusted

A fault in any of these breaks a promise above.

- **The kernel**: Landlock, seccomp and namespaces on Linux, and
  Seatbelt on macOS, which Apple does not document.
- **AWS-LC**: TLS and all cryptography except what [`doc/crypto.md`]
  says the core computes itself.
- **The core's C and its libraries**: Lua, SQLite and the parsers. They
  have the program's full rights. The build checks them for undefined
  behavior. AddressSanitizer checks them only for the inputs of the
  weekly fuzz run ([0005](decisions/0005-memory-safety-lane.md)).
- **The C function declarations** (`internal/cosmic/*.d.tl`): the
  checker takes their types as true. A test checks their names against
  what the core registers, not their signatures
  ([`core/declarations_test.tl`]).
- **The certificate authorities** behind the default roots: one that
  issues a certificate to the wrong party lets that party pose as the
  host. A `pin`, or a `ca` of the caller's own with `roots = "none"`,
  narrows this.
- **The pins**: each `PIN` under `vendor/`, [`bin/zig.pin`] and
  [`internal/ci/cosmic-driver.pin`]. A digest shows that the bytes are
  the ones pinned, not that they are good.
- **GitHub**: runs CI and signs the attestation of a release.

## how it is tested

In cosmic's own tree, these commands list some of the tests for each
part:

```text
cosmic test --list core/promises_test.tl core/grants_child_test.tl cosmic/child_policy_test.tl
cosmic test --list cosmic/tls_client_test.tl cosmic/http_chosen_roots_test.tl
cosmic test --list internal/build/declared_key_test.tl internal/build/shared_verdicts_test.tl
```

- **The sandbox and its relay**: more than 700 tests, in files whose
  names start with `sandbox`, `child_policy`, `child_relay`,
  `child_seatbelt`, `promises`, `grants` or `relay`, and beneath
  cosmic/sandbox and cosmic/relay. Many start a real program under a
  policy and check that a refused act fails.
- **Services and keys**: tests beside each module (`service`,
  `directory`, `srv` and `machine_keys`), and fuzz properties for the
  messages of 9P (`ninep_fuzz`).
- **TLS and certificates**: more than 60 tests (`tls`, `x509` and
  `http_chosen_roots`), against cosmic's own server and client. The HTTP
  client and server have hundreds more.
- **Verdicts**: more than 100 tests of the key, of what a worker reads
  and of the shared cache (`declared_key`, `observed_reads` and
  `shared_verdicts`).
- **Parsers**: more than 250 fuzz properties ([`cosmic.fuzz`]), most of
  them testing code that reads untrusted bytes.
  [`.github/workflows/fuzz.yml`] runs them weekly on a core built with
  undefined-behavior checks. It also runs the ones that reach the core's
  C on a core built with AddressSanitizer.

The tests that apply a Seatbelt profile run only on macOS, which no
train tests. A pull request that changes the sandbox runs them before it
lands. CI's daily run also holds main to them, on the verdicts that
stand ([`doc/landing.md`]).

[`.github/workflows/fuzz.yml`]: ../.github/workflows/fuzz.yml
[`bin/zig.pin`]: ../bin/zig.pin
[`Child.start`]: ../cosmic/child/init.tl
[`core/declarations_test.tl`]: ../core/declarations_test.tl
[`core/sandbox_rules.c`]: ../core/sandbox_rules.c
[`cosmic.child.srv`]: ../cosmic/child/srv.tl
[`cosmic.directory`]: ../cosmic/directory.tl
[`cosmic.factotum.srv`]: ../cosmic/factotum/srv.tl
[`cosmic.fs.srv`]: ../cosmic/fs/srv.tl
[`cosmic.fuzz`]: ../cosmic/fuzz.tl
[`cosmic.github_device`]: ../cosmic/github_device.tl
[`cosmic.github`]: ../cosmic/github.tl
[`cosmic.net.unix.srv`]: ../cosmic/net/unix/srv.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`cosmic.service`]: ../cosmic/service.tl
[`cosmic.tailnet`]: ../cosmic/tailnet/init.tl
[`cosmic/sandbox/mount_table.tl`]: ../cosmic/sandbox/mount_table.tl
[`Directory.At`]: ../cosmic/directory.tl
[`doc/crypto.md`]: crypto.md
[`doc/design.md`]: design.md
[`doc/landing.md`]: landing.md
[`HeldRun.run`]: ../cosmic/sandbox/held_run.tl
[`Http.minimal_roots`]: ../cosmic/http/init.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/ci/cosmic-driver.pin`]: ../internal/ci/cosmic-driver.pin
[`internal/cosmic/relay_certificate.tl`]: ../internal/cosmic/relay_certificate.tl
[`internal/cosmic/relay_credential.tl`]: ../internal/cosmic/relay_credential.tl
[`internal/cosmic/relay_server.tl`]: ../internal/cosmic/relay_server.tl
[`internal/cosmic/start_files.tl`]: ../internal/cosmic/start_files.tl
[`Sandbox.restrict`]: ../cosmic/sandbox/init.tl
[`Service.run`]: ../cosmic/service.tl
