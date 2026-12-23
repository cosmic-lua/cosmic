--- The plans of a derived tree: every module it holds ([`plans.collect`]), in an order where nothing is compiled before what
--- it imports ([`plans.ordered`]), with the key each is compiled and cached under ([`plans.dependency_keys`]), and the
--- refusals that hold before any module is compiled. The importer owns cache lookup, persistence and diagnostic
--- presentation around these operations; [`internal.build.pipeline`] makes the Lua.

local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local type PolicyRules = require("internal.build.policy_rules")
local type SyntaxReceivers = require("internal.build.syntax_receivers")
local AnalysisSchema = require("internal.build.analysis_schema")
local artifact = require("internal.build.artifact")
local bind = require("internal.build.bind")
local BuildCodes = require("internal.build.build_codes")
local CompileReads = require("internal.build.compile_reads")
local ComputesList = require("internal.build.computes_list")
local GraphDigest = require("internal.build.graph_digest")
local Positions = require("internal.build.positions")
local ShapeKey = require("internal.build.shape_key")
local SourceParse = require("internal.build.source_parse")
local standard_text = require("internal.build.standard_text")
local type Markers = require("internal.build.markers")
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
  --- What compiling one module makes.
  record Generated
    lua: string
    bytecode: string
    --- The record-field uses the checker's types resolved.
    references: {SyntaxReceivers.Reference}
    --- A refusal, its contracts' or its stub's, kept for this unjudged run alone.
    refused: boolean
    --- How many reads of a narrowed place and how many typed parameters its Lua checks ([`internal.build.compile_grammar.emit`]):
    --- what a checked compile wrote, 0 for an unchecked one.
    fact_wraps: integer
    parameter_checks: integer
    --- The markers of the module that hold more than their line has ([`internal.build.ceilings`]).
    stale: {Markers.Spot}
  end
  --- A module's key and the graph digest less its own file and compiler.
  record Keys
    key: string
    graph: string
  end
end

local type Keys = plans.Keys
local text = bind.text

--- The number `digits` spell, 0 for none.
local function whole(digits: string?): integer
  return math.tointeger(tonumber(digits)) or 0
end

--- What `test_inputs` holds, by source hash: each [`Test.policy`]
--- declaration, as the [`Test.Needs`] it stands for.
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

--- Every name a table keyed by source hash lists, in order, by hash.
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

--- The names the standard-library module `name` requires, from the
--- `decl_imports` rows of the binary's own database, where
--- [`Store.source`] reads it. Nil and why when that database has no row
--- of it: every database the program runs on carries each module's, a
--- sealed one too (internal/build/test_key.tl's `base_fill` and `closure_fill`, [`Store.seal`]).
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

--- What each Teal source of `db` that is not a declaration reads of the modules it requires, by its hash: from `shapes`,
--- where it is kept, or made from its text and kept there. Nil where the database will not say; each module is then read
--- whole.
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

--- What a key of the tree is a function of: the sources the checker can load, each by the name a `require` writes, the
--- tree's and then the program's embedded standard library. An embedded module is keyed by what the checker reads of it, a
--- stub or a source, and by which: a project compiled against one is never taken for one compiled against the other. The
--- function returned gives nil and "" for a name nothing has, and nil and why for one that cannot be read.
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
      -- A declaration beside its source, which a build refuses ([`internal.build.source_parse`]'s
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
      -- A name of cosmic's that the binary has no module of is unknown, as one of the tree's is: the checker refuses
      -- the `require` at its place (require_unknown), where a trouble here would stop the build with no place.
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

--- What gives the graph key ([`internal.build.module`]'s `graph_key`) of the module of a name: a digest of its line, of
--- which names it requires have a module, and of the graph key of each. So it moves with the name, the kind and the source of any
--- module it reaches and with any edge between two of them; it names no file. Nil and why where a module cannot be read.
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

--- What makes the compile's key of each module of `known`: a digest of its own source, of what it reads of each module it
--- requires ([`internal.build.compile_reads`]), of its file and of the compiler `tool`. A compile reads of a module it
--- requires only what the names it writes lead to, so an edit to another of its functions, or to a body, compiles that
--- module again and not every module above it. Of modules that require one another it reads the whole of each. A test's
--- verdict runs the bodies, so the graph key stays by the sources.
---
--- A module's own compile is keyed by where it stands ([`standing_in`]) as well as its import path. Only this key holds that: a
--- dependency's decides nothing of this compile.
local function compile_keys(resolve: CompileReads.Resolve, tool: string): function(name: string, standing: string): string?, string
  local digest_of = CompileReads.over(resolve)
  return function(name: string, standing: string): string?, string
    local digest, trouble = digest_of(name)
    if digest == nil then return nil, trouble end
    return Hash.hex_sha256(digest .. "\n\0\nfile\n" .. standing .. "\n" .. tool), ""
  end
end

--- What gives where each module of `modules`, those of the tree, stands, as its own compile reads it: its file, since `x.tl`
--- and `x/init.tl` are both `x` and internal.build.syntax_contracts names its exemptions by file; and whether its directory
--- is closed, which another file (the directory's `init.tl`) decides and which frees its exports of a rule
--- ([`SyntaxContracts.is_private`]); and, of a module that says it only computes, which of those it requires do, which
--- their text decides and the check of it reads ([`internal.build.computes`]).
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

--- The [`plans.Keys`] of each of `modules`, by path, under the compiler `tool`. Each source is walked once, whatever
--- requires it.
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

--- Why a build refuses a module of `kind` that declares what
--- its tests read (`inputs`, [`Test.policy`]), or nil when it does not:
--- a declaration holds for the tests of its own module, and a module
--- that is no test's has none. What a module it requires reads, the
--- test declares.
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

--- Every module the derived tree holds ([`internal.build.importer.derive`]), with what
--- its parse found.
function plans.collect(db: Database): {Module}?, string
  local rows, trouble = db:rows(
    "SELECT i.path, i.file, i.kind, i.origin, i.source, i.source_hash, " ..
      "p.has_return, s.source_hash IS NOT NULL, " ..
      -- Only cosmic's own build reads a stub, of a standard-library module.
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

--- The modules in an order where nothing is compiled before what it
--- imports. A cycle is reported rather than looped on.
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

--- Whether `m`'s own source both defines tests of its own and returns
--- its own value at the top level. LuaTail.with_test_tail appends a generated
--- `return` after the module's compiled Lua, and Lua allows only one
--- `return` as a block's last statement, so the two together are always
--- a parse error. Both facts come from `collect`'s one parse of
--- `m.source`; this reads what `m` carries and parses nothing.
local function collides_with_test_tail(m: Module): boolean
  return #m.tests > 0 and m.has_top_level_return == true
end

--- Whether an example module found `Example.<name>` functions but has
--- no top-level `return` to hand any of them back: unlike a test
--- module, an example module gets no generated tail, since its own
--- `return Example` is what the runner and `cosmic docs` both need
--- reachable from outside the file.
--- Caught here, at compile time, rather than left to fail the moment
--- the runner indexes a table that `require` handed back as `true`.
local function missing_example_return(m: Module): boolean
  return #m.tests > 0 and m.has_top_level_return ~= true
end

--- Why a cosmic build refuses a global declared at `at` (`file:line:column`).
function plans.global_refusal(at: string): string
  return at .. ": a global is not allowed in a cosmic build: it reaches other modules by no " ..
    "`require`, which is all a build's cache and its order see -- put the value " ..
    "in a module and `require` it"
end

--- Why the build may not go on: the globals declared by any source the tree holds but tl's own, one refusal each at
--- the declaration, in file order. A module's compile key holds its kind, its source, what it names of what it
--- requires and the compiler, and a global reaches other modules by none of those: a cached compile could stand after the
--- global's type changed, and what a build accepts would depend on the order modules are checked in. The
--- declarations are the rows a parse kept (internal.build.globals) for every source, a `.d.tl` and a compile that stands in a
--- cache included, so the refusal is made before any module is compiled, and does not depend on that order. A
--- caller may refuse the modules that declare them and not the tree, each refusal naming its file.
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

--- The record-field uses and the stale markers one compile found, kept
--- under its key beside the compile itself, replacing whatever an earlier
--- compile under the same key left. The key does not hold this code nor
--- [`internal.build.shared_compiles`]'s `packed`: a change to what either
--- keeps needs a new table, or the rows made before it stand.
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

--- A discovered test or example that cannot hand its functions back.
--- Checked before cache lookup, so a former cached compile cannot hide it.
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
