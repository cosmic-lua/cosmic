--- A schema given to open or memory: a new file gets its tables, and
--- a file that does not hold them fails at open, naming what differs.
--- [`Notes`] is a `local schema`: its handles are of its type.
local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")

local schema Notes [[
  CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made integer);
  CREATE INDEX notes_body ON notes (body);
  CREATE TABLE tags (note INTEGER NOT NULL, tag TEXT NOT NULL, PRIMARY KEY (note, tag));
]]

local NOTE_TABLE <const> = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"
local schema Joined = NOTE_TABLE .. "; " .. "CREATE TABLE tags (note INTEGER NOT NULL)"

local function test_a_schema_of_joined_constants_holds_their_join()
  assert(Joined.ddl == "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL); CREATE TABLE tags (note INTEGER NOT NULL)")
  local db = assert(Sqlite.memory({ schema = Joined }))
  assert(db:run("INSERT INTO tags VALUES (1)"))
  assert(db:close())
end

local schema Both = Notes.ddl .. "; CREATE TABLE extra (x)"

local function test_a_schema_that_joins_another_holds_both()
  assert(Both.ddl == Notes.ddl .. "; CREATE TABLE extra (x)")
  local db = assert(Sqlite.memory({ schema = Both }))
  assert(db:run("INSERT INTO notes (body) VALUES ('a')"))
  assert(db:run("INSERT INTO extra VALUES (1)"))
  assert(db:close())
end

local function has(failure: Failure, text: string): boolean
  return failure.message:find(text, 1, true) ~= nil
end

local function test_a_memory_database_starts_with_the_tables()
  local db = assert(Sqlite.memory({ schema = Notes }))
  assert(db:run("INSERT INTO notes (body) VALUES (?1)", { "hi" }))
  assert(db:run("INSERT INTO tags VALUES (1, 'a')"))
  local index = assert(db:one("SELECT count(*) FROM sqlite_schema WHERE name = 'notes_body'"))
  assert(index:integer(1) == 1)
  assert(db:close())
end

--- A handle opened plainly takes the pragmas a transaction ignores, then holds the schema.
local function test_hold_makes_the_tables_after_the_pragmas_and_checks_them_after(tmp: string)
  local path = tmp .. "/held.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("PRAGMA page_size = 8192"))
  local notes = assert(Sqlite.hold(db, Notes))
  assert(notes:run("INSERT INTO notes (body) VALUES (?1)", { "held" }))
  assert(assert(notes:one("PRAGMA page_size")):integer(1) == 8192)
  assert(db:close())
  local reading = assert(Sqlite.open(path))
  local held = assert(Sqlite.hold(reading, Notes))
  assert(assert(held:one("SELECT body FROM notes")):text(1) == "held")
  assert(reading:close())
  local other = assert(Sqlite.memory())
  assert(other:exec("CREATE TABLE notes (id INTEGER PRIMARY KEY)"))
  local refused, why = Sqlite.hold(other, Notes)
  assert(refused == nil)
  assert(has(why, "the database does not hold the schema") and has(why, "no table tags"), why.message)
  assert(other:close())
end

--- A read-only handle and one held to queries check the tables and make none.
local function test_hold_makes_no_table_on_a_handle_that_cannot_write(tmp: string)
  local path = tmp .. "/empty.db"
  local made = assert(Sqlite.open(path, { writable = true }))
  assert(made:exec("CREATE TABLE other (x)"))
  assert(made:exec("DROP TABLE other"))
  assert(made:close())
  for _, reading in ipairs({ assert(Sqlite.open(path)), assert(Sqlite.open(path, { reads_only = true })) }) do
    local refused, why = Sqlite.hold(reading, Notes)
    assert(refused == nil)
    assert(has(why, "no table notes"), why.message)
    assert(reading:close())
  end
end

local function test_a_new_file_gets_the_tables_and_keeps_its_rows(tmp: string)
  local path = tmp .. "/notes.db"
  local db = assert(Sqlite.open(path, { writable = true, schema = Notes }))
  assert(db:run("INSERT INTO notes (body) VALUES (?1)", { "kept" }))
  assert(db:close())
  -- The second open finds the tables, checks them, and changes nothing.
  local again = assert(Sqlite.open(path, { writable = true, schema = Notes }))
  local row = assert(again:one("SELECT body FROM notes"))
  assert(row:text(1) == "kept")
  assert(again:close())
  local reading = assert(Sqlite.open(path, { schema = Notes }))
  assert(reading:close())
end

local function test_a_read_only_open_of_a_new_file_fails(tmp: string)
  local path = tmp .. "/empty.db"
  local made = assert(Sqlite.open(path, { writable = true }))
  assert(made:close())
  local db, why = Sqlite.open(path, { schema = Notes })
  assert(db == nil)
  assert(has(why, "does not hold the schema"))
  assert(has(why, "no table notes (id INTEGER PRIMARY KEY 1, body TEXT NOT NULL, made INTEGER)"))
  assert(has(why, "no table tags"))
end

local function test_a_file_with_other_columns_fails_naming_them(tmp: string)
  local path = tmp .. "/old.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec([[
    CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT);
    CREATE TABLE tags (note INTEGER NOT NULL, tag TEXT NOT NULL, PRIMARY KEY (note, tag));
    CREATE TABLE other (x);
  ]]))
  assert(old:close())
  local db, why = Sqlite.open(path, { writable = true, schema = Notes })
  assert(db == nil and why.code == nil and why.path == path)
  assert(has(why, "table notes is (id INTEGER PRIMARY KEY 1, body TEXT) where the schema declares " ..
      "(id INTEGER PRIMARY KEY 1, body TEXT NOT NULL, made INTEGER)"))
  -- tags matches, and a table the schema does not name is not checked.
  assert(not has(why, "tags") and not has(why, "table other"))
  -- Nothing was written: the old table is as it was.
  local plain = assert(Sqlite.open(path))
  local columns = assert(plain:one("SELECT count(*) FROM pragma_table_info('notes')"))
  assert(columns:integer(1) == 2)
  assert(plain:close())
end

--- The columns decide where the statement that made a table is not the schema's word for word.
local function test_a_file_made_by_other_words_holds_the_schema(tmp: string)
  local path = tmp .. "/words.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec([[
    create table "Notes"(id integer primary key, body text not null, made integer);
    CREATE TABLE tags (note INTEGER NOT NULL, tag TEXT NOT NULL, PRIMARY KEY (note, tag));
  ]]))
  assert(old:close())
  local db = assert(Sqlite.open(path, { schema = Notes }))
  assert(db:close())
end

--- Each way to write a statement that makes a table: a file it made holds the schema at the next open.
local function test_a_file_holds_the_schema_that_made_it(tmp: string)
  local ddls: {string} = {
    "CREATE TABLE IF NOT EXISTS t (x INTEGER) STRICT; CREATE INDEX IF NOT EXISTS i ON t (x);",
    "create  table\n t (x) ; CREATE TABLE u (y PRIMARY KEY) WITHOUT ROWID",
    "CREATE VIRTUAL TABLE t USING fts5(x); CREATE TABLE IF NOT EXISTS u (y)",
    "CREATE TABLE \"a table\" (x); -- a table\nCREATE TABLE u (y)",
    "CREATE TABLE t (x); CREATE TABLE IF NOT EXISTS t (y)",
    "CREATE TABLE t (x); ALTER TABLE t ADD COLUMN y",
    "CREATE TABLE t AS SELECT 1 AS x",
    "CREATE TABLE t (x); CREATE TABLE tt (x)",
    "CREATE TABLE t (x); CREATE UNIQUE INDEX i ON t (x); CREATE VIEW v AS SELECT x FROM t; " ..
      "CREATE TRIGGER g AFTER INSERT ON t BEGIN DELETE FROM t; SELECT 1; END;",
  }
  for i, ddl in ipairs(ddls) do
    local path = ("%s/%d.db"):format(tmp, i)
    for _ = 1, 2 do
      local db = assert(Sqlite.open(path, { writable = true, schema = Sqlite.schema(ddl) }))
      assert(db:close())
    end
  end
end

--- A statement that the file has word for word stands for that table alone.
local function test_a_table_the_file_lacks_is_named_beside_those_it_has(tmp: string)
  local cases: {{string}} = {
    { "CREATE TABLE t (x)", "CREATE TABLE t (x); CREATE TABLE u (x)", "no table u" },
    { "CREATE TABLE t (x)", "CREATE TABLE t (x INTEGER)", "table t is (x)" },
    { "CREATE TABLE t (x)", "/* CREATE TABLE t (x); */ CREATE TABLE u (x)", "no table u" },
    { "CREATE TABLE t (x)", "CREATE TABLE t (x); ALTER TABLE t ADD COLUMN y", "table t is (x)" },
    { "CREATE TABLE t (x)", "CREATE TABLE t (x); ALTER TABLE t RENAME TO u", "no table u" },
    { "CREATE TABLE t (x)", "CREATE TABLE tt (x)", "no table tt" },
  }
  for i, case in ipairs(cases) do
    local path = ("%s/%d.db"):format(tmp, i)
    local old = assert(Sqlite.open(path, { writable = true }))
    assert(old:exec(case[1]!))
    assert(old:close())
    local db, why = Sqlite.open(path, { schema = Sqlite.schema(case[2]!) })
    assert(db == nil and has(why, case[3]!), case[2]!)
  end
end

--- DDL that SQLite refuses, or that makes no table, raises at a file that holds each table it names too.
local function test_ddl_that_fails_raises_at_a_file_with_the_table(tmp: string)
  local path = tmp .. "/there.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec("CREATE TABLE t (x); CREATE VIEW v AS SELECT 1; CREATE TABLE u (y INTEGER PRIMARY KEY AUTOINCREMENT); " ..
      "CREATE INDEX i ON u (y); CREATE TRIGGER g AFTER INSERT ON u BEGIN SELECT 1; END"))
  assert(old:close())
  local ddls: {string} = {
    "", "garbage", "CREATE VIEW v AS SELECT 1", "-- CREATE TABLE t (x)", "CREATE VIEW w AS SELECT ';\nCREATE TABLE t (x);'",
    "CREATE TABLE t (x); CREATE INDX i ON t (x)", "CREATE TABLE t (x); CREATE INDEX i ON t (nope)",
    "CREATE TABLE t (x); CREATE INDEX i ON u (y)", "CREATE TABLE t (x); CREATE TRIGGER g AFTER INSERT ON u BEGIN SELECT 1; END",
    "CREATE TABLE u (y INTEGER PRIMARY KEY AUTOINCREMENT) CREATE TABLE t (x)", "CREATE TABLE t (x) CREATE VIEW v AS SELECT 1",
    "CREATE INDEX i ON u (y); CREATE TABLE u (y INTEGER PRIMARY KEY AUTOINCREMENT)",
    "CREATE TABLE sqlite_sequence(name,seq)",
  }
  for _, ddl in ipairs(ddls) do
    local schema: Sqlite.Schema = { ddl = ddl }
    Test.raises(function() local _, _ = Sqlite.open(path, { schema = schema }) end, "sqlite: schema")
  end
end

local function test_a_file_with_only_a_view_is_not_new(tmp: string)
  local path = tmp .. "/view.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec("CREATE VIEW v AS SELECT 1"))
  assert(old:close())
  local db, why = Sqlite.open(path, { writable = true, schema = Notes })
  assert(db == nil and has(why, "no table notes"))
end

--- DDL that SQLite refuses raises where the schema is made, not at an
--- open, so a typo fails as the module loads.
local function test_ddl_that_fails_raises_at_the_schema()
  local ok, err = pcall(Sqlite.schema, "CREATE TABLE t (x INTEGER")
  assert(not ok and tostring(err):find("the DDL fails", 1, true) ~= nil)
  local ok2, err2 = pcall(Sqlite.schema, "CREATE VIEW v AS SELECT 1")
  assert(not ok2 and tostring(err2):find("creates no table", 1, true) ~= nil)
end

--- A view of a table's name is no table.
local function test_a_view_named_as_a_table_fails(tmp: string)
  local path = tmp .. "/named.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec("CREATE VIEW t AS SELECT 1 AS x"))
  assert(old:close())
  local db, why = Sqlite.open(path, { schema = Sqlite.schema("CREATE TABLE t (x)") })
  assert(db == nil and has(why, "no table t (x)"))
end

--- Names and types read the same in capitals or not, and a type with
--- other spaces is the same type.
local function test_case_and_spaces_do_not_differ(tmp: string)
  local path = tmp .. "/spaced.db"
  local old = assert(Sqlite.open(path, { writable = true }))
  assert(old:exec("CREATE TABLE T (Body varchar( 10 ), n DOUBLE   PRECISION, d decimal(4 , 2))"))
  assert(old:close())
  local schema = Sqlite.schema("CREATE TABLE t (body VARCHAR(10), N double precision, d DECIMAL(4,2))")
  local db = assert(Sqlite.open(path, { schema = schema }))
  assert(db:close())
end

local function test_ddl_with_a_nul_raises()
  local ok, err = pcall(Sqlite.schema, "CREATE TABLE t (x)\0")
  assert(not ok and tostring(err):find("NUL", 1, true) ~= nil)
end

local function test_an_attach_in_the_ddl_raises()
  local ok, err = pcall(Sqlite.schema, "ATTACH ':memory:' AS other; CREATE TABLE other.t (x)")
  assert(not ok and tostring(err):find("too many attached", 1, true) ~= nil)
end
