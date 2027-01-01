--- Child process for cosmic/sqlite_key_test.tl, built with [`Fake.build`]. Opens the database at PATH using
--- a key of 32 `k` characters, or with its checksums if it has them.
---
--- - `stop PATH MODE` changes every line in a transaction whose pages are in the file, and is killed there.
--- - `add PATH TIMES` counts up TIMES times, one transaction each.

local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")

local function main(words: {string}): integer
  local head = assert(Fs.read(words[2]!)):sub(1, 8)
  local db <close> = assert(Sqlite.open(words[2]!, { writable = true, key = if head == "cosmic-2" then nil else ("k"):rep(32) end }))
  if words[1] == "add" then
    for _ = 1, assert(math.tointeger(tonumber(words[3]!))) do
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    return 0
  end
  assert(db:exec("PRAGMA cache_size = 1"))
  if words[3] == "wal" then
    -- This update is committed, so it is kept even though it is only in the log.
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
