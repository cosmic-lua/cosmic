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
  that is CPU time and disk. a policy has no limit for memory.

## the sandbox

a program started under a policy ([`Child.start`]) has what the policy
grants and nothing more. a policy that cannot be met fails the start:
the program never runs with less held.

- **paths**: it reads, writes, runs and creates only at the granted
  paths. Landlock holds this on Linux, and Seatbelt on macOS.
- **system calls**: a seccomp filter on Linux allows a fixed list and
  refuses the rest. `calls` grants add to it.
- **network**: it has none without a grant. a `connect` grant reaches
  the host and port it names through a relay, and no other.
- **environment and descriptors**: it gets the variables and descriptors
  the start gives it, and no others. what a descriptor names is reached
  whatever the grants say.
- **for good**: what it starts is held too, and no process in the
  sandbox can lift the hold.

[`Sandbox.restrict`] holds the calling process in the same way, for the
parts of a policy that a running process can take on. `cosmic run` and
`cosmic file.tl` hold a script to nothing: the sandbox is opt-in.

### known limits on both systems

- **the relay is the only check of a host.** no kernel rule names a
  host: Landlock's port rule has no address, and Seatbelt knows only
  `localhost` and `*`. so nothing in the kernel stops the relay from
  connecting elsewhere. its own checks do
  ([`internal/cosmic/relay_server.tl`]).
- **a granted host is a way out.** a program may send all it can read to
  a host it is granted. the relay checks the server name of a TLS
  connection, and does not read what is inside it. it passes bytes that
  are not TLS, and does not see an upgrade such as STARTTLS.
- **a `user` named in a policy is shared.** any process of that user may
  read the program's environment.

### known limits on Linux

- **metadata shows.** without `isolate` file, a program can learn that
  any path exists, with its size, mode and times: Landlock does not hold
  `stat`, `readlink` and the like.
- **a grant covers a whole directory.** Landlock only adds access. a
  policy that grants a directory and holds back a part of it (`at_most`)
  needs `isolate` file.
- **`jit` is not a boundary.** without it, a program can still run bytes
  it wrote, through a memfd mapped twice. it gains no path, system call
  or host by that.
- **`nest` gives up Landlock.** the program's own root alone holds its
  paths.
- **an older kernel holds less by Landlock.** below ABI 10 the seccomp
  filter stands in for some rights, or the start is refused.
  `setup.whole` refuses a start whose descriptors the kernel cannot
  govern.
- **a newer kernel may add rights** that the ruleset does not name, and
  so leaves allowed (the `TODO:` on `grants_handled` in
  [`core/sandbox_rules.c`]).

### known limits on macOS

- **metadata shows**, always. so do the names in `/`.
- **no namespaces.** `isolate`, `loopback`, `nest` and
  `limits.processes` are refused. so is a root caller.
- **a process may outlive the sandbox.** one that leaves its group is
  not ended with the program. Seatbelt still holds it.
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
  without it is refused, unless the caller sets `classical = true`.

known limits:

- **the environment adds trust.** `SSL_CERT_FILE` names more roots, and
  `COSMIC_CA_ROOTS` widens the default to every root in Mozilla's store.
  whoever sets the program's environment chooses what it trusts.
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
a test cannot read a file it does not declare, so a change to one it
reads always moves its key.

CI stands on verdicts too. only main's own runs save them, and every
Linux leg must sandbox its workers or fail.

known limits:

- **macOS trusts the declaration.** its workers run with no sandbox. an
  undeclared read works there, and its change moves no key. so does
  every worker under `COSMIC_TEST_SANDBOX=0`.
- **the key leaves some inputs out**, such as the clock and files
  installed outside the package manager. [the design's
  list](design.md#what-a-verdicts-key-leaves-out) has each.
- **a flaky pass stands.** CI's weekly run stands on no verdict, and so
  finds one within a week.
- **the cache file is trusted.** a row holds no evidence. whoever can
  write the file can plant a pass.

## what is trusted

a fault in any of these breaks a promise above.

- **the kernel**: Landlock, seccomp and namespaces on Linux; Seatbelt on
  macOS, which Apple does not document.
- **AWS-LC**, for TLS and all the cryptography but what
  [`doc/crypto.md`] says the core computes itself.
- **the core's C, and the libraries in it**: Lua, SQLite and the parsers.
  they have the program's full rights. the build checks them for
  undefined behavior, but no address sanitizer runs
  ([0005](decisions/0005-memory-safety-lane.md)).
- **the declarations of the C functions** (`internal/cosmic/*.d.tl`). the
  checker takes their types as true. a test holds their names to what the
  core registers, not their signatures ([`core/declarations_test.tl`]).
- **the certificate authorities** behind the default roots. one that
  issues a certificate to the wrong party lets that party pose as the
  host. a `pin` or a `ca` of the caller's own narrows this.
- **the pins**: each `PIN` under `vendor/`, [`bin/zig.pin`] and
  [`ci/cosmic-driver.pin`]. a digest shows that bytes are the ones
  pinned, not that they are good.
- **GitHub**, which runs CI and signs the attestation of a release.

## how it is tested

in cosmic's own tree, these commands list some of the tests of each
part:

```text
cosmic test --list core/promises_test.tl core/grants_child_test.tl cosmic/child_policy_test.tl
cosmic test --list cosmic/tls_client_test.tl cosmic/http_chosen_roots_test.tl
cosmic test --list internal/build/declared_key_test.tl internal/build/shared_verdicts_test.tl
```

- **the sandbox and its relay**: more than 700 tests. many start a real
  program under a policy and check that a refused act fails.
- **TLS and certificates**: more than 60 tests, against cosmic's own
  server and client. the HTTP client and server have hundreds more.
- **verdicts**: more than 100 tests of the key, of what a worker reads
  and of the shared cache.
- **parsers of untrusted bytes**: more than 250 fuzz properties
  ([`cosmic.fuzz`]). [`.github/workflows/fuzz.yml`] runs them weekly, on
  a core built with undefined-behavior checks.

the tests that apply a Seatbelt profile run only on macOS, which CI tests once a day, after
a change lands. a change to it asks for a macOS run before it lands
([`doc/contributing.md`]).

[`.github/workflows/fuzz.yml`]: ../.github/workflows/fuzz.yml
[`bin/zig.pin`]: ../bin/zig.pin
[`Child.start`]: ../cosmic/child/init.tl
[`ci/cosmic-driver.pin`]: ../ci/cosmic-driver.pin
[`core/declarations_test.tl`]: ../core/declarations_test.tl
[`core/sandbox_rules.c`]: ../core/sandbox_rules.c
[`cosmic.fuzz`]: ../cosmic/fuzz.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`doc/contributing.md`]: contributing.md
[`doc/crypto.md`]: crypto.md
[`doc/design.md`]: design.md
[`Http.minimal_roots`]: ../cosmic/http/init.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/cosmic/relay_server.tl`]: ../internal/cosmic/relay_server.tl
[`Sandbox.restrict`]: ../cosmic/sandbox/init.tl
