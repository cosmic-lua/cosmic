--- One test, run in a process of its own: the other half of
--- [`internal.build.test`], which starts this as `cosmic test --worker <root>
--- <module> <test> <tmp> <children> <needs>` and alone records what it
--- reports. With `--fork` the worker runs several tests of its module, each
--- in a copy of itself made once the module has loaded ([`worker.run`]).
---
--- The worker never opens the build database. It attaches the tree's
--- compiled modules, loads the test's module, calls the one test with
--- its temporary directory, and writes a report to descriptor 3: which
--- lines the load and the test hit, how long the test took, and whether
--- it passed. Its standard streams are the test's,
--- captured by the runner. A report that is missing or cut short --
--- the test exited the process, crashed it, or ran past its deadline --
--- is itself the runner's sign that the test failed. A whole report
--- passes only if the process then exits successfully.

local type Bench = require("cosmic.bench")
local type Child = require("cosmic.child")
local type Sandbox = require("cosmic.sandbox")
local Coverage = require("cosmic.coverage")
local Compiled = require("internal.cosmic.compiled")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local env_get = Env.get
local Proc = require("cosmic.proc")
local type raw_store = require("internal.cosmic.store")
local sys = require("cosmic.sys")
local process = require("internal.cosmic.process")
local raw_text = require("internal.cosmic.text")
local source_run = require("internal.cosmic.source_run")
local raw_errors = require("internal.cosmic.errors")
local Assertions = require("internal.build.assertions")
local confine = require("internal.build.confine")
local test_hold = require("internal.build.test_hold")
local load_module = require("internal.build.load_module")
local key_parts = require("internal.build.key_parts")
local test_inputs = require("internal.build.test_inputs")
local TestPolicy = require("internal.cosmic.test_policy")
--- As this module loads: which call was absent is not a test's to change.
local absent_call = require("internal.cosmic.testing").absent_call
--- What a failure says of a system that lacks a call.
local no_such_call = sys.errno_message(sys.ENOSYS)
local type PolicyRules = require("internal.build.policy_rules")

--- The store's raw table, which the searcher hands this module as its
--- loader's extra value when it loads trusted (core/store.c's
--- `raw_modules`): the worker attaches the store it is given through it, as
--- a loader no test can replace on [`cosmic.store`]'s table. Boot mode,
--- which runs no worker, has it by name alone.
local extra: any = select(2, ...) -- checked: any_use
local store: raw_store
if type(extra) == "table" then
  store = extra as raw_store -- checked: cast_refused
else
  store = require("internal.cosmic.store")
end

--- What [`Test.skip`] raises.
local class Skipped is TestPolicy.Ending
  function __tostring(self): string
    return "the test was skipped"
  end
end

local record worker
  --- The lines of one module a report names, kept as the text that spells them: a run of the suite reads some
  --- hundred thousand of them, each once ([`worker.decode`]), and a table of every line of each took gigabytes.
  --- Never changed, and one table for every report that spells the module's lines alike.
  record Lines
    --- As a row of hits writes them ([`internal.build.test_hits`]'s `row_line`).
    runs: string
    largest: integer
    --- How many lines that is.
    count: integer
  end

  --- What one worker found, as the runner reads it back.
  record Report
    mut loaded: boolean
    mut passed: boolean
    mut message: string
    mut elapsed_ns: integer
    --- The lines each module ran while the test's module loaded, and while the test ran, as [`worker.decode`] read
    --- them: the runner's. A worker writes its own beside its report ([`worker.encode`]) and leaves these empty.
    mut load_hits: {string:worker.Lines}
    mut test_hits: {string:worker.Lines}
    --- The name of every module in the worker's `package.loaded` once
    --- its test has run, sorted: what it ran, which `judge` holds to
    --- what a key holds of it (`loads`).
    mut modules: mut {string}
    --- Why its test is skipped ([`Test.skip`]): each reason it was given,
    --- once, joined by "; "; "" or nil where it called none.
    mut skipped?: string
    --- The requirements its skips named ([`Test.skip`]'s `need`), once each, joined by ","; "" or nil
    --- where none did.
    mut skip_needs?: string
    --- How many calls to `assert` the test made while it ran, through
    --- every helper and fixture it called: 0 for one that did not run.
    --- A test that passes with none made no call to `assert`
    --- ([`Judgement.unchecked`]).
    mut asserted?: integer
    --- What [`Test.passed_unchecked`] said, "" where it was not called: the
    --- test passed having deliberately not checked, which is no
    --- [`Judgement.unchecked`].
    mut deliberate?: string
    --- The violations a checked run's worker met, in the order met, and
    --- how many more it kept no record of ([`worker.install_checks`]).
    mut violations?: mut {Violation}
    mut dropped?: integer
    --- Whether the hooks this process defines are the harness's own: `__fact` and `__cosmic_tc`
    --- are [`worker.fact`] and the parameter hook, not the stub that a wrapped chunk defines where
    --- none is. Set where the report is made, so a worker that installed nothing, or lost the
    --- hooks, reports false ([`worker.judge`] fails a checked run's test for it).
    mut checked?: boolean
    --- What a bench run timed of a `bench_*` function (`COSMIC_TEST_BENCH`), nil for a test, and for
    --- a bench a plain run called once.
    mut timing?: Timing
    --- What the worker and the processes its test started read of their program's own modules, the worker's
    --- as it ends and each process's as it told it at its end (core/coverage.c's `report_observed`).
    mut child_loads?: ChildLoads
  end

  --- What the processes a test started read of their program's modules ([`Report.child_loads`]).
  record ChildLoads
    --- How many processes told.
    mut processes: integer
    --- Each module, stub or declaration one read by name, sorted.
    mut modules: mut {string}
    --- Why one read every module's contents, "" where none did: a scan of the modules, the program's bytes, or
    --- a report cut short.
    mut all: string
  end

  --- A bench's timed batches ([`worker.time_bench`]): each batch ran its body with the same `n`.
  record Timing
    --- The operations in a batch.
    n: integer
    --- What the body set `b.bytes` to: the bytes one operation reads, 0 for none.
    bytes: integer
    --- Each batch's nanoseconds, from its start or its last `b.reset()` to its end, in the order taken.
    batches: {integer}
  end

  --- One value that crossed a typed boundary of a checked run
  --- ([`importer.compile`]'s `checks`) as a kind its declared type does
  --- not admit, which the run reports, and fails where it is a parameter
  --- declared under "cosmic/" or "internal/cosmic/" ([`worker.install_checks`]). `at` is the place
  --- that sent it: the caller's file and line for a parameter, the `return`
  --- or the write for a return value and a field. The same boundary, place
  --- and kinds again count up `count`.
  ---
  --- A "fact" is the exception: a read whose type the checker narrowed
  --- ([`lang.fact_wraps`]), of a value the conclusion is false of. `at` is
  --- the read (`file:line:column`), `target` the place as written, `declared`
  --- what the checker proved ("not nil", "one of a|b") and `actual` what the
  --- value was; the read raises, which fails its test.
  record Violation
    kind: string
    mut at: string
    target: string
    declared: string
    actual: string
    mut count: integer
  end

  --- How a sandboxed worker is held before anything of its test loads:
  --- "forbid" restricts itself ([`internal.build.test_hold`]) to running anything
  --- but this very program, for one whose module does not declare `tool`;
  --- "mounts", running anything, for one that declares `tool` -- which its
  --- policy's ruleset holds, as any ruleset does, to confining nothing in
  --- a root of its own; and "none" for one whose module declares `nests`,
  --- or that runs unsandboxed.
  enum Hold
    "forbid"
    "mounts"
    "none"
  end

  --- What starts one test's worker (`invocation`).
  record Invocation
    --- How this program is started again (`program`).
    start: Proc.Relaunch
    --- The environment the worker is given, less what starting it adds
    --- (`invocation`).
    env: {string:string}
    --- The tree and the test's scratch directory as the worker sees
    --- them, and where it runs (nil for here); the test's module and
    --- its name; and what the build read of the module's `policy`
    --- ([`test_inputs.canonical`]).
    root: string
    cwd?: string
    module_path: string
    name: string
    scratch: string
    --- Whether the worker makes the directory `scratch` names itself, in
    --- a tmpfs of its own (`--own-scratch`), where the runner made none.
    own_scratch?: boolean
    needs: string
    --- How its Landlock ruleset holds it (`hold_flag`).
    hold: worker.Hold
    --- The store it attaches (`--store`): where its sandbox gives it
    --- one, or, unsandboxed, the store of its module's closure, or the
    --- projection for a module that declares `store`. The runner names
    --- it, so the worker resolves no build directory itself.
    store?: string
    --- The names of the module's import closure and of every module of
    --- the tree (see `run`).
    closure: {string}
    tree: {string}
    --- The policy the worker is started under ([`internal.build.test_policy`]),
    --- whose `set_env` is its whole environment but for what `env` and
    --- `start` add; nil where it runs unsandboxed.
    policy?: Sandbox.Policy
    --- The restriction a worker held to running nothing but what its
    --- test may (`hold` "forbid") puts up, as [`internal.build.test_hold`] encodes
    --- it (`--hold`).
    hold_text?: string
    --- Whether the worker reports the violations of the run-time checks
    --- its modules carry (`COSMIC_TEST_TYPES`).
    checks?: boolean
    --- The host directory, absolute, the worker writes its profile into (`COSMIC_PROFILE`), nil for none. A
    --- sandboxed worker is given no directory of the host's for it: it relays its profiles to the runner
    --- ([`Command.profile_fd`]).
    profile?: string
    --- What a bench run asks of each `bench_*` function, as `COSMIC_TEST_BENCH` spells it: the
    --- nanoseconds a batch takes at least and the batches timed, "<target_ns> <rounds>"; nil for a run that
    --- times nothing.
    bench?: string
    --- The tests a forking worker runs, in order, each in a copy of itself
    --- (`--fork`, [`worker.run`]); nil for a worker that runs the one test
    --- `name`.
    forks?: {string}
    --- The descriptor of the runner's the worker reports on, where the
    --- runner reads it as it comes; nil for a report captured whole.
    report?: integer
    --- The name the worker is to have its program by, in place of the
    --- artifact path `start` names (internal.build.test_sandbox's
    --- [`Plan.program`]), or nil to keep that.
    program?: string
  end

  --- How a worker starts (`invocation`): its command line and its
  --- start options, for [`Child.start`].
  record Command
    argv: {string}
    options: Child.Options
    --- The descriptor, as the worker has it, its processes relay their profiles on (core/profile.h's
    --- COSMIC_PROFILE_FD), which its options capture: what [`worker.keep_relayed`] reads once it ends; nil for
    --- none.
    profile_fd?: integer
  end

  --- What `judge` reads a finished worker by.
  record Judging
    --- The worker's end, or nil where it could not be started or
    --- supervised.
    result?: Child.Result
    --- Why there is no result; with one, what the worker left running
    --- past its end, or "" for nothing.
    trouble: string
    --- Whether `trouble` is why its worker was never started -- its
    --- module declares what cannot be given it -- said as it is.
    refused?: boolean
    timeout_ns: integer
    sandboxed: boolean
    --- Where the loaded set is held (`unkeyed`): the modules of the
    --- tree the tool carries and the test's import closure, each a set
    --- of names; nil for no such hold.
    carried?: {string:boolean}
    closure?: {string:boolean}
    --- Whether the run is checked (`--check-types`): a report that does not say its hooks are the
    --- harness's fails its test.
    checks?: boolean
    --- Where the worker's processes waited as it ran past its deadline ([`worker.waited`]), "" or nil for not
    --- known.
    waited?: string
  end

  --- A finished worker's verdict: its report, nil where there is none,
  --- and whether its test passed, with what to say of it; and, of one
  --- that passed, why it is skipped instead ([`Report.skipped`]), "" for
  --- a pass.
  record Judgement
    report?: Report
    mut passed: boolean
    mut message: string
    mut skipped?: string
    --- The requirements the skips of a test that passed named ([`Report.skip_needs`]), "" for none.
    mut skip_needs?: string
    --- Whether it passed, and was not skipped, without one call to `assert`
    --- ([`Report.asserted`]): it ran and made no call to `assert`, which a held run
    --- fails and no run keeps a verdict of.
    mut unchecked?: boolean
    --- Of one that passed, what it said it deliberately did not check
    --- for ([`Report.deliberate`]), "" for none.
    mut deliberate?: string
  end

  --- One record a forking worker writes its runner ([`worker.run`]'s `--fork`), as [`worker.record_at`] reads it:
  ---
  --- - "forks": its module loaded and it will run its tests, each in a copy of itself;
  --- - "unforkable": it will run none, `why`, and its runner starts a worker for each;
  --- - "test": the copy for the test `name` is about to be made, at `started_ns` on the monotonic clock;
  --- - "output": that copy, or what it started, printed `output`, the next of it;
  --- - "result": that copy ended, by its exit status `code` or the `signal` that ended it (-1 for the other), having
  ---   written `report` ([`worker.encode`]) and, with what it started, the last of its `output`;
  --- - "retire": the worker runs no more of its tests, `why`, and its runner starts another for the rest;
  --- - "malformed": bytes no forking worker writes.
  record Forked
    kind: string
    name?: string
    started_ns?: integer
    code?: integer
    signal?: integer
    report?: string
    output?: string
    why?: string
    --- Where the next record starts.
    after: integer
  end

  --- The descriptor the report is written to.
  mut report_fd: integer

  record_at: function(buffer: string, at: integer): Forked?
  forked_result: function(record: Forked, printed: string): Child.Result
  unreported_result: function(ended: Child.Result?, printed: string): Child.Result?
  forks_here: function(): boolean, string
  keep_relayed: function(relayed: string, dir: string): string

  --- The stream a forking worker's records come to its runner on ([`worker.relay`]).
  record Relay
    --- The end the runner reads, which does not wait, and writes its word on ([`worker.go_on`]).
    reader: integer
    --- The end the worker is given as its report descriptor, which the runner closes once the worker has started.
    writer: integer
  end

  relay: function(): Relay?, string

  --- The runner's word to a worker that asks after a test it saw pass (one whose scratch directory is the
  --- host's): go on to the next test, the runner having passed it too.
  go_on: string
  --- The runner's word that it failed the test: the worker leaves the test's directory as it is and retires.
  stop: string

  --- The most distinct violations a worker keeps a record of: any more are
  --- counted ([`worker.dropped_violations`]) and nothing else.
  mut most_kept: integer

  install_checks: function()
  hooks_held: function(): boolean
  next_operations: function(n: integer, took_ns: integer, target_ns: integer): integer
  time_bench: function(fn: function(Bench.B), directory: string, target_ns: integer,
    rounds: integer): Timing
  --- Crosses a boundary by hand, as the Lua of a checked function does by calling the `__cosmic_tc` that [`install_checks`]
  --- defines ([`lang.boundary_checks`]): `text` is the spec ("p" parameters, "r" return values, "f" a field written) and
  --- `values` the values crossing it. It returns nothing, where the global returns the values: a test that needs them keeps
  --- them. A violation of a parameter is placed at the line that called `cross`, where a checked function's is placed at its
  --- caller's.
  cross: function(text: string, ...: any)
  --- An instance of a class the run knows by `name`, as a checked module names each class it declares; with no `name`, of
  --- one the run has no name for. For a test of what [`worker.cross`] records.
  instance: function(name?: string): any
  --- The `__fact` that [`install_checks`] defines: the hook the calls of [`lang.fact_wraps`] run, for a test that runs
  --- the Lua of a program with them.
  mut fact: function(v: any, taken: string, place: string, strings?: {string}, classes?: {any}, tag?: string,
                 tags?: {string} | string, at?: string): any
  violations: function(): mut {Violation}
  dropped_violations: function(): integer
  observed: function(): ChildLoads
  fold: function(loads: ChildLoads)

  mut loads: {string}
end

worker.report_fd = 3
worker.go_on = "g"
worker.stop = "s"

local HEADER <const> = "cosmic-test-report-7"
-- A second in nanoseconds, which a timeout is counted in: cosmic.clock,
-- whose `seconds` this is, is no module the harness may reach
-- (internal/build/harness_epoch.tl's `library`).
local SECOND_NS <const> = 1000 * 1000 * 1000

--- The modules of the tree a worker loads besides its test's import
--- closure, which is the code a worker runs of the tree but its test's:
---
--- - cosmic's own main (cmd/cosmic/main.tl), which every process runs
---   first and which starts this ahead of cmd.cosmic.dispatch. A worker never
---   loads cmd.cosmic.dispatch, nor what only it requires;
--- - this module and what it requires, directly or not, at its top level
---   or on the way its `run` takes.
---
--- Not [`cosmic.removed`], though the core requires it to say what to
--- write instead of a removed global a test reached for (core/surface.c's
--- `removed_message`), and the pipeline to say the same of a refusal:
--- a test whose closure does not hold it is refused it like any other
--- module (`refusal`), and is told only that the name is not available.
--- A test that reads what the catalog says requires it, so that its key
--- holds what it read, and an edit to the catalog runs every other test
--- no more.
---
--- Every sandboxed key holds the
--- harness's epoch (internal/build/harness_epoch.tl) and the harness's digest,
--- which holds each by its bytecode stripped of debug information
--- ([`internal.build.test_key`]'s `harness`). `judge` fails a sandboxed test whose
--- worker loaded a module of the tree the tool carries that is neither
--- here nor in its closure, so what a worker runs is in its closure or
--- in those digests. A module added to the worker's way is named here by
--- the first test that reaches it, not found by a walk of the `imports`
--- table, which follows `local type` requires Teal erases and requires
--- inside functions no worker calls.
worker.loads = {
  "internal.build.assertions", "internal.build.cache_names", "internal.build.code_walk", "internal.build.confine", "internal.build.key_parts", "internal.build.load_module",
  "internal.build.test_hold", "internal.build.test_inputs",
  "internal.build.test_worker", "cmd.cosmic.main", "cosmic.coverage",
  "cosmic.env", "cosmic.failure", "cosmic.fs", "internal.cosmic.interpreter", "internal.cosmic.measured", "internal.cosmic.mounts", "internal.cosmic.source_run", "internal.cosmic.test_policy", "internal.cosmic.waits", "internal.cosmic.wasm", "cosmic.proc",
  "cosmic.test",
}

-- Taken at load, ahead of any test that could replace them on the
-- module's table, which a test whose closure holds it shares.
local hex = key_parts.hex
local runs_of = raw_text.runs
local runs_end = raw_text.runs_end
local unhex_either = key_parts.unhex

--- The bytes `hex` spelled, or nil for text it would not have written.
local function unhex(data: string): string?
  if data:find("[^0-9a-f]") ~= nil then return nil end
  local bytes, _ = unhex_either(data)
  return bytes
end

--- Writes `line` to stderr, as cosmic's own complaints are: the
--- worker's trouble before or after its test, which the runner captures
--- with its test's output. The streams are taken as this loads, ahead of
--- any test that could replace it on the shared `Fs` table, as `from_fd` is.
local stdout, stderr = Fs.stdout, Fs.stderr
local from_fd = Fs.from_fd
local function complain(line: string)
  local _, _ = stderr:write("cosmic: " .. line .. "\n")
end

--- What the test's own calls hand the runner while it loads and runs: the
--- needs its `policy` stands for, and the reason it gave for passing
--- unchecked.
local record Given
  mut handed?: PolicyRules.Declared
  mut deliberate: string
end

--- The run-time checks of a checked run. A module compiled with them calls
--- the global `__cosmic_tc` at each typed boundary ([`importer.compile`]'s
--- `checks`), with the check's spec and the values crossing it: a string of
--- fields joined by ";", the kind of boundary ("p" parameters, "r" return
--- values, "f" a record field written), the place, the name (of the
--- function, or the field), and for each value the kinds its declared type
--- admits (after the parameter's name and "=" for "p"; "-" for a value not
--- checked), joined by "|" (`type`'s
--- names, "integer" for a number that `math.type` says is one, and
--- "class m.C" for an instance of the class C of the module m, told by the
--- name the module gave its metatable in `__cosmic_cl`; a table of a
--- metatable with no name there is taken for one). The
--- hook returns the values (the first, for a field) and records a value of
--- another kind: "absent" for a return value the `return` gave none of,
--- which Lua reads as nil, apart from a nil it gave. A violation is
--- recorded, and the value passes on, except where the check is in the
--- standard library (a place under "cosmic/" or "internal/cosmic/"): the call raises "parameter
--- violated at <caller>: parameter <name> of <function> (<declaration>) is
--- <kind>, declared <kinds>" (or "return value violated", "field violated",
--- for a `return` of a declared list and a field written there, outside a
--- `_test.tl` file), so the first one fails the test that met it. A check
--- elsewhere is reported only.
---
--- Another kind of check fails: "n", a read whose type a test narrowed (an
--- `if x then`, a `~= nil`, an `is`, `assert`, a type test; the checker's
--- `Node.rt_fact`), with the place, its name and what the test says of the
--- value: "~" and the kinds the test took out, joined by "|" (a value of
--- one of them breaks it; "integer" among them takes out integers alone),
--- or the kinds the value has. The hook returns the value, or raises "fact
--- violated at <place>" for one the fact is false of, since the checker's
--- own proof was wrong there.
local record Check
  kind: string
  at: string
  mut name: string
  mut n: integer
  labels: mut {string}
  --- The declared kinds, the kinds as a set and whether the declaration names `integer` alone, by position: a position
  --- declared `-` has none, so these are sparse.
  declared: mut {integer: string}
  kinds: mut {integer: {string:boolean}}
  integral: mut {integer: boolean}
  --- The integers an integer enum's members stand for, as a set, by position: where a declaration names one
  --- (`integer:0,1,2`), an integer is admitted only where it is a member.
  members: mut {integer: {integer: boolean}}
  --- The names of the classes a table is an instance of one of, as a set, by position: where a declaration names one
  --- (`class m.C`) and admits no other table.
  classes: mut {integer: {string: boolean}}
  -- The violations met at each position, by the value's kind and then the
  -- place that sent it, so a repeated one is found without building a key.
  memo: mut {mut {string:mut {string:worker.Violation}}}
end
local pcall_note: function(function(Check, integer, any, boolean), Check, integer, any, boolean): (true) | (false, any) = pcall

-- The library the hook runs on, taken as the module loads: a test that
-- replaces `string.match` or `table.concat` with a wrapper of its own, as
-- one counts the string work of what it measures, must not have the hook
-- call it, for the wrapper's own checked parameters would call the hook.
local gmatch, lua_match = string.gmatch, string.match
local lua_type, math_type, math_tointeger = type, math.type, math.tointeger
local lua_char, lua_error = string.char, error
local lua_ipairs, lua_remove = ipairs, table.remove
-- These are overloaded in the library, so each is declared with the one signature the hook calls it by.
local lua_byte: function(string, integer): integer? = string.byte
local lua_gsub: function(string, string, string): string, integer = string.gsub
local lua_gsub_by: function(string, string, function(string): ((string | number)?)): string, integer = string.gsub
local lua_tonumber: function(any, integer): integer? = tonumber
local lua_pcall: function(function(string), string): (true) | (false, any) = pcall
local lua_count: function(string, ...: any): integer = select
local lua_select: function(integer, ...: any): any... = select
local lua_concat, lua_format, lua_sub, lua_tostring, lua_find =
  table.concat, string.format, string.sub, tostring, string.find

--- A fact of a narrowed read, parsed.
local record Fact
  at: string
  name: string
  --- The kinds the value may have, or those it may not (`negated`).
  kinds: mut {string:boolean}
  negated: boolean
  declared: string
  mut integral: boolean
end

--- Where the standard library's sources are, its public modules' and its internals': a declaration there is held
--- ([`hook`]).
local LIBRARY <const> = "cosmic/"
local INTERNALS <const> = "internal/cosmic/"
--- What the raise names a violation of, by the kind of its check.
local VIOLATED <const>: {string: string} = { p = "parameter", r = "return value", f = "field", l = "local" }

-- The violation `note` last met, which the hook reads after it, since `note` runs under a `pcall`.
local record Latest
  mut met?: worker.Violation
end
local latest: Latest = {}

local checks: mut {string:Check} = {}
local facts: mut {string:Fact} = {}
local malformed: mut {string:boolean} = {}
local found: mut {worker.Violation} = {}
local tally = 0
-- The place that sent a value is asked of the stack for every violation of
-- a parameter, in constant time, so the report names it however often a
-- boundary is violated; what is bounded is how many distinct violations one
-- worker keeps ([`worker.most_kept`]).

local function parse_check(text: string)
  local fields: mut {string} = {}
  for field in gmatch(text .. ";", "([^;]*);") do
    fields[#fields + 1] = field
  end
  -- A spec is `kind;place;...`, so a text with no place is no spec: the parse raises, and `hook` reports it unreadable.
  local spec_kind, spec_at = fields[1], fields[2]
  if spec_kind == nil or spec_at == nil then lua_error("a check of no place") end
  local check: Check = { kind = spec_kind, at = spec_at, name = "", n = 0, labels = {},
    declared = {}, kinds = {}, integral = {}, members = {}, classes = {}, memo = {} }
  if check.kind ~= "p" and check.kind ~= "r" and check.kind ~= "f" and check.kind ~= "l" then
    error("a check of no kind")
  end
  -- What is left of `fields` after the kind, the place and any name is one field for each position.
  lua_remove(fields, 1)
  lua_remove(fields, 1)
  local name = fields[1]
  if name == nil then lua_error("a check of no name") end
  check.name = name
  lua_remove(fields, 1)
  for index, field in lua_ipairs(fields) do
    local label, declared = field, field
    if check.kind == "p" or check.kind == "l" then
      local parameter, kinds_text = lua_match(field, "^([^=]*)=(.*)$")
      if parameter == nil or kinds_text == nil then lua_error("a name of no kinds") end
      label, declared = parameter, kinds_text
    elseif check.kind == "r" then
      label = "return value " .. tostring(index)
    else
      label = check.name
    end
    check.n = index
    check.memo[#check.memo + 1] = {}
    check.labels[#check.labels + 1] = label
    if declared ~= "-" then
      local kinds: mut {string:boolean} = {}
      local integer, number = false, false
      local classes: mut {string:boolean} = {}
      for kind in gmatch(declared, "[^|]+") do
        local class = lua_match(kind, "^class (.*)$")
        local listed = lua_match(kind, "^integer:(.*)$")
        if listed ~= nil then
          integer = true
          local set: mut {integer: boolean} = {}
          for word in gmatch(listed, "[^,]+") do
            local n = math_tointeger(lua_tonumber(word, 10))
            if n == nil then lua_error("an integer enum's member of no integer") end
            set[n] = true
          end
          check.members[index] = set
        elseif class ~= nil then
          classes[class] = true
          check.classes[index] = classes
        elseif kind == "integer" then
          integer = true
        else
          kinds[kind] = true
          number = number or kind == "number"
        end
      end
      if integer and not number then
        kinds["number"] = true
        check.integral[index] = true
      else
        check.members[index] = nil
      end
      if kinds["table"] == true then
        check.classes[index] = nil
      elseif check.classes[index] ~= nil then
        kinds["table"] = true
      end
      check.kinds[index] = kinds
      check.declared[index] = declared
    end
  end
  checks[text] = check
end

-- The metatable of a value as the code of a class reads it: `@v`, which gives the metatable whatever its
-- `__metatable` says, so a class that hides its metatable is no false "fact violated". Only the compiler's loader
-- reads the form.
local raw_reader = assert(Compiled.load("local v = ... return @v", "=raw_reader", {}))

-- The name of each class a checked module declares, by its table, which is the metatable of its instances: the global
-- `__cosmic_cl`, which the module fills as it loads ([`lang.boundary_checks`]). A class of a module that loaded before
-- [`worker.install_checks`] has none. No type is the type of every class's table, so Lua text reads it.
local class_names: {string: string} = {}
local class_reader = assert(Compiled.load(
  "local v, names = ... local class = @v if class == nil then return nil end return names[class] or ''", "=class_reader", {}))

--- The name of the class the table `value` is an instance of: "" for a metatable with no name, nil for none.
local function class_of(value: any): string?
  local class = class_reader(value, class_names)
  return if class is string then class else nil end
end

--- Whether the table `value` is an instance of one of `classes`, or may be one: its metatable has no name. No class holds
--- a position whose `classes` is nil.
local function among_classes(classes?: {string: boolean}, value: any): boolean
  if classes == nil then return true end
  local class = class_of(value)
  return class ~= nil and (class == "" or classes[class] == true)
end

-- Counts up a violation met again.
local function again(known: worker.Violation)
  known.count = known.count + 1
end

-- Keeps `met`, the first violation of its kind at `at` among `sites`, unless
-- the worker keeps as many as it may: then it is only counted.
local function keep(sites: mut {string:worker.Violation}, at: string, met: worker.Violation)
  if #found >= worker.most_kept then
    tally = tally + 1
    return
  end
  sites[at] = met
  found[#found + 1] = met
end

--- Whether the integer `value` is one of `members`, an integer enum's, or no enum holds it to its members (nil).
local function among_members(members?: {integer: boolean}, value: any): boolean
  if members == nil then return true end
  local n = math_tointeger(value)
  return n ~= nil and members[n] == true
end

local function note(check: Check, index: integer, value: any, absent: boolean)
  local actual: string = lua_type(value)
  if actual == "number" then
    local subtype = math_type(value)
    -- `assert` is no call to make here: the test's count of them is read after it ran, and this runs inside it.
    if subtype == nil then lua_error("a number has an integer or float subtype", 0) end
    actual = subtype
    local members = check.members[index]
    if subtype == "integer" and not among_members(members, value) then
      actual = "integer " .. lua_tostring(value)
    end
  end
  if actual == "table" and check.classes[index] ~= nil then
    local class = class_of(value)
    if class ~= nil and class ~= "" then actual = "class " .. class end
  end
  if absent then actual = "absent" end
  local at = check.at
  if check.kind == "p" then
    -- The frame that called the checked function: this, the `pcall` that
    -- calls it, the hook, the checked function, its caller (a caller that
    -- runs C is passed over, as one that tail-called the function is no
    -- frame and names its own caller).
    at = raw_errors.where(5) or "?"
  end
  -- [`parse_check`] gives each position `hook` notes (1 to `check.n`) a memo, a label and, where it checks a kind, a declaration.
  local by_kind = check.memo[index]
  if by_kind == nil then lua_error("a violation is noted at a position of its check", 0) end
  local sites = by_kind[actual] or {}
  by_kind[actual] = sites
  local known = sites[at]
  if known ~= nil then
    again(known)
    latest.met = known
    return
  end
  local label = check.labels[index]
  if label == nil then lua_error("a position of a check has a label", 0) end
  local declared = check.declared[index]
  if declared == nil then
    lua_error("a position that met a kind its check refuses declares kinds", 0)
  end
  local target: string
  if check.kind == "p" then
    target = "parameter " .. label .. " of " .. check.name .. " (" .. check.at .. ")"
  elseif check.kind == "r" then
    target = label .. " of " .. check.name
  elseif check.kind == "l" then
    target = "local " .. label
  else
    target = "field " .. check.name
  end
  local met: worker.Violation = { kind = if check.kind == "p" then "parameter" elseif check.kind == "r" then "return" elseif check.kind == "l" then "local" else "field" end,
    at = at, target = target, declared = declared, actual = actual, count = 1 }
  keep(sites, at, met)
  latest.met = met
end

local function parse_fact(text: string)
  local at, name, declared = lua_match(text, "^n;([^;]*);([^;]*);([^;]*)$")
  if at == nil or name == nil or declared == nil then error("a fact of no place") end
  local negated = lua_byte(declared, 1) == 126
  local fact: Fact = { at = (lua_gsub_by(at, "%%(%x%x)", function(digits: string): string
    local byte = lua_tonumber(digits, 16)
    return if byte is integer then lua_char(byte) else "?" end
  end)), name = name, declared = if negated then "not " .. declared:sub(2) else declared end,
    kinds = {}, negated = negated, integral = false }
  local integer, number = false, false
  for kind in gmatch(if negated then declared:sub(2) else declared end, "[^|]+") do
    if kind == "integer" then
      integer = true
    else
      fact.kinds[kind] = true
      number = number or kind == "number"
    end
  end
  if integer and not number then
    if negated then
      fact.kinds["integer"] = true
    else
      fact.kinds["number"] = true
    end
    fact.integral = true
  end
  facts[text] = fact
end

-- The value of a read whose fact holds of it, else the failure.
local function verify(fact: Fact, value: any): any
  local kind = lua_type(value)
  local kinds = fact.kinds
  local broken: boolean
  if fact.negated then
    broken = kinds[kind] == true or (kind == "number" and kinds["integer"] == true and math_type(value) == "integer")
  else
    broken = kinds[kind] ~= true or (kind == "number" and fact.integral and math_type(value) ~= "integer")
  end
  if not broken then return value end
  local actual: string = kind
  if actual == "number" then
    local subtype = math_type(value)
    if subtype == nil then lua_error("a number has an integer or float subtype", 0) end
    actual = subtype
  end
  lua_error("fact violated at " .. fact.at .. ": " .. fact.name .. " is " .. actual ..
      ", the checker proved " .. fact.declared, 0)
end

local unreadable_sites: mut {string:worker.Violation} = {}

-- Records a check the hook could not use, a spec that does not parse or a violation it could not
-- record, as a row of kind "unreadable". The test goes on as it did, but its run reports the row and
-- keeps no verdict of it, so a check that checks nothing is never taken for one that held.
local function note_unreadable(what: string, text: string)
  local shown_text = lua_sub(text, 1, 60)
  local key = what .. "\0" .. shown_text
  local known = unreadable_sites[key]
  if known ~= nil then
    again(known)
    return
  end
  keep(unreadable_sites, key, { kind = "unreadable", at = "?", target = what, declared = shown_text,
    actual = "unreadable", count = 1 })
end

local function hook(_: integer, text: string, ...: any): any...
  local check = checks[text]
  if check == nil then
    local fact = facts[text]
    if fact ~= nil then return verify(fact, (...)) end
    if malformed[text] ~= true then
      if lua_byte(text, 1) == 110 then
        local read, _ = lua_pcall(parse_fact, text)
        if read then
          local parsed = facts[text]
          if parsed == nil then lua_error("a fact spec that parsed is kept in facts", 0) end
          return verify(parsed, (...))
        end
        malformed[text] = true
        note_unreadable("a fact spec", text)
      -- A parse that succeeds leaves its check in `checks`.
      else
        local read, _ = lua_pcall(parse_check, text)
        if read then
          check = checks[text]
        else
          malformed[text] = true
          -- "-" is the spec of a boundary the declared types leave nothing to check at, not a spec gone wrong.
          if text ~= "-" then note_unreadable("a check spec", text) end
        end
      end
    end
    -- A spec that does not parse checks nothing and is no failure of the
    -- test: the values pass as they came.
    if check == nil then
      if lua_byte(text, 1) == 102 then return (...) end
      return ...
    end
  end
  local given = lua_count("#", ...)
  for index = 1, check.n do
    local kinds = check.kinds[index]
    if kinds ~= nil then
      local value = (lua_select(index, ...))
      local kind = lua_type(value)
      local members = check.members[index]
      if kinds[kind] ~= true or (kind == "number" and check.integral[index] == true and
          (math_type(value) ~= "integer" or not among_members(members, value))) or
          (kind == "table" and not among_classes(check.classes[index], value)) then
        -- A check that fails to say so is no failure of the test.
        latest.met = nil
        local noted, _ = pcall_note(note, check, index, value, index > given)
        -- Reachable only when recording runs out of memory; the row keeps the verdict out, which fails safe.
        if not noted then note_unreadable("a violation it could not record", check.at) end
        local met = latest.met
        -- A parameter declared under cosmic/ or internal/cosmic/, or a return value, a field written or a local in its library code (not a test,
        -- which writes a wrong value on purpose to see it refused), that meets a kind its declaration refuses ends the
        -- call, at the first one: either the code or the declaration is wrong, and both are fixed.
        if noted and (lua_sub(check.at, 1, #LIBRARY) == LIBRARY or lua_sub(check.at, 1, #INTERNALS) == INTERNALS) and
            met ~= nil and
            (check.kind == "p" or lua_find(check.at, "_test.tl:", 1, true) == nil) then
          lua_error((VIOLATED[check.kind] or "a check") .. " violated at " .. met.at .. ": " .. met.target .. " is " .. met.actual ..
              ", declared " .. met.declared, 0)
        end
      end
    end
  end
  if check.kind == "f" then return (...) end
  return ...
end

local fact_sites: mut {string:worker.Violation} = {}

local function among(list: {any}, value: any): boolean
  for i = 1, #list do
    if list[i] == value then return true end
  end
  return false
end

-- Whether the metatable of `v` is one of `classes`, as the code of a class reads it.
local function of_class(v: any, classes: {any}): boolean
  return among(classes, (raw_reader(v)))
end

local function among_strings(list: {string}, value: any): boolean
  for i = 1, #list do
    if list[i] == value then return true end
  end
  return false
end

-- A value as a row says it: a string quoted and cut short, a boolean as it
-- prints, a number by its kind, any other value by its type. A row is keyed by
-- it, so it names no address.
local function shown(value: any): string
  if value is string then
    local text = lua_format("%q", value)
    if #text > 40 then text = lua_sub(text, 1, 37) .. "..." end
    return "string " .. text
  elseif value is boolean then
    return lua_tostring(value)
  elseif lua_type(value) == "number" then
    if math_type(value) == "integer" then return "integer" end
    return "float"
  end
  return lua_type(value)
end

-- Records a fact false of a value, the same place, read and what was seen
-- again counted up in the row it made.
local function note_fact(at: string, name: string, declared: string, actual: string)
  local key = at .. "\0" .. name .. "\0" .. declared .. "\0" .. actual
  local known = fact_sites[key]
  if known ~= nil then
    again(known)
    return
  end
  keep(fact_sites, key, { kind = "fact", at = at, target = name, declared = declared, actual = actual, count = 1 })
end

-- Records the fact `declared` false of the read of `name` at `at`, which was
-- `actual`, and fails the test.
local function fact_broken(at: string, name: string, declared: string, actual: string)
  note_fact(at, name, declared, actual)
  lua_error("fact violated at " .. at .. ": " .. name .. " is " .. actual .. ", the checker proved " .. declared, 0)
end

-- The hook the code of the checker calls at each read of a place whose
-- type a test narrowed: `__fact(v, taken, place, strings, classes, tag, tags,
-- at)` ([`lang.fact_wraps`]). It returns `v`, or records the violation and
-- raises as the fork's "n" check does, since the checker's own conclusion
-- was wrong there: a kind `taken` names (joined by ","; no kind is part of
-- another's name), a string that is no member of `strings`, a table of another
-- metatable than the `classes`', a table whose field `tag` is none of `tags`, or, where `tag` is "", one that has none
-- of the fields `tags` names.
-- `at` is the place of the read; a call that gives none is placed by the frame
-- that made it.
local tag_sets: mut {string: {string: boolean}} = {}

--- Whether `field` is one of the values joined by "," in `tags`. The set of a joined text is built once: a read of a
--- union of many members would otherwise scan its list at every evaluation.
local function among_joined(tags: string, field: any): boolean
  if not (field is string) then return false end
  local set = tag_sets[tags]
  if set == nil then
    local made: mut {string: boolean} = {}
    lua_gsub_by(tags, "[^,]+", function(word: string): string?
      made[word] = true
      return nil
    end)
    tag_sets[tags] = made
    set = made
  end
  return set[field] == true
end

--- Whether the table `v` has one of the fields joined by "," in `names`.
local function has_one(v: {any:any}, names: string): boolean
  -- Most often one: a union narrowed to a member.
  if lua_find(names, ",", 1, true) == nil then return v[names] ~= nil end
  for name in gmatch(names, "[^,]+") do
    if v[name] ~= nil then return true end
  end
  return false
end

local function fact(v: any, taken?: string, name: string, strings?: {string}, classes?: {any}, tag?: string,
                    tags?: {string} | string, at?: string): any
  if taken == nil then return v end
  -- A read of a tagged union has no kind taken, and no string: nothing here asks the kind of the value.
  if taken ~= "" or strings ~= nil then
    local kind = lua_type(v)
    if lua_find(taken, kind, 1, true) ~= nil then
      local actual: string = kind
      if kind == "number" then actual = shown(v) end
      fact_broken(at or raw_errors.where(2) or "?", name, "not " .. (lua_gsub(taken, ",", "|")), actual)
    end
    if strings ~= nil and kind == "string" and not among_strings(strings, v) then
      fact_broken(at or raw_errors.where(2) or "?", name, "one of " .. lua_concat(strings, "|"), shown(v))
    end
  end
  if v is {any:any} then
    if classes ~= nil and not of_class(v, classes) then
      fact_broken(at or raw_errors.where(2) or "?", name, "a table of one of its classes", "a table of another class")
    end
    if tag == "" and tags is string then
      if not has_one(v, tags) then
        fact_broken(at or raw_errors.where(2) or "?", name, "a table that has " .. (lua_gsub(tags, ",", " or ")),
          "a table that has none")
      end
    elseif tag ~= nil and tags ~= nil then
      local field = v[tag]
      if tags is string then
        if not among_joined(tags, field) then
          fact_broken(at or raw_errors.where(2) or "?", name, tag .. " one of " .. (lua_gsub(tags, ",", "|")),
            "a table whose " .. tag .. " is " .. shown(field))
        end
      elseif not among_strings(tags, field) then
        fact_broken(at or raw_errors.where(2) or "?", name, tag .. " one of " .. lua_concat(tags, "|"),
          "a table whose " .. tag .. " is " .. shown(field))
      end
    end
  end
  return v
end

worker.most_kept = 2000
worker.fact = fact

function worker.cross(text: string, ...: any)
  local _ = hook(2, text, ...)
end

local make_instance = assert(Compiled.load(
  "local names, name = ... local C = {} if name then names[C] = name end return {} @ C", "=make_instance", {}))

function worker.instance(name?: string): any
  return (make_instance(class_names, name))
end

--- Defines the global `__cosmic_tc` the Lua of a checked run calls, with what the tests ahead of its call read
--- ([`lang.boundary_checks`]): `__cosmic_ty` and `__cosmic_mt` (`type` and `math.type`, as the module took them) and
--- `__cosmic_cl` (the names of the classes). `__cosmic_tc` is defined last, since the tests run only where it is. The hook
--- records what [`worker.violations`] returns, and `__fact`, which the Lua the checker's code generator writes calls at
--- a read it narrowed ([`lang.fact_wraps`]) and which records a violation of kind "fact" (the place of the read, the
--- place as written, what the checker proved and what the value was) before it fails the read. Install them before a
--- test's module loads: the boundaries its load crosses are checked too.
-- Whether the globals hold the harness's own hooks now, once [`install_checks`] has said which globals: no before.
local hooks_are_held: function(): boolean = function(): boolean return false end

--- Whether `__fact` and `__cosmic_tc` are the harness's own hooks now ([`worker.install_checks`] defines them): what a
--- worker reports as `checked`.
function worker.hooks_held(): boolean
  return hooks_are_held()
end

function worker.install_checks()
  local globals = _G as mut {string:any} -- checked: cast_refused, unchecked_binding
  hooks_are_held = function(): boolean
    return rawget(globals, "__fact") == fact and rawget(globals, "__cosmic_tc") == hook
  end
  local function set(name: string, value: any)
    rawset(globals, name, value)
  end
  set("__cosmic_ty", lua_type)
  set("__cosmic_mt", math_type)
  set("__cosmic_cl", class_names)
  set("__cosmic_tc", hook)
  set("__fact", fact)
end

--- The violations this process has met since it installed its checks, in
--- the order met.
function worker.violations(): mut {worker.Violation}
  local out: mut {worker.Violation} = {}
  for i, met in ipairs(found) do
    out[i] = met
  end
  return out
end

--- How many kinds of violation this process met past the number it keeps
--- a record of.
function worker.dropped_violations(): integer
  return tally
end

--- Takes what the processes this one started read, as it gathered their reports, into its own account
--- ([`observed`]), which a test that started this one is told at its end.
function worker.fold(loads: worker.ChildLoads)
  store.fold_observed(loads.modules, loads.all)
end

--- What this process has read of its program's own modules so far, as one process's account: each module read by
--- name, once, in the order first read, and why it read every module, or "" while it has not (core/store.c's
--- `store_observed`).
function worker.observed(): worker.ChildLoads
  local names, all = store.observed()
  local modules: mut {string} = {}
  for i, name in ipairs(names) do
    modules[i] = name
  end
  return { processes = 1, modules = modules, all = all }
end

--- Taken as the module loads, so that a test which holds the clock
--- ([`cosmic.clock.testing`]) is still timed by the host's.
local host_clock <const> = sys.clock_gettime

--- The monotonic clock, in nanoseconds, straight from the binding.
--- internal.build.declared_key spells the same five lines, as cosmic.clock's
--- monotonic_ns does: a harness module reaches the clock through the raw
--- binding, and cosmic.clock is no library module the harness may load.
local function monotonic_ns(): integer
  local reading, trouble = host_clock(sys.CLOCK_MONOTONIC)
  if reading == nil then error("clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2) end
  return reading
end

--- The most operations a bench's batch is sized to: a body that ignores its `n` never reaches the target.
local most_operations <const> = 1 << 30

--- The shortest batch whose rate sizes the next ([`worker.next_operations`]): one shorter is mostly noise.
local measured_ns <const> = 1000 * 1000

--- The `n` to try after a batch of `n` took `took_ns`, under `target_ns`: what the batch's rate says takes the target
--- and a fifth more, so that noise seldom leaves the next short of it. It is twice `n` where the batch's rate says little:
--- a batch under [`measured_ns`], or one of a single operation, which a body may run on a smaller fixture.
function worker.next_operations(n: integer, took_ns: integer, target_ns: integer): integer
  local wanted = n * 2.0
  if n > 1 and took_ns >= measured_ns then
    wanted = math.max((n * 1.2 * target_ns) / took_ns, n + 1)
  end
  return math.floor(math.min(wanted, most_operations))
end

--- Times the bench `fn` ([`internal.build.test_names`]'s `bench_*`): hands it a growing `n` from 1
--- ([`worker.next_operations`]) until a batch takes `target_ns`, then times batches of that `n`, `rounds` of them with
--- the one that took it. A batch's clock starts after a full collection, and again
--- at each `b.reset()` the body calls, so the work before its loop is not counted. Each batch is handed an empty
--- directory of its own under `directory`, removed after it, so a body that sets up files there finds none of the
--- last batch's. Raises what the body raised.
--- Inlined here, not in cosmic.bench, since a worker loads only the harness's modules ([`worker.loads`]).
function worker.time_bench(fn: function(Bench.B), directory: string, target_ns: integer,
                           rounds: integer): worker.Timing
  local function batch(n: integer): integer, integer
    local dir = directory .. "/bench-batch"
    local _, _ = Fs.remove_tree(dir)
    assert(Fs.mkdirs(dir))
    local started = 0
    local b: Bench.B = { n = n, bytes = 0, dir = dir, reset = function()
      started = monotonic_ns()
    end }
    collectgarbage("collect")
    started = monotonic_ns()
    fn(b)
    local took = monotonic_ns() - started
    local _, _ = Fs.remove_tree(dir)
    return took, b.bytes
  end
  local n = 1
  local took, bytes = batch(n)
  while took < target_ns do
    if n >= most_operations then
      error(string.format("with b.n raised to %d, one call took under %d ns: does its body run b.n times?",
        most_operations, target_ns), 0)
    end
    n = worker.next_operations(n, took, target_ns)
    took, bytes = batch(n)
  end
  local batches: mut {integer} = { took }
  while #batches < rounds do
    took, bytes = batch(n)
    batches[#batches + 1] = took
  end
  return { n = n, bytes = bytes, batches = batches }
end

--- The most lines the hits of one report name together ([`worker.decode`] refuses one that names more): some twenty
--- times what the test of cosmic's own that names the most does, 56,628. A run of lines is a few bytes however long it
--- is, and the runner spells out each at some 25 bytes, so the size of a report bounds nothing.
-- TODO: bound what the reports of one run name together too, once a run knows the last line each path can have (a
-- module's, by its text and its bytecode, and a C file's, by the core's own list): a line past it, or of a path that
-- is neither, would then be dropped before it is spelled, where today each report adds up to 26 MB to the runner.
local most_lines <const> = 1 << 20

--- The `load-hit` lines of a forking worker's load, spelled once before its copies fork: every copy reports the same
--- load, and spelling it again in each made each test pay for its module's whole load. Nil where none is spelled, or
--- where a copy folded what its processes ran into the load's table ([`child_hits`]), which changes them.
local record LoadLines
  hits: Coverage.Hits
  lines: {string}
end
local load_lines: LoadLines? = nil

local function encode_hits(lines: mut {string}, tag: string, hits: Coverage.Hits)
  local spelled = load_lines
  if tag == "load-hit" and spelled ~= nil and spelled.hits == hits then
    for _, line in ipairs(spelled.lines) do
      lines[#lines + 1] = line
    end
    return
  end
  local paths: mut {string} = {}
  for path in pairs(hits) do
    paths[#paths + 1] = path
  end
  table.sort(paths)
  for _, path in ipairs(paths) do
    -- `path` is a key of `hits`, listed above.
    local hit_lines = hits[path]
    if hit_lines == nil then lua_error("a path listed from hits is in hits", 0) end
    -- Each run of consecutive lines as its first, a `+` and how many follow it, as the runner's row spells it
    -- ([`internal.cosmic.text`]'s `runs`), so the runner writes the row of the text it was given. A module with
    -- no line hit names none: an empty list of lines is no report.
    local spelled_runs = runs_of(hit_lines)
    if spelled_runs ~= "" then
      local line = tag .. " " .. hex(path) .. " " .. spelled_runs
      lines[#lines + 1] = line
    end
  end
end

--- Reads `text`, what one process told of the modules it read
--- (core/coverage.c's `report_observed`), into `loads`. One cut
--- short -- a process killed, or still running -- is a read of every
--- module: what it read after is not known.
local function child_loads(text: string, loads: worker.ChildLoads, seen: mut {string:boolean})
  loads.processes = loads.processes + 1
  local finished = false
  for line in text:gmatch("[^\n]+") do
    local name = line:match("^module (.+)$")
    if name ~= nil then
      if seen[name] ~= true then
        seen[name] = true
        loads.modules[#loads.modules + 1] = name
      end
    else
      local why = line:match("^all (.+)$")
      if why ~= nil and loads.all == "" then loads.all = why end
      if line == "end" then finished = true end
    end
  end
  -- Told before any other reason: what it read after is not known at all.
  if not finished then loads.all = "a process's report of its reads was cut short" end
end

--- Folds into `into` every line the processes the test started wrote
--- into `directory` (see [`Coverage.children`]), removing each file and
--- then the directory. A file cut short by a process killed mid-write
--- yields the whole lines it holds. What each told of the modules it read
--- (a `*.loads.*` file) is returned, nil where none told.
local function child_hits(directory: string, into: Coverage.Tally): worker.ChildLoads?
  local spelled = load_lines
  if spelled ~= nil and spelled.hits == into then load_lines = nil end
  local loads: worker.ChildLoads? = nil
  local seen: mut {string:boolean} = {}
  local names, _ = Fs.list(directory)
  -- What they read is not known where their reports cannot be listed.
  if names == nil then
    loads = { processes = 0, modules = {}, all = "its processes' reports could not be listed" }
  end
  if names ~= nil then
    for _, name in ipairs(names) do
      local file = directory .. "/" .. name
      local text, _ = Fs.read(file)
      if name:find(".loads.", 1, true) ~= nil then
        local told = loads or { processes = 0, modules = {}, all = "" }
        loads = told
        -- One that cannot be read holds no `end` either: a read of every module.
        child_loads(text or "", told, seen)
      elseif text ~= nil then
        for path, line in text:gmatch("([^\t\n]+)\t(%d+)\n") do
          local here = into[path] or {}
          into[path] = here
          local number = math.tointeger(tonumber(line))
          if number ~= nil then here[number] = true end
        end
      end
      local _, _ = Fs.remove(file)
    end
  end
  local _, _ = sys.rmdir(directory)
  if loads ~= nil then table.sort(loads.modules) end
  return loads
end

--- The report as text: a header, one line per fact, and a closing line
--- whose absence says the worker never finished writing it. `load_ran` and `test_ran` are the lines the worker's load
--- and its test ran, which `report` does not hold.
function worker.encode(report: worker.Report, load_ran?: Coverage.Hits, test_ran?: Coverage.Hits): string
  local lines: mut {string} = { HEADER,
    "loaded " .. (if report.loaded then "1" else "0" end),
    "passed " .. (if report.passed then "1" else "0" end),
    "elapsed " .. tostring(report.elapsed_ns),
    "message " .. hex(report.message),
  }
  encode_hits(lines, "load-hit", load_ran or {})
  encode_hits(lines, "test-hit", test_ran or {})
  if #report.modules > 0 then
    local names: mut {string} = {}
    for i, name in ipairs(report.modules) do
      names[i] = hex(name)
    end
    table.insert(lines, "modules " .. table.concat(names, ","))
  end
  local skipped = report.skipped
  if skipped ~= nil and skipped ~= "" then
    table.insert(lines, "skipped " .. hex(skipped))
  end
  local skip_needs = report.skip_needs
  if skip_needs ~= nil and skip_needs ~= "" then
    table.insert(lines, "skip-needs " .. hex(skip_needs))
  end
  table.insert(lines, "asserted " .. tostring(report.asserted or 0))
  local deliberate = report.deliberate
  if deliberate ~= nil and deliberate ~= "" then
    table.insert(lines, "deliberate " .. hex(deliberate))
  end
  for _, met in ipairs(report.violations or {}) do
    table.insert(lines, "violation " .. hex(table.concat({ met.kind, met.at, met.target,
      met.declared, met.actual }, "\t")) .. " " .. tostring(met.count))
  end
  local dropped = report.dropped
  if dropped ~= nil and dropped > 0 then
    table.insert(lines, "dropped " .. tostring(dropped))
  end
  if report.checked == true then table.insert(lines, "checked 1") end
  local told = report.child_loads
  if told ~= nil then
    table.insert(lines, "child-loads " .. tostring(told.processes))
    if told.all ~= "" then table.insert(lines, "child-all " .. hex(told.all)) end
    for _, name in ipairs(told.modules) do
      table.insert(lines, "child-module " .. hex(name))
    end
  end
  local timing = report.timing
  if timing ~= nil then
    local batches: mut {string} = {}
    for i, ns in ipairs(timing.batches) do
      batches[i] = tostring(ns)
    end
    table.insert(lines, "timing " .. tostring(timing.n) .. " " .. tostring(timing.bytes) .. " " ..
        table.concat(batches, ","))
  end
  lines[#lines + 1] = "end"
  return table.concat(lines, "\n") .. "\n"
end

--- The hits of every line a report held, by the hex of its module's path, then by the text of its lines: every
--- worker of a module reports the same lines for what its load ran, so one run reads each once, and the runner can
--- tell a line it has folded by its table ([`internal.build.test_hits`]'s `take`). The memo outlives a run, which is
--- safe since a table is a function of the text that keys it and is never changed; the runner's own memos of what
--- it did with one are a run's.
local record DecodedPath
  path: string
  lines: mut {string:worker.Lines}
end
local decoded_paths: mut {string:DecodedPath} = {}

--- The hits one line of a report spells: `spelled`, a path in hex, and `runs`, its lines as a row of hits writes
--- them. Nil where it spells none, or more than [`most_lines`].
local function decoded_hit(spelled: string, runs: string): string?, worker.Lines?
  local known = decoded_paths[spelled]
  if known == nil then
    local path = unhex(spelled)
    if path == nil then return nil, nil end
    known = { path = path, lines = {} }
    decoded_paths[spelled] = known
  end
  local lines = known.lines[runs]
  if lines == nil then
    -- As the encoder writes them, and no more than a report may name.
    local largest, count = runs_end(runs, most_lines)
    if largest == nil or count == nil then return nil, nil end
    lines = { runs = runs, largest = largest, count = count }
    known.lines[runs] = lines
  end
  return known.path, lines
end

--- The hits of one load, by the lines of a report that spelled them all: the workers of one module's tests each
--- report its load's lines again, the same text, so each of the newest few is read once and returned as one table,
--- by which the runner knows a load it has folded ([`internal.build.test`]'s `finish`).
local record DecodedLoad
  text: string
  hits: {string:worker.Lines}
  --- How many lines they are together.
  count: integer
end
local decoded_loads: mut {DecodedLoad} = {}

--- How many loads are remembered: the workers of a few modules report in turn.
local loads_kept <const> = 8

--- The first tag of a report's lines of hits, as a line begins with it.
local load_hit <const> = "\nload-hit "

--- The tag of the lines of hits after those, as a line begins with it.
local test_hit <const> = "\ntest-hit "

--- Puts in `hits` those `block` spells, lines that each begin with a newline and `tag`, one of the two above, and
--- returns how many lines of modules they name. Nil where a line of it is no whole one, which the reader of a report's
--- every line then says of it.
local function decode_block(block: string, tag: string, hits: mut {string:worker.Lines}): integer?
  local read, count = 0, 0
  -- One match a line, over the whole block: a run reads a million of them.
  for spelled, runs in block:gmatch((tag:gsub("%-", "%%-")) .. "([0-9a-f]*) ([0-9,+]*)") do
    if runs == nil then return nil end
    local path, lines = decoded_hit(spelled, runs)
    if path == nil or lines == nil then return nil end
    hits[path] = lines
    count = count + lines.count
    read = read + #tag + #spelled + 1 + #runs
  end
  return if read == #block then count else nil end
end

--- The hits `block` spells, lines of `load-hit` each beginning with a newline, as one table: the one returned
--- for the same text before, while it is remembered. Nil where a line of it is no whole `load-hit`, which the
--- reader of a report's every line then says of it.
local function decoded_load(block: string): DecodedLoad?
  for _, known in ipairs(decoded_loads) do
    if known.text == block then return known end
  end
  local hits: mut {string:worker.Lines} = {}
  local count = decode_block(block, load_hit, hits)
  if count == nil then return nil end
  if #decoded_loads >= loads_kept then table.remove(decoded_loads, 1) end
  local made: DecodedLoad = { text = block, hits = hits, count = count }
  decoded_loads[#decoded_loads + 1] = made
  return made
end

--- The modules a `modules` line names, by the text past its tag: the tests of a module load the same hundreds of
--- modules but for a few, so each of the newest few lists is read once and returned as one table.
local record DecodedModules
  text: string
  names: mut {string}
end
local decoded_modules: mut {DecodedModules} = {}

--- The modules `rest` names, the hex of each name, joined by commas. Nil where it is no such list.
local function modules_named(rest: string): mut {string}?
  for _, known in ipairs(decoded_modules) do
    if known.text == rest then return known.names end
  end
  local names: mut {string} = {}
  for spelled in (rest .. ","):gmatch("([^,]*),") do
    local name = unhex(spelled)
    if name == nil or name == "" then return nil end
    names[#names + 1] = name
  end
  if #decoded_modules >= loads_kept then table.remove(decoded_modules, 1) end
  decoded_modules[#decoded_modules + 1] = { text = rest, names = names }
  return names
end

--- Reads a report back; nil and why when it is not a whole one. The
--- tables of its `load_hits`, `test_hits` and `modules` are
--- shared with every other report read, so a caller does not change them:
--- `load_hits` is the one table for every report whose load's lines are the same text ([`decoded_load`]).
function worker.decode(text: string): worker.Report?, string
  if text == "" then return nil, "no report" end
  local report: worker.Report = {
    loaded = false, passed = false, message = "", elapsed_ns = 0,
    load_hits = {}, test_hits = {}, modules = {}, skipped = "",
    asserted = 0, deliberate = "",
  }
  -- The load's lines, which [`worker.encode`] writes together, are read as one: from the first to the line before
  -- the next that begins otherwise. A `load-hit` line met apart from them is added to a copy, `loaded`: the table
  -- of those read together is every report's.
  local loaded: mut {string:worker.Lines}? = nil
  local tested: mut {string:worker.Lines} = {}
  report.test_hits = tested
  -- How many lines its hits name so far, a module named twice counted twice.
  local named = 0
  local from = text:find(load_hit, 1, true)
  -- Lines after the report's end are read where they stand, which refuses them.
  local ending = text:find("\nend\n", 1, true)
  if from ~= nil and (ending == nil or from < ending) then
    local past = text:find("\n[^l]", from + 1) or #text
    local block = decoded_load(text:sub(from, past - 1))
    if block ~= nil then
      report.load_hits = block.hits
      named = named + block.count
      text = text:sub(1, from) .. text:sub(past + 1)
    end
  end
  -- The test's own lines, written together too. Where one is malformed, every line is read below, which says which.
  local test_from = text:find(test_hit, 1, true)
  ending = text:find("\nend\n", 1, true)
  if test_from ~= nil and (ending == nil or test_from < ending) then
    local past = text:find("\n[^t]", test_from + 1) or #text
    local read: mut {string:worker.Lines} = {}
    -- `timing` begins as they do.
    local other = text:find("\nt[^e]", test_from + 1)
    if other ~= nil and other < past then past = other end
    local count = decode_block(text:sub(test_from, past - 1), test_hit, read)
    if count ~= nil then
      named = named + count
      tested = read
      report.test_hits = read
      text = text:sub(1, test_from) .. text:sub(past + 1)
    end
  end
  local first = true
  local finished = false
  for line in text:gmatch("[^\n]+") do
    if finished then return nil, "text after the end of the report" end
    if first then
      if line ~= HEADER then return nil, "not a test report" end
      first = false
    elseif line == "end" then
      finished = true
    else
      local tag, rest = line:match("^(%S+) ?(.*)$")
      -- A line that begins with a space has no tag, and is as unknown as one with a tag that is none of these.
      if tag == nil or rest == nil then return nil, "an unknown line: " .. line end
      if tag == "loaded" then
        report.loaded = rest == "1"
      elseif tag == "passed" then
        report.passed = rest == "1"
      elseif tag == "elapsed" then
        report.elapsed_ns = math.tointeger(tonumber(rest)) or 0
      elseif tag == "message" then
        report.message = unhex(rest) or ""
      elseif tag == "load-hit" or tag == "test-hit" then
        local spelled, runs = rest:match("^([0-9a-f]*) ([0-9,+]*)$")
        local path, lines: string?, worker.Lines?
        if spelled ~= nil and runs ~= nil then path, lines = decoded_hit(spelled, runs) end
        if path == nil or lines == nil then
          return nil, "a malformed hit, or one of more than " .. tostring(most_lines) .. " lines: " .. line
        end
        named = named + lines.count
        if tag == "test-hit" then
          tested[path] = lines
        else
          local own: mut {string:worker.Lines} = loaded or {}
          if loaded == nil then
            for shared_path, shared_lines in pairs(report.load_hits) do
              own[shared_path] = shared_lines
            end
            loaded, report.load_hits = own, own
          end
          own[path] = lines
        end
      elseif tag == "modules" then
        local names = modules_named(rest)
        if names == nil then return nil, "a malformed list of modules" end
        report.modules = names
      elseif tag == "skipped" then
        local decoded = unhex(rest)
        if decoded == nil or decoded == "" then return nil, "a malformed skip: " .. line end
        report.skipped = decoded
      elseif tag == "skip-needs" then
        local decoded = unhex(rest)
        if decoded == nil or decoded == "" then return nil, "a malformed skip-needs: " .. line end
        report.skip_needs = decoded
      elseif tag == "deliberate" then
        local decoded = unhex(rest)
        if decoded == nil or decoded == "" then return nil, "a malformed deliberate: " .. line end
        report.deliberate = decoded
      elseif tag == "violation" then
        local packed, count = rest:match("^([0-9a-f]+) (%d+)$")
        local decoded = if packed ~= nil then unhex(packed) else nil end
        local kind, at, target, declared, actual: string?, string?, string?, string?, string?
        if decoded ~= nil then
          kind, at, target, declared, actual =
            decoded:match("^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)$")
        end
        if kind == nil or at == nil or target == nil or declared == nil or actual == nil then
          return nil, "a malformed violation: " .. line
        end
        local met: mut {worker.Violation} = report.violations or {}
        report.violations = met
        local entry: worker.Violation = { kind = kind, at = at, target = target, declared = declared,
          actual = actual, count = math.tointeger(tonumber(count)) or 1 }
        met[#met + 1] = entry
      elseif tag == "child-loads" then
        local processes = math.tointeger(tonumber(rest))
        if processes == nil then return nil, "a malformed child-loads: " .. line end
        report.child_loads = { processes = processes, modules = {}, all = "" }
      elseif tag == "child-all" or tag == "child-module" then
        local told = report.child_loads
        local decoded = unhex(rest)
        if told == nil or decoded == nil or decoded == "" then
          return nil, "a malformed " .. tag .. ": " .. line
        end
        if tag == "child-all" then
          told.all = decoded
        else
          told.modules[#told.modules + 1] = decoded
        end
      elseif tag == "timing" then
        local n, bytes, list = rest:match("^(%d+) (%d+) ([%d,]+)$")
        local batches: mut {integer} = {}
        for item in (list or ""):gmatch("%d+") do
          local ns = math.tointeger(tonumber(item))
          if ns == nil then return nil, "a malformed timing: " .. line end
          batches[#batches + 1] = ns
        end
        local count, read = math.tointeger(tonumber(n)), math.tointeger(tonumber(bytes))
        if count == nil or read == nil or #batches == 0 then
          return nil, "a malformed timing: " .. line
        end
        report.timing = { n = count, bytes = read, batches = batches }
      elseif tag == "checked" then
        report.checked = rest == "1"
      elseif tag == "dropped" then
        local count = math.tointeger(tonumber(rest))
        if count == nil or count < 0 then return nil, "a malformed count: " .. line end
        report.dropped = count
      elseif tag == "asserted" then
        local count = math.tointeger(tonumber(rest))
        if count == nil or count < 0 then return nil, "a malformed count: " .. line end
        report.asserted = count
      else
        return nil, "an unknown line: " .. line
      end
    end
  end
  if first then return nil, "not a test report" end
  if not finished then return nil, "the report was cut short" end
  if named > most_lines then
    return nil, "its hits name " .. tostring(named) .. " lines, more than the " .. tostring(most_lines) .. " a report may"
  end
  return report, ""
end

--- Why the module `module_path`'s tests may not `require` `name`, or
--- nil when they may: `closure` is the set of module names its import
--- closure holds ([`test_inputs.modules`]), and `tree` the set of the
--- modules of the tree's projection. A module of the tree outside the
--- closure is refused, since the build does not follow it and a change
--- to it would leave the test's verdict standing; anything else is no
--- input of the tree and loads as ever: the core's own modules, whatever
--- another database a test attaches holds, and a module the running
--- program carries that the tree lacks (in a project's tree, the standard
--- library's), which every key holds ([`internal.build.declared_key`]'s
--- `library`) and a sealed database may leave out
--- ([`internal.build.test_key`]'s `library_of`).
local function refusal(name: string, module_path: string, closure: {string:boolean},
                       tree: {string:boolean}): string?
  if closure[name] == true or tree[name] ~= true then return nil end
  return string.format("module '%s' is outside the import closure of %s: the build " ..
      "follows a require only when it is called directly on a literal name, or through " ..
      "pcall(require, \"<name>\"), so a name computed at run time is not followed, and a change to %s " ..
      "would not run %s's tests again. Require it so at the top level of the module this is " ..
      "raised in, or of %s itself: local _ = require(%q)",
    name, module_path, name, module_path, module_path, name)
end

--- A call made with the `require`s of the tree's modules held to
--- `closure`, the set of the names `module_path`'s import closure
--- holds.
local type Held = function(fn: function(...: any): (any...), argument?: any): any

--- Returns a [`Held`], `tree` the set of the tree's modules. It calls `fn`
--- with `argument` while two things hold: a searcher ahead of every
--- other gives, for each module that `refusal` refuses, a loader that
--- raises why, where it was required, and each searcher after it hands such a
--- module's loader as a loader that raises too (with no raw value beside
--- it), so a loop over `package.searchers` that calls what
--- it is handed loads nothing outside the closure; and each such module the worker itself
--- has loaded already is out of `package.loaded`, so a `require` of it
--- reaches the searcher too. It then puts both back, whether `fn`
--- returned or raised, and returns or raises as `fn` did. A lookup that
--- is not a `require` reads the store the worker is given, and the
--- program's own, which a sealed database narrows to the closure
--- (internal.build.test_key's `sealed_for`): this hold is its second guard there, which
--- says why, and the only one for a worker that declares `store`, `tool` or
--- `nests`.
local function hold_requires(module_path: string, closure: {string:boolean},
                             tree: {string:boolean}): Held
  -- What a searcher returns first: a loader, a message where it knows no such module, or nothing.
  local type Found = ((function(arg1?: string, arg2?: any): (any)) | string)?

  -- A refusal is a loader that raises, not a searcher that does: a
  -- caller that asks every searcher by hand for the raw value one
  -- hands a wrapper (core/syscalls_test.tl's `raw_behind`) finds none
  -- beside it and asks the next, as it would of a searcher that knew
  -- nothing of the name.
  local function nothing(raw?: any): any
    return raw
  end
  local function gate(name: string): (Found, any)
    local why = refusal(name, module_path, closure, tree)
    if why == nil then return nil, nothing() end
    return function(_?: string, _?: any): any
      -- Level 3: the caller of `require`, past this loader and it.
      error(why, 3)
    end, nothing()
  end
  -- A searcher after the gate, handing the loader of a module `refusal` refuses as a loader that raises why, and nothing
  -- beside it: a loop over every searcher finds the loader of the store and calls it, or reads the core's raw table.
  local function guarded(searcher: function(string): (Found, any)):
      function(string): (Found, any)
    return function(name: string): (Found, any)
      local loader, raw = searcher(name)
      local why = refusal(name, module_path, closure, tree)
      if type(loader) == "function" and why ~= nil then
        -- The gate's own: a loader that raises, and no raw value beside it (the core's table behind a module is
        -- the module's, and goes to a test whose closure holds the module).
        return gate(name)
      end
      return loader, raw
    end
  end
  return function(fn: function(...: any): (any...), argument?: any): any
    local set_aside: mut {string:any} = {}
    for name, value in pairs(package.loaded) do
      if refusal(name, module_path, closure, tree) ~= nil then set_aside[name] = value end
    end
    for name in pairs(set_aside) do
      package.loaded[name] = nil
    end
    -- The table `require` and a hand-made loop both read is replaced for the call, by the gate and a guarded
    -- copy of each searcher, and put back as it was.
    local held_searchers = package.searchers
    local guarded_searchers: mut {function(string): (Found, any)} = { gate }
    for _, searcher in ipairs(held_searchers) do
      guarded_searchers[#guarded_searchers + 1] = guarded(searcher)
    end
    package.searchers = guarded_searchers
    local ok, produced = pcall(fn, argument)
    package.searchers = held_searchers
    for name, value in pairs(set_aside) do
      package.loaded[name] = value
    end
    -- Level 0: the value raised, as it was raised.
    if not ok then error(produced, 0) end
    return produced
  end
end

--- How a worker is started: this exact program again -- the same core,
--- whose runtime identity every verdict of the run is keyed under. A
--- process not started from a portable artifact starts its logical
--- executable instead. What it returns is the relaunch's own: the
--- arguments that lead its command line, the variables it adds, and
--- the descriptors it hands on.
function worker.program(): Proc.Relaunch?, string
  local relaunch, _ = Proc.relaunch()
  if relaunch ~= nil then
    local env: mut {string:string} = {}
    for name, value in pairs(relaunch.env) do
      env[name] = value
    end
    return { argv = relaunch.argv, env = env, fds = relaunch.fds }, ""
  end
  local executable, trouble = Proc.executable()
  if executable == nil then return nil, tostring(trouble) end
  return { argv = { executable }, env = {}, fds = {} }, ""
end

--- What stands for `--worker` on a worker's command line for a [`Hold`]
--- the worker puts up itself: "forbid". "mounts" is its policy's start's.
local hold_flag: {worker.Hold:string} = { forbid = "--worker-no-tool" }

--- Whether `policy` promises `nest`. [`Sandbox.nests`] says it too, but a call of it would make each worker load
--- [`cosmic.sandbox`], which this module names only for its types.
local function promises_nest(policy: Sandbox.Policy): boolean
  for _, grant in ipairs(policy.grants or {}) do
    if grant is Sandbox.Calls and grant.calls == "nest" then return true end
  end
  return false
end

--- How much of a sandboxed worker's profile relay a run keeps: 256 MiB.
local RELAY_CAPTURE_LIMIT <const> = 256 * 1024 * 1024

--- The command line and the start options of the worker `given`
--- describes: `start`'s program (`program`), then `test --worker
--- <root> <module> <test> <scratch>/tmp <scratch>/children <needs>
--- [--sandboxed [--own-scratch] [--hold <restriction>]] --store <store> <closure>... --tree <tree>...`
--- (`run`), with the report captured at `report_fd`,
--- and its environment `env` with `start`'s variables added and
--- coverage collected from its first instruction (core/coverage.c,
--- COSMIC_COVERAGE_STARTUP), so its first window holds the Lua that
--- loaded before it could open.
---
--- An unsandboxed worker leads a process group of its own, which its
--- end ends. A sandboxed one is pid 2 of a pid namespace of its own,
--- which ends with it, ending all it started: it has no group to end,
--- and no stray is left for the runner to adopt ([`internal.build.test`]'s
--- `run_jobs`).
function worker.invocation(given: worker.Invocation): worker.Command
  local argv: mut {string} = {}
  for _, value in ipairs(given.start.argv) do
    argv[#argv + 1] = value
  end
  local program = given.program
  -- A relaunch's argv is the core, `--artifact` and the artifact's path,
  -- which the worker's startup takes as it is given.
  if program ~= nil and argv[2] == "--artifact" and argv[3] ~= nil then
    table.remove(argv, 3)
    table.insert(argv, 3, program)
  end
  for _, value in ipairs({ "test", hold_flag[given.hold] or "--worker",
      given.root, given.module_path, given.name, given.scratch .. "/tmp",
      given.scratch .. "/children", given.needs }) do
    argv[#argv + 1] = value
  end
  if given.policy ~= nil then argv[#argv + 1] = "--sandboxed" end
  if given.own_scratch == true then argv[#argv + 1] = "--own-scratch" end
  if given.policy ~= nil and given.hold == "forbid" then
    argv[#argv + 1] = "--hold"
    argv[#argv + 1] = given.hold_text or ""
  end
  local forks = given.forks
  if forks ~= nil then
    argv[#argv + 1] = "--fork"
    argv[#argv + 1] = tostring(#forks)
    for _, test in ipairs(forks) do
      argv[#argv + 1] = test
    end
  end
  local given_store = given.store
  if given_store ~= nil then
    argv[#argv + 1] = "--store"
    argv[#argv + 1] = given_store
  end
  for _, name in ipairs(given.closure) do
    argv[#argv + 1] = name
  end
  argv[#argv + 1] = "--tree"
  for _, name in ipairs(given.tree) do
    argv[#argv + 1] = name
  end
  local env: mut {string:string} = {}
  for name, value in pairs(given.env) do
    env[name] = value
  end
  for name, value in pairs(given.start.env) do
    env[name] = value
  end
  env["COSMIC_COVERAGE_STARTUP"] = "1"
  -- A worker's report says what it read, which its runner takes into its own ([`test_key.judge`]).
  env["COSMIC_COVERAGE_CHILDREN"] = ""
  if given.checks == true then
    env["COSMIC_TEST_TYPES"] = "1"
  else
    env["COSMIC_TEST_TYPES"] = nil
  end
  -- A profiled run's workers write their profiles where it says, with the run's clock and rate; a variable
  -- the runner was given already the core passes on as it starts the worker, so this is for `--profile`. A
  -- sandboxed one relays them instead (below).
  local profile = given.profile
  if profile ~= nil then
    if given.policy == nil then env["COSMIC_PROFILE"] = profile end
    for _, name in ipairs({ "COSMIC_PROFILE_CLOCK", "COSMIC_PROFILE_HZ" }) do
      local value = Env.get(name)
      if value ~= nil and env[name] == nil then env[name] = value end
    end
  end
  local bench = given.bench
  if bench ~= nil then env["COSMIC_TEST_BENCH"] = bench end
  local fds: mut {integer:integer | string} = { [worker.report_fd] = "capture" }
  local relayed_to = given.report
  if relayed_to ~= nil then fds[worker.report_fd] = relayed_to end
  for number, fd in pairs(given.start.fds) do
    fds[number] = fd
  end
  local given_policy = given.policy
  if given_policy ~= nil and promises_nest(given_policy) then
    -- A worker that builds roots of its own is handed no descriptor of the
    -- program ([`Child.start`] refuses it any file open for reading alone:
    -- its owner could reopen it for writing through /proc/self/fd). Its
    -- startup, told of none, opens the artifact by its path and the core
    -- by itself, inside its own root (core/startup.c's `by_path`).
    for _, name in ipairs({ "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD" }) do
      local number = math.tointeger(tonumber(env[name] or ""))
      if number ~= nil then fds[number] = nil end
      env[name] = nil
    end
  end
  local given_policy2 = given.policy
  if given_policy2 ~= nil then
    -- A policy is the whole of its child's environment, which `env` beside
    -- it would contradict: what the worker is given, the one place it is
    -- made whole, goes in the policy's `set_env`.
    local held = given_policy2
    local grants: mut {Sandbox.Grant} = {}
    for _, grant in ipairs(held.grants or {}) do
      grants[#grants + 1] = grant
    end
    -- A sandboxed worker is given no profile directory, which would put a directory of the host in a root that is
    -- to show none (a unix socket it makes is held by that below Landlock ABI 9: core/sandbox_rules.c's
    -- `root_shows_no_socket`), and which a copy of a worker that holds itself could not open a file in: its
    -- processes, its copies with it, relay their profiles on a descriptor the runner reads, the first free from 4.
    local profile_fd: integer? = nil
    if profile ~= nil then
      local free = 4
      while fds[free] ~= nil do free = free + 1 end
      fds[free] = "capture"
      env["COSMIC_PROFILE_FD"] = tostring(free)
      profile_fd = free
    end
    local policy: Sandbox.Policy = { grants = grants, isolate = held.isolate, limits = held.limits,
      setup = { tmp = (held.setup or {}).tmp, database = (held.setup or {}).database, set_env = env } }
    -- `timeout_ns` is Child.FOREVER, which the harness cannot read: it
    -- requires no cosmic.child value. The runner ends a worker past its limit.
    -- The relay carries the profile of each cosmic the worker's tests start too: more than the 16 MiB a stream keeps
    -- by default, whose beginning, cut, loses them all.
    return { argv = argv, profile_fd = profile_fd, options = { timeout_ns = -1,
      policy = policy, cwd = given.cwd, stdin = "null", stdout = "capture", stderr = "stdout",
      fds = fds, process_group = false, capture_limit = if profile_fd ~= nil then RELAY_CAPTURE_LIMIT else nil end,
    } }
  end
  return { argv = argv, options = { timeout_ns = -1, -- Child.FOREVER, as above
    env = env, cwd = given.cwd, stdin = "null", stdout = "capture", stderr = "stdout",
    fds = fds, process_group = true,
  } }
end

-- How many relayed profiles this runner has kept, which names the next.
local relayed_kept = 0
-- The most bytes one chunk holds (core/profile.c writes PIPE_BUF at most) and the most profiles one worker's relay
-- makes files of: what a worker that writes its relay itself can make the runner do.
local relay_chunk_max <const> = 65536
local relay_files_max <const> = 10000

--- Writes the profiles a worker's processes relayed (`relayed`, what its [`Command.profile_fd`] captured) into
--- `dir`, each a file of its own, as a process that wrote there itself would. Each profile comes in chunks, which
--- other processes' may come between (core/profile.c's `relay_chunks`): a line "cosmic-profile-chunk <id> <more>
--- <size>" and that many bytes, `more` 0 at the profile's last. Answers why it stopped short, "" where it did not:
--- a chunk cut off (skipped to the next, so only its profile is lost), a profile whose last chunk never came (its
--- process ended as it wrote), one that is not a profile, more profiles than one worker makes, or a file it could
--- not write.
function worker.keep_relayed(relayed: string, dir: string): string
  local parts: mut {string:mut {string}} = {}
  local trouble = ""
  local kept = 0
  local at = 1
  while at <= #relayed do
    local id, more, size_text, after = relayed:match("^cosmic%-profile%-chunk (%S+) ([01]) (%d+)\n()", at)
    local size = math.tointeger(tonumber(size_text))
    local start = math.tointeger(after)
    if id == nil or size == nil or start == nil or size > relay_chunk_max or size > #relayed - start + 1 then
      -- What is not a whole chunk is skipped to the next one: one cut off loses its profile alone.
      if trouble == "" then
        trouble = "the relayed profiles are cut at byte " .. tostring(at) ..
          (if at == 1 then " (their beginning may be past what a captured stream keeps)" else "" end)
      end
      local next_at = relayed:find("cosmic-profile-chunk ", at + 1, true)
      if next_at == nil then break end
      at = next_at
    else
      local so_far: mut {string} = parts[id] or {}
      local part = relayed:sub(start, start + size - 1)
      so_far[#so_far + 1] = part
      parts[id] = so_far
      at = start + size
      if more == "0" then
        parts[id] = nil
        local profile = table.concat(so_far)
        local pid = profile:match("^cosmic%-profile 1\nprocess (%d+) ")
        if pid == nil or #pid > 10 then
          if trouble == "" then trouble = "a relayed profile is not one: " .. profile:sub(1, 40) end
        elseif kept >= relay_files_max then
          return "a worker relayed more profiles than a worker may (" .. tostring(relay_files_max) .. "); the rest are dropped"
        else
          while true do
            relayed_kept = relayed_kept + 1
            local path = dir .. "/" .. pid .. "-relayed-" .. tostring(sys.getpid()) .. "-" ..
              tostring(relayed_kept) .. ".prof"
            local wrote, why = Fs.write_new(path, profile, 0x180) -- 0600, as core/profile.c makes one
            if wrote then break end
            if why.errno ~= sys.EEXIST then return tostring(why) end
          end
          kept = kept + 1
        end
      end
    end
  end
  if trouble ~= "" then return trouble end
  local unfinished = next(parts)
  if unfinished ~= nil then return "the relayed profile " .. unfinished .. " has no last chunk" end
  return ""
end

--- The modules of `modules`, a worker's [`Report.modules`], that it ran
--- and no key of its test holds, sorted: each of the tree the tool
--- carries (`carried`) that is neither in `loads` nor in the test's
--- import closure (`closure`). A module the tool does not carry is the
--- core's own, or Lua's, which the runtime's identity holds; one it
--- carries that is no module of the tree every key holds ([`internal.build.declared_key`]'s `library`).
local function unkeyed(modules: {string}, carried: {string:boolean},
                       closure: {string:boolean}): {string}
  local listed: mut {string:boolean} = {}
  for _, name in ipairs(worker.loads) do
    listed[name] = true
  end
  local out: mut {string} = {}
  for _, name in ipairs(modules) do
    if carried[name] == true and listed[name] ~= true and closure[name] ~= true then
      out[#out + 1] = name
    end
  end
  table.sort(out)
  return out
end

--- What a process waiting in the kernel at a function of this name is doing, said for a reader of a timed-out
--- test; a name not here is said as it is.
local waits_in: {string:string} = {
  wait_for_partner = "opening a FIFO that no process has open at its other end",
  pipe_read = "waiting to read a pipe",
  pipe_write = "waiting to write a full pipe",
  hrtimer_nanosleep = "sleeping",
  do_nanosleep = "sleeping",
  do_wait = "waiting for a child to end",
  kernel_wait4 = "waiting for a child to end",
  futex_wait_queue = "waiting on a lock or another thread (a futex)",
  futex_wait_queue_me = "waiting on a lock or another thread (a futex)",
  do_epoll_wait = "polling descriptors",
  ep_poll = "polling descriptors",
  do_sys_poll = "polling descriptors",
  do_select = "polling descriptors",
  unix_stream_read_generic = "reading a Unix socket",
  sk_wait_data = "reading a socket",
  inet_csk_accept = "accepting on a socket",
  locks_lock_inode_wait = "waiting for a file lock",
  flock_lock_inode_wait = "waiting for a file lock",
}

--- The name, state, parent, process group and session of the process `/proc/<pid>/stat` (`stat`) says, nil where it
--- is not of that form: the name is between the first `(` and the last `)`, which the name itself may hold.
local function stat_of(stat: string): {comm: string, state: string, parent: integer, group: integer, session: integer}?
  local open = stat:find("(", 1, true)
  local close: integer? = nil
  for at = #stat, 1, -1 do
    if stat:byte(at) == 41 then
      close = at
      break
    end
  end
  if open == nil or close == nil or close < open then return nil end
  local state, parent, group, session = stat:sub(close + 1):match("^ (%S+) (%d+) (%d+) (%d+)")
  if state == nil or parent == nil or group == nil or session == nil then return nil end
  return { comm = stat:sub(open + 1, close - 1), state = state, parent = math.tointeger(tonumber(parent)) or 0,
    group = math.tointeger(tonumber(group)) or 0, session = math.tointeger(tonumber(session)) or 0 }
end

--- Where the processes of the worker `pid` wait as it runs past its deadline, read from `proc` (default "/proc"):
--- for each of its tree -- its descendants, and those in its process group or session, which an orphan of the tree
--- stays in -- that started none of the others, its name and pid, and the kernel function it waits in
--- (`/proc/<pid>/wchan`), with what that means where [`waits_in`] knows, or that it was running. "" where there is no
--- such `proc` (not Linux) or the worker is gone. At most three are said.
function worker.waited(pid: integer, proc?: string): string
  local root = proc or "/proc"
  local names, _ = Fs.list(root)
  if names == nil then return "" end
  local children: mut {integer:mut {integer}} = {}
  local about: mut {integer:{comm: string, state: string}} = {}
  -- A process its tree left, which the runner or a sandbox's init adopted, is still in the worker's group or session.
  local queue: mut {integer} = {}
  for _, name in ipairs(names) do
    local each = name:match("^%d+$") and math.tointeger(tonumber(name))
    if each ~= nil then
      local stat, _ = Fs.read(root .. "/" .. name .. "/stat")
      if stat ~= nil then
        local read = stat_of(stat)
        if read ~= nil then
          about[each] = { comm = read.comm, state = read.state }
          if each ~= pid and (read.group == pid or read.session == pid) then
            queue[#queue + 1] = each
          end
          local siblings = children[read.parent] or {}
          siblings[#siblings + 1] = each
          children[read.parent] = siblings
        end
      end
    end
  end
  if about[pid] == nil then return "" end
  table.insert(queue, 1, pid)
  local leaves: mut {integer} = {}
  -- A snapshot of /proc read as processes come and go can hold a cycle of reused pids: each is walked once.
  local seen: mut {integer:boolean} = {}
  local at = 1
  while queue[at] ~= nil do
    local this = assert(queue[at])
    at = at + 1
    if seen[this] ~= true then
      seen[this] = true
      local below = children[this]
      if below == nil then
        leaves[#leaves + 1] = this
      else
        for _, child in ipairs(below) do
          queue[#queue + 1] = child
        end
      end
    end
  end
  table.sort(leaves)
  local said: mut {string} = {}
  for _, leaf in ipairs(leaves) do
    if #said == 3 then
      said[#said + 1] = "and " .. tostring(#leaves - 3) .. " more"
      break
    end
    local stated = assert(about[leaf])
    local comm, state = stated.comm, stated.state
    local read, _ = Fs.read(root .. "/" .. tostring(leaf) .. "/wchan")
    local wchan = (read or ""):match("^%s*(.-)%s*$") or ""
    local doing: string
    if state == "R" then
      doing = "was running"
    elseif wchan ~= "" and wchan ~= "0" then
      local meaning = waits_in[wchan]
      doing = "waited in the kernel at " .. wchan .. (if meaning ~= nil then ", " .. meaning else "" end)
    else
      doing = "was in state " .. state
    end
    said[#said + 1] = comm .. " (pid " .. tostring(leaf) .. ") " .. doing
  end
  return table.concat(said, "; ")
end

local function ending(result: Child.Result): string
  local signal = result.signal
  if signal ~= nil then return "was killed by signal " .. tostring(signal) end
  return "exited with status " .. tostring(result.code)
end

--- Reads a finished worker (`judging`) into its test's verdict: what it
--- reported, unless it could not be supervised, ran past its deadline,
--- or ended before it reported; a pass fails where what it started
--- outlived it, its process ended unsuccessfully, or it ran a module no key of its test holds
--- (`unkeyed`), which would let an edit to that module leave the pass
--- standing.
function worker.judge(judging: worker.Judging): worker.Judgement
  local result = judging.result
  if result == nil and judging.refused == true then
    return { passed = false, message = judging.trouble, skipped = "" }
  elseif result == nil then
    return { passed = false, skipped = "",
      message = "the test process could not be supervised: " .. judging.trouble }
  end
  if result.timed_out then
    local waited = judging.waited or ""
    return { passed = false, skipped = "", message = "timed out after " ..
        tostring(judging.timeout_ns // SECOND_NS) .. " s; " ..
        (if judging.sandboxed then "its pid namespace" else "its process group" end) .. " was ended" ..
        (if waited ~= "" then "\n  as it ran out: " .. waited else "" end) }
  end
  local captured = result.captured[worker.report_fd]
  local report: worker.Report? = nil
  local decode_trouble = "no report"
  if captured ~= nil then report, decode_trouble = worker.decode(captured) end
  if report == nil then
    return { passed = false, skipped = "", message = "the test process " .. ending(result) ..
        " before it reported (" .. decode_trouble .. ")" }
  end
  if report.passed and judging.checks == true and report.checked ~= true then
    return { report = report, passed = false, skipped = "", message = "its worker was to run with the checks of " ..
        "a checked run, but `__fact` or `__cosmic_tc` was not the harness's own hook when it reported, so its pass " ..
        "would have checked nothing" }
  end
  local judgement: worker.Judgement = { report = report, passed = report.passed,
    message = report.message }
  if not result.ok or result.code ~= 0 or result.signal ~= nil then
    local message = "the test process " .. ending(result) .. " after it reported"
    judgement.passed = false
    judgement.message = if report.message ~= "" then report.message .. "\n  " .. message else message end
  end
  local closure = judging.closure
  local carried = judging.carried
  if judgement.passed and carried ~= nil and closure ~= nil then
    local names = unkeyed(report.modules, carried, closure)
    if #names > 0 then
      judgement.passed = false
      judgement.message = "its worker ran " .. table.concat(names, ", ") .. ", which the " ..
        "tool carries and neither its module's import closure nor the modules every " ..
        "worker loads hold, so no key of its test does: require " ..
        (if #names == 1 then "it" else "each" end) .. " at the top level of its module, or, where " ..
        "every worker loads it, name it in internal/build/test_worker.tl's `worker.loads`"
    end
  end
  local remains = result.remains
  if judgement.passed and remains ~= nil then
    -- The test passed, but what it started outlived it.
    judgement.passed, judgement.message = false, remains
  elseif judgement.passed and judging.trouble ~= "" then
    judgement.passed, judgement.message = false, judging.trouble
  end
  -- Only a pass is skipped instead: a failure is one, skip or not.
  judgement.skipped = (if judgement.passed then report.skipped else nil end) or ""
  judgement.skip_needs = (if judgement.passed then report.skip_needs else nil end) or ""
  judgement.deliberate = ""
  -- A test that also asserted checked something: it is no deliberate non-check.
  if judgement.passed and judgement.skipped == "" and report.asserted == 0 then
    judgement.deliberate = report.deliberate
  end
  judgement.unchecked = judgement.passed and judgement.skipped == "" and report.loaded and
    report.asserted == 0 and judgement.deliberate == ""
  return judgement
end

--- [`confine.unseen`] and the message ENOENT stands for, as this module
--- loads: what a failure's report says is not its test's to change.
local unseen = confine.unseen
local not_found = sys.errno_message(sys.ENOENT)

--- What the failure `message` of a sandboxed worker's load or test
--- gains: why each start it made found nothing for what the sandbox left
--- out (`heard`), and why each absolute path the message says was not
--- found was not, where the sandbox is why ([`confine.unseen`]) -- a
--- line each, but for what the message says already. A bare `assert`
--- on a start's result says nothing of it itself.
local function unseen_note(message: string, heard: {string}): string
  local lines: mut {string} = {}
  local function add(why: string)
    if message:find(why, 1, true) ~= nil then return end
    for _, line in ipairs(lines) do
      if line == why then return end
    end
    lines[#lines + 1] = why
  end
  for _, why in ipairs(heard) do
    add(why)
  end
  -- A path starts the message or follows a space, a quote or a
  -- parenthesis: the tail of a relative path or a URL is none.
  for path in ("\n" .. message):gmatch("[%s'\"(](/[^%s:'\"]+): " ..
        not_found:gsub("%p", "%%%0")) do
    local why = unseen(path, "reads")
    if why ~= nil then add(why) end
  end
  if #lines == 0 then return "" end
  return "\n  " .. table.concat(lines, "\n  ")
end

--- The first line a forking worker writes its runner once it will fork.
local FORKS <const> = "cosmic-test-forks-1"

--- The most bytes kept of what one test of a forking worker printed, the newest: what [`cosmic.child`] keeps of a
--- captured stream.
local OUTPUT_LIMIT <const> = 16 * 1024 * 1024

--- Reads the record of a forking worker that starts at byte `at` of `buffer`, what its runner has read of the
--- worker's report so far: the record, or nil where it is not whole yet.
function worker.record_at(buffer: string, at: integer): worker.Forked?
  local stop = buffer:find("\n", at, true)
  if stop == nil then return nil end
  local line = buffer:sub(at, stop - 1)
  local after = stop + 1
  if line == FORKS then return { kind = "forks", after = after } end
  local reason = line:match("^unforkable ([0-9a-f]*)$")
  local kind = "unforkable"
  if reason == nil then reason, kind = line:match("^retire ([0-9a-f]*)$"), "retire" end
  local why = if reason ~= nil then unhex(reason) else nil end
  if why ~= nil then return { kind = kind, why = why, after = after } end
  local name, started = line:match("^test ([0-9a-f]+) (%d+)$")
  local decoded = if name ~= nil then unhex(name) else nil end
  local started_ns = math.tointeger(tonumber(started))
  if decoded ~= nil and started_ns ~= nil then
    return { kind = "test", name = decoded, started_ns = started_ns, after = after }
  end
  local printed = math.tointeger(tonumber(line:match("^output (%d+)$")))
  if printed ~= nil then
    if #buffer < after + printed - 1 then return nil end
    return { kind = "output", output = buffer:sub(after, after + printed - 1), after = after + printed }
  end
  local code_text, signal_text, report_text, output_text = line:match("^result (%-?%d+) (%-?%d+) (%d+) (%d+)$")
  local code, signal = math.tointeger(tonumber(code_text)), math.tointeger(tonumber(signal_text))
  local report_size, output_size = math.tointeger(tonumber(report_text)), math.tointeger(tonumber(output_text))
  if code ~= nil and signal ~= nil and report_size ~= nil and output_size ~= nil then
    local done = after + report_size + output_size
    if #buffer < done + 4 then return nil end
    if buffer:sub(done, done + 4) == "done\n" then
      return { kind = "result", code = code, signal = signal,
        report = buffer:sub(after, after + report_size - 1),
        output = buffer:sub(after + report_size, done - 1), after = done + 5 }
    end
  end
  return { kind = "malformed", why = line:sub(1, 80), after = after }
end

--- The end of a copy as [`worker.judge`] reads a worker's: `record`, a "result" record, with `printed`, all the copy
--- printed. It is made here, in the harness, since it is what a pass is read from.
function worker.forked_result(record: worker.Forked, printed: string): Child.Result
  local code, signal = record.code, record.signal
  return { code = if code ~= nil and code >= 0 then code else nil end,
    signal = if signal ~= nil and signal >= 0 then signal else nil end,
    ok = code == 0, timed_out = false, stdout = printed,
    captured = { [worker.report_fd] = record.report or "" }, truncated = false }
end

--- The end of a copy whose worker ended, as `ended`, before it wrote the copy's result: the worker's end with no
--- report, and `printed`, what the copy had printed. Nil where the worker's end is not known.
function worker.unreported_result(ended: Child.Result?, printed: string): Child.Result?
  if ended == nil then return nil end
  return { code = ended.code, signal = ended.signal, ok = false, timed_out = ended.timed_out,
    stdout = printed, captured = {}, truncated = ended.truncated }
end

--- Whether a worker on this host can run its tests in copies of itself: where Landlock scopes signals (ABI 6), so
--- that a copy can be held to signalling itself and what it starts ([`process.fork`]'s `scoped`), and its worker's
--- promises filter, which then leaves signals to that scope, lets a copy signal itself. False and why where not.
local cannot_fork: string? = nil
function worker.forks_here(): boolean, string
  local known = cannot_fork
  if known == nil then
    local abi, trouble = process.landlock_abi()
    if abi == nil then
      known = "no Landlock: " .. trouble
    elseif abi < 6 then
      known = "this kernel's Landlock scopes no signal (ABI " .. tostring(abi) .. ")"
    else
      known = ""
    end
    cannot_fork = known
  end
  if known ~= "" then return false, known end
  return true, ""
end

--- A stream for a forking worker's records ([`worker.Invocation`]'s `report`), or nil and why. It carries the
--- runner's word back too ([`worker.go_on`], [`worker.stop`]), so it is a pair of sockets, not a pipe.
function worker.relay(): worker.Relay?, string
  local pair, trouble = process.stream_pair()
  if pair == nil then return nil, trouble end
  local reader, writer = assert(pair[1]), assert(pair[2])
  -- The runner's word to a worker that has ended must fail, not end the run: a write to a stream whose reader is
  -- gone raises SIGPIPE unless the process ignores it, as [`Child.start`] does for a child's stdin it writes.
  local set, set_trouble = process.ignore_sigpipe()
  local failed: string? = if set then nil else set_trouble end
  if set then
    local unblocked, unblock_trouble = sys.set_nonblocking(reader, true)
    if not unblocked then failed = unblock_trouble end
  end
  if failed ~= nil then
    local _, _ = sys.close(reader)
    local _, _ = sys.close(writer)
    return nil, failed
  end
  return { reader = reader, writer = writer }, ""
end

--- What of this process a copy of it would carry and a process started afresh would not have changed by loading
--- its module: the lines of /proc/thread-self/status that say its threads, its filters, its mask and how it takes
--- each signal, what each open descriptor names and where it is. "" where /proc cannot be read, which no two
--- readings equal.
local function carried(): string
  local status, _ = Fs.read("/proc/thread-self/status")
  local open, _ = sys.readdir("/proc/thread-self/fd")
  if status == nil or open == nil then return "" end
  local lines: mut {string} = {}
  for line in status:gmatch("[^\n]+") do
    local field = line:match("^([%w_]+):")
    if field == "Threads" or field == "Seccomp_filters" or field == "NoNewPrivs" or field == "Umask" or
        field == "SigBlk" or field == "SigIgn" or field == "SigCgt" then
      lines[#lines + 1] = line
    end
  end
  local numbers: mut {string} = {}
  for number in pairs(open) do
    numbers[#numbers + 1] = number
  end
  table.sort(numbers)
  for _, number in ipairs(numbers) do
    local named, _ = sys.readlink("/proc/thread-self/fd/" .. number)
    -- The listing's own descriptor is gone by now, and names nothing.
    if named ~= nil and named:find("/fd$") == nil then
      table.insert(lines, number .. " " .. named)
    end
  end
  local cwd, _ = sys.getcwd()
  table.insert(lines, "cwd " .. (cwd or "?"))
  return table.concat(lines, "\n")
end

--- The first line of `after` that `before` does not have at its place, beside the line `before` has there.
local function differing(before: string, after: string): string
  local was: mut {string} = {}
  for line in before:gmatch("[^\n]+") do
    was[#was + 1] = line
  end
  local at = 0
  for line in after:gmatch("[^\n]+") do
    at = at + 1
    if was[at] ~= line then
      return "`" .. line .. "`, which was `" .. (was[at] or "nothing") .. "`"
    end
  end
  return "`" .. (was[at + 1] or "nothing") .. "` is gone"
end

--- What an entry of the tmpfs was before any test ran, which [`restore`] gives it again.
local record Was
  kind: string
  mode: integer
  atime: integer
  atime_ns: integer
  mtime: integer
  mtime_ns: integer
end

--- Adds to `lines` what `path` is and, of a directory, what is beneath it, in order: each entry's kind, its mode,
--- the size of a file and where a link points; and to `held`, where given, each by its path.
local function shape(path: string, lines: mut {string}, depth: integer, held?: mut {string:Was})
  local there, why = sys.lstat(path)
  if there == nil then
    table.insert(lines, path .. " " .. why)
    return
  end
  local detail = ""
  if there.kind == "link" then
    local target, _ = sys.readlink(path)
    detail = target or "?"
  elseif there.kind ~= "dir" then
    detail = tostring(there.size)
  end
  table.insert(lines, path .. " " .. there.kind .. " " .. tostring(there.mode) .. " " .. detail)
  if held ~= nil then
    held[path] = { kind = there.kind, mode = there.mode, atime = there.atime, atime_ns = there.atime_ns,
      mtime = there.mtime, mtime_ns = there.mtime_ns }
  end
  if there.kind ~= "dir" or depth > 16 then return end
  local entries, _ = sys.readdir(path)
  local names: mut {string} = {}
  for name in pairs(entries or {}) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    shape(path .. "/" .. name, lines, depth + 1, held)
  end
end

--- What `root` holds, itself and all beneath it ([`shape`]): the one place a forking worker can write, which is
--- its sandbox's /tmp where its scratch directory is its own and it does not hold itself, and its scratch directory
--- where that is the host's or the worker holds itself ([`test_hold.of_merged`]).
local function written(root: string, held?: mut {string:Was}): string
  local lines: mut {string} = {}
  shape(root, lines, 0, held)
  return table.concat(lines, "\n")
end

--- Whether a process other than this one and its namespace's init runs in this pid namespace, as its /proc lists
--- them; true where /proc cannot be listed, since none can then be ruled out.
local function others_run(): boolean
  local entries, _ = sys.readdir("/proc")
  if entries == nil then return true end
  local own = tostring(sys.getpid())
  for name in pairs(entries) do
    if name:find("^%d+$") ~= nil and name ~= "1" and name ~= own then return true end
  end
  return false
end

--- Everything `fd`, a descriptor that does not wait, holds now, added to `chunks`: whether it is still open, false
--- once its writers have all closed it.
local function take(fd: integer, chunks: mut {string}): boolean
  while true do
    local data, _ = sys.read(fd, 65536)
    if data == nil then return true end
    if data == "" then return false end
    chunks[#chunks + 1] = data
  end
end

--- The process's standard output and error set aside while a file takes what is written to them ([`keep_output`]).
local record Kept
  --- The file, open to read.
  file: integer
  out: integer
  err: integer
end

--- Points this process's standard output and error at a new file in `directory` that has no name, until [`put_back`]
--- puts them back: nil where it cannot, with both as they were.
local function keep_output(directory: string): Kept?
  local made, _ = sys.open_temporary(directory .. "/load-output", 0x180)
  if made == nil then return nil end
  -- Written through the descriptor it was made with, and read back through another.
  local reading, _ = sys.open(made.path, sys.O_RDONLY)
  local _, _ = sys.unlink(made.path)
  local out, _ = sys.dup(1)
  local err, _ = sys.dup(2)
  if reading == nil or out == nil or err == nil then
    if reading ~= nil then local _, _ = sys.close(reading) end
    if out ~= nil then local _, _ = sys.close(out) end
    if err ~= nil then local _, _ = sys.close(err) end
    local _, _ = sys.close(made.fd)
    return nil
  end
  local _, _ = sys.dup2(made.fd, 1)
  local _, _ = sys.dup2(made.fd, 2)
  local _, _ = sys.close(made.fd)
  return { file = reading, out = out, err = err }
end

--- Puts the standard output and error back as `held` found them and returns what was written meanwhile, the
--- newest [`OUTPUT_LIMIT`] bytes of it; nil where it cannot be read.
local function put_back(held: Kept): string?
  local _, _ = sys.dup2(held.out, 1)
  local _, _ = sys.dup2(held.err, 2)
  local _, _ = sys.close(held.out)
  local _, _ = sys.close(held.err)
  local size_of, _ = sys.fstat(held.file)
  local text: string? = nil
  if size_of ~= nil then
    local from = math.max(0, size_of.size - OUTPUT_LIMIT)
    local chunks: mut {string} = {}
    local whole = true
    while from < size_of.size do
      local data, _ = sys.pread(held.file, size_of.size - from, from)
      if data == nil or data == "" then
        whole = false
        break
      end
      chunks[#chunks + 1] = data
      from = from + #data
    end
    if whole then text = table.concat(chunks) end
  end
  local _, _ = sys.close(held.file)
  return text
end

--- Removes from `directory` and beneath it every entry `kept` does not name by its path, each with what is beneath
--- it, and gives each directory it names the mode it had. False and why at the first that cannot be.
local function sweep_new(directory: string, kept: {string:Was}, depth: integer): boolean, string
  local entries, list_trouble = sys.readdir(directory)
  if entries == nil then return false, directory .. ": " .. list_trouble end
  for name, kind in pairs(entries) do
    local path = directory .. "/" .. name
    local was = kept[path]
    if was == nil then
      local gone, trouble = Fs.remove_tree(path)
      if not gone then return false, tostring(trouble) end
    elseif kind == "dir" then
      -- Its mode first, which a test may have changed, and which may be what keeps it from being listed.
      local there, _ = sys.lstat(path)
      if there ~= nil and there.mode ~= was.mode then
        local set, trouble = sys.chmod(path, was.mode & 0xfff)
        if not set then return false, path .. ": " .. trouble end
      end
      if depth < 16 then
        local swept, trouble = sweep_new(path, kept, depth + 1)
        if not swept then return false, trouble end
      end
    end
  end
  return true, ""
end

--- Puts what a worker can write, `root` and all beneath it, back as it was before a test that passed ran: the
--- sandbox's tmpfs, or the worker's scratch directory where that is a directory of the host's, which is then all
--- of the tmpfs it is given. Nothing is left there but what `kept` names by
--- its path, which is what was there before any test ran, each directory of those with the mode it had, each entry
--- but a link with the times it was read and changed at, and the directory `children` there again. A test's own
--- directory is emptied so, and what it made beside it (`TMPDIR`), in /tmp (where it may write there) or in its build
--- directories. What else
--- it changed of an entry that was there is not put back: its worker finds a file of another size or kind
--- ([`written`]) and retires. False and why where an entry cannot be put back.
---
--- Not put back, since nothing can: the time an entry's status last changed, which a test that removed or made a
--- file beside it moved.
local function restore(root: string, children: string?, kept: {string:Was}): boolean, string
  local top = kept[root]
  local now_top, _ = sys.lstat(root)
  if top ~= nil and now_top ~= nil and now_top.mode ~= top.mode then
    local _, _ = sys.chmod(root, top.mode & 0xfff)
  end
  local swept, trouble = sweep_new(root, kept, 0)
  if not swept then return false, trouble end
  if children ~= nil then
    local there, _ = sys.lstat(children)
    if there == nil then
      local remade, remade_trouble = sys.mkdir(children, 0x1c0)
      if not remade then return false, children .. ": " .. remade_trouble end
    end
  end
  for path, was in pairs(kept) do
    -- Only where a time moved. The time it was last read moves for an entry no test can write too, a mount of
    -- the host's to read, which takes no time: that one is left, the host's as any worker's reading moves it.
    local now, _ = sys.lstat(path)
    if was.kind ~= "link" and now ~= nil then
      local changed = now.mtime ~= was.mtime or now.mtime_ns ~= was.mtime_ns
      local read = now.atime ~= was.atime or now.atime_ns ~= was.atime_ns
      if changed or read then
        local timed, time_trouble = sys.utimensat(path, was.atime, was.atime_ns, was.mtime, was.mtime_ns)
        if not timed and changed then return false, path .. ": " .. time_trouble end
      end
    end
  end
  return true, ""
end

--- Runs each of `names`, a module's tests, in a copy of this process, one after another, and writes the runner a
--- record of each ([`worker.Forked`]). `tested` runs one test here and returns its report as text, `children` is where
--- what a test starts writes its coverage, `root` is the directory that holds all the worker can write
--- ([`restore`]), and `before` is what
--- [`carried`] and [`written`] returned before the module loaded, and `preface` what the load printed, nil where
--- that could not be kept. With `asks`, a failing test's directory is one a person is shown, and the runner may
--- fail a test this worker saw pass (one that made no call to `assert`, in a held run): so the worker waits for
--- the runner's word after each pass, and puts nothing back unless that is [`worker.go_on`].
---
--- It forks only where a copy is what a worker started afresh would be once it had loaded the module: the load
--- left this process as it was but for its memory (`carried`), wrote nothing (`written`), and started no process,
--- none that runs and none that ended. Otherwise it says why ("unforkable") and runs nothing.
---
--- Each copy is held to signalling itself and what it starts ([`process.fork`]'s `scoped`), has a pipe of its own
--- for its output and one for its report, and no descriptor of the runner's. Once it has ended, this process
--- writes what it reported and printed. It goes on to the next test only after one that passed and left no
--- process running, once `root` is as it was before any test ran ([`restore`]); after any other, or where it
--- cannot be put back, it retires, saying why, and its namespace ends with it as a worker's does.
---
--- In the copy it returns nil, the test's report written: the copy returns from [`worker.run`] as any worker does.
local function fork_tests(names: {string}, tested: function(string): string, children: string?,
                          before: string, preface: string?, root: string, asks: boolean): integer?
  local relay = worker.report_fd
  local why = ""
  local now = carried()
  if preface == nil then
    why = "what its load printed could not be kept for its tests"
  elseif before == "" or now == "" then
    why = "its /proc could not be read, to say what its load left"
  elseif now .. "\n" .. written(root) ~= before then
    why = "its load left a descriptor, a file, a filter or a signal's handling changed: " ..
      differing(before, now .. "\n" .. written(root))
  elseif others_run() then
    why = "a process beside it runs in its namespace"
  else
    -- A worker is the second process of a pid namespace of its own, so the first it starts is the third: any other
    -- number says its load started one, which has ended since. A copy would not be what a worker that started it
    -- is ([`cosmic.child`] remembers that it adopts orphans, which the kernel forgets of a copy).
    local probe, _ = process.fork(false)
    if probe == 0 then sys.exit(0) end
    if probe ~= nil then local _, _ = process.waitpid(probe, false) end
    if probe ~= 3 or sys.getpid() ~= 2 then why = "its load started a process" end
    -- What the probe wrote of its own coverage, as a process a test starts does, is no test's.
    if children ~= nil then
      local reports, _ = sys.readdir(children)
      for name in pairs(reports or {}) do
        local _, _ = Fs.remove(children .. "/" .. name)
      end
    end
  end
  if why ~= "" then
    local _, _ = from_fd(relay):write("unforkable " .. hex(why) .. "\n")
    return 0
  end
  -- What is still to write the runner, in order. The runner is one process that records each result as it reads
  -- it, and a worker that waited for it to read would leave its processor idle meanwhile: so the descriptor does
  -- not wait, a record goes out as the stream takes it, while the next test runs, and what is left goes out, waited
  -- for, before this worker ends. A worker that asks does wait after each test (`allowed`, below): its test's
  -- directory is not its to empty before the runner has recorded the test.
  local outbox: mut {string} = {}
  local _, _ = sys.set_nonblocking(relay, true)
  -- Writes what the stream takes now. False once the runner is gone.
  local sent_of_first = 0
  local function send(): boolean
    while true do
      local data = outbox[1]
      if data == nil then return true end
      -- The stream takes a part of a large record at a time, written from the record as it stands.
      local sent, _, number = sys.write(relay, data, sent_of_first + 1, 65536)
      if sent == nil then return number == sys.EAGAIN or number == sys.EINTR end
      sent_of_first = sent_of_first + sent
      if sent_of_first >= #data then
        table.remove(outbox, 1)
        sent_of_first = 0
      end
    end
  end
  -- Writes all that is left, waiting for the runner to read.
  local function send_all()
    while outbox[1] ~= nil and send() do
      if outbox[1] ~= nil then local _, _ = sys.poll({ relay }, { sys.POLLOUT }, -1) end
    end
  end
  -- Whether the runner says to go on after the test whose result was just queued: all of the outbox written
  -- first, then its word waited for. Not where it says to stop, or is gone.
  local function allowed(): boolean
    send_all()
    if outbox[1] ~= nil then return false end
    while true do
      local _, _ = sys.poll({ relay }, { sys.POLLIN }, -1)
      local word, _, number = sys.read(relay, 1)
      if word ~= nil then return word == worker.go_on end
      if number ~= sys.EAGAIN and number ~= sys.EINTR then return false end
    end
  end
  -- What `root` holds now, before any test runs, and each entry of it.
  local kept: mut {string:Was} = {}
  local clean = written(root, kept)
  outbox[#outbox + 1] = FORKS .. "\n"
  for index, name in ipairs(names) do
    local output, output_trouble = sys.pipe()
    local report, report_trouble = sys.pipe()
    if output == nil or report == nil then
      table.insert(outbox, "retire " .. hex("a pipe: " .. (output_trouble or "") .. (report_trouble or "")) .. "\n")
      send_all()
      return 0
    end
    table.insert(outbox, "test " .. hex(name) .. " " .. tostring(monotonic_ns()) .. "\n")
    local pid, fork_trouble = process.fork(true)
    if pid == nil then
      table.insert(outbox, "result -1 -1 0 0\ndone\nretire " .. hex("fork: " .. fork_trouble) .. "\n")
      send_all()
      return 0
    end
    if pid == 0 then
      -- The test's own streams, and nothing of the runner's: what it writes, its worker relays.
      -- Its report goes where a worker's does, on the same descriptor, so that the copy has the descriptors a
      -- worker of its test's own has and no other: the next it opens has the number it would have there.
      local _, _ = sys.close(output.reader)
      local _, _ = sys.close(report.reader)
      local _, _ = sys.dup2(report.writer, relay)
      local _, _ = sys.close(report.writer)
      local _, _ = sys.dup2(output.writer, 1)
      local _, _ = sys.dup2(output.writer, 2)
      local _, _ = sys.close(output.writer)
      -- What the copy read is in its own report, as its worker's would be: it tells it nowhere else.
      if children ~= nil then Coverage.children(children) end
      if preface ~= nil and preface ~= "" then local _, _ = stdout:write(preface) end
      local wrote, write_trouble = from_fd(relay):write(tested(name))
      if not wrote then
        complain("the test report: " .. tostring(write_trouble))
        return 2
      end
      return nil
    end
    local _, _ = sys.close(output.writer)
    local _, _ = sys.close(report.writer)
    local _, _ = sys.set_nonblocking(output.reader, true)
    local _, _ = sys.set_nonblocking(report.reader, true)
    local reported: mut {string} = {}
    -- What it prints goes to the runner as it comes, so that the runner has it of a test whose worker it ends.
    local function relay_output(): boolean
      local printed: mut {string} = {}
      local open = take(output.reader, printed)
      for _, data in ipairs(printed) do
        table.insert(outbox, "output " .. tostring(#data) .. "\n" .. data)
      end
      return open
    end
    local watch, _ = process.exit_watch(pid)
    local ended: process.ChildStatus? = nil
    local printing, reporting = true, true
    while ended == nil do
      local fds: mut {integer} = {}
      local events: mut {integer} = {}
      if printing then fds[#fds + 1], events[#events + 1] = output.reader, sys.POLLIN end
      if reporting then fds[#fds + 1], events[#events + 1] = report.reader, sys.POLLIN end
      if watch ~= nil then fds[#fds + 1], events[#events + 1] = watch, sys.POLLIN end
      if outbox[1] ~= nil then fds[#fds + 1], events[#events + 1] = relay, sys.POLLOUT end
      -- With no watch of its exit, its end is looked for every millisecond.
      local _, _ = sys.poll(fds, events, if watch ~= nil then -1 else 1 end)
      if printing then printing = relay_output() end
      local _ = send()
      if reporting then reporting = take(report.reader, reported) end
      local status, _ = process.waitpid(pid, true)
      if status == nil then
        ended = { pid = pid, code = -1, signal = -1 }
      elseif status.pid == pid then
        ended = status
      end
    end
    -- What it and the processes it started wrote before it ended; one still running may hold a pipe open, and is
    -- not waited for.
    local _ = relay_output()
    local _ = take(report.reader, reported)
    local _, _ = sys.close(output.reader)
    local _, _ = sys.close(report.reader)
    if watch ~= nil then local _, _ = sys.close(watch) end
    local said = table.concat(reported)
    local strays = others_run()
    -- Its result goes out before anything is put back, which is no part of its test's time.
    table.insert(outbox, "result " .. tostring(ended.code) .. " " .. tostring(ended.signal) .. " " ..
        tostring(#said) .. " 0\n" .. said .. "done\n")
    local _ = send()
    local retire = ""
    if ended.code ~= 0 or said:find("\npassed 1\n", 1, true) == nil or said:sub(-5) ~= "\nend\n" then
      retire = "its test did not pass"
    elseif strays then
      retire = "its test " .. name .. " left a process running"
    elseif index < #names and asks and not allowed() then
      retire = "the runner failed its test"
    elseif index < #names then
      local restored, restore_trouble = restore(root, children, kept)
      if not restored then
        retire = "its test's directory could not be emptied: " .. restore_trouble
      else
        local left = written(root)
        if left ~= clean then
          retire = "its test left what was there before it changed: " .. differing(clean, left)
        end
      end
    end
    if retire ~= "" then table.insert(outbox, "retire " .. hex(retire) .. "\n") end
    if retire ~= "" or not send() then break end
  end
  send_all()
  return 0
end

--- The purge delay a worker sets ([`sys.purge_delay`]), in milliseconds. The core starts every process at 0, so the
--- copies a build forks share no freed page they would copy; a worker's tests free and take pages again at once, and
--- at 0 each is faulted in and zeroed again: with every process at 10, a full run on 12 processors spent 369 s in the
--- kernel where it spent 437 s at 0, and 100 did no better, but a cold `cosmic check .` peaked 0.4 GB higher. So only
--- a worker and the copies it forks wait: a build or `cosmic test` a test starts is a program of its own, and starts
--- at 0 again (or at what MIMALLOC_PURGE_DELAY names, which a worker sets over).
local purge_delay_ms <const> = 10

--- Runs the one test the command line names and writes its report.
--- Exits 0 once the report is written, whatever the verdict; anything
--- else fails even if a finalizer ends the process after the report was
--- written.
---
---
--- - `children` is a directory, not yet there, to collect the coverage
---   of the processes the test starts in.
--- - `needs` is what the build read of the module's [`cosmic.test`]
---   declaration ([`test_inputs.canonical`]), "" or absent for none. A
---   module whose `policy` call stands for anything else fails to load.
--- - `--sandboxed` says the worker runs in a sandbox, which every
---   process its test starts inherits ([`confine.call`]'s `sandboxed`).
--- - `closure` is the names of the module's import closure
---   ([`test_inputs.modules`]), one argument each. Its load and its test
---   may `require` these of the tree and nothing else of it
---   (`refusal`). Absent for no such hold; a closure holds its module
---   at least.
--- - `tree` is the names of every module of the tree, one argument
---   each. The store a sandboxed worker is given does not hold them
---   beyond its closure, and a key need not hold them: a name there
---   only turns a `require` of a module outside the closure into a
---   refusal, never into a load.
--- - `--fork <count> <test>...` after `--sandboxed` and what follows it names the module's tests to run, in
---   place of `test`: the worker loads the module, then runs each in a copy of itself (a fork), one after
---   another, and writes the runner a record of each ([`worker.Forked`]) on its report descriptor, which the
---   runner reads as it comes; where a copy would not be what a worker of the test's own is, it runs none and
---   says why.
--- - `--store <store>` ahead of the closure names the store to attach:
---   where a sandboxed worker's sandbox gives it, or, unsandboxed, the
---   store of the module's closure ([`internal.build.closure_store`]), whose key
---   holds it by that store's address, or the projection for a module
---   that declares `store`. A worker resolves no build directory itself
---   ([`worker.loads`] holds no hashing but the key's own).
---
--- `--worker-no-tool` in place of `--worker` holds the worker, once its
--- store is attached and before anything of the test loads, to the
--- restriction `--hold` gives, with `x` taken off this very program and
--- no grant left at the store ([`internal.build.test_hold`]). That is a
--- sandboxed worker whose module does not declare `tool`, so what the
--- program would run, the tool's own modules, which no key of the test
--- holds, is none of its test's ([`Hold`]). `argv`: `cosmic test --worker <root> <module> <test> <tmp>
--- <children> <needs> [--sandboxed] --store <store> <closure>... --tree <tree>...`.
function worker.run(argv: {string}): integer
  -- Not a failure where it cannot be set (macOS's malloc keeps its own): a worker runs as well at 0.
  local _, _ = sys.purge_delay(purge_delay_ms)
  -- A run started with `nohup` ignores SIGHUP, as each process it starts then does. A test finds the signal as any
  -- other run has it.
  local _, _ = sys.disposition(sys.SIGHUP, "default")
  local root, module_path, name, tmp = argv[3], argv[4], argv[5], argv[6]
  local children_path = argv[7]
  local expected_needs = argv[8] or ""
  if root == nil or module_path == nil or name == nil or tmp == nil or
      children_path == nil then
    complain("test --worker needs a root, a module, a test and two directories")
    return 2
  end
  -- The closure's names start after `--store` and its path.
  local first = 9
  local sandboxed = argv[first] == "--sandboxed"
  local hold_text: string? = nil
  local own_scratch = false
  if sandboxed then
    first = first + 1
    if argv[first] == "--own-scratch" then
      own_scratch, first = true, first + 1
    end
    if argv[first] == "--hold" then
      hold_text = argv[first + 1]
      if hold_text == nil then
        complain("test --worker: --hold needs a restriction")
        return 2
      end
      first = first + 2
    end
  end
  local forks: mut {string}? = nil
  if argv[first] == "--fork" then
    local count = math.tointeger(tonumber(argv[first + 1] or "")) or 0
    if count < 1 then
      complain("test --worker: --fork needs a count and that many tests")
      return 2
    end
    local named: mut {string} = {}
    for i = 1, count do
      named[#named + 1] = argv[first + 1 + i] or ""
    end
    forks = named
    first = first + 2 + count
  end
  local holding = argv[2]
  if holding == "--worker-no-tool" and hold_text == nil then
    complain("test --worker-no-tool: a sandboxed worker held so needs --hold")
    return 2
  end
  if sandboxed then
    -- A worker started under a policy starts in the root of its sandbox,
    -- which has the tree at `root` but not as a directory to start in
    -- ([`internal.build.test_policy`]).
    local entered, enter_trouble = sys.chdir(root)
    if not entered then
      complain("test --worker: " .. root .. ": " .. enter_trouble)
      return 2
    end
  end
  if own_scratch then
    -- The runner made no directory for it: the worker's scratch directory is
    -- one of the tmpfs it has, as the runner would have made it ([`internal.build.test_key`]'s
    -- `scratch`), `tmp` a link to `real`.
    local scratch = Fs.dirname(tmp)
    local made_real, real_trouble = Fs.mkdirs(scratch .. "/real")
    local made_scratch, scratch_trouble = made_real == true, if made_real then "" else tostring(real_trouble) end
    -- 0700, as the runner's own is.
    if made_scratch then
      local changed, change_trouble = sys.chmod(scratch, 0x1c0)
      if not changed then made_scratch, scratch_trouble = false, change_trouble end
    end
    if made_scratch then
      local symlink_ok, symlink_why = Fs.symlink("real", tmp)
      made_scratch, scratch_trouble = symlink_ok == true, if symlink_ok then "" else tostring(symlink_why) end
    end
    if not made_scratch then
      complain("test --worker: its directory " .. scratch .. ": " .. scratch_trouble)
      return 2
    end
    -- What a fuzz property keeps there goes with the worker: its report shows the input instead ([`cosmic.fuzz`]).
    local _, _ = Env.set("FUZZ_DIR_GOES", tmp)
  end
  local db_path = argv[first + 1]
  if argv[first] ~= "--store" or db_path == nil then
    complain("test --worker: --store needs a path")
    return 2
  end
  first = first + 2
  local attached, attach_trouble = store.attach(db_path)
  if not attached then
    complain(db_path .. ": " .. attach_trouble)
    return 2
  end
  -- Held once the store is attached, whose descriptor the worker keeps,
  -- so the hold need not grant the store by its name: that read is the
  -- start's alone. The core stays readable: a test that lays out a
  -- program reads its bytes.
  local restricted = holding == "--worker-no-tool" and hold_text ~= nil
  if holding == "--worker-no-tool" and hold_text ~= nil then
    local held, hold_trouble = test_hold.restrict(hold_text, { worker.report_fd }, { db_path })
    if not held then
      complain("test --worker-no-tool: this program cannot hold itself: " .. hold_trouble)
      return 2
    end
  end
  -- A sandboxed worker's key holds the tree's files by their contents, never by what a stat says of them
  -- ([`internal.build.test_key`]'s rule): every file of the tree reads fixed times and an inode of its place.
  if sandboxed then
    local held_tree, tree_trouble = sys.hold_tree_times(root)
    if not held_tree then
      complain("test --worker: " .. root .. ": cannot hold the tree's times: " .. tree_trouble)
      return 2
    end
  end
  -- Without a closure, a call as it is.
  local held: Held = function(fn: function(...: any): (any...), argument?: any): any
    return fn(argument)
  end
  if argv[first] ~= nil then
    local closure: mut {string:boolean} = {}
    local tree: mut {string:boolean} = {}
    local into = closure
    local i = first
    while argv[i] ~= nil do
      if argv[i] == "--tree" and into == closure then
        into = tree
      else
        into[argv[i]] = true
      end
      i = i + 1
    end
    held = hold_requires(module_path, closure, tree)
  end
  local report: worker.Report = {
    loaded = false, passed = false, message = "", elapsed_ns = 0, skipped = "",
    asserted = 0, deliberate = "", load_hits = {}, test_hits = {}, modules = {},
  }
  -- The lines the load ran, and those the test did.
  local load_ran: Coverage.Tally = {}
  local test_ran: Coverage.Tally = {}
  -- Where the C hits of the processes the test starts are folded: the
  -- test's coverage once it ran, else the load's, else nowhere.
  local child_into: Coverage.Tally? = nil
  Assertions.install()
  if env_get("COSMIC_TEST_TYPES") == "1" then worker.install_checks() end
  -- Processes the test starts report the core's C they ran here, so it
  -- counts for the test like the C it runs itself.
  local made, _ = sys.mkdir(children_path, 0x1c0)
  local children = if made then children_path else nil end
  if children ~= nil then Coverage.children(children) end
  local load_session, _ = Coverage.start()
  -- The directories the test owns, which a process it confines may
  -- change ([`confine.call`]): its own, as it is handed it and as it
  -- resolves, and where a process it starts writes its coverage.
  local own: mut {string} = { tmp }
  if sandboxed and ("\n" .. expected_needs .. "\n"):find("\nnoexec true\n", 1, true) ~= nil then
    own[#own + 1] = "/noexec"
  end
  local resolved_tmp, _ = Fs.absolute(tmp)
  if resolved_tmp ~= nil then own[#own + 1] = resolved_tmp end
  if children ~= nil then own[#own + 1] = children end
  -- The base of the build directories its runner gave it
  -- (COSMIC_BUILD_HOME, beneath its scratch directory): a project the
  -- test builds, or a process it starts builds, is built there, so what
  -- one process builds the next finds.
  local home = env_get("COSMIC_BUILD_HOME")
  if home ~= nil and home ~= "" then
    local made_home, _ = Fs.mkdirs(home)
    if made_home then own[#own + 1] = home end
  end
  -- What the module's `policy` call stands for as it loads, through the
  -- runner [`cosmic.test`] tells ([`TestPolicy.Runner`]); once it has loaded, a call
  -- is refused.
  local handed_over: Given = { deliberate = "" }
  -- Each reason the test gives [`Test.skip`], once, in order.
  local reasons: mut {string} = {}
  local skip_needs: mut {string} = {}
  -- What [`Test.skip`] raises to end its test. Only this table counts as
  -- a skip; any other error is a failure, and a test cannot make this one.
  local ended_by_skip: Skipped = {}
  local runner: TestPolicy.Runner = {
    loaded = false,
    deliberate = function(reason: string) handed_over.deliberate = reason end,
    handed = function(policy: TestPolicy.Declared)
      handed_over.handed = test_inputs.as_read(policy)
    end,
    -- Where the files above the project are, for a module that declares
    -- some ([`Test.parent`]).
    parent = env_get("COSMIC_TEST_PARENT"),
    -- What makes the same work cost more in this run ([`Test.mode`]).
    types_checked = env_get("COSMIC_TEST_TYPES") == "1",
    -- The running test's own directory, where a process of this program
    -- it starts makes its temporary files ([`Test.environment`]).
    directory = tmp,
    skipped = function(reason: string, need?: string): TestPolicy.Ending
      local seen = false
      for _, given in ipairs(reasons) do
        if given == reason then seen = true end
      end
      if not seen then reasons[#reasons + 1] = reason end
      if need ~= nil then
        local named = false
        for _, given in ipairs(skip_needs) do
          if given == need then named = true end
        end
        if not named then skip_needs[#skip_needs + 1] = need end
      end
      return ended_by_skip
    end,
  }
  TestPolicy.runner = runner
  -- The hold on `require` is up for the module's load and its test
  -- alone, not for the worker's own work around them.
  -- Each under a stand-in for `spawn` ([`confine.call`]), which holds what
  -- the test starts.
  -- A forking worker forks only where its load left the process as it was ([`fork_tests`]): what it is before.
  -- All a forking worker can write: its sandbox's /tmp, or, where its scratch directory is the host's, that
  -- directory alone (its policy grants it nothing of /tmp beside it), as it is where the worker holds itself
  -- ([`test_hold.of_merged`] grants its own scratch directory in /tmp's place).
  local writes = if own_scratch and not restricted then "/tmp" else Fs.dirname(tmp) end
  local before = ""
  if forks ~= nil then
    local carries = carried()
    if carries ~= "" then before = carries .. "\n" .. written(writes) end
  end
  -- What its load prints is each of its tests' to show, as the worker of one test shows it: kept in a file with
  -- no name while the module loads, and written ahead of each test's own output ([`fork_tests`]).
  local kept_output: Kept? = nil
  if forks ~= nil then kept_output = keep_output(Fs.dirname(tmp)) end
  local loading = confine.call(function(...: any): any
    return held(function(...: any): any
      source_run.test = module_path
      local module = load_module.load(module_path)
      -- What the closure's modules do once a process ([`internal.build.warm`]), done here, ahead of the fork, so each copy
      -- of a forking worker has it. Only where it forks, since the worker of one test shares it with no copy, and only
      -- where the closure loaded it: a worker requires it of no test.
      if forks ~= nil and package.loaded["internal.build.warm"] ~= nil then
        require("internal.build.warm").run()
      end
      return module
    end)
  end, nil, own, sandboxed)
  local preface = if kept_output ~= nil then put_back(kept_output) else nil end
  local loaded, produced = loading.ok, loading.produced
  -- Why the module is not loaded, where it is not.
  local load_trouble = if loaded then "" else tostring(produced) end
  runner.loaded = true
  if load_session ~= nil then
    local hits, _ = Coverage.stop(load_session)
    if hits ~= nil then
      load_ran = hits
      child_into = hits
    end
  end
  local needs = if loaded then test_inputs.canonical(handed_over.handed) else "" end
  if loaded and needs ~= expected_needs then
    loaded = false
    load_trouble = "its cosmic.test policy call stands for what the build did not read " ..
      "from its source -- the build reads only a top-level Test.policy { ... } " ..
      "on a local bound to require(\"cosmic.test\") (see cosmic.test):\n" ..
      "  handed:\n    " .. (if needs == "" then "nothing" else needs:gsub("\n", "\n    ") end) ..
      "\n  read:\n    " .. (if expected_needs == "" then "nothing" else
        expected_needs:gsub("\n", "\n    ") end)
  end
  local function tested(chosen: string): string
    report.loaded = loaded
    if not loaded then
      report.message = "the module failed to load: " .. load_trouble
      if sandboxed then
        report.message = report.message .. unseen_note(report.message, loading.unseen)
      end
    else
      local fn: any = if produced is {any: any} then produced[chosen] else nil end
      if not (fn is function(...: any): (any...)) then -- checked: is_on_record
        report.message = module_path .. " has no test named " .. chosen
      else
        -- A bench (`bench_*`) is handed what its body runs `b.n` times, here once: a plain run calls it as a test.
        local bench = chosen:sub(1, 6) == "bench_"
        local handed: string | Bench.B = tmp
        if bench then handed = { n = 1, bytes = 0, dir = tmp, reset = function() end } end
        local test_session, _ = Coverage.start()
        absent_call()
        local started = monotonic_ns()
        Assertions.reset()
        -- What the hold calls: the body, and then, in a bench run, the loop that times it.
        local body: function(...: any): (any...) = fn
        -- A fuzz property (`fuzz_*`) returns the [`Fuzz.Target`] that [`Fuzz.run_target`] checks at FUZZ_ITERS
        -- inputs: a plain run's few, or `--fuzz-deep`'s many. Its file made the target with cosmic.fuzz, so the
        -- module is of the test's closure.
        if chosen:sub(1, 5) == "fuzz_" then
          body = function(...: any): (any...)
            local fuzzing = require("cosmic.fuzz")
            fuzzing.run_target(fn(tmp), tmp)
          end
        end
        local under_hold = function(...: any): (any...)
          return held(body, (...))
        end
        local ran = confine.call(under_hold, handed, own, sandboxed)
        local finished = monotonic_ns()
        if test_session ~= nil then
          local hits, _ = Coverage.stop(test_session)
          if hits ~= nil then
            test_ran = hits
            child_into = hits
          end
        end
        -- A test that skipped ends by raising `ended_by_skip`: it passed as far
        -- as it ran, and `report.skipped` says it checked less than it exists to.
        report.passed = ran.ok or ran.produced == ended_by_skip
        report.message = if report.passed then "" else tostring(ran.produced) end
        if sandboxed and not report.passed then
          report.message = report.message .. unseen_note(report.message, ran.unseen)
        end
        -- In a page, a test that failed after a call no page has is skipped, not a fault of what it tests; what it
        -- said is kept in the reason, since another fault may stand behind the call.
        local lacked, spared = absent_call()
        -- A call cosmic goes on without is why it failed only where the test says so.
        if spared and report.message:find(no_such_call, 1, true) == nil then lacked = nil end
        if lacked ~= nil and not report.passed then
          local said = report.message:gsub("\nstack traceback:.*", ""):gsub("\n%s*", "; ")
          reasons[#reasons + 1] = "a page has no `" .. lacked .. "`: " .. said
          report.passed, report.message = true, ""
        end
        report.skipped = table.concat(reasons, "; ")
        report.skip_needs = table.concat(skip_needs, ",")
        report.asserted = Assertions.count()
        -- A bench's check is that its body runs: one that calls no `assert` is not listed as checking nothing.
        if bench and report.asserted == 0 then report.asserted = 1 end
        report.deliberate = handed_over.deliberate
        report.elapsed_ns = finished - started
        -- A bench run times a bench that passed once, with coverage off, under the same hold as its call.
        local target, rounds = (env_get("COSMIC_TEST_BENCH") or ""):match("^(%d+) (%d+)$")
        local target_ns, round_count = math.tointeger(tonumber(target)), math.tointeger(tonumber(rounds))
        if bench and report.passed and #reasons == 0 and target_ns ~= nil and round_count ~= nil then
          local timing: worker.Timing? = nil
          body = function(...: any): (any...)
            timing = worker.time_bench(function(b: Bench.B) fn(b) end, tmp, target_ns, round_count)
          end
          local timed = confine.call(under_hold, nil, own, sandboxed)
          if timed.ok and timing ~= nil then
            report.timing = timing
          else
            report.passed = false
            report.message = "bench: timing it: " .. tostring(timed.produced)
          end
        end
      end
    end
    local told: worker.ChildLoads? = nil
    if children ~= nil then
      told = child_hits(children, child_into or {})
      -- Theirs are this process's too, where a test started it: one that runs `cosmic test`.
      -- No process it starts after this tells it what it read: the directory is gone.
      worker.fold(told or { processes = 0, modules = {}, all = "" })
    end
    -- And what this process read of its own program, with theirs.
    -- With no directory for its processes' reports, what they read is unknown.
    local loads: worker.ChildLoads = told or { processes = 0, modules = {},
      all = if children == nil then "no directory for its processes' reports" else "" end }
    local mine = worker.observed()
    local own_names, own_all = mine.modules, mine.all
    local listed: mut {string:boolean} = {}
    for _, told_name in ipairs(loads.modules) do
      listed[told_name] = true
    end
    for _, own_name in ipairs(own_names) do
      if listed[own_name] ~= true then
        listed[own_name] = true
        loads.modules[#loads.modules + 1] = own_name
      end
    end
    table.sort(loads.modules)
    if loads.all == "" and own_all ~= "" then loads.all = "the worker: " .. own_all end
    report.child_loads = loads
    -- What it ran, as `judge` holds it: taken last, so it holds what the
    -- test loaded as well as what this did.
    local modules: mut {string} = {}
    for loaded_name in pairs(package.loaded) do
      if loaded_name is string then modules[#modules + 1] = loaded_name end
    end
    table.sort(modules)
    report.modules = modules
    report.violations, report.dropped = worker.violations(), worker.dropped_violations()
    report.checked = worker.hooks_held()
    return worker.encode(report, load_ran, test_ran)
  end
  if forks ~= nil then
    -- A module that did not load forks nothing: each of its tests' workers says so of its own load.
    if not loaded then
      local _, _ = from_fd(worker.report_fd):write("unforkable " .. hex("its module did not load") .. "\n")
      return 0
    end
    local spelled: mut {string} = {}
    encode_hits(spelled, "load-hit", load_ran)
    load_lines = { hits = load_ran, lines = spelled }
    local status = fork_tests(forks, tested, children, before, preface, writes, not own_scratch)
    if status ~= nil then return status end
    return 0
  end
  local wrote, trouble = from_fd(worker.report_fd):write(tested(name))
  if not wrote then
    complain("the test report: " .. tostring(trouble))
    return 2
  end
  return 0
end

return worker
