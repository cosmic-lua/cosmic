# 0002 one companion file, one runner

status: accepted

## context

A module of the standard library has up to four companions, and each
followed its own layout and runner:

- tests: `local function test_*` in `<module>_test.tl`, run by
  `cosmic test`;
- fuzz properties: [`Fuzz.run`] called from a `test_*` of
  `<module>_fuzz_test.tl`, run by `cosmic test` at `FUZZ_ITERS` inputs
  and by the weekly `fuzz.yml` at many;
- examples: the record `Example` that `<module>_example.tl` returns, run
  by `cosmic test` and shown by `cosmic docs`;
- benches: `bench.case` calls in a script under `bench/`, run by hand as
  `bin/cosmic bench/<suite>.tl` on `bench/harness.tl`, and by nothing
  else.

A new module (cosmic.git) needed all four, in three layouts and three
runners. A bench that no test runs rots: a renamed function breaks it,
and nothing says so until someone times it.

## decision

A test, a fuzz property, an example and a bench are one thing: a body
that the runner calls with its inputs. What differs is what the runner
gives the body and what it keeps of the call.

1. **Benches live beside their module, as functions of its test file.**
   A top-level `local function bench_<name>(b: Bench.B)` in a
   `*_test.tl` file is a bench. Its body runs its operation `b.n` times.
   Work before the loop is setup. `b.reset()` restarts the clock after
   it. Setting `b.bytes` to the bytes one operation reads gives a rate.
   The runner finds `bench_*` as it finds `test_*`: by the name alone.
2. **`cosmic test` runs each bench once.** In a plain run, a bench is a
   test with `b.n` 1. It fails when it raises, its verdict stands like a
   test's, and its time is in the run's list of longest tests. A bench
   cannot rot unnoticed, and a slow one is seen.
3. **`cosmic test --bench [selector...]` times them.** It is a mode of
   `cosmic test`, not a verb of its own. It selects only the `bench_*`
   functions of what the selectors name and runs each whatever verdict
   stands, one worker at a time. Each worker runs the body once as a
   test. Then, with coverage off, it increases `b.n` until a batch takes
   the target time (`--target-ms`, 50) and times `--rounds` batches (6).
   It prints the fastest and the median ns per operation of each, or one
   JSON object per bench with `--json`. Selectors, the sandbox,
   policies, deadlines and reruns are `cosmic test`'s.
4. **Fuzz properties are functions by prefix too.** A top-level
   `local function fuzz_<name>(): Fuzz.Target` returns [`Fuzz.target`]
   for the property. The runner checks it with [`Fuzz.run_target`] in
   the test's directory. `cosmic test` checks it at a few inputs
   (`FUZZ_ITERS`, 64). `cosmic test --fuzz-deep` draws many (10000, for
   at most `FUZZ_SECONDS` 120 each), whatever verdict stands. The weekly
   `fuzz.yml` runs `--fuzz-deep`. The target is a class that only
   cosmic.fuzz makes and reads, because the checker narrows a class with
   `is` only inside its module and refuses a cast from the `any` a
   worker receives. A generator (`gen` on [`Fuzz.Property`]) is a value that
   another body can draw from. [`Fuzz.inputs`] returns a property's
   corpus and the first `n` inputs a run draws, so a bench in the same
   file can time the module on them. A fuzz failure stays in the corpus,
   so it is both a test input and a bench input. A `fuzz_*` function
   that builds its properties in a loop returns them all with
   [`Fuzz.targets`].
5. **Examples keep their own file.** An example is documentation that
   `cosmic docs` shows and a built program carries. It stays the record
   `Example` that `<module>_example.tl` returns, run as a test. A
   function of a test file is not shipped, so an `example_*` prefix
   there would show nothing.
6. **`cosmic test --bench --against <old-binary>` compares two builds.**
   Each binary runs its own copy of the chosen test files, copied out of
   the checkout with the tree modules they require and the testdata/
   they name. Each side's `require("cosmic.*")` then loads its own
   built-in standard library. The two binaries alternate, one child each
   per round, for `--rounds` rounds (20, at least 6). [`Bench.compare`]
   pairs the rounds into a ratio, a 95% band and a verdict. The new side
   is the program that runs the command. A copy of a test file from
   cosmic's own tree is checked as a project file, which the tree's
   markers do not excuse. In the tree, `--against` takes a commit or a
   checkout instead. Each side runs in its own checkout with its own
   tool ([`internal/build/test_against.tl`]).
7. **A run keeps no history of its times.** A bench run prints its
   timings, and `--against` times both sides each time, so its band
   holds what changed on the machine meanwhile. A store of earlier
   rounds (`results.db`) and a comparison against it were dropped on
   2026-12-24 to keep the runner small. The agent evals keep a database
   of their own (eval/runs.tl).

Each module follows this layout:

- `<module>.tl` for the module.
- `<module>_test.tl` for its `test_*`, `bench_*` and `fuzz_*` functions.
- `<module>_<topic>_test.tl` when one file grows too long or needs
  another policy (such as a bench of a large fixture).
- `<module>_example.tl` for what the docs show.

## rejected alternatives

- **A file kind per companion** (`<module>_bench.tl` as `_example.tl` is):
  a new kind is a new glob in the build's kinds, a new tail and a new
  runner path, and it keeps four layouts where one does.
- **A bench as a script that returns its entry point**, as `bench/` had:
  `cosmic test` cannot run a script, so nothing runs it until someone
  times it.
- **A `cosmic bench` verb**: a verb is a spec, a help page and a
  dispatch entry for what one flag of `cosmic test` says, and the two
  would drift.
- **Timing in a plain `cosmic test`**: a run of the whole suite runs many
  workers at once, under coverage, and its times are noise. A bench is
  timed only when asked, one worker at a time, with coverage off for the
  timed batches.

## consequences

- `bench/` empties into the modules' test files, and
  `bench/harness.tl`'s statistics move to [`cosmic.bench`], where a
  project's own benches use them too. Its `--against` is
  `cosmic test --bench --against` ([`internal/build/test_against.tl`]).
- A bench that needs a fixture declares it with the module's
  [`Test.policy`], like any test. A bench cannot read the tree without
  saying so.
- A bench's setup runs on every plain `cosmic test` once its verdict
  moves. Put a costly fixture in the body before `b.reset()`, not at the
  file's top level, where it would cost every test of the file.
- Comparing two binaries needs both to have `cosmic test --bench`.

[`Bench.compare`]: ../../cosmic/bench.tl
[`cosmic.bench`]: ../../cosmic/bench.tl
[`Fuzz.inputs`]: ../../cosmic/fuzz.tl
[`Fuzz.Property`]: ../../cosmic/fuzz.tl
[`Fuzz.run_target`]: ../../cosmic/fuzz.tl
[`Fuzz.run`]: ../../cosmic/fuzz.tl
[`Fuzz.target`]: ../../cosmic/fuzz.tl
[`Fuzz.targets`]: ../../cosmic/fuzz.tl
[`internal/build/test_against.tl`]: ../../internal/build/test_against.tl
[`Test.policy`]: ../../cosmic/test.tl
