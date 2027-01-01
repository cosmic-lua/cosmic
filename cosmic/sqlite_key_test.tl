--- Encrypted databases and those with checksums: the `key` and the `checksums` of [`Sqlite.open`] and of
--- [`Sqlite.Handle.snapshot`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Fuzz = require("cosmic.fuzz")
local Poll = require("cosmic.poll")
local Rand = require("cosmic.rand")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.sqlite_key_fake")

local KEY <const> = ("k"):rep(32)
local OTHER <const> = ("o"):rep(32)
local PAGE <const> = 4096

--- Stands for a key in the functions here, and gives the database checksums.
local CHECKSUMS <const> = ""

local function open(path: string, key?: string): Sqlite.Handle
  if key == CHECKSUMS then
    return assert(Sqlite.open(path, { writable = true, checksums = true }))
  end
  return assert(Sqlite.open(path, { writable = true, key = key }))
end

--- Every value of a query, as text.
local function answer(db: Sqlite.Handle, sql: string): string
  local rows, why = db:rows(sql)
  if rows == nil then return "failed: " .. why.message end
  local all: mut {string} = {}
  for _, row in ipairs(rows) do
    all[#all + 1] = table.concat(row:as_texts(), "|")
  end
  return table.concat(all, "\n")
end

--- Fails where a file of the directory holds `text`.
local function assert_nowhere(dir: string, text: string)
  local looked = 0
  for _, name in ipairs(assert(Fs.list(dir))) do
    local bytes = assert(Fs.read(dir .. "/" .. name))
    looked = looked + #bytes
    assert(bytes:find(text, 1, true) == nil, name .. " holds " .. text)
  end
  assert(looked > 0)
end

local function test_no_file_holds_what_the_database_does(tmp: string)
  for _, mode in ipairs({ "delete", "persist", "wal" }) do
    local dir = tmp .. "/" .. mode
    assert(Fs.mkdirs(dir))
    local db <close> = open(dir .. "/x.db", KEY)
    assert(answer(db, "PRAGMA journal_mode = " .. mode) == mode)
    assert(db:exec("PRAGMA cache_size = 1; CREATE TABLE plainname (t TEXT); CREATE INDEX i ON plainname (t)"))
    assert(db:run("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 3000) INSERT INTO plainname SELECT 'plaintext' || n FROM c"))
    -- In the middle of a transaction, whose pages are in the journal, the log and the file.
    assert(db:transact(function(): (true) | (nil, Failure)
      assert(db:run("UPDATE plainname SET t = 'other' || t"))
      assert_nowhere(dir, "plain")
      assert_nowhere(dir, "SQLite format 3")
      return true
    end))
    assert_nowhere(dir, "plain")
    assert(answer(db, "SELECT count(*) FROM plainname WHERE t LIKE 'otherplaintext%'") == "3000")
    assert(answer(db, "PRAGMA integrity_check") == "ok")
  end
end

local function test_only_its_key_opens_a_database(tmp: string)
  local path = tmp .. "/x.db"
  do
    local db <close> = open(path, KEY)
    assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  end
  local before = assert(Fs.read(path))
  assert(#before % PAGE == 0 and before:sub(1, 8) == "cosmic-1")
  local other, other_why = Sqlite.open(path, { writable = true, key = OTHER })
  assert(other == nil and other_why.code == Sqlite.NOTADB, tostring(other_why))
  assert(other_why.message:find("another key", 1, true) ~= nil, other_why.message)
  local none, none_why = Sqlite.open(path, { writable = true })
  assert(none == nil and none_why.code == Sqlite.NOTADB, tostring(none_why))
  assert(none_why.message:find("no key was given", 1, true) ~= nil, none_why.message)
  do
    local plain <close> = open(tmp .. "/plain.db")
    assert(plain:exec("CREATE TABLE a (t TEXT)"))
  end
  local given, given_why = Sqlite.open(tmp .. "/plain.db", { key = KEY })
  assert(given == nil and given_why.message:find("not an encrypted database", 1, true) ~= nil, tostring(given_why))
  assert(assert(Fs.read(path)) == before)
  local ways: {Sqlite.OpenOptions} = { { key = KEY }, { key = KEY, immutable = true }, { key = KEY, writable = true, wal = true } }
  for _, opts in ipairs(ways) do
    local db <close> = assert(Sqlite.open(path, opts))
    assert(answer(db, "SELECT t FROM a") == "one")
  end
  Test.raises(function() local _, _ = Sqlite.open(path, { key = "short" }) end, "32 bytes")
  Test.raises(function() local _, _ = Sqlite.open(":memory:", { key = KEY }) end, "temporary")
end

--- The bytes of page `number`, from 0, of `text`.
local function page(text: string, number: integer): string
  return text:sub(number * PAGE + 1, (number + 1) * PAGE)
end

local function test_a_page_that_was_changed_or_moved_is_not_read(tmp: string)
  for i, key in ipairs({ KEY, CHECKSUMS }) do
    local path = ("%s/%d.db"):format(tmp, i)
    do
      local db <close> = open(path, key)
      assert(db:exec("CREATE TABLE a (t TEXT); CREATE TABLE b (t TEXT); INSERT INTO a VALUES ('one'); INSERT INTO b VALUES ('two')"))
    end
    local good = assert(Fs.read(path))
    assert(#good == 3 * PAGE)
    local middle = PAGE + 2000
    for _, bad in ipairs({
        good:sub(1, middle) .. string.char(good:byte(middle + 1)! ~ 1) .. good:sub(middle + 2),
        page(good, 0) .. page(good, 2) .. page(good, 1),
        page(good, 0) .. ("\0"):rep(PAGE) .. page(good, 2),
    }) do
      assert(Fs.write(path, bad))
      local db <close> = open(path, key)
      assert(answer(db, "SELECT t FROM a"):find("^failed: ") ~= nil)
    end
    assert(Fs.write(path, good))
    local db <close> = open(path, key)
    assert(answer(db, "SELECT t FROM a") == "one")
  end
end

local function test_a_database_opens_with_the_checksums_that_it_has(tmp: string)
  local path = tmp .. "/x.db"
  do
    local db <close> = open(path, CHECKSUMS)
    assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  end
  assert(assert(Fs.read(path)):sub(1, 16) == "cosmic-2checksum")
  local ways: {Sqlite.OpenOptions} = { { create = false }, { writable = true }, { immutable = true }, { checksums = true }, { writable = true, wal = true } }
  for _, opts in ipairs(ways) do
    local db <close> = assert(Sqlite.open(path, opts))
    assert(answer(db, "SELECT t FROM a") == "one")
  end
  local given, given_why = Sqlite.open(path, { key = KEY })
  assert(given == nil and given_why.message:find("not an encrypted database", 1, true) ~= nil, tostring(given_why))
  do
    local plain <close> = open(tmp .. "/plain.db")
    assert(plain:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('two')"))
    assert(plain:snapshot(tmp .. "/copy.db", { checksums = true }))
    assert(plain:snapshot(tmp .. "/again.db"))
  end
  for name, head in pairs({ plain = "SQLite format 3", again = "SQLite format 3", copy = "cosmic-2checksum" }) do
    local file = tmp .. "/" .. name .. ".db"
    local db <close> = open(file, CHECKSUMS)
    assert(db:exec("INSERT INTO a VALUES ('three')"))
    assert(answer(db, "SELECT t FROM a") == "two\nthree" and answer(db, "PRAGMA integrity_check") == "ok")
    assert(assert(Fs.read(file)):sub(1, #head) == head, name)
  end
  -- A copy has what its database has, or a key.
  local db <close> = open(path)
  assert(db:snapshot(tmp .. "/same.db"))
  assert(assert(Fs.read(tmp .. "/same.db")):sub(1, 8) == "cosmic-2")
  assert(db:snapshot(tmp .. "/sealed.db", { key = KEY }))
  local sealed <close> = open(tmp .. "/sealed.db", KEY)
  assert(sealed:snapshot(tmp .. "/other.db", { checksums = true }))
  local other <close> = open(tmp .. "/other.db", KEY)
  assert(answer(other, "SELECT t FROM a") == "one")
  assert(db:exec("INSERT INTO a VALUES ('four')") and answer(db, "PRAGMA integrity_check") == "ok")
  local none, why = Sqlite.open(tmp .. "/sealed.db", { checksums = true })
  assert(none == nil and why.message:find("no key was given", 1, true) ~= nil, tostring(why))
  Test.raises(function() local _, _ = Sqlite.open("", { checksums = true }) end, "temporary")
end

local function test_a_changed_byte_of_the_log_is_not_read(tmp: string)
  local db <close> = open(tmp .. "/x.db", CHECKSUMS)
  assert(db:exec("PRAGMA journal_mode = WAL; PRAGMA cache_size = 0; CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  local log = tmp .. "/x.db-wal"
  local good = assert(Fs.read(log))
  local at = good:find("one", 1, true)!
  local function put(text: string)
    local fd = assert(sys.open(log, sys.O_WRONLY))
    assert(sys.write(fd, text))
    assert(sys.close(fd))
  end
  put(good:sub(1, at - 1) .. "two" .. good:sub(at + 3))
  assert(answer(db, "SELECT t FROM a"):find("^failed: disk I/O error") ~= nil, answer(db, "SELECT t FROM a"))
  put(good)
  assert(answer(db, "SELECT t FROM a") == "one")
end

--- A program that is killed leaves a journal or a log. Another key must not take it for one that ends early, and remove it.
local function test_a_database_is_whole_after_a_program_was_killed(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.sqlite_key_fake"))
  for i, mode in ipairs({ "delete", "persist", "wal", "delete", "persist", "wal" }) do
    local key = if i <= 3 then KEY else CHECKSUMS end
    local dir = ("%s/%d"):format(tmp, i)
    assert(Fs.mkdirs(dir))
    local path = dir .. "/x.db"
    do
      local db <close> = open(path, key)
      assert(answer(db, "PRAGMA journal_mode = " .. mode) == mode)
      assert(db:exec("CREATE TABLE line (text TEXT); CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0)"))
      assert(db:run("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500) INSERT INTO line SELECT hex(zeroblob(200)) FROM c"))
    end
    local ran = assert(Child.run({ program, "stop", path, mode }, { stdout = "null", stderr = "capture", timeout_ns = Clock.seconds(30) }))
    assert(ran.signal == 9, tostring(ran.stderr))
    local side = path .. (if mode == "wal" then "-wal" else "-journal" end)
    local left = assert(Fs.read(side))
    assert(#left > 10 * PAGE, tostring(#left))
    assert(Sqlite.open(path, { writable = true, key = OTHER }) == nil)
    assert(assert(Fs.read(side)) == left)
    -- A write that the end of the system cut short.
    assert(Fs.write(side, left:sub(1, -100)))
    local db <close> = open(path, key)
    assert(answer(db, "SELECT count(*), count(DISTINCT text), min(text) = hex(zeroblob(200)) FROM line") == "500|1|1", mode)
    assert(answer(db, "SELECT n FROM counted") == (if mode == "wal" then "7" else "0" end))
    assert(answer(db, "PRAGMA integrity_check") == "ok")
  end
end

--- A page of the journal that changed after a sync is not the end of the journal: half a transaction would stay.
local function test_a_changed_journal_undoes_nothing_by_halves(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.sqlite_key_fake"))
  for i, key in ipairs({ KEY, CHECKSUMS }) do
    local path = ("%s/%d.db"):format(tmp, i)
    do
      local db <close> = open(path, key)
      assert(db:exec("CREATE TABLE line (text TEXT); CREATE TABLE counted (n INTEGER)"))
      assert(db:run("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500) INSERT INTO line SELECT hex(zeroblob(200)) FROM c"))
    end
    local ran = assert(Child.run({ program, "stop", path, "delete" }, { stdout = "null", stderr = "capture", timeout_ns = Clock.seconds(30) }))
    assert(ran.signal == 9, tostring(ran.stderr))
    local side = path .. "-journal"
    local good = assert(Fs.read(side))
    -- In pages: each header takes 512 bytes, and has the next one after 5,120.
    for _, at in ipairs({ 1000, 22480, 94160 }) do
      assert(Fs.write(side, good:sub(1, at) .. string.char(good:byte(at + 1)! ~ 1) .. good:sub(at + 2)))
      local db <close> = open(path, key)
      assert(answer(db, "SELECT count(*) FROM line"):find("^failed: disk I/O error") ~= nil, answer(db, "SELECT count(*) FROM line"))
    end
    assert(Fs.write(side, good))
    local db <close> = open(path, key)
    assert(answer(db, "SELECT count(*), sum(text = 'lost') FROM line") == "500|0")
  end
end

--- A journal that is kept still has pages of an older, longer transaction after its own. They are no damage.
local function test_a_rollback_leaves_an_open_query_alone(tmp: string)
  for i, key in ipairs({ KEY, CHECKSUMS }) do
    local db <close> = open(("%s/%d.db"):format(tmp, i), key)
    assert(db:exec("PRAGMA journal_mode = PERSIST; PRAGMA cache_size = 5; CREATE TABLE l (t TEXT)"))
    assert(db:exec("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 2000) INSERT INTO l SELECT hex(zeroblob(200)) FROM c"))
    assert(db:exec("UPDATE l SET t = 'mid' || t; PRAGMA cache_size = 2000"))
    local n = 0
    local query <close> = assert(db:query("SELECT rowid FROM l"))
    for _ in query:each() do
      n = n + 1
      if n == 1000 then
        assert(db:exec("BEGIN; UPDATE l SET t = 'new' || t WHERE rowid <= 350; ROLLBACK"))
      end
    end
    assert(n == 2000, tostring(n))
  end
end

--- A head that changed does not make SQLite take the log for an empty one.
local function test_a_changed_head_leaves_the_log(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.sqlite_key_fake"))
  local path = tmp .. "/x.db"
  do
    local db <close> = open(path, CHECKSUMS)
    assert(db:wal())
    assert(db:exec("CREATE TABLE line (text TEXT); CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0)"))
  end
  local ran = assert(Child.run({ program, "stop", path, "wal" }, { stdout = "null", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  assert(ran.signal == 9, tostring(ran.stderr))
  local good, log = assert(Fs.read(path)), assert(Fs.read(path .. "-wal"))
  assert(Fs.write(path, "C" .. good:sub(2)))
  for _, checksums in ipairs({ true, false }) do
    local none, why = Sqlite.open(path, { writable = true, checksums = checksums })
    assert(none == nil and why.code == Sqlite.NOTADB, tostring(why))
    assert(Fs.read(path .. "-wal") == log)
  end
  assert(Fs.write(path, good))
  local db <close> = open(path, CHECKSUMS)
  assert(answer(db, "SELECT n FROM counted") == "7")
end

local function test_several_programs_write_one_database(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.sqlite_key_fake"))
  for number, wal in ipairs({ false, true, true }) do
    local path = ("%s/%d.db"):format(tmp, number)
    local db <close> = open(path, if number <= 2 then KEY else CHECKSUMS end)
    if wal then assert(db:wal()) end
    assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0)"))
    local children: mut {Child.Handle} = {}
    for i = 1, 3 do
      children[i] = assert(Child.start({ program, "add", path, "50" }, { stdout = "null", stderr = "inherit", timeout_ns = Clock.seconds(60) }))
    end
    for _ = 1, 50 do
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    for _, child in ipairs(children) do
      assert(assert(child:wait()).ok)
    end
    assert(answer(db, "SELECT n FROM counted") == "200")
  end
end

local function test_a_copy_gets_a_key_or_another(tmp: string)
  local plain <close> = open(tmp .. "/plain.db")
  assert(plain:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
  assert(plain:snapshot(tmp .. "/first.db", { key = KEY }))
  -- The database itself, and its later copies, stay plain.
  assert(plain:snapshot(tmp .. "/again.db"))
  assert(assert(Fs.read(tmp .. "/again.db")):sub(1, 15) == "SQLite format 3")
  local first <close> = open(tmp .. "/first.db", KEY)
  assert(answer(first, "SELECT t FROM a") == "one")
  assert(first:snapshot(tmp .. "/same.db"))
  assert(first:snapshot(tmp .. "/second.db", { key = OTHER }))
  for name, key in pairs({ same = KEY, second = OTHER }) do
    local copy <close> = open(tmp .. "/" .. name .. ".db", key)
    assert(answer(copy, "SELECT t FROM a") == "one")
    assert(copy:exec("INSERT INTO a VALUES ('two')"))
    assert(answer(copy, "PRAGMA integrity_check") == "ok")
  end
  -- It attaches a database of its own key alone.
  assert(first:exec("ATTACH '" .. tmp .. "/same.db' AS same"))
  assert(answer(first, "SELECT count(*) FROM same.a") == "2")
  assert(not first:exec("ATTACH '" .. tmp .. "/second.db' AS second"))
  assert(not first:exec("ATTACH '" .. tmp .. "/plain.db' AS plain"))
  local small <close> = open(tmp .. "/small.db")
  assert(small:exec("PRAGMA page_size = 1024; CREATE TABLE a (t TEXT)"))
  local copied, why = small:snapshot(tmp .. "/none.db", { key = KEY })
  assert(copied == nil and why.message:find("1024", 1, true) ~= nil)
  assert(not assert(Fs.status(tmp .. "/none.db")).exists)
end

--- What a statement that failed had written past the end stays there, and SQLite may read a page before it that no
--- statement wrote.
local function test_a_page_that_was_never_written_is_read(tmp: string)
  local db <close> = open(tmp .. "/x.db", KEY)
  assert(db:exec("PRAGMA auto_vacuum = INCREMENTAL; PRAGMA cache_size = 2; CREATE TABLE a (id INTEGER PRIMARY KEY, b BLOB, t TEXT UNIQUE)"))
  assert(db:exec("INSERT INTO a VALUES (100, zeroblob(1834), 'x1834'); BEGIN; SAVEPOINT s"))
  assert(db:exec("INSERT INTO a VALUES (16, zeroblob(2561), 'x2561')"))
  assert(not db:exec("INSERT INTO a SELECT id + 5000, b, t FROM a ORDER BY t DESC"))
  assert(db:exec("CREATE INDEX i ON a (t); COMMIT"))
  assert(answer(db, "PRAGMA integrity_check") == "ok")
  assert(answer(db, "SELECT count(*) FROM a") == "2")
end

--- One step of a random program.
local function gen_step(src: Fuzz.Source): string
  local n, m = src:int(0, 200), src:int(1, 9000)
  return Fuzz.pick(src, {
    ("INSERT OR REPLACE INTO a VALUES (%d, zeroblob(%d), 'x%d')"):format(n, m, m),
    ("INSERT OR IGNORE INTO a SELECT id + %d, b, t FROM a WHERE id < 40"):format(n),
    ("UPDATE a SET t = t || 'y%d', b = randomblob(0) WHERE id > %d"):format(m, n),
    ("UPDATE a SET id = id + 1000 WHERE id > %d"):format(n),
    ("DELETE FROM a WHERE id %% 7 = %d"):format(n % 7),
    "BEGIN", "BEGIN", "COMMIT", "COMMIT", "ROLLBACK", "SAVEPOINT s", "SAVEPOINT s", "ROLLBACK TO s", "RELEASE s",
    "CREATE INDEX IF NOT EXISTS i ON a (t)", "DROP INDEX IF EXISTS i", "VACUUM", "PRAGMA wal_checkpoint(TRUNCATE)",
    "PRAGMA journal_mode = WAL", "PRAGMA journal_mode = DELETE", "PRAGMA journal_mode = PERSIST",
    "PRAGMA journal_mode = TRUNCATE", "PRAGMA journal_size_limit = 20000", "PRAGMA incremental_vacuum(3)", "again",
    "CREATE TEMP TABLE IF NOT EXISTS w AS SELECT * FROM a", "INSERT INTO a SELECT id + 5000, b, t FROM a ORDER BY t DESC",
  })
end

local function gen(src: Fuzz.Source): string
  local steps: mut {string} = {}
  repeat
    steps[#steps + 1] = gen_step(src)
  until not Fuzz.more(src, #steps, 40)
  return table.concat(steps, "\n")
end

--- What a program answers on a new database at `path`, with a cache so small that every step writes.
local function run(path: string, key: string?, steps: string): string
  local answers: mut {string} = {}
  local function begin(): Sqlite.Handle
    local db = open(path, key)
    assert(db:exec("PRAGMA auto_vacuum = INCREMENTAL; PRAGMA cache_size = 2; PRAGMA synchronous = OFF"))
    return db
  end
  local db = begin()
  assert(db:exec("CREATE TABLE a (id INTEGER PRIMARY KEY, b BLOB, t TEXT UNIQUE)"))
  for step in steps:gmatch("[^\n]+") do
    if step == "again" then
      assert(db:close())
      db = begin()
    else
      local done, why = db:exec(step)
      answers[#answers + 1] = step .. " -> " .. (if done then "done" else why.message end)
    end
    answers[#answers + 1] = answer(db, "SELECT count(*), total(id), total(length(b)), total(length(t)) FROM a")
  end
  answers[#answers + 1] = answer(db, "PRAGMA integrity_check")
  assert(db:close())
  local after <close> = open(path, key)
  answers[#answers + 1] = answer(after, "PRAGMA integrity_check")
  answers[#answers + 1] = answer(after, "SELECT id, length(b), t FROM a ORDER BY id")
  return table.concat(answers, "\n")
end

--- Which file a run is in.
local runs = 0

--- A random program does the same to an encrypted database, and to one with checksums, as to a plain one.
local function fuzz_an_encrypted_database_acts_as_a_plain_one(tmp: string): Fuzz.Target
  return Fuzz.target({
    name = "encrypted database as a plain one",
    gen = gen,
    check = function(input: string): boolean, string
      runs = runs + 1
      local dir = ("%s/%d"):format(tmp, runs)
      assert(Fs.mkdirs(dir))
      local plain, sealed = run(dir .. "/plain.db", nil, input), run(dir .. "/sealed.db", KEY, input)
      local checked = run(dir .. "/checked.db", CHECKSUMS, input)
      assert(Fs.remove_tree(dir))
      if plain:find("ROLLBACK TO s -> done", 1, true) ~= nil then Fuzz.label("rolled back") end
      if plain:find("WAL -> done", 1, true) ~= nil then Fuzz.label("logged") end
      if plain ~= checked then
        return false, "plain:\n" .. plain .. "\nwith checksums:\n" .. checked
      end
      return plain == sealed, "plain:\n" .. plain .. "\nencrypted:\n" .. sealed
    end,
    requires = { "rolled back", "logged" },
    cost = 4,
  })
end

local function test_keys_of_the_system_open_what_they_made(tmp: string)
  local key = assert(Rand.entropy(32))
  do
    local db <close> = open(tmp .. "/x.db", key)
    assert(db:exec("CREATE TABLE a (t TEXT)"))
  end
  local db <close> = open(tmp .. "/x.db", key)
  assert(answer(db, "SELECT count(*) FROM a") == "0")
end

--- SQLite makes a database of another page size by copying its pages of 4096 bytes over this one.
local function test_a_vacuum_that_changes_the_page_size_fails_and_harms_nothing(tmp: string)
  for _, size in ipairs({ 512, 2048, 8192, 65536 }) do
    local dir = ("%s/%d"):format(tmp, size)
    assert(Fs.mkdirs(dir))
    local path = dir .. "/x.db"
    do
      local db <close> = open(path, KEY)
      assert(db:exec("CREATE TABLE a (t TEXT)"))
      assert(db:run("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500) INSERT INTO a SELECT 'plaintext' || n FROM c"))
      local done, _ = db:exec(("PRAGMA page_size = %d; VACUUM"):format(size))
      assert(not done, tostring(size))
      assert_nowhere(dir, "plaintext")
    end
    local db <close> = open(path, KEY)
    assert(answer(db, "PRAGMA integrity_check") == "ok")
    assert(db:exec("UPDATE a SET t = t || 'more'"))
    assert(answer(db, "SELECT count(*) FROM a WHERE t LIKE 'plaintext%more'") == "500")
    assert_nowhere(dir, "plaintext")
  end
end

--- To SQLite, what a program that stopped left beside the file would be an empty log or journal, which it removes.
local function test_an_attach_without_the_key_leaves_what_a_stopped_program_left(tmp: string)
  for _, mode in ipairs({ "delete", "persist", "wal" }) do
    local path, left = ("%s/%s.db"):format(tmp, mode), ("%s/left-%s.db"):format(tmp, mode)
    local db <close> = open(path, KEY)
    assert(db:exec(("PRAGMA journal_mode = %s; PRAGMA cache_size = 1; CREATE TABLE a (n INTEGER, b BLOB)"):format(mode)))
    assert(db:run("WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 500) INSERT INTO a SELECT n, zeroblob(300) FROM c"))
    assert(db:exec("BEGIN; UPDATE a SET n = n + 1000, b = randomblob(300)"))
    for _, name in ipairs(assert(Fs.list(tmp))) do
      local tail = name:match("^" .. mode .. "%.db(.*)$")
      if tail ~= nil and tail ~= "-shm" then
        assert(Fs.write(left .. tail, assert(Fs.read(tmp .. "/" .. name))))
      end
    end
    assert(db:exec("ROLLBACK"))
    local plain <close> = open(tmp .. "/plain.db")
    local done, why = plain:run("ATTACH ?1 AS x", { left })
    assert(not done and why.code == Sqlite.NOTADB, tostring(why))
    local again <close> = open(left, KEY)
    assert(answer(again, "SELECT count(*), min(n), max(n) FROM a") == "500|1|500", mode)
  end
end

local function test_a_copy_with_a_key_lets_other_tasks_run_as_it_waits(tmp: string)
  local first <close> = open(tmp .. "/x.db")
  assert(first:exec("CREATE TABLE a (t TEXT); BEGIN EXCLUSIVE"))
  local second <close> = open(tmp .. "/x.db")
  local ended = false
  Poll.run(function()
    Poll.spawn(function()
      assert(second:snapshot(tmp .. "/copy.db", { key = KEY }))
      assert(ended)
    end)
    Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(20)))
      ended = true
      assert(first:exec("INSERT INTO a VALUES ('t'); COMMIT"))
    end)
  end)
  local copy <close> = open(tmp .. "/copy.db", KEY)
  assert(answer(copy, "SELECT t FROM a") == "t")
end
