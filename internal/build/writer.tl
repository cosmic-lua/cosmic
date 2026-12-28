--- Writes a compiled tree out as the shipped database.
---
--- `cosmic.db` is a projection of the working database. The writer attaches a fresh schema in memory, fills it in one
--- transaction with queries over rows the build already holds, and writes it with `VACUUM INTO`, so a second build of
--- the same tree is byte-identical. The rows are:
---
--- - this run's plan joined to the inputs and compiles it names
--- - the declarations a checker needs to build a tree against this tree
--- - the time zones the working database holds (cosmic's own tree only)
--- - a project's static assets
---
--- [`internal.build.closure_store`] derives a test module's import-closure store from the projection, apart from this
--- module, for a sandboxed worker to use in place of the projection. An edit here that leaves every store's bytes
--- unchanged moves no store's address.

local AnalysisSchema = require("lang.analysis_schema")
local build_paths = require("internal.build.paths")
local CheckerDeclarations = require("lang.checker_declarations")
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
local positions = require("lang.positions")
local symbols = require("internal.cosmic.symbols")
local work = require("internal.build.work")
local bind = require("internal.build.bind")
local rebuild_lock = require("internal.build.rebuild_lock")
local run_inputs = require("internal.build.run_inputs")
local LibraryNames = require("internal.cosmic.library_names")

local record writer
  --- What a write signed ([`writer.signed`]).
  record Signed
    --- The projection's signature (`meta`'s `projected`), or "" if the write ended with no signature.
    signature: string
    --- The digest of the links the write signed ([`link_index.pending`]).
    links: string
    --- The digest of the working rows the projection was made from ([`run_inputs.digest`]), taken before the write's
    --- transaction ended, or "" if there is no digest.
    rows: string
  end

  --- The `meta` key that a lean write ([`writer.write_result`]'s `lean`) adds to its projection and the tool carries.
  --- A tool with this key holds none of what a reader asks for. It rebuilds itself before serving a reader
  --- ([`internal.build.reboot`]), or prints only help if it cannot.
  lean_key: string
  --- The `meta` key that marks a projection written from part of the tree ([`importer.Result`]'s `apart`), storing
  --- how many modules the projection lacks. No tool carries this key. A tool is written from every module it carries.
  part_key: string
end

writer.lean_key = "lean"
writer.part_key = "part"

local text = bind.text
local blob = bind.blob

--- Returns `yes` if `flag` is true, otherwise `no`.
local function choose(flag: boolean, yes: string, no: string): string
  if flag then
    return yes
  end
  return no
end

--- Returns the signature recorded inside the projection at `path`, or `""` if there is no trusted signature (no file
--- at `path`, a file that is not a database, or a database with no `projected` row). The signature is read from the
--- file itself rather than a record kept elsewhere, so a file that drifted from that record is never mistaken for
--- what it describes.
local function projected_signature(path: string): string
  local handle, _ = Sqlite.open(path)
  if handle == nil then
    return ""
  end
  -- A file another tool wrote may hold its signature as a value of any type.
  local row, _ = handle:one("SELECT value FROM meta WHERE key = 'projected'")
  local _, _ = handle:close()
  if row == nil then
    return ""
  end
  return row:as_text(1) or ""
end

--- SQL expression identifying the core whose `deflate` produced a row of `deflated` by its image hash
--- ([`internal.build.identity`]'s `image_hash`), which holds its compressor. A core whose compressor changed never
--- serves another core's bytes.
local deflating_core <const> =
  "coalesce((SELECT lower(hex(value)) FROM meta WHERE key = 'image_hash'), '')"

--- Fills `deflated` with the compressed text of each source a projection carries that `deflated` does not yet hold,
--- and drops rows that no input names or that another core compressed. A source is identified by its SHA-256, so a
--- row is never stale: an edited file is a different source and is compressed once. Compressing all sources on every
--- write takes about 0.6 s for cosmic's own tree.
local fill_deflated <const> =
  "INSERT OR IGNORE INTO deflated (source_hash, core, data) " ..
  "SELECT i.source_hash, " .. deflating_core .. ", deflate(i.source) FROM inputs i " ..
  "WHERE (" .. AnalysisSchema.declaration("i.kind") .. " OR i.path IN (SELECT path FROM plan)) AND NOT EXISTS " ..
  "(SELECT 1 FROM deflated d WHERE d.source_hash = i.source_hash AND d.core = " ..
  deflating_core .. ") GROUP BY i.source_hash"

--- Reassigns `deflated` and `compressed` rows produced by a base's core ([`usable_base`]) to this write's core. The
--- two cores compress identically.
local take_compressed <const>: {string} = {
  "UPDATE deflated SET core = " .. deflating_core .. " WHERE core <> " .. deflating_core .. " AND core = " ..
    "(SELECT lower(hex(value)) FROM prev.meta WHERE key = 'image_hash')",
  "UPDATE compressed SET core = " .. deflating_core .. " WHERE core <> " .. deflating_core .. " AND core = " ..
    "(SELECT lower(hex(value)) FROM prev.meta WHERE key = 'image_hash')",
}

local prune_deflated <const> =
  "DELETE FROM deflated WHERE core <> " .. deflating_core ..
  " OR source_hash NOT IN (SELECT source_hash FROM inputs)"

--- Fills `kept_bytecode` with the `string.dump` chunk of each compile the plan names that `kept_bytecode` does not
--- yet hold, and drops rows that no plan key names. A projection's modules read their bytecode from `kept_bytecode`
--- by key: searching `compiled` by key reads each compared row whole, including its Lua. The compile key identifies
--- the bytecode, so a row is never stale. When `skipping` is true, modules supplied by a base
--- ([`insert_modules_reusing`]) are left out.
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

--- The shipped modules: this run's plan joined to the non-declaration inputs it names and the compiles it found or
--- made, alongside each test or example module's own names.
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

--- Returns the SQL for the import edges of shipped modules: what each planned module requires, kept if the required
--- name is itself a planned module. When `own` is false, a project also keeps its edges to the standard library
--- (whose modules only the binary holds), so a closure ([`Store.closure`]) from a project's module reaches what it
--- requires there. Only public `cosmic.*` names are kept, because a project's module may require no other.
local function insert_imports(own: boolean): string
  local library = if own then "" else
    " OR r.name GLOB 'cosmic.*'" end
  return "INSERT OR IGNORE INTO out.imports (path, requires) " ..
    "SELECT p.path, r.name FROM plan p " ..
    "JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
    "JOIN requires r ON r.source_hash = i.source_hash " ..
    "WHERE (r.name IN (SELECT path FROM plan)" .. library .. ") ORDER BY p.path, r.ordinal"
end

--- Every import edge of the source the checker reads for a planned module or a declaration
--- ([`internal.build.schema`]'s `decl_imports`), including edges to names the plan does not hold. Each path also gets
--- a row with an empty name, so a path with no edges can be distinguished from a path the table does not contain.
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

--- The names each planned module and each declaration binds to a module ([`internal.build.syntax_analyzer`]'s
--- `Bound`), kept regardless of the target module: a project's modules bind standard-library modules.
local insert_bound =
  "INSERT OR IGNORE INTO out.bound (path, name, requires) " ..
  "SELECT m.path, b.name, b.module " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs " ..
  "WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN bound b ON b.source_hash = i.source_hash ORDER BY m.path, b.name"

--- The documented symbols ([`internal.build.syntax_analyzer`]'s `DocEntry`) found while parsing each planned module
--- and each declaration ([`cosmic.sys`]'s only source is the C header it is generated from), in module order and then
--- source order. [`cosmic.doc`] decides which symbols a reader sees and shows a project only the public standard
--- library. SQLite assigns `id` in that order, so `id` is the same on every build of the same tree.
local insert_docs =
  "INSERT INTO out.docs (module, symbol, source_symbol, exported, kind, " ..
  "signature, text, file, line) " ..
  "SELECT m.path, d.symbol, d.source_symbol, d.exported, d.kind, " ..
  "d.signature, d.text, i.file, d.line " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs " ..
  "WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path " ..
  "JOIN docs d ON d.source_hash = i.source_hash ORDER BY m.path, d.ordinal"

--- Maps each line of a generated module to a line in its source file, by module path: for a guide
--- ([`internal.build.doctest`]), the guide's own line for each module line that has one; for a template, the
--- template's last line for the line past it where the generated module ends. Uses are listed under the guide's or
--- template's file, so they need a line in that file. [`fill_doc_lines`] fills this table for a write.
local make_doc_lines <const> = {
  "DROP TABLE IF EXISTS temp.doc_lines",
  "CREATE TEMP TABLE doc_lines (path TEXT NOT NULL, line INTEGER NOT NULL, doc INTEGER NOT NULL, " ..
    "PRIMARY KEY (path, line)) WITHOUT ROWID",
}

--- The line of the use `r` of the module `p` in its file `i`, given [`to_doc_line`].
local used_line <const> = "coalesce(l.doc, r.line)"

--- The join that finds the line of the use `r` in the guide or the template.
local to_doc_line <const> = "LEFT JOIN temp.doc_lines l ON l.path = p.path AND l.line = r.line"

--- Whether the use is in the source file at all: a use made by the helpers of a guide's module is on no line of the
--- guide.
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

--- The worked examples ([`internal.build.syntax_analyzer`]'s `ExampleEntry`): each `function Example.<name>()` in a
--- `<module>_example.tl` file, shipped against the module its file name pairs with. That target is a planned module
--- or a declaration (such as [`cosmic.sys`]), never a test or another example.
---
--- The file name without `_example` pairs with the longest such module name that it equals or starts with followed by
--- `_`. A module's examples can thus be split by topic: `cosmic/json_yaml_example.tl` pairs with `cosmic.json` beside
--- [`cosmic/json_example.tl`] (or with `cosmic.json_yaml` if one existed), and `cosmic/jsonx_example.tl` pairs with
--- neither.
---
--- Nothing here decides which symbol an example is for. [`cosmic.doc`] decides at read time by matching an example's
--- text and source against a symbol's name through `examples_fts`: an example calls the real function it
--- demonstrates, so the symbol's name is already in its code. `<name>` is therefore free, and two topic files may use
--- the same name. `OR IGNORE` guards `examples`'s `UNIQUE (file, name)` against a literal duplicate declaration. `k`
--- and `c` are materialized once because `inputs` is an unindexed view that each example's lookup would otherwise
--- scan again. `x` is materialized once because each use of its `module` would otherwise look the module up again.
local insert_examples =
  "WITH k AS MATERIALIZED (SELECT path, kind, file, source_hash FROM inputs " ..
  "WHERE path IN (SELECT path FROM plan) OR " .. AnalysisSchema.declaration("kind") .. "), " ..
  "c(path) AS MATERIALIZED (SELECT DISTINCT path FROM k " ..
  "WHERE kind NOT IN ('test', 'example')), " ..
  "x AS MATERIALIZED (SELECT s.file, s.source_hash, " ..
  "(SELECT c.path FROM c WHERE c.path = s.stem " ..
  "OR substr(s.stem, 1, length(c.path) + 1) = c.path || '_' " ..
  "ORDER BY length(c.path) DESC LIMIT 1) AS module " ..
  "FROM (SELECT file, source_hash, " ..
  "substr(path, 1, length(path) - length('_example')) AS stem " ..
  "FROM k WHERE kind = 'example') s) " ..
  "INSERT OR IGNORE INTO out.examples (module, name, text, file, line, " ..
  "source) " ..
  "SELECT x.module, e.name, e.text, x.file, e.line, e.source FROM x " ..
  "JOIN examples e ON e.source_hash = x.source_hash " ..
  "WHERE x.module IS NOT NULL " ..
  "ORDER BY x.module, x.file, e.line"

--- The stub ([`internal.build.syntax_stub`]) of each planned `cosmic.*` module in cosmic's own tree, where the
--- planned modules are the standard library. A project's `cosmic.*` module, if it has one, does not belong to the
--- binary. [`internal.build.pipeline`]'s `generate` has checked each stub against its source's type.
local insert_stubs =
  "INSERT INTO out.stubs (path, source) " ..
  "SELECT p.path, deflate(s.text) FROM plan p " ..
  "JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "JOIN main.stubs s ON s.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("p.path") .. " ORDER BY p.path"

--- The `places` ([`internal.build.syntax_places`]) of each planned `cosmic.*` module's source, which `modules`
--- carries as parsed. A module generated from another file (`mapped`) is not a planned module. `insert_mapped_places`
--- inserts its rows.
local insert_places =
  "INSERT INTO out.places (module, ordinal, symbol, kind, line, column, length, plain) " ..
  "SELECT p.path, l.ordinal, l.symbol, l.kind, l.line, l.column, l.length, l.plain FROM plan p " ..
  "JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "JOIN main.places l ON l.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("p.path") .. " ORDER BY p.path, l.ordinal"

--- The `members` ([`internal.build.syntax_members`]) of each planned `cosmic.*` module's source, with the doc comment
--- text of the matching symbol (`docs`' `source_symbol`, the longest if two exist) in `doc`, matching how the working
--- database reads them for a text ([`internal.build.lsp.source`]'s `read_members`). A module generated from another
--- file (`mapped`) has no `members`. The longest doc for each symbol is found once by grouping (SQLite takes the row
--- of the `max`) and joined. A subquery per member would scan its module's docs for each member, taking about 0.35 s
--- per build.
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

--- The places of each `cosmic.*` module generated from a header (`origin` `syscalls`: [`cosmic.sys`] and the raw
--- process and socket tables), which are not planned modules. Each place uses the header lines from its `-- line` map
--- ([`internal.build.syntax_derivation`]'s `origin_lines`), beside `insert_origins`'s text of that header.
local insert_mapped_places =
  "INSERT INTO out.places (module, ordinal, symbol, kind, line, column, length, plain) " ..
  "SELECT i.path, l.ordinal, l.symbol, l.kind, l.line, l.column, l.length, l.plain FROM inputs i " ..
  "JOIN main.places l ON l.source_hash = i.source_hash " ..
  "WHERE " .. LibraryNames.where("i.path") .. " AND i.origin = 'syscalls' ORDER BY i.path, l.ordinal"

--- The header that each module in `insert_mapped_places` is generated from, as the stage read it.
local insert_origins =
  "INSERT INTO out.origins (module, file, sha256, source) " ..
  "SELECT i.path, i.file, f.sha256, deflate(f.data) FROM inputs i JOIN main.files f ON f.path = i.file " ..
  "WHERE " .. LibraryNames.where("i.path") .. " AND i.origin = 'syscalls' ORDER BY i.path"

--- Each planned `cosmic.*` module that `insert_stubs` found no stub for.
local unstubbed_modules =
  "SELECT p.path FROM plan p JOIN inputs i ON i.path = p.path AND i.kind = 'module' " ..
  "WHERE " .. LibraryNames.where("p.path") .. " AND p.path NOT IN (SELECT path FROM out.stubs) " ..
  "ORDER BY p.path"

--- The catalog entries ([`internal.build.syntax_analyzer`]'s `CatalogEntry`) found while parsing each planned module:
--- every literal `return nil, ...` under a top-level function. When `text` is NULL, as it is here, the guidance a
--- match prints is a line naming that function ([`Errors.guidance`]). SQLite assigns `id` in this SELECT's
--- deterministic order, which is the same on every build.
local insert_catalog_extracted =
  "INSERT INTO out.catalog (kind, module, symbol, message, text, file, " ..
  "line) SELECT 'error', p.path, c.symbol, c.message, NULL, " ..
  "i.file, c.line FROM plan p JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
  "JOIN catalog c ON c.source_hash = i.source_hash " ..
  "ORDER BY p.path, c.ordinal"

--- A write that starts from the projection already at `out` ([`usable_base`]) reuses a module's rows from that base
--- if the module is unchanged, and fills the rest from the working database as a fresh write does. `reused` is the
--- temporary table of unchanged modules: those whose file, kind, source and key match the base. Every row carried
--- from the base matches what the full statement would write, because each row is a function of the fields `reused`
--- checks and the identities [`usable_base`] checks. Each statement below mirrors its full counterpart, using the
--- base's rows for the modules in `reused`. Docs are reused from the base if edits changed only their line numbers
--- ([`find_docs_stand`]), and are written whole ([`insert_docs`]) otherwise: their ids count them all.
local reused_modules <const> = "(SELECT path FROM temp.reused)"

local make_reused <const> = {
  "DROP TABLE IF EXISTS temp.reused",
  "CREATE TEMP TABLE reused (path TEXT PRIMARY KEY) WITHOUT ROWID",
  "INSERT INTO temp.reused (path) SELECT p.path FROM plan p " ..
    "JOIN inputs i ON i.path = p.path AND " .. AnalysisSchema.not_declaration("i.kind") .. " " ..
    "JOIN prev.modules r ON r.path = p.path AND r.file = i.file AND r.kind = i.kind " ..
    "AND r.source_hash = CAST(i.source_hash AS BLOB) AND r.key = CAST(p.key AS BLOB)",
}

--- The modules query for a write that starts from a base. Values not taken from the base are looked up by subquery,
--- whereas a join would look up every module. Searching `compiled` by key reads each compared row whole, including
--- the Lua and bytecode, which takes about 0.2 s for cosmic's own tree.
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

--- The uses of unchanged modules: each is a row of the base, whichever of the two statements above wrote it. Every
--- row of the base is copied into the empty table, and rows for other modules are deleted. SQLite copies a whole
--- table record by record without reading into it, in a third of the time that filtering the rows takes. No
--- declaration is reused, so declaration rows are deleted too and read again ([`insert_declared_requires`]).
local carry_uses <const>: {string} = {
  "INSERT INTO out.uses SELECT * FROM prev.uses",
  "DELETE FROM out.uses WHERE from_module NOT IN " .. reused_modules,
}

--- The modules and declarations whose docs may differ from the base, stored in `temp.docs_moved`: those that are not
--- reused. `prev.decls` does not record which file a declaration came from, while `prev.docs` does.
local make_docs_moved <const>: {string} = {
  "DROP TABLE IF EXISTS temp.docs_moved",
  "CREATE TEMP TABLE docs_moved (path TEXT PRIMARY KEY) WITHOUT ROWID",
  "INSERT INTO temp.docs_moved (path) SELECT path FROM plan WHERE path NOT IN " .. reused_modules ..
    " UNION SELECT i.path FROM inputs i LEFT JOIN deflated d ON d.source_hash = i.source_hash AND d.core = " .. deflating_core ..
    " LEFT JOIN prev.decls r ON r.path = i.path WHERE " .. AnalysisSchema.declaration("i.kind") .. " AND (r.source IS NOT d.data OR " ..
    "EXISTS (SELECT 1 FROM prev.docs b WHERE b.module = i.path AND b.file <> i.file))",
}

--- The docs of `temp.docs_moved` as this write would insert them and as the base holds them, each with its position
--- within its module: every column of a row except its line and id.
local docs_now <const> = "SELECT i.path AS module, d.symbol, d.source_symbol, d.exported, d.kind, d.signature, d.text, " ..
  "i.file AS file, row_number() OVER (PARTITION BY i.path ORDER BY d.ordinal) AS place, d.line AS line " ..
  "FROM temp.docs_moved m JOIN inputs i ON i.path = m.path JOIN main.docs d ON d.source_hash = i.source_hash"
local docs_then <const> = "SELECT module, symbol, source_symbol, exported, kind, signature, text, file, " ..
  "row_number() OVER (PARTITION BY module ORDER BY id) AS place, id FROM prev.docs WHERE module IN (SELECT path FROM temp.docs_moved)"
local docs_columns <const> = "module, symbol, source_symbol, exported, kind, signature, text, file, place"

--- Whether the base's docs match this write's docs except for line numbers: the base holds docs for the same modules
--- and declarations, with the same count, order, and content for each.
local docs_stand <const> =
  "SELECT NOT EXISTS (SELECT path FROM plan EXCEPT SELECT path FROM prev.modules EXCEPT SELECT path FROM prev.decls) AND " ..
  "NOT EXISTS (SELECT module FROM prev.docs EXCEPT SELECT path FROM plan EXCEPT SELECT path FROM inputs WHERE " ..
  AnalysisSchema.declaration("kind") .. ") AND " ..
  "NOT EXISTS (SELECT " .. docs_columns .. " FROM (" .. docs_now .. ") EXCEPT SELECT " .. docs_columns .. " FROM (" .. docs_then .. ")) AND " ..
  "NOT EXISTS (SELECT " .. docs_columns .. " FROM (" .. docs_then .. ") EXCEPT SELECT " .. docs_columns .. " FROM (" .. docs_now .. "))"

--- Statements that copy the base's unchanged docs and their word index whole, then update any line numbers that an
--- edit moved.
local carry_docs <const>: {string} = {
  "INSERT INTO out.docs SELECT * FROM prev.docs",
  "INSERT INTO out.docs_words SELECT * FROM prev.docs_words",
  "UPDATE out.docs AS o SET line = n.line FROM (" .. docs_now .. ") n JOIN (" .. docs_then .. ") t " ..
    "ON t.module = n.module AND t.place = n.place WHERE o.id = t.id AND o.line <> n.line",
}

--- A single hash of everything the shipped database depends on: this run's plan with each module's file, the
--- declarations, fingerprints, host-independent identities, the zones it carries, the main module, and the identity
--- of the writer writing it (`running`). When this hash matches the one the last write left in `meta` and the file
--- still exists, the file is already the projection of these rows and nothing is written.
---
--- The writer is included because a stale tool rebuilding itself writes this file with its own code before the new
--- tool re-enters. The tree's fingerprints alone would let the new tool mistake that file for its own projection even
--- though its writer is different code. A writer with the same code produces the same signature, so a self-rebuild
--- whose writer did not change produces the same tool a boot writes.
---
--- The catalog, docs, examples and references add nothing to the hash. An extracted row changes only with the source
--- it was parsed from, which changes that module's key. A record-field use changes only with the compile that found
--- it, whose key includes the code that finds it ([`internal.build.code_identity`]). A link's row also depends on the
--- files in the tree, whose paths no key includes, so those paths are signed (`?4`, [`internal.build.link_index`]),
--- along with what determines the standard library docs that links in a project may name ([`link_index.running`]).
local signature_sql <const> = "SELECT lower(hex(sha256(" ..
  "coalesce((SELECT group_concat(p.path || ' ' || p.key || ' ' || i.file, " ..
  "char(10) ORDER BY p.path) FROM plan p JOIN inputs i ON i.path = p.path " ..
  "WHERE " .. AnalysisSchema.not_declaration("i.kind") .. "), '') || char(10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || source_hash, char(10) " ..
  "ORDER BY path) FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. "), '') || char(10) || " ..
  "coalesce((SELECT group_concat(key || ' ' || value, char(10) ORDER BY key) " ..
  "FROM meta WHERE key IN ('boot_hash', 'image_hash', 'runtime_basis')), '') || char(10) || " ..
  "coalesce((SELECT group_concat(name || ' ' || lower(hex(sha256(data))), " ..
  "char(10) ORDER BY name) FROM zoneinfo), '') || char(10) || " ..
  "coalesce((SELECT group_concat(name || ' ' || sha256, char(10) ORDER BY name) " ..
  "FROM web_assets), '') || char(10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || sha256, char(10) ORDER BY path) " ..
  "FROM files WHERE " .. AnalysisSchema.static_files("path") .. "), '') || char(10) || ?1 || " ..
  "char(10) || ?2 || char(10) || ?3 || char(10) || ?4)))"

--- Returns the digest of the [`cosmic.mime`] module that this writer runs, which produces the `type`, `gzip` and
--- `zstd` values of a `payload` row; compressed pairs are cached under this digest ([`fill_payload`]). The projection
--- signature does not need this digest because the writer's identity already covers that module's source
--- ([`identity.writer_modules`]).
local function mime_digest(): string
  local bytecode, _ = Store.bytecode("cosmic.mime")
  return Hash.hex_sha256(bytecode or "")
end

--- Returns the signature of the projection of `result`, with pending links `pending`, as the writer with identity
--- `binary` would write it. Returns nil and an error message if the query fails.
local function signed(handle: work.Handle, result: importer.Result, pending: link_index.Pending,
                      binary: string): string?, string
  local row, trouble = handle.db:one(signature_sql,
    { text(result.main or ""), text("portable-v1"), text(binary), text(pending.digest) })
  if row == nil then
    if trouble ~= nil then return nil, tostring(trouble) end
    return nil, "the signature query returned no row"
  end
  return row:text(1), ""
end

--- Returns the library of symbols that links in the tree at `root` may name besides its own. Returns nil for cosmic's
--- own tree, because its projection documents its standard library itself. For a project, returns `given`, or the
--- running binary's standard library if `given` is nil.
local function library_for(own: boolean, given: link_index.Library?): link_index.Library?
  if own then
    return nil
  end
  return given or link_index.running()
end

--- Returns the pending links for the tree in `handle` ([`link_index.pending`]), using `given` or the default external
--- library for symbols outside the tree. Returns nil and an error message on failure.
local function pending_links(handle: work.Handle, given: link_index.Library?): link_index.Pending?, string
  return link_index.pending(handle.db, library_for(work.standing(handle).own, given))
end

--- Returns the signature of `result`'s projection as the writer with identity `binary` would write it (see
--- [`signature_sql`]). In a project, `library` sets the standard library its links may name instead of the running
--- binary's ([`link_index.running`]). Returns nil and an error message on failure.
function writer.signature(handle: work.Handle, result: importer.Result,
                          binary: string, library?: link_index.Library): string?, string
  local pending, trouble = pending_links(handle, library)
  if pending == nil then
    return nil, trouble
  end
  return signed(handle, result, pending, binary)
end

--- Drops the rows of `compressed` that this write cannot use: rows from another core, from another [`mime_digest`],
--- or for a file whose path and SHA-256 do not match the current tree.
local prune_compressed <const> =
  "DELETE FROM compressed WHERE core <> " .. deflating_core ..
  " OR rules <> ?1 OR NOT EXISTS (SELECT 1 FROM files f WHERE f.path = compressed.path " ..
  "AND f.sha256 = compressed.sha256)"

--- Writes the static assets ([`AnalysisSchema.static_asset`]) as `payload` rows: the program each asset belongs to,
--- its path below `static/`, its bytes, its staged SHA-256, the type from [`Mime.of`], and the gzip ([`Mime.gzip`])
--- and zstd ([`Mime.zstd`]) variants worth keeping. All values are functions of the path and bytes alone, so the
--- projection stays a function of the tree.
---
--- Compressed pairs are cached in `compressed` by tree path, SHA-256, rules ([`mime_digest`]) and the compressing
--- core, like `deflated` for sources, so a write compresses only files with new bytes. A cached row holds the exact
--- output of [`Mime.gzip`] and [`Mime.zstd`], so the projection bytes are identical with or without the cache. A pair
--- missing from this checkout is taken from the shared cache (`statics`, from [`importer.Shared`]), and any pair
--- compressed here is offered to it, so a fresh worktree or clone compresses only what no sibling has.
local function fill_payload(db: Sqlite.Handle, statics?: function(): importer.Shared.Statics?): boolean, string
  local rules = mime_digest()
  local core = ""
  local cores, core_trouble = db:rows("SELECT " .. deflating_core)
  if cores == nil then
    return false, tostring(core_trouble)
  end
  local core_row = cores[1]
  if core_row ~= nil then core = core_row:as_text(1) or "" end
  -- A project's working database names no core, but the cache is shared by every binary. Each row there is also keyed
  -- by the image of the running core, whose compressors made it.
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
  -- Whatever the loop returns, all cached and newly compressed entries are written to the shared cache and its
  -- connection is closed.
  local function fill(): boolean, string
    for _, row in ipairs(files) do
      local file, data, sha256 = row:text(1), row:blob(2), row:text(3)
      local asset = AnalysisSchema.static_asset(file)
      if asset == nil then
        return false, file .. ": the condition the rows were read by holds a file that is not a static asset"
      end
      local program, path = asset.program, asset.path
      local null: Sqlite.Value = {}
      local packed: string? = nil
      local zstd: string? = nil
      -- True if this checkout's table lacks the pair and will store it.
      local fresh = false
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
        fresh = true
      else
        local gzipped, gzip_failure = Mime.gzip(path, data)
        local squeezed, zstd_failure = Mime.zstd(path, data)
        if gzipped ~= nil and gzipped ~= false then packed = gzipped end
        if squeezed ~= nil and squeezed ~= false then zstd = squeezed end
        -- If an encoder fails, the file ships as it is (like a file not worth compressing), but no row is cached
        -- because nil would be kept permanently.
        fresh = gzip_failure == nil and zstd_failure == nil
        if fresh then
          local open = shared_of()
          if open ~= nil then
            open.keep({ path = file, sha256 = sha256, rules = rules, core = shared_core, gzip = packed, zstd = zstd })
          end
        end
      end
      if fresh then
        -- The rows are written inside the working transaction, so an
        -- interrupted cold write keeps none of them; committing per file
        -- would split the transaction the projection is built in.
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

--- Writes the text of a checker declaration under `module` in the `decls` table of the projection being written.
local function put_declaration(db: Sqlite.Handle, module: string, source: string): boolean, string
  local answered, answer_why = db:run("INSERT INTO out.decls (path, source) VALUES (?1, deflate(?2))", { text(module), text(source) })
  if not answered then return false, tostring(answer_why) end
  return answered, ""
end

--- The working database `meta` key that records the last signed projection.
local base_key <const> = "projection_base"

--- The working database `meta` key that records the last signed projection and the digest of the two files its
--- `ca_roots` and `ca_revoked` were parsed from ([`vendored_digest`]).
local vendored_key <const> = "projection_vendored"

--- The working database `meta` key that records the last signed projection and the digest its links were resolved
--- from ([`link_index.Pending`]).
local linked_key <const> = "projection_links"

--- Returns the signature for a lean write ([`writer.write_result`]'s `lean`) corresponding to the full `signature`.
local function lean_signature(signature: string): string
  return Hash.hex_sha256("lean\n" .. signature)
end

--- Returns the signature for a partial tree write ([`writer.part_key`]) corresponding to the full `signature`.
local function part_signature(signature: string): string
  return Hash.hex_sha256("part\n" .. signature)
end

--- Returns the digest of the files parsed by [`internal.build.roots`] and [`internal.build.onecrl`] in the tree at
--- `root`, using each file's bytes or `-` if it does not exist. The tables those modules populate are a function of
--- these files and of those modules' code, which the writer's identity covers. Returns nil if a file exists and
--- cannot be read.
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

--- Returns true if the first column of the first row of `rows` is `answer`.
local function says(rows: Sqlite.Rows?, answer: string): boolean
  if rows == nil then
    return false
  end
  local row = rows[1]
  return row ~= nil and row:as_text(1) == answer
end

--- Returns true if the first column of the first row of `rows` is `1` (the result of a `SELECT` condition), and false
--- if there is no row.
local function holds(rows: Sqlite.Rows?): boolean
  return says(rows, "1")
end

--- Returns true if the base's rows tracked by `key` ([`vendored_key`], [`linked_key`]) were built from `digest`
--- and the base has the projection signature the working database recorded them under.
local function rows_stand(db: Sqlite.Handle, key: string, digest: string): boolean
  local rows, _ = db:rows(
    "SELECT count(*) FROM main.meta m, prev.meta p WHERE m.key = '" .. key ..
      "' AND p.key = 'projected' AND m.value = p.value || char(10) || ?1",
    { text(digest) })
  return holds(rows)
end

--- Records under `key` in the working database that the projection with `signature` holds rows built from `digest`,
--- for [`rows_stand`], replacing any previous value for `key`. Returns false and an error message on failure.
local function record(db: Sqlite.Handle, key: string, signature: string, digest: string): boolean, string
  local noted, trouble = db:run("INSERT OR REPLACE INTO main.meta (key, value) VALUES (?1, ?2 || char(10) || ?3)",
    { text(key), text(signature), text(digest) })
  if not noted then return false, tostring(trouble) end
  return true, ""
end

--- Statements that copy the base's CA tables in row order, reusing the rows that [`internal.build.roots`] and
--- [`internal.build.onecrl`] would build from the same files.
local carry_vendored <const> = {
  "INSERT INTO out.ca_roots (sha256, label, der, distrust_after) " ..
    "SELECT sha256, label, der, distrust_after FROM prev.ca_roots ORDER BY rowid",
  "INSERT INTO out.ca_revoked (kind, name, value) " ..
    "SELECT kind, name, value FROM prev.ca_revoked ORDER BY rowid",
}

--- Returns true if the projection attached as `prev` can stand in for the rows a write would fill. It must be signed
--- by the compiler this write runs as (`tool`), under the schema this write creates in `out` and the same
--- `runtime_basis`, and hold the same declarations by path except the two given to the checker
--- ([`lang.checker_declarations`]). It must also be written by the same code: the writer this write runs as (`by`) on
--- the core image this write has, or, if `code` is not "", code that differs only in core C that no byte of a
--- projection passes through ([`identity.writer_code`]). Each of those decides some row a module's own inputs do not,
--- so if any differs or cannot be read, this returns false and the projection is written whole.
local function usable_base(db: Sqlite.Handle, by: string, tool: string, code: string): boolean
  local function schema_rows(from: string, other: string): string
    return "(SELECT count(*) FROM (SELECT type, name, tbl_name, sql FROM " .. from ..
      ".sqlite_master EXCEPT SELECT type, name, tbl_name, sql FROM " .. other .. ".sqlite_master))"
  end
  local function same_meta(key: string): string
    return "(SELECT value FROM main.meta WHERE key = '" .. key .. "') IS " ..
      "(SELECT value FROM prev.meta WHERE key = '" .. key .. "')"
  end
  local function named(key: string, parameter: string): string
    return "(SELECT count(*) FROM prev.meta WHERE key = '" .. key .. "' AND value = " ..
      parameter .. ") = 1"
  end
  local rows, _ = db:rows(
    "SELECT " .. schema_rows("out", "prev") .. " + " .. schema_rows("prev", "out") .. " = 0 AND " ..
      "(SELECT count(*) FROM main.meta WHERE key IN ('runtime_basis', 'writer')) = 2 AND " ..
      same_meta("runtime_basis") .. " AND " .. named("compiled_by", "?2") .. " AND " ..
      "((" .. same_meta("image_hash") .. " AND " .. same_meta("writer") .. " AND " .. named("written_by", "?1") ..
      ") OR (?5 <> '' AND " .. named("projected_code", "?5") .. ")) AND " ..
      -- A lean write's rows ([`writer.write_result`]'s `lean`) leave out what a whole write would take from them.
      "NOT EXISTS (SELECT 1 FROM prev.meta WHERE key = '" .. writer.lean_key .. "') AND " ..
      "(SELECT count(*) FROM main.meta WHERE key = '" .. base_key .. "' AND value = " ..
      "(SELECT value FROM prev.meta WHERE key = 'projected')) = 1 AND " ..
      "(SELECT coalesce(group_concat(path, char(10)), '') FROM " ..
      "(SELECT path FROM prev.decls WHERE path NOT IN (?3, ?4) ORDER BY path)) = " ..
      "(SELECT coalesce(group_concat(path, char(10)), '') FROM " ..
      "(SELECT path FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. " ORDER BY path))",
    { text(by), text(tool), text(CheckerDeclarations.prelude_module()),
      text(CheckerDeclarations.stdlib_module()), text(code) })
  return holds(rows)
end

--- Returns the statements that fill the rows extracted from the sources, in the order they run. If `reusing` is true,
--- includes the statements that carry the base's rows for the modules that stand.
local function extraction(reusing: boolean, docs_standing: boolean): {string}
  local out: mut {string} = { insert_catalog_extracted }
  local function add(statements: {string})
    for _, statement in ipairs(statements) do
      out[#out + 1] = statement
    end
  end
  add(if docs_standing then carry_docs else { insert_docs } end)
  if reusing then add(carry_uses) end
  add(if reusing then { insert_uses_reusing, insert_typed_uses_reusing } else { insert_uses, insert_typed_uses } end)
  add({ insert_declared_requires, insert_examples })
  return out
end

--- Returns true if the docs of the base stand in this write ([`docs_stand`]), given its `temp.reused`. Returns false
--- if the base cannot say; the docs are written whole then.
local function find_docs_stand(db: Sqlite.Handle): boolean
  for _, statement in ipairs(make_docs_moved) do
    local ok, _ = db:exec(statement)
    if not ok then return false end
  end
  local rows, _ = db:rows(docs_stand)
  return holds(rows)
end

--- Fills `temp.reused` ([`make_reused`]) from the base and returns true on success. Returns false on failure, leaving
--- the write whole.
local function find_reused(db: Sqlite.Handle): boolean
  for _, statement in ipairs(make_reused) do
    local ok, _ = db:exec(statement)
    if not ok then
      return false
    end
  end
  return true
end

--- Fills `temp.doc_lines` ([`make_doc_lines`]) for each planned guide and template. When `reusing` is true, fills
--- only those whose rows do not stand in the base.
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

--- Drops from a project's `out.imports` each edge to a name the project does not plan and the binary holds no module
--- for, such as a binding the core preloads ([`cosmic.sys`]) that `require` finds in no database. An edge to such a
--- binding would send [`Store.closure`] looking for a module that does not exist. The binary's own edges never do
--- this: its writer keeps only edges to the modules it plans.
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

--- Records in `out.public_modules` the modules of the projection being written that are visible to a reader with the
--- binary alone: those any module may require under the two rules of [`positions.check`] that hold in every project.
--- A module in a closed directory that does not carry `--- @public` belongs only to its directory. In a project, the
--- same holds for test support and for a module under any `internal` directory (including the root's), which every
--- module of the project may require and no user of its program can. A test, an example, and a program are not public
--- modules, whatever requires them. In cosmic's own tree, the public modules are the standard library's
--- ([`symbols.library_modules`]), including declarations and examples, because a project requires nothing else of the
--- tree. The pages of the tool's verbs ([`symbols.tool_pages`]), which help shows, are public too.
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

--- Fills the attached `out` schema within the working transaction. Signs the projection with `signature` from writer
--- `by`, and records the compiler identity that keyed its modules (`result.tool`) as `compiled_by`. Resolves the
--- links in `pending` once its docs are in.
local function project(handle: work.Handle,
                       result: importer.Result, pending: link_index.Pending,
                       signature: string, by: string, based: boolean, code: string,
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
  local usable = based and usable_base(db, by, result.tool, code)
  local reusing = usable and find_reused(db)
  local statements: mut {string} = {}
  if reusing then
    for _, statement in ipairs(take_compressed) do
      statements[#statements + 1] = statement
    end
  end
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
  -- Only cosmic's own tree holds the declarations the checker types a project against
  -- ([`lang.checker_declarations`]). A tool carries them, and a project's projection does not.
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
      "WHERE key IN ('boot_hash', 'image_hash', 'built_from', 'runtime_basis', 'writer', 'stamper')")
  if not carried then
    return false, tostring(meta_trouble)
  end
  -- Records the projection signed last for the next write's [`usable_base`]. A lean write is not a base, so it leaves
  -- the last whole write's record standing.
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
  local docs_standing = not lean and reusing and find_docs_stand(db)
  for _, statement in ipairs(if lean then none else extraction(reusing, docs_standing) end) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  -- Records the rule behind each code of the checker that compiled, after the rows extracted from the sources.
  local catalog = result.catalog
  if catalog ~= nil and not lean then
    local written, catalog_trouble = catalog(db, "out.")
    if written == nil then
      return false, catalog_trouble
    end
  end
  if not lean then
    local linked, link_trouble = link_index.fill(db, pending, reusing and rows_stand(db, linked_key, pending.digest))
    if not linked then
      return false, link_trouble
    end
    local noted, note_trouble = record(db, linked_key, signature, pending.digest)
    if not noted then
      return false, note_trouble
    end
  end
  for _, statement in ipairs(schema.rebuild("out.", docs_standing)) do
    local ok, failure = db:exec(statement)
    if not ok then
      return false, tostring(failure)
    end
  end
  -- cosmic's own tree describes the binary it builds: its bill of materials ([`internal.build.bom`]) from the pins
  -- and records beside the code, the CA roots it trusts ([`internal.build.roots`]), and the certificates OneCRL
  -- revokes ([`internal.build.onecrl`]). Any change to these comes with a pin change, which is a tool file, so
  -- `boot_hash` (covered by the signature) changes too. It also carries its standard library's stubs
  -- (`insert_stubs`). Each stub is a function of its module's source (held in the module's key) and of
  -- internal.build.syntax_stub (held in the code that compiled the module, [`internal.build.code_walk`]'s
  -- `compile_roots`). The places of those sources (`insert_places`, `insert_members`) are a function of the source
  -- and of internal.build.syntax_places and internal.build.syntax_members, which are tool code covered by
  -- `boot_hash`. A project's tables stay empty.
  if work.standing(handle).own and not lean then
    local filled, fill_trouble = bom.fill(db, handle.root, "out.")
    if not filled then
      return false, fill_trouble
    end
    local digest = vendored_digest(handle.root)
    local kept = reusing and digest ~= nil and rows_stand(db, vendored_key, digest)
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
      local kept_as, kept_trouble = record(db, vendored_key, signature, digest)
      if not kept_as then return false, kept_trouble end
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
    { text(signature), text(by), text(result.tool), text(code) })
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

--- Returns the identity of the writer this process runs, which signs what it writes ([`signature_sql`]) and is
--- recorded beside it as `written_by`. A boot (which carries no database) and a tool fresh against the tree in
--- `handle` both run the tree's own code, so they use `identities.writer`. The same applies when the caller has found
--- that the binary carries the tree's code even though it is stale by its own (`tree_code`, from
--- [`internal.build.reboot`]'s `carries_tree_code`). Any other binary uses the `writer` it carries, or its whole boot
--- hash if it carries no `writer`, so a tool it rebuilt is never mistaken for one written by the tree's writer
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

--- Formats a recorded projection identity for display: returns its first twelve characters, or "none recorded" if
--- `recorded` is "".
local function named(recorded: string): string
  if recorded == "" then return "none recorded" end
  return recorded:sub(1, 12)
end

--- Returns a description of the code that wrote projection `db` if it differs from the code this process runs,
--- checking the writer (`written_by`) and the compiler that compiled and parsed its contents (`compiled_by`). Returns
--- nil if both match this process, or nil and an error message if the read fails. `compiler` is the compiler identity
--- a build in this process compiles under ([`rebuild.compiled_by`]).
---
--- This process determines its own writer as [`running`] does. A process that carries no boot hash (such as a boot)
--- or carries the `boot_hash` recorded in the projection runs that tree's code, so its writer is the `writer`
--- recorded in the projection. Any other process uses the `writer` it carries, or its whole boot hash if it carries
--- none.
---
--- These record the code rather than the whole tool's boot hash as the working database does ([`work.other_code`]). A
--- projection is the database of the tool built from it and holds the bytes a boot writes. A rebuild by a stale tool
--- lands on those bytes only while the projection records the writer and compiler that wrote it, never the tool
--- itself.
function writer.other_code(db: Sqlite.Handle, compiler: string): string?, string
  -- Use "" for a missing row; no identity is empty.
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
    return nil, "the projection's meta returned no row"
  end
  -- A projection written by other code may hold these as values of any type.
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

--- Returns true if the last [`writer.write_result`] of a lookup's build left the projection as it was because another
--- run held the rebuild lock.
function writer.held(): boolean
  return reader_held
end

local last_signed = ""
local last_links = ""
local last_rows = ""

--- Returns what the last [`writer.write_result`] signed for the projection it wrote or found already written. A file
--- run keys and keeps this ([`internal.build.run_stamp`]), taken from the write rather than computed again from a
--- disk or a file that may have moved since.
function writer.signed(): writer.Signed
  return { signature = last_signed, links = last_links, rows = last_rows }
end

--- Takes the project's rebuild lock for a write of `out`, waiting for it unless `reader` ([`writer.write_result`]) is
--- set. Returns true if this call took the lock, or false if `out` is outside the build directory or this run already
--- holds the lock. Returns nil and an error message if the lock could not be taken, or nil and "" if another run
--- holds it and `reader` does not wait.
local function hold_lock(handle: work.Handle, out: string, reader: string?): boolean?, string
  if not Fs.within(out, build_paths.resolve(handle.root).directory) then return false, "" end
  if reader ~= nil then return rebuild_lock.try_hold(handle.root, "write", reader) end
  return rebuild_lock.hold(handle.root, "write", out)
end

--- Writes an already-compiled result into a fresh host-independent database and leaves it at `out`, unless the file
--- at `out` is already that projection. The attached in-memory projection is filled before the working transaction
--- ends, so a later build cannot change the rows this result publishes. Only vacuuming and publication wait for the
--- rebuild lock, with no transaction held that the lock holder may need. The caller keeps the compile transaction
--- open until this call; a repeat write of an ended run is valid only while its result still matches the working
--- rows.
---
--- `tree_code` says this process runs the tree's own code even though its fingerprint is not the tree's (`running`).
--- `library` is the standard library a project's links may name, in place of the running binary's
--- ([`link_index.running`]). `reader` is the verb of a lookup's build ([`rebuild.here`]), which does not wait if
--- another run holds the rebuild lock: if one does, it leaves the projection at `out` as it is, reports that once
--- ([`rebuild_lock.try_hold`]), and returns true.
---
--- `lean` is for a stale tool's rebuild whose writer is not the tree's ([`internal.build.reboot`]). The tool it
--- writes builds itself again at once with the tree's writer, so a lean write holds only what that tool runs on (its
--- code, declarations, and meta) and leaves out what a reader asks for (the docs, uses, links, examples, catalog,
--- bill of materials, roots, and places). It is signed separately ([`lean_signature`]) and marked
--- ([`writer.lean_key`]), so no write treats it as a whole one.
function writer.write_result(handle: work.Handle, out: string,
                             result: importer.Result, tree_code?: boolean,
                             library?: link_index.Library, reader?: string, lean?: boolean): boolean, string
  reader_held = false
  last_signed = ""
  last_links = ""
  last_rows = ""
  local db = handle.db
  -- Modules that a build refused or left out have no rows in the written database. Rows that a tree's own projection
  -- lacks are kept beside the projection ([`internal.build.left_rows`]).
  local partial = #result.left_out > 0 or #result.refused > 0
  local layout = build_paths.under(handle.dir)
  local is_projection = out == layout.projection
  local apart = result.apart
  if is_projection and apart ~= nil then
    return false, "a build that left out " .. tostring(#apart) .. " modules is not a projection of the tree"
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
  local pending, pending_trouble = pending_links(handle, library)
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
  -- For a write by the tree's own writer, the writer code excluding parts that a projection's bytes do not pass
  -- through. A base with the same code is still a base after a C-only edit ([`usable_base`]). A lean write's file is
  -- not a base and records no code.
  local code = ""
  if by == identities.writer and lean ~= true then
    local named_code, code_trouble = identity.writer_code(db)
    if named_code == nil then return false, code_trouble end
    code = named_code
  end
  local attached, attach_trouble = db:exec("ATTACH ':memory:' AS out")
  if not attached then return false, tostring(attach_trouble) end
  -- If a projection already exists at `out`, it is the base of the write ([`usable_base`]).
  local based = false
  local there_status, _ = Fs.status(out)
  local there = there_status ~= nil and there_status.exists
  if there == true then
    local joined, _ = db:run("ATTACH DATABASE ?1 AS prev", { text(out) })
    based = joined == true
  end
  local projected, project_trouble = project(handle, result, pending, signature, by, based, code,
    lean == true)
  if not projected then
    local _, _ = work.rollback(handle)
    local _, _ = db:exec("DETACH out")
    if based then
      -- A base that passed [`usable_base`] but cannot be read to its end (for example, one with a damaged page) would
      -- fail every later write the same way, because only a write that fills all the rows replaces it.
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

  -- The file is written aside under `out`'s fixed `.building` name, which no other run writes at the same time. A
  -- projection in the build directory (the project's own, or the checked boot's beneath it) is written while holding
  -- the project's rebuild lock, the only lock for that directory. A `cosmic test` run and a rebuild of the tool
  -- already hold it, and a boot's bridge is handed it by the `bin/zig build` that holds it.
  --
  -- The lock is taken only now, after the working database's transaction has ended above, so a holder waiting for
  -- that database is not waited on in turn. A reader takes the lock only if it is free: the run holding it writes a
  -- projection of its own.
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
  -- Kept only for documentation readers, so a failure loses only the left-out modules' pages, not the write.
  if partial and is_projection then
    local _, _ = LeftRows.keep(db, layout, pending)
  end
  local vacuumed, vacuum_why = db:run("VACUUM out INTO ?1", { text(out .. ".building") })
  local ok, trouble = vacuumed == true, if vacuumed then "" else tostring(vacuum_why) end
  local _, _ = db:exec("DETACH out")
  if ok then
    local rename_ok, rename_why = Fs.rename(out .. ".building", out)
    ok, trouble = rename_ok == true, if rename_ok then "" else tostring(rename_why) end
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

--- Writes `result` to `out` like [`writer.write_result`], for a build that holds no rebuild lock. The build started
--- at `started` (monotonic ns) and staged `staged`. Its row in `builds` ([`work.record`]) is recorded with the commit
--- and timed to it, so the build writes nothing to the working database afterward. That way, a run with another
--- schema that removes the file once the locks are free ([`work.try_open_remaking`]) does not drop any of the build's
--- rows except what it intends to. Only a write that fails after the commit records a failure afterward. `reader` has
--- the same meaning as in [`writer.write_result`].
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

--- Matches when the projection `whole` is cosmic's own tree, whose program is the tool ([`identity.tool_main`]). Only
--- cosmic's own tree has files apart from the tool ([`identity.apart_from_tool`]). A fixture's tree of flat modules
--- at its root is carried whole.
local tool_tree <const> = "EXISTS (SELECT 1 FROM whole.modules WHERE path = '" .. identity.tool_main .. "')"

--- The modules in a projection that the built tool does not carry:
---
--- - tests and examples
--- - CI driver modules under `internal/ci/`, which run on the pinned release from a copy ([`identity.is_tool`])
--- - files at the root and apps under `cmd/` except `cmd/cosmic/` ([`identity.apart_from_tool`])
---
--- Any module required by a carried module is still carried, because the tool could not load without it.
--- [`apart_required`] refuses that for a file apart from the tool, whose edits move no fingerprint. A module's kind
--- is determined only by its file name. Each statement below uses `dropped` from this query, so a row is left out
--- only if it refers to a dropped module.
local dropped_modules <const> =
  "WITH RECURSIVE carried(path) AS (" ..
  "SELECT path FROM whole.modules WHERE kind NOT IN ('test', 'example') AND file NOT GLOB 'internal/ci/*' " ..
  "AND NOT (" .. identity.apart_from_tool_sql("file") .. " AND " .. tool_tree .. ") " ..
  "UNION SELECT i.requires FROM whole.imports i " ..
  "JOIN carried c ON i.path = c.path), " ..
  "dropped(path) AS (SELECT path FROM whole.modules " ..
  "EXCEPT SELECT path FROM carried) "

--- Files apart from the tool ([`identity.apart_from_tool`]) that a carried module still requires, according to
--- `dropped_modules`'s `carried`. The tool would carry them, but editing one moves no fingerprint, so the tool would
--- go stale without notice.
local apart_required <const> = dropped_modules ..
  "SELECT file FROM whole.modules WHERE path IN carried AND " .. identity.apart_from_tool_sql("file") .. " AND " ..
  tool_tree .. " ORDER BY file"

--- Matches a doc row `d` from a non-public library module (`internal.cosmic.*`, or a closed directory's own module)
--- when `d` is a type named by a public declaration (such as [`sqlite.Handle`]) or is declared under such a type
--- (such as [`Handle.close`]), at any depth ([`symbols.named_types`]). [`symbols.shown_docs`] still hides these rows
--- from every public query. Only the resolution of that declaration's page ([`cosmic.doc`]) reads them.
local carried_internal_types =
  LibraryNames.where("d.module") .. " AND d.module NOT IN (SELECT path FROM main.public_modules) AND " ..
  "d.id IN (" .. symbols.named_types("whole.", symbols.public_only("p.module", true)) .. ")"

--- Copies a projection's rows into a fresh schema of the same shape, leaving out rows for modules in
--- `dropped_modules`. Both schemas come from [`internal.build.schema`], so `*` selects the same columns in the same
--- order. A rowid table's `id` is reassigned in the projection's order.
local carry: {string} = {
  -- Copies every row of the projection's `meta` except [`writer.part_key`] (the mark for a part of the tree, which
  -- only leaves out what no tool carries), `projected`, and `projected_code`. `projected` and `projected_code` sign
  -- the whole projection, including tests and examples. If carried, they would change the tool's bytes on an edit to
  -- a test, which the tool does not carry (see [`writer.carried`]).
  "INSERT INTO main.meta SELECT * FROM whole.meta WHERE key NOT IN ('projected', 'projected_code', '" .. writer.part_key .. "') " ..
    "ORDER BY key",
  -- The tool's main is cmd/cosmic's, which the projection's `main` might not name. The projection's `main` is the
  -- last main the tree compiled, and an app under cmd/ ([`identity.apart_from_tool`]) compiles after cmd/cosmic.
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
  -- Populated before the statements that read it: each statement below that checks for a public module
  -- ([`symbols.public_only`]) queries this table.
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
  -- Outside cosmic's own tree, `cosmic docs`, `cosmic uses` and compiler hints read the tool's rows only for the
  -- public standard library ([`symbols.public_only`]). Inside cosmic's tree, they read the tree's own projection
  -- first and find nothing for `build.*` until a build has written a projection. So a doc row for any other module is
  -- carried only if it is an internal type named by a public alias.
  --
  -- A user guide ([`symbols.guide_module`]) is a generated test module, so `dropped` includes it, but its own row
  -- (the guide's prose) is what `cosmic docs quickstart` shows.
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
  -- Keeps symbol links when both ends are in the public standard library, just like uses. A file link refers to a
  -- file in cosmic's own tree, which a project does not have.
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

--- Writes to `out` the database carried by the tool built from the projection at `whole`. It omits the tree's own
--- tests and examples (which `cosmic test` loads from the projection itself and a release does not need) and keeps
--- only the public standard library's docs, uses, links and examples, which are the only ones a reader asks the tool
--- for (see `carry`). Like the projection, the output is a function of its input alone: a fresh schema, filled in one
--- order, then vacuumed. Its `meta` table matches the projection's except for `projected`, which signs the whole
--- projection rather than these rows. If a tool carried `projected`, an edit to a test or example (which the tool
--- omits) would change the tool's bytes, along with everything keyed by those bytes (such as CI's fixtures, keyed by
--- the product they run). Nothing needs `projected` from a tool. internal.build.writer reads it from a projection it
--- wrote, and internal.build.reboot's `replaced` tells a rebuilt tool apart using `boot_hash`, `written_by`,
--- `compiled_by` and the row that binds its stamps, one of which every rebuild or restamp changes.
---
--- If `finish` is given, it runs on the filled database before vacuuming. It adds data that the caller computes from
--- the rows themselves, such as a tool's stamps ([`internal.build.stamps`]'s `fill`). This module does not require
--- that code, because computing the stamps takes the code they name.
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
    -- Records the digest of this tool's library that a project's projection signs ([`link_index.running`]).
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
  return schema.in_memory(fill)
end

--- Writes the tool's database `database` (its bytes, as written by [`writer.carried`]) to `out` with `finish` run on
--- it again. This lets the tool carrying the database compute its stamps ([`internal.build.stamps`]'s `fill`) when
--- the tool that wrote the database ran different stamping code and wrote no stamps.
---
--- This calls [`writer.carried`] on `database`, which already holds only what [`writer.carried`] keeps, so all rows
--- are kept. The resulting bytes match what [`writer.carried`] writes from the original projection with this code's
--- `finish`, as in a boot. Returns false and an error message if writing fails.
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
