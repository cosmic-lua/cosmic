--- `cosmic test --mutate` runs a mutant against the tests that may reach its refusal: those whose lines did, and those
--- that may turn on it unseen. A sandboxed run alone knows which tests start no program, so its workers are sandboxed.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")

Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "COSMIC_TEST_SANDBOX" },
  requires = { "sandbox" },
  timeout = 120,
}

local GATE <const> = [[
local record gate
end

function gate.check(n: integer): boolean, string
  if n > 100 then
    return false, "too big"
  end
  return true, ""
end

return gate
]]

--- What `cosmic test --mutate` says on stdout of `named`, the refusals of the module `gate`, whose tests are `tests`, by
--- file, and which it leaves as it was.
local function told_of(tmp: string, gate: string, named: string, tests: {string:string}): string
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/gate.tl", gate))
  for name, text in pairs(tests) do
    assert(Fs.write(root .. "/suite/" .. name, (if text:find("gate.", 1, true) ~= nil then "local gate = require(\"suite.gate\")\n" else "" end) .. text))
  end
  local started = Test.cosmic({ "test", "--mutate", named }, {
    cwd = root, env = Test.environment(), stdout = "capture", stderr = "capture",
    process_group = true, timeout_ns = Clock.seconds(110),
  })
  local result, trouble = Child.run(started.argv, started.options)
  local got = assert(result, trouble)
  assert(assert(Fs.read(root .. "/suite/gate.tl")) == gate, "the run left the file changed")
  return (got.stdout or "") .. (if got.stdout == "" then got.stderr or "" else "" end)
end

--- What it says of the refusal of [`GATE`].
local function told(tmp: string, tests: {string:string}): string
  return told_of(tmp, GATE, "suite/gate.tl:5", tests)
end

local FINE <const> = "local function test_fine()\n  assert(gate.check(5))\nend\n"

--- A refusal no test's lines reach is told so, without a run.
local function test_a_refusal_no_test_reaches_runs_no_test(tmp: string)
  local said = told(tmp, { ["gate_test.tl"] = FINE })
  assert(said == "suite/gate.tl:5 survived: if n > 100 then (no test run reached it)\n", said)
end

--- One test of a file reaches it, and is found by its lines.
local function test_the_test_that_reaches_a_refusal_catches_it(tmp: string)
  local said = told(tmp, { ["gate_test.tl"] = FINE .. "local function test_big()\n  assert(not gate.check(101))\nend\n" })
  assert(said:find("^suite/gate.tl:5 caught: test: FAIL  suite.gate_test test_big") ~= nil, said)
end

--- A test that may read the file is run though no line of its own reached the refusal.
local function test_a_test_that_may_read_the_file_is_run(tmp: string)
  local said = told(tmp, { ["text_test.tl"] = "local Fs = require(\"cosmic.fs\")\nlocal Test = require(\"cosmic.test\")\n" ..
      "Test.policy{ grants = { { path = \"suite/gate.tl\", letters = \"r\" } } }\n" .. FINE ..
      "local function test_text()\n  assert(assert(Fs.read(\"suite/gate.tl\")):find(\"if n > 100 then\", 1, true))\nend\n" })
  assert(said:find("^suite/gate.tl:5 caught: test: FAIL  suite.text_test test_text") ~= nil, said)
end

--- So is a test that may start the program.
local function test_a_test_that_may_start_the_program_is_run(tmp: string)
  local said = told(tmp, { ["program_test.tl"] = "local Test = require(\"cosmic.test\")\n" ..
      "Test.policy{ profiles = { \"cosmic\" } }\n" .. FINE })
  assert(said == "suite/gate.tl:5 survived: if n > 100 then\n", said)
end

--- Where the refusals off at once do not compile, those that a later stage lets through in a half are not told as reached
--- by no test.
local function test_refusals_judged_in_a_half_are_told_as_judged(tmp: string)
  local gate = GATE:gsub("  return true, \"\"\n", "  if n > 90 then\n    return false, \"near\"\n  end\n" ..
      "  if n > 80 then\n    return false, \"nearer\"\n  end\n" ..
      "  local held: integer? = if n > 70 then nil else n end\n  if held == nil then\n    return false, \"none\"\n  end\n" ..
      "  return held + 1 > 0, \"\"\n")
  local said = told_of(tmp, gate, "suite/gate.tl", {
    ["gate_test.tl"] = FINE,
    ["door.tl"] = "local record door\nend\n\nfunction door.open(n: integer): boolean\n" ..
      "  local open, _ = gate.check(n)\n  return open\nend\n\nreturn door\n",
    ["door_test.tl"] = "local door = require(\"suite.door\")\n\nlocal function test_far()\n" ..
      "  for _, n in ipairs({ 101, 95, 85, 75 }) do\n    local _ = door.open(n)\n  end\n  assert(door.open(5))\nend\n",
  })
  assert(said:find("not compiled", 1, true) ~= nil and select(2, said:gsub("survived", "")) == 3 and
      said:find("no test run", 1, true) == nil, said)
end
