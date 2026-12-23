--- An attached database another process holds locked is waited for
--- (core/store.c's store_wait), rather than read as unreadable.
local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

Test.policy{ profiles = { "cosmic" } }

--- A process that holds `path` locked against readers until its stdin
--- closes, then commits a row.
local function holder(path: string): Child.Handle
  local command = Test.cosmic({ "-e", ([[
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")

local db = assert(Sqlite.open(%q, { writable = true }))
assert(db:exec("BEGIN EXCLUSIVE; INSERT INTO t VALUES ('held')"))
print("held")
local _, _ = Fs.take(Fs.stdin, 1)
assert(db:exec("COMMIT"))
assert(db:close())
]]):format(path) }, { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "capture" })
  local child = assert(Child.start(command.argv, command.options))
  assert(Test.line(Stream.lines(assert(child.stdout_stream))) == "held")
  return child
end

--- A database with one empty table, attached, and a process that holds it locked.
local function locked(path: string): Sqlite.Handle, Child.Handle
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (v TEXT)"))
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  return Array.at(Store.databases(), 1), holder(path)
end

--- A caught signal ends the wait. The lock is held until the read has failed, so this test always meets it.
local function test_a_caught_signal_ends_the_wait(tmp: string)
  local attached, child = locked(tmp .. "/locked.db")
  local guard <close> = assert(Signal.guard())
  local begun = Clock.monotonic_ns()
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local row, why = attached:one("SELECT count(*) FROM t")
  local waited = Clock.monotonic_ns() - begun
  -- Before any other assertion can fail: a close would deliver the signal again.
  assert(assert(guard:release()) == sys.SIGTERM)
  assert(row == nil and why ~= nil and why.code == Sqlite.BUSY, tostring(why))
  assert(waited < Clock.seconds(30), "the signal did not end the wait")
  assert(assert(child.stdin_stream):close())
  assert(assert(child:wait(Clock.seconds(5))).ok)
end

local function test_a_locked_attached_database_is_waited_for(tmp: string)
  local attached, child = locked(tmp .. "/locked.db")
  -- The holder still has to wake and to commit, so the read nearly always meets the lock. Where it does not,
  -- the test passes without a wait.
  assert(assert(child.stdin_stream):close())
  local row = assert(attached:one("SELECT count(*) FROM t"))
  assert(row:integer(1) == 1, "read the holder's commit")
  assert(assert(child:wait(Clock.seconds(5))).ok)
end
