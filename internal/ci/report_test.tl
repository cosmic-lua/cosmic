local Report = require("internal.ci.report")

local function test_seconds_of_reads_githubs_times()
  assert(Report.seconds_of("1970-01-01T00:00:00Z") == 0)
  assert(Report.seconds_of("2000-03-01T00:00:01Z") == 951868801)
  assert(Report.seconds_of("2026-09-28T12:34:56Z") == 1790598896)
  assert(Report.seconds_of("2024-02-29T23:59:59Z") == 1709251199)
  assert(Report.seconds_of(nil) == nil and Report.seconds_of("yesterday") == nil)
  assert(Report.seconds_of(12) == nil)
end

--- The join is no platform job. The checked job, beside the legs, is one.
local function test_the_join_is_no_platform_job()
  assert(not Report.is_platform_job("ci") and not Report.is_platform_job("gate"))
  assert(not Report.is_platform_job("jobs"))
  -- The join of a run cancelled before it started.
  local unnamed = "github.event_name == 'push' && 'ci' || 'gate'"
  assert(Report.is_join(unnamed) and not Report.is_platform_job(unnamed))
  for _, name in ipairs({ "linux-x86_64", "macos-aarch64", "linux-x86_64-checked" }) do
    assert(Report.is_platform_job(name), name)
  end
end
