--- Writing a compiled tree out as the shipped database.
---
--- `cosmic.db` is a projection of the working database: a fresh schema
--- attached in memory and filled in one transaction by queries over rows
--- the build already holds, then written by `VACUUM INTO`, so a second
--- build of the same tree is byte-identical. The rows are this run's plan
--- joined to the inputs and compiles it names, the declarations a checker
--- needs to build a tree against this one, the time zones the
--- working database holds (cosmic's own tree's only) and a project's static
--- assets.
---
--- The store of a test module's import closure a sandboxed worker is
--- given in the projection's place is derived from the projection by
--- [`internal.build.closure_store`], apart from this module, so an edit here that
--- leaves every store's bytes alone moves no store's address.

local AnalysisSchema = require("internal.build.analysis_schema")
local build_paths = require("internal.build.paths")
local CheckerDeclarations = require("internal.build.checker_declarations")
local clock = require("internal.build.clock")
local Doctest = require("internal.build.doctest")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Mime = require("cosmic.mime")
local Sqlite = require("cosmic.sqlite")
local Failure = require("cosmic.failure")
local Store = require("cosmic.store")
local identity = require("internal.build.identity")
local type importer = require("internal.build.importer")
local bom = require("internal.build.bom")
local LeftRows = require("internal.build.left_rows")
local link_index = require("internal.build.link_index")
local onecrl = require("internal.build.onecrl")
local roots = require("internal.build.roots")
local schema = require("internal.build.schema")
local positions = require("internal.build.positions")
local symbols = require("internal.cosmic.symbols")
local work = require("internal.build.work")
local bind = require("internal.build.bind")
local rebuild_lock = require("internal.build.rebuild_lock")
local run_inputs = require("internal.build.run_inputs")
local LibraryNames = require("internal.cosmic.library_names")

local record writer
  --- What a write signed ([`writer.signed`]).
  record Signed
    --- The projection's signature (`meta`'s `projected`), "" where the write ended with none.
    signature: string
    --- The digest of the links it signed ([`link_index.pending`]).
    links: string
    --- The digest of the working rows it was made from ([`run_inputs.digest`]), taken before its transaction ended;
    --- "" where there is none.
    rows: string
  end

  --- The row of `meta` a lean write ([`writer.write_result`]'s `lean`) adds to its projection, and the tool carries:
  --- a tool that holds it holds none of what a reader asks for, and builds itself again before it answers one
  --- ([`internal.build.reboot`]), or prints help alone where it cannot.
  lean_key: string
  --- The row of `meta` that marks what was written of a part of the tree ([`importer.Result`]'s `apart`), with how many
  --- modules it lacks. No tool carries it: one is written from every module it carries.
  part_key: string
end

writer.lean_key = "lean"
writer.part_key = "part"

local text = bind.text
local blob = bind.blob

--- `yes` where `flag` holds, else `no`.
local function choose(flag: boolean, yes: string, no: string): string
  if flag then
    return yes
  end
  return no
end

--- The signature recorded inside the projection at `path`, or `""` when
--- there is none to trust: no file there, a file that is not a database,
--- or a database with no `projected` row. It is read from the file
--- itself, not from a record kept elsewhere, so a file that drifted from
--- that record is never mistaken for what it describes.
local function projected_signature(path: string, key?: string): string
  local handle, _ = Sqlite.open(path)
  if handle == nil then
    return ""
  end
  -- A file another tool wrote may hold its signature as a value of any type.
  local row, _ = handle:one("SELECT value FROM meta WHERE key = ?1", { text(key or "projected") })
  local _, _ = handle:close()
  if row == nil then
    return ""
  end
  return row:as_text(1) or ""
end

--- What names the core whose `deflate` made a row of `deflated`: its image
--- ([`internal.build.identity`]'s `image_hash`), which holds its compressor, so a
--- core whose compressor moved never serves another's bytes.
local deflating_core <const> =
  "coalesce((SELECT lower(hex(value)) FROM meta WHERE key = 'image_hash'), '')"

--- Fills `deflated` with the compressed text of each source a projection
--- carries that it does not yet hold, and drops what no input names, or
--- another core compressed. A source is named by its SHA-256, so a row
--- is never stale: an edited file is another source and is compressed
--- once, where a projection used to compress all of them, some 0.6 s of
--- every write for cosmic's own tree.
local fill_deflated <const> =
  "INSERT OR IGNORE INTO deflated (source_hash, core, data) " ..
  "SELECT i.source_hash, " .. deflating_core .. ", deflate(i.source) FROM inputs i " ..
  "WHERE (" .. AnalysisSchema.declaration("i.kind") .. " OR i.path IN (SELECT path FROM plan)) AND NOT EXISTS " ..
  "(SELECT 1 FROM deflated d WHERE d.source_hash = i.source_hash AND d.core = " ..
  deflating_core .. ") GROUP BY i.source_hash"

local prune_deflated <const> =
  "DELETE FROM deflated WHERE core <> " .. deflating_core ..
  " OR source_hash NOT IN (SELECT source_hash FROM inputs)"

--- Fills `kept_bytecode` with the chunk of each compile the plan names that
--- it does not yet hold, as `string.dump` wrote it, and drops what no plan
--- key names. A projection's modules take their bytecode from it by key: a
--- search of `compiled` by key reads each row it compares whole, the Lua
--- among it. The compile key names the bytecode, so a row is never stale.
--- `skipping` leaves out the modules a base supplies
--- ([`insert_modules_reusing`]).
local function fill_kept_bytecode(skipping: boolean): string
  local unreused = ""
  if skipping then
    unreused = " WHERE p.path NOT IN (SELECT path FROM temp.reused)"
  end
  return "INSERT OR IGNORE INTO kept_bytecode (key, data) " ..
    "SELECT c.key, c.bytecode FROM compiled c " ..
    "WHERE c.key IN (SELECT p.key FROM plan p" .. unreused .. ") " ..
    "AND NOT EXISTS (SELECT 1 FROM kept_bytecode b WHERE b.key = c.key)"
end

local prune_kept_bytecode <const> =
  "DELETE FROM kept_bytecode WHERE key NOT IN (SELECT key FROM plan)"

--- The shipped modules: this run's plan joined to the inputs it named
--- of non-declaration kind and the compiles it found or made, with
--- a test or example module's own names alongside.
local insert_modules =
  "INSERT INTO out.modules (path, file, kind, source_hash, key, source, " ..
  "bytecode, tests) " ..
  "SELECT i.path, i.file, i.kind, CAST(i.source_hash AS BLOB), " ..
  "CAST(p.key AS BLOB), d.data, b.data, " ..
  "CASE WHEN i.kind = 'test' THEN coalesce((SELECT group_concat(name, " ..
  "char(10) ORDER BY ordinal) FROM tests t " ..
  "WHERE t.source_hash = i.source_hash), '') " ..
  "WHEN i.kind = 'example' THEN coalesce((SELECT group_concat(name, " ..
  "char(10) ORDER BY ordinal) FROM examples e " ..
  "WHERE e.source_hash = i.source_hash), '') ELSE '' END " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN deflated d ON d.source_hash = i.source_hash AND d.core = " .. deflating_core .. " " ..
  "JOIN kept_bytecode b ON b.key = p.key " ..
  "ORDER BY p.path"

--- The import edges of shipped modules: what each planned module
--- requires, kept where the name is itself a planned module. A project
--- keeps its edges to the standard library too, whose modules only the
--- binary holds, so that a closure ([`Store.closure`]) from a project's
--- module reaches what it requires there; only a public `cosmic.*`
--- name, as a project's module may require no other.
local function insert_imports(own: boolean): string
  local library = if own then "" else
    " OR r.name GLOB 'cosmic.*'" end
  return "INSERT OR IGNORE INTO out.imports (path, requires) " ..
    "SELECT p.path, r.name FROM plan p " ..
    "JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
    "JOIN requires r ON r.source_hash = i.source_hash " ..
    "WHERE (r.name IN (SELECT path FROM plan)" .. library .. ") ORDER BY p.path, r.ordinal"
end

--- Every edge of the source the checker reads for a planned module or a
--- declaration ([`internal.build.schema`]'s `decl_imports`), so the edges include
--- those to names the plan does not hold. Each path also has the row with the
--- empty name, so that a path with no edge is told from one the table
--- knows nothing of.
local insert_decl_imports =
  "INSERT OR IGNORE INTO out.decl_imports (path, requires) " ..
  "SELECT m.path, '' FROM (SELECT path FROM plan UNION SELECT path " ..
  "FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "UNION ALL " ..
  "SELECT m.path, r.name FROM (SELECT path FROM plan UNION SELECT path " ..
  "FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN requires r ON r.source_hash = i.source_hash " ..
  "ORDER BY 1, 2"

--- The names each planned module and each declaration binds to a
--- module ([`internal.build.syntax_analyzer`]'s `Bound`), kept whatever the module they
--- name: a project's binds the standard library's.
local insert_bound =
  "INSERT OR IGNORE INTO out.bound (path, name, requires) " ..
  "SELECT m.path, b.name, b.module " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs " ..
  "WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN bound b ON b.source_hash = i.source_hash ORDER BY m.path, b.name"

--- The documented symbols ([`internal.build.syntax_analyzer`]'s `DocEntry`) found while parsing
--- each planned module and each declaration ([`cosmic.sys`]'s only source
--- is the C header it is generated from), in module order and then
--- source order. Which of them a reader sees is [`cosmic.doc`]'s to
--- decide: it shows a project only the public standard library.
--- `id` is left for SQLite to assign in that order, so it is the same on
--- every build of the same tree.
local insert_docs =
  "INSERT INTO out.docs (module, symbol, source_symbol, exported, kind, " ..
  "signature, text, file, line) " ..
  "SELECT m.path, d.symbol, d.source_symbol, d.exported, d.kind, " ..
  "d.signature, d.text, i.file, d.line " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs " ..
  "WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN docs d ON d.source_hash = i.source_hash ORDER BY m.path, d.ordinal"

--- The guide's own line of each line of the module made of a guide ([`internal.build.doctest`]) that has one, and the
--- template's last line for the line past it where the module made of a template ends, by the module: a use is listed under
--- the guide's or the template's file, so at a line of it. [`fill_doc_lines`] fills it for a write.
local make_doc_lines <const> = {
  "DROP TABLE IF EXISTS temp.doc_lines",
  "CREATE TEMP TABLE doc_lines (path TEXT NOT NULL, line INTEGER NOT NULL, doc INTEGER NOT NULL, " ..
    "PRIMARY KEY (path, line)) WITHOUT ROWID",
}

--- The line of the use `r` of the module `p` in its file `i`, given [`to_doc_line`].
local used_line <const> = "coalesce(l.doc, r.line)"

--- The join that finds the line of the use `r` in the guide or the template.
local to_doc_line <const> = "LEFT JOIN temp.doc_lines l ON l.path = p.path AND l.line = r.line"

--- Whether the use is in the file at all: one that the helpers of a guide's module make is in no line of the guide.
local in_the_file <const> = "(i.origin <> 'doctest' OR l.doc IS NOT NULL)"

--- The uses ([`internal.build.syntax_analyzer`]'s `Reference`) found: each
--- `alias.member` resolved against the module the alias names, as the
--- canonical member path. Targets need not be in this build plan: bundled and
--- external definitions are selected from the effective database view later.
local insert_uses =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, " ..
  "from_file, line) " ..
  "SELECT r.module, r.member, p.path, i.file, " .. used_line .. " " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN refs r ON r.source_hash = i.source_hash " .. to_doc_line .. " " ..
  "WHERE " .. in_the_file .. " ORDER BY r.module, r.member, p.path, r.line"

--- The places a declaration requires a module: uses with no symbol. A declaration's other uses are of types, which
--- [`insert_uses`] leaves out.
local insert_declared_requires <const> =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, from_file, line) " ..
  "SELECT r.module, r.member, i.path, i.file, r.line " ..
  "FROM inputs i JOIN refs r ON r.source_hash = i.source_hash AND r.member = '' " ..
  "WHERE " .. AnalysisSchema.declaration("i.kind") .. " ORDER BY r.module, i.path, r.line"

--- The record-field uses build.receivers found while each planned
--- module was compiled, kept under the compile's key: `w:add_file(...)`
--- on a [`Zip.Writer`] is a use of `Writer.add_file` in [`cosmic.zip`].
local insert_typed_uses =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, " ..
  "from_file, line) " ..
  "SELECT r.module, r.member, p.path, i.file, " .. used_line .. " " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN typed_refs r ON r.key = p.key " .. to_doc_line .. " " ..
  "WHERE " .. in_the_file .. " ORDER BY r.module, r.member, p.path, r.line"

--- The worked examples ([`internal.build.syntax_analyzer`]'s `ExampleEntry`) found: a
--- `<module>_example.tl`'s own `function Example.<name>()`, shipped
--- against the module its file name pairs with. That is a planned module
--- or a declaration (as [`cosmic.sys`] is), never a test or another
--- example.
---
--- The file name less `_example` pairs with the longest such module it
--- equals or starts with followed by `_`, so a module's examples can be
--- split by topic: `cosmic/json_yaml_example.tl` pairs with `cosmic.json`
--- beside [`cosmic/json_example.tl`] (or with `cosmic.json_yaml`, were
--- there one), and `cosmic/jsonx_example.tl` with neither.
---
--- Nothing here decides which symbol an example is for. [`cosmic.doc`]
--- decides at read time, by matching an example's text and source
--- against a symbol's name through `examples_fts`: an example calls the
--- real function it demonstrates, so the symbol's name is already in its
--- code. `<name>` is therefore free, and two topics' files may each use
--- one; `OR IGNORE` guards `examples`'s `UNIQUE (file, name)` against a
--- literal duplicate declaration. `k` and `c` are materialized once,
--- since `inputs` is an unindexed view that each example's lookup would
--- scan again.
local insert_examples =
  "WITH k AS MATERIALIZED (SELECT path, kind, file, source_hash FROM inputs " ..
  "WHERE path IN (SELECT path FROM plan) OR " .. AnalysisSchema.declaration("kind") .. "), " ..
  "c(path) AS MATERIALIZED (SELECT DISTINCT path FROM k " ..
  "WHERE kind NOT IN ('test', 'example')) " ..
  "INSERT OR IGNORE INTO out.examples (module, name, text, file, line, " ..
  "source) " ..
  "SELECT x.module, e.name, e.text, x.file, e.line, e.source " ..
  "FROM (SELECT s.file, s.source_hash, " ..
  "(SELECT c.path FROM c WHERE c.path = s.stem " ..
  "OR substr(s.stem, 1, length(c.path) + 1) = c.path || '_' " ..
  "ORDER BY length(c.path) DESC LIMIT 1) AS module " ..
  "FROM (SELECT file, source_hash, " ..
  "substr(path, 1, length(path) - length('_example')) AS stem " ..
  "FROM k WHERE kind = 'example') s) x " ..
  "JOIN examples e ON e.source_hash = x.source_hash " ..
  "WHERE x.module IS NOT NULL " ..
  "ORDER BY x.module, x.file, e.line"

--- The stub ([`internal.build.syntax_stub`]) of each planned `cosmic.*` module, in
--- cosmic's own tree, where the planned modules are its standard library;
--- a project's `cosmic.*` module, were it to have one, is no binary's.
--- [`internal.build.pipeline`]'s `generate` has held each to its source's type.
local insert_stubs =
  "INSERT INTO out.stubs (path, source) " ..
  "SELECT p.path, deflate(s.text) FROM plan p " ..
  "JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "JOIN main.stubs s ON s.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("p.path") .. " ORDER BY p.path"

--- The `places` ([`internal.build.syntax_places`]) of each planned `cosmic.*` module's source, which `modules` carries as it was
--- parsed. A module generated from another file (`mapped`) is no planned module: `insert_mapped_places` has its rows.
local insert_places =
  "INSERT INTO out.places (module, ordinal, symbol, kind, line, column, length, plain) " ..
  "SELECT p.path, l.ordinal, l.symbol, l.kind, l.line, l.column, l.length, l.plain FROM plan p " ..
  "JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "JOIN main.places l ON l.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("p.path") .. " ORDER BY p.path, l.ordinal"

--- The `members` ([`internal.build.syntax_members`]) of each planned `cosmic.*` module's source, with the text of the doc comment of
--- the same symbol (`docs`' `source_symbol`, the longest if two) in `doc`, as the working database reads them for a
--- text ([`internal.build.lsp.source`]'s `read_members`). A module generated from another file (`mapped`) has none.
--- The longest doc of each symbol is found once, by a grouping (SQLite takes the row of the `max`), and joined: a
--- subquery per member scanned its module's docs for each, some 0.35 s a build.
local insert_members =
  "WITH best AS MATERIALIZED (SELECT d.source_hash, d.source_symbol, d.text, max(length(d.text)) AS n FROM main.docs d " ..
  "WHERE d.source_hash IN (SELECT i.source_hash FROM plan p JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "WHERE " .. LibraryNames.where("p.path") .. ") GROUP BY d.source_hash, d.source_symbol) " ..
  "INSERT INTO out.members (module, ordinal, owner, name, kind, scope, type, doc) " ..
  "SELECT p.path, l.ordinal, l.owner, l.name, l.kind, l.scope, l.type, " ..
  "coalesce(CASE WHEN coalesce(a.n, -1) >= coalesce(b.n, -1) THEN a.text ELSE b.text END, '') FROM plan p " ..
  "JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "JOIN main.members l ON l.source_hash = i.source_hash " ..
  "LEFT JOIN best a ON a.source_hash = l.source_hash AND a.source_symbol = l.owner || '.' || l.name " ..
  "LEFT JOIN best b ON b.source_hash = l.source_hash AND b.source_symbol = l.owner || ':' || l.name " ..
  "WHERE " .. LibraryNames.where("p.path") .. " ORDER BY p.path, l.ordinal"

--- The places of each `cosmic.*` module generated from a header (`origin` `syscalls`: [`cosmic.sys`] and the raw process
--- and socket tables), which are no planned module: the lines of the header its `-- line` map gave
--- ([`internal.build.syntax_derivation`]'s `origin_lines`), beside `insert_origins`'s text of that header.
local insert_mapped_places =
  "INSERT INTO out.places (module, ordinal, symbol, kind, line, column, length, plain) " ..
  "SELECT i.path, l.ordinal, l.symbol, l.kind, l.line, l.column, l.length, l.plain FROM inputs i " ..
  "JOIN main.places l ON l.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("i.path") .. " AND i.origin = 'syscalls' ORDER BY i.path, l.ordinal"

--- The header each module `insert_mapped_places` places is generated from, as the stage read it.
local insert_origins =
  "INSERT INTO out.origins (module, file, sha256, source) " ..
  "SELECT i.path, i.file, f.sha256, deflate(f.data) FROM inputs i JOIN main.files f ON f.path = i.file " ..
  "WHERE " .. LibraryNames.where("i.path") .. " AND i.origin = 'syscalls' ORDER BY i.path"

--- Each planned `cosmic.*` module `insert_stubs` found no stub of.
local unstubbed_modules =
  "SELECT p.path FROM plan p JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "WHERE " .. LibraryNames.where("p.path") .. " AND p.path NOT IN (SELECT path FROM out.stubs) " ..
  "ORDER BY p.path"

--- The catalog entries ([`internal.build.syntax_analyzer`]'s `CatalogEntry`) found while parsing
--- each planned module: every literal `return nil, ...` under a
--- top-level function. The guidance a match prints, where `text` is
--- left NULL here, is a line naming that function ([`Errors.guidance`]). `id` is left for SQLite to assign, in this SELECT's own
--- deterministic order, the same on every build.
local insert_catalog_extracted =
  "INSERT INTO out.catalog (kind, module, symbol, message, text, file, " ..
  "line) SELECT 'error', p.path, c.symbol, c.message, NULL, " ..
  "i.file, c.line FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN catalog c ON c.source_hash = i.source_hash " ..
  "ORDER BY p.path, c.ordinal"

--- A write that starts from the projection already at `out` ([`usable_base`])
--- takes a module's rows from it where the module stands as it was, and
--- fills the rest from the working database as a write of nothing does.
--- `reused` is the temporary table of the modules that stand: those whose
--- file, kind, source and key are the base's. A row it carries is the row the full statement would
--- write, since each is a function of what the table's test holds equal and
--- of the identities [`usable_base`] holds equal. Each statement below is
--- the full one beside it, with the base's rows for those modules in
--- its place and the order `ORDER BY` gave them: SQLite assigns the ids
--- of `docs` as it inserts, so they are the ones a full write assigns.
local reused_modules <const> = "(SELECT path FROM temp.reused)"

local make_reused <const> = {
  "DROP TABLE IF EXISTS temp.reused",
  "CREATE TEMP TABLE reused (path TEXT PRIMARY KEY) WITHOUT ROWID",
  "INSERT INTO temp.reused (path) SELECT p.path FROM plan p " ..
    "JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
    "JOIN prev.modules r ON r.path = p.path AND r.file = i.file AND r.kind = i.kind " ..
    "AND r.source_hash = CAST(i.source_hash AS BLOB) AND r.key = CAST(p.key AS BLOB)",
}

--- The modules of a write that starts from a base. The rows a module that
--- stands does not take from the base are looked up by subquery, where
--- a join would look up every module's: a search of `compiled` by key reads
--- each row it compares whole, the Lua and the bytecode among it, some
--- 0.2 s for cosmic's own tree.
local insert_modules_reusing <const> =
  "INSERT INTO out.modules (path, file, kind, source_hash, key, source, " ..
  "bytecode, tests) " ..
  "SELECT i.path, i.file, i.kind, CAST(i.source_hash AS BLOB), CAST(p.key AS BLOB), " ..
  "coalesce(r.source, (SELECT d.data FROM deflated d WHERE d.source_hash = i.source_hash " ..
  "AND d.core = " .. deflating_core .. ")), " ..
  "coalesce(r.bytecode, (SELECT b.data FROM kept_bytecode b WHERE b.key = p.key)), " ..
  "CASE WHEN r.path IS NOT NULL THEN r.tests " ..
  "WHEN i.kind = 'test' THEN coalesce((SELECT group_concat(name, " ..
  "char(10) ORDER BY ordinal) FROM tests t " ..
  "WHERE t.source_hash = i.source_hash), '') " ..
  "WHEN i.kind = 'example' THEN coalesce((SELECT group_concat(name, " ..
  "char(10) ORDER BY ordinal) FROM examples e " ..
  "WHERE e.source_hash = i.source_hash), '') ELSE '' END " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "LEFT JOIN temp.reused u ON u.path = p.path " ..
  "LEFT JOIN prev.modules r ON r.path = u.path " ..
  "WHERE u.path IS NOT NULL OR (EXISTS (SELECT 1 FROM deflated d " ..
  "WHERE d.source_hash = i.source_hash AND d.core = " .. deflating_core ..
  ") AND EXISTS (SELECT 1 FROM kept_bytecode b WHERE b.key = p.key)) " ..
  "ORDER BY p.path"

local insert_docs_reusing <const> =
  "INSERT INTO out.docs (module, symbol, source_symbol, exported, kind, " ..
  "signature, text, file, line) " ..
  "SELECT module, symbol, source_symbol, exported, kind, signature, text, file, line FROM (" ..
  "SELECT d.module AS module, d.id AS ordinal, d.symbol AS symbol, " ..
  "d.source_symbol AS source_symbol, d.exported AS exported, d.kind AS kind, " ..
  "d.signature AS signature, d.text AS text, d.file AS file, d.line AS line " ..
  "FROM prev.docs d WHERE d.module IN " .. reused_modules .. " " ..
  "UNION ALL " ..
  "SELECT m.path, d.ordinal, d.symbol, d.source_symbol, d.exported, d.kind, " ..
  "d.signature, d.text, i.file, d.line " ..
  "FROM (SELECT path FROM plan WHERE path NOT IN " .. reused_modules .. " " ..
  "UNION SELECT path FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN docs d ON d.source_hash = i.source_hash) ORDER BY module, ordinal"

local insert_uses_reusing <const> =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, " ..
  "from_file, line) " ..
  "SELECT r.module, r.member, p.path, i.file, " .. used_line .. " " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN refs r ON r.source_hash = i.source_hash " .. to_doc_line .. " " ..
  "WHERE p.path NOT IN " .. reused_modules .. " AND " .. in_the_file .. " " ..
  "ORDER BY r.module, r.member, p.path, r.line"

local insert_typed_uses_reusing <const> =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, " ..
  "from_file, line) " ..
  "SELECT r.module, r.member, p.path, i.file, " .. used_line .. " " ..
  "FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN typed_refs r ON r.key = p.key " .. to_doc_line .. " " ..
  "WHERE p.path NOT IN " .. reused_modules .. " AND " .. in_the_file .. " " ..
  "ORDER BY r.module, r.member, p.path, r.line"

--- The uses of the modules that stand, which both statements above
--- left out: each is a row of the base, whichever of the two wrote it. No
--- declaration stands, so its rows are read anew ([`insert_declared_requires`]).
local carry_uses <const> =
  "INSERT OR IGNORE INTO out.uses (module, symbol, from_module, from_file, line) " ..
  "SELECT module, symbol, from_module, from_file, line FROM prev.uses " ..
  "WHERE from_module IN " .. reused_modules

--- What the shipped database is a function of, as one hash: this run's
--- plan with each module's file, the declarations, fingerprints,
--- host-independent identities, the zones it carries, the main module,
--- and the identity of the writer writing it (`running`). When the hash
--- matches the one the last write left in `meta` and the file is still
--- there, the file already is the projection of these rows, and nothing
--- is written.
---
--- The writer is included because a stale tool rebuilding itself writes
--- this file with its own code before the new tool re-enters. The tree's
--- fingerprints alone would let the new tool take that file for its own
--- projection though its writer is not the same code. A writer that is
--- the same code signs the same bytes, so a self-rebuild whose writer did
--- not move lands on the tool a boot writes.
---
--- The catalog, docs, examples and references add nothing: an extracted
--- row changes only with the source it was parsed from, which moves that
--- module's key, and a record-field use only with the compile that found
--- it, whose key holds the code finding it ([`internal.build.code_identity`]).
--- A link's row
--- is also a function of the files of the tree it names, which no key
--- holds, so what they said is signed (`?4`, [`internal.build.link_index`]), and
--- in a project what determines the standard library's docs they may
--- name ([`link_index.running`]).
local function signature_sql(metadata?: string): string
  metadata = metadata or "('boot_hash', 'image_hash', 'runtime_basis')"
  return "SELECT lower(hex(sha256(" ..
    "coalesce((SELECT group_concat(p.path || ' ' || p.key || ' ' || i.file, " ..
    "char(10) ORDER BY p.path) FROM plan p JOIN inputs i ON i.path = p.path " ..
    "WHERE " .. AnalysisSchema.not_declaration("i.kind") .. "), '') || char(10) || " ..
    "coalesce((SELECT group_concat(path || ' ' || source_hash, char(10) " ..
    "ORDER BY path) FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. "), '') || char(10) || " ..
    "coalesce((SELECT group_concat(key || ' ' || value, char(10) ORDER BY key) " ..
    "FROM meta WHERE key IN " .. metadata .. "), '') || char(10) || " ..
    "coalesce((SELECT group_concat(name || ' ' || lower(hex(sha256(data))), " ..
    "char(10) ORDER BY name) FROM zoneinfo), '') || char(10) || " ..
    "coalesce((SELECT group_concat(name || ' ' || sha256, char(10) ORDER BY name) " ..
    "FROM web_assets), '') || char(10) || " ..
    "coalesce((SELECT group_concat(path || ' ' || sha256, char(10) ORDER BY path) " ..
    "FROM files WHERE " .. AnalysisSchema.static_files("path") .. "), '') || char(10) || ?1 || " ..
    "char(10) || ?2 || char(10) || ?3 || char(10) || ?4)))"
end

--- The digest of the [`cosmic.mime`] this writer runs, which the `type`,
--- `gzip` and `zstd` of a `payload` row come from: a compressed pair is kept
--- under it ([`fill_payload`]). The signature needs none of it: the writer's
--- identity it holds covers that module's source ([`identity.writer_modules`]).
local function mime_digest(): string
  local bytecode, _ = Store.bytecode("cosmic.mime")
  return Hash.hex_sha256(bytecode or "")
end

--- The signature of the projection of `result`, whose links are
--- `pending`, as the writer whose identity is `binary` would write it.
local function signed(handle: work.Handle, result: importer.Result, pending: link_index.Pending,
                      binary: string): string?, string
  local row, trouble = handle.db:one(signature_sql(),
    { text(result.main or ""), text("portable-v1"), text(binary), text(pending.digest) })
  if row == nil then
    if trouble ~= nil then return nil, tostring(trouble) end
    return nil, "the signature query answered no row"
  end
  return row:text(1), ""
end

--- The signature of the projection of `result` less what the core's own C moves: [`signed`]'s, without the boot and
--- image hashes, and with the writer's code identity ([`identity.writer_code`]) in place of its identity. A projection
--- records it as `projected_code`; one whose `projected_code` is this write's differs from what this write would make
--- only in the rows that name the core ([`reusable`]).
local function code_signed(handle: work.Handle, result: importer.Result, pending: link_index.Pending,
                           code: string): string?, string
  local row, trouble = handle.db:one(signature_sql("('runtime_basis')"),
    { text(result.main or ""), text("portable-v1"), text(code), text(pending.digest) })
  if row == nil then
    if trouble ~= nil then return nil, tostring(trouble) end
    return nil, "the signature query answered no row"
  end
  return row:text(1), ""
end

--- What the links of the tree at `root` may name beside its own
--- symbols: nothing in cosmic's own tree, whose projection documents its
--- standard library itself; in a project, `given`, or the standard
--- library of the binary running.
local function library_for(own: boolean, given: link_index.Library?): link_index.Library?
  if own then
    return nil
  end
  return given or link_index.running()
end

--- The links of the tree `handle` holds, waiting for its symbols
--- ([`link_index.pending`]), with what they may name beside its own.
local function pending_links(handle: work.Handle, given: link_index.Library?, by: string):
    link_index.Pending?, string
  return link_index.pending(handle.db, handle.root, library_for(work.standing(handle).own, given), by)
end

--- The signature of `result`'s projection as the writer whose identity
--- is `binary` would write it -- see [`signature_sql`]. `library`: in a
--- project, the standard library its links may name, in place of the
--- running binary's ([`link_index.running`]).
function writer.signature(handle: work.Handle, result: importer.Result,
                          binary: string, library?: link_index.Library): string?, string
  local pending, trouble = pending_links(handle, library, binary)
  if pending == nil then
    return nil, trouble
  end
  return signed(handle, result, pending, binary)
end

--- Drops the rows of `compressed` that this write cannot use: another
--- core's, another [`mime_digest`]'s, and those of a file the tree no
--- longer holds as it was (the file's path in the tree and the SHA-256 name a
--- row).
local prune_compressed <const> =
  "DELETE FROM compressed WHERE core <> " .. deflating_core ..
  " OR rules <> ?1 OR NOT EXISTS (SELECT 1 FROM files f WHERE f.path = compressed.path " ..
  "AND f.sha256 = compressed.sha256)"

--- Writes the static assets ([`AnalysisSchema.static_asset`]) as the
--- `payload` rows a program reads them from: the program each is for, the
--- path below its `static/`, the bytes, their SHA-256 as staged,
--- the type [`Mime.of`] gives, and the gzip [`Mime.gzip`] and zstd
--- [`Mime.zstd`] find worth keeping. All are functions of the path and bytes
--- alone, so the projection stays a function of the tree.
---
--- The pair is kept in `compressed` by the file's path in the tree, SHA-256, the rules
--- ([`mime_digest`]) and the core that compressed it, as `deflated` keeps a
--- source's, so a write compresses only a file whose bytes are new; a cached
--- row is what [`Mime.gzip`] and [`Mime.zstd`] would give, so the projection
--- is the same bytes with or without it. A pair this checkout lacks is taken
--- from the cache every checkout shares (`statics`, [`importer.Shared`]'s), and
--- one made here is offered to it, so a fresh worktree or clone compresses
--- only what no sibling has.
local function fill_payload(db: Sqlite.Handle, statics?: function(): importer.Shared.Statics?): boolean, string
  local rules = mime_digest()
  local core = ""
  local cores, core_trouble = db:rows("SELECT " .. deflating_core)
  if cores == nil then
    return false, tostring(core_trouble)
  end
  local core_row = cores[1]
  if core_row ~= nil then core = core_row:as_text(1) or "" end
  -- A project's working database names no core, but the cache is shared by every binary: a row there is named by the
  -- running core's image too, whose compressors made it.
  local shared_core = core .. "/" .. (Store.meta("host_image") or "")
  local record Shared
    mut opened: boolean
    mut open?: importer.Shared.Statics
  end
  local shared: Shared = { opened = false }
  local function shared_of(): importer.Shared.Statics?
    if not shared.opened then
      shared.opened = true
      if statics ~= nil then shared.open = statics() end
    end
    return shared.open
  end
  local pruned, prune_trouble = db:run(prune_compressed, { text(rules) })
  if not pruned then
    return false, tostring(prune_trouble)
  end
  local files, trouble = db:rows(
    "SELECT f.path, f.data, f.sha256, c.path IS NOT NULL, c.gzip, c.zstd " ..
      "FROM files f LEFT JOIN compressed c ON c.path = f.path AND c.sha256 = f.sha256 " ..
      "AND c.rules = ?1 AND c.core = " .. deflating_core ..
      " WHERE " .. AnalysisSchema.static_files("f.path") .. " ORDER BY f.path", { text(rules) })
  if files == nil then
    return false, tostring(trouble)
  end
  -- Whatever the loop answers, what was taken and made is written to the shared cache, and its connection closed.
  local function fill(): boolean, string
    for _, row in ipairs(files) do
      local file, data, sha256 = row:text(1), row:blob(2), row:text(3)
      local asset = AnalysisSchema.static_asset(file)
      if asset == nil then
        return false, file .. ": the condition the rows were read by holds a file that is no static asset"
      end
      local program, path = asset.program, asset.path
      local null: Sqlite.Value = {}
      local packed: string? = nil
      local zstd: string? = nil
      -- A cached variant that is NULL is one not worth compressing: the file ships as it is.
      local key: importer.Shared.Compressed = { path = file, sha256 = sha256, rules = rules, core = shared_core }
      local taken: importer.Shared.Compressed? = nil
      if row:integer(4) ~= 1 then
        local open = shared_of()
        if open ~= nil then taken = open.look(key) end
      end
      if row:integer(4) == 1 then
        packed = if row:null(5) then nil else row:blob(5) end
        zstd = if row:null(6) then nil else row:blob(6) end
      elseif taken ~= nil then
        packed, zstd = taken.gzip, taken.zstd
        local kept, kept_trouble = db:run(
          "INSERT OR REPLACE INTO compressed (path, sha256, rules, core, gzip, zstd) " ..
            "VALUES (?1, ?2, ?3, " .. deflating_core .. ", ?4, ?5)",
          { text(file), text(sha256), text(rules),
            if packed ~= nil then blob(packed) else null end,
            if zstd ~= nil then blob(zstd) else null end })
        if not kept then
          return false, file .. ": " .. tostring(kept_trouble)
        end
      else
        local gzipped, gzip_failure = Mime.gzip(path, data)
        local squeezed, zstd_failure = Mime.zstd(path, data)
        if gzipped ~= nil and gzipped ~= false then packed = gzipped end
        if squeezed ~= nil and squeezed ~= false then zstd = squeezed end
        -- A failed encoder ships the file as it is, as a file not worth
        -- compressing does, but leaves no row: nil would be kept for good.
        -- The rows are written inside the working transaction, so an
        -- interrupted cold write keeps none of them; committing per file
        -- would split the transaction the projection is built in.
        if gzip_failure == nil and zstd_failure == nil then
          local open = shared_of()
          if open ~= nil then
            open.keep({ path = file, sha256 = sha256, rules = rules, core = shared_core, gzip = packed, zstd = zstd })
          end
          local kept, kept_trouble = db:run(
            "INSERT OR REPLACE INTO compressed (path, sha256, rules, core, gzip, zstd) " ..
              "VALUES (?1, ?2, ?3, " .. deflating_core .. ", ?4, ?5)",
            { text(file), text(sha256), text(rules),
              if packed ~= nil then blob(packed) else null end,
              if zstd ~= nil then blob(zstd) else null end })
          if not kept then
            return false, file .. ": " .. tostring(kept_trouble)
          end
        end
      end
      local ok, failure = db:run(
        "INSERT INTO out.payload (program, path, data, sha256, type, gzip, zstd) " ..
          "VALUES (?7, ?1, ?2, ?3, ?4, ?5, ?6)",
        { text(path), blob(data), text(sha256), text(Mime.of(path)),
          if packed ~= nil then blob(packed) else null end,
          if zstd ~= nil then blob(zstd) else null end, text(program) })
      if not ok then
        return false, file .. ": " .. tostring(failure)
      end
    end
    return true, ""
  end
  local ran, filled, fill_trouble = pcall(fill)
  local open = shared.open
  if open ~= nil then open.finish() end
  if not ran then error(filled, 0) end
  if filled ~= true then return false, tostring(fill_trouble) end
  return true, ""
end

--- Carries the text of a declaration of the checker's under `module` in the `decls` of the projection being written.
local function put_declaration(db: Sqlite.Handle, module: string, source: string): boolean, string
  local answered, answer_why = db:run("INSERT INTO out.decls (path, source) VALUES (?1, deflate(?2))", { text(module), text(source) })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- The row of the working database's `meta` that names the projection last
--- signed.
local base_key <const> = "projection_base"

--- The row of the working database's `meta` that names the projection last
--- signed and the digest of the two files its `ca_roots` and `ca_revoked`
--- were parsed from ([`vendored_digest`]).
local vendored_key <const> = "projection_vendored"

--- The signature of a lean write ([`writer.write_result`]'s `lean`) of what `signature` signs whole.
local function lean_signature(signature: string): string
  return Hash.hex_sha256("lean\n" .. signature)
end

--- The keys of `meta` a projection names its core by, which [`reuse`] rewrites: those `project` carries from the working
--- database, and those it records of this write.
local carried_meta <const> =
  "('boot_hash', 'image_hash', 'built_from', 'runtime_basis', 'writer', 'stamper', 'linker')"
local written_meta <const> = "('projected', 'written_by', 'compiled_by', 'projected_code')"

--- The signature of what is written of a part of the tree ([`writer.part_key`]), of what `signature` signs.
local function part_signature(signature: string): string
  return Hash.hex_sha256("part\n" .. signature)
end

--- The digest of the files [`internal.build.roots`] and [`internal.build.onecrl`] parse in the
--- tree at `root`, each by its bytes or `-` where it is not there: the
--- tables they fill are a function of these and of those modules' code, which
--- the writer's identity holds. Nil where a file is there and cannot be read.
local function vendored_digest(root: string): string?
  local function digest_of(path: string): string?
    local there_status, _ = Fs.status(path)
    if there_status == nil then
      return nil
    end
    local there = there_status.exists
    if not there then
      return "-"
    end
    local bytes, _ = Fs.read(path)
    if bytes == nil then
      return nil
    end
    return Hash.hex_sha256(bytes)
  end
  local bundle = digest_of(roots.source(root))
  local snapshot = digest_of(onecrl.source(root))
  if bundle == nil or snapshot == nil then
    return nil
  end
  return bundle .. " " .. snapshot
end

--- Whether the first column of the first row of `rows` is `answer`.
local function says(rows: Sqlite.Rows?, answer: string): boolean
  if rows == nil then
    return false
  end
  local row = rows[1]
  return row ~= nil and row:as_text(1) == answer
end

--- Whether the first column of the first row of `rows` is `1`: the result
--- of a `SELECT` of a condition, false where there was none.
local function holds(rows: Sqlite.Rows?): boolean
  return says(rows, "1")
end

--- Whether the base's CA tables were made of the files `digest` names: the
--- projection it was signed as is the one the working database recorded
--- them under ([`vendored_key`]).
local function vendored_stands(db: Sqlite.Handle, digest: string): boolean
  local rows, _ = db:rows(
    "SELECT count(*) FROM main.meta m, prev.meta p WHERE m.key = '" .. vendored_key ..
      "' AND p.key = 'projected' AND m.value = p.value || char(10) || ?1",
    { text(digest) })
  return holds(rows)
end

--- The CA tables of the base, in the order of its rows, for the rows
--- [`internal.build.roots`] and [`internal.build.onecrl`] would make of the same files.
local carry_vendored <const> = {
  "INSERT INTO out.ca_roots (sha256, label, der, distrust_after) " ..
    "SELECT sha256, label, der, distrust_after FROM prev.ca_roots ORDER BY rowid",
  "INSERT INTO out.ca_revoked (kind, name, value) " ..
    "SELECT kind, name, value FROM prev.ca_revoked ORDER BY rowid",
}

--- The `meta` rows a projection and the working database must hold alike for
--- a base's rows to be the rows this write would make.
local base_meta <const> = "('image_hash', 'runtime_basis', 'writer')"

--- Whether the projection attached as `prev` may stand in for the rows a
--- write would fill: it was signed by the writer and the compiler this
--- write runs as (`by`, `tool`), on the core image this write has, under the schema it creates in
--- `out`, and it holds the same declarations by path, but for the two
--- the checker is given ([`internal.build.checker_declarations`]). Each of those decides
--- some row a module's own inputs do not, so where any differs, or cannot
--- be read, the result is false and the projection is written whole.
local function usable_base(db: Sqlite.Handle, by: string, tool: string): boolean
  local function schema_rows(from: string, other: string): string
    return "(SELECT count(*) FROM (SELECT type, name, tbl_name, sql FROM " .. from ..
      ".sqlite_master EXCEPT SELECT type, name, tbl_name, sql FROM " .. other .. ".sqlite_master))"
  end
  local function meta_rows(from: string, other: string): string
    return "(SELECT count(*) FROM (SELECT key, value FROM " .. from .. ".meta WHERE key IN " ..
      base_meta .. " EXCEPT SELECT key, value FROM " .. other .. ".meta WHERE key IN " ..
      base_meta .. "))"
  end
  local function named(key: string, parameter: string): string
    return "(SELECT count(*) FROM prev.meta WHERE key = '" .. key .. "' AND value = " ..
      parameter .. ") = 1"
  end
  local rows, _ = db:rows(
    "SELECT " .. schema_rows("out", "prev") .. " + " .. schema_rows("prev", "out") .. " = 0 AND " ..
      meta_rows("prev", "main") .. " + " .. meta_rows("main", "prev") .. " = 0 AND " ..
      "(SELECT count(*) FROM main.meta WHERE key IN ('runtime_basis', 'writer')) = 2 AND " ..
      named("written_by", "?1") .. " AND " .. named("compiled_by", "?2") .. " AND " ..
      -- A lean write's rows ([`writer.write_result`]'s `lean`) leave out what a whole write would take from them.
      "NOT EXISTS (SELECT 1 FROM prev.meta WHERE key = '" .. writer.lean_key .. "') AND " ..
      "(SELECT count(*) FROM main.meta WHERE key = '" .. base_key .. "' AND value = " ..
      "(SELECT value FROM prev.meta WHERE key = 'projected')) = 1 AND " ..
      "(SELECT coalesce(group_concat(path, char(10)), '') FROM " ..
      "(SELECT path FROM prev.decls WHERE path NOT IN (?3, ?4) ORDER BY path)) = " ..
      "(SELECT coalesce(group_concat(path, char(10)), '') FROM " ..
      "(SELECT path FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. " ORDER BY path))",
    { text(by), text(tool), text(CheckerDeclarations.prelude_module()),
      text(CheckerDeclarations.stdlib_module()) })
  return holds(rows)
end

--- The statements that fill the rows extracted from the sources, in the
--- order they run: those that carry the base's rows for the modules that
--- stand where `reusing`.
local function extraction(reusing: boolean): {string}
  if reusing then
    return { insert_catalog_extracted, insert_docs_reusing, insert_uses_reusing,
      insert_typed_uses_reusing, carry_uses, insert_declared_requires, insert_examples }
  end
  return { insert_catalog_extracted, insert_docs, insert_uses, insert_typed_uses, insert_declared_requires, insert_examples }
end

--- Fills `temp.reused` ([`make_reused`]) from the base, and returns
--- whether it did; a failure leaves the write whole.
local function find_reused(db: Sqlite.Handle): boolean
  for _, statement in ipairs(make_reused) do
    local ok, _ = db:exec(statement)
    if not ok then
      return false
    end
  end
  return true
end

--- Fills `temp.doc_lines` ([`make_doc_lines`]) for each planned guide and template, or, `reusing` a base, for each whose
--- rows do not stand in it.
local function fill_doc_lines(db: Sqlite.Handle, reusing: boolean): boolean, string
  for _, statement in ipairs(make_doc_lines) do
    local ok, trouble = db:exec(statement)
    if not ok then return false, tostring(trouble) end
  end
  local standing = if reusing then " AND p.path NOT IN " .. reused_modules else "" end
  local guides, trouble = db:rows("SELECT p.path, i.source FROM plan p JOIN inputs i ON i.path = p.path " ..
      "WHERE i.origin = 'doctest'" .. standing .. " ORDER BY p.path")
  if guides == nil then return false, tostring(trouble) end
  for _, guide in ipairs(guides) do
    for line, doc in pairs(Doctest.doc_lines(guide:text(2))) do
      local ok, put_trouble = db:run("INSERT INTO temp.doc_lines (path, line, doc) VALUES (?1, ?2, ?3)",
        { text(guide:text(1)), { integer = line }, { integer = doc } })
      if not ok then return false, tostring(put_trouble) end
    end
  end
  -- Line N of a template is line N of its module, whose last statement stands after the template's last newline.
  local newlines = "length(CAST(f.data AS TEXT)) - length(replace(CAST(f.data AS TEXT), char(10), ''))"
  local ends, ends_trouble = db:run("INSERT INTO temp.doc_lines (path, line, doc) " ..
      "SELECT p.path, " .. newlines .. " + 1, " .. newlines .. " FROM plan p JOIN inputs i ON i.path = p.path " ..
      "JOIN files f ON f.path = i.file WHERE i.origin = 'template' AND substr(CAST(f.data AS TEXT), -1) = char(10)" .. standing)
  if not ends then return false, tostring(ends_trouble) end
  return true, ""
end

--- Drops from a project's `out.imports` each edge to a name it does not
--- plan that the binary holds no module of: a binding the core preloads,
--- such as [`cosmic.sys`], which `require` finds in no database. An edge
--- to one would send [`Store.closure`] looking for a module that is
--- nowhere, as the binary's own edges never do: its writer keeps only
--- those to the modules it plans.
local function drop_unheld_imports(db: Sqlite.Handle): boolean, string
  local rows, trouble = db:rows("SELECT DISTINCT requires FROM out.imports " ..
      "WHERE requires NOT IN (SELECT path FROM plan) ORDER BY requires")
  if rows == nil then
    return false, tostring(trouble)
  end
  local binary = Store.databases()
  local held_by = binary[#binary]
  local unheld: mut {string} = {}
  for _, row in ipairs(rows) do
    local name = row:text(1)
    local held = false
    if held_by ~= nil then
      local found, find_trouble = held_by:rows("SELECT 1 FROM modules WHERE path = ?1", { { text = name } })
      if found == nil then
        return false, tostring(find_trouble)
      end
      held = #found > 0
    end
    if not held then unheld[#unheld + 1] = name end
  end
  if #unheld == 0 then
    return true, ""
  end
  local ok, drop_trouble = db:run("DELETE FROM out.imports WHERE requires IN (SELECT value FROM carray(?1))",
    { { texts = unheld } })
  if not ok then
    return false, tostring(drop_trouble)
  end
  return true, ""
end

--- Records in `out.public_modules` the modules of the projection being
--- written that a reader with the binary alone is told of: those any
--- module may require, by the two rules of [`positions.check`] that hold in
--- every project. A module of a closed directory that does not say
--- `--- @public` is its directory's own. In a project so is a module under
--- any `internal` directory, the root's included, which every module of
--- the project may require and no user of its program can, and test
--- support; a test, an example and a program are no module of that kind,
--- whatever requires one. In cosmic's own tree the modules are the
--- standard library's ([`symbols.library_modules`]), a declaration and an
--- example among them, since a project requires nothing else of it, and the
--- pages of the tool's verbs ([`symbols.tool_pages`]), which help shows.
local function fill_public(db: Sqlite.Handle, own: boolean): boolean, string
  local rows, trouble = db:rows("SELECT path, file, kind FROM out.modules ORDER BY path")
  if rows == nil then
    return false, tostring(trouble)
  end
  local files: mut {string} = {}
  for _, row in ipairs(rows) do
    files[#files + 1] = row:text(2)
  end
  local entries = positions.entries(files)
  local public: mut {string} = {}
  local closed: mut {string} = {}
  local unread = ""
  for _, row in ipairs(rows) do
    local path, file = row:text(1), row:text(2)
    if row:text(3) == "module" then
      local reach = positions.reach(file, entries, function(): boolean
        local sources, source_trouble = db:rows(
          "SELECT CAST(inflate(source) AS TEXT) FROM out.modules WHERE path = ?1 AND length(source) > 0",
          { text(path) })
        if sources == nil then
          unread = path .. ": " .. tostring(source_trouble)
          return false
        end
        local source = sources[1]
        return source ~= nil and AnalysisSchema.declares_public(source:text(1))
      end)
      if reach ~= nil then
        closed[#closed + 1] = path
      elseif not AnalysisSchema.is_support(file) and ("/" .. file):find("/internal/", 1, true) == nil then
        public[#public + 1] = path
      end
    end
  end
  if unread ~= "" then
    return false, unread
  end
  if own then
    local answered, answer_why = db:run("INSERT INTO out.public_modules (path) SELECT path FROM (SELECT path FROM out.modules " ..
        "UNION SELECT path FROM out.decls) WHERE (" .. symbols.library_modules("path") .. " OR " ..
        symbols.tool_pages("path") .. ")" ..
        " AND path NOT IN carray(?1) ORDER BY path", { { texts = closed } })
    if not answered then return false, tostring(answer_why) end
    return answered, ""
  end
  local answered, answer_why = db:run("INSERT INTO out.public_modules (path) SELECT value FROM carray(?1) ORDER BY value",
    { { texts = public } })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- Fills the attached `out` schema within the working transaction, signed
--- `signature` by the writer whose identity is `by`, and naming the
--- compiler whose identity keyed its modules (`result.tool`) as
--- `compiled_by`. Its links are `pending`'s, resolved once its docs are
--- in.
local function project(handle: work.Handle,
                       result: importer.Result, pending: link_index.Pending,
                       signature: string, by: string, based: boolean, code_signature: string,
                       lean: boolean): boolean, string
  local db = handle.db
  for _, statement in ipairs(schema.settings("out.")) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  for _, statement in ipairs(schema.create("out.")) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  local usable = based and usable_base(db, by, result.tool)
  local reusing = usable and find_reused(db)
  local statements: mut {string} = {}
  statements[#statements + 1] = prune_deflated
  statements[#statements + 1] = fill_deflated
  statements[#statements + 1] = prune_kept_bytecode
  statements[#statements + 1] = fill_kept_bytecode(reusing)
  statements[#statements + 1] = choose(reusing, insert_modules_reusing, insert_modules)
  statements[#statements + 1] = insert_imports(work.standing(handle).own)
  statements[#statements + 1] = insert_decl_imports
  statements[#statements + 1] = insert_bound
  statements[#statements + 1] =
    "INSERT INTO out.decls (path, source) SELECT i.path, d.data FROM inputs i " ..
    "JOIN deflated d ON d.source_hash = i.source_hash AND d.core = " .. deflating_core .. " " ..
    "WHERE " .. AnalysisSchema.declaration("i.kind") .. " ORDER BY i.path"
  statements[#statements + 1] =
    "INSERT INTO out.zoneinfo (name, data) SELECT name, data FROM zoneinfo " ..
    "ORDER BY name"
  statements[#statements + 1] =
    "INSERT INTO out.web_assets (name, data, sha256, sha384, version) " ..
    "SELECT name, data, sha256, sha384, version FROM web_assets ORDER BY name"
  for _, statement in ipairs(statements) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  if not work.standing(handle).own then
    local dropped, drop_trouble = drop_unheld_imports(db)
    if not dropped then
      return false, drop_trouble
    end
  end
  local recorded, record_trouble = fill_public(db, work.standing(handle).own)
  if not recorded then
    return false, record_trouble
  end
  -- The declarations the checker types a project against ([`internal.build.checker_declarations`]), which only cosmic's own tree
  -- holds: a tool carries them, a project's projection does not.
  local declared, declared_trouble = CheckerDeclarations.staged(db, handle.root)
  if declared == nil and declared_trouble ~= "" then
    return false, declared_trouble
  end
  if declared ~= nil then
    local put, put_trouble = put_declaration(db, CheckerDeclarations.prelude_module(), declared.prelude)
    if put then
      put, put_trouble = put_declaration(db, CheckerDeclarations.stdlib_module(), declared.stdlib)
    end
    if not put then
      return false, put_trouble
    end
  end
  local stored, store_trouble = fill_payload(db, result.statics)
  if not stored then
    return false, store_trouble
  end
  local carried, meta_trouble = db:exec(
    "INSERT INTO out.meta (key, value) SELECT key, value FROM meta " ..
      "WHERE key IN " .. carried_meta)
  if not carried then
    return false, tostring(meta_trouble)
  end
  -- The projection signed last, for the next write's [`usable_base`]; a lean write is no base, so it leaves the whole
  -- one's record standing.
  if not lean then
    local based_on, base_trouble = db:run(
      "INSERT OR REPLACE INTO main.meta (key, value) VALUES ('" .. base_key .. "', ?1)", { text(signature) })
    if not based_on then
      return false, tostring(base_trouble)
    end
  end
  -- A lean write ([`writer.write_result`]) leaves out what only a reader of the tool asks for: the docs, uses and
  -- examples, the catalog, the links, and cosmic's own bill of materials, roots and places.
  if not lean then
    local placed, place_trouble = fill_doc_lines(db, reusing)
    if not placed then return false, place_trouble end
  end
  local none: {string} = {}
  for _, statement in ipairs(if lean then none else extraction(reusing) end) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  -- The rule behind each code of the checker that compiled, after the rows extracted from the sources: the checker's.
  local catalog = result.catalog
  if catalog ~= nil and not lean then
    local written, catalog_trouble = catalog(db, "out.")
    if written == nil then
      return false, catalog_trouble
    end
  end
  if not lean then
    local linked, link_trouble = link_index.fill(db, pending, "out.")
    if not linked then
      return false, link_trouble
    end
  end
  for _, statement in ipairs(schema.rebuild("out.")) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  -- cosmic's own tree describes the binary it builds: its bill of
  -- materials ([`internal.build.bom`]), read from the pins and records beside the
  -- code, the CA roots it trusts ([`internal.build.roots`]) and the certificates
  -- OneCRL revokes ([`internal.build.onecrl`]). A change to any comes with a
  -- pin's, a tool file, so `boot_hash`, which the signature covers,
  -- moves when one does. It also carries its standard
  -- library's stubs (`insert_stubs`): a stub is a function of its
  -- module's source, which the module's key holds, and of internal.build.syntax_stub,
  -- which the code that compiled the module holds ([`internal.build.code_walk`]'s `compile_roots`). The places of those
  -- sources (`insert_places`, `insert_members`) are a function of the source and of
  -- internal.build.syntax_places and internal.build.syntax_members, the code of the tool, which `boot_hash` holds.
  -- A project's tables stay empty.
  if work.standing(handle).own and not lean then
    local filled, fill_trouble = bom.fill(db, handle.root, "out.")
    if not filled then
      return false, fill_trouble
    end
    local digest = vendored_digest(handle.root)
    local kept = reusing and digest ~= nil and vendored_stands(db, digest)
    if kept then
      for _, statement in ipairs(carry_vendored) do
        local carried_roots, carry_trouble = db:exec(statement)
        if not carried_roots then
          return false, tostring(carry_trouble)
        end
      end
    else
      local trusted, trust_trouble = roots.fill(db, handle.root, "out.")
      if not trusted then
        return false, trust_trouble
      end
      local revoked, revoke_trouble = onecrl.fill(db, handle.root, "out.")
      if not revoked then
        return false, revoke_trouble
      end
    end
    local noted, note_trouble = db:run(
      "DELETE FROM main.meta WHERE key = '" .. vendored_key .. "'", {})
    if noted == true and digest ~= nil then
      noted, note_trouble = db:run(
        "INSERT INTO main.meta (key, value) VALUES ('" .. vendored_key .. "', ?1 || char(10) || ?2)",
        { text(signature), text(digest) })
    end
    if not noted then
      return false, tostring(note_trouble)
    end
    local stubbed, stub_trouble = db:exec(insert_stubs)
    if not stubbed then
      return false, tostring(stub_trouble)
    end
    local placed, place_trouble = db:exec(insert_places)
    if not placed then
      return false, tostring(place_trouble)
    end
    local membered, member_trouble = db:exec(insert_members)
    if not membered then
      return false, tostring(member_trouble)
    end
    for _, statement in ipairs({ insert_mapped_places, insert_origins }) do
      local mapped, mapped_trouble = db:exec(statement)
      if not mapped then
        return false, tostring(mapped_trouble)
      end
    end
    -- A module the binary carried no stub of would be typed from its
    -- source, slower and with nothing to say so.
    local unstubbed, unstubbed_trouble = db:rows(unstubbed_modules)
    if unstubbed == nil then
      return false, tostring(unstubbed_trouble)
    end
    if #unstubbed > 0 then
      return false, unstubbed[1]:text(1) .. ": the projection holds no stub of it (internal/build/syntax_stub.tl)"
    end
  end
  local carried_main, main_trouble = db:run(
    "INSERT INTO out.meta (key, value) VALUES ('main', ?1)",
    { text(result.main or "") })
  if not carried_main then
    return false, tostring(main_trouble)
  end
  local answered, answer_why = db:run(
    "INSERT INTO out.meta (key, value) VALUES ('projected', ?1), " ..
      "('written_by', ?2), ('compiled_by', ?3), ('projected_code', ?4)",
    { text(signature), text(by), text(result.tool), text(code_signature) })
  if not answered then return false, tostring(answer_why) end
  if lean then
    answered, answer_why = db:run("INSERT INTO out.meta (key, value) VALUES ('" .. writer.lean_key .. "', '1')", {})
    if not answered then return false, tostring(answer_why) end
  end
  local apart = result.apart
  if apart ~= nil then
    answered, answer_why = db:run("INSERT INTO out.meta (key, value) VALUES ('" .. writer.part_key .. "', ?1)",
      { text(tostring(#apart)) })
    if not answered then return false, tostring(answer_why) end
  end
  return answered, ""
end

--- The identity of the writer this process runs, which signs what it
--- writes ([`signature_sql`]) and is recorded beside it as `written_by`.
--- A boot (which carries no database) and a tool fresh against the tree
--- in `handle` both run the tree's own code, so it is the tree's
--- (`identities.writer`); so is a binary its caller has found to carry
--- the tree's code though it is stale by its own (`tree_code`, from
--- [`internal.build.reboot`]'s `carries_tree_code`). Any other binary names the
--- `writer` it carries or, when it carries none, its whole boot hash, so
--- a tool it rebuilt is never taken for one the tree's writer wrote
--- ([`internal.build.reboot`]).
local function running(handle: work.Handle, identities: identity.Identities,
                       tree_code: boolean): string?, string
  local boot_hash = Store.meta("boot_hash")
  if boot_hash == nil or tree_code then
    return identities.writer, ""
  end
  local tree_hash, trouble = identity.recorded_boot_hash(handle.db)
  if tree_hash == nil and trouble ~= "" then
    return nil, trouble
  end
  if tree_hash == boot_hash then
    return identities.writer, ""
  end
  return Store.meta("writer") or ("boot " .. boot_hash), ""
end

--- The identity of the code that resolves links as this process runs it ([`identity.Identities`]'s `linker`), named as
--- [`running`] names the writer, `by`: the tree's where this process runs the tree's code (`by` is the tree's writer),
--- else the `linker` the running binary carries, or `by` itself for a binary that carries none.
local function running_linker(identities: identity.Identities, by: string): string
  if by == identities.writer then
    return identities.linker
  end
  return Store.meta("linker") or by
end

--- An identity a projection records, as what is said names it: its
--- first twelve characters, or "none recorded" for "", none.
local function named(recorded: string): string
  if recorded == "" then return "none recorded" end
  return recorded:sub(1, 12)
end

--- What the projection `db` records of the code that wrote it, where
--- that is other than the code this process runs: its writer
--- (`written_by`) and the compiler that compiled and parsed what it
--- holds (`compiled_by`). This process names its writer as [`running`]
--- does: one that carries no boot hash, as a boot does, or carries the
--- one the projection records being made from (`boot_hash`), runs that
--- tree's code, so its writer is that tree's, which the projection
--- records beside it (`writer`); any other names the `writer` it
--- carries, or its whole boot hash. Returns the one that differs, as
--- what is said names it; nil where both are this process's own.
---
--- These name the code, not the whole tool's boot hash as the working
--- database does ([`work.other_code`]): a projection is the database of
--- the tool built from it, and holds the bytes a boot writes, which a
--- rebuild by a stale tool lands on only while it records the writer
--- and the compiler, never the tool, that wrote it. Nil and why where
--- the read fails. `compiler` is the compiler identity a build in this
--- process compiles under ([`rebuild.compiled_by`]).
function writer.other_code(db: Sqlite.Handle, compiler: string): string?, string
  -- "" for a row it lacks, a value no identity is.
  local function value(key: string): string
    return "coalesce((SELECT value FROM meta WHERE key = '" .. key .. "'), '')"
  end
  local rows, trouble = db:rows("SELECT " .. value("written_by") .. ", " ..
      value("compiled_by") .. ", " .. value("writer") .. ", " .. value("boot_hash"))
  if rows == nil then
    return nil, tostring(trouble)
  end
  local row = rows[1]
  if row == nil then
    return nil, "the projection's meta answered no row"
  end
  -- A projection another code wrote may hold these as values of any type.
  local written_by, compiled_by = row:as_text(1) or "", row:as_text(2) or ""
  local own_writer = row:as_text(3) or ""
  local boot_hash = Store.meta("boot_hash")
  if boot_hash ~= nil and boot_hash ~= row:as_text(4) then
    own_writer = Store.meta("writer") or ("boot " .. boot_hash)
  end
  if written_by == "" or written_by ~= own_writer then
    return "a writer other than this tool's (" .. named(written_by) .. ", not " ..
      named(own_writer) .. ")", ""
  end
  if compiled_by ~= compiler then
    return "a compiler other than this tool's (" .. named(compiled_by) .. ", not " ..
      named(compiler) .. ")", ""
  end
  return nil, ""
end

local reader_held = false

--- Whether the last [`writer.write_result`] of a lookup's build left the
--- projection as it was, another run holding the rebuild lock.
function writer.held(): boolean
  return reader_held
end

local last_signed = ""
local last_links = ""
local last_rows = ""

--- What the last [`writer.write_result`] signed, of the projection it wrote or found already written: what a file run
--- keys and keeps ([`internal.build.run_stamp`]), taken from the write rather than worked out again from a disk or a file that
--- may have moved since.
function writer.signed(): writer.Signed
  return { signature = last_signed, links = last_links, rows = last_rows }
end

--- The signature of the projection at `out` where it is the one this write would make but for the rows that name the core
--- ([`identity.writer_code`]): a write by the tree's own writer (`by` is `identities.writer`) whose
--- [`code_signed`] signature, `code_signature`, the file there records as `projected_code`, and in cosmic's own
--- tree under the vendored roots and revocations that write kept ([`vendored_key`]). A C-only edit moves the core
--- image, so every signature, yet no byte of the projection but those rows. "" for any other.
local function reusable(handle: work.Handle, out: string, code_signature: string): string
  if code_signature == "" or projected_signature(out, "projected_code") ~= code_signature then
    return ""
  end
  local standing = projected_signature(out)
  if standing == "" or not work.standing(handle).own then
    return standing
  end
  local digest = vendored_digest(handle.root)
  if digest == nil then
    return ""
  end
  -- The roots and revocations kept are those of the projection there only where the record names its signature: the
  -- working database writes more than one projection (the tool's, a program's), and keeps one record.
  local rows, _ = handle.db:rows(
    "SELECT count(*) FROM main.meta WHERE key = '" .. vendored_key .. "' AND value = ?1 || char(10) || ?2",
    { text(standing), text(digest) })
  if not holds(rows) then return "" end
  return standing
end

--- Records in the working database that the projection [`reusable`] found, signed `standing`, now stands for
--- `signature`: the first line of what `project` keeps under [`base_key`] and [`vendored_key`] where it names that
--- projection, so the next write finds its base and roots as a write of the projection would.
local function rebase(handle: work.Handle, standing: string, signature: string): boolean, string
  local updated, why = handle.db:run(
    "UPDATE main.meta SET value = ?1 || substr(value, length(?2) + 1) " ..
      "WHERE key IN ('" .. base_key .. "', '" .. vendored_key .. "') AND substr(value || char(10), 1, length(?2) + 1) = ?2 || char(10)",
    { text(signature), text(standing) })
  if not updated then return false, tostring(why) end
  return true, ""
end

--- Fills `aside`, attached as `out`, from a copy of the projection at `out_path` that [`reusable`] found, with the rows
--- that name the core rewritten to this write's: those `project` carries from the working database and those it
--- records ([`carried_meta`], [`written_meta`]). The copy is made holding the rebuild lock, where no other run writes
--- the file; one whose `projected_code` moved meanwhile is refused.
local function reuse(handle: work.Handle, out_path: string, aside: string, result: importer.Result,
                     signature: string, by: string, code_signature: string): boolean, string
  local db = handle.db
  local bytes, read_why = Fs.read(out_path)
  if bytes == nil then return false, tostring(read_why) end
  -- `VACUUM out INTO` writes its source's schema cookie (bytes 41 to 44 of the header) plus one: the copy is one vacuum
  -- on from the database a whole write fills and vacuums, so one is taken back, and the file made is that write's.
  local b1, b2, b3, b4 = string.byte(bytes, 41, 44)
  if b1 == nil or b2 == nil or b3 == nil or b4 == nil then
    return false, out_path .. ": the projection is too short to be a database"
  end
  local cookie = (((b1 * 256 + b2) * 256 + b3) * 256 + b4 - 1) % 4294967296
  bytes = bytes:sub(1, 40) .. string.char(cookie // 16777216, (cookie // 65536) % 256, (cookie // 256) % 256,
    cookie % 256) .. bytes:sub(45)
  -- A journal a killed run left beside the copy would be rolled back into it as it is attached.
  for _, suffix in ipairs({ "", "-journal", "-wal", "-shm" }) do
    local _, _ = Fs.remove(aside .. suffix)
  end
  local wrote, write_why = Fs.write(aside, bytes)
  if not wrote then return false, tostring(write_why) end
  local attached, attach_why = db:run("ATTACH DATABASE ?1 AS out", { text(aside) })
  if not attached then return false, tostring(attach_why) end
  local stands, _ = db:rows("SELECT count(*) FROM out.meta WHERE key = 'projected_code' AND value = ?1",
    { text(code_signature) })
  if not holds(stands) then
    return false, out_path .. ": the projection moved while this write waited for the rebuild lock"
  end
  local dropped, drop_why = db:exec("DELETE FROM out.meta WHERE key IN " .. carried_meta ..
      " OR key IN " .. written_meta)
  if not dropped then return false, tostring(drop_why) end
  local carried, carry_why = db:exec(
    "INSERT INTO out.meta (key, value) SELECT key, value FROM main.meta WHERE key IN " .. carried_meta)
  if not carried then return false, tostring(carry_why) end
  local recorded, record_why = db:run(
    "INSERT INTO out.meta (key, value) VALUES ('projected', ?1), ('written_by', ?2), ('compiled_by', ?3), " ..
      "('projected_code', ?4)", { text(signature), text(by), text(result.tool), text(code_signature) })
  if not recorded then return false, tostring(record_why) end
  return true, ""
end

--- Takes the project's rebuild lock for a write of `out`, waiting for it unless `reader` ([`writer.write_result`])
--- asks, and returns whether this call took it: false where `out` is outside the build directory, or the lock is held
--- by this run already. Nil where it could not be taken, with "" where another run holds it and `reader` waits for none.
local function hold_lock(handle: work.Handle, out: string, reader: string?): boolean?, string
  if not Fs.within(out, build_paths.resolve(handle.root).directory) then return false, "" end
  if reader ~= nil then return rebuild_lock.try_hold(handle.root, "write", reader) end
  return rebuild_lock.hold(handle.root, "write", out)
end

--- Writes an already-compiled result into a fresh host-independent database
--- and leaves it at `out`, unless the file there already is that projection.
--- The attached in-memory projection is filled before the working transaction
--- ends, so a later build cannot change the rows this result publishes. Only
--- vacuuming and publication wait for the rebuild lock, with no transaction
--- held that its holder may need. The caller keeps the compile transaction
--- open until this call; a repeat write of an ended run is valid only while
--- its result still matches the working rows. `tree_code` says this process
--- runs the tree's own code
--- though its fingerprint is not the tree's (`running`). `library`: in a project, the standard library its links
--- may name, in place of the running binary's ([`link_index.running`]). `reader` is the verb of a lookup's build
--- ([`rebuild.here`]), which waits for no run holding the rebuild lock: where one does, it leaves the projection
--- there as it is, says so once ([`rebuild_lock.try_hold`]), and returns true. `lean`: for a stale tool's rebuild
--- whose writer is not the tree's ([`internal.build.reboot`]): the tool it writes builds itself again at once with
--- the tree's writer, so this write holds only what that tool runs on, its code, declarations and meta, and leaves
--- out what a reader asks for (the docs, uses, links, examples, catalog, bill of materials, roots and places). It
--- is signed apart ([`lean_signature`]) and marked ([`writer.lean_key`]), so no write takes it for a whole one.
function writer.write_result(handle: work.Handle, out: string,
                             result: importer.Result, tree_code?: boolean,
                             library?: link_index.Library, reader?: string, lean?: boolean): boolean, string
  reader_held = false
  last_signed = ""
  last_links = ""
  last_rows = ""
  local db = handle.db
  -- The modules a build refused or left out have no rows in what it writes; those a tree's own projection lacks are
  -- kept beside it ([`internal.build.left_rows`]).
  local partial = #result.left_out > 0 or #result.refused > 0
  local layout = build_paths.under(handle.dir)
  local is_projection = out == layout.projection
  local apart = result.apart
  if is_projection and apart ~= nil then
    return false, "a build that left out " .. tostring(#apart) .. " modules is no projection of the tree"
  end
  if not handle.inside then
    local begun, begin_trouble = work.begin(handle)
    if not begun then return false, begin_trouble end
  end
  local identities, identity_trouble = identity.record_identities(handle.db)
  if identities == nil then
    return false, identity_trouble
  end
  local by, by_trouble = running(handle, identities, tree_code == true)
  if by == nil then
    return false, by_trouble
  end
  local pending, pending_trouble = pending_links(handle, library, running_linker(identities, by))
  if pending == nil then
    return false, pending_trouble
  end
  local signature, sign_trouble = signed(handle, result, pending, by)
  if signature == nil then
    return false, sign_trouble
  end
  if lean == true then
    signature = lean_signature(signature)
  end
  if apart ~= nil then
    signature = part_signature(signature)
  end
  local rows = run_inputs.digest(db) or ""
  if projected_signature(out) == signature then
    local committed, commit_trouble = work.commit(handle)
    if not committed then return false, commit_trouble end
    last_signed = signature
    last_links = pending.digest
    last_rows = rows
    if is_projection and not partial then
      LeftRows.drop(layout)
    elseif is_projection and LeftRows.outdated(db, layout) then
      -- A module left out is in no signature, so its file may be gone while the projection stands.
      local took, _ = hold_lock(handle, out, reader)
      if took ~= nil then
        local _, _ = LeftRows.again(db, layout, pending)
        if took then rebuild_lock.release() end
      end
    end
    return true, ""
  end
  -- What the projection holds less the rows that name the core, for a write by the tree's own writer: a C-only edit
  -- reuses the projection there rather than writing it again ([`reusable`]).
  local code_signature = ""
  -- A lean write's file is no projection to reuse: it records no code signature.
  if by == identities.writer and lean ~= true then
    local code, code_trouble = identity.writer_code(db)
    if code == nil then return false, code_trouble end
    local code_signed_as, code_sign_trouble = code_signed(handle, result, pending, code)
    if code_signed_as == nil then return false, code_sign_trouble end
    code_signature = code_signed_as
  end
  local standing = reusable(handle, out, code_signature)
  local reusing = standing ~= ""
  if reusing then
    local committed, commit_trouble = work.commit(handle)
    if not committed then return false, commit_trouble end
  else
    local attached, attach_trouble = db:exec("ATTACH ':memory:' AS out")
    if not attached then return false, tostring(attach_trouble) end
    -- The file there, if it is a projection, is the base of the write ([`usable_base`]).
    local based = false
    local there_status, _ = Fs.status(out)
    local there = there_status ~= nil and there_status.exists
    if there == true then
      local joined, _ = db:run("ATTACH DATABASE ?1 AS prev", { text(out) })
      based = joined == true
    end
    local projected, project_trouble = project(handle, result, pending, signature, by, based, code_signature,
      lean == true)
    if not projected then
      local _, _ = work.rollback(handle)
      local _, _ = db:exec("DETACH out")
      if based then
        -- A base that passed [`usable_base`] yet cannot be read to its end (a page of it damaged) would fail every
        -- write after this one the same way, since only a write that fills the rows whole replaces it.
        local checked, _ = db:rows("PRAGMA prev.quick_check(1)")
        local intact = says(checked, "ok")
        local _, _ = db:exec("DETACH prev")
        if not intact then
          local _, _ = Fs.remove(out)
        end
      end
      return false, project_trouble
    end
    local committed, commit_trouble = work.commit(handle)
    if based then
      local _, _ = db:exec("DETACH prev")
    end
    if not committed then
      local _, _ = db:exec("DETACH out")
      return false, commit_trouble
    end
  end

  -- Written aside under `out`'s one fixed `.building` name, which no
  -- other run writes meanwhile: a projection in the build directory --
  -- the project's own, or the checked boot's beneath it -- is written
  -- holding the project's rebuild lock, the one lock of that directory,
  -- which a `cosmic test` run and a rebuild of the tool hold already,
  -- and a boot's bridge is handed by the `bin/zig build` that holds it.
  -- Taken only now, with the working database's transaction ended
  -- above, so a holder waiting for that database is not waited on in
  -- turn. A reader takes it only where it is free: the run holding it
  -- writes a projection of its own.
  local took, lock_trouble = hold_lock(handle, out, reader)
  if took == nil then
    local _, _ = db:exec("DETACH out")
    if reader ~= nil and lock_trouble == "" then
      reader_held = true
      return true, ""
    end
    return false, lock_trouble
  end
  local _, _ = Fs.remove(out .. ".building")
  local ok, trouble = true, ""
  if reusing then
    ok, trouble = reuse(handle, out, out .. ".reusing", result, signature, by, code_signature)
  end
  -- Kept only for what reads the documentation, so a failure costs the modules left out their pages, not the write.
  if ok and partial and is_projection then
    local _, _ = LeftRows.keep(db, layout, pending)
  end
  if ok then
    local vacuumed, vacuum_why = db:run("VACUUM out INTO ?1", { text(out .. ".building") })
    ok, trouble = vacuumed == true, if vacuumed then "" else tostring(vacuum_why) end
  end
  local _, _ = db:exec("DETACH out")
  if reusing then
    local _, _ = Fs.remove(out .. ".reusing")
  end
  if ok then
    local rename_ok, rename_why = Fs.rename(out .. ".building", out)
    ok, trouble = rename_ok == true, if rename_ok then "" else tostring(rename_why) end
  end
  -- Recorded only once the reused projection stands at `out`: a write that stopped short leaves the record naming the
  -- projection still there.
  if ok and reusing then
    ok, trouble = rebase(handle, standing, signature)
  end
  if ok and is_projection and not partial then LeftRows.drop(layout) end
  if took then
    rebuild_lock.release()
  end
  if not ok then
    return false, tostring(trouble)
  end
  last_signed = signature
  last_links = pending.digest
  last_rows = rows
  return true, ""
end

--- Writes `result` to `out` as [`writer.write_result`] does, for a build
--- that holds no rebuild lock, begun at `started` (monotonic ns), that
--- staged `staged`. Its row in `builds` ([`work.record`]) goes in with
--- the commit, timed to it, so the build writes nothing to the working
--- database after: a run of another schema that removes the file once
--- the locks are free ([`work.try_open_remaking`]) takes none of the
--- build's rows with it but what it means to. Only a write that fails
--- once committed records so after. `reader` is as
--- [`writer.write_result`] takes it.
function writer.write_recorded(handle: work.Handle, out: string, result: importer.Result,
                               started: integer, staged: work.Staged,
                               reader?: string): boolean, string
  local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled,
    result.cached, "PASS")
  local written, trouble = writer.write_result(handle, out, result, nil, nil, reader)
  if not written then
    local _, _ = work.record(handle, clock.elapsed_ms(started), staged, result.compiled,
      result.cached, "FAIL")
    return false, trouble
  end
  return true, ""
end

--- Whether the projection `whole` is of cosmic's own tree, whose program is the tool ([`identity.tool_main`]): only there
--- are files apart from the tool ([`identity.apart_from_tool`]); a fixture's tree of flat modules at its root is carried
--- whole.
local tool_tree <const> = "EXISTS (SELECT 1 FROM whole.modules WHERE path = '" .. identity.tool_main .. "')"

--- The modules a projection holds that the tool built from it does not
--- carry: its tests and examples, and the CI driver's modules under `ci/`,
--- which run on the pinned release from a copy ([`identity.is_tool`]'s
--- `not_carried`), and the files at the root and the apps under `cmd/` but `cmd/cosmic/`
--- ([`identity.apart_from_tool`]). A module a carried one requires is
--- carried anyway, since the tool could not load without it ([`apart_required`] refuses that of a file apart from the
--- tool, whose edits move no fingerprint). A module's
--- kind is only its file name. Each statement below names `dropped` from
--- this, so a row is left out only for being about one.
local dropped_modules <const> =
  "WITH RECURSIVE carried(path) AS (" ..
  "SELECT path FROM whole.modules WHERE kind NOT IN ('test', 'example') AND file NOT GLOB 'ci/*' " ..
  "AND NOT (" .. identity.apart_from_tool_sql("file") .. " AND " .. tool_tree .. ") " ..
  "UNION SELECT i.requires FROM whole.imports i " ..
  "JOIN carried c ON i.path = c.path), " ..
  "dropped(path) AS (SELECT path FROM whole.modules " ..
  "EXCEPT SELECT path FROM carried) "

--- The files apart from the tool ([`identity.apart_from_tool`]) that a carried module requires all the same, by
--- `dropped_modules`'s `carried`: the tool would carry them, but an edit to one moves no fingerprint, so the tool would
--- go stale without saying so.
local apart_required <const> = dropped_modules ..
  "SELECT file FROM whole.modules WHERE path IN carried AND " .. identity.apart_from_tool_sql("file") .. " AND " ..
  tool_tree .. " ORDER BY file"

--- The condition under which a doc row `d` of a library module that is
--- not public (`internal.cosmic.*`, or a closed directory's own) is a
--- type a public declaration names -- [`sqlite.Handle`] -- or is declared
--- under one ([`Handle.close`]), at any depth ([`symbols.named_types`]).
--- [`symbols.shown_docs`] still hides these rows from every public query;
--- only the resolution of that declaration's page ([`cosmic.doc`]) reads
--- them.
local carried_internal_types =
  LibraryNames.where("d.module") .. " AND d.module NOT IN (SELECT path FROM main.public_modules) AND " ..
  "d.id IN (" .. symbols.named_types("whole.", symbols.public_only("p.module", true)) .. ")"

--- Copies a projection's rows into a fresh schema of the same shape,
--- leaving out each row `dropped_modules` names. Both schemas come from
--- [`internal.build.schema`], so `*` names the same columns in the same order. A
--- rowid table's `id` is assigned again, in the projection's order.
local carry: {string} = {
  -- Every row of the projection's `meta` but the mark of a part of the tree ([`writer.part_key`]), which only leaves
  -- out what no tool carries, and `projected` and `projected_code`, which sign
  -- the whole projection, tests and examples among it: carried, they would
  -- move the tool's bytes with an edit to a test, which the tool does not
  -- carry (see [`writer.carried`]).
  "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key NOT IN ('projected', 'projected_code', '" .. writer.part_key .. "') " ..
    "ORDER BY key",
  -- The tool's main is cmd/cosmic's, which the projection's `main` need not name: that is the last main the tree
  -- compiled, and an app under cmd/ beside it ([`identity.apart_from_tool`]) compiles after it.
  "UPDATE main.meta SET value = '" .. identity.tool_main .. "' WHERE key = 'main' AND " .. tool_tree,
  dropped_modules .. "INSERT INTO main.modules SELECT * FROM whole.modules " ..
    "WHERE path NOT IN dropped ORDER BY path",
  dropped_modules .. "INSERT INTO main.imports SELECT * FROM whole.imports " ..
    "WHERE path NOT IN dropped AND requires NOT IN dropped " ..
    "ORDER BY path, requires",
  dropped_modules .. "INSERT INTO main.decl_imports SELECT * FROM whole.decl_imports " ..
    "WHERE path NOT IN dropped ORDER BY path, requires",
  dropped_modules .. "INSERT INTO main.bound SELECT * FROM whole.bound " ..
    "WHERE path NOT IN dropped ORDER BY path, name",
  "INSERT INTO main.decls SELECT * FROM whole.decls ORDER BY path",
  -- First of what reads it: each statement below that asks for a public
  -- module ([`symbols.public_only`]) asks this table.
  dropped_modules .. "INSERT INTO main.public_modules SELECT path FROM whole.public_modules " ..
    "WHERE path NOT IN dropped ORDER BY path",
  "INSERT INTO main.stubs SELECT * FROM whole.stubs ORDER BY path",
  "INSERT INTO main.places SELECT * FROM whole.places ORDER BY module, ordinal",
  "INSERT INTO main.members SELECT * FROM whole.members ORDER BY module, ordinal",
  "INSERT INTO main.origins SELECT * FROM whole.origins ORDER BY module",
  "INSERT INTO main.payload SELECT * FROM whole.payload ORDER BY program, path",
  "INSERT INTO main.zoneinfo (name, data) SELECT name, data FROM whole.zoneinfo " ..
    "ORDER BY name",
  "INSERT INTO main.web_assets SELECT * FROM whole.web_assets ORDER BY name",
  "INSERT INTO main.components SELECT * FROM whole.components ORDER BY name",
  "INSERT INTO main.notices SELECT * FROM whole.notices ORDER BY component, ordinal",
  "INSERT INTO main.ca_roots SELECT * FROM whole.ca_roots ORDER BY sha256",
  "INSERT INTO main.ca_revoked SELECT * FROM whole.ca_revoked ORDER BY rowid",
  -- Outside cosmic's own tree, `cosmic docs`, `cosmic uses` and a
  -- compile's hints read the tool's rows only for the public standard
  -- library ([`symbols.public_only`]). Inside it they read the tree's own
  -- projection first, and find nothing for `build.*` until a build has
  -- written one. So a doc row about any other module is carried only as an
  -- internal type a public alias names.
  --
  -- A user guide ([`symbols.guide_module`]) is a generated test module, so
  -- `dropped` names it, but its own row -- the guide's prose -- is what
  -- `cosmic docs quickstart` shows.
  --
  dropped_modules ..
    "INSERT INTO main.docs (module, symbol, source_symbol, exported, " ..
    "kind, signature, text, file, line) SELECT module, symbol, " ..
    "source_symbol, exported, kind, signature, text, file, line " ..
    "FROM whole.docs d WHERE (d.symbol = '' AND " ..
    symbols.guide_module("d.module") .. ") OR (module NOT IN dropped AND (" ..
    symbols.public_only("d.module", true) ..
    " OR " ..
    carried_internal_types .. ")) ORDER BY id",
  dropped_modules .. "INSERT INTO main.uses SELECT * FROM whole.uses u " ..
    "WHERE module NOT IN dropped AND from_module NOT IN dropped AND " ..
    symbols.public_only("u.module", true) .. " AND " ..
    symbols.public_only("u.from_module", true) ..
    " ORDER BY module, symbol, from_module, line",
  -- A link to a symbol, where both ends are the public standard
  -- library's, as a use is; a link to a file names one of cosmic's own
  -- tree, which a project does not have.
  dropped_modules .. "INSERT INTO main.links SELECT * FROM whole.links l " ..
    "WHERE kind = 'symbol' AND module NOT IN dropped AND from_module NOT IN dropped AND " ..
    symbols.public_only("l.module", true) .. " AND " ..
    symbols.public_only("l.from_module", true) ..
    " ORDER BY module, symbol, path, anchor, from_file, line, column",
  dropped_modules .. "INSERT INTO main.examples (module, name, text, file, " ..
    "line, source) SELECT module, name, text, file, line, source " ..
    "FROM whole.examples e WHERE module NOT IN dropped AND " ..
    symbols.public_only("e.module", true) .. " ORDER BY id",
  dropped_modules .. "INSERT INTO main.catalog (kind, module, symbol, " ..
    "message, text, file, line) SELECT kind, module, symbol, message, " ..
    "text, file, line FROM whole.catalog WHERE module NOT IN dropped " ..
    "ORDER BY id",
}

--- Writes at `out` the database the tool built from the projection at
--- `whole` carries: the projection without the tree's own tests and
--- examples, which `cosmic test` loads from the projection itself and a
--- release has no use for, and with only the public standard library's
--- docs, uses, links and examples, the only ones a reader asks the tool for
--- (see `carry`). Like the projection, it is a function of
--- its input alone: a fresh schema, filled in one order, vacuumed.
--- Its `meta` is the projection's but for `projected`, which signs the
--- whole projection it came from, not these rows: a tool that carried it
--- would move with an edit to a test or an example, which it leaves out,
--- and so would everything keyed by its bytes (CI's fixtures, keyed by
--- the product they run). Nothing needs it from a tool: internal.build.writer
--- reads it from a projection it wrote, and internal.build.reboot's `replaced`
--- tells a rebuilt tool apart by `boot_hash`, `written_by`,
--- `compiled_by` and the row that binds its stamps, one of which every
--- rebuild or restamp moves.
---
--- `finish`, where given, is run on the filled database before it is
--- vacuumed, to add what its caller works out of the rows themselves: a
--- tool's stamps ([`internal.build.stamps`]'s `fill`), which this module does not
--- require, since working them out takes the code they name.
function writer.carried(whole: string, out: string,
                        finish?: function(db: Sqlite.Handle): boolean, string): boolean, string
  local function fill(db: schema.Build): boolean, string
    local attached, attach_trouble = db:run(
      "ATTACH DATABASE ?1 AS whole", { text(whole) })
    if not attached then
      return false, tostring(attach_trouble)
    end
    local apart, apart_trouble = db:rows(apart_required)
    if apart == nil then
      local _, _ = db:exec("DETACH whole")
      return false, tostring(apart_trouble)
    end
    if #apart > 0 then
      local _, _ = db:exec("DETACH whole")
      local files: mut {string} = {}
      for _, row in ipairs(apart) do
        files[#files + 1] = row:text(1)
      end
      return false, "a module the tool carries requires " .. table.concat(files, ", ") ..
        ", which the tool is not made of (a file at the root, or an app under cmd/ but cmd/cosmic/); " ..
        "move it under a tree the tool is made of, such as cosmic/ or internal/build/"
    end
    local made, refused = db:transact(function(): (true) | (nil, Failure)
      for _, statement in ipairs(carry) do
        local ok, failure = db:exec(statement)
        if not ok then
          return nil, Failure.new(tostring(failure))
        end
      end
      for _, statement in ipairs(schema.rebuild("main.")) do
        local ok, failure = db:exec(statement)
        if not ok then
          return nil, Failure.new(tostring(failure))
        end
      end
      return true
    end)
    local _, _ = db:exec("DETACH whole")
    if not made then
      return false, tostring(refused)
    end
    -- What a project's projection signs of this tool's library ([`link_index.running`]).
    local library, library_trouble = link_index.library_digest(db)
    if library == nil then return false, library_trouble end
    local recorded, record_trouble = db:run("INSERT OR REPLACE INTO meta (key, value) VALUES (?1, ?2)",
      { text(link_index.library_key), text(library) })
    if not recorded then return false, tostring(record_trouble) end
    if finish ~= nil then
      local finished, finish_trouble = finish(db)
      if not finished then
        return false, finish_trouble
      end
    end
    local _, _ = Fs.remove(out .. ".building")
    local vacuumed, vacuum_trouble = db:run("VACUUM INTO ?1",
      { text(out .. ".building") })
    if not vacuumed then
      return false, tostring(vacuum_trouble)
    end
    local moved, move_why = Fs.rename(out .. ".building", out)
    if not moved then return false, tostring(move_why) end
    return true, ""
  end
  local opened, open_trouble = Sqlite.memory()
  if opened == nil then
    return false, tostring(open_trouble)
  end
  local db, hold_trouble = schema.hold(opened)
  if db == nil then
    local _, _ = opened:close()
    return false, tostring(hold_trouble)
  end
  local ok, trouble = fill(db)
  local _, _ = db:close()
  if not ok then
    return false, trouble
  end
  return true, ""
end

--- Writes at `out` the tool's database `database` (its bytes, as [`writer.carried`] wrote it) with `finish` run on it
--- again: a tool's stamps ([`internal.build.stamps`]'s `fill`), worked out by the code of the tool that carries the database,
--- where the tool that wrote it ran other stamping code and wrote none. It is [`writer.carried`] of that database, which
--- holds what [`writer.carried`] keeps and so keeps all of it, so the bytes are the ones [`writer.carried`] writes from
--- the projection the database came from with `finish` run by this code, as a boot's are. False and why where it
--- cannot be written.
function writer.restamped(database: string, out: string,
                          finish: function(db: Sqlite.Handle): boolean, string): boolean, string
  local unstamped = out .. ".unstamped"
  local _, _ = Fs.remove(unstamped)
  local put, put_trouble = Fs.write(unstamped, database)
  if not put then
    local _, _ = Fs.remove(unstamped)
    return false, tostring(put_trouble)
  end
  local ok, trouble = writer.carried(unstamped, out, finish)
  local _, _ = Fs.remove(unstamped)
  if not ok then return false, trouble end
  return true, ""
end

return writer
