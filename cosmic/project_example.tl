--- Worked examples for [`cosmic.project`]. `cosmic docs` shows each example under the symbol it demonstrates, and
--- `cosmic test` runs them like any other test. See the `examples` table in doc/design.md.

local Fs = require("cosmic.fs")
local Project = require("cosmic.project")
local sys = require("cosmic.sys")

local record Example
end

--- Shows where a project's build lands under a build base set for the run. Each project gets its own directory, which
--- only a build creates, and a path to the root through a link resolves to the same directory. A base inside the root
--- yields no directory, which the location reports. A non-absolute base is refused.
function Example.directory()
  local dir = assert(Fs.mkdtemp("cosmic-project-example-"))
  assert(Fs.mkdirs(dir .. "/notes"))
  local environment = { COSMIC_BUILD_HOME = dir .. "/builds" }
  local location = assert(Project.directory(dir .. "/notes", environment))
  print(location.none == "", Fs.dirname(location.directory) == assert(sys.realpath(dir)) .. "/builds")
  assert(not assert(Fs.status(location.directory)).exists)
  assert(assert(Project.directory(dir .. "/notes/.", environment)).directory == location.directory)
  local inside = assert(Project.directory(dir .. "/notes", { COSMIC_BUILD_HOME = dir .. "/notes/o" }))
  print(inside.directory == "", inside.none ~= "")
  assert(inside.directory == "" and inside.none ~= "")
  local refused, why = Project.directory(dir .. "/notes", { COSMIC_BUILD_HOME = "builds" })
  print(refused, why)
  assert(refused == nil and tostring(why) == "COSMIC_BUILD_HOME=builds is not an absolute path")
  assert(Fs.remove_tree(dir))
end

return Example
