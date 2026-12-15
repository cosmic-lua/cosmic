--- [`internal.build.stamp`]: a stamp is returned only for the rows it was made for.

local Sqlite = require("cosmic.sqlite")
local Stamp = require("internal.build.stamp")
local schema = require("internal.build.schema")

--- A database of the tool's schema holding two modules, a declaration,
--- what they require, the `meta` rows a stamp's binding reads, and one
--- stamp bound to those rows.
local function stamped(): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  assert(db:exec("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) VALUES " ..
      "('a', 'a.tl', 'module', x'01', x'', x'', '', x''), ('b', 'b.tl', 'module', x'02', x'', x'', '', x'')"))
  assert(db:exec("INSERT INTO imports (path, requires) VALUES ('a', 'b')"))
  assert(db:exec("INSERT INTO decl_imports (path, requires) VALUES ('a', 'b')"))
  assert(db:exec("INSERT INTO decls (path, source) VALUES ('a.d', deflate('declared'))"))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('compiled_by', 'a compiler'), ('runtime_basis', 'a basis')"))
  local content = assert(Stamp.content(db))
  assert(db:run("INSERT INTO meta (key, value) VALUES ('stamp_of', ?1), ('stamp_coded', 'the code')",
    { { text = content } }))
  return db
end

local function test_a_stamp_bound_to_the_rows_is_answered()
  local db = stamped()
  assert(Stamp.read("stamp_coded", db) == "the code")
  assert(Stamp.read("stamp_harness", db) == nil, "a stamp the database holds no row of")
end

--- Each row a stamp is a function of is in the binding: a database whose
--- rows moved after its stamps were made, or that was handed the stamps
--- of another, gives none, and the caller works the value out.
local function test_a_stamp_is_not_answered_once_a_row_it_was_made_of_moves()
  local moves: {string} = {
    "UPDATE modules SET source_hash = x'03' WHERE path = 'b'",
    "UPDATE modules SET kind = 'main' WHERE path = 'b'",
    "INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) VALUES " ..
      "('c', 'c.tl', 'module', x'04', x'', x'', '', x'')",
    "DELETE FROM modules WHERE path = 'b'",
    "INSERT INTO imports (path, requires) VALUES ('b', 'a')",
    "DELETE FROM imports",
    "INSERT INTO decl_imports (path, requires) VALUES ('b', 'a')",
    "INSERT INTO decls (path, source) VALUES ('b', deflate('declared'))",
    "UPDATE decls SET source = deflate('declared otherwise') WHERE path = 'a.d'",
    "UPDATE meta SET value = 'another compiler' WHERE key = 'compiled_by'",
    "UPDATE meta SET value = 'another basis' WHERE key = 'runtime_basis'",
    "DELETE FROM meta WHERE key = 'compiled_by'",
  }
  for _, move in ipairs(moves) do
    local db = stamped()
    assert(db:exec(move))
    assert(Stamp.read("stamp_coded", db) == nil, "still answered after: " .. move)
  end
end

local function test_a_stamp_with_no_binding_or_another_is_not_answered()
  local unbound = stamped()
  assert(unbound:exec("DELETE FROM meta WHERE key = 'stamp_of'"))
  assert(Stamp.read("stamp_coded", unbound) == nil)
  local other = stamped()
  assert(other:exec("UPDATE meta SET value = 'another database' WHERE key = 'stamp_of'"))
  assert(Stamp.read("stamp_coded", other) == nil)
  local empty = stamped()
  assert(empty:exec("UPDATE meta SET value = '' WHERE key = 'stamp_of'"))
  assert(Stamp.read("stamp_coded", empty) == nil)
end

--- A row no stamp is made of moves no binding: a tool whose time zones or
--- roots were replaced keeps its stamps.
local function test_a_row_no_stamp_is_made_of_leaves_the_stamps()
  local db = stamped()
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('boot_hash', 'a tree')"))
  assert(db:exec("INSERT INTO zoneinfo (name, data) VALUES ('UTC', x'00')"))
  assert(Stamp.read("stamp_coded", db) == "the code")
end

--- The digest of a database's rows as a `group_concat` ordered by its own `ORDER BY` reads them, which the stamps of
--- a tool written before `content` ordered its rows in a subquery ([`Stamp.joined`]) are bound by.
local ordered_sql <const> = "SELECT lower(hex(sha256(" ..
  "coalesce((SELECT group_concat(key || '=' || value, char(10) ORDER BY key) FROM meta " ..
  "WHERE key IN ('compiled_by', 'runtime_basis')), '') || char(10, 10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || kind || ' ' || hex(source_hash), char(10) ORDER BY path) " ..
  "FROM modules), '') || char(10, 10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || requires, char(10) ORDER BY path, requires) " ..
  "FROM imports), '') || char(10, 10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || requires, char(10) ORDER BY path, requires) " ..
  "FROM decl_imports), '') || char(10, 10) || " ..
  "coalesce((SELECT group_concat(path || ' ' || hex(sha256(inflate(source))), char(10) ORDER BY path) " ..
  "FROM decls), ''))))"

--- `content` is the digest the aggregate's own `ORDER BY` gives, of no rows and of rows written out of order: a tool's
--- stamps stay bound across the change to how it is taken. Of these tables only `modules` keeps its rows in the order
--- they were written; the others keep them by their primary key.
local function test_the_content_is_of_the_rows_in_order_however_they_were_written()
  local db = assert(schema.hold(assert(Sqlite.memory())))
  local function same()
    local row = assert(db:one(ordered_sql))
    assert(Stamp.content(db) == row:text(1))
  end
  same()
  assert(db:exec("INSERT INTO modules (path, file, kind, source_hash, key, bytecode, tests, source) VALUES " ..
      "('c', 'c.tl', 'module', x'03', x'', x'', '', x''), ('a', 'a.tl', 'main', x'01', x'', x'', '', x''), " ..
      "('b', 'b.tl', 'module', x'02', x'', x'', '', x'')"))
  assert(db:exec("INSERT INTO imports (path, requires) VALUES ('b', 'c'), ('a', 'c'), ('a', 'b')"))
  assert(db:exec("INSERT INTO decl_imports (path, requires) VALUES ('c.d', 'a'), ('a.d', 'c'), ('a.d', 'b')"))
  assert(db:exec("INSERT INTO decls (path, source) VALUES ('c.d', deflate('three')), ('a.d', deflate('one'))"))
  assert(db:exec("INSERT INTO meta (key, value) VALUES ('runtime_basis', 'a basis'), ('compiled_by', 'a compiler')"))
  same()
end

--- `joined` gives the text the aggregate's own `ORDER BY` gives, over a table that keeps its rows in the order they were
--- written (a rowid table, as a working database's `zoneinfo` is), with its condition and without.
local function test_joined_rows_come_in_order_however_they_were_written()
  local db = assert(Sqlite.memory())
  assert(db:exec("CREATE TABLE zones (name TEXT PRIMARY KEY, data BLOB NOT NULL)"))
  assert(db:exec("INSERT INTO zones (name, data) VALUES ('m', x'02'), ('z', x'03'), ('a', x'01'), ('b', x'04')"))
  local cases: {{string}} = {
    { Stamp.joined("name || ' ' || hex(data)", "zones", "name"),
      "coalesce((SELECT group_concat(name || ' ' || hex(data), char(10) ORDER BY name) FROM zones), '')" },
    { Stamp.joined("name", "zones", "name", "name <> 'm'"),
      "coalesce((SELECT group_concat(name, char(10) ORDER BY name) FROM zones WHERE name <> 'm'), '')" },
    { Stamp.joined("name", "zones", "name", "name = 'none'"), "''" },
  }
  for _, case in ipairs(cases) do
    local got = assert(db:one("SELECT " .. case[1]!))
    local want = assert(db:one("SELECT " .. case[2]!))
    assert(got:text(1) == want:text(1), case[1])
  end
  assert((assert(db:one("SELECT " .. Stamp.joined("name", "zones", "name")))):text(1) == "a\nb\nm\nz")
end
