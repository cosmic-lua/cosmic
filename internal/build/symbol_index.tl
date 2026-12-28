--- In-memory index of `docs` rows that `cosmic fix` ([`internal.build.links`]) and the build's index of links
--- ([`internal.build.link_index`]) use to resolve a name in full with a table lookup instead of scanning every row.
--- For a name with a `.`, resolution follows [`cosmic.doc.exact`]: a symbol as declared or by its last few names, a
--- module's own row, a module's first row if it has none of its own, or a member of a type an alias stands for
--- ([`Sqlite.Handle.exec`]). For a module's member written in full, it follows `member_of` in [`cosmic.doc`]
--- ([`cosmic.fs.read`], [`cosmic.flags.help`]). A name alone never comes here. It names a declaration in its own file
--- ([`internal.build.link_resolve`]).

local type Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local alias_members = require("internal.cosmic.alias_members")
local doc_symbols = require("internal.cosmic.symbols")
local type link_resolve = require("internal.build.link_resolve")

local record symbol_index
  --- One row of `docs` ([`internal.build.schema`]), from the database `database`
  --- (an index into the caller's) at its row `id`.
  record Row is alias_members.Declared
    mut module: string
    mut symbol: string
    mut source_symbol: string
    kind: string
    signature: string
    exported: boolean
    file: string
    --- For a member reached through an alias or an inheriting record, the file that declares the alias or inheriting
    --- record (while `file` is the member's own file); otherwise nil.
    alias_file?: string
    --- True if a name may resolve to this row (`cosmic docs` shows it from the database that owns its module). A row
    --- not shown can still be a type an alias stands for, because [`cosmic.doc`] reads every row.
    shown: boolean
    database: integer
    id: integer
  end

  --- The rows, keyed by each way they are found. For shown rows only:
  --- - `exact`: by symbol, source symbol and a module's own name.
  --- - `named`: by symbol and each of its last few names.
  --- - `members`: by module and dotted name.
  --- - `first`: each module's first row.
  --- - `values`: the record each module's value is typed as when its own row says so
  ---   ([`alias_members.value_record`]).
  ---
  --- For every row:
  --- - `types`: a record, interface, enum or `type X = Y`, by module and source symbol.
  --- - `exported`: an exported type, by module and symbol.
  --- - `under`: a member or nested type, by module and the source symbol it is declared under.
  --- - `bound`: the module each module binds each name to, by module and name.
  ---
  --- `kept` holds, by module and source symbol, each `local` declaration its module never hands out.
  record Index
    modules: mut {string: boolean}
    exact: mut {string: mut {Row}}
    named: mut {string: mut {Row}}
    members: mut {string: mut {Row}}
    first: mut {string: Row}
    values: mut {string: string}
    types: mut {string: Row}
    exported: mut {string: Row}
    under: mut {string: mut {Row}}
    bound: mut {string: string}
    kept: mut {string: boolean}
    --- Adds the rows a name is looked up in just before the lookup.
    source: Source
    --- The error from `source` once a read fails. After that, results from the index are not valid.
    mut trouble?: string
  end

  --- Adds a module's rows to an index on demand, all of them on the first request and none after, or returns an error
  --- message if reading fails.
  record Source
    module: function(index: symbol_index.Index, module: string): string?
    --- Adds the rows of each module that holds a shown row whose symbol or source symbol is `query`, or whose symbol
    --- ends in `query` after a `.` or a `:`, with its own `:` read as `.` too.
    named: function(index: symbol_index.Index, query: string): string?
  end

  --- Lookup callbacks that a [`link_resolve.Context`] uses to resolve a name in full and to find a module's members
  --- by name.
  record Asked
    symbols: function(query: string): {link_resolve.Symbol}?, string
    member: function(module: string, name: string): {link_resolve.Symbol}?, string
  end

  --- One database an index reads.
  record Held
    db: Sqlite.Handle
    --- The schema prefix in `db`: `""` for the main database, or an attached database's name followed by `.`.
    qualifier: string
    --- True if only rows shown to a project resolve a name ([`doc_symbols.shown_docs`]).
    public: boolean
  end
end

--- Loads every row of `module` into `index`.
local function need(index: symbol_index.Index, module: string)
  index.trouble = index.source.module(index, module) or index.trouble
end

--- Adds `row` to the list `map` keeps under `key`.
local function put(map: mut {string: mut {symbol_index.Row}}, key: string, row: symbol_index.Row)
  local list = map[key]
  if list == nil then
    map[key] = { row }
  else
    list[#list + 1] = row
  end
end

--- Returns true if `a` was read before `b`, ordered by database and then by row.
local function before(a: symbol_index.Row, b: symbol_index.Row): boolean
  if a.database ~= b.database then return a.database < b.database end
  return a.id < b.id
end

--- Keeps `row` under `key` in `map` unless a row read before it is there.
local function keep_first(map: mut {string: symbol_index.Row}, key: string, row: symbol_index.Row)
  local held = map[key]
  if held == nil or before(row, held) then map[key] = row end
end

--- Adds a row of `docs` to `index` (`symbol` `""` for the module's own
--- row). The first row shown of a module is its `first`.
local function add(index: symbol_index.Index, row: symbol_index.Row)
  local module, symbol, source = row.module, row.symbol, row.source_symbol
  if row.kind == "record" or row.kind == "interface" or row.kind == "enum" or
      row.signature:match("^type .* = ") ~= nil then
    keep_first(index.types, module .. "\n" .. source, row)
    -- The module's record hands out its own `Item` (`items.Item`), not a type `Item` its file declares beside it.
    local key = module .. "\n" .. symbol
    local held = index.exported[key]
    if row.exported and held ~= nil and held.database == row.database and
        (held.source_symbol == held.symbol) ~= (source == symbol) then
      if source ~= symbol then index.exported[key] = row end
    elseif row.exported then
      keep_first(index.exported, key, row)
    end
  end
  local parent, last = source:match("^(.*)[.:]([^.:]*)$")
  if parent ~= nil and last ~= nil and (row.kind == "metamethod" or (last:sub(1, 1) ~= "_" and
      (row.kind == "field" or row.kind == "value" or row.kind == "method" or alias_members.is_type(row)))) then
    put(index.under, module .. "\n" .. parent, row)
  end
  if not row.shown then
    return
  end
  if not row.exported and row.signature:sub(1, 6) == "local " then
    index.kept[module .. "\n" .. source] = true
  end
  index.modules[module] = true
  if index.first[module] == nil then index.first[module] = row end
  if symbol == "" and row.kind == "module" and index.values[module] == nil then
    local value = alias_members.value_record(row.signature)
    if value ~= nil then index.values[module] = value end
  end
  put(index.exact, symbol, row)
  if source ~= symbol then put(index.exact, source, row) end
  if symbol == "" then
    put(index.exact, module, row)
    return
  end
  put(index.named, symbol, row)
  for at in symbol:gmatch("()[.:]") do
    put(index.named, symbol:sub(at + 1), row)
  end
  local dotted = symbol:gsub(":", ".")
  local dotted_source = source:gsub(":", ".")
  put(index.members, module .. "\n" .. dotted, row)
  if dotted_source ~= dotted then put(index.members, module .. "\n" .. dotted_source, row) end
end

--- Returns the rows of `lists` in order, keeping each module and symbol once.
local function once_each(lists: {{symbol_index.Row}}): mut {symbol_index.Row}
  local out: mut {symbol_index.Row} = {}
  local seen: mut {string: boolean} = {}
  for _, list in ipairs(lists) do
    for _, row in ipairs(list) do
      local full = row.module .. "\n" .. row.symbol
      if seen[full] ~= true then
        seen[full] = true
        out[#out + 1] = row
      end
    end
  end
  return out
end

--- Returns true if `row` is a declaration its module never hands out, or is declared under one. A method of an
--- exported class is neither, even though its row is not marked exported.
local function private(index: symbol_index.Index, row: symbol_index.Row): boolean
  if row.exported then return false end
  local source = row.source_symbol
  if index.kept[row.module .. "\n" .. source] == true then return true end
  for at in source:gmatch("()[.:]") do
    if index.kept[row.module .. "\n" .. source:sub(1, at - 1)] == true then return true end
  end
  return false
end

--- Returns `rows` as link symbols, one per declaration. Rows in a module with the same source symbol collapse into
--- one, with the exported row standing for the rest. A function declared as a field on the module's record and
--- defined in its file (`function RunDb.years`) has both an exported row (`years`) and a definition row
--- (`RunDb.years`). A function on a record the module does not export also has both a field row and a definition row
--- ([`cosmic.sqlite.Stored.text`]). Either pair would otherwise produce two results for one declaration.
local function symbols(index: symbol_index.Index, rows: {symbol_index.Row}): {link_resolve.Symbol}
  local chosen: mut {string: symbol_index.Row} = {}
  for _, row in ipairs(rows) do
    local key = row.module .. "\n" .. row.source_symbol
    local held = chosen[key]
    if held == nil or (row.exported and not held.exported) then chosen[key] = row end
  end
  local out: mut {link_resolve.Symbol} = {}
  local said: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local key = row.module .. "\n" .. row.source_symbol
    -- A module's own row has no source symbol, and stands for itself.
    local taken = if row.source_symbol ~= "" then chosen[key] or row else row end
    if row.source_symbol == "" or said[key] ~= true then
      said[key] = true
      out[#out + 1] = { module = taken.module, symbol = taken.symbol, file = taken.file, kind = taken.kind,
        source = taken.source_symbol, private = private(index, taken),
        alias_file = taken.alias_file }
    end
  end
  return out
end

--- Returns the members and types declared directly under `target`, excluding any named `_...` that is not a
--- metamethod, as [`cosmic.doc`] reads them. Returns those from the first database that declares any, in its order.
local function members_under(index: symbol_index.Index, target: symbol_index.Row): {symbol_index.Row}
  need(index, target.module)
  local rows = index.under[target.module .. "\n" .. target.source_symbol] or {}
  local first: integer? = nil
  for _, row in ipairs(rows) do
    if first == nil or row.database < first then first = row.database end
  end
  local out: mut {symbol_index.Row} = {}
  for _, row in ipairs(rows) do
    if row.database == first then out[#out + 1] = row end
  end
  table.sort(out, before)
  return out
end

--- Returns `index`'s rows as a source that [`internal.cosmic.alias_members`] follows declarations through.
local function source_of(index: symbol_index.Index): alias_members.Source<symbol_index.Row>
  return {
    declared = function(module: string, name: string): (symbol_index.Row | false) | (nil, Failure)
      need(index, module)
      local held = index.types[module .. "\n" .. name]
      if held == nil then return false end
      return held
    end,
    exported = function(module: string, name: string): (symbol_index.Row | false) | (nil, Failure)
      need(index, module)
      local held = index.exported[module .. "\n" .. name]
      if held == nil then return false end
      return held
    end,
    bound = function(module: string, name: string): (string | false) | (nil, Failure)
      local held = index.bound[module .. "\n" .. name]
      if held == nil then return false end
      return held
    end,
    under = function(target: symbol_index.Row): ({symbol_index.Row}) | (nil, Failure)
      return members_under(index, target)
    end,
    as_member = function(owner: symbol_index.Row, member: symbol_index.Row,
                         name: string, alias?: string): symbol_index.Row
      return { module = owner.module, symbol = owner.symbol .. "." .. name,
        source_symbol = owner.source_symbol .. "." .. name, kind = if alias ~= nil then "field" else member.kind end,
        signature = alias or member.signature, exported = not private(index, owner), file = member.file,
        alias_file = owner.alias_file or owner.file, shown = true,
        database = member.database, id = member.id }
    end,
  }
end

--- Returns the members named `name` of the types `owners` stand for.
local function through(index: symbol_index.Index, owners: {symbol_index.Row},
                       name: string): {symbol_index.Row}
  -- A failed read is recorded in `index.trouble`; no result is nil.
  local found, _ = alias_members.named(source_of(index), owners, name)
  return once_each({ found or {} })
end

--- Returns the rows of `module` named `name` (with a method's `:` read as `.`), matching `member_of` in
--- [`cosmic.doc`]. If none exist, returns the exported member `name` of the record that `module`'s value is typed as
--- (`Module.order` for a module that returns `local module: Module`). Otherwise, returns the member of a type an
--- alias of `module` stands for ([`Handle.close`] of [`cosmic.sqlite`]).
local function members_of(index: symbol_index.Index, module: string,
                          name: string): {symbol_index.Row}
  local dotted = name:gsub(":", ".")
  need(index, module)
  local found = once_each({ index.members[module .. "\n" .. dotted] or {} })
  local record = index.values[module]
  if #found == 0 and record ~= nil then
    for _, row in ipairs(index.members[module .. "\n" .. record .. "." .. dotted] or {}) do
      if row.exported and (row.source_symbol:gsub(":", ".")) == record .. "." .. dotted then
        found[#found + 1] = row
      end
    end
    found = once_each({ found })
  end
  local prefix, last = dotted:match("^(.+)%.([%w_]+)$")
  if #found > 0 or prefix == nil or last == nil then
    return found
  end
  return through(index, members_of(index, module, prefix), last)
end

--- Returns the members of `module` named `name` (with a method's `:` read as `.`), as [`members_of`] finds them.
function symbol_index.member(index: symbol_index.Index, module: string,
                             name: string): {link_resolve.Symbol}
  return symbols(index, members_of(index, module, name))
end

--- Returns the rows that `query` names as declared or by its last few names, or a module's own row, as `named` in
--- [`cosmic.doc`] finds them.
local function named_rows(index: symbol_index.Index, query: string): mut {{symbol_index.Row}}
  if index.modules[query] == true then need(index, query) end
  index.trouble = index.source.named(index, query) or index.trouble
  --- Returns the rows of `list` in the order an index of every row holds them, not the order in which their modules
  --- were requested.
  local function in_order(list: {symbol_index.Row}?): {symbol_index.Row}
    local out: mut {symbol_index.Row} = {}
    for _, row in ipairs(list or {}) do
      out[#out + 1] = row
    end
    table.sort(out, function(a: symbol_index.Row, b: symbol_index.Row): boolean
      if a.database ~= b.database then return a.database < b.database end
      if a.module ~= b.module then return a.module < b.module end
      if a.exported ~= b.exported then return a.exported end
      return a.id < b.id
    end)
    return out
  end
  return { in_order(index.exact[query]), in_order(index.named[query]), in_order(index.named[(query:gsub(":", "."))]) }
end

--- Returns the symbols named by `query` (a name with a `.` or a `:`). Private symbols are included and marked
--- private, because only their own file links them by their last names ([`internal.build.link_resolve`]).
function symbol_index.named(index: symbol_index.Index, query: string): {link_resolve.Symbol}
  local lists = named_rows(index, query)
  local first = index.first[query]
  if #once_each(lists) == 0 and index.modules[query] == true and first ~= nil then
    lists[#lists + 1] = { first }
  end
  local modules: mut {string} = {}
  local at = 1
  while true do
    local dot = query:find(".", at, true)
    if dot == nil then break end
    local module = query:sub(1, dot - 1)
    if index.modules[module] == true then
      need(index, module)
      modules[#modules + 1] = module
      table.insert(lists, index.members[module .. "\n" .. (query:sub(dot + 1):gsub(":", "."))] or {})
    end
    at = dot + 1
  end
  for _, row in ipairs(once_each(lists)) do
    if not private(index, row) then return symbols(index, once_each(lists)) end
  end
  -- When nothing is declared by `query` (or only a private declaration), look up a member of a type an alias stands
  -- for, spelled from the alias ([`Sqlite.Handle.close`]) or from its module ([`cosmic.sqlite.Handle.close`]).
  local prefix, name = query:match("^([%w_]+%.[%w_%.]+)%.([%w_]+)$")
  if prefix ~= nil and name ~= nil then
    table.insert(lists, through(index, once_each(named_rows(index, prefix)), name))
  end
  for _, module in ipairs(modules) do
    table.insert(lists, members_of(index, module, query:sub(#module + 2)))
  end
  return symbols(index, once_each(lists))
end

--- Returns an index of the `docs` tables in `databases`. Each module's rows are read when a name asks for them and
--- taken from the first database that holds the module, matching how `cosmic docs` owns modules
--- ([`doc_symbols.owned_modules`]). A database with no docs is skipped. Returns nil and an error message if a
--- database cannot be read.
function symbol_index.over(databases: {symbol_index.Held}): symbol_index.Index?, string
  local held: mut {symbol_index.Held} = {}
  -- The condition under which a row `d` of each database is shown.
  local shown: mut {string} = {}
  local owners: mut {string: integer} = {}
  for _, from in ipairs(databases) do
    local tables, trouble = from.db:rows(
      "SELECT 1 FROM " .. from.qualifier .. "sqlite_master WHERE type = 'table' AND name = 'docs'")
    if tables == nil then return nil, tostring(trouble) end
    if #tables > 0 then
      held[#held + 1] = from
      local condition = doc_symbols.shown_in(from.db, "d", from.public)
      shown[#shown + 1] = condition
      local modules, modules_trouble = from.db:rows(doc_symbols.owned_modules(from.qualifier))
      if modules == nil then return nil, tostring(modules_trouble) end
      for _, row in ipairs(modules) do
        if owners[row:text(1)] == nil then owners[row:text(1)] = #held end
      end
    end
  end
  -- A module's exported rows come first: the first row shown stands for a module with no row of its own. Every row of
  -- a database is read because [`cosmic.doc`] reads a type an alias stands for in any database. Only shown rows from
  -- the database that owns the module resolve a name.
  local loaded: mut {string: boolean} = {}
  local function module(into: symbol_index.Index, name: string): string?
    if loaded[name] == true then return nil end
    loaded[name] = true
    for place, from in ipairs(held) do
      local rows, trouble = from.db:rows(
        "SELECT d.symbol, d.source_symbol, d.file, d.kind, d.signature, d.exported, d.id, " ..
          assert(shown[place]) .. " FROM " .. from.qualifier .. "docs d WHERE d.module = ?1 ORDER BY d.exported DESC, d.id", { { text = name } })
      if rows == nil then return tostring(trouble) end
      for _, row in ipairs(rows) do
        add(into, { module = name, symbol = row:text(1), source_symbol = row:text(2),
          file = row:text(3), kind = row:text(4), signature = row:text(5), exported = row:integer(6) == 1,
          shown = row:as_text(8) == "1" and owners[name] == place, database = place, id = row:integer(7) })
      end
    end
    return nil
  end
  local asked: mut {string: boolean} = {}
  local function named(into: symbol_index.Index, query: string): string?
    if asked[query] == true then return nil end
    asked[query] = true
    local dotted = query:gsub(":", ".")
    for _, from in ipairs(held) do
      -- By the last name first, which has an index ([`internal.build.schema`]).
      local rows, trouble = from.db:rows(
        "SELECT module FROM " .. from.qualifier .. "docs WHERE " .. doc_symbols.last_name("symbol") .. " = ?1 AND " ..
          "substr('.' || replace(symbol, ':', '.'), -length(?2) - 1) = '.' || ?2 " ..
          "UNION SELECT module FROM " .. from.qualifier .. "docs WHERE source_symbol = ?3",
        { { text = dotted:match("[^.]*$") or dotted }, { text = dotted }, { text = query } })
      if rows == nil then return tostring(trouble) end
      for _, row in ipairs(rows) do
        local unread = module(into, row:text(1))
        if unread ~= nil then return unread end
      end
    end
    return nil
  end
  local index: symbol_index.Index = { modules = {}, exact = {}, named = {}, members = {}, first = {}, values = {}, types = {},
    exported = {}, under = {}, bound = {}, kept = {}, source = { module = module, named = named } }
  for name in pairs(owners) do
    index.modules[name] = true
  end
  for _, from in ipairs(held) do
    -- The first database that binds a name settles it, matching how [`cosmic.doc`] reads bindings.
    local bound, bound_trouble = doc_symbols.add_bound(index.bound, from.db, from.qualifier)
    if not bound then return nil, tostring(bound_trouble) end
  end
  return index, ""
end

--- Returns a [`link_resolve.Context`]'s `symbols` and `member` lookups backed by the index from `open`, which is
--- called when the first name is asked for. Either lookup returns nil and an error message if `open` fails or a row
--- cannot be read.
function symbol_index.asked(open: function(): symbol_index.Index?, string): symbol_index.Asked
  -- The opened index, or the error if opening failed; both are nil until first lookup.
  local ready: symbol_index.Index? = nil
  local failure: string? = nil
  local function index_of(): symbol_index.Index?, string
    if ready == nil and failure == nil then
      local opened, why = open()
      if opened == nil then failure = why end
      ready = opened
    end
    if ready == nil then return nil, failure or "" end
    return ready, ""
  end
  local function named(query: string): {link_resolve.Symbol}?, string
    local index, why = index_of()
    if index == nil then return nil, why end
    local found = symbol_index.named(index, query)
    local trouble = index.trouble
    if trouble ~= nil then return nil, trouble end
    return found, ""
  end
  local function member(module: string, name: string): {link_resolve.Symbol}?, string
    local index, why = index_of()
    if index == nil then return nil, why end
    local found = symbol_index.member(index, module, name)
    local trouble = index.trouble
    if trouble ~= nil then return nil, trouble end
    return found, ""
  end
  return { symbols = named, member = member }
end

return symbol_index
