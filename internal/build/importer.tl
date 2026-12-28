--- The staged tree, read by position into modules.
---
--- A source's path relative to the root is its import path, so nothing lists what a module is: [`cosmic/fs.tl`] is
--- [`cosmic.fs`]. A `*.d.tl` declares a module the core provides and holds no code, so it is read for its type and
--- never stored.
---
--- Nothing here reads a path. [`internal.build.work`] has already staged every input into the working database, and
--- the tree is the rows of its `files` table, which its `inputs` view reads by position. Derived data is written back
--- as rows too: the test module extracted from a doc guide, the declaration generated from the syscall header, and
--- what parsing each source finds. Each derived row is keyed so it is recomputed only when its inputs change, and the
--- modules to compile come from a query over those rows.
---
--- A module's key is its kind, the content hash of its source, the keys of everything it imports, and the identity of
--- the code that compiled it ([`internal.build.code_identity`]). An unchanged key is a stat. A changed key recompiles
--- what depends on it.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local CodeHash = require("internal.build.code_hash")
local CodeWalk = require("internal.build.code_walk")
local type Markers = require("lang.markers")
local Stamp = require("internal.build.stamp")
local identities = require("internal.build.identity")
-- The pipeline is required when a build in cosmic's grammar asks for it. `cosmic boot` compiles what the tool
-- requires at load with the bootstrap release, which reads the checker's closure differently than the tree's checker
-- does.
local type Pipeline = require("internal.build.pipeline")
local type Alone = require("lang.alone")
local Warm = require("lang.warm")
-- A test worker still loads the pipeline before forking ([`lang.warm`]). Otherwise, each copy whose test compiles
-- from source would load it again and parse what the pipeline does once per process.
Warm.add(function() local _ = require("internal.build.pipeline") end)
-- Required when a parse runs, for the same reason. It is a root of the analyzer's identity
-- ([`CodeWalk.analyzer_roots`]), which is walked from the roots and not from this module.
local type ParseDerive = require("internal.build.parse_derive")
local analysis_schema = require("lang.analysis_schema")
local positions = require("lang.positions")
local library_record = require("lang.library_record")
local type SyntaxReceivers = require("internal.build.syntax_receivers")
local work = require("internal.build.work")
local log = require("internal.build.logger").log
local bind = require("internal.build.bind")

local plans = require("internal.build.plans")
local derivation = require("internal.build.derivation")
local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): analyzer.
local _ = require("internal.build.reads.analyzer")

local type Module = plans.Module
local type Source = derivation.Source
local type tree = require("internal.build.tree")

local record importer
  type Module = plans.Module

  --- The source of the analyzer code and its runtime basis. `read` reads the analyzer code ([`CodeHash.carried`] for
  --- the binary, [`CodeHash.staged`] for the tree, [`importer.tree_code`]). `basis` is the runtime basis it runs on:
  --- Lua's pin and patches, and the declarations the checker types a program with ([`internal.build.identity`]'s
  --- [`Identities.runtime_basis`]).
  record Code
    basis: string
    read: CodeHash.Reader
  end

  record Result
    modules: mut {Module}
    --- The identity of the code that compiled, which every key in `modules` carries ([`internal.build.code_identity`]).
    tool: string
    --- The tree's identities, as a self-build recorded them ([`importer.compile_tree`]).
    mut identities?: identities.Identities
    mut main?: string
    -- One message per `kind = "test"` module refused compilation because it both defines its own tests and returns
    -- its own value. Every module not in this list compiled and is in `modules`.
    refused: mut {string}
    --- The files of the modules refused for their own contents, in the order they appear in `refused`. Excludes
    --- modules left out only because they require a refused module.
    own_refused?: mut {string}
    --- Maps each refused file, whether refused for its own contents or because it requires a refused module, to the
    --- positions in `refused` of the refusals that exclude it: its own, or those of every refused module it depends
    --- on. A run that named a file uses this map to show why that file did not compile.
    refusal_roots?: mut {string:{integer}}
    --- One line per module that a file run ([`importer.compile_for`]) left out because the module does not parse or
    --- compile and the file does not reach it. A module left out only because it requires one of these modules has no
    --- line and is not in `modules`.
    left_out: mut {string}
    -- The number of modules compiled in this run, and the number reused from `compiled` under a valid key.
    mut compiled: integer
    mut cached: integer
    --- The number of narrowed-place reads and typed parameters checked by the generated Lua, summed over compiled and
    --- cached modules (the counts are stored with each compile). This reflects what a checked compile wrote, and is 0
    --- for an unchecked compile.
    mut fact_wraps: integer
    mut parameter_checks: integer
    --- The modules in which a checked compile wrote no checks, keyed by path ([`Wanted`]). Nil if every module has
    --- checks, or if the compile writes no checks.
    mut unchecked?: {string:boolean}
    --- The sorted paths of modules the compile left out because its caller did not need them ([`importer.compile`]'s
    --- `wanted`), or nil if it compiled the whole tree. These modules are not in `modules`, so writing this result
    --- produces only part of the tree and never stands in the projection's place ([`internal.build.writer`]'s
    --- `write_result`).
    mut apart?: {string}
    --- The number of `cached` modules that came from the shared cache ([`Shared`]) rather than this checkout's own
    --- cache.
    mut shared: integer
    --- What the derive step at the start of the compile parsed.
    parses: derivation.Parses
    --- Writes the rows that the compiling checker adds to the shipped catalog (`catalog` in the attached schema
    --- `schema`, or "" for the main schema), after the extracted rows. Each row holds the rule behind a code the
    --- checker emits ([`internal.build.error_catalog`]). Nil if the compile adds no rows.
    catalog?: Catalog
    --- Returns the shared static-file compressions for writing the projection ([`Shared`]'s `statics`), or nil if the
    --- compile had no shared cache.
    mut statics?: function(): Shared.Statics?
  end

  --- Writes rows to the `catalog` table of `db` in the attached schema `schema` (or "" for the main schema). Returns
  --- the number of rows written, or nil and an error message on failure.
  type Catalog = function(db: Sqlite.Handle, schema: string): integer?, string

  --- Parse counts for [`importer.derive`]: how many sources it parsed, and how many were reused from another
  --- checkout.
  type Parses = derivation.Parses

  --- Returns the databases a hint searches for a name, and whether each is read as the public standard library
  --- (importer.said).
  type Hints = function(): {Sqlite.Handle}, {boolean}

  --- Records whether a compile that returned nil stopped because of a source refusal (a required file that does not
  --- parse or that the checker refuses) rather than a host error (a database error or a missing tool). A caller
  --- passes an outcome to [`importer.compile_for`], which sets `refused`.
  ---
  --- If `tell` is set, a tree compile that continues past the first refused module reports the refusal once through
  --- `tell` ahead of its report ([`importer.due`]). It waits `patience_ns` after the refusal, defaulting to two
  --- seconds if `patience_ns` is nil. Commands that explicitly build pass a `tell` callback ([`importer.telling`]); a
  --- lookup does not, because it reports a refusal on a line of its own.
  record Outcome
    mut refused: boolean
    --- True if a file checked alone was refused for a `require` of a missing module. Left nil by a tree compile.
    mut unfound?: boolean
    --- For a file checked alone: the total number of errors, the number of syntax errors, and the number of type
    --- errors that `cosmic fix` rewrites ([`lang.rewrite`]). Left nil by a tree compile.
    mut errors?: integer
    mut syntax?: integer
    mut mended?: integer
    ---
    --- If `roots_only` is true, modules that require a refused module are left unchecked. The caller rebuilds the
    --- tree once the refused modules are fixed and does not need downstream errors before then.
    tell?: function(string)
    patience_ns?: integer
    roots_only?: boolean
  end

  --- Returns a set of module paths from `modules` (every module of the tree staged in `db`). For a checked compile,
  --- these are the modules that get checks; the others are compiled without checks so they reuse prior unchecked
  --- compiles, unless this checkout already holds them compiled with checks. For an unchecked compile, these are the
  --- modules the caller needs ([`importer.compile`]). Returns nil for every module, or nil and an error message if
  --- the caller cannot decide, which stops the compile.
  type Wanted = function(db: Sqlite.Handle, modules: {Module}): {string:boolean}?, string

  --- Inputs for a checked compile: the compiler that writes no checks, and which modules want checks.
  record Checked
    plain_tool: string
    wanted?: Wanted
  end

  --- The first module that a tree compile refused for its own contents before continuing: its file, the checker's
  --- message, when it was refused, and whether the run has reported it yet ([`importer.due`]).
  record Early
    file: string
    trouble: string
    at_ns: integer
    mut told: boolean
  end

  --- The compiles and parses shared across checkouts ([`internal.build.shared_compiles`]), passed by the caller to
  --- `derive` and `compile`. Checked when a source or module misses this checkout's own cache, and offered every
  --- parse and every non-refused compile made here.
  record Shared
    --- One compile: what a compile writes of a module.
    record Compile
      lua: string
      bytecode: string
      --- The record-field uses its checker found (`typed_refs`).
      references: {SyntaxReceivers.Reference}
      --- The number of narrowed-place reads and typed parameters checked by the generated Lua. Both are 0 for an
      --- unchecked compile.
      fact_wraps: integer
      parameter_checks: integer
      --- The markers of the module that hold more than their line has (`stale_marks`).
      stale: {Markers.Spot}
    end
    --- One parse: what a parse writes for a source in every table listed by `analysis_tables`.
    type Parse = derivation.Parse
    --- Returns the parse that `analyzer` made of the source `hash`, with doc lines mapped according to `mapped`
    --- ([`internal.build.syntax_derivation`]'s `origin_lines`), or nil.
    parse: function(analyzer: string, hash: string, mapped: boolean): derivation.Parse?
    --- Offers a parse `analyzer` made here to every other checkout.
    offer: function(analyzer: string, hash: string, mapped: boolean, made: derivation.Parse)
    --- Returns the compile that another checkout made of `m`, for a tree that is or is not cosmic's own (`own_tree`),
    --- or nil.
    look: function(m: Module, own_tree: boolean): Compile?
    --- Returns true if another checkout compiled `m`, without reading its Lua. Used before compiling many modules at
    --- once ([`internal.build.compile_fanout`]). If nil, the cache is assumed to hold no compiles.
    known?: function(m: Module, own_tree: boolean): boolean
    --- The compiles of many modules, made at once.
    record Fanned
      --- Returns the compile made for `m`, or nil if `m` was not compiled.
      look: function(m: Module): Compile?
      --- Drops what was made. Nothing is looked up after it.
      close: function()
    end
    --- Compiles `due` in copies of this process, calling `make` to compile each module (returning nil if it produces
    --- no compile). Returns nil if no copies are made, such as when there are too few modules or only one processor
    --- ([`internal.build.compile_fanout`]). `make` receives each module and `rest`, the set of paths its copy has yet
    --- to compile after it. `watch` is called in this process while the copies run.
    fan?: function(due: {Module}, own_tree: boolean,
                   make: function(m: Module, rest: {string:boolean}): Compile?, watch?: function()): Fanned?
    --- Offers a compile of `m` made here to every other checkout.
    keep: function(m: Module, own_tree: boolean, made: Compile)
    --- A parse made by a copy of this process, along with its source.
    record ParseMade
      source_hash: string
      mapped: boolean
      parse: Parse
    end
    --- The parses of many sources, made at once.
    record ParsesFanned
      --- Returns the parse made for `source_hash`, or nil if none was made.
      look: function(source_hash: string, mapped: boolean): Parse?
      --- Drops what was made. Nothing is looked up after it.
      close: function()
    end
    --- Parses `count` sources in copies of this process. Returns nil if no copies are made, under the same conditions
    --- as [`fan`]. `make` returns the parses assigned to its copy, taking every `copies`-th source starting at
    --- `copy`.
    fan_parses?: function(count: integer, make: function(copy: integer, copies: integer): {ParseMade}): ParsesFanned?
    --- Writes what was offered. `compile` calls it once when it ends, whether or not it compiled everything. Nothing
    --- is looked up or offered afterward.
    finish: function()
    --- A static file's gzip and zstd outputs as [`internal.build.writer`] stores them in `compressed`, keyed by the
    --- file's path in the tree, its SHA-256, the rules that chose them, and the core that compressed it. Either
    --- `gzip` or `zstd` is nil if that compression is not worth keeping.
    record Compressed
      path: string
      sha256: string
      rules: string
      core: string
      gzip?: string
      zstd?: string
    end
    --- The shared static-file compressions across checkouts, open for one projection write.
    record Statics
      --- Returns the compression another checkout stored under `key`'s path, SHA-256, rules, and core, or nil.
      look: function(key: Compressed): Compressed?
      --- Offers a compression made here to every other checkout.
      keep: function(made: Compressed)
      --- Writes what was offered and taken, then closes. Nothing is looked up or offered afterward.
      finish: function()
    end
    --- Opens the shared static-file compressions for a write that compressed a file this checkout had not, or returns
    --- nil if there is no cache. Called by the writer after `finish`, so it opens its own connection.
    statics?: function(): Statics?
  end

  --- The statement that drops record-field uses for compiles not in `compiled`, run at the end of each compile.
  mut prune_references: string
  --- The maximum number of modules unneeded by the caller that a run compiles before leaving them out
  --- ([`importer.compile`]'s `wanted`). An edit to a widely required module stays under this limit; an edit to the
  --- compiler does not.
  mut few: integer
  --- The statement that drops stale markers for compiles not in `compiled`, run at the end of each compile.
  mut prune_stale: string
end

local type Hints = importer.Hints

importer.few = 256

-- `NOT IN (SELECT key FROM compiled)` makes SQLite probe `compiled`'s primary key once per `typed_refs` row ("USING
-- INDEX sqlite_autoindex_compiled_1 FOR IN-OPERATOR"). Because `compiled` is a WITHOUT ROWID table with `lua` and
-- `bytecode` inline, each probe reads the overflow chain of every cell it compares. On cosmic's own tree, about 5900
-- rows cost 200,000-780,000 pread64 calls (two measurements, depending on database layout) and 300-390 ms of a warm
-- build that otherwise takes about 200 ms. The unary `+` turns `key` into an expression, which SQLite's documented
-- rule prevents from using an index. The planner instead reads `compiled` once into a list ("LIST SUBQUERY"), and the
-- statement takes about 2 ms. Neither `key` is ever NULL (`typed_refs` declares it NOT NULL, and `compiled`'s is a
-- WITHOUT ROWID primary key), so `NOT IN` meets no NULL.
importer.prune_references =
  "DELETE FROM typed_refs WHERE key NOT IN (SELECT +key FROM compiled)"
importer.prune_stale =
  "DELETE FROM stale_marks WHERE key NOT IN (SELECT +key FROM compiled)"

--- The modules whose code decides what the analysis tables record, which "the analyzer" means here (the source
--- analyzer [`internal.build.syntax_analyzer`] is one of them). This set includes the derivation, the parse
--- ([`internal.build.parse_derive`]), and every module their extractors, generators, lexer, and parser reach through
--- `require`, as recorded by `code` (the running binary's own `imports` table by default). What a source parses to is
--- a function of these modules and the runtime basis, and nothing else in the tool. The checker is not among them,
--- because no module in the walk requires it. Cache coordination and diagnostic presentation belong to the importer,
--- outside this closure.
local record Walk
  names: {string}?
  trouble: string
  --- True if the walk stopped at a module its reader refused ([`CodeHash.Reader`]): a module held without its source
  --- ([`Store.withheld`]) or a module the reader could not read.
  withheld: boolean
end

local function walk_analyzer(code?: importer.Code): Walk
  -- Looks up one name at a time ([`Store.requires`]) instead of querying a handle on the binary's database, which
  -- would read every module's rows.
  local read = if code ~= nil then code.read else CodeHash.carried(Store.source, Store.withheld) end
  local reached, reach_trouble = CodeWalk.reach(CodeWalk.analyzer, read.requires)
  if reached == nil then
    return { names = nil, trouble = tostring(reach_trouble), withheld = false }
  end
  local names: mut {string} = {}
  for _, name in ipairs(reached) do
    -- Include names for which the binary holds a module or declaration and does not withhold the source
    -- ([`Store.source`]).
    local source, refused = read.source(name)
    if source ~= nil then
      names[#names + 1] = name
    elseif refused ~= "" then
      -- A module the binary holds without its source (a pure test store) is held, not absent. Omitting it would
      -- quietly shorten the set.
      return { names = nil, trouble = refused, withheld = true }
    end
  end
  table.sort(names)
  return { names = names, trouble = "", withheld = false }
end

function importer.analyzer_modules(code?: importer.Code): {string}?, string
  local walk = walk_analyzer(code)
  local names = walk.names
  if names == nil then return nil, walk.trouble end
  return names, ""
end

local text = bind.text

--- The tables a parse or a generator fills ([`lang.analysis_schema`]).
local analysis_tables = analysis_schema.tables

--- Returns the tree's analyzer code staged in `handle`'s working database. [`importer.analyzer_modules`] and
--- [`importer.analyzer_identity`] use this to read the analyzer for the binary a boot writes, before that binary
--- exists. A boot carries no database and runs the tree's own code, so this is the code deriving in a boot. It is
--- read from the sources alone ([`CodeHash.staged`]), so it has the same name before and after a parse. The runtime
--- basis is the tree's pins ([`identities.runtime_basis`]).
function importer.tree_code(handle: work.Handle): importer.Code?, string
  local basis, trouble = identities.runtime_basis(handle.db)
  if basis == nil then
    return nil, trouble
  end
  return { basis = basis, read = CodeHash.staged(handle.db) }, ""
end

--- Returns the identity of the analyzer held by `code`: its runtime basis and the source of every module in
--- [`importer.analyzer_modules`]. `code` defaults to the running binary's code, which is the code actually deriving;
--- in a stale tool rebuilding itself, that is older than the tree's code. A boot names the tree's code
--- ([`importer.tree_code`]), which is what it runs, so the tool it writes recognizes the rows the boot derived as its
--- own. A binary that carries no source for one of these modules, or no record of what they import, can only be named
--- whole. A parse runs only these modules and the Lua and declarations of the runtime basis, and nothing else from
--- the compiler's identity or the code that checks ([`internal.build.code_identity`]'s `coded`). An edit to
--- internal.build.plans, internal.build.tree or the checker (lang/check/, lang.driver, internal.build.pipeline)
--- compiles again without reparsing. An edit to the lexer, the parser or a reader of the syntax tree reparses
--- everything.
local function analyzer_named(code?: importer.Code): string?, string
  if code == nil then
    -- The running binary's own identity, computed from the same rows by the build that wrote its database
    -- ([`internal.build.stamps`]).
    local stamped = Stamp.read("stamp_analyzer")
    if stamped ~= nil then return stamped, "" end
  end
  local walk = walk_analyzer(code)
  local modules = walk.names
  if modules == nil then
    -- A binary that withholds a module's source is not a binary without sources; report the refusal.
    if walk.withheld then return nil, walk.trouble end
    return CodeHash.whole(), ""
  end
  -- A tree with no analyzer modules (such as a fixture) names no code, so no parse is shared under it ([`nameless`]).
  if code ~= nil and #modules == 0 then return CodeHash.whole(), "" end
  local read = if code ~= nil then code.read else CodeHash.carried(Store.source, Store.withheld) end
  -- Hashes only code text ([`internal.build.code_text`]), so an edit to a comment in the analyzer reparses only the
  -- edited source.
  return CodeHash.identity({
    names = modules, whole = true,
    head = (if code ~= nil then code.basis else Store.meta("runtime_basis") end) or "",
    hash = CodeHash.of(function(name: string): string?, string
      local source, _ = read.source(name)
      return source, ""
    end),
  })
end

--- Returns [`analyzer_named`] for a caller that cannot return a refusal. Raises the reason if a module's source is
--- withheld.
function importer.analyzer_identity(code?: importer.Code): string
  local identity, trouble = analyzer_named(code)
  if identity == nil then error(trouble, 0) end
  return identity
end

--- Returns true if `identity` does not name a specific analyzer. A binary with no boot hash
--- ([`importer.analyzer_identity`]) produces the same identity as every other such binary, so no parse is shared
--- under it.
local function nameless(identity: string): boolean
  return identity == "binary "
end

--- Returns the identity of the running analyzer ([`importer.analyzer_identity`]): the binary's identity, or the
--- tree's identity during a boot (which carries no database).
local function running_analyzer(handle: work.Handle): string?, string
  local identity = ""
  if not Store.booting() then
    local named, named_trouble = analyzer_named()
    if named == nil then return nil, named_trouble end
    identity = named
  else
    local code, trouble = importer.tree_code(handle)
    if code == nil then
      return nil, trouble
    end
    local named, named_trouble = analyzer_named(code)
    if named == nil then return nil, named_trouble end
    identity = named
  end
  return identity, ""
end

--- Records `identity` as the analyzer that derived the rows in the analysis tables.
local function record_analyzer(db: Database, identity: string): boolean, string
  local answered, answer_why = db:run(
    "INSERT OR REPLACE INTO meta (key, value) VALUES ('analyzer', ?1)",
    { text(identity) })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- Returns the analyzer identity recorded in `meta` for the analysis tables' rows, or "" if none is recorded.
local function recorded_analyzer(db: Database): string?, string
  local last, trouble = db:rows(
    "SELECT value FROM meta WHERE key = 'analyzer'")
  if last == nil then
    return nil, tostring(trouble)
  end
  return if #last > 0 then last[1]:text(1) else "" end, ""
end

--- Deletes every derived row: every parse and every derivation except the compiler's.
local function forget_analysis(db: Database): boolean, string
  for _, table_name in ipairs(analysis_tables) do
    local ok, trouble = db:exec("DELETE FROM " .. table_name)
    if not ok then
      return false, tostring(trouble)
    end
  end
  local done, done_why = db:exec("DELETE FROM derived WHERE origin <> 'vendor'")
  if not done then return false, tostring(done_why) end
  return true, ""
end

--- Deletes every derived row if the code that derives them has changed since they were made, and returns the name of
--- that code. A row keyed by its source hash is reused while that source is unchanged, which is valid only while the
--- analyzer is also unchanged. An extractor that sees something new, or a generator that emits differently, must see
--- every source again. The analyzer is named by the code running it ([`running_analyzer`]), not by the tree. A stale
--- tool rebuilding itself derives and parses with its own older code before the new tool re-enters, and must not
--- leave rows the new tool takes for its own. Only a change to the analyzer code reparses everything; an edit
--- anywhere else in the tool reparses only what it edited. A boot does not discard rows merely because it is a boot.
--- The analyzer's name is a function of the compiler, the pins, and the Teal sources it reaches, and nothing else, so
--- a change to the core's C or build.zig does not change it, by design.
local function forget_stale_analysis(handle: work.Handle): string?, string
  local db = handle.db
  local identity, identity_trouble = running_analyzer(handle)
  if identity == nil then
    return nil, identity_trouble
  end
  local last, last_trouble = recorded_analyzer(db)
  if last == nil then
    return nil, last_trouble
  end
  if last == identity then
    return identity, ""
  end
  local forgot, forget_trouble = forget_analysis(db)
  if not forgot then
    return nil, forget_trouble
  end
  local recorded, record_trouble = record_analyzer(db, identity)
  if not recorded then
    return nil, record_trouble
  end
  return identity, ""
end

--- Copies parses for `sources` made by another checkout with the running analyzer `identity` from `shared`, writes
--- them as a local parse would, and counts them in `tally`. The remaining sources are left to [`parse_new`].
local function take_parses(db: Database, shared: importer.Shared, identity: string, sources: {Source},
                           tally: importer.Parses): boolean, string
  if #sources == 0 or nameless(identity) then return true, "" end
  local widths, widths_trouble = derivation.table_widths(db)
  if widths == nil then return false, widths_trouble end
  for _, source in ipairs(sources) do
    local found = shared.parse(identity, source.source_hash, source.mapped)
    local rows = if found ~= nil then derivation.unpacked_parse(found.rows, widths) else nil end
    if found ~= nil and rows ~= nil then
      -- A parse the tables refuse is left to the local parse, which reports why.
      local put, _ = derivation.put_parse(db, source.source_hash, found.requires, rows)
      if put then tally.shared = tally.shared + 1 end
    end
  end
  return true, ""
end

--- Offers `shared` the parses for `made`, produced here by the analyzer `identity`.
local function offer_parses(db: Database, shared: importer.Shared?, identity: string,
                            made: {Source}): boolean, string
  if shared == nil or #made == 0 or nameless(identity) then return true, "" end
  local packed, trouble = derivation.packed_parses(db, made)
  if packed == nil then return false, trouble end
  for _, source in ipairs(made) do
    local one = packed[source.source_hash]
    if one ~= nil then shared.offer(identity, source.source_hash, source.mapped, one) end
  end
  return true, ""
end

--- Parses every unparsed source in this process using the checker's syntax tree ([`internal.build.parse_derive`]).
--- Nothing here decides a row: [`internal.build.derivation`] decides which sources are fresh, and
--- [`internal.build.parse_derive`] decides what each parses to; both are roots of the analyzer's identity. The rows
--- are written in hash order. When `broken` is given, sources that do not parse are added to it instead of stopping.
local function parse_new(handle: work.Handle, tally: importer.Parses, made: mut {Source},
                         broken: mut {derivation.Broken}?, outcome: importer.Outcome?): boolean, string
  local db = handle.db
  local fresh, trouble = derivation.fresh(db)
  if fresh == nil then
    return false, trouble
  end
  local parse_derive = require("internal.build.parse_derive")
  local refusal: ParseDerive.Refusal = { refused = false }
  local parsed, parse_trouble = parse_derive.derive(db, work.standing(handle).own, fresh, tally, made, broken, refusal)
  if not parsed then
    if refusal.refused and outcome ~= nil then outcome.refused = true end
    return false, parse_trouble
  end
  return true, ""
end

--- Parses unparsed sources in copies of this process when there are many and `shared` provides `fan_parses`
--- ([`importer.Shared`]). A source's parse is a function of the staged tree and that source. Each copy parses its
--- sources into its own in-memory database containing only the parse tables, using the same
--- [`internal.build.parse_derive`] as a build. Each copy returns each result as a shared parse, and they are written
--- here like parses taken from another checkout ([`take_parses`]). If a copy cannot parse a source, it returns
--- nothing for that source, and [`parse_new`] parses it here and reports why. Nothing is parsed in copies if the tree
--- cannot be read; [`parse_new`] reports that error too.
local function parse_at_once(handle: work.Handle, tally: importer.Parses, made: mut {Source}, shared: importer.Shared)
  local fan_parses = shared.fan_parses
  if fan_parses == nil then return end
  local db = handle.db
  local fresh, _ = derivation.fresh(db)
  if fresh == nil or #fresh == 0 then return end
  local parse_derive = require("internal.build.parse_derive")
  local own = work.standing(handle).own
  local staged, _ = parse_derive.entries(db, own)
  if staged == nil then return end
  local fanned = fan_parses(#fresh, function(copy: integer, copies: integer): {importer.Shared.ParseMade}
    local own_db = assert(Sqlite.memory())
    for _, statement in ipairs(analysis_schema.statements) do
      assert(own_db:exec(statement))
    end
    local mine: mut {derivation.Fresh} = {}
    for index = copy, #fresh, copies do
      mine[#mine + 1] = assert(fresh[index], "an index within the list is a source")
    end
    local counted: importer.Parses = { parsed = 0, shared = 0 }
    local parsed: mut {Source} = {}
    local unparsed: mut {derivation.Broken} = {}
    assert(parse_derive.derive(own_db, own, mine, counted, parsed, unparsed, nil, staged))
    local packed = assert(derivation.packed_parses(own_db, parsed))
    local out: mut {importer.Shared.ParseMade} = {}
    for _, source in ipairs(parsed) do
      local one = packed[source.source_hash]
      if one ~= nil then
        out[#out + 1] = { source_hash = source.source_hash, mapped = source.mapped, parse = one }
      end
    end
    return out
  end)
  if fanned == nil then return end
  local widths, _ = derivation.table_widths(db)
  for _, one in ipairs(fresh) do
    local found = if widths ~= nil then fanned.look(one.source_hash, one.mapped) else nil end
    local rows = if found ~= nil and widths ~= nil then derivation.unpacked_parse(found.rows, widths) else nil end
    if found ~= nil and rows ~= nil then
      local put, _ = derivation.put_parse(db, one.source_hash, found.requires, rows)
      if put then
        tally.parsed = tally.parsed + 1
        made[#made + 1] = { source_hash = one.source_hash, mapped = one.mapped }
      end
    end
  end
  fanned.close()
end

--- Derives and parses staged-tree entries missing from the tables, and drops rows that no input refers to
--- ([`importer.derive`]). Sources already parsed by another checkout are taken from `shared` instead of being parsed
--- ([`take_parses`]). Counts what it parsed and took in `tally`, lists what it parsed in `made`, and lists what did
--- not parse in `broken` when given ([`parse_new`]). `identity` names the running analyzer.
local function derive_new(handle: work.Handle, identity: string, tally: importer.Parses,
                          made: mut {Source}, shared: importer.Shared?,
                          broken: mut {derivation.Broken}?, outcome: importer.Outcome?): boolean, string
  local db = handle.db
  local swept, sweep_trouble = db:exec(
    "DELETE FROM derived WHERE origin <> 'vendor' AND NOT EXISTS " ..
      "(SELECT 1 FROM files f WHERE f.path = derived.file " ..
      "AND f.sha256 = derived.from_hash)")
  if not swept then
    return false, tostring(sweep_trouble)
  end
  local refusal: derivation.Refusal = { refused = false }
  local derived, derived_trouble = derivation.inputs(db, refusal)
  if not derived then
    if refusal.refused and outcome ~= nil then outcome.refused = true end
    return false, derived_trouble
  end
  if shared ~= nil then
    local sources, sources_trouble = derivation.unparsed(db)
    if sources == nil then
      return false, sources_trouble
    end
    local took, take_trouble = take_parses(db, shared, identity, sources, tally)
    if not took then
      return false, take_trouble
    end
    parse_at_once(handle, tally, made, shared)
  end
  local parsed, parse_trouble = parse_new(handle, tally, made, broken, outcome)
  if not parsed then
    return false, parse_trouble
  end
  for _, table_name in ipairs(analysis_tables) do
    local ok, trouble = db:exec("DELETE FROM " .. table_name ..
        " WHERE source_hash NOT IN (SELECT source_hash FROM inputs)")
    if not ok then
      return false, tostring(trouble)
    end
  end
  return true, ""
end

--- Updates `derived` and the parse tables to match the staged tree inside the run's transaction. Derived rows whose
--- files changed or vanished are dropped, and only new inputs are extracted, generated, or parsed. The compiler's row
--- has no file and is Lua, so it is neither dropped nor parsed here; the plan carries it. Rows that no input refers
--- to are dropped, so the tables describe only this tree.
---
--- Both compile entry points call this once before planning modules. This borrows the cache; a compile entry point or
--- the caller must finish it.
---
--- - `shared`: optional parses shared across checkouts. A source parsed by another checkout with the running analyzer
---   is taken from `shared` instead of being parsed, and every parse made here is offered to `shared`.
--- - `broken`: collects sources that do not parse instead of stopping the derive, or nil to stop.
--- - `outcome`: set to `refused` if the derive stops because of the tree's contents rather than a host error: a
---   template that does not compile, two files with the same import path, a source that does not parse (when `broken`
---   is nil), a directory reserved for cosmic's own tree, or a module with the same name as a checker module.
---
--- Returns what it parsed and took, or nil and an error message if it fails.
function importer.derive(handle: work.Handle, shared?: importer.Shared,
                         broken?: mut {derivation.Broken}, outcome?: importer.Outcome): importer.Parses?, string
  local db = handle.db
  if not work.standing(handle).own then
    -- `cosmic/` and `internal/cosmic/` are the standard library's public and internal directories. A project module
    -- in either would take a name the binary resolves first ([`internal.cosmic.library_names`]).
    for _, dir in ipairs({ "cosmic", "internal/cosmic" }) do
      local reserved_status, reserved_trouble = Fs.status(handle.root .. "/" .. dir)
      if reserved_status == nil then
        return nil, tostring(reserved_trouble)
      end
      if reserved_status.is_dir then
        if outcome ~= nil then outcome.refused = true end
        return nil, "the '" .. dir .. "' directory is reserved for cosmic's own tree, and only the tool built from " ..
          "it reads it; run bin/cosmic, which runs that tool"
      end
    end
    local claimed, trouble = db:rows(
      "SELECT path FROM files WHERE path GLOB 'cosmic/*' OR path GLOB 'internal/cosmic/*' ORDER BY path LIMIT 1")
    if claimed == nil then
      return nil, tostring(trouble)
    end
    local first = claimed[1]
    if first ~= nil then
      local dir = if first:text(1):sub(1, 7) == "cosmic/" then "cosmic" else "internal/cosmic" end
      if outcome ~= nil then outcome.refused = true end
      return nil, first:text(1) .. ": the '" .. dir .. "' directory is reserved for " ..
        "cosmic's own tree, and only the tool built from it reads it; run bin/cosmic, which runs that tool"
    end
    -- The checker's modules are `lang.*`, and a program this process runs shares its loaded modules. A project module
    -- with one of those names would get the checker's module instead.
    local near, near_trouble = db:rows(
      "SELECT path FROM files WHERE path GLOB 'lang/*.tl' OR path GLOB 'lang/*.tmpl' ORDER BY path")
    if near == nil then
      return nil, tostring(near_trouble)
    end
    for _, row in ipairs(near) do
      local file = row:text(1)
      local name = file:gsub("%.%w+$", ""):gsub("/init$", ""):gsub("/", ".")
      local held, unheld = Store.holds(name)
      if held == nil then return nil, tostring(unheld) end
      if held then
        if outcome ~= nil then outcome.refused = true end
        return nil, file .. ": cosmic has a module `" .. name .. "` of its own, and would run it in place of this one: " ..
          "give the file another name"
      end
    end
  end

  local tally: importer.Parses = { parsed = 0, shared = 0 }
  local made: mut {Source} = {}
  local identity, forget_trouble = forget_stale_analysis(handle)
  if identity == nil then
    return nil, forget_trouble
  end
  local derived, derive_trouble = derive_new(handle, identity, tally, made, shared, broken, outcome)
  if not derived then
    return nil, derive_trouble
  end
  local offered, offer_trouble = offer_parses(db, shared, identity, made)
  if not offered then
    return nil, offer_trouble
  end
  return tally, ""
end

--- The statements one compile pass runs, prepared once each.
local record Cache
  run: integer
  look: Sqlite.Statement
  touch: Sqlite.Statement
  put: Sqlite.Statement
  plan: Sqlite.Statement
  --- Counts of checks written by the compile that [`cached_stands`] last found, or 0 and 0 if no compile was found.
  mut wraps: integer
  mut checks: integer
end

local function prepare_cache(handle: work.Handle): Cache?, string
  local db = handle.db
  -- A compile refused by lang.syntax_contracts and kept by an unjudged run is marked `seen` -1 and never reused. The
  -- next run compiles and judges the module again. Changing which verdict may stand is a semantic change: invalidate
  -- the stored keys or the cache schema rather than treating it as a transport-only edit.
  --
  -- Queries through the `compiled_by_checks` index ([`internal.build.work`]), which holds `seen` and the check counts
  -- beside the key. A row holds the module's Lua and bytecode before those columns, and SQLite reads every page of
  -- the earlier columns to reach them (27 MB per run for a tree's modules).
  local look, look_trouble = db:prepare(
    "SELECT seen, fact_wraps, parameter_checks FROM compiled INDEXED BY compiled_by_checks " ..
      "WHERE key = ?1 AND seen >= 0")
  if look == nil then
    return nil, tostring(look_trouble)
  end
  local touch, touch_trouble = db:prepare(
    "UPDATE compiled SET seen = ?2 WHERE key = ?1 AND seen >= 0")
  if touch == nil then
    look:close()
    return nil, tostring(touch_trouble)
  end
  local put, put_trouble = db:prepare(
    "INSERT OR REPLACE INTO compiled (key, tool, lua, bytecode, seen, fact_wraps, parameter_checks) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)")
  if put == nil then
    look:close()
    touch:close()
    return nil, tostring(put_trouble)
  end
  local plan, plan_trouble = db:prepare(
    "INSERT INTO plan (path, key, graph, ordinal) VALUES (?1, ?2, ?3, ?4)")
  if plan == nil then
    look:close()
    touch:close()
    put:close()
    return nil, tostring(plan_trouble)
  end
  return { run = handle.run, look = look, touch = touch,
    put = put, plan = plan, wraps = 0, checks = 0 }, ""
end

local function finish_cache(cache: Cache)
  cache.look:close()
  cache.touch:close()
  cache.put:close()
  cache.plan:close()
end

--- Number of runs a compile stays cached after its last use. [`cached_stands`] updates a compile's `seen` only once
--- it is `refresh_after` runs old, so a compile expires between `kept_runs` and `kept_runs + refresh_after` runs
--- after its last use.
local kept_runs = 100

--- Maximum age in runs of a cached compile's `seen` before a run that uses the compile updates `seen`. A row holds
--- the module's Lua and bytecode, so updating `seen` rewrites the whole row; marking every module in a tree on every
--- run costs most of an idle run.
local refresh_after = 10

--- Returns true if a cached compile stands under `key`, and marks it as used by this run (see `refresh_after`). Does
--- not read the compile's Lua, because no caller needs the Lua of a module it does not compile
--- ([`internal.build.module`]'s `lua`).
local function cached_stands(cache: Cache, key: string): boolean, string
  local row, trouble = cache.look:one({ key })
  cache.wraps, cache.checks = 0, 0
  if row == nil then
    if trouble ~= nil then return false, tostring(trouble) end
    return false, ""
  end
  cache.wraps, cache.checks = row:integer(2), row:integer(3)
  if row:integer(1) < cache.run - refresh_after then
    local touched, touch_trouble = cache.touch:run({ key, cache.run })
    if not touched then
      return false, tostring(touch_trouble)
    end
  end
  return true, ""
end

--- Stores a compile of `m`, made by `tool`, in the cache under `key`, and adds `m` to this run's plan. A `refused`
--- compile is kept for this run only.
local function remember(cache: Cache, tool: string, m: Module, key: string, ordinal: integer,
                        lua: string?, bytecode: string?,
                        refused: boolean, fact_wraps: integer, parameter_checks: integer): boolean, string
  if lua ~= nil and bytecode ~= nil then
    local kept, put_trouble = cache.put:run({ key, tool, lua, Sqlite.blob(bytecode),
      if refused then -1 else cache.run end, fact_wraps, parameter_checks })
    if not kept then
      return false, tostring(put_trouble)
    end
  end
  local planned, plan_trouble = cache.plan:run({ m.path, key, assert(m.graph_key), ordinal })
  if not planned then
    return false, tostring(plan_trouble)
  end
  return true, ""
end

--- Checker inputs ([`internal.build.pipeline`]): the options and the built program, created when the first uncached
--- module needs them.
local record Reading
  root: string
  own: boolean
  mut options: Alone.Options?
  mut built: Pipeline.Built?
end

--- Returns the options for `reading`, creating them when the first uncached module needs them. Returns nil and an
--- error message if creating them fails. The checker ([`internal.build.pipeline`]) is required when called rather
--- than at this module's top level, so a fully cached compile loads none of the checker's hundred modules.
local function options_of(reading: Reading): Alone.Options?, string
  local options = reading.options
  if options ~= nil then return options, "" end
  local made, trouble = require("internal.build.pipeline").options(reading.root, reading.own)
  if made == nil then return nil, trouble end
  reading.options = made
  return made, ""
end

--- Databases that hints search for a refused module's name, found on the first refusal, and the projection among them
--- to close at the end of the compile.
local record Hinting
  mut databases?: {Sqlite.Handle}
  mut public?: {boolean}
  mut projection?: Sqlite.Handle
end

--- A file that does not parse, with the repaired text the checker reads in its place ([`derivation.Broken`]'s
--- `repaired`) and the position of its refusal message among the refusals.
local record Mended
  path: string
  file: string
  kind: string
  text: string
  --- 0 in a run that stops at the file, which lists no refusals.
  position: integer
  --- Whether the build writes the file's source from another text ([`plans.Module`]'s `generated`).
  generated: boolean
end

--- Returns every module path reachable from `target` through what each source requires, including `target` itself. A
--- name with no source in the tree (a standard-library module), or whose only source does not parse, reaches no
--- further.
local function reach(db: Database, target: string): {string:boolean}?, string
  local rows, trouble = db:rows(
    "SELECT i.path, r.name FROM inputs i JOIN requires r ON r.source_hash = i.source_hash " ..
      "WHERE i.kind <> 'vendor' ORDER BY i.path, r.ordinal")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local requires: mut {string:mut {string}} = {}
  for _, row in ipairs(rows) do
    local list = requires[row:text(1)] or {}
    requires[row:text(1)] = list
    local second = row:text(2)
    list[#list + 1] = second
  end
  local reached: mut {string:boolean} = { [target] = true }
  local pending: mut {string} = { target }
  while #pending > 0 do
    for _, name in ipairs(requires[assert(table.remove(pending))] or {}) do
      if reached[name] ~= true then
        reached[name] = true
        pending[#pending + 1] = name
      end
    end
  end
  return reached, ""
end

--- Returns true if `m` requires a module the run left out (`failed`).
local function leans_on(m: Module, failed: {string:boolean}): boolean
  for _, name in ipairs(m.requires) do
    if failed[name] == true then
      return true
    end
  end
  return false
end

--- Returns the line recorded in [`importer.Result`]'s `left_out` for `file` when it is refused with `trouble`.
--- `trouble` begins its lines with `named` (either `file` or another file with the same source). Extracts the reason
--- from the first line (`named: named:y:x: why` for a parse error), or from the second line if the first only says
--- the checker refused it (`named: the compiler refused it`, followed by one line per error), replacing a leading
--- `named` with `file`.
local function left_out(file: string, named: string, trouble: string): string
  local first = trouble:match("^[^\n]*") or trouble
  local why = first
  if first == named .. ": the compiler refused it" then
    why = trouble:match("^[^\n]*\n([^\n]*)") or first
  elseif first:sub(1, #named + 2) == named .. ": " then
    why = first:sub(#named + 3)
  end
  if why:sub(1, #named + 1) == named .. ":" then
    why = file .. why:sub(#named + 1)
  end
  return file .. " is left out of this run, which does not require it: " .. why
end

--- Default time a compile runs past the first refused module before reporting it early ([`importer.Outcome`]'s
--- `patience_ns`). A run that finishes sooner reports the refusal in its final report instead.
local patience_ns <const> = Clock.seconds(2)

--- Returns an early notice for the first refused module once `patience` has passed by `now_ns`, or nil before then
--- and after the notice has been returned once. The notice names the file and its first finding, ahead of the full
--- report that follows once the rest of the tree is checked. A change to the checker recompiles every module, which
--- takes minutes, and the refused module is most often the one just edited. Exported for
--- internal/build/importer_test.tl to test with chosen timestamps.
function importer.due(early: importer.Early?, now_ns: integer, patience: integer): string?
  if early == nil or early.told or now_ns - early.at_ns < patience then return nil end
  early.told = true
  -- The checker's refusal opens with a line that only says so; any other opens with its first finding.
  local finding = early.trouble:match("^[^\n]*") or ""
  if finding:sub(-#": the compiler refused it") == ": the compiler refused it" then
    finding = early.trouble:match("^[^\n]*\n([^\n]+)") or finding
  end
  return early.file .. " is refused, and the rest of the tree is still being checked; this is the first finding, and " ..
    "the report that follows repeats it\n" .. finding
end

--- Returns an [`importer.Outcome`] that writes an early refusal notice to standard error, like the run's other lines,
--- for a verb that builds the tree on purpose. If `roots_only` is true, modules that require a refused module are
--- left unchecked ([`importer.Outcome`]).
function importer.telling(roots_only?: boolean): importer.Outcome
  return { refused = false, tell = function(line: string) log:complain(line) end, roots_only = roots_only }
end

--- One compile of a derived tree ([`compile_derived`]): what it is given, what it holds out and leaves out as it
--- goes, and the result it builds. The tables are shared by every step; the `mut` fields are set as it runs.
local record Compiling
  handle: work.Handle
  tool: string
  --- The compiler that writes no checks: `tool` itself in a run that writes none.
  plain_tool: string
  shared?: importer.Shared
  checks: boolean
  --- Modules, by path, that a run with `checks` compiles without checks, each keyed under the compiler that writes no
  --- checks ([`importer.Checked`]).
  mut unchecked: {string:boolean}
  --- Whether the compiles are judged: the opposite of the caller's `unjudged`.
  judged: boolean
  outcome?: importer.Outcome
  standing: tree.Standing
  --- For a file run, the modules reachable from `target`. A module outside this set that fails to parse or compile is
  --- left out (`failed`), along with any module that requires it, instead of stopping the run. Nil for a run over the
  --- tree.
  mut needed?: {string:boolean}
  failed: mut {string:boolean}
  left: mut {string}
  --- If true, a run with the checker reads every module and continues past refused modules so one refusal does not
  --- hide the rest of the tree. Refused modules, modules that do not parse, and modules that require them are listed
  --- in the result's `refused`, run no tests, and fail the run ([`internal.build.test`]).
  lenient: boolean
  refusals: mut {string}
  own_refused: mut {string}
  --- The positions in `refusals` of what holds each refused module out, by path and by file ([`importer.Result`]'s
  --- `refusal_roots`).
  roots_of: mut {string:{integer}}
  roots_by_file: mut {string:{integer}}
  --- The files that do not parse and have a repaired text ([`derivation.Broken`]'s `repaired`), which the checker reads
  --- once the modules are compiled.
  mended: mut {Mended}
  --- Early reporting when the caller asks to be told of the first module this run refuses for its contents, ahead of
  --- the report: the callback, the delay, and at most one recorded module (`noted`). TODO: report a file that does
  --- not parse while the tree is still being derived, once [`importer.derive`] hands each `broken` to its caller as
  --- it is found. Currently the list is read here only after every source is parsed, 40 seconds into a boot after a
  --- change to the checker.
  tell?: function(string)
  patience: integer
  noted: mut {importer.Early}
  --- Modules held out for what they do rather than their contents, such as breaking a position rule or declaring a
  --- `global`. A file run stops at the first violation. A run over the tree refuses only those modules
  --- ([`importer.Result`]'s `refused`) and continues, so modules that break no rule still build.
  held_out: mut {string:boolean}
  mut order: {Module}
  mut keys: {string:plans.Keys}
  --- Modules needed by an unchecked run's caller, if it needs less than the whole tree ([`leave_apart`]).
  needs?: importer.Wanted
  --- Checker inputs ([`internal.build.pipeline`]), loaded when the first module needs them. A module is keyed by its
  --- text, which holds its markers.
  reading: Reading
  hinting: Hinting
  hints: Hints
  result: importer.Result
  --- Modules, by path, with no cached compile in this database that the run has not yet reached: modules the build
  --- may still compile or examine.
  awaited: mut {string:boolean}
  --- Modules this run compiles itself, built in copies of this process when there are many.
  mut fanned?: importer.Shared.Fanned
  --- Whether a module stopped the compile, and why.
  mut stopped: boolean
  mut failure: string
end

--- Records `file`, refused with `why`, as the first module `c` refuses, if the caller asked to be told of it.
local function note(c: Compiling, file: string, why: string)
  if c.tell ~= nil and #c.noted == 0 then
    c.noted[1] = { file = file, trouble = why, at_ns = Clock.monotonic_ns(), told = false }
  end
end

--- Tells the caller of the module [`note`] noted, once `c`'s patience has passed.
local function tell_due(c: Compiling)
  local tell = c.tell
  if tell ~= nil then
    local said = importer.due(c.noted[1], Clock.monotonic_ns(), c.patience)
    if said ~= nil then tell(said) end
  end
end

--- Holds `path` out with `message` among the refusals.
local function hold(c: Compiling, path: string, file: string, message: string)
  local refusals, roots_of = c.refusals, c.roots_of
  refusals[#refusals + 1] = message
  note(c, file, message)
  if c.held_out[path] ~= true then c.own_refused[#c.own_refused + 1] = file end
  c.held_out[path] = true
  c.failed[path] = true
  local resting: mut {integer} = {}
  for _, position in ipairs(roots_of[path] or {}) do
    resting[#resting + 1] = position
  end
  resting[#resting + 1] = #refusals
  roots_of[path] = resting
  c.roots_by_file[file] = resting
end

--- Returns the checker findings for a file that does not parse, checked using its repaired text ([`Mended`]), to
--- display under the parser's error line, or "" if there are none. These are the findings the next run would report
--- once the syntax errors are fixed. Returns "" if `stands` returns false for any required module, because that
--- module's fault would otherwise be reported against this file.
local function told_repaired(c: Compiling, one: Mended, stands: function(name: string, built: Pipeline.Built): boolean): string
  local reading = c.reading
  local examined = reading.built
  if examined == nil then
    -- If options cannot be created, skip checking the file and keep its parser line, just as when the tree cannot be
    -- read.
    local options, _ = options_of(reading)
    if options ~= nil then
      local made_built, _ = require("internal.build.pipeline").build(c.handle.db, options)
      reading.built = made_built
      examined = made_built
    end
  end
  local required, _ = require("lang.alone").requires(one.file, one.text)
  if examined == nil or required == nil then return "" end
  for _, name in ipairs(required) do
    if not stands(name, examined) then return "" end
  end
  local module: Module = {
    path = one.path, file = one.file, kind = one.kind, source = one.text, source_hash = "", requires = {}, tests = {},
    inputs = nil, generated = one.generated,
  }
  local more = require("internal.build.pipeline").examine(module, examined, c.judged, c.hints, one.text)
  local head = one.file .. ": the compiler refused it\n"
  if more:sub(1, #head) == head then
    more = more:sub(#head + 1)
  end
  if more == "" then return "" end
  return "\n" .. require("lang.source_parse").repaired_heading(one.file) .. "\n" .. more
end

--- Returns a mended file entry for `one` using `row` (its path, file, kind, and origin) and `one`'s repaired text, or
--- nil if `one` has no repaired text.
local function mended_of(one: derivation.Broken, row: Sqlite.Row, position: integer): Mended?
  local repaired = one.repaired
  if repaired == nil then return nil end
  local origin = row:text(4)
  return { path = row:text(1), file = row:text(2), kind = row:text(3), text = repaired, position = position,
    generated = origin == "doctest" or origin == "template" }
end

--- Holds out each module of a run over the tree whose source does not parse (`broken`), keeping its repaired text to
--- check once the modules are compiled.
local function hold_broken(c: Compiling, broken: {derivation.Broken}): boolean, string
  local handle, refusals, failed, own_refused = c.handle, c.refusals, c.failed, c.own_refused
  local roots_of, roots_by_file, mended = c.roots_of, c.roots_by_file, c.mended
  for _, one in ipairs(broken) do
    local holders, holders_trouble = handle.db:rows(
      "SELECT path, file, kind, origin FROM inputs WHERE source_hash = ?1 ORDER BY file", { text(one.source_hash) })
    if holders == nil then
      return false, tostring(holders_trouble)
    end
    refusals[#refusals + 1] = one.message
    for _, row in ipairs(holders) do
      failed[row:text(1)] = true
      local held_file = row:text(2)
      note(c, held_file, one.message)
      own_refused[#own_refused + 1] = held_file
      roots_of[row:text(1)] = { #refusals }
      roots_by_file[held_file] = { #refusals }
      local again = mended_of(one, row, #refusals)
      if again ~= nil then mended[#mended + 1] = again end
    end
  end
  return true, ""
end

--- Returns true if the module `name` and every module it reaches parse. `by_path` holds the modules that parse,
--- except declaration files.
local function parses_whole(c: Compiling, by_path: {string: Module}, name: string): boolean
  local seen: mut {string: boolean} = { [name] = true }
  local waiting: mut {string} = { name }
  while true do
    local next_name = table.remove(waiting)
    if next_name == nil then return true end
    if c.failed[next_name] == true then return false end
    local m = by_path[next_name]
    local requires: {string} = if m ~= nil then m.requires else {} end
    for _, required in ipairs(requires) do
      if seen[required] ~= true then
        seen[required] = true
        waiting[#waiting + 1] = required
      end
    end
  end
end

--- Returns what [`told_repaired`] returns for `one` before any module is compiled. If that is not "", each module
--- that the file requires is also checked here, and "" is returned if the declarations of any of them do not stand
--- ([`Pipeline.Built.standing`]). Modules that the file reaches only through those are not checked: that would mean
--- checking everything the file reaches before reporting anything.
local function told_alone(c: Compiling, one: Mended, modules: {Module}): string
  local by_path: mut {string: Module} = {}
  for _, m in ipairs(modules) do
    by_path[m.path] = m
  end
  local required: mut {string} = {}
  local more = told_repaired(c, one, function(name: string, _built: Pipeline.Built): boolean
    required[#required + 1] = name
    return parses_whole(c, by_path, name)
  end)
  local built = c.reading.built
  if more == "" or built == nil then return "" end
  for _, name in ipairs(required) do
    local m = by_path[name]
    -- A module is checked once: the build lets it go then.
    if m ~= nil and built.standing[name] == nil then
      local _ = require("internal.build.pipeline").examine(m, built, c.judged)
    end
    if m ~= nil and built.standing[name] ~= true then return "" end
  end
  return more
end

--- Reads the modules that `target` reaches into `c.needed`. If a source that `target` reaches does not parse, stops
--- the run and reports what the checker says about its repaired text ([`told_repaired`]). Each module of a broken
--- source that `target` does not reach is left out. `modules` holds the modules in the tree that parse.
local function reach_target(c: Compiling, target: string, broken: {derivation.Broken}, modules: {Module}): boolean, string
  local handle, outcome, failed, left = c.handle, c.outcome, c.failed, c.left
  local reached, reach_trouble = reach(handle.db, target)
  if reached == nil then
    return false, reach_trouble
  end
  c.needed = reached
  -- Mark every source that does not parse before reporting the first one, because one may require another.
  local held: mut {{Sqlite.Row}} = {}
  for i, one in ipairs(broken) do
    -- Every file holding the broken source: identical files share one source.
    local holders, holders_trouble = handle.db:rows(
      "SELECT path, file, kind, origin FROM inputs WHERE source_hash = ?1 ORDER BY file", { text(one.source_hash) })
    if holders == nil then
      return false, tostring(holders_trouble)
    end
    held[i] = holders
    for _, row in ipairs(holders) do
      failed[row:text(1)] = true
    end
  end
  for i, one in ipairs(broken) do
    local holders = assert(held[i], "the files of each source are read above")
    for _, row in ipairs(holders) do
      if reached[row:text(1)] == true then
        if outcome ~= nil then outcome.refused = true end
        local again = mended_of(one, row, 0)
        if again == nil then return false, one.message end
        return false, one.message .. told_alone(c, again, modules)
      end
    end
    for _, row in ipairs(holders) do
      local why = left_out(row:text(2), one.file, one.message)
      left[#left + 1] = why
    end
  end
  return true, ""
end

--- Returns a function that supplies the databases where a hint (with_docs_hint) looks up a name a refused module
--- could not resolve, matching the list [`docs.databases`] builds for `cosmic docs`. The databases are opened when
--- the first refusal asks:
---
--- * This tree's last projection, `cosmic.db`, unrestricted. It is the only place cosmic's own `internal.build.*`
---   symbols are documented, because the tool carries only the public standard library's ([`writer.carried`]).
--- * The running binary's own database, where a standard-library symbol such as a field of [`cosmic.removed`] lives
---   for any tree except cosmic's.
---
--- The working database cannot stand in: its `docs` rows are keyed by source hash, with no module name. A projection
--- that is missing or unreadable is left out, because the hint is best effort.
local function hints_of(dir: string, own: boolean, hinting: Hinting): Hints
  return function(): {Sqlite.Handle}, {boolean}
    local held_databases, held_public = hinting.databases, hinting.public
    if held_databases == nil or held_public == nil then
      local databases: mut {Sqlite.Handle} = {}
      local public: mut {boolean} = {}
      local projection, _ = Sqlite.open(dir .. "/cosmic.db")
      if projection ~= nil then
        hinting.projection = projection
        databases[1] = projection
        public[1] = false
      end
      for _, store_db in ipairs(Store.databases()) do
        databases[#databases + 1] = store_db
        public[#public + 1] = not own
      end
      hinting.databases, hinting.public = databases, public
      held_databases, held_public = databases, public
    end
    return held_databases, held_public
  end
end

--- Drops what the copies made and finishes the cache.
local function finish_all(c: Compiling, cache: Cache)
  local made_at_once = c.fanned
  if made_at_once ~= nil then made_at_once.close() end
  finish_cache(cache)
end

--- Compiles the modules that this run must compile itself in copies of this process when there are many
--- ([`internal.build.compile_fanout`]). This includes each module that is not held out, not already cached here, and
--- not compiled by another checkout. A module that one of them requires may still fail, in which case [`compile_all`]
--- leaves it out and its compile is discarded.
local function fan_out(c: Compiling, shared: importer.Shared)
  local fan = shared.fan
  if fan == nil then return end
  local order, keys, held_out, standing, reading = c.order, c.keys, c.held_out, c.standing, c.reading
  local failed, needed, handle, checks, judged = c.failed, c.needed, c.handle, c.checks, c.judged
  local unchecked = c.unchecked
  local due: mut {Module} = {}
  local by_path: mut {string:Module} = {}
  for _, m in ipairs(order) do
    local planned = assert(keys[m.path], "every module of the order was keyed")
    m.key = planned.key
    m.graph_key = planned.graph
    by_path[m.path] = m
    if c.awaited[m.path] == true and held_out[m.path] ~= true and plans.refusal(m) == nil then
      local known = shared.known
      if not (known ~= nil and known(m, standing.own)) then due[#due + 1] = m end
    end
  end
  -- Read the tree before creating the copies so each copy holds it; the first module [`compile_all`] compiles would
  -- read it anyway. If the tree cannot be read, [`compile_all`] reports the error and no copies run.
  local due_options: Alone.Options? = nil
  if #due > 0 then
    local made_options, _ = options_of(reading)
    due_options = made_options
  end
  if due_options ~= nil then
    local made_built, _ = require("internal.build.pipeline").build(handle.db, due_options)
    if made_built ~= nil then
      reading.built = made_built
      -- Each copy writes the result for each module immediately to a shared file that every copy and this process
      -- read as they go, one line per module: whether it compiled, or that it failed and why. A copy skips any module
      -- that requires one that failed, because [`compile_all`] leaves those out. This process reports the first
      -- failed module while the copies still run ([`importer.due`]), once every module it requires has been reported
      -- as compiled. A copy can reach a module before another copy reaches what it requires and fail it for a fault
      -- there, so a module is reported only when the fault is its own. Each process resumes reading the file where it
      -- left off.
      local said_dir, _ = Fs.mkdtemp("cosmic-refused-")
      local said_path = if said_dir ~= nil then said_dir .. "/said" else nil end
      local read_to = 0
      --- Returns the lines written since this process last read the file. Each entry contains whether the module
      --- compiled, the module's path, its file, and why it failed.
      local function heard(): {{string}}
        local out: mut {{string}} = {}
        local data: string? = nil
        if said_path ~= nil then
          local read, _ = Fs.read(said_path)
          data = read
        end
        if data == nil then return out end
        local whole = data:sub(read_to + 1):match("^(.*\n)") or ""
        read_to = read_to + #whole
        for kind, path, file, why_text in whole:gmatch("([^\t\n]*)\t([^\t\n]*)\t([^\t\n]*)\t([^\t\n]*)\n") do
          out[#out + 1] = { kind, path, file, (why_text:gsub("%%(%x%x)", function(hex: string): string
            return string.char(math.tointeger(tonumber(hex, 16)) or 0)
          end)) }
        end
        return out
      end
      --- Records that module `m` compiled, or that it failed with `reason`.
      local function say(m: Module, reason?: string)
        if said_path == nil then return end
        local escaped = (reason or ""):gsub("[%%\t\n]", function(char: string): string
          return string.format("%%%02x", char:byte() or 0)
        end)
        local _, _ = Fs.append(said_path, (if reason == nil then "ok" else "no" end) .. "\t" .. m.path .. "\t" .. m.file ..
            "\t" .. escaped .. "\n")
      end
      local refused_now: mut {string:boolean} = {}
      -- True once the copies are told to stop (a line "stop"). Running a file stops at the first module it needs that
      -- fails to build, so anything a copy compiles after that is wasted. A copy saves its results only when it
      -- exits, so the copies are told to stop and allowed to finish rather than terminated.
      local stopped = false
      -- The index of each module in `due`.
      local place: mut {string:integer} = {}
      for index, m in ipairs(due) do
        place[m.path] = index
      end
      local leaning: mut {string:boolean} = {}
      --- Returns true if the module at `path` directly or transitively requires a module that does not build.
      local function leans(path: string): boolean
        local known = leaning[path]
        if known ~= nil then return known end
        leaning[path] = false
        local m = by_path[path]
        local found = false
        local required: {string} = if m ~= nil then m.requires else {} end
        for _, name in ipairs(required) do
          if not found and (failed[name] == true or refused_now[name] == true or leans(name)) then
            found = true
          end
        end
        leaning[path] = found
        return found
      end
      -- Tracked in this process: the modules the copies are to compile, those reported as compiled, and those
      -- reported as failed (in the order reported, each with its file and failure reason).
      local awaited: mut {string:boolean} = {}
      for _, m in ipairs(due) do
        awaited[m.path] = true
      end
      local compiled_now: mut {string:boolean} = {}
      -- Modules that a copy left uncompiled because each requires a module that failed to compile.
      local left_now: mut {string:boolean} = {}
      local unsettled: mut {{string}} = {}
      --- Checks every module that `path` directly or transitively requires among those the copies are to compile.
      --- Returns "yes" if all have been reported as compiled, "no" if any failed, or "wait" if it is not yet known.
      local function requires_settled(path: string, seen: mut {string:boolean}): string
        local m = by_path[path]
        local required: {string} = if m ~= nil then m.requires else {} end
        local answer = "yes"
        for _, name in ipairs(required) do
          if seen[name] ~= true then
            seen[name] = true
            if failed[name] == true or refused_now[name] == true then return "no" end
            local below = requires_settled(name, seen)
            if below == "no" then return "no" end
            if below == "wait" or (awaited[name] == true and compiled_now[name] ~= true) then
              answer = "wait"
            end
          end
        end
        return answer
      end
      c.fanned = fan(due, standing.own, function(m: Module, rest: {string:boolean}): importer.Shared.Compile?
        for _, one in ipairs(heard()) do
          if one[1] == "no" then
            refused_now[assert(one[2])] = true
            leaning = {}
          elseif one[1] == "stop" then
            stopped = true
          end
        end
        if stopped then return nil end
        if leans(m.path) then
          -- Record the skip so the parent process knows the module is not still to come.
          if said_path ~= nil then
            local _, _ = Fs.append(said_path, "left\t" .. m.path .. "\t" .. m.file .. "\t\n")
          end
          return nil
        end
        made_built.rest = rest
        -- Pass no hints: a copy does not keep a refused module, and the main build reports the refusal with hints.
        local made, make_trouble = require("internal.build.pipeline").generate(m, made_built,
          checks and unchecked[m.path] ~= true, judged)
        -- A copy lowers the modules that its own modules require, most of which belong to another copy; forget every
        -- module except those this copy still has to compile.
        require("internal.build.pipeline").forget(made_built)
        if made == nil then say(m, make_trouble) else say(m) end
        if made == nil or made.refused then return nil end
        return { lua = made.lua, bytecode = made.bytecode, references = made.references,
          fact_wraps = made.fact_wraps, parameter_checks = made.parameter_checks, stale = made.stale }
      end, function()
        for _, one in ipairs(heard()) do
          local path = assert(one[2])
          if one[1] == "ok" then
            compiled_now[path] = true
          elseif one[1] == "no" then
            refused_now[path] = true
            unsettled[#unsettled + 1] = one
          elseif one[1] == "left" then
            left_now[path] = true
          end
        end
        local waiting: mut {{string}} = {}
        for _, one in ipairs(unsettled) do
          local settled = requires_settled(assert(one[2]), {})
          if settled == "yes" then
            note(c, assert(one[3]), assert(one[4]))
          elseif settled == "wait" then
            waiting[#waiting + 1] = one
          end
        end
        unsettled = waiting
        if not stopped and needed ~= nil and said_path ~= nil then
          -- [`compile_all`] stops at the first module the file needs that fails to build. Once such a module fails
          -- and every module before it has reported a result, no further output from the copies will be read.
          local first: integer? = nil
          for path in pairs(refused_now) do
            local at = place[path]
            if at ~= nil and needed[path] == true and (first == nil or at < first) then
              first = at
            end
          end
          local settled = first ~= nil
          if first ~= nil then
            for index = 1, first - 1 do
              local before = assert(due[index], "an index within the list is a module").path
              if compiled_now[before] ~= true and refused_now[before] ~= true and left_now[before] ~= true then
                settled = false
              end
            end
          end
          if settled then
            stopped = true
            local _, _ = Fs.append(said_path, "stop\t\t\t\n")
          end
        end
        tell_due(c)
      end)
      if said_dir ~= nil then local _, _ = Fs.remove_tree(said_dir) end
    end
  end
end

--- Refuses `m` during a whole-tree run when it requires a module that did not build. Checks `m` anyway if the
--- declarations of every refused module it requires stand, unless the caller asked for root refusals alone
--- ([`importer.Outcome`]'s `roots_only`).
local function refuse_leaning(c: Compiling, m: Module, refusal: string?)
  local failed, roots_of, roots_by_file, own_refused = c.failed, c.roots_of, c.roots_by_file, c.own_refused
  local reading, result, judged, hints = c.reading, c.result, c.judged, c.hints
  local lacking = ""
  local resting: mut {integer} = {}
  local seen: mut {integer:boolean} = {}
  for _, name in ipairs(m.requires) do
    if failed[name] == true then
      if lacking == "" then
        lacking = name
      end
      for _, position in ipairs(roots_of[name] or {}) do
        if seen[position] ~= true then
          seen[position] = true
          resting[#resting + 1] = position
        end
      end
    end
  end
  table.sort(resting)
  failed[m.path] = true
  -- The module cannot be built, but it is still checked if the declarations of every refused module it requires
  -- stand. Its own findings are reported in this run, and nothing from it is written, kept, or run.
  local examined = reading.built
  local outcome = c.outcome
  local checked = examined ~= nil and not (outcome ~= nil and outcome.roots_only == true)
  for _, name in ipairs(m.requires) do
    if failed[name] == true and (examined == nil or examined.standing[name] ~= true) then
      checked = false
    end
  end
  local own_trouble = ""
  if refusal ~= nil then
    checked = false
    own_trouble = refusal
  elseif checked and examined ~= nil then
    own_trouble = require("internal.build.pipeline").examine(m, examined, judged, hints)
    require("internal.build.pipeline").forget(examined)
  end
  if own_trouble ~= "" then
    if checked then
      -- A finding here applies to the declarations as written, which fixing the other module may change. The note
      -- states this because the tree as written disagrees and either side may need to change.
      own_trouble = own_trouble .. "\n" .. m.file .. ": checked against the declarations of " .. lacking ..
        " as they are written, though it did not build: a fix there that changes a declaration may settle a finding here"
    end
    result.refused[#result.refused + 1] = own_trouble
    own_refused[#own_refused + 1] = m.file
    resting[#resting + 1] = #result.refused
  else
    -- [`internal.build.refusals`] reads the end of the line to say which files were checked.
    result.refused[#result.refused + 1] = m.file .. ": not compiled: it requires " .. lacking ..
      ", which did not build" .. (if checked then "; checked all the same, it has no finding of its own" else "" end)
  end
  roots_of[m.path] = resting
  roots_by_file[m.file] = resting
end

--- Compiles `m` (the `ordinal`th module in order, with key `key`), assuming nothing holds it out. Uses the cached
--- compile, another checkout's compile, or a copy's compile if available; otherwise compiles `m` and saves the
--- result. Returns false and an error message if the cache cannot be read or written. If the module stops the run,
--- sets `c.stopped` and `c.failure`. The caller finishes the cache.
local function compile_one(c: Compiling, cache: Cache, ordinal: integer, m: Module, key: string): boolean, string
  local result, shared, standing, reading, db = c.result, c.shared, c.standing, c.reading, c.handle.db
  local lenient, needed, outcome, failed, fanned = c.lenient, c.needed, c.outcome, c.failed, c.fanned
  local own_refused, roots_of, roots_by_file = c.own_refused, c.roots_of, c.roots_by_file
  local handle, checks, judged, hints = c.handle, c.checks, c.judged, c.hints
  local stands, look_trouble = cached_stands(cache, key)
  if not stands and look_trouble ~= "" then
    return false, look_trouble
  end
  -- The generated Lua for a compile made or copied here; nil if the cached compile stands.
  local lua: string? = nil
  local bytecode: string? = nil
  local refused = false
  -- Runtime check counts for the module's Lua, taken from the cached, copied, or newly made compile.
  local fact_wraps, parameter_checks = cache.wraps, cache.checks
  -- Another checkout's compile can stand in for one made here: its key and other deciding inputs are the same
  -- ([`internal.build.shared_compiles`]), and it is recorded like a local compile, including its uses.
  local elsewhere: importer.Shared.Compile? = nil
  if not stands and shared ~= nil then
    elsewhere = shared.look(m, standing.own)
  end
  if stands then
    result.cached = result.cached + 1
  elseif elsewhere ~= nil then
    lua = elsewhere.lua
    bytecode = elsewhere.bytecode
    fact_wraps, parameter_checks = elsewhere.fact_wraps, elsewhere.parameter_checks
    result.cached = result.cached + 1
    result.shared = result.shared + 1
    local kept_refs, refs_trouble = plans.keep_found(db, key, elsewhere.references, elsewhere.stale)
    if not kept_refs then
      return false, m.file .. ": " .. refs_trouble
    end
  else
    local generated: plans.Generated? = nil
    -- Read the tree once, when the first module that is not cached asks.
    if reading.built == nil then
      local options, options_trouble = options_of(reading)
      if options == nil then
        c.stopped, c.failure = true, options_trouble
        return true, ""
      end
      local tree_refusal: Pipeline.Refusal = { refused = false }
      local made_built, built_trouble = require("internal.build.pipeline").build(handle.db, options, tree_refusal)
      if made_built == nil then
        if tree_refusal.refused and outcome ~= nil then outcome.refused = true end
        c.stopped, c.failure = true, built_trouble
        return true, ""
      end
      reading.built = made_built
    end
    local made_generated, generate_trouble: plans.Generated?, string = nil, ""
    local taken = if fanned ~= nil then fanned.look(m) else nil end
    if taken ~= nil then
      -- A copy of this process compiled `m`; mark it as taken so the build treats it as compiled here.
      require("internal.build.pipeline").took(m, assert(reading.built))
      made_generated = { lua = taken.lua, bytecode = taken.bytecode, references = taken.references, refused = false,
        fact_wraps = taken.fact_wraps, parameter_checks = taken.parameter_checks, stale = taken.stale }
    else
      local built = assert(reading.built)
      built.rest = c.awaited
      made_generated, generate_trouble = require("internal.build.pipeline").generate(m, built,
        checks and c.unchecked[m.path] ~= true, judged, hints)
      -- The build has lowered the modules `m` requires, most of which are already cached and never written here;
      -- otherwise a few modules that reach the whole tree would hold it all.
      require("internal.build.pipeline").forget(built)
    end
    if made_generated == nil then
      if lenient then
        note(c, m.file, generate_trouble)
        result.refused[#result.refused + 1] = generate_trouble
        own_refused[#own_refused + 1] = m.file
        roots_of[m.path] = { #result.refused }
        roots_by_file[m.file] = { #result.refused }
        failed[m.path] = true
      elseif needed == nil or needed[m.path] == true then
        c.stopped, c.failure = true, generate_trouble
        if outcome ~= nil then outcome.refused = true end
        return true, ""
      end
      table.insert(result.left_out, left_out(m.file, m.file, generate_trouble))
      failed[m.path] = true
    end
    generated = made_generated
    if generated ~= nil then
      lua = generated.lua
      bytecode = generated.bytecode
      refused = generated.refused
      fact_wraps, parameter_checks = generated.fact_wraps, generated.parameter_checks
      result.compiled = result.compiled + 1
      local kept_refs, refs_trouble = plans.keep_found(db, key,
        generated.references, generated.stale)
      if not kept_refs then
        return false, m.file .. ": " .. refs_trouble
      end
      -- Keep a refused compile for this run only (`remember`); never share it with another checkout.
      if shared ~= nil and not refused then
        shared.keep(m, standing.own, { lua = generated.lua, bytecode = generated.bytecode,
          references = generated.references, fact_wraps = generated.fact_wraps,
          parameter_checks = generated.parameter_checks, stale = generated.stale })
      end
    end
  end
  -- Both `stands` and `lua` are unset only for a module left out above, for which nothing is kept.
  if stands or lua ~= nil then
    m.lua = lua
    result.fact_wraps = result.fact_wraps + fact_wraps
    result.parameter_checks = result.parameter_checks + parameter_checks
    local kept, keep_trouble = remember(cache, if c.unchecked[m.path] == true then c.plain_tool else c.tool end, m, key, ordinal, lua,
      bytecode, refused, fact_wraps, parameter_checks)
    if not kept then
      return false, m.file .. ": " .. keep_trouble
    end
    if m.kind == "main" then
      result.main = m.path
    end
    result.modules[#result.modules + 1] = m
  end
  return true, ""
end

--- Checks the repaired text of each unparseable file that has repaired text ([`told_repaired`]) once all modules are
--- compiled.
---
--- TODO: check the modules that require such a file against its repaired text too, once a source that does not parse
--- has a place in the compile order ([`plans.ordered`] plans only derived modules): they are met before it here and
--- keep the line of an unchecked file.
local function check_mended(c: Compiling)
  local failed, result = c.failed, c.result
  for _, one in ipairs(c.mended) do
    local more = told_repaired(c, one, function(name: string, built: Pipeline.Built): boolean
      return failed[name] ~= true or built.standing[name] == true
    end)
    if more ~= "" then
      local told = assert(table.remove(result.refused, one.position), "the refusal of a file that does not parse is kept")
      table.insert(result.refused, one.position, told .. more)
    end
  end
end

--- Removes from `c`'s order any module that the caller does not need ([`importer.compile`]'s `wanted`), keeping
--- everything required by a needed module, if doing so spares more than [`importer.few`] compiles. `c.awaited` holds
--- every module without a cached compile. Sparing fewer modules is not worth a partial build, which the next
--- whole-tree run must complete.
local function leave_apart(c: Compiling): boolean, string
  local needs = c.needs
  if needs == nil then return true, "" end
  local waiting = 0
  for _ in pairs(c.awaited) do
    waiting = waiting + 1
  end
  if waiting <= importer.few then return true, "" end
  local asked, trouble = needs(c.handle.db, c.order)
  if asked == nil then
    if trouble ~= "" then return false, trouble end
    return true, ""
  end
  local needed: mut {string:boolean} = {}
  for path in pairs(asked) do
    needed[path] = true
  end
  -- The order has each module after what it requires, so one walk back over it closes the set.
  for i = #c.order, 1, -1 do
    local m = c.order[i]!
    if needed[m.path] == true then
      for _, name in ipairs(m.requires) do
        needed[name] = true
      end
    end
  end
  local spared = 0
  for path in pairs(c.awaited) do
    if needed[path] ~= true then spared = spared + 1 end
  end
  if spared <= importer.few then return true, "" end
  local order: mut {Module} = {}
  local apart: mut {string} = {}
  for _, m in ipairs(c.order) do
    if needed[m.path] == true then
      order[#order + 1] = m
    else
      apart[#apart + 1] = m.path
      c.awaited[m.path] = nil
    end
  end
  table.sort(apart)
  c.result.apart = apart
  c.order = order
  return true, ""
end

--- Compiles every module in `c`'s order, running multiple copies in parallel when possible ([`fan_out`]), until a
--- module stops the run. Then checks the repaired texts ([`check_mended`]) and prunes compiles and uses that no later
--- run will read.
local function compile_all(c: Compiling): boolean, string
  local handle, failed, needed, lenient, db = c.handle, c.failed, c.needed, c.lenient, c.handle.db
  local cleared, clear_trouble = db:exec("DELETE FROM plan")
  if not cleared then
    return false, tostring(clear_trouble)
  end
  local cache, prepare_trouble = prepare_cache(handle)
  if cache == nil then
    return false, prepare_trouble
  end
  local shared = c.shared
  for _, m in ipairs(c.order) do
    local stands, _ = cached_stands(cache, assert(c.keys[m.path], "every module of the order was keyed").key)
    if not stands then c.awaited[m.path] = true end
  end
  local parted, part_trouble = leave_apart(c)
  if not parted then
    finish_all(c, cache)
    return false, part_trouble
  end
  -- [`check_mended`] puts the repaired text of each in the build's place for it.
  for _, one in ipairs(c.mended) do
    c.awaited[one.path] = true
  end
  if shared ~= nil then fan_out(c, shared) end

  for ordinal, m in ipairs(c.order) do
    tell_due(c)
    local planned = assert(c.keys[m.path], "every module of the order was keyed")
    m.key = planned.key
    m.graph_key = planned.graph
    c.awaited[m.path] = nil

    local refusal = plans.refusal(m)
    if c.held_out[m.path] == true then
      -- Already reported with the rule it breaks.
      failed[m.path] = true
    elseif needed ~= nil and needed[m.path] ~= true and leans_on(m, failed) then
      -- Left out quietly: the required module was already reported.
      failed[m.path] = true
    elseif lenient and leans_on(m, failed) then
      refuse_leaning(c, m, refusal)
    elseif refusal ~= nil then
      note(c, m.file, refusal)
      local result = c.result
      result.refused[#result.refused + 1] = refusal
      c.own_refused[#c.own_refused + 1] = m.file
      c.roots_of[m.path] = { #result.refused }
      c.roots_by_file[m.file] = { #result.refused }
    else
      local compiled, compile_trouble = compile_one(c, cache, ordinal, m, planned.key)
      if not compiled then
        finish_all(c, cache)
        return false, compile_trouble
      end
      if c.stopped then break end
    end
  end

  check_mended(c)

  finish_all(c, cache)
  local pruned, prune_trouble = db:run(
    "DELETE FROM compiled WHERE tool NOT IN (?1, ?3) OR (seen >= 0 AND seen < ?2)" ..
      (if c.judged then " OR seen < 0" else "" end),
    { text(c.tool), { integer = handle.run - kept_runs - refresh_after }, text(c.plain_tool) })
  if not pruned then
    return false, tostring(prune_trouble)
  end
  -- Run whether or not the prune above dropped anything: a run that
  -- failed between a compile's [`plans.keep_found`] and its `remember`
  -- commits the uses without the compile (cmd.cosmic.dispatch closes the
  -- handle, keeping what the run did), and only this sweeps them.
  for _, statement in ipairs({ importer.prune_references, importer.prune_stale }) do
    local done, done_why = db:exec(statement)
    if not done then return false, tostring(done_why) end
  end
  return true, ""
end

--- Closes the projection opened for hints, if one was opened.
local function close_hints(hinting: Hinting)
  local projection = hinting.projection
  if projection ~= nil then
    local _, _ = projection:close()
  end
end

--- Plans each module in `c`'s order that is not in `wanted` under its `plain` key (the compiler that writes no
--- checks), except any module already cached here with checks. This preserves the projection of a tree compiled whole
--- with checks until an unchecked run prunes its rows.
local function leave_unchecked(c: Compiling, wanted: {string:boolean}, plain: {string:plans.Keys}): boolean, string
  local cache, trouble = prepare_cache(c.handle)
  if cache == nil then return false, trouble end
  local keys: mut {string:plans.Keys} = {}
  local unchecked: mut {string:boolean} = {}
  for _, m in ipairs(c.order) do
    local checked = assert(c.keys[m.path], "every module of the order was keyed")
    keys[m.path] = checked
    if wanted[m.path] ~= true then
      local stands, look_trouble = cached_stands(cache, checked.key)
      if not stands then
        if look_trouble ~= "" then
          finish_cache(cache)
          return false, look_trouble
        end
        unchecked[m.path] = true
        keys[m.path] = assert(plain[m.path], "every module of the order was keyed")
      end
    end
  end
  finish_cache(cache)
  c.keys, c.unchecked = keys, unchecked
  c.result.unchecked = unchecked
  return true, ""
end

--- Plans and compiles an already derived tree. Only the entry points
--- below own the shared cache; every failure here returns through them.
local function compile_derived(handle: work.Handle, tool: string,
                               parses: importer.Parses,
                               unjudged: boolean?, shared: importer.Shared?,
                               checks: importer.Checked?, target: string?,
                               broken: {derivation.Broken}?, outcome: importer.Outcome?,
                               needs: importer.Wanted?): importer.Result?, string
  local standing = work.standing(handle)
  local modules, trouble = plans.collect(handle.db)
  if modules == nil then
    return nil, trouble
  end
  local lenient = target == nil
  local tell: function(string)? = nil
  local patience = patience_ns
  if lenient and outcome ~= nil then
    tell = outcome.tell
    patience = outcome.patience_ns or patience_ns
  end
  local refusals: mut {string} = {}
  local own_refused: mut {string} = {}
  local roots_by_file: mut {string:{integer}} = {}
  local left: mut {string} = {}
  local hinting: Hinting = {}
  local c: Compiling = {
    handle = handle, tool = tool, plain_tool = if checks ~= nil then checks.plain_tool else tool end,
    shared = shared, checks = checks ~= nil, unchecked = {}, judged = unjudged ~= true, outcome = outcome,
    standing = standing, needed = nil, failed = {}, left = left, lenient = lenient, refusals = refusals,
    own_refused = own_refused, roots_of = {}, roots_by_file = roots_by_file, mended = {}, tell = tell,
    patience = patience, noted = {}, held_out = {}, order = {}, keys = {}, needs = needs,
    reading = { root = handle.root, own = standing.own, options = nil, built = nil },
    hinting = hinting, hints = hints_of(handle.dir, standing.own, hinting),
    result = {
      modules = {}, tool = tool, main = nil, refused = refusals, own_refused = own_refused,
      refusal_roots = roots_by_file,
      left_out = left, compiled = 0, cached = 0, shared = 0, parses = parses, fact_wraps = 0, parameter_checks = 0,
      catalog = function(catalog_db: Sqlite.Handle, schema: string): integer?, string
        return require("internal.build.error_catalog").insert(catalog_db, schema)
      end,
    },
    awaited = {}, fanned = nil, stopped = false, failure = "",
  }
  if lenient then
    local held, held_trouble = hold_broken(c, broken or {})
    if not held then return nil, held_trouble end
  end
  if target ~= nil then
    local reached, reach_trouble = reach_target(c, target, broken or {}, modules)
    if not reached then
      close_hints(hinting)
      return nil, reach_trouble
    end
  end
  local carries = function(name: string): boolean
    -- A declaration has a source but no bytecode.
    local bytecode, _ = Store.bytecode(name)
    return bytecode ~= nil
  end
  -- Read once, and only for a project: cosmic's own tree is exempt.
  local recorded: positions.Library? = nil
  if not standing.own then recorded = library_record.read() end
  if lenient then
    for _, one in ipairs(positions.violations(modules, standing, carries, recorded)) do
      hold(c, one.module.path, one.module.file, one.message)
    end
  else
    local positioned, position_trouble = positions.check(modules, standing, carries, recorded)
    if not positioned then
      if outcome ~= nil then outcome.refused = true end
      return nil, position_trouble
    end
  end
  local order, why = plans.ordered(modules)
  if order == nil then
    if outcome ~= nil then outcome.refused = true end
    return nil, why
  end
  c.order = order
  local globals, globals_trouble = plans.global_refusals(handle.db)
  if globals == nil then
    return nil, globals_trouble
  end
  if #globals > 0 then
    -- The parser refuses a `global` in a module as that module's own (`global_in_program`). Any `global` that reaches
    -- here is in a declaration file, which no single module owns, so it stops the tree.
    local lines: mut {string} = {}
    for _, one in ipairs(globals) do
      lines[#lines + 1] = one.message
    end
    if outcome ~= nil then outcome.refused = true end
    return nil, table.concat(lines, "\n")
  end
  local keys, keys_trouble = plans.dependency_keys(handle.db, modules, tool)
  if keys == nil then
    return nil, keys_trouble
  end
  c.keys = keys
  local wanted: {string:boolean}? = nil
  if checks ~= nil and checks.wanted ~= nil then
    local asked, wanted_trouble = checks.wanted(handle.db, modules)
    if wanted_trouble ~= "" then return nil, wanted_trouble end
    wanted = asked
  end
  if wanted ~= nil then
    local plain, plain_trouble = plans.dependency_keys(handle.db, modules, c.plain_tool)
    if plain == nil then return nil, plain_trouble end
    local planned, plan_trouble = leave_unchecked(c, wanted, plain)
    if not planned then return nil, plan_trouble end
  end
  local made, compile_trouble = compile_all(c)
  close_hints(hinting)
  if not made then
    return nil, compile_trouble
  end
  if c.stopped then
    return nil, c.failure
  end
  return c.result, ""
end

--- Derives and compiles the tree with `tool`. When `tool` is nil, this is a self-build ([`importer.compile_tree`]),
--- which records the tree's identities and determines the code that compiles it.
local function prepare_compile(handle: work.Handle, tool: string?,
                               unjudged: boolean?, shared: importer.Shared?,
                               checks: importer.Checked?, target: string?,
                               outcome: importer.Outcome?, needs: importer.Wanted?): importer.Result?, string
  local broken: mut {derivation.Broken} = {}
  local parses, derive_trouble = importer.derive(handle, shared, broken, outcome)
  if parses == nil then return nil, derive_trouble end
  local own: identities.Identities? = nil
  if tool == nil then
    local recorded, record_trouble = identities.record_identities(handle.db)
    if recorded == nil then return nil, record_trouble end
    own = recorded
    -- A boot runs the tree's own code, which the tool it stands in for does not carry yet, so the tree provides the
    -- code identity. A rebuild runs the tool's code. Both read the tree's language declarations, so both use the
    -- tree's basis.
    local code_identity = require("internal.build.code_identity")
    if Store.booting() then
      local coded, coded_trouble = code_identity.coded_of(handle.db, recorded.runtime_basis)
      if coded == nil then return nil, coded_trouble end
      tool = coded
    else
      tool = code_identity.coded(recorded.runtime_basis)
    end
  end
  local result, trouble = compile_derived(handle, tool, parses, unjudged, shared, checks, target, broken, outcome, needs)
  if result == nil then return nil, trouble end
  result.identities = own
  return result, ""
end

--- The cache belongs to the whole derive/identity/compile operation,
--- including successful rows offered before a later phase fails.
local function consuming_compile(handle: work.Handle, tool: string?,
                                 unjudged: boolean?, shared: importer.Shared?,
                                 checks?: importer.Checked, target?: string,
                                 outcome?: importer.Outcome, needs?: importer.Wanted): importer.Result?, string
  local result, trouble = prepare_compile(handle, tool, unjudged, shared, checks, target, outcome, needs)
  if shared ~= nil then shared.finish() end
  if result == nil then return nil, trouble end
  if shared ~= nil then result.statics = shared.statics end
  return result, ""
end

--- Returns the compiler identity for `tool` when it emits run-time typed boundary checks (`checks` in
--- [`importer.compile`]). Every key carries this identity in place of `tool`, so checked and unchecked compiles share
--- no row in the working database and no entry in the shared compile cache across checkouts. Test verdicts keyed by
--- this identity stay separate from unchecked test runs.
---
--- The checks are calls to `__fact` that the code generator emits at reads narrowed by a test ([`lang.fact_wraps`]),
--- and calls to `__cosmic_tc` at typed function parameters, `return` values, and field writes
--- ([`lang.boundary_checks`]). The identity includes the list of checks that the compiler adds, so adding a check
--- changes the identity and prevents reusing entries compiled with fewer checks. A cached compile with one set of
--- checks never serves a request for another set or for an unchecked compile.
function importer.checked_tool(tool: string): string
  return Hash.hex_sha256(tool .. "\0fact-wraps\0parameter-checks\0return-checks\0field-checks\0class-names\0counted")
end

--- The inputs and result of a compile kept for reuse.
local record Standing
  root: string
  tool: string
  unjudged: boolean
  checks: boolean
  --- [`tree_state`] as the compile left it.
  state: string
  result: importer.Result
end

--- The reusable compile held by this process, if any.
local record Held
  mut standing: Standing?
end

local kept: Held = { standing = nil }

--- Returns a digest of what a compile reads from and writes to the working database: each staged file and its hash,
--- each derived source, and the plan of modules and keys. Returns nil if the database query fails.
local function tree_state(db: Database): string?
  local rows, _ = db:rows(
    "SELECT lower(hex(sha256(" ..
      "coalesce((SELECT group_concat(path || char(0) || sha256, char(10)) FROM " ..
      "(SELECT path, sha256 FROM files ORDER BY path)), '') || char(1) || " ..
      "coalesce((SELECT group_concat(file || char(0) || path || char(0) || kind || char(0) || source_hash, " ..
      "char(10)) FROM (SELECT file, path, kind, source_hash FROM derived ORDER BY file, path)), '') || char(1) || " ..
      "coalesce((SELECT group_concat(path || char(0) || key || char(0) || ordinal, char(10)) FROM " ..
      "(SELECT path, key, ordinal FROM plan ORDER BY path)), ''))))")
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  return row:text(1)
end

--- Compiles every module in import order into Lua and bytecode, or reuses an existing compile under the same key. The
--- keys and compiles are written to the working database inside the run's transaction. They are kept even when a
--- later module is refused, so a failed run still compiles each module only once. Compiles made by another tool, or
--- not used recently, are dropped.
---
--- The checker ([`internal.build.pipeline`]) reads, checks, and writes the tree in this process, using the code that
--- `tool` names ([`code_identity.coded`]).
---
--- - `handle`: the working database where the tree is staged.
--- - `tool`: the identity of the compiling code, included in every key.
--- - `unjudged`: if true, keeps modules that lang.syntax_contracts refuses instead of failing the compile. A stale
---   tool rebuilding itself ([`internal.build.reboot`]) judges the tree with its own older rules and exemptions, so
---   it leaves the final decision to the rebuilt tool when it re-enters the command. A compile refused by the old
---   rules is kept only in this run's database and never reused, so the next run compiles and judges the module
---   again. A compile that passes is cached as usual, because a change to the rules changes `tool` and every key.
--- - `shared`: the cache of compiles and parses shared across checkouts, or nil. On a local key miss, the module is
---   taken from `shared` instead of compiled. Every non-refused compile made here is offered to `shared`, just as
---   [`importer.derive`] takes and offers parses. `shared` is finished before this function returns, on success or
---   failure, including anything offered by an earlier derive.
--- - `outcome`: sets `refused` if the compile returns nil because the source was refused (an import cycle, a global,
---   or a misplaced [`Test.policy`]), not because of a host error.
--- - `checks`: if true, the compiled Lua checks values against their declared types. Each read of a place narrowed by
---   a test is wrapped in a call to `__fact` ([`lang.fact_wraps`]), and each function with typed parameters checks
---   them ([`lang.boundary_checks`]). Every compile is keyed by [`importer.checked_tool`], so no cache shares entries
---   between checked and unchecked compiles.
--- - `wanted`: with `checks`, selects which modules get checks; if nil, every module gets them. Without `checks`,
---   selects which modules the caller needs. If more than [`importer.few`] unneeded modules would have to be compiled
---   (for example, after editing the compiler), those modules are left out of the plan and of the result, which lists
---   them in `apart`. They stay staged and parsed, so the next full compile builds them.
function importer.compile(handle: work.Handle, tool: string, unjudged?: boolean,
                          shared?: importer.Shared, checks?: boolean, again?: boolean,
                          outcome?: importer.Outcome, wanted?: importer.Wanted): importer.Result?, string
  local checked: importer.Checked? = nil
  if checks == true then
    checked = { plain_tool = tool, wanted = wanted }
    tool = importer.checked_tool(tool)
  end
  if again ~= true or wanted ~= nil then
    return consuming_compile(handle, tool, unjudged, shared, checked, nil, outcome,
      if checked == nil then wanted else nil end)
  end
  -- The caller already built this tree in this process and requests that build if none of its inputs or database
  -- state have changed.
  local before = kept.standing
  if before ~= nil and before.root == handle.root and before.tool == tool and before.unjudged == (unjudged == true) and
      before.checks == (checks == true) and before.state == tree_state(handle.db) then
    if shared ~= nil then shared.finish() end
    local was = before.result
    local again_result: importer.Result = {
      modules = was.modules, tool = was.tool, main = was.main, refused = was.refused, own_refused = was.own_refused,
      refusal_roots = was.refusal_roots,
      left_out = was.left_out,
      compiled = 0, cached = #was.modules, shared = 0, parses = was.parses, catalog = was.catalog,
      fact_wraps = was.fact_wraps, parameter_checks = was.parameter_checks,
      statics = if shared ~= nil then shared.statics else nil end,
    }
    return again_result, ""
  end
  local result, trouble = consuming_compile(handle, tool, unjudged, shared, checked, nil, outcome)
  kept.standing = nil
  if result == nil then return nil, trouble end
  local state = tree_state(handle.db)
  if state ~= nil then
    kept.standing = { root = handle.root, tool = tool, unjudged = unjudged == true, checks = checks == true,
      state = state, result = result }
  end
  return result, ""
end

--- Compiles every module like [`importer.compile`] for a file run of module `target`. A source that does not parse or
--- a module that does not compile stops the build only if `target` reaches it through what it requires. Any
--- unreachable broken module is left out and recorded in the result's `left_out`, along with every module that
--- requires it, so a broken file beside `target` does not stop the run. If `target` reaches a broken module, this
--- fails like [`importer.compile`] with the same message and sets `outcome`'s `refused`. Consumes `shared` like
--- [`importer.compile`].
--
-- TODO: also leave out a module outside `target`'s reach when a tree-wide check refuses it (a misplaced
-- [`Test.policy`], an import cycle, a global, a position breach where a private module is required from outside its
-- directory, or an unknown `cosmic.*` require), once those checks identify the modules they refuse instead of
-- returning one message for the tree. Today any of these stops a file run regardless of what the file reaches.
function importer.compile_for(handle: work.Handle, tool: string, target: string,
                              shared?: importer.Shared, outcome?: importer.Outcome): importer.Result?, string
  return consuming_compile(handle, tool, false, shared, nil, target, outcome)
end

--- Returns the build from the plan stored in working database `db`, with its modules in order and under their planned
--- keys, as [`importer.compile`] would return with every module cached. Omits fields that only a write reads (the
--- catalog, static files, and each module's Lua).
---
--- This is for a caller that verified no build input has changed ([`internal.build.run_stamp`]'s `holds`). Nothing is
--- derived, compiled, or written, and no keys are computed; each stays as the plan has it. The result is an unchecked
--- build of compiler `tool` with no refused modules. Returns nil if the plan does not match the modules that `db`
--- derives, in which case the caller builds.
function importer.last_build(db: Database, tool: string): importer.Result?
  local modules, _ = plans.collect(db)
  if modules == nil then return nil end
  local planned, _ = db:rows("SELECT path, key, graph FROM plan ORDER BY ordinal")
  if planned == nil or #planned ~= #modules then return nil end
  local by_path: mut {string:Module} = {}
  for _, m in ipairs(modules) do
    by_path[m.path] = m
  end
  local main: string? = nil
  local ordered: mut {Module} = {}
  for _, row in ipairs(planned) do
    local m = by_path[row:text(1)]
    if m == nil then return nil end
    m.key, m.graph_key = row:text(2), row:text(3)
    if m.kind == "main" then main = m.path end
    ordered[#ordered + 1] = m
  end
  return {
    modules = ordered, tool = tool, main = main, refused = {}, left_out = {}, compiled = 0, cached = #ordered,
    shared = 0, fact_wraps = 0, parameter_checks = 0, parses = { parsed = 0, shared = 0 },
  }
end

--- Returns the [`importer.Wanted`] set of modules in `db` needed by a caller that runs no tests except those it names
--- itself: every module except tests, which the tool does not carry. A guide's module is a test too, but it is kept,
--- because `cosmic docs` shows it and so the tool carries its page. Any test that a link in the tree may name is also
--- kept, because a link to an absent module is written as a link to its file, even in the docs that the tool carries.
function importer.but_tests(db: Sqlite.Handle, modules: {Module}): {string:boolean}?, string
  local needed: mut {string:boolean} = {}
  local tests: mut {string:boolean} = {}
  for _, m in ipairs(modules) do
    if m.kind == "test" and m.generated ~= true then
      tests[m.path] = true
    else
      needed[m.path] = true
    end
  end
  local links, trouble = db:rows("SELECT text, target FROM links UNION SELECT text, target FROM linked_found")
  if links == nil then return nil, tostring(trouble) end
  for _, row in ipairs(links) do
    for column = 1, 2 do
      for word in row:text(column):gmatch("[%w_.]+") do
        -- The module, or a symbol of it: `x_test.test_it`.
        local name: string? = word
        while name ~= nil and tests[name] ~= true do
          name = name:match("^(.+)%.[^.]*$")
        end
        if name ~= nil then needed[name] = true end
      end
    end
  end
  return needed, ""
end

--- Derives sources, records complete identities, and compiles a self-build. Keys compiles by the compiling code on
--- the tree's runtime basis: the tree's code for a boot, or the running tool's code for a rebuild
--- ([`internal.build.code_identity`]). Like [`importer.compile`], consumes `shared` and finishes it exactly once on
--- success or failure. The caller still owns the working database, its transaction, and publishing the completed
--- projection. `needs` selects the modules the caller needs, like `wanted` in an unchecked [`importer.compile`].
function importer.compile_tree(handle: work.Handle, unjudged: boolean, shared?: importer.Shared,
                               outcome?: importer.Outcome, needs?: importer.Wanted): importer.Result?, string
  return consuming_compile(handle, nil, unjudged, shared, nil, nil, outcome, needs)
end

return importer
