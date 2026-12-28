--- Derives the parse rows from a syntax tree and writes them where [`internal.build.derivation`] writes a parse's
--- rows. Those rows record:
---
--- - what the source requires
--- - whether it returns a value and under what name
--- - the tests it defines and the policy it declares
--- - the failure messages it catalogs
--- - the symbols it documents
--- - the members of other modules it refers to
--- - the names it binds to a module
--- - its worked examples
--- - the links in its comments
--- - where it declares a global
--- - where it declares a type or a type member
--- - its stub
--- - which lines could ever run
---
--- This is the syntax-tree equivalent of `parse_fresh` in [`internal.build.derivation`] for an already-parsed source.
--- [`internal.build.syntax_analyzer`] and [`internal.build.syntax_link_text`] read the tree, and `derive` in
--- [`internal.build.parse_derive`] calls this module.
local Analyzer = require("internal.build.syntax_analyzer")
local Ast = require("lang.ast")
local Executable = require("internal.build.syntax_executable")
local Globals = require("internal.build.syntax_globals")
local LinkText = require("internal.cosmic.link_text")
local Members = require("internal.build.syntax_members")
local Node = require("lang.syntax_node")
local Places = require("internal.build.syntax_places")
local Scopes = require("lang.scopes")
local SourceParse = require("lang.source_parse")
local Sqlite = require("cosmic.sqlite")
local Stub = require("internal.build.syntax_stub")
local SyntaxLinkText = require("internal.build.syntax_link_text")
local bind = require("internal.build.bind")

local record Derivation
  --- The rows derived from a source's syntax tree.
  record Rows
    requires: {string}
    globals: {Globals.Place}
    --- Locations where the source declares the types and members that other modules refer to. A generated source
    --- (`mapped`) keeps the declarations listed in its `-- line` map, at the mapped line, column 1, and length 0. Its
    --- own lines are not the original file's lines, and the name's column in that file is not known here
    --- ([`internal.build.lsp.source`] finds it).
    places: {Places.Found}
    --- The types it declares and their members, with their types as written ([`internal.build.syntax_members`]).
    members: {Members.Found}
    --- The stub of a source that returns a value, or nil if the source returns nothing (such as a test). Such a
    --- source is not a module that a checker reads in place of anything.
    stub: Stub.Made?
    --- Each place the source text requires a module, one per line, recorded as a reference to the module itself
    --- (`member` ""). A `local schema`, which requires cosmic.sqlite without a written `require`, has no place and is
    --- not included.
    required: {Analyzer.Reference}
    --- The tests, the policy, the catalog, the docs, the examples, the references and the bound names.
    analysis: Analyzer.Analysis
    --- The links in the source's comments. A generated source (`mapped`) keeps no links, because they would refer to
    --- lines the file does not have.
    links: {LinkText.Found}
    --- Which lines could ever run ([`internal.build.syntax_executable.of_chunk`]), as the `executable` table holds them.
    executable: string
  end

  --- Precomputed results from a caller that already analyzed `chunk`: its scopes and
  --- [`internal.build.syntax_analyzer`]'s analysis of `source` (named `file`). Passing this avoids recomputing them
  --- in [`rows_of`].
  record Known
    scoped: Scopes.Scoped
    analysis: Analyzer.Analysis
  end

  --- Returns the rows of `chunk`, the syntax tree of `source` named `file`. Returns nil and an error message if the
  --- source declares a policy the build cannot read. Set `mapped` to true if the source was derived rather than
  --- staged ([`internal.build.derivation`]'s `Fresh`), so its symbols use the lines of the file it was generated from
  --- via `-- line <symbol> <line>` comments. Pass `known` to reuse scopes and analysis already computed for the same
  --- `chunk` and `source`.
  rows_of: function(chunk: Ast.Chunk, source: string, file: string, mapped: boolean, known?: Known): Rows?, string

  --- Writes the rows for `source_hash`, whose syntax tree is `chunk`, as [`internal.build.derivation`] writes them.
  --- `file` names the source in failure messages. If `stub` is given, a source that returns a value uses `stub`
  --- instead of the stub derived from `chunk`. `known` has the same meaning as in [`rows_of`].
  insert: function(db: Sqlite.Handle, source_hash: string, file: string, source: string, chunk: Ast.Chunk,
                   mapped: boolean, stub?: Stub.Made, known?: Known): boolean, string

  --- Writes only the `stubs` row for `source_hash`, whose syntax tree is `chunk`. It does not write the `parsed` row,
  --- so the source is not treated as having the rows that [`insert`] writes. A stub is written only when the source
  --- returns a value at its top level; otherwise no row is written. If the source is inserted whole later, this row
  --- is removed first.
  insert_stub: function(db: Sqlite.Handle, source_hash: string, file: string, chunk: Ast.Chunk): boolean, string
end

local text = bind.text

--- Where a generated source's declarations sit in the file it was generated from, by symbol: its `-- line <symbol>
--- <line>` comments, which [`internal.build.gen_syscalls`] writes. Its own lines say nothing about that file, so a symbol it
--- does not name has no line: 0. Returns nil when `source` names no symbol (a source written by hand, or generated
--- without such a map). The source's own lines then stand.
local function origin_lines(source: string): {string: integer}?
  local lines: mut {string: integer} = {}
  local any = false
  for each in source:gmatch("[^\n]+") do
    local symbol, line = each:match("^%-%- line ([%w_.]+) (%d+)$")
    if symbol ~= nil then
      lines[symbol] = math.tointeger(tonumber(line)) or 0
      any = true
    end
  end
  if not any then
    return nil
  end
  return lines
end

function Derivation.rows_of(chunk: Ast.Chunk, source: string, file: string, mapped: boolean,
                            known?: Derivation.Known): Derivation.Rows?, string
  local scoped: Scopes.Scoped
  local found: Analyzer.Analysis
  if known ~= nil then
    scoped = known.scoped
    found = known.analysis
  else
    scoped = Node.scope(chunk, file)
    local analysed, why = Analyzer.analysis_of(chunk, scoped, source, file)
    if analysed == nil then
      return nil, SourceParse.line(file, why)
    end
    found = analysed
  end
  local lines: {string: integer}? = nil
  if mapped then
    lines = origin_lines(source)
  end
  local analysis = found
  if lines ~= nil then
    local docs: mut {Analyzer.DocEntry} = {}
    for _, entry in ipairs(found.docs) do
      docs[#docs + 1] = { symbol = entry.symbol, source_symbol = entry.source_symbol, exported = entry.exported,
        kind = entry.kind, signature = entry.signature, text = entry.text, line = lines[entry.symbol] or 0 }
    end
    analysis = { tests = found.tests, inputs = found.inputs, has_top_level_return = found.has_top_level_return,
      export = found.export, catalog = found.catalog, docs = docs, examples = found.examples,
      references = found.references, bound = found.bound }
  end
  local stub: Stub.Made? = nil
  if found.has_top_level_return then
    stub = Stub.made(chunk)
  end
  local links: {LinkText.Found} = {}
  if not mapped then
    links = SyntaxLinkText.found(chunk, scoped, source)
  end
  local places: {Places.Found} = {}
  if not mapped then
    places = Places.found(chunk, source)
  elseif lines ~= nil then
    -- A symbol is the dotted path from the module's record ([`sys.Stat.size`]). The map's key is the path below that
    -- record.
    local kept: mut {Places.Found} = {}
    local prefix = found.export .. "."
    for _, place in ipairs(Places.found(chunk)) do
      local key = place.symbol:sub(#prefix + 1)
      local line = lines[key]
      if found.export ~= "" and place.symbol:sub(1, #prefix) == prefix and line ~= nil then
        kept[#kept + 1] = { symbol = place.symbol, kind = place.kind, token = place.token, line = line,
          column = 1, length = 0, plain = false }
      end
    end
    places = kept
  end
  local requires: mut {string} = {}
  local required: mut {Analyzer.Reference} = {}
  local seen: mut {string: boolean} = {}
  for _, site in ipairs(Node.require_sites(chunk, true)) do
    if seen[site.name] == nil then
      seen[site.name] = true
      requires[#requires + 1] = site.name
    end
    local place = site.name .. "\n" .. tostring(site.y)
    if site.y > 0 and seen[place] == nil then
      seen[place] = true
      required[#required + 1] = { module = site.name, member = "", line = site.y }
    end
  end
  return { requires = requires, required = required, globals = Globals.found(chunk), places = places,
    members = Members.found(chunk), stub = stub, analysis = analysis, links = links,
    executable = Executable.joined(Executable.of_chunk(chunk, scoped)) }, ""
end

function Derivation.insert_stub(db: Sqlite.Handle, source_hash: string, file: string,
                                chunk: Ast.Chunk): boolean, string
  for _, stat in ipairs(chunk.body.stats) do
    if stat.kind == "Return" then
      local stub = Stub.made(chunk)
      local ok, why = db:run("INSERT INTO stubs (source_hash, text, pruned) VALUES (?1, ?2, ?3)",
        { text(source_hash), text(stub.text), { integer = if stub.pruned then 1 else 0 end } })
      if not ok then return false, file .. ": " .. tostring(why) end
      return true, ""
    end
  end
  return true, ""
end

--- A row of `test_inputs`: a `field` of the declaration and its `value`.
local record InputRow
  field: string
  value: string
end

--- Inserts the `test_inputs` rows for one parse (see [`internal.build.work`]): its `policy` declaration as the
--- `needs` it stands for, field by field.
local function insert_test_inputs(db: Sqlite.Handle, source_hash: string, declared: Analyzer.Declared?): boolean, string
  local rows: mut {InputRow} = {}
  local function each(field: string, list: {string})
    for _, value in ipairs(list) do
      rows[#rows + 1] = { field = field, value = value }
    end
  end
  if declared ~= nil then
    -- The first row, so a policy that grants nothing still has a row.
    local at = assert(declared.place, "the analyzer places each declaration it reads")
    table.insert(rows, { field = "place", value = table.concat({ at.y, at.x, at.offset, at.length }, " ") })
    each("reads", declared.reads)
    each("runs", declared.runs or {})
    each("host", declared.host)
    each("env", declared.env)
    each("network", declared.network)
    for _, flag in ipairs({ "tool", "lua", "nests", "setid", "noexec", "store", "system", "cpu_features",
        "store_text" }) do
      local set: {string: boolean} = { tool = declared.tool, lua = declared.lua, nests = declared.nests,
        setid = declared.setid == true,
        noexec = declared.noexec, store = declared.store, system = declared.system,
        cpu_features = declared.cpu_features == true, store_text = declared.store_text == true }
      if set[flag] == true then
        rows[#rows + 1] = { field = flag, value = "true" }
      end
    end
    each("caches", declared.caches)
    each("parent", declared.parent or {})
    each("requires", declared.requires)
    if declared.timeout ~= nil then
      local value = tostring(declared.timeout)
      rows[#rows + 1] = { field = "timeout", value = value }
    end
  end
  for ordinal, row in ipairs(rows) do
    local ok, why = db:run(
      "INSERT INTO test_inputs (source_hash, ordinal, field, value) VALUES (?1, ?2, ?3, ?4)",
      { text(source_hash), { integer = ordinal }, text(row.field), text(row.value) })
    if not ok then
      return false, tostring(why)
    end
  end
  return true, ""
end

function Derivation.insert(db: Sqlite.Handle, source_hash: string, file: string, source: string, chunk: Ast.Chunk,
                           mapped: boolean, given?: Stub.Made, known?: Derivation.Known): boolean, string
  local made, trouble = Derivation.rows_of(chunk, source, file, mapped, known)
  if made == nil then
    return false, trouble
  end
  local rows: Derivation.Rows = made
  local found = rows.analysis
  local hash = text(source_hash)
  --- Writes one row, naming the file in a failure.
  local function put(statement: string, cells: {Sqlite.Value}): boolean, string
    local ok, why = db:run(statement, cells)
    if not ok then
      return false, file .. ": " .. tostring(why)
    end
    return true, ""
  end
  local ok, why = put("INSERT INTO parsed (source_hash, has_return, export) VALUES (?1, ?2, ?3)",
    { hash, { integer = if found.has_top_level_return then 1 else 0 end }, text(found.export) })
  if not ok then
    return false, why
  end
  for ordinal, name in ipairs(rows.requires) do
    ok, why = put("INSERT INTO requires (source_hash, ordinal, name) VALUES (?1, ?2, ?3)",
      { hash, { integer = ordinal }, text(name) })
    if not ok then
      return false, why
    end
  end
  for ordinal, name in ipairs(found.tests) do
    ok, why = put("INSERT INTO tests (source_hash, ordinal, name) VALUES (?1, ?2, ?3)",
      { hash, { integer = ordinal }, text(name) })
    if not ok then
      return false, why
    end
  end
  ok, why = insert_test_inputs(db, source_hash, found.inputs)
  if not ok then
    return false, file .. ": " .. why
  end
  for ordinal, entry in ipairs(found.catalog) do
    ok, why = put("INSERT INTO catalog (source_hash, ordinal, symbol, message, line) VALUES (?1, ?2, ?3, ?4, ?5)",
      { hash, { integer = ordinal }, text(entry.symbol), text(entry.message), { integer = entry.line } })
    if not ok then
      return false, why
    end
  end
  for ordinal, entry in ipairs(found.docs) do
    ok, why = put("INSERT INTO docs (source_hash, ordinal, symbol, source_symbol, exported, kind, signature, text, " ..
        "line) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
      { hash, { integer = ordinal }, text(entry.symbol), text(entry.source_symbol),
        { integer = if entry.exported then 1 else 0 end }, text(entry.kind), text(entry.signature), text(entry.text),
        { integer = entry.line } })
    if not ok then
      return false, why
    end
  end
  local count = 0
  for _, entries in ipairs({ found.references, rows.required }) do
    for _, entry in ipairs(entries) do
      count = count + 1
      ok, why = put("INSERT INTO refs (source_hash, ordinal, module, member, line) VALUES (?1, ?2, ?3, ?4, ?5)",
        { hash, { integer = count }, text(entry.module), text(entry.member), { integer = entry.line } })
      if not ok then
        return false, why
      end
    end
  end
  for ordinal, entry in ipairs(found.bound) do
    ok, why = put("INSERT INTO bound (source_hash, ordinal, name, module) VALUES (?1, ?2, ?3, ?4)",
      { hash, { integer = ordinal }, text(entry.name), text(entry.module) })
    if not ok then
      return false, why
    end
  end
  for ordinal, entry in ipairs(rows.links) do
    local link = entry.link
    ok, why = put("INSERT INTO links (source_hash, ordinal, line, column, form, doc, text, target, own, alias) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
      { hash, { integer = ordinal }, { integer = link.line }, { integer = link.column }, text(link.form),
        { integer = if entry.doc then 1 else 0 end }, text(link.text), text(link.target), { integer = if entry.own then 1 else 0 end },
        text(entry.alias) })
    if not ok then
      return false, why
    end
  end
  for ordinal, entry in ipairs(found.examples) do
    ok, why = put("INSERT INTO examples (source_hash, ordinal, name, text, source, line) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
      { hash, { integer = ordinal }, text(entry.name), text(entry.text), text(entry.source),
        { integer = entry.line } })
    if not ok then
      return false, why
    end
  end
  -- Only a declaration file has `globals` rows. The parser refuses a `global` in a program, including a guide
  -- example, at its own line.
  for ordinal, place in ipairs(rows.globals) do
    ok, why = put("INSERT INTO globals (source_hash, ordinal, line, column) VALUES (?1, ?2, ?3, ?4)",
      { hash, { integer = ordinal }, { integer = place.line }, { integer = place.column } })
    if not ok then
      return false, why
    end
  end
  for ordinal, place in ipairs(rows.places) do
    ok, why = put("INSERT INTO places (source_hash, ordinal, symbol, kind, line, column, length, plain) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
      { hash, { integer = ordinal }, text(place.symbol), text(place.kind), { integer = place.line },
        { integer = place.column }, { integer = place.length }, { integer = if place.plain then 1 else 0 end } })
    if not ok then
      return false, why
    end
  end
  for ordinal, member in ipairs(rows.members) do
    ok, why = put("INSERT INTO members (source_hash, ordinal, owner, name, kind, scope, type) " ..
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
      { hash, { integer = ordinal }, text(member.owner), text(member.name), text(member.kind), text(member.scope),
        text(member.type) })
    if not ok then
      return false, why
    end
  end
  -- OR REPLACE: [`internal.build.coverage.syntax_lines.executable_cached`] writes its own row when it finds no row
  -- for a source.
  ok, why = put("INSERT OR REPLACE INTO executable (source_hash, lines) VALUES (?1, ?2)", { hash, text(rows.executable) })
  if not ok then
    return false, why
  end
  local stub = rows.stub
  if stub ~= nil and given ~= nil then
    stub = given
  end
  if stub ~= nil then
    return put("INSERT INTO stubs (source_hash, text, pruned) VALUES (?1, ?2, ?3)",
      { hash, text(stub.text), { integer = if stub.pruned then 1 else 0 end } })
  end
  return true, ""
end

return Derivation
