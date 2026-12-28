--- Test support for [`cosmic.sandbox`]: reports what a policy cannot hold of its caps.

local Sandbox = require("cosmic.sandbox")

local record sandbox_caps_fixture
end

--- Returns why `policy` cannot hold its caps, or "" (the result of [`Sandbox.caps_unreached`] on `policy` after
--- merging).
function sandbox_caps_fixture.unreached(policy: Sandbox.Policy): string
  local merged = assert(Sandbox.union(policy))
  return Sandbox.caps_unreached(merged) or ""
end

return sandbox_caps_fixture
