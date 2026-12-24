--- Busy waits use real locks and signals from independent processes.
local Child = require("cosmic.child")
local Signal = require("cosmic.signal")
local type _ = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local SqliteFixture = require("internal.build.sqlite_fixture")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local ChildToolFixture = require("internal.build.child_tool_fixture")

Test.policy{ profiles = { "cosmic" } }

local start = ChildToolFixture.streaming

--- Waits for stdin to close, then releases after `hold_ns`.
local function holder(path: string, hold_ns?: integer): Child.Handle
  local child = start(([[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
local db = assert(Sqlite.open(%q, { writable = true }))
assert(db:exec("CREATE TABLE IF NOT EXISTS t (x)"))
assert(db:exec("BEGIN IMMEDIATE"))
print("held")
local _, _ = Fs.stdin:read(1)
local _, _ = Clock.sleep(%d)
assert(db:close())
]]):format(path, hold_ns or 0))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "held")
  return child
end

local function finish(child: Child.Handle)
  assert(assert(child:wait(Clock.seconds(5))).ok)
end

--- A process that sends this one SIGTERM 100 ms after a line on its
--- stdin ([`interrupt`]), returned once it has started and waits for
--- that line: its start, however slow, comes before the clock.
local function interrupter(): Child.Handle
  local child = start(([[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

print("ready")
local _, _ = Fs.stdin:read(1)
local _, _ = Clock.sleep(%d)
assert(sys.kill(%d, sys.SIGTERM))
]]):format(Clock.ms(100), sys.getpid()))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "ready")
  return child
end

--- Tells an [`interrupter`] to send its signal.
local function interrupt(child: Child.Handle)
  assert(assert(child.stdin_stream):write("\n"))
end

local function test_busy_wait_keeps_the_signal_and_clears_only_the_operations_flag(tmp: string)
  local held <close> = holder(tmp .. "/db")
  local db = assert(Sqlite.open(tmp .. "/db", { writable = true }))
  -- Long past the signal, which the ready handshake leaves only its
  -- 100 ms and a wake-up from, and within CI's 10 s per-test deadline:
  -- a wait the signal did not end fails with BUSY, not cancelled.
  db:busy_timeout(Clock.seconds(6))
  local guard <close> = assert(Signal.guard())
  local sender <close> = interrupter()
  interrupt(sender)
  local cancelled = db.connection:exec_result("BEGIN IMMEDIATE")
  local signal = guard:take()
  db:busy_timeout(Clock.ms(30))
  local ordinary = db.connection:exec_result("BEGIN IMMEDIATE")
  local historical = guard:cancelled()
  local _, _ = guard:release()
  assert(cancelled.code == Sqlite.BUSY and cancelled.extended_code == Sqlite.BUSY and cancelled.cancelled == true,
    "guard cancellation waited out the long timeout")
  assert(cancelled.reason ~= "" and signal == sys.SIGTERM and historical == sys.SIGTERM)
  assert(ordinary.code == Sqlite.BUSY and ordinary.cancelled == false)
  assert(cancelled.cancelled, "a later operation changed the captured cancellation")
  finish(sender)
  assert(assert(held.stdin_stream):close())
  finish(held)
  local success = db.connection:exec_result("BEGIN IMMEDIATE")
  assert(success.code == Sqlite.OK and success.cancelled == false)
  assert(db:close())
end

local function test_busy_wait_uses_the_innermost_unread_guard_notification(tmp: string)
  local held <close> = holder(tmp .. "/db")
  local db = assert(Sqlite.open(tmp .. "/db", { writable = true }))
  db:busy_timeout(Clock.ms(20))
  local outer <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local inner <close> = assert(Signal.guard())
  local hidden = db.connection:exec_result("BEGIN IMMEDIATE")
  local inner_signal, _ = inner:release()
  local restored = db.connection:exec_result("BEGIN IMMEDIATE")
  local outer_signal = outer:take()
  local next_wait = db.connection:exec_result("BEGIN IMMEDIATE")
  local _, _ = outer:release()
  assert(hidden.code == Sqlite.BUSY and hidden.cancelled == false and inner_signal == 0)
  assert(restored.code == Sqlite.BUSY and restored.cancelled == true and outer_signal == sys.SIGTERM)
  assert(next_wait.code == Sqlite.BUSY and next_wait.cancelled == false, "a prior call contaminated the next")
  assert(db:close())
  assert(assert(held.stdin_stream):close())
  finish(held)
end

local function test_pragma_replaces_the_custom_handler_and_the_method_reinstalls_it(tmp: string)
  local held <close> = holder(tmp .. "/db")
  local db = assert(Sqlite.open(tmp .. "/db", { writable = true }))
  db:busy_timeout(Clock.seconds(5))
  local timeout_rows = assert(db:rows("PRAGMA busy_timeout"))
  local timeout_row = assert(timeout_rows[1], "the pragma answers a row")
  assert(timeout_row:integer(1) == 0)
  assert(db:exec("PRAGMA busy_timeout = 20"))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local replaced = db.connection:exec_result("BEGIN IMMEDIATE")
  db:busy_timeout(Clock.seconds(5))
  local reinstalled = db.connection:exec_result("BEGIN IMMEDIATE")
  local signal = guard:take()
  local _, _ = guard:release()
  assert(replaced.code == Sqlite.BUSY and replaced.cancelled == false)
  assert(reinstalled.code == Sqlite.BUSY and reinstalled.cancelled == true and signal == sys.SIGTERM)
  assert(db:close())
  assert(assert(held.stdin_stream):close())
  finish(held)
end

local function test_zero_short_and_prepared_waits_have_separate_budgets(tmp: string)
  local held <close> = holder(tmp .. "/db")
  local db = assert(Sqlite.open(tmp .. "/db", { writable = true }))
  for _, ns in ipairs({ 0, 1, Clock.ms(30) }) do
    db:busy_timeout(ns)
    local begun = Clock.monotonic_ns()
    local busy = db.connection:exec_result("BEGIN IMMEDIATE")
    local elapsed = Clock.monotonic_ns() - begun
    assert(busy.code == Sqlite.BUSY and busy.cancelled == false)
    assert(elapsed < Clock.seconds(2))
    if ns >= Clock.ms(30) then assert(elapsed >= Clock.ms(10)) end
  end
  local statement = assert(SqliteFixture.prepare(db.connection, "INSERT INTO t VALUES (1)"))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local state, reason = SqliteFixture.step(statement)
  local signal = guard:take()
  local _, _ = guard:release()
  assert(state == nil and reason ~= "" and signal == sys.SIGTERM)
  -- reset reports the previous step's BUSY; it still rewinds the statement.
  local reset, reset_reason = SqliteFixture.reset(statement)
  assert(not reset and reset_reason ~= "")
  db:busy_timeout(Clock.seconds(5))
  -- The holder still has to wake and close its handle, so the step nearly always meets the lock. Where it does
  -- not, the test passes without a wait.
  assert(assert(held.stdin_stream):close())
  assert(SqliteFixture.step(statement) == "done")
  statement:finalize()
  finish(held)
  assert(db:close())
end

--- One exec's two inserts wait on two holders under one budget. The
--- holders let go 1.5 s and 3.5 s after their stdin closes, and the
--- budget is 2.5 s: shared, it runs out at 2.5 s with the second lock
--- still held; restarted at the first insert, it would run to 4 s and
--- take the second lock at 3.5 s. A pass holds while the exec starts
--- less than 1 s after the stdin closes and the first holder lets go
--- less than 1 s late. A restarted budget is caught only while the
--- second holder lets go less than 0.5 s later than the first does.
local function test_one_exec_shares_a_budget_across_separate_database_locks(tmp: string)
  local first <close> = holder(tmp .. "/first", Clock.ms(1500))
  local second <close> = holder(tmp .. "/second", Clock.ms(3500))
  local db = assert(Sqlite.open(tmp .. "/first", { writable = true }))
  assert(db:exec("ATTACH DATABASE '" .. tmp .. "/second' AS other"))
  db:busy_timeout(Clock.ms(2500))
  assert(assert(first.stdin_stream):close())
  assert(assert(second.stdin_stream):close())
  local result = db.connection:exec_result("INSERT INTO main.t VALUES (1); INSERT INTO other.t VALUES (2)")
  assert(result.code == Sqlite.BUSY and result.cancelled == false,
    "the second locking event restarted the timeout and acquired a late lock")
  finish(first)
  finish(second)
  local main_rows = assert(db:rows("SELECT count(*) FROM main.t"))
  local main_count = assert(main_rows[1], "a count answers a row")
  assert(main_count:integer(1) == 1)
  local other_rows = assert(db:rows("SELECT count(*) FROM other.t"))
  local other_count = assert(other_rows[1], "a count answers a row")
  assert(other_count:integer(1) == 0)
  assert(db:close())
end

local function test_typed_step_captures_cancellation_before_finalize(tmp: string)
  local held <close> = holder(tmp .. "/db")
  local db = assert(Sqlite.open(tmp .. "/db", { writable = true }))
  db:busy_timeout(Clock.seconds(5))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local ran, cancelled = db:run("INSERT INTO t VALUES (1)")
  local signal = guard:take()
  local _, _ = guard:release()
  assert(not ran and cancelled.code == Sqlite.BUSY and cancelled.kind == "cancelled" and signal == sys.SIGTERM)
  db:busy_timeout(0)
  local again, busy = db:run("INSERT INTO t VALUES (2)")
  assert(not again and busy.code == Sqlite.BUSY and busy.kind == "library")
  assert(cancelled.message ~= "")
  assert(db:close())
  assert(assert(held.stdin_stream):close())
  finish(held)
end
