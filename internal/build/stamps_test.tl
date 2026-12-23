--- [`internal.build.stamps`]' `fill` writes stamps only where the code working
--- them out is the code the database carries.

local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local schema = require("internal.build.schema")
local stamps = require("internal.build.stamps")

--- A database of the tool's schema that carries internal.build.stamps and
--- records the stamping code's identity as `stamper`, or none where it is nil.
local function carrying(stamper?: string): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  assert(db:exec("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
      "VALUES ('internal.build.stamps', '', 'module', 'hash', x'', x'', '', x'')"))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('stamp_coded', 'left by another writer')"))
  if stamper ~= nil then
    assert(db:run("INSERT INTO meta (key, value) VALUES ('stamper', ?1)", { { text = stamper } }))
  end
  return db
end

--- The rows of `db`'s `meta` that are stamps, as `key=value` lines.
local function stamps_of(db: Sqlite.Handle): string
  local rows = assert(db:rows("SELECT key || '=' || value FROM meta WHERE key LIKE 'stamp!_%' ESCAPE '!' ORDER BY key"))
  local lines: mut {string} = {}
  for i, row in ipairs(rows) do
    lines[i] = row:text(1)
  end
  return table.concat(lines, "\n")
end

--- A stale tool rebuilding a tree whose stamping code moved runs the old
--- code: a stamp it worked out would be trusted by the tool it writes,
--- which carries the new. It writes none, and takes out any that were
--- there. A database that records no stamping code is held to be another's.
local function test_a_writer_whose_stamping_code_is_not_the_databases_writes_no_stamp()
  local cases: {{string:string}} = { { db = "same", running = "another" }, { db = "same" }, { running = "same" }, {} }
  for _, case in ipairs(cases) do
    local db = carrying(case["db"])
    assert(stamps.fill(db, carrying(case["running"])))
    assert(stamps_of(db) == "", stamps_of(db))
  end
end

--- The same stamping code's identity, which is of code text, lets a tool
--- stamp the tree it rebuilds: the rows are bound (`stamp_of`), and what
--- was there is replaced.
local function test_a_writer_whose_stamping_code_is_the_databases_binds_its_stamps()
  local db = carrying("same")
  assert(stamps.fill(db, carrying("same")))
  local bound = assert(Stamp.read(Stamp.of, db), stamps_of(db))
  assert(bound == assert(Stamp.content(db)))
  assert(Stamp.read("stamp_coded", db) ~= "left by another writer", stamps_of(db))
end

--- A tool that runs the code the database carries stamps it whatever name of that code either records: after an edit to
--- how the stamping code's identity is taken, the running tool's is by the older definition.
local function test_a_writer_known_to_run_the_databases_code_stamps_it_under_any_name()
  local db = carrying("a name no running binary records")
  assert(stamps.fill_own(db))
  local bound = assert(Stamp.read(Stamp.of, db), stamps_of(db))
  assert(bound == assert(Stamp.content(db)))
  assert(Stamp.read("stamp_coded", db) ~= "left by another writer", stamps_of(db))
end

--- A database that does not carry the stamping code is no tool's: nothing
--- says the code here is what would read its stamps.
local function test_a_database_without_the_stamping_code_is_not_stamped()
  local db, running = carrying("same"), carrying("same")
  assert(db:exec("DELETE FROM modules WHERE path = 'internal.build.stamps'"))
  assert(stamps.fill(db, running))
  assert(stamps_of(db) == "", stamps_of(db))
  assert(stamps.fill_own(db))
  assert(stamps_of(db) == "", stamps_of(db))
end
