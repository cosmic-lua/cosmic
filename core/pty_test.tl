local sys = require("cosmic.sys")
local Test = require("cosmic.test")

local function value_failure(value: any, trouble?: string, errno?: integer)
  assert(value == nil)
  assert(trouble ~= nil and trouble ~= "")
  assert(errno ~= nil and errno > 0)
end

local function effect_failure(value: boolean, trouble?: string, errno?: integer)
  assert(value == false)
  assert(trouble ~= nil and trouble ~= "")
  assert(errno ~= nil and errno > 0)
end

local function test_terminal_failures_keep_their_declared_shapes()
  do
    local got, got_why, got_errno = sys.tcgetattr(-1)
    value_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.winsize(-1)
    value_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcraw(-1)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcsilent(-1, "keys")
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcflush(-1)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcflush(-1, "input")
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcflush(-1, "output")
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.setwinsize(-1, 24, 80)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.controlling_terminal(-1)
    effect_failure(got, got_why, got_errno)
  end
end

local function test_terminal_degenerate_arguments_raise()
  Test.raises(function() local _, _ = sys.tcsetattr(-1, "") end)
  Test.raises(function() local _, _ = sys.setwinsize(-1, -1, 80) end)
  Test.raises(function() local _, _ = sys.setwinsize(-1, 24, 65536) end)
  Test.raises(function() local _, _ = sys.tcgetattr(0x100000000) end)
  Test.raises(function() local _, _ = sys.tcraw(0x100000000) end)
  Test.raises(function() local _, _ = sys.tcraw(-1, "sideways") end)
  Test.raises(function() local _, _ = sys.tcsilent(0x100000000) end)
  Test.raises(function() local _, _ = sys.tcsilent(-1, "sideways") end)
  Test.raises(function() local _, _ = sys.tcflush(0x100000000) end)
  Test.raises(function() local _, _ = sys.tcflush(-1, "sideways") end)
  Test.raises(function() local _, _ = sys.winsize(0x100000000) end)
  Test.raises(function() local _, _ = sys.setwinsize(0x100000000, 24, 80) end)
  Test.raises(function() local _, _ = sys.controlling_terminal(0x100000000) end)
end

local function test_non_terminal_is_refused_without_changing_session(tmp: string)
  local fd = assert(sys.open(tmp .. "/ordinary", sys.O_CREAT | sys.O_RDWR, 384))
  local group = assert(sys.getpgid(0))
  do
    local got, got_why, got_errno = sys.tcgetattr(fd)
    value_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.winsize(fd)
    value_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcraw(fd)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.tcflush(fd)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.setwinsize(fd, 24, 80)
    effect_failure(got, got_why, got_errno)
  end
  do
    local got, got_why, got_errno = sys.controlling_terminal(fd)
    effect_failure(got, got_why, got_errno)
  end
  assert(sys.getpgid(0) == group)
  assert(sys.close(fd))
end

-- Successful pty preparation is a trusted caller operation, before a
-- policy holds it. The CI driver's unsandboxed self-driven fixture checks
-- its round trips; here the worker may instead refuse access to devices.
local function test_openpty_returns_owned_descriptors_or_a_runtime_refusal()
  local pty, trouble, errno = sys.openpty()
  if pty == nil then
    value_failure(pty, trouble, errno)
  else
    assert(pty.master ~= pty.slave)
    assert(sys.isatty(pty.master) and sys.isatty(pty.slave))
    assert((assert(sys.fd_flags(pty.master)) & sys.FD_CLOEXEC) ~= 0)
    assert((assert(sys.fd_flags(pty.slave)) & sys.FD_CLOEXEC) ~= 0)
    assert(sys.close(pty.slave))
    assert(sys.close(pty.master))
  end
end

local function test_ttyname_names_a_slave_and_refuses_a_descriptor_that_is_none(tmp: string)
  local fd = assert(sys.open(tmp .. "/ordinary", sys.O_CREAT | sys.O_RDWR, 384))
  do
    local got, got_why, got_errno = sys.ttyname(fd)
    value_failure(got, got_why, got_errno)
  end
  assert(sys.close(fd))
  Test.raises(function() local _, _ = sys.ttyname(0x100000000) end)
  local pty, _ = sys.openpty()
  if pty == nil then Test.skip("this worker has no pty devices to open") end
  assert(pty)
  local name = assert(sys.ttyname(pty.slave))
  assert(name:sub(1, 5) == "/dev/", name)
  local again = assert(sys.open(name, sys.O_RDWR | sys.O_NOCTTY))
  assert(sys.isatty(again))
  assert(sys.close(again))
  assert(sys.close(pty.slave))
  assert(sys.close(pty.master))
end
