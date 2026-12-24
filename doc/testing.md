# testing

How to write a test for cosmic and how `cosmic test` decides to run it.
The authoritative detail lives in the modules this doc links. This doc
gives the rules an author acts on.

## exit status

`cosmic test` exits 0 when every test passed and 1 when a test failed. It
exits 4 when the tree, or a module a named run needs, did not compile (a
run that gives a test's name alone needs the whole tree):

- the checker refused a module,
- a file does not parse, or
- the modules require each other in a cycle.

The status is 4 when tests failed too. So a script that tries a changed
tree (a mutation run) tells a change the checker refused from one a test
caught. A refusal in a module that a named run does not need leaves the
run at 0 or 1. With no failed test and no refused module, a failure to
read, stage or write is 5. `cosmic build`,
a file run, `-e` and `--standalone` exit 4 for the same reason. A program
that returns 4 itself looks the same. `cosmic help exit` lists every
status.

## where tests live

A test is a top-level `local function test_*` in a `*_test.tl` file
([`cosmic.layout`]). Do not add a top-level `return` to a test file.

Write small regression cases that fail for the reported bug. Do not
pin incidental implementation.

Run the tests of what you changed with `bin/cosmic test <files>`: seconds
to half a minute. Run the suite, `timeout 2700 bin/cosmic test`, before
pushing. Most tests stand (below), so it takes about half a minute where
nothing has changed, and about 8 minutes in a fresh worktree, where few
verdicts stand. A run over ten seconds says `test: running n/m tests`
as it goes.

`bin/cosmic test test_words` (or `words`) runs the tests of that name in
any file, where no module or path has that name. It exits 4 when any file
of the tree did not compile, since that file may hold a test of that name.
`bin/cosmic test --list [selector...]` prints the chosen tests, one
`<file>:<name>` a line, and runs none.

To check one file in a project, run `cosmic fix <file>`. It builds the
tree and reports that file's errors, with every project `require` known.
`cosmic check --standalone <file>` checks a file alone, outside the
project. Its project requires are unknown by design, so a file that
needs them is refused there.

A parser that reads untrusted bytes also gets a fuzz test (below). An
example (`*_example.tl`) shows use and is held to fewer rules.

## benches

A bench is a top-level `local function bench_<name>(b: Bench.B)` in a
`*_test.tl` file ([`cosmic.bench`]). Its body runs one operation `b.n`
times. Work before `b.reset()` is setup and is not timed. Set `b.bytes`
to the bytes one operation reads for a rate in GB/s.

- A plain `cosmic test` calls each bench once, with `b.n` 1, as a test.
  It fails when it raises and keeps a verdict like a test. It needs no
  `assert`: its check is that its body runs.
- `cosmic test --bench [selector...]` runs only the benches of what the
  selectors name, whatever verdict stands, one worker at a time. Each
  runs once as a test. Then, with coverage off, `b.n` grows until one
  call takes `--target-ms` (50). That call is the first of the
  `--rounds` (6) of its size that are timed. It prints the fastest and
  the median ns per operation of each bench, or one JSON object per
  bench with `--json`. Then stdout holds only the objects, and the
  run's other lines go to stderr:
  `cosmic test --bench --json | cosmic json --lines '$.name'`.
- `--rounds`, `--target-ms` and `--json` without `--bench` are refused,
  and so is a `--bench` whose selectors name no bench.
- `cosmic test --bench --against <old> [file or directory...]` compares
  two sides. They alternate for `--rounds` rounds (20, at least 6). Each
  bench gets both bests, the paired ratio, its 95% band and a verdict:
  faster, slower or the same. The old side must know `--bench`. Against a
  commit, a checkout or a binary, the run fails before the rounds where
  a side times no bench, or none of a file named that has one, or lacks
  one that the other side has. `<old>` is one of these:
  - A commit of the checkout's repository (`main`, `HEAD~3`) or a checkout
    of cosmic. A commit is written into `against/` of the build directory,
    once per commit. Each side runs in its own checkout with its own tool,
    so a test file is checked by its own tree's rules and uses its own
    tree's standard library. This is how cosmic's own tree compares. The
    old checkout's first run boots its tool: a few minutes where its C is
    new. A commit must hold [`bin/cosmic`], and so must a checkout.
  - A binary, for a project. Each binary runs its own copy of the chosen
    test files outside the checkout, so each uses its own built-in
    standard library. In cosmic's own tree a binary is refused, since a
    copy of a tree test file is checked as a project's file. The
    new side is the cosmic that runs the command: to time another, run
    that one.
  - A round the results store keeps, `bench-<ns>` as a bench run says it
    kept it, or `bench-<ns>:<arm>` for one arm of a compare's round
    ("this" or else "new" by default). Only this cosmic runs, as the round
    timed: its batch length (`--target-ms`) and, for a plain bench round,
    one child of as many batches, or for a compare's round a child a
    round. The round's binary runs no more, which halves the time. Its
    samples, not `--rounds`, set how many rounds there are, so a round
    needs 6 or more, as a plain `cosmic test --bench` keeps by default.
    `--rounds` and another `--target-ms` are refused, and so
    is a round kept before rounds said how they timed. By default each
    bench of the round is compared; one whose file is gone, or with fewer
    than 6 samples, is left out and named. A bench only one side timed
    is named and makes the run exit 1. The band cannot hold what changed
    between the two runs (load, heat, the machine, and for a compare's
    round the other side it alternated with), and against a plain bench
    round each side is one process, so the band is of its batches: read
    a small difference with care. The run says where the round ran this
    same binary. A plain bench round keeps the sha256 of each source file
    its benches' modules load, so the run names each one changed since,
    or says none did: with the same binary too, the compare is an A/A.
    What the benches read that no module holds (testdata, the
    environment) is not in it. It keeps its samples as a round of one
    arm, "new", timed as the old round was, and the children it starts
    keep none.
    A word shaped as a round's id is a round where the store keeps one,
    before any commit of that name; else it is taken as a commit or a
    binary.
- A Ctrl-C or SIGTERM during `--against` ends the child that runs,
  removes a binary compare's copies and ends the run by the signal. A
  commit's checkout that was written in part is written again by the next
  compare. A commit's checkout no compare used for thirty days, or one
  whose write did not finish, is removed by the pass that prunes build
  directories, and its own build directory goes with it.
- A bench that needs a fixture declares it with [`Test.policy`], as a test
  does. Put a costly fixture in the body before `b.reset()`, not at the
  file's top level, where every test of the file would pay for it.
- `b.dir` is an empty directory. Each timed batch gets a new, empty one,
  so a bench that writes files starts each batch from nothing.
- A helper whose name starts with `bench_` is taken as a bench; name it
  otherwise (`sample_repo`, not `bench_repo`).
- A bench beside a `fuzz_*` property can time the module on the inputs
  the property is checked on: [`Fuzz.inputs`] returns its corpus and
  the first `n` inputs a run draws, from the same seed.
- Each bench run keeps its timings in `results.db` in the build
  directory ([`internal.build.results`]): a round, its arms (each binary, by the
  sha256 of its bytes) and a row of `bench_runs` for each timed batch.
  `--against` keeps a round of two arms, "old" and "new". A plain
  `cosmic test` keeps the time and outcome of each test it ran
  (`test_runs`, each test named once in `tests`), so a slow test can be
  followed across runs ([`results.test_times`]): `cosmic sql
  "select t.round, t.ns, t.outcome from
  test_runs t join tests n on n.id = t.test where n.path =
  'internal/build/results_test.tl' and n.test = 'test_a_prune_keeps_the_newest_rounds_of_one_kind'
  order by t.round desc" <build directory>/results.db`. Bench rounds keep their newest 100 and test
  rounds their newest 30; keeping one more drops the oldest. The
  store is history, kept apart from `build.db`, which a schema change
  makes again. The agent evals keep their rounds in tables of the same
  shape.

doc/decisions/0002-one-companion-one-runner.md says why a bench is a
function of a test file.

## verdicts and when a test reruns

Each test has a key. The key is made of what the test declares: its
import closure, its [`Test.policy`], their contents, the core and the
host. A test whose key has a passing verdict stands. It is not run
again.

Checkouts on Linux share passing verdicts through
`~/.cache/cosmic/verdicts/verdicts.db`. The shared key does not hold the
tree's location. A fresh worktree runs only what no checkout has run on
the same content and core. A test that failed in this checkout never
stands on another checkout's pass.

- `--all` (`COSMIC_TEST_ALL=1`) runs every test, whatever verdict stands for
  it, in this checkout or another. It is the way to run a test again that
  passed.
- `--no-shared` (`COSMIC_TEST_NO_SHARED=1`) stands on no shared verdict.
  `COSMIC_TEST_NO_SHARED=unsandboxed` does so, and shares none, only where
  no worker is sandboxed.
- `COSMIC_TEST_ON_CHECKED=0` keeps a run off the checked core (see `checked`
  below). `--mutate` sets it for the runs it starts.
- `COSMIC_TEST_FOREIGN_KERNEL=1` is set only by CI's checked gathering
  run. It also looks a test up in the shared cache under the key of
  another host. That key differs from this host's in its kernel alone
  ([`declared_key.host_split`]). Every other input is as this host keys
  it. Such a row is a share that ran on an image with another kernel. It
  never reaches a row of another processor's features (below). Unset, a
  run reuses only the rows of its own host's keys.
- The new checker is the tool's only one. [`internal.build.pipeline`] reads the
  tree, checks it against its markers and writes the Lua.

  A project outside cosmic's own holds no marker. There, every error
  refuses. Its globals are the declarations of the standard library the
  tool carries ([`internal.build.checker_declarations`]). A form of the old grammar
  is refused with the new checker's words and fix.

  The checker also builds a lone file run (`cosmic --standalone`,
  `cosmic sandbox`) and a file run (`cosmic <file>`). `cosmic build`
  compiles the project with it. A module it refuses does not stop the
  programs (`cmd/<name>/`) whose own requires compile. That holds for a
  refused test file too, and for a module that breaks a position rule (a
  private module imported from outside its directory). Those programs are
  written. The refused files and the programs held out are named, and the
  exit status is 4. A module that requires a refused one is refused too,
  so a program resting on it is held out.

  A `global` in a module is refused as that module's own. Three things
  stop the whole tree: a `global` in a declaration file, an import cycle,
  and a source that cannot be read. Then no program is written, the
  executable of every program is removed, and the status is 4.

  An earlier build may have left an executable for a program that is not
  written (refused, or its own build failed). That executable is removed
  from the build directory and, with `-o`, from that directory. The
  output says so. `-o` removes only a copy that a build of this tree
  wrote and that is unchanged since. A manifest beside `cosmic.db` names
  those copies. `-o` never removes a file of the user's. A build
  without `-o` leaves an earlier `dist/<name>` alone.

  A failure of the environment (no portable core, a build directory that
  cannot be made) removes no executable of its own. But a program refused
  in the same run has had its executable removed before the failure is
  found. A failure to read, stage or write is status 5. It outranks the
  refusal, which is named all the same.

  The Teal a template compiles to is written in the new grammar
  ([`cosmic.template`]'s `Options`). The examples `cosmic check` compiles
  as shown are compiled as files alone ([`internal.build.example_checks`]).
  `cosmic sandbox --closure` takes a script's requires from its syntax
  tree. The coverage of a project counts the lines of the text it read.

  `cosmic docs` and `cosmic uses` build the project before they look
  anything up ([`internal.build.rebuild`]). So they find a symbol declared with
  `mut` or `name?: T`. A call is a use of the method it calls when it
  goes through a value of:

  - a record nested in its module,
  - the record a module returns, or
  - a class or record declared at the top of a module's file.

  So is a class's method read through the class (`Counter.add(c, 1)`).
  That use is under the class's own name, where the class defines the
  method. A value of no known type is a use of nothing. `cosmic sql`
  reads the rows that build wrote. A module the build refuses
  leaves the last build as it was, and the lookup says why. A mistyped
  value is refused by `docs` and `uses` as by `test`.

  A module the checker refuses, or cannot read, does not stop a run. It
  runs no tests, and neither does a module that requires it. Each is a
  failure of the run. A run that names tests (`cosmic test one_test.tl`)
  fails only for the refusals of the files it names. A named test module
  that requires a refused one is refused itself.

  One run tells every finding it soundly can. A module that requires a
  refused one is checked all the same, and its own findings are told.
  That holds where the refused module parsed and its errors are in its
  bodies and in no `return`. Its declarations are then what the other
  module reads. Such a finding holds of those declarations as they are
  written. Its refusal says so, since a fix of the refused module that
  changes one may settle it. A stale tool that cannot be rebuilt from
  cosmic's own tree leaves such modules unchecked and lists them, and
  `cosmic check` checks them. A module the checker refuses is told its
  breaches of the error-slot rules too, those in the top-level statements
  the checker typed whole. A file refused only for a `global` is told what
  the checker says of it with `local` in its place. A pool is refused with
  `--check-types`, which checks the facts alone (below).
- `COSMIC_VERDICT_CACHE` names another cache file. `0` means none. It turns
  off the cache that checkouts share and nothing more. A verdict this
  checkout reached, kept in `build.db`, still stands. So the variable does
  not run a test again. `--all` does.

`--bail` (`COSMIC_TEST_BAIL=1`) starts no test after the first failure.
The tests already running finish with their own verdicts, and the run
reports every failure it met and fails. A test never started keeps no
verdict, pass or fail, and the summary says how many did not run. A
run without it runs
every test.

`--deadline SECONDS` (`COSMIC_TEST_DEADLINE`) starts no test once that
many seconds have passed since the run began. As with `--bail`, the
tests already running finish and keep their verdicts, a test never
started keeps none, and the run fails, saying how many did not run. CI's
suites set it under the bound each suite is held to
(ci/orchestration.tl), so a suite of main's push or a
scheduled run that runs out of time still keeps the verdicts it reached,
and the next run stands on them.

A test must not depend on where the tree is. CI moves the checkout to
a path chosen by the commit and the leg to catch one that does.

### sandboxed and unsandboxed runs

Where the kernel can, each worker runs sandboxed. This is the default
on Linux. The worker gets what its module declares and nothing else.
A read it did not declare finds nothing, and the test fails with its
own error. That error is the signal to declare the read.

A sandboxed worker is not told where or how its run was started. It has
no PATH unless its module declares `env = { "PATH" }`, and then
/usr/local/sbin, /usr/local/bin, /usr/sbin, /usr/bin, /sbin and /bin,
which the profile `"system"` gives. COSMIC_AUTO_BOOT is `0` and
COSMIC_TEST_SANDBOX is unset. HOME is a directory in its scratch
directory and XDG_CACHE_HOME is unset, unless the module grants a host
cache (`/cache/...`), which it finds by the host's. So a verdict stands
for a run started from another home, with another PATH. A test that
needs another value of one sets it for the process it starts.

Every worker, sandboxed or not, has a HOME of its own: a `home`
directory in its scratch directory, which nothing makes until a program
writes there. XDG_CACHE_HOME is unset, and XDG_DATA_HOME,
XDG_CONFIG_HOME and XDG_STATE_HOME are passed only where the module
declares them. So [`Fs.data_dir`] and [`Fs.program_cache_dir`] land in the
test's own home, not the user's, and a verdict does not move with the
user's home. A module
that grants a host cache keeps the runner's HOME to reach it.

Every worker, sandboxed or not, has `TZ=UTC` unless its module declares
`env = { "TZ" }`. With TZ unset, [`cosmic.time`] takes the host's zone from
/etc/localtime, which an unsandboxed worker could read and its key would
not hold. A test of the host's zone declares TZ and grants /etc/localtime,
as [`cosmic/time_example.tl`] does.

Where the kernel cannot (macOS, a host without user namespaces or
Landlock) or with `COSMIC_TEST_SANDBOX=0`, workers run unsandboxed. The
run says so and why. It trusts the declaration. An undeclared read
works, but its change moves no key, so the verdict goes stale. Declare
every read anyway. A sandboxed run on another host enforces it.

A start that fails with no sign that the host refused it fails the run,
since cosmic may be at fault. So it does on a host whose root is an
initramfs, or whose disk is full. Set `COSMIC_TEST_SANDBOX=0` there.

A container that masks parts of /proc (Docker without
`--security-opt systempaths=unconfined`) refuses a confined process a
procfs of its own. Such a start fails rather than show the host's
/proc.

Unsandboxed verdicts are kept apart from sandboxed ones. Their key also
holds the tree's path. They are shared only through a file
`COSMIC_VERDICT_CACHE` names.

A worker sees the tree at `/tree`. Only an unsandboxed run meets a
moved path.

## declaring inputs

A module declares what its tests read with one top-level
`Test.policy { ... }` ([`Test.policy`]). Its fields are those of
[`cosmic.sandbox`]'s `Policy`: `profiles`, `grants` (paths, and the system
calls a test makes, `{ calls = "nest" }`), `env` and `loopback`, and
`requires`, `cpu_features` and `store_text`, which only a test declares
(below, and "the pure store"). The harness takes only some of the rest.

```text
local Test = require("cosmic.test")
Test.policy {
  grants = { { path = "testdata/", letters = "r" } },
  env = { "PATH" },
}
```

The rules:

- The call is a statement at the top of the module, once, with a table
  literal. A computed value or a call inside a function fails the build.
- A test module never requires another test module that calls `policy`.
- A grant of `"r"` on a path of the tree is a read. On an absolute path
  it is a host file. A grant of an absolute directory is refused: list
  the files. The key holds a file by its contents.
- A grant of `"rx"` on a path of the tree is a read the tests may run
  too (`{ path = "testdata/bin", letters = "rx" }`). A sandboxed worker
  runs no other path of the tree: a script it starts from a path granted
  `"r"` is refused.
- `env` passes variables through. A test sees only the variables it
  declares. A sandboxed worker has a PATH only where its module declares
  it, and then the system's directories on every host, whatever the
  runner's ("sandboxed and unsandboxed runs").
- A test that starts a host program grants it by its absolute path
  (`{ path = "/bin/sh", letters = "r" }`). The program comes with what it
  needs to start: its loader and shared libraries, and a script's
  interpreter. The key holds each of those files by its contents and
  nothing else of the host's. A program it starts in turn, or a file it
  opens by name, is granted the same way. A grant of a path a host lacks
  gives nothing there, so a program hosts keep in different places is
  granted at each (`/bin/sed` and `/usr/bin/sed`).
- The profile `"system"` gives /usr, /bin, /lib, /etc and the like. Its
  key holds every package the host has installed, so its verdict stands
  only on a host with the same packages. A test needs it only where it
  cannot say which programs it starts, as one that runs
  `cosmic sandbox --system` cannot. A test that runs the `#!/bin/sh`
  launcher or [`bin/cosmic`] grants the programs those call. A test that
  only reads a file or two of the system names them as absolute grants.
- The profile `"proc"` gives /proc, the kernel's process information, on
  Linux and nothing on macOS. A test that reads /proc declares
  `profiles = { "proc" }`, not a grant of /proc: on macOS the grant names
  a path that is not there.
- A grant of `"r"` on `/parent/<file>` reads a file beside the project
  root. It is for a project that lives in another's tree.
  The path is plain names, none empty, `.` or `..`, with no `$` and no
  trailing `/`. The test reads it at the path `Test.parent("<file>")`
  returns (`/tree-up/<file>` sandboxed, `<root>/../<file>` not). The key
  holds the relative path and the contents, never where the tree is. A
  file the host lacks fails the module's tests.
- The harness refuses a field it has no key for, and the build fails
  naming it. These fields are refused:

  - a grant to write, to run a host path, or to connect to
    (`{ connect = "host:port" }`),
  - `isolate` and `limits`,
  - `setup` and its fields (`set_env`, `set_env_digests`, `tmp`, `user`,
    `group`, `database`, `mark`): the harness chooses what a worker's start sets
    up.

  [`Test.policy`]'s doc lists them.
- Narrow a test before declaring a large set.

The key holds no file times, inode, device, link count or owner. They
differ in every checkout. A test that needs them makes its own files in
its temporary directory and sets them.

### processor features

A verdict stands across hosts of other processors. A key holds the
host's kernel (the series of its release, and its Landlock ABI). It does
not hold the processor's features. So CI's runners of one image, which
land on processors that differ, share their verdicts and their cache.
(Measured on them: the kernel is the same, and only the VNNI features
differ, which only [`cosmic.vector`]'s kernel reads.)

A module whose tests can turn on the processor says so with
`cpu_features = true` in its [`Test.policy`]
(`Test.policy { cpu_features = true }`, [`Test.policy`]). Its tests' keys
then hold the features a core chooses code by
([`declared_key.host_cpu`], listed in [`declared_key.dispatched`]). A
verdict of a host that lacks one does not stand for a host that has it,
nor the other way. Policy is static, so the key is worked out before the
test runs.

The harness holds a module to declaring it where the core itself selects
the code by a feature. A run of cosmic's own tree reads which lines of the
core's C each test ran ([`Coverage.native_functions`]). That covers its
worker, from the module's load through the test, and the processes it
started. core/vector.c selects some code by a feature: the kernel
compiled for VNNI, the lines that call the one chosen, and
`vector_kernel`, which names it. A test that passes having run a line of
that code fails if its module does not declare `cpu_features`. The
failure names the function and the fix ([`internal/build/dispatch_sites.tl`],
derived from the audit of [`internal/build/dispatched_features_test.tl`]). A pass
that stands without running is not checked again, since its key held the
module's declaration when it was earned. These are not checked:

- a core that observes no C of its own,
- a core that compiles no such code (aarch64),
- a project outside cosmic's tree, whose C is not there to read.

Entering a vendored library's dispatched code is not checked. That code
is AWS-LC's AES-NI, SHA-NI and Arm instructions, and Wuffs' vector
checksums. Those paths compute the same output as the portable ones. So a
test that hashes or compresses incidentally does not depend on the
processor. Holding them to it put half the suite under a processor
key. A module whose subject is such a routine (the hash, compress and zip
tests) declares the field anyway. Then a bug in one processor's path is
caught on that processor.

A test that asserts on what [`sys.cpu_features`] returns has an outcome
that depends on the processor. The harness does not catch it. Every
`cosmic test` that a test starts asks for the features to make its key.
So the function's lines are hit by modules that do not depend on what it
returns. Such a test goes in a module of its own that declares
`cpu_features` (core/cpu_features_test.tl), not in a module that happens
to call it.

### the import closure

The closure is what the build finds `require`d by a literal name,
anywhere in the module and in each module it requires.

- A test requires a module of the tree it reads with a literal name,
  `require("m")` or `pcall(require, "m")`, anywhere in the module. A
  computed name is refused when the module is compiled, and a type-only
  require of another module fails and names the module.
- A `local type` require of a non-test module is not followed. Teal
  erases it. An edit to what it names runs no test again.
- Every require of a test module itself is followed, `local type`
  ones too.
- A test that type-checks a snippet brings the sources it needs in
  with `local type _ = require(...)`.

## the program and the store

A sandboxed worker has the store of its closure alone. `require`
refuses a module of the tree outside the closure.

- To start this program, declare the profile `"cosmic"` with the grant
  `{ path = "o/bin", letters = "rx" }` beside it (`tool`). That gives
  the program and nothing else.
- To run a Teal chunk in the program only (`-e`), the profile `"cosmic"`
  alone is enough (`lua`). `-e` checks its chunk as a file is checked, so
  the chunk is Teal. It requires `cosmic.*` modules and the tool's own
  modules, typed from their sources. But only those of the test module's
  closure are in the store its children run. A `require` of another is
  refused where the chunk is checked, naming it. The key holds the
  closure and the checker `-e` runs, not the whole program.
  It is refused beside the profile `"system"`, the `o/cosmic.db` store
  grant or a `/cache/` grant. A host program, or a cosmic that a cache
  holds, could start the program with no hold on what it loads. Declare
  the `o/bin` grant beside the profile instead, to run the program
  itself.
- A chunk is Teal and cannot reach what a test module reaches by a cast
  (the C bindings' raw tables) or by changing a library's table. Code that
  must run in a process of the program for that reason goes in the test
  module. Register it with [`internal.build.test_child`] at the module's top level.
  Start it with `test_child.words(tmp, "<the module>", "<name>", args)` as
  the words after the program, where the chunk is written for it.
- A test that starts cosmic's core past the launcher uses
  [`Test.cosmic`] and needs no `"system"` profile. Build a child's
  environment from [`Test.environment`] only where the test means to
  choose it. A project's own tests start the program the same way. A
  test about the start itself (its core, artifact or database) reads
  [`Test.relaunch`], not [`Proc.relaunch`] with a skip of its own.
- `Store.source(name)` ([`cosmic.store`]) serves only the running
  binary's own database. Under `cosmic test` that is the test's sealed
  database. The source of a module the test requires is there. For a
  module the test does not require, it returns `nil` and
  `no module '<name>' in the binary`.
- To read the tree's projection or rows of modules outside the closure,
  grant `{ path = "o/cosmic.db", letters = "r" }` (`store`). A test that
  does so runs again on every edit to the tree. Put it in a module of
  its own, with a comment above the grant saying why. Only a test of
  one module reads the store so. A check over the whole tree is no test:
  it goes in [`internal.build.tree_checks`].
- `o/` in a grant names the build directory wherever it is. A test
  reaches what is there by the path [`internal.build.paths`]'s `resolve(".")`
  names, never by `o/...`.
- To confine a process in a root of its own, or to start a
  `cosmic test` whose workers are sandboxed, declare
  the grant `{ calls = "nest" }` (`nests`). Without it the kernel refuses
  the mounts a root is made of, the start fails and names the call.
- To give a file the setuid or setgid bit (chmod, or creating it with
  one), declare the grant `{ calls = "setid" }` (`setid`). Without it a
  worker's filter refuses those bits on Linux with EPERM.

### the pure store

A test's key holds the store of its closure. A comment, a blank line or a
moved line of an imported module changes that store's rows: the source,
the docs, the uses with their lines, the debug information of the
bytecode. It changes them without changing what the module does. So a
sandboxed test is given a pure store by default ([`internal.build.closure_store`]'s
`write` with `own`). It is not given one when it declares `store`,
`store_text`, `lua` or `tool`, or when a module of its closure declares
that it reads text (below). What a pure store holds and leaves out:

- no module's source or source hash, and no row of `docs`, `uses`,
  `links`, `examples`, `catalog`, `stubs` or `places`, but for the
  exceptions below. A test that reads one finds none and fails, rather
  than standing on text that changed.
- an exception to the first item: stubs of the standard-library modules
  (`cosmic.*`) among the modules of its closure. These are the stubs of
  the modules the test module names with a top-level
  `local type _ = require("cosmic.x")`, and of those the stubs require. A
  `<const>` after the name is allowed. The checker types a snippet from a
  module's stub and follows only the stub's requires
  ([`internal.build.standard_text`]). So these are all it reads, and the source of
  no module is kept. A stub is the module's declared types, with no
  comment or body, each token at its source line and column.
- another exception to the first item: the sources of what a module in
  the closure declares it reads. Some modules hash other modules' sources
  into an identity: the checker's readers, the analyzer, the links
  finder. Such a module requires one of
  [`internal.build.reads.pipeline`], [`internal.build.reads.analyzer`] or
  [`internal.build.reads.links`] ([`internal.build.code_walk`]
  holds the walks). A test importing it is given the source of the
  modules that walk reaches, and its key holds that source. A module that
  reads any other text ([`internal.build.reads.all`]: docs, uses, places, the
  language server) demotes every test importing it. That test is given
  the store of its closure with its text, keyed by its bytes, as
  `store_text` does for a test that declares it.
- the tables of text-derived rows, left out, not left empty. They are
  `docs`, `uses`, `links`, `examples`, `places`, `catalog` and their
  full-text tables. A query of one fails with "no such table". So does a
  hint ([`internal.cosmic.symbols`]) asked of a store that has none. The
  catalog is withheld because most of it moves with the lines of the
  module: the rows of the error sites each module documents. The
  checker's own codes (`kind = 'code'`) do not move, but no test that
  reads module text wants them alone.
- the bytecode of each module it imports, stripped of its debug
  information and numbered by instruction ([`internal.build.lua_tail`]'s
  `numbered`). Each function names its module as its source. Each but the
  chunk's own is defined on line 16777216 + `k`, whatever line of the
  text it came from. `k` is the number of the chunk's instructions before
  the function's first. Its own module's bytecode is as the build made
  it.
- the source file of its own module and of the declarations it requires, and
  not of the modules it imports.

Its key holds the digest of exactly that, the stubs kept included. So an
edit to an imported module that changes no bytecode runs no test of its
importers again. Such an edit is a comment, a blank line, a renamed local,
or a function that moved down the file. An edit that changes what the
module does runs them. In a module the test names, a comment at the end
of a line it already has runs nothing. But a comment on a line of its
own, a blank line, or a body that gains or loses lines moves every token
below it. The stub and the key move with them. So does a change to the
module's declared types, or to those of a module its stub requires. Name
only the modules a snippet needs. A `require` by value names none, so
[`cosmic.test`] and the modules a test runs keep stable keys.

A snippet may require a standard-library module the test does not name.
It then finds that module's stub withheld, and the test fails. The
message says so, and says to name the module. Name it in the test, as
`local type _ = require("cosmic.x")` beside any `require` by value. A
statement in a comment or a long string (a snippet the test checks) names
nothing. The docs, places and uses of a module are never kept. A test
whose subject is the language server, `cosmic docs` or a module's declared
places declares `store_text`. A test that starts the program (`lua`,
`tool`) is given the store of its closure, text included, as a
`store_text` test is. Only `store` is given the whole projection.

What makes the store sound is that a read of text it withholds fails: a
source is withheld ([`Store.withheld`]) and a table is absent.
The failure of a query says what to declare: a view of the table's name
stands in its place, and SQLite prints its words after "no such table".
The first test that reaches such a read declares `store_text`, or its
module declares the read. A reader that first asks the schema whether the
table is there must not take a withheld one for an absent one: it asks for a
table or a view, and so meets the failure, or refuses a store whose `meta`
has a `pure_store` row, as [`cosmic.doc`] does.

The pure store is held for a sandboxed worker alone: unsandboxed, a worker
reads the real tree, which a key without the imports' sources would not follow.

What a test declares to be given more than the pure store:

- `Test.policy { store_text = true }`: the store of its closure with its text
  (docs, uses, places, catalog, sources), keyed by its bytes. For a test whose
  subject is the text of the store: the checker typing a snippet of the tree's
  sources, `cosmic docs`, the language server, the uses and catalog. A comment
  in any module of its closure runs it again.
- a top-level `local type _ = require("cosmic.x")`: the stub of that
  standard-library module, for a test that type-checks a snippet requiring it.
- `lua` or `tool`: the program starts, and its checker types against the
  closure's text, so the test is given the store of its closure with its text.
- `store`: the whole projection, for a test of one module that reads the rest
  of the tree.
- a read grant (`grants = { { path = "internal/build/zig.tl", letters = "r" } }`)
  for a file of the tree that a process it starts reads. An example is
  [`internal/build/zig.tl`], which [`bin/zig`] hands to
  `cosmic-bootstrap --standalone`. A sandboxed worker is given the files
  of the tree that its test declares and that its closure supplies. A pure
  store's rows supply no module's source file. So an undeclared read of
  one fails ("No such file").

What a module that reads other modules' text declares: it requires the marker
of what it reads, and every test importing it is given that, keyed by it.
[`internal.build.results`]: ../internal/build/results.tl
[`internal.build.reads.pipeline`], [`internal.build.reads.analyzer`] and
[`internal.build.reads.links`] ([`internal.build.code_walk`]) name a walk of sources, and a test
importing the module is given the sources that walk reaches. [`internal.build.reads.all`]
(docs, uses, places, the language server) gives every test importing it the
store of its closure with its text, as `store_text` does.

A test does not assert a position inside code it imports: a line number of
the module's own code in a message or a traceback, `debug.getinfo`'s
`currentline` or `linedefined`. In a pure store an imported module's code
has no line:

- an error it raises reads `module:-1: ...` (`error` with a level adds no
  position).
- a traceback's frame in it names no line.
- a function's `linedefined` is the number of an instruction, not a line
  of the text. That number moves with each instruction added above it.

The runner shows a traceback's `function <module:line>` at the module's
file and at the line that function is defined on in this run's text. It
does so in the message of a test that it shows and records in `runs`, and
in the output it shows (`--show-output`, a failure's). Match the message
without its position, or write the source the test asserts about in the
test itself (a fixture string compiled by the test), whose lines it
chooses.

A test needs no network. A sandboxed worker has none: its filter refuses
an inet socket. To reach a service, start one on `127.0.0.1` and declare
`loopback = { "127.a.b.c" }`. The worker then runs offline on a loopback
of its own. Any other host, `::1` and `localhost` are refused.

### a test that runs cosmic test

One `cosmic test` runs per checkout at a time. A `cosmic test` that a
test starts must run in a tree of its own, whose lock it takes. A run
in the same checkout waits on the run that started it until the test
times out.

Set `COSMIC_TEST_SANDBOX=0` for it, so it means the same on every host.
Nest its workers in a sandbox only where the assertion is about their
sandbox.

### a fake program

A test that needs an outside program to start -- a fake `git`, a
process to leave running, a child to sandbox -- starts a fake
([`cosmic.fake`]), not a shell script. A fake is a static
executable of the running core. It needs no /bin/sh and no
environment, so the test declares nothing for it.

A fake runs a module of the tree as its program: one that returns a
`function(argv: {string}): integer`. The test requires
that module, so the module is in the test's import closure, and the
fake carries it. [`Fake.place`] copies the fake and writes the text
that the copy reads with [`Fake.given`].

```text
-- the fake, in a module of its own, such as internal/build/git_fake.tl
local Fake = require("cosmic.fake")
local function main(argv: {string}): integer
  print(Fake.given() or "")
  return 0
end
return main

-- the test
local Fake = require("cosmic.fake")
local _ = require("internal.build.git_fake")
local program = assert(Fake.build(tmp .. "/fake", "internal.build.git_fake"))
assert(Fake.place(program, tmp .. "/bin/git", "abc1234"))
```

A fake that only answers by its first argument needs no module of its
own: [`Fake.reply`] places the reply fake ([`Fake.REPLY`]) with a
table of answers. A main that does more is made of the steps of
[`cosmic.fake.steps`], one case per first argument, as the tree's own
fakes are; the few steps only those fakes take are in
internal/build/steps_fixture.tl.

### a command line

A test of a program built on [`cosmic.flags`] requires
[`cosmic.flags.testing`]. [`Testing.capture`] runs the program's `main`
with an Io that keeps each line it writes, and returns its status and
both streams. [`Testing.check`] holds every command to the rules of
help: a line of its own, examples that say what they do and that its
options take, and `see` names that exist. Its checks ask for more: an
example for every command, a section of the index. Given the
`documented` that `main` gives [`cosmic.flags`], it takes the program's
topics from there, and asks for a page for every command where
`documented` names `pages`.

    local Testing = require("cosmic.flags.testing")
    local ran = Testing.capture(function(io: Flags.Io): integer
      return Flags.main({ "help" }, commands, "ledger", nil, io)
    end)
    assert(ran.code == 0, ran.err)
    Testing.check(commands, { program = "ledger", examples = true })

## host requirements

A test whose host lacks what it is about does not probe by hand and
return. Its module declares the need in its policy.

```text
Test.policy {
  profiles = { "system" },
  env = { "PATH" },
  requires = { "program:jq" },
}
```

Only what the module writes is required, with one exception. A module
that declares `loopback` addresses also requires `loopback` (this host
permits a TCP listener and a UDP socket bound to 127.0.0.1). The runner
derives that requirement from the declared addresses, so it need not be
written.
Nothing else is inferred from its promises or grants.

The names come from the closed table in [`internal.build.host_names`]. The
table says what each means. Read it before writing one. An unknown name
or a name written twice fails the build.

The runner asks the host once, before any worker starts.

- All requirements present: the module runs. Its key holds the result of
  each probe.
- One absent: no test of the module starts, and no verdict is made.
  A platform requirement that the platform never has is counted
  `n/a`. Any other absence is counted skipped, naming it.
- A probe that cannot tell, or a refused name, fails the module.

Requirements are all or nothing for a module. A test that needs one
only some of the time goes in a module of its own.

What the worker sees is what its module grants, not what the runner
found. A `path:` needs a `host` grant of the same path, or of /proc
above it, or the profile `"proc"`. A `program:`
needs the profile `"system"` and `env = { "PATH" }`. An `env:<NAME>`
needs `NAME` in `env`, and may not name a variable the runner sets in
every worker itself, such as `PATH` or `TMPDIR`.

A test of what another program's run prepares for it, and says where
through variables, declares `requires = { "env:<NAME>" }` for each
variable it reads. In any other run it is not applicable, and no worker
starts.

A test that writes a portable program (`cosmic build` without `--host`)
declares `requires = { "all_cores" }`. A bare `bin/zig build boot` writes a
tool that carries the host's core alone and makes none of the others.
`cosmic build` boots every core first. The runner does not: it asks only
what the tool carries. So the module is skipped there, naming the
requirement. Every CI leg promises it, since CI boots `-Dboot-cores=all`.
Run `bin/zig build boot -Dboot-cores=all` to run them.

A test that checks the core's C through [`internal.build.c`] declares
`requires = { "pinned_zig" }`. A seeded boot takes a release core and
installs no zig. The [`bin/zig`] that a check falls back to cannot start
in a sandboxed worker. So the module is skipped there, naming the
requirement and the fix. Run `bin/zig version` to install the pinned zig.

A test of what only the checked (sanitized) core reaches, such as a
refused allocation or a fault point, declares `requires = { "checked" }`.
Every other core finds it not applicable. The checked leg promises it.
`cosmic test FILE` of such a file builds the checked core
(`bin/zig build sanitized`) and runs the file's tests on it, after the
rest of the run passed. It does so for files named on the command line,
not for a directory or a whole run, and not with `--quiet`, a deadline or
`COSMIC_AUTO_BOOT=0`. The line that such a run ends its n/a tests with
gives the command to run them by hand.

### CI legs

Each CI leg promises a list of requirements in
[`ci/capabilities.json`]. Add a name to a leg's list in the same
change where a module first requires it. `bin/cosmic check .`
fails a requirement no leg promises, because a module that is n/a or
skipped on every leg runs nowhere. A module that requires `root` runs only
where [`.github/scripts/root-tests.sh`] names it, and the same check holds it to that.

A leg's run (`COSMIC_TEST_LEG` names the leg) fails a module for an n/a or
a skip of a requirement the leg promises. This is so on macOS too, where
no sandbox holds the run. A held run (below) does the same with no leg
named. Any other run ignores the promises. A promised
name whose base this cosmic does not know is left out, with a note: some
legs start an older cosmic (the release, a rebuild's first stage), which
no module needing the new name can run under. A name of a known base that
breaks its rule still fails the run.

## skipping

Call `Test.skip(reason)` ([`Test.skip`]) when the test learns, as it
runs, that this host cannot give it what it is about: a spawn the
kernel refused with EPERM, say. Do not `return` early. A silent return
passes having checked nothing.

- It ends the test where it is called. Nothing after it runs.
- A `pcall` or a coroutine around it must raise what it caught again.
- A test with more to check first defers the call to its end.
- It is called from a test, not as the module loads.
- A skip is counted apart (`N skipped`) and listed with its reason:
  `test: SKIP  <module> <test>: <reason>`. The skips of one module
  that gave one reason are one line, `test: SKIP  <module>: N tests,
  <reason>`.
  No verdict is kept, so the test runs again every run.
- A skip waiting on what the policy path cannot give yet (a Unix
  socket by path, a mode with a setuid bit) carries a `TODO:` beside
  it naming what it waits on.

`Test.skip(reason, need)` names the requirement the skip stands for:
one of the `requires` names, such as `"nest"`. In a leg's run or a held
run (`COSMIC_CI_REQUIRE_SANDBOX=1` or
`COSMIC_TEST_SANDBOX=1`), the test fails when the leg promises that
name in ci/capabilities.json. A skip for a promised host
fact cannot hide lost coverage. A skip with no `need`, or for a name
the leg does not promise, stays a skip.

Where a fact of the host alone decides, use `requires`, not a skip.
Where no name stands for it (a test of what only another platform
does), skip. A module whose tests start this program's core bare, or
start it again, requires `relaunch`: a native start, a core run with no
artifact, has nothing to start again, and its tests are n/a there.

`bin/cosmic check .` fails a test that returns early from its own
body ([`internal.build.test_returns`]). That is an `if <condition> then return end`
or a bare `return` standing directly in a top-level
`local function test_*`. A `return` that follows a `Test.skip(...)` call
is allowed. A `return` in a branch of its own, a loop, a callback or a
helper is not read, so it is no licence. A branch that returns having
checked nothing is a skip too.
A helper that skips for several tests ends the test itself and returns
nothing for the test to guard (`unix_socket.skip_if_refused(dir)`, a
local `<thing>_or_skip()`), because after [`Test.skip`] nothing runs.

## assertions

A test that passes without calling `assert` shows only that it did not
raise. The worker counts calls to `assert`, through any helper or
fixture. `cosmic test` lists each such pass as `test: NO ASSERT <id>`
and keeps no verdict of it. A held run fails it. A test that returns
early where it cannot check is such a pass: it calls [`Test.skip`]
with the reason instead, and is listed as skipped.

To compare JSON-shaped values, use [`Json.diff`]`(want, got)`. Assert
that the list it returns is empty, or put the paths it lists in the
message. Compare a typed record field by field.

    local Json = require("cosmic.json")
    local want: Json.Value = { name = "cosmic", tags = Json.array({ "lua" }) }
    local got: Json.Value = { name = "cosmic", tags = Json.array({ "lua", "teal" }) }
    local differences = Json.diff(want, got)
    assert(#differences == 1 and differences[1].path == "/tags/1")

- A test that checks through `error` or `pcall` still calls `assert`
  for what it checks.
- A test that shows something does not raise asserts on a result.
- A test that cannot check on this host declares `requires` or calls
  [`Test.skip`].
- A doc test's output is compared with `assert`.
- `assert` of an optional that may hold a boolean is refused
  (`condition_type`). `assert(seen[key] == true)` says a flag is set.
  `assert(decoded ~= nil)` says a value which may be false is there,
  and `must(x)` takes an optional of a type parameter.

[`Test.passed_unchecked`] is for the fuzz runner alone. `bin/cosmic
check .` fails any other use.

## coverage floor

Every run reports the share of executable lines the tests reached,
`test: coverage 90.8% (184277/202824 lines; informational, never a failure)`:
the Teal of the tree and, in cosmic's own tree, the core's C. By itself it
never fails a run. Two flags make it a gate:

- `--min PCT` fails the run when the whole tree's coverage is under `PCT`.
- `--min-file PCT` fails it when any one file's coverage is under `PCT`.
  Each file under it is named with its percentage.

`PCT` is a number from 0 to 100, with an optional decimal part of at most
four digits (`76`, `76.5`), given as `--min 76` or `--min=76`. A coverage at
the floor is not under it. A figure prints rounded down, so 1599 of 2000
lines is 79.9%, never 80.0%. It prints to as many decimals as its floor
has, and one at least. The coverage line and the failure under `--min`
print to `--min`'s decimals. Each file's failure prints to `--min-file`'s.
So under `--min 97.35` a coverage of 97.349% prints as 97.34% on both. A
tree or file with no line to cover is under no floor. A floor not met
fails the run as a failing test does, with status 1 (not the 4 of a tree
that does not compile). It lists each shortfall as a
`test: FAIL  coverage: ...` line and names them in the summary line:

```text
test: coverage 77.7% (7/9 lines)
test: FAIL  coverage: 77.7% (7/9 lines) is under --min 100%
test: FAIL  coverage: lib 66.6% (4/6 lines) is under --min-file 80%
test: 1 test passed in 1 module; ...; coverage floor not met: 77.7% under --min 100%, 1 file under --min-file 80%
```

A floor is over every line of the tree, so a run that names tests or a
`--shard` is refused with status 2: it reaches only some of the lines. A
run that stops early (`--bail`) judges no floor and says so: it reached
only part of the lines. A floor on a failing run is judged and named
beside the failures.

A test whose verdict stands brings the lines it hit when it ran. Those are
the `hits_by_test` rows of that run, or the ones another checkout
shared. Shared rows are kept as the shared verdicts hold them: under a
first line `lines as distances`, each module's lines after its first as
the distance from the one before.

A row names, beside each module's lines, the text they are numbered in (a
prefix of the module's source hash). A comment, a blank line or a moved
line of a harness module moves no key ([changing the
harness](#changing-the-harness)). So the text a standing row's lines were
numbered in can be gone. A row's lines of a module are credited only while
its text is the one the row names. A row that names none, written by an
older tool, credits no module. The lines of a module that a pure store
numbered by instruction are kept as those numbers, which no comment moves.
They are kept beside the bytecode they number, and placed at the lines of
the text of the run that stands on them ([coverage](#coverage)). A run
that dropped some says so:

```text
test: coverage 61.2% (127363/208103 lines; partial: hits of 3 modules came from runs on other text; `--all` reruns them)
```

Without them the figure is at most what the tests reach. So a floor it
meets is met. A floor it is under fails as any floor does, and its lines
and the summary say the figure is partial. `--all` has the figure to judge
it on. A run that stands on verdicts earned on the text it runs has the
coverage of the runs that earned them. A floor holds for it as for a run
that ran every test. A test that is skipped or not applicable on the host
reaches nothing of the lines it covers elsewhere. So the same floor can
differ between hosts. State a floor from the measurements of the host that
gates the merge.

## run-time type checks

`cosmic test --check-types` (`COSMIC_TEST_CHECK_TYPES=1`) shows where the
checker's conclusion from a test is false at run time. It compiles the
tree with a check at the reads of a place a test narrowed (below). A run
that names its tests compiles so only the modules those tests may load
([`internal.build.checked_reach`]), those they require for a type alone among
them. The rest are the plain build's: taken from the last one, or compiled
without checks where none stands. A module that an earlier run compiled with
its checks keeps them. So after a build, a first checked run of one test file
takes seconds, not a minute. A test
module that declares `store` can read every module: a run that chooses one
compiles the whole tree with checks.

Its verdicts are its own. A checked run stands on the pass an earlier
checked run earned under the same key, and never on an unchecked run's.
That key holds the mode by name: a `checks` part, with the harness digest
of [`internal.build.test_worker`], where the hooks live. The key holds the checked
bytecode of the closure. So an edit that changes what the checks do moves
the keys of the tests that load it and no others. A checked run keeps its
verdicts in `verdicts/verdicts-checked.db` beside `verdicts.db` (or the
file `COSMIC_VERDICT_CACHE` names), which keeps twice as many rows. A test
keeps no verdict in a checked run unless its worker reported the
harness's own hooks and the test met no violation of any kind. So a test
that meets one runs in every checked run and reports it again. `--all`
runs every test.

The new checker keeps nil out of every declared type itself. It writes a
check at the entry of a function for each typed parameter
([`lang.boundary_checks`]). The check is a statement on the line of the
`)` that ends the parameters, so no line moves and a tail call stays one.
It hands the hook the values and the kinds the declared types admit. A
value of another kind is a row of kind `parameter` at the line of the
caller. So is a table that is no instance of the class a parameter
declares. Each module names the classes of its top level to the run as it
loads, so a check knows a class of any module by its name.

A parameter declared under `cosmic/` or `internal/cosmic/` raises there,
"parameter violated at <caller>: ...". So the first violation fails the
test that met it. The caller or the declaration is wrong. The fix is the declaration (`T?` where
nil really flows) or the caller. So a test cannot pass a wrong kind to a
typed `cosmic/` parameter on purpose. The run fails too, in its summary,
for a violation a `pcall` swallowed, naming the first. A parameter
declared elsewhere is reported, and the function runs on. A variadic
parameter, `self` and a parameter typed `any` are not checked.

The values of a `return`, of a write of a record's field and of a `local`
are checked too ([`lang.boundary_checks`]). A `local` is checked where it
declares its type. It is checked also where a function of the Lua library,
called by its global name, gives the value: only a declaration says what
that returns. A wrong value raises in `cosmic/` and
`internal/cosmic/` outside their tests, and is reported elsewhere. Among
those not checked are:

- a last value of a `return` that is a call or `...`
- a `return` of a function that declares no results, or of a file
- a literal, with a table or a function written in place
- a field given in a table literal
- a write of a field on more than one line
- a `local` with no type that a method, `pcall`, `xpcall` or a larger
  expression gives its value
- an assignment to a `local` after its declaration
- a value typed `any`, a type variable or `Coroutine`

A check compares the kind of the value, that an integer of an enum is one
of its members, and that a table is an instance of the class declared. So
it does not see a wrong element of an array, a string that its enum does
not have, or a table of another shape than its record's. A table of a
metatable the run has no name for (one that a test made, or of a class
whose module loaded before the hooks) passes for an instance of any
class.

The compile is keyed apart from an unchecked one
([`importer.checked_tool`]). cosmic's callers are typed Teal, so a module
need not re-check a declared type at run time. It checks the values a type
cannot express and data from outside the program.

Three tests compare the bytecode of a module with the binary's
([`internal/build/harness_epoch_test.tl`], [`cosmic/store_seal_test.tl`],
[`internal/build/rebuild_lock_tool_test.tl`]) and skip in a checked run, whose
modules carry checks.

The run ends with the count, the distinct violations and the commonest
ten, each with the line that sent the value: the caller for a parameter,
the `return`, the write or the `local` for the others. `cosmic sql --build 'SELECT *
FROM type_violations'` lists all of them, from the latest checked run.
`type_violation_tests` lists the tests that met each, which are the tests
that never stand. A line beneath says how many fact wraps and parameter
checks the compile wrote, and how many tests stood. The count of wraps
and checks is 0 for an unchecked compile, whatever the tests did.

A module compiled with checks is another compile of the same source: it
has its own keys, and the tool and the executables `cosmic build` writes
carry none.

### checked narrowing

A checked run also tests what the checker concluded from a test. A test
narrows the type of a local with `if x then`, `x ~= nil`, `is`,
`type(x) ==` or `assert(x)`. A read of that local is written as a check of
what the test took out, once per narrowing (below). That is the kinds of the type before the test
that the type after lacks. For example, `x is string` on `string | R`
takes out `string` in the else branch and `R` in the then branch. It is
also nil where the place was declared to admit it and the test left it
none. A value of a kind taken out raises `fact violated at
<file>:<y>:<x>: <place> is <kind>, the checker proved not <kinds>` at the
read, which fails the test. Where the type before was `any`, the test
took the value to the kinds of the type after, and the check is that.

Such a failure is the checker's. It accepted a program in which a place
it narrowed is not what it narrowed it to (a write it did not see). So a
test that meets one found a hole in the narrowing, not a fault of the
test. Report it with the smallest program that shows it.

- An element that a length test proved (`xs[1]` after `#xs >= 1`) is
  checked the same way, as a read of the place `xs[1]`. A nil there
  raises `fact violated`. The flow's array property
  ([`lang/check_flow_fuzz_test.tl`]) draws programs that shorten an array
  behind a length test. It fails where the checker keeps the fact.
- It checks what the test took out, not what the declared type leaves.
  Some values pass both branches of an `is`: a nil that a map read or an
  optional gives a `T | R`, or a float given an `integer | string`. Those
  are the type checks' to report.
- It checks nothing of a place narrowed by the type of a value assigned or
  declared with (`x = f() or g()`). Such a place holds nil where the
  checker's type does not say so (the TODO of [`lang.fact_wraps`] names
  it).
- A place that is not a local (a field, a global, `a.b.c`) is not checked, as
  the narrowing does not hold one. An index `t[k]` is not either, but for an
  element a length test proved (above).
- The check is a call of the hook per narrowed read, which costs. A fuzz
  property's instruction budget allows a checked run four times as many
  instructions ([`cosmic.fuzz`]).
- The tests that compare a module's bytecode with the binary's skip in a
  checked run (a TODO beside each).

The new checker records the same reads in [`Check.Checked.narrowed`]: the
offset of the read and the kinds of Lua value the checker took out.
[`lang.check_programs`]'s `execute` wraps each in a check that raises
`fact violated`, and runs the Lua [`lang.codegen`] writes. The flow's fuzz
properties ([`lang/check_flow_fuzz_test.tl`]) hold every program the
checker takes to run without one.

Those properties run it with the hook the tool's worker defines
([`internal.build.test_worker`]'s `install_checks`). That hook is `__fact`.
[`lang.fact_wraps`] gives a read a call of it, which passes the place,
the kinds, the enum strings, the classes and the tag, or, for records
no tag tells apart, the field each alone requires. A narrowing is
checked once ([`FactWraps.once`]): the reads of the same narrowing of the
same place that follow a checked one, in a region it dominates, with no
call, write or loop between, carry no call.
A false conclusion raises as above. It is also kept as a row of
`type_violations` of kind `fact`: the read as `<file>:<line>:<column>`,
the place as written, what the checker proved, and what the value was.
That row survives a test that catches the error.

A chunk with wraps begins by defining a `__fact` that returns its value
where there is none ([`lang.codegen`]). So a wrapped read still gets its
value in a `cosmic` that such a test starts, in a relay, or in a library
the worker loads before it installs its hook.

[`internal.build.compile_grammar`]'s `compile` writes the wraps given `facts` (no
flag of `cosmic compile` asks for them). `cosmic test --check-types` has
the build write them for the tree ([`internal.build.pipeline`]'s `generate`). So a
read the checker narrowed wrongly is a failing test and a row of
`type_violations` of a real run ([`internal/build/fact_hook_tool_test.tl`] plants
one).

CI runs the whole suite so in the `checked` job's `narrowing` phase
(`cosmic-ci platform checked-narrowing`): whole
on the scheduled run and a manual run of main, in four shares at once
(`--check-types --shard I/4`, jobs `linux-x86_64-checked-narrowing-1` to
`-4`) on a manual run of a branch, and one share of four on a train
(`linux-x86_64-checked-narrowing-2of4`), the next train the next. It stands on the
checked verdicts of earlier runs, as the legs' suites stand on theirs
(ci/README.md's "what runs where"). A pull request runs so the test modules it
changed ([`ci/changed_tests.tl`]). `bin/cosmic test --check-types` runs
it anywhere.

The wraps add more work to some code than to other code, so a speed test
that holds one piece of work to a multiple of another ([`lang.speed`]) reads
[`Test.mode`]'s `types_checked` and gives that run a limit of its own
([`internal/build/fix/format_speed_test.tl`]'s `budget`).

## fuzz tests

A parser that reads untrusted bytes gets a `*_fuzz_test.tl` beside it.
Each property is a top-level `local function fuzz_<name>(): Fuzz.Target`
that returns [`Fuzz.target`] of the property, or [`Fuzz.targets`] of
several it builds alike in a loop; it may take the test's `tmp` as a
test does. A generator draws each input from a seeded source.
A check must hold for all of them. The module doc of [`cosmic.fuzz`] has
the full contract.

- `cosmic test` checks each property as a test, at `FUZZ_ITERS` inputs.
- `cosmic test --fuzz-deep [selector...]` checks only the properties
  (the `fuzz_*` functions, in any `*_test.tl`), whatever verdict
  stands, at `FUZZ_ITERS=10000` and `FUZZ_SECONDS=120` unless the
  environment says other numbers. The weekly `fuzz.yml` runs it.
- `FUZZ_SEED` and `FUZZ_ITERS` (64 by default) choose the inputs.
- `FUZZ_SECONDS` bounds the seconds a property spends drawing (none by
  default): past them, with 64 inputs drawn, it stops, says how many it
  drew and is held to those. The weekly `fuzz.yml` sets 120, and 60 in its
  second job, for the properties whose every input costs a tenth of a second or more.
  Prefer it to a `max_iters` guessed from a measurement. Where it is set,
  a test's deadline is ten times it (10 s at least) unless `--timeout` or
  `COSMIC_TEST_TIMEOUT` names one, and a deadline named no longer than
  it is refused: a property must have time to shrink and report what
  failed. Shrinking stops after 3 s, or when these seconds are over if
  that is later.
- A failure is shrunk and kept in the test's directory.
- `FUZZ_CASE=<property>:<case>` checks the one input a report names;
  a run that passes with no property of that name fails, and says
  which properties it ran. Its verdicts never stand: every selected
  test runs. `FUZZ_SEED=<seed> FUZZ_ITERS=<iteration>` reruns the way to it.
- Draw a collection's elements with [`Fuzz.more`], not a count drawn
  first. Shrinking can then cut any one element.
- A check calls [`Fuzz.label`] for what an input reached. A property
  `requires` the labels it exists to exercise, so a generator whose
  inputs all stop at the first refusal fails. It `shares` the least
  share of drawn inputs that must reach a label, set well under what a
  run reaches. Neither is held when `FUZZ_ITERS` is below 64.
- A property of code that allocates gives `starved`: the module's own
  work on an input, returning what it found as lines of text. On the
  checked core, after `check` holds for an input, `run` runs it once
  whole, then again with an allocation refused: either that one alone
  or every one after it. A drawn input is refused at a point drawn from
  its case, a corpus input at 16 points spread over its allocations.
  The paths that handle a refused allocation run under the sanitizer.
  The starved run must return what the whole one did, but that a line
  may say memory ran out, and `check` must hold again after it. Other
  cores skip it.
- CI runs that gate a merge set `FUZZ_ITERS=0` and draw nothing. The
  weekly `fuzz.yml` runs `cosmic test --fuzz-deep` on the checked core
  with a seed of its own. A failure is a red run whose summary lists it.
- A second job of `fuzz.yml` runs the properties that reach the core's C
  on a checked core that also has AddressSanitizer. It stops at a read or a
  write past a block, or of a freed one. Draw some inputs longer than
  100 bytes: the wide loops of the core's C read 32 or 64 at a time, some
  only after the first 16, and a short input does not enter them. To have that
  core on Ubuntu 24.04 (x86_64), run
  `sudo sh .github/scripts/address-sanitizer.sh`, then
  `bin/zig build sanitized -Daddress-sanitizer=/usr/lib/llvm-18/lib/clang/18/lib/linux/libclang_rt.asan-x86_64.a`,
  then the build directory's `sanitized/bin/cosmic test --fuzz-deep` with
  the tests to fuzz and `COSMIC_TEST_SANDBOX=0`, since a sandboxed worker
  has no glibc to load. A test that compares the standard error of a program
  that starts a child fails on it: the runtime writes a warning there.
  The next `bin/zig build sanitized` puts the plain checked core back.
- Once a failure is fixed, keep its input in
  `testdata/fuzz/<property>/` as the report says. `run` checks that
  corpus before it draws.
- [`Fuzz.inputs`] gives another body of the file a property's inputs:
  its corpus, in name order, then the first `n` inputs a run draws. A
  bench uses them, so a kept failure is a bench input as well as a test.

## a change to the checker's verdicts

A change to the type checker must move no verdict, or must move only the
ones it says. Two kinds of test hold such a change to that:

- the tests of each rule (`lang/check_*_test.tl`), which name a program
  and the code it gets.
- the checker's fuzz properties ([`lang/check_flow_fuzz_test.tl`],
  [`lang/check_total_fuzz_test.tl`], [`lang/check_assigned_fuzz_test.tl`]).
  They run the checker on drawn programs and on the corpora in
  `testdata/fuzz/checker-*`.

The tree alone is weak evidence for a change to narrowing. The tree's own
code is written to pass. A checker that narrowed less or more leaves most
of its lines as they are. The fuzz properties carry that sensitivity,
so a narrowing change runs them with a larger `FUZZ_ITERS` as well as
reading the tree's markers.

## a test's files, output and time

### temporary files

Each test has a scratch directory, `<scratch>`. The test function
receives `<scratch>/tmp`, a link to the fresh, empty, writable directory
`<scratch>/real`. The worker's `TMPDIR` is `<scratch>` itself, so
[`Fs.mkdtemp`] and every process the test starts make their temporary files
there, as siblings of `tmp` (`<scratch>/xXXXX`), not inside it. After a
pass the runner removes the whole scratch directory, `tmp` and those
siblings with it. Sandboxed, `<scratch>` is a tmpfs of the worker's own
and is gone after a failure too. The exception is a module that declares
what gives its worker a directory of the host instead: `system`, `tool`,
`noexec`, a host cache, a directory to read. There, and unsandboxed
(`COSMIC_TEST_SANDBOX=0`), a failing test's scratch directory is kept, and
its failure says where. A sandboxed test has no write grant anywhere
else.

### a cache of the code under test

A sandboxed test reads only its grants and writes only its scratch. The
code under test may keep a cache outside them, such as a directory under
`out/` of the project. That cache is not there in the worker. Each test
finds it missing, cannot keep what it would write there, and never hits
it. This is by design. A cache that could change a result would make a verdict turn on what its key does
not name. `caches` in [`Test.policy`] admits only `"zig"` and `"bootstrap"`,
whose contents are addressed by what they hold and never change a result, and
only for the tests of cosmic's own tree: later runs execute what those caches
hold, so a sandboxed test of any other project that asks for one fails.

Give the code a seam instead. Take the cache's path as a parameter or an
option, and have the test pass a directory under its `tmp`. Then the test
can fill the cache and read it back within itself. Or have the test run
the code with no cache.

```text
-- the module: where it keeps its cache is the caller's choice, nil for none
function Lookup.answer(key: string, cache_dir?: string): string

-- the test: a cache of its own, in its scratch
local function test_a_lookup_keeps_its_answer_in_the_cache(tmp: string)
  assert(Lookup.answer("a", tmp) == "A")
  assert(assert(Fs.read(tmp .. "/a")) == "A")
end
```

### one worker for a module's tests

Sandboxed, a module's tests share a worker where they can: the worker loads
the module once and runs each test in a copy of itself (a fork), one after
another. A module's tests are dealt to as many workers as may run at once
(`--jobs`), so they still run beside each other. A module of no more tests
than that has a worker for each. A run of more modules than that has other
modules' tests to run beside them, so there a worker is given at least
eight tests, where its module has them. The run says how many tests ran
so:

```text
test: forks: 5557 tests ran in copies of 1123 workers, 0 of which retired early
```

Each test keeps what a worker of its own gave it:

- a process of its own. A test that exits, crashes or hangs fails by itself.
  Its worker's sandbox ends with it, and the module's other tests run in
  another worker.
- the module as it loaded, and nothing an earlier test did to it: a copy is
  made from the worker, which runs no test itself.
- its directory empty, and `TMPDIR` holding nothing an earlier test made.
  A worker goes on to the next test only after one that passed and left no
  process running. It then removes all the test made where it can write,
  in its directory and beside it. That is the sandbox's `/tmp`, or its
  scratch directory where that is the host's. It gives each directory that
  was there the mode and the times it had. The time a file of the host's
  that no test can write was last read is not put back: every worker's
  reading moves it. The worker retires, and its sandbox ends as a
  worker's does:

  - where it cannot put a thing back,
  - where a file that was there before the test has changed,
  - after any test that did not pass.
- its own output: what the load printed, then what the test printed, as it
  printed it, so a test that hangs is shown with what it had said.
- its own deadline, from when its copy was made.
- the descriptors a worker of its own has, by the same numbers.
- where its worker's scratch directory is the host's (a module that declares
  `system`, `tool`, a host cache or a directory to read), a failing test's
  directory kept, as a worker of its own leaves it. That test is the last
  one the worker runs. Such a worker empties no directory before the
  runner has passed its test. The runner may fail a test the worker saw
  pass (a test that made no call to `assert`, in a held run).
- no way to its worker: a copy is held to signalling itself and what it
  starts, so `kill(-1)` reaches what it reached in a worker of its own.

A worker forks only where every test can be given that:

- a sandbox holds the worker. So all it can write is the sandbox's `/tmp`,
  or its scratch directory alone where that is the host's. The worker puts
  that back between tests. A host cache a module declares is every worker's
  as it is, and is left so.
- the module does not declare `nests`, whose worker no Landlock ruleset holds.
- the kernel's Landlock scopes signals (ABI 6, Linux 6.12).
- the load left the worker as it was but for its memory: it started no
  process and left no descriptor open, no file written, no filter added and
  no signal's handling changed. A module whose load does one of these runs a
  worker for each test, and the run says so, naming the first and what its
  load left. So does one whose worker cannot tell: its `/proc` cannot be
  read, what its load printed could not be kept, or it is not alone in its
  pid namespace.

An unsandboxed run (macOS, `COSMIC_TEST_SANDBOX=0`) runs a worker for each
test.

What a test in a copy sees that one in a worker of its own does not:

- its process id is not 2, and its parent is its worker, not the namespace's
  init. A test does not assert a process id it did not ask for.
- what the module computed as it loaded (a clock reading, a random draw, its
  own process id) is the same for every test of the module that shares the
  worker. A test that needs a value of its own computes it in the test.
- the time the status of its directory, of `TMPDIR` and of `/tmp` last
  changed (`ctime`) is when the test before it was cleared away, not when
  its worker started.
- a module that declares `loopback` has one network for all the tests that
  share its worker. No socket of an earlier test is open, but a connection
  it closed may still be in TIME_WAIT. That can hold a port the kernel chose
  for an earlier client. So a test listens at port 0, or at a port below
  the ones the kernel chooses (32768 and up). It does not assert that the
  network has no other connection.

No key says whether a test ran in a copy, so a verdict earned in one stands
where a worker of the test's own would run it, and the other way.

### output

`cosmic test --quiet` prints one line for a run that passes, such as
`test: 3 tests passed`, with no figure that moves from run to run. Any
other run prints its whole report on stderr.

What a test prints is shown only when it fails, beneath its failure as
`  | ` lines: its last 4096 bytes, under a line that says so when there
were more. A run in which a passing test printed says how many of the
tests that ran did. It names the flag: `cosmic test --show-output` also
lists the output, whole, for a test that passed:

```text
test: PASS  suite.chatty_test test_prints_values
  | value=42
  | second line
```

Only a test that ran prints. A run that names the files of its tests, or
the tests (`cosmic test --show-output suite/chatty_test.tl`), runs them
whatever verdict stands. A run of the tree or of a directory does not: the
flag says how many stood and prints nothing for them, and `--all` runs
them.

A test that runs past its timeout fails, and on Linux the line beneath its
failure (`as it ran out:`) says where its processes waited: the kernel
function each waits in, read from `/proc/<pid>/wchan`, with what the common
ones mean (`wait_for_partner` is a FIFO opened with nothing at its other
end), or that it was running. A process the runner may not inspect says
only its state. The flag changes nothing a verdict is keyed or kept by. A run with it
stands on the verdicts of a run without it.

### time

Each test has 10 seconds, as in CI, or ten times `FUZZ_SECONDS` where that is set
and longer (the fuzz tests, below). A checked run (`--check-types`, or a run on
the checked core) gives each test 120 seconds, as CI's checked legs do: checks make
a test slower (the checked core about 3 times, a compile-heavy one 5 times). A module whose tests start this program
(`profiles = { "cosmic" }`, which gives it `lua`, or `tool`) has 30 seconds at
least: each start pays the program's startup. `--timeout <seconds>` or
`COSMIC_TEST_TIMEOUT` sets another for the run. The limit a test ran under is part of its key.
The time the runner is busy starting, recording and ending workers, or is not scheduled, is not
counted: it reads no worker then, and a report can be more than its pipe holds. In a busy run a
test that hangs is ended that much later.

The limits are a test's on a four-core x86-64 host. A slower host says how
many times slower it is with `COSMIC_TEST_SLOWDOWN` (a whole number, 1 by
default), and each test's limit, a module's own included, is that many times
longer there. CI's macOS and linux-aarch64 legs set it (`slowdowns` in
ci/orchestration.tl), so a test that takes 2 s here is not ended at 10 s on a
loaded runner, and a test that outgrows its limit still fails here first. A
`cosmic test` that a test starts is not given it: the test names the limits
it holds that run to.

A module whose tests legitimately run long, such as one that starts
`cosmic test` or builds a program, declares a longer limit for itself:

```text
Test.policy {
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  timeout = 120,
}
```

`timeout` is whole seconds, 1 to 3600. It lengthens the run's limit and
never shortens it. A module that names fewer seconds than the run gives
runs under the run's. Its key holds the limit it ran under, so a verdict
that stood under one limit does not stand under a longer one. A module's
`timeout` is not a way out of a slow test. A timeout is a failure to
investigate (below). A test that is slow by accident is made fast, not
given more time.

A run says where its time went on the line before its summary:

```text
test: time: building 1.2 s, keying 3.4 s, running 15.9 s (10.0 s in 562 tests, up to 4 at a time; the runner 4.1 s starting their workers and 1.3 s recording them), settling coverage and records 0.4 s
```

`building` is from the checkout's lock taken to the tree compiled: the
stage, the probe of whether workers can be sandboxed, and the compile.
`keying` is from there to the last test looked up: the tests chosen, each
one's key made and looked up, and the closure stores written for the keys.
`running` is from there to the last worker collected. Of that, the tests'
own time is what their workers reported, summed over the tests whose
worker this run collected. So it can exceed the stretch where several run
at once. A test that started no worker is in the summary's `ran` and not
here: its host lacks what it requires, or its start was refused. While
the runner starts one worker, which includes writing a sealed database it
has not written yet, or records one, it starts and collects no other.
`up to 4 at a time` is the limit (`--jobs`, by default one more than the
processors), not how many ran at once.
`settling` is the coverage and the records kept. The `runs` table holds
each test's own time ([measuring](guides/measuring.md)).

### waits

A test of a timeout, a retry or a timer holds the clock, so that it does
not wait. [`Testing.hold`] of [`cosmic.clock.testing`] holds it to the end
of the block:

```text
local Testing = require("cosmic.clock.testing")

local function test_a_quiet_peer_times_out()
  local time <close> = Testing.hold()
  local got, why = client:read()
  assert(got == nil and why.kind == "timeout")
  assert(time:passed() == Clock.seconds(30))
end
```

The clock stands still while code runs, and goes to the nearest deadline
once every task waits. So a slow host makes no timeout early, and the test
can name the exact time that passed. To let time pass, call [`Clock.sleep`].
A wait on a descriptor outside a task ends on a whole millisecond, as it
does on the host's clock.

Take the hold before [`Poll.run`]. It raises in a run, since the tasks
would go on past the hold with deadlines of the held clock.

The held clock reaches what waits through [`cosmic.clock`] and
[`cosmic.poll`]. Some waits need the host's clock:

- A child process, or a task that waits on a request of [`cosmic.http`].
  The clock runs at the host's speed meanwhile, so the test is right and
  saves no time.
- A program that is not a child of the test, and a name server that does
  not answer. The clock can pass a deadline before the answer, so do not
  hold it there.
- A wait that holds the whole thread in C: SQLite's lock wait outside a
  task. It takes real time, and the held clock does not count it.
- Work that never stops. No time passes until every task waits.

A test moved to a held clock can stop catching its bug. Break the code it
guards, and see it fail.

### failures

`runs` holds only each test's latest run, so a rerun that passes replaces
a failure. The `failures` table of `build.db` keeps each failure a run
recorded, with its message and key, the newest 10 of each test. A
failure whose key is the key of a later pass is a flake: the same inputs
gave both. A failure with another key may be a flake too, since the key
also moves with an edit, the host, the toolchain, the harness and the
checkout path of an unsandboxed run ([verdicts](#verdicts-and-when-a-test-reruns)). A test
with no key (it reaches a network beyond loopback) records an empty
key, which tells nothing:

```text
cosmic sql --build "SELECT f.path, f.test, f.message FROM failures f
  JOIN runs r USING (path, test) WHERE r.passed = 1 AND f.key = r.key
  AND f.key <> '' ORDER BY f.ran_at_ns DESC"
```

A run that ends in an error or is cancelled keeps no failure, as it
keeps no `runs` row. A module the compiler refuses has no test that ran,
so it has no row either.

### coverage

A run records the lines the tests reached in the `coverage` table of
the build directory's `build.db`. A run after which nothing changed records none:
the newest rows are its own. Each line has a row of `ran_at_ns` (when
the run that recorded it started), `path` (the module's name), `line` and `hit`. Query
the latest run with `cosmic sql --build`:

```text
cosmic sql --build "SELECT path, count(*) AS lines, sum(hit > 0) AS hit
  FROM coverage WHERE ran_at_ns = (SELECT max(ran_at_ns) FROM coverage)
  GROUP BY path ORDER BY hit * 1.0 / lines LIMIT 10"
```

`hits_by_test` holds the lines each test reached. Each module's lines
are beside the text they are numbered in. A run of adjacent lines is
written as its first line, a `+`, and the count of lines after it: `5+3`
is lines 5 to 8. A module a pure store imported
is the exception. For it the row holds the numbers of the instructions it
ran, each past 2^24 ([`internal.build.lua_tail`]'s `ordinal_base`). They are beside
a prefix of the digest of its bytecode stripped. A row taken from another
checkout's verdict begins with the line `lines as distances`. Each of its
numbers after a module's first is the distance from the one before. The run's own `test: coverage`
line is informational and never a failure.

A sandboxed test given the pure store ([the pure store](#the-pure-store))
reaches the lines of the modules it imports as an unsandboxed one does. Their
bytecode carries no line, so a comment moves no key. The core counts each
instruction of such a function as it is about to run, by its number in the
chunk. core/coverage.c does the counting, told by Lua through
`patch/lua/`'s instruction coverage. The core counts after an instruction budget
has had its turn, so an instruction a budget stops before is not counted.
The runner places each instruction at the line this run's text has it on
([`internal.build.lua_tail`]'s `instruction_lines`).

Its row keeps the instructions' numbers, not those lines. The row names
them by the module's bytecode stripped, not by its text. So a comment
above them later lets the verdict stand, since the key holds that
bytecode. A run that stands on the row places each number at the line its
own text has that instruction on. That is exact while the verdict stands.
The numbers it cannot place are dropped, and the figure says it is
partial and why. A tool older than these rows reads a row's numbers as
lines alone. It finds the row names another text than the module's, and
drops it the same way. So it never credits an instruction's number as a
line. An instruction the runner cannot place is an error of the run, never
a line of another text. No verdict of a test that reached it is kept. So
no later run stands on a row that lacks its lines.

## other hazards

- Every test's directory is at a path padded to macOS's length
  (`scratch_length` in [`internal.build.test_sandbox`]). A bound on a path's
  length is met on every leg.
- The directory's name holds a `-`. Escape a path before putting it in
  a Lua pattern: `(path:gsub("%p", "%%%0"))`.
- A worker that writes to `/tmp` itself, past its `TMPDIR`, writes to a
  `/tmp` of the sandbox's own. It is gone with the worker, and no later
  test meets it ([one worker for a module's tests](#one-worker-for-a-modules-tests)).
- A timeout is a failure to investigate. Report it apart from an
  assertion failure. Inspect the elapsed time and the slow work first.
  Do not raise the limit silently.
- Make a failure happen for real rather than stub a library function.
  A test that replaces a function on a module's table (`Sqlite.run`, say)
  stops reaching the code once the API becomes methods (`db:run`), and
  the stub needs a `field_fixed` marker, which the ceilings refuse. A
  real condition holds: a temporary trigger that raises, a reader that
  holds the WAL, `db:limit("attached", 0)`.
- The ceilings refuse a new marker even in a new test. A test that
  needs a table of mixed keys writes one helper that makes it, held by
  one marker, and passes it to generic functions:
  `local function f<K is Key, V>(t: {K: V})`. It sorts `string |
  integer` keys with a typed comparator, not a bare `table.sort`
  (cosmic/json_fuzz_test.tl's `any_table`, `same_layout` and
  `sorted_keys`).
- A test holds a process it starts by a policy ([`Child.Options`]'s
  `policy`), as a program does. A policy with `isolate` "file" needs a
  user namespace and a procfs of its own pid namespace
  ([`confine.userns_available`], [`confine.own_proc_given`]). On a host
  that lacks either, the start fails; it never runs the process unheld.
  So a module that starts one declares `{ calls = "nest" }`, and
  `requires` "nest" or skips.

## benchmarking a full run

To time full test execution, delete only the rows of the `verdicts`
table in the build directory's `build.db`, and run with
`COSMIC_VERDICT_CACHE=0`. Keep the staged database. Report the `ran`
and `stood` counts with the elapsed time. [`doc/performance.md`] covers
the benches of the tool itself.

`bin/cosmic cache` prints the paths of the databases.

## changing the harness

Most authors skip this section. It is for a change to the code that
runs, sandboxes or keys tests, and it asks nothing of them.

Every verdict key holds a digest of the harness's code, beside `epoch`
in [`internal.build.harness_epoch`]. The digest (`harness` in [`internal/build/test_key.tl`])
is taken over each harness module's bytecode with its debug information
stripped, computed once per run. An edit to the harness that changes
what it does (a constant, an instruction, a function's shape) therefore
runs every test again with nothing recorded by hand. A comment, a blank
line, a moved line or a renamed local changes none of it and runs
nothing again. A compiler change that emits other bytecode for the
harness moves it as an edit does.

The harness is what every worker loads, the sandbox's maker, and the
code that makes a key, looks a verdict up or keeps one:
[`internal/build/test_key.tl`] and [`internal/build/stamp.tl`], each of which it holds
alone, and the closure of [`internal/build/declared_key.tl`] and the shared verdicts.
[`internal.build.harness_epoch_test`] holds that set to everything a worker runs
and to the standard-library modules `library` in
[`internal.build.harness_epoch`] names. The runner around it,
[`internal/build/test.tl`], with its parts ([`internal.build.test_selection`],
[`internal.build.test_hits`], [`internal.build.test_coverage`]), and the types they
share, [`internal/build/test_state.tl`], are not held: an edit to one of them (a
progress line, the coverage, the summary) moves no digest. Where a part of the runner could be either, it is in
[`internal/build/test_key.tl`].

The hooks of a checked run (`install_checks`, the hooks it defines, what
they record) are the code of [`internal.build.test_worker`], a harness module. So
an edit to them moves every key, the ordinary suites' too.

`epoch` stays as a lever for a change the modules' code does not show:
the host or the toolchain a verdict stands on, or verdicts cached wrongly
under the keys as they were. Bump it in that edit: set it to `""`, and
[`internal.build.harness_epoch_test`] prints a fresh value. On a merge conflict in
`epoch`, keep neither side and do the same. Two bumps conflict on that line by
design.

A train that finds the change's keys moved runs those tests,
and the shared verdict cache has no entry under them.

Other rules:

- A held run fails instead of falling back. Hold a run with
  `COSMIC_TEST_SANDBOX=1` or `COSMIC_CI_REQUIRE_SANDBOX=1`. CI's Linux legs hold theirs.
- Never set `COSMIC_TEST_HARNESS_EPOCH`, `COSMIC_TEST_HARNESS_SALT` or
  `COSMIC_TEST_PLATFORM=other` to run a suite. They are for the runner's own tests
  ([`internal.build.sandboxed_verdicts_test`]). The one exception is a pull
  request's run of its changed tests as macOS runs them, which sets the last
  so that a module that requires what only Linux has is n/a there.
- A tool's database carries, as stamps, the identities a run keys by that
  are functions of the tool's own rows ([`internal.build.stamps`]).
  `COSMIC_STAMPS=0` has a run work them out instead, and reach the same
  keys ([`internal.build.sandboxed_verdicts_test`] holds it to that). It is never
  needed to run a suite. A sealed worker reads the runner's stamps of the
  code it carries whatever it says ([`test_key.sealed_stamps`]), as a
  worker does not see the runner's environment.
- Harness modules reach the host through raw bindings and the
  standard-library modules `library` in [`internal.build.harness_epoch`] names,
  each with its reason. [`internal.build.harness_epoch_test`] holds them to it.
- What else of the tree the runner calls, such as the sandbox probe
  ([`internal.build.test_sandbox_probe`]), must fail loudly and never pass.
- The compilers a test starts ([`internal.build.c`]) are held by the
  worker's sandbox, and by a policy of their own in an unsandboxed run on
  Linux.
- [`internal.build.confine`]'s `sandbox_platform` is for the probe of the host
  alone. `bin/cosmic check .` fails a use elsewhere.
- A root confines only two deep, so a root runner runs each sandboxed
  worker as a user of its own. Where the kernel refuses a sandbox that
  deep, those tests call [`Test.skip`].

[`.github/scripts/root-tests.sh`]: ../.github/scripts/root-tests.sh
[`bin/cosmic`]: ../bin/cosmic
[`bin/zig`]: ../bin/zig
[`Check.Checked.narrowed`]: ../lang/check/init.tl
[`Child.Options`]: ../cosmic/child/init.tl
[`ci/capabilities.json`]: ../ci/capabilities.json
[`ci/changed_tests.tl`]: ../ci/changed_tests.tl
[`Clock.sleep`]: ../cosmic/clock.tl
[`confine.own_proc_given`]: ../internal/build/confine.tl
[`confine.userns_available`]: ../internal/build/confine.tl
[`cosmic.bench`]: ../cosmic/bench.tl
[`cosmic.clock.testing`]: ../cosmic/clock/testing.tl
[`cosmic.clock`]: ../cosmic/clock.tl
[`cosmic.doc`]: ../cosmic/doc/init.tl
[`cosmic.fake.steps`]: ../cosmic/fake/steps.tl
[`cosmic.fake`]: ../cosmic/fake/init.tl
[`cosmic.flags.testing`]: ../cosmic/flags/testing.tl
[`cosmic.flags`]: ../cosmic/flags.tl
[`cosmic.fuzz`]: ../cosmic/fuzz.tl
[`cosmic.http`]: ../cosmic/http/init.tl
[`cosmic.layout`]: ../cosmic/layout.tl
[`cosmic.poll`]: ../cosmic/poll.tl
[`cosmic.sandbox`]: ../cosmic/sandbox/init.tl
[`cosmic.store`]: ../cosmic/store.tl
[`cosmic.template`]: ../cosmic/template/init.tl
[`cosmic.test`]: ../cosmic/test.tl
[`cosmic.time`]: ../cosmic/time.tl
[`cosmic.vector`]: ../cosmic/vector.tl
[`cosmic/store_seal_test.tl`]: ../cosmic/store_seal_test.tl
[`cosmic/time_example.tl`]: ../cosmic/time_example.tl
[`Coverage.native_functions`]: ../cosmic/coverage.tl
[`declared_key.dispatched`]: ../internal/build/declared_key.tl
[`declared_key.host_cpu`]: ../internal/build/declared_key.tl
[`declared_key.host_split`]: ../internal/build/declared_key.tl
[`doc/performance.md`]: performance.md
[`FactWraps.once`]: ../lang/fact_wraps.tl
[`Fake.given`]: ../cosmic/fake/init.tl
[`Fake.place`]: ../cosmic/fake/init.tl
[`Fake.reply`]: ../cosmic/fake/init.tl
[`Fs.data_dir`]: ../cosmic/fs.tl
[`Fs.mkdtemp`]: ../cosmic/fs.tl
[`Fs.program_cache_dir`]: ../cosmic/fs.tl
[`Fuzz.inputs`]: ../cosmic/fuzz.tl
[`Fuzz.label`]: ../cosmic/fuzz.tl
[`Fuzz.more`]: ../cosmic/fuzz.tl
[`Fuzz.target`]: ../cosmic/fuzz.tl
[`Fuzz.targets`]: ../cosmic/fuzz.tl
[`importer.checked_tool`]: ../internal/build/importer.tl
[`internal.build.c`]: ../internal/build/c/init.tl
[`internal.build.checked_reach`]: ../internal/build/checked_reach.tl
[`internal.build.checker_declarations`]: ../internal/build/checker_declarations.tl
[`internal.build.closure_store`]: ../internal/build/closure_store.tl
[`internal.build.code_walk`]: ../internal/build/code_walk.tl
[`internal.build.compile_grammar`]: ../internal/build/compile_grammar.tl
[`internal.build.confine`]: ../internal/build/confine.tl
[`internal.build.example_checks`]: ../internal/build/example_checks.tl
[`internal.build.harness_epoch_test`]: ../internal/build/harness_epoch_test.tl
[`internal.build.harness_epoch`]: ../internal/build/harness_epoch.tl
[`internal.build.host_names`]: ../internal/build/host_names.tl
[`internal.build.lua_tail`]: ../internal/build/lua_tail.tl
[`internal.build.paths`]: ../internal/build/paths.tl
[`internal.build.pipeline`]: ../internal/build/pipeline.tl
[`internal.build.reads.all`]: ../internal/build/reads/all.tl
[`internal.build.reads.analyzer`]: ../internal/build/reads/analyzer.tl
[`internal.build.reads.links`]: ../internal/build/reads/links.tl
[`internal.build.reads.pipeline`]: ../internal/build/reads/pipeline.tl
[`internal.build.rebuild`]: ../internal/build/rebuild.tl
[`internal.build.sandboxed_verdicts_test`]: ../internal/build/sandboxed_verdicts_test.tl
[`internal.build.stamps`]: ../internal/build/stamps.tl
[`internal.build.standard_text`]: ../internal/build/standard_text.tl
[`internal.build.test_child`]: ../internal/build/test_child.tl
[`internal.build.test_coverage`]: ../internal/build/test_coverage.tl
[`internal.build.test_hits`]: ../internal/build/test_hits.tl
[`internal.build.test_returns`]: ../internal/build/test_returns.tl
[`internal.build.test_sandbox_probe`]: ../internal/build/test_sandbox_probe.tl
[`internal.build.test_sandbox`]: ../internal/build/test_sandbox.tl
[`internal.build.test_selection`]: ../internal/build/test_selection.tl
[`internal.build.test_worker`]: ../internal/build/test_worker.tl
[`internal.build.tree_checks`]: ../internal/build/tree_checks/init.tl
[`internal.cosmic.symbols`]: ../internal/cosmic/symbols.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/build/dispatch_sites.tl`]: ../internal/build/dispatch_sites.tl
[`internal/build/dispatched_features_test.tl`]: ../internal/build/dispatched_features_test.tl
[`internal/build/fact_hook_tool_test.tl`]: ../internal/build/fact_hook_tool_test.tl
[`internal/build/fix/format_speed_test.tl`]: ../internal/build/fix/format_speed_test.tl
[`internal/build/harness_epoch_test.tl`]: ../internal/build/harness_epoch_test.tl
[`internal/build/rebuild_lock_tool_test.tl`]: ../internal/build/rebuild_lock_tool_test.tl
[`internal/build/stamp.tl`]: ../internal/build/stamp.tl
[`internal/build/test.tl`]: ../internal/build/test.tl
[`internal/build/test_key.tl`]: ../internal/build/test_key.tl
[`internal/build/test_state.tl`]: ../internal/build/test_state.tl
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`Json.diff`]: ../cosmic/json.tl
[`lang.boundary_checks`]: ../lang/boundary_checks.tl
[`lang.check_programs`]: ../lang/check_programs.tl
[`lang.codegen`]: ../lang/codegen.tl
[`lang.fact_wraps`]: ../lang/fact_wraps.tl
[`lang.speed`]: ../lang/speed.tl
[`lang/check_assigned_fuzz_test.tl`]: ../lang/check_assigned_fuzz_test.tl
[`lang/check_flow_fuzz_test.tl`]: ../lang/check_flow_fuzz_test.tl
[`lang/check_total_fuzz_test.tl`]: ../lang/check_total_fuzz_test.tl
[`Poll.run`]: ../cosmic/poll.tl
[`Proc.relaunch`]: ../cosmic/proc.tl
[`results.test_times`]: ../internal/build/results.tl
[`Store.withheld`]: ../cosmic/store.tl
[`sys.cpu_features`]: ../core/syscalls.h
[`Test.cosmic`]: ../cosmic/test.tl
[`Test.environment`]: ../cosmic/test.tl
[`Test.mode`]: ../cosmic/test.tl
[`Test.passed_unchecked`]: ../cosmic/test.tl
[`Test.policy`]: ../cosmic/test.tl
[`Test.relaunch`]: ../cosmic/test.tl
[`Test.skip`]: ../cosmic/test.tl
[`test_key.sealed_stamps`]: ../internal/build/test_key.tl
[`Testing.capture`]: ../cosmic/flags/testing.tl
[`Testing.check`]: ../cosmic/flags/testing.tl
[`Testing.hold`]: ../cosmic/clock/testing.tl
