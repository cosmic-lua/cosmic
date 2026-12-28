--- Test helper that merges policies for [`cosmic.sandbox`] and [`cosmic.policy`] tests (cosmic/sandbox_test.tl and
--- cosmic/policy_test.tl).

local Sandbox = require("cosmic.sandbox")

local record policy_merge_fixture
end

--- Returns the merged policy of `...`, asserting that the merge succeeds.
function policy_merge_fixture.merged(...: Sandbox.Policy): Sandbox.Policy
  local out, why = Sandbox.union(...)
  assert(out ~= nil, why)
  return out
end

return policy_merge_fixture
