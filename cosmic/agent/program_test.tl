--- [`cosmic.agent.program`] with a program of this computer. cmd/cosmic/machine_tool_test.tl has one at a socket.

local Program = require("cosmic.agent.program")
local Test = require("cosmic.test")

Test.policy{ profiles = { "system" } }

--- The words that a program reads and writes go through, and its standard error is there after its end.
local function test_a_program_reads_and_writes()
  local program = assert(Program.here({ "sh", "-c", "read x; echo got $x; echo why >&2" }))
  assert(program:write("it\n"))
  assert(program:read() == "got it\n")
  assert(program:read() == false)
  assert(program:last_words() == "why\n")
  assert(program:close())
  assert(program:close())
end

--- A program that is not there is a failure at the start.
local function test_a_program_that_is_not_there()
  local none, why = Program.here({ "no-such-program" })
  assert(none == nil and tostring(why):find("no%-such%-program") ~= nil, tostring(why))
end
