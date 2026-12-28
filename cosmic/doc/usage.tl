--- Counts and reads uses and links from a view's databases for [`cosmic.doc`]. Call [`cosmic.doc`] instead; this
--- module is separate only to keep [`cosmic.doc`] smaller.

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local String = require("cosmic.string")
local alias_members = require("internal.cosmic.alias_members")
local link_text = require("internal.cosmic.link_text")
local symbols = require("internal.cosmic.symbols")
local Types = require("cosmic.doc.types")
local Examples = require("cosmic.doc.examples")
local Search = require("cosmic.doc.search")
local type Command = Types.Command
local type View = Types.View
local type Entry = Types.Entry
local type Use = Types.Use
local type Unused = Types.Unused
local entries_of = Examples.entries_of
local fts_query = Search.fts_query
local has_docs = Search.has_docs
local has_links = Search.has_links
local text = Examples.text

local record Usage
  type Command = Command
  type Entry = Entry
  type Use = Use
  type Unused = Unused
  type View = View
end

--- Returns whether `db` holds `catalog` and its index. A database without checker codes lacks them.
local function has_catalog(db: Sqlite.Handle): (boolean) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT count(*) FROM sqlite_schema WHERE type = 'table' AND name IN ('catalog', 'catalog_fts')")
  if rows == nil then return nil, trouble end
  local held = false
  for _, row in ipairs(rows) do
    held = row:integer(1) == 2
  end
  return held
end

--- Returns entries for the catalog rows of kind `code` ([`internal.build.error_catalog`]) that `where` selects, from
--- the first database that holds any. Each row's text gives the rule behind a checker code, its reason and its fix. A
--- program's own view ([`Doc.program`]) returns none, whether built or run from source, because it documents the
--- program rather than the checker.
local function coded_entries(view: View, join: string, where: string, binds: {Sqlite.Value},
                             limit: integer): (mut {Entry}) | (nil, Failure)
  if view.program ~= nil then
    return {}
  end
  for _, db in ipairs(view.databases) do
    local held, held_trouble = has_catalog(db)
    if held == nil then
      return nil, held_trouble
    end
    if held then
      local rows, trouble = db:rows(
        "SELECT c.module, ifnull(c.symbol, ''), ifnull(c.symbol, ''), 1, 'code', '', ifnull(c.text, ''), c.file, " ..
          "c.line, 0, 0 FROM catalog c " .. join ..
          " WHERE c.kind = 'code' AND " .. where .. " ORDER BY c.id LIMIT " .. tostring(limit),
        binds)
      if rows == nil then
        return nil, trouble
      end
      if #rows > 0 then
        return entries_of(rows)
      end
    end
  end
  return {}
end

--- Returns the catalog row for the code that `query` names exactly (such as `not_assignable`).
function Usage.coded(view: View, query: string): ({Entry}) | (nil, Failure)
  if query:match("^%l[%l%d_]*$") == nil then
    return {}
  end
  return coded_entries(view, "", "c.symbol = ?1", { text(query) }, 1)
end

--- Returns the catalog rows of codes whose rule, reason or fix contains every word of `query`, best match first.
function Usage.coded_words(view: View, query: string): (mut {Entry}) | (nil, Failure)
  local fts = fts_query(query)
  if fts == "" then
    return {}
  end
  return coded_entries(view, "JOIN catalog_fts ON catalog_fts.rowid = c.id", "catalog_fts MATCH ?1", { text(fts) }, 10)
end

--- Returns the places that refer to `query` under [`symbols.used_where`], uses first and then links. A module name
--- matches each `require` of it (a use whose `symbol` is "") and each link to it. A bare lowercase name matches any
--- module whose last segment is that name (`fs` for [`cosmic.fs`]). A link also matches a file path from the root,
--- alone or with `#` and a heading anchor (`doc/writing.md#every-example-runs`). A path alone matches links to its
--- headings too. A public source has no links to files in its own tree.
function Usage.uses_of(db: Sqlite.Handle, public: boolean, query: string): ({Use}) | (nil, Failure)
  local bare: Sqlite.Value = { integer = if query:match("^%l[%w_]*$") ~= nil then 1 else 0 end }
  local rows, trouble = db:rows(
    "SELECT module, symbol, from_module, from_file, line FROM uses u WHERE (" ..
      symbols.used_where("u") .. " OR (u.symbol = '' AND u.module = ?1) OR (?2 = 1 AND " ..
      symbols.module_ending_where("u") .. ")) AND " ..
      symbols.public_only("module", public) .. " AND " ..
      symbols.public_callers("from_module", public) ..
      " ORDER BY module, symbol, from_file, line", { text(query), bare })
  if rows == nil then
    return nil, trouble
  end
  local out: mut {Use} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { module = row:text(1), symbol = row:text(2), from_module = row:text(3),
      from_file = row:text(4), line = row:integer(5),
      link = false, path = "", anchor = "" }
  end
  local linked, linked_trouble = has_links(db)
  if linked == nil then
    return nil, linked_trouble
  end
  if not linked then
    return out
  end
  local path = query:gsub("^%./", ""):gsub("/$", "")
  local anchor: string? = nil
  local before, after = path:match("^([^#]*)#(.+)$")
  if before ~= nil and after ~= nil then
    path, anchor = before, after:lower()
  end
  local link_rows, link_trouble = db:rows(
    "SELECT module, symbol, from_module, from_file, line, path, anchor FROM links l WHERE " ..
      "((kind = 'symbol' AND (" .. symbols.used_where("l") .. " OR (l.symbol = '' AND " ..
      "l.module = ?1) OR (?5 = 1 AND " .. symbols.module_ending_where("l") .. ")) AND " ..
      symbols.public_only("l.module", public) .. ") OR " ..
      "(kind <> 'symbol' AND ?4 = 0 AND l.path = ?2 AND (?3 = '' OR lower(l.anchor) = ?3))) AND " ..
      symbols.public_callers("l.from_module", public) ..
      " ORDER BY module, symbol, path, anchor, from_file, line, column",
    { text(query), text(path), text(anchor or ""),
      { integer = if public then 1 else 0 end }, bare })
  if link_rows == nil then
    return nil, link_trouble
  end
  for _, row in ipairs(link_rows) do
    out[#out + 1] = { module = row:text(1), symbol = row:text(2), from_module = row:text(3),
      from_file = row:text(4), line = row:integer(5),
      link = true, path = row:text(6), anchor = row:text(7) }
  end
  return out
end

--- A function used by no code outside its file, paired with its name in `uses` and `docs` (`format`).
--- [`Unused.symbol`] holds the name its module declares (`Money.format`).
local record Candidate
  name: string
  unused: Unused
end

--- Returns the exported functions in `db`'s own modules that no code outside their file uses. A use by a test module
--- (its name ends in `_test`) does not count, and neither does a link. Excludes:
--- - functions of test modules
--- - public sources, whose callers live elsewhere
--- - `main`, which the launcher calls
--- - functions whose doc has an `@entry <who calls it>` line (called from outside the tree's typed code, such as by
---   name from an agent's snippet, from code the build emits or from Lua that loads it)
local function unused_of(db: Sqlite.Handle, public: boolean): ({Candidate}) | (nil, Failure)
  if public then return {} end
  local rows, trouble = db:rows(
    "SELECT d.module, d.source_symbol, d.file, d.line, " ..
      "EXISTS (SELECT 1 FROM uses u WHERE u.module = d.module AND u.symbol = d.symbol AND u.from_file = d.file), " ..
      "EXISTS (SELECT 1 FROM uses u WHERE u.module = d.module AND u.symbol = d.symbol AND " ..
      "u.from_module GLOB '*_test'), d.symbol " ..
      "FROM docs d WHERE d.exported = 1 AND d.kind = 'function' AND d.symbol <> 'main' " ..
      "AND NOT " .. link_text.tagged_sql("d.text") .. " " ..
      "AND d.module NOT GLOB '*_test' AND NOT EXISTS (SELECT 1 FROM uses u WHERE u.module = d.module AND " ..
      "u.symbol = d.symbol AND u.from_file <> d.file AND u.from_module NOT GLOB '*_test') " ..
      "ORDER BY d.file, d.line", {})
  if rows == nil then
    return nil, trouble
  end
  local out: mut {Candidate} = {}
  for _, row in ipairs(rows) do
    out[#out + 1] = { name = row:text(7), unused = { module = row:text(1), symbol = row:text(2), file = row:text(3),
      line = row:integer(4), own_file = row:integer(5) == 1, tests = row:integer(6) == 1 } }
  end
  return out
end

--- Returns whether the database at `index` in `view` covers `module`. For a named module, this is the first database
--- that holds it. For "" (a link from a Markdown, C or Zig file, which has no module), this is the first non-public
--- database (the tree's own projection), because only a tree's own build indexes its files.
local function answers_for(view: View, index: integer, module: string): boolean
  if module == "" then
    for at = 1, #view.databases do
      if view.public[at] ~= true then return at == index end
    end
    return false
  end
  return view.owners[module] == index
end

--- Returns whether the database at `index` in `view` covers a link from `from_module` to `module`. It does if it
--- covers the caller ([`answers_for`]), or if it keeps the last good rows of `module`, which no other database links
--- to.
local function answers_for_link(view: View, index: integer, from_module: string, module: string): boolean
  local kept = view.kept
  return answers_for(view, index, from_module) or
    (kept ~= nil and kept[index] == true and module ~= "" and view.owners[module] == index)
end

--- Runs `look` across `databases` in order, with a module found in an earlier database hiding it in every later one.
--- `linked_module` returns the module an item links to, or "" if the item is not a link.
function Usage.across<T>(view: View,
                         look: function(Sqlite.Handle, boolean): ({T}) | (nil, Failure),
                         module_of: function(T): string,
                         linked_module?: function(T): string): (mut {T}) | (nil, Failure)
  local out: mut {T} = {}
  for index, db in ipairs(view.databases) do
    local documented, documented_trouble = has_docs(db)
    if documented == nil then
      return nil, documented_trouble
    end
    if documented then
      local found, trouble = look(db, view.public[index] == true)
      if found == nil then
        return nil, trouble
      end
      for _, item in ipairs(found) do
        local linked = if linked_module ~= nil then linked_module(item) else "" end
        if answers_for_link(view, index, module_of(item), linked) then
          out[#out + 1] = item
        end
      end
    end
  end
  return out
end

function Usage.entry_module(entry: Entry): string
  return entry.module
end

function Usage.calling_module(use: Use): string
  return use.from_module
end

--- Returns the module `use` links to, or "" if `use` is not a link.
function Usage.linked_module(use: Use): string
  return if use.link then use.module else "" end
end

--- Returns the functions [`unused_of`] finds in each database of `view`, minus those used by a module in another
--- database (a module missing from the build whose last good rows are kept in [`View.kept`]).
function Usage.unused_across(view: View): ({Unused}) | (nil, Failure)
  local found, trouble = Usage.across(view, unused_of, function(c: Candidate): string
    return c.unused.module
  end)
  if found == nil then return nil, trouble end
  -- Keyed by module and function name: whether a non-test module uses it.
  local used: mut {string: boolean} = {}
  for index, db in ipairs(view.databases) do
    if view.kept ~= nil and view.kept[index] == true then
      local rows, rows_trouble = db:rows("SELECT DISTINCT module, symbol, from_module FROM uses WHERE module <> from_module")
      if rows == nil then return nil, rows_trouble end
      for _, row in ipairs(rows) do
        local from = row:text(3)
        if view.owners[from] == index then
          local key = row:text(1) .. "\n" .. row:text(2)
          used[key] = used[key] == true or from:sub(-5) ~= "_test"
        end
      end
    end
  end
  local out: mut {Unused} = {}
  for _, candidate in ipairs(found) do
    local one = candidate.unused
    local by = used[one.module .. "\n" .. candidate.name]
    if by ~= true then
      out[#out + 1] = { module = one.module, symbol = one.symbol, file = one.file, line = one.line,
        own_file = one.own_file, tests = one.tests or by == false }
    end
  end
  return out
end

--- Returns the database for `owner`. An owner is an index into the databases [`Doc.view`] listed, so it always
--- resolves to one.
function Usage.database_of(view: View, owner: integer): Sqlite.Handle
  return (assert(view.databases[owner], "an owner is the index of one of the view's databases"))
end
local database_of = Usage.database_of

--- Returns whether the database that owns `module` records it as public ([`symbols.public_modules`]). These are the
--- modules a public source covers. A database that cannot say records none.
function Usage.is_public(view: View, module: string): boolean
  local owner = view.owners[module]
  if owner == nil then
    return false
  end
  local recorded = view.public_modules[owner]
  if recorded == nil then
    local read, _ = symbols.public_modules(database_of(view, owner))
    recorded = read or {}
    view.public_modules[owner] = recorded
  end
  return recorded[module] == true
end
local is_public = Usage.is_public

--- Returns whether `module` is a public standard library module. It must be in the `cosmic.*` namespace, which no
--- project may define, and recorded as public by its owning database. A project's own public modules are not the
--- library's.
function Usage.is_library(view: View, module: string): boolean
  return symbols.is_library_module(module) and is_public(view, module)
end

--- Returns the record that `module`'s value is typed as, read from its own row ([`alias_members.value_record`]). This
--- applies when the module returns a name other than that record (`local module: Module`). Returns false when the
--- module returns its record by name or has no row of its own.
function Usage.value_record(db: Sqlite.Handle, module: string): (string | false) | (nil, Failure)
  local rows, trouble = db:rows(
    "SELECT signature FROM docs WHERE module = ?1 AND symbol = '' AND kind = 'module' " ..
      "ORDER BY id LIMIT 1", { text(module) })
  if rows == nil then
    return nil, trouble
  end
  if #rows == 0 then
    return false
  end
  local record = alias_members.value_record(rows[1]:text(1))
  if record == nil then return false end
  return record
end
local value_record = Usage.value_record

--- Returns the name `entry` is recorded under when that differs from its symbol. For example, cmd.cosmic.cli's
--- `Module.order` is recorded as `order`, because it is a member of the record the module's value is typed as.
--- Returns false when the two match, or nil and a failure when the owning database cannot be read.
function Usage.used_as(view: View, entry: Entry): (string | false) | (nil, Failure)
  local owner = view.owners[entry.module]
  if owner == nil or entry.symbol == "" then
    return false
  end
  local cached = view.value_records[entry.module]
  if cached == nil then
    local record, trouble = value_record(database_of(view, owner), entry.module)
    if record == nil then
      return nil, trouble
    end
    cached = if record ~= false then record else "" end
    view.value_records[entry.module] = cached
  end
  local prefix = cached .. "."
  if cached ~= "" and String.starts_with(entry.source_symbol, prefix) then
    return (entry.source_symbol:sub(#prefix + 1):gsub(":", "."))
  end
  return false
end
local used_as = Usage.used_as

local function use_key(module: string, symbol: string): string
  return module .. "\n" .. symbol
end

--- Counts how many places refer to `module`/`symbol` across `view.databases`. A use counts only when that database
--- owns the calling module (see `across`). In a public source, both ends must also be public modules, and the caller
--- must not be a `cosmic` verb's help page (as [`symbols.public_callers`] leaves them out). Each pair is computed
--- once and cached on `view`, because both a module listing and symbol rendering can request it in one command.
local function count_uses(view: View, module: string,
                          symbol: string): (integer) | (nil, Failure)
  local key = use_key(module, symbol)
  local cached = view.use_counts[key]
  if cached ~= nil then
    return cached
  end
  local seen: mut {string: boolean} = {}
  local total = 0
  for index, db in ipairs(view.databases) do
    local documented, documented_trouble = has_docs(db)
    if documented == nil then
      return nil, documented_trouble
    end
    if documented then
      local rows, trouble = db:rows(
        "SELECT from_module, from_file, line FROM uses " ..
          "WHERE module = ?1 AND symbol = ?2",
        { text(module), text(symbol) })
      if rows == nil then
        return nil, trouble
      end
      for _, row in ipairs(rows) do
        local from_module = row:text(1)
        local counted = view.public[index] ~= true or
          (is_public(view, module) and is_public(view, from_module) and not symbols.is_tool_page(from_module))
        if counted and view.owners[from_module] == index then
          local position = module .. "\n" .. symbol .. "\n" .. from_module ..
            "\n" .. row:text(2) .. "\n" .. tostring(row:integer(3))
          if seen[position] ~= true then
            seen[position] = true
            total = total + 1
          end
        end
      end
    end
  end
  view.use_counts[key] = total
  return total
end

--- Counts how many links name `module`/`symbol` across `view.databases`, using the same rules and `view` cache as
--- [`count_uses`].
local function count_links(view: View, module: string,
                           symbol: string): (integer) | (nil, Failure)
  local key = use_key(module, symbol)
  local cached = view.link_counts[key]
  if cached ~= nil then
    return cached
  end
  local seen: mut {string: boolean} = {}
  local total = 0
  for index, db in ipairs(view.databases) do
    local linked, linked_trouble = has_links(db)
    if linked == nil then
      return nil, linked_trouble
    end
    if linked then
      local rows, trouble = db:rows(
        "SELECT from_module, from_file, line FROM links " ..
          "WHERE kind = 'symbol' AND module = ?1 AND symbol = ?2",
        { text(module), text(symbol) })
      if rows == nil then
        return nil, trouble
      end
      for _, row in ipairs(rows) do
        local from_module = row:text(1)
        local counted = view.public[index] ~= true or
          (is_public(view, module) and is_public(view, from_module) and not symbols.is_tool_page(from_module))
        -- One place per line, as [`Doc.uses`] lists them.
        local position = row:text(2) .. "\n" .. tostring(row:integer(3))
        if counted and answers_for_link(view, index, from_module, module) and seen[position] ~= true then
          seen[position] = true
          total = total + 1
        end
      end
    end
  end
  view.link_counts[key] = total
  return total
end

function Usage.effective_counts(view: View, entries: {Entry}): (true) | (nil, Failure)
  for _, entry in ipairs(entries) do
    if view.program ~= nil then
      -- A program's user has no `uses` to follow a count with, so its pages give none.
      entry.uses, entry.links = 0, 0
    end
  end
  if view.program ~= nil then
    return true
  end
  for _, entry in ipairs(entries) do
    local used, used_trouble = used_as(view, entry)
    if used == nil then
      return nil, used_trouble
    end
    local uses, trouble = count_uses(view, entry.module, if used ~= false then used else entry.symbol end)
    if uses == nil then
      return nil, trouble
    end
    entry.uses = uses
    local linked, link_trouble = count_links(view, entry.module, entry.symbol)
    if linked == nil then
      return nil, link_trouble
    end
    entry.links = linked
  end
  return true
end

--- Returns the command a reader runs for `view`'s documentation: `cosmic docs` for the tool, or the program's own.
function Usage.docs_command(view: View): string
  return (view.program or "cosmic") .. " docs"
end

--- Returns the command in `view` that `entry` documents, or nil.
function Usage.command_of(view: View, entry: Entry): Command?
  for _, command in ipairs(view.commands) do
    if command.module == entry.module and command.symbol == entry.symbol then
      return command
    end
  end
  return nil
end

return Usage
