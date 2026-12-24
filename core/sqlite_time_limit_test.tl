--- `handle:time_limit(ns)`: SQLite's progress handler stops a call that runs past its time, or one a guard's signal
--- interrupts, and the handle goes on.
local Clock = require("cosmic.clock")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local SqliteFixture = require("internal.build.sqlite_fixture")
local sys = require("cosmic.sys")

--- A query that never ends by itself: it counts the rows of an endless recursion.
local ENDLESS <const> = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"

local function test_a_call_past_its_time_limit_is_stopped_and_the_handle_goes_on()
  local db = assert(Sqlite.open(":memory:"))
  db:time_limit(Clock.ms(100))
  local started = Clock.monotonic_ns()
  local statement = assert(SqliteFixture.prepare(db.connection, ENDLESS))
  local step, why = SqliteFixture.step(statement)
  assert(step == nil and tostring(why):find("ran past its time limit", 1, true) ~= nil, tostring(why))
  statement:finalize()
  assert(Clock.monotonic_ns() - started < Clock.seconds(10), "stopped near its limit")
  -- Each call has a budget of its own.
  local rows = assert(db:rows("SELECT 1 AS one"))
  assert(assert(rows[1]):integer(1) == 1)
  local ran, failure = db:run(ENDLESS)
  assert(not ran and failure.kind == "timeout" and failure.code == Sqlite.INTERRUPT, tostring(failure))
  local done, done_why = db:exec(ENDLESS)
  assert(not done and done_why.kind == "timeout" and done_why.message:find("ran past its time limit", 1, true) ~= nil,
    tostring(done_why))
  local result = db.connection:exec_result(ENDLESS)
  assert(result.timed_out == true and result.code == Sqlite.INTERRUPT and result.cancelled == false, result.reason)
  db:time_limit(nil)
  assert(db:rows("SELECT count(*) FROM generate_series(1, 100000)"))
  assert(db:close())
end

--- Rows that never end, each made in a few of SQLite's steps: only the time of the whole call can stop them.
local function test_rows_are_read_under_one_time_limit()
  local db = assert(Sqlite.open(":memory:"))
  local endless = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c"
  db:time_limit(Clock.ms(50))
  local rows, why = db:rows(endless)
  assert(rows == nil and why.kind == "timeout" and why.code == Sqlite.INTERRUPT, tostring(why))
  local statement <close> = assert(db:prepare(endless .. " LIMIT ?1"))
  local none, statement_why = statement:rows({ -1 })
  assert(none == nil and statement_why.kind == "timeout", tostring(statement_why))
  assert(#assert(statement:rows({ 3 })) == 3, "a statement stopped part way runs again from its first row")
end

local function test_a_guards_signal_stops_a_call_under_a_time_limit()
  local db = assert(Sqlite.open(":memory:"))
  db:time_limit(Clock.seconds(60))
  local guard <close> = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local ran, failure = db:run(ENDLESS)
  local signal = guard:take()
  local _, _ = guard:release()
  assert(not ran and failure.kind == "cancelled" and failure.code == Sqlite.INTERRUPT and signal == sys.SIGTERM,
    tostring(failure))
  assert(failure.message:find("signal", 1, true) ~= nil, failure.message)
  assert(db:rows("SELECT 1"))
  -- The stop is the call's own: a later call past its time is a timeout, not a cancel.
  db:time_limit(Clock.ms(100))
  local later, later_why = db:run(ENDLESS)
  assert(not later and later_why.kind == "timeout", tostring(later_why))
  assert(db:close())
end

local function test_a_time_limit_refuses_a_negative_duration()
  local db = assert(Sqlite.open(":memory:"))
  local ok, err = pcall(function() db:time_limit(-1) end)
  assert(not ok and tostring(err):find("nonnegative", 1, true) ~= nil, tostring(err))
  assert(db:close())
end

--- One call of a function over two long texts is one step of SQLite's, so each asks for itself.
local function test_a_long_function_call_is_stopped_at_its_time_limit()
  local db = assert(Sqlite.memory())
  -- The texts are made first, so that the limit runs out in the call and not before it.
  assert(db:exec([[
    CREATE VIRTUAL TABLE f USING fts5(x); INSERT INTO f SELECT replace(hex(zeroblob(40000)), '0', 'a ');
    CREATE TABLE long AS SELECT replace(hex(zeroblob(500000)), '0', 'a') AS many,
      replace(hex(zeroblob(250000)), '0', 'a') AS half, replace(hex(zeroblob(250000)), '0', 'b') AS bs,
      replace(hex(zeroblob(250000)), '0', '7') AS digits, replace(hex(zeroblob(50000)), '0', 'z') AS zs,
      replace(hex(zeroblob(50000)), '0', 'y') AS ys,
      (SELECT json_group_object('k' || value, 1) FROM generate_series(1, 40000)) AS keys,
      (SELECT json_group_object('n' || value, 1) FROM generate_series(1, 40000)) AS others]]))
  for _, call in ipairs({
    "instr(many, half || 'b')",
    "replace(many, half || 'b', '')",
    "many LIKE '%' || substr(many, 1, 40000) || 'b%'",
    "many GLOB '*' || substr(many, 1, 40000) || '[b]*'",
    "ltrim(many, bs || 'a')",
    "rtrim(many, bs || 'a')",
    "json_patch(keys, others)",
    "many REGEXP '(a?){200}a{200}b'",
    "decimal_mul(digits, digits)",
    "decimal_pow2(20000)",
    "unhex(zs, ys || 'z')",
    "(SELECT snippet(f, 0, '[', ']', '..', 10) FROM f WHERE f MATCH 'a')",
    "(SELECT highlight(f, 0, '[', ']') FROM f WHERE f MATCH 'a')",
  }) do
    db:time_limit(Clock.ms(300))
    local started = Clock.monotonic_ns()
    local rows, why = db:rows("SELECT length(" .. call .. ") FROM long")
    local took = Clock.monotonic_ns() - started
    assert(rows == nil and why.kind == "timeout" and why.code == Sqlite.INTERRUPT, call .. ": " .. tostring(why))
    assert(took < Clock.seconds(3), ("%s: %d ms"):format(call, took // 1000000))
  end
  db:time_limit(nil)
  local text = assert(assert(db:rows([[
    SELECT concat_ws(' ', instr('aaab', 'ab'), replace('aaab', 'ab', 'c'), 'aaab' LIKE '%a_', 'aaab' GLOB '*a[b]',
      trim('abcba', 'ab'), json_patch('{"a":1,"b":2}', '{"a":null,"c":3}'), 'aaab' REGEXP 'a+b$',
      decimal_mul('1.5', '3'), decimal_pow2(10),
      unistr('a\0062\\c'), unhex('6-1', '-') IS NULL, unhex('61-62', '-'))]]))[1]):text(1)
  assert(text == '3 aac 1 1 c {"b":2,"c":3} 1 4.5 +1.024e+03 ab\\c 1 ab', text)
  -- Long enough to ask whether to stop, on a core of any speed.
  local asked = assert(db:rows("SELECT substr(many, 1, 2000) REGEXP '(a?){100}a{100}b' FROM long"))
  assert(assert(asked[1]):integer(1) == 0)
  assert(db:close())
end
