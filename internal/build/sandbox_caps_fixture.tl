--- What a policy cannot hold of its caps, for the tests of [`cosmic.sandbox`]. Test support.

local Sandbox = require("cosmic.sandbox")

local record sandbox_caps_fixture
end

--- Why `policy` cannot hold its caps, or "": [`Sandbox.caps_unreached`] of it merged.
function sandbox_caps_fixture.unreached(policy: Sandbox.Policy): string
  local merged = assert(Sandbox.union(policy))
  return Sandbox.caps_unreached(merged) or ""
end

return sandbox_caps_fixture
