--- [`Sqlite.Handle.migrate`] brings a schema up to date one step a
--- version, in one transaction, and refuses a database it did not make.

local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local SqliteFixture = require("internal.build.sqlite_fixture")

local answer = SqliteFixture.answer

local figure = SqliteFixture.figure

local FIRST <const> = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"
local SECOND <const> = "ALTER TABLE notes ADD COLUMN made INTEGER; CREATE INDEX notes_made ON notes (made)"
local STEPS <const>: {Sqlite.Migration} = { FIRST, SECOND }

--- The version `db:migrate(steps)` returns, which must be one.
local function migrated(db: Sqlite.Handle, steps: {Sqlite.Migration}): integer
  local version, why = db:migrate(steps)
  assert(version ~= nil, tostring(why))
  return version
end

local function test_steps_run_once_each_in_order(tmp: string)
  local path = tmp .. "/m.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(migrated(db, { FIRST }) == 1)
  assert(figure(db, "PRAGMA user_version") == 1)
  assert(db:run("INSERT INTO notes (body) VALUES ('kept')"))
  assert(db:close())
  local again = assert(Sqlite.open(path, { writable = true }))
  local ran = 0
  local steps: {Sqlite.Migration} = { FIRST, SECOND, function(h: Sqlite.Handle): (true) | (nil, Failure)
    ran = ran + 1
    return h:run("UPDATE notes SET made = 7")
  end }
  assert(migrated(again, steps) == 3)
  assert(migrated(again, steps) == 3)
  assert(ran == 1, tostring(ran))
  assert(answer(again, "SELECT body || made FROM notes") == "kept7")
  assert(figure(again, "PRAGMA user_version") == 3)
  assert(again:close())
  -- A read-only handle at the version reads it and writes nothing.
  local reader = assert(Sqlite.open(path))
  assert(migrated(reader, steps) == 3)
  assert(reader:close())
end

--- A step that fails leaves the database as it was, and says which step.
local function test_a_failing_step_changes_nothing()
  local db = assert(Sqlite.memory())
  local version, why = db:migrate({ FIRST, "ALTER TABLE nowhere ADD COLUMN x" })
  assert(version == nil and tostring(why):find("step 2: ", 1, true) ~= nil, tostring(why))
  assert(tostring(why):find("no such table", 1, true) ~= nil, tostring(why))
  assert(assert(why).code == Sqlite.ERROR, tostring(why))
  assert(figure(db, "PRAGMA user_version") == 0)
  assert(figure(db, "SELECT count(*) FROM sqlite_schema") == 0)
  local said, said_why = db:migrate({ function(_: Sqlite.Handle): (true) | (nil, Failure)
    return nil, Failure.new("not today")
  end })
  assert(said == nil and tostring(said_why):find("step 1: not today", 1, true) ~= nil, tostring(said_why))
  local called, raised = pcall(function()
    local _, _ = db:migrate({ FIRST, function(_: Sqlite.Handle): (true) | (nil, Failure)
      error("boom", 0)
    end })
  end)
  assert(not called and raised == "boom", tostring(raised))
  assert(figure(db, "SELECT count(*) FROM sqlite_schema") == 0)
  assert(db:close())
end

--- A newer program's database, and one another program made, are refused unchanged.
local function test_a_database_it_did_not_make_is_refused()
  local db = assert(Sqlite.memory())
  assert(db:exec("PRAGMA user_version = 5"))
  local version, why = db:migrate(STEPS)
  assert(version == nil and tostring(why):find("version 5, and the steps given end at version 2", 1, true) ~= nil, tostring(why))
  assert(db:close())
  local other = assert(Sqlite.memory())
  assert(other:exec("CREATE TABLE theirs (x)"))
  local refused, refused_why = other:migrate(STEPS)
  assert(refused == nil and tostring(refused_why):find("another program's database", 1, true) ~= nil,
    tostring(refused_why))
  -- Adopted at the step it is at, the rest run.
  assert(other:exec("PRAGMA user_version = 1"))
  assert(other:exec("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"))
  assert(migrated(other, STEPS) == 2)
  assert(other:close())
end

--- Called inside a caller's transaction, migrate is a savepoint of it, which the caller's rollback undoes.
local function test_migrate_nests_in_a_transaction()
  local db = assert(Sqlite.memory())
  local ok, _ = db:transact(function(): (true) | (nil, Failure)
    assert(migrated(db, STEPS) == 2)
    return nil, Failure.new("undo it")
  end)
  assert(not ok)
  assert(figure(db, "PRAGMA user_version") == 0)
  assert(migrated(db, {}) == 0)
  assert(db:close())
end

--- A database at its version is read with no lock, so a writer on another connection does not hold it up.
local function test_a_current_database_waits_behind_no_writer(tmp: string)
  local path = tmp .. "/current.db"
  local db = assert(Sqlite.open(path, { writable = true, wal = true }))
  assert(migrated(db, STEPS) == 2)
  local other = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
  assert(db:exec("BEGIN IMMEDIATE"))
  assert(migrated(other, STEPS) == 2)
  local behind, why = other:migrate({ FIRST, SECOND, "CREATE TABLE more (x)" })
  assert(behind == nil and assert(why).code == Sqlite.BUSY, tostring(why))
  assert(db:exec("COMMIT"))
  assert(other:close())
  assert(db:close())
end

--- A database at the version is told by its header alone: no table of its own, no limit of the handle hides that.
local function test_a_current_version_is_read_from_the_header()
  local db <close> = assert(Sqlite.memory())
  local ran = 0
  local steps: {Sqlite.Migration} = { function(handle: Sqlite.Handle): (true) | (nil, Failure)
    ran = ran + 1
    return handle:exec("CREATE TABLE pragma_user_version (user_version INTEGER); INSERT INTO pragma_user_version VALUES (0)")
  end }
  assert(assert(db:migrate(steps)) == 1)
  db:limit("sql_length", 100)
  assert(assert(db:migrate(steps)) == 1)
  assert(ran == 1, "a step ran again")
end

--- On a read-only handle migrate runs no step: it says whether the database is at the version, and why not.
local function test_a_read_only_handle_checks_the_version(tmp: string)
  local path = tmp .. "/read.db"
  local ran = 0
  local steps: {Sqlite.Migration} = { FIRST, function(_: Sqlite.Handle): (true) | (nil, Failure)
    ran = ran + 1
    return true
  end }
  --- What a read-only migrate of the file refuses it for, once `sql` ran on it.
  local function refusal(sql: string): string
    local db = assert(Sqlite.open(path, { writable = true }))
    assert(db:exec(sql))
    assert(db:close())
    local reader <close> = assert(Sqlite.open(path))
    local version, why = reader:migrate(steps, { fresh = FIRST })
    assert(version == nil and why.code == nil, tostring(why))
    -- One held to queries, which refuses a transaction too, says the same.
    local held <close> = assert(Sqlite.open(path, { reads_only = true }))
    local held_version, held_why = held:migrate(steps, { fresh = FIRST })
    assert(held_version == nil and tostring(held_why) == tostring(why), tostring(held_why))
    return tostring(why)
  end
  local empty = refusal("SELECT 1")
  assert(empty:find("the database is empty, and this handle cannot write it", 1, true) ~= nil, empty)
  local theirs = refusal("CREATE TABLE theirs (x)")
  assert(theirs:find("another program's database", 1, true) ~= nil, theirs)
  local older = refusal("PRAGMA user_version = 1")
  assert(older:find("version 1, older than version 2", 1, true) ~= nil and older:find("writable = true", 1, true) ~= nil, older)
  local newer = refusal("PRAGMA user_version = 3")
  assert(newer:find("version 3, and the steps given end at version 2", 1, true) ~= nil, newer)
  assert(ran == 0, "a step ran")
end

--- A step that commits on its own stops the steps after it and says so.
local function test_a_step_that_commits_stops_the_rest()
  local db = assert(Sqlite.memory())
  local version, why = db:migrate({ "CREATE TABLE a (x); COMMIT", "CREATE TABLE b (x)" })
  assert(version == nil and tostring(why):find("step 1 ended the transaction", 1, true) ~= nil, tostring(why))
  assert(figure(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'b'") == 0)
  assert(figure(db, "PRAGMA user_version") == 0)
  assert(db:close())
end

--- SQLite's own tables are no schema of another program's; a negative version is refused.
local function test_sqlites_own_tables_and_a_negative_version()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE gone (x); CREATE INDEX gone_x ON gone (x); INSERT INTO gone VALUES (1); ANALYZE; " ..
      "DROP TABLE gone"))
  assert(figure(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'sqlite_stat1'") == 1)
  assert(migrated(db, STEPS) == 2)
  assert(db:close())
  local negative = assert(Sqlite.memory())
  assert(negative:exec("PRAGMA user_version = -3"))
  local version, why = negative:migrate(STEPS)
  assert(version == nil and tostring(why):find("version -3", 1, true) ~= nil, tostring(why))
  assert(assert(why).code == nil)
  assert(negative:close())
end

local FRESH_FIRST <const> = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)"
local FRESH_SECOND <const> = "ALTER TABLE notes ADD COLUMN made INTEGER DEFAULT 0; CREATE INDEX notes_made ON notes (made)"
local FRESH_STEPS <const>: {Sqlite.Migration} = { FRESH_FIRST, FRESH_SECOND }
local FRESH <const> = [[
  CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER DEFAULT 0);
  CREATE INDEX notes_made ON notes(made);
]]

local function test_fresh_makes_a_new_database_once(tmp: string)
  assert(Sqlite.check_fresh(FRESH_STEPS, FRESH))
  local ran = 0
  local counted: {Sqlite.Migration} = { FRESH_FIRST, function(h: Sqlite.Handle): (true) | (nil, Failure)
    ran = ran + 1
    return h:exec(FRESH_SECOND)
  end }
  local db = assert(Sqlite.open(tmp .. "/f.db", { writable = true }))
  assert(db:migrate(counted, { fresh = FRESH }) == 2)
  assert(ran == 0, "a step ran beside fresh")
  assert(figure(db, "PRAGMA user_version") == 2)
  assert(db:run("INSERT INTO notes (body) VALUES ('x')"))
  assert(figure(db, "SELECT made FROM notes") == 0)
  -- At its version, fresh never runs again; past version 0, only the steps run.
  assert(db:migrate(counted, { fresh = "CREATE TABLE never (x)" }) == 2)
  assert(figure(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'never'") == 0)
  local older = assert(Sqlite.memory())
  assert(older:migrate({ FRESH_FIRST }) == 1)
  assert(older:migrate(counted, { fresh = "CREATE TABLE never (x)" }) == 2)
  assert(ran == 1, tostring(ran))
  assert(figure(older, "SELECT count(*) FROM sqlite_schema WHERE name = 'never'") == 0)
  assert(older:close())
  assert(db:close())
end

local function test_fresh_on_a_database_with_tables_refuses_as_the_steps_do()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE theirs (x)"))
  local version, why = db:migrate(FRESH_STEPS, { fresh = FRESH })
  assert(version == nil and tostring(why):find("holds a schema but no version", 1, true) ~= nil, tostring(why))
  assert(figure(db, "SELECT count(*) FROM sqlite_schema WHERE name = 'notes'") == 0)
  assert(db:close())
end

local function test_fresh_that_fails_changes_nothing()
  local db = assert(Sqlite.memory())
  local version, why = db:migrate(FRESH_STEPS, { fresh = "CREATE TABLE notes (x); CREATE TABLE notes (y)" })
  assert(version == nil and tostring(why):find("fresh: ", 1, true) ~= nil, tostring(why))
  assert(assert(why).code == Sqlite.ERROR, tostring(why))
  assert(figure(db, "PRAGMA user_version") == 0)
  assert(figure(db, "SELECT count(*) FROM sqlite_schema") == 0)
  local ended, ended_why = db:migrate(FRESH_STEPS, { fresh = "CREATE TABLE notes (x); COMMIT" })
  assert(ended == nil and tostring(ended_why):find("fresh ended the transaction", 1, true) ~= nil, tostring(ended_why))
  assert(db:close())
end

--- A `fresh` that differs from the steps, and a word of what
--- [`Sqlite.check_fresh`] says of it.
local record Drift
  fresh: string
  said: string
end

local function test_check_fresh_names_what_differs()
  local cases: {Drift} = {
    { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER)", said = "DEFAULT" },
    { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT, made INTEGER DEFAULT 0); " ..
      "CREATE INDEX notes_made ON notes (made)", said = "NOT NULL" },
    { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER DEFAULT 0)", said = "only the steps make: index notes_made" },
    { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER DEFAULT 0); " ..
      "CREATE UNIQUE INDEX notes_made ON notes (made)", said = "UNIQUE" },
    { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER DEFAULT 0) STRICT; " ..
      "CREATE INDEX notes_made ON notes (made)", said = "STRICT" },
    { fresh = FRESH .. "CREATE VIEW v AS SELECT 1", said = "only fresh makes: view v" },
  }
  for _, case in ipairs(cases) do
    local ok, why = Sqlite.check_fresh(FRESH_STEPS, case.fresh)
    assert(ok == nil and tostring(why):find(case.said, 1, true) ~= nil, case.said .. ": " .. tostring(why))
  end
  local failed, failed_why = Sqlite.check_fresh(FRESH_STEPS, "CREATE TABLE")
  assert(failed == nil and tostring(failed_why):find("fresh fails", 1, true) ~= nil, tostring(failed_why))
  local broken, broken_why = Sqlite.check_fresh({ "CREATE TABL x" }, "CREATE TABLE x (y)")
  assert(broken == nil and tostring(broken_why):find("the steps fail", 1, true) ~= nil, tostring(broken_why))
end

local function test_check_fresh_reads_past_case_spaces_quotes_and_renames()
  local steps: {Sqlite.Migration} = {
    "CREATE TABLE a (x INTEGER); CREATE VIEW v AS SELECT x FROM a WHERE x > 0",
    "ALTER TABLE a RENAME TO t",
    "ALTER TABLE t ADD COLUMN y TEXT CHECK (y <> '')",
  }
  assert(Sqlite.check_fresh(steps, [[
    CREATE TABLE "t" (x INTEGER, y TEXT CHECK(y<>'')); -- as the steps leave it
    CREATE VIEW v AS
      SELECT x FROM [t] WHERE x>0;
  ]]))
end

local function test_check_fresh_finds_what_the_pragmas_miss()
  local steps: {Sqlite.Migration} = {
    "CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT CHECK (x <> 'A'), " ..
      "g TEXT GENERATED ALWAYS AS (lower(x)))",
    "CREATE INDEX p_x ON p (lower(x))",
  }
  local drifts: {string} = {
    "CREATE TABLE p (id INTEGER PRIMARY KEY, x TEXT CHECK (x <> 'A'), g TEXT GENERATED ALWAYS AS (lower(x))); " ..
      "CREATE INDEX p_x ON p (lower(x))",
    "CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT CHECK (x <> 'a'), " ..
      "g TEXT GENERATED ALWAYS AS (lower(x))); CREATE INDEX p_x ON p (lower(x))",
    "CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT CHECK (x <> 'A'), " ..
      "g TEXT GENERATED ALWAYS AS (upper(x))); CREATE INDEX p_x ON p (lower(x))",
    "CREATE TABLE p (id INTEGER PRIMARY KEY AUTOINCREMENT, x TEXT CHECK (x <> 'A'), " ..
      "g TEXT GENERATED ALWAYS AS (lower(x))); CREATE INDEX p_x ON p (upper(x))",
  }
  for _, fresh in ipairs(drifts) do
    local ok, why = Sqlite.check_fresh(steps, fresh)
    assert(ok == nil and tostring(why):find("does not make the schema", 1, true) ~= nil, fresh .. ": " .. tostring(why))
  end
end

local function test_check_fresh_keeps_case_and_quoted_spaces()
  local same, same_why = Sqlite.check_fresh({ "CREATE TABLE t (x DEFAULT ABC, y)" }, "CREATE TABLE t (x DEFAULT abc, y)")
  assert(same == nil and tostring(same_why):find("DEFAULT ABC", 1, true) ~= nil, tostring(same_why))
  local spaced, spaced_why = Sqlite.check_fresh({ "CREATE TABLE t (a b)" }, 'CREATE TABLE t ("a b")')
  assert(spaced == nil and tostring(spaced_why):find('"a b"', 1, true) ~= nil, tostring(spaced_why))
  local wide, wide_why = Sqlite.check_fresh({ "CREATE TABLE t (\u{e9} INTEGER)" }, "CREATE TABLE t (\u{e9}INTEGER)")
  assert(wide == nil, tostring(wide_why))
  local ok, why = pcall(function() local _, _ = Sqlite.check_fresh({}, "CREATE TABLE t (x)") end)
  assert(not ok and tostring(why):find("no steps", 1, true) ~= nil, tostring(why))
end

local function test_fresh_with_no_steps_raises()
  local db = assert(Sqlite.memory())
  local ok, why = pcall(function() local _, _ = db:migrate({}, { fresh = "CREATE TABLE t (x)" }) end)
  assert(not ok and tostring(why):find("there are no steps", 1, true) ~= nil, tostring(why))
  assert(db:close())
end
