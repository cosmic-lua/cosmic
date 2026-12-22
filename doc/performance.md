# Comparing artifacts

Boot both worktrees before measurement. Keep one coordinator in charge of the
host: no concurrent builds, test suites, fuzzers or benchmarks. Use the same
optimized target/configuration. Then run from either checkout:

```sh
COSMIC_PERF_BASELINE_COMMIT=<full-parent-commit> \
COSMIC_PERF_CANDIDATE_COMMIT=<full-candidate-commit> \
bin/perf <parent-build-directory>/bin/cosmic <candidate-build-directory>/bin/cosmic /new/result/directory
```

Each executable is a checkout's own tool, in the build directory
`bin/cosmic-bootstrap --standalone internal/build/paths.tl <checkout>` prints, not its
[`bin/cosmic`], which is a script that runs it.

[`bin/perf`] uses the pinned bootstrap as one fixed controller. It copies and hashes
both executables, creates four independent fixture trees, and retains all
inputs. The output directory must be new. Allow room for the binaries, working
databases and test closure stores. `COSMIC_BOOTSTRAP` can select a different
controller explicitly; keep it identical throughout a comparison series.

Each workload first compares the parent with itself under labels A/A, then the
parent with the candidate under A/B. Each phase discards three checked warmups
and retains 200 pairs, alternating which side runs first. A fourth argument can
choose a fixed count from 30 through 2000 before measurements begin. Counts below
200 are exploratory and cannot pass. There are no adaptive repeats or early stops. Startup/load samples
batch five fresh processes. This measures warm filesystem caches; cold I/O and
peak RSS are explicitly unmeasured. Child supervision is included identically
on both sides; there is no subtraction of estimated overhead.
An optional fifth argument selects one exact workload name, such as
`embed_portable`; the selection is recorded. Use this to resolve a specific
inconclusive workload with a larger, predeclared sample, keeping the earlier run.

Workloads cover portable/native application and tool startup, first require,
require closure, exact docs, uses, reverse imports, outgoing uses, application
projection/packaging, no-change builds, and a two-test fixture. Full fixture
execution deletes only the working database's `verdicts` rows before timing;
staged inputs stay. Leaf-edit samples use new content each time and require only
the dependent test to rerun. Full repository execution remains a separate gate.
Fixtures deliberately run unsandboxed, with shared compile/verdict caches off;
these measurements establish no sandbox correctness. Automatic boot is disabled.

`metadata.json` identifies retained artifact bytes and host conditions. Each
fixture builds in a directory beside it (`COSMIC_BUILD_HOME` is `<fixture>-build`),
whose `perf/` holds its logs: `perf/runtime.json` records core, target, configuration and SQLite
identities; `compiler.tsv` records the external artifact's compiler identities
through its SQL command. `perf/setup.json` retains untimed setup command results,
and `query-plan.txt` records a representative reverse-import plan. Raw per-phase
observations, including checked warmups, are saved after every pair under
the `perf/` of `aa-a`'s and `ab-a`'s build directories; `raw.json` combines measured observations only. A failing child is
recorded in its fixture's `perf/failure.json`; the latest completed observation
and build counters are retained beside it. Generated files stay outside Git.

The report gives medians, p95s, sample counts, reason codes and uncertainty
intervals. Median bounds use the exact binomial sign ranks with 95% coverage.
Each p95 uses a 97.5% order-statistic interval; subtracting opposite endpoints
of the two intervals gives a conservative joint 95% interval for the p95
change, by Bonferroni. This does not require independence between the two sides
of a pair. Binomial masses are normalized from their mode, so large sample
counts do not underflow at `2^-n`. A missing finite endpoint is encoded as JSON
`null` with an explicit bounded flag; it is never replaced by the sample maximum.

A/A must include zero in both its median and p95-change intervals. Each
statistic has its own A/A resolution (the larger absolute interval endpoint).
A wholly positive candidate interval for either statistic prevents a pass:
its lower bound beyond that statistic's A/A resolution means regression;
otherwise it means inconclusive. The empirical p95 difference alone is not a
veto and is never compared with median uncertainty. A centered-deviation
noise check can also make a comparison inconclusive; it is a heuristic, not
an exact confidence interval for population dispersion.

The sample count is fixed before collecting any observations. The classifier
runs once after each complete A/A and A/B phase; it neither adds samples on a
nonpass nor pools later selected runs into a new nominal confidence claim.
Independent paired observations are assumed. Alternating order reduces drift
but does not prove independence. Confidence applies to each reported statistic,
not jointly to every workload or decision in a suite.

Exit 0 means at least 200 pairs, finite tail bounds, unbiased calibrations and
no detected slowdown at the published resolutions. It does not establish
equivalence or prove zero regression. The candidate-independent numerical,
null and detection validation protocol is in [validation.md](performance/validation.md).
Exit 2 means regression or unresolved measurements; exit 1 means an invalid
command, output or counter. An inconclusive result is not permission to merge:
investigate it and, if another comparison is needed, declare its protocol before
collecting data and retain the earlier result. Do not rerun until a favorable
result appears. Artifact
size growth is recorded and does not fail the gate.

[`bin/perf`]: ../bin/perf

The `fixed-sample-v3` fixture manifest names `aa-a`, `aa-b`, `ab-a`, and
`ab-b`, in that order. A/A and A/B have separate parent trees, so each fixture
belongs to one phase and receives the same warmup and sample commands as its
partner. Reusing the A/A parent for A/B
would append twice as many build-history rows, including through `docs` and
`uses`, despite zero source reads and compilations. This is a logical-state
matching requirement; it does not establish the cause of any past timing.

Every observation, including warmups, records `before` and `after` counters
outside the timed region (including the additional history-count query): compiled, cached, read, verdict, run, and total
build-history rows. Building commands must advance both history counters
exactly once; other commands must leave all counters unchanged. No-op builds
must read and compile zero modules and reuse all six fixture modules. Histories
must match within each pair and across all four trees before A/A and after A/B
at each workload boundary. The phase logs live in the `perf/` of `aa-a`'s build directory and
of `ab-a`'s, respectively.

Leaf edits use the same content sequence in both phases while retaining
distinct observation pair IDs. With the selected workload's one-based index,
`stride = ((pairs + 4) // 2) * 2`, and iteration starting at one (including
warmups), the recorded `leaf_value` is `1000 + index * stride + iteration`.
The initial value is one. Thus each fixture sees new content each time, never
an earlier content-addressed verdict, and both phases see matching inputs.

The actual fixture lifecycle and old shared-parent regression cases run in
[`ci/fixtures/performance_test.tl`], against the release candidate on each
platform and the checked candidate in the checked job. Their 30-pair runs
ignore elapsed times. CI gives these two cases 60 seconds each (150 seconds
for the phase), while each controller child retains its 30-second bound.
The release suite keeps its 10-second per-test deadline; that deadline had
interrupted these process-heavy correctness cases on Linux and macOS. The
checked suite retains its separate 120-second per-test deadline.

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
outside the build directory, which a rebuild would not replace.
[`bin/perf`] copies both tools for this reason. Time the copy in a
project of its own, not in a cosmic checkout.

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
[`ci/fixtures/performance_test.tl`]: ../ci/fixtures/performance_test.tl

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

[`core/profile.h`]: ../core/profile.h
