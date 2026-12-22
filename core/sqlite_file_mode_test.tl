--- [`Sqlite.open`]'s `mode` keeps a database file, and the `-wal` and
--- `-shm` files beside it, at the bits given.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local fork_status_of = require("internal.build.fork_fixture").status_of
local process = require("internal.cosmic.process")

--- The permission bits of the file at `path`.
local function bits(path: string): integer
  return assert(Fs.stat(path)).mode & 0xfff
end

--- The one integer cell `sql` returns on `db`.
local function figure(db: Sqlite.Handle, sql: string): integer
  return assert(assert(db:rows(sql))[1]):integer(1)
end

--- Whether calling `f` raises an error that holds `wanted`.
local function raises_saying(wanted: string, f: function())
  local ok, why = pcall(f)
  assert(not ok, "it did not raise")
  assert(tostring(why):find(wanted, 1, true) ~= nil, tostring(why))
end

local function test_a_new_file_and_its_wal_files_take_the_mode(tmp: string)
  local path = tmp .. "/private.db"
  -- The umask takes no bit from `mode`, and gives none it lacks.
  local before = sys.umask(0x3f)
  local db, why = Sqlite.open(path, { writable = true, mode = 0x1a0, wal = true })
  sys.umask(before)
  assert(db ~= nil, tostring(why))
  assert(db:exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
  assert(bits(path) == 0x1a0, ("%o"):format(bits(path)))
  assert(bits(path .. "-wal") == 0x1a0, ("%o"):format(bits(path .. "-wal")))
  assert(bits(path .. "-shm") == 0x1a0, ("%o"):format(bits(path .. "-shm")))
  assert(db:close())
end

local function test_an_existing_file_and_its_wal_files_are_set_to_the_mode(tmp: string)
  local path = tmp .. "/shared.db"
  local before = sys.umask(0x12)
  local db = assert(Sqlite.open(path, { writable = true, wal = true }))
  assert(db:exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
  sys.umask(before)
  assert(bits(path) == 0x1a4 and bits(path .. "-wal") == 0x1a4, ("%o"):format(bits(path)))
  -- Another handle keeps the -wal and -shm files there while this opens.
  local again = assert(Sqlite.open(path, { writable = true, mode = 0x180 }))
  assert(bits(path) == 0x180, ("%o"):format(bits(path)))
  assert(bits(path .. "-wal") == 0x180, ("%o"):format(bits(path .. "-wal")))
  assert(bits(path .. "-shm") == 0x180, ("%o"):format(bits(path .. "-shm")))
  assert(figure(again, "SELECT count(*) FROM t") == 1)
  assert(again:close())
  assert(db:close())
end

--- A second open with `mode`, whether the files have its bits already
--- or are set to them, leaves the write lock the first handle holds:
--- another process still finds the database locked, so no commit of
--- either is lost. The other process is a copy of this one made before
--- either handle opens, since SQLite's record of the locks its process
--- holds is copied with it.
local function test_a_second_open_with_mode_keeps_the_locks_of_the_first(tmp: string)
  for _, mode in ipairs({ 0x180, 0x1a0 }) do
    local path = ("%s/locked-%x.db"):format(tmp, mode)
    local said = assert(sys.pipe())
    local go = assert(sys.pipe())
    local pid, why = process.fork(false)
    if pid == 0 then
      local _, _ = sys.close(go.writer)
      local _, _ = sys.close(said.reader)
      local _, _ = sys.read(go.reader, 1)
      local other, other_why = Sqlite.open(path, { writable = true, wait = 0 })
      local answer = tostring(other_why)
      if other ~= nil then
        local wrote, wrote_why = other:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES ('other'); COMMIT")
        answer = if wrote then "wrote" else tostring(wrote_why) end
      end
      local _, _ = sys.write(said.writer, answer)
      sys.exit(0)
    end
    assert(pid ~= nil, why)
    assert(sys.close(said.writer))
    assert(sys.close(go.reader))
    local first = assert(Sqlite.open(path, { writable = true, mode = 0x180, wal = true }))
    assert(first:exec("CREATE TABLE t (x); BEGIN IMMEDIATE; INSERT INTO t VALUES ('first')"))
    local second = assert(Sqlite.open(path, { writable = true, mode = mode }))
    assert(bits(path .. "-shm") == mode, ("%o"):format(bits(path .. "-shm")))
    assert(sys.write(go.writer, "g"))
    assert(sys.close(go.writer))
    local answer = sys.read(said.reader, 200)
    assert(sys.close(said.reader))
    assert(fork_status_of(pid) == 0)
    assert(tostring(answer):find("database is locked", 1, true) ~= nil, tostring(answer))
    assert(first:exec("COMMIT"))
    assert(figure(second, "SELECT count(*) FROM t") == 1)
    assert(second:close())
    assert(first:close())
  end
end

local function test_a_missing_file_without_create_is_not_made(tmp: string)
  local path = tmp .. "/missing.db"
  local db, why = Sqlite.open(path, { writable = true, create = false, mode = 0x180 })
  assert(db == nil, "it opened: " .. tostring(why))
  assert(not assert(Fs.status(path)).exists, "it made the file")
end

local function test_a_link_is_not_followed_to_make_a_file(tmp: string)
  local path = tmp .. "/linked.db"
  assert(sys.symlink(tmp .. "/target.db", path))
  -- The link's target is missing: the exclusive create refuses the name
  -- rather than make the target, and the chmod of the dangling link fails.
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180 })
  assert(db == nil, "it opened: " .. tostring(why))
  assert(not assert(Fs.status(tmp .. "/target.db")).exists, "it made the link's target")
end

local function test_side_files_left_without_their_database_take_the_mode(tmp: string)
  local path = tmp .. "/stale.db"
  local before = sys.umask(0x12)
  assert(Fs.write(path .. "-shm", string.rep("\0", 32768)))
  assert(Fs.write(path .. "-wal", ""))
  sys.umask(before)
  local db = assert(Sqlite.open(path, { writable = true, mode = 0x1b0, wal = true }))
  assert(db:exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
  for _, name in ipairs({ path, path .. "-wal", path .. "-shm" }) do
    assert(bits(name) == 0x1b0, name .. " " .. ("%o"):format(bits(name)))
  end
  assert(db:close())
end

local function test_a_side_file_that_is_a_link_is_refused(tmp: string)
  local path = tmp .. "/side.db"
  local victim = tmp .. "/victim"
  assert(Fs.write(victim, "", 0x1a4))
  assert(sys.symlink(victim, path .. "-journal"))
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180 })
  assert(db == nil and tostring(why):find("side.db-journal", 1, true) ~= nil, tostring(why))
  assert(bits(victim) == 0x1a4, ("%o"):format(bits(victim)))
end

local function test_a_side_file_that_is_no_regular_file_is_refused(tmp: string)
  local path = tmp .. "/side.db"
  assert(Fs.mkdirs(path .. "-shm"))
  assert(sys.chmod(path .. "-shm", 0x1ed))
  local db, why = Sqlite.open(path, { writable = true, mode = 0x180 })
  assert(db == nil and tostring(why):find("side.db-shm", 1, true) ~= nil, tostring(why))
  assert(bits(path .. "-shm") == 0x1ed, ("%o"):format(bits(path .. "-shm")))
end

local function test_side_files_beside_a_linked_database_take_the_mode(tmp: string)
  local real = tmp .. "/real.db"
  local before = sys.umask(0x12)
  local held = assert(Sqlite.open(real, { writable = true, wal = true }))
  assert(held:exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
  sys.umask(before)
  assert(sys.symlink(real, tmp .. "/link.db"))
  local db = assert(Sqlite.open(tmp .. "/link.db", { writable = true, mode = 0x180 }))
  for _, name in ipairs({ real, real .. "-wal", real .. "-shm" }) do
    assert(bits(name) == 0x180, name .. " " .. ("%o"):format(bits(name)))
  end
  assert(db:close())
  assert(held:close())
end

local function test_what_is_no_database_file_is_left_as_it_is(tmp: string)
  local dir = tmp .. "/dir.db"
  assert(Fs.mkdirs(dir))
  assert(sys.chmod(dir, 0x1ed))
  local db, why = Sqlite.open(dir, { writable = true, mode = 0x180 })
  assert(db == nil and why.code ~= nil, tostring(why))
  assert(bits(dir) == 0x1ed, ("%o"):format(bits(dir)))
  -- A missing directory, and a missing file without create, fail as the open does, with SQLite's code.
  local nowhere, nowhere_why = Sqlite.open(tmp .. "/nowhere/x.db", { writable = true, mode = 0x180 })
  assert(nowhere == nil and nowhere_why.code ~= nil, tostring(nowhere_why))
  local gone = tmp .. "/gone.db"
  assert(Fs.write(gone .. "-wal", "", 0x1a4))
  local absent, absent_why = Sqlite.open(gone, { writable = true, create = false, mode = 0x180 })
  assert(absent == nil and absent_why.code ~= nil, tostring(absent_why))
  assert(bits(gone .. "-wal") == 0x1a4, ("%o"):format(bits(gone .. "-wal")))
end

local function test_a_mode_that_cannot_hold_raises(tmp: string)
  local path = tmp .. "/m.db"
  raises_saying("0 to 0x1ff", function() local _, _ = Sqlite.open(path, { writable = true, mode = 0x200 }) end)
  raises_saying("0 to 0x1ff", function() local _, _ = Sqlite.open(path, { writable = true, mode = -1 }) end)
  raises_saying("owner's read and write", function() local _, _ = Sqlite.open(path, { writable = true, mode = 0x100 }) end)
  raises_saying("only with writable", function() local _, _ = Sqlite.open(path, { mode = 0x180 }) end)
  raises_saying("temporary database", function() local _, _ = Sqlite.open(":memory:", { writable = true, mode = 0x180 }) end)
  raises_saying("temporary database", function() local _, _ = Sqlite.open("", { writable = true, mode = 0x180 }) end)
  assert(not assert(Fs.status(path)).exists, "a refused open made the file")
end
