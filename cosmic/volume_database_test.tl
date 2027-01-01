--- SQLite databases that are files of a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_database_fake")
local volume_database_play = require("internal.build.volume_database_play")
local volume_server = require("internal.cosmic.volume_server")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(60)

local answer <const> = volume_database_play.answer

local function test_a_database_in_a_volume_is_read_and_written(tmp: string)
  for _, wal in ipairs({ false, true }) do
    local home = tmp .. (if wal then "/w" else "/v" end)
    local volume <close> = assert(Volume.open(home .. ".db"))
    assert(volume:mount(home))
    assert(Fs.mkdirs(home .. "/d"))
    assert(sys.symlink("d", home .. "/link"))
    do
      local db <close> = assert(Sqlite.open(home .. "/link/x.db", { writable = true, wal = wal }))
      assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one'), ('two')"))
      -- Another connection sees each commit, and nothing before it.
      local other <close> = assert(Sqlite.open(home .. "/d/x.db", { writable = true, busy_timeout_ns = 0 }))
      assert(answer(other, "SELECT t FROM a") == "one two")
      assert(db:transact(function(): (true) | (nil, Failure)
        assert(db:run("INSERT INTO a VALUES ('three')"))
        assert(answer(other, "SELECT t FROM a") == "one two")
        local done = other:run("INSERT INTO a VALUES ('four')")
        assert(not done)
        return true
      end))
      assert(answer(other, "SELECT t FROM a") == "one two three")
      assert(other:run("INSERT INTO a VALUES ('four')"))
      assert(answer(db, "SELECT t FROM a") == "one two three four")
      -- A second database beside it, and a copy.
      assert(db:exec("ATTACH '" .. home .. "/d/y.db' AS y; CREATE TABLE y.b (t TEXT); INSERT INTO y.b SELECT t FROM a"))
      assert(db:snapshot(home .. "/copy.db"))
    end
    assert(table.concat(assert(Fs.list(home .. "/d")), " ") == "x.db y.db", table.concat(assert(Fs.list(home .. "/d")), " "))
    local head = assert(Fs.read(home .. "/copy.db"))
    assert(head:sub(1, 15) == "SQLite format 3")
    local copy <close> = assert(Sqlite.open(home .. "/copy.db", { immutable = true }))
    assert(answer(copy, "SELECT t FROM a") == "one two three four")
    -- A relative path, from a directory of the volume.
    local before = assert(sys.getcwd())
    assert(sys.chdir(home .. "/d"))
    do
      local y <close> = assert(Sqlite.open("y.db"))
      assert(answer(y, "SELECT t FROM b") == "one two three four")
      assert(not y:run("DELETE FROM b"))
      local out <close> = assert(Sqlite.open("../../" .. (if wal then "w" else "v" end) .. "-out.db", { writable = true }))
      assert(out:exec("CREATE TABLE c (t TEXT)"))
    end
    assert(sys.chdir(before))
    assert(assert(Fs.status(home .. "-out.db")).exists)
    assert(Sqlite.open(home .. "/none/x.db", { writable = true }) == nil)
    assert(Sqlite.open(home .. "/none.db") == nil)
  end
  -- Nothing is left of the way once no volume is mounted.
  local plain <close> = assert(Sqlite.open(tmp .. "/plain.db", { writable = true }))
  assert(plain:exec("CREATE TABLE a (t TEXT)"))
end

local function test_connections_wait_for_each_other_in_a_volume_in_memory(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/x.db"
  local one <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
  local two <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0 }))
  assert(one:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  assert(two:transact(function(): (true) | (nil, Failure)
    assert(two:run("INSERT INTO a VALUES ('two')"))
    assert(answer(one, "SELECT t FROM a") == "one")
    assert(not one:run("INSERT INTO a VALUES ('three')"))
    return true
  end))
  assert(answer(one, "SELECT t FROM a") == "one two")
  -- A write waits for a reader that is part way.
  assert(one:exec("BEGIN; SELECT * FROM a"))
  assert(not two:run("INSERT INTO a VALUES ('three')"))
  assert(one:exec("COMMIT"))
  assert(two:run("INSERT INTO a VALUES ('three')"))
  assert(answer(one, "SELECT t FROM a") == "one two three")
end

--- While a task waits for the volume's lock, another reads and writes a database in the volume. SQLite's calls for the files
--- there cannot wait for the first task's turn.
local function test_a_database_is_used_while_a_task_waits_for_the_volume(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true }))
  assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  local other <close> = assert(Sqlite.open(tmp .. "/v.db", { writable = true, busy_timeout_ns = 0 }))
  assert(other:exec("BEGIN IMMEDIATE"))
  Poll.run(function()
    local written = false
    local writing = Poll.spawn(function()
      assert(Fs.write(tmp .. "/v/file", "hello"))
      written = true
    end)
    -- Long enough that the next try of the write is some milliseconds away.
    assert(Clock.sleep(Clock.ms(40)))
    assert(answer(db, "SELECT t FROM a") == "one", answer(db, "SELECT t FROM a"))
    assert(other:exec("COMMIT"))
    assert(db:run("INSERT INTO a VALUES ('two')"))
    assert(not written)
    -- The insert is committed, and does not wait for the other task's write.
    assert(other:exec("BEGIN IMMEDIATE; COMMIT"))
    assert(writing:join())
  end)
  assert(answer(db, "SELECT t FROM a") == "one two")
  assert(assert(Fs.read(tmp .. "/v/file")) == "hello")
end

--- A change of a volume that meets a lock at its commit holds the thread: no other task finds it half done. In a page a
--- volume has no write-ahead log, and a commit waits for who reads.
local function test_a_commit_of_a_volume_lets_no_task_between(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true }))
  assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  local own = volume.files.db
  assert(own:exec("PRAGMA journal_mode = TRUNCATE"))
  own:busy_timeout(Clock.ms(40))
  local other <close> = assert(Sqlite.open(tmp .. "/v.db"))
  local reading <close> = assert(other:query("SELECT id FROM file"))
  local first, trouble = reading:next()
  assert(first ~= nil and first ~= false, tostring(trouble))
  Poll.run(function()
    local ended = false
    local writing = Poll.spawn(function()
      assert(not Fs.write(tmp .. "/v/file", "hello"))
      ended = true
    end)
    assert(Clock.sleep(0))
    assert(ended)
    assert(writing:join())
  end)
  assert(reading:close())
  assert(Fs.write(tmp .. "/v/file", "hello"))
  assert(answer(db, "SELECT t FROM a") == "one")
end

local function test_a_database_of_then_is_read(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true }))
  assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  local marked = assert(volume:snapshot())
  assert(db:exec("INSERT INTO a VALUES ('two')"))
  local past <close> = assert(volume:at(marked.id))
  assert(past:mount(tmp .. "/then"))
  local old <close> = assert(Sqlite.open(tmp .. "/then/x.db"))
  assert(answer(old, "SELECT t FROM a") == "one")
  assert(answer(db, "SELECT t FROM a") == "one two")
  local same <close> = assert(Sqlite.open(tmp .. "/then/x.db", { writable = true }))
  assert(not same:run("INSERT INTO a VALUES ('three')"))
end

--- A database in write-ahead mode is read as it was, with and without a log beside it.
local function test_a_database_of_then_with_a_log_is_read(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local ids: mut {integer} = {}
  do
    local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true, wal = true }))
    assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
    ids[#ids + 1] = assert(volume:snapshot()).id
    assert(db:exec("INSERT INTO a VALUES ('two')"))
  end
  ids[#ids + 1] = assert(volume:snapshot()).id
  for i, id in ipairs(ids) do
    local past <close> = assert(volume:at(id))
    assert(past:mount(tmp .. "/then"))
    for _ = 1, 2 do
      local one <close> = assert(Sqlite.open(tmp .. "/then/x.db"))
      local two <close> = assert(Sqlite.open(tmp .. "/then/x.db"))
      assert(answer(one, "SELECT t FROM a") == (if i == 1 then "one" else "one two" end), answer(one, "SELECT t FROM a"))
      assert(answer(one, "SELECT t FROM a") == answer(two, "SELECT t FROM a"))
    end
    -- None is made there.
    local none, _ = Sqlite.open(tmp .. "/then/new.db", { writable = true })
    assert(none == nil)
  end
end

--- A connection that is open as the volume goes back leaves the database of then as it is.
local function test_a_return_leaves_an_open_database_whole(tmp: string)
  for _, wal in ipairs({ true, false }) do
    local home = tmp .. (if wal then "/w" else "/v" end)
    local volume <close> = assert(Volume.open(home .. ".db"))
    assert(volume:mount(home))
    local rows = "INSERT INTO a SELECT printf('%0100d', value) FROM generate_series(1, 300)"
    local undone: Volume.Snapshot
    do
      local open <close> = assert(Sqlite.open(home .. "/x.db", { writable = true, wal = wal }))
      assert(open:exec("CREATE TABLE a (t TEXT); " .. rows))
      local marked = assert(volume:snapshot())
      assert(open:exec("DELETE FROM a WHERE rowid > 100; CREATE TABLE b (t TEXT)"))
      undone = assert(volume:restore(marked.id))
      assert(answer(open, "SELECT count(*) AS t FROM a") == "100")
      do
        local new <close> = assert(Sqlite.open(home .. "/x.db", { writable = true }))
        assert(answer(new, "SELECT count(*) AS t FROM a") == "300")
        -- What the first still writes, if it may, is in the file that lost its name.
        local _, _ = open:exec("DELETE FROM a")
        assert(new:exec(rows))
      end
      local _, _ = open:exec("DELETE FROM a")
    end
    do
      local again <close> = assert(Sqlite.open(home .. "/x.db"))
      assert(answer(again, "SELECT count(*) || ' ' || (SELECT integrity_check FROM pragma_integrity_check) AS t FROM a") == "600 ok")
    end
    assert(volume:restore(undone.id))
    local last <close> = assert(Sqlite.open(home .. "/x.db"))
    assert(answer(last, "SELECT count(*) || ' ' || (SELECT integrity_check FROM pragma_integrity_check) AS t FROM a") == "100 ok")
  end
end

--- A change that is not done as the volume goes back ends in its own files, and the half of it that was in the snapshot is
--- undone by the journal of then.
local function test_a_return_during_a_change(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/x.db"
  local writer <close> = assert(Sqlite.open(path, { writable = true }))
  assert(writer:exec("CREATE TABLE a (k INTEGER, t TEXT); INSERT INTO a SELECT value, hex(randomblob(500)) FROM generate_series(1, 500)"))
  assert(writer:exec("PRAGMA cache_size = 10; PRAGMA cache_spill = 10"))
  local whole = assert(Fs.read(path))
  assert(writer:exec("BEGIN; UPDATE a SET t = hex(randomblob(500)), k = k + 1"))
  assert(assert(Fs.read(path)) ~= whole)
  local marked = assert(volume:snapshot())
  assert(writer:exec("UPDATE a SET k = k + 1"))
  assert(volume:restore(marked.id))
  assert(writer:exec("ROLLBACK"))
  local reader <close> = assert(Sqlite.open(path, { writable = true }))
  local said = answer(reader, "SELECT sum(k) || ' ' || (SELECT group_concat(integrity_check) FROM pragma_integrity_check) AS t FROM a")
  assert(said == "125250 ok", said)
end

--- A connection that is open as the volume goes back leaves the journal and the log of then to the database of then.
local function test_an_older_connection_takes_no_journal_of_then(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  do
    local path = tmp .. "/v/x.db"
    local older <close> = assert(Sqlite.open(path, { writable = true }))
    assert(older:exec("CREATE TABLE a (k INTEGER, t TEXT); INSERT INTO a SELECT value, hex(randomblob(500)) FROM generate_series(1, 500)"))
    assert(older:exec("PRAGMA cache_size = 10; PRAGMA cache_spill = 10; BEGIN; UPDATE a SET t = hex(randomblob(500)), k = k + 1"))
    local marked = assert(volume:snapshot())
    assert(older:exec("COMMIT; DELETE FROM a WHERE k > 100"))
    assert(volume:restore(marked.id))
    assert(answer(older, "SELECT sum(k) AS t FROM a") == "5049")
    local reader <close> = assert(Sqlite.open(path, { writable = true }))
    assert(answer(reader, "SELECT sum(k) AS t FROM a") == "125250")
  end
  local path = tmp .. "/v/y.db"
  do
    local older <close> = assert(Sqlite.open(path, { writable = true, wal = true }))
    assert(older:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('then')"))
    local marked = assert(volume:snapshot())
    assert(older:exec("PRAGMA journal_mode = DELETE; INSERT INTO a VALUES ('now')"))
    assert(volume:restore(marked.id))
    assert(answer(older, "SELECT t FROM a") == "then now")
    local new <close> = assert(Sqlite.open(path, { writable = true }))
    for _ = 1, 5 do
      local _, _ = older:exec("PRAGMA journal_mode = WAL; INSERT INTO a SELECT 'older' FROM generate_series(1, 300)")
      assert(new:exec("INSERT INTO a SELECT 'new' FROM generate_series(1, 700)"))
    end
  end
  local last <close> = assert(Sqlite.open(path))
  local said = answer(last, "SELECT count(*) || ' ' || (SELECT group_concat(integrity_check) FROM pragma_integrity_check) AS t FROM a")
  assert(said == "3501 ok", said)
end

--- Programs that write one database at a time lose nothing, and one that is killed leaves nothing half done.
local function test_programs_share_a_database_in_a_volume(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/x.db"
  do
    local db <close> = assert(Sqlite.open(path, { writable = true }))
    assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0); CREATE TABLE line (text TEXT);" ..
        "INSERT INTO line SELECT printf('%0200d', value) FROM generate_series(1, 500)"))
  end
  local running: mut {Child.Handle} = {}
  for _ = 1, 3 do
    running[#running + 1] = assert(Child.start({ program, "add", path, "40" },
      { stdin = "null", stdout = "inherit", stderr = "inherit", timeout_ns = LONG }))
  end
  for _, process in ipairs(running) do
    assert(assert(process:wait()).ok)
  end
  local stopped = assert(Child.run({ program, "stop", path }, { stdout = "null", stderr = "inherit", timeout_ns = LONG }))
  assert(not stopped.ok and assert(Fs.status(path .. "-journal")).exists)
  local db <close> = assert(Sqlite.open(path, { writable = true }))
  assert(answer(db, "SELECT n AS t FROM counted") == "120", answer(db, "SELECT n AS t FROM counted"))
  assert(answer(db, "SELECT count(*) AS t FROM line WHERE text = 'lost'") == "0")
  assert(not assert(Fs.status(path .. "-journal")).exists)
end

--- Random statements for [`volume_database_play.play`].
local function gen(src: Fuzz.Source): string
  local calls: mut {string} = {}
  repeat
    local sql = Fuzz.pick(src, {
      "INSERT OR REPLACE INTO a SELECT value, printf('%0' || (N * 20) || 'd', value) FROM generate_series(N, N + 60)",
      "UPDATE a SET t = t || k WHERE k % 7 = N % 7", "DELETE FROM a WHERE k > N", "BEGIN", "BEGIN IMMEDIATE", "COMMIT",
      "COMMIT", "ROLLBACK", "VACUUM", "PRAGMA journal_mode = persist", "PRAGMA journal_mode = truncate",
      "PRAGMA journal_mode = delete", "PRAGMA journal_mode = wal",
    })
    calls[#calls + 1] = tostring(src:int(1, 2)) .. " " .. sql:gsub("N", tostring(src:int(1, 99)))
  until not Fuzz.more(src, #calls, 30)
  return table.concat(calls, "\n")
end

--- Random statements on two connections answer the same in a volume as on the disk.
local function fuzz_a_database_answers_as_on_the_disk(tmp: string): Fuzz.Target
  local runs = 0
  -- All inputs share this volume, each in a folder of its own. To make a volume syncs its file 14 times, and a test that
  -- makes one for each input runs out of time on a busy disk.
  local shared = assert(Volume.open(tmp .. "/v.db"))
  assert(shared:mount(tmp .. "/v"))
  return Fuzz.target({
    name = "volume databases",
    gen = gen,
    check = function(input: string): boolean, string
      runs = runs + 1
      -- Connections share no write-ahead log in a volume in memory.
      local alone = runs % 2 == 0 and input:find("wal", 1, true) == nil
      local there: string
      if alone then
        local home = ("%s/m%d"):format(tmp, runs)
        local volume <close> = assert(Volume.memory())
        assert(volume:mount(home))
        there = volume_database_play.play(home, input)
      else
        there = volume_database_play.play(("%s/v/%d"):format(tmp, runs), input)
      end
      local here = volume_database_play.play(("%s/d%d"):format(tmp, runs), input)
      return there == here, there .. "\n\nbut on the disk\n" .. here
    end,
  })
end

--- The same for a program that has the volume from another one, over 9P.
local function fuzz_a_served_database_answers_as_on_the_disk(tmp: string): Fuzz.Target
  local runs = 0
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  return Fuzz.target({
    name = "served databases",
    -- Each statement is some messages, and each input a program.
    cost = 60,
    gen = gen,
    check = function(input: string): boolean, string
      runs = runs + 1
      -- Programs share no write-ahead log of a database that is served.
      local said = input:gsub("= wal", "= delete")
      local there = ""
      Poll.run(function()
        local volume <close> = assert(Volume.memory())
        assert(volume:mount(tmp .. "/s"))
        -- The sandbox of a test that draws inputs has no socket with a path, which is what volume_server.tl listens at by itself.
        local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
        local served <close> = assert(volume_server.serve(volume.files, listener))
        local ran = assert(Child.run({ program, "play", tmp .. "/s/d" }, { input = said, stdout = "capture", stderr = "capture", timeout_ns = LONG }))
        there = ran.stdout! .. ran.stderr!
        assert(served.files == volume.files)
      end)
      local here = volume_database_play.play(("%s/d%d"):format(tmp, runs), said)
      return there == here, there .. "\n\nbut on the disk\n" .. here
    end,
  })
end
