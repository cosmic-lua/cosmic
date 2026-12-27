--- A checked run's default limit (cmd/cosmic/test.tl's `checked_timeout_s`) is the one CI's checked legs pass
--- (internal/ci/orchestration.tl): a local `cosmic test --check-types` then ends a test where CI's checked leg would, and not
--- at 10 s.

local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{
  grants = { { path = "cmd/cosmic/test.tl", letters = "r" }, { path = "internal/ci/orchestration.tl", letters = "r" } },
}

local function test_the_checked_default_limit_is_the_one_ci_checked_legs_pass()
  local verb = assert(Fs.read("cmd/cosmic/test.tl"))
  local own = assert(verb:match("\nlocal checked_timeout_s = (%d+)\n"), "cmd/cosmic/test.tl names no checked_timeout_s")
  local ci = assert(Fs.read("internal/ci/orchestration.tl"))
  for _, name in ipairs({ "checked_suite_test_timeout_s", "checked_narrowing_test_timeout_s" }) do
    local theirs = assert(ci:match("\nlocal " .. name .. " <const> = \"(%d+)\"\n"), "internal/ci/orchestration.tl names no " .. name)
    assert(theirs == own, name .. " is " .. theirs .. " s, a checked run's default " .. own .. " s")
  end
end
