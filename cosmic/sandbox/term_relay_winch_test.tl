--- The pty relay (cosmic/sandbox/term_relay.tl) on a pty pair of the test's making as the caller's terminal: a
--- SIGWINCH passes the caller's new window size on to the program.

local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local TermRelay = require("cosmic.sandbox.term_relay")
local sys = require("cosmic.sys")

--- The system's shell and stty, which the program is.
Test.policy{ env = { "TMPDIR" }, profiles = { "system" } }

--- A SIGWINCH to the relay passes the caller's new window size to the
--- program's pty: once the program has said its first size, a watch
--- asked at each turn of the relay's loop resizes the caller's terminal and
--- signals the relay, then, turns later, lets the program ask its size again.
local function test_a_sigwinch_passes_the_new_window_size_on()
  -- TODO: run this on Linux workers too, once a test policy can grant a pty (as
  -- cosmic/sandbox/term_relay_backpressure_test.tl's TODO says): a sandboxed worker has none, so it skips there.
  local opened, why = sys.openpty()
  if opened == nil then Test.skip("no pty: " .. why) end
  local caller = assert(opened)
  assert(sys.setwinsize(caller.master, 24, 80))
  local seen: mut {string} = {}
  --- What the caller's terminal has been shown, read without waiting.
  local function shown(): string
    while true do
      local ready = assert(sys.poll({ caller.master }, { sys.POLLIN }, 0))
      if ready[1] == 0 then break end
      local part, _ = sys.read(caller.master, 4096)
      if part == nil or part == "" then break end
      seen[#seen + 1] = part
    end
    return table.concat(seen)
  end
  local resized_at = 0
  local calls = 0
  local result, run_why = TermRelay.run({ "/bin/sh", "-c", "stty size; read x; stty size" },
    { timeout_ns = Clock.seconds(10) },
    { input = caller.slave, output = caller.slave, error = caller.slave, watches = { {
      wants = function(): integer, integer
        calls = calls + 1
        if resized_at == 0 and shown():find("24 80", 1, true) ~= nil then
          resized_at = calls
          assert(sys.setwinsize(caller.master, 40, 100))
          assert(sys.kill(sys.getpid(), sys.SIGWINCH))
        elseif resized_at ~= 0 and calls == resized_at + 2 then
          assert(sys.write(caller.master, "\n"))
        end
        return -1, 0
      end,
      ready = function(_: integer) end,
    } } })
  local text = shown()
  while true do
    local ready, _ = Poll.readable(caller.master, Clock.ms(200))
    if not ready then break end
    text = shown()
    if text:find("40 100", 1, true) ~= nil then break end
  end
  assert(sys.close(caller.slave))
  assert(sys.close(caller.master))
  assert(result ~= nil and result.code == 0, tostring(run_why) .. ": " .. text)
  local first = assert(text:find("24 80", 1, true), "the program started at the caller's size: " .. text)
  local after = assert(text:find("40 100", 1, true), "the new size reached the program: " .. text)
  assert(after > first, text)
end
