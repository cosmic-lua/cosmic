# Comparing two builds

`bin/cosmic test --bench --against <commit or checkout> [selector...]`
times the same `bench_*` functions on two builds of cosmic in
alternating rounds and gives each bench a paired ratio, its 95% band and
a verdict. [`doc/testing.md`](testing.md#benches) says how it works. Run
it with no other build, test run or bench on the host.

These benches measure the tool itself by running cosmic as a child:

- [`cosmic/proc_tool_test.tl`]: the start of the tool past its launcher,
  for an empty program and for ones that load a module.
- [`internal/build/tool_cost_tool_test.tl`]: `cosmic check`, `docs`,
  `uses`, `sql`, `build --host` and `test` in a small project, including
  `test` after an edit, and the start of a program `build --host` wrote.
- [`internal/build/portable_cost_tool_test.tl`]: the build and the start
  of a portable program, and the start of the tool, launcher included.
  It needs a tool that carries every core
  (`bin/zig build boot -Dboot-cores=all`).

These benches time a warm file system cache. They run unsandboxed or
start nothing that is held, so they say nothing of the sandbox's cost.
The band measures the median, so a change in only the slowest runs does
not show in the verdict. Pass `--json` to print every sample. To see
what the host's own noise gives, compare a commit with itself. Set
`--rounds` before a compare, not after its first result. Do not repeat a
compare to get the result you want.

`bench.yml` runs a compare on a GitHub runner when your host is not
quiet, or is not arm64 or a Mac. Start it by hand. The table is at the
end of the last step's log:

```text
gh workflow run bench.yml --ref <branch> -f platform=linux-aarch64 -f benches="cosmic/url_test.tl cosmic/fs_test.tl:bench_list_1000_files"
```

The platforms are `linux-x86_64`, `linux-aarch64` and `macos-aarch64`.
The old side is the commit where the branch left main, or the branch or
whole commit id that `-f against=` names. It takes about 5 minutes, plus
half a minute per bench on Linux and a minute or more on macOS. The
change it finds in 9 of 10 runs:

- `linux-aarch64`, 20 rounds: 3%. 10 rounds: 5%.
- `linux-x86_64`, 20 rounds: 5%. 40 rounds: 3%.
- `macos-aarch64`, 40 rounds: 10%. 20 rounds: 15%.

These figures come from 34 benches of one commit against itself on 3
runners per platform (December 2026), with the change added to the
numbers. A bench that reads or writes files needs a larger change. When
comparing a commit against itself, 1 verdict in 30 was "faster" or
"slower" on Linux and 1 in 17 on macOS. Across many benches, some will
report a change by chance. The first round count for each platform is
its default. Use `-f rounds=` to set another. It builds only the host's
core, so it refuses the benches in `portable_cost_tool_test.tl`.

Comparing an edit to the core's C code times one placement of the code
on each side. A function's address decides how its loops fall across
64-byte cache lines, and an edit can move every function after it. This
alone shifted the time of a vector scan by 10 to 20% in either direction
(December 2026). To judge such an edit on Linux, compare several
placements. Here `../old` is a checkout of the old commit, the edit is
committed, and the hot code is in [`core/json.c`]:

```sh
(
  for tree in . ../old; do
    git -C "$tree" diff --quiet HEAD -- core/json.c || exit 1
  done
  trap 'git restore core/json.c; git -C ../old restore core/json.c' EXIT
  trap 'exit 1' INT TERM
  for pad in 0 16 32 48; do
    for tree in . ../old; do
      {
        echo "__attribute__((naked, used, retain)) static void placement (void) { __asm__(\".skip $pad\"); }"
        git -C "$tree" show HEAD:core/json.c
      } > "$tree/core/json.c"
      (cd "$tree" && bin/zig build boot) || exit 1
    done
    bin/cosmic test --bench --against ../old cosmic/json_test.tl:bench_decode_small
  done
)
```

The script stops at once if either [`core/json.c`] has uncommitted
edits, and restores both files when it exits. Run `bin/zig build boot`
in each tree afterward. The added function never runs. It places `$pad`
bytes before the file's other functions, shifting them and every file of
`core/` and libc linked after it to four offsets 16 bytes apart in a
cache line. The vendored code stays in place. On a 4-CPU cloud
container, each build took half a minute and each comparison took five
minutes.

Treat the edit as faster or slower only when all four comparisons give
that verdict. The mean of their four paired ratios is then the size of
the change. Otherwise no change is shown, though one may still exist. A
single verdict can be host noise: with the same source on both sides,
one of the four reported `slower`.

What a build reads and compiles is a count, not a time. The test in
`internal/build/tool_cost_tool_test.tl` checks that an unchanged build
reads and compiles nothing, and that editing one module's body compiles
only that module and runs only the test that reaches it.

[`cosmic/proc_tool_test.tl`]: ../cosmic/proc_tool_test.tl
[`internal/build/portable_cost_tool_test.tl`]: ../internal/build/portable_cost_tool_test.tl
[`internal/build/tool_cost_tool_test.tl`]: ../internal/build/tool_cost_tool_test.tl

## Timing a tool by hand

Time a copy of the tool, not the tool in its build directory. In another
project, a tool run from its build directory compares itself with its
source checkout, to see whether it must rebuild, before most verbs
(`cosmic f.tl`,
`test`, `build`, `fix`, `pack`, and verbs that read, such as `docs` and
`sql`). It reads the checkout's working database and stats the inputs it
was built from. It skips that check while another run holds the
checkout's rebuild lock, so timing during a test run does not measure
the tool at rest either. A release skips this check, and so does a copy
outside the build directory because a rebuild would not replace it. Time
the copy in a separate project, not in a cosmic checkout.

From the checkout's root:

```sh
cp "$(bin/cosmic-bootstrap --standalone internal/build/paths.tl "$PWD")/bin/cosmic" /tmp/cosmic-timed
cd /some/project && time /tmp/cosmic-timed f.tl
```

Measured on 2026-12-08 (4 cores, `print("hi")` in its own project, calls
counted with `strace -c`): the build directory's tool made 1306 stat and
open calls and took 52 ms per run. The copy made 46 calls and took 27
ms.

[`bin/cosmic`]: ../bin/cosmic

# Finding where time goes

`cosmic --profile <dir> <file.tl|verb> ...` runs a command and records a
profile. It creates `<dir>` and runs the command with
`COSMIC_PROFILE=<dir>`. That variable makes every cosmic process and its
child processes write a profile to `<dir>/<pid>.prof` on exit.
`cosmic test --profile <dir>` records the selected tests.

A timer samples the stack about 1000 times per second of CPU time. Set
`COSMIC_PROFILE_CLOCK=wall` to sample wall time, which includes waits,
and `COSMIC_PROFILE_HZ` to change the rate. Samples include C code: time
in a SQLite step or a string search is charged to that C function under
the Lua line that called it. [`core/profile.h`] describes the file
format. The profiler never overwrites an existing file or writes through
a symbolic link.

A profiled `cosmic test` gives sandboxed workers no access to a host
directory. Instead, each worker and its forked copies relay their
profiles to the runner over a pipe (`COSMIC_PROFILE_FD`), and the runner
writes them as `<pid>-relayed-*.prof`. A cosmic process started by a
sandboxed test, if unheld and with no profile directory of its own,
inherits the relay and relays its profile too. Any other process it
starts writes none.

`cosmic profile <dir>` prints the spans, followed by the functions with
the most self time and total stack time. `--by line` lists lines,
`--by process` lists processes, and `--folded` prints folded stacks for
a flame graph tool.

`--per-process` adds a row under each span for each process that closed
one, so a fanned run shows which worker spent each phase's time.
`--against <old-dir>` shows each span's time beside an older run's, with
the change. A module stored with instruction numbers and no line
information is mapped to its source lines using the working directory's
build. Without a build, a frame shows the instruction (`module:#k`).

The profile also records what a process loads and how much memory it
uses. Each module loaded from the store creates a `[require:<module>]`
span while its chunk runs, so `cosmic profile --by require` lists
modules by load time. Each span records the largest Lua heap measured as
one of its runs closed, and the totals record the peak resident set.

`bin/cosmic test --bench [selector...]` times the `bench_*` functions in
the test files, which cover the standard library's hot paths (JSON,
SQLite, streams, CSV, and more), and prints nanoseconds per operation.
It only measures; no test checks its numbers. doc/testing.md explains
how to write one.

The HTTP server benchmarks are `bench_a_request_on_a_kept_connection`
([`cosmic/http/server_test.tl`]) and, for one wait of the event loop,
`bench_a_byte_passed_between_two_tasks` ([`cosmic/poll_test.tl`]). They
need no load generator. Passing `--against` with a second checkout
compares both sides in alternation:

```sh
bin/cosmic test --bench --against <old> cosmic/http/server_test.tl cosmic/poll_test.tl
```

[`core/json.c`]: ../core/json.c
[`core/profile.h`]: ../core/profile.h
[`cosmic/http/server_test.tl`]: ../cosmic/http/server_test.tl
[`cosmic/poll_test.tl`]: ../cosmic/poll_test.tl
