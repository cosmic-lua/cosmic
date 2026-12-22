local batch_checks = require("internal.build.batch_checks")

local function check(name: string, status: string, conclusion: string?, started_at: string): batch_checks.CheckRun
  return { name = name, status = status, conclusion = conclusion, started_at = started_at }
end

local function said(runs: {batch_checks.CheckRun}): string
  return batch_checks.refusal(runs) or "nil"
end

--- A ready pull request whose run passed every job, its legs among
--- them, is let in; a skipped matrix job does not hold it out.
local function test_a_ready_run_that_passed_every_job_is_let_in()
  local runs = {
    check("linux-x86_64", "completed", "success", "2026-11-26T21:48:30Z"),
    check("linux-x86_64-extra", "completed", "success", "2026-11-26T21:48:30Z"),
    check("matrix.name", "completed", "skipped", "2026-11-26T21:48:30Z"),
    check("gate", "completed", "success", "2026-11-26T22:08:50Z"),
  }
  assert(batch_checks.refusal(runs) == nil, said(runs))
end

--- Batch 77's case: an older run's `gate` gate passed, and a leg of a newer
--- run, which has no gate yet, is still running. The pull
--- request waits.
local function test_a_running_leg_holds_it_though_an_older_gate_passed()
  local runs = {
    check("linux-x86_64", "completed", "success", "2026-11-26T21:36:55Z"),
    check("gate", "completed", "success", "2026-11-26T21:45:00Z"),
    check("linux-x86_64", "completed", "success", "2026-11-26T21:48:30Z"),
    check("linux-x86_64-extra", "in_progress", nil, "2026-11-26T21:48:30Z"),
  }
  assert(said(runs) == "its checks are still running: linux-x86_64-extra", said(runs))
end

--- Once that leg fails, the pull request is held out, though the older
--- run's gate passed.
local function test_a_failed_leg_holds_it_out()
  local runs = {
    check("gate", "completed", "success", "2026-11-26T21:45:00Z"),
    check("linux-x86_64-extra", "completed", "failure", "2026-11-26T21:48:30Z"),
    check("gate", "completed", "failure", "2026-11-26T22:08:50Z"),
  }
  assert(said(runs) == "its newest linux-x86_64-extra check is failure", said(runs))
end

--- The newest run of a name decides: a job that failed and then passed
--- on a re-run lets the pull request in.
local function test_a_rerun_that_passed_takes_the_failed_runs_place()
  local runs = {
    check("linux-x86_64-extra", "completed", "failure", "2026-11-26T21:48:30Z"),
    check("gate", "completed", "failure", "2026-11-26T22:08:50Z"),
    check("linux-x86_64-extra", "completed", "success", "2026-11-26T22:30:00Z"),
    check("gate", "completed", "success", "2026-11-26T22:45:00Z"),
  }
  assert(batch_checks.refusal(runs) == nil, said(runs))
end

--- With no `gate` check at all the head has not been tested.
local function test_no_ci_check_holds_it_out()
  assert(said({}) == "no gate check at its head", said({}))
end

--- A cancelled run holds no verdict: #4412 was read as failed on a ci
--- run a newer one had cancelled.
local function test_a_cancelled_run_takes_no_place_of_the_run_before_it()
  local runs = {
    check("linux-x86_64-extra", "completed", "success", "2026-11-26T21:48:30Z"),
    check("gate", "completed", "success", "2026-11-26T22:08:50Z"),
    check("gate", "completed", "cancelled", "2026-11-26T22:30:00Z"),
    check("linux-x86_64", "completed", "cancelled", "2026-11-26T22:30:00Z"),
  }
  assert(batch_checks.refusal(runs) == nil, said(runs))
end

--- A head with only cancelled runs has no verdict yet.
local function test_only_cancelled_runs_hold_it_out()
  local runs = { check("gate", "completed", "cancelled", "2026-11-26T22:30:00Z") }
  assert(said(runs) == "no gate check at its head", said(runs))
end

--- A draft is held out though its checks pass, as is a pull request that
--- is closed or for another branch.
local function test_only_an_open_ready_pull_request_for_main_is_let_in()
  assert(batch_checks.unready("open", "main", false) == nil)
  assert(batch_checks.unready("open", "main", true) == "a draft: mark it ready for review")
  assert(batch_checks.unready("closed", "main", false) == "not open")
  assert(batch_checks.unready("open", "next", false) == "for next, not main")
end
