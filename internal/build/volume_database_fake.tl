--- The child of cosmic/volume_database_test.tl, a main for [`Fake.build`]: `add PATH TIMES` counts up in the database at
--- PATH, a transaction for each, and `stop PATH` is killed within a transaction whose first pages are in the file.

local Failure = require("cosmic.failure")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
-- What a program must hold to have its parent's volumes.
local _ = require("cosmic.volume")

local function main(words: {string}): integer
  local db <close> = assert(Sqlite.open(words[2]!, { writable = true }))
  if words[1] == "add" then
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
