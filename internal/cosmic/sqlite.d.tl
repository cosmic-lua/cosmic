--- SQLite at the Lua boundary, as the core provides it. Values keep
--- their type across it: a parameter is bound by its Lua type, or
--- as the Value that names one (bytes, NULL, an array), and a handle that
--- has been closed fails the same way from every method.
--- @kind binding

local type Codec = require("cosmic.codec")

local record sqlite
  interface Outcome
    code: integer
    extended_code: integer
    reason: string
    cancelled: boolean
    --- True where `handle:time_limit(ns)` stopped the call; absent else.
    timed_out?: boolean
  end
  record ExecResult is Outcome
    code: integer
    extended_code: integer
    reason: string
    cancelled: boolean
    timed_out?: boolean
    --- True for a BUSY the busy handler did not wait for, since the
    --- caller could yield: the wrapper waits it out and runs again.
    parked?: boolean
  end
  record WalResult is Outcome
    code: integer
    extended_code: integer
    reason: string
    cancelled: boolean
    timed_out?: boolean
    mode: string
    temporary: boolean
  end
  record OpenResult is Outcome
    handle: Handle
    code: integer
    extended_code: integer
    reason: string
    cancelled: boolean
    timed_out?: boolean
  end
  --- Why a [`Handle.prepare_result`] failed: a prepare that succeeds
  --- returns its [`Statement`] alone, with no table made.
  record PrepareResult is Outcome
    code: integer
    extended_code: integer
    reason: string
    cancelled: boolean
    timed_out?: boolean
    --- As [`ExecResult.parked`].
    parked?: boolean
  end
  record Value
    --- Bound as a 64-bit SQLite integer.
    integer?: integer
    --- Bound as a floating-point number.
    number?: number
    --- Bound as UTF-8 text, including embedded NUL.
    text?: string
    --- Bound as bytes, distinct from text.
    blob?: Codec.Bytes
    --- Bound as an array of 64-bit integers, for `carray(?N)` alone.
    integers?: {integer}
    --- Bound as an array of floating-point numbers, for `carray(?N)` alone.
    numbers?: {number}
    --- Bound as an array of texts, each without a NUL, for `carray(?N)` alone.
    texts?: {string}
    --- Bound as an array of blobs, for `carray(?N)` alone.
    blobs?: {Codec.Bytes}
  end
  --- One parameter as it is bound: an integer, a number, a string (as
  --- text), a boolean (as 1 or 0), or a Value that names its type.
  type Param = number | string | boolean | Value
  --- One prepared statement. It keeps its handle alive while it is
  --- open. Every call on a finalized statement raises.
  record Statement
    userdata

    --- Highest parameter index (including gaps introduced by ?NNN).
    parameters: function(Statement): integer

    --- "row" when a row is ready, "done" when the statement is finished,
    --- with no table made; a captured failure otherwise.
    --- Where the caller can yield and `blocks` is not true, a step before
    --- the run's first row does not wait at a lock: it fails BUSY with
    --- `parked` set, for the caller to wait and step again.
    --- `key`, 32 bytes, encrypts the copy that a `VACUUM INTO` makes, and "" gives it checksums.
    step_result: function(Statement, blocks?: boolean, key?: string): string | ExecResult
    --- As [`Statement.step_result`], with the row the statement stands on
    --- after "row": one table of two slots a column, its kind then its
    --- value (`false` for NULL), with `metatable`.
    step_row: function<T>(Statement, blocks: boolean, metatable: metatable<T>): string | ExecResult, T?
    --- Every row from here to the statement's end in one call, with one
    --- time limit: "done" and the rows, each as [`Statement.step_row`]
    --- makes one, or a captured failure. `blocks` is as [`Statement.step_result`] takes it.
    rows_result: function<T>(Statement, blocks: boolean, metatable: metatable<T>): string | ExecResult, {T}?
    --- Binds `values[1]` to `values[n]` to the statement's n parameters in
    --- one pass, each by its Lua type. Returns nothing where all are bound;
    --- otherwise the position, why, and SQLite's code, or false for a value
    --- of no shape a parameter takes (the caller raises). Only running
    --- out of memory raises, which leaves the statement to the collector.
    bind_all: function(Statement, values: {Param}): integer?, string?, (integer | boolean)?
    --- How many columns a row of this statement has.
    columns: function(Statement): integer
    --- The name of the column at `index`, from zero: its `AS` alias,
    --- or what SQLite calls it without one. Known before any row.
    name: function(Statement, index: integer): string
    --- Where the column at `index`, from zero, comes from: its table,
    --- that table's column, and the column's declared type. The table
    --- and column are nil for an expression (`count(*)`), and the type
    --- for a column declared with none. Known before any row.
    origin: function(Statement, index: integer): string?, string?, string?
    --- One of "integer", "number", "text", "blob", "null".
    kind: function(Statement, index: integer): string
    --- The column at `index`, counting from 0, of the current row, as
    --- an integer. A column the current row does not have raises, as
    --- in every column read.
    integer: function(Statement, index: integer): integer
    --- The column at `index` of the current row, as a number.
    number: function(Statement, index: integer): number
    --- The column at `index` of the current row, as its bytes: text
    --- and blobs alike, `""` for an empty value.
    bytes: function(Statement, index: integer): string
    --- Writes the bytes of the column at `index` of the current row to the file `fd` at the place `at`, with no string
    --- made of them: true, or false, why and the errno.
    pwrite_bytes: function(Statement, index: integer, fd: integer, at: integer): boolean, string?, integer?
    --- Rewinds the statement to run again and clears every binding, so
    --- each parameter binds again before the next step; an unbound
    --- parameter is NULL. Returns true, with no table made, or the
    --- failure as [`Statement.step_result`] captures one, in which case
    --- the statement is rewound all the same. A statement
    --- stopped before its end in autocommit commits at its reset, so a
    --- failure there is its own.
    reset_result: function(Statement): boolean | ExecResult
    --- Its handle's [`Handle.wait_ns`].
    wait_ns: function(Statement): integer
    --- Releases the statement. Finalizing one already finalized does
    --- nothing.
    finalize: function(Statement)
    --- Done with the statement: one [`Handle.prepare_cached_result`] made
    --- goes back to its handle, rewound and its bindings cleared, for the
    --- same SQL to take again; any other is finalized. Releasing one
    --- already released or finalized does nothing.
    release: function(Statement)
  end

  --- One database connection. Every call on a closed handle raises.
  record Handle
    userdata

    --- Runs every statement in `sql`, discarding any rows, with no
    --- parameter binding: schema DDL, PRAGMAs, or several
    --- `;`-separated statements in one call -- the one thing a typed
    --- handle's `run` and `rows` cannot do, since each of
    --- those prepares exactly one statement. Reach for `run` once a value
    --- needs binding. The outcome is captured before another operation
    --- changes it; SQL that holds a NUL is refused with SQLITE_MISUSE.
    exec_result: function(Handle, sql: string): ExecResult
    --- Waits up to timeout_ns at locks, rounded up to milliseconds,
    --- checking the innermost guard's unread signal without taking it.
    --- Each exec, prepare, step, reset or finalize shares one budget
    --- across its locking events, starting at the first contention.
    --- Zero never sleeps. Negative/noninteger durations and borrowed
    --- or closed handles raise. Without a guard, only the time limits it.
    --- PRAGMA busy_timeout reads zero for this custom handler; writing
    --- that pragma replaces it. Call this method again to reinstall it.
    --- SQLite can refuse a lock without calling any busy handler.
    busy_timeout: function(Handle, timeout_ns: integer)
    --- Holds a copy of `text`, for a table `USING csv(held=name)` to read
    --- without the text going through SQL: true, or false and why where
    --- there is no memory for it. A nil `text` lets go of it, which does
    --- not fail: do it once the table is dropped. Raises for a text that
    --- holds a NUL, and a name of over 52 bytes.
    csv_text: function(Handle, name: string, text?: string): boolean, string
    --- Stops each later exec or step that runs past timeout_ns, rounded up
    --- to milliseconds from the call's start, as SQLite's progress handler
    --- looks every thousand steps of its virtual machine (a statement of
    --- fewer is never stopped): the call fails with SQLITE_INTERRUPT and
    --- "the call ran past its time limit", its outcome `timed_out`. An
    --- interrupted write rolls back the open transaction; a read leaves
    --- it. A guard's unread signal stops a call so too, its outcome
    --- `cancelled`. Only exec and step say which stopped them; a reset
    --- after says "interrupted". nil takes the limit away, though a
    --- guard's signal still stops a call. A negative or noninteger
    --- duration and a borrowed or closed handle raise.
    time_limit: function(Handle, timeout_ns?: integer)
    --- Holds the handle to queries for good: see [`cosmic.sqlite`]'s
    --- [`Handle.reads_only`]. A borrowed handle raises.
    reads_only: function(Handle): boolean, string
    --- From now on a call that meets a lock parks only where it holds no
    --- transaction, and no other call waits for its turn behind it. Inside
    --- a transaction it holds the thread. For an owner whose transactions
    --- do not yield of themselves.
    runs_whole: function(Handle)
    --- Whether a transaction is open on the connection: a `BEGIN`, or a
    --- `SAVEPOINT` outside one, not yet committed or rolled back.
    in_transaction: function(Handle): boolean
    --- Whether the connection's main database is read-only.
    read_only: function(Handle): boolean
    --- Switches the main database to write-ahead mode, trying a busy
    --- refusal again until the handle's wait has passed, and returns the
    --- mode it is in after as `mode`, and whether the database is a
    --- temporary or memory one as `temporary`. A borrowed handle raises.
    wal_result: function(Handle): WalResult
    --- Empties the main database in place, whatever state its pages are
    --- in: see [`cosmic.sqlite`]'s [`cosmic.sqlite.Handle.erase`]. A borrowed handle
    --- raises.
    erase_result: function(Handle): ExecResult
    --- Compiles `sql`: the statement, or a failure captured before cleanup
    --- or another operation. SQL that holds no statement, more than one or
    --- a NUL, or is too long, is refused with SQLITE_MISUSE.
    --- Where the caller can yield and `blocks` is not true, it does not
    --- wait at a lock, as [`Statement.step_result`] does not.
    prepare_result: function(Handle, sql: string, blocks?: boolean): Statement | PrepareResult
    --- As [`prepare_result`], but the statement a [`Statement.release`] of
    --- one prepared from the same SQL kept, where the handle keeps one: a
    --- handle that owns its connection keeps up to 64, and closing it
    --- finalizes them first. A borrowed handle keeps none.
    prepare_cached_result: function(Handle, sql: string, blocks?: boolean): Statement | PrepareResult
    --- How long a call on the handle waits at another connection's lock,
    --- in nanoseconds: 0 for none, and for a borrowed handle.
    wait_ns: function(Handle): integer
    --- Closes the connection; closing one already closed does nothing.
    --- A borrowed handle, such as the store's, only lets go of it.
    close: function(Handle): boolean, string
    --- How many rows the most recent INSERT, UPDATE or DELETE on this
    --- connection changed -- not the whole database's, and not another
    --- connection's.
    changes: function(Handle): integer
    --- The rowid SQLite assigned the most recent successful INSERT on
    --- this connection: 0 before any has run on it, and a table
    --- declared `WITHOUT ROWID` never changes it.
    last_insert_rowid: function(Handle): integer
    --- Sets one of the connection's limits, named as SQLite's
    --- `SQLITE_LIMIT_*` without the prefix, lower-cased (`"attached"`,
    --- `"sql_length"`, `"length"`, `"column"`, `"expr_depth"`,
    --- `"compound_select"`, `"vdbe_op"`, `"function_arg"`,
    --- `"like_pattern_length"`, `"variable_number"`, `"trigger_depth"`,
    --- `"worker_threads"`, `"parser_depth"`, `"schema"`, `"trigger_steps"`,
    --- `"ctes"`), and returns the value it had. A negative
    --- `value` changes nothing, so it reads the limit. A value above the
    --- library's own ceiling raises, naming the ceiling, as does an
    --- unknown name. `"attached"` starts at 10 and may be raised to 125;
    --- parser_depth, schema, trigger_steps and ctes start at their ceilings.
    --- `"ctes"` (50000) bounds, roughly, the cursors a statement has made
    --- as each common table expression is expanded, so a value refuses a
    --- statement of that many CTEs or fewer; it keeps SQL a caller did
    --- not write from nesting CTE joins into exponentially many cursors.
    --- 0 turns it off, which a handle held to queries
    --- (reads_only) refuses. `"schema"` bounds the objects
    --- (tables, indexes, triggers, views, sqlite_schema itself) of each
    --- database, main, temp and attached alike, as its schema is read: a
    --- lower value makes a file that holds more unreadable, and 0 reads
    --- none. `"trigger_steps"` bounds the statements of one trigger, those
    --- a schema already holds included. `"parser_depth"` acts as 50 below
    --- 50, though it reads back as set.
    limit: function(Handle, name: string, value: integer): integer
  end

  --- `writable` opens for reading and writing, creating the file when it
  --- is missing; without it the database is read-only. Every handle
  --- knows `sha256(X)`, `digest(A, X)` and `hmac(A, K, X)`, the digests
  --- the core provides, so a query hashes in place. `immutable` opens
  --- read-only a file nothing will change while it is open (SQLite's
  --- `immutable=1`): no lock is taken and no `-wal`, `-shm` or journal
  --- file is made or read, so a WAL-mode database with its `-wal` gone
  --- opens without leaving either beside it, and a statement holds
  --- nothing another process's write waits on. A `-wal` is never read,
  --- so a database with commits still in its `-wal` shows without them:
  --- open it the ordinary read-only way instead. Giving it with
  --- `writable` raises. Writable opens create a missing file unless
  --- `create` is explicitly false; read-only opens never create. Every
  --- handle checks each cell's size as it reads it, and is in SQLite's
  --- defensive mode unless `defensive` is explicitly false.
  --- `key`, 32 bytes, encrypts what is written and opens what is read; a
  --- file under another key, or under none, is SQLITE_NOTADB. "" gives a new
  --- file checksums. A file that has them opens with them, whatever `key` is
  --- but for 32 bytes.
  --- The outcome is captured; a path that holds a NUL is refused with
  --- SQLITE_MISUSE.
  open_result: function(path: string, writable?: boolean, immutable?: boolean, create?: boolean, defensive?: boolean, key?: string): OpenResult
  --- Disowns every connection this process has open through this module ([`cosmic.sqlite`]'s `disown`).
  disown: function()
  --- The file calls that SQLite makes for a database in a volume ([`cosmic.volume`]), each with a descriptor, two numbers
  --- and a text. Nil or false, or an error, is a failure. `open`, `delete` and `access` answer -1 for a file that is in no
  --- volume.
  record FileCalls
    --- `flags` has the SQLite flags for writing (2), making (4) and only making (16). It answers -2 where a file is to be made
    --- and nothing can be.
    open: function(fd: integer, flags: integer, at: integer, path: string): integer?
    --- "r" for a file that nothing changes, and "m" for one whose locks are only those of `lock`. "s" and the path of a file
    --- of the system that takes its locks. "b" and such a path for a file of which who writes needs those of `lock` and
    --- [`log_lock`] too.
    beside: function(fd: integer): string?
    close: function(fd: integer): boolean
    read: function(fd: integer, count: integer, at: integer): string?
    write: function(fd: integer, count: integer, at: integer, data: string): boolean
    truncate: function(fd: integer, size: integer): boolean
    sync: function(fd: integer): boolean
    size: function(fd: integer): integer?
    --- Goes to the lock level `level` of SQLite; 0 where another has it.
    lock: function(fd: integer, level: integer): integer?
    --- Takes the lock to write the write-ahead log of the database (`part` 0), or to write it back (1), if `takes` is 1;
    --- 0 where another has it. Lets go of it if `takes` is 0.
    log_lock: function(fd: integer, part: integer, takes: integer): integer?
    --- Says whether nobody else changes the bytes of the file that are read from now on.
    steady: function(fd: integer, steady: integer): boolean
    --- Whether some connection means to write, as 1 or 0.
    reserved: function(fd: integer): integer?
    --- Whether `path` is another file by now, as 1 or 0.
    moved: function(fd: integer, flags: integer, at: integer, path: string): integer?
    delete: function(fd: integer, flags: integer, at: integer, path: string): integer?
    access: function(fd: integer, flags: integer, at: integer, path: string): integer?
    --- The whole path of one in a volume after a "v", or a path for the system to complete after an "s".
    path: function(fd: integer, flags: integer, at: integer, path: string): string?
  end
  --- From now on SQLite opens by `calls` what they say is in a volume. Nil takes them away; a database that is open by
  --- them stays so.
  files: function(calls?: FileCalls)
  --- The SQLite library's version, such as "3.55.0".
  version: string
  --- `x` as SQLite writes a REAL as text: what `CAST(x AS TEXT)` and a
  --- column's text give for it.
  number_text: function(x: number): string
  --- The one read-only empty Value, which binds NULL.
  NULL: Value
end

return sqlite
