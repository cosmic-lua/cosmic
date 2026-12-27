--- What [`internal.build.fix.pinned_ci`] says once the check of `internal/ci/` on the pinned release is done.

local PinnedCi = require("internal.build.fix.pinned_ci")

--- The line that says the check passed names how long the run waited for it, which is what it cost the run, and not
--- the time since it started, which is mostly the tree's own checks it ran beside.
local function test_the_ci_line_names_the_wait_and_not_the_time_since_the_start()
  local findings, passed = PinnedCi.finish({ names = {}, handles = {}, refused = { "internal/ci/: a check did not start" } })
  assert(#findings == 1 and findings[1] == "internal/ci/: a check did not start", table.concat(findings, "\n"))
  local line = passed[#passed] or ""
  assert(line:find("the run waited %d+ ms for it after its own$") ~= nil, line)
  assert(line:find("after it started", 1, true) == nil, line)
end

--- A second run in one checkout while the first holds the checkout's stage stages in a directory of its own, which
--- its finish removes, so neither removes the other's; once the first is done, the next run takes the stage again.
local function test_a_second_run_at_once_stages_apart(tmp: string)
  local Fs = require("cosmic.fs")
  local first: PinnedCi.Started = { names = {}, handles = {}, refused = {} }
  local second: PinnedCi.Started = { names = {}, handles = {}, refused = {} }
  local held = assert(PinnedCi.stage_of("/a/checkout", tmp, first))
  local apart = assert(PinnedCi.stage_of("/a/checkout", tmp, second))
  assert(first.lock ~= nil and first.scratch == nil, "the first run holds the stage")
  assert(second.lock == nil and second.scratch == apart and apart ~= held, apart)
  assert(assert(Fs.status(apart)).is_dir)
  local _, _ = PinnedCi.finish(second)
  assert(not assert(Fs.status(apart)).exists, "a run's own stage outlived it")
  local _, _ = PinnedCi.finish(first)
  local third: PinnedCi.Started = { names = {}, handles = {}, refused = {} }
  assert(assert(PinnedCi.stage_of("/a/checkout", tmp, third)) == held and third.lock ~= nil)
  local _, _ = PinnedCi.finish(third)
end
