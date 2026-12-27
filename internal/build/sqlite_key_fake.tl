--- The child of cosmic/sqlite_key_test.tl, a main for [`Fake.build`]: `stop PATH MODE` changes every line of the encrypted
--- database at PATH, whose key is 32 `k`, within a transaction of which pages are in the file, and is killed there; `add
--- PATH TIMES` counts up in it, a transaction for each.

local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local function main(words: {string}): integer
  local db <close> = assert(Sqlite.open(words[2]!, { writable = true, key = ("k"):rep(32) }))
  if words[1] == "add" then
    for _ = 1, assert(math.tointeger(tonumber(words[3]!))) do
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    return 0
  end
  assert(db:exec("PRAGMA cache_size = 1"))
  if words[3] == "wal" then
    -- Committed, and so kept, though it is in the log alone.
    assert(db:exec("PRAGMA wal_autocheckpoint = 0; UPDATE counted SET n = 7"))
  end
  local _, _ = db:transact(function(): (true) | (nil, Failure)
    assert(db:run("UPDATE line SET text = 'lost'"))
    assert(sys.kill(sys.getpid(), sys.SIGKILL))
    return true
  end)
  return 1
end

return main
