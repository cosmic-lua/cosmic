--- What [`build.fix.pinned_ci`] says once the check of `ci/` on the pinned release is done.

local PinnedCi = require("build.fix.pinned_ci")

--- The line that says the check passed names how long the run waited for it, which is what it cost the run, and not
--- the time since it started, which is mostly the tree's own checks it ran beside.
local function test_the_ci_line_names_the_wait_and_not_the_time_since_the_start()
  local findings, passed = PinnedCi.finish({ names = {}, handles = {}, refused = { "ci/: a check did not start" } })
  assert(#findings == 1 and findings[1] == "ci/: a check did not start", table.concat(findings, "\n"))
  local line = passed[#passed] or ""
  assert(line:find("the run waited %d+ ms for it after its own$") ~= nil, line)
  assert(line:find("after it started", 1, true) == nil, line)
end
