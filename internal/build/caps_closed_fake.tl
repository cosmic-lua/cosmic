--- Says why a policy that caps each path of `args` before a "--" with `r`
--- and grants each after it `rw` cannot hold its caps, or "held": run as a user that
--- cannot enter a directory there (cosmic/sandbox_caps_closed_test.tl). Test
--- support.

local Sandbox = require("cosmic.sandbox")
local SandboxCapsFixture = require("internal.build.sandbox_caps_fixture")

return function(args: {string}): integer
  local grants: mut {Sandbox.Grant} = {}
  local capping = true
  for _, path in ipairs(args) do
    if path == "--" then
      capping = false
    elseif capping then
      grants[#grants + 1] = { at_most = path, letters = "r" }
    else
      grants[#grants + 1] = { path = path, letters = "rw" }
    end
  end
  local why = SandboxCapsFixture.unreached({ grants = grants })
  print(if why == "" then "held" else why end)
  return 0
end
