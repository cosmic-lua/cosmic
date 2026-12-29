--- Looks up symbols, searches documentation, and renders pages for `cosmic docs` and `cosmic uses` from the `docs`,
--- `uses`, `links`, and `examples` tables a build writes. The tool queries its own databases and a project's
--- databases. A program built with `cosmic build` carries its project's public rows and can query those.
---
--- A caller passes its databases to [`Doc.view`] in read order, then queries the view:
--- - [`Doc.lookup`] finds what a query names.
--- - [`Doc.render`] renders an entry's page.
--- - [`Doc.answer`] renders the full page for a query.
--- - [`Doc.uses`] finds where a symbol is referenced.
---
--- A query is treated as a symbol first ([`Fs.read`], `read`, [`cosmic.fs`]). If no symbol matches, the query
--- searches the documentation. A qualified name that matches nothing (Proc.which) resolves to what its qualifier
--- offers. Search ranks functions first when their documentation names the query's first word as what they stand in
--- for.

local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local link_text = require("internal.cosmic.link_text")
local source_run = require("internal.cosmic.source_run")
local symbols = require("internal.cosmic.symbols")
local Types = require("cosmic.doc.types")
local type View = Types.View
local type Entry = Types.Entry
local type Lookup = Types.Lookup
local type Summary = Types.Summary
local type Taking = Types.Taking

local Examples = require("cosmic.doc.examples")
local Search = require("cosmic.doc.search")
local Usage = require("cosmic.doc.usage")
local Pages = require("cosmic.doc.pages")
local Members = require("cosmic.doc.members")
local Resolve = require("cosmic.doc.resolve")
local Declared = require("cosmic.doc.declared")
local NOTE_LIMIT = Search.NOTE_LIMIT
local across = Usage.across
local clipped = Search.clipped
local coded = Usage.coded
local columns = Examples.columns
local command_of = Usage.command_of
local database_of = Usage.database_of
local docs_command = Usage.docs_command
local effective_counts = Usage.effective_counts
local entries_of = Examples.entries_of
local entry_module = Usage.entry_module
local example_of = Search.example_of
local first_sentence = Search.first_sentence
local has_docs = Search.has_docs
local is_library = Usage.is_library
local is_public = Usage.is_public
local lookup = Resolve.lookup
local lookup_names = Resolve.lookup_names
local member_of = Members.member_of
local module_symbol = Search.module_symbol
local modules_ending = Search.modules_ending
local modules_of = Search.modules_of
local named = Search.named
local named_all = Search.named_all
local refuse_pure = Search.refuse_pure
local call_line = Pages.call_line
local compact = Pages.compact
local is_offered = Pages.is_offered
local offered = Pages.offered
local render = Pages.render
local taking_of = Members.taking_of
local text = Examples.text
local uses = Members.uses

local record Doc
  --- What [`Doc.records`] is told of the view.
  record RecordsOptions
    --- Whether the view is from the last build because the tree does not currently build. When true, each entry notes
    --- this.
    stale?: boolean
  end

  type Command = Types.Command
  type View = Types.View
  type Example = Types.Example
  type Entry = Types.Entry
  type Lookup = Types.Lookup
  type Answer = Types.Answer
  type Record = Types.Record
  type Records = Types.Records
  type Summary = Types.Summary
  type Taking = Types.Taking
  type Use = Types.Use
  type Unused = Types.Unused
  type Source = Types.Source
end

--- Returns whether `db` holds any documentation. Callers check this before adding a database to a view, because an
--- undocumented database finds nothing. Returns nil and a [`Failure`] if `db` cannot be read. Raises on a test's
--- store when the test does not declare `store_text` ([`Test.policy`]).
function Doc.documented(db: Sqlite.Handle): (boolean) | (nil, Failure)
  return Search.documented(db)
end

--- Resolves module ownership once for a docs command or direct caller. Membership comes from `modules`, even when the
--- owning database has no documentation for that module. It also comes from `decls` (for example, [`cosmic.sys`] is
--- only a declaration) when that database has documentation, so a database that copied a declaration without its
--- documentation does not hide the one that documents it. `public` marks which databases, by index, are public
--- sources.
function Doc.view(databases: {Sqlite.Handle}, public?: {boolean}): (Doc.View) | (nil, Failure)
  local scope: mut {integer: boolean} = {}
  for index, flag in ipairs(public or {}) do
    scope[index] = flag
  end
  local owners: mut {string: integer} = {}
  local kept: mut {integer: boolean} = {}
  for index, db in ipairs(databases) do
    local marked, _ = db:rows("SELECT 1 FROM meta WHERE key = ?1", { { text = symbols.kept_key } })
    kept[index] = marked ~= nil and #marked > 0
    local rows, trouble = db:rows(symbols.owned_modules(""))
    if rows == nil then
      refuse_pure(db)
      return nil, trouble
    end
    for _, row in ipairs(rows) do
      if owners[row:text(1)] == nil then
        owners[row:text(1)] = index
      end
    end
  end
  return { databases = databases, public = scope, owners = owners, kept = kept,
    use_counts = {}, link_counts = {}, value_records = {}, public_modules = {}, commands = {} }
end

--- Returns a connection to the project's last build scoped to the documentation that `cmd/<name>/main.tl` would carry
--- when built ([`internal.build.embed`]), in place of `db` (the store's connection to that build). The run supplies
--- the program and build through [`internal.cosmic.source_run`]'s `main` and `projection`.
---
--- A carried module is one that `main` requires (directly or indirectly), one under `cmd/<name>/`, or the module
--- named by `pages` (documented wherever it sits). Carried documentation includes:
--- - the docs of each carried module that any module may require or that sits under `cmd/<name>/`, excluding main,
---   tests, examples, and `internal/`, and
--- - the guides, with the program's own guides replacing project guides of the same name.
---
--- Because the store's connections are read-only, this function opens its own connection to the build and populates
--- its `temp` schema with `public_modules`, `docs`, `examples` for those modules, and `catalog` for every carried
--- module, each with the stored table's indexes. It also builds `docs_fts`, `examples_fts`, `catalog_fts`, and
--- `docs_words` from those rows as [`internal.build.schema`]'s `rebuild` does, so search, ranking, and spelling
--- suggestions use only the carried rows. These `temp` tables shadow the stored ones in every statement that does not
--- name a schema.
---
--- Returns `db` unchanged for any other run or when `db` does not hold `main` (such as the tool's own database).
--- Returns nil and a failure if the build cannot be read.
local function scope_to_program(db: Sqlite.Handle, pages?: string): (Sqlite.Handle) | (nil, Failure)
  local main = source_run.main
  local projection = source_run.projection
  if main == nil or projection == nil then return db end
  local name = main:match("^cmd%.([^%.]+)%.main$")
  if name == nil then return db end
  local held, held_trouble = db:rows("SELECT 1 FROM main.modules WHERE path = ?1", { text(main) })
  if held == nil then return nil, held_trouble end
  if #held == 0 then return db end
  -- Open by path, as the store attached it. If a newer build replaced the file, this reads the new file.
  local opened, open_trouble = Sqlite.open(projection)
  if opened == nil then return nil, open_trouble end
  local function failed(trouble: Failure): (Sqlite.Handle) | (nil, Failure)
    local _, _ = opened:close()
    return nil, trouble
  end
  local own = "cmd." .. name .. "."
  local own_guides = own .. "doc.guides."
  -- The module the program names as its pages ([`internal.build.pages_named`]). A build carries it when it belongs to
  -- the project and is not excluded from this program. This matches [`embed.database`]; keep both rules in sync.
  local paged = "(m.path = " .. Sqlite.literal(pages or "") .. " AND m.kind = 'module' AND " ..
    "instr('/' || m.file, '/internal/') = 0 AND (m.path NOT GLOB 'cmd.*' OR substr(m.path, 1, " .. tostring(#own) ..
    ") = " .. Sqlite.literal(own) .. "))"
  local docs_columns, columns_trouble = opened:rows("SELECT name FROM pragma_table_info('docs', 'main')")
  if docs_columns == nil then return failed(columns_trouble) end
  local names: mut {string} = {}
  local selected: mut {string} = {}
  for _, column in ipairs(docs_columns) do
    local column_name = column:text(1)
    names[#names + 1] = column_name
    if column_name == "module" then
      selected[#selected + 1] = "CASE WHEN substr(module, 1, " .. tostring(#own_guides) .. ") = " ..
        Sqlite.literal(own_guides) .. " THEN 'doc.guides.' || substr(module, " .. tostring(#own_guides + 1) ..
        ") ELSE module END"
    else
      selected[#selected + 1] = column_name
    end
  end
  local indexes, indexes_trouble = opened:rows(
    "SELECT name, sql FROM main.sqlite_master WHERE name IN ('catalog_fts', 'docs_fts', 'docs_words', " ..
      "'examples_fts') ORDER BY name")
  if indexes == nil then return failed(indexes_trouble) end
  local statements: mut {string} = {}
  for _, dropped in ipairs({ "catalog_fts", "docs_fts", "docs_words", "examples_fts", "public_modules", "carried",
      "catalog", "docs", "examples" }) do
    statements[#statements + 1] = "DROP TABLE IF EXISTS temp." .. dropped
  end
  for _, made in ipairs({
      "CREATE TEMP TABLE carried (path TEXT PRIMARY KEY) WITHOUT ROWID",
      "CREATE TEMP TABLE public_modules (path TEXT PRIMARY KEY) WITHOUT ROWID",
      "WITH RECURSIVE carried(path) AS (SELECT " .. Sqlite.literal(main) .. " UNION SELECT path FROM main.modules " ..
        "WHERE kind = 'module' AND substr(path, 1, " .. tostring(#own) .. ") = " .. Sqlite.literal(own) ..
        " UNION SELECT m.path FROM main.modules m WHERE " .. paged ..
        " UNION SELECT i.requires FROM main.imports i JOIN carried c ON i.path = c.path) " ..
        "INSERT INTO temp.carried (path) SELECT path FROM main.modules WHERE path IN (SELECT path FROM carried) " ..
        "ORDER BY path",
      "INSERT INTO temp.public_modules (path) SELECT m.path FROM main.modules m " ..
        "WHERE m.path IN (SELECT path FROM temp.carried) AND (m.path IN (SELECT path FROM main.public_modules) OR " ..
        "(substr(m.path, 1, " .. tostring(#own) .. ") = " .. Sqlite.literal(own) .. " AND m.path <> " ..
        Sqlite.literal(main) .. " AND m.kind = 'module' AND instr('/' || m.file, '/internal/') = 0) OR " .. paged ..
        ") ORDER BY m.path",
  }) do
    statements[#statements + 1] = made
  end
  -- Each stored table and its indexes, made again in `temp`.
  for _, table_name in ipairs({ "catalog", "docs", "examples" }) do
    local definitions, definitions_trouble = opened:rows(
      "SELECT type, sql FROM main.sqlite_master WHERE tbl_name = ?1 AND type IN ('table', 'index') AND " ..
        "sql IS NOT NULL ORDER BY type = 'index', name", { text(table_name) })
    if definitions == nil then return failed(definitions_trouble) end
    for _, row in ipairs(definitions) do
      local sql = row:text(2)
      if row:text(1) == "table" then
        statements[#statements + 1] = (sql:gsub("^CREATE TABLE", "CREATE TEMP TABLE", 1))
      else
        statements[#statements + 1] = (sql:gsub("^CREATE (%a* ?)INDEX ", "CREATE %1INDEX temp.", 1))
      end
    end
  end
  -- Copy examples for documented modules and catalog entries for carried modules, matching [`internal.build.embed`]'s
  -- `copy_documentation` and catalog.
  statements[#statements + 1] = "INSERT INTO temp.examples SELECT * FROM main.examples " ..
    "WHERE module IN (SELECT path FROM temp.public_modules) ORDER BY id"
  statements[#statements + 1] = "INSERT INTO temp.catalog SELECT * FROM main.catalog " ..
    "WHERE module IN (SELECT path FROM temp.carried) ORDER BY id"
  -- Copy the doc rows the program carries: rows for each documented module, the program's own guide rows under the
  -- guide's name, and project guide rows that the program does not override.
  statements[#statements + 1] = "INSERT INTO temp.docs (" .. table.concat(names, ", ") .. ") SELECT " ..
    table.concat(selected, ", ") .. " FROM main.docs d WHERE d.module IN (SELECT path FROM temp.public_modules) OR " ..
    "(d.symbol = '' AND substr(d.module, 1, " .. tostring(#own_guides) .. ") = " .. Sqlite.literal(own_guides) ..
    " AND instr(substr(d.module, " .. tostring(#own_guides + 1) .. "), '.') = 0) OR (d.symbol = '' AND " ..
    symbols.guide_module("d.module") .. " AND NOT EXISTS (SELECT 1 FROM main.docs o WHERE o.symbol = '' AND " ..
    "o.module = " .. Sqlite.literal(own_guides) .. " || substr(d.module, 12))) ORDER BY d.id"
  -- Also copy doc rows for types that a documented module aliases from a private module, and any declarations under
  -- them, matching [`internal.build.embed`]'s `copy_documentation`.
  statements[#statements + 1] = "INSERT INTO temp.docs (" .. table.concat(names, ", ") .. ") SELECT " ..
    table.concat(names, ", ") .. " FROM main.docs d WHERE d.module NOT IN (SELECT path FROM temp.public_modules) AND d.id IN (" ..
    symbols.named_types("main.", "p.module IN (SELECT path FROM temp.public_modules)") .. ") ORDER BY d.id"
  -- Recreate each search index in `temp` against the tables above, and count unstemmed words the same way
  -- [`internal.build.schema`]'s `rebuild` does.
  for _, row in ipairs(indexes) do
    local index_name = row:text(1)
    local sql = row:text(2)
    if index_name ~= "docs_words" then
      statements[#statements + 1] = (sql:gsub("^CREATE VIRTUAL TABLE ", "CREATE VIRTUAL TABLE temp.", 1))
      if index_name == "docs_fts" then
        -- Index each text as a reader sees it, matching [`internal.build.schema`]'s `rebuild`.
        statements[#statements + 1] = "INSERT INTO temp.docs_fts (rowid, symbol, signature, text) SELECT id, " ..
          "symbol, signature, " .. link_text.untagged_sql("text") .. " FROM temp.docs ORDER BY id"
      else
        statements[#statements + 1] = "INSERT INTO temp." .. index_name .. " (" .. index_name .. ") VALUES ('rebuild')"
      end
    else
      statements[#statements + 1] = (sql:gsub("^CREATE TABLE", "CREATE TEMP TABLE", 1))
      for _, counting in ipairs({
          "DROP TABLE IF EXISTS temp.scoped_whole_words",
          "DROP TABLE IF EXISTS temp.scoped_whole",
          "CREATE VIRTUAL TABLE temp.scoped_whole USING fts5(symbol, signature, text, content='', " ..
            "detail=none, columnsize=0, tokenize='unicode61')",
          "INSERT INTO temp.scoped_whole (rowid, symbol, signature, text) SELECT id, symbol, signature, " ..
            link_text.untagged_sql("text") .. " FROM temp.docs ORDER BY id",
          "CREATE VIRTUAL TABLE temp.scoped_whole_words USING fts5vocab('temp', 'scoped_whole', 'row')",
          "INSERT INTO temp.docs_words (word, rows) SELECT term, doc FROM temp.scoped_whole_words " ..
            "WHERE length(term) >= 3 AND term NOT GLOB '*[^a-z]*' ORDER BY term",
          "DROP TABLE temp.scoped_whole_words",
          "DROP TABLE temp.scoped_whole",
      }) do
        statements[#statements + 1] = counting
      end
    end
  end
  for _, statement in ipairs(statements) do
    local ok, trouble = opened:run(statement, {})
    if not ok then return failed(trouble) end
  end
  return opened
end

--- Returns a view of a program's own documentation for its users. Each database in `databases` is treated as a public
--- source, so only publicly requireable modules are visible. Databases with no documentation are skipped. Standard
--- library docs are hidden: neither `cosmic.*` modules nor tool-carried guides appear. A tool-carried guide is a
--- guide row in a database that documents the standard library without holding the guide's module. A test store
--- declaring `store_text` holds its tree's public guides as modules, so they appear as in a built program. Thus a
--- built program reads what `cosmic build` embedded, and a program run from source in a build of its tree reads
--- that build from the tool's store. For `cmd/<name>/main.tl` run from source, [`scope_to_program`] restricts the view to match
--- the built program. `program` is the command name users type to run it, used in page hints. `commands` lists its
--- commands ([`Doc.Command`]). `pages` is the module holding its command pages ([`Flags.Documented`]), which a build
--- carries because it is named. Returns nil and a [`Failure`] if a database cannot be read. Raises, naming
--- `store_text`, when a test store withholds documentation.
function Doc.program(databases: {Sqlite.Handle}, program: string, commands?: {Doc.Command},
                     pages?: string): (Doc.View) | (nil, Failure)
  local documented: mut {Sqlite.Handle} = {}
  local public: mut {boolean} = {}
  for _, db in ipairs(databases) do
    local holds, holds_trouble = has_docs(db)
    if holds == nil then
      return nil, holds_trouble
    end
    if holds then
      local in_scope, scope_trouble = scope_to_program(db, pages)
      if in_scope == nil then
        return nil, scope_trouble
      end
      documented[#documented + 1] = in_scope
      public[#public + 1] = true
    else
      refuse_pure(db)
    end
  end
  local view, trouble = Doc.view(documented, public)
  if view == nil then
    return nil, trouble
  end
  -- `of_library` marks databases (by index) that document the standard library: the tool's own database and test
  -- stores, which hold required library rows beside the tree's rows. `own_guides` tracks guides (by database index)
  -- whose module is also stored in that database: a tree's own guides have modules, while the tool carries only their
  -- doc rows.
  local of_library: mut {integer: boolean} = {}
  local own_guides: mut {integer: {string: boolean}} = {}
  for index, db in ipairs(documented) do
    local recorded, recorded_trouble = symbols.public_modules(db)
    if recorded == nil then
      return nil, recorded_trouble
    end
    -- A program that `cosmic build` wrote records the library's modules too, where it checks Teal: its guides are its own.
    local main = symbols.program_main(db)
    for module in pairs(recorded) do
      if main == nil and symbols.is_library_module(module) then of_library[index] = true end
    end
    if of_library[index] == true then
      local rows, rows_trouble = db:rows("SELECT path FROM modules WHERE " ..
          symbols.guide_module("path"))
      if rows == nil then
        return nil, rows_trouble
      end
      local held: mut {string: boolean} = {}
      for _, row in ipairs(rows) do
        held[row:text(1)] = true
      end
      own_guides[index] = held
    end
  end
  local owners: mut {string: integer} = {}
  for module, owner in pairs(view.owners) do
    local guide = module:sub(1, 11) == "doc.guides."
    local tools = guide and of_library[owner] == true and (own_guides[owner] or {})[module] ~= true
    if not symbols.is_library_module(module) and not symbols.is_tool_page(module) and not tools then
      owners[module] = owner
    end
  end
  return { databases = view.databases, public = view.public, owners = owners, use_counts = {}, link_counts = {},
    value_records = {}, public_modules = {}, commands = commands or {}, program = program }
end

--- Returns the body of guide `name` (`doc/guides/<name>.md`) from `view`, formatted with [`Doc.shown`] (everything
--- after its title). Returns false if the guide does not exist, is under `doc/guides/internal/`, or is outside `view`
--- (such as a tool guide in [`Doc.program`]). Returns nil and a [`Failure`] if a database cannot be read.
function Doc.guide(view: Doc.View, name: string): (string | false) | (nil, Failure)
  local module = "doc.guides." .. name
  local owner = view.owners[module]
  if owner == nil or not symbols.is_public_guide(module) then
    return false
  end
  local rows, trouble = database_of(view, owner):rows(
    "SELECT text FROM docs WHERE module = ?1 AND symbol = '' ORDER BY id LIMIT 1", { text(module) })
  if rows == nil then
    return nil, trouble
  end
  local row = rows[1]
  if row == nil then
    return false
  end
  return Doc.shown(row:text(1))
end

--- Returns what `query` names via [`lookup_names`]. If `query` matches a checker code (such as `not_assignable`), its
--- rule row comes first, followed by any symbols sharing that name (such as the [`Codes.Code`] enum member). If
--- nothing matches `query` exactly, only the code's row is returned. A [`Doc.program`] view does not match checker
--- codes.
function Doc.lookup(view: Doc.View, query: string): (Doc.Lookup) | (nil, Failure)
  local rule, rule_trouble = coded(view, query)
  if rule == nil then
    return nil, rule_trouble
  end
  local names, trouble = lookup_names(view, query)
  if names == nil then
    return nil, trouble
  end
  if #rule == 0 then
    return names
  end
  if not names.exact then
    return lookup(rule, true, #rule)
  end
  local ruled = lookup(names, true, names.named + #rule, false, rule)
  ruled.verb = names.verb
  ruled.modules = if names.verb ~= nil then names.modules + #rule else 0 end
  return ruled
end

--- Returns whether `entry` is a guide starting with front matter. Such files are meant for another program (such as
--- an agent reading a SKILL.md) and are printed as written.
local function written(entry: Entry): boolean
  return entry.symbol == "" and symbols.is_public_guide(entry.module) and entry.text:sub(1, 4) == "---\n"
end

--- Returns every module in `view` by name with the first sentence of its documentation ("" if undocumented). Tests
--- and examples are omitted because readers never call them. With no arguments, `cosmic docs` lists a subset in its
--- own order ([`Doc.answer`]). Each `closed` field is ""; only `cosmic docs` computes it ([`marked`]) so other
--- callers do not pay that cost.
function Doc.index(view: Doc.View): ({Doc.Summary}) | (nil, Failure)
  local found, trouble = across(view, modules_of, entry_module)
  if found == nil then
    return nil, trouble
  end
  local said: mut {string: string} = {}
  for _, entry in ipairs(found) do
    if entry.symbol == "" then
      said[entry.module] = first_sentence(entry.text)
    end
  end
  local out: mut {Summary} = {}
  for module, owner in pairs(view.owners) do
    local listed = module:sub(-5) ~= "_test" and module:sub(-8) ~= "_example" and
      (view.public[owner] ~= true or is_public(view, module) or
        symbols.is_public_guide(module))
    if listed then
      out[#out + 1] = { module = module, text = said[module] or "", closed = "" }
    end
  end
  table.sort(out, function(a: Summary, b: Summary): boolean
    return a.module < b.module
  end)
  return out
end

--- Returns entries for every name in `names` that matches a symbol or a module's own row by full name. Runs one query
--- per database instead of one per name, for callers that need several known symbols at once (such as `cosmic help`
--- reading every verb's module). When `#names == 0`, returns an empty table without querying. Missing names are
--- omitted; fails only when a database cannot be read.
function Doc.named_all(view: Doc.View, names: {string}): ({Doc.Entry}) | (nil, Failure)
  if #names == 0 then
    return {}
  end
  local found, trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      return named_all(db, public, names)
    end, entry_module)
  if found == nil then
    return nil, trouble
  end
  local counted, count_trouble = effective_counts(view, found)
  if not counted then
    return nil, count_trouble
  end
  return found
end

--- Returns what `query` names exactly, using the exact-match rules of [`Doc.lookup`]. First it checks public modules
--- ending in a bare lowercase `query`, stopping if any match. Next it tries rows found by `named`, then a module
--- listed in the index under that full name. Finally it tries a member of an aliased type ([`Sqlite.Handle.close`],
--- whose row belongs to the aliased record), then a module member written in full ([`cosmic.fs.read`]). It neither
--- searches nor counts uses, so it is cheap to call once per name.
function Doc.exact(view: Doc.View, query: string): ({Doc.Entry}) | (nil, Failure)
  if query:match("^%l[%w_%-]*$") ~= nil then
    local modules, modules_trouble = across(view,
      function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
        return modules_ending(db, public, query)
      end, entry_module)
    if modules == nil then
      return nil, modules_trouble
    end
    if #modules > 0 then
      return modules
    end
  end
  local found, trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      return named(db, public, query)
    end, entry_module)
  if found == nil then
    return nil, trouble
  end
  if #found > 0 then
    return found
  end
  local owner = view.owners[query]
  if owner ~= nil then
    local held, held_trouble = module_symbol(database_of(view, owner), view.public[owner] == true, query)
    if held == nil then
      return nil, held_trouble
    end
    if #held > 0 then
      return held
    end
  end
  return Members.in_full(view, query)
end

--- Returns every place across `databases` that refers to what `query` names, in file and line order. Each line has
--- one entry for each item it names there. A module member, written in full ([`cosmic.fs.read`]) or from the module's
--- last name ([`Fs.read`]), resolves as [`Doc.lookup`] finds it. Its uses and links include only that module's
--- member.
function Doc.uses(view: Doc.View, query: string): ({Doc.Use}) | (nil, Failure)
  return uses(view, query)
end

--- Returns exported functions in the tree's own modules that no code outside their own file uses. A use by a test
--- does not count, and neither does a doc link. Omits the functions of tests, any `main` (which the launcher calls),
--- and functions whose doc includes a line `@entry <who calls it>` (called from outside the tree's typed code). Each
--- result marks whether its own file or a test uses it, showing what can become local or be removed.
function Doc.unused(view: Doc.View): ({Doc.Unused}) | (nil, Failure)
  local found, trouble = Usage.unused_across(view)
  if found == nil then return nil, trouble end
  return found
end

--- Returns each declaration of `name` in the Teal files `paths`, with its leading comment, read directly from disk.
--- Because it does not use a database, it finds private declarations and declarations no build has seen. `name` may
--- be a function, method, type, or file-level variable, written in full ([`Shell.Hit`]) or by its last part (`Hit`).
--- Returns an empty list if nothing declares `name`. If only other declarations share its last part, fails and lists
--- them. Declarations are parsed using `cosmic fix` layout: a block ends at the first `end` at the same indent.
--- Record fields, functions assigned to fields, and the second name in `local a, b` are not declarations here.
---
---     for _, at in ipairs(assert(Doc.source("Doc.source", { "cosmic/doc/init.tl" }))) do
---       print(at.path .. ":" .. tostring(at.first), at.text)
---     end
function Doc.source(name: string, paths: {string}): (mut {Doc.Source}) | (nil, Failure)
  return Declared.source(name, paths)
end

--- Returns exported functions whose signature has a parameter named `word`. This helps locate the module a concept
--- belongs to when a module name does not exist (for example, `cosmic.path` may mean the module where functions like
--- [`Fs.basename`] take a `path`).
function Doc.taking(view: Doc.View, word: string): ({Doc.Taking}) | (nil, Failure)
  local found, trouble = across(view, function(db: Sqlite.Handle, public: boolean): ({Taking}) | (nil, Failure)
    return taking_of(db, public, word)
  end, function(t: Taking): string return t.module end)
  if found == nil then return nil, trouble end
  return found
end

--- Formats `entry` as `cosmic docs` prints it: location, signature, indented documentation, and use count. For a
--- module row, lists the symbols it declares instead of a signature. Returns nil and a [`Failure`] if a database
--- cannot be read.
function Doc.render(view: Doc.View, entry: Doc.Entry): ({string}) | (nil, Failure)
  return render(view, entry)
end

--- How long the signature on a line for an entry runs.
local LINE_SIGNATURE <const> = 90

--- How long the note on a line for an entry runs.
local LINE_NOTE <const> = 100

--- Returns `entry` as one line: its module, what it is and the first sentence of its documentation
--- (`cosmic.fs Fs.read(path: string): string -- Returns a file.`).
local function line_of(entry: Entry): string
  local name = entry.module
  local said = entry.text
  if entry.kind == "example" then
    local ex = example_of(entry)
    name, said = name .. " " .. entry.symbol, ex.text
  elseif entry.kind == "section" then
    name = entry.source_symbol
  elseif entry.kind == "code" or entry.kind == "removed" then
    name = name .. " " .. entry.symbol
  elseif entry.symbol ~= "" then
    name = name .. " " .. clipped(call_line(entry), LINE_SIGNATURE)
  end
  local note = clipped(first_sentence(said), LINE_NOTE)
  return name .. (if note ~= "" then " -- " .. note else "" end)
end

--- Returns the words that look `entry` up by name.
local function name_of(entry: Entry): string
  if entry.kind == "example" then return entry.module .. "." .. entry.symbol end
  if entry.symbol == "" then return entry.module end
  return if entry.source_symbol:find("[.:]") == nil then entry.module .. "." .. entry.symbol else entry.source_symbol end
end

--- Returns whether `word` is a qualified name ([`Fs.read`], [`cosmic.fs`], `Lid:open`) rather than prose. Multiple
--- qualified names are looked up one by one, while bare words are searched together because bare words often match
--- symbols too ("find", "path").
local function qualified(word: string): boolean
  return word:match("^[%a_][%w_]*[.:][%a_][%w_.:]*$") ~= nil and
    word:find("[.:][.:]") == nil and word:match("[.:]$") == nil
end

--- Returns how many entries of `found` (the result of `query`), from the first, a page shows whole. A name that several
--- modules share ("read") and a search each find many entries, and a page of each buries the one the reader wants.
local function shown_whole(view: View, found: Lookup, query: string): integer
  local first = found[1]
  if first == nil then return 0 end
  if #found == 1 then return 1 end
  if not found.exact then return 0 end
  -- No name is more exact than a qualified one, so a line would leave no way to the page.
  if found.named == 1 or first.kind == "example" or query:find("[.:#]") ~= nil then
    return found.named
  end
  -- A module, a checker code or a command is what its bare name means most often.
  local command = command_of(view, first)
  local leads = first.symbol == "" or first.kind == "code" or (command ~= nil and command.name == query)
  return if leads then 1 else 0 end
end

--- Formats `found` (the result of `query`) as lines: the entries of [`shown_whole`], then one line for each other entry.
--- Search results start with a note that they only relate. A guide [`written`] for another program returns its text
--- alone.
local function page(view: View, found: Lookup,
                    query: string): ({string}) | (nil, Failure)
  local lines: mut {string} = {}
  local alone = if found.exact and #found == 1 then found[1] else nil end
  if alone ~= nil and written(alone) then
    for line in String.lines(Doc.shown(alone.text)) do
      lines[#lines + 1] = line
    end
    return lines
  end
  local meant = found.respelled
  if meant ~= nil then
    lines[#lines + 1] = "Nothing named or documented as '" .. query .. "'; showing '" .. meant .. "':"
    lines[#lines + 1] = ""
  end
  if found.closest then
    lines[#lines + 1] = "No entry has every word of '" .. (meant or query) .. "'; closest matches:"
    lines[#lines + 1] = ""
  elseif not found.exact and meant == nil then
    lines[#lines + 1] = "No exact symbol match for '" .. query ..
      "'; showing related documentation:"
    lines[#lines + 1] = ""
  end
  local whole = shown_whole(view, found, query)
  for index = 1, whole do
    if index > 1 then
      lines[#lines + 1] = ""
    end
    local rendered, trouble = render(view, (assert(found[index], "index is within the lookup")))
    if rendered == nil then
      return nil, trouble
    end
    for _, line in ipairs(rendered) do
      lines[#lines + 1] = line
    end
  end
  local verb = found.verb
  if verb ~= nil then
    lines[#lines + 1] = ""
    local program = view.program or "cosmic"
    local asked = if verb.symbol == "" then verb.module else verb.source_symbol end
    lines[#lines + 1] = "See also: the command `" .. program .. " " .. query .. "` (`" .. docs_command(view) .. " " ..
      asked .. "`, `" .. program .. " help " .. query .. "`)."
  end
  local next_one = found[whole + 1]
  if next_one == nil then return lines end
  if whole > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = tostring(#found - whole) .. " more:"
  end
  for index = whole + 1, #found do
    local line = line_of((assert(found[index], "index is within the lookup")))
    lines[#lines + 1] = line
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "`" .. docs_command(view) .. " " .. name_of(next_one) .. "` shows one whole."
  return lines
end

--- Formats `index` with one aligned module per line and its first sentence truncated to [`NOTE_LIMIT`] bytes. This
--- keeps the standard library list within the 30,000 bytes an agent's shell shows for a command.
local function index_lines(index: {Summary}): mut {string}
  local width = 0
  for _, summary in ipairs(index) do
    width = math.max(width, #summary.module)
  end
  local lines: mut {string} = {}
  for _, summary in ipairs(index) do
    local line = summary.module
    local about = clipped(summary.text, NOTE_LIMIT)
    if summary.closed ~= "" then
      about = "(" .. summary.closed .. ")" .. (if about ~= "" then " " .. about else "" end)
    end
    if about ~= "" then
      line = line .. string.rep(" ", width - #line + 2) .. about
    end
    lines[#lines + 1] = line
  end
  return lines
end

--- Returns the queries `cosmic docs <words...>` passes to [`Doc.lookup`]. When multiple words are all qualified
--- names, returns each word separately; otherwise joins them into one query. Returns nil for no words or `cosmic`
--- alone, which causes [`Doc.answer`] to list modules.
function Doc.asked(words: {string}): {string}?
  local query = table.concat(words, " ")
  if query == "" or query == "cosmic" or query == "cosmic." then
    return nil
  end
  if #words < 2 then
    return { query }
  end
  for _, word in ipairs(words) do
    if not qualified(word) then
      return { query }
    end
  end
  return words
end

--- Returns the queries `words` ask of `view`, using [`Doc.asked`]. Because a program's view has no standard library
--- list, it treats `cosmic` as an ordinary query.
local function asked_of(view: View, words: {string}): {string}?
  local asked = Doc.asked(words)
  local query = table.concat(words, " ")
  if asked == nil and view.program ~= nil and query ~= "" then
    return { query }
  end
  return asked
end

--- Returns `index` with each `closed` field set by the view's `marks`, for modules in the tree's own databases only.
--- A public source's module (the standard library a project builds with) is not a tree module. The rule never refuses
--- a require of it.
local function marked(view: View, index: {Summary}): {Summary}
  local by_owner: mut {integer: {string: string}} = {}
  local out: mut {Summary} = {}
  for _, summary in ipairs(index) do
    local owner = view.owners[summary.module]
    local closed = ""
    if owner ~= nil and view.public[owner] ~= true then
      local marks = by_owner[owner]
      local judge = view.marks
      if marks == nil and judge ~= nil then
        marks = judge(database_of(view, owner))
        by_owner[owner] = marks
      end
      closed = if marks ~= nil then marks[summary.module] or "" else "" end
    end
    out[#out + 1] = { module = summary.module, text = summary.text, closed = closed }
  end
  return out
end

--- Returns the modules `cosmic docs <words...>` lists when [`Doc.asked`] names no query. For no words, it returns the
--- tree's own modules, then those of a public source (the library a project builds with), except the tool's verb
--- pages ([`symbols.is_tool_page`]), which no project requires. For `cosmic`, it returns the standard library's
--- modules and guides. Returns nil and a failure when a database cannot be read. A mark that cannot be judged is left
--- off.
local function modules_asked(view: View, words: {string}): ({Summary}) | (nil, Failure)
  local index, trouble = Doc.index(view)
  if index == nil then
    return nil, trouble
  end
  -- Only the list of every module is marked: `cosmic` lists the library's public modules and guides, none of which
  -- is ever marked.
  if table.concat(words, " ") == "" then
    local own: mut {Summary} = {}
    local shipped: mut {Summary} = {}
    for _, summary in ipairs(index) do
      local owner = view.owners[summary.module]
      if owner == nil or view.public[owner] ~= true then
        own[#own + 1] = summary
      elseif not symbols.is_tool_page(summary.module) then
        shipped[#shipped + 1] = summary
      end
    end
    return marked(view, table.move(shipped, 1, #shipped, #own + 1, own))
  end
  local library: mut {Summary} = {}
  for _, summary in ipairs(index) do
    if is_library(view, summary.module) or
        symbols.is_public_guide(summary.module) then
      library[#library + 1] = summary
    end
  end
  return library
end

--- Returns what `cosmic docs <words...>` prints, short of its summary:
--- - no words: every module ([`Doc.index`]), the tree's own first, without the tool's verb pages outside cosmic's own
---   tree.
--- - `cosmic` (or `cosmic.`) alone: the standard library's modules and guides, which no search for the word could
---   list in a page.
--- - several words, each a qualified name ([`Fs.read`] [`Fs.write`]): each is looked up in turn, as it would be
---   alone.
--- - otherwise: the words together as one query to [`Doc.lookup`] (a symbol, a module or words to search for). One
---   match is shown whole, and several are a line each ([`page`]).
---
--- Returns nil and a [`Failure`] when a database cannot be read.
function Doc.answer(view: Doc.View, words: {string}): (Doc.Answer) | (nil, Failure)
  local query = table.concat(words, " ")
  local asked = asked_of(view, words)
  if asked == nil then
    local index, index_trouble = modules_asked(view, words)
    if index == nil then
      return nil, index_trouble
    end
    local hint = "`" .. docs_command(view) .. " <module>` shows one, with what it offers; `" ..
      docs_command(view) .. " <words>` searches them all."
    if query ~= "" then
      hint = "`cosmic docs <module>` shows one (cosmic.fs, or fs), with what it " ..
        "offers; `cosmic docs Fs.read` a symbol; `cosmic docs <words>` searches."
    end
    local lines = index_lines(index)
    lines[#lines + 1] = ""
    lines[#lines + 1] = hint
    return { lines = lines, found = true, said = String.counted(#index, "module") }
  end
  local each = #asked > 1
  local lines: mut {string} = {}
  local naming, standing, related = 0, 0, 0
  local missed: mut {string} = {}
  for at, asking in ipairs(asked) do
    local found, trouble = Doc.lookup(view, asking)
    if found == nil then
      return nil, trouble
    end
    if at > 1 then
      lines[#lines + 1] = ""
    end
    if #found == 0 then
      missed[#missed + 1] = "'" .. asking .. "'"
      if each then
        lines[#lines + 1] = "Nothing named or documented as '" .. asking .. "'."
      end
    else
      local shown, page_trouble = page(view, found, asking)
      if shown == nil then
        return nil, page_trouble
      end
      for _, line in ipairs(shown) do
        lines[#lines + 1] = line
      end
      if found.exact then
        naming = naming + found.named
        standing = standing + #found - found.named
      else
        related = related + #found
      end
    end
  end
  if #lines > 0 then
    lines[#lines + 1] = ""
  end
  local said: mut {string} = {}
  if #missed > 0 then
    said[#said + 1] = "nothing named or documented as " .. table.concat(missed, ", ")
  end
  if naming > 0 then said[#said + 1] = tostring(naming) .. " named" end
  if standing > 0 then said[#said + 1] = tostring(standing) .. " standing in" end
  if related > 0 then said[#said + 1] = tostring(related) .. " found" end
  return { lines = lines, found = #missed == 0, said = table.concat(said, ", ") }
end

--- Returns whether `found` names one module, whatever symbols share its name. Several modules of a name are a list.
local function names_one_module(found: Lookup): boolean
  local first = found[1]
  return found.exact and first ~= nil and first.symbol == "" and first.kind == "module" and
    found.modules <= 1
end

--- Returns what a lookup of `words` finds as one line per function, with no full page:
--- `Module.name(signature) -- first sentence`. Results keep the order from [`Doc.lookup`] and leave out tests and
--- examples. Use this for a module, for a name that several modules share ("walk") or for a search word, where full
--- pages would be too long. A word that names one module lists each function the module offers after the module's own
--- line, then its types on one line. A field of a function type is listed when its module exposes it directly or when
--- it is a method. With no query ([`Doc.asked`]), this lists the same modules as [`Doc.answer`]. `found` is false when
--- a query finds no line, and `said` counts the lines. Returns nil and a [`Failure`] when a database cannot be read.
function Doc.brief(view: Doc.View, words: {string}): (Doc.Answer) | (nil, Failure)
  local asked = asked_of(view, words)
  if asked == nil then
    local index, trouble = modules_asked(view, words)
    if index == nil then return nil, trouble end
    local lines: mut {string} = {}
    for _, summary in ipairs(index) do
      local note = clipped((if summary.closed ~= "" then "(" .. summary.closed .. ") " else "" end) .. summary.text, LINE_NOTE)
      lines[#lines + 1] = summary.module .. (if note ~= "" then " -- " .. note else "" end)
    end
    return { lines = lines, found = #lines > 0, said = String.counted(#lines, "line") }
  end
  local lines: mut {string} = {}
  local seen: mut {string: boolean} = {}
  local all, missed = true, false
  -- A method that its record declares and its module defines (`function Watch.close(self: Watch)`) is one line.
  local function add(entry: Entry)
    missed = false
    local key = entry.module .. " " .. entry.symbol
    if seen[key] == true then return end
    seen[key] = true
    local line = line_of(entry)
    lines[#lines + 1] = line
  end
  for _, query in ipairs(asked) do
    local found, why = Doc.lookup(view, query)
    if found == nil then return nil, why end
    missed = true
    local module = if names_one_module(found) then found[1] else nil end
    if module ~= nil then
      local calls, kinds = offered(view, module)
      if calls == nil then return nil, kinds end
      add(module)
      for _, call in ipairs(calls) do
        add(call)
      end
      if #kinds > 0 then
        lines[#lines + 1] = module.module .. " -- types: " .. table.concat(kinds, ", ")
      end
    end
    for _, entry in ipairs(found) do
      local called, called_why = is_offered(view, entry)
      if called == nil then return nil, called_why end
      local listed = called or (entry.kind == "function" and entry.signature:sub(1, 15) ~= "local function ") or
        entry.kind == "module"
      if listed and entry.module:sub(-5) ~= "_test" and entry.module:sub(-8) ~= "_example" then
        add(entry)
      end
    end
    all = all and not missed
  end
  return { lines = lines, found = all, said = String.counted(#lines, "line") }
end

--- Returns the lines of a [`Doc.brief`] answer as text, with a final line naming the first function's full page
--- (`(print(Host.docs("Fs.walk")) shows one whole)`). Returns nil when no line names a function (such as a module
--- list, which a module page shows better). Used by the agent's Host.docs snippet.
function Doc.listing(brief: Doc.Answer): string?
  local first: string? = nil
  for _, line in ipairs(brief.lines) do
    first = line:match("^%S+ ([%w_.:]*[%w_])[<%(:?]")
    if first ~= nil then break end
  end
  if first == nil then return nil end
  return table.concat(brief.lines, "\n") .. "\n(print(Host.docs(" .. Json.quote(first) .. ")) shows one whole)"
end

--- Returns a compact page for the module `query` names, sized for the agent's Host.docs whose output is cut past a
--- few KB. It includes the first paragraph of the module's docs, one line per call (signature and start of its note),
--- and the names of its types. To stay within `most` bytes, notes are shortened and then omitted. If the signatures
--- alone exceed `most`, only the call names are shown. Returns false when `query` names no module or a module with no
--- calls, such as a guide, or when several modules have the name. The last lines name the symbols that share the module's
--- name. Returns nil and a [`Failure`] when a database cannot be read.
function Doc.compact(view: Doc.View, query: string, most: integer): (string | false) | (nil, Failure)
  local found, why = Doc.lookup(view, query)
  if found == nil then return nil, why end
  local entry = found[1]
  if entry == nil or not names_one_module(found) then
    return false
  end
  -- Past a third of the page, the names are cut: `cosmic docs` lists them all.
  local others: mut {string} = {}
  for index = 2, #found do
    local other = (assert(found[index], "index is within the lookup"))
    if other.module:sub(-5) ~= "_test" and other.module:sub(-8) ~= "_example" then
      others[#others + 1] = name_of(other)
    end
  end
  local tail = if #others > 0 then "\n" .. clipped("also named " .. query .. ": " .. table.concat(others, ", "), most // 3) else "" end
  local shown, shown_why = compact(view, entry, most - #tail)
  if shown == nil then return nil, shown_why end
  if shown == false then return false end
  return shown .. tail
end

--- Returns what `cosmic docs` prints for `query` as a single string by joining the lines of [`Doc.answer`]. Returns
--- nil and a [`Failure`] saying what to do when `query` has no words, nothing is found, or a database cannot be read.
function Doc.text(view: Doc.View, query: string): (string) | (nil, Failure)
  local words: mut {string} = {}
  for word in query:gmatch("%S+") do
    words[#words + 1] = word
  end
  if #words == 0 then
    return nil, Failure.new("name a module, a function or words to search for")
  end
  local answer, answer_why = Doc.answer(view, words)
  if answer == nil then return nil, answer_why end
  if not answer.found then return nil, Failure.new("nothing found for " .. Json.quote(query)) end
  return table.concat(answer.lines, "\n")
end

--- Returns one string with a line for each `cosmic.<name>` module in `index` that `skip` does not exclude (keyed by
--- `name`). Each line has the form `cosmic.<name>: ` followed by the first clause of the module's summary (past a few
--- words and at most about 60 bytes). Some modules contain submodules (such as [`cosmic.web.csrf`]), which a lookup
--- of the module lists.
function Doc.library(index: {Doc.Summary}, skip?: {string: boolean}): string
  local out: mut {string} = {}
  for _, summary in ipairs(index) do
    local name = summary.module:match("^cosmic%.([%w_]+)$")
    if name ~= nil and (skip == nil or skip[name] == nil) then
      local about = summary.text:gsub("%s+", " "):gsub("^ ", "")
      -- The first clause past its first few words, and at most 60 bytes.
      local stop = about:find("[.:;] ", 25)
      local dash = about:find(" %-%- ", 25)
      if dash ~= nil and (stop == nil or dash < stop) then stop = dash end
      if stop ~= nil then about = about:sub(1, stop - 1) end
      about = about:gsub("%.$", "")
      if #about > 60 then
        about = String.cut(about, 58):gsub("%s%S*$", ""):gsub("[%s,;:(]+$", "") .. "..."
      end
      out[#out + 1] = "cosmic." .. name .. (if about ~= "" then ": " .. about else "" end)
    end
  end
  return table.concat(out, "\n")
end

--- Returns the entries for `cosmic docs --json <words...>`, which prints one JSON object per line. Unlike
--- [`Doc.answer`], it returns every entry whole and in order:
--- - For each query [`Doc.asked`] returns, each entry from [`Doc.lookup`] has `query`, `exact` (whether the query
---   names the entry, and the entry does not stand in for a name the query gave), `module`, `symbol` (as the page
---   displays it, such as [`Fs.read`] or `doc.guides.x#heading`, or "" for a module), `kind`, `signature` and `text`.
---   It includes `file` and `line` when present (a guide section or a code entry has no line, so the key is absent).
---   It includes `verb` (the `cosmic <query>` command the page points to) on the last module entry of a query that
---   names one. It includes `respelled` (the query as it was searched for) when a misspelled word was replaced with
---   the nearest documented word.
--- - When there are no words or only `cosmic` (no query): each module the page lists, with `kind` "module", `text`
---   set to its first sentence, and `closed` ([`Doc.Summary`]) when not every module may require it.
---
--- A query that finds nothing produces no entry. Each object has `stale` set to true when `opts.stale` is set,
--- meaning the lookup reads the last build because the tree does not currently build. Returns nil and a [`Failure`]
--- when a database cannot be read. `found` is false when a query finds nothing.
function Doc.records(view: Doc.View, words: {string}, opts?: Doc.RecordsOptions): (Doc.Records) | (nil, Failure)
  local stale = opts ~= nil and opts.stale == true
  local entries: mut {Types.Record} = {}
  local all = true
  local asked = asked_of(view, words)
  local old: boolean? = if stale then true else nil end
  if asked == nil then
    local index, trouble = modules_asked(view, words)
    if index == nil then
      return nil, trouble
    end
    for _, summary in ipairs(index) do
      entries[#entries + 1] = {
        query = table.concat(words, " "), exact = false, module = summary.module,
        symbol = "", kind = "module", signature = "", text = summary.text,
        closed = if summary.closed ~= "" then summary.closed else nil end, stale = old,
      }
    end
    return { entries = entries, found = true }
  end
  for _, asking in ipairs(asked) do
    local found, trouble = Doc.lookup(view, asking)
    if found == nil then
      return nil, trouble
    end
    if #found == 0 then all = false end
    for index, entry in ipairs(found) do
      local symbol = if entry.symbol == "" then "" else entry.source_symbol end
      local said = link_text.untagged(entry.text)
      local file: string? = nil
      local line: integer? = nil
      local code: string? = nil
      if entry.kind == "example" then
        local ex = example_of(entry)
        symbol, said, file, line, code = ex.name, ex.text, ex.file, ex.line, ex.source
      else
        if entry.kind == "section" or entry.symbol == "" then
          said = link_text.unlinked(entry.text)
        end
        if entry.file ~= "" then file = entry.file end
        if entry.line > 0 then line = entry.line end
      end
      entries[#entries + 1] = {
        query = asking, exact = found.exact and index <= found.named,
        module = entry.module, kind = entry.kind, signature = entry.signature, symbol = symbol, text = said,
        file = file, line = line, code = code, stale = old, respelled = found.respelled,
        verb = if found.verb ~= nil and index == found.modules then asking else nil end,
      }
    end
  end
  return { entries = entries, found = all }
end

--- Returns the row documenting member `name` of `module`: a field of the record the module returns, or a function it
--- offers. If the module's own row does not state what it returns (a module with no doc comment has none), it returns
--- the least-nested field or function of that name declared in its file. Returns false when the view holds no such
--- member, or nil and a [`Failure`] when a database cannot be read.
function Doc.member(view: Doc.View, module: string, name: string): (Doc.Entry | false) | (nil, Failure)
  local found, trouble = member_of(view, module, name)
  if found == nil then
    return nil, trouble
  end
  local own = found[1]
  if own ~= nil then return own end
  local declared, declared_trouble = across(view,
    function(db: Sqlite.Handle, public: boolean): ({Entry}) | (nil, Failure)
      local rows, rows_trouble = db:rows(
        "SELECT " .. columns .. " FROM docs d WHERE d.module = ?1 AND " ..
          "(d.symbol = ?2 OR d.source_symbol GLOB '*.' || ?2) AND " .. symbols.shown_in(db, "d", public) ..
          " ORDER BY length(d.source_symbol), d.id LIMIT 1",
        { text(module), text(name) })
      if rows == nil then
        return nil, rows_trouble
      end
      return entries_of(rows)
    end, entry_module)
  if declared == nil then
    return nil, declared_trouble
  end
  local first = declared[1]
  if first == nil then return false end
  return first
end

--- Returns doc comment `comment` as shown to a reader, with each link reduced to its code span.
function Doc.shown(comment: string): string
  return String.trim(link_text.unlinked(comment))
end

return Doc
