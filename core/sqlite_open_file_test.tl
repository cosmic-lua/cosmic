--- A database file beside the program's other files: a close of one that a
--- connection holds a lock on waits for the lock.
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local process = require("internal.cosmic.process")
local sys = require("cosmic.sys")
local ChildToolFixture = require("internal.build.child_tool_fixture")

Test.policy{ profiles = { "cosmic" } }

--- What another process meets as it takes the write lock of the database at `path`: "free" or "held".
local function elsewhere(path: string): string
  local child <close> = ChildToolFixture.streaming(([[
local Sqlite = require("cosmic.sqlite")
local db = assert(Sqlite.open(%q, { writable = true, busy_timeout_ns = 0 }))
print(if db:exec("BEGIN EXCLUSIVE") then "free" else "held" end)
assert(db:close())
]]):format(path))
  local said = Test.line(Stream.lines(assert(child.stdout_stream)))
  assert(assert(child:wait(Clock.seconds(5))).ok)
  return said
end

local function database(path: string): Sqlite.Handle
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
  return db
end

local function test_reads_of_a_locked_database_keep_its_lock(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  -- A descriptor gets the lowest free number, which grows with those left open.
  local before = assert(sys.open(path, sys.O_RDONLY))
  assert(sys.close(before))
  assert(db:exec("BEGIN IMMEDIATE"))
  assert(sys.link(path, tmp .. "/other-name"))
  assert(sys.symlink(path, tmp .. "/link"))
  local dir <close> = assert(Fs.dir(assert(sys.realpath(tmp))))
  local whole = assert(Fs.read(path))
  for _ = 1, 20 do
    for _, name in ipairs({ "/db", "/other-name", "/link" }) do
      assert(Fs.read(tmp .. name) == whole, "each read begins at the start")
    end
    assert(dir:read("db") == whole)
  end
  assert(elsewhere(path) == "held")
  local kept = assert(sys.open("/dev/null", sys.O_RDONLY))
  assert(sys.close(kept))
  assert(kept <= before + 4, ("the next descriptor was %d, then %d"):format(before, kept))
  -- Refused or not, the table has read the file.
  local _, _ = db:exec(("CREATE VIRTUAL TABLE temp.lines USING csv(filename=%s)"):format(Sqlite.literal(path)))
  assert(elsewhere(path) == "held")
  assert(db:exec("COMMIT"))
  assert(elsewhere(path) == "free")
  assert(db:close())
end

--- A copy of a descriptor shares its offset, so what it was copied from is not read from again.
local function test_a_descriptor_that_was_copied_is_not_used_again(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  assert(db:exec("BEGIN IMMEDIATE"))
  local first = assert(sys.open(path, sys.O_RDONLY))
  local copy = assert(sys.dup(first))
  assert(sys.read(first, 6) == "SQLite")
  assert(sys.close(first))
  assert(Fs.read(path))
  assert(sys.read(copy, 7) == " format", "the copy goes on from its own place")
  assert(sys.close(copy))
  assert(elsewhere(path) == "held")
  assert(db:close())
end

local function test_a_file_opened_before_the_lock_closes_after_it(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  local plain = assert(sys.open(path, sys.O_RDONLY))
  local target = assert(sys.open(path, sys.O_RDONLY))
  local null = assert(sys.open("/dev/null", sys.O_RDONLY))
  assert(db:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (2)"))
  assert(sys.close(plain))
  assert(sys.fstat(plain) ~= nil, "the descriptor waits for the lock")
  local again, _, again_errno = sys.close(plain)
  assert(not again and again_errno == sys.EBADF, "it is closed once")
  local over, _, errno = sys.dup2(null, target)
  assert(not over and sys.errno_name(errno) == "EBUSY")
  assert(elsewhere(path) == "held")
  assert(db:exec("COMMIT"))
  assert(sys.fstat(plain) == nil, "the descriptor went with the lock")
  assert(sys.dup2(null, target))
  assert(sys.close(target))
  assert(sys.close(null))
  assert(elsewhere(path) == "free")
  assert(assert(db:rows("SELECT count(*) FROM t"))[1]!:integer(1) == 2)
  assert(db:close())
end

local function test_a_write_ahead_database_is_held_until_its_handle_closes(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  assert(db:wal())
  assert(db:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (2)"))
  for _ = 1, 3 do
    for _, suffix in ipairs({ "", "-shm", "-wal" }) do assert(Fs.read(path .. suffix)) end
  end
  assert(elsewhere(path) == "held")
  assert(db:exec("COMMIT"))
  assert(db:close())
  assert(#assert(Fs.read(path)) > 0)
end

local function test_an_unlocked_connection_leaves_another_s_lock(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  assert(database(tmp .. "/other"):close())
  assert(db:exec("BEGIN IMMEDIATE"))
  -- An immutable handle's own name is a URI, so SQL on it may name others.
  local other = assert(Sqlite.open(tmp .. "/other", { immutable = true }))
  assert(other:exec("ATTACH " .. Sqlite.literal("file:" .. path .. "?vfs=unix-none&mode=ro") .. " AS held"))
  assert(other:rows("SELECT count(*) FROM held.t"))
  assert(other:close())
  assert(elsewhere(path) == "held")
  assert(db:close())
end

local function test_a_copy_of_the_process_holds_no_lock(tmp: string)
  local path = tmp .. "/db"
  local db = database(path)
  assert(db:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (2)"))
  local kept = assert(sys.open(path, sys.O_RDONLY))
  assert(sys.close(kept))
  local pid, trouble = process.fork(false)
  if pid == nil then Test.skip("this host forks no copy of the process: " .. trouble) end
  if pid == 0 then
    -- What the process kept shares its offset with the copy's.
    local other, _ = sys.open(path, sys.O_RDONLY)
    Sqlite.disown()
    local data, _ = Fs.read(path)
    local own, _ = Sqlite.open(path, { writable = true, busy_timeout_ns = 0 })
    local wrote = own ~= nil and own:exec("INSERT INTO t VALUES (3)") == true
    sys.exit(if other ~= nil and other ~= kept and data ~= nil and own ~= nil and not wrote then 0 else 1 end)
  end
  assert(assert(process.waitpid(assert(pid), false)).code == 0, "the copy reads the file, and meets the lock")
  assert(sys.open(path, sys.O_RDONLY) == kept, "the process reads through it again")
  assert(sys.close(kept))
  assert(elsewhere(path) == "held")
  assert(db:exec("COMMIT"))
  assert(db:close())
end
