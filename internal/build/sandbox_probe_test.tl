local SandboxProbe = require("internal.build.sandbox_probe")
local Array = require("cosmic.array")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- Nothing beyond the closure: the probe's own run, whose shell needs
--- the system's paths, is internal/build/sandbox_probe_run_test.tl's.
Test.policy{}

--- A report of a host where every part held but the unveiling.
local function without_unveil(): SandboxProbe.Report
  return {
    parts = {
      { name = "landlock", needed = false, held = true, said = "held" },
      { name = "unveil", needed = true, held = false, said = "EPERM (Operation not permitted)" },
      { name = "offline", needed = true, held = true, said = "held" },
    },
    host = { { "kernel", "6.8.0" }, { "AppArmor label", "docker-default (enforce)" } },
  }
end

--- A part a confined test needs that did not hold makes confinement
--- unavailable, and the report names it and why; one it does not need
--- does not.
local function test_a_needed_part_that_fails_makes_confinement_unavailable()
  local report = without_unveil()
  local ok, missing = SandboxProbe.enforceable(report)
  assert(not ok and missing == "unveil", missing)
  local text = SandboxProbe.markdown(report)
  assert(text:find("| unveil | yes | **failed**: EPERM (Operation not permitted) |", 1, true), text)
  assert(text:find("| AppArmor label | docker-default (enforce) |", 1, true), text)
  assert(text:find("Confinement: **unavailable** (unveil).", 1, true), text)
  Array.at(report.parts, 2).held = true
  Array.at(report.parts, 1).held = false
  assert(SandboxProbe.enforceable(report))
  assert(SandboxProbe.markdown(report):find("Confinement: available.", 1, true))
end

--- A pipe in what a part said does not end its table cell early.
local function test_a_pipe_in_a_reason_stays_in_its_cell()
  local report = without_unveil()
  Array.at(report.parts, 2).said = "exited 1: a|b"
  assert(SandboxProbe.markdown(report):find("exited 1: a\\|b |", 1, true))
end

local function test_an_errno_is_named()
  assert(SandboxProbe.errno_name(sys.EPERM) == "EPERM")
  assert(SandboxProbe.errno_name(sys.ENOSYS) == "ENOSYS")
  assert(SandboxProbe.errno_name(-7) == "errno -7")
end

--- The report CI writes to a leg's summary says the Landlock ABI: a
--- number, or why there is none.
local function test_the_report_says_the_landlock_abi()
  local said: string? = nil
  for _, pair in ipairs(SandboxProbe.host()) do
    if pair[1] == "Landlock ABI" then said = pair[2] end
  end
  assert(said ~= nil and (said:match("^[1-9]%d*$") ~= nil or said:match("^none: .") ~= nil), tostring(said))
  local text = SandboxProbe.markdown({ parts = {}, host = SandboxProbe.host() })
  assert(text:find("| Landlock ABI | " .. said .. " |", 1, true), text)
end
