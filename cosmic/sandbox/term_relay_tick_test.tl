--- The pty relay's `tick` and `cooked` (cosmic/sandbox/term_relay.tl), on a pty pair of the test's making as the
--- caller's terminal: what the tick says reaches the terminal beside the program's output, its last word after the
--- program's last output, and the program's pty starts uncooked.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")

--- The system's shell and stty, which the program is.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

local function test_a_tick_speaks_beside_the_program_its_last_word_after_it()
  -- TODO: run this on Linux workers too, once a test policy can grant a pty (as
  -- cosmic/sandbox/term_relay_backpressure_test.tl's TODO says): a sandboxed worker has none, so it skips there.
  local opened, why = sys.openpty()
  if opened == nil then Test.skip("no pty: " .. why) end
  local caller = assert(opened)
  local calls = 0
  local result, run_why = TermRelay.run({ "/bin/sh", "-c", "stty -a; printf done" }, { timeout_ns = Clock.seconds(10) },
    { input = caller.slave, output = caller.slave, error = caller.slave, cooked = false, tick = function(): string
      calls = calls + 1
      return "[" .. tostring(calls) .. "]"
    end })
  local seen: mut {string} = {}
  while true do
    local ready, _ = Poll.readable(caller.master, Clock.ms(200))
    if not ready then break end
    local part, _ = sys.read(caller.master, 4096)
    if part == nil or part == "" then break end
    seen[#seen + 1] = part
  end
  assert(sys.close(caller.slave))
  assert(sys.close(caller.master))
  local text = table.concat(seen)
  assert(result ~= nil and result.code == 0, tostring(run_why) .. ": " .. text)
  assert(text:find("-icanon", 1, true) ~= nil, "the program's pty starts uncooked: " .. text)
  assert(calls >= 2 and text:find("[1]", 1, true) ~= nil, text)
  local done = assert(text:find("done", 1, true), text)
  local last = assert(text:find("[" .. tostring(calls) .. "]", 1, true), text)
  assert(last > done, "the last tick comes after the program's last output: " .. text)
end
