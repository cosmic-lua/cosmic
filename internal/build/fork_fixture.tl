--- Shared helpers for tests of the raw process table's `fork` (core/fork_test.tl, core/fork_scoped_test.tl,
--- core/fork_darwin_test.tl). Test support.

local process = require("internal.cosmic.process")

local record fork_fixture
end

--- Reaps `pid` and returns its exit status, or -1 if a signal ended the process.
function fork_fixture.status_of(pid: integer): integer
  local status, why = process.waitpid(pid, false)
  assert(status ~= nil, why)
  assert(status.pid == pid, "the wait reaped another process")
  return status.code
end

return fork_fixture
