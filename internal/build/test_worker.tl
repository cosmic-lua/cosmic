--- One test, run in a process of its own: the other half of
--- [`internal.build.test`], which starts this as `cosmic test --worker <root>
--- <module> <test> <tmp> <children> <needs>` and alone records what it
--- reports. With `--fork` the worker runs several tests of its module, each in a copy of itself made once the module
--- has loaded ([`worker.run`]).
---
--- The worker never opens the build database. It attaches the tree's compiled modules, loads the test's module, calls
--- the test with its temporary directory, and writes a report to descriptor 3. The report records which lines the
--- load and the test hit, how long the test took, and whether it passed. The runner captures its standard streams as
--- the test's. A missing or truncated report (when the test exited the process, crashed it, or ran past its deadline)
--- tells the runner that the test failed. A complete report passes only if the process then exits successfully.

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
--- Captured when this module loads so a test cannot change which call was absent.
local absent_call = require("internal.cosmic.testing").absent_call
--- Error message for a system call that the host does not support.
local no_such_call = sys.errno_message(sys.ENOSYS)
local type PolicyRules = require("internal.build.policy_rules")

--- The store's raw table, passed by the searcher as the loader's extra value when this module loads trusted
--- (core/store.c's `raw_modules`). The worker attaches its store through this table so no test can replace the loader
--- on [`cosmic.store`]. Boot mode runs no worker and requires it by name instead.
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
  --- The lines of one module named by a report, kept as encoded text. A suite run reads about a hundred thousand of
  --- these records, each once ([`worker.decode`]), and storing a table of every line for each would take gigabytes.
  --- Immutable, and shared across all reports with the same encoded line list.
  record Lines
    --- Line runs encoded in the format of [`internal.build.test_hits`]'s `row_line`.
    runs: string
    largest: integer
    --- The number of lines.
    count: integer
  end

  --- The result of one worker run, as read back by the runner.
  record Report
    mut loaded: boolean
    mut passed: boolean
    mut message: string
    mut elapsed_ns: integer
    --- The lines each module executed while loading the test module and while running the test, populated by the
    --- runner via [`worker.decode`]. A worker writes its hits beside its report ([`worker.encode`]) and leaves these
    --- fields empty.
    mut load_hits: {string:worker.Lines}
    mut test_hits: {string:worker.Lines}
    --- Sorted names of every module in the worker's `package.loaded` after the test finishes. `judge` checks this
    --- list against the `loads` in the key.
    mut modules: mut {string}
    --- Skip reasons passed to [`Test.skip`], deduplicated and joined by "; ". Empty or nil if [`Test.skip`] was not
    --- called.
    mut skipped?: string
    --- Requirements named by [`Test.skip`]'s `need`, deduplicated and joined by ",". Empty or nil if no skip named a
    --- requirement.
    mut skip_needs?: string
    --- The number of calls to `assert` the test made while it ran, through every helper and fixture it called. The
    --- count is 0 if the test did not run. A test that passes with 0 made no call to `assert`
    --- ([`Judgement.unchecked`]).
    mut asserted?: integer
    --- The reason passed to [`Test.passed_unchecked`], or "" if it was not called. When set, a test that passes
    --- without assertions is not marked [`Judgement.unchecked`].
    mut deliberate?: string
    --- The violations a checked run's worker encountered, in order, and the count of additional violations it dropped
    --- ([`worker.install_checks`]).
    mut violations?: mut {Violation}
    mut dropped?: integer
    --- True if `__fact` and `__cosmic_tc` are the harness's own hooks ([`worker.fact`] and the parameter hook) rather
    --- than the stubs a wrapped chunk defines when no hooks are installed. Set when the report is built, so a worker
    --- that installed no hooks or lost them reports false, and [`worker.judge`] fails the test in a checked run.
    mut checked?: boolean
    --- Timing results for a `bench_*` function during a bench run (`COSMIC_TEST_BENCH`). Nil for a test, or for a
    --- benchmark called once in a plain run.
    mut timing?: Timing
    --- Modules of the program that the worker and its test's child processes read. Recorded by the worker at exit and
    --- reported by each child process as it makes them (core/coverage.c's `observed_path`).
    mut child_loads?: ChildLoads
  end

  --- Program modules read by processes a test started ([`Report.child_loads`]).
  record ChildLoads
    --- The number of processes that reported.
    mut processes: integer
    --- Sorted names of every module, stub, or declaration read by name by any process.
    mut modules: mut {string}
    --- Reason a process read every module's contents (a scan of the modules, the program's bytes, or a truncated
    --- report), or "" if no process did.
    mut all: string
  end

  --- A bench's timed batches ([`worker.time_bench`]): each batch ran its body with the same `n`.
  record Timing
    --- The operations in a batch.
    n: integer
    --- Value set on `b.bytes`: the bytes one operation reads, or 0 if none.
    bytes: integer
    --- Each batch's nanoseconds, from its start or its last `b.reset()` to its end, in the order taken.
    batches: {integer}
  end

  --- A value that crossed a typed boundary in a checked run ([`importer.compile`]'s `checks`) with a runtime kind its
  --- declared type does not allow. The run reports every violation and fails if the boundary is a parameter declared
  --- under "cosmic/" or "internal/cosmic/" ([`worker.install_checks`]). `at` is the source location that sent the
  --- value: the caller's file and line for a parameter, or the `return` or write for a return value or field.
  --- Repeated violations with the same boundary, place, and kinds increment `count`.
  ---
  --- A "fact" is the exception: a read whose type the checker narrowed ([`lang.fact_wraps`]) when the runtime value
  --- violates that narrowing. `at` is the read (`file:line:column`), `target` is the place as written, `declared` is
  --- what the checker proved ("not nil", "one of a|b"), and `actual` is the runtime value. The read raises, which
  --- fails the test.
  record Violation
    kind: string
    mut at: string
    target: string
    declared: string
    actual: string
    mut count: integer
  end

  --- How a sandboxed worker is restricted before its test loads:
  ---
  --- - "forbid": keeps the worker from running this program, and lets it run any other ([`internal.build.test_hold`]),
  ---   for a module that does not declare `tool`.
  --- - "mounts": allows running any program, for a module that declares `tool`. Its policy's ruleset still prevents
  ---   it from confining anything in a root of its own, as any ruleset does.
  --- - "none": no restriction, for a worker whose module declares `nests`, or that runs unsandboxed.
  enum Hold
    "forbid"
    "mounts"
    "none"
  end

  --- Inputs for starting one test's worker (`invocation`).
  record Invocation
    --- How this program is started again (`program`).
    start: Proc.Relaunch
    --- The environment the worker is given, less what starting it adds
    --- (`invocation`).
    env: {string:string}
    --- The tree and the test's scratch directory as the worker sees them, and its working directory (nil for the
    --- current directory). Also the test's module, its name, and what the build read from the module's `policy`
    --- ([`test_inputs.canonical`]).
    root: string
    cwd?: string
    module_path: string
    name: string
    scratch: string
    --- True if the worker creates the `scratch` directory itself in its own tmpfs (`--own-scratch`), when the runner
    --- did not create one.
    own_scratch?: boolean
    needs: string
    --- How its Landlock ruleset holds it (`hold_flag`).
    hold: worker.Hold
    --- The store the worker attaches (`--store`): the sandbox's store if the sandbox provides one, or, when
    --- unsandboxed, the store of the module's closure or the projection for a module that declares `store`. The
    --- runner supplies this path so the worker does not resolve a build directory itself.
    store?: string
    --- The names of the module's import closure and of every module of
    --- the tree (see `run`).
    closure: {string}
    tree: {string}
    --- The policy the worker starts under ([`internal.build.test_policy`]). Its `set_env` holds the worker's full
    --- environment except what `env` and `start` add. Nil if the worker runs unsandboxed.
    policy?: Sandbox.Policy
    --- The restriction applied when `hold` is "forbid" (allowing only what the test may run), encoded by
    --- [`internal.build.test_hold`] (`--hold`).
    hold_text?: string
    --- Whether the worker reports the violations of the run-time checks
    --- its modules carry (`COSMIC_TEST_TYPES`).
    checks?: boolean
    --- Absolute host directory where the worker writes its profile (`COSMIC_PROFILE`), or nil if none. A sandboxed
    --- worker receives no host directory and relays its profiles to the runner ([`Command.profile_fd`]).
    profile?: string
    --- Benchmark settings for each `bench_*` function, formatted as `COSMIC_TEST_BENCH` ("<target_ns> <rounds>"): the
    --- minimum nanoseconds per batch and the number of timed batches. Nil if the run times no benchmarks.
    bench?: string
    --- The tests a forking worker runs in order, each in a forked copy of itself (`--fork`, [`worker.run`]). Nil for
    --- a worker that runs only `name`.
    forks?: {string}
    --- Runner file descriptor the worker writes its report to when the runner reads it incrementally. Nil if the
    --- report is captured whole.
    report?: integer
    --- The program name the worker uses in place of the artifact path in `start` (internal.build.test_sandbox's
    --- [`Plan.program`]), or nil to keep the artifact path.
    program?: string
  end

  --- The command line and start options for starting a worker with [`Child.start`] (`invocation`).
  record Command
    argv: {string}
    options: Child.Options
    --- The descriptor in the worker that its processes relay their profiles on (core/profile.h's COSMIC_PROFILE_FD),
    --- captured by `options` for [`worker.keep_relayed`] to read once the worker ends. Nil if there is none.
    profile_fd?: integer
  end

  --- The inputs `judge` reads for a finished worker.
  record Judging
    --- The worker's result, or nil if it could not be started or supervised.
    result?: Child.Result
    --- Why there is no `result`. If `result` is present, what the worker left running past its end, or "" if nothing.
    trouble: string
    --- True if `trouble` is why the worker was never started because its module declares what cannot be given to it,
    --- reported as it is.
    refused?: boolean
    timeout_ns: integer
    sandboxed: boolean
    --- If the loaded set is held (`unkeyed`), the tree modules the tool carries and the test's import closure, each
    --- as a set of names. Nil if there is no such hold.
    carried?: {string:boolean}
    closure?: {string:boolean}
    --- True if the run is checked (`--check-types`). A report that does not say its hooks are the harness's fails the
    --- test.
    checks?: boolean
    --- Where the worker's processes waited when it ran past its deadline ([`worker.waited`]), or "" or nil if not
    --- known.
    waited?: string
  end

  --- A finished worker's verdict: its report (nil if there is none), whether the test passed, and what to say about
  --- it. For a test that passed, also why it is skipped instead ([`Report.skipped`]), or "" if it passed.
  record Judgement
    report?: Report
    mut passed: boolean
    mut message: string
    mut skipped?: string
    --- The requirements listed by the skips of a test that passed ([`Report.skip_needs`]), or "" if none.
    mut skip_needs?: string
    --- True if the test passed, was not skipped, and made no call to `assert` ([`Report.asserted`]). A held run fails
    --- this test, and no run keeps a verdict for it.
    mut unchecked?: boolean
    --- For a test that passed, what it said it deliberately did not check for ([`Report.deliberate`]), or "" if none.
    mut deliberate?: string
  end

  --- One record that a forking worker writes to its runner ([`worker.run`]'s `--fork`), as read by
  --- [`worker.record_at`]:
  ---
  --- - "forks": the worker's module loaded and it will run each test in a copy of itself.
  --- - "unforkable": the worker will run no tests for reason `why`, and the runner starts a separate worker for each
  ---   test.
  --- - "test": the copy for test `name` is about to be created, at `started_ns` on the monotonic clock.
  --- - "output": that copy, or a process it started, printed the next chunk of `output`.
  --- - "result": that copy ended with exit status `code` or `signal` (-1 for the other), after writing `report`
  ---   ([`worker.encode`]) and the rest of its `output` (including from processes it started).
  --- - "retire": the worker will run no more tests for reason `why`, and the runner starts another worker for the
  ---   remaining tests.
  --- - "malformed": bytes that no forking worker writes.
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

  --- The stream that carries a forking worker's records to its runner ([`worker.relay`]).
  record Relay
    --- The non-blocking end the runner reads from and writes its reply to ([`worker.go_on`]).
    reader: integer
    --- The end the worker is given as its report descriptor, which the runner closes once the worker has started.
    writer: integer
  end

  relay: function(): Relay?, string

  --- The runner's reply to a worker that asks after a test it saw pass (whose scratch directory is the host's): go on
  --- to the next test; the runner passed it too.
  go_on: string
  --- The runner's reply that it failed the test: the worker leaves the test's directory as it is and retires.
  stop: string

  --- The maximum number of distinct violations a worker records. Any additional violations are only counted
  --- ([`worker.dropped_violations`]).
  mut most_kept: integer

  install_checks: function()
  hooks_held: function(): boolean
  next_operations: function(n: integer, took_ns: integer, target_ns: integer): integer
  time_bench: function(fn: function(Bench.B), directory: string, target_ns: integer,
    rounds: integer): Timing
  --- Crosses a boundary manually, as a checked function's Lua code does by calling the `__cosmic_tc` that
  --- [`install_checks`] defines ([`lang.boundary_checks`]). `text` is the spec ("p" for parameters, "r" for return
  --- values, "f" for a written field) and `values` are the values crossing it. Unlike `__cosmic_tc`, `cross` returns
  --- nothing; a test that needs the values keeps them. A parameter violation is placed at the line that called
  --- `cross`, whereas a checked function's is placed at its caller's line.
  cross: function(text: string, ...: any)
  --- Returns an instance of a class the run knows by `name`, matching how a checked module names each class it
  --- declares. Without `name`, returns an instance of a class the run has no name for. Used to test what
  --- [`worker.cross`] records.
  instance: function(name?: string): any
  --- The `__fact` hook defined by [`install_checks`], called by [`lang.fact_wraps`]. For tests that run the Lua of a
  --- program with those calls.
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
-- One second in nanoseconds, the unit timeouts use. The harness cannot import cosmic.clock, where `seconds` is
-- defined (internal/build/harness_epoch.tl's `library`).
local SECOND_NS <const> = 1000 * 1000 * 1000

--- The tree modules a worker loads besides its test's import closure (the tree code a worker runs other than the
--- test's own):
---
--- - cosmic's own main (cmd/cosmic/main.tl), which every process runs first and which starts this module before
---   cmd.cosmic.dispatch. A worker never loads cmd.cosmic.dispatch or modules that only cmd.cosmic.dispatch requires.
--- - this module and what it requires, directly or indirectly, at top level or along the path `run` takes.
---
--- [`cosmic.removed`] is excluded, even though the core requires it to say what to write instead of a removed global
--- a test reached for (core/surface.c's `removed_message`), and the pipeline requires it for the same reason on a
--- refusal. A test whose closure does not include [`cosmic.removed`] is refused it like any other module (`refusal`),
--- and is told only that the name is not available. A test that reads the catalog requires [`cosmic.removed`], so its
--- key includes what it read and an edit to the catalog does not rerun every other test.
---
--- Every sandboxed key includes the harness's epoch (internal/build/harness_epoch.tl) and the harness's digest, which
--- covers each module by its bytecode stripped of debug information ([`internal.build.test_key`]'s `harness`).
--- `judge` fails a sandboxed test whose worker loaded a tree module the tool carries that is neither here nor in its
--- closure, so everything a worker runs is in its closure or in those digests. A module added to the worker's path is
--- added here when the first test reaches it, not found by walking the `imports` table, which follows `local type`
--- requires that Teal erases and requires inside functions no worker calls.
worker.loads = {
  "internal.build.assertions", "internal.build.cache_names", "internal.build.code_walk", "internal.build.confine", "internal.build.key_parts", "internal.build.load_module",
  "internal.build.test_hold", "internal.build.test_inputs",
  "internal.build.test_worker", "cmd.cosmic.main", "cosmic.coverage",
  "cosmic.env", "cosmic.failure", "cosmic.fs", "internal.cosmic.interpreter", "internal.cosmic.measured", "internal.cosmic.mounts", "internal.cosmic.source_run", "internal.cosmic.test_policy", "internal.cosmic.waits", "internal.cosmic.wasm", "cosmic.proc",
  "cosmic.test",
}

-- Captured at load time, before any test whose closure shares the module table can replace them.
local hex = key_parts.hex
local runs_of = raw_text.runs
local runs_end = raw_text.runs_end
local unhex_either = key_parts.unhex

--- Returns the bytes encoded by `hex`, or nil if `data` is not text `hex` could have written.
local function unhex(data: string): string?
  if data:find("[^0-9a-f]") ~= nil then return nil end
  local bytes, _ = unhex_either(data)
  return bytes
end

--- Writes `line` to stderr in cosmic's error format for worker errors before or after the test, which the runner
--- captures with the test's output. The streams and `from_fd` are captured at load time, before any test can replace
--- them on the shared `Fs` table.
local stdout, stderr = Fs.stdout, Fs.stderr
local from_fd = Fs.from_fd
local function complain(line: string)
  local _, _ = stderr:write("cosmic: " .. line .. "\n")
end

--- Information the test's own calls pass to the runner while it loads and runs: the needs declared by `policy`, and
--- the reason given for passing unchecked.
local record Given
  mut handed?: PolicyRules.Declared
  mut deliberate: string
end

--- The run-time checks of a checked run. A module compiled with them calls the global `__cosmic_tc` at each typed
--- boundary ([`importer.compile`]'s `checks`) with the check's spec and the values crossing it. The spec is a string
--- of fields joined by ";":
---
--- - the boundary kind ("p" for parameters, "r" for return values, "f" for a written record field),
--- - the place,
--- - the function or field name, and
--- - for each value, the kinds its declared type admits joined by "|" (preceded by the parameter name and "=" for
---   "p", or "-" for an unchecked value).
---
--- Kinds are `type`'s names, "integer" for a number `math.type` reports as an integer, and "class m.C" for an
--- instance of class C in module m, identified by the name the module gave its metatable in `__cosmic_cl` (a table
--- whose metatable has no name there is treated as an instance).
---
--- The hook returns the values (the first value for a field) and records any value of another kind. A missing return
--- value (one `return` omitted, as opposed to an explicit nil, though Lua reads it as nil) is recorded as "absent". A
--- violation is recorded and the value passes through, except when the check is in the standard library (under
--- "cosmic/" or "internal/cosmic/"): the call raises "parameter violated at <caller>: parameter <name> of <function>
--- (<declaration>) is
--- <kind>, declared <kinds>" (or "return value violated", "field violated",
--- for a `return` of a declared list or a field written there, outside a `_test.tl` file), so the first violation
--- fails the test that encounters it. A check elsewhere is only reported.
---
--- Another kind of check fails: "n", for a read whose type a test narrowed (an `if x then`, `~= nil`, `is`, `assert`,
--- or type test; the checker's `Node.rt_fact`). Its spec gives the place, the name, and what the test says about the
--- value: either "~" followed by the excluded kinds joined by "|" (a value of any listed kind violates it; "integer"
--- excludes integers alone), or the kinds the value has. The hook returns the value, or raises "fact violated at
--- <place>" if the fact is false for that value, because the checker's own proof was wrong there.
local record Check
  kind: string
  at: string
  mut name: string
  mut n: integer
  labels: mut {string}
  --- By position: the declared kinds, those kinds as a set, and whether the declaration names `integer` alone. A
  --- position declared `-` has no entry, so these are sparse.
  declared: mut {integer: string}
  kinds: mut {integer: {string:boolean}}
  integral: mut {integer: boolean}
  --- The integer values of an integer enum's members, as a set by position. If a declaration names an integer enum
  --- (`integer:0,1,2`), an integer is admitted only if it is a member.
  members: mut {integer: {integer: boolean}}
  --- Set of allowed class names by position, when a declaration names a class (`class m.C`) and admits no other
  --- table.
  classes: mut {integer: {string: boolean}}
  -- Violations met at each position, keyed by the value's kind and then the place that sent it, so a repeated
  -- violation is found without building a key.
  memo: mut {mut {string:mut {string:worker.Violation}}}
end
local pcall_note: function(function(Check, integer, any, boolean), Check, integer, any, boolean): (true) | (false, any) = pcall

-- Library functions used by the hook, captured when the module loads. A test that replaces `string.match` or
-- `table.concat` with a wrapper (such as to count string work) must not have the hook call that wrapper, because the
-- wrapper's own checked parameters would call the hook.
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

--- A parsed fact for a narrowed read.
local record Fact
  at: string
  name: string
  --- The kinds the value may have, or may not have if `negated` is true.
  kinds: mut {string:boolean}
  negated: boolean
  declared: string
  mut integral: boolean
end

--- Source prefixes for the standard library's public and internal modules. Declarations under these paths are
--- enforced by [`hook`].
local LIBRARY <const> = "cosmic/"
local INTERNALS <const> = "internal/cosmic/"
--- Label for each check kind in violation error messages.
local VIOLATED <const>: {string: string} = { p = "parameter", r = "return value", f = "field", l = "local" }

-- The last violation met by `note`. The hook reads this after `note` returns because `note` runs under `pcall`.
local record Latest
  mut met?: worker.Violation
end
local latest: Latest = {}

local checks: mut {string:Check} = {}
local facts: mut {string:Fact} = {}
local malformed: mut {string:boolean} = {}
local found: mut {worker.Violation} = {}
local tally = 0
-- The caller's location is read from the stack in constant time for every parameter violation, so the report names it
-- no matter how often a boundary is violated. Only the number of distinct violations one worker keeps is bounded
-- ([`worker.most_kept`]).

local function parse_check(text: string)
  local fields: mut {string} = {}
  for field in gmatch(text .. ";", "([^;]*);") do
    fields[#fields + 1] = field
  end
  -- A spec has the form `kind;place;...`, so text without a place is not a spec. Parsing raises, and `hook` reports
  -- it as unreadable.
  local spec_kind, spec_at = fields[1], fields[2]
  if spec_kind == nil or spec_at == nil then lua_error("a check of no place") end
  local check: Check = { kind = spec_kind, at = spec_at, name = "", n = 0, labels = {},
    declared = {}, kinds = {}, integral = {}, members = {}, classes = {}, memo = {} }
  if check.kind ~= "p" and check.kind ~= "r" and check.kind ~= "f" and check.kind ~= "l" then
    error("a check of no kind")
  end
  -- The remaining elements of `fields` after the kind, place, and name give one field per position.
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

-- Reads a value's metatable as class code does (`@v`), ignoring `__metatable`, so a class that hides its metatable
-- does not cause a false "fact violated". Only the compiler's loader reads this form.
local raw_reader = assert(Compiled.load("local v = ... return @v", "=raw_reader", {}))

-- Maps each class table (the metatable of its instances) declared by a checked module to its name. Checked modules
-- populate this table through the global `__cosmic_cl` as they load ([`lang.boundary_checks`]). Classes from modules
-- loaded before [`worker.install_checks`] have no entry. Because no single type covers every class table, it is read
-- by Lua source.
local class_names: {string: string} = {}
local class_reader = assert(Compiled.load(
  "local v, names = ... local class = @v if class == nil then return nil end return names[class] or ''", "=class_reader", {}))

--- Returns the class name of the table `value`, "" if its metatable has no name, or nil if it has no metatable.
local function class_of(value: any): string?
  local class = class_reader(value, class_names)
  return if class is string then class else nil end
end

--- Returns true if `classes` is nil, or if the table `value` is an instance of a class in `classes` or has an unnamed
--- metatable.
local function among_classes(classes?: {string: boolean}, value: any): boolean
  if classes == nil then return true end
  local class = class_of(value)
  return class ~= nil and (class == "" or classes[class] == true)
end

-- Increments the count of a repeated violation.
local function again(known: worker.Violation)
  known.count = known.count + 1
end

-- Records `met` as the first violation of its kind at `at` in `sites`. If the worker is already at its limit, `met`
-- is only counted.
local function keep(sites: mut {string:worker.Violation}, at: string, met: worker.Violation)
  if #found >= worker.most_kept then
    tally = tally + 1
    return
  end
  sites[at] = met
  found[#found + 1] = met
end

--- Returns true if `members` is nil, or if `value` is an integer in the enum set `members`.
local function among_members(members?: {integer: boolean}, value: any): boolean
  if members == nil then return true end
  local n = math_tointeger(value)
  return n ~= nil and members[n] == true
end

local function note(check: Check, index: integer, value: any, absent: boolean)
  local actual: string = lua_type(value)
  if actual == "number" then
    local subtype = math_type(value)
    -- Do not call `assert` here: this runs inside the test, and the test's assertion count is read after it finishes.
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
    -- The frame that called the checked function: this function, the `pcall` that calls it, the hook, the checked
    -- function, and its caller. A C caller is skipped, and a caller that tail-called the function has no frame and
    -- names its own caller.
    at = raw_errors.where(5) or "?"
  end
  -- [`parse_check`] gives each position that `hook` notes (1 to `check.n`) a memo, a label, and a declaration if it
  -- checks a kind.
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

-- Records a check the hook could not use (a spec that does not parse or a violation it could not record) as a row of
-- kind "unreadable". The test continues, but the run reports the row and keeps no verdict for it, so a check that
-- checks nothing is never taken for one that held.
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
          -- "-" marks a boundary where the declared types leave nothing to check, not a malformed spec.
          if text ~= "-" then note_unreadable("a check spec", text) end
        end
      end
    end
    -- A spec that does not parse checks nothing and does not fail the test; the values pass through unchanged.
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
        -- A failure while recording a violation does not fail the test.
        latest.met = nil
        local noted, _ = pcall_note(note, check, index, value, index > given)
        -- Reachable only if recording runs out of memory; the unreadable row prevents a verdict from being kept,
        -- failing safe.
        if not noted then note_unreadable("a violation it could not record", check.at) end
        local met = latest.met
        -- End the call at the first type violation for any parameter declared under cosmic/ or internal/cosmic/, or
        -- for any return value, written field, or local in library code there. Test files are excluded for
        -- non-parameters because tests write wrong values on purpose to see them refused. Either the code or the
        -- declaration is wrong, and both are fixed.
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

-- Returns true if the metatable of `v` (read as class code reads it) is in `classes`.
local function of_class(v: any, classes: {any}): boolean
  return among(classes, (raw_reader(v)))
end

local function among_strings(list: {string}, value: any): boolean
  for i = 1, #list do
    if list[i] == value then return true end
  end
  return false
end

-- Formats `value` for a violation row: a string quoted and truncated, a boolean as it prints, a number by its kind,
-- and any other value by its type. Rows are keyed by this string, so it includes no address.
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

-- Records a violated fact for a value. Repeated violations with the same `at`, `name`, `declared`, and `actual`
-- increment the existing row's count.
local function note_fact(at: string, name: string, declared: string, actual: string)
  local key = at .. "\0" .. name .. "\0" .. declared .. "\0" .. actual
  local known = fact_sites[key]
  if known ~= nil then
    again(known)
    return
  end
  keep(fact_sites, key, { kind = "fact", at = at, target = name, declared = declared, actual = actual, count = 1 })
end

-- Records that `name` at `at` was `actual` instead of the proved `declared`, and raises to fail the test.
local function fact_broken(at: string, name: string, declared: string, actual: string)
  note_fact(at, name, declared, actual)
  lua_error("fact violated at " .. at .. ": " .. name .. " is " .. actual .. ", the checker proved " .. declared, 0)
end

-- The hook that checker-generated code calls at each read of a narrowed place:
-- `__fact(v, taken, place, strings, classes, tag, tags, at)` ([`lang.fact_wraps`]). It returns `v` if the fact holds;
-- otherwise it records the violation and raises as the fork's "n" check does, because the checker's own conclusion
-- was wrong. A violation occurs when `v` is:
--
-- - a kind listed in `taken` (joined by ","; no kind is part of another's name)
-- - a string not in `strings`
-- - a table whose metatable is not in `classes`
-- - a table whose `tag` field is not in `tags`
-- - a table that has none of the fields listed in `tags`, when `tag` is ""
--
-- `at` is the location of the read; if omitted, the calling frame is used.
local tag_sets: mut {string: {string: boolean}} = {}

--- Returns true if `field` is one of the values joined by "," in `tags`. The set for each `tags` string is built
--- once, so reads of a union with many members do not scan the list on every evaluation.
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

--- Returns true if the table `v` has at least one of the fields joined by "," in `names`.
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
  -- A read of a tagged union has no excluded kind and no string list, so nothing here needs the value's type.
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

--- Defines the globals used by checked runs ([`lang.boundary_checks`]): `__cosmic_ty` and `__cosmic_mt` (`type` and
--- `math.type`, captured when this module loaded), `__cosmic_cl` (class names), and `__cosmic_tc` (the boundary
--- hook). `__cosmic_tc` is defined last because the inline checks run only when it is set. The hook records the
--- violations that [`worker.violations`] returns. Also defines `__fact`, which checker-generated code calls at
--- narrowed reads ([`lang.fact_wraps`]); on a violation, `__fact` records a row of kind "fact" (the location of the
--- read, the place as written, what the checker proved, and the actual value) before failing the read. Call this
--- before a test module loads so boundaries crossed during loading are checked too.
-- Returns true if the globals currently hold the harness's own hooks. Returns false until [`install_checks`] sets
-- them.
local hooks_are_held: function(): boolean = function(): boolean return false end

--- Returns true if `__fact` and `__cosmic_tc` currently hold the harness's own hooks (defined by
--- [`worker.install_checks`]). Workers report this value as `checked`.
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

--- Returns the violations this process has met since installing its checks, in the order met.
function worker.violations(): mut {worker.Violation}
  local out: mut {worker.Violation} = {}
  for i, met in ipairs(found) do
    out[i] = met
  end
  return out
end

--- Returns how many kinds of violation this process met past the number it keeps.
function worker.dropped_violations(): integer
  return tally
end

--- Merges `loads` from child processes into this process's observed module account ([`observed`]), which is reported
--- to the test that started this process when it ends.
function worker.fold(loads: worker.ChildLoads)
  store.fold_observed(loads.modules, loads.all)
end

--- Returns the program modules this process has read so far as a single-process account: each module name once in the
--- order first read, and the reason it read every module or "" if it has not (core/store.c's `store_observed`).
function worker.observed(): worker.ChildLoads
  local names, all = store.observed()
  local modules: mut {string} = {}
  for i, name in ipairs(names) do
    modules[i] = name
  end
  return { processes = 1, modules = modules, all = all }
end

--- Captured when the module loads so a test that holds the clock ([`cosmic.clock.testing`]) is still timed by the
--- host clock.
local host_clock <const> = sys.clock_gettime

--- Returns the monotonic clock in nanoseconds directly from the raw binding. internal.build.declared_key and
--- cosmic.clock's monotonic_ns have the same five lines. A harness module reaches the clock through the raw binding,
--- because it may not load cosmic.clock.
local function monotonic_ns(): integer
  local reading, trouble = host_clock(sys.CLOCK_MONOTONIC)
  if reading == nil then error("clock_gettime(CLOCK_MONOTONIC): " .. trouble, 2) end
  return reading
end

--- Maximum number of operations in a benchmark batch. Caps a benchmark body that ignores `n` and never reaches the
--- target.
local most_operations <const> = 1 << 30

--- Minimum batch duration used to estimate the next batch size ([`worker.next_operations`]); a shorter batch is
--- mostly noise.
local measured_ns <const> = 1000 * 1000

--- Returns the next `n` to try after a batch of `n` took `took_ns`, under `target_ns`. Uses the batch's rate to pick
--- the count that takes `target_ns` plus a fifth more, so noise seldom leaves the next batch short of `target_ns`.
--- Returns twice `n` when the batch's rate says little: a batch under [`measured_ns`], or a batch of a single
--- operation, which a body may run on a smaller fixture.
function worker.next_operations(n: integer, took_ns: integer, target_ns: integer): integer
  local wanted = n * 2.0
  if n > 1 and took_ns >= measured_ns then
    wanted = math.max((n * 1.2 * target_ns) / took_ns, n + 1)
  end
  return math.floor(math.min(wanted, most_operations))
end

--- Times benchmark `fn` ([`lang.test_names`]'s `bench_*`). Calls `fn` with a growing `n` from 1
--- ([`worker.next_operations`]) until a batch takes `target_ns`, then times `rounds` batches of that `n`, including
--- the batch that reached `target_ns`. Each batch's clock starts after a full collection and restarts on each
--- `b.reset()` call, so work before the loop is not counted. Each batch gets its own empty directory under
--- `directory`, removed afterward so files from the previous batch do not remain. Raises any error `fn` raises.
--- Inlined here instead of cosmic.bench because a worker loads only the harness's modules ([`worker.loads`]).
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

--- The maximum total number of hit lines a single report may list ([`worker.decode`] refuses a report with more).
--- This is about twenty times the highest count from cosmic's own tests (56,628). A run of lines takes only a few
--- bytes regardless of its length, while the runner expands each line to about 25 bytes, so report size does not
--- bound the count.
-- TODO: bound the total hit lines across all reports in a run, once a run knows the last line of each path (from text
-- and bytecode for a module, and from the core's own list for a C file). A line past that limit, or from any other
-- path, can then be dropped before it is expanded; right now each report can add up to 26 MB to the runner.
local most_lines <const> = 1 << 20

--- Cached `load-hit` lines for a forking worker, encoded once before forking. Every forked copy reports the same
--- load, so encoding it once avoids repeating that work for each test. Nil if nothing is cached, or if a copy folded
--- its processes' hits into the load table ([`child_hits`]), which modifies them.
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
    -- Encodes each run of consecutive lines as its first line, `+`, and how many follow, matching the runner's row
    -- format ([`internal.cosmic.text`]'s `runs`) so the runner writes the text as given. Omits modules with no hit
    -- lines: an empty list of lines is not valid.
    local spelled_runs = runs_of(hit_lines)
    if spelled_runs ~= "" then
      local line = tag .. " " .. hex(path) .. " " .. spelled_runs
      lines[#lines + 1] = line
    end
  end
end

--- Reads `text`, a process's report of the modules it read (core/coverage.c's `observed_path`), into `loads`. The process
--- writes each line before it does anything with what it read, so a killed process's report is complete. These count as
--- reading every module: a process that never said it reports (`live`), one that gathers its own processes' reads
--- (`gathers`) and did not reach its `end`, and a last line that is not whole.
local function child_loads(text: string, loads: worker.ChildLoads, seen: mut {string:boolean})
  loads.processes = loads.processes + 1
  local complete = false
  -- The file is as large as its room, and zero past what was written.
  local zero = text:find("\0", 1, true)
  local written = if zero ~= nil then text:sub(1, zero - 1) else text end
  for line in written:gmatch("[^\n]+") do
    local name = line:match("^module (.+)$")
    if name ~= nil then
      if seen[name] ~= true then
        seen[name] = true
        loads.modules[#loads.modules + 1] = name
      end
    else
      local why = line:match("^all (.+)$")
      if why ~= nil and loads.all == "" then loads.all = why end
      if line == "live" or line == "end" then complete = true end
      if line == "gathers" then complete = false end
    end
  end
  -- Takes precedence over any other reason: what else the process read is unknown.
  if not complete or written:sub(-1) ~= "\n" then
    loads.all = "a process's report of its reads was cut short"
  end
end

--- Folds into `into` every hit line written to `directory` by processes the test started (see [`Coverage.children`]),
--- removing each file and then `directory`. A file truncated by a process killed mid-write still contributes its
--- complete lines. Returns the module reads reported in `*.loads.*` files, or nil if none were reported.
local function child_hits(directory: string, into: Coverage.Tally): worker.ChildLoads?
  local spelled = load_lines
  if spelled ~= nil and spelled.hits == into then load_lines = nil end
  local loads: worker.ChildLoads? = nil
  local seen: mut {string:boolean} = {}
  local names, _ = Fs.list(directory)
  -- What the processes read is unknown if their reports cannot be listed.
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
        -- An unreadable file has no `live` marker either, so it counts as reading every module.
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

--- Encodes `report` as text: a header, one line per fact, and a closing line whose absence means the worker never
--- finished writing it. `load_ran` and `test_ran` supply the lines hit during module load and test execution, which
--- `report` does not hold.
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

--- Cache of decoded hit lines, keyed by the hex-encoded module path and then by the encoded runs text. Every worker
--- for a module reports the same load lines, so each is decoded once per run and the runner can recognize an
--- already-folded entry by table identity ([`internal.build.test_hits`]'s `take`). This cache outlives a run, which
--- is safe because each table depends only on its key text and is never modified; the runner's own caches of
--- processed entries are scoped to a single run.
local record DecodedPath
  path: string
  lines: mut {string:worker.Lines}
end
local decoded_paths: mut {string:DecodedPath} = {}

--- Decodes one hit line from a report: `spelled` is a hex-encoded path and `runs` is its encoded line runs. Returns
--- the path and decoded lines, or nil if the line is invalid, lists no lines, or exceeds [`most_lines`].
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

--- Cached hits for one module load, keyed by the report lines that encoded them. Every test worker for a module
--- reports the same load lines, so each of the most recent blocks is decoded once and returned as the same table. The
--- runner uses that table identity to recognize a load it has already folded ([`internal.build.test_finish`]'s `finish`).
local record DecodedLoad
  text: string
  hits: {string:worker.Lines}
  --- Total number of hit lines in `hits`.
  count: integer
end
local decoded_loads: mut {DecodedLoad} = {}

--- Number of recent loads kept in the cache, because workers from several modules report in turn.
local loads_kept <const> = 8

--- Line prefix for the first group of hit lines in a report.
local load_hit <const> = "\nload-hit "

--- Line prefix for the second group of hit lines in a report.
local test_hit <const> = "\ntest-hit "

--- Decodes hit lines from `block` (each starting with `tag`, one of the two prefixes above) into `hits` and returns
--- the total number of hit lines. Returns nil if any line is malformed, leaving the line-by-line report reader to
--- report the error.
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

--- Returns the decoded hits for `block` (a sequence of `load-hit` lines, each starting with a newline), reusing the
--- cached table if `block` is still in the cache. Returns nil if any line is malformed, leaving the line-by-line
--- report reader to report the error.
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

--- Cached module lists from `modules` lines, keyed by the text after the tag. Tests in a module load nearly the same
--- hundreds of modules except for a few, so each of the most recent lists is decoded once and returned as the same
--- table.
local record DecodedModules
  text: string
  names: mut {string}
end
local decoded_modules: mut {DecodedModules} = {}

--- Decodes `rest`, a comma-separated list of hex-encoded module names. Returns nil if `rest` is not a valid list.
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

--- Decodes a report from `text`. Returns nil and an error message if the report is incomplete or invalid. The
--- `load_hits`, `test_hits` and `modules` tables are shared across decoded reports, so callers must not modify them:
--- `load_hits` is the same table for every report with identical load lines ([`decoded_load`]).
function worker.decode(text: string): worker.Report?, string
  if text == "" then return nil, "no report" end
  local report: worker.Report = {
    loaded = false, passed = false, message = "", elapsed_ns = 0,
    load_hits = {}, test_hits = {}, modules = {}, skipped = "",
    asserted = 0, deliberate = "",
  }
  -- Decodes the contiguous `load-hit` block written by [`worker.encode`] as a single unit, ending before the next
  -- line with a different prefix. Any `load-hit` line outside that block is added to a separate copy (`loaded`),
  -- because the block's table is shared across reports.
  local loaded: mut {string:worker.Lines}? = nil
  local tested: mut {string:worker.Lines} = {}
  report.test_hits = tested
  -- Total hit lines counted so far; a module listed twice is counted twice.
  local named = 0
  local from = text:find(load_hit, 1, true)
  -- Lines after the report's end are left in place so the line-by-line loop rejects them.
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
  -- Decodes the contiguous test-hit block in the same way. If any line is malformed, the loop below reads every line
  -- and reports which one failed.
  local test_from = text:find(test_hit, 1, true)
  ending = text:find("\nend\n", 1, true)
  if test_from ~= nil and (ending == nil or test_from < ending) then
    local past = text:find("\n[^t]", test_from + 1) or #text
    local read: mut {string:worker.Lines} = {}
    -- `timing` also begins with `t`.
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
      -- A line that begins with a space has no tag and is treated as unknown, like a line with an unrecognized tag.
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
    return nil, "its hits list " .. tostring(named) .. " lines, more than the " .. tostring(most_lines) .. " a report allows"
  end
  return report, ""
end

--- Returns an error message explaining why `module_path`'s tests may not `require` `name`, or nil if they may.
--- `closure` is the set of module names in `module_path`'s import closure ([`test_inputs.modules`]), and `tree` is
--- the set of modules in the tree's projection. A module in `tree` outside `closure` is refused because the build
--- does not track it, so a change to it would leave the test's verdict standing. Anything outside `tree` is not a
--- tree input and loads as usual: the core's own modules, modules in another database attached by a test, and modules
--- the running program carries that the tree lacks (in a project's tree, the standard library), which every key
--- includes ([`internal.build.declared_key`]'s `library`) and a sealed database may omit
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

--- A wrapper that runs a function while restricting `require` calls for tree modules to `closure`, the set of module
--- names in `module_path`'s import closure.
local type Held = function(fn: function(...: any): (any...), argument?: any): any

--- Returns a [`Held`] function for `tree`, the set of the tree's modules. It calls `fn` with `argument` while two
--- guards are active. First, a prepended searcher returns, for each module `refusal` rejects, a loader that raises
--- the refusal message at the `require` site; each later searcher is also wrapped to return a raising loader (with no
--- raw value beside it) for such modules, so looping over `package.searchers` and calling the returned loader cannot
--- load anything outside the closure. Second, any refused module already loaded by the worker is removed from
--- `package.loaded`, so requiring it reaches the searcher too. Both are restored whether `fn` returns or raises, and
--- the call returns or raises as `fn` did. A lookup other than `require` reads the worker's store and the program's
--- own store, which a sealed database narrows to the closure (internal.build.test_key's `sealed_for`). This hold is a
--- second guard there that explains why the load is refused, and the only guard for a worker that declares `store`,
--- `tool` or `nests`.
local function hold_requires(module_path: string, closure: {string:boolean},
                             tree: {string:boolean}): Held
  -- First return value of a searcher: a loader, an error message if it does not know the module, or nil.
  local type Found = ((function(arg1?: string, arg2?: any): (any)) | string)?

  -- A refusal returns a loader that raises instead of raising in the searcher. A caller that queries each searcher by
  -- hand for the raw value returned beside a loader (core/syscalls_test.tl's `raw_behind`) finds no raw value here
  -- and asks the next searcher, just as when a searcher does not know the name.
  local function nothing(raw?: any): any
    return raw
  end
  local function gate(name: string): (Found, any)
    local why = refusal(name, module_path, closure, tree)
    if why == nil then return nil, nothing() end
    return function(_?: string, _?: any): any
      -- Level 3 is the caller of `require`, past this loader and `require`.
      error(why, 3)
    end, nothing()
  end
  -- Wraps a searcher after the gate. If `refusal` rejects a module that the searcher finds, the wrapper returns a
  -- loader that raises the refusal reason, and no second value. Without this wrapper, a loop over every searcher
  -- would find the store's loader and call it, or read the core's raw table.
  local function guarded(searcher: function(string): (Found, any)):
      function(string): (Found, any)
    return function(name: string): (Found, any)
      local loader, raw = searcher(name)
      local why = refusal(name, module_path, closure, tree)
      if type(loader) == "function" and why ~= nil then
        -- Use the gate's raising loader with no raw value beside it: the core's table behind a module belongs to that
        -- module and is only for a test whose closure includes the module.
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
    -- Replace the searcher table that both `require` and hand-written loops read with the gate and a guarded copy of
    -- each searcher for the call, then restore it.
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

--- Returns how to start a worker as this exact program, using the same core whose runtime identity keys every verdict
--- of the run. A process not started from a portable artifact starts its logical executable instead. The returned
--- relaunch holds the leading command-line arguments, the environment variables to add, and the descriptors to pass
--- on.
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

--- Maps a [`Hold`] that the worker sets up itself ("forbid") to the flag that replaces `--worker` on its command
--- line. The "mounts" hold is handled by the policy's start instead.
local hold_flag: {worker.Hold:string} = { forbid = "--worker-no-tool" }

--- Returns true if `policy` grants `nest`. [`Sandbox.nests`] checks this too, but calling it would make each worker
--- load [`cosmic.sandbox`], which this module uses only for its types.
local function promises_nest(policy: Sandbox.Policy): boolean
  for _, grant in ipairs(policy.grants or {}) do
    if grant is Sandbox.Calls and grant.calls == "nest" then return true end
  end
  return false
end

--- The maximum number of bytes a run keeps from a sandboxed worker's profile relay: 256 MiB.
local RELAY_CAPTURE_LIMIT <const> = 256 * 1024 * 1024

--- Returns the command line and start options for the worker described by `given`: `start`'s program (`program`),
--- then `test --worker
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
--- and no stray is left for the runner to adopt ([`internal.build.test_pool`]'s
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
  -- In a profiled run, workers write profiles to the configured path with the run's clock and rate. The core already
  -- passes on variables given to the runner when starting the worker, so this handles `--profile`. A sandboxed worker
  -- relays its profiles instead (below).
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
    -- A worker that builds its own root receives no program descriptors: [`Child.start`] refuses any read-only file
    -- descriptor because its owner could reopen it for writing through /proc/self/fd. Without those descriptors, the
    -- worker's startup opens the artifact by path and the core itself inside its own root (core/startup.c's
    -- `by_path`).
    for _, name in ipairs({ "COSMIC_PORTABLE_ARTIFACT_FD", "COSMIC_PORTABLE_CORE_FD" }) do
      local number = math.tointeger(tonumber(env[name] or ""))
      if number ~= nil then fds[number] = nil end
      env[name] = nil
    end
  end
  local given_policy2 = given.policy
  if given_policy2 ~= nil then
    -- A policy defines the child's entire environment, so passing `env` beside it would conflict. Put the worker's
    -- full environment in the policy's `set_env` instead.
    local held = given_policy2
    local grants: mut {Sandbox.Grant} = {}
    for _, grant in ipairs(held.grants or {}) do
      grants[#grants + 1] = grant
    end
    -- A sandboxed worker gets no profile directory. Giving it one would expose a host directory in a root that must
    -- show none (below Landlock ABI 9, that also governs any unix socket it makes: core/sandbox_rules.c's
    -- `root_shows_no_socket`), and a copy of a worker that holds itself could not open a file there. Instead, the
    -- worker's processes and its copies relay their profiles on the first free descriptor from 4, which the runner
    -- reads.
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
    -- `timeout_ns` is Child.FOREVER, which the harness cannot read because it requires no cosmic.child value. The
    -- runner ends a worker past its limit. The relay also carries the profile of each cosmic process that the
    -- worker's tests start, which can exceed the 16 MiB default stream limit; truncating the beginning would lose all
    -- of them.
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

-- The number of relayed profiles this runner has kept, used to name the next.
local relayed_kept = 0
-- The maximum number of bytes in one chunk (core/profile.c writes at most PIPE_BUF) and the maximum number of profile
-- files one worker's relay can create. These limit what a worker writing to its own relay can make the runner do.
local relay_chunk_max <const> = 65536
local relay_files_max <const> = 10000

--- Writes the profiles relayed by a worker's processes (`relayed`, captured from [`Command.profile_fd`]) into `dir`,
--- one file per profile, as if each process had written there itself. Each profile arrives in chunks that may
--- interleave with other processes' chunks (core/profile.c's `relay_chunks`): a line "cosmic-profile-chunk <id>
--- <more> <size>" and that many bytes, with `more` 0 in the profile's last chunk. Returns "" if every profile was
--- kept, or else what went wrong: a truncated chunk (skipped to the next chunk, so only its profile is lost), a
--- profile whose last chunk never arrived (its process ended while writing), data that is not a profile, more
--- profiles than one worker may write, or a file that could not be written.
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
      -- Skip any incomplete chunk to the next chunk header so a truncated chunk loses only its own profile.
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
          if trouble == "" then
            trouble = "a relayed profile is malformed: " .. profile:sub(1, 40)
          end
        elseif kept >= relay_files_max then
          return "a worker relayed more profiles than allowed (" .. tostring(relay_files_max) .. "); the rest are dropped"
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

--- Returns a sorted list of modules from `modules` (a worker's [`Report.modules`]) that the worker ran but no key of
--- its test covers: each tree module carried by the tool (`carried`) that is neither in `loads` nor in the test's
--- import closure (`closure`). A module the tool does not carry belongs to the core or Lua, which the runtime
--- identity covers. A module the tool carries that is not a tree module is covered by every key
--- ([`internal.build.declared_key`]'s `library`).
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

--- Descriptions of kernel wait functions shown when a test times out. A kernel function not listed here is shown by
--- name.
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

--- Parses `/proc/<pid>/stat` (`stat`) and returns the process name, state, parent, process group, and session, or nil
--- if `stat` does not match that format. The name lies between the first `(` and the last `)`, because the name
--- itself may contain parentheses.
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

--- Returns where the processes of worker `pid` are waiting when it runs past its deadline, reading from `proc`
--- (defaults to "/proc"). It checks the worker's descendants and any process in its process group or session, where
--- an orphan of the tree remains. For each process that started none of the others, it lists the name, pid, and
--- either the kernel function it waits in (`/proc/<pid>/wchan`, with its description from [`waits_in`] if known) or
--- that it was running. Reports at most three processes, and returns "" if `proc` does not exist (not Linux) or the
--- worker is gone.
function worker.waited(pid: integer, proc?: string): string
  local root = proc or "/proc"
  local names, _ = Fs.list(root)
  if names == nil then return "" end
  local children: mut {integer:mut {integer}} = {}
  local about: mut {integer:{comm: string, state: string}} = {}
  -- An orphan from the worker's tree, adopted by the runner or a sandbox's init, still belongs to the worker's
  -- process group or session.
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

--- Turns a finished worker (`judging`) into its test's verdict. Uses the worker's report unless the worker could not
--- be supervised, ran past its deadline, or ended before reporting. Turns a pass into a failure if a process it
--- started outlived it, its process exited unsuccessfully, or it ran a module not covered by any key of its test
--- (`unkeyed`), which would let an edit to that module leave the pass standing.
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
        ("%.15g s; "):format(judging.timeout_ns / SECOND_NS) ..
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
        "tool carries, but neither the module's import closure nor `worker.loads` " ..
        "holds, so the test key does not either: require " ..
        (if #names == 1 then "it" else "each" end) .. " at the top level of its module, or, if " ..
        "every worker loads it, add it to `worker.loads` in internal/build/test_worker.tl"
    end
  end
  local remains = result.remains
  if judgement.passed and remains ~= nil then
    -- The test passed, but what it started outlived it.
    judgement.passed, judgement.message = false, remains
  elseif judgement.passed and judging.trouble ~= "" then
    judgement.passed, judgement.message = false, judging.trouble
  end
  -- Only a passing test can be marked skipped; a failure stays a failure even if it also skipped.
  judgement.skipped = (if judgement.passed then report.skipped else nil end) or ""
  judgement.skip_needs = (if judgement.passed then report.skip_needs else nil end) or ""
  judgement.deliberate = ""
  -- A test that also ran an assertion checked something, so it is not a deliberate non-check.
  if judgement.passed and judgement.skipped == "" and report.asserted == 0 then
    judgement.deliberate = report.deliberate
  end
  judgement.unchecked = judgement.passed and judgement.skipped == "" and report.loaded and
    report.asserted == 0 and judgement.deliberate == ""
  return judgement
end

--- Captured when this module loads: [`confine.unseen`] and the ENOENT message, so a test cannot alter what a failure
--- report says.
local unseen = confine.unseen
local not_found = sys.errno_message(sys.ENOENT)

--- Returns extra lines to append to the failure `message` of a sandboxed worker's load or test. Includes why each
--- start it made found nothing because of what the sandbox left out (`heard`), and why each absolute path that
--- `message` reports as not found was missing when the sandbox caused it ([`confine.unseen`]). Adds one line per
--- reason, except those already in `message`. A bare `assert` on a start's result does not include this itself.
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
  -- An absolute path starts the message or follows a space, a quote, or a parenthesis; the tail of a relative path or
  -- a URL does not match.
  for path in ("\n" .. message):gmatch("[%s'\"(](/[^%s:'\"]+): " ..
        not_found:gsub("%p", "%%%0")) do
    local why = unseen(path, "reads")
    if why ~= nil then add(why) end
  end
  if #lines == 0 then return "" end
  return "\n  " .. table.concat(lines, "\n  ")
end

--- The first line a forking worker writes to its runner once it is ready to fork.
local FORKS <const> = "cosmic-test-forks-1"

--- The maximum number of bytes kept from what one test of a forking worker prints (the newest bytes), matching what
--- [`cosmic.child`] keeps of a captured stream.
local OUTPUT_LIMIT <const> = 16 * 1024 * 1024

--- Reads a forking worker's record starting at byte `at` of `buffer` (the part of the worker's report read so far).
--- Returns the record, or nil if it is not complete yet.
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

--- Builds a worker result for [`worker.judge`] from a forked copy's "result" `record` and the output the copy wrote
--- (`printed`). Constructed here in the harness because a pass is read from it.
function worker.forked_result(record: worker.Forked, printed: string): Child.Result
  local code, signal = record.code, record.signal
  return { code = if code ~= nil and code >= 0 then code else nil end,
    signal = if signal ~= nil and signal >= 0 then signal else nil end,
    ok = code == 0, timed_out = false, stdout = printed,
    captured = { [worker.report_fd] = record.report or "" }, truncated = false }
end

--- Returns a result for a copy whose worker ended (`ended`) before writing the copy's result: the worker's exit
--- status with no report, and `printed` as what the copy printed. Returns nil if `ended` is nil.
function worker.unreported_result(ended: Child.Result?, printed: string): Child.Result?
  if ended == nil then return nil end
  return { code = ended.code, signal = ended.signal, ok = false, timed_out = ended.timed_out,
    stdout = printed, captured = {}, truncated = ended.truncated }
end

--- Returns true if a worker on this host can run its tests in copies of itself, or false and a reason if not. Forking
--- requires Landlock signal scoping (ABI 6), so a copy is restricted to signalling itself and what it starts
--- ([`process.fork`]'s `scoped`). The worker's promises filter, which leaves signals to that scope, must also let a
--- copy signal itself.
local cannot_fork: string? = nil
function worker.forks_here(): boolean, string
  local known = cannot_fork
  if known == nil then
    local abi, trouble = process.landlock_abi()
    if abi == nil then
      known = "no Landlock: " .. trouble
    elseif abi < 6 then
      known = "this kernel's Landlock does not scope signals (ABI " .. tostring(abi) .. ")"
    else
      known = ""
    end
    cannot_fork = known
  end
  if known ~= "" then return false, known end
  return true, ""
end

--- Opens and returns a stream for a forking worker's records ([`worker.Invocation`]'s `report`), or nil and an error
--- message on failure. It is a pair of sockets rather than a pipe because it also carries the runner's reply back
--- ([`worker.go_on`], [`worker.stop`]).
function worker.relay(): worker.Relay?, string
  local pair, trouble = process.stream_pair()
  if pair == nil then return nil, trouble end
  local reader, writer = assert(pair[1]), assert(pair[2])
  -- Writing to a worker that has ended must fail rather than end the run. A write to a stream whose reader is gone
  -- raises SIGPIPE unless the process ignores it, as [`Child.start`] does when writing a child's stdin.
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

--- Returns the process state that a forked copy inherits and that a fresh worker would not change by loading its
--- module: the /proc/thread-self/status lines for threads, filters, umask and signal handling, each open descriptor's
--- target, and the working directory. Returns "" if /proc cannot be read, which never matches another reading.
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

--- Returns the first line of `after` that differs from the corresponding line of `before`, alongside the line from
--- `before`.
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

--- The state of a tmpfs entry before any test ran, which [`restore`] puts back.
local record Was
  kind: string
  mode: integer
  atime: integer
  atime_ns: integer
  mtime: integer
  mtime_ns: integer
end

--- Appends a description of `path` (and, for a directory, its descendants in order) to `lines`: each entry's kind and
--- mode, the size of a file, and the target of a link. If `held` is given, also records each entry in `held` by its
--- path.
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

--- Returns a description of `root` and everything beneath it ([`shape`]). `root` is the one place a forking worker
--- can write: its sandbox's /tmp when its scratch directory is its own and it does not hold itself, or its scratch
--- directory when that directory belongs to the host or the worker holds itself ([`test_hold.of_merged`]).
local function written(root: string, held?: mut {string:Was}): string
  local lines: mut {string} = {}
  shape(root, lines, 0, held)
  return table.concat(lines, "\n")
end

--- Returns true if /proc lists any process in this pid namespace other than this process and the namespace's init.
--- Returns true if /proc cannot be listed, because other processes cannot be ruled out.
local function others_run(): boolean
  local entries, _ = sys.readdir("/proc")
  if entries == nil then return true end
  local own = tostring(sys.getpid())
  for name in pairs(entries) do
    if name:find("^%d+$") ~= nil and name ~= "1" and name ~= own then return true end
  end
  return false
end

--- Reads everything currently available from the non-blocking descriptor `fd` and appends it to `chunks`. Returns
--- true if `fd` is still open, or false once all writers have closed it.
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

--- Redirects this process's standard output and error to a new unlinked file in `directory` until [`put_back`]
--- restores them. Returns nil on failure, leaving both descriptors unchanged.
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

--- Restores standard output and error from `held` and returns the last [`OUTPUT_LIMIT`] bytes written in the
--- meantime. Returns nil if the temporary file cannot be read.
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

--- Removes every entry in `directory` and beneath it whose path is not in `kept` (along with its descendants), and
--- restores each kept directory's original mode. Returns true on success, or false and an error message on the first
--- failure.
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
      -- Restore the mode first: a test may have changed it and prevented the directory from being listed.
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

--- Restores `root` and everything beneath it (what a worker can write) to its state before a passing test ran. `root`
--- is the sandbox's tmpfs, or the worker's scratch directory when that is a host directory (which is then all of the
--- tmpfs the worker is given). Only the entries in `kept` (what existed before any test ran) remain: each kept
--- directory gets its original mode, each non-link entry gets its original access and modification times, and the
--- `children` directory exists again. This empties the test's own directory and anything it created beside it
--- (`TMPDIR`), in /tmp (if it may write there), or in its build directories. Other changes to an existing entry are
--- not restored: the worker detects a changed file size or kind ([`written`]) and retires. Returns true on success,
--- or false and an error message if an entry cannot be restored.
---
--- An entry's status change time is not restored because nothing can set it; a test that creates or removes a file
--- beside an entry updates it.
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
    -- Update timestamps only if one changed. Access time also changes on read-only host mounts, whose timestamps
    -- cannot be set; ignore a failed update when only the access time changed, because any worker's reads update it
    -- anyway.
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

--- Runs each test in `names` in a copy of this process, one after another, and writes a record of each to the runner
--- ([`worker.Forked`]). `tested` runs one test in the copy and returns its report as text. `children` is where
--- processes started by a test write their coverage. `root` is the directory that holds everything the worker can
--- write ([`restore`]). `before` is what [`carried`] and [`written`] returned before the module loaded, and `preface`
--- is what loading printed (or nil if that could not be kept). When `asks` is true, a failing test's directory is
--- shown to the user, and the runner may fail a test that this worker saw pass (one that made no call to `assert`, in
--- a held run); the worker waits for the runner's reply after each pass and restores nothing unless the reply is
--- [`worker.go_on`].
---
--- Forks only if a copy matches what a fresh worker would be after loading the module: loading left this process
--- unchanged except for its memory (`carried`), wrote nothing (`written`), and started no process (neither running
--- nor exited). Otherwise it reports why ("unforkable") and runs nothing.
---
--- Each copy is restricted to signalling itself and what it starts ([`process.fork`]'s `scoped`), has its own pipes
--- for output and its report, and holds none of the runner's descriptors. Once the copy ends, this process writes its
--- report and output to the runner. It moves on to the next test only after a test that passed, left no process
--- running, and had `root` restored to its pre-test state ([`restore`]). After any other outcome, or if `root` cannot
--- be restored, the worker retires with a reason, and its namespace ends with it as a worker's does.
---
--- In the copy, returns nil after writing the test's report, so the copy returns from [`worker.run`] as any worker
--- does.
local function fork_tests(names: {string}, tested: function(string): string, children: string?,
                          before: string, preface: string?, root: string, asks: boolean): integer?
  local relay = worker.report_fd
  local why = ""
  local now = carried()
  if preface == nil then
    why = "could not keep what loading printed for its tests"
  elseif before == "" or now == "" then
    why = "could not read /proc to check what loading left"
  elseif now .. "\n" .. written(root) ~= before then
    why = "loading changed a descriptor, a file, a filter or a signal handler: " ..
      differing(before, now .. "\n" .. written(root))
  elseif others_run() then
    why = "another process runs in its namespace"
  else
    -- A worker is the second process in its own pid namespace, so the first process it starts is the third. Any other
    -- pid means loading started a process that has since ended. A copy would then differ from a worker that started
    -- that process itself: [`cosmic.child`] remembers that the process adopts orphans, which the kernel forgets for a
    -- copy.
    local probe, _ = process.fork(false)
    if probe == 0 then sys.exit(0) end
    if probe ~= nil then local _, _ = process.waitpid(probe, false) end
    if probe ~= 3 or sys.getpid() ~= 2 then why = "loading started a process" end
    -- Discard any coverage report the probe wrote, because it does not belong to any test.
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
  -- Records still waiting to be written to the runner, in order. The runner is a single process that records each
  -- result as it reads it, so a worker that blocked waiting for the runner to read would leave its CPU idle. The
  -- descriptor is therefore non-blocking: records drain as the stream accepts them while the next test runs, and
  -- anything left is flushed synchronously before this worker ends. A worker with `asks` set does wait after each
  -- test (`allowed`, below), because it must not empty the test's directory before the runner has recorded the test.
  local outbox: mut {string} = {}
  local _, _ = sys.set_nonblocking(relay, true)
  -- Writes as much of `outbox` as the stream accepts without blocking. Returns false once the runner is gone.
  local sent_of_first = 0
  local function send(): boolean
    while true do
      local data = outbox[1]
      if data == nil then return true end
      -- Write a large record in chunks directly from its offset in `data`.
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
  -- Flushes `outbox` and waits for the runner's reply after the test whose result was just queued. Returns true if
  -- the runner says to go on, or false if it says to stop or is gone.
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
      -- Give the copy its own streams and none of the runner's; the worker relays what it writes. Put its report on
      -- the same descriptor a standalone worker uses, so the copy has the exact same open descriptors and the next
      -- descriptor it opens gets the same number.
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
    -- Streams the copy's output to the runner as it arrives, so the runner still has it if it terminates the worker.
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
      -- Without an exit watch, poll for the copy's exit every millisecond.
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
    -- Reads what the test process and the processes it started wrote before it ended. A process still running may
    -- hold a pipe open and is not waited for.
    local _ = relay_output()
    local _ = take(report.reader, reported)
    local _, _ = sys.close(output.reader)
    local _, _ = sys.close(report.reader)
    if watch ~= nil then local _, _ = sys.close(watch) end
    local said = table.concat(reported)
    local strays = others_run()
    -- Send the test result before anything is put back. That work is not part of the test's time.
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
        retire = "could not empty the test directory: " .. restore_trouble
      else
        local left = written(root)
        if left ~= clean then
          retire = "its test changed files that were already there: " .. differing(clean, left)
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
--- copies a build forks share no freed pages they would copy. A worker's tests free and allocate pages again at once,
--- and at 0 each page is faulted in and zeroed again. With every process at 10, a full run on 12 processors spent 369
--- s in the kernel instead of 437 s at 0, but a cold `cosmic check .` peaked 0.4 GB higher. A delay of 100 did no
--- better. So only a worker and the copies it forks wait. A build or `cosmic test` that a test starts is its own
--- program and starts at 0 again (or at the value of MIMALLOC_PURGE_DELAY, which a worker overrides).
local purge_delay_ms <const> = 10

--- Runs the test named on the command line and writes its report. Exits 0 once the report is written, whatever the
--- verdict. Any other exit status fails, even if a finalizer ends the process after the report is written.
---
--- - `children` is a directory path that does not exist yet, where the worker collects coverage from processes the
---   test starts.
--- - `needs` is the module's [`cosmic.test`] declaration as read by the build ([`test_inputs.canonical`]), or "" or
---   absent for none. A module whose `policy` call declares anything else fails to load.
--- - `--sandboxed` marks that the worker runs in a sandbox, which every process the test starts inherits
---   ([`confine.call`]'s `sandboxed`).
--- - `closure` lists the module's import closure ([`test_inputs.modules`]), one argument each. Loading the module and
---   running its test may `require` only these tree modules (`refusal`). Omit it for no restriction. A closure
---   includes at least its own module.
--- - `tree` lists every module in the tree, one argument each. A sandboxed worker's store does not hold modules
---   outside its closure, and a key need not include them. A name in `tree` only turns a `require` of a module
---   outside the closure into a refusal, never into a load.
--- - `--fork <count> <test>...`, after `--sandboxed` and its options, lists the module's tests to run instead of
---   `test`. The worker loads the module, runs each test in a forked copy of itself one after another, and writes a
---   record of each ([`worker.Forked`]) to its report descriptor for the runner to read as it arrives. If a fork
---   would not match a dedicated worker for the test, the worker runs no tests and reports why.
--- - `--store <store>`, before the closure, names the store to attach: the path provided by a sandboxed worker's
---   sandbox, or, unsandboxed, the store of the module's closure ([`internal.build.closure_store`]), whose key holds
---   it by that store's address, or the projection for a module that declares `store`. A worker does not resolve a
---   build directory itself ([`worker.loads`] holds no hashing except the key's own).
---
--- `--worker-no-tool`, in place of `--worker`, applies the `--hold` restriction after the store is attached and
--- before any test code loads, removing `x` from this program and leaving no grant on the store
--- ([`internal.build.test_hold`]). This is used for a sandboxed worker whose module does not declare `tool`, so the
--- test cannot run the tool's own modules, which no test key holds ([`Hold`]). `argv`:
--- `cosmic test --worker <root> <module> <test> <tmp>
--- <children> <needs> [--sandboxed] --store <store> <closure>... --tree <tree>...`.
function worker.run(argv: {string}): integer
  -- Not a failure if it cannot be set (macOS's malloc keeps its own). A worker runs as well at 0.
  local _, _ = sys.purge_delay(purge_delay_ms)
  -- A run started with `nohup` ignores SIGHUP and passes that to child processes. Reset SIGHUP so tests see the
  -- default disposition.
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
    complain("test --worker-no-tool: a sandboxed worker needs --hold")
    return 2
  end
  if sandboxed then
    -- A worker run under a policy starts in the root of its sandbox. The sandbox has the tree at `root`, but the
    -- worker does not start there, so it changes to `root` here ([`internal.build.test_policy`]).
    local entered, enter_trouble = sys.chdir(root)
    if not entered then
      complain("test --worker: " .. root .. ": " .. enter_trouble)
      return 2
    end
  end
  if own_scratch then
    -- The runner did not create a scratch directory. Create it on the worker's tmpfs with the same layout
    -- ([`internal.build.test_key`]'s `scratch`), with `tmp` as a symlink to `real`.
    local scratch = Fs.dirname(tmp)
    local made_real, real_trouble = Fs.mkdirs(scratch .. "/real")
    local made_scratch, scratch_trouble = made_real == true, if made_real then "" else tostring(real_trouble) end
    -- Match the runner's 0700 permissions.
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
    -- Files a fuzz property keeps in `tmp` are discarded with the worker. Its report shows the input instead
    -- ([`cosmic.fuzz`]).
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
  -- Apply the hold after attaching the store. The worker keeps the store descriptor open, so the hold does not need
  -- to grant the store path. Only startup opens it by name. The core stays readable because a test that lays out a
  -- program reads its bytes.
  local restricted = holding == "--worker-no-tool" and hold_text ~= nil
  if holding == "--worker-no-tool" and hold_text ~= nil then
    local held, hold_trouble = test_hold.restrict(hold_text, { worker.report_fd }, { db_path })
    if not held then
      complain("test --worker-no-tool: this program cannot hold itself: " .. hold_trouble)
      return 2
    end
  end
  -- A sandboxed worker's key tracks tree files by their contents, never by stat metadata
  -- ([`internal.build.test_key`]'s rule). Every file in the tree reports fixed timestamps and an inode derived from
  -- its path.
  if sandboxed then
    local held_tree, tree_trouble = sys.hold_tree_times(root)
    if not held_tree then
      complain("test --worker: " .. root .. ": cannot hold the tree's times: " .. tree_trouble)
      return 2
    end
  end
  -- Without a closure, call `fn` directly.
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
  -- Lines executed while loading the module, and while running the test.
  local load_ran: Coverage.Tally = {}
  local test_ran: Coverage.Tally = {}
  -- Target tally for C coverage hits from processes the test starts: the test's coverage once it runs, otherwise the
  -- load's, otherwise nil.
  local child_into: Coverage.Tally? = nil
  Assertions.install()
  if env_get("COSMIC_TEST_TYPES") == "1" then worker.install_checks() end
  -- Processes the test starts write their core C coverage here, so those hits count for the test alongside its own C
  -- coverage.
  local made, _ = sys.mkdir(children_path, 0x1c0)
  local children = if made then children_path else nil end
  if children ~= nil then Coverage.children(children) end
  local load_session, _ = Coverage.start()
  -- Directories the test owns and that a confined process may modify ([`confine.call`]): `tmp` (both as given and
  -- resolved), and the directory where child processes write their coverage.
  local own: mut {string} = { tmp }
  if sandboxed and ("\n" .. expected_needs .. "\n"):find("\nnoexec true\n", 1, true) ~= nil then
    own[#own + 1] = "/noexec"
  end
  local resolved_tmp, _ = Fs.absolute(tmp)
  if resolved_tmp ~= nil then own[#own + 1] = resolved_tmp end
  if children ~= nil then own[#own + 1] = children end
  -- Base directory for builds provided by the runner (COSMIC_BUILD_HOME, beneath the scratch directory). Any project
  -- built by the test or its child processes is built here, so later processes find what earlier ones built.
  local home = env_get("COSMIC_BUILD_HOME")
  if home ~= nil and home ~= "" then
    local made_home, _ = Fs.mkdirs(home)
    if made_home then own[#own + 1] = home end
  end
  -- Policy declared by the module's `policy` call during load, recorded through [`TestPolicy.Runner`] by
  -- [`cosmic.test`]. Calls after load are refused.
  local handed_over: Given = { deliberate = "" }
  -- Each reason the test gives [`Test.skip`], once, in order.
  local reasons: mut {string} = {}
  local skip_needs: mut {string} = {}
  -- Sentinel value that [`Test.skip`] raises to end a test. Only this table counts as a skip. Any other error is a
  -- failure, and a test cannot create this table.
  local ended_by_skip: Skipped = {}
  local runner: TestPolicy.Runner = {
    loaded = false,
    deliberate = function(reason: string) handed_over.deliberate = reason end,
    handed = function(policy: TestPolicy.Declared)
      handed_over.handed = test_inputs.as_read(policy)
    end,
    -- Directory holding files above the project for a module that declares them ([`Test.parent`]).
    parent = env_get("COSMIC_TEST_PARENT"),
    -- What makes the same work cost more in this run ([`Test.mode`]).
    types_checked = env_get("COSMIC_TEST_TYPES") == "1",
    -- The running test's own directory, where child processes of this program create their temporary files
    -- ([`Test.environment`]).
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
  -- The hold on `require` is active only while loading the module and running its test, not for the worker's own work
  -- around them. Both run under a stand-in for `spawn` ([`confine.call`]), which confines processes the test starts.
  -- A forking worker forks only if loading the module left process state unchanged ([`fork_tests`]). Capture the
  -- initial state here. All a forking worker can write is its sandbox's /tmp, or, if its scratch directory is on the
  -- host, that directory alone, because its policy grants nothing else in /tmp. A worker that holds itself can also
  -- write only its scratch directory ([`test_hold.of_merged`] grants that directory in place of /tmp).
  local writes = if own_scratch and not restricted then "/tmp" else Fs.dirname(tmp) end
  local before = ""
  if forks ~= nil then
    local carries = carried()
    if carries ~= "" then before = carries .. "\n" .. written(writes) end
  end
  -- Each forked test must show what module loading printed, matching a single-test worker. Capture load output in an
  -- unnamed file and write it before each test's own output ([`fork_tests`]).
  local kept_output: Kept? = nil
  if forks ~= nil then kept_output = keep_output(Fs.dirname(tmp)) end
  local loading = confine.call(function(...: any): any
    return held(function(...: any): any
      source_run.test = module_path
      local module = load_module.load(module_path)
      -- Run per-process warmup ([`lang.warm`]) before forking so each forked copy inherits it. Run it only when
      -- forking, because a single-test worker shares it with no copy, and only if the closure loaded it. A worker
      -- does not require it for any test.
      if forks ~= nil and package.loaded["lang.warm"] ~= nil then
        require("lang.warm").run()
      end
      return module
    end)
  end, nil, own, sandboxed)
  local preface = if kept_output ~= nil then put_back(kept_output) else nil end
  local loaded, produced = loading.ok, loading.produced
  -- Error message if the module failed to load, or "" if it loaded.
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
    load_trouble = "its cosmic.test policy does not match what the build read " ..
      "from its source. The build reads only a top-level Test.policy { ... } " ..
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
        -- A bench (`bench_*`) receives the argument its body uses to run `b.n` times, here once. A plain run calls it
        -- as a test.
        local bench = chosen:sub(1, 6) == "bench_"
        local handed: string | Bench.B = tmp
        if bench then handed = { n = 1, bytes = 0, dir = tmp, reset = function() end } end
        local test_session, _ = Coverage.start()
        absent_call()
        local started = monotonic_ns()
        Assertions.reset()
        -- What the hold calls: the body, and then, in a bench run, the loop that times it.
        local body: function(...: any): (any...) = fn
        -- A fuzz property (`fuzz_*`) returns the [`Fuzz.Target`] that [`Fuzz.run_target`] checks on FUZZ_ITERS inputs
        -- (a few in a plain run, or many with `--fuzz-deep`). The test file created the target with cosmic.fuzz, so
        -- that module is in the test's closure.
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
        -- A skipped test ends by raising `ended_by_skip`. It passed as far as it ran, and `report.skipped` records
        -- that it checked less than intended.
        report.passed = ran.ok or ran.produced == ended_by_skip
        report.message = if report.passed then "" else tostring(ran.produced) end
        if sandboxed and not report.passed then
          report.message = report.message .. unseen_note(report.message, ran.unseen)
        end
        -- In a page, a test that fails after a call no page provides is skipped rather than marked as a failure of
        -- what it tests. Keep its message in the skip reason, because another fault may stand behind the call.
        local lacked, spared = absent_call()
        -- A call that cosmic can continue without counts as the failure reason only if the test's message says so.
        if spared and report.message:find(no_such_call, 1, true) == nil then lacked = nil end
        if lacked ~= nil and not report.passed then
          local said = report.message:gsub("\nstack traceback:.*", ""):gsub("\n%s*", "; ")
          reasons[#reasons + 1] = "a page has no `" .. lacked .. "`: " .. said
          report.passed, report.message = true, ""
        end
        report.skipped = table.concat(reasons, "; ")
        report.skip_needs = table.concat(skip_needs, ",")
        report.asserted = Assertions.count()
        -- A bench's check is that its body runs. A bench that calls no `assert` is not reported as checking nothing.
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
      -- Fold child processes' loads into this process's loads too, if a test running `cosmic test` started this
      -- worker. No process started after this reports what it read, because the directory is gone.
      worker.fold(told or { processes = 0, modules = {}, all = "" })
    end
    -- Combine what this process read from its own program with what its child processes read. Without a directory for
    -- child process reports, what they read is unknown.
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
