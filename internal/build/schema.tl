--- The shape of a cosmic database, in one place.
---
--- Tables use natural keys, with WITHOUT ROWID for narrow rows. The
--- producers insert every table in a deterministic order, including the
--- rowid tables: `docs`, `catalog` and `examples`, which FTS5 joins by
--- rowid; `ca_roots` and `zoneinfo`, whose blobs fit table pages better;
--- and `modules`, whose separate path index keeps name lookups from
--- reading other modules' overflow pages. A rowid is never an identity
--- a reader may keep across builds.

local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local link_text = require("internal.cosmic.link_text")

-- Each table, as the statement that creates it, in creation order.

local META <const> = "CREATE TABLE meta (key TEXT PRIMARY KEY, value BLOB) WITHOUT ROWID"

-- bytecode comes before source: every require reads it, and SQLite
-- reaches a column by walking the row's overflow-page chain past
-- every earlier one, so putting it first keeps a require from paging
-- through the much larger source text to get there. The Lua tl
-- generated is not here: nothing that reads this file loads it, and
-- the working database's `compiled` keeps it for the build, with the
-- bytecode as `string.dump` wrote it. `bytecode` is stored as it is
-- ([`internal.build.writer`]): every start loads it, and inflating it is a
-- tenth of a start that loads two hundred modules, where storing it
-- so costs a database half its bytecode again. A database an older
-- build wrote holds it raw-deflated, which the core tells apart by its
-- first byte (core/compress.h's `cosmic_stored_chunk`) and inflates,
-- when it loads a module and in [`Store.bytecode`]; a query that reads
-- its bytes takes them through `chunk(bytecode)`, which returns
-- either as `string.dump` wrote it, so no digest or key moves with how
-- it is stored. `source` is stored raw-deflated (`deflate(X)`), as is
-- a declaration's: only an uncaught error's line and [`Store.source`]
-- read it, and it is most of what a module's row weighs.
-- A WITHOUT ROWID lookup compares wide records and can read their
-- overflow chains even when only the path is needed. A separate
-- narrow primary-key index keeps unrelated bytecode out of a require.
local MODULES <const> = "CREATE TABLE modules " .. [[(path TEXT PRIMARY KEY NOT NULL,
                  file TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  source_hash BLOB NOT NULL,
                  key BLOB NOT NULL,
                  bytecode BLOB NOT NULL,
                  tests TEXT NOT NULL,
                  source BLOB NOT NULL)]]

local IMPORTS <const> = "CREATE TABLE imports " .. [[(path TEXT NOT NULL,
                  requires TEXT NOT NULL,
                  PRIMARY KEY (path, requires)) WITHOUT ROWID]]

-- Every module the source the checker reads for a path requires by a
-- literal name, its declaration's where it has one, whether or not
-- the projection holds the name as a module. The type checker
-- follows these (a declaration is checked, never loaded), so
-- [`internal.build.plans`]'s `dependency_keys` reads them instead of
-- parsing an embedded source again. Nothing that decides what loads
-- reads this table: a closure over it would make a declaration-only
-- module loadable. Each module has a row with the empty name beside
-- its edges, so a module that requires nothing is told from one the
-- table was written without.
local DECL_IMPORTS <const> = "CREATE TABLE decl_imports " .. [[(path TEXT NOT NULL,
                       requires TEXT NOT NULL,
                       PRIMARY KEY (path, requires)) WITHOUT ROWID]]

-- Each name a module's own block binds to another module, once and to
-- nothing else ([`internal.build.syntax_analyzer`]'s `Bound`): what a type the module
-- declares means by `name.Member` (`record Entry is
-- Stream.ArchiveEntry`), which [`internal.cosmic.alias_members`] follows. Unlike
-- `imports`, `requires` need not be a module the projection holds.
local BOUND <const> = "CREATE TABLE bound " .. [[(path TEXT NOT NULL,
                name TEXT NOT NULL,
                requires TEXT NOT NULL,
                PRIMARY KEY (path, name)) WITHOUT ROWID]]

local DECLS <const> = "CREATE TABLE decls " .. [[(path TEXT PRIMARY KEY,
                source BLOB NOT NULL) WITHOUT ROWID]]

-- Each module a reader with the binary alone is told of: what a public
-- source covers ([`internal.cosmic.symbols`]'s `public_only`). The projection
-- writes it ([`internal.build.writer`]), the tool carries the standard library's
-- rows and a program its project's, with the library's where it checks Teal ([`internal.build.embed`]).
local PUBLIC_MODULES <const> = "CREATE TABLE public_modules (path TEXT PRIMARY KEY) WITHOUT ROWID"

-- The stub of each of the standard library's modules (internal.build.syntax_stub),
-- raw-deflated like a source: what a project's checker is given in
-- place of the module's source. Only cosmic's own projection
-- and the tool fill it, and a program that checks Teal ([`internal.build.embed`]).
local STUBS <const> = "CREATE TABLE stubs " .. [[(path TEXT PRIMARY KEY,
                source BLOB NOT NULL) WITHOUT ROWID]]

-- Where each standard-library module declares its types and their
-- members ([`internal.build.syntax_places`]), in the module's source as `modules`
-- holds it: the working database's `places` of that source, by module.
-- What `cosmic lsp` responds to a go to definition of a symbol of the
-- binary's own `cosmic.*` modules from, in a project, where the working
-- database holds no such module ([`internal.build.lsp.source`]'s
-- `places`). `line` and `column` count from 1, `length` in
-- bytes; `plain` is 1 where the name's line holds only ASCII and the
-- protocol numbers the lines before it as the lexer does. Only cosmic's own projection and the tool fill it; a program
-- has no editor to respond to.
local PLACES <const> = "CREATE TABLE places " .. [[(module TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  symbol TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  line INTEGER NOT NULL,
                  column INTEGER NOT NULL,
                  length INTEGER NOT NULL,
                  plain INTEGER NOT NULL,
                  PRIMARY KEY (module, ordinal)) WITHOUT ROWID]]

-- What each standard-library module declares its types to have
-- ([`internal.build.syntax_members`]): the working database's `members` of the
-- module's source as `modules` holds it, by module, with `doc` the
-- text of the doc comment on the same symbol ("" for none), which the
-- working database holds in `docs`. What `cosmic lsp` completes the
-- members of a type of the binary's own `cosmic.*` modules from, in a
-- project, where the working database holds no such module
-- ([`internal.build.lsp.source`]'s `members`). Only cosmic's own projection and
-- the tool fill it; a program has no editor to respond to.
local MEMBERS <const> = "CREATE TABLE members " .. [[(module TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  owner TEXT NOT NULL,
                  name TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  scope TEXT NOT NULL,
                  type TEXT NOT NULL,
                  doc TEXT NOT NULL,
                  PRIMARY KEY (module, ordinal)) WITHOUT ROWID]]

-- The file a standard-library module generated from another file (the
-- syscall modules, from `core/*.h`) is generated from, raw-deflated like a
-- source, beside the module's `places`, which hold the lines of that file
-- ([`internal.build.syntax_derivation`]'s `origin_lines`). `cosmic lsp` writes the
-- file below the build directory and responds with a place there.
-- `sha256` is the file's, as hex. Only cosmic's own projection and the
-- tool fill it.
local ORIGINS <const> = "CREATE TABLE origins " .. [[(module TEXT PRIMARY KEY,
                  file TEXT NOT NULL,
                  sha256 TEXT NOT NULL,
                  source BLOB NOT NULL) WITHOUT ROWID]]

-- A project's static assets ([`Layout.static`]), one row per
-- file: the program it is for, "" for one under `static/`, which is every
-- program's, and `<name>` for one under `cmd/<name>/static/`; `path`
-- relative to that `static/` ("css/app.css"), the
-- bytes, their lowercase hex SHA-256, the Content-Type
-- ([`cosmic.mime`]), the gzip of the bytes when that is worth
-- sending ([`Mime.gzip`]), else NULL, and their zstd when that is
-- ([`Mime.zstd`]), else NULL. [`cosmic.web.assets`] reads it from the
-- program's own database, where such a row is "", the program's own laid
-- over the shared ones ([`internal.build.embed`], which also puts the
-- Workers there that a program deploys).
local PAYLOAD <const> = "CREATE TABLE payload " .. [[(program TEXT NOT NULL DEFAULT '',
                  path TEXT NOT NULL,
                  data BLOB NOT NULL,
                  sha256 TEXT NOT NULL,
                  type TEXT NOT NULL,
                  gzip BLOB,
                  zstd BLOB,
                  PRIMARY KEY (program, path)) WITHOUT ROWID]]

-- The IANA time zone database, one TZif file per zone name, which
-- [`cosmic.time`] reads where the host has no zone files of its own.
local ZONEINFO <const> = "CREATE TABLE zoneinfo " .. [[(name TEXT PRIMARY KEY,
                   data BLOB NOT NULL)]]

-- The browser-side files [`cosmic.web`] serves under `/_web/` (htmx and
-- its SSE extension), each with its SHA-256 as hex and its SHA-384 as
-- base64, the value of an `integrity` attribute, computed at boot.
local WEB_ASSETS <const> = "CREATE TABLE web_assets " .. [[(name TEXT PRIMARY KEY,
                     data BLOB NOT NULL,
                     sha256 TEXT NOT NULL,
                     sha384 TEXT NOT NULL,
                     version TEXT NOT NULL) WITHOUT ROWID]]

local DOCS <const> = "CREATE TABLE docs " .. [[(id INTEGER PRIMARY KEY,
               module TEXT NOT NULL,
               symbol TEXT NOT NULL,
               source_symbol TEXT NOT NULL,
               exported INTEGER NOT NULL,
               kind TEXT NOT NULL,
               signature TEXT NOT NULL,
               text TEXT NOT NULL,
               file TEXT NOT NULL,
               line INTEGER NOT NULL)]]

-- Each place a module's code uses another's `symbol`, or requires the
-- module itself: `symbol` is "" for a `require`, a declaration's too. A
-- template's are those of the code it compiles to.
local USES <const> = "CREATE TABLE uses " .. [[(module TEXT NOT NULL,
                     symbol TEXT NOT NULL,
                     from_module TEXT NOT NULL,
                     from_file TEXT NOT NULL,
                     line INTEGER NOT NULL,
                     PRIMARY KEY (module, symbol, from_module, line)) WITHOUT ROWID]]

-- Each link that resolves of a module's comments, or of a Markdown,
-- C or Zig file's text, which names no `from_module` ("")
-- ([`internal.build.link_index`]): where it is, its form ("shortcut", "inline"
-- or "reference"), its source ("comment", "doc", a doc comment, or
-- "text", a Markdown file's), its text, and what it
-- names by `kind`: a "symbol" of `module` (`symbol` as `docs` holds
-- it, "" for the module's own row), a "file" or directory at `path`
-- from the root, or an "anchor" of the file at `path`. A column that
-- does not apply is "". Keyed by target first, as `uses` is, since a
-- reader asks what links to a target.
local LINKS <const> = "CREATE TABLE links " .. [[(module TEXT NOT NULL,
                symbol TEXT NOT NULL,
                path TEXT NOT NULL,
                anchor TEXT NOT NULL,
                from_file TEXT NOT NULL,
                line INTEGER NOT NULL,
                column INTEGER NOT NULL,
                from_module TEXT NOT NULL,
                kind TEXT NOT NULL,
                form TEXT NOT NULL,
                source TEXT NOT NULL,
                text TEXT NOT NULL,
                PRIMARY KEY (module, symbol, path, anchor, from_file, line, column))
                WITHOUT ROWID]]

local EXAMPLES <const> = "CREATE TABLE examples " .. [[(id INTEGER PRIMARY KEY,
                   module TEXT NOT NULL,
                   name TEXT NOT NULL,
                   text TEXT NOT NULL,
                   file TEXT NOT NULL,
                   line INTEGER NOT NULL,
                   source TEXT NOT NULL,
                   UNIQUE (file, name))]]

-- The bill of materials ([`internal.build.bom`]): filled in cosmic's own
-- projection, carried by the tool and copied into every executable
-- `cosmic build` writes; empty in a project's projection.
local COMPONENTS <const> = "CREATE TABLE components " .. [[(name TEXT PRIMARY KEY,
                     kind TEXT NOT NULL,
                     version TEXT NOT NULL,
                     license TEXT NOT NULL,
                     url TEXT NOT NULL,
                     sha256 TEXT NOT NULL,
                     sha3_256 TEXT NOT NULL,
                     patches TEXT NOT NULL) WITHOUT ROWID]]

local NOTICES <const> = "CREATE TABLE notices " .. [[(component TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  file TEXT NOT NULL,
                  text TEXT NOT NULL,
                  PRIMARY KEY (component, ordinal)) WITHOUT ROWID]]

-- The CA roots the binary trusts ([`internal.build.roots`]), one DER
-- certificate a row: filled and carried as the bill of materials is.
-- A rowid table: a row of a WITHOUT ROWID table
-- past about a thousand bytes spills onto an overflow page of its
-- own, which would more than double this one's size. Rows go in in
-- `sha256` order, which keeps the file the same on every build, and
-- [`internal.build.roots`] never writes one certificate twice.
-- `distrust_after` is [`internal.build.roots.Root`]'s.
local CA_ROOTS <const> = "CREATE TABLE ca_roots " .. [[(sha256 BLOB NOT NULL,
                   label TEXT NOT NULL,
                   der BLOB NOT NULL,
                   distrust_after TEXT NOT NULL)]]

-- The certificates OneCRL revokes ([`internal.build.onecrl`]), filled and
-- carried as `ca_roots` is, in the order of their bytes.
local CA_REVOKED <const> = "CREATE TABLE ca_revoked " .. [[(kind TEXT NOT NULL,
                     name BLOB NOT NULL,
                     value BLOB NOT NULL)]]

local CATALOG <const> = "CREATE TABLE catalog " .. [[(id INTEGER PRIMARY KEY,
                  kind TEXT NOT NULL,
                  module TEXT NOT NULL,
                  symbol TEXT,
                  message TEXT,
                  text TEXT,
                  file TEXT NOT NULL,
                  line INTEGER NOT NULL)]]

-- Each word of `docs` of three letters or more, whole and in lowercase, with how many rows carry it: what a
-- search that found nothing reads for the word a misspelling meant ([`cosmic.doc`]). Filled with the indexes
-- ([`schema.rebuild`]).
local DOCS_WORDS <const> = "CREATE TABLE docs_words (word TEXT PRIMARY KEY, rows INTEGER NOT NULL) WITHOUT ROWID"

-- Each FTS5 virtual table, in creation order, after every ordinary
-- table and index. External-content mode
-- (`content=`) keeps the searchable text in the content table itself
-- rather than duplicating it into the index's own shadow storage.
-- The documentation and example indexes stem their words (`porter`), so
-- a search for "reading files" finds a comment that says "reads a
-- file". `catalog_fts` keeps the plain tokenizer: an error message is
-- matched as it is spelled, not as a query in words. `docs_fts` indexes
-- each text as a reader sees it, without its `@entry` lines
-- ([`schema.rebuild`]), so its index is not its content's: a 'rebuild',
-- an 'integrity-check' or a 'delete' fed from `docs` would put the tag's
-- words back or find the two apart.

local DOCS_FTS <const> = "CREATE VIRTUAL TABLE docs_fts USING fts5(symbol, signature, text, content=docs, " ..
  "content_rowid=id, tokenize='porter unicode61')"
local CATALOG_FTS <const> = "CREATE VIRTUAL TABLE catalog_fts USING fts5(message, text, content=catalog, content_rowid=id)"
local EXAMPLES_FTS <const> = "CREATE VIRTUAL TABLE examples_fts USING fts5(name, text, source, content=examples, " ..
  "content_rowid=id, tokenize='porter unicode61')"

--- The settings a reproducible file depends on. They are stated rather
--- than left to the defaults, which could move with a SQLite bump.
local settings: {string} = {
  "page_size = 4096",
  "auto_vacuum = 0",
  "encoding = 'UTF-8'",
}

--- The indexes of the `docs` table. A lookup by name reads a symbol by its
--- last name, its source spelling or its module rather than scanning
--- every row. A module is found by the end of its name in the index of
--- the modules' own rows. A public source's filter
--- ([`internal.cosmic.symbols`]'s `shown_docs`) finds a module's `local` declarations in
--- the index of those alone. A query finds the same rows with them or
--- without them, so a database written before they existed is only
--- slower to read.
--- `docs_by_last_name` is on `last_name("symbol")` of [`internal.cosmic.symbols`], and `docs_by_local` is its
--- `local_index`: a query uses an index only when it spells the same expression, which internal/build/schema_test.tl checks.
local DOCS_INDEXES <const> = "CREATE INDEX docs_by_last_name ON docs (replace(replace(symbol, ':', '.'), " ..
  "rtrim(replace(symbol, ':', '.'), replace(replace(symbol, ':', '.'), '.', '')), ''));\n" ..
  "CREATE INDEX docs_by_source_symbol ON docs (source_symbol);\n" ..
  "CREATE INDEX docs_by_module ON docs (module);\n" ..
  "CREATE INDEX docs_by_module_row ON docs (module) WHERE symbol = '';\n" ..
  "CREATE INDEX docs_by_local ON docs (module, source_symbol) WHERE exported = 0 AND signature LIKE 'local %'"

local TABLES <const> = META .. ";\n" ..
  MODULES .. ";\n" ..
  IMPORTS .. ";\n" ..
  DECL_IMPORTS .. ";\n" ..
  BOUND .. ";\n" ..
  DECLS .. ";\n" ..
  PUBLIC_MODULES .. ";\n" ..
  STUBS .. ";\n" ..
  PLACES .. ";\n" ..
  MEMBERS .. ";\n" ..
  ORIGINS .. ";\n" ..
  PAYLOAD .. ";\n" ..
  ZONEINFO .. ";\n" ..
  WEB_ASSETS .. ";\n" ..
  DOCS .. ";\n" ..
  USES .. ";\n" ..
  LINKS .. ";\n" ..
  EXAMPLES .. ";\n" ..
  COMPONENTS .. ";\n" ..
  NOTICES .. ";\n" ..
  CA_ROOTS .. ";\n" ..
  CA_REVOKED .. ";\n" ..
  CATALOG .. ";\n" ..
  DOCS_WORDS

--- The whole database: every table, then every index of `docs`, then every FTS5 index.
local schema Build = TABLES .. ";\n" .. DOCS_INDEXES .. ";\n" .. DOCS_FTS .. ";\n" .. CATALOG_FTS .. ";\n" .. EXAMPLES_FTS

local record schema
  --- The tables, indexes and FTS5 indexes of a cosmic database: a [`cosmic.sqlite`] schema, and the type of a
  --- handle on a database that holds them.
  type Build = Build
end

--- The statements that create an empty database, in order, every table,
--- then every index, then every FTS5 index, under `qualifier`: `"out."` for a schema
--- attached under that name, `""` for a connection's own.
function schema.create(qualifier: string): {string}
  local out: mut {string} = {}
  for statement in (Build.ddl .. ";\n"):gmatch("(.-);\n") do
    local head = statement:match("^CREATE VIRTUAL TABLE ") or statement:match("^CREATE TABLE ") or
      assert(statement:match("^CREATE INDEX "), statement)
    out[#out + 1] = head .. qualifier .. statement:sub(#head + 1)
  end
  return out
end

--- The statements that rebuild each FTS5 index from its content table's
--- current rows and list the words of `docs` (`docs_words`), under `qualifier` as `create` names them. Run them
--- once the tables are filled: it is the documented way to bulk-load an
--- external-content FTS5 table, and needs none of the triggers that
--- would keep the two in sync, which a write-once database has no use
--- for. `docs_fts` and `docs_words` take each text of `docs` without its
--- `@entry` lines ([`link_text.untagged_sql`]), inserted rather than
--- rebuilt. `worded`: `docs_words` holds the words of these very `docs` already, so it is left as it is.
function schema.rebuild(qualifier: string, worded?: boolean): {string}
  local out: mut {string} = {}
  for name in Build.ddl:gmatch("CREATE VIRTUAL TABLE (%S+)") do
    if name == "docs_fts" then
      -- A doc's `@entry` line is a tag for the dead-code check, which no reader is shown, so a search does not
      -- match it either: the index holds each text as a reader sees it, not its content row's.
      out[#out + 1] = "INSERT INTO " .. qualifier .. "docs_fts (rowid, symbol, signature, text) SELECT id, symbol, " ..
        "signature, " .. link_text.untagged_sql("text") .. " FROM " .. qualifier .. "docs ORDER BY id"
    else
      out[#out + 1] = "INSERT INTO " .. qualifier .. name .. "(" .. name .. ") VALUES ('rebuild')"
    end
  end
  if worded == true then return out end
  -- The words of `docs`, whole: `docs_fts` lists only their stems, which are not words to show a reader or to
  -- search for again. An index of the same text unstemmed, made and dropped here, counts them; it
  -- keeps no positions or sizes, which no count reads. [`cosmic.doc`]'s
  -- `scope_to_program` counts a program's words the same way, for a run from source: a change here is one there.
  for _, statement in ipairs({
      "DELETE FROM " .. qualifier .. "docs_words",
      "CREATE VIRTUAL TABLE temp.docs_whole USING fts5(symbol, signature, text, content='', detail=none, columnsize=0, " ..
        "tokenize='unicode61')",
      "INSERT INTO temp.docs_whole (rowid, symbol, signature, text) SELECT id, symbol, signature, " ..
        link_text.untagged_sql("text") .. " FROM " .. qualifier .. "docs ORDER BY id",
      "CREATE VIRTUAL TABLE temp.docs_whole_words USING fts5vocab('temp', 'docs_whole', 'row')",
      "INSERT INTO " .. qualifier .. "docs_words (word, rows) SELECT term, doc FROM temp.docs_whole_words " ..
        "WHERE length(term) >= 3 AND term NOT GLOB '*[^a-z]*' ORDER BY term",
      "DROP TABLE temp.docs_whole_words",
      "DROP TABLE temp.docs_whole",
  }) do
    out[#out + 1] = statement
  end
  return out
end

--- The pragmas that set a database up to be reproducible, for the
--- schema `qualifier` names; they must run before its first table.
function schema.settings(qualifier: string): {string}
  local out: mut {string} = {}
  for _, setting in ipairs(settings) do
    out[#out + 1] = "PRAGMA " .. qualifier .. setting
  end
  return out
end

--- `db` as a handle of the schema, once its database holds the tables. On a database with no schema object, it
--- runs [`schema.settings`] first. Then [`Sqlite.hold`] makes the tables in one transaction on a writable handle
--- and checks them on any.
function schema.hold(db: Sqlite.Handle): (Build) | (nil, Failure)
  local objects, count_why = db:one("SELECT count(*) FROM main.sqlite_schema")
  if objects == nil then
    return nil, count_why or Failure.new("internal.build.schema: schema object count returned no row")
  end
  if objects:integer(1) == 0 then
    for _, statement in ipairs(schema.settings("")) do
      local ok, why = db:exec(statement)
      if not ok then return nil, why end
    end
  end
  return Sqlite.hold(db, Build)
end

--- Runs `fill` on a new database in memory that holds the schema, then closes it. Returns whether `fill` succeeded,
--- and why not.
function schema.in_memory(fill: function(Build): boolean, string): boolean, string
  local opened, open_trouble = Sqlite.memory()
  if opened == nil then return false, tostring(open_trouble) end
  local db, hold_trouble = schema.hold(opened)
  if db == nil then
    local _, _ = opened:close()
    return false, tostring(hold_trouble)
  end
  local ok, trouble = fill(db)
  local _, _ = db:close()
  if not ok then return false, trouble end
  return true, ""
end

--- The query that gives one digest of the data tables a binary carries
--- that `cosmic pack --refresh` replaces without moving its runtime identity
--- (core/store.c, `runtime`): every zone by name and bytes, every CA
--- root by digest, label and bytes, every web asset by name, version and
--- digest, in key order, under the schema
--- `qualifier` names. `cosmic test` keys each verdict on it, computed
--- from the running binary's own rows ([`internal.build.test_key`]), so a test that
--- read a zone or a root runs again on a binary that carries others.
function schema.tables_digest(qualifier: string): string
  return "SELECT lower(hex(sha256('zoneinfo' || char(10) || " ..
    "coalesce((SELECT group_concat(name || ' ' || lower(hex(sha256(data))), " ..
    "char(10) ORDER BY name) FROM " .. qualifier .. "zoneinfo), '') || char(10) || " ..
    "'ca_roots' || char(10) || coalesce((SELECT group_concat(lower(hex(sha256)) || " ..
    "' ' || lower(hex(label)) || ' ' || lower(hex(sha256(der))) || ' ' || distrust_after, char(10) " ..
    "ORDER BY sha256, label, der) FROM " .. qualifier .. "ca_roots), '') || char(10) || " ..
    "'ca_revoked' || char(10) || coalesce((SELECT group_concat(kind || ' ' || lower(hex(name)) || " ..
    "' ' || lower(hex(value)), char(10) ORDER BY kind, name, value) FROM " .. qualifier ..
    "ca_revoked), '') || char(10) || 'web_assets' || char(10) || coalesce((SELECT group_concat(name || ' ' || " ..
    "version || ' ' || sha256, char(10) ORDER BY name) FROM " .. qualifier .. "web_assets), ''))))"
end

return schema
