--- [`Sqlite.Handle.snapshot`] copies a database that others write, as
--- of one moment, to a file of its owner's alone, and leaves nothing
--- behind when it fails.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

--- The permission bits of the file at `path`.
local function bits(path: string): integer
  return assert(Fs.stat(path)).mode & 0xfff
end

--- The one integer cell `sql` returns on `db`.
local function figure(db: Sqlite.Handle, sql: string): integer
  return assert(assert(db:rows(sql))[1]):integer(1)
end

--- The names in `dir` but the database `live.db` and its side files,
--- sorted, joined by spaces.
local function names(dir: string): string
  local listed: mut {string} = {}
  for _, name in ipairs(assert(Fs.list(dir))) do
    if name:find("^live%.db") == nil then listed[#listed + 1] = name end
  end
  table.sort(listed)
  return table.concat(listed, " ")
end

--- A database at `dir/live.db` in write-ahead mode with `rows` rows in `t`.
local function live(dir: string, rows: integer): Sqlite.Handle
  local db = assert(Sqlite.open(dir .. "/live.db", { writable = true, wal = true }))
  assert(db:exec("CREATE TABLE t (x INTEGER)"))
  for k = 1, rows do assert(db:run("INSERT INTO t VALUES (?1)", { k })) end
  return db
end

local function test_a_copy_holds_the_commits_and_not_a_writers_open_transaction(tmp: string)
  local source = tmp .. "/source"
  local out = tmp .. "/out"
  assert(Fs.mkdirs(source))
  assert(Fs.mkdirs(out))
  local writer = live(source, 3)
  assert(writer:exec("BEGIN; INSERT INTO t VALUES (99)"))
  local reader = assert(Sqlite.open(source .. "/live.db"))
  local before = sys.umask(0)
  local done, why = reader:snapshot(out .. "/copy.db")
  sys.umask(before)
  assert(done, tostring(why))
  assert(writer:exec("COMMIT"))
  assert(names(out) == "copy.db", names(out))
  assert(bits(out .. "/copy.db") == 0x180, ("%o"):format(bits(out .. "/copy.db")))
  local copy = assert(Sqlite.open(out .. "/copy.db"))
  assert(figure(copy, "SELECT count(*) FROM t") == 3)
  assert(copy:close())
  assert(names(out) == "copy.db", names(out))
  assert(reader:close())
  assert(writer:close())
end

local function test_an_existing_file_is_kept_unless_replace(tmp: string)
  local db = live(tmp, 2)
  local path = tmp .. "/copy.db"
  assert(Fs.write(path, "kept"))
  local done, why = db:snapshot(path)
  assert(done == nil and assert(why).errno == sys.EEXIST, tostring(why))
  assert(assert(Fs.read(path)) == "kept")
  assert(db:snapshot(path, { replace = true, mode = 0x1a0 }))
  assert(bits(path) == 0x1a0, ("%o"):format(bits(path)))
  local copy = assert(Sqlite.open(path))
  assert(figure(copy, "SELECT count(*) FROM t") == 2)
  assert(copy:close())
  assert(db:close())
  assert(names(tmp) == "copy.db", names(tmp))
end

local function test_a_refused_copy_leaves_no_file(tmp: string)
  local db = live(tmp, 1)
  assert(db:close())
  local held = assert(Sqlite.open(tmp .. "/live.db", { reads_only = true }))
  local done, why = held:snapshot(tmp .. "/copy.db")
  assert(done == nil and tostring(why):find("VACUUM", 1, true) ~= nil, tostring(why))
  assert(held:close())
  local inside = assert(Sqlite.open(tmp .. "/live.db", { writable = true }))
  assert(inside:exec("BEGIN"))
  local again, again_why = inside:snapshot(tmp .. "/copy.db")
  assert(again == nil and tostring(again_why):find("transaction", 1, true) ~= nil, tostring(again_why))
  assert(inside:exec("ROLLBACK"))
  local missing, missing_why = inside:snapshot(tmp .. "/nowhere/copy.db")
  assert(missing == nil and assert(missing_why).errno == sys.ENOENT, tostring(missing_why))
  assert(inside:close())
  assert(names(tmp) == "", names(tmp) .. " " .. tostring(again_why))
end

local function test_the_umask_takes_no_bit_from_the_mode(tmp: string)
  local db = live(tmp, 1)
  local before = sys.umask(0x3f)
  local done, why = db:snapshot(tmp .. "/copy.db", { mode = 0x1a0 })
  sys.umask(before)
  assert(done, tostring(why))
  assert(bits(tmp .. "/copy.db") == 0x1a0, ("%o"):format(bits(tmp .. "/copy.db")))
  assert(db:close())
end

local function test_a_name_like_a_uri_is_a_file_on_an_immutable_handle(tmp: string)
  local db = live(tmp, 2)
  assert(db:close())
  local frozen = assert(Sqlite.open(tmp .. "/live.db", { immutable = true }))
  local home = assert(sys.getcwd())
  assert(sys.chdir(tmp))
  local done, why = frozen:snapshot("file:copy.db")
  assert(sys.chdir(home))
  assert(done, tostring(why))
  assert(names(tmp) == "file:copy.db", names(tmp))
  local copy = assert(Sqlite.open(tmp .. "/file:copy.db"))
  assert(figure(copy, "SELECT count(*) FROM t") == 2)
  assert(copy:close())
  assert(frozen:close())
end

local function test_a_mode_that_cannot_hold_raises(tmp: string)
  local db = live(tmp, 0)
  for _, mode in ipairs({ -1, 0x200, 0x100 }) do
    local ok, why = pcall(function() local _, _ = db:snapshot(tmp .. "/copy.db", { mode = mode }) end)
    assert(not ok and tostring(why):find("owner's read and write", 1, true) ~= nil, tostring(why))
  end
  assert(db:close())
end
