--- The driver as a test runs it: a host program of cmd.ci.main built from
--- the modules the test's own run compiled ([`Fake.build`] of
--- [`cosmic.fake`]), placed in a project of its own
--- ([`Fixture.driver_project`]). A test that started `cosmic
--- cmd/ci/main.tl` there compiled the whole driver again, cold, for about
--- 4 s of CPU each time; the program is built and copied into place in
--- a fraction of a second (a copy of the core for each test) and starts
--- at once. Its keys are the test's: the test requires
--- cmd.ci.main through this module, so its closure carries every module of
--- the program.
---
--- The program runs the cosmic that runs the test for the verbs it runs
--- (`test`, `cache trim`, a resolver), named beside it ([`Launch.cosmic`]).
--- A test of how CI starts the driver, from source on a release, starts
--- `driver.tl` itself instead.
local Fake = require("cosmic.fake")
local Fixture = require("internal.ci.fixture")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
-- Required, not only named, so the test's closure carries the program's
-- modules, which the build seals.
local _ = require("cmd.ci.main")

local record DriverFixture
end

--- Copies the driver's namespace into `project` ([`Fixture.driver_project`])
--- and places the driver's program in that copy of cmd/ci/, where it finds its
--- data files and the fixtures it copies; returns its path, which a test
--- starts with the driver's words after it. It builds the program beside
--- `project`, in `project .. ".fake"`.
function DriverFixture.placed(project: string): string
  local script = Fixture.driver_project(project)
  local program = assert(Fake.build(project .. ".fake", "cmd.ci.main"))
  local placed = Fs.dirname(script) .. "/main"
  assert(Fake.place(program, placed, assert(Proc.executable())))
  return placed
end

return DriverFixture
