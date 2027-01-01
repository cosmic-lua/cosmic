--- The other program of cosmic/watch_test.tl, a main for [`Fake.build`]: it writes its second word to the file that its first word
--- names, or, where that is a number, each number up to it, one after another.
--- Where it is "watches", it prints a line and waits until the file changes.
--- Where it is "locks", the file is a database, and its status is 3 where another program has the write lock of that.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
-- What a program must hold to have its parent's volumes.
local _ = require("cosmic.volume")
local Watch = require("cosmic.watch")

local function main(words: {string}): integer
  local name, text = words[1]!, words[2]!
  if text == "locks" then
    local db <close> = assert(Sqlite.open(name, { writable = true }))
    db:busy_timeout(0)
    local took, _ = db:exec("BEGIN IMMEDIATE")
    return if took == nil then 3 else 0 end
  end
  if text == "watches" then
    local watch <close> = assert(Watch.open({ name }))
    assert(Fs.stdout:write("watches\n"))
    assert(watch:wait(Clock.seconds(8)))
    return 0
  end
  local count = math.tointeger(tonumber(text))
  if count == nil then assert(Fs.write(name, text)) end
  for i = 1, count or 0 do
    assert(Fs.write(name, tostring(i)))
  end
  return 0
end

return main
