local Fs = require("cosmic.fs")

--- Where the driver keeps its state: the checks of its paths.
local record State
end

function State.canonical_directory(path: string): string
  local absolute = assert(Fs.absolute(path))
  local directory = assert(Fs.status(absolute)).is_dir
  assert(directory, "directory does not exist: " .. path)
  return absolute
end

function State.external_path(path: string, candidate: string): string
  local directory = State.canonical_directory(Fs.dirname(path))
  local leaf = Fs.basename(path)
  local unresolved = if directory == "/" then "/" .. leaf else directory .. "/" .. leaf end
  local resolved, trouble = Fs.absolute(unresolved)
  local absolute: string
  if resolved == nil then
    for _, entry in ipairs((assert(Fs.list(directory)))) do
      assert(entry ~= leaf, "path cannot be resolved: " .. tostring(trouble))
    end
    absolute = unresolved
  else
    absolute = resolved
  end
  local candidate_absolute = State.canonical_directory(candidate)
  assert(not Fs.within(absolute, candidate_absolute),
    "path must be outside candidate checkout: " .. absolute)
  return absolute
end

return State
