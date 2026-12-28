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

-- `bytecode` comes before `source` because every `require` reads it. SQLite reaches a column by walking the row's
-- overflow-page chain past earlier columns, so putting `bytecode` first keeps `require` from paging through the much
-- larger `source` text. The Lua that `tl` generates is not stored here, because nothing that reads this database
-- loads it. The working database's `compiled` table keeps it for the build, with the bytecode as `string.dump` wrote
-- it. `bytecode` is stored uncompressed ([`internal.build.writer`]): every start loads it, and inflating it is a
-- tenth of a start that loads two hundred modules, while storing it uncompressed costs the database half its bytecode
-- again. Databases from older builds store it raw-deflated. The core tells the formats apart by the first byte
-- (core/compress.h's `cosmic_stored_chunk`) and inflates when loading a module and in [`Store.bytecode`]. Queries
-- read it through `chunk(bytecode)`, which returns the `string.dump` bytes either way, so no digest or key changes
-- with how it is stored. `source` is stored raw-deflated (`deflate(X)`), as are declarations: only an uncaught
-- error's line and [`Store.source`] read it, and it is most of a module row's size. A WITHOUT ROWID lookup compares
-- wide records and can read their overflow chains even when only `path` is needed. A separate narrow primary-key
-- index keeps unrelated bytecode out of a `require`.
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

-- Literal `require` targets in the source that the type checker reads for each `path` (its declaration if it has
-- one), whether or not the projection holds the target as a module. The type checker follows these (declarations are
-- checked, never loaded), so [`internal.build.plans`]'s `dependency_keys` reads this table instead of re-parsing
-- embedded sources. Nothing that decides what to load reads this table, because a closure over it would make
-- declaration-only modules loadable. Each module also has a row with an empty `requires` value, so a module with no
-- imports can be distinguished from one absent from the table.
local DECL_IMPORTS <const> = "CREATE TABLE decl_imports " .. [[(path TEXT NOT NULL,
                       requires TEXT NOT NULL,
                       PRIMARY KEY (path, requires)) WITHOUT ROWID]]

-- Names that a module's own block binds to another module once and to nothing else
-- ([`internal.build.syntax_analyzer`]'s `Bound`). This resolves `name.Member` in types the module declares (such as
-- `record Entry is Stream.ArchiveEntry`), which [`internal.cosmic.alias_members`] follows. Unlike `imports`,
-- `requires` need not be a module in the projection.
local BOUND <const> = "CREATE TABLE bound " .. [[(path TEXT NOT NULL,
                name TEXT NOT NULL,
                requires TEXT NOT NULL,
                PRIMARY KEY (path, name)) WITHOUT ROWID]]

local DECLS <const> = "CREATE TABLE decls " .. [[(path TEXT PRIMARY KEY,
                source BLOB NOT NULL) WITHOUT ROWID]]

-- Modules exposed to a reader with only the binary: those covered by a public source ([`internal.cosmic.symbols`]'s
-- `public_only`). The projection writes this table ([`internal.build.writer`]). The tool carries the standard
-- library's rows; a program carries its project's rows, plus the standard library's if it checks Teal
-- ([`internal.build.embed`]).
local PUBLIC_MODULES <const> = "CREATE TABLE public_modules (path TEXT PRIMARY KEY) WITHOUT ROWID"

-- Raw-deflated stubs for each standard-library module (internal.build.syntax_stub), given to a project's type checker
-- in place of the module's source. Only cosmic's own projection, the tool, and programs that check Teal
-- ([`internal.build.embed`]) fill this table.
local STUBS <const> = "CREATE TABLE stubs " .. [[(path TEXT PRIMARY KEY,
                source BLOB NOT NULL) WITHOUT ROWID]]

-- Declaration locations for types and their members in each standard-library module
-- ([`internal.build.syntax_places`]), referencing the source in `modules` (the working database's `places` for that
-- source, keyed by module). `cosmic lsp` uses this table for go-to-definition on symbols in the binary's own
-- `cosmic.*` modules when a project's working database does not hold them ([`internal.build.lsp.source`]'s `places`).
-- `line` and `column` start at 1, and `length` is in bytes. `plain` is 1 if the name's line contains only ASCII and
-- the protocol numbers preceding lines the same way the lexer does. Only cosmic's own projection and the tool fill
-- this table; a program has no editor to serve.
local PLACES <const> = "CREATE TABLE places " .. [[(module TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  symbol TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  line INTEGER NOT NULL,
                  column INTEGER NOT NULL,
                  length INTEGER NOT NULL,
                  plain INTEGER NOT NULL,
                  PRIMARY KEY (module, ordinal)) WITHOUT ROWID]]

-- Type members declared by each standard-library module ([`internal.build.syntax_members`]): the working database's
-- `members` for the source in `modules`, keyed by module. `doc` holds the symbol's doc comment text (or "" if none),
-- which the working database stores in `docs`. `cosmic lsp` uses this table to complete type members for the binary's
-- own `cosmic.*` modules when a project's working database does not hold them ([`internal.build.lsp.source`]'s
-- `members`). Only cosmic's own projection and the tool fill this table; a program has no editor to serve.
local MEMBERS <const> = "CREATE TABLE members " .. [[(module TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  owner TEXT NOT NULL,
                  name TEXT NOT NULL,
                  kind TEXT NOT NULL,
                  scope TEXT NOT NULL,
                  type TEXT NOT NULL,
                  doc TEXT NOT NULL,
                  PRIMARY KEY (module, ordinal)) WITHOUT ROWID]]

-- The file that a standard-library module (the syscall modules, from `core/*.h`) is generated from, raw-deflated like
-- a source. This table sits beside the module's `places`, which hold the lines of that file (`origin_lines` in
-- [`internal.build.syntax_derivation`]). `cosmic lsp` writes the file below the build directory and responds with a
-- place there. `sha256` holds the file's hash as hex. Only cosmic's own projection and the tool fill this table.
local ORIGINS <const> = "CREATE TABLE origins " .. [[(module TEXT PRIMARY KEY,
                  file TEXT NOT NULL,
                  sha256 TEXT NOT NULL,
                  source BLOB NOT NULL) WITHOUT ROWID]]

-- A project's static assets ([`Layout.static`]), one row per file. `program` is "" for a file under `static/` (shared
-- by every program) or `<name>` for a file under `cmd/<name>/static/`. `path` is relative to that `static/` directory
-- ("css/app.css"). Each row also holds the file bytes, their lowercase hex SHA-256, the Content-Type
-- ([`cosmic.mime`]), the gzip bytes when worth sending ([`Mime.gzip`]) or NULL, and the zstd bytes when worth sending
-- ([`Mime.zstd`]) or NULL. [`cosmic.web.assets`] reads this table from the program's own database, where each row's
-- `program` is "" and the program's own files overlay the shared files ([`internal.build.embed`], which also puts the
-- Workers a program deploys there).
local PAYLOAD <const> = "CREATE TABLE payload " .. [[(program TEXT NOT NULL DEFAULT '',
                  path TEXT NOT NULL,
                  data BLOB NOT NULL,
                  sha256 TEXT NOT NULL,
                  type TEXT NOT NULL,
                  gzip BLOB,
                  zstd BLOB,
                  PRIMARY KEY (program, path)) WITHOUT ROWID]]

-- The IANA time zone database, one TZif file per zone name. [`cosmic.time`] reads it if the host has no zone files of
-- its own.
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

-- Each resolved link in a module's comments or in a Markdown, C or Zig file's text ([`internal.build.link_index`]).
-- For a Markdown, C or Zig file, `from_module` is "". Each row records the link's location, its form ("shortcut",
-- "inline" or "reference"), its source ("comment", "doc" for a doc comment, or "text" for a Markdown file), its text,
-- and its target by `kind`: a "symbol" of `module` (`symbol` as `docs` holds it, or "" for the module's own row), a
-- "file" or directory at `path` from the root, or an "anchor" of the file at `path`. Any column that does not apply
-- is "". Keyed by target first, like `uses`, because a reader asks what links to a target.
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

-- The CA roots the binary trusts ([`internal.build.roots`]), one DER certificate per row, filled and carried like the
-- bill of materials. This is a rowid table because a WITHOUT ROWID row past about a thousand bytes spills onto its
-- own overflow page, which would more than double this table's size. Rows are inserted in `sha256` order to keep the
-- file identical on every build, and [`internal.build.roots`] never writes a certificate twice. `distrust_after`
-- comes from [`internal.build.roots.Root`].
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

-- Each whole lowercase word of three or more letters in `docs`, with the number of rows that contain it. When a
-- search finds nothing, [`cosmic.doc`] reads this table to find the word a misspelling meant. Filled with the indexes
-- ([`schema.rebuild`]).
local DOCS_WORDS <const> = "CREATE TABLE docs_words (word TEXT PRIMARY KEY, rows INTEGER NOT NULL) WITHOUT ROWID"

-- Each FTS5 virtual table, in creation order, after every ordinary table and index. External-content mode
-- (`content=`) keeps the searchable text in the content table rather than duplicating it into the index's shadow
-- storage. The documentation and example indexes stem their words (`porter`), so a search for "reading files" finds a
-- comment that says "reads a file". `catalog_fts` keeps the plain tokenizer because an error message is matched as
-- spelled, not as a word query. `docs_fts` indexes each text as a reader sees it, without its `@entry` lines
-- ([`schema.rebuild`]), so its indexed text differs from `docs`. A 'rebuild', 'integrity-check' or 'delete' fed from
-- `docs` would put the tag's words back or report a mismatch.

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

--- The indexes of the `docs` table. A lookup by name reads a symbol by its last name, its source spelling or its
--- module rather than scanning every row. A module is found by the end of its name in `docs_by_module_row`. A public
--- source's filter ([`internal.cosmic.symbols`]'s `shown_docs`) finds a module's `local` declarations in
--- `docs_by_local`. A query returns the same rows with or without these indexes, so a database without them is only
--- slower to read. `docs_by_last_name` indexes `last_name("symbol")` from [`internal.cosmic.symbols`], and
--- `docs_by_local` uses its `local_index`. A query uses an index only when it spells the same expression, which
--- internal/build/schema_test.tl checks.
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

--- Returns the statements that create an empty database under `qualifier`, in order: every table, then every index,
--- then every FTS5 index. Pass `"out."` for an attached schema of that name, or `""` for the connection's own schema.
function schema.create(qualifier: string): {string}
  local out: mut {string} = {}
  for statement in (Build.ddl .. ";\n"):gmatch("(.-);\n") do
    local head = statement:match("^CREATE VIRTUAL TABLE ") or statement:match("^CREATE TABLE ") or
      assert(statement:match("^CREATE INDEX "), statement)
    out[#out + 1] = head .. qualifier .. statement:sub(#head + 1)
  end
  return out
end

--- Returns the statements that rebuild each FTS5 index from its content table's current rows and populate
--- `docs_words`, under `qualifier` as in `create`. Run them once the tables are filled: this is the documented way to
--- bulk-load an external-content FTS5 table without sync triggers, which a write-once database does not need.
--- `docs_fts` and `docs_words` insert each `docs` text without its `@entry` lines ([`link_text.untagged_sql`]) rather
--- than using FTS5 rebuild. If `worded` is true, `docs_words` already holds the words for `docs` and is left
--- unchanged.
function schema.rebuild(qualifier: string, worded?: boolean): {string}
  local out: mut {string} = {}
  for name in Build.ddl:gmatch("CREATE VIRTUAL TABLE (%S+)") do
    if name == "docs_fts" then
      -- A doc's `@entry` line is a tag for the dead-code check and is not shown to readers, so search does not match
      -- it either. The index holds each text as a reader sees it, not the raw content row.
      out[#out + 1] = "INSERT INTO " .. qualifier .. "docs_fts (rowid, symbol, signature, text) SELECT id, symbol, " ..
        "signature, " .. link_text.untagged_sql("text") .. " FROM " .. qualifier .. "docs ORDER BY id"
    else
      out[#out + 1] = "INSERT INTO " .. qualifier .. name .. "(" .. name .. ") VALUES ('rebuild')"
    end
  end
  if worded == true then return out end
  -- Counts the whole words of `docs`. `docs_fts` stores only stems, which are not words to show a reader or search
  -- for again. A temporary unstemmed index counts them without storing positions or sizes, which are unused.
  -- [`cosmic.doc`]'s `scope_to_program` counts a program's words the same way when running from source, so keep both
  -- in sync.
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

--- Returns the pragmas that configure the schema named by `qualifier` for a reproducible database. They must run
--- before creating its first table.
function schema.settings(qualifier: string): {string}
  local out: mut {string} = {}
  for _, setting in ipairs(settings) do
    out[#out + 1] = "PRAGMA " .. qualifier .. setting
  end
  return out
end

--- Returns `db` as a handle of the schema once its database holds the tables. On a database with no schema objects,
--- runs [`schema.settings`] first. Then [`Sqlite.hold`] creates the tables in one transaction on a writable handle
--- and checks them on any handle.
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

--- Runs `fill` on a new in-memory database that holds the schema, then closes it. Returns true if `fill` succeeds, or
--- false and an error message on failure.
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

--- Returns the query that computes one digest of the data tables a binary carries that `cosmic pack --refresh`
--- replaces without changing its runtime identity (core/store.c, `runtime`), under the schema named by `qualifier`.
--- It hashes every zone by name and bytes, every CA root by digest, label and bytes, and every web asset by name,
--- version and digest, in key order. `cosmic test` keys each verdict on this digest from the running binary's own
--- rows ([`internal.build.test_key`]), so a test that read a zone or a root runs again on a binary carrying different
--- rows.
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
