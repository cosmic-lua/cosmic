--- Internal: the files that both `cosmic machine` and `cosmic sh` give their programs: the commands and the programs of this
--- computer, and its services.

local Directory = require("cosmic.directory")
local type Failure = require("cosmic.failure")

local record ComputerFiles
  record Place
    --- Where the files are.
    path: string
    --- Puts them there, in a task of [`Poll.run`].
    make: function(): (Directory.Served) | (nil, Failure)
  end
end

--- Returns what goes where. `sockets` is the folder with the sockets of the services; without it there is no `/n`.
function ComputerFiles.all(sockets?: string): {ComputerFiles.Place}
  local places: mut {ComputerFiles.Place} = {
    { path = "/cmd", make = function(): (Directory.Served) | (nil, Failure)
      return Directory.serve("/cmd", require("cosmic.child.srv").open())
    end },
    { path = "/prog", make = function(): (Directory.Served) | (nil, Failure)
      return Directory.serve("/prog", require("cosmic.proc.srv").open())
    end },
  }
  if sockets ~= nil then
    places[#places + 1] = { path = "/n", make = function(): (Directory.Served) | (nil, Failure)
      return Directory.mount_services("/n", sockets)
    end }
  end
  return places
end

return ComputerFiles
