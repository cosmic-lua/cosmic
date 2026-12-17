--- [`Test.mode`] says whether the run checks types as the code runs
--- (`cosmic test --check-types`), in the worker that runs the test.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local nested_test_fixture = require("internal.build.nested_test_fixture")

--- The program itself, which its test starts. A test that runs `cosmic test`
--- takes minutes where the host is loaded.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  timeout = 180,
}

--- Runs `cosmic test` with `words` on a project whose one test fails
--- where the run checks types, and returns what it said.
local function invoke(tmp: string, name: string, words: {string}): string
  local root = tmp .. "/" .. name
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/mode_test.tl", [[
local Test = require("cosmic.test")

local function test_the_mode_is_plain()
  assert(not Test.mode().types_checked, "the run checks types")
end
]]))
  return nested_test_fixture.run(words, { cwd = root, output = tmp .. "/" .. name .. ".out",
    unset = { "COSMIC_TEST_ALL", "COSMIC_TEST_CHECK_TYPES" }, set = { COSMIC_VERDICT_CACHE = "0", TMPDIR = tmp },
    timeout_ns = Clock.seconds(150) }).text
end

local function test_a_test_knows_whether_the_run_checks_types(tmp: string)
  local plain = invoke(tmp, "plain", {})
  assert(plain:find("1 test passed", 1, true), plain)
  local checked = invoke(tmp, "checked", { "--check-types" })
  assert(checked:find("FAIL  suite.mode_test test_the_mode_is_plain", 1, true), checked)
  assert(checked:find("the run checks types", 1, true), checked)
end
