--- [`shared_sqlite.mend`]: a shared cache is emptied only where its own pages prove it damaged.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local shared_sqlite = require("internal.build.shared_sqlite")

--- What SQLite says of a file whose pages are damaged, as a cache's failure repeats it.
local MALFORMED <const> = "sqlite: database disk image is malformed"

--- A cache at `path` of several pages, its bytes returned.
local function filled(path: string): string
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE compiled_v2 (body TEXT)"))
  assert(db:exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) " ..
      "INSERT INTO compiled_v2 SELECT printf('%0200d', i) FROM n"))
  assert(db:close())
  return (assert(Fs.read(path)))
end

local function test_a_damaged_file_is_emptied(tmp: string)
  local path = tmp .. "/cache.db"
  local bytes = filled(path)
  assert(Fs.write(path, bytes:sub(1, 4096) .. string.rep("\xff", #bytes - 4096)))
  local damaged = assert(Sqlite.open(path))
  local rows, why = damaged:rows("SELECT count(*) FROM compiled_v2")
  assert(rows == nil)
  assert(damaged:close())
  local said = shared_sqlite.mend(path, tostring(why))
  assert(said:find("now empty", 1, true) ~= nil, "SQLite's words are not those mend looks for: " .. tostring(why))
  local db = assert(Sqlite.open(path))
  assert(#assert(db:rows("SELECT name FROM sqlite_schema")) == 0)
  assert(db:close())
end

--- An index that does not match its table, as a page lost from a write leaves it, is damage too: every page of the file
--- reads, and a write fails.
local function test_a_cache_whose_index_is_behind_its_table_is_emptied(tmp: string)
  local path = tmp .. "/cache.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE compiled_v2 (key INTEGER PRIMARY KEY, used); CREATE INDEX by_use ON compiled_v2 (used); " ..
      "INSERT INTO compiled_v2 VALUES (1, 10), (2, 20)"))
  local root = assert(assert(db:rows("SELECT rootpage FROM sqlite_schema WHERE name = 'by_use'"))[1]):integer(1)
  assert(db:close())
  local before = assert(Fs.read(path))
  db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("UPDATE compiled_v2 SET used = 30 WHERE key = 1"))
  assert(db:close())
  local bytes = assert(Fs.read(path))
  local at = (root - 1) * 4096
  assert(Fs.write(path, bytes:sub(1, at) .. before:sub(at + 1, at + 4096) .. bytes:sub(at + 4097)))
  db = assert(Sqlite.open(path, { writable = true }))
  local updated, why = db:exec("UPDATE compiled_v2 SET used = 40 WHERE key = 1")
  assert(not updated)
  assert(db:close())
  local said = shared_sqlite.mend(path, tostring(why))
  assert(said:find("now empty", 1, true) ~= nil, tostring(why) .. said)
end

--- What may be another program's stays, and the user is told: a file that is no database, a database damaged so that its
--- schema does not read, and one that holds a table no cache has.
local function test_a_file_not_proven_a_cache_is_left_and_told_of(tmp: string)
  local path = tmp .. "/cache.db"
  local bytes = filled(path)
  local other = assert(Sqlite.open(tmp .. "/other.db", { writable = true, wal = true }))
  assert(other:exec("CREATE TABLE sqliteNotes (body TEXT); CREATE TABLE compiled_v2 (body TEXT); " ..
      "INSERT INTO sqliteNotes SELECT zeroblob(9000)"))
  assert(other:close())
  local notes = assert(Fs.read(tmp .. "/other.db"))
  local schema = bytes:find("CREATE TABLE", 1, true) or 1
  for name, text in pairs({
      header = ("\xff"):rep(100) .. bytes:sub(101),
      blank = ("\0"):rep(4096) .. bytes:sub(4097),
      schema = bytes:sub(1, schema - 1) .. "CRXATE TABLE" .. bytes:sub(schema + 12),
      notes = notes:sub(1, 4096) .. ("\xff"):rep(#notes - 4096),
  }) do
    assert(Fs.write(path, text))
    local db, why = shared_sqlite.open(path, function(db: Sqlite.Handle): boolean, string
      local rows, rows_why = db:rows("SELECT count(*) FROM compiled_v2")
      return rows ~= nil, tostring(rows_why)
    end)
    assert(db == nil, name .. " opened")
    assert(shared_sqlite.mend(path, why) == "; if nothing else uses " .. path .. ", remove it, and a run makes it again",
      name .. ": " .. why)
    assert(assert(Fs.read(path)) == text, name .. " was touched")
  end
end

--- A failure that says so of a sound file (another run has mended it since), any other failure, a file that is no
--- database, one another run is mending, and a link are each left as they are.
local function test_what_is_not_proven_damaged_is_left(tmp: string)
  local path = tmp .. "/cache.db"
  local bytes = filled(path)
  assert(shared_sqlite.mend(path, MALFORMED) == "" and assert(Fs.read(path)) == bytes, "a sound cache was emptied")
  local broken = bytes:sub(1, 4096) .. string.rep("\xff", #bytes - 4096)
  assert(Fs.write(path, broken))
  assert(shared_sqlite.mend(path, "database is locked") == "" and assert(Fs.read(path)) == broken)
  local holding = assert(sys.open(path .. ".mend", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(holding, "exclusive"))
  assert(shared_sqlite.mend(path, MALFORMED) == "" and assert(Fs.read(path)) == broken, "two mended at once")
  assert(sys.close(holding))
  assert(Fs.remove(path .. ".mend"))
  assert(sys.mkdir(path .. ".mend", 0x1c0))
  assert(shared_sqlite.mend(path, MALFORMED):find("remove it", 1, true) ~= nil and assert(Fs.read(path)) == broken,
    "mended without its lock")
  assert(sys.rmdir(path .. ".mend"))
  assert(Fs.write(path, bytes))
  local writer = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("BEGIN EXCLUSIVE"))
  assert(shared_sqlite.mend(path, MALFORMED) == "", "a cache another process has locked was called damaged")
  assert(writer:exec("ROLLBACK"))
  assert(writer:close())
  assert(Fs.write(path, broken))
  assert(sys.symlink(path, tmp .. "/link.db"))
  assert(shared_sqlite.mend(tmp .. "/link.db", MALFORMED) == "" and assert(Fs.read(path)) == broken)
  local other = string.rep("not a database ", 512)
  assert(Fs.write(tmp .. "/other.db", other))
  assert(shared_sqlite.mend(tmp .. "/other.db", MALFORMED):find("remove it", 1, true) ~= nil and assert(Fs.read(tmp .. "/other.db")) == other)
end
