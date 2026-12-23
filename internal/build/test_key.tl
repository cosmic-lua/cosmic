--- The part of `cosmic test` that makes a verdict's key, looks a verdict
--- up under it, and gives a worker what it runs on: the key's inputs
--- gathered once for a run ([`test_key.gather`]), a test's key
--- ([`declared_of`]) and the lookup of its verdict ([`test_key.lookup`]),
--- what a verdict kept for it is ([`test_key.keep`]), the stores and sealed
--- databases a worker is given and a key holds, its sandbox's plan and
--- environment, hold and policy and the command that starts it
--- ([`test_key.prepare`]), and the digests of the harness itself
--- ([`test_key.harness`]). The runner, [`internal.build.test`], schedules the
--- workers, keeps the history and the coverage and says the summary; it
--- calls this for each of those and makes no key.
---
--- This module is the one the harness holds of the runner, alone
--- (`key_own`): every key holds its code, by the harness's digest, so an
--- edit to it that changes its bytecode runs every test again, and an
--- edit to the runner moves nothing. What is the runner's and what is this module's is decided by
--- that rule: code that computes a key, looks a verdict up or keeps one,
--- or decides what a worker is given is here; where a part could be
--- either, it is here. The types they share are [`internal.build.test_state`]'s.
---
--- Held alone, its requires are not walked: what it reaches beyond the
--- modules the harness holds is outside internal/build/harness_epoch.tl's `library`
--- rule (the TODO at `key_roots`).

local type Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local testing = require("internal.cosmic.testing")
local Fs = require("cosmic.fs")
local searchable = require("internal.build.searchable")
local fanout = require("internal.build.compile_fanout")
local build_paths = require("internal.build.paths")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local analysis_schema = require("internal.build.analysis_schema")
local importer = require("internal.build.importer")
local type Module = importer.Module
local GrammarMode = require("internal.build.grammar_mode")
local plural = require("internal.build.plural")
local rebuild_lock = require("internal.build.rebuild_lock")
local schema = require("internal.build.schema")
local closure_store = require("internal.build.closure_store")
local confine = require("internal.build.confine")
local shared_verdicts = require("internal.build.shared_verdicts")
local shared_sqlite = require("internal.build.shared_sqlite")
local test_inputs = require("internal.build.test_inputs")
local test_hold = require("internal.build.test_hold")
local test_policy = require("internal.build.test_policy")
local test_sandbox = require("internal.build.test_sandbox")
local host_program = require("internal.build.host_program")
local test_sandbox_probe = require("internal.build.test_sandbox_probe")
local declared_key = require("internal.build.declared_key")
local key_parts = require("internal.build.key_parts")
local artifact = require("internal.build.artifact")
local hashing = require("internal.build.digest")
local lua_tail = require("internal.build.lua_tail")
local harness_epoch = require("internal.build.harness_epoch")
local host_names = require("internal.build.host_names")
local host_requires = require("internal.build.host_requires")
local host_caches = require("internal.build.caches")
local worker = require("internal.build.test_worker")
local log = require("internal.build.logger").log
local bind = require("internal.build.bind")
local Stamp = require("internal.build.stamp")
local CodeWalk = require("internal.build.code_walk")
local type State = require("internal.build.test_state")
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): the stubs and places the sealed program's digest holds.
local _ = require("internal.build.reads.all")

local record test_key
  --- What of the running binary a run holds of the code a worker runs,
  --- or that writes what it is given ([`binary_harness`]).
  record Harness
    --- A digest of each module of the test harness by its name and its
    --- bytecode with the debug information stripped ([`test_key.harness`]):
    --- what a worker runs, and the code that makes and reads its key.
    modules: {string:string}
    --- One digest of all of `modules`, which every key holds beside the
    --- epoch ([`test_key.begin`]): an edit to the harness that changes a
    --- module's stripped bytecode moves every key, and one that changes
    --- none (a comment, a blank line, a line number) moves none.
    digest: string
    --- The modules `modules` holds, and those of them the harness runs
    --- -- what every worker loads and `harness_own` -- whose requires
    --- internal/build/harness_epoch_test.tl holds to `names`.
    names: {string}
    runs: {string}
    --- The digest of the code that writes a closure store, which salts
    --- each store's address ([`internal.build.closure_store`]'s `address`).
    store_salt: string
    --- The set of the names of the modules the binary carries, which
    --- [`worker.judge`] holds what a worker loaded to.
    carried: mut {string:boolean}
  end

  --- What [`test_key.prepare`] made of a job: the command that starts its
  --- worker, or none and why it cannot be started.
  record Prepared
    command: worker.Command?
    --- Why there is no command: the failure the runner records for the test.
    trouble: string
    --- Whether the test is refused for it (its `host` paths cannot be
    --- given, its sandbox's plan is refused) rather than failed.
    refused: boolean
    --- For a worker its module's `noexec` leaves no way to start: why the
    --- host cannot check the test, which the runner records as a skip.
    unavailable: string?
    --- For a worker that runs its module's tests in copies of itself ([`worker.run`]'s `--fork`): the pipe its
    --- records come on. Nil for a worker that runs one test.
    relay?: worker.Relay
  end

  --- The compiler identities the running binary names
  --- ([`test_key.compiler_identity`]).
  record Compiler
    --- The identity a tree is compiled with.
    tool: string
    --- The identity of what compiled the tree's modules.
    compiled_by: string
  end

  --- The runtime the running binary is: its identity as [`Store.meta`] names
  --- it, and `runtime`, what every key holds of the runtime before the
  --- run's sandbox adds its own part.
  record Runtime
    identity: string
    runtime: string
  end

  --- What [`test_key.begin`] sets of the run's key.
  record Begin
    --- The runtime every key holds ([`Runtime`], as the sandbox's choice
    --- left it).
    runtime: string
    --- Whether each worker runs sandboxed.
    sandbox: boolean
    --- The harness's epoch ([`test_key.epoch_of`]) and the timeout each
    --- worker runs under, which every key holds, and the host's slowdown,
    --- which multiplies it ([`timeout_ns_of`]).
    epoch: string
    timeout_ns: integer
    slowdown: integer
    --- What the binary carries of the harness ([`test_key.binary_harness`]).
    harness: Harness
    --- Whether the tree is cosmic's own.
    own_tree: boolean
  end

  --- What [`test_key.gather`] reads of the run, which the runner has made
  --- by the time every test is keyed.
  record Gather
    --- The working database, and its path for what is said of it.
    records: Sqlite.Handle
    records_path: string
    --- Every module of the tree, and those the run selected.
    modules: {Module}
    selected: {Module}
    --- Whether it selected every test of the tree: no selector, no shard, and neither benchmarks nor deep fuzzing alone.
    whole: boolean
    --- The projection the closure stores are derived from, the tree's root
    --- and whether it is cosmic's own.
    database: string
    root: string
    own_tree: boolean
    --- The binary's runtime identity, and the compiler's, which the tree is
    --- compiled with and by ([`test_key.compiler_identity`]), with run-time checks or without.
    identity: string
    tool: string
    compiled_by: string
    checks: boolean
  end

  --- What the run does with a test once it is keyed ([`test_key.lookup`]).
  enum Outcome
    "run"
    "stand"
    "share"
  end

  --- What a lookup of a test's verdict found ([`test_key.lookup`]).
  record Lookup
    --- The test's key, or nil for one that has none: it reaches a network
    --- beyond loopback, or reads a link out of the tree, so it runs every
    --- time.
    key: string?
    --- The verdict this checkout holds under it, and the one another
    --- checkout reached under it ([`internal.build.shared_verdicts`]), if either.
    own: Verdict?
    elsewhere: shared_verdicts.Found?
    --- Whether the shared verdicts were asked.
    asked: boolean
    --- What the run does with the test: "run" it, "stand" on this
    --- checkout's own passing verdict, or "share" another checkout's.
    outcome: Outcome
    --- For a test that runs and runs the program, its key with the program's modules left out ([`observed_lookup`]).
    rest_key?: string
    --- For one that shares a verdict reached under another key, on the modules it read then ([`observed_shared`]):
    --- that verdict as it is to be shared under this key, and what it read.
    kept_as?: shared_verdicts.Kept
    read_as?: shared_verdicts.Read
  end

  --- How a finished job's worker was judged ([`test_key.judge`]), with what
  --- its verdict turns on: whether it passed, and whether it checked.
  record Judged
    --- What its worker reported, nil where there is no report to go by.
    report: worker.Report?
    --- Whether it passed: a worker's pass that made no call to `assert`
    --- is a failure under a held run.
    passed: boolean
    message: string
    --- Why it checked nothing, where it passed having said so
    --- ([`Test.skip`], or a host that cannot check it), else "": the first
    --- line of what it gave.
    skipped: string
    --- Whether it passed, and was not skipped, without one call to
    --- `assert` ([`worker.Judgement.unchecked`]).
    unchecked: boolean
    --- What it said it deliberately did not check for, "" for none.
    deliberate: string
    --- Whether it checked something: neither skipped nor unchecked. A
    --- verdict is kept only of a test that did ([`test_key.keep`]).
    checked: boolean
    --- Whether it met no violation of a checked run's checks: one that met any is kept as a failure is,
    --- so no verdict of it stands ([`test_key.keep`]).
    clean: boolean
  end

  --- The least limit, in nanoseconds on the reference host, of a module whose tests start this program
  --- ([`timeout_ns_of`]): 30 s.
  starts_program_ns: integer
end

test_key.starts_program_ns = Clock.seconds(30)

local type Recording = State.Recording
local type Job = State.Job
local type Unmet = State.Unmet
local type Sealing = State.Sealing
local type Verdict = State.Verdict
local type Harness = test_key.Harness
local type Compiler = test_key.Compiler
local type Prepared = test_key.Prepared
local type Runtime = test_key.Runtime
local type Begin = test_key.Begin
local type Gather = test_key.Gather
local type Outcome = test_key.Outcome
local type Lookup = test_key.Lookup
local type Judged = test_key.Judged

local text = bind.text

-- Key material -- the tool's identity salting a compile, a checkout's
-- id -- is hashed through internal.build.digest, as internal.build.declared_key's is, not
-- cosmic.hash: a key's value turns on no library module outside the
-- harness (`harness`).
local hex_sha256 = hashing.hex_sha256

--- Every verdict ever reached, by key.
function test_key.known_verdicts(handle: Sqlite.Handle): {string:Verdict}?, string
  local rows, trouble = handle:rows(
    "SELECT key, passed, run_at_ns, elapsed_ns FROM verdicts")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string:Verdict} = {}
  for _, row in ipairs(rows) do
    out[row:text(1)] = {
      passed = row:integer(2) == 1,
      run_at_ns = row:integer(3),
      elapsed_ns = row:integer(4),
    }
  end
  return out, ""
end

--- Records one verdict under its key, as relied on by this run.
function test_key.record_verdict(handle: Sqlite.Handle, key: string, passed: boolean,
                                 run_at_ns: integer, run: integer,
                                 elapsed: integer): boolean, string
  local answered, answer_why = handle:run(
    "INSERT OR REPLACE INTO verdicts (key, passed, run_at_ns, seen, elapsed_ns) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5)",
    { text(key), { integer = if passed then 1 else 0 end }, { integer = run_at_ns },
      { integer = run }, { integer = elapsed } })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- The environment every worker this process starts has
--- ([`test_key.worker_environment`]), which is what a test's read of a
--- variable gives and so what its key holds (all but COSMIC_TEST_LAUNCHER
--- and COSMIC_TEST_SEALING, which a test may read but which only name the
--- program a key already holds): defined beside it.
local worker_view: function(): {string:string}

--- What a lookup made inside [`Store.alone`], which hands nothing back,
--- found: the value, or why there is none.
local record Looked<T>
  mut value?: T
  mut trouble: string
end

--- The digest of the zones and CA roots the running binary's own
--- database carries ([`schema.tables_digest`]), searched alone so no
--- attached database stands in for it.
local function binary_tables(): string?, string
  local looked: Looked<Sqlite.Rows> = { trouble = "the running binary has no database" }
  Store.alone(function()
    local databases = Store.databases()
    local binary = databases[#databases]
    if binary ~= nil then
      local has_web, web_trouble = binary:rows(
        "SELECT 1 FROM sqlite_master WHERE name = 'web_assets'")
      if has_web == nil then
        looked.trouble = tostring(web_trouble)
      else
        -- A binary from before the table has no assets to key on.
        local value, value_trouble = binary:rows(schema.tables_digest("", #has_web > 0))
        looked.value, looked.trouble = value, if value ~= nil then "" else tostring(value_trouble) end
      end
    end
  end)
  local rows = looked.value
  if rows == nil then return nil, looked.trouble end
  return rows[1]:text(1), "" -- checked: nil_not_allowed
end

--- The modules of the harness beside what every worker loads
--- ([`internal.build.test_worker`]'s [`worker.loads`]): internal.build.test_sandbox and the
--- tree modules it requires, internal.build.test_policy, internal.build.caches and
--- internal.build.zig_caches. internal.build.test_sandbox makes the plan of a worker's
--- sandbox (`plan`): what it binds, unveils and holds, and the
--- environment it gives. internal.build.test_policy turns that plan into the
--- policy a worker is started under.
--- internal.build.caches says where each declared host cache is bound from and
--- makes it; internal.build.zig_caches does so for zig's.
---
--- What else of the runner shapes a worker is the worker's own module's,
--- which [`worker.loads`] names: its command line and start options, and
--- how its report is read into a verdict ([`worker.invocation`],
--- [`worker.judge`]). The runner ([`internal.build.test`]) passes it only what a key
--- holds by itself (the test's declaration, its closure's names, which
--- the store's address holds, whether it may run this program
--- ([`Spec.runs_tool`]), and its timeout) or what [`key_code`] holds (the
--- names of the tree's modules, which decide what a worker refuses a
--- `require` of).
---
--- Every key holds it by its digest ([`Harness`]'s `digest`), beside the
--- epoch (internal/build/harness_epoch.tl). internal/build/harness_epoch_test.tl fails
--- where a module here or in [`worker.loads`] requires one of the tree
--- the harness does not name.
-- TODO: key the sandbox's plan as data -- its unveils and binds, with
-- the tree, the scratch directory and the host caches named relative to
-- what they stand for, and its environment -- rather than leaving it to
-- the epoch, once the caches' binds name no host location:
-- then a change to a hold or a bind moves every key it touches by
-- itself, where today it moves none unless someone bumps the epoch by
-- hand.
local harness_own <const>: {string} = { "internal.build.test_sandbox", "internal.build.test_policy",
  "internal.build.caches", "internal.build.zig_caches" }

--- The modules of the harness held alone, by their own source and
--- bytecode, their requires not walked: cosmic.child, whose `start`
--- turns a worker's policy into what spawn holds it to -- the
--- unveils, the binds, offline -- so an edit
--- that weakened it would pass a test that reads what it does not
--- declare, and keep and share the pass. What it requires (cosmic.time,
--- cosmic.stream and the rest) applies no sandbox, and stays out. The
--- exceptions are cosmic.sandbox and cosmic.sandbox.policy, held alone
--- too: the policy layer's `merge` (and the profiles it joins, "system"'s
--- paths among them) and `check`, which cosmic.sandbox exports under its
--- own name, and cosmic.sandbox's `loaders`, `reach` and `user_id`, decide
--- what a worker started under a policy may reach, and
--- the runner merges a worker's policy through them (`police`, for
--- [`test_policy.held_merged`] and [`test_hold.of_merged`]). Their other requires
--- are not walked, and none of those decides a grant: cosmic.sandbox.seatbelt
--- compiles a profile only on macOS, where no worker is sandboxed, so it
--- is not held (internal/build/harness_epoch_test.tl's `unheld_split` says so too).
-- TODO: move the translation of a worker's policy into spawn's
-- options into internal.build.confine, which the harness holds already, and
-- drop cosmic.child from here and from internal/build/harness_epoch.tl's
-- `library`, once cosmic.child's `start` takes spawn's sandbox as it is
-- (the TODO above its `raw.spawn` call, which would offer the rest of
-- it): today only cosmic.child reaches spawn for the runner.
local harness_alone <const>: {string} = { "cosmic.child", "cosmic.child.hold", "cosmic.sandbox",
  "cosmic.sandbox.policy" }

--- The code that makes a key and looks a verdict up under one:
--- internal.build.test_key itself and internal.build.stamp, which gives it the harness's
--- digests and the sealed program's rows from the tool's stamps, each held
--- alone, and the closure of the key's
--- computation ([`internal.build.declared_key`]) and of the shared verdicts'
--- ([`internal.build.shared_verdicts`]), and of what the host reports of a module's
--- requirements ([`internal.build.host_requires`]), which a key holds, as the
--- `imports` table has it.
--- What this module decides of a worker's hold is part of it: which
--- names of the tree a `require` refuses (`tree_names`).
---
--- A key is looked up by its value, but that is not enough. A version
--- of this code that maps some inputs to the key another version
--- computes for other inputs (a digest that misses a rewrite, say)
--- keeps a verdict under that key, in build.db and in the verdicts
--- every checkout shares, which would stand after a fix. So every key
--- holds the harness's digest ([`Harness`]'s `digest`), and a fix to any
--- of it moves them all. The epoch (internal/build/harness_epoch.tl) stays for
--- what no module's code says.
-- TODO: walk internal.build.test_key as `key_roots` are, so what it requires is
-- held and bound by internal/build/harness_epoch.tl's `library` rule, once it takes
-- what it needs of internal.build.importer, internal.build.closure_store, internal.build.schema,
-- cosmic.store and cosmic.clock from the modules the harness holds or
-- from raw bindings: held alone, as internal.build.test was whole, what it requires
-- beyond [`key_code`] is outside the rule.
local key_roots <const>: {string} = { "internal.build.declared_key", "internal.build.shared_verdicts",
  "internal.build.host_requires", "internal.build.lua_tail" }
local key_own <const>: {string} = { "internal.build.test_key", "internal.build.stamp" }

--- The module that holds the epoch, which every key holds beside the
--- digests, and which they leave out.
local epoch_module <const> = "internal.build.harness_epoch"

--- The code that writes a closure store: internal.build.closure_store's and the
--- schema it writes it by ([`internal.build.schema`]).
---
--- The store's address holds the rows it carries by their digests
--- ([`closure_store.basis`]), but not which of them, nor which tables,
--- that code copies: a table added to what it copies would move no
--- address. The projection's writer ([`internal.build.writer`]) is none of this
--- code. What it writes reaches a store only through rows and orderings
--- the basis digests: each module's columns, its source's stored bytes
--- among them, and its own docs, catalog and examples in their order,
--- while internal.build.closure_store orders them across modules itself. So an
--- edit to the writer that writes the same rows moves no address, and
--- one that writes others moves only the addresses of the closures that
--- carry them.
---
--- The salt holds the code that writes a closure store with all it
--- requires ([`store_code`]), each module by its source and bytecode.
--- It salts where a store is, not what a key holds of it: what
--- internal.build.closure_store writes passes through cosmic.sqlite, cosmic.fs
--- and cosmic.hash, and an edit to one of them (how a blob is bound, a
--- pragma set) can change a store's bytes while every row's digest
--- stays, so an edit to any of that code writes every store again, at
--- a new address. A key holds each store by its bytes
--- ([`declared_key.store_digest`]), so only an edit that changes them
--- -- not a comment in internal/build/schema.tl -- runs a test again.
local store_writer <const>: {string} = { "internal.build.closure_store", "internal.build.schema" }

--- The names `roots` and `own` hold: each root and every module it
--- requires, directly or not, by `requires_of` (the names a module
--- requires, asked once of each module the walk reaches), and each of
--- `own` alone.
local function closure_of(roots: {string}, own: {string},
                          requires_of: function(string): {string}): {string}
  local seen: mut {string:boolean} = {}
  local names: mut {string} = {}
  local stack: mut {string} = {}
  for _, name in ipairs(own) do
    seen[name] = true
    names[#names + 1] = name
  end
  for _, name in ipairs(roots) do
    stack[#stack + 1] = name
  end
  while #stack > 0 do
    local name = table.remove(stack)
    if seen[name] ~= true then -- checked: nil_not_allowed
      seen[name] = true -- checked: nil_not_allowed
      names[#names + 1] = name -- checked: nil_not_allowed
      for _, required in ipairs(requires_of(name)) do -- checked: nil_not_allowed
        stack[#stack + 1] = required
      end
    end
  end
  return names
end

--- A row of `imports`: `path` requires `requires`. `erased` where Teal
--- erased the require, so the edge is by type alone.
local record Edge
  path: string
  requires: string
  erased: boolean
end

--- The bytecode of each module and main of `db` that has any, as it was
--- dumped, by path.
local function module_code(db: Sqlite.Handle): {string:string}?, string
  local modules, trouble = db:rows("SELECT path, chunk(bytecode) FROM modules " ..
      "WHERE kind IN ('module', 'main') AND bytecode IS NOT NULL")
  if modules == nil then return nil, tostring(trouble) end
  local code: mut {string:string} = {}
  for _, row in ipairs(modules) do
    code[row:text(1)] = row:blob(2)
  end
  return code, ""
end

--- Whether Teal erased the require of `wanted` in the module whose
--- bytecode is `bytes`: the name is nowhere in it. `bytes` is nil for an
--- importer that is no module or main, or has no bytecode, and none of
--- its requires is erased. Every reader of an edge asks here
--- ([`import_edges`], [`test_key.harness`]), so they cannot drift apart.
local function erased(bytes: string?, wanted: string): boolean
  return bytes ~= nil and bytes:find(wanted, 1, true) == nil
end

--- The `imports` rows of `db`, in the table's order, each with whether
--- Teal erased its require: the importer is a module or main whose
--- bytecode (`code`, [`module_code`]) holds no occurrence of the required
--- name. [`value_edges`] keeps the rows not erased and
--- [`test_key.type_only_imports`] the erased ones, so the two cannot
--- drift apart.
local function import_edges(db: Sqlite.Handle, code: {string:string}): {Edge}?, string
  local rows, rows_trouble = db:rows("SELECT path, requires FROM imports")
  if rows == nil then return nil, tostring(rows_trouble) end
  local edges: mut {Edge} = {}
  for index, row in ipairs(rows) do
    local bytes = code[row:text(1)]
    edges[index] = { path = row:text(1), requires = row:text(2),
      erased = erased(bytes, row:text(2)) }
  end
  return edges, ""
end

--- The `imports` rows of `db` a module makes by value, by importer, given
--- its modules' bytecode (`code`, [`module_code`]): an edge is kept unless
--- the importer's bytecode lacks the name it requires as a string
--- constant. Teal erases a `local type` require,
--- and what the imported type does at run time -- an `is` against a
--- record's `where`, an enum's test -- is compiled into the importer's
--- bytecode, which the harness's digests hold. Any other spelling of a
--- require (`require"x"`, one split across lines, one inside a
--- function) leaves the name in the bytecode, and so does a name that
--- is only a string there: the test errs toward following an edge.
local function value_edges(db: Sqlite.Handle, code: {string:string}): {string:{string}}?, string
  local edges, trouble = import_edges(db, code)
  if edges == nil then return nil, trouble end
  local out: mut {string:mut {string}} = {}
  for _, edge in ipairs(edges) do
    if not edge.erased then
      local list = out[edge.path] or {}
      out[edge.path] = list
      table.insert(list, edge.requires)
    end
  end
  return out, ""
end

--- [`value_edges`] of `db`, over its own modules' bytecode.
function test_key.value_imports(db: Sqlite.Handle): {string:{string}}?, string
  local code, trouble = module_code(db)
  if code == nil then return nil, trouble end
  return value_edges(db, code)
end

--- The `imports` rows of `db` a module makes by type alone, as sets by
--- importer: the complement of [`test_key.value_imports`], and no other
--- rows. A test's closure leaves these edges out
--- ([`internal.build.test_inputs`]'s `closure`): an importer that requires a
--- module only to name its types runs without loading it, so an edit to
--- it that leaves the importer's bytecode as it was moves no key, and a
--- test importing the importer is not run again for it.
function test_key.type_only_imports(db: Sqlite.Handle): {string:{string:boolean}}?, string
  local code, code_trouble = module_code(db)
  if code == nil then return nil, code_trouble end
  local edges, trouble = import_edges(db, code)
  if edges == nil then return nil, trouble end
  local out: mut {string:mut {string:boolean}} = {}
  for _, edge in ipairs(edges) do
    if edge.erased then
      local set = out[edge.path] or {}
      out[edge.path] = set
      set[edge.requires] = true
    end
  end
  return out, ""
end

--- The modules each declaration of `db` requires -- a `local type` require of a module of the tree, as
--- internal/cosmic/hash.d.tl's of cosmic.failure -- directly or through the declarations it requires, sorted, by
--- declaration: what the checker types the declaration by, which a test closure that holds it holds
--- ([`test_inputs.modules`]'s `declared_modules`). A declaration that requires none has no entry.
function test_key.declaration_modules(db: Sqlite.Handle): {string:{string}}?, string
  local rows, trouble = db:rows("SELECT path, CAST(inflate(source) AS TEXT) FROM decls")
  if rows == nil then return nil, tostring(trouble) end
  local sources: mut {string:string} = {}
  for _, row in ipairs(rows) do
    sources[row:text(1)] = row:text(2)
  end
  return test_key.modules_of_declarations(sources), ""
end

--- [`test_key.declaration_modules`], of the declarations whose text `sources` holds by import path.
function test_key.modules_of_declarations(sources: {string:string}): {string:{string}}
  local requires: mut {string:{string}} = {}
  for name, source in pairs(sources) do
    -- A comment that spells a require names no module the declaration needs.
    requires[name] = closure_store.required_by((source:gsub("%-%-[^\n]*", "")))
  end
  local out: mut {string:{string}} = {}
  for name in pairs(requires) do
    local seen: mut {string:boolean} = {}
    local modules: mut {string} = {}
    local stack: mut {string} = { name }
    while #stack > 0 do
      local here = assert(table.remove(stack))
      if seen[here] ~= true then
        seen[here] = true
        for _, required in ipairs(requires[here] or {}) do
          if requires[required] ~= nil then
            stack[#stack + 1] = required
          elseif seen[required] ~= true then
            seen[required] = true
            modules[#modules + 1] = required
          end
        end
      end
    end
    if #modules > 0 then
      table.sort(modules)
      out[name] = modules
    end
  end
  return out
end

--- What a closure follows of the projection beyond its modules' requires.
local record Edges
  --- [`test_key.type_only_imports`]
  type_only: {string:{string:boolean}}
  --- [`test_key.declaration_modules`]
  declared_modules: {string:{string}}
end

--- The [`Edges`] of the projection at `path`.
local function projection_edges(path: string): Edges?, string
  local opened, trouble = Sqlite.open(path)
  if opened == nil then return nil, tostring(trouble) end
  local db: Sqlite.Handle = opened
  local found, found_trouble = test_key.type_only_imports(db)
  local declared, declared_trouble = test_key.declaration_modules(db)
  local _, _ = db:close()
  if found == nil then return nil, found_trouble end
  if declared == nil then return nil, declared_trouble end
  return { type_only = found, declared_modules = declared }, ""
end

--- The names `key_roots` and `key_own` hold ([`closure_of`]), over the
--- requires each module makes by value (`by_value`, which returns them as
--- [`test_key.value_imports`] does).
local function key_code(by_value: function(string): {string}): {string}
  return closure_of(key_roots, key_own, by_value)
end

--- The names `store_writer` holds, with what they require ([`closure_of`]).
local function store_code(imports: {string:{string}}): {string}
  return closure_of(store_writer, {}, function(name: string): {string}
    return imports[name] or {}
  end)
end

--- The hash of `bytecode`, the module `name`'s, stripped of its debug
--- information ([`lua_tail.stripped`]), so what is hashed is what the
--- core runs. Nil and why where the chunk does not load.
local function stripped_digest(bytecode: string, name: string): string?, string
  local stripped, why = lua_tail.stripped(bytecode, name)
  if stripped == nil then return nil, why end
  return hex_sha256(stripped), ""
end

--- The modules the harness runs ([`Harness`]'s `runs`): what every worker
--- loads and `harness_own`.
local function harness_runs(): {string}
  local runs: mut {string} = {}
  for _, list in ipairs({ worker.loads, harness_own }) do
    for _, name in ipairs(list) do
      runs[#runs + 1] = name
    end
  end
  return runs
end

--- The digests of the test harness's modules and that of the code that
--- writes a closure store ([`Harness`]), over the modules `db` holds, by
--- their `modules` and `imports` rows. `db` is the running binary's
--- database ([`binary_harness`], which fills in `carried`), or the
--- projection, o/cosmic.db, which internal/build/harness_epoch_test.tl reads.
---
--- Each module of the harness is held by its name and the hash of its
--- bytecode stripped of debug information -- line numbers, local and
--- upvalue names -- a digest to each (`modules`), and all of them by
--- one (`digest`). That covers what a worker loads, `harness_own`,
--- `harness_alone` and [`key_code`], but not internal.build.harness_epoch, which
--- every key holds beside it. A comment, a blank line or a moved line
--- changes none of it; a constant, an instruction or a function's shape
--- does. Each digest is the same wherever the tree is, and a compiler
--- that makes other bytecode of the same source moves it as an edit
--- does. The salt holds each module of the store's writer by its
--- source and its whole bytecode ([`store_code`]), as the store's bytes
--- follow from both. Nil and why where a module either names is none
--- `db` carries, or whose bytecode does not load, which the digests or
--- the salt would otherwise leave out unnoticed.
function test_key.harness(db: Sqlite.Handle): Harness?, string
  local modules, trouble = db:rows(
    "SELECT path, source_hash FROM modules WHERE kind IN ('module', 'main')")
  if modules == nil then return nil, tostring(trouble) end
  -- The bytecode of a module, read when first asked for: the digests
  -- read the harness's modules alone, a fifth of what the binary carries,
  -- and every run pays for each one read before its first test.
  local code: mut {string:string} = {}
  local asked: mut {string:boolean} = {}
  local code_trouble = ""
  local function code_of(name: string): string?
    if asked[name] ~= true then
      asked[name] = true
      local rows, rows_trouble = db:rows("SELECT chunk(bytecode) FROM modules " ..
          "WHERE path = ?1 AND kind IN ('module', 'main') AND bytecode IS NOT NULL", { { text = name } })
      if rows == nil then
        code_trouble = tostring(rows_trouble)
      else
        local row = rows[1]
        if row ~= nil then code[name] = row:blob(1) end
      end
    end
    return code[name]
  end
  local imported, imports_trouble = db:rows("SELECT path, requires FROM imports")
  if imported == nil then return nil, tostring(imports_trouble) end
  local sources: mut {string:string} = {}
  local carried: mut {string:boolean} = {}
  for _, row in ipairs(modules) do
    sources[row:text(1)] = row:bytes(2)
    carried[row:text(1)] = true
  end
  local imports: mut {string:mut {string}} = {}
  for _, row in ipairs(imported) do
    local list = imports[row:text(1)] or {}
    imports[row:text(1)] = list
    local second = row:text(2)
    list[#list + 1] = second
  end
  local names: mut {string} = {}
  local runs = harness_runs()
  local function by_value(name: string): {string}
    local bytes = code_of(name)
    local kept: mut {string} = {}
    for _, wanted in ipairs(imports[name] or {}) do
      if not erased(bytes, wanted) then kept[#kept + 1] = wanted end
    end
    return kept
  end
  local key_names = key_code(by_value)
  if code_trouble ~= "" then return nil, code_trouble end
  for _, list in ipairs({ worker.loads, harness_own, harness_alone, key_names }) do
    for _, name in ipairs(list) do
      if sources[name] == nil then
        return nil, name .. ", which a worker runs or which makes or reads a key, " ..
          "is no module the binary carries"
      end
      if name ~= epoch_module then names[#names + 1] = name end
    end
  end
  local stripped: mut {string:string} = {}
  for _, name in ipairs(names) do
    local digest, why = stripped_digest(code_of(name) or "", name)
    if code_trouble ~= "" then return nil, code_trouble end
    if digest == nil then return nil, why end
    stripped[name] = digest
  end
  local each: mut {string:string} = {}
  for _, name in ipairs(names) do
    each[name] = declared_key.harness({ name }, stripped)
  end
  local salted = store_code(imports)
  local compiled: mut {string:string} = {}
  for _, name in ipairs(salted) do
    local source = sources[name]
    if source == nil then
      return nil, name .. ", which writes a closure store, is no module the binary carries"
    end
    local bytes = code_of(name)
    if code_trouble ~= "" then return nil, code_trouble end
    compiled[name] = source .. " " .. (if bytes ~= nil then hex_sha256(bytes) else "" end)
  end
  return { modules = each, digest = declared_key.harness(names, stripped), names = names, runs = runs,
    store_salt = declared_key.harness(salted, compiled), carried = carried }, ""
end

--- The harness the stamp `spelled` spells ([`internal.build.stamps`]: the digest,
--- the stores' salt, then a line of each module's name and digest), which
--- the build that wrote `binary` worked out as [`test_key.harness`] does.
--- Only the names of the modules `binary` carries are read of it. Nil and
--- why for a text of another shape.
local function stamped_harness(binary: Sqlite.Handle, spelled: string): Harness?, string
  local lines: mut {string} = {}
  for line in spelled:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  local digest, salt = lines[1], lines[2]
  if digest == nil or salt == nil then
    return nil, "the binary's stamp of its harness names no digest"
  end
  local names: mut {string} = {}
  local each: mut {string:string} = {}
  for i = 3, #lines do
    local name, module_digest = (lines[i] or ""):match("^([^\t]+)\t(%x+)$")
    if name == nil or module_digest == nil then
      return nil, "the binary's stamp of its harness holds a line that names no module"
    end
    names[#names + 1] = name
    each[name] = module_digest
  end
  local modules, trouble = binary:rows(
    "SELECT path FROM modules WHERE kind IN ('module', 'main')")
  if modules == nil then return nil, tostring(trouble) end
  local carried: mut {string:boolean} = {}
  for _, row in ipairs(modules) do
    carried[row:text(1)] = true
  end
  return { modules = each, digest = digest, names = names, runs = harness_runs(), store_salt = salt,
    carried = carried }, ""
end

--- What of the running binary a run holds of the code a worker runs
--- ([`Harness`]), searched alone so no attached database stands in for
--- it. What a worker runs is what every worker loads ([`worker.loads`]),
--- which [`worker.judge`] holds each worker to, and `harness_own`; no
--- `imports` closure of it is walked, which would follow the requires
--- a worker never runs: Teal erases a `local type` one, and what an
--- imported type does at run time (an `is` against a record's `where`,
--- an enum's test) is compiled into the importer's bytecode. None of it
--- is keyed by what it is: the epoch stands for it
--- (internal/build/harness_epoch.tl).
function test_key.binary_harness(): Harness?, string
  local looked: Looked<Harness> = { trouble = "the running binary has no database" }
  Store.alone(function()
    local databases = Store.databases()
    local binary = databases[#databases]
    if binary == nil then return end
    local stamped = Stamp.read("stamp_harness")
    if stamped ~= nil then looked.value, looked.trouble = stamped_harness(binary, stamped) end
    -- A stamp of a shape this code does not read is worked out again.
    if looked.value == nil then looked.value, looked.trouble = test_key.harness(binary) end
  end)
  local harness = looked.value
  if harness == nil then return nil, looked.trouble end
  return harness, ""
end

--- The harness's epoch every key holds (internal/build/harness_epoch.tl), or
--- the one COSMIC_TEST_HARNESS_EPOCH names in its place, for a test
--- alone, which stands in for a bump without a binary of its own
--- (internal/build/sandboxed_verdicts_test.tl): letters, digits and dashes, as
--- the file's is, so the census and key-parts lines, which say it
--- as one word, stay parseable. Nil and why for another.
function test_key.epoch_of(): string?, string
  local named = Env.read("COSMIC_TEST_HARNESS_EPOCH") or ""
  if named == "" then return harness_epoch.epoch, "" end
  if not named:match("^[%w%-]+$") then
    return nil, string.format("COSMIC_TEST_HARNESS_EPOCH is %q, not letters, digits and " ..
        "dashes, as internal/build/harness_epoch.tl's `epoch` is", named)
  end
  return named, ""
end

--- The seconds each test of `m` may run: the run's limit (`rec.timeout_ns`,
--- from `--timeout` or COSMIC_TEST_TIMEOUT), or the `timeout` the module's
--- policy declares where that is longer, times the host's slowdown
--- (`rec.slowdown`, COSMIC_TEST_SLOWDOWN). A declared limit only lengthens:
--- a module that names fewer seconds than the run gives is held to the
--- run's. The key holds this limit, not the run's: a pass reached under a
--- longer limit does not stand for a shorter one, and a module that declared
--- a longer limit keeps its verdicts while the run's own stays below it.
--- A module whose tests start this program (`tool` or `lua`) is given
--- [`test_key.starts_program_ns`] at least: each start pays the program's
--- startup, and a run of several of them on a loaded runner passed the
--- run's 10 s while the same test took 2 s alone.
--- The limits are a test's on the reference host, a four-core x86-64
--- one; a slower host (CI's macOS and linux-aarch64 legs, ci.orchestration's
--- `slowdowns`) multiplies them all, a declared limit too, so a test that
--- takes 2 s here is not ended at 10 s there, and every limit
--- still says the test's cost on one host. A `cosmic test` a test starts
--- is not given it ([`Test.environment`] passes no COSMIC_TEST_SLOWDOWN):
--- a test that runs one names the limits it holds that run to.
local function timeout_ns_of(rec: Recording, m: Module): integer
  local inputs = m.inputs
  local own = if inputs ~= nil then inputs.timeout else nil end
  local base = rec.timeout_ns
  if own ~= nil and Clock.seconds(own) > base then base = Clock.seconds(own) end
  if inputs ~= nil and (inputs.tool == true or inputs.lua == true) and base < test_key.starts_program_ns then
    base = test_key.starts_program_ns
  end
  return base * rec.slowdown
end

--- What every key holds of the harness's code and epoch, as one part: the
--- epoch ([`test_key.epoch_of`]) and the first 16 hex digits of the
--- harness's `digest` ([`Harness`]). It moves with either, and not with
--- an edit to the harness that leaves its stripped bytecode as it was.
function test_key.harness_part(epoch: string, digest: string): string
  return epoch .. "+" .. digest:sub(1, 16)
end

--- The word the census and key-parts lines say a key's harness parts
--- as (`cosmic test --census`): its epoch and the workers' timeout, one
--- word, which ci/report.tl compares whole, so a bump says
--- a moved harness.
function test_key.harness_word(epoch: string, timeout_ns: integer): string
  return string.format("e%s-t%d", epoch, timeout_ns)
end

--- The environment the workers of `m`'s tests are given, which a
--- variable they read is keyed by: what a sandbox gives one
--- ([`test_sandbox.environment`]), TMPDIR its scratch directory; one
--- unsandboxed has the runner's PATH, the sandbox's fixed HOME unless it
--- declares a host cache, and the host's cores cache in place of the
--- sandbox's own
--- ([`test_sandbox.unenforced_view`]), as it is given.
local function view_of(rec: Recording, m: Module): {string:string} -- checked: not_assigned
  local view = rec.views[m.path]
  if view == nil then
    local effective = rec.effective[m.path]
    view = if rec.sandbox then test_sandbox.environment(worker_view(), effective) else -- checked: nil_not_allowed
      test_sandbox.unenforced_view(worker_view(), effective) end -- checked: nil_not_allowed
    rec.views[m.path] = view
  end
  return view
end

--- Where the tree is, for a `host` path that must not be it, beneath
--- it or above it ([`test_inputs.resolved`]): its path and where that
--- resolves.
local function tree_roots(rec: Recording): {string}
  return { rec.root, confine.resolution(rec.root) }
end

--- Why `m`'s `host` paths cannot all be given to its workers
--- ([`test_inputs.resolved`]): "" where they can. Every test of such a
--- module fails before its worker starts, sandboxed or not.
local function unresolved(rec: Recording, m: Module): string
  local effective = if rec.effective ~= nil then rec.effective[m.path] else nil end -- checked: compare_disjoint
  if effective ~= nil then return effective.unresolved or "" end
  local inputs = m.inputs
  for _, declared in ipairs(if inputs ~= nil then inputs.host else {} end) do -- checked: literal_needs_type
    local path, trouble = test_inputs.resolved(declared, tree_roots(rec))
    if path == nil then return trouble end
  end
  return ""
end

--- Where the host caches `m` declares are ([`internal.build.caches`]), as every
--- worker's environment locates them: what its test may read and write
--- that no key holds.
local function caches_of(rec: Recording, m: Module): {string}
  local found = rec.caches[m.path]
  if found == nil then
    local declared = m.inputs
    found = if declared ~= nil then host_caches.all(declared.caches, rec.root, worker_view()) else {} end
    rec.caches[m.path] = found
  end
  return found
end

--- Stops using the shared verdicts for the rest of the run, saying why
--- once: a cache that cannot be read -- corrupt, or another format's --
--- costs the run nothing but what it would have saved.
local function drop_shared(rec: Recording, trouble: string)
  local shared = rec.shared
  if shared == nil then return end
  local path = shared.path
  shared_verdicts.close(shared)
  rec.shared = nil
  log:complain("test: shared verdicts: " .. path .. ": " .. trouble .. shared_sqlite.mend(path, trouble) ..
      "; running without them")
end

--- The program running the tests, which `tool` declares, found the first
--- time a key or a hold needs it.
local function tool_of(rec: Recording): {string}
  local tool = rec.tool
  if tool == nil then
    tool = confine.itself()
    rec.tool = tool
  end
  return tool
end

--- The digests of the tree's files the run keys by, which
--- the runner's `gather_key_inputs` takes before any test is keyed.
function test_key.digests_of(rec: Recording): declared_key.Digests
  return (assert(rec.digests, "test: no key is made before the inputs of the keys are gathered"))
end
local digests_of = test_key.digests_of

--- The projection the closure stores are derived from, which the run
--- sets before it keys any test ([`Recording.projection`]).
local function projection_of(rec: Recording): string
  return (assert(rec.projection, "test: no store is made before the run has its projection"))
end

--- Counts the time since `started` as spent keying ([`declared_key.Digests`]'s
--- `spent_ns`).
local function charge_keying(rec: Recording, started: integer)
  local digests = digests_of(rec)
  digests.spent_ns = digests.spent_ns + (Clock.monotonic_ns() - started)
end

--- Whether a sandboxed worker of `m`'s tests can be kept from running
--- this program where its module does not declare `tool`
--- ([`internal.build.test_hold`]): not where it may write a directory
--- the program is in ([`test_sandbox.forbiddable`]), since a core another
--- cosmic extracts there after the worker holds itself could not be
--- run. The cores a portable cosmic extracts, where the program's own
--- core is, are none of them: a worker that declares the `bootstrap`
--- cache has cores of its own ([`test_sandbox.cache_writes`]). Such a
--- worker is keyed as if it declared `tool` instead.
local function can_forbid(rec: Recording, m: Module): boolean
  local found = rec.forbiddable[m.path]
  if found ~= nil then return found end
  found = test_sandbox.forbiddable(test_sandbox.cache_writes(rec.effective[m.path], -- checked: index_may_be_nil
    worker_view()), tool_of(rec))
  rec.forbiddable[m.path] = found
  return found
end

--- Whether a worker of `m`'s tests runs on a sealed database of its
--- closure ([`sealed_for`]): the program's core on that database
--- (`core --database`) with nothing of the program's file, so what the
--- worker and every process it starts reads of the program is what its
--- key holds -- its closure's store and the modules every worker loads. It
--- is so wherever the worker is given a closure's store and runs
--- not this program (`tool`), and this program is a portable artifact
--- whose database and core there are to take; a worker that confines
--- processes in roots of its own (`nests`) is sealed too, its policy
--- carrying `nest` beside the `database`. Its key holds the
--- core in place of the launcher ([`declared_of`]), which no such worker
--- runs. Every other worker runs the program. It is given the closure's
--- store all the same, ahead of the tool's own database, so a row the store
--- withholds (`image_hash` from a closure that reads none) is refused there
--- too: [`Store.meta`] checks the store's marker before it looks the row up.
function test_key.seals(rec: Recording, m: Module): boolean
  local effective = rec.effective[m.path]
  if rec.launcher == nil or rec.stores == nil or rec.stores[m.path] == nil or -- checked: compare_disjoint
      effective == nil or effective.store or effective.tool then
    return false
  end
  local launched, _ = Proc.relaunch()
  return launched ~= nil and launched.argv[2] == "--artifact" and launched.argv[3] ~= nil
end
local seals = test_key.seals

--- How a sandboxed worker of `m`'s tests stands to running this
--- program: "declared" where its module declares `tool`; "sealed" where
--- it declares `lua` or `nests` and runs on a sealed database of its
--- closure ([`sealed_for`]), which it may run the core on but which holds no
--- more of the program than its closure and the library, which its key holds;
--- "forbidden" where it is kept from running it ([`can_forbid`]), and
--- "allowed" where it is not -- its module declares `nests` or `lua` and
--- runs the program whole, or it cannot be -- which its key holds as if
--- its module declared `tool` ([`Spec.runs_tool`]). Its key and its command
--- line ([`hold_of`]) both take it from here.
local enum ToolUse
  "declared"
  "sealed"
  "forbidden"
  "allowed"
end

local function tool_use(rec: Recording, m: Module): ToolUse
  local effective = rec.effective[m.path]
  if effective.tool then return "declared" end -- checked: nil_not_allowed
  if effective.lua == true or effective.nests == true then -- checked: nil_not_allowed*2
    return if seals(rec, m) then "sealed" else "allowed" end
  end
  return if can_forbid(rec, m) then "forbidden" else "allowed" end
end

--- How a worker of `m`'s tests is held by a Landlock ruleset
--- ([`worker.Hold`]): not at all unsandboxed, nor where its module declares
--- `nests`, which lets its tests confine a process in a root of its own;
--- to running anything but this program where it may not run it
--- ([`tool_use`]); and otherwise to running anything, which holds it to
--- making no root of its own, since the kernel refuses every mount under
--- a ruleset: its policy's start puts that one up.
local function hold_of(rec: Recording, m: Module): worker.Hold
  if not rec.sandbox or rec.effective[m.path].nests == true then return "none" end -- checked: nil_not_allowed
  return if tool_use(rec, m) == "forbidden" then "forbid" else "mounts" end
end

--- Whether a worker of `m`'s tests can read the compiler's identity,
--- which it reads from the running tool ([`declared_key.reads_compiler`]):
--- not one given the whole projection, which carries its own and is
--- keyed by its contents; nor one whose closure holds a reader only by
--- what `lua` adds to it ([`test_inputs.compiler_sought`]).
local function reads_compiler(rec: Recording, m: Module): boolean
  if rec.stores[m.path] == nil then return false end
  return declared_key.reads_compiler(test_inputs.compiler_sought(rec.closures[m.path] or {},
    rec.effective[m.path].lua)) -- checked: nil_not_allowed
end

--- Whether a worker of `m`'s tests is given the digest of the core's inputs
--- and the compiler's seed files (`image_hash`), which its closure store
--- holds exactly where its closure holds a reader of it
--- ([`internal.build.key_parts`]'s `meta_readers`): else it finds no such row, in the
--- store or in its sealed database. Unlike the compiler's identity, the
--- closure is searched whole, what `lua` adds to it included: a child
--- can reach [`cosmic.store`] and ask.
local function reads_image(rec: Recording, m: Module): boolean
  return key_parts.reads_meta(rec.closures[m.path] or {}, "image_hash")
end

--- What a worker loads of each module `db`, a program's database, holds, for the
--- digest of those a tree lacks ([`library_digest`]): its path, source
--- hash, bytecode, the edges the checker follows from it (`decl_imports`)
--- and its stub, in order of path; then each declaration it holds, by its
--- source. Nil and why where `db` cannot be read.
function test_key.extras_rows(db: Sqlite.Handle): {{string}}?, string
  local query = "SELECT path, lower(hex(source_hash)), lower(hex(sha256(chunk(bytecode)))), " ..
    "coalesce((SELECT group_concat(requires, ' ' ORDER BY requires) FROM decl_imports d " ..
    "WHERE d.path = modules.path), '')"
  -- With its stub ([`base_fill`] carries it), where the program has
  -- them: a program from before `stubs` has no such table to read.
  local rows, _ = db:rows(query ..
      ", coalesce((SELECT lower(hex(sha256(source))) FROM stubs s WHERE s.path = modules.path), '') " ..
      "FROM modules ORDER BY path")
  if rows == nil then
    local plain, trouble = db:rows(query .. " FROM modules ORDER BY path")
    if plain == nil then return nil, tostring(trouble) end
    rows = plain
  end
  local out: mut {{string}} = {}
  for i, row in ipairs(rows) do
    out[i] = row:texts()
  end
  local declarations, trouble = db:rows(
    "SELECT path, 'declaration', lower(hex(sha256(source))) FROM decls ORDER BY path")
  if declarations == nil then return nil, tostring(trouble) end
  for _, row in ipairs(declarations) do
    out[#out + 1] = row:texts()
  end
  return out, ""
end

--- The rows the binary's stamp `spelled` spells ([`internal.build.stamps`]): a line
--- of each, its values between tabs.
local function stamped_extras(spelled: string): {{string}}
  local out: mut {{string}} = {}
  for line in (spelled .. "\n"):gmatch("([^\n]*)\n") do
    local values: mut {string} = {}
    for value in (line .. "\t"):gmatch("([^\t]*)\t") do
      values[#values + 1] = value
    end
    out[#out + 1] = values
  end
  return out
end

-- TODO: hold the program's own docs, catalog, examples, uses and links too. A worker of a project that is not sealed
-- ([`test_key.seals`]) reads them from the program ([`cosmic.doc`]), and its key holds none of them unless it holds the
-- whole program, as one that declares `tool` or is allowed the program does: a release that edits a guide alone leaves
-- standing the verdict of a test that read it. In cosmic's own tree they move with every edit, so the fix is to hold
-- the parts each worker tells it read ([`declared_key.program_parts`]). It waits on nothing.

--- The digest of what the program's own database carries that the tree lacks -- the standard library, in a project's
--- tree -- by the rows [`test_key.extras_rows`] returns: its modules, which a worker loads from the program or from its
--- sealed database ([`base_fill`]), and, unless the worker is `sealed`, its declarations, which a sealed database holds
--- none of but the closure's. Every key holds it ([`declared_of`]). Worked out once a run needs it, from the program's
--- own database, which sealing nothing reads, or from the rows the build that wrote it kept
--- ([`internal.build.stamps`]). Nil and why where they cannot be read.
local function library_digest(rec: Recording, sealed: boolean): string?, string
  local known = rec.library
  if known == nil then
    local databases = Store.databases()
    local stamped = Stamp.read("stamp_extras")
    local rows: {{string}}? = nil
    local trouble = "the program carries no database"
    if stamped ~= nil then
      rows = stamped_extras(stamped)
    else
      local binary = databases[#databases]
      if binary ~= nil then
        local held: {{string}}? = nil
        local _ = artifact.copied(function(): boolean
          local read, read_trouble = test_key.extras_rows(binary)
          held, trouble = read, read_trouble
          return read ~= nil
        end)
        rows = held
      end
    end
    if rows == nil then return nil, "the modules the program carries: " .. trouble end
    local in_tree: mut {string:boolean} = {}
    for _, name in ipairs(rec.tree_names) do
      in_tree[name] = true
    end
    local declared = rec.tree_declarations or {}
    local modules: mut {string} = {}
    local declarations: mut {string} = {}
    -- Told to a test that started this run as a read of none: the rows only name in this run's keys what its workers
    -- are given, each of which tells the modules it reads itself ([`artifact.copied`]).
    for _, row in ipairs(rows) do
      local name = row[1] or ""
      if row[2] == "declaration" then
        if declared[name] == nil then declarations[#declarations + 1] = table.concat(row, "\0") end
      elseif in_tree[name] ~= true then
        modules[#modules + 1] = table.concat(row, "\0")
      end
    end
    known = { modules = hex_sha256(table.concat(modules, "\n")),
      declarations = hex_sha256(table.concat(declarations, "\n")) }
    rec.library = known
  end
  return known.modules .. (if sealed then "" else " " .. known.declarations end), ""
end

--- The digest of the store `m`'s workers are given, which its key holds
--- (defined with the stores, below).
local store_digest: function(rec: Recording, m: Module): string?, string

--- The program a test that runs this program runs
--- ([`Recording.program`]), worked out the first time a key holds it.
--- Digesting the program reads every row its database carries, some
--- 0.2 s, which a run none of whose tests runs it need not spend.
function test_key.program_of(rec: Recording): string
  local program = rec.program
  if program == nil then
    program = declared_key.program_identity(digests_of(rec), tool_of(rec))
    rec.program = program
    -- Now the seed a worker hands on can hold the program's identity too.
    -- The launcher is keyed at Proc.executable(), the program at the
    -- path confine.itself() grants, which may be its real path.
    local executable, _ = Proc.executable()
    if rec.launcher_seed ~= nil and executable ~= nil then
      rec.launcher_seed = declared_key.launcher_seed(digests_of(rec), executable, tool_of(rec)[1])
    end
  end
  return program
end
local program_of = test_key.program_of

--- A sandboxed test's key, over its declared inputs as they are now
--- ([`internal.build.declared_key`]): nil for one that reads a link out of the
--- tree, which no key holds, or where a digest of what it holds cannot be
--- made, said once in `rec.unkeyed`.
---
--- A key holds a file of the tree by its contents, and none of what a
--- stat says of it but what its declared inputs' digests do, so a
--- verdict one checkout reached stands in another of the same content.
--- The rule that makes that sound: a test must not depend on the times,
--- inode, device, link count or owner of a file it did not make. One
--- that needs them makes its own files in its temporary directory and
--- sets them -- `utimensat` for the times, a fresh file for a new inode
--- -- so they are the same in every checkout. A sandboxed worker holds
--- its tree to the rule for the times and inodes ([`sys.hold_tree_times`],
--- [`internal.build.test_worker`]): `stat`, `lstat`, `fstat` and `fstatat` of a
--- file of the tree read the same in every checkout, a file reached at
--- two places as one. What else a stat says (device, link count, owner)
--- it does not hold, nor `statfs`, nor what a process the test starts
--- reads. The hold is by place: the tree it holds is read-only to the
--- worker, so no file written there takes an older one's times.
local function declared_of(rec: Recording, m: Module, id: string, host?: string, -- checked: not_assigned
                           program?: string): string?
  local effective = assert(rec.effective[m.path])
  local runs_tool = tool_use(rec, m) == "allowed"
  local store, store_trouble = store_digest(rec, m)
  if store == nil and store_trouble ~= "" then
    rec.unkeyed[m.path] = store_trouble
    return nil
  end
  local sealed = seals(rec, m)
  local library, library_trouble = library_digest(rec, sealed)
  if library == nil then
    rec.unkeyed[m.path] = library_trouble
    return nil
  end
  local key, why = declared_key.compute(digests_of(rec), {
    id = id, group = m.path, runtime = rec.runtime,
    -- The pure store holds all of the closure a test can observe, and `closure_store` below holds its bytes; the
    -- graph's key is over the closure's sources, which a comment moves. Its address is no part of the key, as no
    -- store's is: it holds the writer's salt, which a store of the same bytes does not.
    module_key = if effective.pure == true then "pure" else assert(m.graph_key) end,
    compiler = (if reads_compiler(rec, m) then rec.compiler else nil end) or "",
    host = host or rec.host, -- checked: nil_not_allowed
    cpu = if effective.cpu_features == true then rec.cpu else nil end,
    system = rec.system,
    epoch = rec.epoch, timeout_ns = timeout_ns_of(rec, m),
    -- Held only where the key holds the program ([`declared_key.compute`]).
    program = if effective.tool or runs_tool then (program or program_of(rec)) else nil end,
    launcher = if sealed then assert(rec.core) else rec.launcher end, library = library,
    declaration = test_inputs.canonical(m.inputs), effective = effective,
    requires = rec.answered[m.path],
    environment = view_of(rec, m), runs_tool = runs_tool, program_rest = program ~= nil,
    closure_store = store,
    checks = rec.checks_part,
    projection_file = (if rec.checks_part ~= nil then assert(rec.projection):match("[^/]*$") else nil end),
    -- Unsandboxed, its worker sees the tree where it is (`launch`).
    tree = if not rec.sandbox then rec.root else nil end,
  })
  if key == nil then rec.unkeyed[m.path] = why end
  return key
end

-- What a run does with its tests that run the program ([`Recording.observed`]). A test that runs the program is
-- keyed by all it carries, so an edit to any module would run every such test again; most read a few of its
-- modules, and few its docs, its index of uses or its catalog, where an edit moves the lines of all after it.
-- Each process of the program tells what it read of them (core/store.c's `cosmic_store_write_observed`),
-- each test's worker gathers it ([`worker.Report`]'s `child_loads`), and here a passing test's reads are kept under
-- its key with what a process tells by name left out ([`declared_key.program_parts`]). A later run that would run the
-- test stands it on that pass where the modules it read are as they were, and keeps the verdict under its whole key.
-- A run that shares verdicts ([`shared_verdicts`]) shares what they read with them, so a checkout with no record of
-- its own, as each of CI's is, stands on another's. Under COSMIC_TEST_OBSERVED=0 none does: the run says only what
-- would have stood.
-- A run that a test started takes no account of reads until some are kept ([`observes`]): it runs a fixture's tests,
-- most of them once, and the program's parts would cost it more than they save.
-- None stands where o/bin holds any other program, which its key would hold by its rest alone.
-- A process that cannot tell what it read (core/coverage.c) is a read of every module: another program (`sh`, `git`),
-- one killed, one its sandbox keeps from the directory of the reports.
--
-- TODO: carry the parts in the launcher's seed ([`declared_key.launcher_seed`]), as the program's identity is, so that a
-- run a test starts digests none and every run can take account of reads. It waits on nothing.

--- How long a row of `observed_passes` is kept: two weeks.
local observed_kept_ns <const> = 14 * 24 * 3600 * 1000000000

--- Whether o/bin holds nothing but the program at `path`, or is not there: a key that holds only what a test read
--- of the program's modules holds each of o/bin's programs so, though only `path`'s modules are told by name.
local function bin_holds_alone(rec: Recording, path: string): boolean
  local bin = digests_of(rec).output .. "/bin"
  local there, _ = sys.lstat(bin)
  if there == nil then return true end
  local names, _ = Fs.list(bin)
  if names == nil or #names > 1 then return false end
  if #names == 0 then return true end
  local held, _ = sys.stat(bin .. "/" .. names[1])
  local running, _ = sys.stat(path)
  return held ~= nil and running ~= nil and held.kind == "file" and held.dev == running.dev and
    held.ino == running.ino
end

--- The program's parts ([`declared_key.program_parts`]), worked out once a run; nil where it cannot be.
local function parts_of(rec: Recording): declared_key.ProgramParts?
  if rec.program_parts_tried ~= true then
    rec.program_parts_tried = true
    local path = tool_of(rec)[1]
    if path ~= nil and bin_holds_alone(rec, path) then
      local parts, _ = declared_key.program_parts(digests_of(rec), path)
      rec.program_parts = parts
    end
  end
  return rec.program_parts
end

--- This run's [`State.Observed`], with what earlier runs kept, read once.
local function observed_of(rec: Recording): State.Observed
  local held = rec.observed
  if held ~= nil then return held end
  local _, _ = rec.records:run("DELETE FROM observed_passes WHERE run_at_ns < ?1",
    { { integer = rec.run_at_ns - observed_kept_ns } })
  local known: mut {string:State.ObservedPass} = {}
  -- One whose row of hits is gone credits none, and would leave what only its test reaches told as unreached: no such
  -- pass is stood on. An older binary run in this checkout prunes those rows by the verdicts alone.
  local rows, trouble = rec.records:rows("SELECT rest_key, names, digest, run_at_ns, elapsed_ns FROM observed_passes o " ..
      "WHERE EXISTS (SELECT 1 FROM hits_by_test h WHERE h.ran_at_ns = o.run_at_ns AND h.test = o.test)")
  for _, row in ipairs(rows or {}) do
    known[row:text(1)] = { names = row:text(2), digest = row:text(3), run_at_ns = row:integer(4),
      elapsed_ns = row:integer(5) }
  end
  local stands = Env.read("COSMIC_TEST_OBSERVED") ~= "0"
  local made: State.Observed = { known = known, stands = stands, ran = 0, would = 0, told = 0, all = {}, names = 0,
    unkept = if rows == nil then tostring(trouble) else "" end }
  rec.observed = made
  return made
end

--- Whether the program's modules `names`, a line each, are as `digest` says they were.
local function unmoved(parts: declared_key.ProgramParts, names: string, digest: string): boolean
  local listed: mut {string} = {}
  for name in names:gmatch("[^\n]+") do
    listed[#listed + 1] = name
  end
  return declared_key.names_digest(parts, listed) == digest
end

--- The verdict a test of `rest_key` stands on in the shared verdicts, with what it read ([`shared_verdicts.Read`]),
--- where the modules it read when it passed there are as they were; else nil.
local function observed_shared(rec: Recording, parts: declared_key.ProgramParts,
                               rest_key: string): shared_verdicts.Found?, shared_verdicts.Read?
  local shared = rec.shared
  if shared == nil then return nil, nil end
  local read, trouble = shared_verdicts.read_of(shared, rest_key)
  if read == nil then
    if trouble ~= "" then drop_shared(rec, trouble) end
    return nil, nil
  end
  if not unmoved(parts, read.names, read.digest) then return nil, nil end
  local found, found_trouble = shared_verdicts.declared(shared, read.verdict)
  if found == nil then
    if found_trouble ~= "" then drop_shared(rec, found_trouble) end
    return nil, nil
  end
  return found, read
end

--- What [`observed_lookup`] found: a test's `rest_key`, and the pass it stands on, this checkout's (`own`) or one
--- the shared verdicts hold (`elsewhere`, with what it read).
local record Observed
  mut rest_key?: string
  mut own?: Verdict
  mut elsewhere?: shared_verdicts.Found
  mut read?: shared_verdicts.Read
end

--- Whether this run takes account of what its tests read of the program: every run but one given COSMIC_TEST_LAUNCHER,
--- as one a test starts is ([`launcher_env`]). That one does where COSMIC_TEST_OBSERVED is set, and where an earlier run
--- kept a test's reads, in this checkout or the shared verdicts, or it cannot be told: a failure must forget them
--- ([`observed_keep`]), or a later run stands on the pass before it. Worked out once a run.
local function observes(rec: Recording): boolean
  local observing = rec.observing
  if observing == nil then
    observing = Env.read("COSMIC_TEST_LAUNCHER") == nil or Env.read("COSMIC_TEST_OBSERVED") ~= nil
    if not observing then
      local kept, shared = observed_of(rec), rec.shared
      observing = next(kept.known) ~= nil or kept.unkept ~= "" or
        (shared ~= nil and shared_verdicts.holds_reads(shared))
    end
    rec.observing = observing
  end
  return observing
end

--- The key of a test `m`'s `id` that runs the program, with the program's modules left out: `parts` is the program's.
local function rest_key_of(rec: Recording, m: Module, id: string, parts: declared_key.ProgramParts): string?
  -- The program's other paths (a core it relaunches) whole, as its key holds them.
  return declared_of(rec, m, id, nil, declared_key.program_identity(digests_of(rec), tool_of(rec), parts.rest))
end

--- For a test `m`'s `id` that is to run: where it runs the program, its key with the program's modules left out,
--- counted, and the pass it stands on where the modules it read when it last passed are as they were, counted too:
--- the shared verdicts' only where the run `consult`s them and this checkout has none. No `rest_key` for a test
--- that does not run the program, or where the program has no parts.
local function observed_lookup(rec: Recording, m: Module, id: string, may_stand: boolean, consult: boolean): Observed
  local out: Observed = {}
  local effective = assert(rec.effective[m.path])
  if not effective.tool and tool_use(rec, m) ~= "allowed" then return out end
  -- A host cache keeps what another test's processes made, and what they read to make it: what this one's tell is then
  -- not all their outcome turns on. Every other worker has a HOME of its own.
  if #(effective.caches or {}) > 0 or not observes(rec) then return out end
  local parts = parts_of(rec)
  if parts == nil then return out end
  local rest_key = rest_key_of(rec, m, id, parts)
  out.rest_key = rest_key
  if rest_key == nil or not may_stand then return out end
  local observed = observed_of(rec)
  observed.ran = observed.ran + 1
  local was = observed.known[rest_key]
  if was ~= nil and unmoved(parts, was.names, was.digest) then
    out.own = { passed = true, run_at_ns = was.run_at_ns, elapsed_ns = was.elapsed_ns }
  elseif consult then
    out.elsewhere, out.read = observed_shared(rec, parts, rest_key)
  end
  if out.own == nil and out.elsewhere == nil then return out end
  observed.would = observed.would + 1
  if not observed.stands then out.own, out.elsewhere, out.read = nil, nil, nil end
  return out
end

--- Forgets what the tests of `rest_keys` read when each last passed, in this checkout's `records`.
function test_key.forget_reads(records: Sqlite.Handle, rest_keys: {string}): boolean, string
  for _, rest_key in ipairs(rest_keys) do
    local ok, trouble = records:run("DELETE FROM observed_passes WHERE rest_key = ?1", { text(rest_key) })
    if not ok then return false, tostring(trouble) end
  end
  return true, ""
end

--- Keeps what the test `id`, which ran the program, read, under its `rest_key`, where it `passed` as a verdict is kept;
--- and forgets what it read before where it read every module, failed, or told nothing.
local function observed_keep(rec: Recording, id: string, rest_key: string, key: string?, passed: boolean,
                             report: worker.Report?, elapsed_ns: integer)
  local observed = observed_of(rec)
  local loads = if report ~= nil then report.child_loads else nil end
  local parts = rec.program_parts
  local all = if loads ~= nil then loads.all else "" end
  if loads ~= nil and parts ~= nil and all == "" then
    local unheld = declared_key.unheld(parts, loads.modules)
    if unheld ~= nil then all = "it read a part no key holds: " .. unheld end
  end
  if not passed or loads == nil or parts == nil or all ~= "" then
    if passed and loads ~= nil then
      observed.told = observed.told + 1
      observed.all[all] = (observed.all[all] or 0) + 1
    end
    local _, _ = test_key.forget_reads(rec.records, { rest_key })
    local unread = rec.owed.unread or {}
    unread[#unread + 1] = rest_key
    rec.owed.unread = unread
    return
  end
  observed.told = observed.told + 1
  observed.names = observed.names + #loads.modules
  local names, digest = table.concat(loads.modules, "\n"), declared_key.names_digest(parts, loads.modules)
  if key ~= nil then
    local reads = rec.owed.reads or {}
    reads[#reads + 1] = { rest_key = rest_key, names = names, digest = digest, verdict = key }
    rec.owed.reads = reads
  end
  local kept, trouble = rec.records:run(
    "INSERT OR REPLACE INTO observed_passes (rest_key, test, names, digest, run_at_ns, elapsed_ns) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    { text(rest_key), text(id), text(names), text(digest), { integer = rec.run_at_ns }, { integer = elapsed_ns } })
  if not kept and observed.unkept == "" then observed.unkept = tostring(trouble) end
end

--- Whether the test `id` of `m` may turn on the module `path`, written in `file`, by more than its own hits tell: it may
--- read the file, or a store that holds its text, or a process it starts may run the module's code. None does where its
--- worker is kept from running the program ([`hold_of`]), nor where the processes of its last pass told what they read
--- of the program and `path` is not among it. Any other test may: one whose reads are not known, and any that runs a
--- program that does not carry `path`, which it can only have been given as a file. A copy a test makes of its own
--- process is not told here.
function test_key.may_turn_on(rec: Recording, m: Module, id: string, path: string, file: string): boolean
  local effective = assert(rec.effective[m.path])
  if effective.files[file] == true or effective.store or effective.store_text == true then
    return true
  end
  -- A closure that holds a module under `internal.build.reads` is given a store with the text of modules it need not import.
  for _, name in ipairs(rec.closures[m.path] or {}) do
    if name:find("internal.build.reads.", 1, true) == 1 then return true end
  end
  for _, read in ipairs(effective.reads) do
    if read == "." or Fs.within(file, read) then return true end
  end
  if hold_of(rec, m) == "forbid" then return false end
  if tool_use(rec, m) == "sealed" or #(effective.caches or {}) > 0 then return true end
  local parts = parts_of(rec)
  if parts == nil or parts.rows[path] == nil then return true end
  local rest_key = rest_key_of(rec, m, id, parts)
  if rest_key == nil then return true end
  -- As this run left it: what a test that ran just now read is there, and no longer what one that failed did.
  local row, _ = rec.records:one("SELECT names, digest FROM observed_verdicts WHERE rest_key = ?1", { text(rest_key) })
  local names, digest = "", ""
  if row ~= nil then
    names, digest = row:text(1), row:text(2)
  else
    local _, read = observed_shared(rec, parts, rest_key)
    if read == nil then return true end
    names, digest = read.names, read.digest
  end
  if not unmoved(parts, names, digest) then return true end
  return ("\n" .. names .. "\n"):find("\n" .. path .. "\n", 1, true) ~= nil
end

--- What this run says of its tests that run the program ([`observed_lookup`]), one line, or nil where none ran.
function test_key.observed_summary(rec: Recording): string?
  local observed = rec.observed
  if observed == nil or observed.ran == 0 then return nil end
  local said = "observed reads: " .. tostring(observed.would) .. " of " ..
    plural.count(observed.ran, "test") .. " of the program " ..
    (if observed.stands then "stood" else "would have stood (COSMIC_TEST_OBSERVED=0)" end) ..
    " on the modules they read when they last passed"
  local every = 0
  local reasons: mut {string} = {}
  for why, count in pairs(observed.all) do
    every = every + count
    reasons[#reasons + 1] = why .. " (" .. tostring(count) .. ")"
  end
  table.sort(reasons)
  local named = observed.told - every
  if named > 0 then
    said = said .. "; " .. tostring(named) .. " that passed read " ..
      plural.count(observed.names // named, "module") .. " each on average"
  end
  if every > 0 then
    said = said .. "; " .. tostring(every) .. " read every module: " .. table.concat(reasons, ", ")
  end
  if observed.unkept ~= "" then
    said = said .. "; a record of what one read was not kept, or not read back: " .. observed.unkept
  end
  return said
end

--- The set of the names of `m`'s import closure (`closures`), made
--- once a run.
local function closure_set(rec: Recording, m: Module): {string:boolean}
  local held = rec.closure_sets[m.path]
  local set: mut {string: boolean} = held or {}
  if held == nil then
    for _, name in ipairs(rec.closures[m.path] or {}) do
      set[name] = true
    end
    rec.closure_sets[m.path] = set
  end
  return set
end

--- What of this process's environment says how it was started and
--- nothing a test is given: the marker a tool that rebuilt itself sets
--- for the process it re-enters, with the path of the tool it entered
--- ([`internal.build.reboot`]), which a run started after a rebuild holds and one
--- started fresh does not, and the
--- directory the invoking shell was in before its last `cd`, and the
--- command it last ran (`_`, which a shell sets to the program it
--- starts: /usr/bin/timeout for `timeout 30 cosmic test`). Kept, each
--- would enter the key of a test that declares it, and such a test would
--- run again after a rebuild, a `cd`, or a run started another way. So too
--- the shell's depth (`SHLVL`): a run from a script, rather than a
--- terminal, would run such a test again.
local launch_only: {string:boolean} = {
  COSMIC_REBOOTED = true, COSMIC_REBOOTED_TOOL = true, OLDPWD = true, SHLVL = true, _ = true,
}

--- The environment a worker starts with: this process's, less
---
--- - the private startup hooks (`COSMIC_PORTABLE_STARTUP_TEST_*`), which
---   pause one startup of a fixture runtime for a handshake and belong to
---   this process's own launch, not to every worker it starts;
--- - what `launch_only` names; and
--- - COSMIC_TEST_NO_SHARED, COSMIC_TEST_FOREIGN_KERNEL, COSMIC_TEST_ON_CHECKED and COSMIC_TEST_BAIL;
--- - COSMIC_TEST_CHECK_TYPES and COSMIC_TEST_TYPES, which ask for a checked
---   run and tell its workers to report one;
--- - COSMIC_TEST_BENCH, which tells a bench run's workers to time each bench, and COSMIC_TEST_BENCH_KEEP;
---
--- and with the shared verdict cache off (`COSMIC_VERDICT_CACHE=0`) and
--- the shared compiles too (`COSMIC_BUILD_CACHE=0`).
function test_key.worker_environment(environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    if name:sub(1, 29) ~= "COSMIC_PORTABLE_STARTUP_TEST_" and launch_only[name] ~= true then
      out[name] = value
    end
  end
  -- A run of `cosmic test` a test starts neither reads nor writes the
  -- verdicts every checkout shares, unless the test names a cache of
  -- its own.
  shared_sqlite.turn_off(out, "COSMIC_VERDICT_CACHE")
  -- Nor the compiles and parses every checkout shares: a build a test
  -- starts compiles and parses what it does, and reaches no file
  -- outside what the test declares, unless the test names a cache of
  -- its own.
  shared_sqlite.turn_off(out, "COSMIC_BUILD_CACHE")
  -- Nor does it take this run's choice not to stand on them: a test
  -- that runs `cosmic test` says for itself what that run does.
  out.COSMIC_TEST_NO_SHARED = nil -- checked: map_field
  out["COSMIC_TEST_FOREIGN_KERNEL"] = nil
  out["COSMIC_TEST_ON_CHECKED"] = nil
  out.COSMIC_TEST_BAIL = nil -- checked: map_field
  -- Nor whether this run compiles its tree with run-time checks, and its
  -- workers report them: a `cosmic test` a test starts compiles its tree
  -- as that run is told.
  out.COSMIC_TEST_CHECK_TYPES = nil -- checked: map_field
  out.COSMIC_TEST_TYPES = nil -- checked: map_field
  -- Nor what a bench run asks its workers to time: a `cosmic test` a test starts times nothing.
  out["COSMIC_TEST_BENCH"] = nil
  out["COSMIC_TEST_BENCH_KEEP"] = nil
  out.COSMIC_TEST_NOEXEC = nil -- checked: map_field
  out.COSMIC_TEST_PARENT = nil -- checked: map_field
  -- Nor how this run's own starter keyed the program, which names a file by what `lstat` says of it on this
  -- host: a worker that may run the program is given this run's (launcher_env), held by no key.
  out["COSMIC_TEST_LAUNCHER"] = nil
  out["COSMIC_TEST_SEALING"] = nil
  -- Nor a rebuild lock handed to this run (internal.build.rebuild_lock): what a
  -- test starts holds none of this run's.
  return rebuild_lock.unhanded(out)
end

-- Read once, since this process never changes its own environment.
local worker_view_memo: mut {{string:string}} = {}

--- Sets variables in what every worker of this run is given ([`test_key.worker_view`]) over this process's own
--- environment: `cosmic test --fuzz-deep`'s FUZZ_ITERS and FUZZ_SECONDS, which its keys hold as they would hold
--- the same variables set by hand. Called before any key is made.
function test_key.set_worker_variables(variables: {string:string})
  local view: mut {string:string} = {}
  for name, value in pairs(test_key.worker_environment(Env.all())) do
    view[name] = value
  end
  for name, value in pairs(variables) do
    view[name] = value
  end
  worker_view_memo[1] = view
end

function test_key.worker_view(): {string:string}
  if worker_view_memo[1] == nil then
    worker_view_memo[1] = test_key.worker_environment(Env.all())
  end
  return worker_view_memo[1] -- checked: index_may_be_nil
end
worker_view = test_key.worker_view

--- A fresh scratch directory for one test, resolved (so nothing in
--- its own path is a link, even where the system temp directory is
--- one), holding `real`, an empty directory, and `tmp`, a link to it
--- by the relative name `real`: the test is handed `<scratch>/tmp`.
--- The worker makes `children` there for the coverage its test's
--- processes report.
--- Removing the scratch directory with [`Fs.remove_tree`] removes the
--- link without following it, and the real directory beside it.
-- TODO: keep the link, which a sandboxed worker sees in [`test_sandbox.scratch`] as an
-- unsandboxed one sees it under the host's temporary directory: it
-- stands in for macOS's /var on every host, and does not depend on
-- where the checkout is. Drop it only once a case of its own on the
-- macOS leg catches a path resolved on one side of a comparison and not
-- the other, which the link catches on every leg today.
function test_key.scratch(): string?, string
  -- Padded so the scratch directory's path is as long on this host as
  -- a sandbox's is, and as macOS's is ([`test_sandbox.scratch_length`]),
  -- past the temporary directory's resolved path and mkdtemp's six.
  local base, base_trouble = Fs.absolute(Fs.temp_dir())
  if base == nil then return nil, tostring(base_trouble) end
  local separator = if base:sub(-1) == "/" then 0 else 1 end
  local made, trouble = Fs.mkdtemp(test_sandbox.padded("cosmic-test-",
    test_sandbox.scratch_length - #base - separator - 6))
  if made == nil then return nil, tostring(trouble) end
  local scratch, absolute_trouble = Fs.absolute(made)
  if scratch == nil then
    local _, _ = Fs.remove_tree(made)
    return nil, tostring(absolute_trouble)
  end
  local made_real, made_why = Fs.mkdirs(scratch .. "/real")
  local ok, why = made_real, if made_real then "" else tostring(made_why) end
  if ok then
    local symlink_ok, symlink_why = Fs.symlink("real", scratch .. "/tmp")
    ok, why = symlink_ok, if symlink_ok then "" else tostring(symlink_why) end
  end
  if not ok then
    local _, _ = Fs.remove_tree(scratch)
    return nil, why
  end
  return scratch, ""
end

--- Where the tree at `root` keeps the stores of its test modules'
--- import closures, each named by its address ([`internal.build.closure_store`]'s
--- `address`).
local function stores_directory(root: string): string
  return build_paths.resolve(root).stores
end

--- The name in the stores directory of the store of no module
--- ([`Recording.base_store`]), at `address`: apart from the closures'
--- stores, which this run's counts and a test's listing of them leave it
--- out of.
local function base_name(address: string): string
  return "base-" .. address .. ".db"
end

--- What salts the address of every store: the code that writes a store, and the core that runs it -- SQLite
--- and its bindings -- whose bytes it follows from too, so one address
--- names one store's bytes wherever it is written, which a digest kept
--- by address relies on ([`address_digest`]).
local function salt_of(rec: Recording): string
  return hex_sha256(rec.store_salt .. "\0" .. assert(rec.store_runtime))
end

--- The address of the closure store of a test or example module `m` whose closure is `names`, over `basis`: its own
--- where it is `pure`, and otherwise that of every module of the same closure and `kind`
--- ([`test_inputs.store_kind`]).
local function address_of(rec: Recording, basis: closure_store.Basis, m: Module, names: {string},
                          kind: test_inputs.StoreKind): string
  if kind == "pure" then return closure_store.address(basis, names, salt_of(rec), m.path) end
  if kind == "bare" then return closure_store.address(basis, names, salt_of(rec), nil, true) end
  return closure_store.address(basis, names, salt_of(rec))
end

--- Whether a worker of `m` is given a store of its closure: it is a test or an example, and does not declare `store`.
local function has_store(m: Module): boolean
  local declared = m.inputs
  return (m.kind == "test" or m.kind == "example") and not (declared ~= nil and declared.store)
end

--- The address of the closure store of each of `modules`, those the run selected, that is given one, by path, over
--- the projection `rec.projection` ([`closure_store.basis`]). A run of one file addresses its store alone: the
--- closure of every module of the tree is most of what such a run would take.
local function address_stores(rec: Recording, modules: {Module},
                              by_path: {string:Module},
                              declarations: {string:string}): boolean, string
  local basis, trouble = closure_store.basis(projection_of(rec), rec.sandbox)
  if basis == nil then return false, trouble end
  rec.basis = basis
  rec.base_store = closure_store.address(basis, {}, salt_of(rec))
  for _, m in ipairs(modules) do
    if has_store(m) then
      local names = rec.closures[m.path] or
        test_inputs.modules(m, by_path, declarations, rec.type_only, rec.declared_modules)
      rec.closures[m.path] = names
      local effective = rec.effective[m.path]
      local kind: test_inputs.StoreKind = "text"
      if effective ~= nil and effective.pure == true then
        kind = "pure"
      elseif effective ~= nil and effective.bare == true then
        kind = "bare"
      end
      local address = address_of(rec, basis, m, names, kind)
      rec.stores[m.path] = address
      if kind == "pure" then
        rec.store_owns[address] = m.path
      elseif kind == "bare" then
        rec.store_bare[address] = true
      end
    end
  end
  return true, ""
end

--- The name a sealed database of the closure store `name` (its address, and `-compiler` for one that holds the
--- compiler's identity) is kept under, with `key` ([`sealed_key`]) and `digest`, the SHA-256 of its bytes, which a
--- run checks again before it takes one.
local function kept_name(name: string, key: string, digest: string): string
  return name .. "." .. key .. "." .. digest .. ".db"
end

--- The closure store's name, its key and its digest of a name [`kept_name`] wrote; nil for any other name, such as
--- one written aside and cut short.
local function kept_parts(entry: string): (string, string, string) | (nil)
  local name, key, digest = entry:match("^(%x+)%.(%x+)%.(%x+)%.db$")
  if name == nil then name, key, digest = entry:match("^(%x+%-compiler)%.(%x+)%.(%x+)%.db$") end
  if name == nil or key == nil or digest == nil then return nil end
  return name, key, digest
end

--- Takes out of the stores directory every entry `stores`, the address of each module's
--- store, does not name ([`address_stores`]): a closure edited since, or a module gone,
--- leaves a store nothing will ask for again, and one cut short (a
--- `.building` file) is written again from the start. A failure to
--- take one out costs only room, and is said once.
local function sweep_stores(rec: Recording, stores: {string:string})
  local directory = stores_directory(rec.root)
  local now = Clock.now_ns() // 1000000000
  local named: mut {string:boolean} = {}
  for _, address in pairs(stores) do
    named[address .. ".db"] = true
  end
  named[base_name(assert(rec.base_store))] = true
  -- The sealed databases kept of a store no module names are not asked for again either.
  local kept = build_paths.resolve(rec.root).sealed
  local kept_listed, _ = Fs.list(kept)
  for _, entry in ipairs(kept_listed or {}) do
    -- A name as [`kept_name`] writes it, and no other: one cut short (`.building`) is taken out too, once an hour
    -- old, since a run beside this one may be writing it.
    local of, _, _ = kept_parts(entry)
    local address = if of ~= nil then (of:gsub("%-compiler$", "")) else nil end
    local cut_short = entry:match("%.building$") ~= nil
    local st, _ = sys.lstat(kept .. "/" .. entry)
    local fresh = cut_short and st ~= nil and now - st.mtime < 3600
    if not fresh and (address == nil or named[address .. ".db"] ~= true) then
      local _, _ = Fs.remove(kept .. "/" .. entry)
    end
  end
  local listed, _ = Fs.list(directory)
  for _, entry in ipairs(listed or {}) do
    -- One kept aside for a report ([`mismatch_path`]) stays until removed.
    if named[entry] ~= true and not entry:match("%.mismatch%.db$") then
      local gone, trouble = Fs.remove(directory .. "/" .. entry)
      if not gone then
        log:complain("test: " .. tostring(trouble))
        return
      end
    end
  end
end

--- The database the closure stores of this run are extracted with: the
--- projection's `uses` keyed by the module that makes them
--- ([`closure_store.extract`]), made on the first store written, so a
--- run that stands on every store makes none, and removed when the run
--- ends ([`drop_extraction`]). Apart from the stores directory, whose
--- every other entry [`sweep_stores`] takes out. Nil and why where it
--- could not be made.
local function extraction_for(rec: Recording): string?, string
  local extraction = rec.extraction
  if extraction ~= nil then return extraction, "" end
  local path = build_paths.resolve(rec.root).uses
  local made, trouble = closure_store.extract(projection_of(rec), path)
  if not made then return nil, "the index of the uses by source module: " .. trouble end
  rec.extraction = path
  return path, ""
end

--- Removes the database [`extraction_for`] made, if it made one.
local function drop_extraction(rec: Recording)
  local extraction = rec.extraction
  if extraction == nil then return end
  local _, _ = Fs.remove(extraction)
  rec.extraction = nil
end

--- The path of the closure store at `address`, of the import closure
--- `names`, made from the projection where it is not there yet --
--- written aside and moved into place, so a store there is whole; nil
--- and why where it could not be made. `base` names the store of no
--- module ([`base_name`]), which the counts of stores written leave out.
local function store_at(rec: Recording, address: string, names: {string},
                        base?: boolean, own?: string): string?, string
  local bare = rec.store_bare[address] == true
  local path = rec.built[address]
  if path ~= nil then return path, "" end
  local directory = stores_directory(rec.root)
  path = directory .. "/" .. (if base == true then base_name(address) else address .. ".db" end)
  local there, _ = sys.stat(path)
  if there == nil then
    local made, trouble = Fs.mkdirs(directory)
    if not made then return nil, tostring(trouble) end
    local started = Clock.monotonic_ns()
    local extraction, extraction_trouble = extraction_for(rec)
    if extraction == nil then return nil, extraction_trouble end
    local written, write_trouble = closure_store.write(projection_of(rec), path, names, assert(rec.basis),
      extraction, own, bare)
    if not written then return nil, "the store of its closure: " .. write_trouble end
    if base ~= true then
      rec.writing_ns = rec.writing_ns + (Clock.monotonic_ns() - started)
      local wrote, _ = sys.stat(path)
      rec.written = rec.written + 1
      rec.written_bytes = rec.written_bytes + (if wrote ~= nil then wrote.size else 0 end)
    end
  end
  rec.built[address] = path
  return path, ""
end

--- The path of the closure store a worker of `m`'s tests is given
--- ([`store_at`]), or nil where `m` declares `store` and is given the
--- whole projection; nil and why where it could not be made.
local function given_store(rec: Recording, m: Module): string?, string
  local address = if rec.stores ~= nil then rec.stores[m.path] else nil end -- checked: compare_disjoint
  if address == nil then return nil, "" end
  return store_at(rec, address, rec.closures[m.path], nil, rec.store_owns[address]) -- checked: index_may_be_nil
end

--- The tables of a sealed database as the core reads them
--- (core/store.c), the columns of internal/build/schema.tl's: [`Store.seal`]'s,
--- which writes the same from the store's search order, restated here
--- since a closure's modules are rows of its store, which the runner's own
--- search order does not carry (the tree's tests are in none of the
--- program's databases). Beside those, `stubs`, which a checker the worker runs reads
--- and a sealed program has no use for.
local sealed_schema <const>: {string} = {
  "PRAGMA page_size = 4096",
  "PRAGMA auto_vacuum = 0",
  "PRAGMA encoding = 'UTF-8'",
  "CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID",
  "CREATE TABLE modules (path TEXT PRIMARY KEY NOT NULL, file TEXT NOT NULL, " ..
    "kind TEXT NOT NULL, source_hash BLOB NOT NULL, key BLOB NOT NULL, " ..
    "bytecode BLOB NOT NULL, tests TEXT NOT NULL, source BLOB NOT NULL)",
  "CREATE TABLE imports (path TEXT NOT NULL, requires TEXT NOT NULL, " ..
    "PRIMARY KEY (path, requires)) WITHOUT ROWID",
  "CREATE TABLE decl_imports (path TEXT NOT NULL, requires TEXT NOT NULL, " ..
    "PRIMARY KEY (path, requires)) WITHOUT ROWID",
  "CREATE TABLE decls (path TEXT PRIMARY KEY, source BLOB NOT NULL) WITHOUT ROWID",
  "CREATE TABLE stubs (path TEXT PRIMARY KEY, source BLOB NOT NULL) WITHOUT ROWID",
  "CREATE TABLE places (module TEXT NOT NULL, ordinal INTEGER NOT NULL, symbol TEXT NOT NULL, " ..
    "kind TEXT NOT NULL, line INTEGER NOT NULL, column INTEGER NOT NULL, length INTEGER NOT NULL, " ..
    "plain INTEGER NOT NULL, PRIMARY KEY (module, ordinal)) WITHOUT ROWID",
  "CREATE TABLE zoneinfo (name TEXT PRIMARY KEY, data BLOB NOT NULL)",
  "CREATE TABLE web_assets (name TEXT PRIMARY KEY NOT NULL, data BLOB NOT NULL, " ..
    "sha256 TEXT NOT NULL, sha384 TEXT NOT NULL, version TEXT NOT NULL) WITHOUT ROWID",
  "CREATE TABLE ca_roots (sha256 BLOB NOT NULL, label TEXT NOT NULL, der BLOB NOT NULL, " ..
    "distrust_after TEXT NOT NULL)",
  "CREATE TABLE ca_revoked (kind TEXT NOT NULL, name BLOB NOT NULL, value BLOB NOT NULL)",
}

--- The statements [`write_base`] runs to fill the run's base of every
--- sealed database from `program` (the program's own database) and
--- `whole` (the projection the stores were written from), with
--- `temp.extra` the program's modules that go along: what every worker loads
--- and every module the tree lacks ([`library_whole`]: the standard library, in a project's
--- tree), which a worker's key holds by their digest ([`library_digest`]).
--- They are the same for every closure of a run, so they are written once
--- and each sealed database starts as a copy ([`closure_fill`]). The key and
--- the tests of a module are left empty (the compile's, and the tree's own).
--- A module's `imports` rows go along whatever they require; each sealed
--- database keeps those whose module it holds. A standard-library module's
--- stub ([`internal.build.syntax_stub`]), which a checker the worker runs reads in place of its
--- source, and its `places` (what `cosmic lsp` responds to a go to
--- definition of a standard-library symbol from) go along too. The time
--- zones, CA roots and web assets go where the base holds the module that
--- reads them, else where a sealed database's closure does: they are most of a small database's bytes.
---
--- The base of a run's narrowed databases ([`library_of`]) holds only what every worker loads: each of them then runs
--- these statements again, with `temp.extra` the modules of the library its closure requires.
local base_fill <const>: {string} = {
  "INSERT INTO main.modules SELECT path, file, kind, source_hash, X'', bytecode, '', " ..
    "source FROM program.modules WHERE path IN temp.extra ORDER BY path",
  "INSERT INTO main.stubs SELECT path, source FROM program.stubs WHERE path IN temp.extra ORDER BY path",
  "INSERT INTO main.imports SELECT path, requires FROM program.imports WHERE path IN temp.extra " ..
    "ORDER BY path, requires",
  "INSERT INTO main.decl_imports SELECT path, requires FROM program.decl_imports " ..
    "WHERE path IN temp.extra ORDER BY path, requires",
  "INSERT INTO main.places SELECT module, ordinal, symbol, kind, line, column, length, plain " ..
    "FROM program.places WHERE module IN temp.extra ORDER BY module, ordinal",
}

--- Names in `temp.extra` every module of the program that the projection lacks.
local library_whole <const> = "INSERT OR IGNORE INTO temp.extra SELECT path FROM program.modules WHERE path NOT IN " ..
  "(SELECT path FROM whole.modules)"

--- The statements that copy the program's tables of data into a sealed
--- database, or its base, that holds the module reading each and none of
--- its rows yet.
local data_fill <const>: {string} = {
  "INSERT INTO main.zoneinfo SELECT name, data FROM program.zoneinfo WHERE NOT EXISTS " ..
    "(SELECT 1 FROM main.zoneinfo) AND EXISTS (SELECT 1 FROM main.modules WHERE path = 'cosmic.time') " ..
    "ORDER BY name",
  "INSERT INTO main.web_assets SELECT name, data, sha256, sha384, version FROM program.web_assets " ..
    "WHERE NOT EXISTS (SELECT 1 FROM main.web_assets) AND EXISTS (SELECT 1 FROM main.modules " ..
    "WHERE path = 'cosmic.web.htmx') ORDER BY name",
  "INSERT INTO main.ca_roots SELECT sha256, label, der, distrust_after FROM program.ca_roots " ..
    "WHERE NOT EXISTS (SELECT 1 FROM main.ca_roots) AND EXISTS (SELECT 1 FROM main.modules " ..
    "WHERE path IN ('cosmic.http', 'internal.cosmic.trust')) ORDER BY sha256",
  "INSERT INTO main.ca_revoked SELECT kind, name, value FROM program.ca_revoked " ..
    "WHERE NOT EXISTS (SELECT 1 FROM main.ca_revoked) AND EXISTS (SELECT 1 FROM main.modules " ..
    "WHERE path IN ('cosmic.http', 'internal.cosmic.trust')) ORDER BY rowid",
}

--- The statements [`write_sealed`] runs on a copy of the run's base
--- ([`base_fill`]) to make the sealed database of `closure` (a worker's
--- closure store). A module of the closure takes the place of the base's
--- row of the same path, with its stub and `places`, and its
--- `decl_imports` where the closure has some: what a worker loads may be a
--- module of the tree, in cosmic's own. Each module's and declaration's
--- `decl_imports` rows, which [`internal.build.plans`] reads of a standard-library
--- module a project's compile resolves, so come from where its own row
--- does: the closure's, which its store's digest holds, else the
--- program's, which the key holds as it holds the module
--- ([`library_digest`], or `epoch` for what every worker loads). Last, the
--- `imports` rows that require no module the database holds are dropped.
local closure_fill <const>: {string} = {
  "DELETE FROM main.modules WHERE path IN (SELECT path FROM closure.modules)",
  "INSERT INTO main.modules SELECT path, file, kind, source_hash, X'', bytecode, '', source " ..
    "FROM closure.modules ORDER BY path",
  "INSERT INTO main.decls SELECT path, source FROM closure.decls ORDER BY path",
  "DELETE FROM main.stubs WHERE path IN (SELECT path FROM closure.modules)",
  "INSERT OR REPLACE INTO main.stubs SELECT path, source FROM closure.stubs ORDER BY path",
  "INSERT OR IGNORE INTO main.imports SELECT path, requires FROM closure.imports " ..
    "WHERE path IN (SELECT path FROM main.modules) ORDER BY path, requires",
  -- A lookup of the module each row requires (`EXISTS`), not `requires IN
  -- (SELECT path FROM main.modules)`: `imports` has no index by `requires`,
  -- and the planner may resolve the `IN` by walking the table once for each
  -- module.
  "DELETE FROM main.imports WHERE NOT EXISTS (SELECT 1 FROM main.modules m WHERE m.path = main.imports.requires)",
  "DELETE FROM main.decl_imports WHERE path IN (SELECT path FROM closure.decl_imports)",
  "INSERT INTO main.decl_imports SELECT path, requires FROM closure.decl_imports ORDER BY path, requires",
  "DELETE FROM main.places WHERE module IN (SELECT path FROM closure.modules)",
  "INSERT OR REPLACE INTO main.places SELECT module, ordinal, symbol, kind, line, column, length, plain FROM " ..
    "closure.places ORDER BY module, ordinal",
}

--- The database the artifact at `file` carries, read by its range of the
--- file ([`artifact.database_in`]): the launcher and the cores ahead of it
--- are most of an artifact that carries every core, and every run that
--- seals would read them to drop them. `asked`, where given, is told each
--- range read of the file, for the test that holds it to those, and
--- `told`, where given, what `fstat` said of the file it read. Nil and
--- why where the file cannot be opened or read, or is no artifact.
function test_key.program_database(file: string, asked?: function(offset: integer, length: integer),
                                   told?: function(st: sys.Stat)): artifact.Carried?, string
  local opened, open_trouble = Fs.open_read(file)
  if opened == nil then return nil, tostring(open_trouble) end
  local program <close> = opened
  local held: integer = program.fd
  local size_of, stat_trouble = sys.fstat(held)
  if size_of == nil then return nil, stat_trouble end
  if told ~= nil then told(size_of) end
  local read_trouble = ""
  local carried, trouble = artifact.database_in(size_of.size, function(offset: integer, length: integer): string?
    if asked ~= nil then asked(offset, length) end
    local data, why = sys.pread(held, length, offset)
    if data == nil then read_trouble = why end
    return data
  end)
  local _, _ = program:close()
  if carried == nil then
    return nil, trouble .. (if read_trouble ~= "" then ": " .. read_trouble else "" end)
  end
  return carried, ""
end

--- The SHA-256 in hex of `database`, the database of an artifact `said` names ([`declared_key.said`] of what
--- `fstat` said of the file it was read from), taken from `seeded` (the run that started this one's
--- COSMIC_TEST_SEALING, [`launcher_env`]) where that names a file said the same of and a digest: a nested `cosmic
--- test` would otherwise hash the program's whole database again (~0.1 s a run).
function test_key.sealing_digest(database: string, said: string, seeded?: string): string
  if seeded ~= nil and said ~= "" and seeded:sub(1, #said + 1) == said .. " " then
    local digest = seeded:sub(#said + 2)
    if #digest == 64 and digest:find("^[0-9a-f]+$") ~= nil then return digest end
  end
  return hex_sha256(database)
end

--- The base each sealed database of a run starts as ([`base_fill`]), by the path of the program's database it was
--- written from: its bytes; the projection it was written beside, of which it holds what the tree lacks; and the
--- modules of each walk of [`walked_stamps`] it holds as the program does ([`walk_alike`]).
local bases: mut {string:{whole: string, bytes: string, alike: {string:{string}}}} = {}

--- The name in [`bases`] of the base written from the program's database at `program`, one for narrowed databases
--- apart.
local function base_kind(program: string, narrowed: boolean): string
  return program .. (if narrowed then "\0narrowed" else "" end)
end

--- Modules of the library that the core requires by name, so that a walk of the closure's requires misses them:
--- [`cosmic.errors`] for an uncaught error's guidance (core/main.c), and [`cosmic.removed`] for what a removed name
--- became (core/surface.c).
local library_asked <const>: {string} = { "cosmic.errors", "cosmic.removed" }

--- The module [`cosmic.child`] runs as a program of its own, by its name alone, for a child that is held to its
--- connections.
local library_relay <const> = "internal.cosmic.relay_main"

--- The modules of the program that the sealed database of `m`'s worker holds beside its closure's and what every worker
--- loads, sorted: each that the tree lacks and the closure requires, directly or not, with what the library reaches by
--- name alone ([`library_asked`], [`library_relay`]).
---
--- Nil where it holds every one the tree lacks. A module that declares `lua` or `nests`, or whose worker is not
--- sandboxed, may start this program again on that database, to run a chunk that requires any of them. A closure whose
--- own modules require [`cosmic.store`] may read any of them, and the tables of data beside them, by name. Cosmic's own
--- tree lacks none. And where the program's `imports` cannot be read, what the library requires is not known.
---
--- A test that has [`cosmic.fake.build`] seal a module it does not require, which that function's contract refuses,
--- may find it, or part of its closure, missing.
local function library_of(rec: Recording, sealing: Sealing, m: Module): {string}?
  local roots, effective = rec.required_elsewhere, rec.effective[m.path]
  if not rec.sandbox or roots == nil or effective == nil or effective.lua == true or effective.nests == true then
    return nil
  end
  local requires = sealing.library_requires
  if requires == nil then
    local program, _ = Sqlite.open(sealing.program)
    if program == nil then return nil end
    local rows, _ = program:rows("SELECT m.path, coalesce(i.requires, '') FROM modules m " ..
        "LEFT JOIN imports i ON i.path = m.path")
    local _, _ = program:close()
    if rows == nil then return nil end
    local read: mut {string:mut {string}} = {}
    for _, row in ipairs(rows) do
      local list = read[row:text(1)] or {}
      read[row:text(1)] = list
      local required = row:text(2)
      if required ~= "" then list[#list + 1] = required end
    end
    local starts = read["cosmic.child"]
    if starts ~= nil then starts[#starts + 1] = library_relay end
    requires = read
    sealing.library_requires = read
  end
  local wanted: mut {string} = {}
  for _, name in ipairs(library_asked) do
    wanted[#wanted + 1] = name
  end
  for _, name in ipairs(rec.closures[m.path] or {}) do
    for _, required in ipairs(roots[name] or {}) do
      if required == "cosmic.store" then return nil end
      wanted[#wanted + 1] = required
    end
  end
  local in_tree: mut {string:boolean} = {}
  for _, name in ipairs(rec.tree_names) do
    in_tree[name] = true
  end
  local out: mut {string} = {}
  for _, name in ipairs(closure_of(wanted, {}, function(name: string): {string}
    return requires[name] or {}
  end)) do
    -- A name with no row is the core's own.
    if requires[name] ~= nil and in_tree[name] ~= true then out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

--- What sealing the databases of this run's workers is made from
--- ([`Sealing`]), made the first time one is wanted: this program's own
--- database, taken from its artifact and written in a directory of the
--- run's own that the user a worker runs as can read (a root runner's
--- workers run as a user of their own, which the 0700 directory
--- [`Fs.mkdtemp`] makes is shut to; its parents are the temporary
--- directory's, which must be open to that user too: the start says if
--- not). Nil and why where there is none, said once.
local function sealing_for(rec: Recording): Sealing?, string
  local sealing = rec.sealing
  if sealing ~= nil then return sealing, "" end
  local sealing_trouble = rec.sealing_trouble
  if sealing_trouble ~= nil then return nil, sealing_trouble end
  local function refuse(why: string): nil, string
    rec.sealing_trouble = why
    return nil, why
  end
  local launched, _ = Proc.relaunch()
  local file = if launched ~= nil and launched.argv[2] == "--artifact" then launched.argv[3] else nil end
  if file == nil then
    return refuse("this program is no portable artifact to take its database from")
  end
  -- What `fstat` said of the file read, not of its path: a link at the path, or a file renamed over it as it is
  -- read, names another file than the one whose database is digested.
  local artifact_said = ""
  local carried: artifact.Carried? = nil
  local split_trouble = ""
  -- A copy for the workers, each of which tells what it reads of the database it runs on.
  local _ = artifact.copied(function(): boolean
    local found, trouble = test_key.program_database(file, nil, function(st: sys.Stat)
      artifact_said = declared_key.said(st)
    end)
    carried, split_trouble = found, trouble
    return found ~= nil
  end)
  local parts = carried
  if parts == nil then return refuse(file .. ": " .. split_trouble) end
  if parts.host then
    return refuse(file .. ": a host program has no database to seal from")
  end
  local database = parts.database
  -- A root runner's workers run as a user of their own, which must be
  -- able to search every directory above the database: the temporary
  -- directory's, or /tmp's where that is shut to it (a test's own
  -- directory, 0700, is where a nested run's temporary directory is); said
  -- once if neither is, not as an opaque refusal of every worker's start.
  local must_reach = rec.sandbox and sys.getuid() == 0
  --- The first directory above `path` that other users cannot search, as
  --- a sentence, or "".
  local function shut_above(path: string): string
    if not must_reach then return "" end
    local above = Fs.dirname(path)
    while above ~= "/" and above ~= "." do
      local there, _ = sys.stat(above)
      if there ~= nil and there.mode & 1 == 0 then
        return above .. " is not searchable by other users (mode " ..
          string.format("%o", there.mode & 0x1ff) .. "), so the user a worker runs as " ..
          "cannot reach its sealed database below it: open it, or set TMPDIR to a " ..
          "directory that is open"
      end
      above = Fs.dirname(above)
    end
    return ""
  end
  local made, made_trouble = Fs.mkdtemp("sealed-")
  if made == nil then
    return refuse("a directory for the sealed databases: " .. tostring(made_trouble))
  end
  local real, real_trouble = sys.realpath(made)
  if real == nil then
    local _, _ = Fs.remove_tree(made)
    return refuse(made .. ": " .. real_trouble)
  end
  local directory: string = real
  local shut = shut_above(directory)
  if shut ~= "" then
    local _, _ = Fs.remove_tree(directory)
    -- /tmp's own, under a name no other run has.
    local elsewhere = string.format("/tmp/cosmic-sealed-%d-%d", sys.getpid(), Clock.monotonic_ns())
    local ok, mkdir_trouble = sys.mkdir(elsewhere, tonumber("755", 8))
    if not ok then return refuse(shut .. " (nor /tmp: " .. tostring(mkdir_trouble) .. ")") end
    directory = elsewhere
    shut = shut_above(directory)
    if shut ~= "" then
      local _, _ = Fs.remove_tree(directory)
      return refuse(shut)
    end
  end
  local function fail(why: string): nil, string
    local _, _ = Fs.remove_tree(directory)
    return refuse(why)
  end
  local opened, open_trouble = sys.chmod(directory, tonumber("755", 8)) -- checked: nil_not_allowed
  if not opened then return fail(directory .. ": " .. tostring(open_trouble)) end
  local path = directory .. "/program.db"
  local written, write_trouble = Fs.write(path, database)
  if not written then return fail(tostring(write_trouble)) end
  local digest = test_key.sealing_digest(database, artifact_said, Env.read("COSMIC_TEST_SEALING"))
  rec.sealing = { directory = directory, program = path, program_digest = digest, artifact_said = artifact_said,
    wholes = {} }
  return rec.sealing, ""
end

--- Takes out the directory of this run's sealed databases, once no worker
--- runs on one.
function test_key.drop_sealing(rec: Recording)
  local sealing = rec.sealing
  if sealing == nil then return end
  rec.sealing, rec.sealed = nil, {}
  bases[base_kind(sealing.program, false)] = nil
  bases[base_kind(sealing.program, true)] = nil
  local gone, trouble = Fs.remove_tree(sealing.directory)
  if not gone then log:complain("test: " .. tostring(trouble)) end
end

--- The meta rows a sealed database of a worker holds, as `read` returns
--- them for the running process ([`Store.meta`]): the digest of this core,
--- which a core started on the file checks, the module that runs, the
--- runtime's basis, the digest of the core's inputs where the worker's
--- closure reads it (`with_image`, as its closure store holds it), else the
--- marker that withholds it, as its store does, and the compiler's identity
--- where its key holds it (`with_compiler`). Nil and why where the process
--- has no core digest or basis, or none of the image a worker reads.
function test_key.sealed_meta(with_compiler: boolean, with_image: boolean,
                              read: function(key: string): string?): {{string}}?, string
  local core = read("host_image")
  local basis = read("runtime_basis")
  if core == nil or core == "" or basis == nil or basis == "" then
    return nil, "this process has no core digest or runtime basis to record"
  end
  local meta: mut {{string}} = { { "core_sha256", core }, { "main", "cmd.cosmic.main" },
    { "runtime_basis", basis } }
  if with_image then
    local image = read("image_hash")
    if image == nil or image == "" then
      return nil, "this process has no image_hash to record, which this worker's closure reads"
    end
    meta[#meta + 1] = { "image_hash", image }
  else
    meta[#meta + 1] = { closure_store.withheld_row, closure_store.withheld_text }
  end
  if with_compiler then
    for _, key in ipairs({ "compiler", "compiled_by" }) do
      local value = read(key)
      if value ~= nil then meta[#meta + 1] = { key, value } end
    end
  end
  return meta, ""
end

--- The stamps of the code a worker reads that a sealed database carries, by key, with the walk of [`internal.build.code_walk`]
--- each is worked out over: the code that reads and checks ([`internal.build.code_identity`]) and the analyzer
--- ([`internal.build.importer`]'s `analyzer_identity`).
local walked_stamps <const>: {{key: string, walk: string}} = { { key = "stamp_coded", walk = CodeWalk.pipeline },
  { key = "stamp_analyzer", walk = CodeWalk.analyzer } }

--- The keys of [`walked_stamps`], read of a program's database at once.
local walked_keys <const>: {string} = (function(): {string}
  local keys: mut {string} = {}
  for _, walked in ipairs(walked_stamps) do
    keys[#keys + 1] = walked.key
  end
  return keys
end)()

--- The modules of the walk `which` ([`internal.build.code_walk`]) that `sealed` holds as `program` does, each with its source and
--- by the same hash, as both reach them over their `imports`: nil where they differ, or where `sealed` holds no root of
--- the walk.
local function walk_alike(sealed: Sqlite.Handle, program: Sqlite.Handle, which: string): {string}?
  local function walk(db: Sqlite.Handle): {string}?
    local names, _ = CodeWalk.reach(which, function(name: string): ({string}) | (nil, Failure)
      local rows, trouble = db:rows("SELECT requires FROM imports WHERE path = ?1 ORDER BY requires",
        { { text = name } })
      if rows == nil then return nil, trouble end
      local out: mut {string} = {}
      for _, row in ipairs(rows) do
        out[#out + 1] = row:text(1)
      end
      return out
    end)
    return names
  end
  local function source_hash(db: Sqlite.Handle, name: string): string?
    local rows, _ = db:rows("SELECT lower(hex(source_hash)) FROM modules WHERE path = ?1 AND length(source) > 0",
      { { text = name } })
    local row = if rows ~= nil then rows[1] else nil end
    return if row ~= nil then row:text(1) else nil end
  end
  -- Most closures hold no walk at all: their roots say so before either walk is taken.
  for _, root in ipairs(CodeWalk.roots_of(which)) do
    if source_hash(sealed, root) == nil then return nil end
  end
  local held, carried = walk(sealed), walk(program)
  if held == nil or carried == nil or #held ~= #carried then return nil end
  for i, name in ipairs(held) do
    if carried[i] ~= name then return nil end
    local hash = source_hash(sealed, name)
    if hash == nil or hash ~= source_hash(program, name) then return nil end
  end
  return held
end

--- The stamps of [`walked_stamps`] that the sealed database `sealed` carries of the program's database `program`: each
--- that `program` holds of its own rows ([`internal.build.stamp`]'s `read`), where `sealed` holds the code of its walk as `program`
--- does. That is each module the walk reaches, which both reach alike over their `imports`, with its source and by the
--- same hash; and the runtime's basis, which the analyzer's holds too, as [`test_key.sealed_meta`] copies it. So the
--- code a worker carries on `sealed` works out the same, and it reads the stamps rather than lexing each walk again for
--- each test that builds a pipeline. A walk's source is a module's, never a declaration's: no path of the tree is both.
--- Read whatever COSMIC_STAMPS says, as a worker does not see it, so the database is the same either way. `stamped`,
--- where given, is what `program` holds of its stamps, by key, read once for the many sealed databases of a run.
--- `known`, where given, names each walk already known to be held alike, which is not walked again.
function test_key.sealed_stamps(sealed: Sqlite.Handle, program: Sqlite.Handle,
                                stamped?: {string:string}, known?: {string:boolean}): {{key: string, value: string}}
  local held: {string:string} = stamped or Stamp.read_all(walked_keys, program)
  local out: mut {{key: string, value: string}} = {}
  for _, walked in ipairs(walked_stamps) do
    local value = held[walked.key]
    local is_known = known ~= nil and known[walked.walk] == true
    if value ~= nil and (is_known or walk_alike(sealed, program, walked.walk) ~= nil) then
      out[#out + 1] = { key = walked.key, value = value }
    end
  end
  return out
end

--- What each program's database holds of its stamps of [`walked_stamps`], by its path and then by key: binding them
--- to its rows digests every module, so they are read once a run rather than for each of its sealed databases.
local program_stamps: mut {string:{string:string}} = {}

--- Opens `path` to write and attaches each of `attached` (a name and a path) to it. Written aside and moved into place
--- whole, or not at all: a journal on disk and a sync per commit would only cost time (MEMORY: a defensive handle
--- refuses OFF). Nil and why where it cannot be opened.
local function open_filling(path: string, attached: {{string}}): Sqlite.Handle?, string
  local opened, open_trouble = Sqlite.open(path, { writable = true })
  if opened == nil then return nil, tostring(open_trouble) end
  local db: Sqlite.Handle = opened
  local function fail(why: string): nil, string
    local _, _ = db:close()
    return nil, why
  end
  for _, pragma in ipairs({ "PRAGMA journal_mode = MEMORY", "PRAGMA synchronous = OFF" }) do
    local ok, why = db:exec(pragma)
    if not ok then return fail(tostring(why)) end
  end
  for _, pair in ipairs(attached) do
    local ok, why = db:run("ATTACH DATABASE ?1 AS " .. pair[1], -- checked: nil_not_allowed
      { { text = pair[2] } })
    if not ok then return fail(tostring(why)) end
  end
  return db, ""
end

--- Runs each of `statements` on `db` that reads no table of the attached program that `absent` names, nor of the
--- attached closure where `closure_absent` names it.
local function run_fill(db: Sqlite.Handle, statements: {string}, absent: {string:boolean},
                        closure_absent?: {string:boolean}): (true) | (nil, Failure)
  for _, statement in ipairs(statements) do
    local reads = statement:match("program%.([%w_]+)")
    local from_closure = statement:match("closure%.([%w_]+)")
    local skipped = (reads ~= nil and absent[reads] == true) or
      (from_closure ~= nil and closure_absent ~= nil and closure_absent[from_closure] == true)
    if not skipped then
      local done, done_trouble = db:exec(statement)
      if not done then return nil, Failure.new(tostring(done_trouble)) end
    end
  end
  return true
end

--- The tables of the program attached to `db` that a program from before them has no such table to carry.
local function absent_of(db: Sqlite.Handle): {string:boolean}?, Failure
  local held, held_trouble = db:rows(
    "SELECT name FROM program.sqlite_master WHERE type = 'table' AND name IN ('web_assets', 'stubs', 'places')")
  if held == nil then return nil, held_trouble end
  local absent: mut {string:boolean} = { web_assets = true, stubs = true, places = true }
  for _, row in ipairs(held) do
    absent[row:text(1)] = nil
  end
  return absent, Failure.new("")
end

--- Writes the base of the run's sealed databases ([`base_fill`], [`data_fill`]) from the program's own database
--- (`sealing`) and the projection `whole`, in the run's directory. It holds the modules every worker loads
--- ([`worker.loads`]), and, unless it is for `narrowed` databases ([`library_of`]), every module the tree lacks.
--- Returns its bytes and the modules of each walk it holds as the program does. Nil and why where it cannot be written
--- or read back.
local function write_base(sealing: Sealing, whole: string, narrowed: boolean): string?, {string:{string}}, string
  local path = sealing.directory .. "/base.db"
  local _, _ = Fs.remove(path)
  local db, open_trouble = open_filling(path, { { "program", sealing.program }, { "whole", whole } })
  if db == nil then return nil, {}, open_trouble end
  for _, statement in ipairs(sealed_schema) do
    local ok, why = db:exec(statement)
    if not ok then
      local _, _ = db:close()
      return nil, {}, tostring(why)
    end
  end
  local filled, fill_trouble = db:transact(function(): (true) | (nil, Failure)
    local ok, why = db:exec("CREATE TEMP TABLE extra (path TEXT PRIMARY KEY)")
    if not ok then return nil, Failure.new(tostring(why)) end
    for _, name in ipairs(worker.loads) do
      local inserted, insert_trouble = db:run(
        "INSERT OR IGNORE INTO temp.extra (path) VALUES (?1)", { { text = name } })
      if not inserted then return nil, insert_trouble end
    end
    if not narrowed then
      local all, all_trouble = db:exec(library_whole)
      if not all then return nil, Failure.new(tostring(all_trouble)) end
    end
    local absent, absent_trouble = absent_of(db)
    if absent == nil then return nil, absent_trouble end
    local based, based_trouble = run_fill(db, base_fill, absent)
    if not based then return nil, based_trouble end
    return run_fill(db, data_fill, absent)
  end)
  local _, _ = db:exec("DETACH program")
  local _, _ = db:exec("DETACH whole")
  local alike: mut {string:{string}} = {}
  if filled then
    local program, _ = Sqlite.open(sealing.program)
    if program ~= nil then
      for _, walked in ipairs(walked_stamps) do
        local names = walk_alike(db, program, walked.walk)
        if names ~= nil then alike[walked.walk] = names end
      end
      local _, _ = program:close()
    end
  end
  local _, _ = db:close()
  if not filled then return nil, {}, tostring(fill_trouble) end
  local bytes, read_trouble = Fs.read(path)
  if bytes == nil then return nil, {}, tostring(read_trouble) end
  return bytes, alike, ""
end

--- Writes the sealed database of the closure store at `store`, which was
--- written from the projection `whole`, to `out`: a copy of the run's base
--- ([`write_base`]), written once a run, with [`closure_fill`]'s and
--- [`data_fill`]'s statements run over it, the meta
--- rows the core on a database reads ([`test_key.sealed_meta`]), and the
--- stamps of the program it holds the code of ([`test_key.sealed_stamps`]),
--- bound to its rows ([`internal.build.stamp`]'s `of`). `library`, where given, names the modules of the program it
--- holds of those the tree lacks ([`library_of`]). Written aside and moved
--- into place, so one at `out` is whole.
local function write_sealed(sealing: Sealing, store: string, whole: string, out: string,
                            with_compiler: boolean, with_image: boolean, library?: {string}): boolean, string
  local meta, meta_trouble = test_key.sealed_meta(with_compiler, with_image, Store.meta)
  if meta == nil then return false, meta_trouble end
  local kind = base_kind(sealing.program, library ~= nil)
  local base = bases[kind]
  if base == nil or base.whole ~= whole then
    local bytes, alike, base_trouble = write_base(sealing, whole, library ~= nil)
    if bytes == nil then return false, "its base: " .. base_trouble end
    base = { whole = whole, bytes = bytes, alike = alike }
    bases[kind] = base
  end
  local aside = out .. ".building"
  local _, _ = Fs.remove(aside)
  local copied, copy_trouble = Fs.write(aside, base.bytes)
  if not copied then
    local _, _ = Fs.remove(aside)
    return false, tostring(copy_trouble)
  end
  local opened, open_trouble = open_filling(aside, { { "closure", store }, { "program", sealing.program } })
  if opened == nil then
    local _, _ = Fs.remove(aside)
    return false, open_trouble
  end
  local db: Sqlite.Handle = opened
  local function fill(): boolean, string
    local filled, fill_trouble = db:transact(function(): (true) | (nil, Failure)
      local absent, absent_trouble = absent_of(db)
      if absent == nil then return nil, absent_trouble end
      if library ~= nil then
        local ok, why = db:exec("CREATE TEMP TABLE extra (path TEXT PRIMARY KEY)")
        if not ok then return nil, Failure.new(tostring(why)) end
        for _, name in ipairs(library) do
          local named, name_trouble = db:run("INSERT INTO temp.extra (path) SELECT ?1 WHERE NOT EXISTS " ..
              "(SELECT 1 FROM main.modules WHERE path = ?1)", { { text = name } })
          if not named then return nil, name_trouble end
        end
        local carried, carry_trouble = run_fill(db, base_fill, absent)
        if not carried then return nil, carry_trouble end
      end
      -- A pure closure store leaves out the tables of text-derived rows ([`internal.build.closure_store`]'s `write`).
      local carried, carried_trouble = db:rows(
        "SELECT name FROM closure.sqlite_master WHERE type = 'table' AND name = 'places'")
      if carried == nil then return nil, carried_trouble end
      local left_out = #carried == 0
      local closed, closed_trouble = run_fill(db, closure_fill, absent,
        if left_out then { places = true } else nil end)
      if not closed then return nil, closed_trouble end
      local data, data_trouble = run_fill(db, data_fill, absent)
      if not data then return nil, data_trouble end
      if left_out then
        -- A pure worker's database says so and holds none of the tables its closure store withholds: a query of one fails
        -- and says what to declare, as the readers of a missing text table refuse ([`internal.cosmic.symbols`]'s
        -- `refuse_withheld`).
        local statements: mut {string} = { "DROP TABLE main.places",
          "INSERT INTO main.meta (key, value) VALUES ('pure_store', X'31')" }
        for _, name in ipairs(closure_store.withheld_names) do
          local view = closure_store.withheld_view(name)
          statements[#statements + 1] = view
        end
        for _, statement in ipairs(statements) do
          local done, done_trouble = db:exec(statement)
          if not done then return nil, Failure.new(tostring(done_trouble)) end
        end
      end
      for _, pair in ipairs(meta) do
        local inserted, insert_trouble = db:run(
          "INSERT INTO main.meta (key, value) VALUES (?1, ?2)",
          { { text = pair[1] }, { text = pair[2] } })
        if not inserted then return nil, insert_trouble end
      end
      local program, program_trouble = Sqlite.open(sealing.program)
      if program == nil then
        return nil, program_trouble
      end
      local stamped = program_stamps[sealing.program]
      if stamped == nil then
        stamped = Stamp.read_all(walked_keys, program)
        program_stamps[sealing.program] = stamped
      end
      -- A walk the base holds alike is held alike still where the closure holds none of its modules: the closure's
      -- rows take the place of none of the walk's, nor of their `imports`.
      local known: mut {string:boolean} = {}
      for which, names in pairs(base.alike) do
        local listed = '["' .. table.concat(names, '","') .. '"]'
        local overlap, overlap_trouble = db:rows(
          "SELECT 1 FROM closure.modules WHERE path IN (SELECT value FROM json_each(?1)) LIMIT 1", { { text = listed } })
        if overlap == nil then
          local _, _ = program:close()
          return nil, overlap_trouble
        end
        if #overlap == 0 then known[which] = true end
      end
      local stamps = test_key.sealed_stamps(db, program, stamped, known)
      local _, _ = program:close()
      if #stamps > 0 then
        for _, pair in ipairs(stamps) do
          local kept, stamp_trouble = db:run("INSERT INTO main.meta (key, value) VALUES (?1, ?2)",
            { { text = pair.key }, { text = pair.value } })
          if not kept then return nil, stamp_trouble end
        end
        local content, content_trouble = Stamp.content(db)
        if content == nil then return nil, Failure.new(content_trouble) end
        local bound, bind_trouble = db:run("INSERT INTO main.meta (key, value) VALUES (?1, ?2)",
          { { text = Stamp.of }, { text = content } })
        if not bound then return nil, bind_trouble end
      end
      return true
    end)
    local _, _ = db:exec("DETACH closure")
    local _, _ = db:exec("DETACH program")
    if not filled then return false, tostring(fill_trouble) end
    return true, ""
  end
  local filled, fill_trouble = fill()
  local _, _ = db:close()
  if not filled then
    local _, _ = Fs.remove(aside)
    return false, fill_trouble
  end
  local readable, chmod_trouble = sys.chmod(aside, tonumber("644", 8)) -- checked: nil_not_allowed
  if not readable then
    local _, _ = Fs.remove(aside)
    return false, aside .. ": " .. tostring(chmod_trouble)
  end
  local moved, move_trouble = Fs.rename(aside, out)
  if not moved then
    local _, _ = Fs.remove(aside)
    return false, tostring(move_trouble)
  end
  return true, ""
end

--- What a kept sealed database's name says of how it is made: moved when what [`write_sealed`] reads of its inputs
--- changes in a way [`sealed_key`] does not digest (a new input), so no database kept before is taken.
local sealed_kept_format <const> = "sealed-kept 2"

--- What the projection `whole` holds that a sealed database is made of: [`base_fill`] reads only the paths of its
--- modules, so the SHA-256 of those, in order (internal/build/sealed_kept_test.tl holds that a module the tree gains moves
--- it). Taken once a run for each path, as [`write_base`]'s base is: a run's projection does not change while it
--- runs. Nil and why where it cannot be read.
local function whole_digest(sealing: Sealing, whole: string): string?, string
  local kept = sealing.wholes[whole]
  if kept ~= nil then return kept, "" end
  local db, open_trouble = Sqlite.open(whole)
  if db == nil then return nil, tostring(open_trouble) end
  local rows, trouble = db:rows("SELECT path FROM modules ORDER BY path")
  local _, _ = db:close()
  if rows == nil then return nil, whole .. ": " .. tostring(trouble) end
  local paths: mut {string} = {}
  for i, row in ipairs(rows) do
    paths[i] = row:text(1)
  end
  local digest = hex_sha256(table.concat(paths, "\n"))
  sealing.wholes[whole] = digest
  return digest, ""
end

--- The key a sealed database is kept by between runs: the SHA-256 of all [`write_sealed`] makes it of. That is the
--- program's own database, which holds the code that writes it (this module, [`worker.loads`] and the statements)
--- and every row it copies; what it reads of the projection `whole` ([`whole_digest`]); the bytes of the closure
--- store at `store`; the modules of the `library` it holds ([`library_of`]); whether it holds the compiler's identity
--- and the image's; and the meta rows it holds, which hold the core that writes it. Nil and why where one of those
--- cannot be read.
local function sealed_key(rec: Recording, sealing: Sealing, store: string, whole: string, with_compiler: boolean,
                          with_image: boolean, library?: {string}): string?, string
  local meta, meta_trouble = test_key.sealed_meta(with_compiler, with_image, Store.meta)
  if meta == nil then return nil, meta_trouble end
  local of_whole, whole_trouble = whole_digest(sealing, whole)
  if of_whole == nil then return nil, whole_trouble end
  local of_store = declared_key.store_digest(digests_of(rec), store)
  if of_store == "missing" then return nil, store .. ": no closure store there" end
  local parts: mut {string} = { sealed_kept_format, sealing.program_digest, of_whole, of_store,
    if library ~= nil then ("of " .. table.concat(library, "\n")) else "whole" end,
    if with_compiler then "compiler" else "" end, if with_image then "image" else "" end }
  for _, pair in ipairs(meta) do
    parts[#parts + 1] = pair[1] or ""
    parts[#parts + 1] = pair[2] or ""
  end
  return hex_sha256(table.concat(parts, "\0")), ""
end

--- A name to write `path` aside under, no other process's: a run beside this one writes the same file aside too.
local function aside_of(path: string): string
  return string.format("%s.%d-%d.building", path, sys.getpid(), Clock.monotonic_ns())
end

--- Writes `bytes` to `to`, aside and moved into place, with `mode`. True, or false and why.
local function put_in_place(bytes: string, to: string, mode: integer): boolean, string
  local aside = aside_of(to)
  local wrote, write_trouble = Fs.write(aside, bytes, mode)
  if not wrote then
    local _, _ = Fs.remove(aside)
    return false, tostring(write_trouble)
  end
  -- Whatever the umask took of `mode`.
  local set, chmod_trouble = sys.chmod(aside, mode)
  if not set then
    local _, _ = Fs.remove(aside)
    return false, aside .. ": " .. tostring(chmod_trouble)
  end
  local moved, move_trouble = Fs.rename(aside, to)
  if not moved then
    local _, _ = Fs.remove(aside)
    return false, tostring(move_trouble)
  end
  return true, ""
end

--- The directory the sealed databases of the tree at `root` are kept in, made where it is not there (0700: no other
--- user writes there, nor reads what is copied out for one), or nil where it cannot be made or is not this user's
--- own directory: a database taken from it would stand for its inputs in every run after.
local function kept_directory_of(root: string): string?
  local directory = build_paths.resolve(root).sealed
  local made, _ = Fs.mkdirs(directory, 0x1c0)
  if not made then return nil end
  local st, _ = sys.lstat(directory)
  if st == nil or st.kind ~= "dir" or st.uid ~= sys.getuid() then return nil end
  return directory
end

--- The bytes of the sealed database of `name` kept by `key` in `directory`, where one is there whose bytes are what
--- its name says: a regular file of this user's, not a link. Nil otherwise.
local function kept_bytes(sealing: Sealing, directory: string, name: string, key: string): string?
  -- Listed once a run: what this run keeps since is of keys it has looked up already.
  local listed = sealing.kept_listed
  if listed == nil then
    local found, _ = Fs.list(directory)
    listed = found or {}
    sealing.kept_listed = listed
  end
  for _, entry in ipairs(listed) do
    local of, by, digest = kept_parts(entry)
    if of == name and by == key and digest ~= nil then
      local path = directory .. "/" .. entry
      local st, _ = sys.lstat(path)
      if st ~= nil and st.kind == "file" and st.uid == sys.getuid() then
        local bytes, _ = Fs.read(path)
        if bytes ~= nil and hex_sha256(bytes) == digest then return bytes end
      end
    end
  end
  return nil
end

--- Keeps `bytes`, the sealed database of `name` made by `key`, in `directory`, and then takes out any kept before of
--- the same name: a name's closure store is edited, or the program moves, and the one kept before is not asked for
--- again. A failure to keep it costs only the next run's write, and is not said.
local function keep_sealed(directory: string, name: string, key: string, bytes: string)
  local digest = hex_sha256(bytes)
  local entry_name = kept_name(name, key, digest)
  local put, _ = put_in_place(bytes, directory .. "/" .. entry_name, 0x180) -- 0o600
  if not put then return end
  local listed, _ = Fs.list(directory)
  for _, entry in ipairs(listed or {}) do
    local of, _, _ = kept_parts(entry)
    if of == name and entry ~= entry_name then
      local _, _ = Fs.remove(directory .. "/" .. entry)
    end
  end
end

--- The path of the sealed database a worker of `m`'s tests runs on, made
--- where it is not there yet in the run's directory ([`sealing_for`]), once
--- per closure store however many modules share it: the modules of its
--- closure store, as its key holds it by its bytes, and the program's own
--- rows of what every worker loads, which its key holds by the
--- harness's epoch, and of what the tree lacks (the standard library's, in
--- a project's tree) that it may read ([`library_of`]), which its key holds
--- with the rest of it ([`library_digest`]). Nothing else of the
--- program goes along, so no `Store` read, searcher or `require` of a
--- worker or of a process it starts reaches a module its key does not hold.
--- Nil where `m`'s worker is not sealed ([`seals`]), and nil and why where
--- its database could not be made.
local function sealed_for(rec: Recording, m: Module): string?, string
  if not seals(rec, m) then return nil, "" end
  local with_compiler = reads_compiler(rec, m)
  -- A worker whose key holds the compiler's identity reads it, so its
  -- database holds it: another file than a closure's that does not.
  local name = rec.stores[m.path] .. (if with_compiler then "-compiler" else "" end) -- checked: nil_not_allowed
  local kept = rec.sealed[name]
  if kept ~= nil then return kept, "" end
  local started = Clock.monotonic_ns()
  local sealing, sealing_trouble = sealing_for(rec)
  if sealing == nil then return nil, "its sealed database: " .. sealing_trouble end
  local store, store_trouble = given_store(rec, m)
  if store == nil then return nil, store_trouble end
  local path = sealing.directory .. "/" .. name .. ".db"
  local with_image = reads_image(rec, m)
  -- One made of the same inputs by a run before is copied in its place: the copy is the run's own, so a worker
  -- that could write to its database writes to none another run takes.
  local library = library_of(rec, sealing, m)
  local key, _ = sealed_key(rec, sealing, store, projection_of(rec), with_compiler, with_image, library)
  local kept_directory = if key ~= nil then kept_directory_of(rec.root) else nil end
  if key ~= nil and kept_directory ~= nil then
    local bytes = kept_bytes(sealing, kept_directory, name, key)
    if bytes ~= nil then
      local put, put_trouble = put_in_place(bytes, path, 0x1a4) -- 0o644, as write_sealed leaves one
      if not put then return nil, "its sealed database: " .. put_trouble end
      rec.sealed_reused = rec.sealed_reused + 1
      rec.sealed_reused_bytes = rec.sealed_reused_bytes + #bytes
      rec.sealed[name] = path
      return path, ""
    end
  end
  local written, trouble = write_sealed(sealing, store, projection_of(rec), path, with_compiler, with_image, library)
  if not written then return nil, "its sealed database: " .. trouble end
  if key ~= nil and kept_directory ~= nil then
    local bytes, _ = Fs.read(path)
    if bytes ~= nil then keep_sealed(kept_directory, name, key, bytes) end
  end
  local wrote, stat_trouble = sys.stat(path)
  if wrote == nil then
    return nil, "its sealed database: " .. path .. ": " .. tostring(stat_trouble)
  end
  rec.sealed_written = rec.sealed_written + 1
  rec.sealed_bytes = rec.sealed_bytes + wrote.size
  rec.sealed_ns = rec.sealed_ns + (Clock.monotonic_ns() - started)
  rec.sealed[name] = path
  return path, ""
end

--- Where a store whose bytes did not match another write of its
--- address is kept aside for a report: beside the stores, which
--- [`sweep_stores`] leaves it.
local function mismatch_path(rec: Recording, address: string): string
  return stores_directory(rec.root) .. "/" .. address .. ".mismatch.db"
end

--- Records, as an error of the run, that the store at `path`, written
--- for `address`, digests to `digest` where another write of the
--- address digested to `kept`, which `where` says where it is, or was
--- kept. The one at `path` is kept aside ([`mismatch_path`]), moved there
--- where `move` says it is this run's own copy, else copied, since a
--- worker may be given it.
local function mismatched(rec: Recording, address: string, path: string, digest: string,
                          kept: string, where: string, move: boolean)
  local aside = mismatch_path(rec, address)
  local saved, trouble: boolean, string = false, ""
  if move then
    local rename_ok, rename_why = Fs.rename(path, aside)
    saved, trouble = rename_ok == true, if rename_ok then "" else tostring(rename_why) end
  else
    local data, read_trouble = Fs.read(path)
    if data == nil then
      trouble = tostring(read_trouble)
    else
      local wrote, write_trouble = Fs.write(aside, data)
      saved = wrote == true
      if not wrote then trouble = tostring(write_trouble) end
    end
  end
  rec.errors[#rec.errors + 1] = "the closure store at address " .. address .. " was written " ..
    "with bytes whose digest is " .. digest .. ", but " .. where .. " has " .. kept ..
    ": a store's bytes must follow from its address alone (internal.build.closure_store's " ..
    "`address`), and these do not. " .. (if saved then ("This run's is kept at " .. aside) else
      ("This run's could not be kept aside (" .. trouble .. ")") end) .. "; report it with the " ..
    "other, and both digests, and remove it once reported. The next run keeps " .. digest ..
    " for the address in the shared verdicts, in place of " .. kept .. "."
end

--- The digest the shared verdicts keep for the store at `address`, as a
--- run that wrote it kept it, looked up once a run ([`Recording.store_kept`]);
--- nil for none, or where the run has no shared verdicts.
local function shared_digest(rec: Recording, address: string): string?
  local kept = rec.store_kept[address]
  if kept == nil then
    kept = ""
    local shared = rec.shared
    if shared ~= nil then
      local found, trouble = shared_verdicts.store_digest(shared, address)
      if found == nil and trouble ~= "" then drop_shared(rec, trouble) end
      kept = found or ""
    end
    rec.store_kept[address] = kept
  end
  if kept == "" then return nil end
  return kept
end

--- The digest of the bytes of the closure store at `address`, of the
--- import closure `names` (`base` for the store of no module,
--- [`store_at`]): what a key holds of the store, not the address that
--- says where it is.
---
--- A store this checkout has is digested as it is
--- ([`declared_key.store_digest`]). One it has not is taken, where it
--- can be, from the digest a run that wrote it kept by its address in
--- the shared verdicts ([`shared_verdicts.store_digest`]), so a fresh
--- checkout that stands on verdicts writes no store; else it is written
--- and digested. That is sound because the address digests all a
--- store's bytes follow from ([`address_stores`]), and
--- internal/build/closure_store_test.tl holds two writes of it to the same
--- bytes. And it is checked: a test that runs is given its store as
--- written, which its key is computed again from once it ends, so a
--- verdict is kept only under the digest of what it was given; a store
--- this checkout has or writes whose bytes differ from what the shared
--- verdicts keep of its address is an error of the run (`mismatched`),
--- and so is one sampled by a run that writes none ([`hold_sample`]).
--- Nil and why where it could not be written.
local function address_digest(rec: Recording, address: string, names: {string},
                              base: boolean, own?: string): string?, string
  local started = Clock.monotonic_ns()
  rec.store_names[address] = names
  if own ~= nil then rec.store_owns[address] = own end
  rec.store_bases[address] = base
  local path = stores_directory(rec.root) .. "/" .. (if base then base_name(address) else
    address .. ".db" end)
  local digest: string? = nil
  local there, _ = sys.stat(path)
  if rec.built[address] == nil and there == nil then
    digest = rec.store_digests[address]
    if digest == nil and rec.consult_shared then digest = shared_digest(rec, address) end
  end
  if digest == nil then
    charge_keying(rec, started)
    local made, trouble = store_at(rec, address, names, base, own)
    if made == nil then return nil, trouble end
    started = Clock.monotonic_ns()
    digest = declared_key.store_digest(digests_of(rec), made)
    -- Held to what this run took for it, else to what the shared
    -- verdicts keep, whether this run wrote it or found it here.
    local took = rec.store_digests[address]
    local kept, where = took, "the digest this run took for it"
    if kept == nil then
      kept = shared_digest(rec, address)
      local shared = rec.shared
      where = if shared ~= nil then ("the shared verdicts at " .. shared.path) else "" end
    end
    if kept ~= nil and kept ~= digest and rec.store_mismatched[address] ~= true then
      rec.store_mismatched[address] = true
      mismatched(rec, address, made, digest, kept, where, false)
    end
  end
  rec.store_digests[address] = digest
  local owed_stores = assert(rec.owed.stores)
  owed_stores[address] = digest
  charge_keying(rec, started)
  return digest, ""
end

--- Writes one store of this run again, aside, and holds its bytes to
--- the digest the run keyed its tests by: a run that wrote no store
--- would otherwise never see a write, and so never a store whose bytes
--- do not follow from its address. The store is chosen by the run's
--- number among those it keyed, so runs take each in turn; one costs
--- tens of milliseconds, counted with the keys'. A mismatch is an error
--- of the run (`mismatched`); no file is left but one kept aside.
--- True where one was held to its digest, and had it.
local function verify_sample(rec: Recording): boolean
  if rec.written > 0 then return false end
  local addresses: mut {string} = {}
  for address in pairs(rec.store_digests) do
    addresses[#addresses + 1] = address
  end
  if #addresses == 0 then return false end
  table.sort(addresses)
  local errors = #rec.errors
  local started = Clock.monotonic_ns()
  local address = addresses[rec.run % #addresses + 1]
  local path = stores_directory(rec.root) .. "/" .. address .. ".verify.db" -- checked: nil_not_allowed
  local made, _ = Fs.mkdirs(stores_directory(rec.root))
  local written, trouble = false, "no stores directory"
  if made then
    local extraction, extraction_trouble = extraction_for(rec)
    if extraction == nil then
      written, trouble = false, extraction_trouble
    else
      written, trouble = closure_store.write(projection_of(rec), path, rec.store_names[address], -- checked: index_may_be_nil, nil_not_allowed
        assert(rec.basis), extraction, rec.store_owns[assert(address)], rec.store_bare[assert(address)])
    end
  end
  if not written then
    rec.errors[#rec.errors + 1] = "the closure store at address " .. address .. -- checked: nil_not_allowed
      ", written again to check it: " .. trouble
  else
    local data, read_trouble = Fs.read(path)
    local digest = if data ~= nil then hex_sha256(data) else "unreadable: " .. tostring(read_trouble) end
    local kept = rec.store_digests[address] -- checked: nil_not_allowed
    if digest ~= kept and rec.store_mismatched[address] ~= true then -- checked: nil_not_allowed
      rec.store_mismatched[address] = true -- checked: nil_not_allowed
      local other = stores_directory(rec.root) .. "/" .. (if rec.store_bases[address] == true then -- checked: nil_not_allowed
        base_name(address) else address .. ".db" end) -- checked: nil_not_allowed*2
      local there, _ = sys.stat(other)
      mismatched(rec, address, path, digest, kept, there ~= nil and other or -- checked: nil_not_allowed*2
          "the store this run keyed its tests by", true)
    end
  end
  local _, _ = Fs.remove(path)
  charge_keying(rec, started)
  return #rec.errors == errors
end

--- The `meta` row of the working database that says what the last sample taken was of ([`hold_sample`]).
local sample_memo <const> = "store_sample"

--- Holds one store of this run to its digest ([`verify_sample`]), where the run `runs` a test, or where a sample could
--- find what the last one could not: the projection the stores are written from is another, or the run keyed its
--- tests by another digest of a store, as where the shared verdicts gave one. So a run after which nothing moved
--- writes no store, and an edit that moves a store's bytes under one address, whose tests all stand, still meets
--- a sample. That is one store of all the run keyed: runs that only stand do not take the others in turn, and the
--- next run that runs a test and writes no store takes one more.
local function hold_sample(rec: Recording, records: Sqlite.Handle, runs: boolean)
  if next(rec.store_digests) == nil then return end
  local projection = closure_store.identity(projection_of(rec))
  local lines: mut {string} = {}
  for address, digest in pairs(rec.store_digests) do
    lines[#lines + 1] = address .. " " .. digest
  end
  table.sort(lines)
  local of = hex_sha256((projection or "") .. "\n" .. table.concat(lines, "\n"))
  if not runs and projection ~= nil then
    local row, _ = records:one("SELECT value FROM meta WHERE key = ?1", { text(sample_memo) })
    if row ~= nil and row:as_text(1) == of then return end
  end
  if verify_sample(rec) then
    local _, _ = records:run("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)", { text(sample_memo), text(of) })
  end
end

--- The digest of the bytes of the closure store a worker of `m`'s tests
--- is given ([`address_digest`]), which its key holds. Nil where `m`
--- declares `store`; nil and why where it could not be made.
store_digest = function(rec: Recording, m: Module): string?, string
  local address = if rec.stores ~= nil then rec.stores[m.path] else nil end -- checked: compare_disjoint
  if address == nil then return nil, "" end
  return address_digest(rec, address, rec.closures[m.path], false, rec.store_owns[address]) -- checked: index_may_be_nil
end

--- What a copy of the process that writes closure stores holds beyond what it shares with the process, with room to
--- spare ([`fanout.copies`]): a store's rows are copied and indexed in the page cache of its own connection.
local store_copy_bytes <const> = 256 * 1024 * 1024

--- The fewest stores a copy is forked for ([`fanout.copies`]): a store costs about 50 ms to write.
local stores_per_copy <const> = 8

--- How many copies [`test_key.write_stores`] forks to write `count` stores on this host: 0 where it writes none.
function test_key.store_copies(count: integer): integer
  return fanout.copies(count, Proc.cpu_count(), store_copy_bytes, nil, stores_per_copy)
end

--- Writes, in copies of this process ([`internal.build.compile_fanout`]), the stores that keying `modules` would write one
--- after another, so that a cold run does not key on one core of several. A store is a function of its address alone
--- ([`address_digest`]), and a copy writes it aside and moves it into place as [`store_at`] does, so the keying that
--- follows finds each there and digests it; a store a copy could not write is written, and its trouble said, by that
--- keying itself. Nothing is written for a store the run has a digest for already, or whose digest the shared
--- verdicts keep ([`address_digest`]). `modules` are those whose tests are looked up.
function test_key.write_stores(rec: Recording, modules: {Module})
  local stores = rec.stores
  local directory = stores_directory(rec.root)
  local due: mut {string} = {}
  local seen: mut {string:boolean} = {}
  local names_of: mut {string:{string}} = {}
  for _, m in ipairs(modules) do
    local address = stores[m.path]
    if address ~= nil and seen[address] == nil then
      seen[address] = true
      names_of[address] = rec.closures[m.path] or {}
      local there, _ = sys.stat(directory .. "/" .. address .. ".db")
      if there == nil and rec.built[address] == nil and rec.store_digests[address] == nil and
          not (rec.consult_shared and shared_digest(rec, address) ~= nil) then
        due[#due + 1] = address
      end
    end
  end
  local copies = test_key.store_copies(#due)
  if copies == 0 then return end
  local made, _ = Fs.mkdirs(directory)
  if not made then return end
  local extraction, _ = extraction_for(rec)
  if extraction == nil then return end
  local started = Clock.monotonic_ns()
  local projection, basis = projection_of(rec), assert(rec.basis)
  -- COSMIC_TEST_STORE_COPIES_FAIL stands in for a copy that fails before it writes, for a test
  -- (internal/build/store_copies_test.tl): each store is then keying's to write.
  local failing = Env.read("COSMIC_TEST_STORE_COPIES_FAIL") == "1"
  local _ = fanout.run(copies, function(copy: integer)
    for index = copy, #due, copies do
      local address = assert(due[index], "an index within the list is a store")
      if failing then error("closure store " .. address .. ": COSMIC_TEST_STORE_COPIES_FAIL") end
      local written, trouble = closure_store.write(projection, directory .. "/" .. address .. ".db",
        assert(names_of[address]), basis, extraction, rec.store_owns[address], rec.store_bare[address])
      if not written then
        error("closure store " .. address .. ": " .. trouble)
      end
    end
  end)
  for _, address in ipairs(due) do
    local wrote, _ = sys.stat(directory .. "/" .. address .. ".db")
    if wrote ~= nil then
      rec.written = rec.written + 1
      rec.written_bytes = rec.written_bytes + wrote.size
    end
  end
  rec.writing_ns = rec.writing_ns + (Clock.monotonic_ns() - started)
  charge_keying(rec, started)
end

--- The digest of the bytes of the store of no module (`base_store`),
--- which every closure store holds alike: what the census names as the
--- key part `store`, which moves where every store's bytes move -- the
--- schema a store is laid out by, or the SQLite that writes it -- but
--- not for a comment in the code that writes it. "" where it could
--- not be made.
function test_key.base_store_digest(rec: Recording): string
  local digest, _ = address_digest(rec, assert(rec.base_store), {}, true)
  return digest or ""
end

--- The policy `job`'s worker is started under ([`internal.build.test_policy`]), from
--- the plan of its paths (`job.plan`). Its environment is added by
--- [`worker.invocation`], which gives a policy's `set_env` the whole of the
--- worker's. Nil and why where its directory cannot be made.
local function policy_of(rec: Recording, job: Job): Sandbox.Policy?, string
  local effective = rec.effective[job.m.path]
  local policy = test_policy.worker(assert(job.plan), effective) -- checked: nil_not_allowed
  if effective.noexec_ready == true then -- checked: nil_not_allowed
    local made, made_trouble = Fs.mkdirs(assert(job.scratch) .. "/noexec")
    if not made then return nil, "its private noexec scratch: " .. tostring(made_trouble) end
  end
  return policy, ""
end

--- Which absence a module reports when it has several, the worst first.
local UNMET_RANK <const>: {string:integer} = { refused = 3, na = 2, skipped = 1 }

--- The names a module requires of its host, as its policy declares them
--- ([`host_names.check`]), sorted. A module that declares loopback
--- addresses also requires `loopback`: the addresses already say its
--- tests reach loopback, so the name is derived here rather than written
--- beside them in every module.
function test_key.requirements(m: Module): {string}
  local names: mut {string} = {}
  local declared = m.inputs
  if declared == nil then return names end
  for _, name in ipairs(declared.requires) do
    names[#names + 1] = name
  end
  if #declared.network > 0 then
    local written = false
    for _, name in ipairs(names) do
      if name == "loopback" then written = true end
    end
    if not written then names[#names + 1] = "loopback" end
  end
  table.sort(names)
  return names
end

--- Asks the host, once, for every requirement the modules declare
--- ([`host_requires`]), before any worker starts, and decides each module:
--- where all are present, it runs, and its key holds each result
--- (`rec.answered`); otherwise none of its tests is started (`rec.unmet`),
--- as one whose name breaks the table's rules fails (`refused`), one a
--- platform never has is not applicable (`na`), and one this host lacks is
--- skipped. An n/a or a skip of a requirement the run's leg promises
--- (`promises`, the leg's name `leg`; none for a run that is neither held nor
--- a leg's) fails its module, naming the requirement and the leg; an absence of
--- one it does not promise fails nothing. `sandbox` returns whether a
--- worker can be sandboxed here, which a requirement of it asks.
--- `sandboxed_workers` is whether this run's workers run sandboxed (the
--- runner's `choose_sandbox` outcome, settled before this is called), which
--- settles `loopback` where workers are sandboxed. `pinned_zig`
--- settles the requirement of that name ([`host_requires.Context`]'s
--- `pinned_zig`). The host asked, or nil where no module requires anything.
function test_key.ask_host(rec: Recording, modules: {Module},
                           sandbox: function(): host_requires.Sandbox,
                           promises: {string}, leg: string,
                           sandboxed_workers: boolean,
                           pinned_zig: function(): string?, string): host_requires.Host?
  local host: host_requires.Host? = nil
  for _, m in ipairs(modules) do
    local names = test_key.requirements(m)
    if #names > 0 then
      if host == nil then
        -- COSMIC_TEST_PLATFORM=other, for a test of this runner and for CI's
        -- run of tests as macOS runs them, stands in for a platform without Linux's requirements or a portable artifact on
        -- a host that has them: it makes modules not applicable, which keeps
        -- no verdict and fails no run.
        local linux: boolean? = nil
        local portable = Store.meta("runtime_context") == "portable-v1"
        local checked = testing.configuration == "sanitized"
        local function host_only(): boolean
          local prefix, _ = artifact.trusted_prefix()
          return prefix == nil or artifact.host_only(prefix)
        end
        if Env.read("COSMIC_TEST_PLATFORM") == "other" then
          linux, portable, checked = false, false, false
        end
        host = host_requires.new({
          portable = portable,
          checked = checked,
          host_only = host_only,
          pinned_zig = pinned_zig,
          linux = linux,
          sandbox = sandbox,
          sandboxed_workers = sandboxed_workers,
          -- A sandboxed worker looks a program up on its own PATH, not
          -- the runner's: the probe finds the file the worker would.
          path = if sandboxed_workers then test_sandbox.path else nil end,
          -- What a worker is given, not all the runner holds: an `env:`
          -- of a variable no worker gets would stand on the runner's.
          getenv = function(name: string): string? return worker_view()[name] end,
        })
      end
      local probed = assert(host)
      local asked, answers = pcall(host_requires.answer, probed, names)
      local found: {host_requires.Answer} = {}
      if asked then
        found = answers
      else
        -- A probe that cannot tell (a file it may not read) settles
        -- nothing: the modules that name it fail, saying why, and the run
        -- goes on.
        rec.unmet[m.path] = { kind = "refused", why = "the probe of what it requires of the host " ..
            "failed: " .. tostring(answers) }
      end
      local present: mut {string:string} = {}
      local unmet: Unmet?
      for _, answer in ipairs(found) do
        if answer.kind == "present" then
          present[answer.name] = answer.key
        else
          local said = "requires " .. answer.name .. ": " .. answer.why
          local kind = answer.kind
          if kind ~= "refused" and host_names.promised(promises, answer.name) then
            said = said .. " (" .. (if leg == "" then "this run" else "the leg " .. leg end) ..
              " promises " .. answer.name .. ", so its absence is a failure)"
            kind = "refused"
          end
          if unmet == nil or UNMET_RANK[kind] > UNMET_RANK[unmet.kind] then -- checked: nil_not_allowed
            unmet = { kind = kind, why = said }
          end
        end
      end
      if rec.unmet[m.path] ~= nil then
        unmet = nil
      elseif unmet ~= nil then
        rec.unmet[m.path] = unmet
      else
        rec.answered[m.path] = present
      end
    end
  end
  return host
end

--- What every test's key is made of, read once before any test is
--- keyed: each selected module's closure and declarations, the stores
--- of the closures, and the host, system and launcher identities, then
--- frozen. Nil where it is, or why it cannot be: the runner stops with the
--- reason.
function test_key.gather(rec: Recording, from: Gather): string?
  local records, records_path, selected_modules = from.records, from.records_path, from.selected
  local identity = from.identity
  local by_path: mut {string:Module} = {}
  for _, m in ipairs(from.modules) do
    by_path[m.path] = m
  end
  local declaration_rows, declaration_trouble = records:rows(
    "SELECT path, file FROM inputs WHERE " .. analysis_schema.declaration("kind"))
  if declaration_rows == nil then return records_path .. ": " .. tostring(declaration_trouble) end
  local declarations: mut {string:string} = {}
  for _, row in ipairs(declaration_rows) do
    declarations[row:text(1)] = row:text(2)
  end
  for path in pairs(by_path) do
    rec.tree_names[#rec.tree_names + 1] = path
  end
  table.sort(rec.tree_names)
  rec.tree_declarations = declarations
  if not from.own_tree then
    local elsewhere: mut {string:{string}} = {}
    for path, m in pairs(by_path) do
      local names: mut {string} = {}
      for _, name in ipairs(m.requires) do
        if by_path[name] == nil then names[#names + 1] = name end
      end
      if #names > 0 then elsewhere[path] = names end
    end
    rec.required_elsewhere = elsewhere
  end
  -- A module the binary carries that is no module of the tree -- in a
  -- project's tree, the standard library's -- every key holds
  -- ([`library_digest`]): a worker may load one of those it is given ([`library_of`]).
  for name in pairs(rec.carried) do
    if by_path[name] == nil then rec.carried[name] = nil end
  end
  local edges, edges_trouble = projection_edges(from.database)
  if edges == nil then return edges_trouble end
  local type_only, declared_modules = edges.type_only, edges.declared_modules
  rec.type_only = type_only
  rec.declared_modules = declared_modules
  -- Only a sandboxed worker is held to the store and the files it is given: unsandboxed, it reads the real tree,
  -- which a key without the imports' sources would not follow.
  for _, m in ipairs(selected_modules) do
    rec.closures[m.path] = test_inputs.modules(m, by_path, declarations, type_only, declared_modules)
  end
  local noexec_probes: mut {string:string} = {}
  for _, m in ipairs(selected_modules) do
    local effective = test_inputs.effective(m, by_path, declarations, type_only, rec.sandbox, declared_modules)
    effective.cache_paths = caches_of(rec, m)
    test_inputs.resolve(effective, tree_roots(rec))
    if effective.unresolved == "" then
      effective.unresolved = test_sandbox.foreign_caches(effective.caches or {}, rec.sandbox, from.own_tree)
    end
    -- A host program the module grants comes with what it needs to start,
    -- each a host file its key holds by its contents.
    effective.host = host_program.complete(effective.host, test_sandbox.path)
    test_sandbox_probe.resolve_noexec(effective, rec.sandbox, noexec_probes)
    rec.effective[m.path] = effective
  end
  -- What an earlier run hashed, so a key reads none of it again
  -- ([`internal.build.declared_key`]).
  local remembered, remembered_trouble = records:rows(
    "SELECT path, signature, sha256 FROM digests")
  if remembered == nil then return records_path .. ": " .. tostring(remembered_trouble) end
  local earlier: mut {{string}} = {}
  for _, row in ipairs(remembered) do
    earlier[#earlier + 1] = row:texts()
  end
  local digests = declared_key.digests(from.root, earlier)
  rec.digests = digests
  -- What the run that started this one keyed the program as, which a run in a tree of its own would read whole.
  local seed = Env.read("COSMIC_TEST_LAUNCHER")
  if seed ~= nil then declared_key.seed_launcher(digests, seed) end
  -- A core that carries debug information, as the checked core does,
  -- is keyed by its image (internal.build.core_image): its DWARF names the
  -- directory musl was first built in, which moves between CI runs,
  -- and no test's verdict turns on it. A release core, stripped, keys
  -- as the binary names it.
  local host_image = Store.meta("host_image")
  local store_runtime = identity
  if host_image ~= nil and rec.runtime:sub(1, #identity) == identity then
    store_runtime = declared_key.runtime_identity(digests_of(rec), identity, host_image,
      Store.meta("runtime_basis") or "")
    rec.runtime = store_runtime .. rec.runtime:sub(#identity + 1)
  end
  rec.core = store_runtime
  -- A core that writes stores otherwise a test stands in for, in a tree
  -- not cosmic's own, so it can see the core move every store's address
  -- (internal/build/sandboxed_verdicts_test.tl): mixed into the stores' salt
  -- alone, never in its place.
  local store_core = Env.read("COSMIC_TEST_STORE_RUNTIME")
  if not from.own_tree and store_core ~= nil and store_core ~= "" then
    store_runtime = hex_sha256(store_runtime .. "\0" .. store_core)
  end
  rec.store_runtime = store_runtime
  -- The store of each selected module's closure, by its address, salted with
  -- the core above. A whole run takes out every other here.
  rec.projection = from.database
  local addressed, address_trouble = address_stores(rec, selected_modules, by_path, declarations)
  if not addressed then
    return "test: the stores of the test modules' closures: " .. address_trouble
  end
  if from.whole then
    sweep_stores(rec, rec.stores)
  else
    rec.others = { modules = from.modules, by_path = by_path, declarations = declarations }
  end
  -- The compiler a checked run's modules were compiled by
  -- ([`importer.compile`]'s `checks`).
  local compiled_with = GrammarMode.tool(from.tool)
  if from.checks then
    compiled_with = importer.checked_tool(compiled_with, true)
  end
  rec.compiler = compiled_with .. " " .. from.compiled_by
  local split = declared_key.host_split(digests_of(rec))
  rec.host, rec.host_rest = split.identity, split.rest
  local cpu = declared_key.host_cpu()
  -- A run in a tree of a project stands in for a processor of other features, as COSMIC_TEST_COMPILER_SALT does
  -- for a compiler (internal/build/sandboxed_verdicts_test.tl).
  local cpu_salt = Env.read("COSMIC_TEST_CPU_SALT")
  if not from.own_tree and cpu_salt ~= nil and cpu_salt ~= "" then
    cpu = hex_sha256(cpu .. "\0" .. cpu_salt)
  end
  rec.cpu = cpu
  rec.system = declared_key.system_identity(digests_of(rec))
  tool_of(rec)
  -- The runtime identity holds the core an artifact selects, not the
  -- launcher and manifest that selected it, which a test that does
  -- not run the program is keyed by nowhere else.
  local executable, _ = Proc.executable()
  if Store.meta("runtime_context") == "portable-v1" and executable ~= nil then
    rec.launcher = declared_key.launcher_identity(digests_of(rec), executable)
    rec.launcher_seed = declared_key.launcher_seed(digests_of(rec), executable)
  end
  -- Every test is keyed before any starts: one look at each input
  -- serves them all.
  declared_key.freeze(digests_of(rec))
  return nil
end

--- The compiler identities the running binary names: the one a tree is
--- compiled with (`tool`) and the one that compiled it (`compiled_by`),
--- which a verdict's key holds where its closure reads them
--- ([`declared_key.reads_compiler`]).
---
--- A compiler a test stands in for, in a tree not cosmic's own (`own_tree`
--- false), so it can see a compiler of another identity that makes the same
--- bytecode move only the keys of a closure that reads it, without a
--- binary of its own (internal/build/sandboxed_verdicts_test.tl): the tree is
--- compiled under it, and the run keys by it.
function test_key.compiler_identity(own_tree: boolean): Compiler
  local tool = Store.meta("compiler") or ""
  local compiled_by = Store.meta("compiled_by") or ""
  local compiler_salt = Env.read("COSMIC_TEST_COMPILER_SALT")
  if not own_tree and compiler_salt ~= nil and compiler_salt ~= "" then
    tool = hex_sha256(tool .. "\0" .. compiler_salt)
    compiled_by = tool
  end
  return { tool = tool, compiled_by = compiled_by }
end

--- The runtime of the running binary ([`Runtime`]), or nil and why where
--- the binary names none or its data tables cannot be digested.
---
--- Every verdict is keyed on the data tables the binary carries too
--- ([`schema.tables_digest`]): `cosmic pack --refresh` replaces its zones and
--- roots without moving its runtime identity, and a test that read one
--- could fail on the refreshed binary. Every test, not only one that
--- read a table: that read goes through `Store`'s own connection, which
--- no observation sees, and a refresh is rare enough that running
--- everything once after one costs little. Computed here from the
--- binary's own rows rather than taken from anything it records of
--- them, which a refresh or a writer that did not know to update it
--- would leave stale.
function test_key.runtime_of(): Runtime?, string
  local identity = Store.meta("runtime") or ""
  if identity == "" then
    return nil, "the running binary names no runtime identity"
  end
  local tables, tables_trouble = binary_tables()
  if tables == nil then
    return nil, "the running binary's data tables: " .. tables_trouble
  end
  return { identity = identity, runtime = identity .. " tables " .. tables }, ""
end

--- `runtime` with the part a sandboxed run adds: the code that makes a worker's policy. The
--- runtime holds what every worker's policy has alike, the isolation and
--- the promises ([`test_policy.common`]), and that code (`made`, the
--- digests of the harness's modules), so an edit to a grant runs the
--- tests again without a bump of the epoch. A verdict so reached is kept
--- apart from one reached without a sandbox, by a runtime of its own, so
--- neither stands for the other.
function test_key.sandboxed_runtime(runtime: string, made: {string:string}): string
  return runtime .. " sandboxed policy " ..
    hashing.hex_sha256(test_policy.common() .. "\0" ..
        (made["internal.build.test_policy"] or "") .. "\0" .. (made["internal.build.test_sandbox"] or ""))
end

--- `runtime` for a run whose workers are not sandboxed: the pinned
--- COSMIC_TEST_SANDBOX and the " sandboxed" mark of the other already
--- tell these verdicts from a sandboxed run's; the tag says so in the key
--- itself (internal/build/declared_unenforced_test.tl).
function test_key.declared_runtime(runtime: string): string
  return runtime .. " declared"
end

--- A finished test whose verdict waits to be kept ([`test_key.keep`]).
local record Waiting
  rec: Recording
  job: Job
  judged: Judged
  elapsed: integer
end

--- The finished tests of the run this process makes whose verdicts are not kept yet, in the order they ended.
--- A run begins with none ([`test_key.begin`]): what a run that an error ended left here is not the next one's.
local waiting: mut {Waiting} = {}

--- The most finished tests that wait for one look at their inputs: what a run ended with no chance to keep
--- them (a kill no guard catches) loses of its verdicts, and they run again.
local waiting_most <const> = 64

--- Sets what every key of the run holds of the harness and the runtime
--- on its recording: the runtime, whether workers are sandboxed, the
--- epoch, the timeout, the salt of the stores' addresses and the modules
--- a worker's loads are held to.
---
--- An edit to the code that writes a closure store a test stands in
--- for, in a tree not cosmic's own, so it can see one that writes the
--- same bytes move no key without a binary of its own
--- (internal/build/sandboxed_verdicts_test.tl): mixed into the salt, never in
--- its place, so one address still names one store's bytes.
function test_key.begin(rec: Recording, from: Begin)
  waiting = {}
  rec.runtime = from.runtime
  rec.sandbox = from.sandbox
  local digest = from.harness.digest
  -- A run in a tree of a project stands in for an edit to the harness, as COSMIC_TEST_STORE_SALT does for the
  -- store's writer (internal/build/sandboxed_verdicts_test.tl).
  local harness_salt = Env.read("COSMIC_TEST_HARNESS_SALT")
  if not from.own_tree and harness_salt ~= nil and harness_salt ~= "" then
    digest = hex_sha256(digest .. "\0" .. harness_salt)
  end
  rec.epoch = test_key.harness_part(from.epoch, digest)
  rec.timeout_ns = from.timeout_ns
  rec.slowdown = from.slowdown
  rec.store_salt = from.harness.store_salt
  rec.carried = from.harness.carried
  if rec.checks then
    -- The hooks and the judge of a checked run are the code of internal.build.test_worker, which the harness's digest
    -- holds already; its own digest stands in the checked part too, which a project's run varies
    -- (COSMIC_TEST_HOOKS_SALT) without a binary of its own.
    local hooks = assert(from.harness.modules["internal.build.test_worker"], "the harness names no digest of internal.build.test_worker")
    -- A run in a tree of a project stands in for an edit to the hooks, as COSMIC_TEST_COMPILER_SALT does for a
    -- compiler (internal/build/sandboxed_verdicts_test.tl).
    local hooks_salt = Env.read("COSMIC_TEST_HOOKS_SALT")
    if not from.own_tree and hooks_salt ~= nil and hooks_salt ~= "" then
      hooks = hex_sha256(hooks .. "\0" .. hooks_salt)
    end
    rec.checks_part = GrammarMode.checks_format .. "\0" .. hooks
  end
  local store_salt = Env.read("COSMIC_TEST_STORE_SALT")
  if not from.own_tree and store_salt ~= nil and store_salt ~= "" then
    rec.store_salt = hex_sha256(rec.store_salt .. "\0" .. store_salt)
  end
end

--- The identities of the other hosts, of this host's rest but for its
--- features (`rec.host_rest`), whose verdicts the shared cache holds
--- ([`shared_verdicts.hosts_like`]), looked up once a run. A cache that
--- cannot say names none.
local function foreign_hosts(rec: Recording): {string}
  local hosts = rec.foreign_hosts
  if hosts == nil then
    hosts = {}
    local shared = rec.shared
    if shared ~= nil then
      local found, trouble = shared_verdicts.hosts_like(shared, assert(rec.host_rest), assert(rec.host))
      if found == nil then drop_shared(rec, trouble) else hosts = found end
    end
    rec.foreign_hosts = hosts
  end
  return hosts
end

--- Keys the test `id` of `m` and looks its verdict up. A test is keyed by
--- what it is given, and runs unless a verdict under that key passed, here
--- (`verdicts`, by key) or in another checkout -- or it is `forced`, by
--- --all or COSMIC_TEST_ALL, or reaches a network beyond loopback, which no
--- key holds. A checked run stands on verdicts of its own kind, held apart by
--- the `checks` part of the key; a test that met a violation keeps none, so
--- it runs again and reports it again ([`test_key.keep`]). None is assumed. The shared
--- verdicts are asked only where the run `consult`s them and nothing here
--- settles the test.
---
--- Where the run `accept_foreign`s, a test no verdict covers under
--- this host's key is looked up under the key it would have had on each
--- other host the cache names of this host's rest but for its kernel,
--- the identity that host stamped its rows with: the same key in every
--- other input, as this host works each out, so the row is the test's
--- verdict of this tree, closure, epoch and runtime, reached on a host
--- of another kernel. The key found is then the lookup's, and the row
--- stays under it: no row is made under this host's key, so a run that
--- does not accept them finds none. The hosts are tried in sorted
--- order and the first row found settles it: a pass on any like host
--- stands even if another like host failed the same key, as a failing
--- row is deleted, not kept as a mark. That failure is its own run's,
--- which fails CI there.
function test_key.lookup(rec: Recording, m: Module, id: string,
                         verdicts: {string:Verdict}, forced: boolean?,
                         consult: boolean?): Lookup
  local force: boolean = forced == true
  local key = declared_of(rec, m, id)
  local own = if key ~= nil then verdicts[key] else nil end
  local elsewhere: shared_verdicts.Found? = nil
  local asked = false
  local rec_shared = rec.shared
  if key ~= nil and not force and own == nil and consult == true and rec_shared ~= nil then
    local answer, trouble = shared_verdicts.declared(rec_shared, key)
    if answer == nil and trouble ~= "" then drop_shared(rec, trouble) end
    elsewhere = answer
    asked = true
    if answer == nil and rec.accept_foreign then
      -- Under another host's key, every other input as this host keys it.
      for _, other in ipairs(foreign_hosts(rec)) do
        local foreign = declared_of(rec, m, id, other)
        local seen: shared_verdicts.Found? = nil
        local seen_trouble = ""
        local shared = rec.shared
        if foreign ~= nil and shared ~= nil then
          seen, seen_trouble = shared_verdicts.declared(shared, foreign)
          if seen == nil and seen_trouble ~= "" then drop_shared(rec, seen_trouble) end
        end
        if seen ~= nil then
          key, elsewhere = foreign, seen
          break
        end
      end
    end
  end
  local outcome: Outcome = "share"
  if key == nil or force or (own ~= nil and not own.passed) or
      (own == nil and elsewhere == nil) then
    outcome = "run"
  elseif own ~= nil then
    outcome = "stand"
  end
  local rest_key: string? = nil
  local kept_as: shared_verdicts.Kept? = nil
  local read_as: shared_verdicts.Read? = nil
  if outcome == "run" and key ~= nil then
    -- Only where no verdict is held under its key: a failure kept there, or one forced (`--all`) whose record of
    -- what it read is still to be forgotten, is never stood over. A forced run keeps or forgets that record too.
    local seen = observed_lookup(rec, m, id, not force and own == nil and elsewhere == nil, consult == true)
    rest_key = seen.rest_key
    -- A pass that stands on the modules it read: kept under its whole key as this checkout's own.
    if seen.own ~= nil then own, outcome = seen.own, "stand" end
    local found, read = seen.elsewhere, seen.read
    if found ~= nil and read ~= nil then
      elsewhere, outcome = found, "share"
      kept_as = { key = key, test = id, packed = { found.kept }, elapsed_ns = found.elapsed_ns }
      read_as = { rest_key = read.rest_key, names = read.names, digest = read.digest, verdict = key }
    end
  end
  return { key = key, own = own, elsewhere = elsewhere, asked = asked, outcome = outcome, rest_key = rest_key,
    kept_as = kept_as, read_as = read_as }
end

--- The job of a test whose `found` lookup says to run it. It is keyed by
--- what the lookup keyed it by, and no other key: its verdict is kept
--- under that ([`test_key.keep`]).
function test_key.job_of(found: Lookup, m: Module, name: string, id: string): Job
  assert(found.outcome == "run", "a job is made of a lookup that says to run it")
  return { m = m, name = name, id = id, declared = found.key, rest_key = found.rest_key }
end

--- Keeps, as this run's own, the passing verdict this checkout held under
--- the key of a test whose `found` lookup says it stands. True where it
--- did, or false and why.
function test_key.stand_verdict(rec: Recording, found: Lookup): boolean, string
  assert(found.outcome == "stand", "a verdict stands only where its lookup says so")
  local key, stood = assert(found.key), assert(found.own)
  rec.owed.used[#rec.owed.used + 1] = key
  return test_key.record_verdict(rec.records, key, true, stood.run_at_ns, rec.run,
    stood.elapsed_ns)
end

--- Keeps, as this run's own, the passing verdict another checkout reached
--- under the key of a test whose `found` lookup says to share it, so a
--- later run of this checkout stands on it without the shared cache. True
--- where it did, or false and why.
function test_key.share_verdict(rec: Recording, found: Lookup): boolean, string
  assert(found.outcome == "share", "a verdict is shared only where its lookup says so")
  local key, elsewhere = assert(found.key), assert(found.elsewhere)
  local kept_as, read_as = found.kept_as, found.read_as
  if kept_as ~= nil and read_as ~= nil then
    -- Reached under another key: the shared verdicts hold it under this one from here.
    rec.owed.kept[#rec.owed.kept + 1] = kept_as
    local reads = rec.owed.reads or {}
    reads[#reads + 1] = read_as
    rec.owed.reads = reads
  else
    rec.owed.used[#rec.owed.used + 1] = key
  end
  return test_key.record_verdict(rec.records, key, true, rec.run_at_ns, rec.run,
    elsewhere.elapsed_ns)
end

--- Whether a checked run's worker met no violation: its report holds no row and no more went unrecorded. No
--- report is a worker that met none.
function test_key.met_nothing(report: worker.Report?): boolean
  if report == nil then return true end
  return #(report.violations or {}) == 0 and (report.dropped or 0) == 0
end

--- How a finished job's worker is judged ([`internal.build.test_worker`]'s
--- `judge`): what it reported, or the failure that says why there is no
--- report to go by (`trouble`, the `result` of its process, `refused` where
--- its test was refused before it started); a test whose host cannot check
--- it (`unavailable`, with why) is a pass that checked nothing. A key
--- holds what a worker runs by [`worker.loads`] and the test's closure, so
--- a worker that ran a module of the tree the tool carries beyond both
--- fails its test.
---
--- A pass the test said it could not check ([`Test.skip`]) is a skip, and
--- one that made no call to `assert` is unchecked, which a held run fails
--- (an example, `*_example.tl`, shows how code is used and is not held to
--- it: it passes by running). Neither is kept as a verdict, pass or fail,
--- so it runs again on the next run -- and on a host that can check it,
--- whose key differs, as its own.
function test_key.judge(rec: Recording, job: Job, result: Child.Result?,
                        trouble: string, refused: boolean?,
                        unavailable: string?): Judged
  local judgement: worker.Judgement
  if unavailable ~= nil then
    judgement = { passed = true, skipped = unavailable, message = "" }
  else
    judgement = worker.judge({
      result = result, trouble = trouble, timeout_ns = timeout_ns_of(rec, job.m),
      sandboxed = rec.sandbox, refused = refused == true,
      carried = rec.carried,
      closure = closure_set(rec, job.m),
      checks = rec.checks, waited = job.waited,
    })
    -- What a worker read is this run's too, where a test started it: the worker, started to tell its reads in its
    -- report alone (core/coverage.c), told all of them there or is a read of every module.
    local report = judgement.report
    local loads = if report ~= nil then report.child_loads else nil end
    if loads ~= nil then
      worker.fold(loads)
    elseif refused ~= true then
      worker.fold({ processes = 0, modules = {}, all = "a worker ended before it reported its reads" })
    end
  end
  local passed, message = judgement.passed, judgement.message
  local skipped = ""
  local unavailable_reason = judgement.skipped
  if passed and unavailable_reason ~= nil then skipped = unavailable_reason end
  if skipped ~= "" then
    -- A reason may carry what a failed start printed: the report lists
    -- one line each.
    skipped = skipped:match("^[^\n]+") or "the host refused what the test is about"
    message = "skipped: " .. skipped
  end
  local unchecked = passed and judgement.unchecked == true and job.m.kind == "test"
  if unchecked and rec.held then
    passed = false
    message = "made no call to assert, so its pass shows only that it did not raise" ..
      " (a held run fails that)\n  to fix: assert what it exists to show, a helper that" ..
      " checks through error or pcall calling assert; where this host cannot check it," ..
      " declare `requires` or call Test.skip(reason)"
  end
  -- A skip that names a requirement the leg promises is a failure, as a module that requires it is: the leg
  -- promised the host has what the test found missing.
  if passed and skipped ~= "" then
    for need in (judgement.skip_needs or ""):gmatch("[^,]+") do
      if host_names.promised(rec.promises, need) then
        passed = false
        message = "skipped for " .. need .. ", which " .. (if rec.leg == "" then "this run" else "the leg " .. rec.leg end) ..
          " promises, so its absence is a failure (" .. skipped .. ")"
        skipped = ""
        break
      end
    end
  end
  -- A checked run keeps no verdict of a test that met a violation: it runs again every time, so every run
  -- reports it: the count of violations a standing run prints is then the whole run's.
  local report = judgement.report
  local clean = not rec.checks or test_key.met_nothing(report)
  return { report = report, passed = passed, message = message, skipped = skipped,
    unchecked = unchecked, deliberate = judgement.deliberate or "",
    checked = skipped == "" and not unchecked, clean = clean }
end

--- Whether the test `id` of `m` still reaches `key`, the one it was
--- keyed by before it started: its declared inputs must be as they were,
--- or the verdict describes no one state of them, and is not kept.
local function holds(rec: Recording, m: Module, id: string,
                     key: string?): boolean
  return key ~= nil and declared_of(rec, m, id) == key
end

--- Keeps what one finished `job` reached under its key (`job.declared`,
--- [`test_key.job_of`]; nil for one with none, which is kept under none and
--- runs every time), as it was `judged`: `judged.passed` is what its
--- verdict is, `judged.checked` whether it checked something, and the
--- worker's report, which a pass kept for the shared verdicts needs.
--- `elapsed` is its time. A verdict is kept only for a test that checked,
--- under a key it still reaches: its declared inputs must be as they were
--- before it started ([`holds`]), or the verdict describes no one state of
--- them. One that failed with its inputs moved while it ran describes no
--- one state of them, but may be of the one it started from, and a pass
--- kept under that key would stand for it: gone.
local function keep_now(rec: Recording, job: Job, judged: Judged, elapsed: integer)
  local id, key = job.id, job.declared
  -- A pass that met a violation is kept as a failure is: no verdict of it stands, and a verdict that stood under
  -- its key goes.
  local passed, checked = judged.passed and judged.clean, judged.checked
  local held = holds(rec, job.m, id, key)
  if key ~= nil and held and checked then
    local saved, save_trouble = test_key.record_verdict(rec.records, key, passed,
      rec.run_at_ns, rec.run, elapsed)
    if not saved then
      rec.errors[#rec.errors + 1] = id .. ": verdict: " .. save_trouble
    end
  elseif key ~= nil and not passed then
    -- Its inputs moved while it ran, so the failure is of no one state
    -- of them -- but it may be of the one it started from, and a pass
    -- kept under that key would stand for it: gone.
    local saved, save_trouble = rec.records:run("DELETE FROM verdicts WHERE key = ?1",
      { text(key) })
    if not saved then
      local said = id .. ": verdict: " .. tostring(save_trouble)
      rec.errors[#rec.errors + 1] = said
    end
  end
  -- A pass another run shared under its key goes too where it failed.
  if key ~= nil and not passed then
    rec.owed.failed[#rec.owed.failed + 1] = key
  elseif key ~= nil and passed and checked and held and judged.report ~= nil then
    rec.owed.kept[#rec.owed.kept + 1] = { key = key, test = id,
      packed = assert(rec.packed_by_test[id], "a reported test's hits are taken"), elapsed_ns = elapsed }
  end
  local rest_key = job.rest_key
  if rest_key ~= nil then
    observed_keep(rec, id, rest_key, key, passed and checked and held, judged.report, elapsed)
  end
end

--- Keeps the verdict of every test that waits ([`test_key.keep`]), each as [`keep_now`] keeps one, under one look
--- at each declared input: every one of them ended before this look, so what it finds is what each would find
--- of its own, later, and a module's inputs are digested once for all of its tests among them. The runner
--- calls it once no test is left to collect, however the run ended.
function test_key.keep_waiting(rec: Recording)
  if #waiting == 0 then return end
  local taken = waiting
  waiting = {}
  local digests = rec.digests
  if digests ~= nil then declared_key.freeze(digests) end
  for _, one in ipairs(taken) do
    keep_now(one.rec, one.job, one.judged, one.elapsed)
  end
  if digests ~= nil then declared_key.thaw(digests) end
end

--- Has the verdict of one finished `job` kept, as it was `judged`, with its time `elapsed` ([`keep_now`]): not
--- at once, but with those of the tests that end after it, up to `waiting_most`, under one look at their inputs
--- ([`test_key.keep_waiting`]). The look comes after the test ended, which is all its verdict asks of it: an
--- input that moved while it ran has moved by then, and one that moves in between costs a verdict that could
--- have been kept. An input moved and put back before the look is not seen, whenever the look comes.
function test_key.keep(rec: Recording, job: Job, judged: Judged, elapsed: integer)
  waiting[#waiting + 1] = { rec = rec, job = job, judged = judged, elapsed = elapsed }
  if #waiting >= waiting_most then test_key.keep_waiting(rec) end
end

--- Ends the keying of a run: writes one store again to hold it to the
--- digest the run keyed its tests by, but where the run `runs` no test and
--- `records` says that nothing moved since the last sample
--- ([`hold_sample`]), takes out the
--- database the stores were extracted with, and lets each key look at its
--- inputs again, since a verdict is kept only under a key its inputs still
--- reach once its test has run.
function test_key.close_keying(rec: Recording, records: Sqlite.Handle, runs: boolean)
  hold_sample(rec, records, runs)
  drop_extraction(rec)
  declared_key.thaw(digests_of(rec))
end

--- Takes out the stores no module of the tree names, as this run addresses them, after a run of some of its modules
--- ([`sweep_stores`]), which [`test_key.gather`] left: only where the run wrote a store, so that a run which wrote none
--- addresses no module it did not select. What a run cut short wrote waits for the next that writes one, or the next
--- of every module. A run of the other mode, sandboxed or checked, addresses every store apart, so it takes out this
--- one's too, and each is written again.
function test_key.sweep_others(rec: Recording)
  local others, basis = rec.others, rec.basis
  if others == nil or basis == nil or rec.written + rec.sealed_written == 0 then return end
  local stores: mut {string:string} = {}
  for _, m in ipairs(others.modules) do
    if has_store(m) then
      local names = rec.closures[m.path] or
        test_inputs.modules(m, others.by_path, others.declarations, rec.type_only, rec.declared_modules)
      local kind = test_inputs.store_kind(m, others.by_path, others.declarations, rec.type_only, rec.sandbox,
        rec.declared_modules)
      stores[m.path] = address_of(rec, basis, m, names, kind)
    end
  end
  sweep_stores(rec, stores)
end

--- Keeps in the working database `records` what a sandboxed run hashed,
--- for the next to look up by `lstat`: a run of the `whole` tree keeps
--- only what it looked at, and one of some of it adds to what the rest
--- looked at before. True where it did, or false and why.
function test_key.persist_digests(records: Sqlite.Handle, rec: Recording,
                                  whole: boolean?): boolean, string
  local digests = rec.digests
  if digests ~= nil and digests.read > 0 then
    local kept, keep_trouble = true, ""
    if whole == true then
      local cleared, clear_trouble = records:exec("DELETE FROM digests")
      if not cleared then kept, keep_trouble = false, tostring(clear_trouble) end
    end
    for _, row in ipairs(if kept then declared_key.kept(digests) else {} end) do -- checked: literal_needs_type
      if kept then
        local inserted, insert_trouble = records:run(
          "INSERT OR REPLACE INTO digests (path, signature, sha256) VALUES (?1, ?2, ?3)",
          { text(row[1]), text(row[2]), text(row[3]) })
        kept, keep_trouble = inserted == true, if inserted then "" else tostring(insert_trouble) end
      end
    end
    if not kept then return false, keep_trouble end
  end
  return true, ""
end

--- A worker that could not be started ([`test_key.prepare`]).
local function cannot(trouble: string, refused: boolean, unavailable: string?): Prepared
  return { command = nil, trouble = trouble, refused = refused, unavailable = unavailable }
end

--- One start of a job's worker ([`test_key.prepare`]): what it is given, and what each step sets as it goes, in
--- the shape [`worker.invocation`] takes. A step that fails returns why ([`cannot`]); one that succeeds returns nil.
local record Starting
  rec: Recording
  job: Job
  --- How this program is started again ([`worker.program`]).
  start: Proc.Relaunch
  scratch: string
  effective: test_inputs.Effective
  --- The environment, root, scratch directory and directory the worker starts in. Sandboxed, the worker has the
  --- tree at /tree, where it runs, and its scratch directory at [`test_sandbox.scratch`].
  mut env: {string:string}
  mut root: string
  mut inside: string
  mut cwd?: string
  --- The store its worker attaches ([`worker.Invocation`]'s `store`).
  mut attached?: string
  --- The sealed database of its closure its worker runs on ([`sealed_for`]): nil for none.
  mut sealed?: string
  mut hold: worker.Hold
  mut policy?: Sandbox.Policy
  --- The restriction a worker held "forbid" puts up ([`internal.build.test_hold`]), as `--hold` carries it.
  mut hold_text?: string
  --- How the worker itself is started: `start`, or the core on `sealed`.
  mut started: Proc.Relaunch
  mut relay?: worker.Relay
end

--- Places a sandboxed worker: the store and sealed database it is given, its sandbox's plan, kept from an earlier
--- job of its module where there is one, and the environment and root the plan gives it.
local function place_sandboxed(s: Starting): Prepared?
  local rec, job, scratch, effective = s.rec, s.job, s.scratch, s.effective
  local store, store_trouble = given_store(rec, job.m)
  if store == nil and store_trouble ~= "" then
    return cannot(store_trouble, false, nil)
  end
  -- A worker that runs on a sealed database is given no artifact: it
  -- starts the core on that database, which grants the file itself.
  local sealed, sealed_trouble = sealed_for(rec, job.m)
  if sealed == nil and sealed_trouble ~= "" then
    return cannot(sealed_trouble, false, nil)
  end
  s.sealed = sealed
  if sealed == nil and effective.lua == true and not effective.store and not effective.tool then
    local launched, _ = Proc.relaunch()
    local why = if (launched == nil or launched.argv[2] ~= "--artifact" or launched.argv[3] == nil) then
      "this program is no portable artifact to take its database from" else
      "it is given no closure store to seal" end
    return cannot("its module declares lua, so what its tests start runs a sealed " ..
        "database of its closure, which cannot be made: " .. why, false, nil)
  end
  local kept = rec.plans[job.m.path]
  local plan: test_sandbox.Plan
  if kept ~= nil then
    plan = test_sandbox.rebind(kept.plan, kept.scratch, scratch, effective)
  else
    plan = test_sandbox.plan(rec.root, scratch, effective, worker_view(), store, rec.projection)
    if plan.trouble == "" then rec.plans[job.m.path] = { plan = plan, scratch = scratch } end
  end
  if plan.over > 0 then
    return cannot("its sandbox would give it " .. plural.count(plan.over, "path") ..
        " more than the most one holds", false, nil)
  end
  if plan.trouble ~= "" then
    return cannot(plan.trouble, true, nil)
  end
  job.plan = plan
  -- Where its sandbox gives it the store, whichever that is.
  s.attached = plan.store
  if plan.own_scratch then
    -- Its worker makes its directory in a tmpfs of its own, where no
    -- host directory is in its root: the runner keeps none, and nothing
    -- is left of it once the worker ends.
    local gone, gone_trouble = Fs.remove_tree(scratch)
    if not gone then
      return cannot("could not remove its unused directory: " ..
          tostring(gone_trouble), false, nil)
    end
    job.scratch, job.tmp, job.own_scratch = nil, nil, true
  end
  s.env = plan.env
  -- The worker starts in the root of its sandbox, which has no tree to
  -- start in until the worker enters it ([`worker.run`]).
  s.root, s.inside, s.cwd = test_sandbox.tree, test_sandbox.scratch, "/"
  return nil
end

--- Places an unsandboxed worker.
---
--- Unsandboxed, the worker is given the environment its key holds
--- (the pinned variables, its declared ones and the host's cores
--- cache: [`view_of`]) with TMPDIR its scratch directory, as a sandbox gives it at
--- [`test_sandbox.scratch`]. The key names that, not this path, which
--- is new every run. Nothing holds it to the rest of what it declares.
---
--- It sees the tree where it is, not at /tree, so its key holds that
--- path ([`declared_of`], [`declared_key.Spec`]'s `tree`): a verdict
--- that turns on it stands only in a checkout at the same path. No
--- host this runs on can give it the tree at a fixed path instead:
--- a bind mount needs the user namespace a sandbox would have had,
--- and a link at a fixed name is resolved by `getcwd` and `realpath`
--- to the tree's own path.
---
--- A test that declares loopback addresses is keyed as offline, as
--- a sandbox runs it, but here runs online, in the host's network
--- namespace: a reach past loopback goes unnoticed here, and a Linux
--- leg's sandbox, which runs it offline, is what fails it.
---
--- It attaches the store of its closure, as a sandbox gives it at its
--- build directory's cosmic.db ([`given_store`]), and runs the core on the sealed
--- database of its closure ([`sealed_for`]); nothing keeps it from the
--- program's own file, which only a sandbox hides.
--- TODO: hand that store on to what the test starts, once a cosmic
--- run can be told which store to read in place of its tree's
--- projection (a variable cmd.cosmic.tree_root reads): today a process
--- the test starts, which a sandbox would give the closure store in
--- place of the projection, reads the whole projection, which its key holds
--- only by the closure store's bytes; a Linux leg's sandbox
--- enforces what macOS trusts.
local function place_unsandboxed(s: Starting): Prepared?
  local rec, job, scratch = s.rec, s.job, s.scratch
  local store, store_trouble = given_store(rec, job.m)
  if store == nil and store_trouble ~= "" then
    return cannot(store_trouble, false, nil)
  end
  s.attached = store or rec.projection
  -- Unsandboxed too it starts the core on the sealed database of its
  -- closure, so what it and its starts read of the program is what its
  -- key holds; only a sandbox keeps it from the program's own file.
  local sealed, sealed_trouble = sealed_for(rec, job.m)
  if sealed == nil and sealed_trouble ~= "" then
    return cannot(sealed_trouble, false, nil)
  end
  s.sealed = sealed
  local homed, home_trouble = test_sandbox.unenforced_home(rec.root, scratch)
  if not homed then
    return cannot(home_trouble, false, nil)
  end
  s.env = test_sandbox.unenforced_environment(worker_view(), s.effective, scratch, rec.root)
  return nil
end

--- How a sandboxed worker is held, and the policy it is started under.
---
--- Sandboxed, a worker whose module does not declare `tool` may not
--- run this program ([`internal.build.test_hold`]): what it would run
--- is no input of its test's key; and one whose module does not
--- declare `nests` may not make a root of its own ([`hold_of`]), which
--- every process it starts learns from its environment
--- ([`confine.held_variable`]).
local function police(s: Starting): Prepared?
  local given: mut {string:string} = {}
  for name, value in pairs(s.env) do
    given[name] = value
  end
  given[confine.held_variable] = s.hold ~= "none" and s.job.m.path or nil -- checked: and_ternary
  s.env = given
  -- The grants hold the worker from its first instruction, but the core it
  -- is started from must be run to start it, so a worker whose module does
  -- not declare `tool` still restricts itself from running the program
  -- again ([`internal.build.test_hold`]).
  -- A worker that may run the program has nothing more to put up: the
  -- ruleset the policy puts up already refuses it every mount.
  if s.hold == "mounts" then s.hold = "none" end
  local made, made_trouble = policy_of(s.rec, s.job)
  if made == nil then
    return cannot(made_trouble, true, nil)
  end
  local sealed = s.sealed
  s.policy = { ...made, setup = {
    tmp = (made.setup or {}).tmp, database = if sealed ~= nil then { path = sealed } else nil end,
  } }
  -- Merged once for both checks: a merge is most of what they cost, about 1 ms a worker.
  local merged, merge_trouble = Sandbox.union(made)
  if merged == nil then
    return cannot("its sandbox " .. tostring(merge_trouble), false, nil)
  end
  local held = test_policy.held_merged(merged)
  if held ~= "" then
    return cannot("its sandbox " .. held, false, nil)
  end
  if s.hold == "forbid" then
    local hold_text, text_trouble = test_hold.encode(test_hold.of_merged(merged,
      if s.job.own_scratch == true then test_sandbox.scratch else nil end))
    if hold_text == nil then
      return cannot(text_trouble, true, nil)
    end
    s.hold_text = hold_text
  end
  return nil
end

--- The environment `s` starts its worker with, with this run's
--- [`State.Recording`]'s `launcher_seed` as COSMIC_TEST_LAUNCHER where
--- the worker may run this program whole ([`tool_use`]), so a `cosmic
--- test` it starts takes it rather than read and hash the program again,
--- and the digest of the program's database its sealed databases are
--- kept by ([`State.Sealing`]'s) as COSMIC_TEST_SEALING, so that run does
--- not hash the database again either ([`test_key.sealing_digest`]); only
--- once a sealed worker of this run has made [`State.Sealing`], so a worker
--- started before then gives its nested run none, which hashes it.
--- No key holds either ([`test_key.worker_environment`]): each names the
--- program by what `stat` said of its file and a digest its bytes give,
--- which a run that finds the file otherwise reads and digests itself.
local function launcher_env(s: Starting): {string:string}
  local seed = s.rec.launcher_seed
  local use = tool_use(s.rec, s.job.m)
  if seed == nil or (use ~= "declared" and use ~= "allowed") then return s.env end
  local given: mut {string:string} = {}
  for name, value in pairs(s.env) do
    given[name] = value
  end
  given["COSMIC_TEST_LAUNCHER"] = seed
  local sealing = s.rec.sealing
  if sealing ~= nil and sealing.artifact_said ~= "" then
    given["COSMIC_TEST_SEALING"] = sealing.artifact_said .. " " .. sealing.program_digest
  end
  return given
end

--- How a worker on a sealed database is started: as the core on it, with no
--- launcher, artifact or descriptor of the program's: a sandboxed one by
--- this program's name, which its policy's `database` makes the core
--- ([`Child.start`]); an unsandboxed one by the core itself.
local function start_sealed(s: Starting, sealed: string): Prepared?
  if s.rec.sandbox then
    local executable, executable_trouble = Proc.executable()
    if executable == nil then
      return cannot("this program's name: " .. tostring(executable_trouble), false, nil)
    end
    s.started = { argv = { executable }, env = {}, fds = {} }
  else
    s.started = { argv = { s.start.argv[1], "--database", sealed }, env = {}, fds = {} } -- checked: index_may_be_nil
  end
  return nil
end

--- The stream a worker that forks for `forks` reports on, where it can fork.
---
--- A worker forks for its module's tests only where one after another can be given what each is promised: where
--- a sandbox holds it, so that all it can write is its sandbox's /tmp, or its scratch directory alone where that
--- is the host's (as it is for a module that declares `noexec`, whose /noexec is a bind of a directory in it),
--- which its worker puts back between tests (the host caches a module declares apart, which every worker shares
--- as it is), a Landlock ruleset holds it (its policy's, where it may run this program; one whose module declares
--- `nests` has none), and this host's Landlock scopes signals.
---
--- The tests of a module that declares `loopback` share its worker's network. A worker goes on to the next test only
--- once the last left no process, and so no socket any process holds: what a test can meet of an earlier one's is a
--- connection the kernel is still closing (TIME_WAIT), as in an unsandboxed run. A listener takes the port of one
--- its server closed first all the same (core/socket.c's SO_REUSEADDR); one its client closed first holds only the
--- port the kernel chose for that client.
---
--- TODO: fork in an unsandboxed run (macOS, COSMIC_TEST_SANDBOX=0), once a worker there can tell that a test left
--- no process running, which a pid namespace of its own tells a sandboxed one.
local function relay_for(s: Starting): Prepared?
  local declares = s.effective
  local scoped, _ = worker.forks_here()
  if s.rec.sandbox and declares.nests ~= true and scoped then
    local made_relay, relay_trouble = worker.relay()
    if made_relay == nil then
      return cannot("a stream for its worker's reports: " .. relay_trouble, false, nil)
    end
    s.relay = made_relay
  end
  return nil
end

--- What a job's worker is given, and the command that starts it: its
--- directory, the sandbox's plan of its paths and environment, how it is
--- held, the policy it is started under and the sealed database it runs
--- on, as [`worker.invocation`] takes them. The program it starts is
--- [`worker.program`]'s and its deadline the module's timeout, which its
--- key holds ([`timeout_ns_of`]). The job's `started_ns` is set before it is
--- called, since a failure is reckoned from it. With `forks`, the names of the module's tests to run, the worker
--- is one that runs each in a copy of itself, where it can ([`Prepared.relay`]); where it cannot, it is the worker
--- of `job`'s one test all the same.
function test_key.prepare(rec: Recording, job: Job, forks?: {string}): Prepared
  local start, start_trouble = worker.program()
  if start == nil then
    return cannot("the test runner cannot find itself: " .. start_trouble, false, nil)
  end
  local scratch, tmp_trouble = test_key.scratch()
  if scratch == nil then
    return cannot("could not make a temporary directory: " .. tmp_trouble, false, nil)
  end
  job.scratch = scratch
  job.tmp = scratch .. "/tmp"
  -- A root runner's unsandboxed test starts children as a user that owns none of its files, so that user must be able
  -- to search down to what such a child is granted beneath the scratch directory. Search alone, on the two directories
  -- made here: what is above them is the caller's, and stays as it is.
  -- TODO: the failures left in a root caller's unsandboxed run (grants of directories a test makes, the build database
  -- under a private home, tests that need the sandbox and do not skip) wait on a change to each of those tests.
  if not rec.sandbox and sys.getuid() == 0 then
    searchable.enter(scratch)
    searchable.enter(scratch .. "/real")
  end
  local declares_trouble = unresolved(rec, job.m)
  if declares_trouble ~= "" then
    return cannot(declares_trouble, true, nil)
  end
  local effective = rec.effective[job.m.path]
  if effective.noexec == true and effective.noexec_ready ~= true then -- checked: nil_not_allowed*2
    return cannot("", false, effective.noexec_trouble) -- checked: nil_not_allowed
  end
  local s: Starting = {
    rec = rec, job = job, start = start, scratch = scratch, effective = effective, -- checked: nil_not_allowed
    env = worker_view(), root = rec.root, inside = scratch, hold = "none", started = start,
  }
  local failed = if rec.sandbox then place_sandboxed(s) else place_unsandboxed(s) end
  if failed ~= nil then return failed end
  local started_ns = Clock.monotonic_ns()
  job.started_ns = started_ns
  job.deadline_ns = started_ns + timeout_ns_of(rec, job.m)
  s.hold = hold_of(rec, job.m)
  if rec.sandbox then
    failed = police(s)
    if failed ~= nil then return failed end
  end
  local sealed = s.sealed
  if sealed ~= nil then
    failed = start_sealed(s, sealed)
    if failed ~= nil then return failed end
  end
  if forks ~= nil then
    failed = relay_for(s)
    if failed ~= nil then return failed end
  end
  local plan, relay = job.plan, s.relay
  s.env = launcher_env(s)
  local command = worker.invocation({
    forks = if relay ~= nil then forks else nil end,
    report = if relay ~= nil then relay.writer else nil end,
    start = s.started, env = s.env, root = s.root, cwd = s.cwd, module_path = job.m.path,
    name = job.name, scratch = s.inside, own_scratch = job.own_scratch, needs = test_inputs.canonical(job.m.inputs),
    hold = s.hold, store = s.attached, closure = rec.closures[job.m.path], tree = rec.tree_names, -- checked: index_may_be_nil
    policy = s.policy, hold_text = s.hold_text, checks = rec.checks, profile = rec.profile, bench = rec.bench,
    program = if plan ~= nil then plan.program else nil end,
  })
  return { command = command, trouble = "", refused = false, unavailable = nil, relay = relay }
end

return test_key
