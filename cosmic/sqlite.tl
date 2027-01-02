--- SQLite, typed: cosmic's embedded SQL database, a `db` in one file or in memory, with no server and nothing to
--- install.
---
--- Values keep their type: text and bytes are different, and a parameter is bound by naming what it is. A handle's
--- methods cover the common shapes:
--- - `db:rows` runs a query and returns all rows at once.
--- - `db:query` runs a query and yields one row at a time.
--- - `db:run` runs a statement once.
--- - `db:transact` runs a transaction and rolls back if the work inside it fails.
---
--- Each returns nil and a [`Failure`] when SQLite refuses.
---
--- Parameters are a list of values, one per `?N`, in order. A result row is read one column at a time by the expected
--- type, starting at 1:
---
---     local db = assert(Sqlite.open("notes.db", { writable = true }))
---     assert(db:exec("CREATE TABLE IF NOT EXISTS t (id INTEGER PRIMARY KEY, body TEXT)"))
---     assert(db:run("INSERT INTO t (body) VALUES (?1)", { "hi" }))
---     local rows = assert(db:rows("SELECT id, body FROM t WHERE id = ?1",
---       { db:last_insert_rowid() }))
---     local row = rows[1]!
---     print(row:integer(1), row:text(2)) -- 1  hi
---
--- An integer, a float, a string (as text) and a boolean (as 1 or 0) bind as themselves. `Sqlite.blob(b)` binds bytes
--- as a blob, and [`Sqlite.NULL`] binds NULL ([`Sqlite.Param`]), as `{ note or Sqlite.NULL }` does for a nil
--- `note: string?`.
---
--- A [`Sqlite.Row`] is not a list. `row:text(2)`, `row:integer(2)`, `row:number(2)` and `row:blob(2)` return column 2
--- when it holds that type, and raise when it does not. [`Handle.map`] turns each row into a record of such reads.
---
--- To query a database file from the shell, run `cosmic sql '<statement>' notes.db`. It runs one read-only statement
--- and needs no `sqlite3` binary or other language.
---
--- To copy tables between database files, open the target writable and `ATTACH` the other file. See "copying tables
--- between files" and "prepared statements" in [the SQL guide](../doc/guides/sql.md). `cosmic sql` cannot attach.
---
--- SQLite's JSON functions always read JSON5. In cosmic's copy, they also read `#` line comments, as `cosmic.json`
--- does with `hash_comments`. Text in YAML's flow style reads the same through either.
---
--- Every handle has only the SQL functions, virtual tables and collations that [the SQL guide](../doc/guides/sql.md)
--- lists. These are SQLite's own, its math and percentile functions, cosmic's (`REGEXP` uses [`cosmic.regex`]'s
--- engine), and the extensions from SQLite's `ext/misc/` built into the core (`generate_series`, `decimal`, `uuid`,
--- `base64`, ...).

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

--- One result row. Every accessor is positional, so reordering columns in a `SELECT` still type-checks and reads the
--- wrong column. [`Handle.map`] keeps the column order beside the reads in one function. Use it instead of numbering
--- columns at each call.
---
--- Read a row one column at a time, by 1-based position. The accessor names the expected type. It raises if the
--- column holds another type or if the position is out of range. A query that yields an unexpected shape fails where
--- it is read, not later.
---
--- A row is not a list. It has no numeric keys, and `#row` is not its length (use `count`). Code the checker does not
--- see (a cast, an `any` or a Lua chunk) can index a row and read its internal slots, with kinds mixed with values,
--- without error. Read a row only through its accessors.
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
  --- Every column as [`as_text`] shows it, in order, as a new list, with "" for NULL. Use this to show a row of any
  --- types whole, as a test or a listing prints it. A program that reads a column reads it by its type instead.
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

--- Returns the kind and value of column `index` of `row`, which `name` reads. Raises at the accessor's caller if
--- `index` is out of range.
local function cell_at(row: Stored, index: integer, name: string): Kind, any
  local count = #row // 2
  if index < 1 or index > count then
    error("sqlite: row:" .. name .. "(" .. tostring(index) .. "): the row has " .. tostring(count) ..
        (if count == 1 then " column" else " columns" end), 3)
  end
  local at = 2 * index - 1
  return kind_of(row[at]), row[at + 1]
end

--- Returns the error message for reading column `index` as `wants` when it holds `kind`.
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

--- How a call proceeds after the core returns BUSY without waiting:
---
--- - "again": the task has paused and can retry.
--- - "blocks": the caller cannot park (outside [`Poll.run`] or being killed).
--- - "spent": the handle's wait limit has elapsed.
--- - "cancelled": the task was cancelled during a pause.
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

--- Parks the task for one interval of `pause` so other tasks can run, and returns the next [`Turn`].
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

--- Retries `again` until it stops parking or `statement`'s wait limit ([`Handle.busy_timeout`]) expires. Between
--- retries, the task parks so other tasks can run. If the wait expires, returns `first`. The boolean passed to
--- `again` tells the core whether to block the thread itself.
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
--- core waits, holding the thread. `key` encrypts the copy of a `VACUUM INTO`, and "" gives it checksums.
local function stepped(statement: raw_sqlite.Statement, key?: string): string | raw_sqlite.ExecResult
  local state = statement:step_result(false, key)
  if state is string or state.parked ~= true then return state end
  local after, _ = waited(statement, state, function(blocks: boolean): string | raw_sqlite.ExecResult, Row?
    return statement:step_result(blocks, key), nil
  end)
  return after
end

--- Steps `statement` once, waiting at a lock as [`stepped`] does. Returns the current row, nil and nil when done, or
--- nil and a failure if the step fails.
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

--- Reads all rows of `statement` (which has not yet yielded any) in one core call, waiting at a lock as [`stepped`]
--- does. Returns the rows, or nil and a failure if a step fails.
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

--- SQLite result codes returned directly by this module: a library routine used against its contract, and an
--- out-of-range parameter position.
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

--- The SQL statement for each [`Begin`] mode.
local BEGINS <const>: {Begin: string} = {
  deferred = "BEGIN DEFERRED", immediate = "BEGIN IMMEDIATE", exclusive = "BEGIN EXCLUSIVE",
}

--- Controls how hard SQLite works to keep a commit through a power loss (`PRAGMA synchronous`):
---
--- - "extra" (default): keeps every commit.
--- - "full": keeps every commit in write-ahead mode. Without write-ahead mode, a power loss can undo the last commit.
--- - "normal": in write-ahead mode, syncs only at a checkpoint, so a commit costs a tenth. A power loss can undo
---   recent commits but never corrupts the file.
--- - "off": never syncs. A power loss can corrupt the file.
---
--- A database added by `ATTACH` uses "full", whatever its pragma says, until `PRAGMA name.synchronous = EXTRA` sets
--- it. On macOS, a sync ends at the drive, which may lose data still in its own cache. `PRAGMA fullfsync = ON`
--- empties that cache too.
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
  --- Gives the copy of a plain database a checksum for each page: see [`Sqlite.open`]. The copy of one that has them has
  --- them too. Does nothing for an encrypted database, which needs none.
  checksums?: boolean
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

--- Returns `path` from the root. A current directory that another program serves is asked for here, where the task can wait.
--- SQLite's call cannot, and fails while another task sends to that program.
local function from_root(path: string): string
  if path == "" or path:sub(1, 1) == "/" then return path end
  local here, _, _ = sys.getcwd()
  if here == nil then return path end
  return (if here == "/" then "" else here end) .. "/" .. path
end

--- Number of temporary names [`Handle.snapshot`] has tried in this process, included in the next name.
local snapshots = 0

--- One step of [`Handle.migrate`]: SQL that [`Handle.exec`] runs, or work
--- on the handle that returns as [`Handle.transact`]'s work does.
local type Migration = string | function(Handle): (true) | (nil, Failure)

--- How [`Handle.migrate`] brings a database up to date.
local record MigrateOptions
  --- SQL that creates a new database directly at the latest step's version instead of running every step. It runs
  --- only on a database at version 0 with no schema yet. [`Sqlite.check_fresh`] checks that it matches the schema the
  --- steps produce.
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

--- Running statements keyed by statement. Weak keys remove an entry if its caller raises.
local running: mut {raw_sqlite.Statement: Running} = setmetatable({}, { __mode = "k" })

--- The statements of the databases that are not measured ([`Measured.silent`]).
local silent: mut {raw_sqlite.Statement: boolean} = setmetatable({}, { __mode = "k" })

--- Notes that `statement` begins to run.
local function begins(statement: raw_sqlite.Statement, sql: string)
  if silent[statement] ~= nil then return end
  local now, _ = sys.clock_gettime(sys.CLOCK_MONOTONIC)
  if now ~= nil then running[statement] = { sql = sql, began = now } end
end

--- Reports that `statement` has run when measurement is active.
local function has_run(statement: raw_sqlite.Statement, bad: boolean)
  local tell, one = Measured.tell, running[statement]
  if tell == nil or one == nil then return end
  running[statement] = nil
  tell("sql", one.sql, one.began, bad)
end

--- Tracks whether a [`Statement`] is open. A query on it rewinds the statement when the query ends, unless the
--- statement was closed first.
local record Kept
  --- Whether the statement is closed.
  mut closed: boolean
  --- Whether a query on it is still reading its rows.
  mut busy: boolean
end

--- Ends `query`'s statement at most once. A statement held by a [`Statement`] is rewound for its next run unless the
--- [`Statement`] is closed. Any other statement goes back to the handle's kept statements
--- ([`raw_sqlite.Statement.release`]).
local function finish(query: Query)
  if not query.open then return end
  query.open = false
  local kept = query.kept
  if kept ~= nil then kept.busy = false end
  if kept ~= nil and kept.closed then return end
  local statement = query.statement
  -- Ended early on a row. In autocommit, a write (`INSERT ... RETURNING`) commits at this reset, so a commit failure
  -- (such as a deferred foreign key or a full disk) fails the query.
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
  --- Internal: the [`Statement`] that holds the statement, if any, so the end of the rows rewinds it instead of
  --- releasing it. No caller reads or writes it.
  kept?: Kept
  --- Internal: whether the last row has been read. No caller reads or
  --- writes it.
  mut ended: boolean
  --- Internal: why stepping failed, nil until it does. No caller reads or
  --- writes it; [`Query.failure`] returns it.
  mut failed?: Failure

  --- Returns the next row, `false` after the last row, or nil and a failure when stepping fails. After a failure,
  --- every later call returns the same failure.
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

  --- Returns an iterator for a `for` loop over the remaining rows. It stops after the last row or on a failure, which
  --- `failure` then returns.
  function each(self): function(): Row?
    return function(): Row?
      local row, _ = self:next()
      if row == false then return nil end
      return row
    end
  end

  --- Returns the failure that ended the query early, or nil if none occurred. After an `each` loop finishes, nil
  --- means every row was read. A `break` or `close` inside the loop ends the loop early without a failure of its own.
  --- Closing a writing statement early can still fail on commit, and `failure` returns that failure.
  function failure(self): Failure?
    return self.failed
  end

  --- Releases the statement back to the handle so the handle can close. Reading the last row, a failure, or a
  --- `<close>` variable also closes the query, and any read afterward fails. Returns `true`, or nil and the query's
  --- failure ([`Query.failure`]). In autocommit, closing a write that returns rows (`INSERT ... RETURNING`) before
  --- its last row commits the write here and can fail. Closing again returns the same result. A `<close>` variable
  --- discards that result, so close such a write by hand.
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

--- Formats the reason [`raw_sqlite.Statement.bind_all`] refused a value at `at`. Position 0 refers to the parameter
--- list as a whole, such as a key past the last parameter or a non-positional key. With a SQLite code the caller
--- wraps it in a Failure; without one, the public method raises it.
local function bind_refusal(at: integer, why: string?): string
  if at == 0 then return "sqlite: " .. tostring(why) end
  return "sqlite: parameter " .. tostring(at) .. tostring(why)
end

--- Prepares `sql` on `handle` with `values` bound, returning the statement or nil and a failure. Releases the
--- statement if binding fails. A kept statement whose table is gone fails with "no such table" when stepped, after
--- binding, not when prepared.
local function prepared(handle: raw_sqlite.Handle, sql: string,
                        given?: {raw_sqlite.Param}, unbound?: boolean,
                        cached?: boolean): (raw_sqlite.Statement) | (nil, Failure)
  -- When `cached` is true, reuse a statement the handle kept from an earlier `release` of the same SQL to skip
  -- SQLite's prepare.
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
  if Measured.silent[handle] ~= nil then silent[statement] = true end
  if unbound == true then return statement end
  if Measured.tell ~= nil then begins(statement, sql) end
  local at, why, code = statement:bind_all(given or NO_VALUES)
  if at == nil then return statement end
  statement:release()
  local said = bind_refusal(at, why)
  if code is integer then return nil, Failure.coded(said, code) end
  error(said, 3)
end

--- Runs `sql` once on `handle` using its kept statements, for a single statement that binds nothing and yields no
--- rows. Returns nil on success, or the failure.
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

--- Binds `values` to `statement` (held by a [`Statement`]), returning nil if every value binds or a failure
--- otherwise. A refusal rewinds `statement` and clears its bindings. An invalid parameter value raises at the caller
--- of the method that calls this.
local function bound_to(statement: raw_sqlite.Statement, sql: string, values?: {raw_sqlite.Param}): Failure?
  if Measured.tell ~= nil then begins(statement, sql) end
  local at, why, code = statement:bind_all(values or NO_VALUES)
  if at == nil then return nil end
  local _ = statement:reset_result()
  local said = bind_refusal(at, why)
  if code is integer then return Failure.coded(said, code) end
  error(said, 3)
end

--- Returns a failure if a query on `kept`'s statement is still reading, or nil if the statement can run. Running it
--- now would rebind or step the rows under the open query.
local function held_by_query(kept: Kept): Failure?
  if kept.busy then
    return Failure.coded("sqlite: the statement's query is still open: read it to its end or close it first",
      MISUSE)
  end
  return nil
end

--- Rewinds `statement` and clears its bindings after a run that stopped on `row`. Returns the failure if the run
--- stopped early and failed to commit in autocommit mode, or nil otherwise.
local function rewound(statement: raw_sqlite.Statement, row: boolean): Failure?
  local reset = statement:reset_result()
  if row and reset is raw_sqlite.ExecResult then return failed(reset) end
  return nil
end

--- A statement compiled once and run many times with new values, returned by [`Handle.prepare`]. Use it in a loop
--- that runs the same SQL often enough that preparing it each time matters. Each call binds every parameter from
--- `values` (see [`Handle.run`]) and leaves the statement rewound with no bindings. Close it when done, or hold it in
--- a `<close>` variable. The handle cannot close while a statement is open.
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

  --- Runs the statement as [`Handle.run`] does. Returns `true`, or nil and a failure.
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

  --- Returns every row the statement yields, as [`Handle.rows`] does, or `nil` and a failure.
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

  --- Returns the first row the statement yields, as [`Handle.one`] does. Returns `nil` alone if there are no rows, or
  --- `nil` and a failure.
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

  --- Returns a query that reads the statement's rows one at a time, as [`Handle.query`] does. While the query is
  --- open, another call on the statement fails with [`Sqlite.MISUSE`]. Closing the statement first ends the query,
  --- and the query's next read fails.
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

  --- Returns how many values a run takes: the highest parameter index, including gaps left by `?NNN`.
  function parameters(self): integer
    return self.statement:parameters()
  end

  --- Returns the name of each column in order: its `AS` alias, or the default name SQLite assigns without one. Known
  --- before any row is read.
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

--- An open database, returned by [`Sqlite.open`] and [`Sqlite.memory`]. Every method that can fail returns nil and a
--- [`Failure`] carrying SQLite's `code` and `extended_code`. The failure kind is "cancelled" when the handle's guard
--- stops a wait or call, and "timeout" when a call passes [`Handle.time_limit`]. A call on a closed handle raises.
--- Hold the handle in a `<close>` variable to close it when leaving a block.
local class Handle
  --- Internal: the connection the core holds. No caller reads or
  --- writes it.
  connection: raw_sqlite.Handle
  --- The path of the file from the root, as [`Sqlite.open`] was given it, or "" if the database is in memory or the handle is
  --- borrowed.
  path: string

  --- Runs every statement in `sql` without parameter binding and discards any rows. Use it for schema DDL, PRAGMAs,
  --- or multiple `;`-separated statements; [`Handle.run`], [`Handle.rows`], and the other query methods each prepare
  --- only one statement. No statement is retried, so an earlier statement may already have changed the database when
  --- a later one fails. If `sql` contains a NUL, returns nil and a [`Sqlite.MISUSE`] failure.
  function exec(self, sql: string): (true) | (nil, Failure)
    local tell = if Measured.silent[self.connection] == nil then Measured.tell else nil end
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

  --- Runs a statement that yields no rows. Returns `true`, or nil and a failure.
  ---
  --- `values` is a dense list of [`Sqlite.Param`] indexed by SQLite's parameter index through its highest index:
  --- `{ 1, "a" }` for `?1` and `?2`. Repeated named parameters share an index, and a gap in `?NNN` numbers still
  --- needs an entry (use [`Sqlite.NULL`]). A missing entry or an index past the last parameter returns nil and a
  --- [`Sqlite.RANGE`] failure. An unsupported parameter value (such as a function or a malformed [`Sqlite.Value`]) or
  --- a key that is not a position from 1 raises after releasing the statement.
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

  --- Returns the first row a query yields, as [`Handle.rows`] reads it. Returns `nil` alone when there are no rows,
  --- or `nil` and a failure; calling `assert` on a query with no rows fails with no message. The query stops at the
  --- first row, so later rows are never read. A write with `RETURNING` makes all its changes and returns its first
  --- row, or returns a failure if the commit fails (such as a deferred foreign key). `values` follows
  --- [`Handle.run`]'s contract.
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

  --- Returns every row a query yields, each as a [`Sqlite.Row`] that keeps its columns' SQLite types, or `nil` and a
  --- failure. `values` follows [`Handle.run`]'s contract.
  function rows(self, sql: string, values?: {raw_sqlite.Param}): ({Row}) | (nil, Failure)
    local statement, trouble = prepared(self.connection, sql, values, false, true)
    if statement == nil then return nil, trouble end
    local out, failure = all_rows(statement)
    if Measured.tell ~= nil then has_run(statement, out == nil) end
    statement:release()
    if out == nil then return nil, failure end
    return out
  end

  --- Internal: for each row of a query, writes the bytes of the second column to the file `fd`, at the offset that the
  --- first column gives. No string is made of the bytes, so this is several times faster than reading the rows and
  --- writing them. Returns true, or nil and a Failure, of kind "system" if a write fails.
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

  --- Returns the list of values produced by calling `project` on each row in turn, or `nil` and a failure. `project`
  --- reads the row's columns (`r:text(1)`) and returns one non-nil value to build a record per row; returning nil
  --- raises. If `project` raises, such as when a column has an unexpected type, nothing is left open and the error
  --- reaches the caller. `values` follows [`Handle.run`]'s contract, and is nil when the query takes no parameters.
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

  --- Returns a query whose rows are read one at a time, like `rows` but without holding all rows in memory. Returns
  --- nil and a failure if the statement fails to prepare or bind (`values` follows [`Handle.run`]'s contract). If the
  --- handle kept a statement from an earlier run of the same SQL, this reuses it, so a table dropped since fails on
  --- the first read rather than here. The statement stays open, and the handle cannot close, until the last row is
  --- read, a step fails, or the query is closed. Hold the query in a `<close>` variable so it also closes on a
  --- `break` or an error.
  ---
  --- An open query holds SQLite's read lock on a file database between reads, so a writer on another connection waits
  --- for it (in rollback mode, up to the busy timeout, then fails). Read the query out promptly. Writing on the same
  --- connection to a table the query is reading may cause the query to read the new rows back, and an insert into a
  --- table that the query scans whole can loop without end; collect what to write first. The statement runs at the
  --- first read, not here. Use [`Handle.run`] for a statement that yields no rows.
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

  --- Brings the database's schema up to date. Each `steps[k]` turns version `k - 1` into version `k`, either as SQL
  --- that [`Handle.exec`] runs (any number of statements) or as a function on the handle. The version is the
  --- database's `PRAGMA user_version`. If the database is already at `#steps`, this returns `#steps` at once without
  --- taking a lock. Otherwise, the remaining steps run in order inside one [`Handle.transact`] transaction, which
  --- then sets `PRAGMA user_version` to `#steps`. Two processes that open the database at once take turns, and the
  --- second finds the first's work done. Returns that version, or `nil` and a failure with nothing changed, for:
  ---
  --- - a step that fails, named by its number with the step's code. A step that raises also rolls back and raises its
  ---   error again;
  --- - a version past `#steps` (a newer program's database) or below 0;
  --- - version 0 on a database that already holds a schema (a table, index, view or trigger), such as another
  ---   program's database or one made before it used `migrate`. Set its `user_version` once to the step it is at to
  ---   adopt it;
  --- - an empty database, or one at an earlier step, on a read-only handle. No step and no `fresh` runs on a
  ---   read-only handle, so a program that only reads can call `migrate` to check that the database is at the version
  ---   it knows. A writable handle held to queries ([`Handle.reads_only`]) fails with [`Sqlite.AUTH`] instead.
  ---
  --- A refusal of the database has no `code`. Add new steps only at the end. A step that has already run on a
  --- database never runs on it again, so editing an earlier step changes nothing there.
  ---
  --- Each step runs inside the transaction, so it must not run `BEGIN`, `COMMIT` or `ROLLBACK`. A step that ends the
  --- transaction fails and is named by its number. Any `PRAGMA user_version` a step sets is overwritten. Statements
  --- that SQLite refuses or ignores inside a transaction (`VACUUM`, `PRAGMA foreign_keys`) cannot be steps. Turn
  --- `foreign_keys` off around the call to rebuild a table.
  ---
  --- `opts.fresh` is SQL that builds a new database at `#steps` at once. On a database at version 0 with no schema,
  --- it runs instead of every step in the same transaction, which then sets the version to `#steps`. It never runs on
  --- a database with a version or a schema. Test it against the steps with [`Sqlite.check_fresh`] so the two do not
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
      -- Outside a transaction, another handle's migrate can commit its schema and version between the two reads.
      -- Reading 0 again after seeing the schema confirms the version is truly 0.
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

  --- Runs `work` inside a transaction and commits when `work` returns `true`. If `work` returns nil and a
  --- [`Failure`], or if the commit fails, the transaction rolls back and `transact` returns nil and that failure (or
  --- a failure noting that `work` gave no reason). If `work` raises, the transaction rolls back and the same error is
  --- raised again.
  ---
  --- On a writable handle, the transaction begins `IMMEDIATE` and takes the write lock at once, waiting as
  --- [`Handle.busy_timeout`] sets. That keeps work that reads and then writes from failing part way with
  --- [`Sqlite.BUSY`] when another connection writes in between. In write-ahead mode, a deferred transaction can fail
  --- that way without waiting. On a read-only handle, the transaction begins `DEFERRED` and takes a read snapshot at
  --- its first read. Pass `begin` ("deferred", "immediate" or "exclusive"; any other value raises) to choose another
  --- mode. Work that only reads on a writable handle can pass "deferred" so it does not wait behind a writer. A
  --- handle held to queries ([`Handle.reads_only`]) refuses every transaction.
  ---
  --- If a transaction is already open on the handle, inside another `transact` or after a `BEGIN`, the call nests in
  --- a `SAVEPOINT`. A failure rolls back only the savepoint, and a success commits with the outer transaction. This
  --- lets a function with its own transaction run inside a caller's transaction. A nested call ignores `begin`
  --- because the outer transaction already holds its locks.
  ---
  --- Work must not end its transaction with `COMMIT` or `ROLLBACK`. If it does, `transact` returns nil and a failure.
  --- Some failures end the transaction too (`INSERT OR ROLLBACK`, a trigger's `RAISE(ROLLBACK)`, a full disk). If
  --- either ends the outer transaction during a nested call, the nested call raises. This stops the caller before
  --- later writes commit on their own.
  ---
  --- `DETACH` of an attached database fails with "database X is locked" while a transaction that read that database
  --- is open. `ATTACH` it, `transact`, and `DETACH` once the transaction has committed.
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
    -- Some failures roll back the whole transaction (`INSERT OR ROLLBACK`, a trigger's RAISE(ROLLBACK), a full disk),
    -- and work can also end it with COMMIT or ROLLBACK. In a nested call, that ends the caller's transaction, so
    -- later writes would commit at once. Raise so the caller's work stops.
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

  --- Compiles `sql`, which must hold exactly one statement, for a loop that runs it many times with new values.
  --- Returns a [`Sqlite.Statement`], or nil and a failure. [`Handle.run`] and the other query methods cache
  --- statements for recent SQL too; a [`Statement`] skips even looking it up again.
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

  --- Switches the main database to write-ahead mode (`PRAGMA journal_mode = WAL`), so readers can read beside a
  --- writer. The switch needs exclusive access to the file for a moment, and SQLite can refuse it as busy without
  --- waiting. This call retries a busy refusal until [`Handle.busy_timeout`] passes or a signal caught by the
  --- innermost guard stops it (a failure of kind "cancelled"). A memory or temporary database ([`Sqlite.memory()`], a
  --- path of `""`) has no file to keep a log beside, keeps its current journal mode, and returns true. Returns nil
  --- and a failure if the switch fails. A read-only handle whose file is not in WAL mode returns SQLite's
  --- `SQLITE_READONLY` (8), and an immutable database reports that the mode stayed unchanged. A borrowed handle
  --- raises.
  ---
  --- All handles to the file share its memory-mapped `-shm` file. Any program that can write to that file can crash
  --- this process with SIGBUS by shrinking it. Keep a WAL database where only programs you trust can write.
  ---
  ---     local db = assert(Sqlite.open(path, { writable = true }))
  ---     assert(db:wal())
  function wal(self): (true) | (nil, Failure)
    local outcome = self.connection:wal_result()
    if outcome.code ~= OK then return nil, failed(outcome) end
    if outcome.mode ~= "wal" and not outcome.temporary then
      return nil, Failure.coded("sqlite: the journal mode stayed " .. outcome.mode ..
          ", not wal (in a web page or an app, only a database opened with `exclusive` can have it)", ERROR)
    end
    return true
  end

  --- Empties the main database in place, removing every table, index and row while keeping the file as an empty
  --- database. It does not read the pages it drops, so it can empty a file with damaged pages ([`Sqlite.CORRUPT`]),
  --- which `DROP TABLE` cannot. A file whose header is not a valid database header can still fail ([`Sqlite.open`]
  --- refuses most). It uses SQLite's own locks and waits as [`Handle.busy_timeout`] sets, so erasing a file that
  --- another connection has open is safe, unlike removing the file. This cannot be undone. Returns nil and a failure
  --- in a transaction, on a read-only handle, or if the wait times out. A borrowed handle raises.
  ---
  ---     local db = assert(Sqlite.open(path, { writable = true, create = false }))
  ---     assert(db:erase())
  function erase(self): (true) | (nil, Failure)
    local outcome = self.connection:erase_result()
    if outcome.code ~= OK then return nil, failed(outcome) end
    return true
  end

  --- Waits up to `timeout_ns` at locks, rounded up to milliseconds, while checking the innermost guard's unread
  --- signal without taking it. A signal stops the wait, and the call returns a failure of kind "cancelled" with
  --- SQLite's code, usually [`Sqlite.BUSY`] (with no rollback implied). Each call shares one budget across its
  --- locking events, starting at the first contention. Zero never sleeps. A negative or noninteger duration raises,
  --- as does a borrowed handle. Without a guard, only the time limit applies. A handle defaults to a one-minute wait
  --- until this sets another limit. `PRAGMA busy_timeout` reads zero for this handler. Writing that pragma replaces
  --- this handler, and calling this method again reinstalls it. SQLite can still refuse a lock without calling any
  --- busy handler.
  ---
  --- In a task of [`Poll.run`], a query, a run, a prepare, and the begin and commit of [`Handle.transact`] park the
  --- task when they meet a lock so other tasks can run, up to this limit. A task cancelled during the wait fails with
  --- kind "cancelled". While one task waits, another task's run or query on the same handle waits behind it, and
  --- `db:exec` fails with [`Sqlite.BUSY`] at once. These operations hold the thread while waiting, as outside a task:
  ---
  --- - a step after a query's first row;
  --- - a PRAGMA (a checkpoint yields its busy row when the wait is declined);
  --- - `db:exec`;
  --- - a commit at the reset of a statement stopped on a row;
  --- - [`Handle.wal`];
  --- - a borrowed handle.
  ---
  --- A write in rollback mode that parks gives up its claim on the lock between tries, so steady readers can outlast
  --- its wait. In WAL mode ([`Handle.wal`]), readers take no such lock.
  function busy_timeout(self, timeout_ns: integer)
    self.connection:busy_timeout(timeout_ns)
  end

  --- Stops each later call that runs past `limit_ns` from its start. The limit is checked every 1000 SQLite steps,
  --- within a long step of a `csv` table, and within functions known to take much longer than reading their arguments
  --- (`LIKE`, `GLOB`, `REGEXP`, `instr`, `replace`, `trim`, `unhex`, `json_patch`, `decimal_mul`, `decimal_pow2`, and
  --- FTS5's `highlight` and `snippet`). Any other function runs to its end. A timed-out call returns a failure of
  --- kind "timeout" with code [`Sqlite.INTERRUPT`]. `rows`, on the handle or a [`Statement`], reads all its rows
  --- under one limit. [`Handle.map`] and a query apply a limit to each row. While a limit is set, a signal caught by
  --- the innermost guard also stops a call, with kind "cancelled". An interrupted write rolls back its transaction,
  --- while a read leaves it open. Nil removes the limit, and a signal still stops a call. A negative duration or a
  --- borrowed handle raises.
  function time_limit(self, limit_ns: integer?)
    self.connection:time_limit(limit_ns)
  end

  --- Restricts the handle to queries permanently, for SQL written by someone else, such as a person at a prompt or a
  --- model. Preparation refuses every statement except `SELECT` (including the functions it calls and
  --- `WITH RECURSIVE`) and read-only PRAGMAs. Allowed PRAGMAs are the lists of tables, columns, indexes and foreign
  --- keys, `integrity_check`, `quick_check`, and setting reads without a value (`PRAGMA user_version`, not
  --- `PRAGMA user_version = 2`). `VACUUM` and `VACUUM INTO` are also refused.
  ---
  --- It also sets `PRAGMA query_only`, so no statement can write to a database, and prevents attaching databases.
  --- Raising the `"attached"` limit afterward raises. No SQL statement creates or writes a file, though SQLite itself
  --- may. Opening a database in write-ahead mode creates missing `-wal` and `-shm` files beside it (`immutable` opens
  --- none). A refusal returns [`Sqlite.AUTH`] and says what was refused.
  ---
  --- Returns true, or nil and a failure. Calling it again does nothing. A borrowed handle, such as the store's,
  --- raises because the store already restricts its handle to queries. [`Sqlite.open`] with `reads_only` applies this
  --- on open.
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

  --- Writes a consistent copy of the main database to `path` as of one moment, while other connections keep writing.
  --- It runs `VACUUM INTO` a new file beside `path` and then moves it into place, so `path` is never partial. The
  --- copy is compact, includes commits made before it began and none after, and has no `-wal` file.
  ---
  --- The new file is created empty with an exclusive create. It is given `opts.mode` (0x180, 0600, by default,
  --- because the copy holds the database's data) through its descriptor before any byte is written, and is synced
  --- before the move. The directory is not synced. If `path` already exists, the copy fails with EEXIST
  --- (`why.errno == sys.EEXIST`) unless `opts.replace` is true, which renames onto it. Without `replace`, the move
  --- uses [`sys.rename_new`], so a file created at `path` in the meantime is never replaced. Returns true, or nil and
  --- a failure naming `path`, with the new file removed. A crash partway through can leave the temporary file beside
  --- `path` as `<path>.snapshot.*`.
  ---
  --- Works on a read-only or writable handle. A handle restricted to queries ([`Handle.reads_only`]) or inside a
  --- transaction refuses it. Raises if `opts.mode` is not an integer from 0 to 0x1ff with the owner's read and write
  --- bits (0x180).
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
    elseif opts ~= nil and opts.checksums == true then
      key = ""
    end
    if key ~= nil then
      local size, size_why = self:one("PRAGMA main.page_size")
      if size == nil then return nil, size_why! end
      if size:integer(1) ~= SEALED_PAGE then
        return nil, Failure.new(("sqlite: snapshot: a database that is encrypted or has checksums has pages of %d bytes, and this one's have %d")
            :format(SEALED_PAGE, size:integer(1)), path)
      end
    end
    -- SQLite treats a name starting with `file:` as a URI on a handle opened with URIs (such as `immutable`).
    -- Prefixing `./` keeps it a file path.
    local named = from_root(if path:sub(1, 5) == "file:" then "./" .. path else path end)
    local temporary = ""
    local fd: integer? = nil
    local errno = 0
    -- Skips any name left behind by a crash or another process with this pid.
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

  --- Closes the connection. Returns true, or nil and a failure with [`Sqlite.BUSY`] if a statement or query is still
  --- open. Closing an already closed connection does nothing. A borrowed handle, such as the store's, only lets go of
  --- it.
  function close(self): (true) | (nil, Failure)
    local closed, why = self.connection:close()
    if not closed then return nil, Failure.coded("sqlite: " .. why, BUSY) end
    return true
  end

  --- Returns the number of rows changed by the most recent INSERT, UPDATE or DELETE on this connection, not on the
  --- whole database or another connection.
  function changes(self): integer
    return self.connection:changes()
  end

  --- Returns the rowid SQLite assigned to the most recent successful INSERT on this connection. Returns 0 before any
  --- INSERT runs, and a `WITHOUT ROWID` table never changes it.
  function last_insert_rowid(self): integer
    return self.connection:last_insert_rowid()
  end

  --- Sets one of the connection's limits and returns its previous value. `name` is SQLite's `SQLITE_LIMIT_*` without
  --- the prefix, in lower case: `"attached"`, `"sql_length"`, `"length"`, `"column"`, `"expr_depth"`,
  --- `"compound_select"`, `"vdbe_op"`, `"function_arg"`, `"like_pattern_length"`, `"variable_number"`,
  --- `"trigger_depth"`, `"worker_threads"`, `"parser_depth"`, `"schema"`, `"trigger_steps"` or `"ctes"`. A negative
  --- `value` leaves the limit unchanged and returns the current value. An unknown `name` or a `value` above the
  --- library's ceiling raises, naming the ceiling. A borrowed handle's limits can only be read. A `value` of 0 or
  --- more raises.
  ---
  --- `"attached"` starts at 10 and may be raised to 125. At 0, the handle's SQL opens no file, neither by `ATTACH`
  --- nor as a `csv` table. parser_depth, schema, trigger_steps and ctes start at their ceilings.
  ---
  --- - `"ctes"` (50000) roughly bounds the cursors a statement creates as each common table expression is expanded,
  ---   so a limit refuses a statement of that many CTEs or fewer. It keeps SQL a caller did not write from nesting
  ---   CTE joins into exponentially many cursors. 0 turns it off, which a handle restricted to queries
  ---   ([`Handle.reads_only`]) refuses.
  --- - `"schema"` bounds the objects (tables, indexes, triggers, views, sqlite_schema itself) of each database (main,
  ---   temp and attached) as its schema is read. A lower value makes a file with more objects unreadable, and 0 reads
  ---   none.
  --- - `"trigger_steps"` bounds the statements of one trigger, including those a schema already holds.
  --- - `"parser_depth"` acts as 50 below 50, though it reads back as set.
  function limit(self, name: string, value: integer): integer
    return self.connection:limit(name, value)
  end

  function __close(self)
    local _, _ = self:close()
  end
end

--- A handle that holds `connection`.
local function handle_of(connection: raw_sqlite.Handle, path?: string): Handle
  return { connection = connection, path = path or "" }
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

--- Normalizes `declared` so equivalent types match: upper case, one space between words, and no space next to a
--- parenthesis or comma.
local function type_spelled(declared: string): string
  local known = spelled_types[declared]
  if known ~= nil then return known end
  local spaced = (declared:upper():gsub("%s+", " "))
  local spelled = (spaced:gsub(" ?([(),]) ?", "%1"):match("^ ?(.-) ?$")) or ""
  spelled_types[declared] = spelled
  return spelled
end

--- Returns the user tables of `handle`'s main database and their columns in one statement: the sorted table names,
--- and a map from each lower-cased table name (SQLite names are case-insensitive) to its columns in order. With
--- `only`, reads only those tables, so an unreadable table (such as a virtual table whose module is missing) fails
--- only if it is in `only`.
local function tables_of(handle: Handle, only?: {string}): ({string}, {string: {Column}}) | (nil, Failure)
  local sql = 'SELECT m.name, p.name, p.type, p."notnull", p.pk, p.hidden ' ..
    "FROM main.sqlite_schema AS m, pragma_table_xinfo(m.name, 'main') AS p " ..
    "WHERE m.type = 'table' AND m.name NOT LIKE 'sqlite\\_%' ESCAPE '\\' "
  local values: {raw_sqlite.Param} = {}
  if only ~= nil then
    -- Encoded as a JSON array of strings: an SQL name holds no control characters, so only `"` and `\` need escaping.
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

--- Formats `columns` as shown in an open failure: `(id INTEGER PRIMARY KEY 1, body TEXT NOT NULL)`.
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

--- Runs `schema`'s DDL in a memory database and returns the handle. Raises with the reason if SQLite refuses it.
local function run_ddl(schema: Schema): Handle
  local opened = sqlite.open_result(":memory:", true, nil, nil, true)
  if opened.code ~= OK then error("sqlite: schema: " .. tostring(failed(opened)), 0) end
  local handle = handle_of(opened.handle)
  -- Prevent writing outside this memory database or reading any file: `ATTACH` and `csv` table files both fail.
  local _ = handle:limit("attached", 0)
  local ran, why = handle:exec(schema.ddl)
  if not ran then
    local _, _ = handle:close()
    error("sqlite: schema: the DDL fails: " .. tostring(why), 0)
  end
  return handle
end

--- Returns the tables `schema`'s DDL creates, caching the result after running the DDL in a memory database. Raises
--- with the reason if SQLite refuses it or it creates no table.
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
  --- A handle held to queries refused the statement ([`Handle.reads_only`]).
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
  --- An `extended_code`: a foreign key names a missing row, or a referenced row cannot be removed.
  CONSTRAINT_FOREIGNKEY: integer
  --- An `extended_code`: a `NOT NULL` column was given NULL.
  CONSTRAINT_NOTNULL: integer
  --- An `extended_code`: a row already has this primary key. A duplicate row fails with this code or
  --- [`Sqlite.CONSTRAINT_UNIQUE`], so check for both.
  CONSTRAINT_PRIMARYKEY: integer
  --- An `extended_code`: a row already has the values of a `UNIQUE` column or index. A duplicate row fails with this
  --- code or [`Sqlite.CONSTRAINT_PRIMARYKEY`], so check for both.
  CONSTRAINT_UNIQUE: integer

  --- One parameter value in a statement's `values` list. An integer, a float or a string binds as itself, with a
  --- string bound as text. A boolean binds as 1 or 0. A [`Sqlite.Value`] sets the SQLite type explicitly:
  --- [`Sqlite.blob`] for bytes, [`Sqlite.NULL`] for SQL NULL, and the lists that `carray(?N)` reads. A `nil` in the
  --- list leaves its position unbound and fails with [`Sqlite.RANGE`]. Use [`Sqlite.NULL`] instead.
  type Param = raw_sqlite.Param

  --- One tagged parameter value. Its field sets the SQLite type, so bytes bind as a blob instead of text. Set at most
  --- one field; an empty table binds SQL NULL. Any other shape, or a table with a metatable other than
  --- [`Sqlite.NULL`], raises when bound. A list in `integers`, `numbers`, `texts` or `blobs` binds as an array that
  --- only `carray(?N)` reads as a table of its elements, such as `x IN carray(?1)`. Used as a value, compared, stored
  --- or returned, that array is NULL.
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
    --- Opens a database read-only when nothing will change it while open: see [`Sqlite.open`]. Giving it with
    --- `writable` raises.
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
    --- Keeps the database for this handle alone: once the handle has read it, no other connection can write it, and
    --- once it has written, or at once if it is in write-ahead mode, none can read it either, until this handle is
    --- closed. Its
    --- write-ahead log then needs no `-shm` file, so this is the only way to have one in a web page or in an app of
    --- cosmic, where programs share no memory. There, a database in write-ahead mode opens only so. Giving it without
    --- `writable` raises.
    exclusive?: boolean
    --- Sets `PRAGMA synchronous` as it opens: see [`Sqlite.Synchronous`].
    --- "extra" when nil, which keeps every commit.
    synchronous?: Synchronous
    --- The tables the database holds: see [`Sqlite.schema`]. A new file
    --- opened `writable` gets them; any other open fails when the file
    --- does not hold them, column for column.
    schema?: Schema
    --- Gives a new database a checksum for each page, so that a read of bytes that the disk changed fails: see
    --- [`Sqlite.open`]. One that exists opens as it was made. Does nothing with a `key`, as an encrypted database needs
    --- none. Raises for a temporary database.
    checksums?: boolean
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

--- Sets the permission bits of the resolved path `side` to `mode`, without opening it ([`file_mode`] says why) and
--- without following a symlink at its name. Returns true, or false and the errno.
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

--- Sets the permission bits of the database file at `path` to `mode` before SQLite opens it.
---
--- When `create` is true and `path` is missing, creates an empty file exclusively (following no symlink) and sets
--- `mode` through its descriptor so the umask clears no bit. Until then the file has `mode` less the umask, never
--- more. An existing regular file is set to `mode` by name, following symlinks as the open does, unless it already
--- has those bits. Any `-wal`, `-shm` or `-journal` file beside the resolved file (where SQLite keeps them, and which
--- may outlive the database file) is then set to `mode` by name without following symlinks. If such a side file is a
--- symlink or not a regular file, the call fails.
---
--- No existing file is opened here, even to read. SQLite uses fcntl locks, and closing any descriptor for a file
--- drops every lock this process holds on it, including those of other connections to the same database.
---
--- When `create` is true, a symlink to a missing file fails because SQLite would create its target with the umask's
--- bits. Anything else that is missing or not a regular file is left for the open to refuse with SQLite's code.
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

--- Returns extra detail when SQLite refuses an open with CANTOPEN, which SQLite returns for every cause: why no file
--- exists at `path`, and what would create one. Returns "" when a file exists.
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

--- Opens the database file at `path`. The handle is read-only unless `opts.writable` is true, which creates a missing
--- file unless `opts.create` is false. Returns the handle, or `nil` and a [`Failure`] naming `path` with SQLite's
--- `code` and `extended_code`. A file that does not begin like a database fails with [`Sqlite.NOTADB`]. An empty file
--- is an empty database. Without an option that runs a statement (`wal`, `synchronous`, `schema`), the open reads no
--- further. In that case, the first statement is what fails on a file damaged further on, a file locked by a writer
--- before its first page is written, or a directory opened read-only. A non-table `opts` raises. SQLite's special
--- empty and `:memory:` paths still open temporary databases, even with `create = false`.
---
--- `opts.immutable` opens a database read-only with no locks, assuming nothing will change it while open. No `-wal`,
--- `-shm` or journal file is created beside it, and a running statement does not block writers. A `-wal` file is
--- never read, so commits still in it do not show. Do not use `immutable` on a database that is being written. Giving
--- `immutable` with `writable` raises.
---
--- A call waits up to a minute at another connection's lock, and a signal caught by the innermost guard stops the
--- wait. `opts.busy_timeout_ns` sets another wait in nanoseconds ([`Handle.busy_timeout`]). `opts.wal` switches a
--- writable database to write-ahead mode ([`Handle.wal`]), and `opts.synchronous` sets how hard a commit is kept
--- through a power loss. Every commit is kept by default. A cache in write-ahead mode, which may lose its last
--- commits, opens as
---
---     local db = assert(Sqlite.open(path, { writable = true, wal = true, synchronous = "normal" }))
---
--- Every handle starts in SQLite's defensive mode, so SQL cannot corrupt the file on purpose. A write to
--- `sqlite_schema` or to the shadow tables of an FTS5 or R*Tree table fails, even after
--- `PRAGMA writable_schema = ON`. `PRAGMA schema_version = N` and `PRAGMA journal_mode = OFF` run without effect. Use
--- `MEMORY` to keep the journal off disk for a file that is discarded if the process stops while writing it. Every
--- connection the core opens also enables `PRAGMA cell_size_check`, which checks each cell against its page as it is
--- read. A damaged or crafted file therefore fails with [`Sqlite.CORRUPT`] instead of being read past its end.
--- `opts.defensive = false` turns defensive mode off for code that writes the schema itself.
---
--- Every handle adds these SQL functions, each returning NULL for a NULL argument:
---
--- - `sha256(X)`: the 32-byte digest of a text or blob.
--- - `digest(A, X)`: the digest of X under the algorithm A names (a [`cosmic.hash`] `Algorithm`).
--- - `hmac(A, K, X)`: the HMAC of X under the key K over A.
--- - `deflate(X)`: the raw deflate of X, as `Compress.encode("raw", X)` writes it; `inflate(X)` decodes such a stream
---   to a blob.
--- - `chunk(X)`: a module's bytecode as `string.dump` wrote it, where X is how a database stores it
---   ([`cosmic.store`]): as it is, or raw-deflated by an older build.
---
--- `opts.mode` sets the file's permission bits, such as `0x180` (0600) to restrict it to its owner. If the file is
--- missing, an exclusive create makes it empty with those bits before SQLite opens it, without following links. Until
--- the bits are set, the umask may clear bits, never add one. If the file exists, its bits are set, and the same
--- applies to any `-wal`, `-shm` or `-journal` file already beside it without following links. If any of those is a
--- link or not a regular file, opening fails. Locks held by this process's other connections to the file stay held.
--- SQLite gives `-wal`, `-shm` and journal files it creates later the main file's bits. A failed create or `chmod`
--- returns nil and a Failure naming the path. Opening raises if `mode` is not an integer from 0 to 0x1ff with the
--- owner's read and write bits (0x180), if `writable` is not set, or if the database is temporary (`""` or
--- `:memory:`).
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
--- `opts.checksums` gives a new database that is not encrypted a checksum for each page, and for each part of its
--- write-ahead log and its journal. A page that the disk changed, or wrote at another place, then fails to be read, with
--- "disk I/O error". Without them SQLite gives the wrong bytes and no error. An older copy of a page is not noticed, nor
--- is a change that somebody makes on purpose. After a crash, a changed part of the log is the end of it, as without
--- checksums, because it looks like a write that the crash cut short: the later commits are lost. A changed header in the
--- journal is the end of the journal in the same way, and then a part of the last transaction can stay. [`Sqlite.open`] finds out by
--- itself that a database has checksums, and one without them gets them only in a copy ([`Handle.snapshot`]). `ATTACH` on
--- such a handle opens databases with checksums alone, and one on another handle opens none of them. Its pages have
--- 4096 bytes. It is a file for cosmic alone, as an encrypted one is.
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
  local exclusive = opts ~= nil and opts.exclusive == true
  if exclusive and writable ~= true then
    error("sqlite: exclusive is given only with writable", 2)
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
  elseif opts ~= nil and opts.checksums == true then
    if path == "" or path == ":memory:" then
      error("sqlite: checksums are a file's, and a temporary database has no file", 2)
    end
    key = ""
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
  local whole = if path == ":memory:" then path else from_root(path) end
  local opened = sqlite.open_result(whole, writable, immutable, create, defensive, key)
  if opened.code ~= OK then
    return nil, open_refusal(opened, path, writable == true, create ~= false)
  end
  local handle = handle_of(opened.handle, if whole == ":memory:" then "" else whole end)
  local function refused(why: Failure): nil, Failure
    local _, _ = handle:close()
    return nil, Failure.about(why, path)
  end
  if wait ~= nil then handle:busy_timeout(wait) end
  -- Before the first read: a log that is there already is opened by it.
  if exclusive then
    local set, why = handle:exec("PRAGMA main.locking_mode = EXCLUSIVE")
    if not set then return refused(why) end
  end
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
    if not holds then
      if why.code == CANTOPEN and not exclusive then
        why = Failure.coded(why.message .. " (in a web page or an app, a database in write-ahead mode opens only with `exclusive`)", CANTOPEN, why.extended_code, why.kind)
      end
      return refused(why)
    end
  end
  if held then
    local holding, why = handle:reads_only()
    if not holding then return refused(why) end
  end
  return handle
end

--- A schema describes the tables a database holds as the DDL that creates them. Declare one with `local schema`,
--- which defines both a type and a value, and pass the value to [`Sqlite.open`] or [`Sqlite.memory`] as `schema`:
---
---     local schema Notes [[
---       CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
---       CREATE INDEX notes_body ON notes (body);
---     ]]
---     local db = assert(Sqlite.open("notes.db", { writable = true, schema = Notes }))
---
--- The DDL can be written `local schema Notes = A .. B`. It joins string literals, `<const>` locals in the same
--- block, and the `ddl` of another schema (`Other.ddl`, `module.Other.ddl`). The value is a [`Schema`] of that DDL,
--- already checked by the checker. Loading the module runs no database. The first open or [`Sqlite.hold`] of the
--- schema reads its tables.
---
--- The type `Notes` is the type of handles that hold those tables. `open` and `memory` return a `Notes` for
--- `{ schema = Notes }`, and [`Sqlite.hold`] does the same for a handle opened without a schema. A `Notes` works
--- wherever a [`Handle`] is expected, but a plain handle is not a `Notes`. A module exports the schema with
--- `type Notes = Notes` in its record, which also puts the value in the module's table. Another module then opens a
--- handle with `{ schema = Store.Notes }`. A field typed [`Schema`] holds a schema with no known tables and opens a
--- plain handle.
---
--- A writable open of a new file (one with no table, index, view or trigger) runs the DDL in one transaction. Every
--- open then checks that the file holds each table the DDL creates, with the same columns in the same order. Each
--- column must match in name, declared type (case-insensitive), NOT NULL and primary key position. If anything
--- differs, opening fails and names what differs, so an old file fails at open rather than on a later read. Tables
--- the DDL does not create, indexes, views, triggers, `STRICT` and `WITHOUT ROWID` are not checked. A virtual table's
--- own tables are checked, as SQLite creates them. The schema is the database's final state. To bring an old file to
--- it, open the file without the schema and run [`Handle.migrate`].
---
--- The first open or [`Sqlite.hold`] of a schema runs its DDL in a memory database to read the tables. It raises if
--- SQLite refuses the DDL or if the DDL creates no table. [`Sqlite.schema`] runs this check at once. The DDL must
--- only create schema objects: an `ATTACH` fails in the memory check, and a `BEGIN` fails when an open runs the DDL
--- on a file. A file that keeps the DDL's statements word for word, as a file that this DDL made does, opens without
--- that run.
---
--- The checker also runs the DDL and checks SQL sent to any handle of that schema's type, whether in a local, a
--- parameter or a field. It refuses:
---
--- - A table or column the DDL does not create.
--- - A values list whose length does not match the SQL bindings.
--- - A row read past the query's last column.
--- - A row read that raises on every value its column can hold. In a `STRICT` table, that is any read other than the
---   declared type (`row:text(1)` on an `INTEGER` column). In any other table, which can store unconverted text in
---   any column, that is `integer` or `number` on a text column and `integer` on a `REAL` column.
--- - A row read of a column declared neither `NOT NULL` nor a key, when the SQL is one plain `SELECT` that does not
---   name it after a `WHERE`, `ON`, `USING` or `HAVING`, and the module never calls `null`, `kind`, [`as_text`] or
---   `value` on that column number. Each such read raises on a NULL.
---
--- The checker does not track NULLs from outer joins, views, virtual tables or generated columns. It does not check
--- compound selects (`UNION`) or expressions. It checks SQL only where it is a literal or joins literals. Checking of
--- that schema's SQL stops for the rest of the module once a handle of that schema runs SQL that may create a table
--- or attach a database, or is migrated. SQL sent in another module is not seen. A row is checked when it is a local
--- from `db:one`, an element of a local from `db:rows`, the variable of `for _, row in ipairs(rows)`, or the
--- parameter of the function passed to `db:map`.
function Sqlite.schema(ddl: string): Sqlite.Schema
  if ddl:find("\0", 1, true) ~= nil then error("sqlite: a schema's DDL cannot hold a NUL", 2) end
  local schema: Sqlite.Schema = { ddl = ddl }
  local read, why = pcall(declared, schema)
  if not read then error(why, 2) end
  return schema
end

--- Returns `db` as a handle of `schema` once its database holds the schema's tables. This does what [`Sqlite.open`]
--- does for `{ schema = S }`, but for an already-open handle. On a writable handle of a database with no schema
--- objects, it runs the DDL in one transaction. That lets a program set a pragma before the first table, because
--- SQLite fixes `page_size`, `auto_vacuum` and `encoding` of a new file once a transaction writes it. It then checks
--- that each table the DDL creates is in the database, as `open` does, and fails naming what differs. A read-only
--- handle or a [`Handle.reads_only`] handle only checks. When `schema` is a `local schema`, the checker types the
--- returned handle as that schema's type. The returned handle is `db` itself, so closing either closes both.
---
---     local db = assert(Sqlite.open(path, { writable = true }))
---     assert(db:exec("PRAGMA page_size = 4096"))
---     local notes = assert(Sqlite.hold(db, Notes))
function Sqlite.hold(db: Sqlite.Handle, schema: Sqlite.Schema): (Sqlite.Handle) | (nil, Failure)
  local holds, why = hold_schema(db, schema, not db.connection:read_only())
  if not holds then return nil, why end
  return db
end

--- Returns `bytes` as a parameter value that binds as a blob. A plain string binds as text, which compares unequal to
--- the same bytes as a blob.
---
---     db:run("INSERT INTO files VALUES (?1, ?2)", { name, Sqlite.blob(data) })
function Sqlite.blob(bytes: Codec.Bytes): Sqlite.Value
  return { blob = bytes }
end

--- Returns `name` quoted as an SQL identifier, for a table or column name that comes from data. It wraps `name` in
--- double quotes and doubles each `"` inside it, so SQLite reads it as one name and never as SQL. Raises if `name`
--- contains a NUL, because SQLite ends the statement text there.
---
---     db:exec("CREATE TABLE " .. Sqlite.identifier('my "notes"') .. " (body)")
function Sqlite.identifier(name: string): string
  if name:find("\0", 1, true) ~= nil then error("sqlite: an identifier cannot hold a NUL", 2) end
  return '"' .. name:gsub('"', '""') .. '"'
end

--- Returns `text` quoted as an SQL string literal, with each `'` doubled. Use this for statements that cannot take a
--- `?` parameter, such as a column's `DEFAULT`, a view or a virtual table's arguments. Where SQL takes a parameter,
--- bind the value instead ([`Handle.run`]):
---
---     db:run("SELECT body FROM notes WHERE title = ?1", { title })
---
--- Text that holds a NUL raises.
function Sqlite.literal(text: string): string
  if text:find("\0", 1, true) ~= nil then error("sqlite: a literal cannot hold a NUL", 2) end
  return "'" .. text:gsub("'", "''") .. "'"
end

--- Disowns every connection this process has open. A forked child process calls this before anything else. Only the
--- process that opened an SQLite connection can use it, because a forked child holds none of its locks and shares its
--- descriptors. A child that needs a database opens it again. Every handle and statement opened before this call
--- raises on any later use, saying so. Closing one closes nothing and acts as if it succeeded (a handle's close
--- returns true). Any handle opened after this call belongs to this process. Connections to the program's store are
--- not disowned, because the runtime reads its modules through them in both parent and child.
function Sqlite.disown()
  sqlite.disown()
end

--- Opens a writable database in memory. It is gone when the handle closes. With `schema`, it starts with that
--- schema's tables ([`Sqlite.schema`]). Returns nil and a Failure when SQLite cannot open it or create the tables.
function Sqlite.memory(opts?: Sqlite.MemoryOptions): (Sqlite.Handle) | (nil, Failure)
  return Sqlite.open(":memory:", { writable = true, schema = opts and opts.schema })
end

--- Returns `sql` in a canonical token form. Comments and spaces between tokens are dropped, with one space kept
--- between two words. Quotes are removed from a quoted name that does not need them (letters, digits, `_` and `$`,
--- not starting with a digit). A name that needs quotes stays in double quotes. Case is kept, as in a bare `DEFAULT`
--- word, which is a value. SQL that differs only in spacing, comments and quotes produces the same string.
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

--- Returns a set of lines, one per schema object in `db`'s main database excluding SQLite's own. Each line holds the
--- object's type, name and canonical SQL ([`sql_spelled`]).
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

--- Checks that `fresh` produces the same schema as `steps`, for testing a program that passes both to
--- [`Handle.migrate`]. It migrates one in-memory database through every step and another with `fresh`. It then
--- compares each table, index, view and trigger by its SQL in `sqlite_schema`, ignoring spacing, comments and quotes
--- around names. In `sqlite_schema`, an `ALTER TABLE` step adds a column to the end of its table's `CREATE TABLE`,
--- and a rename rewrites each use of the name. Because of that, `fresh` must write each object as the steps leave it:
--- its columns in the order they were added, with the same words and case each step used. Only the schema is
--- compared. Rows a step inserts and pragmas it sets are not. Returns true, or nil and a [`Failure`] listing the
--- differing objects or why a step or `fresh` failed. Raises if `steps` is empty, as [`Handle.migrate`] does with
--- `fresh`.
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
