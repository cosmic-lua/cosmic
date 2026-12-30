--- [`cosmic.agent.program`] with a program of this computer. cmd/cosmic/machine_tool_test.tl has one at a socket.

local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Stream = require("cosmic.stream")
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

--- A program at a socket of its own gets its arguments as the first line, and then the bytes as they are.
local function test_a_program_at_its_own_socket()
  Poll.run(function()
    local folder = assert(Fs.mkdtemp("served-"))
    local path = folder .. "/it.sock"
    local listener = assert(Net.listen(Net.unix(path)))
    local serving = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      local lines = Stream.lines(conn, 1 << 16)
      local arguments, _ = lines:next()
      local words, _ = lines:next()
      assert(conn:write(tostring(arguments) .. " " .. tostring(words) .. "\n"))
    end)
    local function env(name: string): string?
      return if name == "COSMIC_IT_SOCKET" then path else nil end
    end
    assert(Program.socket("it", env) == path and Program.socket("other", env) == nil)
    local program = assert(assert(Program.find("it", "It", "it/one", env))({ "it", "--model=one" }))
    assert(program:write("hello\n"))
    assert(program:read() == '["--model=one"] hello\n')
    assert(program:read() == false)
    assert(program:close())
    assert(serving:join())
  end)
end
