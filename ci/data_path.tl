--- Where the JSON data files beside the driver's modules are. The driver
--- is run by its own path ([`Launch.driver`]: ci/driver.tl, or a test's
--- host program of it placed in ci/), so the files are found beside it
--- from any directory; a run with no such path (a test's worker) reads
--- them below the working directory, the project's root.
local Fs = require("cosmic.fs")
local Launch = require("ci.launch")

local record DataPath
end

--- The path of `<name>` beside `script` (ci/driver.tl) when it is there,
--- else `ci/<name>` below the working directory.
function DataPath.beside(script: string?, name: string): string
  if script ~= nil then
    local beside = Fs.dirname(script) .. "/" .. name
    if assert(Fs.status(beside)).exists then return beside end
  end
  return "ci/" .. name
end

--- [`DataPath.beside`] the running driver.
function DataPath.of(name: string): string
  return DataPath.beside(Launch.driver(), name)
end

return DataPath
