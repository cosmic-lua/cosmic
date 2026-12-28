--- What names an exact query as a symbol, and what is a use of it: one
--- rule, shared by `cosmic docs` and `cosmic uses` ([`cosmic.doc`]) and by
--- the compiler's hint for a name it could not resolve
--- ([`internal.build.importer`]), so a hint never names a row `cosmic docs <word>`
--- would disagree with. It requires neither, so both may require it.

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")

local record symbols
  --- The name of the `docs` index of a module's `local` declarations.
  mut local_index: string
  --- The `meta` key that marks a database of the last good rows of modules a build lacks
  --- ([`internal.build.left_rows`]).
  kept_key: string
end

symbols.local_index = "docs_by_local"
symbols.kept_key = "kept_rows"

--- The SQL for the last dotted name of the SQL `symbol`, a method's `:`
--- read as `.` (`Box:grow` and `X.Box.grow` both end in `grow`): what
--- follows `symbol`'s last `.`, by dropping the longest prefix that ends
--- in one. The `docs` index on it ([`internal.build.schema`]'s `create`) is found by the
--- planner only through this very text, so a query that means to use it
--- builds the expression here.
function symbols.last_name(symbol: string): string
  local dotted = "replace(" .. symbol .. ", ':', '.')"
  return "replace(" .. dotted .. ", rtrim(" .. dotted .. ", replace(" .. dotted ..
    ", '.', '')), '')"
end

--- Whether a module's name is in the standard library's namespace and is
--- none of its tests: `cosmic.*`, which no project may define (its
--- internals are `internal.cosmic.*`, outside it). cosmic's own projection records as public those of them any
--- module may require ([`internal.build.writer`]). Whether a source covers a
--- module is asked of its database ([`symbols.public_modules`],
--- [`symbols.public_only`]); this says only whose the module is.
function symbols.is_library_module(module: string): boolean
  return module:sub(1, 7) == "cosmic." and module:sub(-5) ~= "_test"
end

--- The condition under which the SQL `column` names a module of the
--- standard library's namespace ([`symbols.is_library_module`]).
function symbols.library_modules(column: string): string
  return "(" .. column .. " LIKE 'cosmic.%' AND substr(" .. column .. ", -5) <> '_test')"
end

--- The query for the `id` of each row of `docs`, in the database under `qualifier` (`"whole."`), that the page of a
--- type a public declaration names shows: that type's own row, and what is declared under it at any depth, less what
--- is named `_...` and is no metamethod. `public` is the condition on `p.module` that a module is public. A
--- declaration names another type as an alias (`type Handle = raw_sqlite.Handle`) or by its bases (`record Options is
--- raw_http.Options`), and each type so named is followed to those it names in turn, as
--- [`internal.cosmic.alias_members`] resolves them: one its module declares, from the scope of the declaration out, or
--- one of the module its first name is bound to (`bound`). A public module's rows are among them, which a caller that
--- copies those anyway leaves out.
function symbols.named_types(qualifier: string, public: string): string
  -- Whether `row` is in scope of `n` and named `r.ref` there: its source symbol is the reference, under a record that
  -- encloses `n` or under none.
  local function in_scope(row: string): string
    local source = row .. ".source_symbol"
    local scope = "substr(" .. source .. ", 1, length(" .. source .. ") - length(r.ref))"
    return "(" .. row .. ".id <> n.id AND substr(" .. source .. ", -length(r.ref)) = r.ref AND (" .. scope ..
      " = '' OR (substr(" .. scope .. ", -1) = '.' AND substr(n.source_symbol, 1, length(" .. scope .. ")) = " ..
      scope .. ")))"
  end
  -- The types `r.ref`, written in the module `path`, names in the module its first name is bound to: what that module
  -- hands out by the name, which is its record's `Item` and not a type `Item` its file declares beside it.
  local function through(path: string): string
    return "JOIN " .. qualifier .. "bound b ON b.path = " .. path .. " AND " ..
      "substr(r.ref, 1, length(b.name) + 1) = b.name || '.' JOIN kinds t ON t.module = b.requires AND " ..
      "t.symbol = substr(r.ref, length(b.name) + 2) WHERE NOT (t.source_symbol = t.symbol AND EXISTS (SELECT 1 " ..
      "FROM kinds h WHERE h.module = t.module AND h.symbol = t.symbol AND h.source_symbol <> h.symbol))"
  end
  -- `bare.signature` up to the last `<` before its first `>`, the `<` included: what stands before type arguments that
  -- hold none of their own.
  local before = "substr(signature, 1, instr(signature, '>') - 1)"
  local opened = "rtrim(" .. before .. ", replace(" .. before .. ", '<', ''))"
  local columns = "SELECT t.id, t.module, t.source_symbol "
  local source = "replace(d.source_symbol, ':', '.')"
  return "WITH RECURSIVE kinds AS MATERIALIZED (SELECT id, module, symbol, source_symbol, signature FROM " ..
    qualifier .. "docs WHERE symbol <> '' AND " ..
    "(kind IN ('record', 'interface', 'enum') OR signature GLOB 'type * = *')), " ..
    -- Each declaration that refers to another, less its type arguments and parameters, the innermost first: `Holds<string>`
    -- names `Holds`, and the ` is ` of `State<T is Some>` lists no base.
    "bare(id, signature) AS (SELECT id, signature FROM kinds WHERE signature GLOB 'type * = *' OR " ..
    "signature GLOB '*record * is *' OR signature GLOB '*interface * is *' " ..
    "UNION ALL SELECT id, substr(" .. opened .. ", 1, length(" .. opened .. ") - 1) || " ..
    "substr(signature, instr(signature, '>') + 1) FROM bare WHERE signature GLOB '*<*>*'), " ..
    -- Each name a declaration refers to: the one after `=` or each base
    -- after `is`. A piece of any other type (`function(): a.B, c.D`) may name one too, which no page asks for.
    "split(id, ref, rest) AS (SELECT id, '', CASE WHEN signature GLOB 'type * = *' " ..
    "THEN substr(signature, instr(signature, ' = ') + 3) ELSE substr(signature, instr(signature, ' is ') + 4) END " ..
    "|| ',' FROM bare WHERE signature NOT GLOB '*<*>*' AND (signature GLOB 'type * = *' OR " ..
    "signature GLOB '*record * is *' OR signature GLOB '*interface * is *') " ..
    "UNION ALL SELECT id, trim(substr(rest, 1, instr(rest, ',') - 1)), " ..
    "substr(rest, instr(rest, ',') + 1) FROM split WHERE rest <> ''), " ..
    "refs AS MATERIALIZED (SELECT id, ref FROM split WHERE ref <> ''), " ..
    "named(id, module, source_symbol) AS (" ..
    columns .. "FROM kinds p JOIN refs r ON r.id = p.id " .. through("p.module") .. " AND " .. public ..
    " UNION " .. columns .. "FROM named n JOIN kinds t ON t.module = n.module " ..
    "WHERE substr(t.source_symbol, 1, length(n.source_symbol) + 1) = n.source_symbol || '.' AND " ..
    "substr(t.source_symbol, length(n.source_symbol) + 1) NOT GLOB '*._*'" ..
    " UNION " .. columns .. "FROM named n JOIN refs r ON r.id = n.id JOIN kinds t ON t.module = n.module WHERE " ..
    in_scope("t") .. " AND NOT EXISTS (SELECT 1 FROM kinds h WHERE h.module = n.module AND " .. in_scope("h") ..
    " AND length(h.source_symbol) > length(t.source_symbol))" ..
    " UNION " .. columns .. "FROM named n JOIN refs r ON r.id = n.id " .. through("n.module") .. ") " ..
    "SELECT d.id FROM named n JOIN " .. qualifier .. "docs d ON d.module = n.module WHERE d.id = n.id OR (" ..
    "d.kind IN ('record', 'interface', 'enum', 'field', 'value', 'method', 'metamethod') AND " ..
    "substr(" .. source .. ", 1, length(n.source_symbol) + 1) = n.source_symbol || '.' AND " ..
    "substr(" .. source .. ", length(n.source_symbol) + 1) NOT GLOB " ..
    "CASE d.kind WHEN 'metamethod' THEN '*._*.*' ELSE '*._*' END)"
end

--- Whether a module is a page of one of the `cosmic` tool's verbs
--- (cmd/cosmic/help/<verb>.tl): no module of the standard library, yet
--- what `cosmic help <verb>` and `cosmic docs` show of the verb wherever
--- the binary runs, so cosmic's own tree records it as public.
function symbols.is_tool_page(module: string): boolean
  return module:sub(1, 16) == "cmd.cosmic.help." and module:sub(-5) ~= "_test"
end

--- The main module of the program that `cosmic build` wrote with the database `db`: nil in the tool, and in a database that
--- records none. A project's program may be named `cosmic` as the tool is, and has none of the tool's modules.
function symbols.program_main(db: Sqlite.Handle): string?
  local rows, _ = db:rows("SELECT value FROM main.meta WHERE key = 'main' AND (value <> 'cmd.cosmic.main' OR " ..
      "(EXISTS (SELECT 1 FROM main.modules WHERE path = value) AND " ..
      "NOT EXISTS (SELECT 1 FROM main.modules WHERE path = 'internal.build.standalone')))")
  local row = if rows ~= nil then rows[1] else nil end
  return if row ~= nil then row:text(1) else nil end
end

--- The condition under which the SQL `column` names a page of the
--- tool's verbs ([`symbols.is_tool_page`]).
function symbols.tool_pages(column: string): string
  return "(" .. column .. " LIKE 'cmd.cosmic.help.%' AND substr(" .. column .. ", -5) <> '_test')"
end

--- The modules `db` records as public ([`public_modules`]), each set: what
--- a public source covers. Nil and why when they cannot be read.
function symbols.public_modules(db: Sqlite.Handle): ({string: boolean}) | (nil, Failure)
  local rows, trouble = db:rows("SELECT path FROM public_modules")
  if rows == nil then
    return nil, trouble
  end
  local out: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    out[row:text(1)] = true
  end
  return out
end

--- The rows a public source shows, as a condition on the
--- module `column` names: those of a module its database records as
--- public; `1` when the source is not public. The table is the one of
--- the database the statement runs on.
function symbols.public_only(column: string, public: boolean): string
  if not public then
    return "1"
  end
  return "(" .. column .. " IN (SELECT path FROM public_modules))"
end

--- The SQL condition that `column` names a module whose uses and links a
--- public source shows: a public module ([`public_only`]) but none of the
--- `cosmic` verbs' help pages ([`tool_pages`]). Their files are under
--- cmd/cosmic/help/, a path a project's own `cmd/` may hold, so `cosmic
--- uses <symbol> cmd` in a project would name them. Any module, when not
--- `public`.
function symbols.public_callers(column: string, public: boolean): string
  if not public then return "1" end
  return "(" .. symbols.public_only(column, public) .. " AND NOT " .. symbols.tool_pages(column) .. ")"
end

--- Whether a module is a user guide a public source covers: the
--- module a guide directly under `doc/guides/` compiles as
--- ([`doc.guides.quickstart`]), what a reader of `cosmic docs` is meant to
--- find and a binary carries. A guide under `doc/guides/internal/` is for
--- those working on the tree, and stays with it.
function symbols.is_public_guide(module: string): boolean
  return module:match("^doc%.guides%.[^.]+$") ~= nil
end

--- The condition under which the SQL `column` names a user guide's
--- module ([`symbols.is_public_guide`]).
function symbols.guide_module(column: string): string
  return "(" .. column .. " GLOB 'doc.guides.*' AND " .. column .. " NOT GLOB 'doc.guides.*.*')"
end

--- [`public_only`], and the user guides too: what a public source's
--- docs rows may hold. Only a guide's own row is carried (its prose),
--- not the helpers its generated test module declares, so this is a
--- condition on `docs` rows alone.
local function public_docs(column: string, public: boolean): string
  if not public then
    return "1"
  end
  return "(" .. symbols.public_only(column, true) .. " OR " ..
    symbols.guide_module(column) .. ")"
end

--- The modules a database under `qualifier` (`""`, or `"out."`) covers,
--- sorted: its modules, a declaration only where it documents one
--- -- a database that copied a declaration without its docs must not
--- hide the one that does -- and a guide by its own row. Which database
--- owns a module is the first of a lookup's that covers it, for
--- `cosmic docs`, `cosmic fix` and the index of links alike.
--- `EXISTS`, not `IN`, which looks each module of the docs up among the declarations and so reads their sources, on
--- pages of their own, for every one.
function symbols.owned_modules(qualifier: string): string
  return "SELECT path FROM " .. qualifier .. "modules UNION SELECT path FROM " ..
    qualifier .. "decls WHERE EXISTS (SELECT 1 FROM " .. qualifier .. "docs d WHERE d.module = " ..
    qualifier .. "decls.path) " ..
    "UNION SELECT module FROM " .. qualifier .. "docs " ..
    "WHERE symbol = '' AND module GLOB 'doc.guides.*' ORDER BY 1"
end

--- The condition under which `alias` (a row of `docs`) is a `local`
--- declaration the module never hands out: not the module's surface.
function symbols.local_declaration(alias: string): string
  return "(" .. alias .. ".exported = 0 AND " .. alias .. ".signature LIKE 'local %')"
end

--- The rows of `docs`, under the alias `alias`, that a source shows: as
--- [`public_docs`] (the standard library and the user guides), and in a
--- public source, no symbol the module keeps to itself: a `local` declaration (a record, enum, type or function) and
--- what is declared under it, and a field or function whose name starts
--- with `_`. A metamethod (`__call`) is part of a record's surface, so it
--- stays. Every other source shows them, since it is a reader's own
--- tree or cosmic's.
--- `indexed` says the database has the index of `local` declarations
--- ([`internal.build.schema`]'s `create`, [`symbols.shown_in`]): each row is then checked
--- against the module's declarations by a lookup in it. Without it the
--- declarations are gathered once, since a lookup for every row would scan
--- them all each time.
function symbols.shown_docs(alias: string, public: boolean, indexed?: boolean): string
  if not public then
    return "1"
  end
  local module = public_docs(alias .. ".module", true)
  local symbol = alias .. ".symbol"
  local dotted = "replace(" .. symbol .. ", ':', '.')"
  -- The declaration is found by where it is written, `source_symbol`: a
  -- module's [`Fs.walk`] and its private `local function walk` share the
  -- symbol `walk`.
  local source = "replace(" .. alias .. ".source_symbol, ':', '.')"
  local written = "substr(" .. source .. ", 1, instr(" .. source .. " || '.', '.') - 1)"
  local hidden: string
  if indexed == true then
    hidden = "NOT EXISTS (SELECT 1 FROM docs lr WHERE lr.module = " .. alias ..
      ".module AND lr.source_symbol = " .. written .. " AND " ..
      symbols.local_declaration("lr") .. ")"
  else
    -- One value and not the pair: SQLite gathers a list of values once into an index of its own, but tests a pair
    -- against the list row by row, which took seconds over the tree's docs. A module's name holds no space, so the
    -- joined value names the pair.
    hidden = "(" .. alias .. ".module || ' ' || " .. written .. ") NOT IN (SELECT lr.module || ' ' || " ..
      "lr.source_symbol FROM docs lr WHERE " .. symbols.local_declaration("lr") .. ")"
  end
  return module .. " AND (" .. symbol .. " = '' OR (" ..
    "NOT " .. symbols.local_declaration(alias) .. " AND NOT (" .. alias ..
    ".kind IN ('field', 'function', 'method') AND (" .. dotted .. " GLOB '*._*' OR " ..
    dotted .. " GLOB '_*')) AND " .. hidden .. "))"
end

--- [`shown_docs`] as the database `db` can run it quickest: with the
--- lookup of `local` declarations when it has the index for it, which a
--- database written before [`internal.build.schema`]'s `create` made one does not. The rows
--- are the same either way.
function symbols.shown_in(db: Sqlite.Handle, alias: string, public: boolean): string
  if not public then
    return "1"
  end
  -- A probe that fails takes the form that needs no index, which
  -- yields the same rows.
  local rows, _ = db:rows(
    "SELECT 1 FROM sqlite_schema WHERE type = 'index' AND name = ?1",
    { { text = symbols.local_index } })
  return symbols.shown_docs(alias, public, rows ~= nil and #rows > 0)
end

--- The condition under which the SQL `name` ends in `.` or `:` and then
--- the SQL `last`: `last` is `name`'s last name, or its last few.
local function ends_in(name: string, last: string): string
  return "(substr(" .. name .. ", -length(" .. last .. ") - 1) = '.' || " .. last ..
    " OR substr(" .. name .. ", -length(" .. last .. ") - 1) = ':' || " .. last .. ")"
end

--- `?1` with a method's `:` spelled `.`, as a member path is kept:
--- `Box:grow` names the member `Box.grow`, and `Box.grow` the method
--- `Box:grow`.
local DOTTED <const> = "replace(?1, ':', '.')"

--- The condition under which `alias` (a row of `docs`) names `?1`
--- exactly: a symbol as declared ([`Fs.read`]), a symbol's last name
--- alone (`read`, matching every `X.read` and `X:read`), a member path
--- or its last few names, called or not (`Box:grow`, `Box.grow`), or a
--- module's own row ([`cosmic.fs`]).
function symbols.named_where(alias: string): string
  -- Every row the conditions below match also matches this one: they all
  -- need the symbol to end in `?1`'s last name, or the source spelling
  -- or the module to be `?1`. It is redundant, but each of its three
  -- terms is an index lookup, which the rest are not, so the planner
  -- reads those rows alone instead of scanning every one.
  local candidates = "(" .. symbols.last_name(alias .. ".symbol") .. " = " ..
    symbols.last_name(DOTTED) .. " OR " .. alias .. ".source_symbol = ?1 OR " ..
    alias .. ".module = ?1)"
  local dotted = "replace(" .. alias .. ".symbol, ':', '.')"
  return "((" .. alias .. ".source_symbol = ?1 OR " .. dotted .. " = " .. DOTTED .. " OR " ..
    ends_in(dotted, DOTTED) .. " OR " ..
    "(" .. alias .. ".symbol = '' AND " .. alias .. ".module = ?1)) AND " .. candidates .. ")"
end

--- The condition under which `alias` (a row of `docs`, or a use of or link to a module) is the own row
--- of a module whose last dotted name is `?1` (`json` for `cosmic.json`),
--- which a bare name means before any symbol: a module under
--- `internal.cosmic`, a test module and an example module are never
--- one, since a bare name means what a user of a library means by it.
function symbols.module_ending_where(alias: string): string
  local module = alias .. ".module"
  return "(" .. alias .. ".symbol = '' AND substr(" .. module .. ", -length(?1) - 1) = '.' || ?1 AND " ..
    module .. " NOT LIKE 'internal.cosmic.%' AND substr(" .. module .. ", -5) <> '_test' AND " ..
    "substr(" .. module .. ", -8) <> '_example')"
end

--- The condition under which `alias` (a row of `docs`) is the member of
--- module `?1` named `?2`, a method's `:` written `.`: as the symbol
--- column reads (`read`, [`Writer.write`]) or as the source spells it
--- ([`Fs.read`]).
function symbols.member_where(alias: string): string
  return "(" .. alias .. ".module = ?1 AND " .. alias .. ".symbol <> '' AND " ..
    "(replace(" .. alias .. ".symbol, ':', '.') = ?2 OR replace(" .. alias ..
    ".source_symbol, ':', '.') = ?2))"
end

--- The condition under which `alias` (a row of `uses`) is a use of what
--- `?1` names, the same way [`named_where`] finds its declaration. A use
--- is recorded under its canonical path, without the module's own
--- record (`status`, `Writer.add_file`), so besides that path and
--- its last name alone, `?1` may spell it from the module's record
--- down ([`Fs.status`], [`Zip.Writer.add_file`]): one name more, and
--- only one, so [`Stream.Writer.write`] is not a use of every `write`.
--- A use is recorded with `.` throughout (`Box.grow`), so `?1`'s `:`
--- is read as one (`Thing.Box:grow`, `Box:grow`), as `cosmic docs`
--- prints a method's name.
--- That one name is checked against the module the use is of: it must
--- be the module's own record (`Fs` in cosmic.fs, `Sqlite` in
--- cosmic.sqlite: a `docs` row of kind record, so [`Writer.write`] is
--- not a use of [`Fs.write`]) or, spelled either way, the last name of
--- the module (`fs` for cosmic.fs, as a caller writes
--- `local fs = require("cosmic.fs")`).
function symbols.used_where(alias: string): string
  local symbol = alias .. ".symbol"
  local record = "substr(" .. DOTTED .. ", 1, length(?1) - length(" .. symbol .. ") - 1)"
  local module = alias .. ".module"
  local owned = "(lower(substr(" .. module .. ", -length(" .. record .. ") - 1)) = " ..
    "'.' || lower(" .. record .. ") OR lower(" .. module .. ") = lower(" .. record .. ") OR " ..
    "EXISTS (SELECT 1 FROM docs r WHERE r.module = " .. module .. " AND r.symbol = " ..
    record .. " AND r.kind = 'record'))"
  -- Each way below shares `?1`'s last name with the symbol: asked first, it settles most rows alone, at a
  -- quarter of the cost of the rest.
  local last = symbols.last_name("?1")
  return "(substr(" .. symbol .. ", -length(" .. last .. ")) = " .. last .. " AND (" ..
    symbol .. " = " .. DOTTED .. " OR " .. ends_in(symbol, DOTTED) .. " OR " ..
    "(" .. ends_in(DOTTED, symbol) .. " AND instr(" .. record .. ", '.') = 0 AND " ..
    owned .. ")))"
end

--- Raises where `db` is a test's pure store ([`internal.build.closure_store`]'s `write`), which leaves the tables of text-derived rows
--- out: a hint asked of it would find no match and a test would pass on that. A binary from before the table
--- finds no match, as a hint may.
local function refuse_withheld(db: Sqlite.Handle, table_name: string)
  local rows, _ = db:rows("SELECT 1 FROM meta WHERE key = 'pure_store'")
  if rows ~= nil and #rows > 0 then
    error("the `" .. table_name .. "` table of the store is withheld, so a hint cannot be read from it: a test whose compilation " ..
        "formats a hint (a refusal naming a symbol or a docs command) must declare `Test.policy { store_text = true }`", 0)
  end
end

--- Every symbol `query` names exactly, across `databases` (searched in
--- order, the tree's own last projection ahead of the binary's), each
--- as the `symbol` column reads, already qualified by its record
--- ([`Removed.io`]), or as the bare module name for a module's own row
--- (`symbol` is `""` there). It is what a name the compiler could not
--- resolve might have meant. A database with no `docs` table, or a
--- query that fails, counts as no match rather than a trouble: a hint
--- is never a reason to fail the compile it explains.
function symbols.named(databases: {Sqlite.Handle}, public: {boolean},
                       query: string): {string}
  local seen: mut {string: boolean} = {}
  local out: mut {string} = {}
  for index, db in ipairs(databases) do
    -- A query that fails is no match: a hint never fails the compile.
    local rows, _ = db:rows(
      "SELECT DISTINCT module, symbol FROM docs d WHERE " ..
        symbols.named_where("d") .. " AND " ..
        public_docs("d.module", public[index] == true) ..
        " ORDER BY module, symbol",
      { { text = query } })
    if rows == nil then refuse_withheld(db, "docs") end
    if rows ~= nil then
      for _, row in ipairs(rows) do
        local name = if row:text(2) ~= "" then row:text(2) else row:text(1) end
        if seen[name] ~= true then
          seen[name] = true
          out[#out + 1] = name
        end
      end
    end
  end
  return out
end

--- One query [`symbols.has_example_query`] asks: its SQL and the one or two texts it binds.
local record ExampleQuery
  sql: string
  first: string
  second?: string
end

--- Whether a worked-example name, comment, or checked source matches a
--- query in any of `databases`. Compiler diagnostics ask before printing
--- a docs command, so an old or incomplete binary never advertises
--- documentation it cannot show. A query that fails is false: a hint
--- cannot replace the compiler's own diagnostic.
function symbols.has_example_query(databases: {Sqlite.Handle}, public: {boolean},
                                   name: string): boolean
  local owners: mut {string: integer} = {}
  for index, db in ipairs(databases) do
    -- A query that fails is no owner, and so no example.
    local modules, _ = db:rows("SELECT path FROM modules")
    if modules ~= nil then
      for _, row in ipairs(modules) do
        if owners[row:text(1)] == nil then owners[row:text(1)] = index end
      end
    end
  end
  local words: mut {string} = {}
  for word in name:gmatch("[%w_]+") do
    words[#words + 1] = word
  end
  local phrase = '"' .. table.concat(words, " ") .. '"'
  for index, db in ipairs(databases) do
    local lookups: {ExampleQuery} = {
      { sql = "SELECT e.module FROM examples e WHERE e.name = ?1 AND " ..
          symbols.public_only("e.module", public[index] == true), first = name },
      -- The phrase matches stemmed words, so `Fs.reads` finds [`Fs.read`];
      -- the GLOB says the name is there whole, as `docs` checks it.
      { sql = "SELECT e.module FROM examples_fts JOIN examples e " ..
          "ON e.id = examples_fts.rowid WHERE examples_fts MATCH ?1 AND " ..
          "(e.text || ' ' || e.source || ' ') GLOB ?2 AND " ..
          symbols.public_only("e.module", public[index] == true), first = phrase,
        second = "*" .. name .. "[^A-Za-z0-9_]*" },
    }
    for _, lookup in ipairs(lookups) do
      -- A query that fails is no match.
      local binds: mut {Sqlite.Value} = { { text = lookup.first } }
      if lookup.second ~= nil then binds[#binds + 1] = { text = lookup.second } end
      local rows, _ = db:rows(lookup.sql, binds)
      if rows == nil then refuse_withheld(db, "examples") end
      if rows ~= nil then
        for _, row in ipairs(rows) do
          if owners[row:text(1)] == index then return true end
        end
      end
    end
  end
  return false
end

--- Adds to `into` each name a module binds to another, keyed by the module, a newline and the name: the rows of
--- `bound` of the database `db` holds under `qualifier` (`""` or `"out."`), where it holds that table, one written
--- before it existed binding none. A key `into` already holds is kept, so the first database read that binds a
--- name wins.
function symbols.add_bound(into: mut {string: string}, db: Sqlite.Handle, qualifier: string): (true) | (nil, Failure)
  local held, held_trouble = db:rows("SELECT 1 FROM " .. qualifier ..
      "sqlite_schema WHERE type = 'table' AND name = 'bound'")
  if held == nil then
    return nil, held_trouble
  end
  if #held == 0 then
    return true
  end
  local rows, trouble = db:rows(
    "SELECT path, name, requires FROM " .. qualifier .. "bound ORDER BY path, name")
  if rows == nil then
    return nil, trouble
  end
  for _, row in ipairs(rows) do
    local key = row:text(1) .. "\n" .. row:text(2)
    if into[key] == nil then into[key] = row:text(3) end
  end
  return true
end

return symbols
