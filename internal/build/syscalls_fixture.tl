--- Test helpers for files and processes using raw [`cosmic.sys`] calls.

local sys = require("cosmic.sys")

local record syscalls_fixture
end

--- Opens `path` for writing, creating it, and returns the descriptor.
function syscalls_fixture.create(path: string): integer
  local fd, trouble = sys.open(path, sys.O_CREAT | sys.O_RDWR | sys.O_TRUNC, 420)
  assert(fd ~= nil, trouble)
  return fd
end

--- Returns true if process `pid` is gone (reaped or never existed), or false and the reason otherwise.
function syscalls_fixture.gone(pid: integer): boolean, string
  local alive, why, errno = sys.kill(pid, 0)
  if alive then return false, "process " .. tostring(pid) .. " is there" end
  if errno ~= sys.ESRCH then return false, tostring(why) end
  return true, ""
end

return syscalls_fixture
