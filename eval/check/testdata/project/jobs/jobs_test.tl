--- [`jobs`]: the order of a plan, and the problems it names.
local jobs = require("jobs")

local function test_a_job_comes_after_what_it_needs()
  local plan = assert(jobs.plan('{"a": {"cmd": ["/x"], "needs": ["b"]}, "b": {"cmd": ["/x"]}}'))
  assert(table.concat(plan.order, " ") == "b a")
end

local function test_a_job_behind_a_cycle_is_not_named_as_in_it()
  local plan, why = jobs.plan('{"a": {"cmd": ["/x"], "needs": ["b"]}, "b": {"cmd": ["/x"], "needs": ["b"]}}')
  assert(plan == nil and why == "job b: needs form a cycle", why)
end
