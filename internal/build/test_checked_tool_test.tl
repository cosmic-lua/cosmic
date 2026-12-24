--- `cosmic test --checked` on a project of one module, which has no core to build: the verb asks for the checked core only
--- of a line it would run, and never beside `--mutate`.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")
local nested = require("internal.build.nested_test_fixture")

--- The program itself, which the tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, timeout = 120 }

local function test_the_verb_asks_for_the_checked_core_of_a_line_it_would_run(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/sum_test.tl", "local function test_one()\n  assert(1 + 1 == 2)\nend\n"))
  local function answers(words: {string}, code: integer, told: string)
    local result = nested.run({ "--checked", table.unpack(words) }, { cwd = root, set = { TMPDIR = tmp }, apart = true,
      timeout_ns = Clock.seconds(110) }).result
    assert(result.code == code, tostring(result.code) .. (result.stderr or ""))
    assert((result.stderr or ""):find(told, 1, true) ~= nil, result.stderr)
  end
  -- The checked tool, which a checked run of this test starts, has nothing to build and runs the line itself.
  if testing.configuration == "sanitized" then
    answers({ "sum_test.tl" }, 0, "")
  else
    answers({ "sum_test.tl" }, 2, "only cosmic's own tree builds a checked core")
  end
  answers({ "gone_test.tl" }, 5, "gone_test.tl")
  answers({ "--json", "sum_test.tl" }, 2, "is an option of a bench run")
  answers({ "--mutate", "sum_test.tl" }, 2, "leave out --checked")
end
