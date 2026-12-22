--- What a session store holds, for the tests of the stores. Test support.

local Session = require("cosmic.web.session")
local Sqlite = require("cosmic.sqlite")

local record session_fixture
end

--- The data a store loads for `token`, nil where it names none; a store that failed raises.
function session_fixture.loaded(store: Session.Store, token: string, now: integer, cookie: string): Session.Data?
  local data, why = store:load(token, now, cookie)
  if data == nil then error(tostring(why)) end
  if data == false then return nil end
  return data
end

--- The number of rows in the session table.
function session_fixture.count(db: Sqlite.Handle): integer
  local rows = assert(db:rows("SELECT count(*) FROM web_sessions"))
  local row = assert(rows[1], "a count query answers one row")
  return row:integer(1)
end

return session_fixture
