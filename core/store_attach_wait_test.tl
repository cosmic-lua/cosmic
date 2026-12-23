--- An attached database another process holds locked is waited for
--- (core/store.c's store_wait), rather than read as unreadable.
local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Sqlite = require("cosmic.sqlite")
local Store = require("cosmic.store")
local Stream = require("cosmic.stream")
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

local function test_a_locked_attached_database_is_waited_for(tmp: string)
  local path = tmp .. "/locked.db"
  local db = assert(Sqlite.open(path, { writable = true }))
  assert(db:exec("CREATE TABLE t (v TEXT)"))
  assert(db:close())
  assert(Store.attach(path, { unchecked_bytecode = true }))
  local attached = Array.at(Store.databases(), 1)
  local child = holder(path)
  -- The holder still has to wake and to commit, so the read nearly always meets the lock. Where it does not,
  -- the test passes without a wait.
  assert(assert(child.stdin_stream):close())
  local row = assert(attached:one("SELECT count(*) FROM t"))
  assert(row:integer(1) == 1, "read the holder's commit")
  assert(assert(child:wait(Clock.seconds(5))).ok)
end
