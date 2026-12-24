--- [`Sqlite.Handle.erase`]: a database emptied in place, its pages damaged or not, under SQLite's own locks.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")

--- A database at `path` of many pages, closed.
local function filled(path: string)
  local db = assert(Sqlite.open(path, { writable = true, wal = true }))
  assert(db:exec("CREATE TABLE t (body TEXT); CREATE INDEX t_body ON t (body)"))
  assert(db:exec("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500) " ..
      "INSERT INTO t SELECT printf('%0200d', i) FROM n"))
  assert(db:close())
end

--- How many objects the schema of `db` has.
local function objects(db: Sqlite.Handle): integer
  return assert(assert(db:rows("SELECT count(*) FROM sqlite_schema"))[1]):integer(1)
end

--- Every page past the first is overwritten, so no query of the table reads it, nor does a DROP; the erased file is the same file,
--- sound, and takes a new schema.
local function test_erase_empties_a_damaged_file_in_place(tmp: string)
  local path = tmp .. "/damaged.db"
  filled(path)
  local bytes = assert(Fs.read(path))
  assert(Fs.write(path, bytes:sub(1, 4096) .. string.rep("\xff", #bytes - 4096)))
  local inode = assert(Fs.stat(path)).ino
  local db = assert(Sqlite.open(path, { writable = true, create = false }))
  local read, why = db:rows("SELECT count(*) FROM t")
  assert(read == nil and why.code == Sqlite.CORRUPT, tostring(why))
  assert(db:erase())
  assert(objects(db) == 0)
  assert(assert(assert(db:rows("PRAGMA integrity_check"))[1]):text(1) == "ok")
  assert(db:exec("CREATE TABLE t (other INTEGER)"))
  assert(db:close())
  assert(assert(Fs.stat(path)).ino == inode, "the file was replaced")
end

--- A handle that erased goes on as any other: what it does next is no erasure.
local function test_erase_leaves_a_working_handle(tmp: string)
  local path = tmp .. "/kept.db"
  filled(path)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(#assert(db:rows("SELECT body FROM t WHERE body = ?1", { "x" })) == 0)
  assert(db:erase())
  assert(db:exec("CREATE TABLE u (a); INSERT INTO u VALUES (1)"))
  assert(db:exec("VACUUM"))
  assert(objects(db) == 1, "a later VACUUM erased again")
  assert(db:close())
end

--- Another connection that has the file open reads the emptied one after, and one that is writing keeps it: the erase
--- is refused as busy.
local function test_erase_keeps_to_the_locks(tmp: string)
  local path = tmp .. "/shared.db"
  filled(path)
  local other = assert(Sqlite.open(path, { writable = true }))
  assert(other:exec("BEGIN IMMEDIATE"))
  local db = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = Clock.ms(1) }))
  local erased, why = db:erase()
  assert(not erased and why.code == Sqlite.BUSY, tostring(why))
  assert(objects(db) == 2, "a refused erase emptied it")
  assert(other:exec("COMMIT"))
  assert(db:erase())
  assert(objects(other) == 0, "the other connection does not see it")
  assert(other:close())
  assert(db:close())
end

local function test_erase_is_refused_in_a_transaction_and_read_only(tmp: string)
  local path = tmp .. "/held.db"
  filled(path)
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("BEGIN"))
  assert(not db:erase())
  assert(db:exec("ROLLBACK"))
  assert(objects(db) == 2)
  assert(db:close())
  local reader = assert(Sqlite.open(path))
  assert(not reader:erase())
  assert(objects(reader) == 2)
  assert(reader:close())
end
