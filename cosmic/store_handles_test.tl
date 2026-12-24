local Array = require("cosmic.array")
--- The cases of cosmic/store_test.tl that read the store beyond their
--- module's closure, through [`Store.databases()`]: the handles it hands
--- out, the binary's own database among them, and the binary's alone
--- inside [`Store.alone`] (cosmic/store_tool_test.tl starts this program).

local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local SqliteFixture = require("internal.build.sqlite_fixture")
local Test = require("cosmic.test")

--- `store`: [`Store.databases()`] hands handles to every module's rows.
Test.policy{ grants = { { path = "o/cosmic.db", letters = "r" } } }

--- A path is a filename, never a URI: one whose `vfs=` would pick a
--- VFS of its own names no file, and nothing is attached.
local function test_attaching_a_uri_is_refused(tmp: string)
  local path = tmp .. "/real.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (v TEXT)"))
  assert(db:close())
  local before = #Store.databases()
  assert(Store.attach(path, { unchecked_bytecode = true }))
  assert(#Store.databases() == before + 1)
  local ok, trouble = Store.attach("file:" .. path .. "?vfs=unix", { unchecked_bytecode = true })
  assert(not ok, "attached a URI")
  assert(tostring(trouble):sub(1, 5) == "file:", tostring(trouble))
  assert(#Store.databases() == before + 1)
end

--- The binary's own connection knows the functions every handle does,
--- so a query reads a module's deflated source back the way
--- [`Store.source`] does.
local function test_the_binary_s_database_inflates_its_source()
  local databases = Store.databases()
  local binary = Array.at(databases, #databases)
  local rows = assert(binary:rows(
    "SELECT CAST(inflate(source) AS TEXT) FROM modules WHERE path = 'cosmic.store'"))
  assert(#rows == 1 and rows[1]:text(1) == assert(Store.source("cosmic.store")),
    "the query and Store.source read the same text")
end

--- [`Store.paths`] lists the file of each database the store searches and
--- the `-wal` and `-shm` beside it, and nothing else.
local function test_paths_lists_the_stores_files_and_their_siblings(tmp: string)
  local path = tmp .. "/listed.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (v TEXT)"))
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  -- The one attached last is searched first. The tmp directory may be
  -- reached through a link, so its name is matched by its tail.
  local listed = Store.paths()
  local first = Array.at(listed, 1)
  assert(first:sub(-#"/listed.db") == "/listed.db", first)
  assert(Array.at(listed, 2) == first .. "-wal", "its write-ahead log")
  assert(Array.at(listed, 3) == first .. "-shm", "its shared memory")
  local count = #listed
  assert(count == 3 * #Store.databases(), "three files to each database, no other")
end

--- Asserts a call failed as a store handle's refusal does: nil or false,
--- and why.
--- Asserts that `db` refuses to run `sql`, saying why.
local function refused(db: Sqlite.Handle, sql: string)
  local ran, why = db:exec(sql)
  assert(not ran, "not refused: " .. sql)
  assert(why.message ~= "", "a refusal says why")
end

--- A borrowed handle on a store database reads, and nothing else: a
--- read-only open still leaves a connection a writable temp schema and
--- ATTACH, and a temp `modules` stands in front of the rows `require`
--- loads: a planted row would replace [`cosmic.compress`] for every later
--- require, and a temp view of that name would end the process at the
--- next one. Each is refused, and require is unaffected.
local function test_a_store_database_handle_only_reads()
  local databases = Store.databases()
  assert(#databases >= 1, "the store searches the binary's own database")
  for _, db in ipairs(databases) do
    refused(db, "CREATE TEMP TABLE modules (path TEXT, bytecode BLOB, kind TEXT)")
    refused(db, "CREATE TEMP VIEW modules AS SELECT 1 AS path")
    refused(db, "CREATE TEMP TRIGGER t AFTER INSERT ON meta BEGIN SELECT 1; END")
    refused(db, "ATTACH DATABASE ':memory:' AS other")
    refused(db, "INSERT INTO meta (key, value) VALUES ('planted', 'x')")
    refused(db, "PRAGMA query_only = 0")
    refused(db, "BEGIN")
    local statement = assert(SqliteFixture.prepare(db.connection, "SELECT count(*) FROM modules"))
    assert(statement:step_result() == "row")
    statement:finalize()
    -- A PRAGMA that reads runs, and so does a read of the clock, which goes through the store's own VFS.
    for _, sql in ipairs({ "PRAGMA table_info(modules)", "SELECT 1 WHERE julianday('now') > 2460000" }) do
      local reads = assert(SqliteFixture.prepare(db.connection, sql))
      assert(reads:step_result() == "row", sql)
      reads:finalize()
    end
  end
  local Compress = require("cosmic.compress")
  local packed = assert(Compress.encode("zlib", "unaffected"))
  assert(assert(Compress.decode("zlib", packed, { max_bytes = 10 })) == "unaffected")
  assert(Store.bytecode("cosmic.compress"))
end

--- Inside `alone` only the binary's own database is searched, nothing
--- can be attached or set aside again, and every database is back
--- after it, whether the function returned or raised.
local function test_alone_searches_only_the_binarys_own_database()
  local before = #Store.databases()
  assert(before >= 2, "a test's tree is attached ahead of the binary's")
  local inside: integer = 0
  local attached: boolean = true
  local nested: boolean = true
  Store.alone(function()
    inside = #Store.databases()
    local attach_ran, _ = pcall(function()
      local _, _ = Store.attach("/nonexistent/cosmic.db", { unchecked_bytecode = true })
    end)
    attached = attach_ran
    nested = pcall(Store.alone, function() end) -- checked: alternatives_as_value
  end)
  assert(inside == 1, tostring(inside))
  assert(not attached and not nested)
  assert(#Store.databases() == before)
  local ok, trouble = pcall(function(): string
    Store.alone(function() error("boom", 0) end)
    return ""
  end)
  assert(not ok and trouble == "boom", tostring(trouble))
  assert(#Store.databases() == before)
  -- More results than a C function has free slots are dropped, not kept.
  local many = assert(load("local t = {} for i = 1, 100 do t[i] = i end " ..
      "return table.unpack(t)"))
  Store.alone(many) -- checked: not_assignable
  assert(#Store.databases() == before)
  assert(Store.meta("runtime_basis") ~= nil)
end

--- [`Store.holds`] tells a module the binary has a row of from a name it has none of, where [`Store.source`] returns
--- a nil and a message in both cases.
local function test_holds_tells_a_held_module_from_an_absent_one()
  local holds, why = Store.holds("cosmic.store")
  assert(holds == true, tostring(why))
  local held, trouble = Store.holds("cosmic.no_such_module")
  assert(held == false and trouble == nil, tostring(trouble))
end

--- [`Store.stub`] reads the stub the binary carries for a module no declaration names, as a query of its own
--- database does, and tells a name it carries no such stub of.
local function test_stub_reads_a_modules_stub()
  local databases = Store.databases()
  local binary = Array.at(databases, #databases)
  local rows = assert(binary:rows("SELECT path, inflate(source) FROM stubs " ..
      "WHERE path NOT IN (SELECT path FROM decls) ORDER BY path LIMIT 1"))
  local row = assert(rows[1], "the binary carries no stub")
  local stub, why = Store.stub(row:text(1))
  assert(stub == row:bytes(2), tostring(why))
  local none, trouble = Store.stub("cosmic.no_such_module")
  assert(none == false and trouble == nil, tostring(trouble))
end

--- The tool's own database carries stamps of its own rows ([`Store.stamped`]).
local function test_the_tool_is_stamped()
  assert(Store.stamped() == true, "the tool's stamps are not of its rows")
end
