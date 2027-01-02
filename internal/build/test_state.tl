--- Types shared by a run of `cosmic test`. Both the test-keying code ([`internal.build.test_key`]) and the runner
--- ([`internal.build.test`]) read and write these types. The module holds no functions, only a record of types.
---
--- Callers import it with `local type`, which Teal erases, so nothing requires it at run time and it is not part of
--- the harness (internal/build/harness_epoch.tl). The keying code names the fields it reads, so adding a field for
--- the runner does not change any digest. Renaming a field that the keying code reads requires editing that code,
--- which changes the digest.

local type Child = require("cosmic.child")
local type Coverage = require("cosmic.coverage")
local type Sqlite = require("cosmic.sqlite")
local type dispatch_sites = require("internal.build.dispatch_sites")
local type closure_store = require("internal.build.closure_store")
local type declared_key = require("internal.build.declared_key")
local type host_requires = require("internal.build.host_requires")
local type importer = require("internal.build.importer")
local type shared_verdicts = require("internal.build.shared_verdicts")
local type test_inputs = require("internal.build.test_inputs")
local type test_sandbox = require("internal.build.test_sandbox")
local type worker = require("internal.build.test_worker")

local record test_state
  --- One verdict ever reached, by key.
  record Verdict
    passed: boolean
    run_at_ns: integer
    --- How long the run that reached this verdict took, so a test
    --- settled from it still has a duration to give `runs`.
    elapsed_ns: integer
  end

  --- A folded line from a row of hits, shared across rows that repeat it. Holds its `text` as this checkout keeps it
  --- (as received, or "" for a path this checkout does not own), the `path` it names, and `left`, the reason if
  --- folding omitted the module's lines ("" if none).
  record SharedLine
    text: string
    path: string
    left: string
  end

  --- How many tests this run ran, and how many it settled from a
  --- verdict that still stood.
  record Tally
    mut ran: integer
    mut cached: integer
    --- Of the cached verdicts, how many came from another checkout ([`internal.build.shared_verdicts`]).
    mut shared: integer
    --- Of the tests that ran, how many have no cache key and run every time (modules that reach a network beyond
    --- loopback or read a link outside the tree).
    mut every: integer
    --- Of the tests that ran, how many passed after calling [`Test.skip`] because this host could not check them. No
    --- verdict is kept for them, so they run every time.
    mut skipped: integer
    --- Of the tests that ran, how many passed without calling `assert` ([`worker.Judgement.unchecked`]). No verdict
    --- is kept for them, and a held run fails them.
    mut unchecked: integer
    --- Of the chosen tests, how many are not applicable because their module requires a feature this platform never
    --- has ([`host_requires`]). They neither run nor use a cached verdict, and no verdict is kept for them. Counted
    --- in the run's total, not in `ran` or `cached`.
    mut na: integer
  end

  --- How a run is bounded, from the command line and the environment.
  record Limits
    --- Each test's deadline, in nanoseconds, on the tree's reference host.
    mut timeout_ns: integer
    --- How many times slower this host runs a test (COSMIC_TEST_SLOWDOWN, defaults to 1). Each test's deadline is
    --- multiplied by this factor.
    mut slowdown: integer
    --- How many workers run at once.
    mut jobs: integer
    --- Nanoseconds from the run's start during which it may start tests (`--deadline`, COSMIC_TEST_DEADLINE),
    --- or nil if there is no deadline.
    mut starts_for_ns?: integer
    --- The deadline on the monotonic clock, once the run has started.
    mut deadline_ns?: integer
  end

  --- One test the run has to run: no verdict stands for it.
  record Job
    m: importer.Module
    --- True if the test's worker was never started because a requirement of its module is absent. The test has no
    --- key, which is no reason to say it runs every time.
    unrun?: boolean
    name: string
    id: string
    --- The directory the runner made for the test, holding `real` and `tmp` (a link to `real`). Removed once the test
    --- passes.
    mut scratch?: string
    mut tmp?: string
    --- True if the test's worker makes the test's directory in its own tmpfs ([`test_sandbox.Plan`]'s `own_scratch`),
    --- so the runner has no scratch directory.
    mut own_scratch?: boolean
    --- The descriptor the worker relays its profiles on ([`worker.Command`]'s `profile_fd`), or nil if not set.
    mut profile_fd?: integer
    --- The sandbox plan for the worker, when sandboxed ([`internal.build.test_sandbox`]).
    mut plan?: test_sandbox.Plan
    --- For a sandboxed test, the key its verdict is reached under, over its declared inputs as they were before the
    --- test started ([`internal.build.declared_key`]). Nil for a test that reaches a network beyond loopback, or for
    --- an unsandboxed run.
    declared?: string
    mut passed?: boolean
    mut handle?: Child.Handle
    mut started_ns?: integer
    mut deadline_ns?: integer
    --- Where its worker's processes waited when it ran past its deadline ([`internal.build.test_worker`]'s `waited`).
    mut waited?: string
    --- For a test that runs the program, its key with the program's modules left out ([`internal.build.test_key`]'s
    --- `observed_lookup`). Nil for any other test.
    rest_key?: string
  end

  --- What a test that runs the program read when it last passed ([`Observed`]): the modules (one per line), their
  --- digest at that time, when the test passed, and how long it took.
  record ObservedPass
    names: string
    digest: string
    run_at_ns: integer
    elapsed_ns: integer
  end

  --- Summary of a run's tests that run the program ([`Recording.observed`]): how many were to run, and how many stood
  --- (or would have stood) on the modules they read when they last passed.
  record Observed
    --- What each test that passed earlier read, keyed by its key with the program's modules left out.
    known: {string:ObservedPass}
    --- True if a test stands on what it read. False under COSMIC_TEST_OBSERVED=0.
    stands: boolean
    --- How many tests that run the program were to run, and of those how many read modules that are as they were.
    mut ran: integer
    mut would: integer
    --- Of the tests that ran and passed: how many reported what they read, how many read every module (by the first
    --- reason), and how many named modules in all.
    mut told: integer
    mut all: mut {string:integer}
    mut names: integer
    --- Why a record of what a test read was not kept, or why kept records were not read (the first time), or "".
    --- Because this only spares a later run from running the test, it does not fail the run.
    mut unkept: string
  end

  --- Why a module's tests are not run on this host: a requirement of the module ([`host_requires`]) that this host
  --- lacks.
  record Unmet
    --- "na" if the platform never has the requirement, "skipped" if this host lacks it, or "refused" if its name
    --- breaks the table's rules.
    kind: host_requires.Kind
    --- The requirement and why, as the report says it.
    why: string
  end

  --- What the sealed databases of a run are made from (`sealing_for`).
  record Sealing
    --- The run's own directory, open to the user a sandboxed worker runs as,
    --- where each sealed database and the program's own are written.
    directory: string
    --- The program's own database, written in `directory`.
    program: string
    --- What each module of the program's own database requires, keyed by module path. Read the first time a database
    --- is narrowed ([`internal.build.test_key`]'s `library_of`).
    mut library_requires?: {string:{string}}
  end

  --- Everything a finished job's verdict is recorded into.
  record PlanMade
    plan: test_sandbox.Plan
    scratch: string
  end

  --- One test's share of a violation a checked run met.
  record MetViolation
    key: string
    test: string
    count: integer
  end

  --- What a run has made of the hits its workers reported ([`internal.build.test_hits`]'s `take`).
  record Taking
    --- The lines the run's tests hit, by path.
    hits: Coverage.Tally
    --- Hits in the core's C when the tree is not cosmic's own. Kept out of every record of the run.
    unowned: Coverage.Hits
    --- The text each module's lines are numbered in ([`internal.build.test_hits`]'s `identities`).
    identities: {string:string}
    --- The folded result for each table of lines that [`worker.decode`] shares among reports, once folded into
    --- `hits`. Specific to one run, because a table folded into another run's `hits` is not in this run's `hits`.
    folded: mut {worker.Lines:FoldedLines}
    --- Why the hits of a module could not be placed at its lines, by path.
    unplaced: mut {string:string}
  end

  --- One module's lines, folded into a run's hits.
  record FoldedLines
    --- Its line of a test's row of hits.
    row: string
    --- True if every line is a line of the module. An instruction's line number can be past the last line.
    whole: boolean
  end

  --- What a worker's load, or its test, came to, once taken.
  record Taken
    --- This part of the test's row of hits, one line per module, in parts to join. The parts are strings held by
    --- every test that hit the same lines.
    rows: {string}
    --- True if every line was placed. If any line was not placed, the test's row lacks lines the test reached.
    whole: boolean
  end

  --- The hits of one load (`from`, the single table [`worker.decode`] returns for every report that spells them
  --- alike) and the joined half of the row they came to.
  record LoadTaken
    from: {string:worker.Lines}
    row: string
    whole: boolean
  end

  --- Every module of the tree, the same by path, and the file of each declaration by its import path.
  record Others
    modules: {importer.Module}
    by_path: {string:importer.Module}
    declarations: {string:string}
  end

  record Recording
    records: Sqlite.Handle
    root: string
    -- The binary's runtime identity and the digest of its data tables.
    mut runtime: string
    run_at_ns: integer
    run: integer
    failures: mut {string}
    errors: mut {string}
    --- Each skipped test's id and why ([`Test.skip`], or a requirement of
    --- its module the host lacks), as "<id>: <reason>".
    skips: mut {string}
    --- Each test that passed without calling `assert`, by id.
    unchecked: mut {string}
    --- What each test that passed deliberately without checking
    --- ([`Test.passed_unchecked`]) said, one entry per test.
    deliberate: mut {string}
    --- Each property that stopped drawing at its time limit, with what it drew of what was asked, as a line of its
    --- worker's output says it ([`test_report.stopped_prefix`]). One entry per line.
    stopped: mut {string}
    --- Under `FUZZ_CASE`: how many properties checked the case, and the slugs of those that skipped it, as reported
    --- by passing tests on lines of their workers' output ([`test_report.case_prefix`]).
    mut cases_checked: integer
    cases_skipped: mut {string}
    --- Whether the run is held ([`internal.build.test_setup.Run.held`]).
    held: boolean
    --- The requirements the run's leg promises and the leg's name ([`internal.build.test_setup.Run.promises`],
    --- [`internal.build.test_setup.Run.leg`]). The run fails a test that skips with a promised requirement ([`Test.skip`]'s
    --- `need`).
    promises: {string}
    leg: string
    --- Each not applicable test's id and why, in the same shape.
    nas: mut {string}
    --- The modules whose requirements ([`host_requires`]) are not all present on this host, keyed by path, with what
    --- each reported. Their tests are not started and have no key.
    unmet: mut {string:Unmet}
    --- What the host reported for each module's requirements, by path, as
    --- its key holds them: each present result's name and key text. Empty
    --- for a module that requires nothing.
    answered: mut {string:mut {string:string}}
    --- What each failing test printed, by its id.
    outputs: mut {string:string}
    --- Whether the run shows what a passing test printed (`--show-output`).
    show_output: boolean
    --- What each test that ran and passed printed, by test id, when `show_output` is set. Only tests that printed
    --- something are included.
    shown: mut {string:string}
    --- How many tests ran, passed and printed something a run without `show_output` does not show.
    mut printed: integer
    --- Each failing test's `<file>:<name>` selector, by its id: what
    --- `cosmic test` takes to run that one test again.
    reruns: mut {string:string}
    --- Each failing test's id, keyed by its entry in `failures`. The id is carried here rather than parsed back out
    --- of text that may contain spaces from a path.
    failed: mut {string:string}
    --- What the run has made of its workers' hits, including the lines its tests hit.
    taking: Taking
    --- Each test's row of hits, in parts to join: its load's hits, then one line per module the test hit. The parts
    --- are strings held by every test that hit the same lines. Joined, the rows of a run take hundreds of megabytes.
    --- Shared verdicts keep them as they stand ([`shared_verdicts.settle`]).
    by_test: mut {string: {string}}
    --- Whether the tree is cosmic's own, whose C a test's hits can be
    --- read against ([`internal.build.dispatch_sites`]).
    own_tree: boolean
    --- Paths whose credited hits were dropped, each with the reason, which makes the coverage figure partial. Uses
    --- [`internal.build.test_report`]'s `other_text` when hits were numbered in another text or in a row too old to
    --- name one.
    stale: mut {string:string}
    --- The bytecode each module's instructions are numbered in, by path ([`internal.build.test_hits`]'s
    --- `code_identities` of the basis' `stripped`). Built the first time a row is spelled or credited, and nil until
    --- then.
    mut codes?: {string:string}
    --- Whether a progress line has said where every test's time is.
    mut timed: boolean
    tally: Tally
    --- Whether the run is checked (`--check-types`), and what its workers reported for values that crossed a typed
    --- boundary with a kind the declared type does not admit (`take_violations`). Together with the violation fields
    --- below, this records each distinct violation by key, the order first met, the test that first met it, and how
    --- many the workers kept no record of.
    checks: boolean
    --- The directory each worker writes its profile into, or nil if not set ([`worker.Invocation`]'s `profile`).
    profile?: string
    --- What a bench run asks each worker to time ([`worker.Invocation`]'s `bench`), or nil if the run times nothing.
    bench?: string
    --- The timings of a bench run's benches, by test id, as their workers reported them.
    timings?: mut {string:worker.Timing}
    --- What a checked run's keys hold beside the bytes ([`declared_key.Spec`]'s `checks`), or nil for an ordinary
    --- run.
    mut checks_part?: string
    --- The file of each module of the tree, by its name, which a traceback
    --- names a frame by.
    files: mut {string:string}
    violations: mut {string:worker.Violation}
    violation_order: mut {string}
    violation_tests: mut {string:string}
    mut violations_dropped: integer
    --- How many reads of a narrowed place and how many typed parameters this run's compile wrote a check for
    --- ([`importer.Result`]'s `fact_wraps`), summed over the tree, or 0 for an unchecked run.
    fact_wraps: integer
    parameter_checks: integer
    --- The number of modules a checked run compiled without its checks, because no selected test loads them
    --- ([`importer.Result`]'s `unchecked`).
    modules_unchecked: integer
    --- Which test met which violation and how often (`take_violations`): one row per test and distinct violation, in
    --- the order met (unlike `violation_tests`, which names only the first test to meet each violation).
    violation_met: mut {MetViolation}
    --- The number of violations reported by each test that met any, including violations its worker did not record,
    --- and the seconds each test ran.
    violators: mut {string:integer}
    violator_ns: mut {string:integer}
    --- The time each test executed in this run took, by test id. A run cut short by its deadline uses these times to
    --- list its slowest tests.
    ran_ns: mut {string:integer}
    --- The number of jobs left unstarted by `--bail` after the first failure or by the deadline after it passed
    --- (`run_jobs`). These tests have no verdict, pass or fail, and appear in no figure of the tally.
    mut not_run: integer
    --- The reason the run stopped starting tests, as shown in the summary: "the first failure" or "the deadline", or
    --- nil if nothing stopped it.
    mut stopped_by?: string
    --- The verdicts every checkout shares, or nil, and what the run owes
    --- them when it ends.
    mut shared?: shared_verdicts.Cache
    owed: shared_verdicts.Owed
    --- The identifier for this checkout among the rows it shares (`checkout_id`).
    origin: string
    --- Each selected module's effective inputs, by path, and the program
    --- running the tests, which `tool` declares.
    effective: mut {string:test_inputs.Effective}
    mut tool?: {string}
    --- Whether each worker runs sandboxed ([`internal.build.test_sandbox`]): true if the switch does not turn
    --- sandboxing off and the kernel supports it. When true, `effective` holds every selected module's inputs, and
    --- `views` holds the environment given to its workers, by module path.
    mut sandbox: boolean
    --- The prefix to rerun a single test as this run ran it: the switch given to the run ([`test_sandbox.mode`]), or
    --- "" if unset.
    rerun_prefix: string
    views: mut {string:{string:string}}
    --- Inputs that key each verdict ([`internal.build.declared_key`]): the digests of the tree's files taken by this
    --- run, and the identity of the code that compiles ([`internal.build.code_identity`]) followed by the running
    --- tool's `compiled_by`. A key includes that identity only if its closure reads it
    --- ([`declared_key.reads_compiler`]).
    mut digests?: declared_key.Digests
    mut compiler?: string
    --- The host identity included in every key ([`declared_key.host_identity`]), what the host has installed
    --- (included only in keys of modules given the system's paths, [`declared_key.system_identity`]), and why each
    --- module whose tests have no key has none, except the network, by module path.
    mut host?: string
    mut system?: string
    --- The processor's features ([`declared_key.host_cpu`]), which only
    --- the key of a module that declares `cpu_features` holds.
    mut cpu?: string
    --- The harness's epoch (internal/build/harness_epoch.tl), included in every key in place of the harness's code,
    --- and the per-worker timeout ([`Limits.timeout_ns`]). Every key includes the timeout because a test that passes
    --- under a longer timeout might not pass under a shorter timeout. A module's own `timeout` or starting this
    --- program can lengthen the timeout, and the host's slowdown ([`Limits.slowdown`]) multiplies it (`timeout_ns_of`
    --- of internal/build/test_key.tl).
    mut epoch: string
    mut timeout_ns: integer
    mut slowdown: integer
    --- The identity of this program for tests that run it ([`declared_key.program_identity`]), computed once a key
    --- needs it (`program_of`).
    mut program?: string
    --- The digest of the code that writes a closure store (`Harness`),
    --- and the set of the modules of the tree the binary carries, which
    --- a worker's loads are held to ([`worker.judge`]).
    mut store_salt: string
    mut carried: mut {string:boolean}
    --- If an artifact runs the tests (the tree's tool or a portable cosmic), the identity of what runs its core
    --- ([`declared_key.launcher_identity`]), included in every key. Nil if a host program runs the tests.
    mut launcher?: string
    --- How this run keyed `launcher`, and `program` once a key included it ([`declared_key.launcher_seed`]). Workers
    --- permitted to run this program receive this value in COSMIC_TEST_LAUNCHER, so a `cosmic test` they start does
    --- not read the program again to key it.
    mut launcher_seed?: string
    --- The program split into two parts ([`declared_key.program_parts`]), computed the first time a test that runs
    --- this program is about to run, or false if it cannot be split (no artifact). Also holds what this run says of
    --- the tests that run this program ([`internal.build.test_key`]'s `observed_lookup`).
    mut program_parts?: declared_key.ProgramParts
    mut program_parts_tried?: boolean
    mut observed?: Observed
    --- Whether this run takes account of those reads ([`internal.build.test_key`]'s `observes`), nil until asked.
    mut observing?: boolean
    unkeyed: mut {string:string}
    --- Whether each module's workers can be kept from running this
    --- program (`can_forbid`), by module path.
    forbiddable: mut {string:boolean}
    --- Locations of the host caches declared by each module ([`internal.build.caches`]), by module path, as
    --- `caches_of` resolves them.
    caches: mut {string:{string}}
    --- Each selected module's import closure, by path: the module names that its worker restricts `require` calls to
    --- ([`test_inputs.modules`], [`internal.build.test_worker`]).
    closures: mut {string:{string}}
    --- The requires a closure does not follow, which produce no module that a worker loads
    --- ([`internal.build.test_key`]'s `type_only_imports`).
    mut type_only: {string:{string:boolean}}
    --- The tree modules required by each declaration, which are also included in any closure that contains that
    --- declaration ([`internal.build.test_key`]'s `declaration_modules`).
    mut declared_modules: {string:{string}}
    --- Each module's import closure as a set of module names, built as a verdict needs it (`closure_set`).
    closure_sets: mut {string:mut {string:boolean}}
    --- The sandbox plan of the first worker started for each module, by path, and the scratch directory it was made
    --- for. Later workers for the module rebind that plan to their own scratch directory ([`test_sandbox.rebind`]).
    plans: mut {string:PlanMade}
    --- The hits of the loads the latest workers reported, as taken ([`LoadTaken`]).
    loads_taken: mut {LoadTaken}
    --- Each line from shared cache rows used by this run, keyed by the line as stored in the row
    --- ([`shared_verdicts.Found`]'s `kept`), once [`internal.build.test`] has folded it into `hits`. A line repeated
    --- across rows, as most lines are, is read once.
    shared_folded: mut {string: SharedLine}
    --- For each module whose hits a pure-store worker numbered by instruction, the source line of each instruction
    --- and the definition line of each function, by path. Read from the projection when each module is first met.
    instruction_lines: mut {string:{integer}}
    defined_lines: mut {string:{integer:integer}}
    --- The lines of the core's C that turn on the processor's features,
    --- made once a run when a test first needs them
    --- ([`internal.build.dispatch_sites`]). Nil until then; empty in a core without
    --- native coverage, which names no function.
    mut dispatched?: {dispatch_sites.Reach}
    --- The text of the core's C as the run started ([`internal.build.c_functions`]'s `texts`), by path. Nil in a tree
    --- whose tests are not held to it.
    c_texts?: {string: string}
    --- Every module of the tree, by path, sorted. A worker refuses to `require` any of these modules outside its
    --- closure ([`internal.build.test_worker`]).
    tree_names: mut {string}
    --- The file of each declaration of the tree, by its import path; nil until the tests are keyed.
    mut tree_declarations?: {string:string}
    --- Modules required by each module in a project's tree that are not in that tree, by module path. Nil in cosmic's
    --- own tree, which lacks nothing that the program carries ([`internal.build.test_key`]'s `library_of`).
    mut required_elsewhere?: {string:{string}}
    --- The address of the import-closure store for each selected test and example module that does not declare
    --- `store`, by path. Workers receive this store at their build directory's cosmic.db or attach it unsandboxed
    --- ([`internal.build.closure_store`]'s `write`). Also tracks the projection the store is derived from, its basis,
    --- and each store built or found in this run, by address (`store_at`). A key holds a store by its address, which
    --- determines all of its bytes.
    stores: mut {string:string}
    --- Data a run of selected modules needs to distinguish the other modules' stores from stores no module names
    --- ([`internal.build.test_key`]'s `sweep_others`). Nil in a run of all modules, and in a run that left tests out
    --- of its build.
    mut others?: Others
    --- State needed to seal databases for workers that run on a sealed database, created the first time one is
    --- needed: the directory they are written in and the program's own database written there (`sealing_for`), plus
    --- the reason there is none, or nil before it is created.
    mut sealing?: Sealing
    mut sealing_trouble?: string
    --- The path of the sealed database of each closure store, by its
    --- address (`sealed_for`).
    mut sealed: mut {string:string}
    --- How many sealed databases this run wrote, their bytes, and the time
    --- taken (`sealed_for`).
    mut sealed_written: integer
    mut sealed_bytes: integer
    mut sealed_ns: integer
    mut projection?: string
    --- The path of the projection's `uses` keyed by source module, made
    --- by the first store this run writes (`extraction_for`); nil
    --- until then.
    mut extraction?: string
    mut basis?: closure_store.Basis
    built: mut {string:string}
    --- The address of the store with no modules, which the census names. It holds what every closure store shares:
    --- the schema, as the code that writes it lays it out, and the `meta` rows each store keeps.
    mut base_store?: string
    --- The core the stores' addresses are
    --- salted with: the runtime's identity, less the run's other parts.
    mut store_runtime?: string
    --- The identity of the core the run's workers run ([`declared_key.runtime_identity`]),
    --- which the key of a worker on a sealed database holds in place of the
    --- launcher (`seals`).
    mut core?: string
    --- The digests of the program's modules and of its declarations that the tree lacks (`library_digest`).
    mut library?: { modules: string, declarations: string }
    --- The test module for each pure store, by store address ([`internal.build.closure_store`]'s `write` takes it as
    --- `own`). Absent for stores that are not pure.
    store_owns: mut {string:string}
    --- The addresses of full stores written without their text ([`closure_store.write`]'s `bare`).
    store_bare: mut {string:boolean}
    --- How many of them this run wrote, their bytes, and the time taken.
    mut written: integer
    mut written_bytes: integer
    mut writing_ns: integer
  end
end

return test_state
