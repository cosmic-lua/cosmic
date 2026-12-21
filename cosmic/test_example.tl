--- Worked examples for [`cosmic.test`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any
--- other test -- see doc/design.md's `examples` table.

local Env = require("cosmic.env")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

-- These examples read USER, which a test reads only once it says so.
Test.policy{ env = { "USER" } }

local Example = {} -- checked: literal_needs_type

--- A test module declares what its tests read beyond their own sources
--- once, as a statement at its top: the call above, which lets the
--- examples below read USER.
function Example.needs()
  local user = Env.get("USER")
  print(user ~= nil)
end

--- A file of the directory above the project root is read at the path
--- `parent` returns, for a file the policy grants as
--- `{ path = "/parent/<file>", letters = "r" }`. It raises for one the
--- module never declared.
function Example.parent()
  Test.raises(function() Test.parent("bin/zig") end)
end

--- A call that must raise is checked in one statement, and the message
--- it raised comes back for what more the test checks of it.
function Example.raises()
  local why = Test.raises(function() error("no such file: x", 0) end, "no such file")
  print(why) -- no such file: x
end

--- A test reads a stream where its end or a failure is not what it checks:
--- the read gives the bytes, or raises saying why there were none.
function Example.chunk()
  local reader = Stream.from_string("hello")
  print(Test.chunk(reader, 4)) -- hell
end

--- The same for a line: the next one, or a raise where the lines ended.
function Example.line()
  local lines = Stream.lines(Stream.from_string("one\ntwo\n"))
  print(Test.line(lines)) -- one
  Test.raises(function() Test.line(Stream.lines(Stream.from_string(""))) end, "the lines ended")
end

return Example -- checked: export_not_declared
