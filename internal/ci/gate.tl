--- The entry point of the two commands ci.yml's `ci` job runs on a pull
--- request and a train, after every other job: the driver's own
--- ([`internal.ci.driver_commands`]) under the names it gives them, without the rest
--- of the driver, which that job would compile while nothing else runs.
--- `stage.tl gate` stages this file and the modules it requires alone.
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
