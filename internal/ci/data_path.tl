--- Where the JSON data files beside the driver's modules are. The driver
--- is run by its own path ([`Launch.driver`]: cmd/ci/main.tl, or a test's
--- host program of it placed in cmd/ci/), so the files are found in its project
--- from any directory; a run with no such path (a test's worker) reads
--- them below the working directory, the project's root.
local Fs = require("cosmic.fs")
local Launch = require("internal.ci.launch")

local record DataPath
end

--- The path of `internal/ci/<name>` in the project of `script` (cmd/ci/main.tl) when it is there,
--- else below the working directory.
function DataPath.beside(script: string?, name: string): string
  if script ~= nil then
    local beside = Launch.project(script) .. "/internal/ci/" .. name
    if assert(Fs.status(beside)).exists then return beside end
  end
  return "internal/ci/" .. name
end

--- [`DataPath.beside`] the running driver.
function DataPath.of(name: string): string
  return DataPath.beside(Launch.driver(), name)
end

return DataPath
