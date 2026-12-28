--- Entry point for the two commands that ci.yml's `ci` job runs on pull requests and trains after all other jobs
--- finish. It dispatches those commands under the names from [`internal.ci.driver_commands`] without pulling in the
--- rest of the driver, which that job would otherwise have to compile while nothing else runs. `stage.tl gate` stages
--- only this file and the modules it requires.
local Descriptor = require("internal.ci.descriptor")
local RefCaches = require("internal.ci.ref_caches")
local Unentered = require("internal.ci.unentered")

return function(argv: {string}): integer
  local words = table.move(argv, 2, #argv, 1, {})
  if argv[1] == "ref-caches" then return RefCaches.command(words) end
  if argv[1] == "unentered-join" then return Unentered.command(words) end
  local _, _ = Descriptor.put(Descriptor.stderr, "usage: gate.tl ref-caches | unentered-join DIR\n")
  return 2
end
