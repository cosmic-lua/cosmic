--- SQLite, typed: cosmic's embedded SQL database, a `db` in one file or in
--- memory, with no server and nothing to install.
---
--- Values keep their type: text and bytes are different, and a parameter
--- is bound by naming what it is. A handle's methods give the shapes a
--- caller wants: a query that yields rows, all at once (`db:rows`) or
--- one at a time (`db:query`), a statement run once (`db:run`), and a
--- transaction that rolls back when the work inside it fails
--- (`db:transact`); each returns nil and a [`Failure`] when
--- SQLite refuses.
---
--- Parameters are a list of values, one per `?N`, in order; a result
--- row is read a column at a time by the type the caller expects, from
--- 1:
---
---     local db = assert(Sqlite.open("notes.db", { writable = true }))
---     assert(db:exec("CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, body TEXT)"))
---     assert(db:run("INSERT INTO t (body) VALUES (?1)", { "hi" }))
---     local rows = assert(db:rows("SELECT id, body FROM t WHERE id = ?1",
---       { db:last_insert_rowid() }))
---     local row = rows[1]!
---     print(row:integer(1), row:text(2)) -- 1  hi
---
--- An integer, a float, a string (as text) and a boolean (as 1 or 0) bind
--- as themselves; `Sqlite.blob(b)` binds bytes as a blob and [`Sqlite.NULL`]
--- binds NULL ([`Sqlite.Param`]), as `{ note or Sqlite.NULL }` does for a
--- `note: string?` that is nil. A [`Sqlite.Row`] is not a list:
--- `row:text(2)`, `row:integer(2)`, `row:number(2)` and `row:blob(2)` return
--- column 2 when it holds that type, and raise when it does not;
--- [`Handle.map`] turns each row into a record of such reads.
---
--- To query a database file from the shell, `cosmic sql '<statement>'
--- notes.db` runs one read-only statement; no `sqlite3` binary or
--- other language is needed.
---
--- To copy tables between database files, open the target writable and
--- `ATTACH` the other file; [the SQL guide](../doc/guides/sql.md) has the
--- sections "copying tables between files" and "prepared statements".
--- `cosmic sql` cannot attach.
---
--- SQLite's JSON functions read JSON5 always, and in cosmic's copy `#`
--- line comments too, as `cosmic.json` does given `hash_comments`: a
--- text in YAML's flow style reads the same through either.
---
--- Every handle has the SQL functions, virtual tables and
--- collations [the SQL guide](../doc/guides/sql.md) lists, and only those:
--- SQLite's own, its math and percentile functions, cosmic's (`REGEXP`
--- is [`cosmic.regex`]'s engine), and the extensions from SQLite's
--- `ext/misc/` the core is built with (`generate_series`, `decimal`,
--- `uuid`, `base64`, ...).

-- The raw module behind this one lives under the reserved
-- `internal.cosmic.` namespace, which only cosmic's own tree may require
-- (see cosmic/store.tl for why it is off the public surface).
local type raw_sqlite = require("internal.cosmic.sqlite")

local sqlite = require("internal.cosmic.sqlite")
local type Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local sys = require("cosmic.sys")
local Measured = require("internal.cosmic.measured")
local Waits = require("internal.cosmic.waits")

--- The SQLite storage class of a result cell, as [`Sqlite.Row.kind`] names
--- it.
local enum Kind
  "null"
  "integer"
  "number"
  "text"
  "blob"
end

--- One result row. Every accessor is positional, so a `SELECT` whose
--- columns are reordered still type-checks and reads the wrong column:
--- [`Handle.map`] keeps the column order beside the reads, in one
--- function, and is the way to read rows rather than numbering columns
--- at each call.
---
--- A row is read a column at a time. A column is its position
--- from 1; the accessor names the type the caller expects, and a
--- column of any other type raises, as does a position the row has no
--- column at, so a query that does not yield what the reader assumed
--- fails where it is read, not later. A row is no list: it has no
--- numeric keys, and `#row` is not its length (use `count`). Code the
--- checker does not see (a cast, an `any`, a Lua chunk) that indexes a row
--- reads the row's internal slots, kinds mixed with values, and nothing
--- refuses it: read a row only through its accessors.
---
---     local db = assert(Sqlite.memory())
---     local rows = assert(db:rows("SELECT 7, 'seven', NULL, x'ff'"))
---     local row = rows[1]!
---     print(row:count(), row:integer(1), row:text(2), row:null(3), #row:blob(4))
---
--- `rows` returns, and [`Handle.query`] reads, rows that keep each
--- column's SQLite type.
local interface Row
  --- The number of columns.
  count: function(Row): integer
  --- The type of the column: `"null"` for SQL NULL.
  kind: function(Row, integer): Kind
  --- Whether the column is SQL NULL.
  null: function(Row, integer): boolean
  --- The column of an INTEGER cell. A number, text or NULL cell raises.
  integer: function(Row, integer): integer
  --- The column of an INTEGER or REAL cell, an integer as the nearest
  --- float (one beyond 2^53 rounds). A REAL cell is returned as stored,
  --- `-0.0` included. Text, a blob or NULL raises.
  number: function(Row, integer): number
  --- The column of a TEXT cell. An integer, number, blob or NULL cell
  --- raises.
  text: function(Row, integer): string
  --- The bytes of a BLOB cell. Any other cell raises.
  blob: function(Row, integer): Codec.Bytes
  --- The bytes of a TEXT or BLOB cell, for a column that may hold
  --- either. An integer, number or NULL cell raises.
  bytes: function(Row, integer): string
  --- The cell as SQLite casts it to text (`CAST(x AS TEXT)`): an integer
  --- or a number as SQLite writes it, the bytes of a text or a blob, and
  --- nil for NULL. It is how a cell of any type is shown.
  as_text: function(Row, integer): string?
  --- Every column as `text` returns it, in order, as a new list. A
  --- column of another type raises.
  texts: function(Row): {string}
  --- Every column as [`as_text`] shows it, in order, as a new list, with
  --- "" for NULL: how a row of any types is shown whole, as a test or a
  --- listing prints it. A program that reads a column reads it by its
  --- type instead.
  as_texts: function(Row): {string}
  --- The parameter that binds this column back as it is, of the type
  --- `kind` names: `{ integer = n }`, `{ number = x }`, `{ text = s }`,
  --- `{ blob = b }`, and `{}` for NULL. It is how a row is copied to
  --- another table.
  value: function(Row, integer): raw_sqlite.Value
end

-- A row is one table with a metatable, so reading a result allocates
-- the row and nothing per cell. It holds each cell as two slots, the
-- cell's kind then its value (`false` for NULL, which a table cannot
-- hold as nil). A text row is one whose every cell is text. Only the
-- accessors below look inside.
local record Stored is {any}, Row
end

--- The metatable of every row the core makes.
local row_mt <const>: metatable<Stored> = { __index = Stored }

--- What a cell of kind `kind` is called in a failure.
local function described(kind: Kind): string
  if kind == "null" then return "NULL" end
  if kind == "integer" then return "an integer" end
  if kind == "number" then return "a number" end
  if kind == "blob" then return "a blob" end
  return "text"
end

--- The kind a row stored for a cell.
local function kind_of(stored: any): Kind
  if stored == "integer" then return "integer" end
  if stored == "number" then return "number" end
  if stored == "text" then return "text" end
  if stored == "blob" then return "blob" end
  return "null"
end

--- The kind and value of column `index` of `row`, which `name` reads.
--- Raises, blaming the caller of the accessor that called this, unless
--- `index` is a position the row has a column at.
local function cell_at(row: Stored, index: integer, name: string): Kind, any
  local count = #row // 2
  if index < 1 or index > count then
    error("sqlite: row:" .. name .. "(" .. tostring(index) .. "): the row has " .. tostring(count) ..
        (if count == 1 then " column" else " columns" end), 3)
  end
  local at = 2 * index - 1
  return kind_of(row[at]), row[at + 1]
end

--- The failure of reading column `index` as `wants` when it holds a
--- cell of kind `kind`, blaming the caller of the accessor that raises
--- it.
local function mismatch(name: string, index: integer, kind: Kind, wants: string): string
  return "sqlite: row:" .. name .. "(" .. tostring(index) .. "): column " .. tostring(index) .. " is " ..
    described(kind) .. ", not " .. wants ..
    (if kind == "null" then ": where it may be NULL, ask row:null(" .. tostring(index) .. ") first" else "" end)
end

function Stored.count(self: Stored): integer
  return #self // 2
end

function Stored.kind(self: Stored, index: integer): Kind
  local kind, _ = cell_at(self, index, "kind")
  return kind
end

function Stored.null(self: Stored, index: integer): boolean
  local kind, _ = cell_at(self, index, "null")
  return kind == "null"
end

function Stored.integer(self: Stored, index: integer): integer
  local kind, held = cell_at(self, index, "integer")
  if held is integer then return held end
  error(mismatch("integer", index, kind, "an integer"), 2)
end

function Stored.number(self: Stored, index: integer): number
  local kind, held = cell_at(self, index, "number")
  if held is integer then return held + 0.0 end
  if held is number then return held end
  error(mismatch("number", index, kind, "a number or an integer"), 2)
end

function Stored.text(self: Stored, index: integer): string
  local kind, held = cell_at(self, index, "text")
  if kind == "text" and held is string then return held end
  error(mismatch("text", index, kind, "text"), 2)
end

function Stored.blob(self: Stored, index: integer): string
  local kind, held = cell_at(self, index, "blob")
  if kind == "blob" and held is string then return held end
  error(mismatch("blob", index, kind, "a blob"), 2)
end

function Stored.bytes(self: Stored, index: integer): string
  local kind, held = cell_at(self, index, "bytes")
  if held is string then return held end
  error(mismatch("bytes", index, kind, "text or a blob"), 2)
end

function Stored.as_text(self: Stored, index: integer): string?
  local _, held = cell_at(self, index, "as_text")
  if held is string then return held end
  if held is integer then return string.format("%d", held) end
  if held is number then return sqlite.number_text(held) end
  return nil
end

function Stored.texts(self: Stored): {string}
  local out: mut {string} = {}
  for index = 1, #self // 2 do
    local kind, held = cell_at(self, index, "texts")
    if kind == "text" and held is string then
      out[#out + 1] = held
    else
      error(mismatch("texts", index, kind, "text"), 2)
    end
  end
  return out
end

function Stored.as_texts(self: Stored): {string}
  local out: mut {string} = {}
  for index = 1, #self // 2 do
    out[index] = self:as_text(index) or ""
  end
  return out
end

function Stored.value(self: Stored, index: integer): raw_sqlite.Value
  local kind, held = cell_at(self, index, "value")
  if held is integer then return { integer = held } end
  if held is number then return { number = held } end
  if held is string then
    if kind == "blob" then return { blob = held } end
    return { text = held }
  end
  return {}
end

--- The failure SQLite returned as `outcome`, its codes kept.
local function failed(outcome: raw_sqlite.Outcome): Failure
  local reason = if outcome.reason ~= "" then outcome.reason else "sqlite: the call failed" end
  local kind: Failure.Kind = if outcome.timed_out == true then "timeout" elseif outcome.cancelled == true then
    "cancelled" else "library" end
  return Failure.coded(reason, outcome.code, outcome.extended_code, kind)
end

--- SQLite's code for a lock another connection holds.
local BUSY <const> = 5

--- SQLite's code for a file it could not open.
local CANTOPEN <const> = 14

--- The first pause of a wait at a lock in a task, and the longest: each
--- pause doubles, as the core's busy handler's do.
local FIRST_PAUSE <const> = 1000000
local LONGEST_PAUSE <const> = 50000000

--- How a call the core returned BUSY for without waiting goes on: "again"
--- once this task has paused, "blocks" where the caller cannot park
--- (no task of [`Poll.run`], or one being killed), "spent" once the
--- handle's wait has passed, and "cancelled" where the task was
--- cancelled in a pause.
local enum Turn
  "again"
  "blocks"
  "spent"
  "cancelled"
end

--- A task's wait at another connection's lock: when it ends, and the
--- next pause.
local record Pause
  deadline: integer
  mut ns: integer
end

--- The monotonic clock, in nanoseconds, as cosmic.clock's
--- `monotonic_ns` reads it: the test harness reaches this module, so it
--- reads the raw binding rather than require cosmic.clock.
local function now_ns(): integer
  return (assert(sys.clock_gettime(sys.CLOCK_MONOTONIC)))
end

local function pause_for(wait_ns: integer): Pause
  return { deadline = now_ns() + wait_ns, ns = FIRST_PAUSE }
end

--- One pause of `pause`, where the task parks and the others run, and
--- how the call goes on after it ([`Turn`]).
local function paused(pause: Pause): Turn
  local parks, delay = Waits.parks, Waits.delay
  if parks == nil or delay == nil or not parks() then return "blocks" end
  local left = pause.deadline - now_ns()
  if left <= 0 then return "spent" end
  local waited, _ = delay(math.min(pause.ns, left))
  if not waited then return "cancelled" end
  pause.ns = math.min(pause.ns * 2, LONGEST_PAUSE)
  return "again"
end

local CANCELLED_WAIT <const> = "sqlite: the task was cancelled while it waited at a lock"

--- `again` run until it no longer parks: a call of `statement` that
--- parked with `first`, waited out by parking the task, so the others
--- run, for as long as the handle waits ([`Handle.busy_timeout`]).
--- `again` takes whether the core is to wait itself, holding the thread.
local function waited<T>(statement: raw_sqlite.Statement, first: raw_sqlite.ExecResult,
                         again: function(boolean): (string | raw_sqlite.ExecResult, T?)):
    string | raw_sqlite.ExecResult, T?
  local pause = pause_for(statement:wait_ns())
  while true do
    local turn = paused(pause)
    if turn == "spent" then return first, nil end
    if turn == "cancelled" then
      return { code = BUSY, extended_code = BUSY, reason = CANCELLED_WAIT, cancelled = true }, nil
    end
    local state, made = again(turn == "blocks")
    if state is string or state.parked ~= true then return state, made end
  end
end

--- `statement` stepped once, as [`raw_sqlite.Statement.step_result`] does.
--- In a task of [`Poll.run`], a step that meets another connection's lock
--- before the run's first row waits as [`waited`] does; anywhere else the
--- core waits, holding the thread. `key` encrypts the copy of a `VACUUM INTO`.
local function stepped(statement: raw_sqlite.Statement, key?: string): string | raw_sqlite.ExecResult
  local state = statement:step_result(false, key)
  if state is string or state.parked ~= true then return state end
  local after, _ = waited(statement, state, function(blocks: boolean): string | raw_sqlite.ExecResult, Row?
    return statement:step_result(blocks, key), nil
  end)
  return after
end

--- Steps `statement` once, waiting at a lock as [`stepped`] does: the row
--- it stands on, nil and nil when the statement is done, or nil and why
--- when the step failed.
local function step_row(statement: raw_sqlite.Statement): Row?, Failure?
  local state, row = statement:step_row(false, row_mt)
  if state is string then return row, nil end
  if state.parked ~= true then return nil, failed(state) end
  local after, late = waited(statement, state, function(blocks: boolean): string | raw_sqlite.ExecResult, Row?
    return statement:step_row(blocks, row_mt)
  end)
  if after is string then return late, nil end
  return nil, failed(after)
end

--- Every row of `statement`, which has yielded none yet, read in one call
--- of the core, which waits at a lock as [`stepped`] does: the rows, or
--- nil and why a step failed.
local function all_rows(statement: raw_sqlite.Statement): ({Row}) | (nil, Failure)
  local state, rows = statement:rows_result(false, row_mt)
  if state is string then return assert(rows) end
  if state.parked ~= true then return nil, failed(state) end
  local after, late = waited(statement, state, function(blocks: boolean): string | raw_sqlite.ExecResult, {Row}?
    return statement:rows_result(blocks, row_mt)
  end)
  if after is string then return assert(late) end
  return nil, failed(after)
end

-- How an object of this module is made: see the note on objects in
-- cosmic/stream.tl.

--- SQLite's result codes this module's functions return of their own: a
--- library routine used against its contract, and a parameter at no
--- position the statement has.
local MISUSE <const> = 21
local RANGE <const> = 25
local OK <const> = 0
local ERROR <const> = 1

--- How [`Handle.transact`] begins a transaction: SQLite's `BEGIN DEFERRED`,
--- `BEGIN IMMEDIATE` or `BEGIN EXCLUSIVE`.
local enum Begin
  "deferred"
  "immediate"
  "exclusive"
end

--- The statement that begins a transaction each [`Begin`] names.
local BEGINS <const>: {Begin: string} = {
  deferred = "BEGIN DEFERRED", immediate = "BEGIN IMMEDIATE", exclusive = "BEGIN EXCLUSIVE",
}

--- How hard SQLite works to keep a commit through a power loss: its
--- `PRAGMA synchronous`. "extra", the default, keeps every commit. "full"
--- keeps them in write-ahead mode; without it, a power loss can undo the
--- last. In write-ahead mode "normal" syncs only at a checkpoint, so a
--- commit costs a tenth, and a power loss can undo the last ones but never
--- corrupts the file. "off" never syncs, and a power loss can corrupt it.
--- A database that `ATTACH` adds is at "full", whatever its pragma says,
--- until `PRAGMA name.synchronous = EXTRA` sets it.
--- On macOS a sync ends at the drive, which may lose what is still in its
--- own cache; `PRAGMA fullfsync = ON` empties that too.
local enum Synchronous
  "off"
  "normal"
  "full"
  "extra"
end

--- How [`Handle.snapshot`] writes its copy.
local record SnapshotOptions
  --- The copy's permission bits: 0x180 (0600) when nil.
  mode?: integer
  --- Replaces a file already at the path; without it the copy fails there.
  replace?: boolean
  --- The 32 bytes that encrypt the copy: see [`Sqlite.open`]. Nil is the key
  --- of the database itself, or none where it has none.
  key?: string
end

--- The size of an encrypted database's pages (core/sealed_vfs.c).
local SEALED_PAGE <const> = 4096

--- Raises, for the caller of the function `of`, where `key` is not the bytes of a key.
local function check_key(key: string, of: string)
  if type(key) ~= "string" or #key ~= 32 then error("sqlite: " .. of .. ": key is 32 bytes", 3) end
end

--- How many temporary names [`Handle.snapshot`] has tried in this
--- process, a part of the next one.
local snapshots = 0

--- One step of [`Handle.migrate`]: SQL that [`Handle.exec`] runs, or work
--- on the handle that returns as [`Handle.transact`]'s work does.
local type Migration = string | function(Handle): (true) | (nil, Failure)

--- How [`Handle.migrate`] brings a database up to date.
local record MigrateOptions
  --- SQL that makes a new database at the last step's version at once,
  --- in place of running every step: run only on a database at version
  --- 0 that holds no schema yet. [`Sqlite.check_fresh`] holds it to the
  --- schema the steps make.
  fresh?: string
end

--- The value `PRAGMA synchronous` takes for each [`Synchronous`].
local SYNCHRONOUS <const>: {Synchronous: string} = { off = "OFF", normal = "NORMAL", full = "FULL", extra = "EXTRA" }

--- A statement that runs while the program measures itself (cosmic.measure).
local record Running
  sql: string
  --- When it began, by CLOCK_MONOTONIC.
  began: integer
end

--- Those that run, by their statement: one whose caller raised goes with it.
local running: mut {raw_sqlite.Statement: Running} = setmetatable({}, { __mode = "k" })

--- Notes that `statement` begins to run.
local function begins(statement: raw_sqlite.Statement, sql: string)
  local now, _ = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if now ~= nil then running[statement] = { sql = sql, began = now } end
end

--- Tells of `statement`, which has run, where the program measures itself.
local function has_run(statement: raw_sqlite.Statement, bad: boolean)
  local tell, one = Measured.tell, running[statement]
  if tell == nil or one == nil then return end
  running[statement] = nil
  tell("sql", one.sql, one.began, bad)
end

--- Whether a [`Statement`] is still open: a query on it rewinds it as
--- the query ends, unless it was closed first.
local record Kept
  --- Whether the statement is closed.
  mut closed: boolean
  --- Whether a query on it is still reading its rows.
  mut busy: boolean
end

--- Ends `query`'s statement, once: a statement a [`Statement`] holds
--- is rewound for its next run, unless that was closed, and any other
--- goes back to the handle's kept statements ([`raw_sqlite.Statement.release`]).
local function finish(query: Query)
  if not query.open then return end
  query.open = false
  local kept = query.kept
  if kept ~= nil then kept.busy = false end
  if kept ~= nil and kept.closed then return end
  local statement = query.statement
  -- Ended early, on a row: a write (`INSERT ... RETURNING`) in
  -- autocommit commits at this reset, and a failure there (a deferred
  -- foreign key, a full disk) is the query's.
  if not query.ended and query.failed == nil then
    local reset = statement:reset_result()
    if reset is raw_sqlite.ExecResult then query.failed = failed(reset) end
  elseif kept ~= nil then
    local _ = statement:reset_result()
  end
  if Measured.tell ~= nil then has_run(statement, query.failed ~= nil) end
  if kept == nil then statement:release() end
end

--- A query's rows read one at a time: see [`Handle.query`]. It is a class,
--- so a query is held in a `<close>` variable.
local class Query
  --- Internal: the prepared statement the rows are read from. No caller
  --- reads or writes it.
  statement: raw_sqlite.Statement
  --- Internal: whether the query still holds the statement. No caller
  --- reads or writes it.
  mut open: boolean
  --- Internal: the [`Statement`] that holds the statement, where one
  --- does, so the end of the rows rewinds it rather than releasing it.
  --- No caller reads or writes it.
  kept?: Kept
  --- Internal: whether the last row has been read. No caller reads or
  --- writes it.
  mut ended: boolean
  --- Internal: why stepping failed, nil until it does. No caller reads or
  --- writes it; [`Query.failure`] returns it.
  mut failed?: Failure

  --- The next row; `false` after the last; nil and why when stepping
  --- failed, the same again on every later read.
  function next(self): (Row | false) | (nil, Failure)
    local earlier = self.failed
    if earlier ~= nil then return nil, earlier end
    if self.ended then return false end
    if not self.open then return nil, Failure.coded("sqlite: the query is closed", MISUSE) end
    local kept = self.kept
    if kept ~= nil and kept.closed then
      local closed = Failure.coded("sqlite: the query's statement is closed", MISUSE)
      self.failed = closed
      finish(self)
      return nil, closed
    end
    local row, failure = step_row(self.statement)
    if row ~= nil then return row end
    if failure == nil then
      self.ended = true
      finish(self)
      return false
    end
    self.failed = failure
    finish(self)
    return nil, failure
  end

  --- An iterator for a `for` loop over the rows still to come. It
  --- ends at the last one or at a failure, which `failure` then says.
  function each(self): function(): Row?
    return function(): Row?
      local row, _ = self:next()
      if row == false then return nil end
      return row
    end
  end

  --- Why the rows ended early, or nil when they have not: after an
  --- `each` loop that ran out, nil means every row was read. A `break`,
  --- or a `close` inside the loop, ends it early with no failure of its
  --- own; a statement that writes, closed so, can fail as it commits,
  --- which this then returns.
  function failure(self): Failure?
    return self.failed
  end

  --- Gives the statement back to the handle, so the handle can close; the last
  --- row, a failure and a `<close>` variable each do it too. A read
  --- afterward fails. Returns `true`, or nil and why the rows
  --- failed ([`Query.failure`]): a write that returns rows
  --- (`INSERT ... RETURNING`) closed before its last row commits here
  --- in autocommit, and can fail. Closing again returns the same. A
  --- `<close>` variable drops that result: close such a write by hand.
  function close(self): (true) | (nil, Failure)
    finish(self)
    local failure = self.failed
    if failure ~= nil then return nil, failure end
    return true
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- The values of a statement given none: each parameter it has is unbound.
local NO_VALUES <const>: {raw_sqlite.Param} = {}

--- Why [`raw_sqlite.Statement.bind_all`] refused a value at `at`, in
--- words: position 0 is the list as a whole, which holds a key past the
--- last parameter or no position at all. With SQLite's code it is a
--- Failure; with none, the caller of the public method raises it.
local function bind_refusal(at: integer, why: string?): string
  if at == 0 then return "sqlite: " .. tostring(why) end
  return "sqlite: parameter " .. tostring(at) .. tostring(why)
end

--- `sql` prepared on `handle` with `values` bound, or nil and why; a
--- statement that does not bind is released. A kept statement whose table
--- has gone fails with "no such table" at its step, after its binding, and
--- not at its prepare.
local function prepared(handle: raw_sqlite.Handle, sql: string,
                        given?: {raw_sqlite.Param}, unbound?: boolean,
                        cached?: boolean): (raw_sqlite.Statement) | (nil, Failure)
  -- `cached`, the statement is one the handle kept from a `release` of
  -- the same SQL where it kept one, which skips SQLite's prepare.
  local prepare = handle.prepare_result
  if cached == true then prepare = handle.prepare_cached_result end
  -- Reading the schema can meet a lock too: wait as `stepped` does.
  local outcome = prepare(handle, sql)
  if outcome is raw_sqlite.PrepareResult and outcome.parked == true then
    local pause = pause_for(handle:wait_ns())
    while outcome is raw_sqlite.PrepareResult and outcome.parked == true do
      local turn = paused(pause)
      if turn == "spent" then break end
      if turn == "cancelled" then
        return nil, Failure.coded(CANCELLED_WAIT, BUSY, BUSY, "cancelled")
      end
      outcome = prepare(handle, sql, turn == "blocks")
    end
  end
  if outcome is raw_sqlite.PrepareResult then return nil, failed(outcome) end
  local statement = outcome
  if unbound == true then return statement end
  if Measured.tell ~= nil then begins(statement, sql) end
  local at, why, code = statement:bind_all(given or NO_VALUES)
  if at == nil then return statement end
  statement:release()
  local said = bind_refusal(at, why)
  if code is integer then return nil, Failure.coded(said, code) end
  error(said, 3)
end

--- `sql`, one statement that binds nothing and yields no row, run once
--- on `handle` through its kept statements: nil, or why it failed.
local function executed(handle: raw_sqlite.Handle, sql: string): Failure?
  local statement, trouble = prepared(handle, sql, nil, true, true)
  if statement == nil then return trouble end
  if Measured.tell ~= nil then begins(statement, sql) end
  local state = stepped(statement)
  if Measured.tell ~= nil then has_run(statement, state is raw_sqlite.ExecResult) end
  statement:release()
  if state is raw_sqlite.ExecResult then return failed(state) end
  return nil
end

--- `values` bound to `statement`, which a [`Statement`] holds, or why
--- not: nil where every value is bound. A refusal rewinds the statement,
--- its bindings cleared; a value of no shape a parameter takes raises at
--- the caller of the method that calls this.
local function bound_to(statement: raw_sqlite.Statement, sql: string, values?: {raw_sqlite.Param}): Failure?
  if Measured.tell ~= nil then begins(statement, sql) end
  local at, why, code = statement:bind_all(values or NO_VALUES)
  if at == nil then return nil end
  local _ = statement:reset_result()
  local said = bind_refusal(at, why)
  if code is integer then return Failure.coded(said, code) end
  error(said, 3)
end

--- Why `kept`'s statement cannot run now: a query on it is still
--- reading, and a run would rebind or step the rows under it. Nil where
--- it can.
local function held_by_query(kept: Kept): Failure?
  if kept.busy then
    return Failure.coded("sqlite: the statement's query is still open: read it to its end or close it first",
      MISUSE)
  end
  return nil
end

--- Rewinds `statement` after a run that stood on `row`, its bindings
--- cleared: why the run failed where it stopped before its end and, in
--- autocommit, committed at this rewind.
local function rewound(statement: raw_sqlite.Statement, row: boolean): Failure?
  local reset = statement:reset_result()
  if row and reset is raw_sqlite.ExecResult then return failed(reset) end
  return nil
end

--- One statement compiled once and run many times with new values, as
--- [`Handle.prepare`] returns it: for a loop that runs the same SQL so
--- often that preparing it each time shows. Each call binds every
--- parameter from its `values`, as [`Handle.run`]'s contract says, and
--- leaves the statement rewound with no value bound. Close it when done,
--- or hold it in a `<close>` variable; the handle cannot close while one
--- is open.
---
---     local insert <close> = assert(db:prepare("INSERT INTO t (owner, n) VALUES (?1, ?2)"))
---     for n = 1, 3 do
---       local values: {string | integer} = { "me", n }
---       assert(insert:run(values))
---     end
local class Statement
  --- Internal: the compiled statement. No caller reads or writes it.
  statement: raw_sqlite.Statement
  --- Internal: its SQL, by which it is measured. No caller reads or
  --- writes it.
  sql: string
  --- Internal: whether it is closed, which a query on it reads. No
  --- caller reads or writes it.
  kept: Kept

  --- Runs the statement, as [`Handle.run`] does: `true`, or nil and why.
  function run(self, values?: {raw_sqlite.Param}): (true) | (nil, Failure)
    local held = held_by_query(self.kept)
    if held ~= nil then return nil, held end
    local statement = self.statement
    local trouble = bound_to(statement, self.sql, values)
    if trouble ~= nil then return nil, trouble end
    local state = stepped(statement)
    if state is raw_sqlite.ExecResult then
      local _ = statement:reset_result()
      if Measured.tell ~= nil then has_run(statement, true) end
      return nil, failed(state)
    end
    local ended = rewound(statement, state == "row")
    if Measured.tell ~= nil then has_run(statement, ended ~= nil) end
    if ended ~= nil then return nil, ended end
    return true
  end

  --- Every row the statement yields, as [`Handle.rows`] reads them: the
  --- rows, or `nil` and why.
  function rows(self, values?: {raw_sqlite.Param}): ({Row}) | (nil, Failure)
    local held = held_by_query(self.kept)
    if held ~= nil then return nil, held end
    local statement = self.statement
    local trouble = bound_to(statement, self.sql, values)
    if trouble ~= nil then return nil, trouble end
    local out, failure = all_rows(statement)
    if Measured.tell ~= nil then has_run(statement, out == nil) end
    local _ = statement:reset_result()
    if out == nil then return nil, failure end
    return out
  end

  --- The first row the statement yields, as [`Handle.one`] reads it: the
  --- row, `nil` alone where it yields none, or `nil` and why.
  function one(self, values?: {raw_sqlite.Param}): (Row) | (nil, Failure?)
    local held = held_by_query(self.kept)
    if held ~= nil then return nil, held end
    local statement = self.statement
    local trouble = bound_to(statement, self.sql, values)
    if trouble ~= nil then return nil, trouble end
    local row, failure = step_row(statement)
    local ended = rewound(statement, row ~= nil)
    if Measured.tell ~= nil then has_run(statement, failure ~= nil or ended ~= nil) end
    if ended ~= nil then return nil, ended end
    if row ~= nil then return row end
    return nil, failure
  end

  --- The statement's rows read one at a time, as [`Handle.query`] reads
  --- them. Until the query ends or is closed the statement is running,
  --- and another call on it fails, saying why ([`Sqlite.MISUSE`]);
  --- closing the statement first ends the query, whose next read fails,
  --- saying why.
  function query(self, values?: {raw_sqlite.Param}): (Query) | (nil, Failure)
    local held = held_by_query(self.kept)
    if held ~= nil then return nil, held end
    local statement = self.statement
    local trouble = bound_to(statement, self.sql, values)
    if trouble ~= nil then return nil, trouble end
    self.kept.busy = true
    local q: Query = { statement = statement, open = true, ended = false, failed = nil, kept = self.kept }
    return q
  end

  --- How many values a run takes: the highest parameter index, counting
  --- the gaps a `?NNN` leaves.
  function parameters(self): integer
    return self.statement:parameters()
  end

  --- The name of each column a row has, in order: its `AS` alias, or what
  --- SQLite calls it without one. Known before any row.
  function names(self): {string}
    local statement = self.statement
    local out: mut {string} = {}
    for index = 0, statement:columns() - 1 do
      out[#out + 1] = statement:name(index)
    end
    return out
  end

  --- Finalizes the statement, so the handle can close. Closing again does
  --- nothing; any other call afterward raises.
  function close(self)
    self.kept.closed = true
    self.statement:finalize()
  end

  function __close(self)
    self:close()
  end
end

--- An open database, as [`Sqlite.open`] and [`Sqlite.memory`] return it.
--- Every method that can fail returns nil and a [`Failure`]
--- with SQLite's codes (`code` and `extended_code`, and the kind
--- "cancelled" for a wait or call the handle's guard stopped, and
--- "timeout" for one past [`Handle.time_limit`]). A call on a
--- closed handle raises. Hold it in a `<close>` variable to close it on
--- the way out of a block.
local class Handle
  --- Internal: the connection the core holds. No caller reads or
  --- writes it.
  connection: raw_sqlite.Handle

  --- Runs every statement in `sql`, discarding any rows, with no
  --- parameter binding: schema DDL, PRAGMAs, or several `;`-separated
  --- statements in one call, which [`Handle.run`], [`Handle.rows`] and
  --- the others cannot do, since each prepares exactly one statement.
  --- No statement is retried: an earlier statement may already have
  --- changed the database when a later one fails. For SQL holding a NUL
  --- it returns nil and why ([`Sqlite.MISUSE`]).
  function exec(self, sql: string): (true) | (nil, Failure)
    local tell = Measured.tell
    local began: integer? = nil
    if tell ~= nil then
      local now, _ = sys.clock_gettime(sys.CLOCK_MONOTONIC)
      began = now
    end
    local outcome = self.connection:exec_result(sql)
    if tell ~= nil and began ~= nil then tell("sql", "exec", began, outcome.code ~= OK) end
    if outcome.code ~= OK then return nil, failed(outcome) end
    return true
  end

  --- Runs a statement that yields no rows: it returns `true`, or
  --- nil and why.
  ---
  --- `values` is a dense list of [`Sqlite.Param`] indexed by SQLite's
  --- parameter index, through its highest index: `{ 1, "a" }` for `?1`
  --- and `?2`. Repeated named parameters share an index, and a gap in
  --- `?NNN` numbers still needs an entry (use [`Sqlite.NULL`]). A missing
  --- entry or a position past the last parameter makes it return nil
  --- and why ([`Sqlite.RANGE`]). A value of no type a parameter takes (a
  --- function, a malformed [`Sqlite.Value`]) raises, as does a key that
  --- is no position from 1; the statement is released first.
  function run(self, sql: string, values?: {raw_sqlite.Param}): (true) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local state = stepped(statement)
    if state == "row" then
      -- A write with RETURNING stopped at its first row commits at this
      -- reset in autocommit, which returns a failure of the commit.
      local reset = statement:reset_result()
      if Measured.tell ~= nil then has_run(statement, reset is raw_sqlite.ExecResult) end
      statement:release()
      if reset is raw_sqlite.ExecResult then return nil, failed(reset) end
      return true
    end
    if Measured.tell ~= nil then has_run(statement, state is raw_sqlite.ExecResult) end
    statement:release()
    if state is raw_sqlite.ExecResult then return nil, failed(state) end
    return true
  end

  --- The first row a query yields, as [`Handle.rows`] reads it: the row,
  --- `nil` alone where the query yields none, or `nil` and why; an
  --- `assert` of a query that yields none fails with no message. A query
  --- stops at the first row, so rows past it are never read; a write with
  --- `RETURNING` makes all its changes, and its first row is returned.
  --- A failure where the statement commits (a deferred foreign key) is
  --- why. `values` follows [`Handle.run`]'s contract.
  ---
  ---     local row = assert(db:one("SELECT count(*) FROM t"))
  ---     print(row:integer(1))
  ---     local found, why = db:one("SELECT body FROM t WHERE id = ?1", { id })
  ---     if found == nil and why ~= nil then return nil, why end
  function one(self, sql: string, values?: {raw_sqlite.Param}): (Row) | (nil, Failure?)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local row, failure = step_row(statement)
    if row ~= nil then
      -- Stopped before its end, so in autocommit the statement commits at
      -- this reset, which returns a failure of the commit.
      local reset = statement:reset_result()
      if Measured.tell ~= nil then has_run(statement, reset is raw_sqlite.ExecResult) end
      statement:release()
      if reset is raw_sqlite.ExecResult then return nil, failed(reset) end
      return row
    end
    if Measured.tell ~= nil then has_run(statement, failure ~= nil) end
    statement:release()
    return nil, failure
  end

  --- Every row a query yields, each a [`Sqlite.Row`] that keeps its
  --- columns' SQLite types. Returns the rows, or `nil` and why. `values`
  --- follows [`Handle.run`]'s contract.
  function rows(self, sql: string, values?: {raw_sqlite.Param}): ({Row}) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local out, failure = all_rows(statement)
    if Measured.tell ~= nil then has_run(statement, out == nil) end
    statement:release()
    if out == nil then return nil, failure end
    return out
  end

  --- Internal: writes to the file `fd` what each row of a query says: the bytes of its second column, at the place in the
  --- file that its first gives. No string is made of the bytes, so this is several times faster than to read the rows and
  --- write them. Returns `true`, or nil and why, a Failure of kind "system" where a write failed.
  function write_rows(self, fd: integer, sql: string, values?: {raw_sqlite.Param}): (true) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local failure: Failure? = nil
    while failure == nil do
      local state = stepped(statement)
      if state is raw_sqlite.ExecResult then
        failure = failed(state)
      elseif state ~= "row" then
        break
      else
        local put, _, errno = statement:pwrite_bytes(1, fd, statement:integer(0))
        if not put then failure = Failure.system(errno!, nil) end
      end
    end
    if Measured.tell ~= nil then has_run(statement, failure ~= nil) end
    statement:release()
    if failure ~= nil then return nil, failure end
    return true
  end

  --- Every row a query yields as `project` makes it: the list of what
  --- `project` returned for each row in turn, or `nil` and why.
  --- `project` reads the row's columns (`r:text(1)`) and returns one
  --- value, which is how a caller builds a record per row; a nil raises. A
  --- raise inside `project`, such as a column of another type than it
  --- read, leaves nothing open and reaches the caller. `values` follows
  --- [`Handle.run`]'s contract, and is nil where the query takes none.
  ---
  ---     local record Named
  ---       name: string
  ---       n: integer
  ---     end
  ---     local db = assert(Sqlite.memory())
  ---     assert(db:exec("CREATE TABLE t (name TEXT, n INTEGER); INSERT INTO t VALUES ('a', 1), ('b', 2)"))
  ---     local found = assert(db:map("SELECT name, n FROM t WHERE n > ?1 ORDER BY n",
  ---       { 0 }, function(r: Sqlite.Row): Named
  ---         return { name = r:text(1), n = r:integer(2) }
  ---       end))
  ---     print(#found, found[2]!.name) -- 2  b
  function map<T>(self, sql: string, values: {raw_sqlite.Param}?,
                  project: function(Row): T): ({T}) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local out: mut {T} = {}
    while true do
      local row, failure = step_row(statement)
      if row == nil then
        if Measured.tell ~= nil then has_run(statement, failure ~= nil) end
        statement:release()
        if failure ~= nil then return nil, failure end
        return out
      end
      local called, made = pcall(project, row)
      if not called then
        statement:release()
        error(made, 0)
      end
      if made == nil then
        statement:release()
        error("sqlite: map: project returned nil for a row; return a value", 2)
      end
      out[#out + 1] = made
    end
  end

  --- A query whose rows are read one at a time, as `rows` gives them
  --- but never all held at once: nil and why when the statement does
  --- not prepare or bind (`values` follows [`Handle.run`]'s contract).
  --- Its statement is one the handle kept from an earlier run of the same
  --- SQL where it kept one, so a table dropped since fails at the first
  --- read, not here.
  --- The statement stays open, and the handle cannot close, until the
  --- last row is read, a step fails, or the query is closed; hold it in
  --- a `<close>` variable to close it on a `break` or an error too.
  ---
  --- An open query holds SQLite's read lock on a file database between
  --- reads, so a writer on another connection waits for it (in rollback
  --- mode, up to the busy timeout, then fails): read it out promptly. A
  --- write on the same connection to a table the query reads may be
  --- read back by it, without end for an insert into a table scanned
  --- whole; collect what to write first. The statement runs at the
  --- first read, not before: [`Handle.run`] is for one that yields no
  --- rows.
  ---
  ---     local q <close> = assert(db:query("SELECT id, body FROM t"))
  ---     for row in q:each() do print(row:integer(1), row:text(2)) end
  ---     assert(q:failure() == nil, q:failure())
  function query(self, sql: string, values?: {raw_sqlite.Param}): (Query) | (nil, Failure)
    local opened, trouble = prepared(self.connection, sql, values, nil, true)
    if opened == nil then return nil, trouble end
    local q: Query = { statement = opened, open = true, ended = false, failed = nil, kept = nil }
    return q
  end

  --- Brings the database's schema up to date: `steps[k]` makes version
  --- `k` from version `k - 1`, as SQL that [`Handle.exec`] runs (any
  --- number of statements) or as work on the handle. The version is the
  --- database's `PRAGMA user_version`. A database at `#steps` returns at
  --- once, with no lock taken. Otherwise the steps past its version run
  --- in order in one transaction ([`Handle.transact`]: two processes that
  --- open the database at once take turns, and the second finds the
  --- first's work done), which then sets the version to `#steps`.
  --- Returns that version, or `nil` and why, with nothing changed, for:
  ---
  --- - a step that fails, named by its number, with the step's code
  ---   (one that raises rolls back too, and its error is raised again);
  --- - a version past `#steps` (a newer program's database), or below 0;
  --- - version 0 on a database that holds a schema already (a table,
  ---   index, view or trigger): another program's, or one made before it
  ---   used `migrate`. Set its `user_version` to the step it is at, once,
  ---   to adopt it;
  --- - an empty database, or one at an earlier step, on a read-only
  ---   handle, where no step and no `fresh` ever runs. So a program that
  ---   only reads calls `migrate` too, to check that the database is at
  ---   the version it knows. A writable handle since held to queries
  ---   ([`Handle.reads_only`]) fails with [`Sqlite.AUTH`] instead.
  ---
  --- A refusal of the database has no `code`. Add steps only at the
  --- end: a step that has run on a database never runs on it again, so
  --- a changed step changes nothing there. A step runs inside the
  --- transaction, so it must not `BEGIN`, `COMMIT` or `ROLLBACK` (one
  --- that ends the transaction fails, named), its `PRAGMA user_version`
  --- is overwritten, and what SQLite refuses or ignores inside a
  --- transaction (`VACUUM`, `PRAGMA foreign_keys`) is no step: set
  --- `foreign_keys` off around the call to rebuild a table.
  ---
  --- `opts.fresh` is SQL that makes a new database at `#steps` in one
  --- go: on a database at version 0 with no schema, it runs in place of
  --- every step, in the same transaction, and the version is then set to
  --- `#steps`. It never runs on a database with a version or a schema. A
  --- test holds it to the steps with [`Sqlite.check_fresh`], or the two
  --- drift apart. A `fresh` that is not a string raises.
  ---
  ---     local version, why = db:migrate({
  ---       "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL)",
  ---       "ALTER TABLE notes ADD COLUMN made INTEGER",
  ---     }, { fresh = "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL, made INTEGER)" })
  function migrate(self, steps: {Migration}, opts?: MigrateOptions): (integer) | (nil, Failure)
    local fresh = opts and opts.fresh
    if fresh ~= nil and type(fresh) ~= "string" then
      error("sqlite: migrate: fresh is SQL, a string", 2)
    end
    local wanted = #steps
    if fresh ~= nil and wanted == 0 then
      error("sqlite: migrate: fresh makes the last step's version, and there are no steps", 2)
    end
    local function counted(sql: string): (integer) | (nil, Failure)
      local rows, why = self:rows(sql)
      if rows == nil then return nil, why end
      local row = rows[1]
      if row == nil then return nil, Failure.new("sqlite: migrate: " .. sql .. " gave no row") end
      return row:integer(1)
    end
    --- The version the database is at, or why the steps never bring it to `wanted`.
    local function version(): (integer) | (nil, Failure)
      local at, at_why = counted("PRAGMA user_version")
      if at == nil then return nil, at_why end
      if at > wanted or at < 0 then
        return nil, Failure.new(("sqlite: migrate: the database's schema is version %d, and the steps given end at " ..
          "version %d: another program, or a newer one, made it"):format(at, wanted))
      end
      if at ~= 0 or wanted == 0 then return at end
      local objects, objects_why = counted("SELECT count(*) FROM main.sqlite_schema " ..
          "WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\'")
      if objects == nil then return nil, objects_why end
      if objects == 0 then return 0 end
      -- Outside a transaction another handle's migrate may commit
      -- between the two reads, its schema and version together: a 0 read
      -- after the schema is a true one.
      local again, again_why = counted("PRAGMA user_version")
      if again == nil then return nil, again_why end
      if again ~= 0 then return version() end
      return nil, Failure.new("sqlite: migrate: the database holds a schema but no version (user_version 0): " ..
          "another program's database, or one made before migrate; set PRAGMA user_version to the step it is " ..
          "at to adopt it")
    end
    local function run_step(step: Migration): (true) | (nil, Failure)
      if step is string then return self:exec(step) end
      return step(self)
    end
    -- Read first, with no lock: a database at its version, the usual
    -- case, waits behind no writer.
    local first, first_why = version()
    if first == nil then return nil, first_why end
    if first == wanted then return wanted end
    if self.connection:read_only() then
      local what = if first == 0 then "the database is empty" else
        ("the database's schema is version %d, older than version %d, which the steps given end at"):format(first, wanted) end
      return nil, Failure.new("sqlite: migrate: " .. what .. ", and this handle cannot write it: migrate it once on a " ..
          "handle opened with writable = true, of a file this process may write")
    end
    local ok, why = self:transact(function(): (true) | (nil, Failure)
      local at, at_why = version()
      if at == nil then return nil, at_why end
      if at == wanted then return true end
      if at == 0 and fresh ~= nil then
        local made, made_why = self:exec(fresh)
        if not made then
          local said = "sqlite: migrate: fresh: " .. tostring(made_why)
          if made_why.code == nil then return nil, Failure.new(said) end
          return nil, Failure.coded(said, made_why.code, made_why.extended_code, made_why.kind)
        end
        if not self:in_transaction() then
          return nil, Failure.new("sqlite: migrate: fresh ended the transaction with a COMMIT or ROLLBACK of its own, " ..
              "so what it wrote is not undone")
        end
        return self:exec(("PRAGMA user_version = %d"):format(wanted))
      end
      for k, step in ipairs(steps) do
        if k > at then
          local done, step_why = run_step(step)
          if not done then
            local said = ("sqlite: migrate: step %d: %s"):format(k, tostring(step_why))
            if step_why.code == nil then return nil, Failure.new(said) end
            return nil, Failure.coded(said, step_why.code, step_why.extended_code, step_why.kind)
          end
          if not self:in_transaction() then
            return nil, Failure.new(("sqlite: migrate: step %d ended the transaction with a COMMIT or ROLLBACK " ..
              "of its own, so what it wrote is not undone; no step after it ran"):format(k))
          end
        end
      end
      return self:exec(("PRAGMA user_version = %d"):format(wanted))
    end)
    if not ok then return nil, why end
    return wanted
  end

  --- Whether a transaction is open on the handle: a [`Handle.transact`]
  --- running, or a `BEGIN` or `SAVEPOINT` not yet committed or rolled
  --- back.
  function in_transaction(self): boolean
    return self.connection:in_transaction()
  end

  --- Runs `work` inside a transaction and commits when it returns
  --- `true`. When `work` returns nil and a [`Failure`], or the
  --- commit fails, the transaction rolls back and this returns nil
  --- and that failure (one that says the work gave no why, where it gave
  --- none). When `work` raises, the transaction rolls back and the same
  --- error is raised again.
  ---
  --- On a writable handle the transaction begins `IMMEDIATE`: it takes
  --- the write lock at once, waiting for it as [`Handle.busy_timeout`]
  --- says, so work that reads and then writes never fails part way with
  --- [`Sqlite.BUSY`] because another connection wrote between the two,
  --- which a deferred transaction in write-ahead mode can, without
  --- waiting. On a read-only handle it begins `DEFERRED`, which takes a
  --- read snapshot at its first read. `begin` names another
  --- ("deferred", "immediate" or "exclusive"; any other raises): work
  --- that only reads on a writable handle passes "deferred", so it does
  --- not wait behind a writer. A handle held to queries
  --- ([`Handle.reads_only`]) refuses every transaction.
  ---
  --- Called while a transaction is open on the handle, inside another
  --- `transact` or after a `BEGIN`, it nests: the work runs inside a
  --- `SAVEPOINT`, which a failure rolls back alone, and which commits
  --- with the transaction around it. So a function that writes in a
  --- transaction of its own can be called from inside a caller's. A
  --- nested call ignores `begin`: the outer transaction has begun, and
  --- holds the locks its own mode took.
  ---
  --- Work must not end its transaction itself, with a `COMMIT` or
  --- `ROLLBACK`: this returns nil and says so. Some failures end
  --- it too (`INSERT OR ROLLBACK`, a trigger's `RAISE(ROLLBACK)`, a
  --- full disk). Where either ends the transaction around a nested call,
  --- the nested call raises, so the caller's work stops before what it
  --- writes after commits on its own.
  ---
  --- `DETACH` of an attached database fails with "database X is locked"
  --- while a transaction that read that database is open. `ATTACH` it,
  --- `transact`, and `DETACH` once the transaction has committed.
  ---
  ---     local ok, why = db:transact(function(): (true) | (nil, Failure)
  ---       local a, trouble = db:run("INSERT INTO t (body) VALUES (?1)", { "a" })
  ---       if not a then return nil, trouble end
  ---       return db:run("INSERT INTO t (body) VALUES (?1)", { "b" })
  ---     end)
  function transact(self, work: function(): (true) | (nil, Failure),
                    begin?: Begin): (true) | (nil, Failure)
    local connection = self.connection
    local opening_begin: string? = if begin ~= nil then BEGINS[begin] else nil end
    if begin ~= nil and opening_begin == nil then
      error("sqlite: transact begins \"deferred\", \"immediate\" or \"exclusive\"", 2)
    end
    local nested = connection:in_transaction()
    local opening, undoing, closing: string, string, string
    if nested then
      opening, undoing, closing = "SAVEPOINT cosmic_transact", "ROLLBACK TO cosmic_transact", "RELEASE cosmic_transact"
    else
      local default = if connection:read_only() then "BEGIN DEFERRED" else "BEGIN IMMEDIATE" end
      opening, undoing, closing = opening_begin or default, "ROLLBACK", "COMMIT"
    end
    -- A savepoint rolled back to is still open: it ends at its release.
    -- The opening and the commit step a statement, so in a task of
    -- Poll.run a wait at another connection's lock parks the task.
    local function undo()
      local _ = connection:exec_result(undoing)
      if nested then
        local _ = connection:exec_result(closing)
      end
    end
    local started = executed(connection, opening)
    if started ~= nil then return nil, started end
    local called, ok, why = pcall(function(): (true?, Failure?)
      local done, trouble = work()
      return done, trouble
    end)
    if not called then
      undo()
      error(ok, 0)
    end
    -- Some failures roll back the whole transaction (`INSERT OR
    -- ROLLBACK`, a trigger's RAISE(ROLLBACK), a full disk), and work can
    -- end it with a COMMIT or ROLLBACK of its own. Nested, that ends the
    -- caller's transaction under it, and what the caller writes after
    -- would commit at once: raise, so the caller's work stops.
    local open = connection:in_transaction()
    if nested and not open then
      local cause = if ok then "the work ended it with a COMMIT or ROLLBACK of its own" else tostring(why) end
      error("sqlite: transact: the transaction around this one ended inside it: " .. cause, 0)
    end
    if not ok then
      undo()
      return nil, why or Failure.new("sqlite: transact: the work failed and gave no reason")
    end
    if not open then
      return nil, Failure.new("sqlite: transact: the work ended its transaction with a COMMIT or ROLLBACK of its own")
    end
    local committed = executed(connection, closing)
    if committed ~= nil then
      undo()
      return nil, committed
    end
    return true
  end

  --- `sql`, which must hold exactly one statement, compiled once for a
  --- loop that runs it many times with new values: a [`Sqlite.Statement`],
  --- or nil and why. [`Handle.run`] and the others keep the statements of
  --- their recent SQL too; a [`Statement`] skips even finding it again.
  ---
  ---     local insert <close> = assert(db:prepare("INSERT INTO t (owner, n) VALUES (?1, ?2)"))
  ---     for n = 1, 3 do
  ---       local values: {string | integer} = { "me", n }
  ---       assert(insert:run(values))
  ---     end
  function prepare(self, sql: string): (Statement) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, nil, true)
    if statement == nil then return nil, trouble end
    local kept: Statement = { statement = statement, sql = sql, kept = { closed = false, busy = false } }
    return kept
  end

  --- Switches the main database to write-ahead mode (`PRAGMA
  --- journal_mode = WAL`), so readers of the file read beside a writer.
  --- The switch needs the file to itself for a moment, and SQLite can
  --- refuse it as busy without waiting, so a busy refusal is tried again
  --- until the handle's wait ([`Handle.busy_timeout`]) has passed, or a
  --- signal the innermost guard caught stops it (a failure of kind
  --- "cancelled"). A memory or temporary database ([`Sqlite.memory()`], a
  --- path of `""`) has no file to keep a log beside, keeps the journal it
  --- has, and returns true too. Returns nil and why when the switch
  --- failed: a read-only handle's file that is not in WAL mode returns
  --- SQLite's `SQLITE_READONLY` (8), and an immutable one says the mode stayed as it
  --- was. A borrowed handle raises.
  ---
  --- The handles of the file share its `-shm` file, mapped into memory: a
  --- program that may write that file can end this one with SIGBUS, by
  --- making the file shorter. So keep a database in this mode where only
  --- programs you trust can write.
  ---
  ---     local db = assert(Sqlite.open(path, { writable = true }))
  ---     assert(db:wal())
  function wal(self): (true) | (nil, Failure)
    local outcome = self.connection:wal_result()
    if outcome.code ~= OK then return nil, failed(outcome) end
    if outcome.mode ~= "wal" and not outcome.temporary then
      return nil, Failure.coded("sqlite: the journal mode stayed " .. outcome.mode .. ", not wal", ERROR)
    end
    return true
  end

  --- Empties the main database in place: every table, index and row
  --- goes, and the file stays, an empty database. It reads none of the
  --- pages it drops, so it also empties a file whose pages are damaged
  --- ([`Sqlite.CORRUPT`]), which `DROP TABLE` cannot; one whose header is
  --- no database's may fail ([`Sqlite.open`] refuses most). SQLite's own locks hold,
  --- waited for as [`Handle.busy_timeout`] says, so a file another
  --- connection has open is safe to erase, where removing it is not. It
  --- cannot be undone. Returns nil and why in a transaction, on a
  --- read-only handle, or past the wait. A borrowed handle raises.
  ---
  ---     local db = assert(Sqlite.open(path, { writable = true, create = false }))
  ---     assert(db:erase())
  function erase(self): (true) | (nil, Failure)
    local outcome = self.connection:erase_result()
    if outcome.code ~= OK then return nil, failed(outcome) end
    return true
  end

  --- Waits up to `timeout_ns` at locks, rounded up to milliseconds,
  --- checking the innermost guard's unread signal without taking it: a
  --- signal stops the wait, and the call returns a failure of kind
  --- "cancelled" with SQLite's code, usually [`Sqlite.BUSY`] (no
  --- rollback is implied). Each call shares one budget across its
  --- locking events, starting at the first contention. Zero never
  --- sleeps. A negative or noninteger duration raises, as does a
  --- borrowed handle. Without a guard, only the time limits it. A
  --- handle waits so for a minute until this sets another wait.
  --- `PRAGMA busy_timeout` reads zero for this handler; writing that
  --- pragma replaces it, and calling this again reinstalls it. SQLite
  --- can refuse a lock without calling any busy handler.
  ---
  --- In a task of [`Poll.run`], a query, a run, a prepare and the
  --- begin and commit of a [`Handle.transact`] that meet a lock wait by
  --- parking the task, so the other tasks run, for as long as this sets;
  --- a task cancelled in the wait fails of kind "cancelled". While one
  --- task waits so, another task's run or query on the same handle waits
  --- its turn behind it, and its `db:exec` fails [`Sqlite.BUSY`] at once.
  --- These hold the thread while they wait, as outside a task: a step
  --- after a query's first row, a PRAGMA (a checkpoint yields its busy
  --- row where the wait is declined), `db:exec`, a commit at the reset
  --- of a statement stopped on a row, [`Handle.wal`] and a borrowed
  --- handle. A write in rollback mode that parks gives up its claim on
  --- the lock between its tries, so steady readers can outlast its wait;
  --- in WAL mode ([`Handle.wal`]) readers take no such lock.
  function busy_timeout(self, timeout_ns: integer)
    self.connection:busy_timeout(timeout_ns)
  end

  --- Stops each later call that runs past `limit_ns` from its start,
  --- checked every 1000 of SQLite's steps, within a long step of a `csv`
  --- table, and within the functions known to take much longer than it
  --- takes to read their arguments (`LIKE`, `GLOB`, `REGEXP`, `instr`,
  --- `replace`, `trim`, `unhex`, `json_patch`, `decimal_mul`,
  --- `decimal_pow2`, and FTS5's `highlight` and `snippet`); any other
  --- function runs to its end. The call returns a failure of
  --- kind "timeout" with code [`Sqlite.INTERRUPT`]. `rows`, of the
  --- handle or a [`Statement`], reads all its rows under one limit;
  --- [`Handle.map`] and a query have one for each row. While a limit is
  --- set, a signal the innermost guard catches stops a call too, of
  --- kind "cancelled". An interrupted write rolls back its transaction;
  --- a read leaves it open. Nil removes the limit, and a signal still
  --- stops a call. A negative duration raises, as does a borrowed
  --- handle.
  function time_limit(self, limit_ns: integer?)
    self.connection:time_limit(limit_ns)
  end

  --- Holds the handle to queries, for good: for SQL that someone else
  --- wrote, a person's at a prompt or a model's. Each statement is
  --- refused as it is prepared unless it is a `SELECT` (with the
  --- functions it calls and `WITH RECURSIVE`) or a PRAGMA that reads:
  --- the lists of tables, columns, indexes and foreign keys,
  --- `integrity_check` and `quick_check`, and a setting read without a
  --- value (`PRAGMA user_version`, not `PRAGMA user_version = 2`).
  --- `VACUUM` and `VACUUM INTO` are refused too. Behind that, `PRAGMA
  --- query_only` is set, so no write reaches a database as a statement
  --- runs, and nothing may be attached; raising the `"attached"` limit
  --- after raises. No SQL makes or writes a file, but SQLite itself may:
  --- opening a database in write-ahead mode makes its `-wal` and `-shm`
  --- files beside it where they are missing (`immutable` opens none).
  --- A refusal returns [`Sqlite.AUTH`] and says what was refused. Returns
  --- true, or nil and why; calling it again does nothing. A borrowed
  --- handle, such as the store's, raises: the store holds its own to
  --- queries already. [`Sqlite.open`]'s `reads_only` does this as it opens.
  ---
  ---     local db = assert(Sqlite.open("notes.db", { reads_only = true }))
  ---     assert(db:rows("SELECT count(*) FROM t"))
  ---     local ok, why = db:run("DELETE FROM t")
  ---     print(ok, why!.code == Sqlite.AUTH) -- nil  true
  function reads_only(self): (true) | (nil, Failure)
    local held, why = self.connection:reads_only()
    if not held then return nil, Failure.coded("sqlite: " .. why, ERROR) end
    return true
  end

  --- Writes a consistent copy of the main database to `path`, as of one
  --- moment, while other connections go on writing: `VACUUM INTO` a new
  --- file beside `path`, then a move onto it, so `path` is never a
  --- partial copy. The copy is compact, holds the commits made before
  --- it began and none after, and has no `-wal` file. The new file is
  --- made empty with an exclusive create and given `opts.mode` (0x180,
  --- 0600, by default: a copy holds what the database holds) through
  --- its descriptor before a byte is written, and synced before the
  --- move; the directory is not synced. Where `path` is there, the copy
  --- fails with EEXIST (`why.errno == sys.EEXIST`) unless `opts.replace`
  --- is true, which renames onto it. Without `replace` the move is
  --- [`sys.rename_new`], so a file made at `path` meanwhile is never
  --- replaced. Returns true, or nil and why, naming `path`, with the new
  --- file removed; a crash part way can leave it beside `path` as
  --- `<path>.snapshot.*`.
  ---
  --- It takes a read-only handle or a writable one. A handle held to
  --- queries ([`Handle.reads_only`]) refuses it, and so does one inside
  --- a transaction. `opts.mode` that is not an integer from 0 to 0x1ff
  --- with the owner's read and write bits (0x180) raises.
  ---
  --- The copy of an encrypted database is encrypted with the same key.
  --- `opts.key` gives it another, or encrypts the copy of a plain database,
  --- whose pages must then have 4096 bytes, as SQLite makes them; none
  --- makes a plain copy of an encrypted one. The
  --- plain bytes of a file that this replaces may stay on the disk until
  --- the disk uses their place again.
  ---
  ---     local db = assert(Sqlite.open("notes.db"))
  ---     assert(db:snapshot("backup/notes.db", { replace = true }))
  function snapshot(self, path: string, opts?: SnapshotOptions): (true) | (nil, Failure)
    local mode = (opts and opts.mode) or 0x180
    if math.type(mode) ~= "integer" or mode < 0 or mode > 0x1ff or (mode & 0x180) ~= 0x180 then
      error("sqlite: snapshot: mode is permission bits from 0 to 0x1ff with the owner's read and write (0x180)", 2)
    end
    local replace = opts ~= nil and opts.replace == true
    local key = if opts ~= nil then opts.key else nil end
    if key ~= nil then
      check_key(key, "snapshot")
      local size, size_why = self:one("PRAGMA main.page_size")
      if size == nil then return nil, size_why! end
      if size:integer(1) ~= SEALED_PAGE then
        return nil, Failure.new(("sqlite: snapshot: an encrypted database has pages of %d bytes, and this one's have %d")
            :format(SEALED_PAGE, size:integer(1)), path)
      end
    end
    -- SQLite reads a name that begins `file:` as a URI on a handle opened
    -- with them (an `immutable` one): `./` keeps it a file's name.
    local named = if path:sub(1, 5) == "file:" then "./" .. path else path end
    local temporary = ""
    local fd: integer? = nil
    local errno = 0
    -- A name that a crash, or another process with this pid, left there
    -- is passed over for the next.
    for _ = 1, 100 do
      snapshots = snapshots + 1
      temporary = ("%s.snapshot.%d.%d.%d"):format(named, sys.getpid(), now_ns() % 1000000007, snapshots)
      local opened, _, open_errno = sys.open(temporary, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, mode)
      fd = opened
      if opened ~= nil then break end
      errno = open_errno
      if errno ~= sys.EEXIST then break end
    end
    if fd == nil then return nil, Failure.system(errno, path) end
    local file: integer = fd
    local function undone(why: Failure): nil, Failure
      local _, _ = sys.close(file)
      local _, _ = sys.unlink(temporary)
      local _, _ = sys.unlink(temporary .. "-journal")
      return nil, why
    end
    local set, _, set_errno = sys.fchmod(file, mode)
    if not set then return undone(Failure.system(set_errno, path)) end
    if key ~= nil then
      local statement, trouble = prepared(self.connection, "VACUUM main INTO ?1", { temporary }, false, false)
      if statement == nil then return undone(trouble) end
      local state = stepped(statement, key)
      statement:finalize()
      if state is raw_sqlite.ExecResult then return undone(failed(state)) end
    else
      local copied, why = self:run("VACUUM main INTO ?1", { temporary })
      if not copied then return undone(why) end
    end
    -- SQLite opened the file again by its name: the copy must be in the
    -- file made above, not one swapped in at the name.
    local held, _, held_errno = sys.fstat(file)
    if held == nil then return undone(Failure.system(held_errno, path)) end
    local there, _, _ = sys.stat(temporary)
    if there == nil or there.dev ~= held.dev or there.ino ~= held.ino or held.size == 0 then
      return undone(Failure.new("sqlite: snapshot: the copy did not go into the file made for it", path))
    end
    local synced, _, sync_errno = sys.fsync(file)
    if not synced then return undone(Failure.system(sync_errno, path)) end
    local _, _ = sys.close(file)
    local move = if replace then sys.rename else sys.rename_new end
    local moved, _, move_errno = move(temporary, named)
    if not moved then
      local _, _ = sys.unlink(temporary)
      return nil, Failure.system(move_errno, path)
    end
    return true
  end

  --- Closes the connection: true, or nil and why, [`Sqlite.BUSY`] as
  --- SQLite returns it, while a statement or query is still open.
  --- Closing one already closed does nothing. A borrowed handle, such as
  --- the store's, only lets go of it.
  function close(self): (true) | (nil, Failure)
    local closed, why = self.connection:close()
    if not closed then return nil, Failure.coded("sqlite: " .. why, BUSY) end
    return true
  end

  --- How many rows the most recent INSERT, UPDATE or DELETE on this
  --- connection changed: not the whole database's, and not another
  --- connection's.
  function changes(self): integer
    return self.connection:changes()
  end

  --- The rowid SQLite assigned the most recent successful INSERT on
  --- this connection: 0 before any has run on it, and a table declared
  --- `WITHOUT ROWID` never changes it.
  function last_insert_rowid(self): integer
    return self.connection:last_insert_rowid()
  end

  --- Sets one of the connection's limits, named as SQLite's
  --- `SQLITE_LIMIT_*` without the prefix, lower-cased (`"attached"`,
  --- `"sql_length"`, `"length"`, `"column"`, `"expr_depth"`,
  --- `"compound_select"`, `"vdbe_op"`, `"function_arg"`,
  --- `"like_pattern_length"`, `"variable_number"`, `"trigger_depth"`,
  --- `"worker_threads"`, `"parser_depth"`, `"schema"`, `"trigger_steps"`,
  --- `"ctes"`), and returns the value it had. A negative
  --- `value` changes nothing, so it reads the limit. A value above the
  --- library's own ceiling raises, naming the ceiling, as does an
  --- unknown name. `"attached"` starts at 10 and may be raised to 125; at
  --- 0 the handle's SQL opens no file, neither by `ATTACH` nor as a `csv`
  --- table's;
  --- parser_depth, schema, trigger_steps and ctes start at their ceilings.
  --- `"ctes"` (50000) bounds, roughly, the cursors a statement has made
  --- as each common table expression is expanded, so a value refuses a
  --- statement of that many CTEs or fewer; it keeps SQL a caller did
  --- not write from nesting CTE joins into exponentially many cursors.
  --- 0 turns it off, which a handle held to queries
  --- ([`Handle.reads_only`]) refuses. `"schema"` bounds the objects
  --- (tables, indexes, triggers, views, sqlite_schema itself) of each
  --- database, main, temp and attached alike, as its schema is read: a
  --- lower value makes a file that holds more unreadable, and 0 reads
  --- none. `"trigger_steps"` bounds the statements of one trigger, those
  --- a schema already holds included. `"parser_depth"` acts as 50 below
  --- 50, though it reads back as set. A borrowed handle's limits are only
  --- read: a value of 0 or more raises.
  function limit(self, name: string, value: integer): integer
    return self.connection:limit(name, value)
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A handle that holds `connection`.
local function handle_of(connection: raw_sqlite.Handle): Handle
  return { connection = connection }
end

--- A database's tables, declared as the DDL that creates them: see
--- [`Sqlite.schema`].
local record Schema
  --- The DDL, as given.
  ddl: string
end

--- One column of a table, as `pragma_table_xinfo` describes it.
local record Column
  name: string
  --- The declared type, in capitals; empty for a column declared with none.
  declared: string
  notnull: boolean
  --- Its place in the primary key, from 1; 0 for a column outside it.
  key: integer
  --- 0 for a plain column, 2 or 3 for a generated one (virtual or stored),
  --- 1 for a virtual table's hidden column.
  hidden: integer
end

--- Each declared type a column was read with, as [`type_spelled`] spells it.
local spelled_types: mut {string: string} = {}

--- The declared type `declared` as two that read the same spell it: in capitals, with one space between words and
--- none at a parenthesis or comma.
local function type_spelled(declared: string): string
  local known = spelled_types[declared]
  if known ~= nil then return known end
  local spaced = (declared:upper():gsub("%s+", " "))
  local spelled = (spaced:gsub(" ?([(),]) ?", "%1"):match("^ ?(.-) ?$")) or ""
  spelled_types[declared] = spelled
  return spelled
end

--- The user tables of `handle`'s main database and their columns, read in one statement: the tables' names in order
--- of name, and each one's columns, in order, by its name in lower case (SQLite's names are without case). With
--- `only`, the tables of those names alone: a table this process cannot read (a virtual table of a module it lacks) is
--- then no failure unless it is one of them.
local function tables_of(handle: Handle, only?: {string}): ({string}, {string: {Column}}) | (nil, Failure)
  local sql = 'SELECT m.name, p.name, p.type, p."notnull", p.pk, p.hidden ' ..
    "FROM main.sqlite_schema AS m, pragma_table_xinfo(m.name, 'main') AS p " ..
    "WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
  local values: {raw_sqlite.Param} = {}
  if only ~= nil then
    -- As a JSON array of strings: a name of SQL holds no control character, so `"` and `\` are all to escape.
    local listed: mut {string} = {}
    for _, name in ipairs(only) do
      listed[#listed + 1] = '"' .. (name:gsub('[\\"]', "\\%0")) .. '"'
    end
    sql = sql .. "AND lower(m.name) IN (SELECT lower(value) FROM json_each(?1)) "
    values = { "[" .. table.concat(listed, ",") .. "]" }
  end
  local rows, why = handle:rows(sql .. "ORDER BY m.name, p.cid", values)
  if rows == nil then return nil, why end
  local names: mut {string} = {}
  local columns: mut {string: mut {Column}} = {}
  for _, row in ipairs(rows) do
    local name = row:text(1)
    local key = name:lower()
    local found = columns[key]
    local held: mut {Column} = if found ~= nil then found else {} end
    if found == nil then
      columns[key] = held
      names[#names + 1] = name
    end
    local column: Column = {
      name = row:text(2), declared = type_spelled(row:text(3)), notnull = row:integer(4) ~= 0, key = row:integer(5),
      hidden = row:integer(6),
    }
    held[#held + 1] = column
  end
  return names, columns
end

--- `columns` as the open failure names them: `(id INTEGER PRIMARY KEY 1, body TEXT NOT NULL)`.
local function column_list(columns: {Column}): string
  local parts: mut {string} = {}
  for _, column in ipairs(columns) do
    local words: mut {string} = { column.name }
    if column.declared ~= "" then words[#words + 1] = column.declared end
    if column.notnull then words[#words + 1] = "NOT NULL" end
    if column.key ~= 0 then words[#words + 1] = ("PRIMARY KEY %d"):format(column.key) end
    if column.hidden == 1 then words[#words + 1] = "HIDDEN" end
    if column.hidden == 2 then words[#words + 1] = "GENERATED VIRTUAL" end
    if column.hidden == 3 then words[#words + 1] = "GENERATED STORED" end
    parts[#parts + 1] = table.concat(words, " ")
  end
  return "(" .. table.concat(parts, ", ") .. ")"
end

--- Whether two column lists are the same, column for column.
local function same_columns(a: {Column}, b: {Column}): boolean
  if #a ~= #b then return false end
  for k, column in ipairs(a) do
    local other = assert(b[k])
    if column.name:lower() ~= other.name:lower() or column.declared ~= other.declared or column.notnull ~= other.notnull or
        column.key ~= other.key or column.hidden ~= other.hidden then
      return false
    end
  end
  return true
end

--- The tables a schema's DDL creates: their names in order, and the
--- statement that made each, by its name in lower case, as SQLite keeps it.
local record SchemaTables
  names: {string}
  made: {string: string}
  --- Each table's columns, by its name in lower case: nil until a file with another statement asks for them.
  mut columns?: {string: {Column}}
end

--- What each schema value's DDL creates, read once per value.
local declared_tables: mut {Schema: SchemaTables} = setmetatable({}, { __mode = "k" })

--- The user tables of `handle`'s main database, as [`SchemaTables`]. It reads no table's columns, which costs
--- SQLite many times as much.
local function tables_made(handle: Handle): (SchemaTables) | (nil, Failure)
  local rows, why = handle:rows("SELECT name, ifnull(sql, '') FROM main.sqlite_schema " ..
      "WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name")
  if rows == nil then return nil, why end
  local names: mut {string} = {}
  local made: mut {string: string} = {}
  for _, row in ipairs(rows) do
    local name = row:text(1)
    names[#names + 1] = name
    made[name:lower()] = row:text(2)
  end
  return { names = names, made = made }
end

--- A memory database `schema`'s DDL was run in: raises, naming why, when SQLite refuses it.
local function run_ddl(schema: Schema): Handle
  local opened = sqlite.open_result(":memory:", true, nil, nil, true)
  if opened.code ~= OK then error("sqlite: schema: " .. tostring(failed(opened)), 0) end
  local handle = handle_of(opened.handle)
  -- Nothing but this memory database is written and no file read: an `ATTACH` fails, and a `csv` table's file.
  local _ = handle:limit("attached", 0)
  local ran, why = handle:exec(schema.ddl)
  if not ran then
    local _, _ = handle:close()
    error("sqlite: schema: the DDL fails: " .. tostring(why), 0)
  end
  return handle
end

--- What `schema`'s DDL creates, read by running it in a memory
--- database the first time: raises, naming why, when SQLite refuses it
--- or it creates no table.
local function declared(schema: Schema): SchemaTables
  local known = declared_tables[schema]
  if known ~= nil then return known end
  local handle <close> = run_ddl(schema)
  local found = assert(tables_made(handle))
  if #found.names == 0 then error("sqlite: schema: the DDL creates no table", 0) end
  declared_tables[schema] = found
  return found
end

--- What SQLite keeps a statement as, after CREATE and before the name, whatever else was written there. A virtual
--- table is not here: it makes tables of its own, which are to be checked.
local MADE_AS <const>: {string} = { "TABLE", "INDEX", "UNIQUE INDEX", "VIEW", "TRIGGER" }

--- Whether `ddl` is, one after another, statements that `handle`'s main database keeps, a table's among them, read from
--- the texts alone: SQLite keeps each statement as it was written, from the name on. So a program that opens a file
--- made before runs no DDL. False says nothing: the DDL then has to run to tell.
local function made_by(handle: Handle, ddl: string): (boolean) | (nil, Failure)
  local rows, why = handle:rows("SELECT sql, lower(tbl_name) FROM main.sqlite_schema " ..
      "WHERE typeof(sql) = 'text' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY rowid")
  if rows == nil then return nil, why end
  local lower, at, tables = ddl:lower(), 1, 0
  local seen: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    local made, on = row:text(1), row:text(2)
    for _, kind in ipairs(MADE_AS) do
      local head = "CREATE " .. kind .. " "
      if made:sub(1, #head) == head then
        local _, before = lower:find("^[%s;]*create%s+" .. kind:lower():gsub(" ", "%%s+") .. "%s+", at)
        if before ~= nil then
          local _, unless = lower:find("^if%s+not%s+exists%s+", before + 1)
          local from = (unless or before) + 1
          local after = from + #made - #head
          -- What follows the last bracket, such as STRICT, is a part of the statement.
          local ends = lower:find("^%s*;", after) or lower:find("^%s*$", after)
          local own = kind == "TABLE" or kind == "VIEW"
          if ends ~= nil and ddl:sub(from, after - 1) == made:sub(#head + 1) and (own or seen[on] == true) then
            at = after
            seen[on] = true
            if kind == "TABLE" then tables = tables + 1 end
          end
        end
      end
    end
  end
  return tables > 0 and ddl:find("^[%s;]*$", at) ~= nil
end

--- Gives `handle`'s database the tables of `schema`, or checks that it
--- holds them. A database with no schema object at all is new: a
--- writable handle runs the DDL on it, in one transaction. Then each
--- table the DDL creates must be in the file with the same columns, in
--- the same order, of the same declared type, NOT NULL and key.
local function hold_schema(handle: Handle, schema: Schema, writable: boolean): (true) | (nil, Failure)
  local function objects(): (integer) | (nil, Failure)
    local row, why = handle:one("SELECT count(*) FROM main.sqlite_schema")
    if row == nil then return nil, why or Failure.new("sqlite: schema: the count gave no row") end
    return row:integer(1)
  end
  if writable then
    local count, why = objects()
    if count == nil then return nil, why end
    if count == 0 then
      -- One that SQLite refuses raises before the file is touched.
      local _ = declared(schema)
      -- Counted again under the write lock: two processes that open a
      -- new file at once take turns, and the second finds the tables.
      local made, made_why = handle:transact(function(): (true) | (nil, Failure)
        local now, now_why = objects()
        if now == nil then return nil, now_why end
        if now ~= 0 then return true end
        local ran, ran_why = handle:exec(schema.ddl)
        if ran then return true end
        local said = "sqlite: schema: the DDL fails: " .. ran_why.message
        local code = ran_why.code
        if code == nil then return nil, Failure.new(said) end
        return nil, Failure.coded(said, code, ran_why.extended_code, ran_why.kind)
      end, "immediate")
      if not made then return nil, made_why end
    end
  end
  local whole, whole_why = made_by(handle, schema.ddl)
  if whole == nil then return nil, whole_why end
  if whole then return true end
  local wanted = declared(schema)
  -- A table made by the same statement has the same columns, so they are read only where one differs.
  local there, there_why = tables_made(handle)
  if there == nil then return nil, there_why end
  local same = true
  for _, name in ipairs(wanted.names) do
    if there.made[name:lower()] ~= wanted.made[name:lower()] then same = false end
  end
  if same then return true end
  local listed, held = tables_of(handle, wanted.names)
  if listed == nil then return nil, held end
  local columns = wanted.columns
  if columns == nil then
    local model <close> = run_ddl(schema)
    local _, read = assert(tables_of(model))
    columns = read
    wanted.columns = read
  end
  local differences: mut {string} = {}
  for _, name in ipairs(wanted.names) do
    local has = held[name:lower()] or {}
    local want = assert(columns[name:lower()])
    if #has == 0 then
      differences[#differences + 1] = ("no table %s %s"):format(name, column_list(want))
    elseif not same_columns(has, want) then
      differences[#differences + 1] = ("table %s is %s where the schema declares %s"):format(name, column_list(has),
        column_list(want))
    end
  end
  if #differences == 0 then return true end
  return nil, Failure.new(("sqlite: the database does not hold the schema: %s. A file another program made, or an older " ..
    "one: migrate it on a handle given no schema ([`Handle.migrate`]), then give it the schema"):format(table.concat(differences, "; ")))
end

local record Sqlite
  --- An open database, as `open` and `memory` return it, with the
  --- methods that query it: `cosmic docs Sqlite.Handle` lists them.
  type Handle = Handle
  --- One prepared statement, as [`Handle.prepare`] returns it.
  type Statement = Statement
  --- Internal: whether a statement is closed, which a query on it reads.
  --- No caller outside this module holds one.
  type Kept = Kept
  --- Successful execution.
  OK: integer
  --- Another connection prevents the operation; extended_code can
  --- distinguish cases such as a stale WAL snapshot requiring rollback.
  BUSY: integer
  --- This connection, or one sharing its cache, prevents the operation.
  LOCKED: integer
  --- The call was stopped before it ended: [`Handle.time_limit`] ran
  --- out, or a guard caught a signal.
  INTERRUPT: integer
  --- SQLite found a malformed database structure.
  CORRUPT: integer
  --- SQLite did not recognize a database file.
  NOTADB: integer
  --- A generic SQL failure: a statement SQLite refused, or a parameter
  --- that did not bind.
  ERROR: integer
  --- What the core refuses before SQLite reads it: SQL with no statement
  --- or more than one, a NUL in SQL or a path, a read of a closed query.
  MISUSE: integer
  --- A parameter at no position the statement has, or a position with
  --- no parameter.
  RANGE: integer
  --- A statement a handle held to queries refused ([`Handle.reads_only`]).
  AUTH: integer
  --- A database this program may not write: a read-only handle or file.
  READONLY: integer
  --- A database file that could not be opened, or is not there.
  CANTOPEN: integer
  --- A constraint of the schema refused the write. `extended_code` says
  --- which kind: [`Sqlite.CONSTRAINT_UNIQUE`] and the names beside it.
  CONSTRAINT: integer
  --- An `extended_code`: a `CHECK` of the table refused a value.
  CONSTRAINT_CHECK: integer
  --- An `extended_code`: a foreign key names a row that is not
  --- there, or a row that others name was to go.
  CONSTRAINT_FOREIGNKEY: integer
  --- An `extended_code`: a `NOT NULL` column was given NULL.
  CONSTRAINT_NOTNULL: integer
  --- An `extended_code`: a row has the primary key already. A
  --- duplicate row fails with this code or with
  --- [`Sqlite.CONSTRAINT_UNIQUE`], so a program that asks for a
  --- duplicate asks for both.
  CONSTRAINT_PRIMARYKEY: integer
  --- An `extended_code`: a row has the values of a `UNIQUE`
  --- column or index already. A duplicate row fails with this code or
  --- with [`Sqlite.CONSTRAINT_PRIMARYKEY`], so a program that asks for a
  --- duplicate asks for both.
  CONSTRAINT_UNIQUE: integer

  --- One parameter value, as a statement's `values` list holds it. An
  --- integer, a float or a string binds as itself, a string as text; a
  --- boolean binds as 1 or 0. A [`Sqlite.Value`] says what SQLite is told
  --- the value is: [`Sqlite.blob`] for bytes, [`Sqlite.NULL`] for SQL
  --- NULL, and the lists that `carray(?N)` reads. A `nil` in the list
  --- leaves its position with no value, which makes the call fail,
  --- saying why ([`Sqlite.RANGE`]): use [`Sqlite.NULL`].
  type Param = raw_sqlite.Param

  --- One tagged parameter value. Its field says what SQLite is told it
  --- is, so bytes bind as a blob and not as text. At most one field is
  --- allowed; an empty table explicitly binds SQL NULL. A value of
  --- another shape, or a table with a metatable (but [`Sqlite.NULL`]),
  --- raises where it is bound. A list in `integers`,
  --- `numbers`, `texts` or `blobs` is bound as an array that only
  --- `carray(?N)` reads, as a table of its elements: `x IN carray(?1)`
  --- tests membership in it. Used as a value, compared, stored or
  --- returned, it is NULL.
  type Value = raw_sqlite.Value

  --- The SQLite storage class of a result cell: see [`Sqlite.Row.kind`].
  type Kind = Kind

  --- How [`Handle.transact`] begins a transaction.
  type Begin = Begin

  --- How hard SQLite works to keep a commit through a power loss.
  type Synchronous = Synchronous

  --- One step of [`Handle.migrate`]: SQL, or work on the handle.
  type Migration = Migration

  --- How [`Handle.migrate`] brings a database up to date.
  type MigrateOptions = MigrateOptions

  --- How [`Handle.snapshot`] writes its copy.
  type SnapshotOptions = SnapshotOptions

  --- How [`Sqlite.open`] opens a database.
  record OpenOptions
    --- Opens for reading and writing. Without it the database is read-only.
    writable?: boolean
    --- With `writable`, creates a missing file unless explicitly false.
    --- False refuses a missing named file; read-only opens never create.
    create?: boolean
    --- With `writable`, the file's permission bits, at most 0x1ff and
    --- with the owner's read and write (0x180, 0600): see
    --- [`Sqlite.open`]. Nil leaves them as they are, and a new file gets
    --- 0644 less the umask.
    mode?: integer
    --- Opens read-only a database that nothing will change while it is
    --- open: see [`Sqlite.open`]. Giving it with `writable` raises.
    immutable?: boolean
    --- False turns SQLite's defensive mode off, for a caller that writes
    --- the schema itself, as `PRAGMA schema_version = N` does: see
    --- [`Sqlite.open`]. Every other handle keeps it.
    defensive?: boolean
    --- Holds the handle to queries as it opens: see [`Handle.reads_only`].
    --- Giving it with `writable` raises.
    reads_only?: boolean
    --- How long a call waits at another connection's lock, in
    --- nanoseconds: see [`Handle.busy_timeout`]. A minute when nil.
    busy_timeout_ns?: integer
    --- Switches the database to write-ahead mode as it opens: see
    --- [`Handle.wal`]. Giving it without `writable` raises.
    wal?: boolean
    --- Sets `PRAGMA synchronous` as it opens: see [`Sqlite.Synchronous`].
    --- "extra" when nil, which keeps every commit.
    synchronous?: Synchronous
    --- The tables the database holds: see [`Sqlite.schema`]. A new file
    --- opened `writable` gets them; any other open fails when the file
    --- does not hold them, column for column.
    schema?: Schema
    --- 32 random bytes that encrypt the database: see [`Sqlite.open`].
    --- Another length raises, and so does a temporary database (`""` or
    --- `:memory:`).
    key?: string
  end

  --- How [`Sqlite.memory`] makes a database.
  record MemoryOptions
    --- The tables the database starts with: see [`Sqlite.schema`].
    schema?: Schema
  end

  --- A database's tables, as the DDL that creates them: see
  --- [`Sqlite.schema`].
  type Schema = Schema

  --- One result row: see [`Handle.rows`].
  type Row = Row

  --- Every row of a result, in the order the query gave them.
  type Rows = {Row}

  --- A query's rows read one at a time: see [`Handle.query`].
  type Query = Query

  --- The version of SQLite the core carries.
  version: string

  --- A parameter value that binds SQL NULL, where a list cannot hold
  --- `nil`: `db:run("INSERT INTO t VALUES (?1, ?2)", { 1, Sqlite.NULL })`.
  --- It is read-only; a write to it raises.
  NULL: Value

  --- Internal: the connection a handle holds, as the core opens it. No
  --- caller outside cosmic's own tree holds one.
  type Connection = raw_sqlite.Handle
end

--- Sets the permission bits of the file `side`, a resolved path, to
--- `mode`, without opening it ([`file_mode`] says why) and with no link
--- at its name followed: true, or false and the errno.
local function side_mode(side: string, mode: integer): boolean, integer
  local st, _, errno = sys.lstat(side)
  if st == nil then return false, errno end
  if st.mode == (0x8000 | mode) then return true, 0 end
  local directory, name = side:match("^(.*/)([^/]+)$")
  if directory == nil or name == nil then return false, sys.EINVAL end
  -- TODO: on macOS, a directory this process may search but not read
  -- fails here, until `open_dir` opens with O_SEARCH there.
  local dir, _, dir_errno = sys.open_dir(directory)
  if dir == nil then return false, dir_errno end
  local set, _, set_errno = sys.chmodat(dir, name, mode)
  local _, _ = sys.close(dir)
  return set, if set then 0 else set_errno end
end

--- Gives the database file at `path` the permission bits `mode`
--- before it opens. A missing one, where `create`, is made empty with an
--- exclusive create (which follows no link) and set to `mode` through
--- its descriptor, so the umask takes no bit; until then it has `mode`
--- less the umask, never more. An existing regular file is set to
--- `mode` by name, following a link as the open does, unless it has
--- those bits already. Then any `-wal`, `-shm` or `-journal` file
--- beside the file a link leads to, where SQLite keeps them, and which
--- may outlive the file they were made for, is set to `mode` by name,
--- no link followed: one that is a link, or no regular file, fails.
--- No file already there is opened here, even to read: SQLite's locks are
--- fcntl locks, and closing any descriptor of a file drops every one
--- this process holds on it, those of its other connections to the same
--- database among them.
--- A link to a missing file fails, where `create`: SQLite would make
--- its target with the umask's bits. Anything else that is not there to
--- set, or is no regular file, is left for the open to refuse with
--- SQLite's code.
local function file_mode(path: string, mode: integer, create: boolean): (true) | (nil, Failure)
  local made = false
  if create then
    local fd, _, errno = sys.open(path, sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, mode)
    if fd ~= nil then
      local set, _, set_errno = sys.fchmod(fd, mode)
      local _, _ = sys.close(fd)
      if not set then
        local _, _ = sys.unlink(path)
        return nil, Failure.system(set_errno, path)
      end
      made = true
    elseif errno ~= sys.EEXIST then
      return true
    end
  end
  if not made then
    local st, _, stat_errno = sys.stat(path)
    if st == nil and create and stat_errno == sys.ENOENT then
      -- The name is there but leads nowhere: a link SQLite's create
      -- would follow, making its target at the umask's bits.
      return nil, Failure.system(stat_errno, path, "a link to a missing file, which mode does not make")
    end
    if st == nil or (st.mode & 0xf000) ~= 0x8000 then return true end
    if (st.mode & 0xfff) ~= mode then
      local set, _, errno = sys.chmod(path, mode)
      if not set then return nil, Failure.system(errno, path) end
    end
  end
  local real, _, real_errno = sys.realpath(path)
  if real == nil then return nil, Failure.system(real_errno, path) end
  for _, suffix in ipairs({ "-wal", "-shm", "-journal" }) do
    local side = real .. suffix
    local set, errno = side_mode(side, mode)
    if not set and errno ~= sys.ENOENT then return nil, Failure.system(errno, side) end
  end
  return true
end

--- What more to say of an open SQLite refused with CANTOPEN, which it
--- answers for every cause: why there is no file at `path`, and what
--- would make one. "" where a file is there.
local function missing_file(path: string, writable: boolean, create: boolean): string
  local st, _, errno = sys.stat(path)
  if st ~= nil or errno ~= sys.ENOENT then return "" end
  local directory = path:match("^(.*)/[^/]*$") or "."
  local _, _, directory_errno = sys.stat(if directory == "" then "/" else directory end)
  if directory_errno == sys.ENOENT then
    return ": there is no such file, nor the directory it would be in"
  end
  if not writable then
    return ": there is no such file, and only an open with writable = true makes one"
  end
  if not create then return ": there is no such file, and create = false makes none" end
  return ": there is no such file, and it could not be made"
end

--- The failure of an open of the file at `path` that SQLite refused as
--- `outcome`.
local function open_refusal(outcome: raw_sqlite.Outcome, path: string, writable: boolean, create: boolean): Failure
  local why = failed(outcome)
  local more = if outcome.code == CANTOPEN then missing_file(path, writable, create) else "" end
  return Failure.coded(why.message .. more, outcome.code, outcome.extended_code, why.kind, path)
end

--- Opens the database file at `path`: read-only unless `opts.writable`
--- is true, in which case a missing file is created unless `opts.create`
--- is false. Returns the handle, or `nil` and why, naming `path`, with
--- SQLite's codes ([`Failure`]'s `code` and `extended_code`):
--- [`Sqlite.NOTADB`] for a file that does not begin as a database does.
--- An empty file is an empty database. With no option that runs a
--- statement (`wal`, `synchronous`, `schema`), the open reads no more
--- than that, so the first statement is what fails on a file damaged
--- further on, on one a writer holds locked before its first page is
--- written, and on a directory opened read-only. `opts` that is not a table raises.
--- SQLite's special empty and `:memory:` paths still open temporary
--- databases, including with `create = false`.
---
--- `opts.immutable` opens a database that nothing will change while it
--- is open, read-only and with no lock: no `-wal`, `-shm` or journal file
--- is made beside it, and a running statement holds nothing a writer
--- waits on. A `-wal` is never read, so commits still in one do not
--- show: open a database that is being written without `immutable`.
--- Giving `immutable` with `writable` raises.
---
--- A call waits up to a minute at another connection's lock, and a signal
--- the innermost guard catches stops the wait: `opts.busy_timeout_ns` sets another
--- wait, in nanoseconds ([`Handle.busy_timeout`]). `opts.wal` switches a
--- writable database to write-ahead mode ([`Handle.wal`]), and
--- `opts.synchronous` sets how hard a commit is kept through a power
--- loss. Every commit is kept unless it says otherwise: a cache in
--- write-ahead mode, which may lose its last commits, opens as
---
---     local db = assert(Sqlite.open(path, { writable = true, wal = true, synchronous = "normal" }))
---
--- Every handle is in SQLite's defensive mode, so no SQL it runs can
--- corrupt the file on purpose: a write to `sqlite_schema` or to the shadow tables
--- of an FTS5 or R*Tree table fails, even after `PRAGMA writable_schema
--- = ON`, and `PRAGMA schema_version = N` and `PRAGMA journal_mode = OFF`
--- run but change nothing (`MEMORY` keeps the journal off the disk
--- instead, for a file that is thrown away if the process stops while
--- writing it). Each cell is checked against its page as it is read
--- (`PRAGMA cell_size_check`, on in every connection the core opens), so a damaged or crafted file fails with
--- [`Sqlite.CORRUPT`] rather than being read past its end.
--- `opts.defensive = false` turns defensive mode off, for code that
--- writes the schema itself.
---
--- Every handle adds these SQL functions, each returning NULL for a NULL
--- argument:
---
--- - `sha256(X)`: the 32-byte digest of a text or blob.
--- - `digest(A, X)`: the digest of X under the algorithm A names (a
---   [`cosmic.hash`] `Algorithm`).
--- - `hmac(A, K, X)`: the HMAC of X under the key K over A.
--- - `deflate(X)`: the raw deflate of X, as `Compress.encode("raw", X)`
---   writes it; `inflate(X)` decodes such a stream, to a blob.
--- - `chunk(X)`: a module's bytecode as `string.dump` wrote it, where X
---   is how a database stores it ([`cosmic.store`]): as it is, or
---   raw-deflated by an older build.
---
--- `opts.mode` keeps the file its owner's alone, with `0x180` (0600),
--- or gives it other permission bits. A missing file is made empty
--- with those bits before SQLite opens it, by an exclusive create that
--- follows no link (until its bits are set the umask may hold back
--- some, never add one), and an existing file is set to them. So is
--- any `-wal`, `-shm` or `-journal` file already beside it, following
--- no link: one that is a link, or no regular file, fails. The locks this
--- process's other connections to the file hold stay held. SQLite gives the
--- `-wal`, `-shm` and journal files it makes later the main file's
--- bits. A failed create or `chmod` is nil and why, naming the path.
--- `mode` that is not an integer from 0 to 0x1ff with the owner's read
--- and write bits (0x180), without `writable`, or with a temporary
--- database (`""` or `:memory:`) raises.
---
---     local db = assert(Sqlite.open(path, { writable = true, mode = 0x180, wal = true }))
---
--- `opts.key` encrypts the file: 32 random bytes ([`Rand.entropy`]), which
--- the caller keeps, and without which nobody reads it. A new file is
--- encrypted from its first byte, its write-ahead log and its journal with
--- it, and what SQLite would put in a temporary file stays in memory. An
--- encrypted database is opened with its key each time: with another, or
--- with none, the open fails with [`Sqlite.NOTADB`] and says which, and so
--- does a key for a file that is not encrypted.
--- [`Handle.snapshot`] makes an encrypted copy of a plain database, and one
--- under a new key.
---
---     local key = assert(Rand.entropy(32))
---     local db = assert(Sqlite.open("notes.db", { writable = true, key = key }))
---
--- Each page is sealed with XChaCha20-Poly1305 for its place in the file, so
--- a page that somebody changed or moved in it fails to be read. An older
--- copy of a page put back in its place is not noticed, nor is the page of
--- that place in another database of the same key. In sight are the size of
--- the file, which pages change, and, in the `-shm` file, a checksum of the
--- log. Its pages have 4096 bytes: a `VACUUM` that would change them fails.
--- A `VACUUM` keeps its whole copy in memory. `ATTACH` on such a handle opens
--- databases of the same key, and makes none. Leave such a file to cosmic:
--- another SQLite says that it is no database, and may first remove the log
--- or the journal that a program left as it stopped.
---
--- `handle:limit(name, value)` sets one of the connection's limits and
--- returns the old one. A handle may attach 10 databases
--- (`ATTACH DATABASE`) until `handle:limit("attached", n)` sets more,
--- at most 125; the refusal of one too many says so.
function Sqlite.open(path: string, opts?: Sqlite.OpenOptions): (Sqlite.Handle) | (nil, Failure)
  local writable, immutable, create = opts and opts.writable, opts and opts.immutable, opts and opts.create
  local held = opts ~= nil and opts.reads_only == true
  if held and writable == true then
    error("sqlite: a database cannot be both writable and reads_only", 2)
  end
  local wait, wal, synchronous = opts and opts.busy_timeout_ns, opts ~= nil and opts.wal == true, opts and opts.synchronous
  if wal and writable ~= true then
    error("sqlite: only a writable database is switched to wal", 2)
  end
  if wait ~= nil and (math.type(wait) ~= "integer" or wait < 0) then
    error("sqlite: busy_timeout_ns is a nonnegative number of nanoseconds", 2)
  end
  local syncs: string? = if synchronous ~= nil then SYNCHRONOUS[synchronous] else nil end
  if synchronous ~= nil and syncs == nil then
    error("sqlite: synchronous is \"off\", \"normal\", \"full\" or \"extra\"", 2)
  end
  local key = opts and opts.key
  if key ~= nil then
    check_key(key, "open")
    if path == "" or path == ":memory:" then
      error("sqlite: key is a file's, and a temporary database has no file", 2)
    end
  end
  local mode = opts and opts.mode
  if mode ~= nil then
    if math.type(mode) ~= "integer" or mode < 0 or mode > 0x1ff then
      error("sqlite: mode is permission bits, an integer from 0 to 0x1ff", 2)
    end
    if (mode & 0x180) ~= 0x180 then
      error(("sqlite: mode 0x%x lacks the owner's read and write bits (0x180), which a writable open needs"):format(mode), 2)
    end
    if writable ~= true then error("sqlite: mode is given only with writable", 2) end
    if path == "" or path == ":memory:" then
      error("sqlite: mode is a file's, and a temporary database has no file", 2)
    end
    -- A path with a NUL is left for the open to refuse, as it does without `mode`.
    if path:find("\0", 1, true) == nil then
      local set, why = file_mode(path, mode, create ~= false)
      if not set then return nil, why end
    end
  end
  local defensive = not (opts ~= nil and opts.defensive == false)
  local opened = sqlite.open_result(path, writable, immutable, create, defensive, key)
  if opened.code ~= OK then
    return nil, open_refusal(opened, path, writable == true, create ~= false)
  end
  local handle = handle_of(opened.handle)
  local function refused(why: Failure): nil, Failure
    local _, _ = handle:close()
    return nil, Failure.about(why, path)
  end
  if wait ~= nil then handle:busy_timeout(wait) end
  if wal then
    local switched, why = handle:wal()
    if not switched then return refused(why) end
  end
  if syncs ~= nil then
    local set, why = handle:exec("PRAGMA main.synchronous = " .. syncs)
    if not set then return refused(why) end
  end
  local schema = opts and opts.schema
  if schema ~= nil then
    local holds, why = hold_schema(handle, schema, writable == true)
    if not holds then return refused(why) end
  end
  if held then
    local holding, why = handle:reads_only()
    if not holding then return refused(why) end
  end
  return handle
end

--- A schema: the tables a database holds, as the DDL that creates
--- them. A program declares one with `local schema`, which names a
--- type and a value, and gives the value to [`Sqlite.open`] or
--- [`Sqlite.memory`] as `schema`:
---
---     local schema Notes [[
---       CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
---       CREATE INDEX notes_body ON notes (body);
---     ]]
---     local db = assert(Sqlite.open("notes.db", { writable = true, schema = Notes }))
---
--- The DDL may be written `local schema Notes = A .. B`, which joins
--- string literals, `<const>` locals of the same block, and the `ddl`
--- of another schema (`Other.ddl`, `module.Other.ddl`).
--- The value is a [`Schema`] of the DDL, which the checker has read:
--- a load of the module runs no database, and the first open or
--- [`Sqlite.hold`] of it reads its tables. The type, `Notes`, is a
--- class of the handles that hold its tables: `open` and `memory`
--- give a `Notes` for `{ schema = Notes }`, as [`Sqlite.hold`] does for
--- a handle opened without it, and a `Notes` is a
--- [`Handle`] wherever one is wanted, but a handle is no `Notes`. A
--- module exports the schema with `type Notes = Notes` in its record,
--- whose table then holds the value too: another module opens a
--- handle of it with `{ schema = Store.Notes }`. A field typed
--- [`Schema`] holds a schema of no known tables, which opens a plain
--- handle.
---
--- A writable open of a new file (one with no table, index, view or
--- trigger) runs the DDL on it, in one transaction. Every open then
--- checks that the file holds each table the DDL creates, with the
--- same columns in the same order, each of the same name and declared
--- type (in capitals or not), NOT NULL and primary key place, and fails
--- naming what differs: an old file fails at open, not at a read deep
--- inside. Tables the DDL does not create, indexes, views, triggers,
--- `STRICT` and `WITHOUT ROWID` are not checked; a virtual table's own
--- tables are, as SQLite makes them. The schema is the database's final
--- state: to bring an old file to it, open the file without the schema
--- and [`Handle.migrate`] it.
---
--- The first open or [`Sqlite.hold`] of a schema runs its DDL in
--- a memory database, to read the tables, and raises when SQLite
--- refuses it or it creates no table, as [`Sqlite.schema`] does at once.
--- So the DDL creates and does nothing else: an `ATTACH` in it fails
--- there, and a `BEGIN` fails at the open that runs it on a file. A file
--- that keeps the DDL's statements word for word, as one it made does, is
--- opened with no such run. The checker runs the DDL too, and reads the SQL a program sends to a
--- handle of the schema's type against it, wherever the handle goes (a
--- local, a parameter, a field): a table or column it does not create,
--- or a values list of another length than the SQL binds, is refused
--- where it is written. So is a read of a row from that SQL past its
--- last column, or one that raises on every cell its column may hold:
--- in a `STRICT` table, any read but that of the declared type
--- (`row:text(1)` of an `INTEGER` column); in another, which keeps a
--- text it cannot convert in any column, `integer` and `number` of a
--- text column and `integer` of a `REAL` one. So is a read of a column
--- its table declares neither `NOT NULL` nor a key, where the SQL is
--- one plain `SELECT` that names it after no `WHERE`, `ON`, `USING` or
--- `HAVING`, and the module asks no row for `null`, `kind`, [`as_text`] or
--- `value` of a column of that number: each read raises on a NULL. The
--- NULLs that an outer join adds are not told, nor those of a view, a
--- virtual table or a generated column. A compound select (`UNION`) and
--- an expression are not read. SQL is read where it is a literal or
--- joins literals, until a handle of the schema is sent SQL that may
--- make a table or attach a database, or is migrated: the
--- rest of the module reads that schema's SQL no more. SQL sent in
--- another module is not seen. A row is read where it is a
--- local given `db:one`, an element of a local given `db:rows`, the
--- variable of `for _, row in ipairs(rows)`, or the parameter of the
--- function `db:map` takes.
function Sqlite.schema(ddl: string): Sqlite.Schema
  if ddl:find("\0", 1, true) ~= nil then error("sqlite: a schema's DDL cannot hold a NUL", 2) end
  local schema: Sqlite.Schema = { ddl = ddl }
  local read, why = pcall(declared, schema)
  if not read then error(why, 2) end
  return schema
end

--- `db` as a handle of `schema`, once its database holds the tables.
--- This is what [`Sqlite.open`] does for `{ schema = S }`, for a handle
--- opened first. On a writable handle of a database with no schema
--- object, it runs the DDL in one transaction. So a program can set a
--- pragma that must come before the first table, then hold the schema:
--- SQLite fixes `page_size`, `auto_vacuum` and `encoding` of a new file
--- once a transaction writes it. Then each table the DDL creates must
--- be in the database as `open` checks it, or this fails naming what
--- differs. A read-only handle, and one held to queries
--- ([`Handle.reads_only`]), only check. The checker reads the answer as
--- a handle of `schema`'s type where `schema` is a `local schema`. It
--- is `db` itself, so closing either closes both.
---
---     local db = assert(Sqlite.open(path, { writable = true }))
---     assert(db:exec("PRAGMA page_size = 4096"))
---     local notes = assert(Sqlite.hold(db, Notes))
function Sqlite.hold(db: Sqlite.Handle, schema: Sqlite.Schema): (Sqlite.Handle) | (nil, Failure)
  local holds, why = hold_schema(db, schema, not db.connection:read_only())
  if not holds then return nil, why end
  return db
end

--- `bytes` as a parameter value that binds as a blob: a plain string
--- binds as text, which compares unequal to the same bytes as a blob.
---
---     db:run("INSERT INTO files VALUES (?1, ?2)", { name, Sqlite.blob(data) })
function Sqlite.blob(bytes: Codec.Bytes): Sqlite.Value
  return { blob = bytes }
end

--- `name` quoted as an SQL identifier, for a table or column name that
--- comes from data: in double quotes, each `"` in it doubled, so any
--- name is read as that one name and never as SQL. A name that holds a
--- NUL raises: SQLite ends the statement's text there.
---
---     db:exec("CREATE TABLE " .. Sqlite.identifier('my "notes"') .. " (body)")
function Sqlite.identifier(name: string): string
  if name:find("\0", 1, true) ~= nil then error("sqlite: an identifier cannot hold a NUL", 2) end
  return '"' .. name:gsub('"', '""') .. '"'
end

--- `text` quoted as an SQL string literal, each `'` in it doubled, for a
--- statement that cannot take a `?` parameter: a column's `DEFAULT`, a
--- view, a virtual table's arguments. Where SQL takes a parameter, bind
--- the value instead ([`Handle.run`]):
---
---     db:run("SELECT body FROM notes WHERE title = ?1", { title })
---
--- Text that holds a NUL raises.
function Sqlite.literal(text: string): string
  if text:find("\0", 1, true) ~= nil then error("sqlite: a literal cannot hold a NUL", 2) end
  return "'" .. text:gsub("'", "''") .. "'"
end

--- Disowns every connection this process has open: for a process that is a
--- copy of another, forked from it, to call before anything else.
--- SQLite has a connection used by the process that opened it alone: a
--- copy holds none of its locks, and shares its descriptors. So a copy that
--- reads a database opens it again. Every handle and statement opened
--- before raises on any use after, saying so, and its close acts as if it
--- closed, and closes nothing (a handle's returns true); one opened after
--- is the process's own. The connections of the program's store are not
--- disowned: the runtime reads its modules through them, in a copy as in
--- the process.
function Sqlite.disown()
  sqlite.disown()
end

--- A writable database held in memory: it is gone when the handle
--- closes. With `schema` it starts with that schema's tables
--- ([`Sqlite.schema`]). Returns nil and a Failure when SQLite cannot open
--- it or make the tables.
function Sqlite.memory(opts?: Sqlite.MemoryOptions): (Sqlite.Handle) | (nil, Failure)
  return Sqlite.open(":memory:", { writable = true, schema = opts and opts.schema })
end

--- `sql` as one spelling of its tokens: comments and spaces between
--- tokens dropped, one space between two words, and the quotes gone
--- from a quoted name that needs none (letters, digits, `_` and `$`,
--- not first a digit); a name that needs them is kept in double quotes.
--- Case is kept, as in a bare `DEFAULT` word, which is a value. SQL
--- that differs only in spacing, comments and quotes spells the same.
local function sql_spelled(sql: string): string
  local out: mut {string} = {}
  local last_word = false
  local function put(token: string, word: boolean)
    if word and last_word then out[#out + 1] = " " end
    out[#out + 1] = token
    last_word = word
  end
  local at, size = 1, #sql
  while at <= size do
    local c = sql:sub(at, at)
    local pair = sql:sub(at, at + 1)
    if c:match("%s") ~= nil then
      at = at + 1
    elseif pair == "--" then
      local ends = sql:find("\n", at, true)
      at = (ends or size) + 1
    elseif pair == "/*" then
      local ends = sql:find("*/", at + 2, true)
      at = if ends ~= nil then ends + 2 else size + 1 end
    elseif c == "'" or c == '"' or c == "`" or c == "[" then
      local close = if c == "[" then "]" else c end
      local stop = size
      local search = at + 1
      while true do
        local found = sql:find(close, search, true)
        if found == nil then break end
        if close ~= "]" and sql:sub(found + 1, found + 1) == close then
          search = found + 2
        else
          stop = found
          break
        end
      end
      if c == "'" then
        put(sql:sub(at, stop), false)
      else
        local inner = sql:sub(at + 1, stop - 1)
        if close ~= "]" then inner = (inner:gsub(close .. close, close)) end
        if inner:match("^[%a_\128-\255][%w_$\128-\255]*$") ~= nil then
          put(inner, true)
        else
          put('"' .. (inner:gsub('"', '""')) .. '"', false)
        end
      end
      at = stop + 1
    else
      local word = sql:match("^[%w_$\128-\255]+", at)
      if word ~= nil then
        put(word, true)
        at = at + #word
      else
        put(c, false)
        at = at + 1
      end
    end
  end
  return table.concat(out)
end

--- Each schema object of `db`'s main database but SQLite's own, as a
--- line of its type, name and SQL ([`sql_spelled`]), as a set.
local function shape_of(db: Sqlite.Handle): ({string: boolean}) | (nil, Failure)
  local rows, why = db:rows("SELECT type, name, ifnull(sql, '') FROM main.sqlite_schema " ..
      "WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\'")
  if rows == nil then return nil, why end
  local lines: mut {string: boolean} = {}
  for _, row in ipairs(rows) do
    lines[row:text(1) .. " " .. row:text(2) .. ": " .. sql_spelled(row:text(3))] = true
  end
  return lines
end

--- Checks that `fresh` makes the schema `steps` make, for a test of a
--- program that gives both to [`Handle.migrate`]: it migrates one
--- database in memory through every step and another with `fresh`,
--- then compares each table, index, view and trigger by its SQL as
--- SQLite keeps it in `sqlite_schema` (where an `ALTER TABLE` step
--- adds a column to the end of its table's `CREATE TABLE`, and a
--- rename rewrites each use of the name), up to spacing, comments and
--- quotes around names. So `fresh` writes each object as the steps
--- leave it: its columns in the order they were added, each with the
--- words its step gave it, in the same case. Only the schema is
--- compared: rows a step inserts, and pragmas it sets, are not.
--- Returns true, or nil and a [`Failure`] that lists the objects that
--- differ, or why a step or `fresh` failed. No steps raises, as
--- [`Handle.migrate`] does with `fresh`.
---
---     assert(Sqlite.check_fresh(STEPS, FRESH))
function Sqlite.check_fresh(steps: {Sqlite.Migration}, fresh: string): (true) | (nil, Failure)
  if type(fresh) ~= "string" then error("sqlite: check_fresh: fresh is SQL, a string", 2) end
  if #steps == 0 then error("sqlite: check_fresh: there are no steps for fresh to stand for", 2) end
  local by_steps_db <close> = assert(Sqlite.memory())
  local made <close> = assert(Sqlite.memory())
  local one, one_why = by_steps_db:migrate(steps)
  if one == nil then
    return nil, Failure.new("sqlite: check_fresh: the steps fail: " .. tostring(one_why))
  end
  local other, other_why = made:migrate(steps, { fresh = fresh })
  if other == nil then
    return nil, Failure.new("sqlite: check_fresh: fresh fails: " .. tostring(other_why))
  end
  local by_steps, steps_why = shape_of(by_steps_db)
  if by_steps == nil then return nil, steps_why end
  local by_fresh, fresh_why = shape_of(made)
  if by_fresh == nil then return nil, fresh_why end
  local differs: mut {string} = {}
  for line in pairs(by_steps) do
    if by_fresh[line] == nil then differs[#differs + 1] = "only the steps make: " .. line end
  end
  for line in pairs(by_fresh) do
    if by_steps[line] == nil then differs[#differs + 1] = "only fresh makes: " .. line end
  end
  if #differs == 0 then return true end
  table.sort(differs)
  return nil, Failure.new("sqlite: check_fresh: fresh does not make the schema the steps make:\n  " ..
      table.concat(differs, "\n  "))
end

--- Internal: the handle of a connection the runtime opened, for
--- [`cosmic.store`] and for tests of the connection itself. No other
--- caller uses it.
function Sqlite.borrowed(connection: Sqlite.Connection): Handle
  return handle_of(connection)
end

Sqlite.OK = OK
Sqlite.LOCKED = 6
Sqlite.INTERRUPT = 9
Sqlite.CORRUPT = 11
Sqlite.NOTADB = 26
Sqlite.ERROR = ERROR
Sqlite.BUSY = BUSY
Sqlite.MISUSE = MISUSE
Sqlite.RANGE = RANGE
Sqlite.AUTH = 23
Sqlite.READONLY = 8
Sqlite.CANTOPEN = CANTOPEN
Sqlite.CONSTRAINT = 19
Sqlite.CONSTRAINT_CHECK = 275
Sqlite.CONSTRAINT_FOREIGNKEY = 787
Sqlite.CONSTRAINT_NOTNULL = 1299
Sqlite.CONSTRAINT_PRIMARYKEY = 1555
Sqlite.CONSTRAINT_UNIQUE = 2067
Sqlite.version = sqlite.version
Sqlite.NULL = sqlite.NULL

return Sqlite
