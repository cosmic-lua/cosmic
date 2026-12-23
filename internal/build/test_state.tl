--- The types one run of `cosmic test` is carried in, which the code that
--- keys a run's tests ([`internal.build.test_key`]) and the runner ([`internal.build.test`])
--- both read and write: no code, so the module holds no function and
--- is a record of types alone.
---
--- It is required as a type (`local type`), which Teal erases, so
--- neither requires it at run time and it is no module of the harness
--- (internal/build/harness_epoch.tl): the code that makes a key names the
--- fields it reads, and a field the runner adds for its own use moves no
--- digest. A field the key code reads moves it by the edit to that
--- code, which the compiler requires of whoever renames one.

local type Child = require("cosmic.child")
local type Coverage = require("cosmic.coverage")
local type Sqlite = require("cosmic.sqlite")
local type dispatch_sites = require("internal.build.dispatch_sites")
local type closure_store = require("internal.build.closure_store")
local type declared_key = require("internal.build.declared_key")
local type host_requires = require("internal.build.host_requires")
local type importer = require("internal.build.importer")
local type results = require("internal.build.results")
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

  --- One line of a shared row's hits, folded: its `text` as this checkout keeps it (as it came, "" for a path it
  --- does not own), and, where folding it left the module's lines out, the `path` and why (`left`).
  record SharedLine
    text: string
    path?: string
    left?: string
  end

  --- How many tests this run ran, and how many it settled from a
  --- verdict that still stood.
  record Tally
    mut ran: integer
    mut cached: integer
    --- Of those that stood, how many on a verdict another checkout
    --- reached ([`internal.build.shared_verdicts`]).
    mut shared: integer
    --- Of those that ran, how many no key holds, which run every time:
    --- one whose module reaches a network beyond loopback, or reads a
    --- link out of the tree.
    mut every: integer
    --- Of those that ran, how many passed having said, with
    --- [`Test.skip`], that this host could not check them: no verdict is
    --- kept of one, so each runs every time.
    mut skipped: integer
    --- Of those that ran, how many passed having made no call to `assert`
    --- ([`worker.Judgement.unchecked`]): no verdict is kept of one
    --- either, and a held run fails it.
    mut unchecked: integer
    --- Of the tests chosen, how many are not applicable: their module
    --- requires what this platform never has ([`host_requires`]), so none
    --- ran or stood, and no verdict is kept of one. Neither in `ran` nor
    --- in `cached`, but in the run's total.
    mut na: integer
  end

  --- How a run is bounded, from the command line and the environment.
  record Limits
    --- Each test's deadline, in nanoseconds, on the tree's reference host.
    mut timeout_ns: integer
    --- How many times slower this host runs a test (COSMIC_TEST_SLOWDOWN, 1 by default): each test's deadline
    --- is that many times its own.
    mut slowdown: integer
    --- How many workers run at once.
    mut jobs: integer
    --- How long the run may start tests for, in seconds from its start
    --- (`--deadline`, COSMIC_TEST_DEADLINE); nil for no end.
    mut deadline_s?: integer
    --- That end on the monotonic clock, once the run has started.
    mut deadline_ns?: integer
  end

  --- One test the run has to run: no verdict stands for it.
  record Job
    m: importer.Module
    --- Whether its worker was never started, since a requirement of its
    --- module is absent: it has no key, which is no reason to say it runs
    --- every time.
    unrun?: boolean
    name: string
    id: string
    --- The directory the runner made for the test, holding `real` and
    --- `tmp`, a link to it; removed once the test passes.
    mut scratch?: string
    mut tmp?: string
    --- Whether the test's directory is one its worker makes in a tmpfs of its
    --- own ([`test_sandbox.Plan`]'s `own_scratch`), so the runner has none.
    mut own_scratch?: boolean
    --- The descriptor its worker relays its profiles on ([`worker.Command`]'s `profile_fd`), nil for none.
    mut profile_fd?: integer
    --- How its worker is sandboxed, when it is ([`internal.build.test_sandbox`]).
    mut plan?: test_sandbox.Plan
    --- Sandboxed, the key its verdict is reached under, over its
    --- declared inputs as they were before it started
    --- ([`internal.build.declared_key`]); nil for one that reaches a network beyond
    --- loopback, or an unsandboxed run's.
    declared?: string
    mut passed?: boolean
    mut handle?: Child.Handle
    mut started_ns?: integer
    mut deadline_ns?: integer
    --- Where its worker's processes waited when it ran past its deadline ([`internal.build.test_worker`]'s `waited`).
    mut waited?: string
    --- For a test that runs the program, its key with the program's modules left out
    --- ([`internal.build.test_key`]'s `observed_lookup`), nil for any other.
    rest_key?: string
  end

  --- What a test that runs the program read when it last passed ([`Observed`]): the modules, one a line, their
  --- digest then, and when it passed and how long it took.
  record ObservedPass
    names: string
    digest: string
    run_at_ns: integer
    elapsed_ns: integer
  end

  --- What a run says of its tests that run the program ([`Recording.observed`]): how many were to run, and how
  --- many stood, or would have, on the modules they read the last time they passed.
  record Observed
    --- What each test passing earlier read, by its key with the program's modules left out.
    known: {string:ObservedPass}
    --- Whether a test stands on what it read: not under COSMIC_TEST_OBSERVED=0.
    stands: boolean
    --- How many tests that run the program were to run, and of those how many read modules that are as they were.
    mut ran: integer
    mut would: integer
    --- Of those that ran and passed: how many told what they read, how many read every module, by the first
    --- reason, and how many named modules in all.
    mut told: integer
    mut all: mut {string:integer}
    mut names: integer
    --- Why a record of what one read was not kept, or those kept were not read, the first time, or "": it only spares a later run
    --- the test, so no failure of the run.
    mut unkept: string
  end

  --- Why a module's tests are not run on this host: a requirement of its
  --- module ([`host_requires`]) it lacks.
  record Unmet
    --- "na" where the platform never has it, "skipped" where this host lacks
    --- it, "refused" where its name breaks the table's rules.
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
    --- The SHA-256 of the program's own database, in hex: what a kept sealed database holds of it
    --- ([`internal.build.test_key`]'s `sealed_key`).
    program_digest: string
    --- What `fstat` said of the artifact the program's database was read from ([`declared_key.said`]): with
    --- `program_digest`, what a worker is given as COSMIC_TEST_SEALING ([`internal.build.test_key`]'s
    --- `launcher_env`), so a `cosmic test` it starts takes the digest rather than hash the database again.
    artifact_said: string
    --- What each projection a sealed database was written beside holds that one is made of, by its path: the
    --- SHA-256 of its modules' paths, in order. Taken once a run for each.
    wholes: mut {string:string}
    --- The entries of the directory sealed databases are kept in, listed the first time one is looked up there.
    mut kept_listed?: {string}
    --- What each module of the program's own database requires, by its path, read the first time a database is
    --- narrowed ([`internal.build.test_key`]'s `library_of`).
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

  --- One table of hits of a module as a worker reported it, `from`, and the same lines placed at their source lines,
  --- `to` ([`internal.build.test_hits`]'s `place_hits`).
  record Placed
    from: {integer:boolean}
    to: {integer:boolean}
    --- Whether every line of `from` is in `to`.
    whole: boolean
  end

  --- A worker's hits with their lines placed ([`internal.build.test_hits`]'s `place_hits`), and whether every line was:
  --- where one was not, its test's row lacks lines it reached.
  record Placing
    hits: {string:{integer:boolean}}
    whole: boolean
  end

  --- The hits of one load as a worker reported them, `from`, the one table [`worker.decode`] returns for every
  --- report that spells them alike, once [`internal.build.test`] has placed them and folded them into the run's:
  --- whether every line was placed (`whole`, [`Placing`]'s), and the part of a test's row they spell.
  record LoadTaken
    from: {string:{integer:boolean}}
    whole: boolean
    row: string
    --- `row` packed as the shared verdicts keep it ([`internal.build.test_hits`]'s `take_hits`).
    packed: string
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
    --- Each test that passed having made no call to `assert`, by id.
    unchecked: mut {string}
    --- What each test that passed deliberately without checking
    --- ([`Test.passed_unchecked`]) said, one entry per test.
    deliberate: mut {string}
    --- What each property a test ran stopped drawing for, said on a line of
    --- its worker's output ([`test_report.stopped_prefix`]), one entry per line.
    stopped: mut {string}
    --- Under `FUZZ_CASE`: how many properties checked the case, and the slugs of those that skipped it, as the
    --- tests that passed said on lines of their workers' output ([`test_report.case_prefix`]).
    mut cases_checked: integer
    cases_skipped: mut {string}
    --- Whether the run is held ([`Run.held`]).
    held: boolean
    --- The requirements the run's leg promises and the leg's name ([`Run.promises`], [`Run.leg`]), which the
    --- run fails a test for skipping with ([`Test.skip`]'s `need`).
    promises: {string}
    leg: string
    --- Each not applicable test's id and why, in the same shape.
    nas: mut {string}
    --- The modules whose requirements ([`host_requires`]) are not all
    --- present on this host, by path, and what each reported: their tests
    --- are not started and have no key.
    unmet: mut {string:Unmet}
    --- What the host reported for each module's requirements, by path, as
    --- its key holds them: each present result's name and key text. Empty
    --- for a module that requires nothing.
    answered: mut {string:mut {string:string}}
    --- What each failing test printed, by its id.
    outputs: mut {string:string}
    --- Whether the run shows what a passing test printed (`--show-output`).
    show_output: boolean
    --- What each test that ran and passed printed, by its id, where
    --- `show_output` asks for it; only a test that printed anything is here.
    shown: mut {string:string}
    --- How many tests ran, passed and printed something a run without `show_output` does not show.
    mut printed: integer
    --- Each failing test's `<file>:<name>` selector, by its id: what
    --- `cosmic test` takes to run that one test again.
    reruns: mut {string:string}
    --- Each failing test's id, by its entry in `failures`: the id is
    --- carried rather than parsed back out of text a path may put
    --- spaces in.
    failed: mut {string:string}
    hits: Coverage.Tally
    --- Each test's own hits, encoded as it finishes. Kept as tables, every
    --- test's lines would stay in memory until the run ends: hundreds of
    --- megabytes.
    by_test: mut {string: string}
    --- Each test's row of `by_test` packed as the shared verdicts keep it, in its parts: its load's, which every test
    --- of a worker shares, and its own, so a test holds only its own few lines twice. [`shared_verdicts.settle`]
    --- writes them as they stand. `packs` holds each line packed, by the line as `spelled` holds it
    --- ([`internal.build.test_hits`]'s `take_hits`).
    packed_by_test: mut {string: {string}}
    packs: mut {string: string}
    --- Whether the tree is cosmic's own, whose C a test's hits can be
    --- read against ([`internal.build.dispatch_sites`]).
    own_tree: boolean
    --- The core's C when the tree is not cosmic's own: its hits are kept
    --- out of every record of the run (see `write_coverage`).
    unowned: Coverage.Hits
    --- The text each counted path's hit lines are numbered in, by path
    --- ([`internal.build.test_hits`]'s `identities`): what a test's row writes beside each
    --- module's lines, and what a row's lines must still name to be credited.
    identities: {string:string}
    --- The paths whose credited hits were dropped, each with why
    --- ([`internal.build.test_report`]'s `other_text` where they were numbered in
    --- another text or in a row too old to name one): what makes the coverage
    --- figure partial.
    stale: mut {string:string}
    --- The bytecode each module's instructions are numbered in, by path
    --- ([`internal.build.test_hits`]'s `code_identities` of the basis' `stripped`), made
    --- the first time a row is spelled or credited; nil until then.
    mut codes?: {string:string}
    --- Whether a progress line has said where every test's time is.
    mut timed: boolean
    tally: Tally
    --- Whether the run is checked (`--check-types`), and what its workers
    --- reported of the values that crossed a typed boundary as a kind the
    --- declared type does not admit (`take_violations`): each distinct one by
    --- its key, in the order first met, the test that first met it, how many
    --- the workers kept no record of.
    checks: boolean
    --- The directory each worker writes its profile into, nil for none ([`worker.Invocation`]'s `profile`).
    profile?: string
    --- What a bench run asks each worker to time ([`worker.Invocation`]'s `bench`), nil for a run that times nothing.
    bench?: string
    --- The timings of a bench run's benches, by test id, as their workers reported them.
    timings?: mut {string:worker.Timing}
    --- What a checked run's keys hold beside the bytes ([`declared_key.Spec`]'s `checks`), nil for
    --- an ordinary run.
    mut checks_part?: string
    --- The file of each module of the tree, by its name, which a traceback
    --- names a frame by.
    files: mut {string:string}
    violations: mut {string:worker.Violation}
    violation_order: mut {string}
    violation_tests: mut {string:string}
    mut violations_dropped: integer
    --- Which test met which violation, and how often (`take_violations`): a
    --- row to each test and distinct violation, in the order met. Where
    --- `violation_tests` names only the first test to meet one.
    --- How many reads of a narrowed place and how many typed parameters the compile of this run wrote a check of
    --- ([`importer.Result`]'s `fact_wraps`), summed over the tree: 0 for an unchecked run.
    fact_wraps: integer
    parameter_checks: integer
    --- How many modules a checked run compiled without its checks, since no test it chose loads them
    --- ([`importer.Result`]'s `unchecked`).
    modules_unchecked: integer
    violation_met: mut {MetViolation}
    --- How many violations each test that met any reported, those its worker
    --- kept no record of included, and the seconds it ran.
    violators: mut {string:integer}
    violator_ns: mut {string:integer}
    --- The time each test this run ran took, by its id: what a run cut
    --- short by its deadline names its slowest of.
    ran_ns: mut {string:integer}
    --- The same times by test file and name, in the order the tests ended: what the results store keeps.
    ran_times: mut {results.TestTime}
    --- How many jobs `--bail` left unstarted after the first failure, or
    --- the deadline after it passed (`run_jobs`). Such a test made no
    --- verdict, pass or fail, and is in no figure of the tally.
    mut not_run: integer
    --- What stopped the run starting tests, as the summary says it:
    --- "the first failure" or "the deadline"; nil where nothing did.
    mut stopped_by?: string
    --- The verdicts every checkout shares, or nil, and what the run owes
    --- them when it ends.
    mut shared?: shared_verdicts.Cache
    owed: shared_verdicts.Owed
    --- Each key a verdict of this run stands under, its
    --- shared key, for `owed.used`.
    shared_keys: mut {string:string}
    --- What names this checkout among the rows it shares (`checkout_id`).
    origin: string
    --- Each selected module's effective inputs, by path, and the program
    --- running the tests, which `tool` declares.
    effective: mut {string:test_inputs.Effective}
    mut tool?: {string}
    --- Whether each worker runs sandboxed ([`internal.build.test_sandbox`]): the
    --- switch does not turn it off and the kernel can. `effective` then
    --- holds every selected module's inputs, and `views` the environment
    --- its workers are given, by module path.
    mut sandbox: boolean
    --- What reruns one test as this run ran it: the switch as the run was
    --- given it ([`test_sandbox.mode`]), or "" when unset.
    rerun_prefix: string
    views: mut {string:{string:string}}
    --- What keys each verdict ([`internal.build.declared_key`]): the
    --- digests of the tree's files the run has taken, and the compiler's
    --- identity ([`internal.build.identity`]'s `Identities`) as the running tool's `meta`
    --- names it, `compiler` and then `compiled_by`, which a key holds
    --- only where its closure reads it ([`declared_key.reads_compiler`]).
    mut digests?: declared_key.Digests
    mut compiler?: string
    --- The host's identity every key holds
    --- ([`declared_key.host_identity`]), what it has installed, which only
    --- the key of a module given the system's paths holds
    --- ([`declared_key.system_identity`]), and why each module whose tests
    --- have no key has none, but for the network, by module path.
    mut host?: string
    mut system?: string
    --- The processor's features ([`declared_key.host_cpu`]), which only
    --- the key of a module that declares `cpu_features` holds.
    mut cpu?: string
    --- The digest of the rest of the host's identity but its kernel
    --- ([`declared_key.host_split`]), the identities of other hosts of
    --- that rest the shared verdicts name, which `accept_foreign` looks
    --- a verdict up under (`foreign_hosts`, worked out once a run).
    mut host_rest?: string
    mut foreign_hosts?: {string}
    accept_foreign: boolean
    --- The harness's epoch (internal/build/harness_epoch.tl), which every key
    --- holds in place of the harness's code, and the timeout each worker
    --- runs under ([`Limits.timeout_ns`]), which every key holds too: a
    --- pass reached under a longer one need not come under a shorter. A
    --- module's own `timeout` can lengthen it, as starting this program does, and the host's slowdown
    --- ([`Limits.slowdown`]) multiplies it (`timeout_ns_of` of internal/build/test_key.tl).
    mut epoch: string
    mut timeout_ns: integer
    mut slowdown: integer
    --- The program a test that runs this program runs
    --- ([`declared_key.program_identity`]), worked out once a key needs
    --- it (`program_of`).
    mut program?: string
    --- The digest of the code that writes a closure store (`Harness`),
    --- and the set of the modules of the tree the binary carries, which
    --- a worker's loads are held to ([`worker.judge`]).
    mut store_salt: string
    mut carried: mut {string:boolean}
    --- Where an artifact runs the tests (the tree's tool, or a
    --- portable cosmic), what runs its core
    --- ([`declared_key.launcher_identity`]), which every key holds; nil
    --- where a host program does.
    mut launcher?: string
    --- How this run keyed `launcher`, and `program` once a key held it ([`declared_key.launcher_seed`]), which a worker
    --- that may run this program is given as COSMIC_TEST_LAUNCHER, so a `cosmic test` it starts reads none of the
    --- program to key it again.
    mut launcher_seed?: string
    --- The program in two parts ([`declared_key.program_parts`]), worked out the first time a test that runs it
    --- is to run; false where it cannot be (no artifact). And what this run says of the tests that run it
    --- ([`internal.build.test_key`]'s `observed_lookup`).
    mut program_parts?: declared_key.ProgramParts
    mut program_parts_tried?: boolean
    mut observed?: Observed
    --- Whether this run takes account of those reads ([`internal.build.test_key`]'s `observes`), nil until asked.
    mut observing?: boolean
    unkeyed: mut {string:string}
    --- Whether each module's workers can be kept from running this
    --- program (`can_forbid`), by module path.
    forbiddable: mut {string:boolean}
    --- Where the host caches each module declares are ([`internal.build.caches`]),
    --- by module path, as `caches_of` resolves them.
    caches: mut {string:{string}}
    --- Each selected module's import closure, by path: the names of its
    --- modules, which its worker holds its `require`s to
    --- ([`test_inputs.modules`], [`internal.build.test_worker`]).
    closures: mut {string:{string}}
    --- The requires a closure does not follow, which make no module a
    --- worker loads ([`internal.build.test_key`]'s `type_only_imports`).
    mut type_only: {string:{string:boolean}}
    --- The modules of the tree each declaration requires, which a
    --- closure that holds it holds ([`internal.build.test_key`]'s `declaration_modules`).
    mut declared_modules: {string:{string}}
    --- The same, each a set of names, made as a verdict needs one
    --- (`closure_set`).
    closure_sets: mut {string:mut {string:boolean}}
    --- The sandbox plan of the first worker started of each module, by path,
    --- and the scratch directory it was made for: a later worker of the
    --- module takes it rebound to its own ([`test_sandbox.rebind`]).
    plans: mut {string:PlanMade}
    --- A module's hit lines as a `hits_by_test` row holds them, and the
    --- lines `take_hits` has folded into `hits`, each by the table
    --- [`worker.decode`] shares among the reports that held them. Per run:
    --- a table folded into another run's `hits` is not in this one's.
    spelled: {{integer:boolean}:string} -- declared: key_type
    folded: {{integer:boolean}:boolean} -- declared: key_type
    --- The hits of the loads the latest workers reported, as taken ([`LoadTaken`]). Per run, as `folded` is.
    loads_taken: mut {LoadTaken}
    --- Each line of the rows this run stood on from the shared cache, by the line as the row keeps it
    --- ([`shared_verdicts.Found`]'s `kept`), once [`internal.build.test`] has folded it into `hits`: a line the rows
    --- repeat, as most are, is read once.
    shared_folded: mut {string: SharedLine}
    --- The source line of each instruction of each module whose hits a
    --- worker of a pure store numbered by instruction, and the line each of
    --- its functions is defined on, by path, read from the projection as
    --- each is first met; the tables of those hits placed
    --- at their source lines, by path, a few of the latest each; and why
    --- the hits of a module could not be placed, by path
    --- ([`internal.build.test_hits`]'s `place_hits`).
    instruction_lines: mut {string:{integer}}
    defined_lines: mut {string:{integer:integer}}
    placed: mut {string:mut {Placed}}
    unplaced: mut {string:string}
    --- The lines of the core's C that turn on the processor's features,
    --- made once a run when a test first needs them
    --- ([`internal.build.dispatch_sites`]). Nil until then; empty in a core without
    --- native coverage, which names no function.
    mut dispatched?: {dispatch_sites.Reach}
    --- Every module of the tree, by path, sorted: what a worker refuses a
    --- `require` of outside its closure ([`internal.build.test_worker`]).
    tree_names: mut {string}
    --- The file of each declaration of the tree, by its import path; nil until the tests are keyed.
    mut tree_declarations?: {string:string}
    --- What each module of a project's tree requires that is no module of it, by its path: nil in cosmic's own tree,
    --- which lacks none of what the program carries ([`internal.build.test_key`]'s `library_of`).
    mut required_elsewhere?: {string:{string}}
    --- The address of the store of each module's import closure its
    --- workers are given at their build directory's cosmic.db, or attach unsandboxed
    --- ([`internal.build.closure_store`]'s `write`), by path, for every test and
    --- example module the run selected that does not declare `store`; the
    --- projection that store is derived from, its basis, and each store
    --- built or found this run, by address (`store_at`). A key holds a
    --- store by its bytes ([`declared_key.store_digest`]), the address
    --- only where it is and whether it must be written.
    stores: mut {string:string}
    --- What a run of some modules needs to tell the others' stores from those no module names
    --- ([`internal.build.test_key`]'s `sweep_others`); nil in a run of every one.
    mut others?: Others
    --- What sealing the databases of the workers that run on one needs,
    --- made the first time one is: the directory they are written in, the
    --- program's own database written there (`sealing_for`); the reason
    --- there is none, or nil before it is made.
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
    --- How many sealed databases this run copied from those kept by what each is made of, and their bytes
    --- (`sealed_for`): counted apart from those written.
    mut sealed_reused: integer
    mut sealed_reused_bytes: integer
    mut projection?: string
    --- The path of the projection's `uses` keyed by source module, made
    --- by the first store this run writes (`extraction_for`); nil
    --- until then.
    mut extraction?: string
    mut basis?: closure_store.Basis
    built: mut {string:string}
    --- The address of the store of no module, which holds what every
    --- closure store holds alike -- the schema, as the code that writes
    --- it lays it out, and the `meta` rows each keeps -- and which the
    --- census names by its bytes (`base_store_digest`).
    mut base_store?: string
    --- The digest of the bytes of each store this run keyed a test by, by
    --- address (`address_digest`), and whether it may take one from the
    --- shared verdicts: not under `--no-shared`, which stands on nothing
    --- another checkout kept. And the core the stores' addresses are
    --- salted with: the runtime's identity, less the run's other parts.
    store_digests: mut {string:string}
    consult_shared: boolean
    mut store_runtime?: string
    --- The identity of the core the run's workers run ([`declared_key.runtime_identity`]),
    --- which the key of a worker on a sealed database holds in place of the
    --- launcher (`seals`).
    mut core?: string
    --- The digests of the program's modules and of its declarations that the tree lacks (`library_digest`).
    mut library?: { modules: string, declarations: string }
    --- What the shared verdicts keep of each address this run looked up
    --- ("" for none), the closure and kind each address was keyed for, and
    --- the addresses whose bytes it found to differ, said once each.
    store_kept: mut {string:string}
    store_names: mut {string:{string}}
    store_bases: mut {string:boolean}
    --- The test module a pure store at an address is for ([`internal.build.closure_store`]'s
    --- `write` takes it as `own`), by address; none for a store that is not pure.
    store_owns: mut {string:string}
    --- The addresses of full stores written without their text ([`closure_store.write`]'s `bare`).
    store_bare: mut {string:boolean}
    store_mismatched: mut {string:boolean}
    --- How many of them this run wrote, their bytes, and the time taken.
    mut written: integer
    mut written_bytes: integer
    mut writing_ns: integer
  end
end

return test_state
