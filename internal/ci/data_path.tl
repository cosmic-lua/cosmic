--- Locates the JSON data files beside the driver's modules. When the driver runs by its own path ([`Launch.driver`]:
--- cmd/ci/main.tl, or its program beside that), it finds these files in its project from any directory. A run with no
--- such path (such as a test worker) reads them below the working directory, the project's root.
local Fs = require("cosmic.fs")
local Launch = require("internal.ci.launch")

local record DataPath
end

--- Returns the path of `internal/ci/<name>` in the project of `script` (cmd/ci/main.tl) if it exists there, or below
--- the working directory otherwise.
function DataPath.beside(script: string?, name: string): string
  if script ~= nil then
    local beside = Launch.project(script) .. "/internal/ci/" .. name
    if assert(Fs.status(beside)).exists then return beside end
  end
  return "internal/ci/" .. name
end

--- Returns [`DataPath.beside`] for the running driver.
function DataPath.of(name: string): string
  return DataPath.beside(Launch.driver(), name)
end

return DataPath
