local Launch = require("internal.ci.launch")

--- A test's worker is no source run and was given no cosmic beside it:
--- it names neither, so its callers run Proc.relaunch and
--- Proc.executable as before. A host program of the driver is held by
--- the tests that run one (orchestration_test's, through
--- internal.ci.driver_fixture): its fixture project, the `cosmic test` it starts
--- and its resolver runs turn on what Launch names.
local function test_a_worker_names_no_driver_and_no_cosmic()
  assert(Launch.cosmic() == nil, tostring(Launch.cosmic()))
  assert(Launch.driver() == nil, tostring(Launch.driver()))
end
