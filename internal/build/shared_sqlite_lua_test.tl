--- The retry of a busy cache is by SQLite's captured codes, and it waits out a real holder: a separate process
--- opens the cache with [`internal.build.shared_sqlite`] while this one holds the whole file, and gets it once this one lets go.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local _ = require("internal.build.shared_sqlite") -- the child loads it

Test.policy{ profiles = { "cosmic" } }

-- TODO: test that the retry follows SQLite's captured codes and not the words of its reasons, as a child once did by
-- replacing [`Sqlite.Handle.rows`] with one that returned a busy or a locked code in other words (and an unrelated
-- error that held the word "busy"), once a test can make SQLite return so without replacing a field of the library's table.
local function test_a_busy_cache_is_opened_once_its_holder_lets_go(tmp: string)
  local path = tmp .. "/cache.db"
  local seed = assert(Sqlite.open(path, { writable = true }))
  assert(seed:exec("CREATE TABLE kept (x); INSERT INTO kept VALUES (1)"))
  assert(seed:close())
  local holder = assert(Sqlite.open(path, { writable = true }))
  assert(holder:exec("BEGIN EXCLUSIVE"))
  local script = [[
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local shared_sqlite = require("internal.build.shared_sqlite")
local path, trying = ...
if path == nil or trying == nil then return 2 end
assert(Fs.write(trying, ""))
local db, trouble = shared_sqlite.open(path, function(_: Sqlite.Handle): boolean, string
  return true, ""
end, 5000000000)
if db == nil then
  print(trouble)
  return 1
end
print("opened")
assert(db:close())
return 0
]]
  local trying = tmp .. "/trying"
  local command = Test.cosmic({ "-e", script, path, trying },
    { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(20) })
  local child = assert(Child.start(command.argv, command.options))
  -- It is waiting on the holder, not failing: it has not finished 150 ms after it began to open.
  local waited = 0
  while not assert(Fs.status(trying)).exists do
    assert(waited < 15000, "the child never began to open the cache")
    assert(Clock.sleep(Clock.ms(1)))
    waited = waited + 1
  end
  assert(Clock.sleep(Clock.ms(150)))
  assert(not assert(child:try_wait()).finished, "the open did not wait for the holder")
  assert(holder:exec("COMMIT"))
  assert(holder:close())
  local result = assert(child:wait(Clock.seconds(15)))
  assert(result.ok and result.stdout == "opened\n", tostring(result.stdout) .. tostring(result.stderr))
end
