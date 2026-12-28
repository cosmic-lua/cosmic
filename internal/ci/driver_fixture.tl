--- Builds the driver as a host program of cmd.ci.main from the modules the test run already compiled ([`Fake.build`]
--- in [`cosmic.fake`]), and places it in its own project ([`Fixture.driver_project`]). Starting
--- `cosmic cmd/ci/main.tl` directly recompiles the whole driver cold for about 4 s of CPU each time, whereas building
--- and copying the program takes a fraction of a second (a copy of the core per test) and starts at once. Its keys
--- match the test's because the test requires cmd.ci.main through this module, so the test closure carries every
--- module of the program.
---
--- For the verbs the driver runs (`test`, `cache trim`, a resolver), the program invokes the cosmic binary that runs
--- the test, named beside it ([`Launch.cosmic`]).
local Fake = require("cosmic.fake")
local Fixture = require("internal.ci.fixture")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
-- Required, not only named, so the test's closure carries the program's
-- modules, which the build seals.
local _ = require("cmd.ci.main")

local record DriverFixture
end

--- Copies the driver's namespace into `project` ([`Fixture.driver_project`]), builds the driver program in
--- `project .. ".fake"`, and places it in that copy of cmd/ci/ so it finds its data files and fixtures. Returns the
--- placed program's path, which a test runs with the driver's arguments after it.
function DriverFixture.placed(project: string): string
  local script = Fixture.driver_project(project)
  local program = assert(Fake.build(project .. ".fake", "cmd.ci.main"))
  local placed = Fs.dirname(script) .. "/main"
  assert(Fake.place(program, placed, assert(Proc.executable())))
  return placed
end

return DriverFixture
