--- The pty relay (cosmic/sandbox/term_relay.tl) in a task of Poll.run, on a pty pair of the test's making as the
--- caller's terminal: the other tasks run while it relays, and a cancel ends its program.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")
local termios = require("internal.build.termios_fixture")

--- The system's shell, which the program is.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

--- A relay whose task is cancelled ends the program, which would run on, returns CANCELLED, and gives the caller its
--- terminal back as it was.
local function test_a_cancelled_relay_ends_its_program_and_restores_the_terminal()
  local opened, why = sys.openpty()
  if opened == nil then
    Test.skip("no pty: " .. why)
    return
  end
  local caller = opened
  local before = assert(sys.tcgetattr(caller.slave))
  local ticks = 0
  local answer = ""
  Poll.run(function()
    local runner = Poll.spawn(function()
      local result, run_why = TermRelay.run({ "/bin/sh", "-c", "echo up; read x; echo more" },
        { timeout_ns = Clock.seconds(60) }, { input = caller.slave, output = caller.slave, error = caller.slave })
      assert(result == nil, "the cancelled run answered a result")
      answer = run_why.kind
    end)
    local shown = ""
    while shown:find("up", 1, true) == nil do
      assert(Poll.readable(caller.master, Clock.seconds(30)))
      ticks = ticks + 1
      shown = shown .. assert(sys.read(caller.master, 4096))
    end
    assert(sys.tcgetattr(caller.slave) ~= before, "the terminal was not raw")
    -- A second run would save the raw mode as the terminal's own.
    local second, second_why = TermRelay.run({ "/bin/sh", "-c", "echo two" }, { timeout_ns = Clock.seconds(10) },
      { input = caller.slave, output = caller.slave, error = caller.slave })
    assert(second == nil and tostring(second_why):find("another run of this process holds its terminal", 1, true) ~= nil, second_why)
    runner:cancel()
    assert(runner:join(Clock.seconds(20)))
  end)
  assert(ticks > 0 and answer == "cancelled", answer)
  assert(termios.same(assert(sys.tcgetattr(caller.slave)), before, assert(sys.uname()).sysname), "the terminal was not put back")
  assert(sys.close(caller.slave))
  assert(sys.close(caller.master))
end
