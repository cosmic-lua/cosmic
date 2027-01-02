--- Starts a file run again after it compiled its program, so that the program does not keep the memory of the compiler.

local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local sys = require("cosmic.sys")
local Wasm = require("internal.cosmic.wasm")

local record begin_again
end

--- The environment variable that identifies the process started again by [`begin_again.run`].
local BUILT <const> = "COSMIC_RUN_BUILT"

--- Replaces this process (a file run that has just compiled its program) with a new one of the same program and the same
--- command line `argv`, which finds what was compiled and runs it. Otherwise the program keeps the memory of the compiler,
--- about 13 MiB, for as long as it runs. The new process has the same id and the descriptors that this one was started with.
--- Returns if this process was already started again this way, if `file`, the program's file, can be read only once (a named
--- pipe), or if it cannot start: the caller then runs the program itself.
function begin_again.run(file: string, argv: {string})
  if Env.get(BUILT) == tostring(Proc.pid()) then return end
  local status, _ = Fs.stat(file)
  if status == nil or status.kind ~= "file" then return end
  local relaunch, _ = Proc.relaunch()
  -- A core started on a database holds a descriptor of its own that it lets nobody hand on or ask about.
  if relaunch == nil or relaunch.database ~= nil then return end
  local arguments: mut {string} = { table.unpack(relaunch.argv) }
  if Wasm.here then
    local running, _ = Proc.executable()
    if running == nil then return end
    arguments = { running }
  end
  for _, argument in ipairs(argv) do
    arguments[#arguments + 1] = argument
  end
  local environment = Env.all()
  for name, value in pairs(relaunch.env) do
    environment[name] = value
  end
  environment[BUILT] = tostring(Proc.pid())
  -- With `fds`, exec closes every other descriptor, and the program can have been given some. Where a start needs no
  -- descriptor, as for a host program or in a page, exec alone keeps those.
  local fds: mut {integer: integer}? = nil
  if next(relaunch.fds) ~= nil and not Wasm.here then
    local given: mut {integer: integer} = {}
    local ours: mut {integer: boolean} = {}
    for number, fd in pairs(relaunch.fds) do
      given[number], ours[fd] = fd, true
    end
    for number = 3, 255 do
      if given[number] ~= nil or ours[number] == true then continue end
      local flags, _ = sys.fd_flags(number)
      if flags ~= nil and (flags & sys.FD_CLOEXEC) == 0 then given[number] = number end
    end
    fds = given
  end
  local _ = Proc.exec(arguments, { env = environment, fds = fds })
end

--- Removes the environment variable set by [`begin_again.run`], so that the program about to run does not see it.
function begin_again.started()
  if Env.get(BUILT) ~= nil then local _, _ = Env.set(BUILT) end
end

return begin_again
