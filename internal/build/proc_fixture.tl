--- A made-up `/proc` for a test of what live processes hold ([`internal.cosmic.holders`]).

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")

local record proc_fixture
  --- The fixture's process ID, above every ID a kernel assigns, because this process's own ID may be any of those.
  NO_PID: integer
end

proc_fixture.NO_PID = 99999999

--- Creates and returns a `/proc`-shaped directory in `tmp` with one process, [`proc_fixture.NO_PID`], running `exe`
--- if given and holding `open` open if given.
function proc_fixture.processes(tmp: string, exe?: string, open?: string): string
  local base = assert(Fs.scratch(tmp)).path
  local process = base .. "/" .. tostring(proc_fixture.NO_PID)
  assert(Fs.mkdirs(process .. "/fd"))
  if exe ~= nil then assert(sys.symlink(exe, process .. "/exe")) end
  if open ~= nil then assert(sys.symlink(open, process .. "/fd/3")) end
  return base
end

return proc_fixture
