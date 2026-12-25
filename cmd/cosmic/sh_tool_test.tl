--- `cosmic sh` on a terminal: the keys that change a line, Tab, the lines before, and Ctrl-C; and what a signal leaves. It
--- starts this program, so it needs `tool`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local termios = require("internal.build.termios_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- `cosmic sh` in `dir` on a terminal; a worker with no terminal to give skips the test.
local function start(dir: string): Child.PtyStart
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(probe)
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local env: {string: string} = { TERM = "xterm", PS1 = "% ", PWD = dir }
  local program = Test.cosmic({ "sh" }, { timeout_ns = Child.FOREVER, cwd = dir, env = env })
  return assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 24, columns = 80 }))
end

--- Types each of `turns` once the terminal `master` has shown what it waits for, after what the turn before waited for.
local function typed(master: integer, turns: {{after: string, keys: string}})
  local shown, seen = "", 1
  for _, turn in ipairs(turns) do
    while true do
      local _, stop = shown:find(turn.after, seen, true)
      if stop ~= nil then
        seen = stop + 1
        break
      end
      assert(Poll.readable(master, Clock.seconds(20)), ("%q is not in %q"):format(turn.after, shown:sub(seen)))
      -- Linux ends a terminal whose program is gone with EIO.
      local part, _ = sys.read(master, 4096)
      assert(part ~= nil and part ~= "", ("%q is not in %q"):format(turn.after, shown:sub(seen)))
      shown = shown .. part
    end
    assert(sys.write(master, turn.keys) == #turn.keys)
  end
end

--- A terminal's line is changed by keys and finished by Tab, one before comes back, and Ctrl-C drops one.
--- Before what a line writes, the marks of a paste go off (`\27[?2004l`).
local function test_a_terminal_has_the_keys_of_a_line_editor()
  local dir = Fs.temp_dir()
  assert(Fs.write(dir .. "/only one", "of the file\n"))
  local on = start(dir)
  typed(on.master, {
    { after = "% ", keys = "echo ac\27[Db\r" },
    { after = "\n\27[?2004labc\r\n", keys = "" },
    { after = "% ", keys = "cat onl\t\r" },
    { after = "\n\27[?2004lof the file\r\n", keys = "" },
    { after = "% ", keys = "\27[A\27[A\r" },
    { after = "\n\27[?2004labc\r\n", keys = "" },
    { after = "% ", keys = "dropped\3" },
    { after = "^C\r\n", keys = "" },
    { after = "% ", keys = "echo =$?=\r" },
    { after = "\n\27[?2004l=130=\r\n", keys = "" },
    -- A program has the terminal as it is without the editor: it echoes, and gives a line at its end.
    { after = "% ", keys = "read line; echo \"=$line=\"\r" },
    { after = "\n\27[?2004l", keys = "given\n" },
    { after = "given\r\n=given=\r\n", keys = "" },
    { after = "% ", keys = "exit 7\r" },
  })
  assert(assert(on.child:wait()).code == 7)
  assert(sys.close(on.master))
end

--- A signal at the prompt ends the shell, and the terminal has the modes that it began with.
local function test_a_signal_at_the_prompt_puts_the_terminal_back()
  local on = start(Fs.temp_dir())
  local new = assert(sys.openpty())
  local fresh = assert(sys.tcgetattr(new.slave))
  assert(sys.close(new.slave))
  assert(sys.close(new.master))
  typed(on.master, { { after = "% ", keys = "typed" }, { after = "% typed", keys = "" } })
  local system = assert(sys.uname()).sysname
  assert(not termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not raw")
  assert(sys.kill(on.child.pid, sys.SIGHUP))
  assert(assert(on.child:wait()).signal == sys.SIGHUP)
  assert(termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not put back")
  assert(sys.close(on.master))
end
