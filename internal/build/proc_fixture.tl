--- A made-up `/proc` for a test of what live processes hold ([`internal.cosmic.holders`]).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record proc_fixture
  --- Its process, past every id a kernel gives, as this process's own may be any of those.
  NO_PID: integer
end

proc_fixture.NO_PID = 99999999

--- A directory made in `tmp` in the shape of `/proc`, whose one process, [`proc_fixture.NO_PID`], runs `exe` where given
--- and has `open` open where given.
function proc_fixture.processes(tmp: string, exe?: string, open?: string): string
  local base = assert(Fs.scratch(tmp)).path
  local process = base .. "/" .. tostring(proc_fixture.NO_PID)
  assert(Fs.mkdirs(process .. "/fd"))
  if exe ~= nil then assert(sys.symlink(exe, process .. "/exe")) end
  if open ~= nil then assert(sys.symlink(open, process .. "/fd/3")) end
  return base
end

return proc_fixture
