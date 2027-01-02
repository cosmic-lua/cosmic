# testing

How to write a test for cosmic and how `cosmic test` decides to run it.
The authoritative detail lives in the modules this doc links. This doc
gives the rules an author acts on.

## exit status

`cosmic test` exits 0 when every test passes and 1 when a test fails. It
exits 4 when the tree, or a module a named run needs, does not compile
(a run that gives a test's name alone needs the whole tree):

- the checker refused a module,
- a file does not parse, or
- the modules require each other in a cycle.

The status is still 4 even if tests also fail. This lets a script
testing a changed tree (a mutation run) distinguish a change the checker
refused from one a test caught. A refusal in a module that a named run
does not need leaves the run at 0 or 1. With no failed test and no
refused module, a failure to read, stage or write exits 5.
`cosmic build`, a file run, `-e` and `--standalone` exit 4 for the same
reason. A program that returns 4 itself looks the same.
`cosmic help exit` lists every status.

## where tests live

A test is a top-level `local function test_*` in a `*_test.tl` file
([`cosmic.layout`]). Do not add a top-level `return` to a test file.

Write small regression cases that fail for the reported bug. Do not pin
incidental implementation.

Run the tests for what you changed with `bin/cosmic test <files>`. This
takes a few seconds to half a minute. Run the full suite,
`timeout 2700 bin/cosmic test`, before pushing. Most tests stand
(below), so the suite takes about half a minute when nothing has
changed, and about 8 minutes in a fresh worktree where few verdicts
stand. A run longer than ten seconds prints `test: running n/m tests` as
it goes.

`bin/cosmic test test_words` (or `words`) runs the tests with that name
in any file, if no module or path has that name. It exits 4 if any file
in the tree does not compile, because that file may contain a test of
that name. `bin/cosmic test --list [selector...]` prints the selected
tests, one `<file>:<name>` per line, and runs none.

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

- A plain `cosmic test` calls each bench once, with `b.n` set to 1, as a
  test. A bench fails when it raises and keeps a verdict like a test. It
  needs no `assert`: its check is that its body runs.
- `cosmic test --bench [selector...]` runs only the benches that the
  selectors match, regardless of any saved verdict, one worker at a
  time. Each bench runs once as a test. Then, with coverage off, `b.n`
  grows until one call takes `--target-ms` (50). That call is the first
  of the `--rounds` (6) timed calls at that size. The command prints the
  fastest and median ns per operation for each bench. With `--json`, it
  prints one JSON object per bench on stdout and sends all other output
  to stderr:
  `cosmic test --bench --json | cosmic json --lines '$.name'`.
- `cosmic test` refuses `--rounds`, `--target-ms`, and `--json` without
  `--bench`, and refuses `--bench` when its selectors match no bench.
- `cosmic test --bench --against <old> [file or directory...]` compares
  two sides. They alternate for `--rounds` rounds (20, at least 6). Each
  bench gets both bests, the paired ratio, its 95% band, and a verdict:
  faster, slower, or the same. The old side must support `--bench`. The
  run fails before timing begins if either side times no benches, times
  no bench in a named file that has one, or lacks a bench that the other
  side has. `<old>` is one of these:
  - A commit of the checkout's repository (`main`, `HEAD~3`) or a
    checkout of cosmic. A commit is written into `against/` in the build
    directory once per commit. Each side runs in its own checkout with
    its own tool, so a test file is checked by its own tree's rules and
    uses its own tree's standard library. This is how cosmic's own tree
    compares. The old checkout's first run boots its tool, which takes a
    few minutes if its C is new. Both a commit and a checkout must
    contain [`bin/cosmic`].
  - A binary, for a project. Each binary runs its own copy of the chosen
    test files outside the checkout, so each uses its own built-in
    standard library. In cosmic's own tree, a binary is refused because
    a copy of a tree test file is checked as a project file. The new
    side is the cosmic binary running the command. To time another, run
    that one.
- Ctrl-C or SIGTERM during `--against` stops the running child process,
  removes the copied files of a binary comparison, and exits with that
  signal. The next comparison rewrites any commit checkout that was only
  partly written. The pass that prunes build directories removes any
  commit checkout (and its build directory) that was not used for thirty
  days or whose write did not finish.
- A bench that needs a fixture declares it with [`Test.policy`], as a
  test does. Put a costly fixture in the body before `b.reset()`, not at
  the file's top level, where every test of the file would pay for it.
- `b.dir` is an empty directory. Each timed batch gets a new, empty one,
  so a bench that writes files starts each batch from nothing.
- A helper whose name starts with `bench_` is treated as a bench. Name
  it differently (`sample_repo`, not `bench_repo`).
- A bench beside a `fuzz_*` property can time the module on the same
  inputs as the property. [`Fuzz.inputs`] returns its corpus and the
  first `n` inputs a run draws from the same seed.

doc/decisions/0002-one-companion-one-runner.md says why a bench is a
function of a test file.

## verdicts and when a test reruns

Each test has a key. The key is made of what the test declares: its
import closure, its [`Test.policy`], their contents, the core, and the
host. A test whose key has a passing verdict stands and does not run
again.

Checkouts on Linux share passing verdicts through
`~/.cache/cosmic/verdicts/verdicts.db`. The shared key does not hold the
tree's location. A fresh worktree runs only what no checkout has run on
the same content and core. A test that failed in this checkout never
stands on another checkout's pass.

- `--all` (`COSMIC_TEST_ALL=1`) runs every test regardless of any saved
  verdict in this checkout or another. Use it to rerun a test that
  passed.
- `--no-shared` (`COSMIC_TEST_NO_SHARED=1`) ignores shared verdicts.
  `COSMIC_TEST_NO_SHARED=unsandboxed` ignores and does not share
  verdicts only when no worker is sandboxed.
- `COSMIC_TEST_ON_CHECKED=0` keeps a run off the checked core (see
  `checked` below). `--mutate` sets it for the runs it starts.
- Cosmic has one checker. [`internal.build.pipeline`] reads the tree,
  checks it against its markers, and writes the Lua.

  A project outside cosmic's own tree has no markers, so every error
  fails the check. Its globals are the standard library declarations
  that the tool carries ([`lang.checker_declarations`]). The
  checker refuses forms from the old grammar with its own message and
  fix.

  The checker also builds standalone runs (`cosmic --standalone`,
  `cosmic sandbox`) and file runs (`cosmic <file>`). `cosmic build`
  compiles the project with the same checker. A refused module does not
  block programs (`cmd/<name>/`) whose own requires compile. The same
  holds for a refused test file and for a module that breaks a position
  rule (a private module imported from outside its directory). Those
  programs are still written. The build lists the refused files and the
  held-out programs, and exits with status 4. Any module that requires a
  refused module is also refused, so any program that depends on it is
  held out.

  A `global` in a module fails only that module. Three errors stop the
  whole tree: a `global` in a declaration file, an import cycle, and an
  unreadable source file. When any of those occurs, no program is
  written, every program's executable is removed, and the exit status is 4.

  If an earlier build left an executable for a program that was not
  written (because it was refused or its build failed), the build
  removes that executable from the build directory and reports it. With
  `-o`, it also removes the copy from the `-o` directory, but only if a
  build of this tree wrote that copy and it has not changed since. A
  manifest beside `cosmic.db` lists those copies. `-o` never removes a
  user's file, and a build without `-o` leaves any earlier `dist/<name>`
  alone.

  An environment failure (no portable core, or a build directory that
  cannot be created) removes no executables on its own. However, a
  program refused in the same run already has its executable removed
  before that failure is found. A failure to read, stage, or write exits
  with status 5. It outranks any refusal, though the refusal is still
  reported.

  A template compiles to Teal in cosmic's grammar ([`cosmic.template`]'s
  `Options`). `cosmic check` compiles doc examples as standalone files
  ([`internal.build.example_checks`]). `cosmic sandbox --closure` reads
  a script's requires from its syntax tree. Project coverage counts the
  lines of the source text it read.

  `cosmic docs` and `cosmic uses` build the project before looking
  anything up ([`internal.build.rebuild`]), so they find symbols
  declared with `mut` or `name?: T`. A call counts as a use of a method
  when it goes through a value of:

  - a record nested in its module,
  - the record a module returns, or
  - a class or record declared at the top of a module's file.

  Reading a class method through the class (`Counter.add(c, 1)`) also
  counts as a use, recorded under the class's own name where the class
  defines the method. A value with no known type records no use.
  `cosmic sql` reads the rows written by that build. If the build
  refuses a module, the previous build remains intact and the lookup
  explains why. `docs` and `uses` refuse mistyped values just as `test`
  does.

  A module that the checker refuses or cannot read does not stop a test
  run. Neither that module nor any module requiring it runs tests, and
  each counts as a failure. A run that selects specific tests
  (`cosmic test one_test.tl`) fails only for refusals in the files it
  selects. A selected test module that requires a refused module is
  refused itself.

  One run reports every finding it soundly can. A module that requires a
  refused module is still checked, and its own findings are reported,
  provided the refused module parsed and its errors are in its bodies
  and not in any `return`. In that case, the requiring module reads the
  refused module's declarations as written. Any resulting finding
  depends on those declarations, and the refusal notes that fixing the
  refused module may resolve it if a declaration changes. If a stale
  tool cannot be rebuilt from cosmic's own tree, it leaves such modules
  unchecked and lists them. `cosmic check` checks them. A refused module
  also gets its error-slot rule violations for top-level statements that
  the checker typed whole. A file refused only for a `global` also gets
  the checker's findings as if `local` were in its place. A pool is
  refused with `--check-types`, which checks the facts alone (below).
  Past 8,000 bytes, refusals are summarized by count, and all of them
  are in the file that the run names ([`internal/build/findings.tl`]).
- `COSMIC_VERDICT_CACHE` sets an alternate cache file. Setting it to `0`
  disables the shared cache across checkouts and nothing more. Verdicts
  from this checkout, stored in `build.db`, still stand, so the variable
  does not rerun tests. Use `--all` to rerun them.

`--bail` (`COSMIC_TEST_BAIL=1`) stops starting new tests after the first
failure. Tests already running finish with their own verdicts. The run
reports every failure it met and fails. Tests that never start keep no
verdict, pass or fail, and the summary reports how many did not run.
Without `--bail`, the run executes every test.

`--deadline SECONDS` (`COSMIC_TEST_DEADLINE`) stops starting new tests
once that many seconds have passed since the run began. Like
`--timeout`, it accepts a fraction, such as 0.2. As with
`--bail`, tests already running finish and keep their verdicts, tests
that never start keep none, and the run fails while reporting how many
did not run. CI suites set a deadline below each suite's time limit
(internal/ci/orchestration.tl). That way, a push to main or a scheduled
run that runs out of time still keeps the verdicts it reached for the
next run.

A test must not depend on the tree's path. CI moves the checkout to a
path containing a space to catch tests that break under such a path.

### sandboxed and unsandboxed runs

Where the kernel supports sandboxing, each worker runs sandboxed. This
is the default on Linux. The worker gets what its module declares and
nothing else. A read it did not declare finds nothing, and the test
fails with its own error. That error is the signal to declare the read.

A sandboxed worker is not told where or how its run was started. It has
no PATH unless its module declares `env = { "PATH" }`. In that case,
PATH is /usr/local/sbin, /usr/local/bin, /usr/sbin, /usr/bin, /sbin and
/bin, which the profile `"system"` provides. COSMIC_AUTO_BOOT is `0` and
COSMIC_TEST_SANDBOX is unset. A verdict therefore stands for a run
started from another home or with another PATH. A test that needs a
different value for one of these variables sets it for the process it
starts.

Every worker, sandboxed or not, gets its own HOME: a `home` directory in
its scratch directory that nothing creates until a program writes there.
XDG_CACHE_HOME is unset, and XDG_DATA_HOME, XDG_CONFIG_HOME and
XDG_STATE_HOME are passed only when the module declares them. As a
result, [`Fs.data_dir`] and [`Fs.program_cache_dir`] land in the test's
own home, not the user's, and a verdict does not depend on the user's
home. A module that grants a host cache (`/cache/...`) keeps the
runner's HOME and XDG_CACHE_HOME to reach it.

Every worker, sandboxed or not, has `TZ=UTC` unless its module declares
`env = { "TZ" }`. With TZ unset, [`cosmic.time`] takes the host's zone
from /etc/localtime. An unsandboxed worker could read /etc/localtime
without its key recording it. A test of the host's zone declares TZ and
grants /etc/localtime, as [`cosmic/time_example.tl`] does.

When the kernel cannot sandbox workers (macOS, or a host without user
namespaces or Landlock), or when `COSMIC_TEST_SANDBOX=0` is set, workers
run unsandboxed. The run reports that it is unsandboxed and why. It
trusts the declaration. An undeclared read works, but a change to that
file does not change the key, so the verdict goes stale. Declare every
read anyway. A sandboxed run on another host enforces it.

A start that fails with no sign that the host refused it fails the run,
since cosmic may be at fault. This happens on a host whose root is an
initramfs or whose disk is full. Set `COSMIC_TEST_SANDBOX=0` on such a
host.

A container that masks parts of /proc (Docker without
`--security-opt systempaths=unconfined`) refuses a confined process its
own procfs. That start fails rather than show the host's /proc.

Unsandboxed verdicts are kept separate from sandboxed ones. Their key
also holds the tree's path. They are shared only through a file that
`COSMIC_VERDICT_CACHE` names.

A worker sees the tree at `/tree`. Only an unsandboxed run meets a moved
path.

## declaring inputs

A module declares what its tests read with one top-level
`Test.policy { ... }` ([`Test.policy`]). It accepts a subset of
[`cosmic.sandbox`]'s `Policy` fields: `profiles`, `grants` (paths, and
system calls such as `{ calls = "nest" }`), `env` and `loopback`. It
also accepts three test-only fields: `requires`, `cpu_features` and
`store_text` (described below and in "the pure store").

```text
local Test = require("cosmic.test")
Test.policy {
  grants = { { path = "testdata/", letters = "r" } },
  env = { "PATH" },
}
```

The rules:

- The call appears once, as a top-level statement with a table literal.
  A computed value or a call inside a function fails the build.
- A test module never requires another test module that calls `policy`.
- A grant of `"r"` on a path in the tree grants read access. On an
  absolute path, it grants read access to a host file. A grant on an
  absolute directory is refused; list the files instead. The key holds
  each file by its contents.
- A grant of `"rx"` on a path in the tree allows the tests to both read
  and run it (`{ path = "testdata/bin", letters = "rx" }`). A sandboxed
  worker runs no other path in the tree. A script started from a path
  granted only `"r"` is refused.
- `env` passes environment variables through. A test sees only the
  variables it declares. A sandboxed worker has a PATH only when its
  module declares it. In that case, PATH holds the system directories on
  every host, regardless of the runner's PATH (see "sandboxed and
  unsandboxed runs").
- A test that starts a host program grants it by its absolute path
  (`{ path = "/bin/sh", letters = "r" }`). The program comes with what
  it needs to start: its loader, its shared libraries, and a script's
  interpreter. The key holds each of those files by its contents and
  nothing else from the host. Grant any program it starts in turn, or
  any file it opens by name, the same way. A grant of a path that a host
  lacks gives nothing there, so grant a program at each path where hosts
  keep it (`/bin/sed` and `/usr/bin/sed`).
- The profile `"system"` gives /usr, /bin, /lib, /etc and the like. Its
  key holds every package the host has installed, so its verdict stands
  only on a host with the same packages. A test needs it only when it
  cannot list which programs it starts, such as a test that runs
  `cosmic sandbox --system`. A test that runs the `#!/bin/sh` launcher
  or [`bin/cosmic`] grants the programs those call. A test that only
  reads one or two system files lists them as absolute grants.
- The profile `"proc"` gives /proc, the kernel's process information, on
  Linux and nothing on macOS. A test that reads /proc declares
  `profiles = { "proc" }`, not a grant of /proc. On macOS, a grant of
  /proc names a path that does not exist.
- A grant of `"r"` on `/parent/<file>` reads a file beside the project
  root. It is for a project that lives in another's tree. The path
  consists of plain segments: none empty, `.`, or `..`, with no `$` and
  no trailing `/`. The test reads it at the path `Test.parent("<file>")`
  returns (`/tree-up/<file>` sandboxed, `<root>/../<file>` not). The key
  holds the relative path and the contents, never where the tree is. A
  file that the host lacks fails the module's tests.
- The harness refuses any field it has no key for, and the build fails
  with the field's name. These fields are refused:

  - a grant to write, to run a host path, or to connect to
    (`{ connect = "host:port" }`),
  - `isolate` and `limits`,
  - `setup` and its fields (`set_env`, `set_env_digests`, `tmp`, `user`,
    `group`, `database`, `mark`): the harness chooses what a worker's
    start sets up.

  [`Test.policy`]'s doc lists them.
- Narrow a test before declaring a large set.

The key holds no file times, inode, device, link count or owner. They
differ in every checkout. A test that needs them makes its own files in
its temporary directory and sets them.

### processor features

A verdict stands across hosts with different processors. A key holds the
host's kernel (the series of its release, and its Landlock ABI). It does
not hold the processor's features. As a result, CI runners on the same
image share verdicts and cache even when they run on different
processors. On those runners, the kernel is the same and only the VNNI
features differ, which only [`cosmic.vector`]'s kernel reads.

A module whose tests depend on the processor declares
`cpu_features = true` in its [`Test.policy`]
(`Test.policy { cpu_features = true }`). Its tests' keys then hold the
features that a core selects code by ([`declared_key.host_cpu`], listed
in [`declared_key.dispatched`]). A verdict from a host that lacks a
feature does not stand for a host that has it, nor the reverse. Policy
is static, so the key is computed before the test runs.

The harness requires `cpu_features` when the core itself selects code by
a processor feature. A run of cosmic's own tree checks which lines of
the core's C code each test ran ([`Coverage.native_functions`]). That
covers its worker, from the module's load through the test, and the
processes it started. core/vector.c selects some code by a feature: the
kernel compiled for VNNI, the lines that call the chosen kernel, and
`vector_kernel`, which names it. If a passing test ran a line of that
code and its module does not declare `cpu_features`, the test fails. The
failure names the function and the fix
([`internal/build/dispatch_sites.tl`], derived from the audit of
[`internal/build/dispatched_features_test.tl`]). A cached pass is not
checked again, because its key recorded the module's declaration when it
was earned. These are not checked:

- a core that observes no C of its own,
- a core that compiles no such code (aarch64),
- a project outside cosmic's tree, whose C is not there to read.

Entering a vendored library's dispatched code is not checked. That code
is AWS-LC's AES-NI, SHA-NI and Arm instructions, and Wuffs' vector
checksums. Those paths compute the same output as the portable ones, so
a test that hashes or compresses incidentally does not depend on the
processor. Requiring `cpu_features` for those paths would put half the
suite under a processor key. A module whose subject is such a routine
(the hash, compress and zip tests) declares the field anyway, so a bug
in one processor's path is caught on that processor.

A test that asserts on what [`sys.cpu_features`] returns has an outcome
that depends on the processor. The harness does not catch it. Every
`cosmic test` that a test starts calls [`sys.cpu_features`] to build its
key, so modules that do not depend on its result also run those lines.
Put such a test in its own module that declares `cpu_features`
(core/cpu_features_test.tl), not in a module that calls it only
incidentally.

### the import closure

The closure holds every module that the build finds through a literal
`require` name, anywhere in the module and in each module it requires.

- A test requires any tree module it reads by a literal name,
  `require("m")` or `pcall(require, "m")`, anywhere in the module. The
  compiler refuses a computed name. A type-only require of another
  module fails and names the module.
- The build does not follow a `local type` require in a non-test module,
  because Teal erases it. An edit to the module it names runs no test
  again.
- The build follows every require in a test module itself, including
  `local type` requires.
- A test that type-checks a snippet brings in the sources it needs with
  `local type _ = require(...)`.

## the program and the store

A sandboxed worker has the store of its closure alone. `require` refuses
a module of the tree outside the closure.

- To start this program, declare the profile `"cosmic"` with the grant
  `{ path = "o/bin", letters = "rx" }` beside it (`tool`). That grants
  the program and nothing else.
- To run only a Teal chunk in the program (`-e`), declare the profile
  `"cosmic"` alone (`lua`). `-e` checks its chunk as it checks a file,
  so the chunk is Teal. It can require `cosmic.*` modules and the tool's
  own modules, typed from their sources, but only modules in the test
  module's closure exist in the store its children run. If the chunk
  requires any other module, the checker refuses it and names the
  module. The key holds the closure and the checker `-e` runs, not the
  whole program. The build refuses `lua` beside the profile `"system"`,
  the `o/cosmic.db` store grant, or a `/cache/` grant. A host program,
  or a cosmic binary in a cache, could otherwise start the program
  without controlling what it loads. To run the program itself, declare
  the `o/bin` grant beside the profile instead.
- A chunk is Teal and cannot reach what a test module reaches by a cast
  (the C bindings' raw tables) or by changing a library's table. Code
  that must run in a process of the program for that reason goes in the
  test module. Register it with [`internal.build.test_child`] at the
  module's top level. Start it with
  `test_child.words(tmp, "<the module>", "<name>", args)` as the words
  after the program. That helper writes the chunk for it.
- A test that starts cosmic's core past the launcher uses
  [`Test.cosmic`] and needs no `"system"` profile. Build a child's
  environment from [`Test.environment`] only where the test means to
  choose it. A project's own tests start the program the same way. A
  test about the start itself (its core, artifact or database) reads
  [`Test.relaunch`], not [`Proc.relaunch`] with a skip of its own.
- `Store.source(name)` ([`cosmic.store`]) serves only the running
  binary's own database. Under `cosmic test`, that is the test's sealed
  database. The source of a module the test requires is there. For a
  module the test does not require, it returns `nil` and
  `no module '<name>' in the binary`.
- To read the tree's projection or rows of modules outside the closure,
  grant `{ path = "o/cosmic.db", letters = "r" }` (`store`). A test that
  does so runs again on every edit to the tree. Put it in a module of
  its own, with a comment above the grant saying why. Use this grant
  only for a test of one module. A check over the whole tree is not a
  test. Put it in [`internal.build.tree_checks`].
- `o/` in a grant names the build directory wherever it is. A test
  reaches files in the build directory through `resolve(".")` from
  [`internal.build.paths`], never through `o/...`.
- To confine a process in a root of its own, or to start a `cosmic test`
  whose workers are sandboxed, declare the grant `{ calls = "nest" }`
  (`nests`). Without it, the kernel refuses the mounts that make a root.
  The start then fails and names the call.
- To give a file the setuid or setgid bit (chmod, or creating it with
  one), declare the grant `{ calls = "setid" }` (`setid`). Without it, a
  worker's filter refuses those bits on Linux with EPERM.

### the pure store

A test's key holds the store of its closure. In an imported module, a
comment, a blank line, or a moved line changes those store rows (the
source, docs, uses with their lines, and bytecode debug information)
without changing what the module does. By default, the runner gives a
sandboxed test a pure store ([`internal.build.closure_store`]'s `write`
with `own`). The runner does not give one when the test declares
`store`, `store_text`, `lua` or `tool`, or when a module in its closure
declares that it reads text (below). What a pure store holds and leaves
out:

- No module's source or source hash, and no row of `docs`, `uses`,
  `links`, `examples`, `catalog`, `stubs`, or `places`, except as listed
  below. A test that reads one finds none and fails, rather than
  depending on text that changed.
- Exception: stubs of the standard-library modules (`cosmic.*`) in the
  closure. These are the stubs of the modules that the test module names
  with a top-level `local type _ = require("cosmic.x")`, plus any
  modules those stubs require. A `<const>` after the name is allowed.
  The checker types a snippet from a module's stub and follows only the
  stub's requires ([`lang.standard_text`]). Those stubs are
  all the checker reads, so the store keeps no module's source. A stub
  holds only the module's declared types, with no comments or bodies,
  keeping each token at its source line and column.
- Exception: the sources that a module in the closure declares it reads.
  Some modules hash other modules' sources into an identity, such as the
  checker's readers, the analyzer, and the links finder. Such a module
  requires [`internal.build.reads.pipeline`],
  [`internal.build.reads.analyzer`], or [`internal.build.reads.links`]
  ([`internal.build.code_walk`] holds the walks). A test importing that
  module receives the sources that the walk reaches, and its key holds
  those sources. A module that reads any other text
  ([`internal.build.reads.all`], for docs, uses, places, or the language
  server) demotes every test importing it. Those tests receive the
  closure's store with its text, the same as tests that declare
  `store_text`.
- No tables of text-derived rows: `docs`, `uses`, `links`, `examples`,
  `places`, `catalog`, and their full-text tables are omitted rather
  than left empty. Querying any of them fails with "no such table", and
  so does asking a store that lacks them for a hint
  ([`internal.cosmic.symbols`]). The build withholds `catalog` because
  most of its rows are error sites that move with module line numbers.
  The checker's own codes (`kind = 'code'`) do not move, but no test
  that reads module text wants them alone.
- The bytecode of each imported module, stripped of debug information
  and numbered by instruction ([`internal.build.lua_tail`]'s
  `numbered`). Each function names its module as its source. Every
  function except the chunk's own is defined on line 16777216 + `k`,
  regardless of its source line, where `k` is the number of chunk
  instructions before the function's first instruction. The test
  module's own bytecode stays as the build compiled it.
- The source file of the test module itself and of the declarations it
  requires, but not of the modules it imports.

The test's key holds the digest of that store, including any kept stubs.
An edit to an imported module that changes no bytecode (such as a
comment, a blank line, a renamed local, or a moved function) runs no
importer's tests again. An edit that changes what the module does runs
them. In a module that the test names, a comment at the end of an
existing line runs nothing. A comment on its own line, a blank line, or
a body that gains or loses lines moves every token below it, which
changes the stub and the key. A change to the module's declared types,
or to those of a module its stub requires, also changes them. Name only
the modules a snippet needs. A `require` by value names none, so
[`cosmic.test`] and the modules a test runs keep stable keys.

If a snippet requires a standard-library module that the test does not
name, that module's stub is withheld and the test fails. The failure
message reports this and tells you to name the module. Name it in the
test with `local type _ = require("cosmic.x")` beside any `require` by
value. A statement in a comment or a long string (a snippet the test
checks) names nothing. A pure store never keeps a module's docs, places,
or uses. A test for the language server, `cosmic docs`, or a module's
declared places declares `store_text`. A test that starts the program
(`lua`, `tool`) receives the closure's store with its text, the same as
a `store_text` test. Only a `store` test receives the whole projection.

The pure store stays sound because any read of withheld text fails: a
source is withheld ([`Store.withheld`]) and a table is absent. A view
with the table's name stands in its place, so SQLite prints what to
declare after "no such table". The first test that reaches such a read
declares `store_text`, or its module declares the read. A reader that
checks the schema for a table must not mistake a withheld table for an
absent one. It either checks for a table or a view so it hits the
failure, or refuses any store whose `meta` has a `pure_store` row, as
[`cosmic.doc`] does.

Only a sandboxed worker gets a pure store. An unsandboxed worker reads
the real tree, which a key without the imports' sources would not
follow.

What a test declares to receive more than the pure store:

- `Test.policy { store_text = true }`: the closure's store with its text
  (docs, uses, places, catalog, and sources). Use this for tests of
  store text: the checker typing a snippet of tree sources,
  `cosmic docs`, the language server, uses, and catalog. A comment in
  any module of the closure runs the test again.
- A top-level `local type _ = require("cosmic.x")`: the stub of that
  standard-library module, for a test that type-checks a snippet
  requiring it.
- `lua` or `tool`: because the program starts and its checker types
  against the closure's text, the test receives the closure's store with
  its text.
- `store`: the whole projection, for a test of one module that reads the
  rest of the tree.
- A read grant
  (`grants = { { path = "internal/build/zig.tl", letters = "r" } }`):
  grants a tree file that a child process reads, such as
  [`internal/build/zig.tl`], which [`bin/zig`] hands to
  `cosmic-bootstrap --standalone`. A sandboxed worker receives only the
  tree files that its test declares and that its closure supplies.
  Because a pure store's rows supply no module's source file, an
  undeclared read of one fails with "No such file".

A module that reads other modules' text requires the marker for what it
reads. Every test importing that module receives that text and is keyed
by it. [`internal.build.reads.pipeline`],
[`internal.build.reads.analyzer`], and [`internal.build.reads.links`]
([`internal.build.code_walk`]) each name a walk of sources, and every
test importing the module receives the sources that walk reaches.
[`internal.build.reads.all`] (docs, uses, places, the language server)
gives every test importing it the closure's store with its text, the
same as `store_text`.

A test does not assert a position inside code it imports, such as a line
number in a message or traceback, or `debug.getinfo`'s `currentline` or
`linedefined`. In a pure store, an imported module's code has no line:

- An error it raises reads `module:-1: ...` (`error` with a level adds
  no position).
- A traceback frame in that module names no line.
- A function's `linedefined` is an instruction number, not a source
  line, and moves whenever an instruction is added above it.

The runner shows a traceback's `function <module:line>` at the module's
file and the line where that function is defined in this run's text. It
does this in test messages it shows and records in `runs`, and in output
it shows (`--show-output` or on failure). Match messages without their
positions, or put the source the test asserts about in a fixture string
compiled by the test so the test controls the line numbers.

A test needs no network. A sandboxed worker has none: its filter refuses
an inet socket. To reach a service, start one on `127.0.0.1` and declare
`loopback = { "127.a.b.c" }`. The worker then runs offline on a loopback
of its own. The build refuses any other host in `loopback`, including
`::1` and `localhost`.

### a test that runs cosmic test

Only one `cosmic test` runs per checkout at a time. When a test starts
`cosmic test`, run it in its own tree so it takes that tree's lock. A
run in the same checkout waits on the outer run until the test times
out.

Set `COSMIC_TEST_SANDBOX=0` for the inner run so it behaves the same on
every host. Nest its workers in a sandbox only when the assertion is
about their sandbox.

### a fake program

A test that needs an outside program starts a fake ([`cosmic.fake`]),
not a shell script. Examples include a fake `git`, a process to leave
running, and a child to sandbox. A fake is a static executable of the
running core. It needs no /bin/sh and no environment, so the test
declares nothing for it.

A fake runs a module from the tree as its program. That module returns a
`function(argv: {string}): integer`. Because the test requires that
module, the module is in the test's import closure and the fake carries
it. [`Fake.place`] copies the fake and writes the text that the copy
reads with [`Fake.given`].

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

A fake that only replies based on its first argument needs no module of
its own. [`Fake.reply`] places the reply fake ([`Fake.REPLY`]) with a
table of replies. A main function that does more uses the steps from
[`cosmic.fake.steps`], with one case per first argument, like the tree's
own fakes. The few steps used only by those fakes are in
internal/build/steps_fixture.tl.

### a command line

A test of a program built on [`cosmic.flags`] requires
[`cosmic.flags.testing`]. [`Testing.capture`] runs the program's `main`
with an Io that records each line it writes, and returns its status and
both streams. [`Testing.check`] holds every command to the help rules: a
line of its own, examples that say what they do and use options the
command accepts, and `see` names that exist. Its checks can require
more, such as an example for every command and a section of the index.
When given the `documented` that `main` passes to [`cosmic.flags`],
[`Testing.check`] takes the program's topics from it. If `documented`
names `pages`, it also requires a page for every command.

    local Testing = require("cosmic.flags.testing")
    local ran = Testing.capture(function(io: Flags.Io): integer
      return Flags.main({ "help" }, commands, "ledger", nil, io)
    end)
    assert(ran.code == 0, ran.err)
    Testing.check(commands, { program = "ledger", examples = true })

## host requirements

A test whose host lacks what it needs does not probe by hand and return.
Its module declares the requirement in its policy.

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
derives that requirement from the declared addresses, so you do not need
to write it. Nothing else is inferred from a module's promises or
grants.

The names come from the closed table in [`internal.build.host_names`].
The table says what each means. Read it before writing one. An unknown
name or a duplicate name fails the build.

The runner probes the host once, before any worker starts.

- All requirements present: the module runs. Its key holds the result of
  each probe.
- One absent: no test in the module starts, and no verdict is recorded.
  A platform requirement that the platform never has is counted as
  `n/a`. Any other missing requirement is counted as skipped and names
  the requirement.
- A probe that cannot tell, or a refused name, fails the module.

Requirements apply to the whole module. Put a test that needs a
requirement only some of the time in its own module.

The worker sees only what its module grants, not what the runner found.
A `path:` requirement needs a `host` grant of the same path, a grant of
/proc above it, or the profile `"proc"`. A `program:` requirement needs
the profile `"system"` and `env = { "PATH" }`. An `env:<NAME>`
requirement needs `NAME` in `env`, and cannot name a variable the runner
sets in every worker itself, such as `PATH` or `TMPDIR`.

A test that reads inputs prepared by another program and located through
environment variables declares `requires = { "env:<NAME>" }` for each
variable it reads. In any other run, the module is not applicable and no
worker starts.

A test that writes a portable program (`cosmic build` without `--host`)
declares `requires = { "all_cores" }`. A bare `bin/zig build boot`
writes a tool with only the host's core and builds none of the others.
`cosmic build` boots every core first, while the runner checks only what
the tool carries. Without the other cores, the runner skips the module
and names the requirement. Every CI leg promises `all_cores` because CI
boots `-Dboot-cores=all`. Run `bin/zig build boot -Dboot-cores=all` to
run these tests.

A test that checks the core's C through [`internal.build.c`] declares
`requires = { "pinned_zig" }`. A seeded boot takes a release core and
installs no zig. The [`bin/zig`] that a check falls back to cannot start
in a sandboxed worker, so the runner skips the module and names the
requirement and the fix. Run `bin/zig version` to install the pinned
zig.

A test of what only the checked (sanitized) core reaches, such as a
refused allocation or a fault point, declares
`requires = { "checked" }`. Every other core marks it not applicable.
The checked leg promises `checked`. When you run `cosmic test FILE` on
such a file, the runner builds the checked core
(`bin/zig build sanitized`) and runs the file's tests on it after the
rest of the run passes. It does this only for files named on the command
line, not for a directory or a whole run, and not with `--quiet`, a
deadline, or `COSMIC_AUTO_BOOT=0`. `cosmic test --checked FILE` builds
the checked core and runs every selected test on it, regardless of what
the tests require.

### CI legs

Each CI leg promises a list of requirements in
[`internal/ci/capabilities.json`]. Add a name to a leg's list in the
same change where a module first requires it. `bin/cosmic check .` fails
a requirement no leg promises, because a module that is n/a or skipped
on every leg runs nowhere. No leg promises `root`, because no CI worker
runs as root.

In a leg's run (named by `COSMIC_TEST_LEG`), a module fails if a
requirement the leg promises is n/a or skipped. This applies on macOS
too, where no sandbox holds the run. A held run (below) does the same
with no leg named. Any other run ignores the promises. If a promised
name has a base that this cosmic does not recognize, cosmic leaves it
out with a note. Some legs start an older cosmic (such as the release or
a rebuild's first stage), and no module needing the new name can run
under it. A name with a known base that breaks its rule still fails the
run.

## skipping

Call `Test.skip(reason)` ([`Test.skip`]) when a test learns while
running that the host cannot support it, such as a spawn the kernel
refuses with EPERM. Do not `return` early. A silent return passes having
checked nothing.

- It ends the test where it is called. Nothing after it runs.
- A `pcall` or a coroutine around it must raise what it catches again.
- A test with more to check first defers the call to its end.
- Call it from a test, not while the module loads.
- A skip is counted separately (`N skipped`) and listed with its reason:
  `test: SKIP  <module> <test>: <reason>`. Multiple skips in one module
  with the same reason print as one line,
  `test: SKIP  <module>: N tests, <reason>`. No verdict is kept, so the
  test runs on every run.
- A skip waiting on what the policy path cannot grant yet (a Unix socket
  by path, a mode with a setuid bit) carries a `TODO:` beside it naming
  what it waits on.

`Test.skip(reason, need)` names the requirement the skip stands for,
using one of the `requires` names such as `"nest"`. In a leg's run or a
held run (`COSMIC_CI_REQUIRE_SANDBOX=1` or `COSMIC_TEST_SANDBOX=1`), the
test fails when the leg promises that name in
internal/ci/capabilities.json. A skip for a promised host capability
cannot hide lost coverage. A skip with no `need`, or for a name the leg
does not promise, stays a skip.

When a host fact alone decides whether a test can run, use `requires`
instead of a skip. When no requirement name covers it (such as a test of
behavior unique to another platform), use a skip. A module whose tests
start this program's core bare or relaunch it requires `relaunch`. A
native start (a core run with no artifact) has nothing to start again,
so those tests are n/a there.

`bin/cosmic check .` fails a test that returns early from its own body
([`internal.build.test_returns`]). This catches an
`if <condition> then return end` or a bare `return` directly inside a
top-level `local function test_*`. A `return` that follows a
`Test.skip(...)` call is allowed. The check does not inspect a `return`
inside a nested branch, a loop, a callback, or a helper, but that does
not allow it. A branch that returns without checking anything must still
skip. A helper that skips for several tests ends the test itself and
returns nothing for the test to check
(`unix_socket.skip_if_refused(dir)` or a local `<thing>_or_skip()`),
because nothing runs after [`Test.skip`].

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

Every run reports the share of executable lines the tests reached:
`test: coverage 90.8% (184277/202824 lines; informational, never a failure)`.
This covers the Teal in the tree and, in cosmic's own tree, the core's
C. By itself, coverage never fails a run. Two flags make it a gate:

- `--min PCT` fails the run when the whole tree's coverage is under
  `PCT`.
- `--min-file PCT` fails the run when any file's coverage is under
  `PCT`, and lists each failing file with its percentage.

`PCT` is a number from 0 to 100 with an optional decimal part of at most
four digits (`76`, `76.5`), passed as `--min 76` or `--min=76`. Coverage
equal to the floor meets it. A tree or file with no lines to cover never
fails a floor.

Percentages round down, so 1599 of 2000 lines is 79.9%, never 80.0%.
Each figure prints to at least one decimal place, and to as many
decimals as its floor has. The coverage line and the `--min` failure use
`--min`'s decimals. Each file's failure uses `--min-file`'s. Under
`--min 97.35`, a coverage of 97.349% prints as 97.34% on both.

An unmet floor fails the run with status 1, like a failing test (not
status 4, which means the tree does not compile). The run lists each
shortfall as a `test: FAIL  coverage: ...` line and lists them in the
summary line:

```text
test: coverage 77.7% (7/9 lines)
test: FAIL  coverage: 77.7% (7/9 lines) is under --min 100%
test: FAIL  coverage: lib 66.6% (4/6 lines) is under --min-file 80%
test: 1 test passed in 1 module; ...; coverage floor not met: 77.7% under --min 100%, 1 file under --min-file 80%
```

A floor covers every line of the tree, so a run that names tests or
`--shard` is refused with status 2 because it reaches only some of the
lines. A run that stops early (`--bail`) does not check a floor and says
so, because it reached only part of the lines. On a failing run, cosmic
still checks the floor and reports it beside the failures.

A test whose verdict stands brings the lines it hit when it ran. Those
are the `hits_by_test` rows of that run, or the ones another checkout
shared.

Beside each module's lines, a row records a prefix of the module's
source hash to identify the source text those line numbers belong to.
Editing a comment, a blank line, or a line position in a harness module
does not change any test key ([changing the
harness](#changing-the-harness)), so the source text a standing row
refers to can differ from the current file. A row's line hits for a
module count only when the module's source matches that hash prefix. A
row with no hash prefix, written by an older tool, counts for no module.

For a module whose hits a pure store recorded by instruction number,
those instruction numbers stay beside the bytecode. Comments do not
shift them, so cosmic maps them onto the current source lines when a run
stands on them ([coverage](#coverage)). When a run drops hits from other
text, it says so:

```text
test: coverage 61.2% (127363/208103 lines; partial: hits of 3 modules came from runs on other text; `--all` reruns them)
```

Without the dropped hits, the reported coverage is at most what the
tests reach. A floor it meets is met. A floor it falls under fails like
any other, and the failure lines and summary mark the figure as partial.
Run with `--all` to get the full figure.

A run that stands on verdicts earned on the same source text has the
coverage of the runs that earned them. A floor applies to it as it does
to a run that ran every test.

A test that is skipped or not applicable on the current host reaches
none of the lines it covers elsewhere, so coverage can differ between
hosts. Set a floor from measurements on the host that gates the merge.

## run-time type checks

`cosmic test --check-types` (`COSMIC_TEST_CHECK_TYPES=1`) shows where
the checker's conclusion from a test is false at run time. It compiles
the tree with a check at the reads of a place a test narrowed (below). A
run that names its tests compiles with checks only the modules those
tests may load ([`internal.build.checked_reach`]), including modules
required for a type alone. The other modules come from the plain build,
either reused from the last build or compiled without checks. A module
already compiled with checks keeps them. After a build, the first
checked run of one test file takes seconds instead of a minute. A test
module that declares `store` can read every module, so a run that
includes one compiles the whole tree with checks.

Checked runs keep separate verdicts. A checked run can stand on a pass
from an earlier checked run with the same key, never on an unchecked
run. That key includes a `checks` part naming the check format, as well
as the checked bytecode of the closure. The hooks live in
[`internal.build.test_worker`], which is part of every key's harness
digest. Changing only a module's checked bytecode changes the checked
keys of the tests that load it and no others. Changing the check format
changes every checked key, and changing the hooks changes every key.

A checked run stores its verdicts in `verdicts/verdicts-checked.db`
beside `verdicts.db`, or in the file `COSMIC_VERDICT_CACHE` names.
`verdicts.db` keeps twice as many rows. A test keeps no verdict in a
checked run unless its worker reported the harness's own hooks and the
test hit no violation of any kind. A test with a violation runs in every
checked run and reports the violation again. `--all` runs every test.

The checker keeps nil out of every declared type itself. It writes a
check at the entry of a function for each typed parameter
([`lang.boundary_checks`]). The check is a statement on the line of the
`)` that ends the parameters, so line numbers do not shift and tail
calls remain tail calls. It hands the hook the values and the kinds the
declared types admit. A value of another kind records a row of kind
`parameter` at the caller's line. So does a table that is not an
instance of the parameter's declared class. Each module registers its
top-level classes as it loads, so a check knows any module's class by
name.

A violation on a parameter declared under `cosmic/` or
`internal/cosmic/` raises "parameter violated at <caller>: ..." at
entry, so the first violation fails the test. Either the caller or the
declaration is wrong. Fix the declaration (`T?` where nil can flow) or
fix the caller. A test cannot intentionally pass a wrong kind to a typed
`cosmic/` parameter. If `pcall` swallows a violation, the run still
fails in its summary and names the first swallowed violation. A
violation on a parameter declared elsewhere is reported and the function
continues. Variadic parameters, `self`, and parameters typed `any` are
not checked.

Values in a `return`, a record field write, and a `local` declaration
are checked too ([`lang.boundary_checks`]). A `local` is checked when it
declares a type, or when its value comes from a Lua standard library
function called by its global name (because only a declaration states
what that function returns). A wrong value raises in `cosmic/` and
`internal/cosmic/` outside their tests, and is reported elsewhere.
Values that are not checked include:

- a last value of a `return` that is a call or `...`
- a `return` of a function that declares no results, or of a file
- a literal, including a table or function written in place
- a field given in a table literal
- a field write that spans more than one line
- an untyped `local` whose value comes from a method, `pcall`, `xpcall`,
  or a larger expression
- an assignment to a `local` after its declaration
- a value typed `any`, a type variable, or `Coroutine`

A check verifies the kind of the value, that an integer enum value is
one of its members, and that a table is an instance of its declared
class. It does not catch a wrong array element, a string not in its
enum, or a table whose shape does not match its record. A table whose
metatable has no registered name (such as one created by a test, or a
class whose module loaded before the hooks) passes as an instance of any
class.

The compile is keyed apart from an unchecked one
([`importer.checked_tool`]). cosmic's callers are typed Teal, so a
module need not re-check a declared type at run time. It checks the
values a type cannot express and data from outside the program.

Three tests compare a module's bytecode with the binary's
([`internal/build/harness_epoch_test.tl`],
[`cosmic/store_seal_test.tl`],
[`internal/build/rebuild_lock_tool_test.tl`]). They skip in a checked
run because checked modules carry checks.

The run ends with the total count, the distinct violations, and the ten
most common violations. Each entry shows the line that sent the value:
the caller for a parameter, or the `return`, field write, or `local` for
the others. `cosmic sql --build 'SELECT * FROM type_violations'` lists
all violations from the latest checked run. `type_violation_tests` lists
the tests that hit each violation. Those tests never stand. A line below
reports how many fact wraps and parameter checks the compile wrote, and
how many tests stood. An unchecked compile reports 0 wraps and checks,
whatever the tests did.

A module compiled with checks is a separate compile of the same source
with its own keys. The cosmic binary and the executables `cosmic build`
writes carry no checks.

### checked narrowing

A checked run also tests what the checker concluded from a narrowing
test. A test narrows the type of a local with `if x then`, `x ~= nil`,
`is`, `type(x) ==` or `assert(x)`. Each read of that local checks for
the kinds the test excluded, once per narrowing (below). Those are the
kinds present in the type before the test and absent after it. For
example, `x is string` on `string | R` excludes `string` in the else
branch and `R` in the then branch. The excluded kinds also include nil
when the place's declared type allows nil and the test removes it. A
value of an excluded kind raises `fact violated at
<file>:<y>:<x>: <place> is <kind>, the checker proved not <kinds>` at the
read, which fails the test. When the type before the test is `any`, the
test narrows the value to the kinds of the type after it, and the check
verifies those kinds instead.

Such a failure is a bug in the checker. The checker accepted a program
where a narrowed place does not match the narrowed type, such as after a
write the checker missed. A test that hits `fact violated` found a hole
in the narrowing, not a fault in the test. Report the bug with the
smallest program that reproduces it.

- An element proved by a length test (`xs[1]` after `#xs >= 1`) is
  checked the same way, as a read of `xs[1]`. A nil value there raises
  `fact violated`. The flow's array property
  ([`lang/check_flow_fuzz_test.tl`]) draws programs that shorten an
  array after a length test, and fails if the checker keeps the fact.
- The check tests what the narrowing excluded, not what the declared
  type allows. Some values pass both branches of an `is`, such as a nil
  that a map read or an optional produces for a `T | R`, or a float
  passed to an `integer | string`. Type checks report those errors.
- A place narrowed by an assignment or declaration (`x = f() or g()`) is
  not checked. Such a place can hold nil even when the checker's type
  does not include nil (see the TODO in [`lang.fact_wraps`]).
- Places that are not locals (fields, globals, `a.b.c`) are not checked,
  because narrowing does not track them. An index `t[k]` is not checked
  either, except for an element proved by a length test (above).
- Each narrowed read calls the hook, which adds overhead. A fuzz
  property's instruction budget allows four times as many instructions
  in a checked run ([`cosmic.fuzz`]).
- Tests that compare a module's bytecode with the binary's bytecode are
  skipped in a checked run (each has a TODO beside it).

The checker records these reads in [`Check.Checked.narrowed`] as the
offset of each read and the Lua value kinds the checker excluded.
`execute` in [`lang.check_programs`] wraps each read in a check that
raises `fact violated`, then runs the Lua that [`lang.codegen`] emits.
The flow's fuzz properties ([`lang/check_flow_fuzz_test.tl`]) require
every program the checker accepts to run without raising
`fact violated`.

Those properties run the generated Lua with the `__fact` hook defined by
`install_checks` in [`internal.build.test_worker`]. [`lang.fact_wraps`]
wraps each read in a `__fact` call. The call passes the place, the
kinds, the enum strings, the classes, and either the tag or, for
untagged records, the required field unique to each record. A narrowing
is checked once ([`FactWraps.once`]). Later reads of the same narrowing
of the same place skip the call when the first check dominates them with
no call, write, or loop between them. A failed check raises
`fact violated` and records a `fact` row in `type_violations` with the
read as `<file>:<line>:<column>`, the place as written, what the checker
proved, and the actual value. That row is kept even if a test catches
the error.

A wrapped chunk begins by defining a fallback `__fact` that returns its
value when no hook is installed ([`lang.codegen`]). That way a wrapped
read still gets its value in a `cosmic` process started by a test, in a
relay, or in a library loaded before the worker installs its hook.

`compile` in [`lang.compile_grammar`] writes the wraps when
passed `facts` (`cosmic compile` has no flag for them).
`cosmic test --check-types` tells the build to write them for the tree
(`generate` in [`internal.build.pipeline`]). A read that the checker
narrowed wrongly then fails the test and adds a row to `type_violations`
in a real run ([`internal/build/fact_hook_tool_test.tl`] plants one).

CI runs the suite with `--check-types` in the `checked` job's
`narrowing` phase (`cosmic-ci platform checked-narrowing`):

- On scheduled runs and manual runs of main: the whole suite.
- On manual runs of a branch: four shards in parallel
  (`--check-types --shard I/4`, jobs `linux-x86_64-checked-narrowing-1`
  to `-4`).
- On a train: one shard of four per train
  (`linux-x86_64-checked-narrowing-2of4`), rotating to the next shard on
  the next train.

The phase reuses checked verdicts from earlier runs, as the leg suites
reuse theirs (see "what runs where" in internal/ci/README.md). A pull
request runs the test modules it changed with `--check-types`
([`internal/ci/changed_tests.tl`]). Run `bin/cosmic test --check-types`
to run it locally.

The wraps slow down some code more than other code. A speed test that
compares one operation to a multiple of another ([`lang.speed`]) checks
`types_checked` in [`Test.mode`] and sets a separate limit for checked
runs (`budget` in [`internal/build/fix/format_speed_test.tl`]).

## fuzz tests

A parser that reads untrusted bytes gets a `*_fuzz_test.tl` file beside
it. Each property is a top-level
`local function fuzz_<name>(): Fuzz.Target` that returns [`Fuzz.target`]
for one property or [`Fuzz.targets`] for several built in a loop. The
function may take `tmp`, just like a regular test. A generator draws
each input from a seeded source, and a check must hold for every input.
See the module doc of [`cosmic.fuzz`] for the full contract.

- `cosmic test` checks each property as a test, at `FUZZ_ITERS` inputs.
- `cosmic test --fuzz-deep [selector...]` runs only fuzz properties (the
  `fuzz_*` functions in any `*_test.tl`), regardless of existing
  verdicts. It uses `FUZZ_ITERS=10000` and `FUZZ_SECONDS=120` unless the
  environment overrides them. The weekly `fuzz.yml` workflow runs this
  mode.
- `FUZZ_SEED` and `FUZZ_ITERS` (64 by default) choose the inputs.
- `FUZZ_SECONDS` limits how many seconds a property spends drawing
  inputs (unlimited by default). Once the time is up and at least 64
  inputs have been drawn, the property stops, reports how many inputs it
  drew, and is checked against those. The weekly `fuzz.yml` sets
  `FUZZ_SECONDS` to 120 in its first job and 60 in its second job, with
  no iteration count, so each property draws as many inputs as fit.
  Prefer `FUZZ_SECONDS` over a `max_iters` guessed from a measurement.
  When `FUZZ_SECONDS` is set, a test's deadline is ten times
  `FUZZ_SECONDS` (at least 10 s) unless `--timeout` or
  `COSMIC_TEST_TIMEOUT` sets one. A deadline no longer than
  `FUZZ_SECONDS` is refused, because a property needs time to shrink and
  report a failure. Shrinking stops after 3 s, or when `FUZZ_SECONDS`
  expires if that is later.
- A failure is shrunk and kept in the test's directory.
- `FUZZ_CASE=<property>:<case>` checks the single input named in a
  failure report. If no property matches that name, the run fails and
  lists the properties it ran. Its verdicts never stand, so every
  selected test runs. `FUZZ_SEED=<seed> FUZZ_ITERS=<iteration>` replays
  the run up to that input.
- Draw a collection's elements with [`Fuzz.more`], not a count drawn
  first. Shrinking can then cut any one element.
- A check calls [`Fuzz.label`] to record what an input reached. A
  property uses `requires` to list the labels it must exercise, so a
  generator whose inputs all stop at the first refusal fails. It uses
  `shares` to set the minimum share of drawn inputs that must reach a
  label, chosen well below what a normal run reaches. Neither is checked
  when `FUZZ_ITERS` is below 64.
- A property for code that allocates can provide `starved`: the module's
  own work on an input, returning its results as lines of text. On the
  checked core, after `check` passes for an input, `run` calls `starved`
  once normally, then again with an allocation refused (either that
  single allocation or that one and every allocation after it). For a
  drawn input, the refusal point is drawn from its case; for a corpus
  input, `run` tests 16 points spread across its allocations. The
  error-handling paths run under the sanitizer. The starved run must
  return the same output as the normal run, except that a line may
  report that memory ran out, and `check` must still pass afterward.
  Other cores skip `starved`.
- The CI suites that gate a merge draw `FUZZ_ITERS=300` inputs with
  `FUZZ_SEED=1` for each property on the release core. Checked-core runs
  and type-checked runs (`--check-types`) draw no fuzz inputs. If 300
  inputs of a property take over 3 seconds, give the property a `cost`;
  it then draws 300 divided by the cost, with a minimum of 64. The
  weekly `fuzz.yml` runs `cosmic test --fuzz-deep` on the checked core
  with its own seed. A failure fails the run and appears in its summary.
- A second job in `fuzz.yml` runs the properties that reach the core's C
  code on a checked core built with AddressSanitizer. AddressSanitizer
  stops on a read or write past a block or into a freed block. Draw some
  inputs longer than 100 bytes: the wide loops in the core's C code read
  32 or 64 bytes at a time, some only after the first 16 bytes, so short
  inputs never enter them. To run that core on Ubuntu 24.04 (x86_64):
  1. Run
     `sudo bin/cosmic-bootstrap --standalone internal/ci/address_sanitizer.tl`.
  2. Run
     `bin/zig build sanitized -Daddress-sanitizer=/usr/lib/llvm-18/lib/clang/18/lib/linux/libclang_rt.asan-x86_64.a`.
  3. Run `sanitized/bin/cosmic test --fuzz-deep` from the build
     directory with the tests to fuzz and `COSMIC_TEST_SANDBOX=0` (a
     sandboxed worker has no glibc to load). Tests that compare the
     standard error of a program that starts a child fail on this core,
     because the runtime writes a warning to stderr. The next
     `bin/zig build sanitized` restores the plain checked core.
- Once a failure is fixed, keep its input in `testdata/fuzz/<property>/`
  as the report says. `run` checks that corpus before it draws.
- [`Fuzz.inputs`] returns a property's inputs for another function in
  the file: its corpus in name order, followed by the first `n` inputs a
  run draws. Benchmarks use these inputs, so a saved failure becomes
  both a test and a benchmark input.

## a loss of power

Tests for code that keeps state in files use a disk that loses power.
[`internal/build/disk_fixture.tl`] records what the code changes under a
directory and writes what the disk could hold if power fails after any
change. Unsynced bytes come back whole, cut, as zeros or not at all.
[`internal/build/power_loss_test.tl`] has one `fuzz_*` property for each
store. Add a property there for each new store. Each property checks two
things: the store opens, and it holds every item it said it kept.
[`Fs.save`] keeps a file through power loss, and [`Fs.write`] does not.

The checked core also records what SQLite writes and can fail its writes
and syncs. [`internal/build/power_loss_checked_test.tl`] holds a
database to the same two checks on that disk.

[`internal/build/simulation_checked_test.tl`] combines these faults. It
runs a program that keeps rows in SQLite and serves HTTP over a tailnet,
along with its clients. The test uses the held clock, the power-loss
disk, and a network that loses, repeats, delays and damages datagrams.
One input decides every fault, so `FUZZ_CASE` repeats a failure to the
datagram. Power fails as a datagram leaves. No one has seen what the
program did since the previous datagram, and the disk may hold any part
of it. Every row a client was told is kept must be there at the end, and
a client with no more faults to come must finish.

## a change to the checker's verdicts

A change to the type checker must change no verdict, or change only the
verdicts it intends. Two kinds of test enforce this:

- the tests of each rule (`lang/check_*_test.tl`), which name a program
  and the code it gets.
- the checker's fuzz properties ([`lang/check_flow_fuzz_test.tl`],
  [`lang/check_total_fuzz_test.tl`],
  [`lang/check_assigned_fuzz_test.tl`]). They run the checker on drawn
  programs and on the corpora in `testdata/fuzz/checker-*`.

The tree alone is weak evidence for a change to narrowing. The tree's
own code is written to pass, so a checker that narrows less or more
leaves most of its lines unchanged. The fuzz properties catch those
shifts. For a narrowing change, run them with a larger `FUZZ_ITERS` and
read the tree's markers.

## a test's files, output and time

### temporary files

Each test has a scratch directory, `<scratch>`. The test function
receives `<scratch>/tmp`, a link to the fresh, empty, writable directory
`<scratch>/real`. The worker's `TMPDIR` is `<scratch>`, so
[`Fs.mkdtemp`] and every process the test starts make their temporary
files as siblings of `tmp` (`<scratch>/xXXXX`), not inside `tmp`. A
sandboxed test has no write grant anywhere else.

After a pass, the runner removes the whole scratch directory, including
`tmp` and its siblings. In a sandbox, `<scratch>` is a tmpfs owned by
the worker and is gone after a failure too. The exception is a module
that declares something giving its worker a host directory instead:
`system`, `tool`, `noexec`, a host cache, or a directory to read. In
those cases, and when unsandboxed (`COSMIC_TEST_SANDBOX=0`), a failing
test's scratch directory is kept, and the failure says where it is.

### a cache of the code under test

A sandboxed test reads only its grants and writes only its scratch. The
code under test may keep a cache outside them, such as a directory under
`out/` of the project. That cache is not there in the worker. Each test
finds it missing, cannot keep what it would write there, and never hits
it. This is by design. A cache that could change a result would make a
verdict turn on what its key does not name. `caches` in [`Test.policy`]
admits only `"zig"` and `"bootstrap"`. Their contents are addressed by
what they hold and never change a result. Only tests in cosmic's own
tree can use them. Later runs execute what those caches hold, so a
sandboxed test in any other project that asks for one fails.

Give the code a seam instead. Take the cache's path as a parameter or an
option, and have the test pass a directory under its `tmp`. Then the
test can fill the cache and read it back within itself. Or have the test
run the code with no cache.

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

In a sandbox, a module's tests share a worker when they can. The worker
loads the module once and runs each test in a copy of itself (a fork),
one after another. The runner spreads a module's tests across up to
`--jobs` workers, so they still run in parallel. If a module has no more
tests than `--jobs`, each test gets its own worker. If a run has more
modules than `--jobs`, other modules' tests fill the parallel slots, so
each worker gets at least eight tests when its module has that many. The
run reports how many tests ran this way:

```text
test: forks: 5557 tests ran in copies of 1123 workers, 0 of which retired early
```

Each test keeps what a dedicated worker gives it:

- a process of its own. A test that exits, crashes or hangs fails by
  itself. Its worker's sandbox ends with it, and the module's other
  tests run in another worker.
- the module as it loaded, with no changes from earlier tests. Each copy
  forks from the worker, which runs no test itself.
- an empty test directory and a `TMPDIR` with nothing left by an earlier
  test. A worker moves to the next test only after a test passes and
  leaves no process running. The worker then removes everything the test
  created in its writable area, inside its directory and beside it. That
  area is the sandbox's `/tmp`, or the scratch directory when it is on
  the host. The worker restores the mode and timestamps of each
  pre-existing directory. The last-read time of a read-only host file is
  not restored, because every worker's reading updates it. The worker
  retires, and its sandbox ends:

  - if it cannot restore something,
  - if a file that existed before the test changed,
  - after any test that did not pass.
- its own output: what the module load printed, followed by what the
  test printed as it printed it, so a hanging test still shows its
  output.
- its own deadline, starting when its copy is made.
- the same file descriptors, at the same numbers, as a dedicated worker.
- a preserved directory on failure when the scratch directory is on the
  host (for a module that declares `system`, `tool`, a host cache or a
  directory to read). That failing test is the last test the worker
  runs. Such a worker does not empty any directory until the runner
  marks the test as passed, because the runner can still fail a test the
  worker saw pass (for example, a test that made no call to `assert` in
  a held run).
- no way to signal its worker. A copy can signal only itself and
  processes it starts, so `kill(-1)` reaches only the same processes it
  would in a dedicated worker.

A worker forks only when all of these hold:

- The worker runs in a sandbox. It can write only to the sandbox's
  `/tmp`, or only to its scratch directory when that directory is on the
  host. The worker resets that space between tests. Any host cache the
  module declares is shared by all workers and left alone.
- The module does not declare `nests`, which runs without a Landlock
  ruleset.
- The kernel's Landlock supports signal scoping (ABI 6, Linux 6.12).
- Loading the module changed only the worker's memory. It started no
  process, left no file descriptor open, wrote no file, added no filter,
  and changed no signal handler. If loading a module does any of these,
  each test gets its own worker, and the run reports the first such
  module and what its load left behind. Each test also gets its own
  worker if the worker cannot verify this: `/proc` cannot be read, load
  output could not be kept, or the worker is not alone in its pid
  namespace.

An unsandboxed run (macOS, `COSMIC_TEST_SANDBOX=0`) runs a worker for
each test.

Differences a forked test can observe compared to a dedicated worker:

- Its process id is not 2, and its parent is the worker rather than the
  namespace's init. Do not assert a process id the test did not request.
- Values the module computed at load time (a clock reading, a random
  draw, its own process id) are the same for every test sharing the
  worker. Compute per-test values inside the test.
- The status-change time (`ctime`) of the test directory, `TMPDIR` and
  `/tmp` is when the previous test was cleaned up, not when the worker
  started.
- A module that declares `loopback` shares one network across all tests
  in the worker. No socket from an earlier test stays open, but a closed
  connection may remain in TIME_WAIT and hold an ephemeral port. Listen
  on port 0 or on a port below the ephemeral range (32768 and up), and
  do not assert that the network has no other connections.

No key records whether a test ran in a fork, so a verdict from a forked
run stands for a dedicated-worker run and vice versa.

### output

`cosmic test --quiet` prints one line for a run that passes, such as
`test: 3 tests passed`, with no figure that moves from run to run. Any
other run prints its whole report on stderr.

A test's output appears only when the test fails, beneath the failure as
` | ` lines. If the output is longer than 4096 bytes, only the last 4096
bytes appear, under a line that says so. If a passing test prints
output, the run reports how many of the tests that ran printed and names
`--show-output`. `cosmic test --show-output` also prints the full output
of each passing test:

```text
test: PASS  suite.chatty_test test_prints_values
  | value=42
  | second line
```

Only a test that ran prints output. A run that names specific test files
or tests (`cosmic test --show-output suite/chatty_test.tl`) runs them
regardless of any standing verdict. A run of the tree or a directory
does not: `--show-output` reports how many verdicts stood and prints
nothing for those tests. Pass `--all` to run them. `--show-output` does
not change how a verdict is keyed or kept, so a run with it stands on
the verdicts of a run without it.

A test that runs past its timeout fails. On Linux, the line beneath the
failure (`as it ran out:`) shows what each of its processes was doing:
either that it was running, or the kernel function it waited in from
`/proc/<pid>/wchan`. Common functions include a short explanation (for
example, `wait_for_partner` is a FIFO opened with nothing at its other
end). For a process the runner may not inspect, the line shows only its
state.

### time

The default timeout depends on the run and the module:

- Normal run: 10 seconds (as in CI), or ten times `FUZZ_SECONDS` when
  that variable is set and longer ([fuzz tests](#fuzz-tests), above).
- Checked run (`--check-types`, or a run on the checked core): 120
  seconds, as in CI's checked legs. Checks make tests slower (about 3
  times on the checked core, and 5 times for a compile-heavy test).
- Modules that start cosmic (`profiles = { "cosmic" }`, which gives it
  `lua`, or `tool`): at least 30 seconds, because each start pays the
  program's startup cost.

`--timeout <seconds>` or `COSMIC_TEST_TIMEOUT` sets another limit for
the run, in seconds or a fraction of one (`--timeout 0.2`). Give a limit
under a second only to a test that must run past it: on a slow host, any
other test can take that long. The limit a test ran under is part of its
key. Time the runner spends starting, recording, or ending workers, or
waiting to be scheduled, is not counted: the runner reads no worker then,
and a report can be larger than its pipe holds. In a busy run, a test that
hangs is ended that much later.

These limits are for a four-core x86-64 host. On a slower host, set
`COSMIC_TEST_SLOWDOWN` to a whole number (1 by default) to multiply
every test's limit, including a module's own limit, by that factor. CI's
macOS and linux-aarch64 legs set it (`slowdowns` in
internal/ci/orchestration.tl), so a test that takes 2 s on x86-64 is not
ended at 10 s on a loaded runner, and a test that outgrows its limit
still fails on x86-64 first. A `cosmic test` started by a test does not
receive `COSMIC_TEST_SLOWDOWN`: the test sets the limits it holds that
run to.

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
never shortens it: if a module sets fewer seconds than the run's limit,
the run's limit applies. A test's key holds the limit it ran under, so a
verdict that stood under one limit does not stand under a longer one. A
module's `timeout` is not a way out of a slow test. A timeout is a
failure to investigate (below). Fix a test that is slow by accident
instead of giving it more time.

A run says where its time went on the line before its summary:

```text
test: time: building 1.2 s, keying 3.4 s, running 15.9 s (10.0 s in 562 tests, up to 4 at a time; the runner 4.1 s starting their workers and 1.3 s recording them), settling coverage and records 0.4 s
```

- `building`: from taking the checkout's lock to finishing the compile.
  It includes staging, probing whether workers can be sandboxed, and
  compiling the tree.
- `keying`: from the end of `building` to the last test lookup. It
  includes choosing the tests, making and looking up each key, and
  writing closure stores for the tests that run.
- `running`: from the end of `keying` to collecting the last worker. The
  tests' own time sums what their workers reported for tests whose
  worker this run collected, so it can exceed wall time when several run
  at once. A test that started no worker is counted in the summary's
  `ran` and not here (its host lacks what it requires, or its start was
  refused). While the runner starts a worker (including writing a sealed
  database it has not written yet) or records one, it starts and
  collects no other. `up to 4 at a time` is the limit (`--jobs`, by
  default one more than the processors), not how many ran at once.
- `settling`: saving coverage and records.

The `runs` table holds each test's own time
([measuring](guides/measuring.md)).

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

- A child process. The clock runs at the host's speed while one lives, so
  the test is right and saves no time.
- A program that is not a child of the test, and a name server that does
  not answer. The clock can pass a deadline before the answer, so do not
  hold it there.
- A wait that holds the whole thread in C: SQLite's lock wait outside a
  task. It takes real time, and the held clock does not count it.
- Work that never stops. No time passes until every task waits.

A wait that became far too long costs a held test no time, so the
runner's limit does not end it. Give the hold the most time that may pass:
`Testing.hold({ most_ns = Clock.seconds(10) })` fails the test if more
did.

A test moved to a held clock can stop catching its bug. Break the code it
guards, and see it fail.

### failures

`runs` holds only each test's latest run, so a passing rerun replaces a
failure. The `failures` table of `build.db` keeps the 10 newest failures
recorded for each test, with each failure's message and key. A failure
with the same key as a later pass is a flake, because the same inputs
produced both. A failure with a different key may be a flake too,
because the key also changes with an edit, the host, the toolchain, the
harness, and the checkout path of an unsandboxed run
([verdicts](#verdicts-and-when-a-test-reruns)). A test with no key (one
that reaches a network beyond loopback) records an empty key, which
tells nothing:

```text
cosmic sql --build "SELECT f.path, f.test, f.message FROM failures f
  JOIN runs r USING (path, test) WHERE r.passed = 1 AND f.key = r.key
  AND f.key <> '' ORDER BY f.ran_at_ns DESC"
```

A run that ends in an error or is cancelled keeps no failure, as it
keeps no `runs` row. A module the compiler refuses has no test that ran,
so it has no row either.

### coverage

A run records the lines that tests reached in the `coverage` view of the
build directory's `build.db`. If nothing changed in a run, it records no
new rows, and the newest rows already reflect it. Each line has a row
with `ran_at_ns` (when the run that recorded it started), `path` (the
module's name), `line`, and `hit`. Query the latest run with
`cosmic sql --build`:

```text
cosmic sql --build "SELECT path, count(*) AS lines, sum(hit > 0) AS hit
  FROM coverage WHERE ran_at_ns = (SELECT max(ran_at_ns) FROM coverage)
  GROUP BY path ORDER BY hit * 1.0 / lines LIMIT 10"
```

`hits_by_test` holds the lines each test reached. Each module's lines
are stored beside the text they are numbered in. A run of adjacent lines
is written as its first line, a `+`, and the count of lines after it.
The first line of each run, and each single line, is written as its
distance from the previous line: `5+3,2` means lines 5 to 8 and line 10.
A module imported from a pure store is the exception. For it, the row
holds the instruction numbers it ran, encoded the same way, with each
number past 2^24 once the distances are summed
([`internal.build.lua_tail`]'s `ordinal_base`). They are stored beside a
prefix of the digest of its stripped bytecode. A module that also ran
from its text has a second line for its source lines, named like other
modules. The run's `test: coverage` line is informational and never a
failure.

A sandboxed test using the pure store ([the pure
store](#the-pure-store)) records line coverage for the modules it
imports just as an unsandboxed test does. Their bytecode carries no line
numbers, so a comment change moves no key. Instead, core/coverage.c
counts each instruction by its number in the chunk as it is about to
run, notified by Lua through `patch/lua/`'s instruction coverage. The
core counts after an instruction budget has had its turn, so an
instruction stopped by a budget is not counted. The runner maps each
instruction to its line in the current source text
([`internal.build.lua_tail`]'s `instruction_lines`).

The row keeps instruction numbers rather than line numbers, and keys
them by the module's stripped bytecode rather than its source text.
Adding a comment above them later still lets the verdict stand, because
the key holds that bytecode. A later run that stands on the row maps
each instruction number to its line in the current source text, which is
exact while the verdict stands. Numbers it cannot map are dropped, and
the coverage figure notes that it is partial and why. An older tool that
reads every row as line numbers sees that the row names another text
than the module's, drops it the same way, and never credits an
instruction number as a line. An instruction the runner cannot map
during a run is an error of the run, never a line of another text. No
verdict is kept for a test that reached it, so no later run stands on a
row that lacks its lines.

## other hazards

- Every test's directory is at a path padded to macOS's length
  (`scratch_length` in [`internal.build.test_sandbox`]). A bound on a
  path's length is met on every leg.
- The directory's name holds a `-`. Escape a path before putting it in a
  Lua pattern: `(path:gsub("%p", "%%%0"))`.
- A worker that writes to `/tmp` itself, past its `TMPDIR`, writes to a
  `/tmp` of the sandbox's own. That `/tmp` disappears with the worker,
  so no later test sees what it wrote ([one worker for a module's
  tests](#one-worker-for-a-modules-tests)).
- A timeout is a failure to investigate. Report it apart from an
  assertion failure. Inspect the elapsed time and the slow work first.
  Do not raise the limit silently.
- Trigger a real failure rather than stubbing a library function. A test
  that replaces a function on a module's table (`Sqlite.run`, for
  example) stops reaching the code if the API changes to methods
  (`db:run`). The stub also needs a `field_fixed` marker. A real
  condition stays valid: a temporary trigger that raises, a reader that
  holds the WAL, or `db:limit("attached", 0)`.
- A test holds a marker only where it passes a wrong value on purpose. A
  test that needs a table of mixed keys writes one helper to build the
  table under one marker, then passes it to generic functions:
  `local function f<K is Key, V>(t: {K: V})`. Sort `string | integer`
  keys with a typed comparator, not a bare `table.sort` (see
  `any_table`, `same_layout` and `sorted_keys` in
  cosmic/json_fuzz_test.tl).
- A test holds any process it starts with a policy ([`Child.Options`]'s
  `policy`), as a program does. A policy with `isolate` "file" needs a
  user namespace and a procfs of its own pid namespace
  ([`confine.userns_available`], [`confine.own_proc_given`]). On a host
  that lacks either, the start fails instead of running the process
  unheld. A module that starts such a process declares
  `{ calls = "nest" }`, and either `requires` "nest" or skips.

## benchmarking a full run

To time full test execution, delete only the rows of the `verdicts`
table in the build directory's `build.db`, and run with
`COSMIC_VERDICT_CACHE=0`. Keep the staged database. Report the `ran`
and `stood` counts with the elapsed time. [`doc/performance.md`] covers
the benches of the tool itself.

`bin/cosmic cache` prints the paths of the databases.

## changing the harness

Most authors skip this section. It covers changes to the code that runs,
sandboxes or keys tests, and asks nothing of other authors.

Every verdict key holds a digest of the harness's code, beside `epoch`
in [`internal.build.harness_epoch`]. The runner computes this digest
(`harness` in [`internal/build/test_key.tl`]) once per run from each
harness module's bytecode with debug information stripped. An edit to
the harness that changes what it does (a constant, an instruction, or a
function's shape) runs every test again with nothing recorded by hand. A
comment, a blank line, a moved line or a renamed local does not change
the digest and runs nothing again. A compiler change that emits other
bytecode for the harness changes the digest as an edit does.

The harness includes everything a worker loads, the sandbox builder, and
the code that computes keys, looks up verdicts or stores them. That set
consists of [`internal/build/test_key.tl`] and
[`internal/build/stamp.tl`] (each included alone), plus the closure of
[`internal/build/declared_key.tl`] and the shared verdicts.
[`internal.build.harness_epoch_test`] checks that this set matches
everything a worker runs and the standard-library modules listed in
`library` in [`internal.build.harness_epoch`]. The outer runner
([`internal/build/test.tl`]), its parts
([`internal.build.test_selection`], [`internal.build.test_hits`],
[`internal.build.test_coverage`], and the steps of a run from
[`internal.build.test_setup`] to [`internal.build.test_settle`]) and their shared types
([`internal/build/test_state.tl`]) are not part of the harness. Editing
them (a progress line, coverage or the summary) does not change the
digest. If a part of the runner could belong to either, it goes in
[`internal/build/test_key.tl`].

The hooks for a checked run (`install_checks`, the hooks it defines and
what they record) live in [`internal.build.test_worker`], which is a
harness module. Editing them changes every key, including those of
ordinary suites.

`epoch` handles changes that module bytecode does not show: a change to
the host or toolchain a verdict stands on, or verdicts cached wrongly
under existing keys. Bump `epoch` in that edit: set it to `""`, and
[`internal.build.harness_epoch_test`] prints a fresh value. On a merge
conflict in `epoch`, keep neither side and do the same. Two bumps
conflict on that line by design.

A train that finds the change's keys moved runs those tests, and the
shared verdict cache has no entry under them.

Other rules:

- A held run fails instead of falling back. Hold a run with
  `COSMIC_TEST_SANDBOX=1` or `COSMIC_CI_REQUIRE_SANDBOX=1`. CI's Linux
  legs hold theirs.
- Never set `COSMIC_TEST_HARNESS_EPOCH`, `COSMIC_TEST_HARNESS_SALT` or
  `COSMIC_TEST_PLATFORM=other` to run a suite. They are for the runner's
  own tests ([`internal.build.sandboxed_verdicts_test`]). The one
  exception is a pull request, or `bin/cosmic cmd/ci hand-over`, running
  the changed tests as macOS would: it sets
  `COSMIC_TEST_PLATFORM=other` so modules requiring Linux-only features
  report n/a.
- A tool's database stores stamps for the key identities derived from
  the tool's own rows ([`internal.build.stamps`]). Setting
  `COSMIC_STAMPS=0` computes those identities from scratch instead and
  produces the same keys ([`internal.build.sandboxed_verdicts_test`]
  verifies this). You never need `COSMIC_STAMPS=0` to run a suite. A
  sealed worker always reads the runner's stamps for its own code
  regardless of `COSMIC_STAMPS` ([`test_key.sealed_stamps`]), because a
  worker does not see the runner's environment.
- Harness modules reach the host only through raw bindings and the
  standard-library modules listed in `library` in
  [`internal.build.harness_epoch`], each with a stated reason.
  [`internal.build.harness_epoch_test`] enforces this rule.
- Other code in the tree that the runner calls, such as the sandbox
  probe ([`internal.build.test_sandbox_probe`]), must fail loudly and
  never pass.
- The compilers a test starts ([`internal.build.c`]) are held by the
  worker's sandbox, and by a policy of their own in an unsandboxed run
  on Linux.
- [`internal.build.confine`]'s `sandbox_platform` is for the probe of
  the host alone. `bin/cosmic check .` fails a use elsewhere.
- A root confines only two deep, so a root runner runs each sandboxed
  worker as a user of its own. Where the kernel refuses a sandbox that
  deep, those tests call [`Test.skip`].

[`bin/cosmic`]: ../bin/cosmic
[`bin/zig`]: ../bin/zig
[`Check.Checked.narrowed`]: ../lang/check/init.tl
[`Child.Options`]: ../cosmic/child/init.tl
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
[`doc/performance.md`]: performance.md
[`FactWraps.once`]: ../lang/fact_wraps.tl
[`Fake.given`]: ../cosmic/fake/init.tl
[`Fake.place`]: ../cosmic/fake/init.tl
[`Fake.reply`]: ../cosmic/fake/init.tl
[`Fs.data_dir`]: ../cosmic/fs.tl
[`Fs.mkdtemp`]: ../cosmic/fs.tl
[`Fs.program_cache_dir`]: ../cosmic/fs.tl
[`Fs.save`]: ../cosmic/fs.tl
[`Fs.write`]: ../cosmic/fs.tl
[`Fuzz.inputs`]: ../cosmic/fuzz.tl
[`Fuzz.label`]: ../cosmic/fuzz.tl
[`Fuzz.more`]: ../cosmic/fuzz.tl
[`Fuzz.target`]: ../cosmic/fuzz.tl
[`Fuzz.targets`]: ../cosmic/fuzz.tl
[`importer.checked_tool`]: ../internal/build/importer.tl
[`internal.build.c`]: ../internal/build/c/init.tl
[`internal.build.checked_reach`]: ../internal/build/checked_reach.tl
[`internal.build.closure_store`]: ../internal/build/closure_store.tl
[`internal.build.code_walk`]: ../internal/build/code_walk.tl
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
[`internal.build.test_child`]: ../internal/build/test_child.tl
[`internal.build.test_coverage`]: ../internal/build/test_coverage.tl
[`internal.build.test_hits`]: ../internal/build/test_hits.tl
[`internal.build.test_returns`]: ../internal/build/test_returns.tl
[`internal.build.test_sandbox_probe`]: ../internal/build/test_sandbox_probe.tl
[`internal.build.test_sandbox`]: ../internal/build/test_sandbox.tl
[`internal.build.test_selection`]: ../internal/build/test_selection.tl
[`internal.build.test_settle`]: ../internal/build/test_settle.tl
[`internal.build.test_setup`]: ../internal/build/test_setup.tl
[`internal.build.test_worker`]: ../internal/build/test_worker.tl
[`internal.build.tree_checks`]: ../internal/build/tree_checks/init.tl
[`internal.cosmic.symbols`]: ../internal/cosmic/symbols.tl
[`internal/build/declared_key.tl`]: ../internal/build/declared_key.tl
[`internal/build/disk_fixture.tl`]: ../internal/build/disk_fixture.tl
[`internal/build/dispatch_sites.tl`]: ../internal/build/dispatch_sites.tl
[`internal/build/dispatched_features_test.tl`]: ../internal/build/dispatched_features_test.tl
[`internal/build/fact_hook_tool_test.tl`]: ../internal/build/fact_hook_tool_test.tl
[`internal/build/findings.tl`]: ../internal/build/findings.tl
[`internal/build/fix/format_speed_test.tl`]: ../internal/build/fix/format_speed_test.tl
[`internal/build/harness_epoch_test.tl`]: ../internal/build/harness_epoch_test.tl
[`internal/build/power_loss_checked_test.tl`]: ../internal/build/power_loss_checked_test.tl
[`internal/build/power_loss_test.tl`]: ../internal/build/power_loss_test.tl
[`internal/build/rebuild_lock_tool_test.tl`]: ../internal/build/rebuild_lock_tool_test.tl
[`internal/build/simulation_checked_test.tl`]: ../internal/build/simulation_checked_test.tl
[`internal/build/stamp.tl`]: ../internal/build/stamp.tl
[`internal/build/test.tl`]: ../internal/build/test.tl
[`internal/build/test_key.tl`]: ../internal/build/test_key.tl
[`internal/build/test_state.tl`]: ../internal/build/test_state.tl
[`internal/build/zig.tl`]: ../internal/build/zig.tl
[`internal/ci/capabilities.json`]: ../internal/ci/capabilities.json
[`internal/ci/changed_tests.tl`]: ../internal/ci/changed_tests.tl
[`Json.diff`]: ../cosmic/json.tl
[`lang.boundary_checks`]: ../lang/boundary_checks.tl
[`lang.check_programs`]: ../lang/check_programs.tl
[`lang.checker_declarations`]: ../lang/checker_declarations.tl
[`lang.codegen`]: ../lang/codegen.tl
[`lang.compile_grammar`]: ../lang/compile_grammar.tl
[`lang.fact_wraps`]: ../lang/fact_wraps.tl
[`lang.speed`]: ../lang/speed.tl
[`lang.standard_text`]: ../lang/standard_text.tl
[`lang/check_assigned_fuzz_test.tl`]: ../lang/check_assigned_fuzz_test.tl
[`lang/check_flow_fuzz_test.tl`]: ../lang/check_flow_fuzz_test.tl
[`lang/check_total_fuzz_test.tl`]: ../lang/check_total_fuzz_test.tl
[`Poll.run`]: ../cosmic/poll.tl
[`Proc.relaunch`]: ../cosmic/proc.tl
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
