--- What a call that may fail answered, as a test compares or says it. Test support.

local Failure = require("cosmic.failure")

local record failure_fixture
end

--- What a call answered, as a value a test compares: a failure fails the test.
function failure_fixture.text_of(call: function(): (string) | (nil, Failure)): string
  local value, why = call()
  assert(value ~= nil, tostring(why))
  return value
end

--- `why`'s kind, errno and path and its words, said in an assertion.
function failure_fixture.said(why?: Failure): string
  if why == nil then return "no failure" end
  return why.kind .. " " .. tostring(why.errno) .. " " .. tostring(why.path) .. ": " .. tostring(why)
end

--- Whether `why` is a failure of `kind` with `errno` on `path`.
function failure_fixture.is_failure(why: Failure?, kind: Failure.Kind, errno: integer, path?: string): boolean
  return why ~= nil and why.kind == kind and why.errno == errno and why.path == path
end

return failure_fixture
