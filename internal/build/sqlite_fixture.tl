--- One cell, one refusal and the raw connection of a database, for the tests of SQLite. Test support.

local Sqlite = require("cosmic.sqlite")
local type sqlite = require("internal.cosmic.sqlite")
local type Failure = require("cosmic.failure")

local record sqlite_fixture
end

--- The one text cell `sql` returns on `db`.
function sqlite_fixture.answer(db: Sqlite.Handle, sql: string): string
  return assert(assert(db:rows(sql))[1]):text(1)
end

--- The one integer cell `sql` returns on `db`.
function sqlite_fixture.figure(db: Sqlite.Handle, sql: string): integer
  return assert(assert(db:rows(sql))[1]):integer(1)
end

--- Checks that calling `f` raises an error that holds `wanted`.
function sqlite_fixture.raises_saying(wanted: string, f: function())
  local ok, why = pcall(f)
  assert(not ok, "it did not raise")
  assert(tostring(why):find(wanted, 1, true) ~= nil, tostring(why))
end

--- The connection [`Sqlite.open`] opens at `path`, under the typed handle a test of the raw calls reaches past: nil and
--- why where it does not open.
function sqlite_fixture.connection(path: string, opts?: Sqlite.OpenOptions): (sqlite.Handle) | (nil, Failure)
  local handle, why = Sqlite.open(path, opts)
  if handle == nil then return nil, why end
  return handle.connection
end

--- The raw calls as a test reads them, a value or the reason why not: whether `sql` ran.
function sqlite_fixture.exec(db: sqlite.Handle, sql: string): boolean, string
  local outcome = db:exec_result(sql)
  if outcome.code ~= 0 then return false, outcome.reason end
  return true, ""
end

--- The statement `sql` prepares.
function sqlite_fixture.prepare(db: sqlite.Handle, sql: string): sqlite.Statement?, string
  local outcome = db:prepare_result(sql)
  if outcome is sqlite.PrepareResult then return nil, outcome.reason end
  return outcome, ""
end

--- "row" or "done".
function sqlite_fixture.step(statement: sqlite.Statement): string?, string
  local outcome = statement:step_result()
  if outcome is sqlite.ExecResult then return nil, outcome.reason end
  return outcome, ""
end

--- Whether the run `statement` is rewound from had not failed.
function sqlite_fixture.reset(statement: sqlite.Statement): boolean, string
  local outcome = statement:reset_result()
  if outcome is sqlite.ExecResult then return false, outcome.reason end
  return true, ""
end

--- The next row of `q`, which must have one.
function sqlite_fixture.next_row(q: Sqlite.Query): Sqlite.Row
  local row, why = q:next()
  assert(row ~= nil, why)
  assert(row ~= false, "the query ended")
  return row
end

return sqlite_fixture
