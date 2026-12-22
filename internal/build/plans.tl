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
local CompileReads = require("internal.build.compile_reads")
local Positions = require("internal.build.positions")
local ShapeKey = require("internal.build.shape_key")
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
    mut key: string
    graph: string
  end

  --- The keys of `modules` made from nothing kept ([`plans.dependency_keys`]
  --- without its memos): what each is a function of, which a test holds the
  --- memos to.
  mut full_keys: function(db: Database, modules: {Module}, tool: string): {string:Keys}?, string
end

local type Keys = plans.Keys
local text = bind.text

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
      one = { line = 0, reads = {}, host = {}, env = {}, network = {},
        tool = false, lua = false, nests = false, noexec = false, store = false,
        system = false, cpu_features = false, caches = {}, requires = {} }
      declared[hash] = one
    end
    if field == "line" then
      one.line = math.tointeger(tonumber(value)) or 0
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

local record Dependency
  kind: string
  source_hash: string
  requires: {string}
  --- What it reads of the modules it requires, and its parts ([`ShapeKey.reads`]), where it is a Teal source of the tree;
  --- else nil, and a module that requires it reads the whole of it.
  reads?: string
end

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

--- One line of the graph a key is a hash of, for the node `dependency` of
--- `slot`: what [`compute_keys`] keys by, its kind and its source.
local function source_line(slot: string, dependency: Dependency): string
  return slot .. "\n" .. dependency.kind .. "\n" .. dependency.source_hash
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

--- What [`compute_keys`] reads of the tree and of the program's embedded
--- standard library, as a graph walk needs it: each source the checker can
--- load, by slot, and how a name is looked up in them.
local record Graph
  dependencies: {string:Dependency}
  resolve: function(string, string): Dependency?, string
end

local function dependency_graph(db: Database, modules: {Module}): Graph?, string
  local requires, requires_trouble = names_by_hash(db, "requires")
  if requires == nil then
    return nil, requires_trouble
  end
  local reads = reads_of(db) or {}
  local dependencies: mut {string:Dependency} = {}
  local rows, rows_trouble = db:rows(
    "SELECT path, kind, source_hash FROM inputs WHERE kind <> 'vendor' " ..
      "ORDER BY path, " .. AnalysisSchema.declaration("kind") .. " DESC")
  if rows == nil then
    return nil, tostring(rows_trouble)
  end
  for _, row in ipairs(rows) do
    if dependencies[row:text(1)] == nil then
      dependencies[row:text(1)] = {
        kind = row:text(2), source_hash = row:text(3),
        requires = requires[row:text(3)] or {},
        reads = if AnalysisSchema.is_declaration(row:text(2)) then nil else reads[row:text(3)] end,
      }
    end
  end
  -- A module's own compile is keyed from the slot "\0" .. its path, which holds the module itself.
  --
  -- TODO: drop this slot and the `loads` edge of [`compute_keys`], which only a module that has both a declaration and a
  -- source could take (the build refuses one, [`internal.build.driver.declared`]), at the next bump of `version` in internal/build/declared_key.tl:
  -- the slot's name is part of every graph key, so removing it moves them all, as that bump does.
  for _, m in ipairs(modules) do
    dependencies["\0" .. m.path] = {
      kind = m.kind, source_hash = m.source_hash, requires = m.requires, reads = reads[m.source_hash],
    }
  end
  --- The node `slot` names, `name` as the source wrote it: in the tree, or
  --- else an embedded module of the program's standard library, which is
  --- keyed by what the checker reads of it, a stub or a source, and by
  --- which: a project compiled against one is never taken for one compiled
  --- against the other. Nil, and why or "" for no node at all.
  local function resolve(slot: string, name: string): Dependency?, string
    local dependency = dependencies[slot]
    if dependency == nil then
      if not LibraryNames.has(name) then
        return nil, ""
      end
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
      dependency = {
        kind = if served.stubbed then "embedded stub" else "embedded" end,
        source_hash = Hash.hex_sha256(served.text),
        requires = embedded_requires,
      }
      dependencies[slot] = dependency
    end
    return dependency, ""
  end
  return { dependencies = dependencies, resolve = resolve }, ""
end

--- The graph key of `name`: a digest of the nodes it reaches, each as [`source_line`] says, and their edges.
--- Hash the reachable graph as a sorted set rather than recursively
--- hashing one node into another. Declarations can legally refer to each
--- other, and a set closes over those cycles without making traversal
--- order part of the key.
--- The key ([`internal.build.positions`]' `graph_key`) is the import graph's by name and content, and names no file.
local function graph_of(known: Graph, name: string): string?, string
  local dependencies, resolve = known.dependencies, known.resolve
  local seen: mut {string:boolean} = {}
  local graph: mut {string} = {}
  local function visit(slot: string, display: string): boolean, string
    if seen[slot] == true then
      return true, ""
    end
    local dependency, resolve_trouble = resolve(slot, display)
    if dependency == nil then
      if resolve_trouble ~= "" then return false, resolve_trouble end
      return true, ""
    end
    seen[slot] = true
    table.insert(graph, source_line(slot, dependency))
    for _, required in ipairs(dependency.requires) do
      local child, child_trouble = resolve(required, required)
      if child == nil and child_trouble ~= "" then
        return false, child_trouble
      end
      if child ~= nil then
        graph[#graph + 1] = slot .. "\nrequires\n" .. required
        local ok, trouble = visit(required, required)
        if not ok then
          return false, trouble
        end
        if AnalysisSchema.is_declaration(child.kind) and dependencies["\0" .. required] ~= nil then
          graph[#graph + 1] = slot .. "\nloads\n" .. required
          ok, trouble = visit("\0" .. required, required)
          if not ok then
            return false, trouble
          end
        end
      end
    end
    return true, ""
  end
  local ok, trouble = visit("\0" .. name, name)
  if not ok then
    return nil, trouble
  end
  table.sort(graph)
  return Hash.hex_sha256(table.concat(graph, "\n\0\n")), ""
end

--- What makes the compile's key of each module of `known`: a digest of its own source, of what it reads of each module it
--- requires ([`internal.build.compile_reads`]), of its file and of the compiler `tool`. A compile reads of a module it
--- requires only what the names it writes lead to, so an edit to another of its functions, or to a body, compiles that
--- module again and not every module above it. Of modules that require one another it reads the whole of each. A test's
--- verdict runs the bodies, so the graph key stays by the sources.
---
--- A module's own compile is keyed by where it stands ([`standing_in`]) as well as its import path. Only this key holds that: a
--- dependency's decides nothing of this compile.
local function compile_keys(known: Graph, tool: string): function(name: string, standing: string): string?, string
  local digest_of = CompileReads.over(function(slot: string, name: string): CompileReads.Source?, string
    local dependency, trouble = known.resolve(slot, name)
    if dependency == nil then return nil, trouble end
    return { line = source_line(slot, dependency), requires = dependency.requires, reads = dependency.reads or "" }, ""
  end)
  return function(name: string, standing: string): string?, string
    local digest, trouble = digest_of("\0" .. name, name)
    if digest == nil then return nil, trouble end
    return Hash.hex_sha256(digest .. "\n\0\nfile\n" .. standing .. "\n" .. tool), ""
  end
end

--- What gives where each module of `modules`, those of the tree, stands, as its own compile reads it: its file, since `x.tl`
--- and `x/init.tl` are both `x` and internal.build.syntax_contracts names its exemptions by file; and whether its directory
--- is closed, which another file (the directory's `init.tl`) decides and which frees its exports of a rule
--- ([`SyntaxContracts.is_private`]).
local function standing_in(modules: {Module}): function(m: Module): string
  local files: mut {string} = {}
  for _, m in ipairs(modules) do
    files[#files + 1] = m.file
  end
  local entries = Positions.entries(files)
  return function(m: Module): string
    return m.file .. "\n" .. (if Positions.closed(m.file, entries) then "closed" else "open" end)
  end
end

--- The identity of every source the checker can load from this tree.
--- An embedded standard-library
--- module is content-addressed by what the checker reads of it when a
--- project imports it ([`standard_text`]). Each module's
--- [`Keys`], by path.
local function compute_keys(db: Database, modules: {Module},
                            tool: string): {string:Keys}?, string
  local graph, trouble = dependency_graph(db, modules)
  if graph == nil then
    return nil, trouble
  end
  local key_of = compile_keys(graph, tool)
  local standing_of = standing_in(modules)
  local out: mut {string:Keys} = {}
  for _, m in ipairs(modules) do
    local digest, digest_trouble = graph_of(graph, m.path)
    if digest == nil then
      return nil, digest_trouble
    end
    local key, key_trouble = key_of(m.path, standing_of(m))
    if key == nil then
      return nil, key_trouble
    end
    out[m.path] = { key = key, graph = digest }
  end
  return out, ""
end

--- What one node of the graph adds to the digest of every module that reaches
--- it: its own lines -- its kind and source, and an edge to each node it
--- requires that there is one of (`requires`, and `loads` where a
--- declaration's implementation is loaded beside it) -- sorted and joined as
--- [`graph_of`] joins them, with their digest, and the nodes it leads to.
local record Fragment
  text: string
  --- Of `text` and `staged`.
  digest: string
  children: {string}
  --- The modules there are that a stage of a template of the source names ([`ShapeKey.reads`]): its compile reads them,
  --- required or not, and no graph holds that it does.
  staged: {string}
end

--- `a < b` over bytes, which orders strings as `table.sort` does with none.
local function by_bytes(a: string, b: string): boolean
  return a < b
end

--- `list` sorted by bytes, as a list of its own.
local function sorted(list: {string}): {string}
  local out: mut {string} = {}
  for _, one in ipairs(list) do
    out[#out + 1] = one
  end
  table.sort(out, by_bytes)
  return out
end

--- The [`Fragment`] of each slot of `known`, as [`graph_of`] walks them, made when first asked for and
--- kept. Nil and why where a name cannot be resolved, "" for no node.
local function fragments_in(known: Graph):
    function(string): Fragment?, string
  local made: mut {string:Fragment} = {}
  return function(slot: string): Fragment?, string
    local kept = made[slot]
    if kept ~= nil then return kept, "" end
    -- `visit`'s display name: the slot less the mark of an implementation.
    local display = slot
    if slot:sub(1, 1) == "\0" then display = slot:sub(2) end
    local dependency, resolve_trouble = known.resolve(slot, display)
    if dependency == nil then return nil, resolve_trouble end
    local lines: mut {string} = { source_line(slot, dependency) }
    local children: mut {string} = {}
    for _, required in ipairs(dependency.requires) do
      local child, child_trouble = known.resolve(required, required)
      if child == nil and child_trouble ~= "" then return nil, child_trouble end
      if child ~= nil then
        lines[#lines + 1] = slot .. "\nrequires\n" .. required
        children[#children + 1] = required
        if AnalysisSchema.is_declaration(child.kind) and known.dependencies["\0" .. required] ~= nil then
          lines[#lines + 1] = slot .. "\nloads\n" .. required
          children[#children + 1] = "\0" .. required
        end
      end
    end
    local staged: mut {string} = {}
    for name in (("\n" .. (dependency.reads or "")):match("\ns\t([^\n]*)") or ""):gmatch("[^\t]+") do
      local child, child_trouble = known.resolve(name, name)
      if child == nil and child_trouble ~= "" then return nil, child_trouble end
      if child ~= nil then staged[#staged + 1] = name end
    end
    local text_of = table.concat(sorted(lines), "\n\0\n")
    local read = if #staged > 0 then text_of .. "\n\0\nstaged\n" .. table.concat(staged, "\n") else text_of end
    local fragment: Fragment = { text = text_of, digest = Hash.hex_sha256(read), children = children, staged = staged }
    made[slot] = fragment
    return fragment, ""
  end
end

--- What a module's compile was keyed by the last time [`fast_keys`] made
--- it, and under which compiler.
local record KeptKeys
  --- Where it stood ([`standing_in`]), in the column `file`.
  standing: string
  key: string
  graph: string
end

--- What the last [`fast_keys`] kept under `tool`: each module's keys by path
--- and each node's fragment digest by slot, or nil where it kept none. Both
--- are written together and replaced together, in one transaction.
local function kept_graph(db: Database, tool: string): {string:KeptKeys}?, {string:string}?
  local modules, _ = db:rows(
    "SELECT path, file, key, graph FROM key_memo WHERE tool = ?1", { text(tool) })
  local slots, _ = db:rows(
    "SELECT slot, digest FROM key_frags WHERE tool = ?1", { text(tool) })
  if modules == nil or slots == nil or #modules == 0 or #slots == 0 then return nil, nil end
  local keys: mut {string:KeptKeys} = {}
  for _, row in ipairs(modules) do
    keys[row:text(1)] = { standing = row:text(2), key = row:text(3), graph = row:text(4) }
  end
  local digests: mut {string:string} = {}
  for _, row in ipairs(slots) do
    digests[row:text(1)] = row:text(2)
  end
  return keys, digests
end

--- Replaces what [`kept_graph`] returns with `out` and `fragments`, under
--- `tool`. A failure costs only the next run's compute.
local function keep_graph(db: Database, tool: string, modules: {Module}, out: {string:Keys},
                          fragments: {string:Fragment})
  local cleared, _ = db:exec("DELETE FROM key_memo; DELETE FROM key_frags")
  if not cleared then return end
  local put_module, _ = db:prepare(
    "INSERT INTO key_memo (path, tool, file, key, graph) VALUES (?1, ?2, ?3, ?4, ?5)")
  local put_slot, _ = db:prepare("INSERT INTO key_frags (slot, tool, digest) VALUES (?1, ?2, ?3)")
  local standing_of = standing_in(modules)
  if put_module == nil or put_slot == nil then
    if put_module ~= nil then put_module:close() end
    if put_slot ~= nil then put_slot:close() end
    return
  end
  local module_put: Sqlite.Statement = put_module
  local slot_put: Sqlite.Statement = put_slot
  for _, m in ipairs(modules) do
    local one = out[m.path]
    if one == nil then break end
    local done, _ = module_put:run({ m.path, tool, standing_of(m), one.key, one.graph })
    if not done then break end
  end
  for slot, fragment in pairs(fragments) do
    local done, _ = slot_put:run({ slot, tool, fragment.digest })
    if not done then break end
  end
  module_put:close()
  slot_put:close()
end

--- The keys [`compute_keys`] makes, from what changed since the last
--- ones this made under `tool` rather than every module's whole graph: each
--- node's [`Fragment`] is made once, a module's graph is its reachable
--- nodes' fragments in the order of their slots, and a module that
--- reaches no node whose fragment differs from the kept one, and has the
--- same standing, keeps the keys it had. That is the same as making them: the
--- lines of the nodes a module reaches are the whole of what its key is a
--- function of (its standing and `tool` beside), and a node it no longer reaches
--- is one an edge of a node it does reach has dropped, whose fragment names
--- that edge. The lines sort as their fragments do because a slot's lines
--- all start with it and a newline, which sorts below every byte a name
--- has, so that one slot that begins another has its lines first. The modules that a
--- template names are read too, and are in a fragment's `digest` alone.
---
--- Nil, to be made by [`compute_keys`], where a name has a byte
--- that does not hold to that, or the tree cannot be read as it reads it,
--- which it then says in its own words.
local function fast_keys(db: Database, modules: {Module}, tool: string): {string:Keys}?
  local graph, _ = dependency_graph(db, modules)
  if graph == nil then return nil end
  local fragment_of = fragments_in(graph)
  local made: mut {string:Fragment} = {}
  local pending: mut {string} = {}
  for _, m in ipairs(modules) do
    pending[#pending + 1] = "\0" .. m.path
  end
  local head = 1
  while head <= #pending do
    local slot = pending[head]
    head = head + 1
    if slot ~= nil and made[slot] == nil then
      local fragment, _ = fragment_of(slot)
      if fragment == nil then return nil end
      made[slot] = fragment
      for _, list in ipairs({ fragment.children, fragment.staged }) do
        for _, child in ipairs(list) do
          if made[child] == nil then pending[#pending + 1] = child end
        end
      end
    end
  end
  -- A name with a byte below a newline after its first is not one the order of the slots holds for.
  local slots: mut {string} = {}
  for slot, _ in pairs(made) do
    if slot:find("[\0-\10]", 2) ~= nil then return nil end
    slots[#slots + 1] = slot
  end
  local ordered = sorted(slots)

  local kept, digests = kept_graph(db, tool)
  -- The nodes that differ from the kept ones, and each that reaches one.
  local affected: mut {string:boolean} = {}
  if kept ~= nil and digests ~= nil then
    local leading: mut {string:mut {string}} = {}
    local queue: mut {string} = {}
    for slot, fragment in pairs(made) do
      for _, children in ipairs({ fragment.children, fragment.staged }) do
        for _, child in ipairs(children) do
          local list = leading[child] or {}
          leading[child] = list
          list[#list + 1] = slot
        end
      end
      if digests[slot] ~= fragment.digest then
        affected[slot] = true
        queue[#queue + 1] = slot
      end
    end
    local front = 1
    while front <= #queue do
      local slot = queue[front]
      front = front + 1
      if slot ~= nil then
        for _, parent in ipairs(leading[slot] or {}) do
          if affected[parent] ~= true then
            affected[parent] = true
            queue[#queue + 1] = parent
          end
        end
      end
    end
  end

  local key_of = compile_keys(graph, tool)
  local standing_of = standing_in(modules)
  local out: mut {string:Keys} = {}
  local made_any = kept == nil
  for _, m in ipairs(modules) do
    local root = "\0" .. m.path
    local standing = standing_of(m)
    local before: KeptKeys? = nil
    if kept ~= nil then before = kept[m.path] end
    if before ~= nil and affected[root] ~= true and before.standing == standing then
      out[m.path] = { key = before.key, graph = before.graph }
    else
      made_any = true
      local seen: mut {string:boolean} = {}
      local stack: mut {string} = { root }
      local top = 1
      while top <= #stack do
        local slot = stack[top]
        top = top + 1
        if slot ~= nil and seen[slot] ~= true then
          seen[slot] = true
          local fragment = made[slot]
          if fragment ~= nil then
            for _, child in ipairs(fragment.children) do
              if seen[child] ~= true then stack[#stack + 1] = child end
            end
          end
        end
      end
      local texts: mut {string} = {}
      for _, slot in ipairs(ordered) do
        local fragment = made[slot]
        if seen[slot] == true and fragment ~= nil then
          texts[#texts + 1] = fragment.text
        end
      end
      local key, _ = key_of(m.path, standing)
      if key == nil then return nil end
      out[m.path] = { key = key, graph = Hash.hex_sha256(table.concat(texts, "\n\0\n")) }
    end
  end
  if made_any or digests == nil then keep_graph(db, tool, modules, out, made) end
  return out
end

--- Everything [`compute_keys`] reads, as one digest: the compiler's
--- `tool`, every `inputs` row but the compiler's (a module's kind,
--- path and source hash decide the graph it is in), every `requires`
--- row (what each source hash imports), and each module's own path,
--- file, kind and source hash. Nil where the database will not say.
local function keys_fingerprint(db: Database, modules: {Module}, tool: string): string?
  local rows, _ = db:rows(
    "SELECT coalesce((SELECT lower(hex(sha256(group_concat(path || char(1) || kind || char(1) || " ..
      "source_hash, char(10) ORDER BY path, kind, source_hash)))) FROM inputs WHERE kind <> 'vendor'), ''), " ..
      "coalesce((SELECT lower(hex(sha256(group_concat(source_hash || char(1) || ordinal || char(1) || " ..
      "name, char(10) ORDER BY source_hash, ordinal, name)))) FROM requires), '')")
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  local parts: mut {string} = { "keys-memo-1", tool, row:text(1), row:text(2) }
  for _, m in ipairs(modules) do
    parts[#parts + 1] = m.path .. "\1" .. m.file .. "\1" .. m.kind .. "\1" .. m.source_hash
  end
  return Hash.hex_sha256(table.concat(parts, "\0"))
end

--- How many fingerprints' keys `keys_memo` holds: a build that
--- alternates between tools (a run with run-time checks, a boot) keeps
--- the keys of each.
local kept_fingerprints <const> = 4

--- The keys `keys_memo` holds under `fingerprint`, one line a module
--- (path, key, graph, tab-separated), where they name exactly `modules`.
local function remembered_keys(db: Database, fingerprint: string,
                               modules: {Module}): {string:Keys}?
  local rows, _ = db:rows("SELECT body FROM keys_memo WHERE fp = ?1", { text(fingerprint) })
  if rows == nil then return nil end
  local row = rows[1]
  if row == nil then return nil end
  local out: mut {string:Keys} = {}
  local count = 0
  for path, key, graph in row:text(1):gmatch("([^\t\n]+)\t([^\t\n]+)\t([^\t\n]+)\n") do
    out[path] = { key = key, graph = graph }
    count = count + 1
  end
  if count ~= #modules then return nil end
  for _, m in ipairs(modules) do
    if out[m.path] == nil then return nil end
  end
  return out
end

--- Keeps `keys` under `fingerprint`, and drops all but the newest
--- `kept_fingerprints`. A failure costs only the next run's compute.
local function keep_keys(db: Database, fingerprint: string, modules: {Module},
                         keys: {string:Keys})
  local lines: mut {string} = {}
  for _, m in ipairs(modules) do
    local one = keys[m.path]
    if one == nil then return end
    lines[#lines + 1] = m.path .. "\t" .. one.key .. "\t" .. one.graph .. "\n"
  end
  local kept, _ = db:run("INSERT OR REPLACE INTO keys_memo (fp, body) VALUES (?1, ?2)",
    { text(fingerprint), text(table.concat(lines)) })
  if not kept then return end
  local _, _ = db:run("DELETE FROM keys_memo WHERE id <= (SELECT max(id) FROM keys_memo) - ?1",
    { { integer = kept_fingerprints } })
end

--- [`compute_keys`], or what it computed before for these same inputs:
--- the digest of a module's whole import graph is some 0.3 s for a tree
--- of a thousand modules, and a run where nothing changed asks it again.
--- The memo is `keys_memo` of the working database, keyed by
--- [`keys_fingerprint`], which holds everything the computation reads.
function plans.dependency_keys(db: Database, modules: {Module},
                               tool: string): {string:Keys}?, string
  local fingerprint = keys_fingerprint(db, modules, tool)
  if fingerprint ~= nil then
    local kept = remembered_keys(db, fingerprint, modules)
    if kept ~= nil then return kept, "" end
  end
  local keys: {string:Keys}
  local fast = fast_keys(db, modules, tool)
  if fast ~= nil then
    keys = fast
  else
    local full, trouble = compute_keys(db, modules, tool)
    if full == nil then return nil, trouble end
    keys = full
  end
  if fingerprint ~= nil then keep_keys(db, fingerprint, modules, keys) end
  return keys, ""
end

plans.full_keys = compute_keys

--- Why a build refuses the module `file` of `kind` that declares what
--- its tests read (`inputs`, [`Test.policy`]), or nil when it does not:
--- a declaration holds for the tests of its own module, and a module
--- that is no test's has none. What a module it requires reads, the
--- test declares.
function plans.policy_refusal(file: string, kind: string,
                              inputs: PolicyRules.Declared?): string?
  if inputs == nil or kind == "test" or kind == "example" then
    return nil
  end
  return file .. ":" .. tostring(inputs.line) .. ": test.policy: only a test or example " ..
    "module declares what its tests read; call it in each test module that " ..
    "requires this one"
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
    local misplaced = plans.policy_refusal(file, kind, inputs)
    if misplaced ~= nil then
      return nil, misplaced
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
