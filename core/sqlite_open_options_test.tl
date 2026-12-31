--- How [`cosmic.sqlite`] waits at a lock and sets a file's journal as it
--- opens it: `busy_timeout_ns`, `wal` and `synchronous`, and [`Sqlite.Handle.wal`];
--- and what it says of a file it does not open.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local SqliteFixture = require("internal.build.sqlite_fixture")

local answer = SqliteFixture.answer

local figure = SqliteFixture.figure

local raises_saying = SqliteFixture.raises_saying

local function test_a_file_opens_to_keep_every_commit(tmp: string)
  for _, wal in ipairs({ false, true }) do
    local db <close> = assert(Sqlite.open(("%s/%s.db"):format(tmp, tostring(wal)), { writable = true, wal = wal }))
    assert(figure(db, "PRAGMA synchronous") == 3)
  end
end

local function test_a_file_opens_in_wal_mode_with_its_synchronous(tmp: string)
  local db = assert(Sqlite.open(tmp .. "/w.db", { writable = true, wal = true, synchronous = "normal" }))
  assert(answer(db, "PRAGMA journal_mode") == "wal")
  assert(figure(db, "PRAGMA synchronous") == 1)
  assert(db:close())
  -- Opened again with no options, the file is still in WAL mode.
  local again = assert(Sqlite.open(tmp .. "/w.db", { writable = true, synchronous = "full" }))
  assert(answer(again, "PRAGMA journal_mode") == "wal")
  assert(figure(again, "PRAGMA synchronous") == 2)
  assert(again:wal())
  assert(again:close())
end

--- A handle that has its database alone keeps a log with no `-shm` file, and others wait for its close.
local function test_an_exclusive_handle_has_its_file_alone(tmp: string)
  local path = tmp .. "/alone.db"
  for _, wal in ipairs({ true, false }) do
    local db <close> = assert(Sqlite.open(path, { writable = true, exclusive = true, wal = wal }))
    assert(db:exec("CREATE TABLE IF NOT EXISTS t (x); INSERT INTO t VALUES (1)"))
    assert(answer(db, "PRAGMA journal_mode") == "wal")
    assert(assert(Fs.status(path .. "-wal")).exists)
    assert(not assert(Fs.status(path .. "-shm")).exists)
    local other <close> = assert(Sqlite.open(path, { busy_timeout_ns = 0 }))
    local row, why = other:one("SELECT count(*) FROM t")
    assert(row == nil and why ~= nil and why.code == Sqlite.BUSY, tostring(why))
  end
  local after <close> = assert(Sqlite.open(path, { writable = true }))
  assert(figure(after, "SELECT count(*) FROM t") == 2)
  raises_saying("only with writable", function()
    local _, _ = Sqlite.open(path, { exclusive = true })
  end)
end

local function test_a_memory_database_keeps_its_memory_journal()
  local db = assert(Sqlite.memory())
  assert(db:wal())
  assert(answer(db, "PRAGMA journal_mode") == "memory")
  assert(db:close())
  local opened = assert(Sqlite.open(":memory:", { writable = true, wal = true }))
  assert(opened:close())
end

local function test_options_that_cannot_hold_raise(tmp: string)
  local path = tmp .. "/never.db"
  raises_saying("only a writable database", function()
    local _, _ = Sqlite.open(path, { wal = true })
  end)
  raises_saying("nonnegative", function()
    local _, _ = Sqlite.open(path, { writable = true, busy_timeout_ns = -1 })
  end)
  -- From Lua, which no enum holds to the four settings.
  local untyped = assert(load("local open, path = ...; return open(path, { writable = true, synchronous = 'sometimes' })"))
  raises_saying("synchronous is", function() local _ = untyped(Sqlite.open, path) end)
  assert(not assert(Fs.status(path)).exists, "an open that raised made the file")
end

--- `wal` tries a busy switch again until the handle's wait has passed,
--- then returns why; once the lock is let go, the switch is made.
local function test_wal_waits_for_the_lock_then_answers_busy(tmp: string)
  local path = tmp .. "/busy.db"
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("CREATE TABLE t (x)"))
  assert(holder:exec("BEGIN EXCLUSIVE"))
  local waiter = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = Clock.ms(60) }))
  local started = Clock.monotonic_ns()
  local switched, why = waiter:wal()
  local waited = Clock.monotonic_ns() - started
  assert(not switched and why.code == Sqlite.BUSY, tostring(why))
  assert(waited >= Clock.ms(50), "gave up after " .. tostring(waited) .. " ns")
  assert(holder:exec("COMMIT"))
  assert(waiter:wal())
  assert(answer(waiter, "PRAGMA journal_mode") == "wal")
  assert(waiter:close())
  assert(holder:close())
end

--- A handle told no wait waits at a lock as a guard says: a signal the
--- guard caught stops it at once, where SQLite's own wait would sleep a
--- minute.
local function test_the_default_wait_stops_at_a_guards_signal(tmp: string)
  local path = tmp .. "/guarded.db"
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("CREATE TABLE t (x)"))
  assert(holder:exec("BEGIN IMMEDIATE"))
  local waiter = assert(Sqlite.open(path, { writable = true }))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local started = Clock.monotonic_ns()
  local begun, why = waiter:exec("BEGIN IMMEDIATE")
  local waited = Clock.monotonic_ns() - started
  local caught = guard:take()
  local _, _ = guard:release()
  assert(not begun and why.kind == "cancelled" and why.code == Sqlite.BUSY, tostring(why))
  assert(caught == sys.SIGTERM)
  assert(waited < Clock.seconds(5), "waited " .. tostring(waited) .. " ns")
  assert(holder:exec("COMMIT"))
  assert(waiter:exec("BEGIN IMMEDIATE"))
  assert(waiter:exec("COMMIT"))
  assert(waiter:close())
  assert(holder:close())
end

--- `busy_timeout_ns` gives up at its time with SQLite's busy code.
local function test_wait_gives_up_at_its_time(tmp: string)
  local path = tmp .. "/wait.db"
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("CREATE TABLE t (x)"))
  assert(holder:exec("BEGIN IMMEDIATE"))
  local waiter = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
  local begun, why = waiter:exec("BEGIN IMMEDIATE")
  assert(not begun and why.code == Sqlite.BUSY and why.kind ~= "cancelled", tostring(why))
  assert(holder:exec("COMMIT"))
  assert(waiter:close())
  assert(holder:close())
end

--- A temporary database keeps its journal, a read-only file that is not in WAL mode cannot be switched, and a
--- signal a guard caught stops the switch.
local function test_wal_on_handles_that_cannot_switch(tmp: string)
  local temporary = assert(Sqlite.open("", { writable = true, wal = true }))
  assert(temporary:wal())
  assert(temporary:close())
  local path = tmp .. "/plain.db"
  local maker = assert(Sqlite.open(path, { writable = true }))
  assert(maker:exec("CREATE TABLE t (x)"))
  assert(maker:close())
  local reader = assert(Sqlite.open(path))
  local switched, why = reader:wal()
  assert(not switched and why.code == 8, tostring(why))
  assert(reader:close())
  local frozen = assert(Sqlite.open(path, { immutable = true }))
  local frozen_switched, frozen_why = frozen:wal()
  assert(not frozen_switched and tostring(frozen_why):find("stayed delete", 1, true) ~= nil, tostring(frozen_why))
  assert(frozen:close())
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("BEGIN EXCLUSIVE"))
  local waiter = assert(Sqlite.open(path, { writable = true }))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local started = Clock.monotonic_ns()
  local stopped, stopped_why = waiter:wal()
  local waited = Clock.monotonic_ns() - started
  local caught = guard:take()
  local _, _ = guard:release()
  assert(not stopped and stopped_why.kind == "cancelled", tostring(stopped_why))
  assert(caught == sys.SIGTERM and waited < Clock.seconds(5), tostring(waited))
  assert(holder:exec("COMMIT"))
  assert(waiter:close())
  assert(holder:close())
end

--- `busy_timeout_ns` is set before the switch to WAL, so the switch waits as long as it says; inside a transaction the
--- switch fails and the transaction stays open.
local function test_wait_holds_for_the_switch_and_a_transaction_refuses_it(tmp: string)
  local path = tmp .. "/order.db"
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("CREATE TABLE t (x)"))
  assert(holder:exec("BEGIN EXCLUSIVE"))
  local started = Clock.monotonic_ns()
  local opened, why = Sqlite.open(path, { writable = true, busy_timeout_ns = Clock.ms(60), wal = true })
  local waited = Clock.monotonic_ns() - started
  assert(opened == nil and why.code == Sqlite.BUSY, tostring(why))
  assert(waited >= Clock.ms(50) and waited < Clock.seconds(5), tostring(waited))
  assert(holder:exec("COMMIT"))
  assert(holder:exec("BEGIN; INSERT INTO t VALUES (1)"))
  local inside, inside_why = holder:wal()
  assert(not inside, tostring(inside_why))
  assert(holder:in_transaction())
  assert(holder:exec("COMMIT"))
  assert(holder:close())
end

--- A file that is no database is refused at the open, named, whatever the open is for, and is left as it was.
--- An empty one is an empty database.
local function test_a_file_that_is_no_database_is_refused_at_open(tmp: string)
  local ways: {Sqlite.OpenOptions} = { {}, { writable = true }, { immutable = true }, { writable = true, create = false } }
  for _, held in ipairs({ string.rep("a text file.....", 512), "short", string.rep("\0", 8192) }) do
    local path = tmp .. "/text"
    assert(Fs.write(path, held))
    for _, opts in ipairs(ways) do
      local db, why = Sqlite.open(path, opts)
      assert(db == nil and why.code == Sqlite.NOTADB and why.path == path, tostring(why))
      assert(tostring(why) == path .. ": file is not a database", tostring(why))
    end
    assert(assert(Fs.read(path)) == held)
  end
  assert(Fs.write(tmp .. "/empty", ""))
  local empty <close> = assert(Sqlite.open(tmp .. "/empty"))
  assert(figure(empty, "SELECT count(*) FROM sqlite_schema") == 0)
end

--- A new database whose first page its writer has not written yet is no foreign file: the open does not wait at
--- the writer's lock, and the handle reads the commit.
local function test_a_database_in_its_first_transaction_opens(tmp: string)
  local path = tmp .. "/new.db"
  local writer = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("PRAGMA cache_size = 1; BEGIN EXCLUSIVE; CREATE TABLE t (x)"))
  assert(writer:exec("INSERT INTO t SELECT randomblob(3000) FROM generate_series(1, 200)"))
  local spilled = assert(Fs.read(path))
  assert(#spilled > 0 and spilled:sub(1, 6) ~= "SQLite", "the transaction wrote the first page")
  local started = Clock.monotonic_ns()
  local reader = assert(Sqlite.open(path))
  assert(Clock.monotonic_ns() - started < Clock.seconds(5), "the open waited at the lock")
  assert(writer:exec("COMMIT"))
  assert(figure(reader, "SELECT count(*) FROM t") == 200)
  assert(reader:close())
  assert(writer:close())
end

--- A file that is not there is named, with what would make it.
local function test_a_missing_file_is_named_with_what_makes_it(tmp: string)
  local path = tmp .. "/new.db"
  local read, read_why = Sqlite.open(path)
  assert(read == nil and read_why.code == 14 and read_why.path == path, tostring(read_why))
  assert(tostring(read_why):find("only an open with writable = true makes one", 1, true) ~= nil, tostring(read_why))
  local kept, kept_why = Sqlite.open(path, { writable = true, create = false })
  assert(kept == nil and tostring(kept_why):find("create = false makes none", 1, true) ~= nil, tostring(kept_why))
  local below, below_why = Sqlite.open(tmp .. "/none/new.db", { writable = true })
  assert(below == nil and tostring(below_why):find("/none/new.db: ", 1, true) ~= nil, tostring(below_why))
  assert(tostring(below_why):find("nor the directory it would be in", 1, true) ~= nil, tostring(below_why))
  assert(not assert(Fs.status(path)).exists)
  -- Where the directory is there, the words do not say it is missing: here a link leads into one that is not.
  assert(sys.symlink(tmp .. "/none/new.db", tmp .. "/link.db"))
  local refused, refused_why = Sqlite.open(tmp .. "/link.db", { writable = true })
  assert(refused == nil and tostring(refused_why):find("it could not be made", 1, true) ~= nil, tostring(refused_why))
end
