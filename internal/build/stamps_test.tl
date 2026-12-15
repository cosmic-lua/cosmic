--- [`internal.build.stamps`]' `fill` writes stamps only where the code working
--- them out is the code the database carries.

local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local schema = require("internal.build.schema")
local stamps = require("internal.build.stamps")

--- A database of the tool's schema that carries internal.build.stamps, whose
--- source hashes to `own`, and a module it requires, whose source hashes
--- to `required`; and a module nothing of it requires, hashing to `other`.
local function carrying(own: string, required: string, other: string): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  local hashes: {string:string} = { ["internal.build.stamps"] = own, ["internal.build.required"] = required, ["internal.build.other"] = other }
  for path, hash in pairs(hashes) do
    assert(db:run("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) " ..
        "VALUES (?1, '', 'module', ?2, x'', x'', '', x'')", { { text = path }, { text = hash } }))
  end
  assert(db:exec("INSERT INTO imports (path, requires) VALUES ('internal.build.stamps', 'internal.build.required')"))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('stamp_coded', 'left by another writer')"))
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
--- there.
local function test_a_writer_whose_stamping_code_is_not_the_databases_writes_no_stamp()
  for _, running in ipairs({ carrying("1", "another", "3"), carrying("another", "2", "3") }) do
    local db = carrying("1", "2", "3")
    assert(stamps.fill(db, running))
    assert(stamps_of(db) == "", stamps_of(db))
  end
end

--- An edit outside the stamping code leaves a tool free to stamp the
--- tree it rebuilds: the rows are bound (`stamp_of`), and what was there
--- is replaced.
local function test_a_writer_whose_stamping_code_is_the_databases_binds_its_stamps()
  local db = carrying("1", "2", "3")
  assert(stamps.fill(db, carrying("1", "2", "another")))
  local bound = assert(Stamp.read(Stamp.of, db), stamps_of(db))
  assert(bound == assert(Stamp.content(db)))
  assert(Stamp.read("stamp_coded", db) ~= "left by another writer", stamps_of(db))
end

--- A database that does not carry the stamping code is no tool's: nothing
--- says the code here is what would read its stamps.
local function test_a_database_without_the_stamping_code_is_not_stamped()
  local db, running = carrying("1", "2", "3"), carrying("1", "2", "3")
  for _, each in ipairs({ db, running }) do
    assert(each:exec("DELETE FROM modules WHERE path = 'internal.build.stamps'"))
  end
  assert(stamps.fill(db, running))
  assert(stamps_of(db) == "", stamps_of(db))
end

--- Where both record the stamping code's identity (`stamper`), which is of code text, it decides: the same identity
--- over sources that differ (an edit to a comment) stamps, and another identity over the same sources does not.
local function test_the_stamping_codes_identity_decides_where_both_record_it()
  local function recording(db: Sqlite.Handle, stamper: string): Sqlite.Handle
    assert(db:run("INSERT INTO meta (key, value) VALUES ('stamper', ?1)", { { text = stamper } }))
    return db
  end
  local db = recording(carrying("1", "2", "3"), "same")
  assert(stamps.fill(db, recording(carrying("commented", "2", "3"), "same")))
  assert(Stamp.read(Stamp.of, db) ~= nil, stamps_of(db))
  db = recording(carrying("1", "2", "3"), "same")
  assert(stamps.fill(db, recording(carrying("1", "2", "3"), "another")))
  assert(stamps_of(db) == "", stamps_of(db))
  -- A binary written before the identity was recorded is held to the sources, as before.
  db = recording(carrying("1", "2", "3"), "same")
  assert(stamps.fill(db, carrying("commented", "2", "3")))
  assert(stamps_of(db) == "", stamps_of(db))
end
