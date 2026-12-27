# threat model

what cosmic promises to hold against an attacker, what it trusts to do
so, and where a promise ends. it covers the sandbox, TLS and the cache
of test verdicts. [`doc/design.md`] says how each is built, and
[`doc/crypto.md`] lists the algorithms.

## who attacks

- **a sandboxed program**: a program that [`cosmic.sandbox`] holds. it
  may run any code, such as a script a model wrote.
- **the network**: a server, a client, or anyone on the path between
  them. whoever writes a file that cosmic parses has the same powers
  over the parser.
- **a wrong test**: a test that reads what it does not declare. it is a
  mistake more often than an attack, but it can leave a pass standing
  that is no longer true.

these are not defended against:

- the user who runs cosmic, root on the host, and any other process of
  the same user that no sandbox holds.
- a fault in the kernel, in the hardware, or in a trusted part below.
- a program that uses up what its policy leaves unlimited. by default
  that is CPU time and disk, and threads and processes too unless
  `isolate` is set and the kernel is Linux 5.17 or later, and memory:
  `limits.memory_bytes` and `limits.cpu_percent` hold the processes of a
  sandbox together where cosmic may make a cgroup for it. the relay that
  serves `connect` is outside both, and so are the reserved huge pages of
  a file that a grant reaches in a hugetlbfs mount, or of a descriptor the
  sandbox is handed (the filter refuses the others).

## the sandbox

a program started under a policy ([`Child.start`]) has what the policy
grants, and the limits below say where it has more. a grant or a limit
that this host cannot hold fails the start.

- **paths**: it reads, writes, creates and executes files only at the
  granted paths. Landlock holds this on Linux, and Seatbelt on macOS.
- **system calls**: a seccomp filter on Linux allows a fixed list and
  refuses the rest. `calls` grants add to it. Seatbelt on macOS refuses
  the calls of System V IPC.
- **network**: it has none without a grant. a `connect` grant opens the
  hosts and ports it names through a relay. where the relay resolves the
  name itself, it refuses a private, loopback or metadata address that
  no grant names as an address. a target that the caller routes
  (`routes`, `tailnet`) goes where the caller sends it, and its address
  is not checked. the relay may ask the caller about a target that no grant
  names (`ask_connect`): a yes opens that host and port as a grant of the
  name does, and the same address checks hold.
- **credentials**: a `credential` grant names a variable of the caller
  and one host. the program gets a placeholder. the relay sends the
  program's request over TLS to that host alone, and puts the
  secret in the placeholder's place in an `Authorization` or `X-Api-Key`
  header ([`internal/cosmic/relay_credential.tl`]). it ends the program's
  own TLS to that host, with a certificate made for this start and its
  credential hosts. only this program trusts the authority that signed it,
  and that authority's key is dropped at once
  ([`internal/cosmic/relay_certificate.tl`]). it follows no
  redirect, and puts the placeholder back where a reply holds the
  secret. how a reply is cut in pieces tells the program nothing of the
  secret.
- **environment and descriptors**: it gets the variables and descriptors
  the start gives it, and no others. what a descriptor names is reached
  whatever the grants say.
- **for good**: what it starts is held too, and no process in the
  sandbox can lift the hold.

[`Sandbox.restrict`] holds the calling process in the same way, for the
parts of a policy that a running process can take on.
`cosmic file.tl` holds a script to nothing: the sandbox is opt-in.

### known limits on both systems

- **the relay is the only check of a host.** no kernel rule names a
  host: Landlock's port rule has no address, and Seatbelt knows only
  `localhost` and `*`. so nothing in the kernel stops the relay from
  connecting elsewhere. its own checks do
  ([`internal/cosmic/relay_server.tl`]).
- **a granted host is a way out.** a program may send all it can read to
  a host it is granted. the relay checks the server name of a TLS
  connection, in a second hello too, and does not read what is
  encrypted, such as a renegotiation or a `Host` header. it passes bytes that
  are not TLS, and refuses a TLS hello only where a server would find it
  by skipping those bytes as TLS records. so it does not see an upgrade
  such as STARTTLS, and it cuts a plaintext connection whose bytes hold a
  whole hello at such a place.
- **a credential's host is trusted with it.** a program may do at that
  host all that the secret allows, such as make a new token there. a
  host that itself shows a part of the secret, or another form of it than
  its text or base64 (JSON escapes, hex), gives it to the program. so
  grant one to a host that shows no credential it is sent, as a debug
  page or a log does. other programs of
  the caller's user may read it from the caller's own environment.
- **an upstream proxy resolves names itself.** where the caller sets
  `https_proxy`, the relay connects to that proxy, and cannot check the
  address a name leads to. a grant of `*` may then reach the hosts of
  the proxy's own network.
- **reading may allow running.** a grant without `x` refuses to execute
  a file. a program may still map a file it reads and run the code in
  it, except where `isolate` file mounts the grant noexec.
- **the program's user is not its own.** it runs as the caller's user,
  but for a root caller on Linux. any process of that user that no
  sandbox holds may read its environment.
- **a start trusts the directory it keeps its files in.** while it makes
  the relay's program, the program of a `--closure`, `--modules` or
  `--database -` run and the certificates, they are in
  `$XDG_CACHE_HOME/cosmic/starts` (`~/.cache/cosmic/starts`), and for root in
  `/run/cosmic-sandbox-starts`. a program with a grant to write there, or to
  write all of the home, may change the relay or the program of a later start,
  which its own sandbox does not hold. a grant to write the rest of
  `~/.cache/cosmic` does the same. where that directory cannot be used (no
  home, or one that another user owns or may write), the files are in TMPDIR,
  and a grant to write TMPDIR does it too
  ([`internal/cosmic/start_files.tl`]).

### known limits on Linux

- **metadata shows.** without `isolate` file, a program can learn that
  any path exists, with its size, mode and times, and where a link leads:
  Landlock does not hold `stat`, `readlink` and the like. it holds neither
  inotify nor a read of extended attributes by path, so there the program
  has neither. it reads the attributes of a file it may open, a `w` grant's too.
- **`fattr` is held to no path.** without `isolate` file, a program with
  it can change the mode, times and attributes of any file its user
  owns: Landlock has no right for these.
- **a cap holds a name, not a file.** `at_most` holds back a part of a
  granted directory, and needs `isolate` file. the start refuses a
  second name of a capped file where it finds one, and where a directory
  it may not read can hold one. it cannot look behind some overlay, FUSE
  and network mounts (the `TODO:`s in [`cosmic/sandbox/policy.tl`]).
- **`jit` is not a boundary.** without it, a program can still run bytes
  it wrote, through a memfd mapped twice. it gains no path, system call
  or host by that.
- **`nest` gives up Landlock.** the program's own root alone holds its
  paths. the start refuses to hand it a socket that can still connect or
  send to a new address, or a directory, file or device it could open again
  for more than it was opened for (a terminal opened with O_PATH, a
  read-only file). the program may mount, and may not call `umount2` or
  `pivot_root`. so bubblewrap, and `isolate` file of a cosmic released
  before 2026-12-23, cannot start a sandbox there.
- **a handed pipe gives both its ends.** a program that runs as the user
  who made a pipe can open the pipe's other end through
  `/proc/self/fd/N`: Landlock governs no pipe without a name. `cosmic
  sandbox` and [`HeldRun.run`] give the program pipes of its own for its
  standard streams, and copy between them and the caller's. a caller of
  [`Child.start`], and one that names a pipe in `fds` or `--fd`, hands
  over a pipe that no other process shares.
- **abstract socket names are shared.** a program with no network
  namespace may bind a free one before a host service does.
- **an older kernel holds less.** below Landlock ABI 10 the seccomp
  filter stands in for some rights. a socket handed to the program may
  then go ungoverned, and the start does not fail unless `setup.whole`
  asks for that, or the program has `nest`.
- **a newer kernel may add rights** that the ruleset does not name, and
  so leaves allowed (the `TODO:` on `grants_handled` in
  [`core/sandbox_rules.c`]).

### known limits on macOS

- **metadata shows**, always. so do the names in `/`.
- **no namespaces.** `isolate`, `loopback`, `nest`, and in `limits`
  `processes`, `tmp_bytes`, `memory_bytes` and `cpu_percent` are refused. so is a root caller.
- **a process may outlive the sandbox.** one that leaves its group is
  not ended with the program. Seatbelt still holds it.
- **no named shared memory**, whatever is granted. a program shares
  memory with the processes it starts (an anonymous `mmap`), or through a
  file granted `rw`. System V IPC and POSIX `shm_open` and `sem_open` are
  refused: an object outlives the program, the host has few System V ones
  to give, and Seatbelt can allow System V only whole, with the segments
  of the user's other programs. so PostgreSQL does not start held: run it
  outside, and grant its socket with `u`.
- **the relay's port is open to the host.** it listens on the host's
  loopback, and a token keeps other users out. a process of the same
  user can read the token.

## TLS

a connection that verifies, the default, talks to a server that holds a
key for the name asked for, and nobody on the path reads or changes what
is sent.

- **certificates**: the chain ends at a root cosmic trusts, names the
  host, and is refused by neither Mozilla's distrust dates nor OneCRL.
  the default roots are "minimal", the authorities that issue for most
  of the web ([`Http.minimal_roots`]).
- **recordings**: the key exchange is a hybrid with ML-KEM, so a
  recorded session stays closed to a future quantum computer. a peer
  without it is refused, unless `classical = true` is set.

known limits:

- **the environment adds trust.** `SSL_CERT_FILE` names more roots, and
  `COSMIC_CA_ROOTS` widens the default to every root in Mozilla's store.
  whoever sets the program's environment chooses what it trusts.
- **some clients are classical by default**: [`cosmic.github`] and
  [`cosmic.github_device`], and [`cosmic.tailnet`] to its DERP relays. a
  recording of such a session is open to a future quantum computer where
  the server offers no hybrid.
- **a caller can turn checks off.** `verify = false` checks no chain and
  no name. a `pin` still holds.
- **revocation is as old as the binary.** roots, distrust dates and
  OneCRL are its own data. nothing asks a server about one certificate:
  there is no OCSP, CRL or certificate transparency check.
- **keys stay in memory.** a key held in a Lua string is not wiped, so
  whoever reads the process's memory can read it.

## test verdicts

`cosmic test` does not run a test again while an earlier pass stands. a
pass stands under a key: a digest of what the test could read
([`internal/build/declared_key.tl`]). where a sandbox holds the worker,
a test cannot read a file of the tree that it does not declare, so a
change to one it reads moves its key.

CI stands on verdicts too. only main's own runs save them, and the
native suite of each Linux leg must sandbox its workers or fail.

known limits:

- **an unsandboxed run trusts the declaration.** an undeclared read
  works there, and its change moves no key. this is so on macOS, on a
  Linux host that cannot sandbox a worker, and under
  `COSMIC_TEST_SANDBOX=0`.
- **the key leaves some inputs out**, such as the clock and files
  installed outside the package manager. [the design's
  list](design.md#what-a-verdicts-key-leaves-out) has each.
- **a flaky pass stands.** of CI's scheduled runs only the weekly one
  stands on no verdict, and a flaky test may pass there too.
- **the cache file is trusted.** a row holds no evidence. whoever can
  write the file can plant a pass.

## what is trusted

a fault in any of these breaks a promise above.

- **the kernel**: Landlock, seccomp and namespaces on Linux; Seatbelt on
  macOS, which Apple does not document.
- **AWS-LC**, for TLS and all the cryptography but what
  [`doc/crypto.md`] says the core computes itself.
- **the core's C, and the libraries in it**: Lua, SQLite and the
  parsers. they have the program's full rights. the build checks them
  for undefined behavior. AddressSanitizer checks them only for the inputs
  of the weekly fuzz run ([0005](decisions/0005-memory-safety-lane.md)).
- **the declarations of the C functions** (`internal/cosmic/*.d.tl`).
  the checker takes their types as true. a test holds their names to
  what the core registers, not their signatures
  ([`core/declarations_test.tl`]).
- **the certificate authorities** behind the default roots. one that
  issues a certificate to the wrong party lets that party pose as the
  host. a `pin`, or a `ca` of the caller's own with `roots = "none"`,
  narrows this.
- **the pins**: each `PIN` under `vendor/`, [`bin/zig.pin`] and
  [`internal/ci/cosmic-driver.pin`]. a digest shows that bytes are the ones
  pinned, not that they are good.
- **GitHub**, which runs CI and signs the attestation of a release.
- **Cloudflare**, for who uses use.cosmic.as: it serves the page, and a
  Worker there, `cosmic-sign-in`, passes the sign-in to GitHub on. The
  token of a sign-in goes through it, as github.com answers no web page. It
  keeps and logs none.

## how it is tested

in cosmic's own tree, these commands list some of the tests of each
part:

```text
cosmic test --list core/promises_test.tl core/grants_child_test.tl cosmic/child_policy_test.tl
cosmic test --list cosmic/tls_client_test.tl cosmic/http_chosen_roots_test.tl
cosmic test --list internal/build/declared_key_test.tl internal/build/shared_verdicts_test.tl
```

- **the sandbox and its relay**: more than 700 tests, in files whose
  names start with `sandbox`, `child_policy`, `child_relay`,
  `child_seatbelt`, `promises`, `grants` or `relay`, and beneath
  cosmic/sandbox and cosmic/relay. many start a real program under a
  policy and check that a refused act fails.
- **TLS and certificates**: more than 60 tests (`tls`, `x509` and
  `http_chosen_roots`), against cosmic's own server and client. the HTTP
  client and server have hundreds more.
- **verdicts**: more than 100 tests of the key, of what a worker reads
  and of the shared cache (`declared_key`, `observed_reads` and
  `shared_verdicts`).
- **parsers**: more than 250 fuzz properties ([`cosmic.fuzz`]), most of
  them of code that reads untrusted bytes.
  [`.github/workflows/fuzz.yml`] runs them weekly, on a core built with
  undefined-behavior checks. it also runs those that reach the core's C
  on a core built with AddressSanitizer.

the tests that apply a Seatbelt profile run only on macOS, which no
train tests. a pull request that changes the sandbox runs them before it
lands, and CI's daily run holds main to them, on the verdicts that
stand ([`doc/landing.md`]).

[`.github/workflows/fuzz.yml`]: ../.github/workflows/fuzz.yml
[`bin/zig.pin`]: ../bin/zig.pin
[`Child.start`]: ../cosmic/child/init.tl
[`core/declarations_test.tl`]: ../core/declarations_test.tl
[`core/sandbox_rules.c`]: ../core/sandbox_rules.c
[`cosmic.fuzz`]: ../cosmic/fuzz.tl
[`cosmic.github_device`]: ../cosmic/github_device.tl
[`cosmic.github`]: ../cosmic/github.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`cosmic.tailnet`]: ../cosmic/tailnet/init.tl
[`cosmic/sandbox/policy.tl`]: ../cosmic/sandbox/policy.tl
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
