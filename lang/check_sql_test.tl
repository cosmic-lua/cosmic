--- SQL sent to a handle of a `local schema` is read against that schema: SQLite prepares it at check time, so a
--- table or column the schema lacks, and a values list of the wrong length, are found where written.
local Programs = require("lang.check_programs")
local Test = require("cosmic.test")

Test.policy{ grants = { { path = "lang/stdlib.d.tl", letters = "r" }, { path = "lang/prelude.d.tl", letters = "r" } } }

--- A small cosmic.sqlite: the functions and methods the reads look at.
local SQLITE <const> = [[
local record Row
  integer: function(Row, integer): integer
  number: function(Row, integer): number
  text: function(Row, integer): string
  bytes: function(Row, integer): string
  blob: function(Row, integer): string
  as_text: function(Row, integer): string?
  null: function(Row, integer): boolean
  kind: function(Row, integer): string
  count: function(Row): integer
end
local record Handle
  run: function(Handle, string, ?{integer | string}): boolean
  rows: function(Handle, string, ?{integer | string}): {Row}
  one: function(Handle, string, ?{integer | string}): Row
  map: function(Handle, string, {integer | string}, function(Row): integer): {integer}
  prepare: function(Handle, string): boolean
  exec: function(Handle, string): boolean
  exec_result: function(Handle, string): boolean
  migrate: function(Handle, {string}): boolean
end
local record Schema
  ddl: string
end
local record OpenOptions
  writable?: boolean
  schema?: Schema
end
local record MemoryOptions
  schema?: Schema
end
local record Sqlite
  type Handle = Handle
  type Row = Row
  schema: function(string): Schema
  open: function(string, ?OpenOptions): Handle
  memory: function(?MemoryOptions): Handle
  hold: function(Handle, Schema): Handle
end
Sqlite.schema, Sqlite.open, Sqlite.memory, Sqlite.hold = error()
return Sqlite
]]

local MODULES <const> = { ["cosmic.sqlite"] = SQLITE }

local HEAD <const> = 'local Sqlite = require("cosmic.sqlite")\n' ..
  'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"\n' ..
  'local db = Sqlite.memory({ schema = Notes })\n'

local function accepted(source: string)
  local run = Programs.run(source, MODULES)
  local first = run.errors[1]
  assert(#run.before == 0 and first == nil, table.concat(run.before, " ") ..
      (if first ~= nil then first.code .. ": " .. first.msg else "" end) .. " in\n" .. source)
end

local function says(source: string, code: string, text: string, fix?: string)
  local run = Programs.run(source, MODULES)
  local first = run.errors[1]
  assert(first ~= nil and first.code == code and first.msg:find(text, 1, true) ~= nil,
    (if first ~= nil then first.code .. ": " .. first.msg else "no error" end) .. " in\n" .. source)
  assert(fix == nil or first.fix:find(fix, 1, true) ~= nil, first.fix)
end

local function test_sql_the_schema_holds_is_accepted()
  accepted(HEAD .. 'print(db:run("INSERT INTO notes (body) VALUES (?1)", { "a" }))\n' ..
      'print(db:rows("SELECT id, body FROM notes WHERE id = ?1 AND body = ?2", { 1, "a" }))\n' ..
      'print(db:one("SELECT count(*) FROM notes"))\n')
end

local function test_a_column_the_schema_lacks_is_refused()
  says(HEAD .. 'print(db:rows("SELECT nme FROM notes"))\n', "sql_refused", "no such column: nme")
  says(HEAD .. 'print(db:run("DELETE FROM note"))\n', "sql_refused", "no such table: note")
  says(HEAD .. 'print(db:prepare("SELEC 1"))\n', "sql_refused", "syntax error")
end

local function test_concatenated_and_constant_sql_is_read()
  says(HEAD .. 'local Q <const> = "SELECT nme "\nprint(db:rows(Q .. "FROM notes"))\n', "sql_refused", "no such column: nme")
end

local function test_a_values_list_of_another_length_is_refused()
  says(HEAD .. 'print(db:run("INSERT INTO notes (body) VALUES (?1)", { "a", "b" }))\n', "sql_parameters",
    "the SQL binds 1 value, and 2 are given")
  says(HEAD .. 'print(db:run("INSERT INTO notes (id, body) VALUES (?1, ?2)"))\n', "sql_parameters",
    "the SQL binds 2 values, and 0 are given")
  -- a call last in the list may give any number of values
  accepted(HEAD .. 'local function two(): (integer, string) return 1, "a" end\n' ..
      'print(db:run("INSERT INTO notes (id, body) VALUES (?1, ?2)", { two() }))\n')
end

local function test_a_handle_with_no_schema_and_sql_built_at_run_time_are_not_read()
  accepted('local Sqlite = require("cosmic.sqlite")\nlocal db = Sqlite.memory()\nprint(db:rows("SELECT nme FROM x"))\n')
  accepted(HEAD .. 'local function name(): string return "nme" end\nprint(db:rows("SELECT " .. name() .. " FROM notes"))\n')
  -- a handle of no schema's type, opened with one or not, may hold any database
  accepted(HEAD .. 'local function f(other: Sqlite.Handle) print(other:rows("SELECT nme FROM x")) end\nf(db)\n')
  accepted('local Sqlite = require("cosmic.sqlite")\nlocal Notes <const> = Sqlite.schema("CREATE TABLE notes (id INTEGER)")\n' ..
      'local db = Sqlite.memory({ schema = Notes })\nprint(db:rows("SELECT nme FROM x"))\n')
end

--- A handle of a schema keeps its type where it goes: a parameter, a field, a return.
local function test_a_handle_of_a_schema_is_read_where_its_type_goes()
  says(HEAD .. 'local function f(h: Notes) print(h:rows("SELECT nme FROM notes")) end\nf(db)\n', "sql_refused",
    "`h` is a handle of the schema `Notes`")
  says(HEAD .. 'local record App\n  db: Notes\nend\nlocal app: App = { db = db }\nprint(app.db:rows("SELECT nme FROM notes"))\n',
    "sql_refused", "`app.db` is a handle of the schema `Notes`")
  -- a handle of a schema is a handle; a handle is no handle of a schema
  accepted(HEAD .. 'local function f(h: Sqlite.Handle) print(h) end\nf(db)\n')
  says(HEAD .. 'local h: Notes = Sqlite.memory()\nprint(h)\n', "not_assignable", "`Notes` is wanted")
  says(HEAD .. 'local h: Notes = Sqlite.memory({ schema = Sqlite.schema("CREATE TABLE notes (id)") })\nprint(h)\n',
    "not_assignable", "`Notes` is wanted")
end

--- A schema's handles come from open and memory alone: no literal makes one, `is` does not test for one, and no function
--- is written into one. Its value is [`Sqlite.schema`] of the DDL, with the field `ddl`.
local function test_a_schema_is_no_class_a_program_makes_or_tests()
  says(HEAD .. 'local fake: Notes = {}\nprint(fake)\n', "class_scope", "whose handles have the metatable of")
  says(HEAD .. 'local function f(v: Notes | string): string\n  if v is Notes then return "h" end\n  return v\nend\n' ..
      'print(f(db))\n', "class_scope", "tests the metatable of a `local schema`")
  local made = Programs.run(HEAD .. 'function Notes.count(): integer return 1 end\nprint(Notes)\n', MODULES)
  local first = made.errors[1]
  local said = table.concat(made.before, " ") .. (if first ~= nil then first.code .. ": " .. first.msg else "" end)
  assert(said:find("schema_member", 1, true) ~= nil, said)
  accepted(HEAD .. 'local ddl: string = Notes.ddl\nprint(ddl)\n')
  says(HEAD .. 'print(Notes.exec(db, "DELETE FROM notes"))\n', "field_unknown", "exec")
  -- the argument is checked once
  local run = Programs.run(HEAD .. 'local other = Sqlite.memory({ schema = Sqlite.nope })\nprint(other)\n', MODULES)
  local count = 0
  for _, e in ipairs(run.errors) do
    if e.msg:find("nope", 1, true) ~= nil then count = count + 1 end
  end
  assert(count == 1, tostring(count))
end

--- A schema's DDL may be string literals and `<const>` locals joined with `..`, read as their text.
local function test_a_schema_of_joined_constants_is_read()
  local head = 'local Sqlite = require("cosmic.sqlite")\n' ..
    'local NOTES <const> = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL) STRICT;"\n' ..
    'local TAGS <const> = " CREATE TABLE tags (tag TEXT NOT NULL)"\n' ..
    'local schema S = NOTES .. TAGS\nlocal db = Sqlite.memory({ schema = S })\n'
  accepted(head .. 'print(db:rows("SELECT body, tag FROM notes, tags"))\n')
  says(head .. 'print(db:rows("SELECT nme FROM tags"))\n', "sql_refused", "no such column: nme")
  says(head .. 'local row = db:one("SELECT id FROM notes")\nprint(row:text(1))\n', "sql_column", "declared INTEGER")
end

--- A schema is a type and a value that crosses modules as any declaration does.
local function test_a_schema_of_another_module_is_read()
  local modules: {string: string} = {
    ["cosmic.sqlite"] = SQLITE,
    ["store"] = 'local Sqlite = require("cosmic.sqlite")\n' ..
      'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"\n' ..
      'local record Store\n  type Notes = Notes\n  schema: Sqlite.Schema\n  open: function(): Notes\nend\n' ..
      'Store.schema = Notes\nfunction Store.open(): Notes return Sqlite.memory({ schema = Notes }) end\nreturn Store\n',
  }
  local run = Programs.run('local Store = require("store")\nlocal db = Store.open()\n' ..
      'local function f(h: Store.Notes) print(h:run("DELETE FROM note")) end\nf(db)\n', modules)
  local first = run.errors[1]
  assert(first ~= nil and first.code == "sql_refused" and first.msg:find("no such table: note", 1, true) ~= nil,
    if first ~= nil then first.code .. ": " .. first.msg else "no error" end)
end

--- A handle opened plainly, then given the schema by [`Sqlite.hold`], is a handle of it; the plain handle is not.
local function test_a_held_handle_is_read_against_its_schema()
  local head = 'local Sqlite = require("cosmic.sqlite")\n' ..
    'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY)"\n' ..
    'local db = Sqlite.open("x.db", { writable = true })\nprint(db:exec("PRAGMA page_size = 4096"))\n'
  says(head .. 'local notes = Sqlite.hold(db, Notes)\nprint(notes:rows("SELECT nme FROM notes"))\n',
    "sql_refused", "no such column: nme")
  says(head .. 'local notes = assert(Sqlite.hold(db, Notes))\nprint(notes:rows("SELECT nme FROM notes"))\n',
    "sql_refused", "no such column: nme")
  accepted(head .. 'local notes = assert(Sqlite.hold(db, Notes))\nprint(notes:rows("SELECT id FROM notes"))\n' ..
      'print(db:rows("SELECT nme FROM notes"))\n')
end

--- A record that names a schema as its type exports the value with it: the field opens a handle of the schema.
local function test_a_schema_exported_by_its_name_opens_a_handle_of_it()
  local modules: {string: string} = {
    ["cosmic.sqlite"] = SQLITE,
    ["store"] = 'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"\n' ..
      'local record Store\n  type Notes = Notes\nend\nreturn Store\n',
  }
  local run = Programs.run('local Sqlite = require("cosmic.sqlite")\nlocal Store = require("store")\n' ..
      'local db = Sqlite.memory({ schema = Store.Notes })\nprint(db:run("DELETE FROM note"))\n', modules)
  local first = run.errors[1]
  assert(first ~= nil and first.code == "sql_refused" and first.msg:find("no such table: note", 1, true) ~= nil,
    if first ~= nil then first.code .. ": " .. first.msg else "no error" end)
end

--- A schema joins the DDL of another: one declared above it, or one a required module's record names.
local function test_a_schema_that_joins_another_reads_both()
  local head = 'local Sqlite = require("cosmic.sqlite")\n' ..
    'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY)"\n' ..
    'local schema Both = Notes.ddl .. "; CREATE TABLE tags (tag TEXT NOT NULL)"\n' ..
    'local db = Sqlite.memory({ schema = Both })\n'
  accepted(head .. 'print(db:rows("SELECT id, tag FROM notes, tags"))\n')
  says(head .. 'print(db:rows("SELECT nme FROM notes"))\n', "sql_refused", "no such column: nme")
  local modules: {string: string} = {
    ["cosmic.sqlite"] = SQLITE,
    ["store"] = 'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"\n' ..
      'local record Store\n  type Notes = Notes\nend\nreturn Store\n',
  }
  local run = Programs.run('local Sqlite = require("cosmic.sqlite")\nlocal Store = require("store")\n' ..
      'local schema Work = Store.Notes.ddl .. "; CREATE TABLE runs (n INTEGER)"\n' ..
      'local db = Sqlite.memory({ schema = Work })\nprint(db:rows("SELECT body, n FROM notes, runs"))\n' ..
      'print(db:run("DELETE FROM note"))\n', modules)
  local first = run.errors[1]
  assert(#run.errors == 1 and first ~= nil and first.code == "sql_refused" and
      first.msg:find("no such table: note", 1, true) ~= nil, if first ~= nil then first.code .. ": " .. first.msg else "no error" end)
end

--- A join of a join reads every table; a record of the module names a schema the module joins as another would.
local function test_joins_chain_and_read_through_a_record_of_the_module()
  accepted('local Sqlite = require("cosmic.sqlite")\n' ..
      'local schema A "CREATE TABLE a (x)"\nlocal schema B = A.ddl .. "; CREATE TABLE b (y)"\n' ..
      'local record R\n  type B = B\nend\nlocal schema C = R.B.ddl .. "; CREATE TABLE c (z)"\n' ..
      'local db = Sqlite.memory({ schema = C })\nprint(db:rows("SELECT x, y, z FROM a, b, c"), R)\n')
end

local function test_assert_around_open_keeps_the_schema()
  says('local Sqlite = require("cosmic.sqlite")\n' ..
      'local schema Notes "CREATE TABLE notes (id INTEGER PRIMARY KEY)"\n' ..
      'local db = assert(Sqlite.open("x.db", { writable = true, schema = Notes }))\nprint(db:rows("SELECT nme FROM notes"))\n',
    "sql_refused", "no such column: nme")
end

local function test_ddl_sqlite_refuses_is_refused()
  says('local Sqlite = require("cosmic.sqlite")\nlocal schema Bad "CREATE TABLE t (x"\nprint(Sqlite, Bad)\n',
    "sql_schema", "SQLite refuses the DDL of the schema `Bad`: incomplete input")
  says('local Sqlite = require("cosmic.sqlite")\nlocal Bad <const> = Sqlite.schema("CREATE TABLE t (x")\nprint(Bad)\n',
    "sql_schema", "SQLite refuses the schema's DDL")
  says('local Sqlite = require("cosmic.sqlite")\nlocal Bad <const> = Sqlite.schema("ATTACH \'x.db\' AS x")\nprint(Bad)\n',
    "sql_schema", "too many attached databases")
  says('local Sqlite = require("cosmic.sqlite")\nlocal schema Bad "CREATE VIRTUAL TABLE temp.x ' ..
      'USING csv(filename=\'x.csv\'); CREATE TABLE t (y)"\nprint(Sqlite, Bad)\n',
    "sql_schema", "opens no file")
end

local function test_a_table_of_an_attached_database_is_not_read()
  accepted(HEAD .. 'print(db:rows("SELECT y FROM other.t"))\n')
end

--- A `temp.` table is one the program makes as it runs, perhaps in another module: it is not read, where a table of the
--- main database the schema lacks is refused.
local function test_a_temp_table_is_not_read()
  accepted(HEAD .. 'print(db:rows("SELECT count(*) FROM temp.reused"))\n')
  says(HEAD .. 'print(db:rows("SELECT count(*) FROM main.reused"))\n', "sql_refused", "no such table: main.reused")
end

--- SQL that makes a table or attaches a database ends the reads of the handle: a table made at run time is not refused.
local function test_sql_that_changes_the_schema_ends_the_reads()
  accepted(HEAD .. 'print(db:exec("CREATE TEMP TABLE scratch (a)"))\nprint(db:rows("SELECT a FROM scratch"))\n')
  accepted(HEAD .. 'print(db:run("ATTACH \'o.db\' AS o"))\nprint(db:run("CREATE TABLE o.t (x)"))\n')

  accepted(HEAD .. 'local function sql(): string return "CREATE TABLE extra (z)" end\nprint(db:exec(sql()))\n' ..
      'print(db:rows("SELECT z FROM extra"))\n')

  -- through a field or another local, and by `exec_result` or `migrate`, the schema's reads end for the module
  accepted(HEAD .. 'local record App\n  db: Notes\nend\nlocal app: App = { db = db }\n' ..
      'print(app.db:exec("CREATE TABLE extra (a)"))\nprint(db:rows("SELECT a FROM extra"))\n')
  accepted(HEAD .. 'print(db:exec_result("CREATE TABLE extra (a)"))\nprint(db:rows("SELECT a FROM extra"))\n')
  accepted(HEAD .. 'print(db:migrate({ "CREATE TABLE extra (a)" }))\nprint(db:rows("SELECT a FROM extra"))\n')
  -- reads before the change stand
  says(HEAD .. 'print(db:rows("SELECT nme FROM notes"))\nprint(db:exec("CREATE TABLE extra (a)"))\n', "sql_refused",
    "no such column: nme")

  -- the first pass of a loop runs them on the schema as declared, whatever a later statement of its body sends, and whether
  -- or not the loop is walked before the walk that reports (a loop that starts from a fact is)
  for _, fact in ipairs({ "", 'local n = tonumber("1")\nif n == nil then return end\nprint(n)\n' }) do
    for _, loop in ipairs({ "for _ = 1, 2 do\n", "for _, _ in ipairs({ 1 }) do\n", "while tonumber(\"1\") ~= nil do\n",
        "for _ = 1, 2 do\nfor _ = 1, 2 do\n" }) do
      local close = if loop:find("do\nfor") ~= nil then "end\nend\n" else "end\n" end
      says(HEAD .. fact .. loop .. 'print(db:rows("SELECT nme FROM notes"))\nprint(db:exec(tostring(1)))\n' .. close, "sql_refused",
        "no such column: nme")
      accepted(HEAD .. fact .. loop .. 'print(db:exec(tostring(1)))\nprint(db:rows("SELECT nme FROM notes"))\n' .. close)
      accepted(HEAD .. fact .. loop .. 'print(db:exec(tostring(1)))\n' .. close .. 'print(db:rows("SELECT nme FROM notes"))\n')
      -- a condition that keeps the SQL out of the first pass is not followed
      says(HEAD .. fact .. "local later = false\n" .. loop .. 'if later then\nprint(db:rows("SELECT nme FROM notes"))\nelse\nlater = true\n' ..
          'print(db:exec(tostring(1)))\nend\n' .. close, "sql_refused", "no such column: nme")
    end
  end

  -- a column named like a keyword is no change
  says(HEAD .. 'print(db:rows("SELECT created FROM notes"))\n', "sql_refused", "no such column: created")
end

--- DDL that holds a NUL, runs forever or creates no table is refused, and the check goes on.
local function test_ddl_that_cannot_run_is_refused_without_stopping_the_check()
  says('local Sqlite = require("cosmic.sqlite")\nlocal Bad <const> = Sqlite.schema("CREATE TABLE t (x)\\0")\nprint(Bad)\n',
    "sql_schema", "cannot hold a NUL")
  says('local Sqlite = require("cosmic.sqlite")\nlocal Bad <const> = Sqlite.schema("CREATE TABLE t AS WITH RECURSIVE ' ..
      'c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c")\nprint(Bad)\n', "sql_schema", "ran past")
  says('local Sqlite = require("cosmic.sqlite")\nlocal Bad <const> = Sqlite.schema("CREATE VIEW v AS SELECT 1")\nprint(Bad)\n',
    "sql_schema", "creates no table")
end

local function test_sql_of_several_statements_is_refused_with_exec_as_the_fix()
  local run = Programs.run(HEAD .. 'print(db:run("DELETE FROM notes; DELETE FROM notes"))\n', MODULES)
  local first = run.errors[1]
  assert(first ~= nil and first.code == "sql_refused" and first.fix:find("db:exec", 1, true) ~= nil)
end

local ROWS <const> = 'local Sqlite = require("cosmic.sqlite")\n' ..
  'local schema S "CREATE TABLE docs (id INTEGER PRIMARY KEY, body TEXT NOT NULL, data BLOB NOT NULL, w REAL NOT NULL, note TEXT, rank INTEGER) ' ..
  'STRICT; CREATE TABLE loose (n INTEGER NOT NULL, t TEXT NOT NULL, r REAL NOT NULL, b BLOB)"\n' ..
  'local db = Sqlite.memory({ schema = S })\n'

--- A read of a row from SQL on a handle of a schema is held to the column's declared type.
local function test_a_read_of_the_wrong_type_is_refused()
  says(ROWS .. 'local row = db:one("SELECT id, body FROM docs")\nprint(row:text(1))\n', "sql_column",
    "column 1 is docs.id, declared INTEGER in a STRICT table, so `text` raises")
  says(ROWS .. 'local rows = db:rows("SELECT id, body FROM docs")\nlocal first = assert(rows[1])\nprint(first:integer(2))\n', "sql_column",
    "column 2 is docs.body, declared TEXT in a STRICT table, so `integer` raises")
  says(ROWS .. 'local rows = db:rows("SELECT w FROM docs")\nfor _, row in ipairs(rows) do print(row:integer(1)) end\n',
    "sql_column", "declared REAL")
  says(ROWS .. 'local row = db:one("SELECT id FROM docs")\nprint(row:integer(2))\n', "sql_column",
    "the SQL gives 1 column, so this row has no column 2")
end

local function test_reads_of_the_declared_type_and_of_any_column_are_accepted()
  accepted(ROWS .. 'local row = db:one("SELECT id, body, data, w, count(*) FROM docs")\n' ..
      'print(row:integer(1), row:number(1), row:text(2), row:bytes(2), row:blob(3), row:number(4), row:text(5), ' ..
      'row:integer(5))\n')
  -- a table that is not STRICT is read by its declared types; a BLOB column of it has no affinity, so any read goes,
  -- and `as_text` reads a cell of any type
  accepted(ROWS .. 'local row = db:one("SELECT n, t, r, b FROM loose")\n' ..
      'print(row:integer(1), row:number(1), row:text(2), row:bytes(2), row:number(3), row:integer(4), row:text(4), ' ..
      'row:as_text(1), row:as_text(3))\n')
  -- the later arms of a compound select may give any cell
  accepted(ROWS .. 'local row = db:one("SELECT id FROM docs UNION ALL SELECT \'a\'")\nprint(row:text(1))\n')
  -- nor may the later arms of a view that is a compound select, though SQLite names its first arm's column
  accepted('local Sqlite = require("cosmic.sqlite")\n' ..
      'local schema V "CREATE TABLE a (n INTEGER); CREATE TABLE b (t TEXT); ' ..
      'CREATE VIEW both_of AS SELECT n FROM a UNION ALL SELECT t FROM b"\n' ..
      'local db = Sqlite.memory({ schema = V })\nlocal row = db:one("SELECT n FROM both_of")\nprint(row:text(1))\n')
end

--- A table that is not STRICT may keep a cell of another type in any column, but its declared type says what the
--- column is for: a read that raises on each cell of its declared type is refused, naming `as_text` for a column that mixes.
local function test_a_loose_table_is_read_by_its_declared_types()
  says(ROWS .. 'local row = db:one("SELECT t FROM loose")\nprint(row:integer(1))\n', "sql_column",
    "column 1 is loose.t, declared TEXT, so `integer` raises on each cell of its declared type")
  says(ROWS .. 'local row = db:one("SELECT r FROM loose")\nprint(row:integer(1))\n', "sql_column", "declared REAL")
  says(ROWS .. 'local row = db:one("SELECT n FROM loose")\nprint(row:text(1))\n', "sql_column",
    "column 1 is loose.n, declared INTEGER, so `text` raises on each cell of its declared type")
  says(ROWS .. 'local row = db:one("SELECT r FROM loose")\nprint(row:text(1))\n', "sql_column", "declared REAL, so `text` raises")
  says(ROWS .. 'local row = db:one("SELECT data FROM docs")\nprint(row:text(1))\n', "sql_column",
    "declared BLOB in a STRICT table")
end

--- Tables, and a view, whose columns are no NULL by more than their declaration.
local VIEWS <const> = 'local Sqlite = require("cosmic.sqlite")\n' ..
  'local schema S "CREATE TABLE docs (id INTEGER PRIMARY KEY, note TEXT) STRICT; CREATE TABLE tags (k TEXT PRIMARY KEY, tag TEXT, ' ..
  'note TEXT, \\"\u{e9}lan\\" TEXT, made TEXT AS (coalesce(tag, \'-\')) STORED); CREATE VIEW noted AS SELECT note FROM docs WHERE note > \'\'; ' ..
  'CREATE VIEW \\"\u{e9}t\u{e9}\\" AS SELECT note FROM docs WHERE note > \'\'; CREATE TEMP VIEW passing AS SELECT note FROM docs WHERE note > \'\'; ' ..
  'CREATE VIRTUAL TABLE box USING rtree(id, x0, x1)"\n' ..
  'local db = Sqlite.memory({ schema = S })\n'

--- A read of a column that may be NULL raises on one, so it is refused where the program tests nowhere if it is NULL.
local function test_a_read_of_a_column_that_may_be_null_is_refused_without_a_test_of_it()
  says(ROWS .. 'local rows = db:rows("SELECT id, note FROM docs")\nfor _, r in ipairs(rows) do print(r:integer(1), r:text(2)) end\n', "sql_column",
    "column 2 is docs.note, which may be NULL, and `text` raises on a NULL", "`if r:null(2) then nil else r:text(2) end`")
  says(ROWS .. 'print(db:map("SELECT rank FROM docs", {}, function(r: Sqlite.Row): integer return r:integer(1) end))\n', "sql_column",
    "docs.rank, which may be NULL")
  -- the fix is taken, and so is any test of the column; a test of another column says nothing of it
  accepted(ROWS .. 'local rows = db:rows("SELECT id, note FROM docs")\nfor _, r in ipairs(rows) do\n' ..
      '  local note: string? = if r:null(2) then nil else r:text(2) end\n  print(note)\nend\n')
  -- a test under another name of the row counts, so a helper may make it
  accepted(ROWS .. 'local function has(row: Sqlite.Row, n: integer): boolean return not row:null(n) end\n' ..
      'local rows = db:rows("SELECT note FROM docs")\nfor _, r in ipairs(rows) do if has(r, 1) then print(r:text(1)) end end\n')
  accepted(ROWS .. 'local rows = db:rows("SELECT note FROM docs")\nfor _, r in ipairs(rows) do if r:as_text(1) ~= nil then print(r:text(1)) end end\n')
  accepted(ROWS .. 'local rows = db:rows("SELECT note FROM docs")\nfor _, r in ipairs(rows) do if r:kind(1) == "text" then print(r:text(1)) end end\n')
  accepted(ROWS .. 'local rows = db:rows("SELECT note FROM docs")\nfor _, r in ipairs(rows) do\n' ..
      '  for i = 1, r:count() do if r:null(i) then return end end\n  print(r:text(1))\nend\n')
  says(ROWS .. 'local rows = db:rows("SELECT note, rank FROM docs")\nfor _, r in ipairs(rows) do if not r:null(2) then print(r:text(1)) end end\n',
    "sql_column", "docs.note, which may be NULL")
  -- the SQL that tests the column may leave a NULL out, and an expression has no declaration to go by
  accepted(ROWS .. 'local row = db:one("SELECT note FROM docs WHERE note IS NOT NULL")\nprint(row:text(1))\n')
  accepted(ROWS .. 'local row = db:one("SELECT coalesce(note, \'\'), as_is.id FROM docs AS as_is")\nprint(row:text(1), row:integer(2))\n')
  -- so may each other form of it, by the column's alias too, and a view, whose own SQL is not looked into
  for _, sql in ipairs({ "SELECT note AS n FROM docs WHERE n IS NOT NULL",
      "WITH t(n) AS (SELECT note FROM docs) SELECT n FROM t WHERE n IS NOT NULL",
      "SELECT s.n FROM (SELECT note AS n FROM docs WHERE n > '') AS s", "SELECT note FROM noted",
      "SELECT docs.note FROM docs JOIN tags USING (note)", "SELECT note, tag FROM docs NATURAL JOIN tags",
      "SELECT note FROM docs GROUP BY note HAVING note IS NOT NULL", 'SELECT \\"\u{e9}lan\\" FROM tags WHERE \\"\u{e9}lan\\" IS NOT NULL',
      -- a table of SQLite's own, a generated column and a key are not the program's to declare
      "SELECT name FROM sqlite_schema", "SELECT made FROM tags", "SELECT k FROM tags",
      "SELECT x0 FROM box", "SELECT note FROM \\\"\u{e9}t\u{e9}\\\"", "SELECT note FROM passing" }) do
    accepted(VIEWS .. 'local row = db:one("' .. sql .. '")\nprint(row:' .. (if sql:find("x0", 1, true) ~= nil then "number" else "text" end) .. '(1))\n')
  end
  -- a write that returns the column may have set it
  accepted(ROWS .. 'local row = db:one("UPDATE docs SET note = \'a\' RETURNING note")\nprint(row:text(1))\n')
end

local function test_the_row_of_map_is_read()
  says(ROWS .. 'print(db:map("SELECT body FROM docs WHERE id = ?1", { 1 }, function(row: Sqlite.Row): integer\n' ..
      '  return row:integer(1)\nend))\n', "sql_column", "declared TEXT")
end
