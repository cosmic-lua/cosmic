--- Build plans for a derived tree: every module in the tree ([`plans.collect`]), ordered so no module is compiled
--- before its imports ([`plans.ordered`]), the key each is compiled and cached under ([`plans.dependency_keys`]), and
--- the refusals that apply before any module is compiled. The importer owns cache lookup, persistence and diagnostic
--- presentation around these operations. [`internal.build.pipeline`] generates the Lua.

local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local type PolicyRules = require("internal.build.policy_rules")
local type SyntaxReceivers = require("internal.build.syntax_receivers")
local AnalysisSchema = require("lang.analysis_schema")
local artifact = require("internal.build.artifact")
local bind = require("internal.build.bind")
local BuildCodes = require("lang.build_codes")
local CompileReads = require("internal.build.compile_reads")
local ComputesList = require("lang.computes_list")
local GraphDigest = require("internal.build.graph_digest")
local Positions = require("lang.positions")
local ShapeKey = require("internal.build.shape_key")
local SourceParse = require("lang.source_parse")
local standard_text = require("lang.standard_text")
local type Markers = require("lang.markers")
local type module = require("internal.build.module")
local type work_schema = require("internal.build.work_schema")
local LibraryNames = require("internal.cosmic.library_names")
local type Database = work_schema.Database
local type Module = module.Plan

local record plans
  type Module = module.Plan
  --- One refused `global`: the file that declares it and the refusal's line.
  record GlobalRefusal
    file: string
    message: string
  end
  --- The output of compiling one module.
  record Generated
    lua: string
    bytecode: string
    --- Record-field uses resolved by the checker's types.
    references: {SyntaxReceivers.Reference}
    --- True if the module has a contract or stub refusal, kept only for this unjudged run.
    refused: boolean
    --- Counts of narrowed-place reads and typed parameter checks emitted in the Lua ([`lang.compile_grammar.emit`]).
    --- Set by a checked compile, or 0 for an unchecked compile.
    fact_wraps: integer
    parameter_checks: integer
    --- The markers of the module that hold more than their line has ([`lang.ceilings`]).
    stale: {Markers.Spot}
  end
  --- A module's key and its graph digest excluding its own file and compiler.
  record Keys
    key: string
    graph: string
  end
end

local type Keys = plans.Keys
local text = bind.text

--- Returns the integer parsed from `digits`, or 0 if `digits` is nil or not an integer.
local function whole(digits: string?): integer
  return math.tointeger(tonumber(digits)) or 0
end

--- Returns the contents of `test_inputs` keyed by source hash, mapping each [`Test.policy`] declaration to the
--- [`Test.Needs`] it represents. Returns nil and an error message if reading `db` fails.
local function test_inputs_by_hash(db: Database): {string:PolicyRules.Declared}?, string
  local rows, trouble = db:rows(
    "SELECT source_hash, field, value FROM test_inputs ORDER BY source_hash, ordinal")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local declared: mut {string:PolicyRules.Declared} = {}
  for _, row in ipairs(rows) do
    local hash, field, value = row:text(1), row:text(2), row:text(3)
    local one = declared[hash]
    if one == nil then
      one = { reads = {}, host = {}, env = {}, network = {},
        tool = false, lua = false, nests = false, noexec = false, store = false,
        system = false, cpu_features = false, caches = {}, requires = {} }
      declared[hash] = one
    end
    if field == "place" then
      local y, x, offset, length = value:match("^(%d+) (%d+) (%d+) (%d+)$")
      one.place = { y = whole(y), x = whole(x), offset = whole(offset), length = whole(length) }
    elseif field == "reads" then
      one.reads[#one.reads + 1] = value
    elseif field == "host" then
      one.host[#one.host + 1] = value
    elseif field == "env" then
      one.env[#one.env + 1] = value
    elseif field == "network" then
      one.network[#one.network + 1] = value
    elseif field == "tool" then
      one.tool = true
    elseif field == "lua" then
      one.lua = true
    elseif field == "nests" then
      one.nests = true
    elseif field == "setid" then
      one.setid = true
    elseif field == "noexec" then
      one.noexec = true
    elseif field == "store" then
      one.store = true
    elseif field == "system" then
      one.system = true
    elseif field == "cpu_features" then
      one.cpu_features = true
    elseif field == "store_text" then
      one.store_text = true
    elseif field == "caches" then
      one.caches[#one.caches + 1] = value
    elseif field == "runs" then
      local list = one.runs or {}
      one.runs = list
      list[#list + 1] = value
    elseif field == "parent" then
      local list = one.parent or {}
      one.parent = list
      list[#list + 1] = value
    elseif field == "requires" then
      one.requires[#one.requires + 1] = value
    elseif field == "timeout" then
      one.timeout = math.tointeger(tonumber(value))
    end
  end
  return declared, ""
end

--- Returns every name in `table_name`, grouped by source hash in order, or nil and an error message if the query
--- fails.
local function names_by_hash(db: Database,
                             table_name: string): {string:mut {string}}?, string
  local rows, trouble = db:rows(
    "SELECT source_hash, name FROM " .. table_name ..
      " ORDER BY source_hash, ordinal")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {string:mut {string}} = {}
  for _, row in ipairs(rows) do
    local list = out[row:text(1)] or {}
    out[row:text(1)] = list
    local second = row:text(2)
    list[#list + 1] = second
  end
  return out, ""
end

local type Dependency = CompileReads.Source

--- Returns the module names that the standard-library module `name` requires, read from the `decl_imports` rows of
--- the binary's own database (where [`Store.source`] reads `name`). Returns nil and an error message if that database
--- has no row for `name`. Every database the program runs on carries each module's rows, including a sealed database
--- (internal/build/test_key.tl's `base_fill` and `closure_fill`, [`Store.seal`]).
local function embedded_edges(name: string): mut {string}?, string
  local databases = Store.databases()
  local own = databases[#databases]
  if own == nil then
    return nil, "this binary carries no database"
  end
  local held: {Sqlite.Row}? = nil
  local trouble = ""
  local _ = artifact.read_as({ name }, function(): boolean
    local read, why = own:rows("SELECT requires FROM decl_imports WHERE path = ?1 ORDER BY requires", { text(name) })
    held, trouble = read, tostring(why)
    return read ~= nil
  end)
  local rows = held
  if rows == nil then
    return nil, "decl_imports: " .. trouble
  end
  if #rows == 0 then
    return nil, name .. ": the program's database records no edges of it (decl_imports)"
  end
  local out: mut {string} = {}
  for _, row in ipairs(rows) do
    if row:text(1) ~= "" then
      out[#out + 1] = row:text(1)
    end
  end
  return out, ""
end

--- Returns what each non-declaration Teal source in `db` reads from the modules it requires, keyed by source hash.
--- Reads cached entries from `shapes`, or computes them from the source text and stores them in `shapes`. Returns nil
--- if the database cannot be read; each module is then read whole.
local function reads_of(db: Database): {string: string}?
  local kept, _ = db:rows("SELECT source_hash, reads FROM shapes")
  local rows, _ = db:rows("SELECT DISTINCT source_hash, kind, file FROM inputs WHERE kind <> 'vendor'")
  if kept == nil or rows == nil then return nil end
  local out: mut {string: string} = {}
  for _, row in ipairs(kept) do
    out[row:text(1)] = row:text(2)
  end
  for _, row in ipairs(rows) do
    local hash, file = row:text(1), row:text(3)
    if out[hash] == nil and not AnalysisSchema.is_declaration(row:text(2)) and file:sub(-3) == ".tl" then
      local texts, _ = db:rows("SELECT source FROM inputs WHERE source_hash = ?1 LIMIT 1", { text(hash) })
      local first = if texts ~= nil then texts[1] else nil end
      if first ~= nil then
        local source = first:text(1)
        local reads = ShapeKey.reads_of(source, file)
        out[hash] = reads
        local _, _ = db:run("INSERT OR REPLACE INTO shapes (source_hash, digest, reads) VALUES (?1, ?2, ?3)",
          { text(hash), text(ShapeKey.digest(source, file)), text(reads) })
      end
    end
  end
  return out
end

--- Returns a resolver for the sources the checker can load, keyed by `require` name: first the tree's sources in
--- `db`, then the program's embedded standard library. An embedded module is keyed by what the checker reads (a stub
--- or a source) and by which kind it is. A project compiled against a stub is never treated as compiled against a
--- source. The returned function returns nil and "" if no module has that name, and nil and an error message if the
--- module cannot be read.
local function dependencies_of(db: Database): CompileReads.Resolve?, string
  local requires, requires_trouble = names_by_hash(db, "requires")
  if requires == nil then
    return nil, requires_trouble
  end
  local reads = reads_of(db) or {}
  local rows, rows_trouble = db:rows(
    "SELECT path, kind, source_hash FROM inputs WHERE kind <> 'vendor' " ..
      "ORDER BY path, " .. AnalysisSchema.declaration("kind") .. " DESC, kind, source_hash")
  if rows == nil then
    return nil, tostring(rows_trouble)
  end
  local known: mut {string:Dependency} = {}
  for _, row in ipairs(rows) do
    local name, kind, hash = row:text(1), row:text(2), row:text(3)
    local line = kind .. "\n" .. hash
    local before = known[name]
    if before == nil then
      known[name] = {
        line = name .. "\n" .. line, requires = requires[hash] or {},
        reads = if AnalysisSchema.is_declaration(kind) then "" else reads[hash] or "" end,
      }
    else
      -- A declaration beside its source, which a build refuses ([`lang.source_parse`]'s
      -- `declared`): both are read, whole.
      local both: mut {string} = {}
      table.move(before.requires, 1, #before.requires, 1, both)
      for _, required in ipairs(requires[hash] or {}) do
        both[#both + 1] = required
      end
      known[name] = { line = before.line .. "\n" .. line, requires = both, reads = "" }
    end
  end
  return function(name: string): Dependency?, string
    local dependency = known[name]
    if dependency ~= nil then return dependency, "" end
    if not LibraryNames.has(name) then return nil, "" end
    local served = standard_text.of(name)
    if served == nil then
      -- A cosmic module name that the binary does not hold is unknown, like an unknown tree module. The checker
      -- refuses the `require` at its place (require_unknown), while an error here would stop the build with no place.
      local held, held_trouble = Store.holds(name)
      if held == nil then return nil, tostring(held_trouble) end
      if not held then return nil, "" end
      local source, source_trouble = Store.source(name)
      if source ~= nil then return nil, "" end
      return nil, tostring(source_trouble)
    end
    local embedded_requires, edges_trouble = embedded_edges(name)
    if embedded_requires == nil then
      return nil, edges_trouble
    end
    local kind = if served.stubbed then "embedded stub" else "embedded" end
    local embedded: Dependency = {
      line = name .. "\n" .. kind .. "\n" .. Hash.hex_sha256(served.text), requires = embedded_requires, reads = "",
    }
    known[name] = embedded
    return embedded, ""
  end, ""
end

--- Returns a function that computes the graph key ([`internal.build.module`]'s `graph_key`) for a module name. The
--- key is a digest of the module's line, which required names resolve to a module, and each required module's graph
--- key. So it changes with the name, kind, and source of any reachable module and with any edge between them; it
--- includes no file. The returned function returns nil and an error message if a module cannot be read.
local function graph_keys(resolve: CompileReads.Resolve): function(name: string): string?, string
  local nodes: mut {string: GraphDigest.Node} = {}
  local function node_at(name: string): GraphDigest.Node?, string
    local known = nodes[name]
    if known ~= nil then return known, "" end
    local dependency, trouble = resolve(name)
    if dependency == nil then return nil, trouble end
    local children: mut {string: Dependency} = {}
    local names: mut {string} = {}
    for _, required in ipairs(dependency.requires) do
      local child, child_trouble = resolve(required)
      if child == nil and child_trouble ~= "" then return nil, child_trouble end
      if child ~= nil and children[required] == nil then
        children[required] = child
        names[#names + 1] = required
      end
    end
    table.sort(names)
    local node = GraphDigest.node(dependency.line .. "\nrequires\n" .. table.concat(names, "\0"))
    node.leads = function(): {GraphDigest.Node}?, string
      local out: mut {GraphDigest.Node} = {}
      for _, required in ipairs(names) do
        local child, child_trouble = node_at(required)
        if child == nil then return nil, child_trouble end
        out[#out + 1] = child
      end
      return out, ""
    end
    nodes[name] = node
    return node, ""
  end
  return function(name: string): string?, string
    local node, trouble = node_at(name)
    if node == nil then return nil, trouble end
    return GraphDigest.of(node)
  end
end

--- Returns a function that computes the compile key for each module in `known`. The key is a digest of the module's
--- own source, what it reads from each module it requires ([`internal.build.compile_reads`]), its file, and the
--- compiler `tool`. A compile reads from a required module only what the names written in the requiring module lead
--- to. Because of that, an edit to another function or to a body recompiles that required module and not every module
--- above it. For modules that require one another, a compile reads the whole of each module. A test's verdict runs
--- the bodies, so the graph key stays based on the sources.
---
--- A module's own compile is keyed by where it stands ([`standing_in`]) as well as its import path. Only the module's
--- own key includes that standing. Where a dependency stands does not affect this compile.
local function compile_keys(resolve: CompileReads.Resolve, tool: string): function(name: string, standing: string): string?, string
  local digest_of = CompileReads.over(resolve)
  return function(name: string, standing: string): string?, string
    local digest, trouble = digest_of(name)
    if digest == nil then return nil, trouble end
    return Hash.hex_sha256(digest .. "\n\0\nfile\n" .. standing .. "\n" .. tool), ""
  end
end

--- Returns a function that computes a tree module's standing in `modules` for its own compile. A module's standing
--- includes:
---
--- - its file, because `x.tl` and `x/init.tl` share the import path `x` and lang.syntax_contracts names its
---   exemptions by file
--- - whether its directory is closed, which the directory's `init.tl` decides and which exempts its exports from a
---   rule ([`SyntaxContracts.is_private`])
--- - for a module that declares it only computes, which of its required modules also only compute, as determined by
---   their source text and checked by [`lang.computes`]
local function standing_in(modules: {Module}): function(m: Module): string
  local files: mut {string} = {}
  for _, m in ipairs(modules) do
    files[#files + 1] = m.file
  end
  local entries = Positions.entries(files)
  local sources: mut {string: string} = {}
  for _, m in ipairs(modules) do
    sources[m.path] = m.source
  end
  return function(m: Module): string
    local parts: mut {string} = { m.file, if Positions.closed(m.file, entries) then "closed" else "open" end }
    if AnalysisSchema.declares_computes(m.source) then
      for _, name in ipairs(m.requires) do
        parts[#parts + 1] = name .. (if ComputesList.says(name, sources[name] or standard_text.source(name)) then " computes" else
          " does more" end)
      end
    end
    return table.concat(parts, "\n")
  end
end

--- Returns the [`plans.Keys`] for each module in `modules`, keyed by path, under the compiler `tool`, or nil and an
--- error message on failure. Each source is walked once regardless of how many modules require it.
function plans.dependency_keys(db: Database, modules: {Module},
                               tool: string): {string:Keys}?, string
  local resolve, trouble = dependencies_of(db)
  if resolve == nil then return nil, trouble end
  local key_of, graph_of, standing_of = compile_keys(resolve, tool), graph_keys(resolve), standing_in(modules)
  local out: mut {string:Keys} = {}
  for _, m in ipairs(modules) do
    local graph, graph_trouble = graph_of(m.path)
    if graph == nil then return nil, graph_trouble end
    local key, key_trouble = key_of(m.path, standing_of(m))
    if key == nil then return nil, key_trouble end
    out[m.path] = { key = key, graph = graph }
  end
  return out, ""
end

--- Returns a problem if a module of `kind` is not allowed to declare what its tests read (`inputs`, [`Test.policy`]),
--- or nil if it is allowed. A declaration applies only to the tests of its own module, and a non-test module has no
--- tests. Each test module declares what the modules it requires read.
function plans.policy_refusal(kind: string,
                              inputs: PolicyRules.Declared?): SourceParse.Problem?
  if inputs == nil or kind == "test" or kind == "example" then
    return nil
  end
  return BuildCodes.placed("policy_unread", assert(inputs.place, "a source's declaration has its place"),
    "test.policy: only a test or example module declares what its tests read",
    "move the call to each test module that requires this one")
end

--- A row of a query, under the text it is sorted by.
local record Keyed
  key: string
  row: Sqlite.Row
end

--- Returns every module in the derived tree ([`internal.build.importer.derive`]) along with its parse results, or nil
--- and an error message if reading `db` fails.
function plans.collect(db: Database): {Module}?, string
  local rows, trouble = db:rows(
    "SELECT i.path, i.file, i.kind, i.origin, i.source, i.source_hash, " ..
      "p.has_return, s.source_hash IS NOT NULL, " ..
      -- Only cosmic's own build reads a standard-library module's stub.
      "CASE WHEN " .. LibraryNames.where("i.path") .. " THEN s.text ELSE '' END, coalesce(s.pruned, 0) " ..
      "FROM inputs i JOIN parsed p ON p.source_hash = i.source_hash " ..
      "LEFT JOIN stubs s ON s.source_hash = i.source_hash " ..
      "WHERE " .. AnalysisSchema.not_declaration("i.kind") .. " AND i.kind <> 'vendor'")
  if rows == nil then
    return nil, tostring(trouble)
  end
  -- Sorted here and not by an ORDER BY, which carries every source (31 MB in cosmic's tree) through SQLite's sorter
  -- and spills it to a temp file: 70 ms against 40 ms.
  local by_path: mut {Keyed} = {}
  for _, row in ipairs(rows) do
    by_path[#by_path + 1] = { key = row:text(1), row = row }
  end
  table.sort(by_path, function(a: Keyed, b: Keyed): boolean return a.key < b.key end)
  local requires, requires_trouble = names_by_hash(db, "requires")
  if requires == nil then
    return nil, requires_trouble
  end
  local tests, tests_trouble = names_by_hash(db, "tests")
  if tests == nil then
    return nil, tests_trouble
  end
  local examples, examples_trouble = names_by_hash(db, "examples")
  if examples == nil then
    return nil, examples_trouble
  end
  local declared, inputs_trouble = test_inputs_by_hash(db)
  if declared == nil then
    return nil, inputs_trouble
  end
  local out: mut {Module} = {}
  for _, keyed in ipairs(by_path) do
    local row = keyed.row
    local path, file, kind, origin = keyed.key, row:text(2), row:text(3), row:text(4)
    local source, source_hash, has_return = row:text(5), row:text(6), row:integer(7) == 1
    local inputs = declared[source_hash]
    local misplaced = plans.policy_refusal(kind, inputs)
    if misplaced ~= nil then
      return nil, SourceParse.line(file, misplaced)
    end
    out[#out + 1] = {
      path = path,
      file = file,
      kind = kind,
      source = source,
      source_hash = source_hash,
      requires = requires[source_hash] or {},
      tests = if kind == "test" then tests[source_hash] or {}
        elseif kind == "example" then examples[source_hash] or {}
        else {} end,
      inputs = inputs,
      has_top_level_return = has_return,
      generated = origin == "doctest" or origin == "template",
      key = "",
      graph_key = "",
      lua = "",
      stub = if row:integer(8) == 1 then { text = row:text(9), pruned = row:integer(10) == 1 } else nil end,
    }
  end
  return out, ""
end

--- Returns `modules` ordered so that no module is compiled before a module it imports. Returns nil and an error
--- message if the imports form a cycle.
function plans.ordered(modules: {Module}): {Module}?, string
  local by_path: mut {string:Module} = {}
  for _, m in ipairs(modules) do
    by_path[m.path] = m
  end

  local out: mut {Module} = {}
  local state: mut {string:string} = {}

  local function visit(m: Module): boolean, string
    if state[m.path] == "done" then
      return true, ""
    end
    if state[m.path] == "visiting" then
      return false, "a cycle of imports reaches " .. m.path
    end
    state[m.path] = "visiting"
    for _, name in ipairs(m.requires) do
      local other = by_path[name]
      if other ~= nil then
        local ok, trouble = visit(other)
        if not ok then
          return false, trouble
        end
      end
    end
    state[m.path] = "done"
    out[#out + 1] = m
    return true, ""
  end

  for _, m in ipairs(modules) do
    local ok, trouble = visit(m)
    if not ok then
      return nil, trouble
    end
  end
  return out, ""
end

--- Returns true if `m`'s source both defines tests and has a top-level `return`. LuaTail.with_test_tail appends a
--- generated `return` after the module's compiled Lua, and Lua allows only one `return` as a block's last statement,
--- so the two together are always a parse error. Both facts come from `collect`'s parse of `m.source`; this function
--- reads `m` without re-parsing.
local function collides_with_test_tail(m: Module): boolean
  return #m.tests > 0 and m.has_top_level_return == true
end

--- Returns true if an example module defines `Example.<name>` functions but has no top-level `return`. Unlike a test
--- module, an example module gets no generated tail, because the runner and `cosmic docs` both need its own
--- `return Example` reachable from outside the file. Checking this at compile time avoids failing later when the
--- runner indexes the `true` that `require` returns.
local function missing_example_return(m: Module): boolean
  return #m.tests > 0 and m.has_top_level_return ~= true
end

--- Returns the refusal message for a global declared at `at` (`file:line:column`).
function plans.global_refusal(at: string): string
  return at .. ": a global is not allowed in a cosmic build: it reaches other modules without " ..
    "`require`, which is all a build's cache and its order see; put the value " ..
    "in a module and `require` it"
end

--- Returns a refusal for each global declared in any source in the tree except tl's own, in file order, or nil and an
--- error message if the query fails. A module's compile key holds its kind, its source, what it names of what it
--- requires, and the compiler. A global reaches other modules through none of those: a cached compile could stand
--- after the global's type changed, and what a build accepts would depend on module check order. The declarations
--- come from the parsed rows (internal.build.globals) for every source, including `.d.tl` files and cached compiles,
--- so refusals are made before any module is compiled and do not depend on compile order. Each refusal names its
--- file; a caller may refuse only the modules that declare globals rather than the whole tree.
function plans.global_refusals(db: Database): {plans.GlobalRefusal}?, string
  local rows, trouble = db:rows(
    "SELECT i.file, g.line, g.column FROM inputs i JOIN globals g " ..
      "ON g.source_hash = i.source_hash WHERE i.kind <> 'vendor' " ..
      "ORDER BY i.file, g.line, g.column")
  if rows == nil then
    return nil, tostring(trouble)
  end
  local out: mut {plans.GlobalRefusal} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { file = row:text(1),
      message = plans.global_refusal(row:text(1) .. ":" .. tostring(row:integer(2)) .. ":" .. tostring(row:integer(3))) }
  end
  return out, ""
end

--- Stores the record-field uses (`references`) and stale markers (`stale`) found by a compile under `key`, replacing
--- any earlier rows for `key`. Returns true on success, or false and an error message if a database write fails.
--- Neither this code nor [`internal.build.shared_compiles`]'s `packed` is part of `key`: changing what either stores
--- requires a new table, or earlier rows remain.
function plans.keep_found(db: Database, key: string, references: {SyntaxReceivers.Reference},
                          stale: {Markers.Spot}): boolean, string
  for _, statement in ipairs({ "DELETE FROM typed_refs WHERE key = ?1", "DELETE FROM stale_marks WHERE key = ?1" }) do
    local cleared, clear_why = db:run(statement, { text(key) })
    if not cleared then
      return false, tostring(clear_why)
    end
  end
  for ordinal, spot in ipairs(stale) do
    local kept, keep_why = db:run(
      "INSERT INTO stale_marks (key, ordinal, stage, code, line, count) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      { text(key), { integer = ordinal }, text(spot.stage), text(spot.code), { integer = spot.line },
        { integer = spot.count } })
    if not kept then
      return false, tostring(keep_why)
    end
  end
  for ordinal, entry in ipairs(references) do
    local ok, why = db:run(
      "INSERT INTO typed_refs (key, ordinal, module, member, line) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5)",
      { text(key), { integer = ordinal }, text(entry.module), text(entry.member),
        { integer = entry.line } })
    if not ok then
      return false, tostring(why)
    end
  end
  return true, ""
end

--- Returns an error message if `m` is a test or example module that cannot expose its functions, or nil otherwise.
--- Checked before cache lookup so a cached compile cannot hide the error.
function plans.refusal(m: Module): string?
  if m.kind == "test" and collides_with_test_tail(m) then
    return m.file .. ": a test file may not both " ..
      "define test_* functions and return its own value; remove the " ..
      "top-level return so the generated tail can hand the runner " ..
      "its tests"
  elseif m.kind == "example" and missing_example_return(m) then
    return m.file .. ": an example file " ..
      "must return the table its Example.* functions are declared on " ..
      "(`return Example`), or the runner has nothing to call"
  end
  return nil
end

return plans
