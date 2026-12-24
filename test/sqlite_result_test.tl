--- SQLite's codes stay on a failure, after the statement and the handle are gone.
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local type sqlite = require("internal.cosmic.sqlite")
local type Failure = require("cosmic.failure")
local SqliteFixture = require("internal.build.sqlite_fixture")

local open = SqliteFixture.connection

--- A connection to a writable database held in memory.
local function memory(): (sqlite.Handle) | (nil, Failure)
  return open(":memory:", { writable = true })
end

--- The first of `rows`, which the statement is known to yield.
local function first_row(rows: Sqlite.Rows): Sqlite.Row
  local found = rows[1]
  assert(found, "the statement yields a row")
  return found
end

local function test_open_and_prepare_outcomes_outlive_cleanup(tmp: string)
  local absent, missing = open(tmp .. "/absent", { writable = true, create = false })
  assert(absent == nil and missing.code == 14 and missing.extended_code == 14)
  assert(missing.message ~= "" and missing.kind ~= "cancelled" and not assert(Fs.status(tmp .. "/absent")).exists)
  local db = assert(open(":memory:", { writable = true }))
  local failed = db:prepare_result("SELECT 1; SELECT * FROM missing")
  assert(failed is sqlite.PrepareResult and failed.code == 1 and failed.reason ~= "")
  local reason = failed.reason
  local prepared = db:prepare_result("SELECT 2")
  if prepared is sqlite.PrepareResult then
    error("a prepare that succeeds returns its statement alone")
  end
  prepared:finalize()
  assert(db:close(), "tail failure retained the first statement")
  assert(failed.code == 1 and failed.reason == reason and missing.code == 14)
end

local function test_bound_values_keep_kinds_and_invalid_lists_release_the_statement()
  local db = assert(memory())
  local rows = assert(Sqlite.borrowed(db):rows("SELECT ?1, ?2, ?3, ?4, ?5", {
    { integer = 42 }, { number = 1.5 }, { text = "a\0b" }, { blob = "a\0b" }, {},
  }))
  local row = first_row(rows)
  assert(row:integer(1) == 42 and row:number(2) == 1.5 and row:text(3) == "a\0b")
  assert(row:blob(4) == "a\0b" and row:kind(5) == "null")
  -- A position with no value, and one past the statement's, are refused
  -- as SQLite's RANGE; a value of two fields raises.
  local unbound: {{Sqlite.Value}} = { {}, { {}, {} } }
  for _, values in ipairs(unbound) do
    local none, why = Sqlite.borrowed(db):rows("SELECT ?1", values)
    assert(none == nil and why.code == Sqlite.RANGE, tostring(why))
  end
  Test.raises(function()
    local _, _ = Sqlite.borrowed(db):rows("SELECT ?1", { { text = "a", blob = "b" } })
  end)
  local texts = assert(Sqlite.borrowed(db):rows("SELECT ?1", { { integer = 42 } }))
  assert(first_row(texts):integer(1) == 42)
  assert(db:close(), "invalid parameters retained a prepared statement")
end

local function test_steps_capture_extended_codes_across_reset_and_reuse()
  local db = assert(memory())
  assert(SqliteFixture.exec(db, "CREATE TABLE t (n UNIQUE); INSERT INTO t VALUES (1)"))
  local statement = assert(SqliteFixture.prepare(db, "INSERT INTO t VALUES (?1)"))
  assert(statement:bind_all({ 1 }) == nil)
  local failed = statement:step_result()
  assert(failed is sqlite.ExecResult)
  assert(failed.code == 19 and failed.extended_code == 2067 and failed.reason ~= "")
  local reason = failed.reason
  local _, _ = SqliteFixture.reset(statement)
  assert(statement:bind_all({ 2 }) == nil)
  assert(statement:step_result() == "done")
  assert(SqliteFixture.reset(statement))
  assert(statement:bind_all({ 2 }) == nil)
  local again = statement:step_result()
  assert(again is sqlite.ExecResult and again.code == 19 and again.extended_code == 2067)
  statement:finalize()
  assert(db:close())
  assert(failed.code == 19 and failed.extended_code == 2067 and failed.reason == reason)
end

--- Leaves a statement of `db` that failed its step to the collector.
local function drop_a_failed_statement(db: sqlite.Handle)
  local dropped = assert(SqliteFixture.prepare(db, "SELECT abs(-9223372036854775808)"))
  local state, _ = SqliteFixture.step(dropped)
  assert(state == nil)
end

--- A failure is read from its connection as it is returned. To finalize a
--- dropped statement of the connection changes its last error, so the call
--- that failed must run no finalizer before it reads why.
local function test_a_dropped_statement_does_not_change_a_failure()
  local db = assert(memory())
  assert(SqliteFixture.exec(db, "CREATE TABLE t (n UNIQUE); INSERT INTO t VALUES (1)"))
  local statement = assert(SqliteFixture.prepare(db, "INSERT INTO t VALUES (?1)"))
  for _ = 1, 100 do
    assert(statement:bind_all({ 1 }) == nil)
    drop_a_failed_statement(db)
    local failed = statement:step_result()
    assert(failed is sqlite.ExecResult and failed.extended_code == 2067)
    assert(failed.reason == "UNIQUE constraint failed: t.n", failed.reason)
    local _, _ = SqliteFixture.reset(statement)
  end
  statement:finalize()
  collectgarbage("collect")
  assert(db:close())
end

local function test_failed_rows_discard_partial_data_without_misclassifying_json()
  local db = assert(memory())
  local sql = "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM c WHERE n<3) " ..
    "SELECT CASE WHEN n<3 THEN n ELSE json('not json') END FROM c"
  local cells, cells_why = Sqlite.borrowed(db):rows(sql)
  assert(cells == nil and cells_why.code == 1 and cells_why.message ~= "")
  local texts, texts_why = Sqlite.borrowed(db):rows(sql)
  assert(texts == nil and texts_why.code == 1 and texts_why.message ~= "")
  assert(Sqlite.borrowed(db):run("CREATE TABLE t (n)"))
  assert(Sqlite.borrowed(db):run("INSERT INTO t VALUES (?1)", { { integer = 3 } }))
  assert(db:close())
end

local function test_corrupt_and_not_database_have_codes_independent_of_text(tmp: string)
  local path = tmp .. "/cache.db"
  local db = assert(open(path, { writable = true }))
  assert(SqliteFixture.exec(db, "CREATE TABLE t (n)"))
  assert(db:close())
  local bytes = assert(Fs.read(path))
  assert(Fs.write(path, bytes:sub(1, 100) .. "\0" .. bytes:sub(102)))
  db = assert(open(path))
  local schema, corrupt = Sqlite.borrowed(db):rows("SELECT * FROM sqlite_schema")
  assert(schema == nil and corrupt.code == Sqlite.CORRUPT, tostring(corrupt))
  assert(db:close())
  assert(Fs.write(path, "not a database"))
  local opened, foreign = open(path)
  assert(opened == nil and foreign.code == Sqlite.NOTADB, tostring(foreign))
end

local function test_busy_and_locked_are_distinct_and_no_operation_is_retried(tmp: string)
  local path = tmp .. "/db"
  local first = assert(open(path, { writable = true }))
  assert(SqliteFixture.exec(first, "CREATE TABLE t (n); INSERT INTO t VALUES (1); BEGIN IMMEDIATE"))
  local second = assert(open(path, { writable = true }))
  second:busy_timeout(0)
  local inserted, busy = Sqlite.borrowed(second):run("INSERT INTO t VALUES (2)")
  assert(not inserted and busy.code == Sqlite.BUSY and busy.kind == "library")
  assert(SqliteFixture.exec(first, "ROLLBACK"))
  local rows = assert(Sqlite.borrowed(first):rows("SELECT count(*) FROM t"))
  assert(first_row(rows):integer(1) == 1)
  local reader = assert(SqliteFixture.prepare(first, "SELECT * FROM t"))
  assert(reader:step_result() == "row")
  local dropped, locked = Sqlite.borrowed(first):run("DROP TABLE t")
  assert(not dropped and locked.code == Sqlite.LOCKED and locked.kind == "library")
  reader:finalize()
  assert(first:close() and second:close())
end

local function test_a_value_past_the_length_limit_is_refused_by_position()
  local db = assert(memory())
  local statement = assert(SqliteFixture.prepare(db, "SELECT ?1"))
  local old = db:limit("length", 50)
  local at, why, code = statement:bind_all({ string.rep("z", 100) })
  assert(at == 1 and code == 18 and why == ": string or blob too big", why)
  statement:finalize()
  db:limit("length", old)
  assert(SqliteFixture.exec(db, "SELECT 1"))
  assert(db:close())
end

local function test_typed_sql_validation_keeps_existing_shapes_unchanged(tmp: string)
  local opened, why = open(tmp .. "/bad\0name", { writable = true })
  assert(opened == nil and why.code == Sqlite.MISUSE and why.message:find("NUL", 1, true) ~= nil, tostring(why))
  local db = assert(memory())
  for _, sql in ipairs({ "", "SELECT 1; SELECT 2", "SELECT 1\0" }) do
    local none, refused = Sqlite.borrowed(db):rows(sql)
    assert(none == nil and refused.code == Sqlite.MISUSE and refused.message ~= "", sql)
  end
  for _, sql in ipairs({ "", "SELECT 1; SELECT 2", "SELECT 1\0" }) do
    local outcome = db:prepare_result(sql)
    assert(outcome is sqlite.PrepareResult and outcome.code == Sqlite.MISUSE and outcome.reason ~= "", sql)
  end
  local statement = assert(SqliteFixture.prepare(db, "SELECT 1"))
  statement:finalize()
  local stepped, _ = pcall(statement.step_result, statement)
  local bound, _ = pcall(statement.bind_all, statement, {})
  assert(not stepped and not bound)
  assert(db:close())
  local prepared, _ = pcall(db.prepare_result, db, "SELECT 1")
  assert(not prepared)
end

--- Each name of a refused write is the code SQLite gives for it.
local function test_a_refused_write_has_the_code_its_name_says(tmp: string)
  local db = assert(Sqlite.memory())
  assert(db:exec("PRAGMA foreign_keys = ON; CREATE TABLE p (id INTEGER PRIMARY KEY); " ..
      "CREATE TABLE t (k TEXT PRIMARY KEY, u TEXT UNIQUE, n TEXT NOT NULL, c INTEGER CHECK (c > 0), p INTEGER REFERENCES p); " ..
      "INSERT INTO t VALUES ('k', 'u', 'n', 1, NULL)"))
  for values, code in pairs({
      ["'k', 'v', 'n', 1, NULL"] = Sqlite.CONSTRAINT_PRIMARYKEY, ["'l', 'u', 'n', 1, NULL"] = Sqlite.CONSTRAINT_UNIQUE,
      ["'l', 'v', NULL, 1, NULL"] = Sqlite.CONSTRAINT_NOTNULL, ["'l', 'v', 'n', 0, NULL"] = Sqlite.CONSTRAINT_CHECK,
      ["'l', 'v', 'n', 1, 7"] = Sqlite.CONSTRAINT_FOREIGNKEY,
  }) do
    local ran, why = db:run("INSERT INTO t VALUES (" .. values .. ")")
    assert(ran == nil and why.code == Sqlite.CONSTRAINT and why.extended_code == code, values .. ": " .. tostring(why))
  end
  assert(db:close())
  local missing, absent = Sqlite.open(tmp .. "/none.db")
  assert(missing == nil and absent.code == Sqlite.CANTOPEN, tostring(absent))
  local path = tmp .. "/held.db"
  local made = assert(Sqlite.open(path, { writable = true }))
  assert(made:exec("CREATE TABLE t (n INTEGER)"))
  assert(made:close())
  local reader = assert(Sqlite.open(path))
  local wrote, held = reader:run("INSERT INTO t VALUES (1)")
  assert(wrote == nil and held.code == Sqlite.READONLY, tostring(held))
  assert(reader:close())
end
