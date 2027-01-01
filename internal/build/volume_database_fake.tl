--- Child program for cosmic/volume_database_test.tl and internal/cosmic/volume_server_test.tl, built as a main with
--- [`Fake.build`]:
--- - `add PATH TIMES PAGES` counts up in the database at PATH, using one transaction per increment. With PAGES, a log of more
---   pages goes back to the database.
--- - `again PATH TIMES` does the same, and opens the database for each.
--- - `stop PATH` is killed inside a transaction whose first pages are in the file.
--- - `play DIRECTORY KEY` plays the statements of its input there, and prints what they answered. With KEY, the database is
---   encrypted.
--- - `beside PATH` uses the database at PATH while tasks write long files beside it.
--- - `log PATH` writes a database at PATH that has a write-ahead log, alone and then beside another connection.
--- - `hold PATH HOW` takes the lock HOW of the file at PATH, prints a line, and ends at the end of its input.
--- - `after PROGRAM PATH` has the program PROGRAM take the lock and end, and takes it at once after, many times.
--- - `waits PATH MS` waits MS for the lock, and prints `got` or the name of the errno.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
-- A program must load this module to receive its parent's volumes.
local _ = require("cosmic.volume")
local volume_database_play = require("internal.build.volume_database_play")

--- Uses the database at `path` in one task while others are part way through what they send to the server.
local function beside(path: string)
  local long = ("x"):rep(3 << 20)
  assert(Fs.write(path .. "0", ""))
  local db <close> = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE a (t TEXT)"))
  Poll.run(function()
    local writing = 0
    for i = 1, 3 do
      local _ = Poll.spawn(function()
        writing = writing + 1
        for _ = 1, 3 do
          assert(Fs.write(path .. tostring(i), long))
        end
        writing = writing - 1
      end)
    end
    local met = 0
    repeat
      assert(Clock.sleep(0))
      if writing > 0 then met = met + 1 end
      assert(db:run("INSERT INTO a VALUES ('one')"))
      -- By a name that the current directory, which the tasks use too, completes.
      local again <close> = assert(Sqlite.open(path))
      assert(volume_database_play.answer(again, "SELECT min(t) AS t FROM a") == "one")
      assert(db:snapshot(path .. ".copy", { replace = true }))
    until writing == 0
    assert(met > 3)
  end)
  assert(volume_database_play.answer(db, "SELECT integrity_check AS t FROM pragma_integrity_check") == "ok")
end

--- Whether the database at `path` cannot be read.
local function is_refused(path: string): boolean
  local db, _ = Sqlite.open(path, { writable = true, busy_timeout_ns = 0 })
  if db == nil then return true end
  local rows, _ = db:rows("SELECT t FROM a")
  assert(db:close())
  return rows == nil
end

local function main(words: {string}): integer
  local path = words[2]!
  if words[1] == "play" then
    assert(Fs.stdout:write(volume_database_play.play(path, assert(Stream.read_all(Stream.from_fd(0))), if words[3] ~= "" then words[3] else nil end)))
    return 0
  elseif words[1] == "again" then
    for _ = 1, assert(math.tointeger(tonumber(words[3]!))) do
      local db <close> = assert(Sqlite.open(path, { writable = true }))
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    return 0
  elseif words[1] == "beside" then
    beside(path)
    return 0
  elseif words[1] == "log" then
    do
      local alone <close> = assert(Sqlite.open(path, { writable = true, exclusive = true, wal = true }))
      assert(alone:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
      assert(is_refused(path))
    end
    local again <close> = assert(Sqlite.open(path, { writable = true }))
    assert(not is_refused(path))
    assert(volume_database_play.answer(again, "SELECT t FROM a") == "one")
    return 0
  elseif words[1] == "hold" then
    local fd = assert(sys.open(path, sys.O_RDWR))
    assert(sys.flock(fd, if words[3] == "shared" then "shared" else "exclusive" end, 0))
    assert(Fs.stdout:write("held\n"))
    local _, _ = Stream.read_all(Stream.from_fd(0))
    return 0
  elseif words[1] == "after" then
    local fd = assert(sys.open(words[3]!, sys.O_RDWR))
    for _ = 1, 20 do
      local ran = assert(Child.run({ path, "waits", words[3]!, "0" }, { stdout = "capture", timeout_ns = Child.FOREVER }))
      assert(ran.stdout == "got")
      assert(sys.flock(fd, "exclusive", 0))
      assert(sys.flock(fd, "unlock"))
    end
    return 0
  elseif words[1] == "waits" then
    local fd = assert(sys.open(path, sys.O_RDWR))
    local got, _, errno = sys.flock(fd, "exclusive", assert(math.tointeger(tonumber(words[3]!))))
    assert(Fs.stdout:write(if got then "got" else sys.errno_name(errno) or "" end))
    return 0
  end
  local db <close> = assert(Sqlite.open(path, { writable = true }))
  if words[1] == "add" then
    if words[4] ~= nil then assert(db:exec("PRAGMA wal_autocheckpoint = " .. words[4]!)) end
    for _ = 1, assert(math.tointeger(tonumber(words[3]!))) do
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    return 0
  end
  assert(db:exec("PRAGMA cache_size = 1"))
  local _, _ = db:transact(function(): (true) | (nil, Failure)
    assert(db:run("UPDATE line SET text = 'lost'"))
    assert(sys.kill(sys.getpid(), sys.SIGKILL))
    return true
  end)
  return 1
end

return main
