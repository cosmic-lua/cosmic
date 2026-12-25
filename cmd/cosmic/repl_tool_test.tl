--- `cosmic repl` on a terminal: its line is colored as it is typed, its values as they are printed, and the terminal is
--- left as it was, by a signal too. It starts this program, so it needs `tool`.

local Child = require("cosmic.child")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local termios = require("internal.build.termios_fixture")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

--- `cosmic repl` with `env`; a worker with no terminal to give skips the test.
local function start(env: {string: string}): Child.PtyStart
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(probe)
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local program = Test.cosmic({ "repl" }, { env = env, timeout_ns = Child.FOREVER })
  return assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 24, columns = 80 }))
end

--- What the program writes until `want` is a part of it, or its end.
local function until_shown(master: integer, want: string): string
  local said = ""
  while said:find(want, 1, true) == nil do
    assert(Poll.readable(master))
    -- Linux ends a terminal whose program is gone with EIO.
    local part, _ = sys.read(master, 4096)
    if part == nil or part == "" then break end
    said = said .. part
  end
  assert(said:find(want, 1, true) ~= nil, ("%q is not in %q"):format(want, said))
  return said
end

--- An entry prints with the marks of a paste off (`\27[?2004l`), and the next prompt turns them on.
local function test_a_line_and_its_value_are_colored()
  local on = start({ TERM = "xterm" })
  local new = assert(sys.openpty())
  local fresh = assert(sys.tcgetattr(new.slave))
  assert(sys.close(new.slave))
  assert(sys.close(new.master))
  local _ = until_shown(on.master, "> \r\27[2C")
  local system = assert(sys.uname()).sysname
  assert(not termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not raw")
  assert(sys.write(on.master, "{ n = 12 }\r"))
  local said = until_shown(on.master, "\r\n\27[?2004l{ n \27[90m=\27[0m \27[36m12\27[0m }\r\n")
  assert(said:find("> { n \27[90m=\27[0m \27[36m12\27[0m }", 1, true) ~= nil, said)
  -- What has no line end stays: the next prompt goes on in a row of its own.
  assert(sys.write(on.master, 'local _, _ = Fs.stdout:write("p")\r'))
  local _ = until_shown(on.master, "\r\n\27[?2004lp\27[?2004h" .. (" "):rep(80) .. "\r\r\27[J> ")
  assert(sys.write(on.master, "for\3\27[A\27[A\4\21\4"))
  local _ = until_shown(on.master, "^C")
  local done = assert(on.child:wait())
  assert(done.code == 0)
  assert(sys.close(on.master))
end

local function test_no_color_leaves_the_text_plain()
  local on = start({ TERM = "xterm", NO_COLOR = "1" })
  assert(sys.write(on.master, "{ n = 12 }\r"))
  -- With the prompt after it: a key that comes sooner is for what runs.
  local _ = until_shown(on.master, "\r\n\27[?2004l{ n = 12 }\r\n\27[?2004h" .. (" "):rep(80) .. "\r\r\27[J> ")
  assert(sys.write(on.master, "\4"))
  assert(assert(on.child:wait()).code == 0)
  assert(sys.close(on.master))
end

--- The modes of the terminal are those of a new one once the program is gone, however it went.
local function test_a_signal_leaves_the_terminal_as_it_was()
  local on = start({ TERM = "xterm" })
  local new = assert(sys.openpty())
  local fresh = assert(sys.tcgetattr(new.slave))
  assert(sys.close(new.slave))
  assert(sys.close(new.master))
  local _ = until_shown(on.master, "> \r\27[2C")
  local system = assert(sys.uname()).sysname
  assert(not termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not raw")
  assert(sys.kill(on.child.pid, sys.SIGTERM))
  local done = assert(on.child:wait())
  assert(done.signal == sys.SIGTERM, tostring(done.signal))
  assert(termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not put back")
  assert(sys.close(on.master))
end
