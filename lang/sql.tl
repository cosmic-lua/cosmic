--- Prepares SQL at check time against a schema ([`Sqlite.schema`] of [`cosmic.sqlite`]) for [`lang.check`] when it
--- inspects SQL sent to a handle opened with a schema.
---
--- The checker does not parse SQL. SQLite, which cosmic carries, prepares each statement in an in-memory database
--- holding the schema, so SQLite's own dialect applies. Only the schema's DDL runs, once per schema text, with
--- `ATTACH` refused. Preparing a statement only compiles it.

-- Uses the core binding instead of cosmic.sqlite: the checker is in the boot seed (internal/build/seed.txt), which
-- needs no more than this.
local sqlite = require("internal.cosmic.sqlite")

local record Sql
  --- What SQLite says of one statement prepared against a schema.
  record Read
    --- SQLite's refusal, in its own words ("no such column: nme"), or nil if the statement prepared.
    refused?: string
    --- How many values the statement binds: its highest `?N`.
    parameters: integer
    --- The result columns in order, or empty if the SQL was refused.
    columns: {Column}
  end

  --- The kind inferred from a column's declared type: "integer" for a type containing `INT`, "text" for `CHAR`,
  --- `CLOB` or `TEXT`, "number" for `REAL`, `FLOA` or `DOUB` (SQLite's type-affinity rules, in order), and "blob" for
  --- `BLOB` in a `STRICT` table. A column with no such type (`NUMERIC`, `ANY` or none), or an expression column, has
  --- no kind.
  enum Kind
    "integer"
    "text"
    "number"
    "blob"
  end

  --- One result column of a statement.
  record Column
    --- The table and column the result column reads, such as `notes.body`, or nil for an expression.
    origin?: string
    --- The column's declared type as written in the DDL, or nil for an expression or if no type is declared.
    declared?: string
    --- Nil for an expression. Also nil for every column of a compound select (`UNION`) or of SQL that reads a
    --- compound-select view, because later arms may give cells of any type.
    kind?: Kind
    --- True if its table is `STRICT`, so every cell has the declared type or NULL. A non-`STRICT` table may hold any
    --- cell in any column, such as text it cannot convert.
    strict: boolean
    --- True if the column's cells may be NULL as far as its table and the SQL say. That requires the table to declare
    --- the column neither `NOT NULL` nor a key, and the SQL to be one plain `SELECT` with no `WHERE`, `ON`, `USING`
    --- or `HAVING` that names it (which may exclude NULL rows). False if `kind` is nil.
    nullable: boolean
  end

  --- Handle methods that take SQL as their first argument, mapped to whether a values list follows.
  methods: {string: boolean}

  --- Row column read methods checked against the column's kind, each mapped to true.
  row_reads: {string: boolean}
end

Sql.methods = {
  run = true, rows = true, one = true, query = true, map = true, prepare = false,
}

--- A schema's database, or SQLite's refusal of its DDL, keyed by the DDL text.
local record Held
  handle?: sqlite.Handle
  refused?: string
end

local held_schemas: mut {string: Held} = {}
local held_count = 0

--- Maximum number of schema databases kept at once. A language server checks each version of a schema as it is typed,
--- and each version is new text.
local HELD_AT_MOST <const> = 32

--- Maximum DDL run time in nanoseconds and maximum byte length of any text or blob the DDL creates. DDL that runs
--- forever (such as a recursive `CREATE TABLE ... AS`) or fills memory stops at these limits.
local DDL_TIME_NS <const> = 1000000000
local VALUE_BYTES <const> = 1000000

--- Prepares `sql`, an internal query of this module, on `handle`. Returns nil if preparation fails.
local function own_query(handle: sqlite.Handle, sql: string): sqlite.Statement?
  local outcome = handle:prepare_result(sql, true)
  return if outcome is sqlite.PrepareResult then nil else outcome end
end

--- Runs each statement of `ddl` in a new in-memory database and returns the handle, or returns SQLite's refusal.
local function made(ddl: string): Held
  if ddl:find("\0", 1, true) ~= nil then return { refused = "a schema's DDL cannot hold a NUL" } end
  local opened = sqlite.open_result(":memory:", true, nil, nil, true)
  if opened.code ~= 0 then return { refused = opened.reason } end
  local handle = opened.handle
  -- The DDL comes from the file being checked and is untrusted, so it may not open any files.
  local _ = handle:limit("attached", 0)
  local _ = handle:limit("length", VALUE_BYTES)
  handle:time_limit(DDL_TIME_NS)
  local ran = handle:exec_result(ddl)
  if ran.code ~= 0 then
    local _, _ = handle:close()
    return { refused = if ran.timed_out == true then "the DDL ran past " .. tostring(DDL_TIME_NS // 1000000) ..
        " ms at check time" else ran.reason end }
  end
  local tables = own_query(handle, "SELECT count(*) FROM sqlite_schema WHERE type = 'table'")
  local has_tables = false
  if tables ~= nil then
    local stepped = tables:step_result(true)
    has_tables = stepped == "row" and tables:integer(0) > 0
    tables:finalize()
  end
  if not has_tables then
    local _, _ = handle:close()
    return { refused = "the DDL creates no table" }
  end
  handle:time_limit(nil)
  return { handle = handle }
end

--- Closes every schema's database, and forgets them.
local function forget_all()
  for _, held in pairs(held_schemas) do
    local handle = held.handle
    if handle ~= nil then local _, _ = handle:close() end
  end
  held_schemas, held_count = {}, 0
end

local function hold(ddl: string): Held
  local known = held_schemas[ddl]
  if known ~= nil then return known end
  if held_count >= HELD_AT_MOST then forget_all() end
  local found = made(ddl)
  held_schemas[ddl] = found
  held_count = held_count + 1
  return found
end

--- Returns SQLite's refusal of `ddl`, or nil if it runs.
function Sql.schema(ddl: string): string?
  return hold(ddl).refused
end

--- Returns true if `name` is a `STRICT` table in `handle`'s main database.
local function is_strict(handle: sqlite.Handle, name: string): boolean
  local statement = own_query(handle, "SELECT strict FROM pragma_table_list WHERE schema = 'main' AND name = ?1")
  if statement == nil then return false end
  local strict = false
  if statement:bind_all({ name }) == nil then
    local step = statement:step_result(true)
    strict = step == "row" and statement:integer(0) == 1
  end
  statement:finalize()
  return strict
end

--- Returns true if `column` in table `name` of `handle`'s main database may hold NULL: it is neither `NOT NULL`, part
--- of the primary key, nor generated. A non-`INTEGER` key in a non-`STRICT` table can hold NULL, but no program
--- intends that. No program declares the columns of a virtual table or of SQLite's own tables.
local function may_hold_null(handle: sqlite.Handle, name: string, column: string): boolean
  if name:sub(1, 7) == "sqlite_" then return false end
  local statement = own_query(handle, "SELECT \"notnull\" = 0 AND pk = 0 AND hidden = 0 AND EXISTS (SELECT 1 FROM pragma_table_list " ..
      "WHERE schema = 'main' AND name = ?1 AND type = 'table') FROM pragma_table_xinfo(?1, 'main') WHERE name = ?2")
  if statement == nil then return false end
  local may = false
  if statement:bind_all({ name, column }) == nil then
    local step = statement:step_result(true)
    may = step == "row" and statement:integer(0) == 1
  end
  statement:finalize()
  return may
end

--- Returns true if uppercase SQL `upper` is more than one plain `SELECT`: a second `SELECT` (a subquery or `WITH`), a
--- `NATURAL` join, or a `RETURNING` clause. Rows from these forms may exclude a NULL that the table holds in ways not
--- checked here.
local function beyond_plain(upper: string): boolean
  local _, selects = upper:gsub("%f[%w_]SELECT%f[^%w_]", "")
  return selects ~= 1 or upper:find("RETURNING", 1, true) ~= nil or upper:find("NATURAL", 1, true) ~= nil
end

--- Returns true if uppercase SQL `upper` names `name` after a keyword that may exclude rows (`WHERE`, `ON`, `USING`
--- or `HAVING`), which could leave no NULLs. It errs on the side of returning true: any occurrence after the first
--- such keyword counts, including in `ORDER BY` or inside a longer name.
local function filters_on(upper: string, name: string): boolean
  local from = #upper + 1
  for _, word in ipairs({ "WHERE", "ON", "USING", "HAVING" }) do
    from = math.min(from, upper:find("%f[%w_]" .. word .. "%f[^%w_]") or from)
  end
  return upper:find(name:upper(), from, true) ~= nil
end

local COMPOUND <const> = { "UNION", "INTERSECT", "EXCEPT" }

--- Returns true if uppercase SQL `upper` contains a compound-select keyword.
local function holds_compound(upper: string): boolean
  for _, word in ipairs(COMPOUND) do
    if upper:find("%f[%w_]" .. word .. "%f[^%w_]") ~= nil then return true end
  end
  return false
end

--- Returns whether uppercase SQL `upper` names a view of `handle`, and whether that view is a compound select. SQLite
--- gives a column of a compound-select view the origin of its first arm, whose type later arms need not keep. A
--- longer name containing the view's name counts too.
local function reads_view(handle: sqlite.Handle, upper: string): boolean, boolean
  local statement = own_query(handle, "SELECT name, sql FROM sqlite_schema WHERE type = 'view' " ..
      "UNION ALL SELECT name, sql FROM sqlite_temp_schema WHERE type = 'view'")
  if statement == nil then return false, false end
  local named, compound = false, false
  while not compound do
    local step = statement:step_result(true)
    if step ~= "row" then break end
    local name = statement:bytes(0):upper()
    if upper:find(name, 1, true) ~= nil then
      named = true
      compound = holds_compound(statement:bytes(1):upper())
    end
  end
  statement:finalize()
  return named, compound
end

--- The result of preparing a statement: the statement, its refusal, or the error text raised by the core (for a
--- handle held by a forked process, or on an older release for SQL with no statement or more than one).
local record Prepared
  statement?: sqlite.Statement
  refusal: string
  raised?: string
end

local function try_prepare(handle: sqlite.Handle, sql: string): Prepared
  local called, outcome = pcall(handle.prepare_result, handle, sql, true)
  if not called then return { refusal = "", raised = tostring(outcome) } end
  if outcome is sqlite.PrepareResult then return { refusal = outcome.reason } end
  return { statement = outcome, refusal = "" }
end

--- Returns what SQLite reports for `sql` against the schema `ddl`. Returns nil if `ddl` itself is refused
--- ([`Sql.schema`]), or if `sql` names an attached database, a table in an attached database, or a `temp.` table,
--- which the schema does not cover.
function Sql.read(ddl: string, sql: string): Sql.Read?
  local first = hold(ddl).handle
  if first == nil then return nil end
  local handle = first
  local prepared = try_prepare(handle, sql)
  local raised = prepared.raised
  if raised ~= nil and raised:find("disowned its connections", 1, true) ~= nil then
    -- A copy of the process (a worker the checker forked) opens databases of its own.
    forget_all()
    local fresh = hold(ddl).handle
    if fresh == nil then return nil end
    handle = fresh
    prepared = try_prepare(handle, sql)
    raised = prepared.raised
  end
  if raised ~= nil then
    return { refused = (raised:gsub("^.-: ", "", 1)), parameters = 0, columns = {} }
  end
  local statement, why = prepared.statement, prepared.refusal
  if statement == nil then
    -- An attached database's tables are not the schema's, nor are the temporary tables a program makes as it runs.
    local prefix = why:match("^no such table: ([%w_]+)%.")
    if (prefix ~= nil and prefix ~= "main") or why:find("^unknown database ") ~= nil then
      return nil
    end
    return { refused = why, parameters = 0, columns = {} }
  end
  local count = statement:parameters()
  local upper = sql:upper()
  local view, compound_view = reads_view(handle, upper)
  local compound = holds_compound(upper) or compound_view
  local plain = not view and not beyond_plain(upper)
  local columns: mut {Sql.Column} = {}
  for index = 0, statement:columns() - 1 do
    local table_name, column_name, declared = statement:origin(index)
    local origin = if table_name ~= nil and column_name ~= nil then table_name .. "." .. column_name else nil end
    local strict = table_name ~= nil and is_strict(handle, table_name)
    local kind = if origin ~= nil and declared ~= nil and not compound then Sql.kind(declared, strict) else nil end
    local nullable = plain and kind ~= nil and table_name ~= nil and column_name ~= nil and not filters_on(upper, column_name) and
      not filters_on(upper, statement:name(index)) and may_hold_null(handle, table_name, column_name)
    columns[#columns + 1] = { origin = origin, declared = declared, kind = kind, strict = strict, nullable = nullable }
  end
  statement:finalize()
  return { parameters = count, columns = columns }
end

--- Returns the kind of a column with declared type `declared`, following SQLite's affinity rules in order. A `BLOB`
--- column has kind "blob" only in a `STRICT` table.
function Sql.kind(declared: string, strict: boolean): Sql.Kind?
  local upper = declared:upper()
  if upper:find("INT", 1, true) ~= nil then return "integer" end
  if upper:find("CHAR", 1, true) ~= nil or upper:find("CLOB", 1, true) ~= nil or upper:find("TEXT", 1, true) ~= nil then
    return "text"
  end
  if upper:find("BLOB", 1, true) ~= nil then return if strict then "blob" else nil end end
  if upper:find("REAL", 1, true) ~= nil or upper:find("FLOA", 1, true) ~= nil or upper:find("DOUB", 1, true) ~= nil then
    return "number"
  end
  return nil
end

Sql.row_reads = { integer = true, number = true, text = true, blob = true, bytes = true }

--- Row read methods that raise on every cell of a column's declared type, grouped by kind. A `STRICT` table holds
--- only cells of that type (or NULL, on which every read raises). A non-`STRICT` table may store unconvertible text
--- or a blob in any column, but the declared type states what the column is for. Read a column holding other types
--- with `as_text`, `kind` or `value`. A `BLOB` column in a non-`STRICT` table has no affinity and no kind.
local REFUSALS <const>: {Sql.Kind: {string: boolean}} = {
  integer = { text = true, blob = true, bytes = true },
  number = { integer = true, text = true, blob = true, bytes = true },
  text = { integer = true, number = true, blob = true },
  blob = { integer = true, number = true, text = true },
}

--- Returns true if the read `method` raises on every cell of `column`'s declared type.
function Sql.refuses(column: Sql.Column, method: string): boolean
  local kind = column.kind
  if kind == nil then return false end
  local refusals = REFUSALS[kind]
  return refusals ~= nil and refusals[method] == true
end

--- Returns true if `sql` changes what a handle holds beyond its schema via `CREATE`, `DROP`, `ALTER`, `ATTACH` or
--- `DETACH`. SQL sent after such a statement is not read against the schema alone.
function Sql.changes_schema(sql: string): boolean
  local upper = sql:upper()
  for _, word in ipairs({ "CREATE", "DROP", "ALTER", "ATTACH", "DETACH" }) do
    if upper:find("%f[%w_]" .. word .. "%f[^%w_]") ~= nil then return true end
  end
  return false
end

return Sql
