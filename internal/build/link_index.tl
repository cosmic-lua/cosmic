--- Resolves each link in a projection's modules and writes it to the `links` table ([the schema](schema.tl)) as the
--- projection is written ([`internal.build.writer`]).
---
--- Parsing records each link as written (`link_text.found`), keyed by its source hash like other parsed rows. The
--- stage does the same for each Markdown, C and Zig file that `cosmic fix` checks ([`internal.build.work`]'s
--- `linked`), with no module name on those rows. A link's target cannot be resolved during parsing because a parse
--- sees only one source, while cross-module symbols are known only after all modules are parsed. Links are therefore
--- resolved here as the projection is written, using the same rule `cosmic fix` uses ([`link_resolve.resolve`]).
--- Resolution checks the projection being written rather than a previous build's database: its `docs` rows (which the
--- plan's keys already sign) and the files the stage found in the tree (`staged_files`), never the disk.
---
--- Those files are therefore part of the projection's signature ([`Pending.digest`]): every file's path, and every
--- link in non-module files. When such a file is added or removed, the digest changes and the next build rewrites the
--- projection instead of keeping a row for a missing file. Validating links is `cosmic check`'s job, so anchors are
--- kept as written, and a link to a file the stage does not find (such as a file in a vendored tree) produces no row.
---
--- A project's links are resolved against its own projection and the standard library the running binary carries
--- ([`Library`]), matching how `cosmic fix` resolves them. That keeps a link to [`cosmic.fs.read`] beside a link to
--- the project's own symbols. The binary's docs are not part of the working database, so what determines them is
--- signed too. A binary carrying other docs writes the projection again. cosmic's own tree documents its standard
--- library itself and resolves against its own projection alone.

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local AnalysisSchema = require("lang.analysis_schema")
local bind = require("internal.build.bind")
local link_resolve = require("internal.build.link_resolve")
local link_text = require("internal.cosmic.link_text")
local Stamp = require("internal.build.stamp")
local symbol_index = require("internal.build.symbol_index")
local symbols = require("internal.cosmic.symbols")
local type work_schema = require("internal.build.work_schema")
local type Database = work_schema.Database
-- Declares what text this module reads ([`internal.build.code_walk`]'s `markers`): all.
local _ = require("internal.build.reads.all")

local record link_index
  --- One link as a parse or the stage recorded it, with the module and file it is in. `from_module` is "" for a file
  --- that is not a module.
  record Raw
    from_module: string
    from_file: string
    line: integer
    column: integer
    form: string
    --- What the link is in, as a row of `links` says it.
    source: string
    text: string
    target: string
    own: boolean
    alias: string
  end

  --- The files the stage found, each path from the root, and the directories
  --- above them, with "file" or "dir" for each.
  type Kinds = {string: string}

  --- One row of the projection's `links` ([`internal.build.schema`]).
  record Row
    module: string
    symbol: string
    path: string
    anchor: string
    from_file: string
    line: integer
    column: integer
    from_module: string
    kind: string
    form: string
    source: string
    text: string
  end

  --- The standard library a project's links may name besides its own symbols. The docs come from `databases`, each
  --- covering the modules no earlier database holds, as `cosmic docs` shows them to a project.
  record Library
    --- What determines those docs, signed into the projection
    --- ([`Pending.digest`]) in their place.
    identity: string
    --- Opens and returns the databases only when a link asks for a symbol. Returns nil and an error message if they
    --- cannot be opened. A library that carries no databases leaves this field nil.
    databases?: function(): {Sqlite.Handle}?, string
  end

  --- What a projection's links are resolved from beside its own rows, which are not in yet.
  record Pending
    --- What the links may name besides the projection's own symbols:
    --- nil for cosmic's own tree.
    library: Library?
    --- [`link_index.digest`] of the rows of the working database.
    digest: string
  end

  --- The row of `meta` a tool's database names its library by ([`link_index.library_digest`]).
  library_key: string

  --- A library of nothing: links name the projection's own symbols alone.
  mut none: Library
end

link_index.none = {
  identity = "",
}

link_index.library_key = "library_docs"

--- Returns the digest of what a project's links may read from the library in `db` ([`index_of`]). This includes the
--- modules `db` covers, which modules are public, each row of its docs except the text and line (which no link
--- reads), and the names its modules bind. Every module's bound names are included because a name may be followed
--- through a module with no docs. A new `require` in such a module changes the digest too. The builder of a tool's
--- database records the digest in that database ([`internal.build.writer`]'s `carried`) under
--- [`link_index.library_key`]. Returns nil and an error message if `db` cannot be read.
function link_index.library_digest(db: Sqlite.Handle): string?, string
  local row, trouble = db:one("SELECT lower(hex(sha256(" ..
      "coalesce((SELECT group_concat(quote(path), char(10)) FROM (" .. symbols.owned_modules("") .. ")), '') " ..
      "|| char(10, 10) || " ..
      Stamp.joined("quote(path)", "public_modules", "path") .. " || char(10, 10) || " ..
      Stamp.joined("quote(id) || ' ' || quote(module) || ' ' || quote(symbol) || ' ' || quote(source_symbol) || ' ' || " ..
          "quote(file) || ' ' || quote(kind) || ' ' || quote(signature) || ' ' || quote(exported)", "docs", "id") ..
      " || char(10, 10) || " ..
      Stamp.joined("quote(path) || ' ' || quote(name) || ' ' || quote(requires)", "bound", "path, name") .. ")))")
  if row == nil then return nil, tostring(trouble) end
  return row:text(1), ""
end

--- Returns the standard library of the binary running this build, backed by its own database. The library is
--- identified by the digest of the docs a link reads ([`link_index.library_digest`]), so a tool rebuilt with the same
--- docs resolves a project's links to the same rows. If the database records no library digest, it falls back to the
--- binary's `boot_hash`, which hashes every file of the tree it was built from
--- ([`internal.build.identity.record_fingerprint`]). A binary with neither carries no database and no docs. An error
--- from the store (such as in a test that does not declare `store`) is reported as a library error.
function link_index.running(): link_index.Library
  local docs = Store.meta("library_docs")
  return {
    identity = if docs ~= nil then "library " .. docs else "binary " .. (Store.meta("boot_hash") or "") end,
    databases = function(): {Sqlite.Handle}?, string
      -- The binary's own database is last, after any that a process attached.
      local ok, all = pcall(Store.databases)
      if not ok then
        return nil, "the standard library a project's links name: " .. tostring(all)
      end
      local last = all[#all]
      if last == nil then
        return {}, ""
      end
      return { last }, ""
    end,
  }
end

local text = bind.text

--- Every link the parse recorded in a planned module or a declaration, each under the module its docs name. The
--- compiler a boot puts in, which [`internal.build.derivation`] names `lang/`, is the tree's by no link: it is that
--- tree's Lua. Also includes every link the stage read from a file that is not a module (`linked`).
local raw_links =
  "SELECT m.path AS from_module, i.file, l.line, l.column, l.form, " ..
  "CASE l.doc WHEN 1 THEN 'doc' ELSE 'comment' END, l.text, l.target, l.own, l.alias " ..
  "FROM (SELECT path FROM plan UNION SELECT path FROM inputs WHERE " .. AnalysisSchema.declaration("kind") .. ") m " ..
  "JOIN inputs i ON i.path = m.path AND i.origin <> 'vendor' " ..
  "JOIN links l ON l.source_hash = i.source_hash " ..
  "UNION ALL SELECT '', f.path, l.line, l.column, l.form, " ..
  "CASE f.kind WHEN 'markdown' THEN 'text' ELSE 'comment' END, l.text, l.target, l.own, '' " ..
  "FROM linked f JOIN linked_found l ON l.sha256 = f.sha256 AND l.kind = f.kind"

--- The staged files that links resolve against: files the build consumes, files the tool is made of, and files read
--- for their links. From the remaining files, which are read only for TODOs (`scanned`), this includes only a file
--- whose name or a directory above it matches the last segment of some link's target (without its anchor or query).
--- That way, a log a program writes into the tree does not change the digest. A link that writes such a name with a
--- percent escape produces no row.
local staged_files <const> = "SELECT path FROM files UNION SELECT path FROM tool UNION SELECT path FROM linked " ..
  "UNION SELECT s.path FROM scanned s, json_each('[' || replace(json_quote(s.path), '/', '\",\"') || ']') part " ..
  "WHERE part.value IN (SELECT substr(target, length(rtrim(target, replace(target, '/', ''))) + 1) FROM (" ..
  "SELECT rtrim(substr(target, 1, min(instr(target || '#', '#'), instr(target || '?', '?')) - 1), '/') AS target FROM (" ..
  "SELECT l.target FROM inputs i JOIN links l ON l.source_hash = i.source_hash UNION " ..
  "SELECT l.target FROM linked f JOIN linked_found l ON l.sha256 = f.sha256 AND l.kind = f.kind)))"

--- A hash of what the `links` rows depend on besides the projection's own rows: the staged files' paths and each link
--- in a file that is not a module. An edit that changes no link in such a file does not change this hash.
local digest_sql <const> = "SELECT lower(hex(sha256(" ..
  Stamp.joined("path", "(" .. staged_files .. ")", "path") .. " || char(10, 10) || " ..
  Stamp.joined("quote(f.path) || ' ' || l.line || ' ' || l.column || ' ' || l.form || ' ' || f.kind || ' ' || " ..
      "quote(l.text) || ' ' || quote(l.target) || ' ' || l.own",
    "linked f JOIN linked_found l ON l.sha256 = f.sha256 AND l.kind = f.kind", "f.path, l.ordinal") ..
  " || char(10, 10) || ?1)))"

--- The root passed to the resolver, used as a prefix for every path queried. It is a name no link can write, so `../`
--- and the root's own name cannot lead back into it. No link is resolved on disk.
local ROOT <const> = "/\n"

--- Returns a context over the files `kinds` lists, with `symbols` and `member` backed by the given functions.
local function staged(kinds: link_index.Kinds,
                      symbols_of: function(string): {link_resolve.Symbol}?, string,
                      member_of: function(string, string): {link_resolve.Symbol}?, string): link_resolve.Context
  return {
    root = ROOT,
    kind = function(path: string): string? return kinds[path:sub(#ROOT + 2)] end,
    read = function(_: string): string? return nil end,
    -- The stage holds a file under the path where it found it, even through a symbolic link. Where a symbolic link
    -- leads is for `cosmic check` to judge.
    real = function(path: string): string? return path end,
    unbuilt = function(): string? return nil end,
    symbols = symbols_of,
    member = member_of,
    checked = true,
  }
end

--- Returns an empty declaration set, for a name whose declaration in its file the parse did not record (a reference's
--- label).
local function nothing_declared(): link_text.Declared
  return { names = {}, aliases = {} }
end

--- Returns a function that gives what the link's file declares for its target: the name, if the file declares it, and
--- the alias for its first part.
local function declared_for(raw: link_index.Raw): function(): link_text.Declared
  return function(): link_text.Declared
    local out: link_text.Declared = { names = {}, aliases = {} }
    local name = link_text.name_of(raw.target)
    if name ~= nil then
      local dotted = name:gsub(":", ".")
      if raw.own then
        out.names[dotted] = true
      end
      local first = dotted:match("^([%a_][%w_]*)%.")
      if first ~= nil and raw.alias ~= "" then
        out.aliases[first] = raw.alias
      end
    end
    return out
  end
end

--- Returns the name from a reference's code-span label (`` [`x`] `` with a definition of `` `x` ``), which decides
--- what the link names like a shortcut. Returns nil for any other link.
local function label_of(raw: link_index.Raw): string?
  if raw.form ~= "reference" or raw.target:match("^%a[%w+.-]*:") ~= nil then
    return nil
  end
  return link_text.shortcut_target(raw.text)
end

--- Returns the rows of [`raw_links`] in `db` that match `wanted`, an SQL condition on the module (`''` for no
--- module). Returns nil and an error message if the query fails.
local function raw_rows(db: Database, wanted: string): {link_index.Raw}?, string
  local found, trouble = db:rows("SELECT * FROM (" .. raw_links .. ") WHERE " .. wanted .. " ORDER BY 2, 3, 4")
  if found == nil then
    return nil, tostring(trouble)
  end
  local rows: mut {link_index.Raw} = {}
  for _, row in ipairs(found) do
    rows[#rows + 1] = {
      from_module = row:text(1), from_file = row:text(2),
      line = row:integer(3), column = row:integer(4),
      form = row:text(5), source = row:text(6), text = row:text(7), target = row:text(8),
      own = row:integer(9) == 1, alias = row:text(10),
    }
  end
  return rows, ""
end

--- Returns the digest of what the links of `db` depend on besides the projection's own rows ([`link_index.Pending`]'s
--- `digest`), including `library` beside `db`'s own symbols. Returns nil and an error message if `db` cannot be
--- queried.
function link_index.digest(db: Database, library: link_index.Library?): string?, string
  local row, trouble = db:one(digest_sql, { text(if library ~= nil then library.identity else "" end) })
  if row == nil then
    return nil, tostring(trouble)
  end
  return row:text(1), ""
end

--- Returns the files `db`'s stage found and the directories above them, or nil and an error message if the query
--- fails.
local function kinds_of(db: Database): link_index.Kinds?, string
  local found, trouble = db:rows(staged_files)
  if found == nil then
    return nil, tostring(trouble)
  end
  local kinds: mut {string: string} = { [""] = "dir" }
  for _, row in ipairs(found) do
    local path = row:text(1)
    kinds[path] = "file"
    local above = path:match("^(.*)/[^/]*$")
    while above ~= nil and kinds[above] == nil do
      kinds[above] = "dir"
      above = above:match("^(.*)/[^/]*$")
    end
  end
  return kinds, ""
end

--- Returns what the links of `db` are resolved from besides the projection's own rows. `library` is what links may
--- name besides `db`'s own symbols, or nil if there is no library. Returns nil and an error message if computing the
--- digest fails.
function link_index.pending(db: Database, library: link_index.Library?): link_index.Pending?, string
  local digest, trouble = link_index.digest(db, library)
  if digest == nil then
    return nil, trouble
  end
  return { library = library, digest = digest }, ""
end

--- Returns a symbol index from the databases listed by `qualifiers` in `db` (showing every row), followed by
--- `library`'s databases as `cosmic docs` shows them to a project. Each module is taken from the first database that
--- holds it, matching [`docs.view`] ([`symbols.owned_modules`]) and [`internal.build.links`] for `cosmic fix`.
--- Returns nil and an error message if opening or reading a database fails.
local function index_of(db: Database, qualifiers: {string}, library: link_index.Library?): symbol_index.Index?, string
  local held: mut {symbol_index.Held} = {}
  for _, qualifier in ipairs(qualifiers) do
    held[#held + 1] = { db = db, qualifier = qualifier, public = false }
  end
  local open = if library ~= nil then library.databases else nil end
  if open ~= nil then
    local databases, trouble = open()
    if databases == nil then return nil, trouble end
    for _, from in ipairs(databases) do
      held[#held + 1] = { db = from, qualifier = "", public = true }
    end
  end
  return symbol_index.over(held)
end

--- What one link names when it resolves to a single target that a `links` row can represent: a symbol, a file or an
--- anchor.
local record Answer
  kind: string
  module: string
  symbol: string
  path: string
  anchor: string
end

--- Returns a function that resolves one of `db`'s links against the `docs` of the databases listed by `qualifiers` in
--- `db` and of `library`, or nil and an error message if setup fails. The returned function returns an [`Answer`],
--- false if the link does not name a single target, or nil and an error message on failure. Symbols are read the
--- first time a link asks for a symbol, so a fill that asks for no symbols reads none.
local function resolving(db: Database, library: link_index.Library?, qualifiers: {string}):
    (function(link_index.Raw): (Answer | boolean) | (nil, string)) | (nil, string)
  local kinds, kinds_trouble = kinds_of(db)
  if kinds == nil then return nil, kinds_trouble end
  local asked = symbol_index.asked(function(): symbol_index.Index?, string
    return index_of(db, qualifiers, library)
  end)
  local using = link_resolve.resolver(staged(kinds, asked.symbols, asked.member))
  return function(raw: link_index.Raw): (Answer | boolean) | (nil, string)
    local from = ROOT .. "/" .. raw.from_file
    local target, _ = link_resolve.resolve(using, from, raw.target, declared_for(raw),
      raw.form ~= "shortcut")
    -- A code-span label names its symbol when the definition names the
    -- file that declares it, as [`internal.build.links`] checks.
    local label = label_of(raw)
    if label ~= nil and target ~= nil and target.kind == "file" then
      local named, _ = link_resolve.resolve(using, from, label, nothing_declared, false)
      if named ~= nil and named.kind == "symbol" and named.file == target.path then
        target = named
      end
    end
    local trouble = using.trouble
    if trouble ~= nil then
      return nil, trouble
    end
    if target == nil then
      return false
    end
    local kind, module, symbol = target.kind, target.module, target.symbol
    if kind == "declared" and raw.from_module ~= "" then
      -- A name the file declares is a symbol of its own module when
      -- that module documents it (a parameter or a block's local is not).
      local own, own_trouble = asked.member(raw.from_module, target.name)
      if own == nil then
        return nil, own_trouble
      end
      if #own == 1 then
        kind, module, symbol = "symbol", own[1].module, own[1].symbol
      end
    end
    if kind == "symbol" or kind == "file" or kind == "anchor" then
      return { kind = kind, module = module, symbol = symbol, path = target.path, anchor = target.anchor }
    end
    return false
  end
end

--- Returns the `links` row for `raw`, resolved to `answer`.
local function row_of(raw: link_index.Raw, answer: Answer): link_index.Row
  return { module = answer.module, symbol = answer.symbol, path = answer.path, anchor = answer.anchor,
    from_file = raw.from_file, line = raw.line, column = raw.column, from_module = raw.from_module,
    kind = answer.kind, form = raw.form, source = raw.source, text = raw.text }
end

--- Writes `rows` to the projection's `links` under `qualifier`, in key order.
local function write_rows(db: Database, rows: mut {link_index.Row}, qualifier: string): boolean, string
  table.sort(rows, function(a: link_index.Row, b: link_index.Row): boolean
    if a.module ~= b.module then return a.module < b.module end
    if a.symbol ~= b.symbol then return a.symbol < b.symbol end
    if a.path ~= b.path then return a.path < b.path end
    if a.anchor ~= b.anchor then return a.anchor < b.anchor end
    if a.from_file ~= b.from_file then return a.from_file < b.from_file end
    if a.line ~= b.line then return a.line < b.line end
    return a.column < b.column
  end)
  local prepared, prepare_trouble = db:prepare(
    "INSERT INTO " .. qualifier .. "links (module, symbol, path, anchor, from_file, line, " ..
      "column, from_module, kind, form, source, text) " ..
      "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)")
  if prepared == nil then
    return false, tostring(prepare_trouble)
  end
  local put: Sqlite.Statement = prepared
  for _, row in ipairs(rows) do
    local ok, trouble = put:run({ text(row.module), text(row.symbol), text(row.path), text(row.anchor),
      text(row.from_file), { integer = row.line }, { integer = row.column },
      text(row.from_module), text(row.kind), text(row.form), text(row.source),
      text(row.text) })
    if not ok then
      put:close()
      return false, tostring(trouble)
    end
  end
  put:close()
  return true, ""
end

--- Returns an SQL condition checking that each module in `temp.links_moved` has the same rows in `table_name` in both
--- the projection and the base, comparing `columns` ordered by `order`, with `module` as the module column.
local function alike(table_name: string, columns: string, module: string, order: string): string
  local function rows(from: string): string
    return "SELECT " .. columns .. ", row_number() OVER (PARTITION BY " .. module .. " ORDER BY " .. order .. ") FROM " ..
      from .. table_name .. " WHERE " .. module .. " IN (SELECT path FROM temp.links_moved)"
  end
  return "NOT EXISTS (" .. rows("out.") .. " EXCEPT " .. rows("prev.") .. ") AND NOT EXISTS (" .. rows("prev.") ..
    " EXCEPT " .. rows("out.") .. ")"
end

--- The columns of a row of `docs` a link is resolved by.
local symbol_columns <const> = "module, symbol, source_symbol, file, kind, signature, exported"

--- SQL statements that fill `temp.links_stand` with entries whose links match the base attached as `prev` and still
--- resolve to the same targets: `''` for files that are not modules, each module in `temp.reused`
--- ([`internal.build.writer`]), whose source matches the base, and each declaration whose source matches the base.
--- The table stays empty if any symbol in the projection under `out` differs from the base, because any link may name
--- that symbol.
local stand <const>: {string} = {
  "DROP TABLE IF EXISTS temp.links_moved",
  "DROP TABLE IF EXISTS temp.links_stand",
  "CREATE TEMP TABLE links_moved AS SELECT path FROM out.modules WHERE path NOT IN (SELECT path FROM temp.reused) " ..
    "UNION SELECT path FROM prev.modules WHERE path NOT IN (SELECT path FROM temp.reused) " ..
    "UNION SELECT o.path FROM out.decls o LEFT JOIN prev.decls p ON p.path = o.path WHERE p.source IS NOT o.source",
  "CREATE TEMP TABLE links_stand (path TEXT PRIMARY KEY) WITHOUT ROWID",
  "INSERT INTO temp.links_stand (path) SELECT path FROM (SELECT '' AS path UNION ALL SELECT path FROM temp.reused " ..
    "UNION ALL SELECT path FROM out.decls WHERE path NOT IN (SELECT path FROM temp.links_moved)) WHERE " ..
    "NOT EXISTS (SELECT path FROM out.modules EXCEPT SELECT path FROM prev.modules) AND " ..
    "NOT EXISTS (SELECT path FROM prev.modules EXCEPT SELECT path FROM out.modules) AND " ..
    alike("docs", symbol_columns, "module", "id") .. " AND " .. alike("bound", "path, name, requires", "path", "name"),
}

--- Writes the links of `db` that name a single target in the projection under `qualifier` (`"out."`) or in
--- `pending`'s library to that projection's `links`. When `standing` is true, the projection attached as `prev` is a
--- base whose links were resolved from `pending`, with `temp.reused` holding the unchanged modules: links for entries
--- in [`stand`] are copied from `prev`, and only the rest are resolved.
function link_index.fill(db: Database, pending: link_index.Pending, standing: boolean): boolean, string
  local wanted = "1"
  if standing then
    for _, statement in ipairs(stand) do
      local ok, trouble = db:exec(statement)
      if not ok then return false, tostring(trouble) end
    end
    local carried, trouble = db:exec(
      "INSERT INTO out.links SELECT * FROM prev.links WHERE from_module IN (SELECT path FROM temp.links_stand)")
    if not carried then return false, tostring(trouble) end
    wanted = "from_module NOT IN (SELECT path FROM temp.links_stand)"
  end
  local raws, raws_trouble = raw_rows(db, wanted)
  if raws == nil then return false, raws_trouble end
  local resolve, resolve_trouble = resolving(db, pending.library, { "out." })
  if resolve == nil then return false, resolve_trouble end
  local rows: mut {link_index.Row} = {}
  for _, raw in ipairs(raws) do
    local answer, trouble = resolve(raw)
    if answer == nil then return false, trouble end
    if answer is Answer then
      rows[#rows + 1] = row_of(raw, answer)
    end
  end
  return write_rows(db, rows, "out.")
end

--- Writes to `links` in the database under `kept` each of `pending`'s links that names a symbol in a module held by
--- `kept` and absent from the projection under `qualifier` ([`internal.build.left_rows`]). Only a link that the
--- projection does not resolve to a symbol can match: a link the projection does not resolve, or a link to such a
--- module's file whose label may name a symbol in that module. A link that names a symbol in both stays in the
--- projection. A link from such a module is among its own rows.
function link_index.fill_kept(db: Database, pending: link_index.Pending, qualifier: string,
                              kept: string): boolean, string
  local modules, modules_trouble = db:rows("SELECT path, file FROM " .. kept .. "modules")
  if modules == nil then return false, tostring(modules_trouble) end
  if #modules == 0 then return true, "" end
  local lacking: mut {string: boolean} = {}
  local files: mut {string: boolean} = {}
  for _, row in ipairs(modules) do
    lacking[row:text(1)] = true
    files[row:text(2)] = true
  end
  local found, trouble = db:rows("SELECT from_file, line, column, kind, path FROM " .. qualifier .. "links")
  if found == nil then return false, tostring(trouble) end
  local function place(file: string, line: integer, column: integer): string
    return file .. "\0" .. tostring(line) .. "\0" .. tostring(column)
  end
  local settled: mut {string: boolean} = {}
  for _, row in ipairs(found) do
    if row:text(4) ~= "file" or files[row:text(5)] ~= true then
      settled[place(row:text(1), row:integer(2), row:integer(3))] = true
    end
  end
  local raws, raws_trouble = raw_rows(db, "1")
  if raws == nil then return false, raws_trouble end
  local resolve, resolve_trouble = resolving(db, pending.library, { qualifier, kept })
  if resolve == nil then return false, resolve_trouble end
  local rows: mut {link_index.Row} = {}
  for _, raw in ipairs(raws) do
    if lacking[raw.from_module] ~= true and settled[place(raw.from_file, raw.line, raw.column)] ~= true then
      local answer, why = resolve(raw)
      if answer == nil then return false, why end
      if answer is Answer and answer.kind == "symbol" and lacking[answer.module] == true then
        rows[#rows + 1] = row_of(raw, answer)
      end
    end
  end
  return write_rows(db, rows, kept)
end

return link_index
