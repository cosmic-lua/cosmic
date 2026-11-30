local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")

local function assert_terminal_refusal(child: Child.Handle?, trouble: string, slot: string)
  assert(child == nil)
  assert(trouble:find("terminal " .. slot, 1, true), trouble)
end

local pty = assert(sys.openpty())
assert(pty.master ~= pty.slave)
assert(sys.isatty(pty.master) and sys.isatty(pty.slave))
assert((assert(sys.fd_flags(pty.master))) & sys.FD_CLOEXEC ~= 0)
assert((assert(sys.fd_flags(pty.slave))) & sys.FD_CLOEXEC ~= 0)
local saved = assert(sys.tcgetattr(pty.slave))
local restored, restore_trouble, restore_errno = sys.tcsetattr(-1, saved)
assert(restored == false and restore_trouble ~= "" and restore_errno > 0)
assert(sys.tcraw(pty.slave))
assert((assert(sys.tcgetattr(pty.slave))) ~= saved)
assert(sys.tcsetattr(pty.slave, saved))
local returned = assert(sys.tcgetattr(pty.slave))
if returned ~= saved then
  -- A BSD kernel (macOS) sets PENDIN as a terminal leaves raw mode for
  -- canonical, so a restore differs from the state saved by that flag
  -- alone; a second round trip from the restored state must match it.
  assert(sys.tcraw(pty.slave))
  assert(sys.tcsetattr(pty.slave, returned))
  assert((assert(sys.tcgetattr(pty.slave))) == returned)
end
assert(sys.setwinsize(pty.master, 37, 111))
local size = assert(sys.winsize(pty.slave))
assert(size.rows == 37 and size.columns == 111)
assert(sys.tcraw(pty.slave))
local bytes = "a\0\3\n\27[31m"
assert((assert(sys.write(pty.master, bytes))) == #bytes)
assert(Poll.readable(pty.slave, Clock.seconds(5)))
assert((assert(sys.read(pty.slave, 100))) == bytes)
assert((assert(sys.write(pty.slave, bytes))) == #bytes)
assert(Poll.readable(pty.master, Clock.seconds(5)))
assert((assert(sys.read(pty.master, 100))) == bytes)
assert((assert(sys.write(pty.master, "discard-me"))) == 10)
assert(sys.tcflush(pty.slave))
local readable, why = Poll.readable(pty.slave, Clock.ms(20))
assert(not readable and why.kind == "timeout")
-- One queue at a time: input names what was typed, not what was written.
assert((assert(sys.write(pty.master, "typed"))) == 5)
assert(sys.tcflush(pty.slave, "input"))
local typed, typed_why = Poll.readable(pty.slave, Clock.ms(20))
assert(not typed and typed_why.kind == "timeout")
assert((assert(sys.write(pty.slave, "sent"))) == 4)
assert(sys.tcflush(pty.slave, "input"))
assert(Poll.readable(pty.master, Clock.seconds(5)))
assert((assert(sys.read(pty.master, 100))) == "sent")
assert(sys.setwinsize(pty.master, 43, 132))
size = assert(sys.winsize(pty.slave))
assert(size.rows == 43 and size.columns == 132)
assert(sys.tcsetattr(pty.slave, saved))
assert(sys.close(pty.slave))
assert(sys.close(pty.master))

if arg[1] == "session" then
  pty = assert(sys.openpty())
  assert(sys.controlling_terminal(pty.slave))
  assert((assert(sys.getpgid(0))) == sys.getpid())
  local tty = assert(sys.open("/dev/tty", sys.O_RDWR))
  assert(sys.isatty(tty))
  assert(sys.close(tty))
  assert(sys.close(pty.slave))
  -- Closing the master sends SIGHUP to our session; exit owns its close.
  print("pty: PASS")
  sys.exit(0)
elseif arg[1] == "inherited" then
  -- Started by the test of start_on_pty, with a terminal of its own on one
  -- of its standard streams, which the pty's streams do not replace.
  local program = { "/bin/sh", "-c", "exit 0" }
  local case = arg[2]
  local streams: {integer} = { 1 }
  local opts: Child.Options = { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } } }
  local slot = "stdio[0]"
  if case == "stderr" then
    streams, slot = { 0, 1 }, "stdio[2]"
  elseif case == "alias" then
    -- stderr is stdout's, which is the terminal this process holds.
    streams, slot, opts = { 0 }, "stdio[1]", { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } }, stderr = "stdout" }
  end
  local child, refusal = Child.start_on_pty(program, opts, { streams = streams })
  assert(child == nil, "a terminal this process holds reached a policy child")
  assert_terminal_refusal(nil, tostring(refusal), slot)
  print("inherited: PASS")
  sys.exit(0)
else
  local script_path = assert(arg[0], "this script is run by a path")
  local session = assert(Child.run({ assert(Proc.executable()), script_path, "session" },
    { process_group = false, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(10) }))
  assert(session.ok, session.stderr)
  assert((assert(session.stdout)):find("pty: PASS", 1, true))
  do
    -- The pty is the child's own terminal, as the start that opens one makes it: the
    -- shell holds it on every standard stream and as its controlling terminal.
    local on_pty = assert(Child.start_on_pty({ "/bin/sh", "-c",
      "test -t 0 && test -t 1 && test -t 2 && printf controlling-terminal >/dev/tty" }, { timeout_ns = Child.FOREVER },
      { streams = { 0, 1, 2 }, keep_slave = true }))
    -- The slave stays open until the output is read: macOS drops what the
    -- master has not read when the last slave descriptor closes.
    assert(Poll.readable(on_pty.master, Clock.seconds(5)))
    assert((assert(sys.read(on_pty.master, 100))) == "controlling-terminal")
    assert((assert(on_pty.child:wait())).code == 0)
    assert(sys.close(on_pty.slave))
    assert(sys.close(on_pty.master))

    pty = assert(sys.openpty())
    for number = 0, 2 do
      local options: Child.Options = { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } },
        stdin = if number == 0 then pty.slave else "null" end,
        stdout = if number == 1 then pty.slave else "null" end,
        stderr = if number == 2 then pty.slave else "null" end }
      local child, trouble = Child.start({ "/bin/sh", "-c", "exit 0" }, options)
      assert_terminal_refusal(child, tostring(trouble), "stdio[" .. tostring(number) .. "]")
    end
    local child, trouble = Child.start({ "/bin/sh", "-c", "exit 0" }, { timeout_ns = Child.FOREVER,
      policy = { grants = { { profile = "system" } } },
      stdin = "null", stdout = "null", stderr = "null", fds = { [3] = pty.slave } })
    assert_terminal_refusal(child, tostring(trouble), "fds[3]")
    assert(sys.close(pty.slave))
    assert(sys.close(pty.master))

    -- The one start that gives a policy's child a terminal opens the pty
    -- itself, so a terminal the caller holds reaches the child by no
    -- entry point: not as stdio or on another descriptor through
    -- Child.start (refused above), and not through this either.
    local real = assert(sys.openpty())
    local program = { "/bin/sh", "-c", "test -t 0 && test -t 1 && test -t 2 && printf held-terminal" }
    -- Started in the root, which the profile lets a program read: a shell in
    -- a directory it does not grant prints a getcwd error on macOS.
    local held_policy: Child.Options = { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } }, cwd = "/" }
    local function refused_on_pty(opts: Child.Options, streams: {integer}, slot: string)
      local held: Child.Options = { env = opts.env, stdin = opts.stdin, input = opts.input, stdout = opts.stdout,
        stderr = opts.stderr, fds = opts.fds, capture_limit = opts.capture_limit, process_group = opts.process_group,
        timeout_ns = opts.timeout_ns, sandbox = opts.sandbox, policy = held_policy.policy, cwd = held_policy.cwd }
      local started, refusal = Child.start_on_pty(program, held, { streams = streams })
      assert(started == nil)
      assert_terminal_refusal(nil, tostring(refusal), slot)
    end
    refused_on_pty({ timeout_ns = Child.FOREVER, stdin = real.slave }, { 1 }, "stdio[0]")
    refused_on_pty({ timeout_ns = Child.FOREVER, stdout = real.slave }, { 0 }, "stdio[1]")
    refused_on_pty({ timeout_ns = Child.FOREVER, stderr = real.slave }, { 0 }, "stdio[2]")
    refused_on_pty({ timeout_ns = Child.FOREVER, stdout = "null", stderr = "null", fds = { [3] = real.slave } },
      { 0 }, "fds[3]")
    local also, also_why = pcall(function()
      local _, _ = Child.start_on_pty(program, { timeout_ns = Child.FOREVER, stdin = real.slave }, { streams = { 0 } })
    end)
    assert(not also and tostring(also_why):find("takes no stdin, input, stdout or stderr of its own", 1, true) ~= nil,
      tostring(also_why))

    -- A stream not on the pty that is this process's own terminal, which no
    -- option names: the refusal looks at the descriptor the child would get.
    local function inherited(case: string, opts: Child.Options)
      local started: Child.Options = { env = opts.env, cwd = opts.cwd, stdin = opts.stdin, input = opts.input,
        stdout = opts.stdout, stderr = opts.stderr, fds = opts.fds, capture_limit = opts.capture_limit,
        process_group = opts.process_group, sandbox = opts.sandbox, policy = opts.policy,
        timeout_ns = Clock.seconds(20) }
      local ran = assert(Child.run({ assert(Proc.executable()), script_path, "inherited", case }, started))
      local said = "code " .. tostring(ran.code) .. " signal " .. tostring(ran.signal) ..
        " stderr " .. tostring(ran.stderr) .. " stdout " .. tostring(ran.stdout)
      local stdout = ran.stdout
      if not ran.ok or (stdout ~= nil and not stdout:find("inherited: PASS", 1, true)) then
        error(said, 0)
      end
    end
    inherited("stdin", { timeout_ns = Child.FOREVER, stdin = real.slave, stdout = "capture", stderr = "capture" })
    inherited("stderr", { timeout_ns = Child.FOREVER, stdin = "null", stdout = "capture", stderr = real.slave })
    inherited("alias", { timeout_ns = Child.FOREVER, stdin = "null", stdout = real.slave, stderr = "capture" })
    assert(sys.close(real.slave))
    assert(sys.close(real.master))

    local started = assert(Child.start_on_pty(program, held_policy, { streams = { 0, 1, 2 }, rows = 30, columns = 90, keep_slave = true }))
    assert(Poll.readable(started.master, Clock.seconds(5)))
    local held_said = assert(sys.read(started.master, 100))
    assert(held_said == "held-terminal", string.format("the child wrote %q", held_said))
    assert((assert(started.child:wait())).code == 0)
    assert(sys.close(started.slave))
    assert(sys.close(started.master))

    -- Only the streams named are the pty: stdout on it, stdin none (so no
    -- controlling terminal), stderr a pipe of its own.
    local mixed = assert(Child.start_on_pty({ "/bin/sh", "-c",
      "test -t 1 && ! test -t 0 && ! test -t 2 && printf out && printf err >&2" },
      { timeout_ns = Child.FOREVER, policy = { grants = { { profile = "system" } } }, cwd = "/", stdin = "null", stderr = "capture" }, { streams = { 1 }, keep_slave = true }))
    assert(Poll.readable(mixed.master, Clock.seconds(5)))
    assert((assert(sys.read(mixed.master, 100))) == "out")
    local done = assert(mixed.child:wait())
    assert(done.code == 0 and done.stderr == "err", tostring(done.stderr))
    assert(sys.close(mixed.slave))
    assert(sys.close(mixed.master))

    -- A verb that reads standard input refuses a terminal rather than wait
    -- for an end that never comes (`cosmic hash` with no file, on a pty).
    local verb = assert(Child.start_on_pty({ assert(Proc.executable()), "hash" },
      { timeout_ns = Clock.seconds(30), stdout = "capture", stderr = "capture" }, { streams = { 0 } }))
    local refused = assert(verb.child:wait(Clock.seconds(30)))
    assert(sys.close(verb.master))
    assert(refused.code == 5, tostring(refused.code) .. " " .. tostring(refused.stderr))
    assert(refused.stderr ~= nil and refused.stderr:find("standard input is a terminal", 1, true) ~= nil,
      tostring(refused.stderr))
    assert(refused.stdout == "", tostring(refused.stdout))
  end
end
print("pty: PASS")
