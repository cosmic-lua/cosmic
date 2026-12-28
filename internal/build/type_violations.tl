--- Selects which violations from a checked run ([`internal.build.test`]) fail the run. The hook raises on the first
--- violation of a parameter declared under cosmic/, or of a return value, a field written, or a local in cosmic/
--- outside a test file ([`internal.build.test_worker`]), which fails the test that met it. A `pcall` in the code
--- under test can swallow that raise, so the run still fails on the row the hook recorded.
local record TypeViolations
  --- One distinct violation, by what it is and where, with the first test that met it.
  record Row
    kind: string
    at: string
    target: string
    declared: string
    actual: string
    test: string
  end

  --- Returns a formatted line naming the violation and test for the first row in `rows` that is a parameter declared
  --- under cosmic/, or a return value, a field written, or a local in a non-test file under cosmic/. Returns "" if no
  --- row matches. A violation in a listed fixture file met by the test that owns it is skipped. The hook's own tests
  --- violate those on purpose.
  library: function(rows: {Row}): string
end

--- Fixture files where the hook's tests declare parameters on purpose, mapped to the module of the single test that
--- owns each. A file not listed here, or a listed file met by another test, is not exempt.
local FIXTURES <const>: {string: string} = {
  ["cosmic/boundary_hook_fake.tl"] = "internal.build.boundary_hook_test",
  ["cosmic/type_violations_fake.tl"] = "internal.build.type_violations_test",
}

--- Returns true if `met` is a violation in a fixture file (a parameter declared there, a return, or a field written
--- there) met by the test that owns the fixture.
local function fixture(met: TypeViolations.Row): boolean
  for file, owner in pairs(FIXTURES) do
    local of = if met.kind == "parameter" then met.target:find("(" .. file .. ":", 1, true) ~= nil
      else met.at:sub(1, #file + 1) == file .. ":" end
    if of and met.test:sub(1, #owner + 1) == owner .. " " then
      return true
    end
  end
  return false
end

function TypeViolations.library(rows: {TypeViolations.Row}): string
  for _, met in ipairs(rows) do
    -- A parameter's `target` names where it is declared, in parentheses. Other kinds are checked by `at`, where they
    -- occur.
    local library = if met.kind == "parameter" then
      met.target:find("(cosmic/", 1, true) ~= nil or met.target:find("(internal/cosmic/", 1, true) ~= nil
      else (met.kind == "return" or met.kind == "field" or met.kind == "local") and
        (met.at:sub(1, 7) == "cosmic/" or met.at:sub(1, 16) == "internal/cosmic/") and
        met.at:find("_test.tl:", 1, true) == nil end
    if library and not fixture(met) then
      return string.format("type violation: %s: %s declared %s, got %s (met by %s)", met.at, met.target, met.declared,
        met.actual, met.test)
    end
  end
  return ""
end

return TypeViolations
