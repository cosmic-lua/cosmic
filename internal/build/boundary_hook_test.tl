--- The `__cosmic_tc` hook of the test worker ([`worker.install_checks`]) fails a call at the first parameter of the
--- standard library that meets a kind its declaration refuses, and only that: a parameter declared elsewhere, and the
--- other kinds of boundary, are recorded and let through. The checks are crossed by hand with [`worker.cross`], as the
--- Lua of a checked function crosses them, so the test fails nothing of its own.
local Assertions = require("internal.build.assertions")
local Test = require("cosmic.test")
local worker = require("internal.build.test_worker")

Test.policy{}

--- The spec of a one-parameter check declared at `place`, which admits `kinds`.
local function parameter(place: string, kinds: string): string
  return "p;" .. place .. ";Fake.f;x=" .. kinds
end

--- One value across the check `spec`.
local function cross(spec: string, value: any)
  worker.cross(spec, value)
end

--- No value across the check `spec`.
local function cross_nothing(spec: string)
  worker.cross(spec, nil)
end

local function met_since(before: integer): {worker.Violation}
  local met = worker.violations()
  local out: mut {worker.Violation} = {}
  for i = before + 1, #met do
    local each = met[i]
    if each ~= nil then out[#out + 1] = each end
  end
  return out
end

local function test_a_library_parameter_of_another_kind_fails_the_call_at_its_first_violation()
  worker.install_checks()
  local before = #worker.violations()
  local spec = parameter("cosmic/boundary_hook_fake.tl:3", "integer")
  worker.cross(spec, 1)
  local ok, why = pcall(cross, spec, "text")
  assert(not ok)
  local said = tostring(why)
  assert(said:find("parameter violated at ", 1, true) == 1, said)
  assert(said:find("parameter x of Fake.f (cosmic/boundary_hook_fake.tl:3) is string, declared integer", 1,
    true) ~= nil, said)
  local met = met_since(before)
  assert(#met == 1 and assert(met[1]).kind == "parameter" and assert(met[1]).actual == "string")
  -- The row is kept and counted again, and the call fails again.
  local again, _ = pcall(cross, spec, "text")
  assert(not again)
  assert(assert(met_since(before)[1]).count == 2)
end

local function test_a_nil_the_declaration_refuses_fails_and_one_it_admits_does_not()
  worker.install_checks()
  cross_nothing(parameter("cosmic/boundary_hook_fake.tl:5", "integer|nil"))
  Test.raises(function() cross_nothing(parameter("cosmic/boundary_hook_fake.tl:6", "integer")) end, "is nil, declared integer")
end

local function test_a_float_for_an_integer_and_a_missing_argument_fail()
  worker.install_checks()
  local ok, why = pcall(function()
    cross(parameter("cosmic/boundary_hook_fake.tl:7", "integer"), 1.5)
  end)
  assert(not ok and tostring(why):find("is float, declared integer", 1, true) ~= nil, tostring(why))
  cross(parameter("cosmic/boundary_hook_fake.tl:8", "number"), 1)
  cross(parameter("cosmic/boundary_hook_fake.tl:8", "number"), 2.5)
  local second = "p;cosmic/boundary_hook_fake.tl:10;Fake.g;a=string;b=integer"
  local passed, trouble = pcall(function() worker.cross(second, "text", 3) end)
  assert(passed, tostring(trouble))
  local refused, reason = pcall(function() worker.cross(second, "text", "3") end)
  assert(not refused and tostring(reason):find("parameter b of Fake.g", 1, true) ~= nil, tostring(reason))
  local lacking, missing = pcall(function() worker.cross(second, "text") end)
  assert(not lacking and tostring(missing):find("parameter b of Fake.g", 1, true) ~= nil and
      tostring(missing):find("is absent", 1, true) ~= nil, tostring(missing))
end

local function test_a_parameter_declared_outside_the_library_is_recorded_and_passes()
  worker.install_checks()
  local before = #worker.violations()
  worker.cross(parameter("internal/build/boundary_hook_fake.tl:3", "integer"), "text")
  local met = met_since(before)
  assert(#met == 1 and assert(met[1]).kind == "parameter")
end

--- A field written, a value returned or a local in the library's code that its declaration refuses ends the call, as a
--- parameter does, and is recorded.
local function test_a_field_return_or_local_in_the_library_raises_and_is_recorded()
  worker.install_checks()
  for _, case in ipairs({
      { spec = "f;cosmic/boundary_hook_fake.tl:9;field;integer", says = "field violated at cosmic/boundary_hook_fake.tl:9" },
      { spec = "r;cosmic/boundary_hook_fake.tl:12;Fake.g;integer", says = "return value violated at cosmic/boundary_hook_fake.tl:12" },
      { spec = "l;cosmic/boundary_hook_fake.tl:14;;x=integer", says = "local violated at cosmic/boundary_hook_fake.tl:14: local x is string" },
  }) do
    local before = #worker.violations()
    local ok, why = pcall(function() worker.cross(case.spec, "text") end)
    assert(not ok and tostring(why):find(case.says, 1, true) ~= nil, tostring(why))
    assert(#met_since(before) == 1, case.spec)
  end
end

--- A test under cosmic/ writes a wrong value on purpose, to see it refused, so a field it writes, a value it returns or
--- a local it declares is recorded and passes.
local function test_a_field_return_or_local_in_a_library_test_is_recorded_and_passes()
  worker.install_checks()
  for _, spec in ipairs({ "f;cosmic/boundary_hook_fake_test.tl:9;field;integer",
      "r;cosmic/boundary_hook_fake_test.tl:12;Fake.g;integer", "l;cosmic/boundary_hook_fake_test.tl:14;;x=integer" }) do
    local before = #worker.violations()
    worker.cross(spec, "text")
    assert(#met_since(before) == 1, spec)
  end
end

--- A spec the hook cannot read checks nothing and fails nothing, but it is a row: the run reports it and keeps no
--- verdict of the test that crossed it, so a check that checks nothing is never taken for one that held. A
--- spec of any malformed kind is one, and a spec is one row however often it is crossed.
local function test_a_spec_the_hook_cannot_read_is_a_row()
  worker.install_checks()
  local before = #worker.violations()
  worker.cross("no such kind of check", 1)
  worker.cross("q;another unknown kind", 1)
  worker.cross("no such kind of check", 1)
  worker.cross("-", 1)
  local met = met_since(before)
  assert(#met == 2, tostring(#met) .. " rows (the spec \"-\" of a boundary with nothing to check is none)")
  local first = assert(met[1])
  assert(first.kind == "unreadable" and first.count == 1, first.kind .. " " .. tostring(first.count))
  assert(assert(met[2]).kind == "unreadable")
end

--- The hook runs inside the test it checks, and a test that made no call to `assert` is listed as NO ASSERT, so the
--- hook makes none: a violation it records must leave the test's count of them as it was.
local function test_recording_a_violation_makes_no_call_to_assert()
  worker.install_checks()
  local before = Assertions.count()
  cross("f;probe/x.tl:1;field;integer", "text")
  cross("p;probe/x.tl:6;N.g;a=integer", "text")
  cross("r;probe/x.tl:8;N.g;integer", "text")
  cross("n;probe/x.tl:7:1;v;string", "x")
  -- A fact the value breaks fails the read, which is its job; the count is what is read.
  local read_ok, _ = pcall(function() cross("n;probe/x.tl:9:1;w;integer", 1.5) end)
  local after = Assertions.count()
  assert(read_ok == false and after == before, tostring(after - before) .. " calls to assert while recording, or the broken fact let the read through")
end
