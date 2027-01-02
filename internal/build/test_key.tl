--- Builds verdict keys, looks up verdicts, and prepares what a `cosmic test` worker runs on: per-run key inputs
--- ([`test_key.gather`]), test keys ([`declared_of`]), verdict lookup ([`test_key.lookup`]) and stored verdicts
--- ([`test_key.keep`]), worker stores, sealed databases, sandbox plans, environments, holds, policies and start
--- commands ([`test_key.prepare`]), and harness digests ([`test_key.harness`]). The runner ([`internal.build.test`])
--- schedules workers, keeps history and coverage, and prints the summary; it calls this module for the work above and
--- builds no keys itself.
---
--- This is the only part of the runner that the harness includes (`key_own`). Every key includes this module's code
--- via the harness digest, so an edit here that changes its bytecode reruns every test, while an edit to the runner
--- moves no keys. That rule decides what belongs here: code that computes a key, looks up or stores a verdict, or
--- decides what a worker receives goes here. If a part could go in either module, it goes here. Shared types live in
--- [`internal.build.test_state`].
---
--- Because this module is included alone, its requires are not walked: anything it reaches beyond the harness's
--- modules is outside internal/build/harness_epoch.tl's `library` rule (`key_own` explains why).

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
local analysis_schema = require("lang.analysis_schema")
local importer = require("internal.build.importer")
local type Module = importer.Module
local GrammarMode = require("internal.build.grammar_mode")
local plural = require("lang.plural")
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
local LibraryByName = require("internal.build.library_by_name")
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
  --- The running binary's test harness as recorded for a run: the code a worker runs and the code that writes what
  --- the worker receives ([`binary_harness`]).
  record Harness
    --- A digest of each module of the test harness by its name and its
    --- bytecode with the debug information stripped ([`test_key.harness`]):
    --- what a worker runs, and the code that makes and reads its key.
    modules: {string:string}
    --- A single digest of all `modules`, held in every key beside the epoch ([`test_key.begin`]). An edit to the
    --- harness that changes a module's stripped bytecode moves every key. An edit that changes no bytecode (a
    --- comment, a blank line, a line number) moves no key.
    digest: string
    --- `names` lists the modules in `modules`. `runs` lists those the harness runs (what every worker loads and
    --- `harness_own`), whose requires internal/build/harness_epoch_test.tl holds to `names`.
    names: {string}
    runs: {string}
    --- The digest of the code that writes a closure store, which salts
    --- each store's address ([`internal.build.closure_store`]'s `address`).
    store_salt: string
    --- The set of module names the binary carries. [`worker.judge`] holds what a worker loaded to this set.
    carried: mut {string:boolean}
  end

  --- The result of [`test_key.prepare`] for a job: the command that starts its worker, or no command and the reason
  --- it cannot be started.
  record Prepared
    command: worker.Command?
    --- Why there is no command: the failure the runner records for the test.
    trouble: string
    --- True if the test is refused for `trouble` rather than failed (its `host` paths cannot be given, or its sandbox
    --- plan is refused).
    refused: boolean
    --- Why the host cannot check the test when the module's `noexec` leaves no way to start a worker. The runner
    --- records this reason as a skip.
    unavailable: string?
    --- For a worker that runs its module's tests in copies of itself ([`worker.run`]'s `--fork`): the pipe its
    --- records come on. Nil for a worker that runs one test.
    relay?: worker.Relay
  end

  --- The compiler identities the running binary lists ([`test_key.compiler_identity`]).
  record Compiler
    --- The identity a tree is compiled with.
    tool: string
    --- The identity of what compiled the tree's modules.
    compiled_by: string
  end

  --- The running binary's runtime: `identity` as [`Store.meta`] names it, and `runtime`, which every key holds before
  --- the run's sandbox adds its own part.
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
    --- The harness's epoch ([`test_key.epoch_of`]) and the worker timeout, which every key holds, and the host's
    --- slowdown factor that multiplies the timeout ([`timeout_ns_of`]).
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
    --- The working database, and its path for messages about it.
    records: Sqlite.Handle
    records_path: string
    --- Every module of the tree, and those the run selected.
    modules: {Module}
    selected: {Module}
    --- The tests of the tree the build left out, by path ([`importer.Result`]'s `apart`).
    apart: {string}
    --- Whether the run selected every test of the tree: no selector, no shard, and neither benchmarks nor deep
    --- fuzzing alone.
    whole: boolean
    --- The projection the closure stores are derived from, the tree's root
    --- and whether it is cosmic's own.
    database: string
    root: string
    own_tree: boolean
    --- The binary's runtime identity, the compiler identities the tree is compiled with and by
    --- ([`test_key.compiler_identity`]), and whether run-time checks are enabled.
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
    --- The test's key, or nil if the test has no key. A test has no key if it reaches a network beyond loopback or
    --- reads a link out of the tree, so it runs every time.
    key: string?
    --- The verdict this checkout holds under `key`, and the verdict another checkout reached under `key`
    --- ([`internal.build.shared_verdicts`]), if either exists.
    own: Verdict?
    elsewhere: shared_verdicts.Found?
    --- Whether the shared verdicts were asked.
    asked: boolean
    --- What the run does with the test: "run" it, "stand" on this
    --- checkout's own passing verdict, or "share" another checkout's.
    outcome: Outcome
    --- For a test that runs and runs the program, its key with the program's modules left out ([`observed_lookup`]).
    rest_key?: string
    --- For a test that shares a verdict reached under another key on the modules it read then ([`observed_shared`]):
    --- that verdict to share under this key, and what it read.
    kept_as?: shared_verdicts.Kept
    read_as?: shared_verdicts.Read
  end

  --- How a finished job's worker was judged ([`test_key.judge`]), with what
  --- its verdict turns on: whether it passed, and whether it checked.
  record Judged
    --- What the worker reported, or nil if there is no report.
    report: worker.Report?
    --- Whether it passed: a worker's pass that made no call to `assert`
    --- is a failure under a held run.
    passed: boolean
    message: string
    --- The first line of the skip reason if the test passed without checking ([`Test.skip`], or a host that cannot
    --- check it), or "" otherwise.
    skipped: string
    --- Whether it passed, and was not skipped, without one call to
    --- `assert` ([`worker.Judgement.unchecked`]).
    unchecked: boolean
    --- What it said it deliberately did not check for, "" for none.
    deliberate: string
    --- Whether it checked something: neither skipped nor unchecked. A
    --- verdict is kept only of a test that did ([`test_key.keep`]).
    checked: boolean
    --- Whether the test met no violation of a checked run's checks. A test that met a violation is kept as a failure,
    --- so its verdict does not stand ([`test_key.keep`]).
    clean: boolean
  end

  --- The minimum limit, in nanoseconds on the reference host, for a module whose tests start this program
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

-- Key material (the tool's identity salting a compile, a checkout's id) is hashed through internal.build.digest, as
-- in internal.build.declared_key, not cosmic.hash. A key's value turns on no library module outside the harness
-- (`harness`).
local hex_sha256 = hashing.hex_sha256

--- Returns every verdict ever reached, by key, or nil and an error message if the query fails.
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

--- Empty tables to loop over when a run has no names or rows.
local NO_NAMES <const>: {string} = {}
local NO_ROWS <const>: {{string}} = {}

--- Result of a lookup inside [`Store.alone`], which returns nothing: the value found, or an error message if none was
--- found.
local record Looked<T>
  mut value?: T
  mut trouble: string
end

--- Returns the digest of the zones and CA roots in the running binary's own database ([`schema.tables_digest`]), or
--- nil and an error message on failure. Searches the binary's database alone so no attached database stands in for
--- it.
local function binary_tables(): string?, string
  local looked: Looked<Sqlite.Rows> = { trouble = "the running binary has no database" }
  Store.alone(function()
    local databases = Store.databases()
    local binary = databases[#databases]
    if binary ~= nil then
      local value, value_trouble = binary:rows(schema.tables_digest(""))
      looked.value, looked.trouble = value, if value ~= nil then "" else tostring(value_trouble) end
    end
  end)
  local rows = looked.value
  if rows == nil then return nil, looked.trouble end
  return rows[1]!:text(1), ""
end

--- Harness modules beyond what every worker loads ([`internal.build.test_worker`]'s [`worker.loads`]):
--- internal.build.test_sandbox and the tree modules it requires, internal.build.test_policy, internal.build.caches
--- and internal.build.zig_caches. internal.build.test_sandbox builds a worker's sandbox plan (`plan`): what it binds,
--- unveils and holds, and its environment. internal.build.test_policy turns that plan into the policy a worker starts
--- under. internal.build.caches says where each declared host cache is bound from and creates it.
--- internal.build.zig_caches does the same for zig's.
---
--- Everything else in the runner that shapes a worker lives in the worker's own module, listed in [`worker.loads`]:
--- its command line, its start options, and how its report becomes a verdict ([`worker.invocation`],
--- [`worker.judge`]). The runner ([`internal.build.test`]) passes the worker only values already held in a key or in
--- [`key_code`]. A key holds the test's declaration, its closure's names (through the store's address), whether it
--- may run this program ([`Spec.runs_tool`]), and its timeout. [`key_code`] holds the names of the tree's modules,
--- which decide which `require` calls a worker refuses.
---
--- Every key holds the harness by its digest ([`Harness`]'s `digest`), beside the epoch
--- (internal/build/harness_epoch.tl). internal/build/harness_epoch_test.tl fails if a module here or in
--- [`worker.loads`] requires a tree module that the harness does not list.
local harness_own <const>: {string} = { "internal.build.test_sandbox", "internal.build.test_policy",
  "internal.build.caches", "internal.build.zig_caches" }

--- Harness modules held alone, by their own source and bytecode, without walking their requires. cosmic.child's
--- `start` turns a worker's policy into what spawn enforces (the unveils, the binds, and offline mode), so an edit
--- that weakened it would pass a test that reads what it does not declare, and keep and share the pass. Its requires
--- (cosmic.time, cosmic.stream and the rest) apply no sandbox and stay out.
---
--- The exceptions are cosmic.sandbox, cosmic.sandbox.policy and the four modules of its caps check
--- (cosmic.sandbox.caps and what it requires), which are also held alone. Together they decide what
--- a worker started under a policy may reach: the policy layer's `merge` (including the profiles it joins, such as
--- "system"'s paths) and `check`, which cosmic.sandbox exports under its own name, plus cosmic.sandbox's `loaders`,
--- `reach` and `user_id`. The runner merges a worker's policy through them (`police`, for [`test_policy.held_merged`]
--- and [`test_hold.of_merged`]). Their other requires are not walked, and none of them decides a grant.
--- cosmic.sandbox.seatbelt compiles a profile and cosmic.sandbox.xcrun finds a tool only on macOS, where no worker is
--- sandboxed, so neither is held (internal/build/harness_epoch_test.tl's `unheld_split` says so too).
---
--- cosmic.child is held directly instead of a translation of the runner's own in internal.build.confine. A
--- translation there would be a second copy of the code that holds a child, which would have to be kept as strict as
--- the first.
local harness_alone <const>: {string} = { "cosmic.child", "cosmic.child.handle", "cosmic.child.hold",
  "cosmic.child.options", "cosmic.child.plan", "cosmic.child.wiring", "cosmic.sandbox", "cosmic.sandbox.cap_aliases", "cosmic.sandbox.cap_links", "cosmic.sandbox.caps", "cosmic.sandbox.mount_table", "cosmic.sandbox.policy" }

--- The code that makes a key and looks up a verdict under it. internal.build.test_key and internal.build.stamp (which
--- provides the harness's digests and the sealed program's rows from the tool's stamps) are each held alone. Also
--- included are the closures, as the `imports` table has them, of the key computation
--- ([`internal.build.declared_key`]), shared verdicts ([`internal.build.shared_verdicts`]), and what the host reports
--- of a module's requirements ([`internal.build.host_requires`]), which a key holds. What this module decides of a
--- worker's hold is part of this code too: which tree names a `require` refuses (`tree_names`).
---
--- Looking up a key by its value is not enough. A version of this code that maps some inputs to the key another
--- version computes for other inputs (for example, a digest that misses a rewrite) would keep a verdict under that
--- key in build.db and in the verdicts every checkout shares. That verdict would stand after a fix. Every key
--- therefore holds the harness's digest ([`Harness`]'s `digest`), so a fix to any of this code moves all keys. The
--- epoch (internal/build/harness_epoch.tl) stays for what no module's code says, and for a fix to code the digest
--- does not hold (below).
---
--- internal.build.test_key and internal.build.stamp are included alone, not walked like `key_roots`. What
--- internal.build.test_key requires reaches the compiler and the checker through internal.build.importer, so an edit
--- to either would run every test again. A fix to something they call that the harness does not include
--- ([`Store.meta`], which names the runtime a key holds) moves only the keys of tests whose closure includes it. Bump
--- the epoch if the fault could have kept a wrong verdict.
local key_roots <const>: {string} = { "internal.build.declared_key", "internal.build.shared_verdicts",
  "internal.build.host_requires", "internal.build.library_by_name", "internal.build.lua_tail" }
local key_own <const>: {string} = { "internal.build.test_key", "internal.build.stamp" }

--- The module that holds the epoch. Every key includes the epoch beside the digests, and the digests leave this
--- module out.
local epoch_module <const> = "internal.build.harness_epoch"

--- The code that writes a closure store: internal.build.closure_store and the schema it uses
--- ([`internal.build.schema`]).
---
--- The store's address includes the digests of the rows it carries ([`closure_store.basis`]), not which rows or
--- tables this code copies. Adding a table to what it copies would move no address. The projection's writer
--- ([`internal.build.writer`]) is not included here. What the writer produces reaches a store only through rows and
--- orderings that the basis digests: each module's columns (including its stored source bytes) and its docs, catalog
--- and examples in order. internal.build.closure_store orders those across modules itself. An edit to the writer that
--- produces the same rows moves no address. One that produces different rows moves only the addresses of the closures
--- that carry them.
---
--- A key identifies a store by its address, so the salt includes the store-writing code and everything it requires
--- ([`store_code`]). Each module is hashed by its stripped bytecode, like the harness digest. What
--- internal.build.closure_store writes passes through cosmic.sqlite, cosmic.fs and cosmic.hash, so an edit to any of
--- those (such as how a blob is bound or a pragma is set) can change a store's bytes while every row's digest stays
--- the same. A comment in those modules or in internal/build/schema.tl changes nothing.
local store_writer <const>: {string} = { "internal.build.closure_store", "internal.build.schema" }

--- Returns the module names from `own` and the transitive closure of `roots`. `requires_of` returns the names a
--- module requires and is called once for each module the walk reaches. Modules in `own` are included without walking
--- their requires.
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
    local name = table.remove(stack)!
    if seen[name] ~= true then
      seen[name] = true
      names[#names + 1] = name
      for _, required in ipairs(requires_of(name)) do
        stack[#stack + 1] = required
      end
    end
  end
  return names
end

--- Returns the dumped bytecode of each module and main in `db` that has bytecode, keyed by path. Returns nil and an
--- error message if the query fails.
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

--- Returns true if Teal erased the require of `wanted` from `bytes` (the name does not appear in the bytecode).
--- `bytes` is nil when an importer is not a module or main or has no bytecode; in that case no require is treated as
--- erased. Every reader of an import edge calls this function ([`test_key.type_only_imports`], [`test_key.harness`])
--- so they cannot drift apart.
local function erased(bytes: string?, wanted: string): boolean
  return bytes ~= nil and bytes:find(wanted, 1, true) == nil
end

--- Returns the `imports` rows of `db` that a module makes by type alone, as sets keyed by importer path. Returns nil
--- and an error message if reading `db` fails.
---
--- An edge counts as type-only unless the importer's bytecode holds the required name as a string constant. Teal
--- erases a `local type` require. What the imported type does at run time (such as an `is` check against a record's
--- `where` or an enum test) is compiled into the importer's bytecode, which the harness's digests include. Any other
--- spelling of a require (`require"x"`, one split across lines, or one inside a function) leaves the name in the
--- bytecode, as does a name that appears only as a string literal, so the check errs toward following an edge.
---
--- A test's closure leaves these edges out ([`internal.build.test_inputs`]'s `closure`). An importer that requires a
--- module only to name its types runs without loading that module. An edit to that module that leaves the importer's
--- bytecode unchanged moves no key, and a test importing the importer is not run again. The closure of a test that
--- checks Teal ([`cosmic.load`], [`cosmic.teal`]) still follows these edges.
function test_key.type_only_imports(db: Sqlite.Handle): {string:{string:boolean}}?, string
  local code, code_trouble = module_code(db)
  if code == nil then return nil, code_trouble end
  local rows, trouble = db:rows("SELECT path, requires FROM imports")
  if rows == nil then return nil, tostring(trouble) end
  local out: mut {string:mut {string:boolean}} = {}
  for _, row in ipairs(rows) do
    local path, requires = row:text(1), row:text(2)
    if erased(code[path], requires) then
      local set = out[path] or {}
      out[path] = set
      set[requires] = true
    end
  end
  return out, ""
end

--- Returns the sorted list of modules each declaration in `db` requires, keyed by declaration path. Returns nil and
--- an error message if reading `db` fails.
---
--- This includes any `local type` require of a module in the tree (such as internal/cosmic/hash.d.tl requiring
--- cosmic.failure), either directly or through other declarations it requires. The checker uses these modules to type
--- the declaration, and a test closure that includes the declaration also includes them ([`test_inputs.modules`]'s
--- `declared_modules`). A declaration that requires no modules has no entry.
function test_key.declaration_modules(db: Sqlite.Handle): {string:{string}}?, string
  local rows, trouble = db:rows("SELECT path, CAST(inflate(source) AS TEXT) FROM decls")
  if rows == nil then return nil, tostring(trouble) end
  local sources: mut {string:string} = {}
  for _, row in ipairs(rows) do
    sources[row:text(1)] = row:text(2)
  end
  return test_key.modules_of_declarations(sources), ""
end

--- Returns the same result as [`test_key.declaration_modules`] for the declarations in `sources`, keyed by import
--- path.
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

--- Returns the [`Edges`] of the projection at `path`, or nil and an error message if opening or reading the database
--- fails.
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

--- Returns the module names from `key_roots` and `key_own` ([`closure_of`]), following the value requires from
--- `by_value` (every require except those in [`test_key.type_only_imports`]).
local function key_code(by_value: function(string): {string}): {string}
  return closure_of(key_roots, key_own, by_value)
end

--- Returns the module names in `store_writer` and what they require by value ([`key_code`]).
local function store_code(by_value: function(string): {string}): {string}
  return closure_of(store_writer, {}, by_value)
end

--- Returns the hash of `bytecode` for module `name` after stripping debug information ([`lua_tail.stripped`]), so the
--- hash covers only what the core runs. Returns nil and an error message if the chunk does not load.
local function stripped_digest(bytecode: string, name: string): string?, string
  local stripped, why = lua_tail.stripped(bytecode, name)
  if stripped == nil then return nil, why end
  return hex_sha256(stripped), ""
end

--- Returns the modules the harness runs ([`Harness`]'s `runs`): what every worker loads plus `harness_own`.
local function harness_runs(): {string}
  local runs: mut {string} = {}
  for _, list in ipairs({ worker.loads, harness_own }) do
    for _, name in ipairs(list) do
      runs[#runs + 1] = name
    end
  end
  return runs
end

--- Returns the [`Harness`] digests for the test harness modules and the closure-store writer, computed from the
--- `modules` and `imports` rows in `db`. `db` is either the running binary's database ([`binary_harness`], which
--- fills in `carried`) or the projection at o/cosmic.db, which internal/build/harness_epoch_test.tl reads.
---
--- Each harness module is recorded by name and the hash of its bytecode stripped of debug information (line numbers,
--- local names and upvalue names). `modules` holds each module's digest, and `digest` combines them all. This covers
--- what a worker loads, `harness_own`, `harness_alone` and [`key_code`], but not internal.build.harness_epoch, which
--- every key includes separately. Comments, blank lines and moved lines do not change these digests; constants,
--- instructions and function shapes do. Each digest is independent of the tree's path, and a compiler that emits
--- different bytecode for the same source moves it like an edit. The salt hashes each module of the store writer
--- ([`store_code`]) in the same way.
---
--- Returns nil and an error message if any module named by the harness or the store writer is missing from `db`, or
--- if its bytecode does not load; otherwise the digests or salt would omit it unnoticed.
function test_key.harness(db: Sqlite.Handle): Harness?, string
  local modules, trouble = db:rows(
    "SELECT path FROM modules WHERE kind IN ('module', 'main')")
  if modules == nil then return nil, tostring(trouble) end
  -- Load each module's bytecode on first use. The digests read only the harness modules (a fifth of what the binary
  -- carries), and every run pays for each module read before its first test.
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
  local carried: mut {string:boolean} = {}
  for _, row in ipairs(modules) do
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
  local key_names, salted = key_code(by_value), store_code(by_value)
  if code_trouble ~= "" then return nil, code_trouble end
  for _, list in ipairs({ worker.loads, harness_own, harness_alone, key_names }) do
    for _, name in ipairs(list) do
      if carried[name] ~= true then
        return nil, name .. ", which a worker runs or which makes or reads a key, " ..
          "is not a module the binary carries"
      end
      if name ~= epoch_module then names[#names + 1] = name end
    end
  end
  local stripped: mut {string:string} = {}
  for _, list in ipairs({ names, salted }) do
    for _, name in ipairs(list) do
      if stripped[name] == nil then
        if carried[name] ~= true then
          return nil, name .. ", which writes a closure store, is not a module the binary carries"
        end
        local digest, why = stripped_digest(code_of(name) or "", name)
        if code_trouble ~= "" then return nil, code_trouble end
        if digest == nil then return nil, why end
        stripped[name] = digest
      end
    end
  end
  local each: mut {string:string} = {}
  for _, name in ipairs(names) do
    each[name] = declared_key.harness({ name }, stripped)
  end
  return { modules = each, digest = declared_key.harness(names, stripped), names = names, runs = runs,
    store_salt = declared_key.harness(salted, stripped), carried = carried }, ""
end

--- Parses the harness encoded in `spelled` ([`internal.build.stamps`]: the digest, the stores' salt, then one line
--- per module with its name and digest), which the build that wrote `binary` computed as [`test_key.harness`] does.
--- From `binary`, this reads only the names of the modules it carries. Returns nil and an error message if `spelled`
--- has another shape.
local function stamped_harness(binary: Sqlite.Handle, spelled: string): Harness?, string
  local lines: mut {string} = {}
  for line in spelled:gmatch("[^\n]+") do
    lines[#lines + 1] = line
  end
  local digest, salt = lines[1], lines[2]
  if digest == nil or salt == nil then
    return nil, "the binary's harness stamp has no digest"
  end
  local names: mut {string} = {}
  local each: mut {string:string} = {}
  for i = 3, #lines do
    local name, module_digest = lines[i]!:match("^([^\t]+)\t(%x+)$")
    if name == nil or module_digest == nil then
      return nil, "the binary's harness stamp has a line with no module name"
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

--- Returns the [`Harness`] for the running binary, searched alone so no attached database stands in for it. Returns
--- nil and an error message if the running binary has no database or its harness cannot be computed.
---
--- A worker runs what every worker loads ([`worker.loads`], enforced by [`worker.judge`]) and `harness_own`. No
--- `imports` closure is walked for it, because walking `imports` would follow requires a worker never runs: Teal
--- erases `local type` requires, and what an imported type does at run time (an `is` check against a record's `where`
--- or an enum test) is compiled into the importer's bytecode. Every key includes all of this by its `digest`, beside
--- the epoch (internal/build/harness_epoch.tl).
function test_key.binary_harness(): Harness?, string
  local looked: Looked<Harness> = { trouble = "the running binary has no database" }
  Store.alone(function()
    local databases = Store.databases()
    local binary = databases[#databases]
    if binary == nil then return end
    local stamped = Stamp.read("stamp_harness")
    if stamped ~= nil then looked.value, looked.trouble = stamped_harness(binary, stamped) end
    -- Recompute the harness if the stamp has an unrecognized shape.
    if looked.value == nil then looked.value, looked.trouble = test_key.harness(binary) end
  end)
  local harness = looked.value
  if harness == nil then return nil, looked.trouble end
  return harness, ""
end

--- Returns the harness epoch that every key includes (internal/build/harness_epoch.tl), or the override from
--- COSMIC_TEST_HARNESS_EPOCH. The override is for tests only, to simulate an epoch bump without building a separate
--- binary (internal/build/sandboxed_verdicts_test.tl). Like the file's epoch, it must contain only letters, digits
--- and dashes so the census and key-parts lines stay parseable as one word. Returns nil and an error message for any
--- other value.
function test_key.epoch_of(): string?, string
  local named = Env.read("COSMIC_TEST_HARNESS_EPOCH") or ""
  if named == "" then return harness_epoch.epoch, "" end
  if not named:match("^[%w%-]+$") then
    return nil, string.format("COSMIC_TEST_HARNESS_EPOCH is %q; use only letters, digits, and " ..
        "dashes, as in internal/build/harness_epoch.tl's `epoch`", named)
  end
  return named, ""
end

--- Returns how long each test of `m` may run, in nanoseconds: the run's limit (`rec.timeout_ns`, from `--timeout` or
--- COSMIC_TEST_TIMEOUT) or the `timeout` declared by the module's policy if that is longer, multiplied by the host's
--- slowdown (`rec.slowdown`, COSMIC_TEST_SLOWDOWN). A declared limit only lengthens the timeout; a module that names
--- fewer seconds than the run limit uses the run limit. The key holds this effective limit, not the run limit. A pass
--- under a longer limit does not stand for a shorter one, and a module with a longer declared limit keeps its
--- verdicts while the run limit stays below it.
---
--- A module whose tests start this program (`tool` or `lua`) gets at least [`test_key.starts_program_ns`]. Each start
--- pays the program's startup cost, and several of them on a loaded runner can exceed the 10 s run limit even when
--- the same test takes 2 s alone.
---
--- These limits are for the reference host, a four-core x86-64 machine. A slower host (CI's macOS and linux-aarch64
--- legs, internal.ci.orchestration's `slowdowns`) multiplies every limit, including a declared limit, so a test that
--- takes 2 s on the reference host does not time out at 10 s on a slower host, and every limit still expresses the
--- test's cost on one host. A `cosmic test` started by a test does not inherit the slowdown ([`Test.environment`]
--- passes no COSMIC_TEST_SLOWDOWN); a test that runs `cosmic test` names the limits it holds that run to.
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

--- Returns the harness part of a test key: `epoch` ([`test_key.epoch_of`]) and the first 16 hex digits of the
--- harness's `digest` ([`Harness`]). The value changes when either changes, and not when an edit to the harness
--- leaves its stripped bytecode unchanged.
function test_key.harness_part(epoch: string, digest: string): string
  return epoch .. "+" .. digest:sub(1, 16)
end

--- Returns the single word that census and key-parts lines use for a key's harness parts (`cosmic test --census`). It
--- combines `epoch` and the workers' timeout (`timeout_ns`), so a change shows the harness changed.
function test_key.harness_word(epoch: string, timeout_ns: integer): string
  return string.format("e%s-t%d", epoch, timeout_ns)
end

--- Returns the environment given to workers running `m`'s tests, which is used to key any variable they read. A
--- sandboxed worker gets [`test_sandbox.environment`], with TMPDIR as its scratch directory. An unsandboxed worker
--- gets [`test_sandbox.unenforced_view`]: the runner's PATH, the sandbox's fixed HOME unless `m` declares a host
--- cache, and the host's cores cache instead of the sandbox's own.
local function view_of(rec: Recording, m: Module): {string:string}
  local view = rec.views[m.path]
  if view == nil then
    local effective = rec.effective[m.path]!
    view = if rec.sandbox then test_sandbox.environment(test_key.worker_view(), effective) else
      test_sandbox.unenforced_view(test_key.worker_view(), effective) end
    rec.views[m.path] = view
  end
  return view
end

--- Returns the tree's path and its resolved path, used by [`test_inputs.resolved`] to reject any `host` path that is
--- the tree, beneath it, or above it.
local function tree_roots(rec: Recording): {string}
  return { rec.root, confine.resolution(rec.root) }
end

--- Returns why `m`'s `host` paths cannot all be given to its workers ([`test_inputs.resolved`]), or "" if they can.
--- Every test of such a module fails before its worker starts, sandboxed or not.
local function unresolved(rec: Recording, m: Module): string
  local effective = rec.effective[m.path]
  if effective ~= nil then return effective.unresolved or "" end
  local inputs = m.inputs
  for _, declared in ipairs(if inputs ~= nil then inputs.host else NO_NAMES end) do
    local path, trouble = test_inputs.resolved(declared, tree_roots(rec))
    if path == nil then return trouble end
  end
  return ""
end

--- Returns the paths of the host caches that `m` declares ([`internal.build.caches`]), located using the worker
--- environment. A test of `m` may read and write these paths, and no key includes them.
local function caches_of(rec: Recording, m: Module): {string}
  local found = rec.caches[m.path]
  if found == nil then
    local declared = m.inputs
    found = if declared ~= nil then host_caches.all(declared.caches, rec.root, test_key.worker_view()) else {} end
    rec.caches[m.path] = found
  end
  return found
end

--- Stops using the shared verdicts for the rest of the run and logs `trouble` once. An unreadable cache (corrupt or
--- in another format) costs the run nothing except what it would have saved.
local function drop_shared(rec: Recording, trouble: string)
  local shared = rec.shared
  if shared == nil then return end
  local path = shared.path
  shared_verdicts.close(shared)
  rec.shared = nil
  log:complain("test: shared verdicts: " .. path .. ": " .. trouble .. shared_sqlite.mend(path, trouble) ..
      "; running without them")
end

--- Returns the program running the tests, which `tool` declares, found the first time a key or a hold needs it.
local function tool_of(rec: Recording): {string}
  local tool = rec.tool
  if tool == nil then
    tool = confine.itself()
    rec.tool = tool
  end
  return tool
end

--- Returns the digests of the tree's files that the run keys by, gathered by the runner's `gather_key_inputs` before
--- any test is keyed.
function test_key.digests_of(rec: Recording): declared_key.Digests
  return (assert(rec.digests, "test: no key is made before the inputs of the keys are gathered"))
end
local digests_of = test_key.digests_of

--- Returns the projection that the closure stores are derived from, set by the run before it keys any test
--- ([`Recording.projection`]).
local function projection_of(rec: Recording): string
  return (assert(rec.projection, "test: no store is made before the run has its projection"))
end

--- Returns true if a sandboxed worker running `m`'s tests can be kept from running this program when `m` does not
--- declare `tool` ([`internal.build.test_hold`]). Returns false if the worker may write to a directory containing the
--- program ([`test_sandbox.forbiddable`]), because a core that another cosmic extracts there after the worker holds
--- itself could not be run. The cores a portable cosmic extracts (where the program's own core is) are not among
--- those writable directories; a worker that declares the `bootstrap` cache has cores of its own
--- ([`test_sandbox.cache_writes`]). A worker that cannot be kept from running the program is keyed as if it declared
--- `tool`.
local function can_forbid(rec: Recording, m: Module): boolean
  local found = rec.forbiddable[m.path]
  if found ~= nil then return found end
  found = test_sandbox.forbiddable(test_sandbox.cache_writes(rec.effective[m.path]!,
    test_key.worker_view()), tool_of(rec))
  rec.forbiddable[m.path] = found
  return found
end

--- Returns true if a worker running `m`'s tests runs on a sealed database of its closure ([`sealed_for`]). A sealed
--- worker runs the program's core on that database (`core --database`) with nothing of the program's file, so what
--- the worker and every process it starts read of the program is what its key holds: its closure's store and the
--- modules every worker loads.
---
--- This holds when the worker is given a closure's store, does not run this program (`tool`), and this program is a
--- portable artifact with a database and core to take. A worker that confines processes in roots of its own (`nests`)
--- is sealed too, with `nest` in its policy beside `database`. A sealed worker's key holds the core in place of the
--- launcher ([`declared_of`]), which no sealed worker runs.
---
--- Every other worker runs the program. It still receives the closure's store ahead of the tool's own database, so a
--- row the store withholds (`image_hash` from a closure that does not read it) is refused there too: [`Store.meta`]
--- checks the store's marker before looking the row up.
function test_key.seals(rec: Recording, m: Module): boolean
  local effective = rec.effective[m.path]
  if rec.launcher == nil or rec.stores[m.path] == nil or
      effective == nil or effective.store or effective.tool then
    return false
  end
  local launched, _ = Proc.relaunch()
  return launched ~= nil and launched.argv[2] == "--artifact" and launched.argv[3] ~= nil
end
local seals = test_key.seals

--- Describes whether a sandboxed worker running `m`'s tests can run this program, used for both its key and its
--- command line ([`hold_of`]):
---
--- - "declared": `m` declares `tool`.
--- - "sealed": `m` declares `lua` or `nests` and the worker runs on a sealed database of its closure
---   ([`sealed_for`]). The worker may run the core on that database, which holds only its closure and the library
---   (both in its key).
--- - "forbidden": the worker is kept from running this program ([`can_forbid`]).
--- - "allowed": the worker is not kept from running this program, either when `m` declares `nests` or `lua` and runs
---   the program whole, or when it cannot be forbidden. Its key holds it as if `m` declared `tool`
---   ([`Spec.runs_tool`]).
local enum ToolUse
  "declared"
  "sealed"
  "forbidden"
  "allowed"
end

local function tool_use(rec: Recording, m: Module): ToolUse
  local effective = rec.effective[m.path]!
  if effective.tool then return "declared" end
  if effective.lua == true or effective.nests == true then
    return if seals(rec, m) then "sealed" else "allowed" end
  end
  return if can_forbid(rec, m) then "forbidden" else "allowed" end
end

--- Returns the Landlock hold ([`worker.Hold`]) for a worker running `m`'s tests:
---
--- - "none" if unsandboxed, or if `m` declares `nests` (which lets its tests confine a process in a root of its own).
--- - "forbid" if [`tool_use`] forbids running this program, restricting the worker to running anything except this
---   program.
--- - "mounts" otherwise, allowing the worker to run anything while preventing it from making a root of its own
---   because the kernel refuses every mount under a ruleset; its policy's start puts that ruleset up.
local function hold_of(rec: Recording, m: Module): worker.Hold
  if not rec.sandbox or rec.effective[m.path]!.nests == true then return "none" end
  return if tool_use(rec, m) == "forbidden" then "forbid" else "mounts" end
end

--- Returns true if a worker running `m`'s tests can read the compiler's identity from the running tool
--- ([`declared_key.reads_compiler`]). Returns false if the worker is given the whole projection (which carries its
--- own identity and is keyed by its contents), or if its closure holds no reader. Modules added by `lua` are never
--- readers.
local function reads_compiler(rec: Recording, m: Module): boolean
  if rec.stores[m.path] == nil then return false end
  return declared_key.reads_compiler(rec.closures[m.path] or {})
end

--- Returns true if a worker running `m`'s tests receives the digest of the core's inputs and the compiler's own seed
--- files (`image_hash`). Its closure store holds `image_hash` if and only if its closure holds a reader
--- ([`internal.build.key_parts`]'s `meta_readers`); otherwise the worker finds no such row in the store or in its
--- sealed database. Unlike the compiler's identity, the whole closure is searched, including what `lua` adds: a child
--- can reach [`cosmic.store`] and ask.
local function reads_image(rec: Recording, m: Module): boolean
  return key_parts.reads_meta(rec.closures[m.path] or {}, "image_hash")
end

--- Returns the rows describing what a worker loads from each module in a program's database `db`, used to digest the
--- modules a tree lacks ([`library_digest`]). Each module row holds its path, source hash, bytecode, the edges the
--- checker follows from it (`decl_imports`), and its stub, ordered by path; these are followed by each declaration in
--- `db`, by its source. Returns nil and an error message if `db` cannot be read.
function test_key.extras_rows(db: Sqlite.Handle): {{string}}?, string
  local rows, rows_trouble = db:rows("SELECT path, lower(hex(source_hash)), lower(hex(sha256(chunk(bytecode)))), " ..
      "coalesce((SELECT group_concat(requires, ' ' ORDER BY requires) FROM decl_imports d " ..
      "WHERE d.path = modules.path), ''), " ..
      "coalesce((SELECT lower(hex(sha256(source))) FROM stubs s WHERE s.path = modules.path), '') " ..
      "FROM modules ORDER BY path")
  if rows == nil then return nil, tostring(rows_trouble) end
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

-- TODO: hold the program's own docs, catalog, examples, uses and links too. An unsealed worker in a project
-- ([`test_key.seals`]) reads them from the program ([`cosmic.doc`]), and its key holds none of them unless it holds
-- the whole program (as when it declares `tool` or is allowed the program). A release that edits only a guide leaves
-- the verdict of a test that read that guide standing. In cosmic's own tree they change with every edit, so the fix
-- is to hold the parts each worker reports reading ([`declared_key.program_parts`]). It waits on nothing.

--- Returns true if `m`'s tests check Teal using a library module ([`LibraryByName.CHECKING`]) that the tree lacks, as
--- in a project's tree. In that case the checker reads any module of the library and the declarations beside them.
local function checks_teal(rec: Recording, m: Module): boolean
  local roots = rec.required_elsewhere or {}
  for _, name in ipairs(rec.closures[m.path] or {}) do
    for _, required in ipairs(roots[name] or {}) do
      for _, checking in ipairs(LibraryByName.CHECKING) do
        if required == checking then return true end
      end
    end
  end
  return false
end

--- Returns the digest of what the program's own database carries that the tree lacks (the standard library, in a
--- project's tree), from the rows returned by [`test_key.extras_rows`]. This includes its modules, which a worker
--- loads from the program or from its sealed database ([`base_fill`]). Unless `sealed` is true, it also includes its
--- declarations; a sealed database holds only the closure's declarations when its tests do not check Teal
--- ([`checks_teal`]). Every key holds this digest ([`declared_of`]). Computed once when a run needs it, either from
--- the rows kept by the build that wrote the program ([`internal.build.stamps`]) or from the program's own database
--- (which sealing nothing reads). Returns nil and an error message if they cannot be read.
local function library_digest(rec: Recording, sealed: boolean): string?, string
  local known = rec.library
  if known == nil then
    local databases = Store.databases()
    local stamped = Stamp.read("stamp_extras")
    -- The rows as the stamp spells them ([`internal.build.stamps`]): one to a line, its values separated by tabs.
    local spelled = stamped
    local trouble = "the program carries no database"
    if spelled == nil then
      local binary = databases[#databases]
      if binary ~= nil then
        local _ = artifact.copied(function(): boolean
          local read, read_trouble = test_key.extras_rows(binary)
          trouble = read_trouble
          if read == nil then return false end
          local lines: mut {string} = {}
          for i, row in ipairs(read) do
            lines[i] = table.concat(row, "\t")
          end
          spelled = table.concat(lines, "\n")
          return true
        end)
      end
    end
    local listed = spelled
    if listed == nil then return nil, "the modules the program carries: " .. trouble end
    local in_tree: mut {string:boolean} = {}
    for _, name in ipairs(rec.tree_names) do
      in_tree[name] = true
    end
    local declared = rec.tree_declarations or {}
    local modules: mut {string} = {}
    local declarations: mut {string} = {}
    -- Told to a test that started this run as a read of none: the rows only name in this run's keys what its workers
    -- are given, each of which tells the modules it reads itself ([`artifact.copied`]).
    -- Every run reads them, so a line is not split into all of its values.
    for line, name, second in listed:gmatch("(([^\t\n]*)\t([^\t\n]*)[^\n]*)") do
      if second == "declaration" then
        if declared[name] == nil then declarations[#declarations + 1] = line end
      elseif in_tree[name] ~= true then
        modules[#modules + 1] = line
      end
    end
    known = { modules = hex_sha256(table.concat(modules, "\n")),
      declarations = hex_sha256(table.concat(declarations, "\n")) }
    rec.library = known
  end
  return known.modules .. (if sealed then "" else " " .. known.declarations end), ""
end

--- Returns the identity of the program that tests running this program execute ([`Recording.program`]), computed the
--- first time a key needs it. Digesting the program reads every row in its database (about 0.2 s), so a run with no
--- tests that run the program skips that cost.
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

--- Returns a sandboxed test's key over its current declared inputs ([`internal.build.declared_key`]). Returns nil if
--- the test reads a link outside the tree (which no key holds), or if a digest of its inputs cannot be made,
--- recording the reason once in `rec.unkeyed`.
---
--- A key holds a tree file by its contents and includes only the stat metadata captured by its declared inputs'
--- digests, so a verdict from one checkout stands in another with the same content. For this to be sound, a test must
--- not depend on the times, inode, device, link count, or owner of a file it did not create. A test that needs those
--- values creates its own files in its temporary directory and sets them (`utimensat` for the times, a fresh file for
--- a new inode), so they are the same in every checkout.
---
--- A sandboxed worker enforces this rule on its tree for times and inodes ([`sys.hold_tree_times`],
--- [`internal.build.test_worker`]): `stat`, `lstat`, `fstat`, and `fstatat` on a tree file return the same values in
--- every checkout, and a file reached at two paths reads as the same file. It does not hold the other stat fields
--- (device, link count, owner), `statfs`, or what a child process started by the test reads. The hold is by path: the
--- held tree is read-only to the worker, so no file written there takes an older file's times.
local function declared_of(rec: Recording, m: Module, id: string,
                           program?: string): string?
  local effective = assert(rec.effective[m.path])
  local runs_tool = tool_use(rec, m) == "allowed"
  local sealed = seals(rec, m)
  local library, library_trouble = library_digest(rec, sealed and not checks_teal(rec, m))
  if library == nil then
    rec.unkeyed[m.path] = library_trouble
    return nil
  end
  local key, why = declared_key.compute(digests_of(rec), {
    id = id, group = m.path, runtime = rec.runtime,
    -- The pure store holds all of the closure a test can observe, and all of its bytes follow from its address
    -- (`closure_store` below). The graph key covers the closure's sources, which a comment changes.
    module_key = if effective.pure == true then "pure" else assert(m.graph_key) end,
    compiler = (if reads_compiler(rec, m) then rec.compiler else nil end) or "",
    host = rec.host!,
    cpu = if effective.cpu_features == true then rec.cpu else nil end,
    system = rec.system,
    epoch = rec.epoch, timeout_ns = timeout_ns_of(rec, m),
    -- Held only when the key holds the program ([`declared_key.compute`]).
    program = if effective.tool or runs_tool then (program or program_of(rec)) else nil end,
    launcher = if sealed then assert(rec.core) else rec.launcher end, library = library,
    declaration = test_inputs.canonical(m.inputs), effective = effective,
    requires = rec.answered[m.path],
    environment = view_of(rec, m), runs_tool = runs_tool, program_rest = program ~= nil,
    closure_store = rec.stores[m.path],
    checks = rec.checks_part,
    projection_file = (if rec.checks_part ~= nil then assert(rec.projection):match("[^/]*$") else nil end),
    -- Without a sandbox, the worker sees the tree where it is (`launch`).
    tree = if not rec.sandbox then rec.root else nil end,
  })
  if key == nil then rec.unkeyed[m.path] = why end
  return key
end

-- How a run handles tests that run the program ([`Recording.observed`]). A test that runs the program is keyed by
-- everything the program carries, so editing any module would rerun every such test. Most tests read only a few
-- modules, and few read the docs, the index of uses, or the catalog, where an edit shifts the lines of everything
-- after it.
--
-- Each program process records which of those parts it read (core/coverage.c's `cosmic_coverage_tell`), and each
-- test's worker collects those records ([`worker.Report`]'s `child_loads`). A passing test's reads are stored here
-- under its key without the parts a process reports by name ([`declared_key.program_parts`]). A later run reuses that
-- pass if the modules the test read have not changed, and stores the verdict under the full key.
--
-- A run that shares verdicts ([`shared_verdicts`]) also shares these reads, so a checkout with no local record (such
-- as CI) can reuse another checkout's pass. Under COSMIC_TEST_OBSERVED=0, no test reuses a pass; the run only reports
-- what would have reused one.
--
-- A run started by a test ignores observed reads until some are stored ([`observes`]): it runs a fixture's tests,
-- most of them once, so computing the program's parts would cost more than it saves.
--
-- No test reuses a pass if o/bin holds any other program, because the key would hold that program by its rest alone.
-- A process that cannot report what it read (core/coverage.c) counts as reading every module: another program (`sh`,
-- `git`), a `cosmic test` that is killed, or a process that could not map the file it reports in.

--- How long a row of `observed_passes` is kept: two weeks.
local observed_kept_ns <const> = 14 * 24 * 3600 * 1000000000

--- Returns true if o/bin does not exist or holds only the program at `path`. A key that includes only the modules a
--- test read treats every program in o/bin that way, even though only `path` reports its modules by name.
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

--- Returns the program's parts ([`declared_key.program_parts`]), computed once per run, or nil if they cannot be
--- determined.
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

--- Returns this run's [`State.Observed`], loaded once with what earlier runs stored.
local function observed_of(rec: Recording): State.Observed
  local held = rec.observed
  if held ~= nil then return held end
  local _, _ = rec.records:run("DELETE FROM observed_passes WHERE run_at_ns < ?1",
    { { integer = rec.run_at_ns - observed_kept_ns } })
  local known: mut {string:State.ObservedPass} = {}
  -- Skip any pass whose row of hits is gone: it would credit no hits and leave code reached only by its test reported
  -- as unreached. An older binary run in this checkout prunes those rows by verdicts alone.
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

--- Returns true if the program modules listed in `names` (one per line) still match `digest`.
local function unmoved(parts: declared_key.ProgramParts, names: string, digest: string): boolean
  local listed: mut {string} = {}
  for name in names:gmatch("[^\n]+") do
    listed[#listed + 1] = name
  end
  return declared_key.names_digest(parts, listed) == digest
end

--- Returns the shared verdict and read record ([`shared_verdicts.Read`]) for `rest_key` if the modules the test read
--- when it passed have not changed, or nil otherwise.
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

--- Result of [`observed_lookup`]: a test's `rest_key` and the pass it can reuse, either from this checkout (`own`) or
--- from the shared verdicts (`elsewhere`, with what it read).
local record Observed
  mut rest_key?: string
  mut own?: Verdict
  mut elsewhere?: shared_verdicts.Found
  mut read?: shared_verdicts.Read
end

--- Returns true if this run tracks what its tests read of the program, computed once per run. Every run does except
--- one given COSMIC_TEST_LAUNCHER, such as a run started by a test ([`launcher_env`]). Such a run still tracks reads
--- if COSMIC_TEST_OBSERVED is set, if an earlier run stored reads in this checkout or the shared verdicts, or if
--- stored reads could not be checked: a failure must forget them ([`observed_keep`]), or a later run would reuse the
--- earlier pass.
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

--- Returns the key for test `id` of `m` (which runs the program) with the program's modules omitted, using the
--- program's `parts`.
local function rest_key_of(rec: Recording, m: Module, id: string, parts: declared_key.ProgramParts): string?
  -- Include the program's other paths (such as a core it relaunches) in full, as the full key does.
  return declared_of(rec, m, id, declared_key.program_identity(digests_of(rec), tool_of(rec), parts.rest))
end

--- Looks up observed reads for test `id` of `m` before it runs. If the test runs the program, returns its `rest_key`
--- (with the program's modules omitted), counts it, and returns a reusable pass if the modules it read when it last
--- passed have not changed (counting that too). Checks shared verdicts only if `consult` is true and this checkout
--- has no matching pass. Leaves `rest_key` nil if the test does not run the program or the program has no parts.
local function observed_lookup(rec: Recording, m: Module, id: string, may_stand: boolean, consult: boolean): Observed
  local out: Observed = {}
  local effective = assert(rec.effective[m.path])
  if not effective.tool and tool_use(rec, m) ~= "allowed" then return out end
  -- A host cache holds what another test's processes made and what they read to make it, so what this test's
  -- processes report reading is not all their outcome depends on. Every other worker has its own HOME.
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

--- Forgets the stored reads for each key in `rest_keys` in this checkout's `records`.
function test_key.forget_reads(records: Sqlite.Handle, rest_keys: {string}): boolean, string
  for _, rest_key in ipairs(rest_keys) do
    local ok, trouble = records:run("DELETE FROM observed_passes WHERE rest_key = ?1", { text(rest_key) })
    if not ok then return false, tostring(trouble) end
  end
  return true, ""
end

--- Stores what test `id` read of the program under `rest_key` if it `passed` and a verdict is kept. Forgets its
--- previous reads if it read every module, failed, or reported nothing.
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

--- Returns true if test `id` of `m` may depend on module `path` (in `file`) beyond what its own hits show: it may
--- read `file`, read a store holding its text, or start a process that runs the module's code. Otherwise, returns
--- false if its worker is forbidden from running the program ([`hold_of`]), or if the processes from its last pass
--- reported what they read of the program and did not read `path`. Returns true for any other test: a test whose
--- reads are unknown, or one that runs a program not carrying `path` (which it could only receive as a file). A copy
--- a test makes of its own process is not tracked here.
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
  -- This run forgot the reads of a test that read every module or failed, while the shared verdicts still hold its
  -- older reads.
  for _, forgotten in ipairs(rec.owed.unread or {}) do
    if forgotten == rest_key then return true end
  end
  local names, digest = "", ""
  local row, trouble = rec.records:one("SELECT names, digest FROM observed_passes WHERE rest_key = ?1", { text(rest_key) })
  if row ~= nil then
    names, digest = row:text(1), row:text(2)
  else
    if trouble ~= nil then return true end
    local _, read = observed_shared(rec, parts, rest_key)
    if read == nil then return true end
    names, digest = read.names, read.digest
  end
  if not unmoved(parts, names, digest) then return true end
  return ("\n" .. names .. "\n"):find("\n" .. path .. "\n", 1, true) ~= nil
end

--- Returns a one-line summary of this run's tests that ran the program ([`observed_lookup`]), or nil if none ran.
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

--- Returns the set of module names in `m`'s import closure (`closures`), built once per run.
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

--- Environment variables that describe how this process was started and are not passed to tests:
---
--- - the marker and process number a rebuilt tool sets for the process it re-enters ([`internal.build.reboot`]),
---   present after a rebuild but not on a fresh run;
--- - the invoking shell's directory before its last `cd`;
--- - the last command the shell ran (`_`, which a shell sets to the program it starts: /usr/bin/timeout for
---   `timeout 30 cosmic test`);
--- - the shell's depth (`SHLVL`).
---
--- If kept, each would enter the key of a test that declares it, rerunning that test after a rebuild, a `cd`, a
--- different invocation, or a run from a script instead of a terminal.
local launch_only: {string:boolean} = {
  COSMIC_REBOOTED = true, COSMIC_REBOOTED_PROCESS = true, OLDPWD = true, SHLVL = true, _ = true,
  -- Set by a tool from before COSMIC_REBOOTED_PROCESS.
  COSMIC_REBOOTED_TOOL = true,
}

--- Returns the environment a worker starts with: `environment`, without
---
--- - the private startup hooks (`COSMIC_PORTABLE_STARTUP_TEST_*`), which pause one startup of a fixture runtime for a
---   handshake and belong to this process's own launch, not to every worker it starts;
--- - the variables in `launch_only`;
--- - COSMIC_TEST_NO_SHARED, COSMIC_TEST_ON_CHECKED and COSMIC_TEST_BAIL;
--- - COSMIC_TEST_CHECK_TYPES and COSMIC_TEST_TYPES, which ask for a checked run and tell its workers to report one;
---   and
--- - COSMIC_TEST_BENCH, which tells a bench run's workers to time each bench;
---
--- and with the shared verdict cache (`COSMIC_VERDICT_CACHE=0`) and shared compile cache (`COSMIC_BUILD_CACHE=0`)
--- turned off.
function test_key.worker_environment(environment: {string:string}): {string:string}
  local out: mut {string:string} = {}
  for name, value in pairs(environment) do
    if name:sub(1, 29) ~= "COSMIC_PORTABLE_STARTUP_TEST_" and launch_only[name] ~= true then
      out[name] = value
    end
  end
  -- A `cosmic test` run started by a test neither reads nor writes the shared verdicts, unless the test names a cache
  -- of its own.
  shared_sqlite.turn_off(out, "COSMIC_VERDICT_CACHE")
  -- Nor the shared compiles and parses: a build started by a test compiles and parses on its own, reaching no file
  -- outside what the test declares, unless the test names a cache of its own.
  shared_sqlite.turn_off(out, "COSMIC_BUILD_CACHE")
  -- Nor does it inherit this run's choice not to reuse shared verdicts: a test that runs `cosmic test` decides for
  -- itself.
  out["COSMIC_TEST_NO_SHARED"] = nil
  out["COSMIC_TEST_ON_CHECKED"] = nil
  out["COSMIC_TEST_BAIL"] = nil
  -- Nor whether this run compiles with run-time checks and reports them: a `cosmic test` started by a test compiles
  -- its tree as instructed.
  out["COSMIC_TEST_CHECK_TYPES"] = nil
  out["COSMIC_TEST_TYPES"] = nil
  -- Nor what a bench run asks its workers to time: a `cosmic test` started by a test times nothing.
  out["COSMIC_TEST_BENCH"] = nil
  out["COSMIC_TEST_NOEXEC"] = nil
  out["COSMIC_TEST_PARENT"] = nil
  -- Nor how this run's starter keyed the program (which identifies a file by its `lstat` fields on this host): a
  -- worker that may run the program gets this run's value (launcher_env), which no key includes.
  out["COSMIC_TEST_LAUNCHER"] = nil
  -- Nor a rebuild lock handed to this run (internal.build.rebuild_lock): a process started by a test holds no lock
  -- from this run.
  return rebuild_lock.unhanded(out)
end

-- Read once, since this process never changes its own environment.
local worker_view_memo: mut {{string:string}} = {}

--- Overrides variables in the environment given to every worker of this run ([`test_key.worker_view`]), such as
--- FUZZ_ITERS and FUZZ_SECONDS for `cosmic test --fuzz-deep`. Test keys include them just as if they were set by
--- hand. Call this before making any key.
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
  return worker_view_memo[1]!
end

--- Creates and returns a fresh scratch directory for one test. Its path is resolved so nothing in it is a link, even
--- if the system temp directory is a link. The directory holds an empty `real` directory and `tmp`, a relative link
--- to `real`. The test is handed `<scratch>/tmp`. The worker creates `children` there for the coverage that the
--- test's processes report.
---
--- Removing the scratch directory with [`Fs.remove_tree`] removes the link without following it, and removes `real`
--- beside it.
-- TODO: keep the link. A sandboxed worker sees it in [`test_sandbox.scratch`] as an unsandboxed worker sees it under
-- the host's temporary directory. It stands in for macOS's /var on every host and does not depend on where the
-- checkout is. Drop the link only once its own test case on the macOS leg catches a path resolved on one side of a
-- comparison and not the other, which the link catches on every leg.
function test_key.scratch(): string?, string
  -- Pad the prefix so the scratch directory's path is as long on this host as in a sandbox and on macOS
  -- ([`test_sandbox.scratch_length`]), accounting for the resolved temporary directory path and mkdtemp's six
  -- characters.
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

--- Returns the directory where the tree at `root` keeps the stores of its test modules' import closures. Each store
--- is named by its address ([`internal.build.closure_store`]'s `address`).
local function stores_directory(root: string): string
  return build_paths.resolve(root).stores
end

--- Returns the salt for every store address. It combines the code that writes a store and the core that runs it
--- (SQLite and its bindings), whose bytes also determine the store's bytes. One address then names the same store
--- bytes wherever it is written, which a key holding the store by its address relies on.
local function salt_of(rec: Recording): string
  return hex_sha256(rec.store_salt .. "\0" .. assert(rec.store_runtime))
end

--- Returns the closure store address for a test or example module `m` with import closure `names`, computed over
--- `basis`. If `kind` is `pure`, `m` gets its own address; otherwise it shares the address of every module with the
--- same closure and `kind` ([`test_inputs.store_kind`]).
local function address_of(rec: Recording, basis: closure_store.Basis, m: Module, names: {string},
                          kind: test_inputs.StoreKind): string
  if kind == "pure" then return closure_store.address(basis, names, salt_of(rec), m.path) end
  if kind == "bare" then return closure_store.address(basis, names, salt_of(rec), nil, true) end
  return closure_store.address(basis, names, salt_of(rec))
end

--- Returns true if a worker for `m` receives a closure store: `m` is a test or an example and does not declare
--- `store`.
local function has_store(m: Module): boolean
  local declared = m.inputs
  return (m.kind == "test" or m.kind == "example") and not (declared ~= nil and declared.store)
end

--- Computes the closure store address by path for each selected module in `modules` that receives a store, over the
--- projection `rec.projection` ([`closure_store.basis`]). A single-file run addresses only its own store, because
--- computing the closure of every module in the tree would take most of such a run.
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

--- Removes every entry from the stores directory that `stores` (each module's store address from [`address_stores`])
--- does not name. An edited closure or removed module leaves a store that nothing will ask for again, and an
--- interrupted write (a `.building` file) is written again from the start. A failure to remove an entry costs only
--- disk space and is reported once.
local function sweep_stores(rec: Recording, stores: {string:string})
  local directory = stores_directory(rec.root)
  local named: mut {string:boolean} = {}
  for _, address in pairs(stores) do
    named[address .. ".db"] = true
  end
  local listed, _ = Fs.list(directory)
  for _, entry in ipairs(listed or {}) do
    if named[entry] ~= true then
      local gone, trouble = Fs.remove(directory .. "/" .. entry)
      if not gone then
        log:complain("test: " .. tostring(trouble))
        return
      end
    end
  end
end

--- Returns the path of the extraction database used to build this run's closure stores: the projection's `uses` keyed
--- by the module that makes them ([`closure_store.extract`]). It is created when the first store is written, so a run
--- that reuses every store creates none, and it is removed when the run ends ([`drop_extraction`]). It lives outside
--- the stores directory, where [`sweep_stores`] removes every other entry. Returns nil and an error message if the
--- database cannot be created.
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

--- Returns the path of the closure store at `address` for the import closure `names`. If the store does not exist
--- yet, builds it from the projection by writing to a temporary file and renaming it into place, so any store at that
--- path is complete. Returns nil and an error message if the store cannot be created.
local function store_at(rec: Recording, address: string, names: {string}): string?, string
  local path = rec.built[address]
  if path ~= nil then return path, "" end
  local directory = stores_directory(rec.root)
  path = directory .. "/" .. address .. ".db"
  local there, _ = sys.stat(path)
  if there == nil then
    local made, trouble = Fs.mkdirs(directory)
    if not made then return nil, tostring(trouble) end
    local started = Clock.monotonic_ns()
    local extraction, extraction_trouble = extraction_for(rec)
    if extraction == nil then return nil, extraction_trouble end
    local written, write_trouble = closure_store.write(projection_of(rec), path, names, assert(rec.basis),
      extraction, rec.store_owns[address], rec.store_bare[address])
    if not written then return nil, "the store of its closure: " .. write_trouble end
    rec.writing_ns = rec.writing_ns + (Clock.monotonic_ns() - started)
    local wrote, _ = sys.stat(path)
    rec.written = rec.written + 1
    rec.written_bytes = rec.written_bytes + (if wrote ~= nil then wrote.size else 0 end)
  end
  rec.built[address] = path
  return path, ""
end

--- Returns the path of the closure store given to a worker for `m`'s tests ([`store_at`]). Returns nil if `m`
--- declares `store` and receives the whole projection, or nil and an error message if the store cannot be created.
local function given_store(rec: Recording, m: Module): string?, string
  local address = rec.stores[m.path]
  if address == nil then return nil, "" end
  return store_at(rec, address, rec.closures[m.path]!)
end

--- Schema for a sealed database as the core reads it (core/store.c), with the same columns as
--- internal/build/schema.tl. [`Store.seal`] writes these tables from the store's search order, but the statements are
--- restated here because a closure's modules are rows of its store and are not in the runner's search order (the
--- tree's tests are not in any of the program's databases). Also includes `stubs`, which a checker run by the worker
--- reads and a sealed program does not need.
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

--- Statements that [`write_base`] runs to fill the run's base for every sealed database from `program` (the program's
--- own database) and `whole` (the projection the stores were written from). `temp.extra` holds the program modules to
--- include: what every worker loads and every module the tree lacks ([`library_whole`]: the standard library, in a
--- project's tree), which a worker's key holds by their digest ([`library_digest`]). These rows are the same for
--- every closure of a run, so they are written once and each sealed database starts as a copy ([`closure_fill`]). A
--- module's key and tests are left empty (the compile's, and the tree's own). A module's `imports` rows are copied
--- regardless of what they require; each sealed database keeps those whose required module it holds. A
--- standard-library module's stub ([`internal.build.syntax_stub`]), which a checker run by the worker reads in place
--- of its source, and its `places` (which `cosmic lsp` uses for go to definition of standard-library symbols) are
--- copied too. Time zones, CA roots and web assets are copied if the base holds the module that reads them, and
--- otherwise if a sealed database's closure does. They are most of a small database's bytes.
---
--- The base for a run's narrowed databases ([`library_of`]) holds only what every worker loads. Each narrowed
--- database then runs these statements again, with `temp.extra` holding the library modules its closure requires.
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

--- Inserts into `temp.extra` every module of the program that the projection lacks.
local library_whole <const> = "INSERT OR IGNORE INTO temp.extra SELECT path FROM program.modules WHERE path NOT IN " ..
  "(SELECT path FROM whole.modules)"

--- Statements that copy each of the program's data tables into a sealed database (or its base) if the database holds
--- the module that reads the table and has none of its rows yet.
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

--- Statements that [`write_sealed`] runs on a copy of the run's base ([`base_fill`]) to build the sealed database for
--- `closure` (a worker's closure store). A module from the closure replaces the base's row at the same path, along
--- with its stub, its `places`, and its `decl_imports` if the closure has any (in cosmic's own tree, what a worker
--- loads may be a module of the tree). Each module's and declaration's `decl_imports` rows, which
--- [`internal.build.plans`] reads for a standard-library module resolved by a project's compile, come from the same
--- source as its own row: the closure (covered by its store's digest), or else the program (covered by the key as the
--- module is, via [`library_digest`] or `epoch` for what every worker loads). Finally, `imports` rows that require a
--- module not in the database are deleted.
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

--- Reads and returns the database carried by the artifact at `file`, reading only its byte range in the file
--- ([`artifact.database_in`]). The launcher and cores ahead of it make up most of an artifact that carries every
--- core, so reading the whole file would read and discard them on every run that seals. If `asked` is given, it is
--- called with each range read from the file so tests can verify the ranges read. Returns nil and an error message if
--- the file cannot be opened or read, or is not an artifact.
function test_key.program_database(file: string,
                                   asked?: function(offset: integer, length: integer)): artifact.Carried?, string
  local opened, open_trouble = Fs.open_read(file)
  if opened == nil then return nil, tostring(open_trouble) end
  local program <close> = opened
  local held: integer = program.fd
  local size_of, stat_trouble = sys.fstat(held)
  if size_of == nil then return nil, stat_trouble end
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

--- Cached base for each sealed database of a run ([`base_fill`]), keyed by the path of the program's database it was
--- written from. Each entry holds the base's bytes, the projection it was written beside (a base that is not narrowed
--- also holds every program module that this projection lacks), and the modules of each walk of [`walked_stamps`]
--- that match the program ([`walk_alike`]).
local bases: mut {string:{whole: string, bytes: string, alike: {string:{string}}}} = {}

--- Returns the key in [`bases`] for the base written from the program's database at `program`, keeping a separate key
--- when `narrowed` is true.
local function base_kind(program: string, narrowed: boolean): string
  return program .. (if narrowed then "\0narrowed" else "" end)
end

--- Returns the sorted list of program modules that the sealed database for `m`'s worker holds in addition to its
--- closure and what every worker loads. This includes every module that the tree lacks and the closure requires,
--- directly or indirectly, plus what the library reaches by name alone ([`internal.build.library_by_name`]).
---
--- Returns nil if the sealed database holds every program module that the tree lacks:
---
--- - `m` declares `lua` or `nests`, or its worker is not sandboxed: it may start this program again on that database
---   to run a chunk that requires any of those modules.
--- - The closure's own modules require [`cosmic.store`], which may read any of those modules, and the data tables
---   beside them, by name.
--- - The closure checks Teal ([`checks_teal`]) and reads the modules that the checked text requires.
--- - Cosmic's own tree lacks no program modules.
--- - The program's `imports` cannot be read, so what the library requires is not known.
---
--- A test that has [`cosmic.fake.build`] seal a module it does not require (which that function's contract refuses)
--- may find that module, or part of its closure, missing.
local function library_of(rec: Recording, sealing: Sealing, m: Module): {string}?
  local roots, effective = rec.required_elsewhere, rec.effective[m.path]
  if not rec.sandbox or roots == nil or effective == nil or effective.lua == true or effective.nests == true or
      checks_teal(rec, m) then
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
    if starts ~= nil then starts[#starts + 1] = LibraryByName.RELAY end
    requires = read
    sealing.library_requires = read
  end
  local wanted: mut {string} = {}
  for _, name in ipairs(LibraryByName.ASKED) do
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

--- Returns the [`Sealing`] state used to seal this run's worker databases, creating it the first time it is needed.
--- It extracts this program's own database from its artifact and writes it to a per-run directory that the worker's
--- user can read. A root runner's workers run as their own user, which cannot enter the 0700 directory that
--- [`Fs.mkdtemp`] creates. The parent directories are those of the temporary directory and must be accessible to that
--- user too; startup reports if they are not. Returns nil and an error message if sealing is unavailable, recording
--- the error once.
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
    return refuse("this program is not a portable artifact to take a database from")
  end
  local carried: artifact.Carried? = nil
  local split_trouble = ""
  -- A copy for the workers, each of which tells what it reads of the database it runs on.
  local _ = artifact.copied(function(): boolean
    local found, trouble = test_key.program_database(file)
    carried, split_trouble = found, trouble
    return found ~= nil
  end)
  local parts = carried
  if parts == nil then return refuse(file .. ": " .. split_trouble) end
  if parts.host then
    return refuse(file .. ": a host program has no database to seal from")
  end
  local database = parts.database
  -- A root runner's workers run as their own user, which must be able to search every directory above the database.
  -- Use the temporary directory, or /tmp if the temporary directory is not searchable (a nested run's temporary
  -- directory is inside a test's own 0700 directory). Report this once if neither is searchable, instead of failing
  -- with an opaque refusal when each worker starts.
  local must_reach = rec.sandbox and sys.getuid() == 0
  --- Returns a sentence describing the first directory above `path` that other users cannot search, or "".
  local function shut_above(path: string): string
    if not must_reach then return "" end
    local above = Fs.dirname(path)
    while above ~= "/" and above ~= "." do
      local there, _ = sys.stat(above)
      if there ~= nil and (there.mode & 1) == 0 then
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
    -- Create a unique directory in /tmp.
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
  local opened, open_trouble = sys.chmod(directory, tonumber("755", 8)!)
  if not opened then return fail(directory .. ": " .. tostring(open_trouble)) end
  local path = directory .. "/program.db"
  local written, write_trouble = Fs.write(path, database)
  if not written then return fail(tostring(write_trouble)) end
  rec.sealing = { directory = directory, program = path }
  return rec.sealing, ""
end

--- Removes the directory of this run's sealed databases once no worker uses them.
function test_key.drop_sealing(rec: Recording)
  -- A store written when its worker started, because it could not be written earlier, recreated the database.
  drop_extraction(rec)
  local sealing = rec.sealing
  if sealing == nil then return end
  rec.sealing, rec.sealed = nil, {}
  bases[base_kind(sealing.program, false)] = nil
  bases[base_kind(sealing.program, true)] = nil
  local gone, trouble = Fs.remove_tree(sealing.directory)
  if not gone then log:complain("test: " .. tostring(trouble)) end
end

--- Returns the meta rows for a worker's sealed database, read from the running process with `read` ([`Store.meta`]).
--- The rows include:
---
--- - the digest of this core, which a core started on the file checks
--- - the module that runs
--- - the runtime's basis
--- - the digest of the core's inputs if `with_image` is true (when the worker's closure reads it, as its closure
---   store holds it), or the marker that withholds it otherwise (as its store does)
--- - the compiler's identity if `with_compiler` is true (when the worker's key holds it)
---
--- Returns nil and an error message if the process has no core digest or runtime basis, or has no image digest when a
--- worker reads it.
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
    local value = read("compiled_by")
    if value ~= nil then meta[#meta + 1] = { "compiled_by", value } end
  end
  return meta, ""
end

--- Stamps that a sealed database carries for code a worker reads, keyed by name with the [`internal.build.code_walk`]
--- walk each is computed over: the code that compiles ([`internal.build.code_identity`]) and the analyzer
--- ([`internal.build.importer`]'s `analyzer_identity`).
local walked_stamps <const>: {{key: string, walk: string}} = { { key = "stamp_coded", walk = CodeWalk.pipeline },
  { key = "stamp_analyzer", walk = CodeWalk.analyzer } }

--- The keys of [`walked_stamps`], read from a program's database at once.
local walked_keys <const>: {string} = (function(): {string}
  local keys: mut {string} = {}
  for _, walked in ipairs(walked_stamps) do
    keys[#keys + 1] = walked.key
  end
  return keys
end)()

--- Returns the modules of the walk `which` ([`internal.build.code_walk`]) that `sealed` and `program` reach
--- identically over their `imports`, each with its source and the same hash. Returns nil if they differ or if
--- `sealed` holds no root of the walk.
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

--- Returns the [`walked_stamps`] entries from `program` ([`internal.build.stamp`]'s `read`) that apply to `sealed`:
--- each stamp that `program` holds for its own rows if `sealed` holds that walk's code identically to `program`. Both
--- databases must reach the same modules over `imports`, each with its source and the same hash; the analyzer stamp
--- also includes the runtime's basis, which [`test_key.sealed_meta`] copies. The code a worker carries on `sealed`
--- then works out the same, so the worker reads the stamps instead of lexing each walk again for each test that
--- builds a pipeline. A walk's source is always a module, never a declaration: no path in the tree is both.
---
--- Stamps are read regardless of COSMIC_STAMPS, because a worker does not see COSMIC_STAMPS, so the database is the
--- same either way. If `stamped` is given, it supplies `program`'s stamps by key, read once for all sealed databases
--- in a run. If `known` is given, it marks each walk already known to match; those walks are not walked again.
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

--- Returns the [`walked_stamps`] values of `program`, a copy of the running program's database. Binding a database's
--- stamps to its rows digests every module. This process has done so for its own database ([`Stamp.carried`]), so a copy
--- that records the same digest of its rows is not digested again.
local function copied_stamps(program: Sqlite.Handle): {string:string}
  local own: string? = nil
  -- Told as a read of none, as [`Stamp.carried`]'s is: what this finds changes only how the copy is checked.
  local _ = artifact.read_as({}, function(): boolean
    if Stamp.carried() then own = Stamp.written(Stamp.of) end
    return true
  end)
  local rows, _ = program:rows("SELECT key, value FROM meta WHERE key IN ('stamp_of', 'stamp_coded', 'stamp_analyzer')")
  local held: mut {string:string} = {}
  for _, row in ipairs(rows or {}) do
    local value = row:as_text(2)
    if value ~= nil and value ~= "" then held[row:text(1)] = value end
  end
  if own == nil or held[Stamp.of] ~= own then return Stamp.read_all(walked_keys, program) end
  return held
end

--- Cached [`walked_stamps`] values for each program database, indexed by database path and then by stamp key. Binding
--- them to the database's rows digests every module, so they are read once per run instead of once per sealed
--- database.
local program_stamps: mut {string:{string:string}} = {}

--- Opens `path` for writing and attaches each entry of `attached` (a name and a path). The file is written aside and
--- moved into place whole or not at all, so a disk journal and a sync per commit would only cost time (uses MEMORY
--- because a defensive handle refuses OFF). Returns nil and an error message if it cannot be opened.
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
    local ok, why = db:run("ATTACH DATABASE ?1 AS " .. pair[1]!,
      { { text = pair[2] } })
    if not ok then return fail(tostring(why)) end
  end
  return db, ""
end

--- Runs each statement in `statements` on `db`, except those that read the attached closure's `places` if `placeless`
--- is true.
local function run_fill(db: Sqlite.Handle, statements: {string}, placeless?: boolean): (true) | (nil, Failure)
  for _, statement in ipairs(statements) do
    if placeless ~= true or statement:find("closure%.places%f[^%w_]") == nil then
      local done, done_trouble = db:exec(statement)
      if not done then return nil, Failure.new(tostring(done_trouble)) end
    end
  end
  return true
end

--- Writes the base of the run's sealed databases ([`base_fill`], [`data_fill`]) in the run's directory from the
--- program's own database (`sealing`) and the projection `whole`. The base holds the modules every worker loads
--- ([`worker.loads`]) and, unless `narrowed` is true ([`library_of`]), every module the tree lacks. Returns the
--- base's bytes and the modules of each walk that it holds identically to the program. Returns nil and an error
--- message if it cannot be written or read back.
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
    local based, based_trouble = run_fill(db, base_fill)
    if not based then return nil, based_trouble end
    return run_fill(db, data_fill)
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

--- Writes the sealed database to `out` for the closure store at `store` (which was written from the projection
--- `whole`). It starts from a copy of the run's base ([`write_base`]), written once per run, and adds:
---
--- - the statements in [`closure_fill`] and [`data_fill`]
--- - the meta rows that a core running on a database reads ([`test_key.sealed_meta`])
--- - the program stamps whose code it holds ([`test_key.sealed_stamps`]), bound to its rows
---   ([`internal.build.stamp`]'s `of`)
---
--- If `library` is given, it lists the modules missing from the tree that the database includes from the program
--- ([`library_of`]). If `declarations` is true, it includes the program's declarations as well. The file is written
--- aside and moved into place so any file at `out` is whole.
local function write_sealed(sealing: Sealing, store: string, whole: string, out: string,
                            with_compiler: boolean, with_image: boolean, library?: {string},
                            declarations?: boolean): boolean, string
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
      if library ~= nil then
        local ok, why = db:exec("CREATE TEMP TABLE extra (path TEXT PRIMARY KEY)")
        if not ok then return nil, Failure.new(tostring(why)) end
        for _, name in ipairs(library) do
          local named, name_trouble = db:run("INSERT INTO temp.extra (path) SELECT ?1 WHERE NOT EXISTS " ..
              "(SELECT 1 FROM main.modules WHERE path = ?1)", { { text = name } })
          if not named then return nil, name_trouble end
        end
        local carried, carry_trouble = run_fill(db, base_fill)
        if not carried then return nil, carry_trouble end
      end
      -- A pure closure store leaves out the tables of text-derived rows ([`internal.build.closure_store`]'s `write`).
      local carried, carried_trouble = db:rows(
        "SELECT name FROM closure.sqlite_master WHERE type = 'table' AND name = 'places'")
      if carried == nil then return nil, carried_trouble end
      local left_out = #carried == 0
      local closed, closed_trouble = run_fill(db, closure_fill, left_out)
      if not closed then return nil, closed_trouble end
      if declarations == true then
        local ok, why = db:exec("INSERT OR IGNORE INTO main.decls SELECT path, source FROM program.decls ORDER BY path")
        if not ok then return nil, Failure.new(tostring(why)) end
      end
      local data, data_trouble = run_fill(db, data_fill)
      if not data then return nil, data_trouble end
      if left_out then
        -- Mark a pure worker's database as pure and omit every table its closure store withholds. Querying a withheld
        -- table fails and says what to declare, matching how readers of a missing text table refuse
        -- ([`internal.cosmic.symbols`]'s `refuse_withheld`).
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
        stamped = copied_stamps(program)
        program_stamps[sealing.program] = stamped
      end
      -- A walk that matches in the base still matches if the closure holds none of its modules: the closure's rows
      -- replace neither the walk's modules nor their `imports`.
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
  local readable, chmod_trouble = sys.chmod(aside, tonumber("644", 8)!)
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

--- Returns the path to the sealed database that a worker for `m`'s tests runs on, creating it in the run's directory
--- ([`sealing_for`]) if it does not yet exist. Each closure store is sealed once, however many modules share it. The
--- database holds:
---
--- - the modules of its closure store, which its key holds by address
--- - the program's own rows for what every worker loads, which its key holds by the harness's epoch
--- - the program's rows for what the tree lacks (the standard library in a project's tree) that it may read
---   ([`library_of`]), which its key holds with the rest ([`library_digest`])
---
--- Nothing else from the program is included, so no `Store` read, searcher or `require` in a worker or a process it
--- starts reaches a module its key does not hold. Returns nil if `m`'s worker is not sealed ([`seals`]), or nil and
--- an error message if the database cannot be created.
local function sealed_for(rec: Recording, m: Module): string?, string
  if not seals(rec, m) then return nil, "" end
  local with_compiler = reads_compiler(rec, m)
  -- A worker whose key holds the compiler's identity reads it, so its database holds it. That database is a separate
  -- file from the one for the same closure store without the identity.
  local name = rec.stores[m.path]! .. (if with_compiler then "-compiler" else "" end)
  local kept = rec.sealed[name]
  if kept ~= nil then return kept, "" end
  local started = Clock.monotonic_ns()
  local sealing, sealing_trouble = sealing_for(rec)
  if sealing == nil then return nil, "its sealed database: " .. sealing_trouble end
  local store, store_trouble = given_store(rec, m)
  if store == nil then return nil, store_trouble end
  local path = sealing.directory .. "/" .. name .. ".db"
  local with_image = reads_image(rec, m)
  local library = library_of(rec, sealing, m)
  local written, trouble = write_sealed(sealing, store, projection_of(rec), path, with_compiler, with_image, library,
    checks_teal(rec, m))
  if not written then return nil, "its sealed database: " .. trouble end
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

--- Memory held by a forked copy that writes closure stores beyond what it shares with the parent process, with room
--- to spare ([`fanout.copies`]): a store's rows are copied and indexed in its own connection's page cache.
local store_copy_bytes <const> = 256 * 1024 * 1024

--- The minimum number of stores to fork a copy for ([`fanout.copies`]): a store costs about 50 ms to write.
local stores_per_copy <const> = 8

--- Returns how many copies [`test_key.write_stores`] forks to write `count` stores on this host, or 0 if it writes
--- none.
function test_key.store_copies(count: integer): integer
  return fanout.copies(count, Proc.cpu_count(), store_copy_bytes, nil, stores_per_copy)
end

--- Writes the closure stores that are missing from the checkout for `modules` with tests to run. When there are
--- enough stores, it forks copies of this process ([`internal.build.compile_fanout`]) so a cold run does not write
--- them on one core of several. Each copy writes a store aside and moves it into place, just as [`store_at`] does;
--- [`store_at`] writes any store a copy could not. A store that cannot be written fails the tests it is for when
--- their workers start ([`given_store`]).
function test_key.write_stores(rec: Recording, modules: {Module})
  local directory = stores_directory(rec.root)
  local due: mut {string} = {}
  local names_of: mut {string:{string}} = {}
  for _, m in ipairs(modules) do
    local address = rec.stores[m.path]
    if address ~= nil and names_of[address] == nil then
      names_of[address] = rec.closures[m.path] or {}
      local there, _ = sys.stat(directory .. "/" .. address .. ".db")
      if there == nil then due[#due + 1] = address end
    end
  end
  local copies = test_key.store_copies(#due)
  local extraction: string? = nil
  if copies > 0 then
    local _, _ = Fs.mkdirs(directory)
    local found, _ = extraction_for(rec)
    extraction = found
  end
  if extraction ~= nil then
    local started = Clock.monotonic_ns()
    local projection, basis = projection_of(rec), assert(rec.basis)
    -- COSMIC_TEST_STORE_COPIES_FAIL stands in for a copy that fails before it writes, for a test
    -- (internal/build/store_copies_test.tl).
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
  end
  for _, address in ipairs(due) do
    local _, _ = store_at(rec, address, assert(names_of[address]))
  end
end

--- Returns the policy that `job`'s worker starts under ([`internal.build.test_policy`]), built from its path plan
--- (`job.plan`). [`worker.invocation`] adds the environment, giving the policy's `set_env` the worker's entire
--- environment. Returns nil and an error message if its directory cannot be created.
local function policy_of(rec: Recording, job: Job): Sandbox.Policy?, string
  local effective = rec.effective[job.m.path]!
  local policy = test_policy.worker(assert(job.plan), effective)
  if effective.noexec_ready == true then
    local made, made_trouble = Fs.mkdirs(assert(job.scratch) .. "/noexec")
    if not made then return nil, "its private noexec scratch: " .. tostring(made_trouble) end
  end
  return policy, ""
end

--- Which absence a module reports when it has several, the worst first.
local UNMET_RANK <const>: {string:integer} = { refused = 3, na = 2, skipped = 1 }

--- Returns the sorted host requirement names declared by `m`'s policy ([`host_names.check`]). A module that declares
--- loopback addresses also requires `loopback`: the addresses already show its tests reach loopback, so the name is
--- derived here instead of written beside them in every module.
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

--- Asks the host once for every requirement declared by `modules` ([`host_requires`]) before any worker starts, and
--- decides each module. If all of a module's requirements are present, the module runs and its key holds each result
--- (`rec.answered`). Otherwise, none of its tests starts (`rec.unmet`):
---
--- - a requirement whose name breaks the table's rules fails (`refused`)
--- - a requirement a platform never has is not applicable (`na`)
--- - a requirement this host lacks is skipped
---
--- An n/a or a skip of a requirement promised by the run's leg (`promises`, named by `leg`; none for a run that is
--- neither held nor a leg's) fails its module, naming the requirement and the leg. A missing requirement that the leg
--- does not promise fails nothing.
---
--- `sandbox` returns whether a worker can be sandboxed here, which a requirement for sandboxing asks.
--- `sandboxed_workers` is whether this run's workers run sandboxed (the runner's `choose_sandbox` outcome, settled
--- before this is called), which settles `loopback` when workers are sandboxed. `pinned_zig` settles the requirement
--- of that name ([`host_requires.Context`]'s `pinned_zig`).
---
--- Returns the host that was asked, or nil if no module requires anything.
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
        -- COSMIC_TEST_PLATFORM=other stands in for a platform without Linux's requirements or a portable artifact on
        -- a host that has them, for tests of this runner and for CI running tests as macOS runs them. It makes
        -- modules not applicable, which keeps no verdict and fails no run.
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
          -- A sandboxed worker looks up a program on its own PATH, not the runner's. The probe finds the file the
          -- worker would.
          path = if sandboxed_workers then test_sandbox.path else nil end,
          -- Uses only the environment a worker receives, not all the runner holds. Otherwise an `env:` for a variable
          -- no worker gets would use the runner's.
          getenv = function(name: string): string? return test_key.worker_view()[name] end,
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
          if unmet == nil or UNMET_RANK[kind]! > UNMET_RANK[unmet.kind]! then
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

--- Reads once, before any test is keyed, all shared inputs for test keys and freezes them on `rec`: each selected
--- module's closure and declarations, the stores of the closures, and the host, system and launcher identities.
--- Returns nil on success, or an error message if gathering fails. The runner stops with that reason.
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
  for _, path in ipairs(from.apart) do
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
  -- Every key holds any module the binary carries that is not a module of the tree (in a project's tree, the standard
  -- library) via [`library_digest`]. A worker may load any of those it is given ([`library_of`]).
  for name in pairs(rec.carried) do
    if by_path[name] == nil then rec.carried[name] = nil end
  end
  local edges, edges_trouble = projection_edges(from.database)
  if edges == nil then return edges_trouble end
  local type_only, declared_modules = edges.type_only, edges.declared_modules
  rec.type_only = type_only
  rec.declared_modules = declared_modules
  -- Only a sandboxed worker is held to the store and the files it is given. An unsandboxed worker reads the real
  -- tree, which a key without the imports' sources would not follow.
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
    -- A host program the module grants brings the host files it needs to start. The key holds each of those files by
    -- its contents.
    effective.host = host_program.complete(effective.host, test_sandbox.path)
    test_sandbox_probe.resolve_noexec(effective, rec.sandbox, noexec_probes)
    rec.effective[m.path] = effective
  end
  -- Loads digests hashed by an earlier run so keying does not read them again ([`internal.build.declared_key`]).
  local remembered, remembered_trouble = records:rows(
    "SELECT path, signature, sha256 FROM digests")
  if remembered == nil then return records_path .. ": " .. tostring(remembered_trouble) end
  local earlier: mut {{string}} = {}
  for _, row in ipairs(remembered) do
    earlier[#earlier + 1] = row:texts()
  end
  local digests = declared_key.digests(from.root, earlier)
  rec.digests = digests
  -- Uses what the run that started this one keyed the program as. Without it, this run, in a tree of its own, would
  -- read the program whole.
  local seed = Env.read("COSMIC_TEST_LAUNCHER")
  if seed ~= nil then declared_key.seed_launcher(digests, seed) end
  -- A core with debug information, such as the checked core, is keyed by its image (internal.build.core_image). Its
  -- DWARF data names the directory where musl was first built, which moves between CI runs and does not affect any
  -- test verdict. A stripped release core is keyed as the binary names it.
  local host_image = Store.meta("host_image")
  local store_runtime = identity
  if host_image ~= nil and rec.runtime:sub(1, #identity) == identity then
    store_runtime = declared_key.runtime_identity(digests_of(rec), identity, host_image,
      Store.meta("runtime_basis") or "")
    rec.runtime = store_runtime .. rec.runtime:sub(#identity + 1)
  end
  rec.core = store_runtime
  rec.store_runtime = store_runtime
  -- Addresses the store of each selected module's closure, salted with the core above. A whole run removes all other
  -- stores here.
  rec.projection = from.database
  local addressed, address_trouble = address_stores(rec, selected_modules, by_path, declarations)
  if not addressed then
    return "test: the stores of the test modules' closures: " .. address_trouble
  end
  if from.whole then
    sweep_stores(rec, rec.stores)
  elseif #from.apart == 0 then
    -- A run that left tests out cannot address their stores and removes none.
    rec.others = { modules = from.modules, by_path = by_path, declarations = declarations }
  end
  -- The compiler a checked run's modules were compiled by
  -- ([`importer.compile`]'s `checks`).
  local compiled_with = from.tool
  if from.checks then
    compiled_with = importer.checked_tool(compiled_with)
  end
  rec.compiler = compiled_with .. " " .. from.compiled_by
  rec.host = declared_key.host_identity(digests_of(rec))
  local cpu = declared_key.host_cpu()
  -- In a project tree, COSMIC_TEST_CPU_SALT stands in for a processor with other features, as
  -- COSMIC_TEST_COMPILER_SALT does for a compiler (internal/build/sandboxed_verdicts_test.tl).
  local cpu_salt = Env.read("COSMIC_TEST_CPU_SALT")
  if not from.own_tree and cpu_salt ~= nil and cpu_salt ~= "" then
    cpu = hex_sha256(cpu .. "\0" .. cpu_salt)
  end
  rec.cpu = cpu
  rec.system = declared_key.system_identity(digests_of(rec))
  tool_of(rec)
  -- The runtime identity holds the core an artifact selects, not the launcher and manifest that selected it. A test
  -- that does not run the program is keyed by them nowhere else.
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

--- Returns the compiler identities named by the running binary: the compiler that compiles a tree (`tool`) and the
--- compiler that compiled the binary (`compiled_by`). A verdict's key includes them when its closure reads them
--- ([`declared_key.reads_compiler`]).
---
--- When `own_tree` is false and COSMIC_TEST_COMPILER_SALT is set, salts both identities to stand in for a compiler
--- with another identity that produces the same bytecode, without a separate binary
--- (internal/build/sandboxed_verdicts_test.tl). The tree is compiled under this identity and the run keys by it, so a
--- test can verify that only closures reading the compiler identity change keys.
function test_key.compiler_identity(own_tree: boolean): Compiler
  local tool = require("internal.build.code_identity").coded()
  local compiled_by = Store.meta("compiled_by") or ""
  local compiler_salt = Env.read("COSMIC_TEST_COMPILER_SALT")
  if not own_tree and compiler_salt ~= nil and compiler_salt ~= "" then
    tool = hex_sha256(tool .. "\0" .. compiler_salt)
    compiled_by = tool
  end
  return { tool = tool, compiled_by = compiled_by }
end

--- Returns the runtime of the running binary ([`Runtime`]). Returns nil and an error message if the binary has no
--- runtime identity or its data tables cannot be digested.
---
--- Every verdict is also keyed on the data tables the binary carries ([`schema.tables_digest`]).
--- `cosmic pack --refresh` replaces zones and roots without changing the runtime identity, and a test that reads a
--- table could fail on the refreshed binary. Every test is keyed on these tables, not only tests that read one,
--- because table reads go through `Store`'s own connection and are not observed. A refresh is rare enough that
--- rerunning all tests costs little. The digest is computed from the binary's own rows rather than a recorded value,
--- which a refresh or a writer that did not know to update it would leave stale.
function test_key.runtime_of(): Runtime?, string
  local identity = Store.meta("runtime") or ""
  if identity == "" then
    return nil, "the running binary has no runtime identity"
  end
  local tables, tables_trouble = binary_tables()
  if tables == nil then
    return nil, "the running binary's data tables: " .. tables_trouble
  end
  return { identity = identity, runtime = identity .. " tables " .. tables }, ""
end

--- Returns `runtime` with the part added for a sandboxed run: the isolation and promises common to every worker's
--- policy ([`test_policy.common`]) and the policy-building code in `made` (the digests of the harness's modules).
--- This ensures an edit to a grant reruns the tests without bumping the epoch. Sandboxed verdicts have their own
--- runtime, keeping them separate from unsandboxed verdicts so neither stands for the other.
function test_key.sandboxed_runtime(runtime: string, made: {string:string}): string
  return runtime .. " sandboxed policy " ..
    hashing.hex_sha256(test_policy.common() .. "\0" ..
        (made["internal.build.test_policy"] or "") .. "\0" .. (made["internal.build.test_sandbox"] or ""))
end

--- Returns `runtime` tagged for a run whose workers are not sandboxed. The pinned COSMIC_TEST_SANDBOX and
--- the " sandboxed" mark already distinguish these verdicts from a sandboxed run's, and this tag makes it explicit in
--- the key itself (internal/build/declared_unenforced_test.tl).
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

--- Finished tests in the current run whose verdicts are not yet kept, in the order they ended. [`test_key.begin`]
--- clears this list: entries left by a run that ended in an error do not belong to the next run.
local waiting: mut {Waiting} = {}

--- The maximum number of finished tests that wait for one check of their inputs. If a run ends with no chance to keep
--- them (a kill no guard catches), those verdicts are lost and those tests run again.
local waiting_most <const> = 64

--- Sets on the recording the harness and runtime values that every key of the run holds: the runtime, whether workers
--- are sandboxed, the epoch, the timeout, the salt for store addresses, and the modules a worker's loads are limited
--- to.
---
--- In a tree that is not cosmic's own, a test can stand in for an edit to the code that writes a closure store. This
--- lets the test see an edit change every key that holds a store without a binary of its own
--- (internal/build/sandboxed_verdicts_test.tl). The stand-in is mixed into the salt, never used in its place, so one
--- address still names one store's bytes.
function test_key.begin(rec: Recording, from: Begin)
  waiting = {}
  rec.runtime = from.runtime
  rec.sandbox = from.sandbox
  local digest = from.harness.digest
  -- In a project tree, COSMIC_TEST_HARNESS_SALT stands in for an edit to the harness, as COSMIC_TEST_STORE_SALT does
  -- for the store's writer (internal/build/sandboxed_verdicts_test.tl).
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
    -- holds.
    rec.checks_part = GrammarMode.checks_format
  end
  local store_salt = Env.read("COSMIC_TEST_STORE_SALT")
  if not from.own_tree and store_salt ~= nil and store_salt ~= "" then
    rec.store_salt = hex_sha256(rec.store_salt .. "\0" .. store_salt)
  end
end

--- Keys the test `id` of `m` and looks up its verdict. A test is keyed by what it is given and runs unless a passing
--- verdict exists under that key, either here (`verdicts`, by key) or in another checkout. It always runs if `forced`
--- (by --all or COSMIC_TEST_ALL) or if it reaches a network beyond loopback, which no key holds.
---
--- A checked run uses only checked verdicts, separated by the `checks` part of the key. A test that met a violation
--- keeps no verdict, so it runs again and reports the violation again ([`test_key.keep`]). No verdict is assumed.
--- Shared verdicts are consulted only if `consult` is true and nothing here settles the test.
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
    -- Reuses an observed verdict only when no verdict is held under the key. A kept failure or a forced run
    -- (`--all`), whose record of what it read must still be forgotten, is never bypassed. A forced run keeps or
    -- forgets that record too.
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

--- Returns the job for a test whose `found` lookup says to run it. The job uses the key from `found` and no other,
--- and [`test_key.keep`] stores its verdict under that key.
function test_key.job_of(found: Lookup, m: Module, name: string, id: string): Job
  assert(found.outcome == "run", "a job is made of a lookup that says to run it")
  return { m = m, name = name, id = id, declared = found.key, rest_key = found.rest_key }
end

--- Records, as this run's own, the passing verdict this checkout already held for a test whose `found` lookup says it
--- stands. Returns true on success, or false and an error message if recording fails.
function test_key.stand_verdict(rec: Recording, found: Lookup): boolean, string
  assert(found.outcome == "stand", "a verdict stands only where its lookup says so")
  local key, stood = assert(found.key), assert(found.own)
  rec.owed.used[#rec.owed.used + 1] = key
  return test_key.record_verdict(rec.records, key, true, stood.run_at_ns, rec.run,
    stood.elapsed_ns)
end

--- Records, as this run's own, the passing verdict another checkout reached for a test whose `found` lookup says to
--- share it, so a later run in this checkout can stand on it without the shared cache. Returns true on success, or
--- false and an error message if recording fails.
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

--- Returns true if a checked run's worker met no violations: `report` has no recorded violations and none were
--- dropped. A nil `report` counts as no violations.
function test_key.met_nothing(report: worker.Report?): boolean
  if report == nil then return true end
  return #(report.violations or {}) == 0 and (report.dropped or 0) == 0
end

--- Judges a finished job's worker using [`internal.build.test_worker`]'s `judge`. It uses the worker's report, or the
--- failure explaining why there is no report (`trouble`, the process `result`, or `refused` if the test was refused
--- before starting). When `unavailable` is set with a reason, the host cannot check the test and it passes without
--- checking anything. A key holds what a worker runs via [`worker.loads`] and the test's closure, so a worker that
--- ran a carried module of the tree outside both fails its test.
---
--- A pass that called [`Test.skip`] is a skip. A pass that made no call to `assert` is unchecked and fails a held
--- run, except for an example (`*_example.tl`), which shows how code is used and passes by running. Neither a skip
--- nor an unchecked pass is kept as a verdict, pass or fail, so it runs again on the next run, and runs as its own on
--- a host that can check it (whose key differs).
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
    -- A worker's reads count toward this run when a test started it. The worker is started to list its reads only in
    -- its report (core/coverage.c), so it either reported all of them there or counts as having read every module.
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
  -- A skip that names a requirement the leg promises is a failure, like a module that requires it. The leg promised
  -- the host has what the test found missing.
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
  -- A checked run keeps no verdict for a test that met a violation. The test runs again every time so every run
  -- reports it, and the violation count a standing run prints is the whole run's.
  local report = judgement.report
  local clean = not rec.checks or test_key.met_nothing(report)
  return { report = report, passed = passed, message = message, skipped = skipped,
    unchecked = unchecked, deliberate = judgement.deliberate or "",
    checked = skipped == "" and not unchecked, clean = clean }
end

--- Returns true if test `id` of `m` still reaches `key`, the key computed before it started. Its declared inputs must
--- match what they were; otherwise the verdict describes no single state of them and is not kept.
local function holds(rec: Recording, m: Module, id: string,
                     key: string?): boolean
  return key ~= nil and declared_of(rec, m, id) == key
end

--- Records the verdict of a finished `job` under its key (`job.declared`, [`test_key.job_of`]). A job with a nil key
--- is not recorded and runs every time. `judged` gives the outcome: `judged.passed` is the verdict, `judged.checked`
--- is whether the test checked something, and the worker's report is needed to keep a pass for shared verdicts.
--- `elapsed` is the job's duration.
---
--- A verdict is kept only for a test that checked and still reaches its key: its declared inputs must be as they were
--- before it started ([`holds`]), or the verdict describes no single state of them. If a test fails after its inputs
--- changed while it ran, the failure describes no single state of them, but it may be from the state it started with;
--- any pass kept under that key is deleted.
local function keep_now(rec: Recording, job: Job, judged: Judged, elapsed: integer)
  local id, key = job.id, job.declared
  -- A pass that met a violation is kept as a failure is: it does not stand, and a pass that stood under its key is
  -- gone.
  local passed, checked = judged.passed and judged.clean, judged.checked
  local held = holds(rec, job.m, id, key)
  if key ~= nil and held and checked then
    local saved, save_trouble = test_key.record_verdict(rec.records, key, passed,
      rec.run_at_ns, rec.run, elapsed)
    if not saved then
      rec.errors[#rec.errors + 1] = id .. ": verdict: " .. save_trouble
    end
  elseif key ~= nil and not passed then
    -- Its inputs changed while it ran, so the failure describes no single state of them. It may be from the state it
    -- started with, so any pass kept under that key is deleted.
    local saved, save_trouble = rec.records:run("DELETE FROM verdicts WHERE key = ?1",
      { text(key) })
    if not saved then
      local said = id .. ": verdict: " .. tostring(save_trouble)
      rec.errors[#rec.errors + 1] = said
    end
  end
  -- A pass another run shared under its key is also removed if the test failed.
  if key ~= nil and not passed then
    rec.owed.failed[#rec.owed.failed + 1] = key
  elseif key ~= nil and passed and checked and held and judged.report ~= nil then
    rec.owed.kept[#rec.owed.kept + 1] = { key = key, test = id,
      packed = assert(rec.by_test[id], "a reported test's hits are taken"), elapsed_ns = elapsed }
  end
  local rest_key = job.rest_key
  if rest_key ~= nil then
    observed_keep(rec, id, rest_key, key, passed and checked and held, judged.report, elapsed)
  end
end

--- Records the verdict of every waiting test ([`test_key.keep`]) using [`keep_now`], checking each declared input
--- once. Every waiting test finished before this check, so it sees the same inputs each test would see on its own
--- afterward, and a module's inputs are digested once for all of its waiting tests. The runner calls this once no
--- test is left to collect, however the run ended.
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

--- Queues the verdict of a finished `job`, as `judged` with duration `elapsed`, for [`keep_now`]. It is batched with
--- tests that finish after it, up to `waiting_most`, under one check of their inputs ([`test_key.keep_waiting`]).
---
--- The check happens after the test ends, which is all its verdict requires. An input that changed while the test ran
--- has changed by then, and an input that changes in between costs a verdict that could have been kept. An input
--- changed and restored before the check is not seen, whenever the check runs.
function test_key.keep(rec: Recording, job: Job, judged: Judged, elapsed: integer)
  waiting[#waiting + 1] = { rec = rec, job = job, judged = judged, elapsed = elapsed }
  if #waiting >= waiting_most then test_key.keep_waiting(rec) end
end

--- Ends keying for a run. Drops the database used to extract stores and lets each key check its inputs again, because
--- a verdict is kept only under a key its inputs still reach after its test has run.
function test_key.close_keying(rec: Recording)
  drop_extraction(rec)
  declared_key.thaw(digests_of(rec))
end

--- Removes stores that no module in the tree names, as this run addresses them, after a run of some modules
--- ([`sweep_stores`]), which [`test_key.gather`] left behind. Does nothing if this run wrote no store, so a run that
--- wrote none does not address modules it did not select. Stores written by a run cut short wait for the next run
--- that writes a store or the next run of every module. A run in the other mode (sandboxed or checked) addresses
--- every store separately, so it removes this mode's stores too, and each is written again.
function test_key.sweep_others(rec: Recording)
  local others, basis = rec.others, rec.basis
  if others == nil or basis == nil or rec.written == 0 then return end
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

--- Saves the digests hashed during a sandboxed run into the working database `records`, so the next run can look them
--- up by `lstat`. A run of the `whole` tree keeps only what it read; a partial run adds to what earlier runs saved.
--- Returns true on success, or false and an error message.
function test_key.persist_digests(records: Sqlite.Handle, rec: Recording,
                                  whole: boolean?): boolean, string
  local digests = rec.digests
  if digests ~= nil and digests.read > 0 then
    local kept, keep_trouble = true, ""
    if whole == true then
      local cleared, clear_trouble = records:exec("DELETE FROM digests")
      if not cleared then kept, keep_trouble = false, tostring(clear_trouble) end
    end
    for _, row in ipairs(if kept then declared_key.kept(digests) else NO_ROWS end) do
      if kept then
        local inserted, insert_trouble = records:run(
          "INSERT OR REPLACE INTO digests (path, signature, sha256) VALUES (?1, ?2, ?3)",
          { text(row[1]!), text(row[2]!), text(row[3]!) })
        kept, keep_trouble = inserted == true, if inserted then "" else tostring(insert_trouble) end
      end
    end
    if not kept then return false, keep_trouble end
  end
  return true, ""
end

--- Returns the result for a worker that could not be started ([`test_key.prepare`]).
local function cannot(trouble: string, refused: boolean, unavailable: string?): Prepared
  return { command = nil, trouble = trouble, refused = refused, unavailable = unavailable }
end

--- State for starting one job's worker ([`test_key.prepare`]): its inputs and what each preparation step fills in,
--- shaped for [`worker.invocation`]. A failing step returns the failure ([`cannot`]); a succeeding step returns nil.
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
  --- The sealed closure database the worker runs on ([`sealed_for`]), or nil if there is none.
  mut sealed?: string
  mut hold: worker.Hold
  mut policy?: Sandbox.Policy
  --- The restriction a worker held "forbid" puts up ([`internal.build.test_hold`]), as `--hold` carries it.
  mut hold_text?: string
  --- How the worker itself is started: `start`, or the core on `sealed`.
  mut started: Proc.Relaunch
  mut relay?: worker.Relay
end

--- Places a sandboxed worker: assigns its store, sealed database, sandbox plan (reused from an earlier job of its
--- module if one exists), and the environment and root from that plan.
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
      "this program is not a portable artifact to take a database from" else
      "it is given no closure store to seal" end
    return cannot("its module declares lua, so what its tests start runs a sealed " ..
        "database of its closure, which cannot be made: " .. why, false, nil)
  end
  local kept = rec.plans[job.m.path]
  local plan: test_sandbox.Plan
  if kept ~= nil then
    plan = test_sandbox.rebind(kept.plan, kept.scratch, scratch, effective)
  else
    plan = test_sandbox.plan(rec.root, scratch, effective, test_key.worker_view(), store, rec.projection)
    if plan.trouble == "" then rec.plans[job.m.path] = { plan = plan, scratch = scratch } end
  end
  if plan.over > 0 then
    return cannot("its sandbox would give it " .. plural.count(plan.over, "path") ..
        " more than the limit", false, nil)
  end
  if plan.trouble ~= "" then
    return cannot(plan.trouble, true, nil)
  end
  job.plan = plan
  -- Where its sandbox gives it the store, whichever that is.
  s.attached = plan.store
  if plan.own_scratch then
    -- The worker creates its scratch directory in its own tmpfs, with no host directory in its root. The runner keeps
    -- no directory for it, and nothing remains once the worker ends.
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
--- An unsandboxed worker receives the environment its key holds (the pinned variables, its declared variables, and
--- the host's cores cache: [`view_of`]), with TMPDIR set to its scratch directory, as a sandbox sets it to
--- [`test_sandbox.scratch`]. The key holds [`test_sandbox.scratch`], not the scratch path that changes every run.
--- Nothing enforces the rest of what the test declares.
---
--- The worker sees the tree at its host path rather than at /tree, so its key includes that path ([`declared_of`],
--- [`declared_key.Spec`]'s `tree`). A verdict that depends on the tree path stands only in a checkout at the same
--- path. No unsandboxed host can present the tree at a fixed path: a bind mount needs the user namespace a sandbox
--- would have, and `getcwd` and `realpath` resolve a link at a fixed name back to the tree's real path.
---
--- A test that declares loopback addresses is keyed as offline, as a sandbox runs it, but runs online here in the
--- host's network namespace. Traffic past loopback goes unnoticed here; a Linux leg's sandbox runs the test offline
--- and fails it.
---
--- The worker attaches its closure store, as a sandbox provides it at the build directory's cosmic.db
--- ([`given_store`]), and runs the core on its sealed closure database ([`sealed_for`]). Nothing blocks it from the
--- program's own file, which only a sandbox hides.
---
--- A process the test starts reads the whole projection here, whereas a sandbox gives it the closure store in place
--- of the projection. Its key holds only the closure store's address; a Linux leg's sandbox enforces what macOS
--- trusts.
local function place_unsandboxed(s: Starting): Prepared?
  local rec, job, scratch = s.rec, s.job, s.scratch
  local store, store_trouble = given_store(rec, job.m)
  if store == nil and store_trouble ~= "" then
    return cannot(store_trouble, false, nil)
  end
  s.attached = store or rec.projection
  -- Even unsandboxed, the worker starts the core on its sealed closure database, so what it and the processes it
  -- starts read of the program matches what its key holds. Only a sandbox keeps it from the program's own file.
  local sealed, sealed_trouble = sealed_for(rec, job.m)
  if sealed == nil and sealed_trouble ~= "" then
    return cannot(sealed_trouble, false, nil)
  end
  s.sealed = sealed
  local homed, home_trouble = test_sandbox.unenforced_home(rec.root, scratch)
  if not homed then
    return cannot(home_trouble, false, nil)
  end
  s.env = test_sandbox.unenforced_environment(test_key.worker_view(), s.effective, scratch, rec.root)
  return nil
end

--- Sets the hold and sandbox policy for a sandboxed worker.
---
--- A sandboxed worker whose module does not declare `tool` may not run this program ([`internal.build.test_hold`]):
--- what it would run is not an input of its test's key. A worker whose module does not declare `nests` may not make a
--- root of its own ([`hold_of`]), and every process it starts learns this from its environment
--- ([`confine.held_variable`]).
local function police(s: Starting): Prepared?
  local given: mut {string:string} = {}
  for name, value in pairs(s.env) do
    given[name] = value
  end
  if s.hold ~= "none" then
    given[confine.held_variable] = s.job.m.path
  else
    given[confine.held_variable] = nil
  end
  s.env = given
  -- The grants hold the worker from its first instruction, but the core it is started from must run to start it, so a
  -- worker whose module does not declare `tool` still restricts itself from running the program again
  -- ([`internal.build.test_hold`]). A worker that may run the program needs no extra restriction: the policy's
  -- ruleset already refuses every mount.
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

--- Returns the environment for `s`'s worker. If the worker may run this program whole ([`tool_use`]), sets
--- COSMIC_TEST_LAUNCHER to this run's [`State.Recording`]'s `launcher_seed`, so a `cosmic test` it starts reuses the
--- seed instead of reading and hashing the program again. No key holds this variable
--- ([`test_key.worker_environment`]): it identifies the program by its `stat` metadata and a digest of its bytes,
--- which a run that finds a different file reads and digests itself.
local function launcher_env(s: Starting): {string:string}
  local seed = s.rec.launcher_seed
  local use = tool_use(s.rec, s.job.m)
  if seed == nil or (use ~= "declared" and use ~= "allowed") then return s.env end
  local given: mut {string:string} = {}
  for name, value in pairs(s.env) do
    given[name] = value
  end
  given["COSMIC_TEST_LAUNCHER"] = seed
  return given
end

--- Sets `s.started` to start a worker on `sealed` as the core, with no launcher, artifact or descriptor of the
--- program. A sandboxed worker starts by this program's name, which its policy's `database` makes the core
--- ([`Child.start`]). An unsandboxed worker starts by the core itself.
local function start_sealed(s: Starting, sealed: string): Prepared?
  if s.rec.sandbox then
    local executable, executable_trouble = Proc.executable()
    if executable == nil then
      return cannot("this program's name: " .. tostring(executable_trouble), false, nil)
    end
    s.started = { argv = { executable }, env = {}, fds = {} }
  else
    s.started = { argv = { s.start.argv[1]!, "--database", sealed }, env = {}, fds = {} }
  end
  return nil
end

--- Opens the report stream for a worker that forks for `forks`, if the worker can fork.
---
--- A worker forks for its module's tests only if each test in sequence can be given what it is promised:
---
--- - A sandbox holds the worker, so it can write only to the sandbox's /tmp, or only to its scratch directory when
---   /tmp is the host's. A module that declares `noexec` uses the host's /tmp, with /noexec bound to a directory in
---   the scratch directory. Between tests, the worker puts back the directory it can write to (/tmp or the scratch
---   directory). Host caches that a module declares are an exception, and every worker already shares them.
--- - A Landlock ruleset holds the worker (its policy's ruleset, under which it may run this program; a worker whose
---   module declares `nests` has no ruleset).
--- - This host's Landlock scopes signals.
---
--- The tests of a module that declares `loopback` share the worker's network. A worker moves to the next test only
--- after the previous test leaves no process, and so no socket held by any process. All a test can encounter from an
--- earlier test is a connection the kernel is still closing (TIME_WAIT), as in an unsandboxed run. A listener still
--- takes the port of a connection whose server closed first (core/socket.c's SO_REUSEADDR). A connection whose client
--- closed first holds only the port the kernel chose for that client.
---
--- TODO: fork in an unsandboxed run (macOS, COSMIC_TEST_SANDBOX=0) once a worker there can tell that a test left no
--- process running, which a pid namespace of its own tells a sandboxed worker.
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

--- Returns what `job`'s worker is given and the command that starts it, as [`worker.invocation`] takes them: its
--- directory, the sandbox's plan of its paths and environment, how it is held, the policy it starts under, and the
--- sealed database it runs on. The program it starts comes from [`worker.program`], and its deadline is the module's
--- timeout from its key ([`timeout_ns_of`]). Set `job`'s `started_ns` before calling this function, because a failure
--- is measured from it. If `forks` lists the names of the module's tests to run, the worker runs each test in a copy
--- of itself when it can ([`Prepared.relay`]). If it cannot, the worker runs only `job`'s single test.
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
  local effective = rec.effective[job.m.path]!
  if effective.noexec == true and effective.noexec_ready ~= true then
    return cannot("", false, effective.noexec_trouble)
  end
  local s: Starting = {
    rec = rec, job = job, start = start, scratch = scratch, effective = effective,
    env = test_key.worker_view(), root = rec.root, inside = scratch, hold = "none", started = start,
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
    hold = s.hold, store = s.attached, closure = rec.closures[job.m.path]!, tree = rec.tree_names,
    policy = s.policy, hold_text = s.hold_text, checks = rec.checks, profile = rec.profile, bench = rec.bench,
    program = if plan ~= nil then plan.program else nil end,
  })
  return { command = command, trouble = "", refused = false, unavailable = nil, relay = relay }
end

return test_key
