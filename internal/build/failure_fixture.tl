--- Test helpers for checking and formatting results from calls that may fail.

local Failure = require("cosmic.failure")

local record failure_fixture
end

--- Calls `call` and returns its string result. Fails the test if `call` returns a failure.
function failure_fixture.text_of(call: function(): (string) | (nil, Failure)): string
  local value, why = call()
  assert(value ~= nil, tostring(why))
  return value
end

--- Returns `why`'s kind, errno, path, and message formatted for an assertion, or `"no failure"` if `why` is nil.
function failure_fixture.said(why?: Failure): string
  if why == nil then return "no failure" end
  return why.kind .. " " .. tostring(why.errno) .. " " .. tostring(why.path) .. ": " .. tostring(why)
end

--- Returns true if `why` is a failure with matching `kind`, `errno`, and `path`.
function failure_fixture.is_failure(why: Failure?, kind: Failure.Kind, errno: integer, path?: string): boolean
  return why ~= nil and why.kind == kind and why.errno == errno and why.path == path
end

return failure_fixture
