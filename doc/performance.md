# Comparing two builds

`bin/cosmic test --bench --against <commit or checkout> [selector...]`
times the same `bench_*` functions on two builds of cosmic, in rounds that
alternate, and gives each bench a paired ratio, its 95% band and a
verdict. [`doc/testing.md`](testing.md#benches) says how it works and what
it keeps. Run it with no other build, test run or bench on the host.

The benches of the tool itself, each a run of cosmic as a child:

- [`cosmic/proc_tool_test.tl`]: the start of the tool past its launcher, for
  an empty program and for ones that load a module.
- [`internal/build/tool_cost_tool_test.tl`]: `cosmic check`, `docs`, `uses`,
  `sql`, `build --host` and `test` in a small project, `test` after an edit
  among them, and the start of a program `build --host` wrote.
- [`internal/build/portable_cost_tool_test.tl`]: the build and the start of a
  portable program, and the start of the tool, launcher included. It needs
  a tool that carries every core (`bin/zig build boot -Dboot-cores=all`).

These time a warm file system cache. They run unsandboxed or start nothing
that is held, so they say nothing of the sandbox's cost. The band is of the
median: a change of the slowest runs alone does not show in the verdict,
and `--json` prints every sample. To see what the host's own noise gives,
compare a commit with itself. Set `--rounds` before a compare, not after
its first result, and do not run it again until it says what was hoped for.

`bench.yml` runs a compare on a GitHub runner, for a thread whose own host
is not quiet, or is not arm64 or a Mac. Start it by hand; the table is at
the end of the last step's log:

```text
gh workflow run bench.yml --ref <branch> -f platform=linux-aarch64 -f benches="cosmic/url_test.tl cosmic/fs_test.tl:bench_list_1000_files"
```

The platforms are `linux-x86_64`, `linux-aarch64` and `macos-aarch64`. The
old side is the commit where the branch left main, or what `-f against=`
names, a branch or a whole commit id. It takes some 5 minutes, and then for
each bench half a minute on Linux and a minute or more on macOS. The change
it finds in 9 runs of 10:

- `linux-aarch64`, 20 rounds: 3%. 10 rounds: 5%.
- `linux-x86_64`, 20 rounds: 5%. 40 rounds: 3%.
- `macos-aarch64`, 40 rounds: 10%. 20 rounds: 15%.

These are of 34 benches of one commit against itself, on 3 runners of each
platform (December 2026), with the change put into the numbers. A bench that
reads or writes files needs a larger change. Of a commit against
itself, 1 verdict in 30 was "faster" or "slower" on Linux and 1 in 17 on
macOS: of many benches, some will say so by chance. The first number of
each platform is its default; `-f rounds=` sets another. It builds the host's
core alone, so it refuses the benches of `portable_cost_tool_test.tl`.

A compare of an edit of the core's C times one placement of the code on each
side. A function's address decides how its loops fall across the cache lines
of 64 bytes, and an edit can move every function after it. This alone moved
times of a vector scan by 10 to 20%, in either direction (December 2026).
To judge such an edit on Linux, compare several placements. Here `../old` is
a checkout of the old commit, the edit is committed, and the hot code is in
`core/json.c`:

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

It stops at once where either [`core/json.c`] has uncommitted edits, and puts
both files back when it ends; run `bin/zig build boot` in each tree after it. The added function never runs. It puts `$pad`
bytes before the file's other functions, so it moves them, and each file of
`core/` and libc linked after it, to four places 16 bytes apart in a cache line. The
vendored code keeps its places. A cloud container of 4 CPUs took half a minute
for each build and five minutes for each compare.

Believe the edit made the code faster, or slower, only where all four
compares give that verdict; the mean of their four paired ratios is then the
size of the change. Otherwise no change is shown, which does not say that
there is none. One verdict can be the host's noise: with the same source on
both sides, one of the four said `slower`.

What a build read and compiled is a count, not a time: the test of
`internal/build/tool_cost_tool_test.tl` holds that a build nothing moved
for reads and compiles nothing, and that an edit of one module's body
compiles that module alone and runs only the test that reaches it.

[`cosmic/proc_tool_test.tl`]: ../cosmic/proc_tool_test.tl
[`internal/build/portable_cost_tool_test.tl`]: ../internal/build/portable_cost_tool_test.tl
[`internal/build/tool_cost_tool_test.tl`]: ../internal/build/tool_cost_tool_test.tl

## Timing a tool by hand

Time a copy of the tool, not the tool in its build directory. In a
project that is not cosmic's own, a tool run from its build directory
holds itself to the checkout it was built from before most verbs
(`cosmic f.tl`, `test`, `build`, `fix`, `pack`, and the verbs that read,
such as `docs` and `sql`): it reads the checkout's working database and
stats the inputs the tool was built from, to see whether it must
rebuild. It skips that check while another run holds the checkout's
rebuild lock, so a time taken during a test run there is not one taken
at rest either. A release runs no such check, and neither does a copy
outside the build directory, which a rebuild would not replace. Time the
copy in a project of its own, not in a cosmic checkout.

From the checkout's root:

```sh
cp "$(bin/cosmic-bootstrap --standalone internal/build/paths.tl "$PWD")/bin/cosmic" /tmp/cosmic-timed
cd /some/project && time /tmp/cosmic-timed f.tl
```

Measured on 2026-12-08 (4 cores, `print("hi")` in a project of its own,
calls counted with `strace -c`): the build directory's tool made 1306
stat and open calls and took 52 ms a run; the copy made 46 calls and took
27 ms.

[`bin/cosmic`]: ../bin/cosmic

# Finding where time goes

`cosmic --profile <dir> <file.tl|verb> ...` runs a command and records it.
It makes `<dir>`, then runs the command with `COSMIC_PROFILE=<dir>` set.
That variable makes any cosmic process, and every child it starts, write a
profile to `<dir>/<pid>.prof` as it exits. `cosmic test --profile <dir>`
records the tests it selects. A timer samples the
stack about 1000 times a second of CPU time, or of wall time with
`COSMIC_PROFILE_CLOCK=wall`, which counts waits too
(`COSMIC_PROFILE_HZ` sets the rate). Time in C is seen: a sample in a
SQLite step or a string search is charged to that C function, under the
Lua line that called it. [`core/profile.h`] says what the file holds. It
never writes over a file that is there, nor through a symbolic link.
A profiled `cosmic test` gives a sandboxed worker no directory of the
host's: it and the copies it forks relay their profiles to the runner on
a pipe (`COSMIC_PROFILE_FD`), which writes them there as
`<pid>-relayed-*.prof`. A cosmic a sandboxed test starts, unheld and
with no profile directory of its own, is handed the relay and relays
its profile too; any other process it starts writes none.
`cosmic profile <dir>` prints the spans, then the functions with the most
time of their own and in their stack. `--by line` lists the lines,
`--by process` the processes, and `--folded` prints folded stacks for a
flame graph tool.

`--per-process` adds a row under each span for each process that closed
one, so a fanned run shows which worker spent a phase's time.
`--against <old-dir>` sets each span's time beside an older run's, with
the change. A module the store holds numbered by instruction, with no
line information, is placed at its source lines through the working
directory's build; where there is none, a frame names the instruction
(`module:#k`).

The profile holds what a process loads and how much memory it holds too.
Each module loaded from the store is a span `[require:<module>]` while its
chunk runs, so `cosmic profile --by require`
lists the modules by the time each took. A span records the most the Lua
heap held as one closed, and the totals record the peak resident set.

`bin/cosmic test --bench [selector...]` times the `bench_*` functions of
the test files, which hold the standard library's hot paths (JSON, SQLite,
streams, CSV, and more), and prints nanoseconds per operation. It
measures; no test reads its numbers. doc/testing.md says how to write one.

The HTTP server's own are `bench_a_request_on_a_kept_connection`
([`cosmic/http/server_test.tl`]) and, for one wait of the event loop,
`bench_a_byte_passed_between_two_tasks` ([`cosmic/poll_test.tl`]). They
need no load generator, and `--against` a second checkout compares the
two sides in alternation:

```sh
bin/cosmic test --bench --against <old> cosmic/http/server_test.tl cosmic/poll_test.tl
```

[`core/json.c`]: ../core/json.c
[`core/profile.h`]: ../core/profile.h
[`cosmic/http/server_test.tl`]: ../cosmic/http/server_test.tl
[`cosmic/poll_test.tl`]: ../cosmic/poll_test.tl
