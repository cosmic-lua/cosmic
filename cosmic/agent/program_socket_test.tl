--- [`Program.served`]: a program that answers at a Unix socket of its own.

local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

--- A network namespace of the test's own, which a Unix socket needs.
Test.policy{ loopback = { "127.0.0.1" } }

--- A program at a socket of its own gets its arguments as the first line, and then the bytes as they are.
local function test_a_program_at_its_own_socket()
  Poll.run(function()
    local path = assert(Fs.mkdtemp("served-")) .. "/it.sock"
    local listener <close> = assert(Net.listen(Net.unix(path)))
    local serving = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      local lines = Stream.lines(conn, 1 << 16)
      local arguments, _ = lines:next()
      local words, _ = lines:next()
      assert(conn:write(tostring(arguments) .. " " .. tostring(words) .. "\n"))
    end)
    local program = assert(Program.served(path)({ "it", "--model=one" }))
    assert(program:write("hello\n"))
    local lines = Stream.lines(program, 1 << 16)
    local said, _ = lines:next()
    assert(said == '["--model=one"] hello', tostring(said))
    local over, _ = lines:next()
    assert(over == false)
    assert(program:close())
    assert(serving:join())
  end)
end

--- The program did not start. Its last line says why, also to a client that still writes.
local function test_the_reason_reaches_a_client_that_writes()
  Poll.run(function()
    local path = assert(Fs.mkdtemp("served-")) .. "/it.sock"
    local listener <close> = assert(Net.listen(Net.unix(path)))
    local serving = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      -- Nobody reads until this ends, so it must fit in the buffer of the socket, which has 8 KiB on macOS.
      assert(conn:write('{"type":"' .. ("x"):rep(4000) .. '"}\n\nit did not start: no such command'))
    end)
    local program, unstarted = Program.served(path)({ "it" })
    assert(serving:join())
    local why = unstarted
    if program ~= nil then
      local _, unsent = program:write("hello\n")
      why = unsent
      assert(program:close())
    end
    assert(tostring(why) == "it did not start: no such command", tostring(why))
  end)
end

--- Nothing listens at the path.
local function test_a_socket_that_is_not_there()
  local none, why = Program.served(assert(Fs.mkdtemp("served-")) .. "/it.sock")({ "it" })
  assert(none == nil and tostring(why):find("it.sock", 1, true) ~= nil, tostring(why))
end
