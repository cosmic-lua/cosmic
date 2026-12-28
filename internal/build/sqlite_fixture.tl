--- Test support for SQLite: single-cell queries, error assertions, and access to raw database connections.

local Sqlite = require("cosmic.sqlite")
local type sqlite = require("internal.cosmic.sqlite")
local type Failure = require("cosmic.failure")

local record sqlite_fixture
end

--- Returns the single text cell produced by `sql` on `db`.
function sqlite_fixture.answer(db: Sqlite.Handle, sql: string): string
  return assert(assert(db:rows(sql))[1]):text(1)
end

--- Returns the single integer cell produced by `sql` on `db`.
function sqlite_fixture.figure(db: Sqlite.Handle, sql: string): integer
  return assert(assert(db:rows(sql))[1]):integer(1)
end

--- Checks that calling `f` raises an error that holds `wanted`.
function sqlite_fixture.raises_saying(wanted: string, f: function())
  local ok, why = pcall(f)
  assert(not ok, "it did not raise")
  assert(tostring(why):find(wanted, 1, true) ~= nil, tostring(why))
end

--- Opens `path` with [`Sqlite.open`] and returns the underlying raw connection (bypassing the typed handle for
--- raw-call tests), or nil and a failure if opening fails.
function sqlite_fixture.connection(path: string, opts?: Sqlite.OpenOptions): (sqlite.Handle) | (nil, Failure)
  local handle, why = Sqlite.open(path, opts)
  if handle == nil then return nil, why end
  return handle.connection
end

--- Runs `sql` on the raw handle `db`. Returns true and "" on success, or false and the failure reason.
function sqlite_fixture.exec(db: sqlite.Handle, sql: string): boolean, string
  local outcome = db:exec_result(sql)
  if outcome.code ~= 0 then return false, outcome.reason end
  return true, ""
end

--- Prepares `sql` on the raw handle `db`. Returns the statement and "", or nil and the failure reason.
function sqlite_fixture.prepare(db: sqlite.Handle, sql: string): sqlite.Statement?, string
  local outcome = db:prepare_result(sql)
  if outcome is sqlite.PrepareResult then return nil, outcome.reason end
  return outcome, ""
end

--- Steps `statement`. Returns "row" or "done" and "", or nil and the failure reason.
function sqlite_fixture.step(statement: sqlite.Statement): string?, string
  local outcome = statement:step_result()
  if outcome is sqlite.ExecResult then return nil, outcome.reason end
  return outcome, ""
end

--- Resets `statement`. Returns true and "" if the previous run did not fail, or false and the failure reason.
function sqlite_fixture.reset(statement: sqlite.Statement): boolean, string
  local outcome = statement:reset_result()
  if outcome is sqlite.ExecResult then return false, outcome.reason end
  return true, ""
end

--- Returns the next row of `q`, raising an error if the query fails or has no more rows.
function sqlite_fixture.next_row(q: Sqlite.Query): Sqlite.Row
  local row, why = q:next()
  assert(row ~= nil, why)
  assert(row ~= false, "the query ended")
  return row
end

return sqlite_fixture
