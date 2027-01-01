--- Plays statements on two connections to one database, for cosmic/volume_database_test.tl and the program of
--- internal/build/volume_database_fake.tl.

local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")

local record volume_database_play
end

--- Returns what a query answers, its rows and columns as text.
function volume_database_play.answer(db: Sqlite.Handle, sql: string): string
  local rows, why = db:rows("SELECT coalesce(group_concat(t, ' '), '') FROM (" .. sql .. ")")
  if rows == nil then return tostring(why) end
  return rows[1]!:text(1)
end

--- Runs each line of `input`, a connection (1 or 2) and a statement, on the database x.db in `directory`, and returns all
--- that the connections answered. With `key`, the database is encrypted.
function volume_database_play.play(directory: string, input: string, key?: string): string
  local answer = volume_database_play.answer
  assert(Fs.mkdirs(directory))
  local path = directory .. "/x.db"
  local one <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0, key = key }))
  local two <close> = assert(Sqlite.open(path, { writable = true, busy_timeout_ns = 0, key = key }))
  -- Wait for no disk: the answers are the same, and a busy one takes longer than the test may.
  assert(one:exec("PRAGMA synchronous = OFF; PRAGMA cache_size = 2; CREATE TABLE a (k INTEGER PRIMARY KEY, t TEXT)"))
  assert(two:exec("PRAGMA synchronous = OFF; PRAGMA cache_size = 2"))
  local said: mut {string} = {}
  for who, sql in input:gmatch("(%d) ([^\n]+)") do
    local db = if who == "1" then one else two end
    local done, why = db:exec(sql)
    said[#said + 1] = who .. " " .. sql .. ": " .. (if done then "done" else tostring(why) end) .. " " ..
      answer(db, "SELECT count(*) || ':' || total(length(t)) || ':' || total(k) AS t FROM a")
  end
  local _, _ = one:exec("ROLLBACK")
  local _, _ = two:exec("ROLLBACK")
  said[#said + 1] = answer(one, "SELECT k || t AS t FROM a") .. answer(two, "SELECT integrity_check AS t FROM pragma_integrity_check")
  return table.concat(said, "\n")
end

return volume_database_play
