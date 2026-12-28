--- The worker's hook for a value that crosses a boundary, for the tests of [`lang.boundaries`]. Test support.

local worker = require("internal.build.test_worker")

local record boundaries_fixture
end

--- Returns the number of violations the worker has counted.
function boundaries_fixture.violations_met(): integer
  local n = 0
  for _, each in ipairs(worker.violations()) do
    n = n + each.count
  end
  return n
end

--- Returns a function that calls the worker's hook for a single-value boundary: `__cosmic_tc(2, text, value)`.
function boundaries_fixture.crossing(): function(text: string, value: any)
  worker.install_checks()
  return function(text: string, value: any)
    worker.cross(text, value)
  end
end

return boundaries_fixture
