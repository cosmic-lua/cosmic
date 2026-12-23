--- Says why a policy that caps `args[1]/held` with `r` and grants each path
--- after it with `rw` cannot hold its caps, or "held": run as a user that
--- cannot enter a directory there (cosmic/sandbox_caps_closed_test.tl). Test
--- support.

local Sandbox = require("cosmic.sandbox")
local SandboxCapsFixture = require("internal.build.sandbox_caps_fixture")

return function(args: {string}): integer
  local grants: mut {Sandbox.Grant} = { { at_most = args[1]! .. "/held", letters = "r" } }
  for i = 2, #args do
    grants[#grants + 1] = { path = args[i]!, letters = "rw" }
  end
  local why = SandboxCapsFixture.unreached({ grants = grants })
  print(if why == "" then "held" else why end)
  return 0
end
