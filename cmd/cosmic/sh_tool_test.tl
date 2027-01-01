--- `cosmic sh` on a terminal: the keys that change a line, Tab, the lines before, and Ctrl-C; and what a signal leaves. It
--- starts this program, so it needs `tool`.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local termios = require("internal.build.termios_fixture")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" }, grants = { { path = "o/bin", letters = "rx" } } }

--- `cosmic sh` in `dir` on a terminal; a worker with no terminal to give skips the test.
local function start(dir: string): Child.PtyStart
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(probe)
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local env: {string: string} = { TERM = "xterm", PS1 = "% ", PWD = dir, XDG_CONFIG_HOME = dir }
  local program = Test.cosmic({ "sh" }, { timeout_ns = Child.FOREVER, cwd = dir, env = env })
  return assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 24, columns = 80 }))
end

--- Types each of `turns` once the terminal `master` has shown what it waits for, after what the turn before waited for:
--- all that was shown.
local function typed(master: integer, turns: {{after: string, keys: string}}): string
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
  return shown
end

--- How the shell ended, once `before` has looked at its terminal. What it wrote is read first: macOS holds a program that
--- ends until its terminal has taken all of it.
local function ended(on: Child.PtyStart, before?: function()): Child.Result
  while true do
    assert(Poll.readable(on.master, Clock.seconds(20)), "the shell did not end")
    local part, _ = sys.read(on.master, 4096)
    if part == nil or part == "" then break end
  end
  local result = assert(on.child:wait())
  if before ~= nil then before() end
  assert(sys.close(on.master))
  return result
end

--- The folder in which a shell starts has the name that `PWD` says if that is a link to it, and not the one that was bound.
local function test_the_name_of_the_first_directory(tmp: string)
  local real = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(real .. "/a"))
  assert(Fs.symlink("a", real .. "/link"))
  assert(Directory.bind(real .. "/a", real .. "/new"))
  local function says(cwd: string, pwd: string): string
    local program = Test.cosmic({ "sh", "-c", "pwd; echo $PWD" }, { timeout_ns = Clock.seconds(60), cwd = cwd, env = { PWD = pwd }, stdout = "capture" })
    return assert(assert(Child.run(program.argv, program.options)).stdout)
  end
  assert(says(real .. "/a", real .. "/link") == real .. "/link\n" .. real .. "/link\n")
  assert(says(real .. "/new", real .. "/a") == real .. "/new\n" .. real .. "/new\n")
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
    { after = "^C", keys = "" },
    { after = "% ", keys = "echo =$?=\r" },
    { after = "\n\27[?2004l=130=\r\n", keys = "" },
    -- A program has the terminal as it is without the editor: it echoes, and gives a line at its end.
    { after = "% ", keys = "read line; echo \"=$line=\"\r" },
    { after = "\n\27[?2004l", keys = "given\n" },
    { after = "given\r\n=given=\r\n", keys = "" },
    { after = "% ", keys = "exit 7\r" },
  })
  assert(ended(on).code == 7)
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
  assert(ended(on, function()
    assert(termios.same(assert(sys.tcgetattr(on.master)), fresh, system), "the terminal was not put back")
  end).signal == sys.SIGHUP)
end

--- What ends a line and a program at the terminal leaves the shell at its prompt: Ctrl-C while a program runs, and a
--- signal sent to the shell. Both run the trap that there is.
local function test_an_interrupt_leaves_the_prompt()
  local on = start(Fs.temp_dir())
  for _ = 1, 5 do
    typed(on.master, { { after = "% ", keys = "/bin/sh -c 'echo on; exec sleep 9'\r" }, { after = "\27[?2004lon\r\n", keys = "\3" } })
  end
  typed(on.master, { { after = "% ", keys = "typed" }, { after = "% typed", keys = "" } })
  assert(sys.kill(on.child.pid, sys.SIGINT))
  typed(on.master, {
    { after = "% ", keys = "trap 'echo caught' INT\r" },
    { after = "\27[?2004l", keys = "" },
    { after = "% ", keys = "x\3" },
    { after = "^C", keys = "" },
    { after = "caught\r\n", keys = "" },
    { after = "% ", keys = "echo =$?=\r" },
    { after = "=130=\r\n", keys = "" },
    -- What is pasted is text, also a key alone after the end of a line.
    { after = "% ", keys = "\27[200~echo a\n\4echo b\n\27[201~" },
    { after = "\27[?2004la\r\n", keys = "" },
    { after = "\27[?2004lb\r\n", keys = "" },
    { after = "% ", keys = "trap 'exit 3' INT\r" },
    { after = "\27[?2004l", keys = "" },
    { after = "% ", keys = "\3" },
  })
  assert(ended(on).code == 3)
end

--- What is typed ahead of a command is the command's, and what a job writes beside the prompt begins each row.
local function test_a_command_has_what_was_typed_ahead()
  local on = start(Fs.temp_dir())
  typed(on.master, {
    { after = "% ", keys = "/bin/sh -c 'read v; echo =$v='\rone\r" },
    { after = "=one=\r\n", keys = "" },
    { after = "% ", keys = "read v; echo =$v=\rtwo\r" },
    { after = "=two=\r\n", keys = "" },
    { after = "% ", keys = "(sleep 0.5; printf 'a\\nb\\n') &\r" },
    { after = "a\r\nb\r\n", keys = "exit\r" },
  })
  assert(ended(on).code == 0)
end

--- `read -s` shows nothing of what is typed, knows Backspace and Ctrl-U, and leaves the terminal as it was, also where
--- Ctrl-C ends it.
local function test_what_is_read_in_secret_is_not_shown()
  local on = start(Fs.temp_dir())
  local shown = typed(on.master, {
    { after = "% ", keys = "read -s -p 'key: ' v; echo \"=${v%ret}=\"\r" },
    { after = "\27[?2004lkey: ", keys = "\28\26\21wrong\21hidreu\127t\r" },
    { after = "=hid=\r\n", keys = "" },
    { after = "% ", keys = "read -s -n 1 -p 'one: ' v; echo \"=$v$v=\"\r" },
    { after = "\27[?2004lone: ", keys = "x" },
    { after = "=xx=\r\n", keys = "" },
    -- A key that is no letter is what it sends.
    { after = "% ", keys = "read -r -s -n 1 -p 'one: ' v; read -r -s -n 2 w; [ \"$v$w\" = $'\\e[A' ] && echo up=$?\r" },
    { after = "\27[?2004lone: ", keys = "\27[A" },
    { after = "up=0\r\n", keys = "" },
    { after = "% ", keys = "read -s -p 'key: ' v\r" },
    { after = "\27[?2004lkey: ", keys = "hidret\3" },
    { after = "% ", keys = "echo =$?=; read v; echo \"=$v=\"\r" },
    { after = "=130=\r\n", keys = "seen\n" },
    { after = "seen\r\n=seen=\r\n", keys = "" },
    -- A signal that ends a program at its question leaves the terminal as it was.
    { after = "% ", keys = "timeout 2 cosmic -e 'local _, _ = require(\"cosmic.terminal\").secret(\"key: \")'; echo =$?=; read v; echo \"=$v=\"\r" },
    { after = "\27[?2004lkey: ", keys = "" },
    { after = "=124=\r\n", keys = "shown\n" },
    { after = "shown\r\n=shown=\r\n", keys = "" },
    { after = "% ", keys = "echo given | (read -s v; echo \"=$v=\")\r" },
    { after = "=given=\r\n", keys = "" },
    { after = "% ", keys = "exit 7\r" },
  })
  assert(ended(on).code == 7)
  assert(shown:find("hidre", 1, true) == nil and shown:find("wrong", 1, true) == nil, ("%q"):format(shown))
end

--- With `--inferno` the shell is Inferno's, from the command line and from `sh` in either shell.
local function test_inferno_is_a_shell_of_sh()
  local dir = Fs.temp_dir()
  local on = start(dir)
  typed(on.master, {
    { after = "% ", keys = "cosmic sh --inferno -c 'x=(a b); echo $#x $*' q r\r" },
    { after = "\n\27[?2004l2 q r\r\n", keys = "" },
    { after = "% ", keys = "sh --inferno -c 'x=(a b); sh --inferno -c {echo $#x}'\r" },
    { after = "\n\27[?2004l2\r\n", keys = "" },
    { after = "% ", keys = "cosmic sh --inferno --help | grep -c 'flow is commands that take blocks'\r" },
    { after = "\n\27[?2004l1\r\n", keys = "" },
    { after = "% ", keys = "sh --inferno -i -c 'echo hi'\r" },
    { after = "\n\27[?2004lhi\r\n", keys = "" },
    { after = "% ", keys = "sh -e --inferno\r" },
    { after = "--inferno stands first", keys = "" },
    { after = "% ", keys = "exit 7\r" },
  })
  assert(ended(on).code == 7)
end

--- Each shell begins with the lines of a file, but one that is given names keeps to those.
local function test_a_file_has_the_names_of_each_shell()
  local dir = Fs.temp_dir()
  assert(Fs.mkdirs(dir .. "/a b"))
  assert(Fs.mkdirs(dir .. "/config/cosmic"))
  assert(Fs.write(dir .. "/a b/f", "text\n"))
  local function prints(words: {string}, text: string)
    local program = Test.cosmic(words, { timeout_ns = 20000000000, cwd = dir, env = { XDG_CONFIG_HOME = dir .. "/config" }, stdout = "capture", stderr = "stdout" })
    local result = assert(Child.run(program.argv, program.options))
    assert(result.stdout == text, result.stdout)
  end
  local file = dir .. "/config/cosmic/namespace"
  prints({ "sh", "-c", "ls n" }, "ls: n: No such file or directory\n")
  assert(Fs.write(file, "# names\n\nbind '" .. dir .. "/a b' '" .. dir .. "/n/it''s' # one\n"))
  prints({ "sh", "-c", "cat n/*/f; ls n" }, "text\nit's\n")
  prints({ "sh", "--inferno", "-c", "cat n/*/f" }, "text\n")
  prints({ "sh", "-c", "(unmount n/it\\'s; cosmic sh -c 'ls n'); cosmic sh -c 'ls n'" }, "ls: n: No such file or directory\nit's\n")
  -- The names of both directories.
  assert(Fs.mkdirs(dir .. "/more"))
  assert(Fs.write(dir .. "/more/g", "more\n"))
  assert(Fs.write(file, "bind '" .. dir .. "/a b' " .. dir .. "/n\nbind -bc " .. dir .. "/more " .. dir .. "/n\n"))
  prints({ "sh", "-c", "ls n; cat n/g" }, "f\ng\nmore\n")
  assert(Fs.write(file, "ls /\nbind a /b\nbind 'a /b\nbind /nope-1 /b\nmount a://b /c\nbind '" .. dir .. "/a b' " .. dir .. "/n"))
  local at = "sh: " .. file .. ":"
  prints({ "sh", "-c", "echo $?; cat n/f" }, at .. "1: a line begins with bind, mount or unmount, not `ls`\n" ..
      at .. "2: `a` is not an absolute path: begin it with /\n" .. at .. "3: a quote has no end\n" ..
      "bind: /nope-1 at /b: No such file or directory\n" .. at .. "4: this line failed\n" ..
      "mount: a://b: the address is not a URL with tcp://, ws:// or wss://\n" .. at .. "5: this line failed\n0\ntext\n")
end

--- Listens in `dir` at a socket that gives no answer, which a line of the file waits for.
local function silent(dir: string, line: string): Net.Listener
  unix_socket.skip_if_refused(dir)
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.write(dir .. "/cosmic/namespace", "mount " .. dir .. "/s /n\n" .. line .. "\n"))
  return assert(Net.listen(Net.unix(dir .. "/s")))
end

local function test_a_signal_ends_a_wait_for_the_names()
  local dir = Fs.temp_dir()
  for _, case in ipairs({ { signal = sys.SIGINT, line = "bind /n/x /y" }, { signal = sys.SIGTERM, line = "bind /n/x /y" }, { signal = sys.SIGINT, line = "mount /s /n/x/y" } }) do
    local signal = case.signal
    local _, _ = Fs.remove(dir .. "/s")
    local listener <close> = silent(dir, case.line)
    local program = Test.cosmic({ "sh", "-c", "echo ran" }, { timeout_ns = 20000000000, cwd = dir, env = { XDG_CONFIG_HOME = dir }, stdout = "capture" })
    local child <close> = assert(Child.start(program.argv, program.options))
    local _ <close> = assert(listener:accept(Clock.seconds(20)))
    assert(sys.kill(child.pid, signal))
    local result = assert(child:wait())
    assert(result.stdout == "" and (if signal == sys.SIGINT then result.code == 130 else result.signal == signal end), tostring(result.code))
  end
end

local function test_ctrl_c_ends_a_wait_for_the_names()
  local dir = Fs.temp_dir()
  local listener <close> = silent(dir, "bind /n/x /y")
  local on = start(dir)
  local _ <close> = assert(listener:accept(Clock.seconds(20)))
  typed(on.master, { { after = "", keys = "\3" }, { after = "% ", keys = "exit 7\r" } })
  assert(ended(on).code == 7)
end

--- A program has the mounts of the part of the shell that starts it, and its directory by the name there.
local function test_a_program_has_the_names_of_its_shell()
  local dir = Fs.temp_dir()
  assert(Fs.mkdirs(dir .. "/a/in"))
  assert(Fs.mkdirs(dir .. "/b"))
  assert(Fs.write(dir .. "/a/f", "text\n"))
  local function prints(words: {string}, text: string)
    local program = Test.cosmic(words, { timeout_ns = 20000000000, cwd = dir, stdout = "capture", stderr = "stdout" })
    local result = assert(Child.run(program.argv, program.options))
    assert(result.stdout == text, result.stdout)
  end
  prints({ "sh", "-c", "(bind a b; cosmic sh -c 'cat b/f; unmount b; ls b'; ls b); cosmic sh -c 'ls b'; echo end" }, "text\nf\nin\nend\n")
  prints({ "sh", "-c", "bind a r/a; bind r /; cd /a; cosmic sh -c 'pwd; ls . /; cosmic sh -c \"cat /a/f\"'" }, "/a\n.:\nf\nin\n\n/:\na\ntext\n")
  prints({ "sh", "--inferno", "-c", "@{pctl forkns; bind a b; cosmic sh -c 'ls b'}; bind a b | cat; cosmic sh -c 'ls b'; bind a b; cosmic sh -c 'cat b/f'" },
    "f\nin\ntext\n")
end

--- Each shell, and what it starts, has the programs and the services of the computer as files, and serves none of them.
local function test_a_shell_has_the_files_of_the_computer()
  local dir = Fs.temp_dir()
  unix_socket.skip_if_refused(dir)
  assert(Fs.mkdirs(dir .. "/config/cosmic"))
  assert(Fs.mkdirs(dir .. "/cosmic/srv"))
  local function prints(words: {string}, text: string)
    local env = { XDG_CONFIG_HOME = dir .. "/config", XDG_STATE_HOME = dir, TMPDIR = dir }
    local program = Test.cosmic(words, { timeout_ns = 20000000000, cwd = dir, env = env, stdout = "capture", stderr = "stdout" })
    local result = assert(Child.run(program.argv, program.options))
    assert(result.stdout == text, result.stdout)
  end
  local function program(name: string, text: string)
    assert(Fs.write(dir .. "/" .. name, text))
  end
  Poll.run(function()
    local notes <close> = assert(Directory.listen(Net.unix(dir .. "/cosmic/srv/notes.sock"), function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "today" } end } end
      if path ~= "today" then return nil end
      return { read = function(): string return "milk\n" end }
    end))
    prints({ "sh", "-c", "cat /n/*/today; cat /prog/self/ctl | grep -c .; ls / | grep -cx -e n -e prog" }, "milk\n1\n2\n")
    prints({ "sh", "--inferno", "-c", "cat /n/notes/today; ls /prog | grep -c README" }, "milk\n1\n")
    -- `self` is the program that asks, and a program of the system passes the files on.
    program("self.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
print(Fs.read("//prog/self/ctl")! == tostring(sys.getpid()) .. "\n", sys.getenv("COSMIC_VOLUMES"))
]])
    prints({ "sh", "-c", "cosmic self.tl; env cosmic self.tl" }, "true\tnil\ntrue\tnil\n")
    -- A link and a `..` lead there too, and so does a name from the root.
    program("ways.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local way = ...
if way == "root" then assert(sys.chdir("/")) end
if way == "root" then way = "n/notes/today" end
print(Fs.read(way)!, sys.getenv("COSMIC_VOLUMES"))
]])
    assert(sys.symlink("/n/notes", dir .. "/link"))
    assert(sys.symlink("link", dir .. "/again"))
    for _, way in ipairs({ "link/today", "again/today", dir .. "/again/today", "/.." .. dir .. "/../../../../../../../../../../n/notes/today", "root" }) do
      prints({ "sh", "-c", "cosmic ways.tl " .. way }, "milk\n\tnil\n")
    end
    program("none.tl", [[
local sys = require("cosmic.sys")
local there, _, errno = sys.stat("none/../n")
print(there, errno == sys.ENOENT, sys.getenv("COSMIC_VOLUMES") ~= nil)
assert(sys.chdir("/"))
print(sys.readdir(".")!["prog"])
]])
    prints({ "sh", "-c", "cosmic none.tl" }, "nil\ttrue\ttrue\ndir\n")
    -- What waits reaches the programs of a program that never looked, also with variables that it chose, and a start in them.
    program("starts.tl", [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local tool = sys.getenv("TOOL")!
local function run(words: {string}, cwd?: string)
  local dir = sys.getenv("TMPDIR")!
  local given = { HOME = dir, PATH = "/bin", TMPDIR = dir }
  local done = assert(Child.run({ tool, table.unpack(words) }, { timeout_ns = 20000000000, env = given, cwd = cwd, stdout = "capture", stderr = "stdout" }))
  local _, _ = Fs.stdout:write(done.stdout or "")
end
run({ "sh", "-c", "cat /n/notes/today" })
assert(sys.getenv("COSMIC_VOLUMES") ~= nil)
run({ "sh", "-c", "cat today" }, "/n/notes")
assert(sys.getenv("COSMIC_VOLUMES") == nil)
]])
    prints({ "sh", "-c", "TOOL=$(command -v cosmic) cosmic starts.tl" }, "milk\nmilk\n")
    -- The service itself says what it does not do.
    program("touch.tl", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local done, why = Fs.set_mtime("/n/notes/today", 1)
print(done, why ~= nil and why.errno == sys.EPERM)
]])
    prints({ "sh", "-c", "cosmic touch.tl" }, "nil\ttrue\n")
    -- A mount goes beside them.
    program("mounts.tl", [[
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
assert(Directory.bind("/n/notes", "/more"))
print(Fs.read("/more/today")! .. Fs.read("/n/notes/today")!)
]])
    prints({ "sh", "-c", "cosmic mounts.tl" }, "milk\nmilk\n\n")
    -- One that is started with fewer names keeps to those.
    prints({ "sh", "-c", "(unmount /n; cosmic sh -c 'ls /n; ls -d /prog')" }, "ls: /n: No such file or directory\n/prog\n")
    -- The lines of the person's file come after them.
    assert(Fs.write(dir .. "/config/cosmic/namespace", "unmount /prog\nbind /n/notes /n/more\n"))
    prints({ "sh", "-c", "ls /prog; cosmic sh -c 'cat /n/more/today'" }, "ls: /prog: No such file or directory\nmilk\n")
    notes:close()
  end)
  for _, name in ipairs(assert(Fs.list(dir))) do
    assert(name:find("^cosmic%-directory") == nil, name)
  end
end
