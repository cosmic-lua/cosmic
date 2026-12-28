--- What a session store holds, for the tests of the stores. Test support.

local Session = require("cosmic.web.session")
local Sqlite = require("cosmic.sqlite")

local record session_fixture
end

--- Returns the session data that `store` loads for `token`, or nil if none exists. Raises if `store:load` fails.
function session_fixture.loaded(store: Session.Store, token: string, now: integer, cookie: string): Session.Data?
  local data, why = store:load(token, now, cookie)
  if data == nil then error(tostring(why)) end
  if data == false then return nil end
  return data
end

--- Returns the number of rows in the session table.
function session_fixture.count(db: Sqlite.Handle): integer
  local rows = assert(db:rows("SELECT count(*) FROM web_sessions"))
  local row = assert(rows[1], "a count query returns one row")
  return row:integer(1)
end

return session_fixture
