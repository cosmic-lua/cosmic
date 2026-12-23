--- `cosmic test --quiet` on a project of one module: the one line of a run that passes, the whole report on stderr of
--- one that fails or finds no test, and the options it refuses.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

--- The program itself, which the tests start.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, timeout = 120 }

--- Runs `cosmic test --quiet` with `words` in `root`, unsandboxed: this test's own sandbox holds it.
local function quiet(root: string, tmp: string, words: {string}): Child.Result
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["TMPDIR"] = tmp
  local started = Test.cosmic({ "test", "--quiet", table.unpack(words) }, {
    cwd = root, env = env, stdout = "capture", stderr = "capture",
    process_group = true, timeout_ns = Clock.seconds(110),
  })
  local result, trouble = Child.run(started.argv, started.options)
  return (assert(result, trouble))
end

local function test_a_pass_is_one_line_and_a_failure_is_told_whole_on_stderr(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/sum_test.tl", "local function test_one()\n  assert(1 + 1 == 2)\nend\n\n" ..
      "local function test_two()\n  assert(2 + 2 == 4)\nend\n"))
  -- The second run stands on the first one's verdicts, and says the same.
  for _ = 1, 2 do
    local passed = quiet(root, tmp, {})
    assert(passed.code == 0, passed.stderr)
    assert(passed.stdout == "test: 2 tests passed\n", passed.stdout)
  end
  assert(Fs.write(root .. "/sum_test.tl", "local function test_one()\n  assert(1 + 1 == 3, \"it broke\")\nend\n"))
  local failed = quiet(root, tmp, {})
  local told = failed.stderr or ""
  assert(failed.code == 1 and failed.stdout == "", failed.stdout)
  assert(told:find("test: FAIL  sum_test test_one", 1, true) ~= nil and told:find("it broke", 1, true) ~= nil, told)
  assert(told:find("test: 1 of 1 test failed", 1, true) ~= nil, told)
  assert(told:find("build: 1 module", 1, true) ~= nil, told)
end

--- What a floor not met, and a module the compiler refuses, say is on stderr too, and the exit status is the plain run's.
local function test_a_floor_and_a_refused_module_are_told_on_stderr(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/sum.tl", "local record sum\n  one: function(): integer\nend\n\n" ..
      "function sum.one(): integer\n  return 1\nend\n\nreturn sum\n"))
  assert(Fs.write(root .. "/sum_test.tl", "local _sum = require(\"sum\")\n\nlocal function test_one()\n  assert(1 + 1 == 2)\nend\n"))
  local under = quiet(root, tmp, { "--min", "99" })
  assert(under.code == 1 and under.stdout == "", tostring(under.code) .. (under.stderr or ""))
  assert((under.stderr or ""):find("coverage floor not met", 1, true) ~= nil, under.stderr)
  assert(Fs.write(root .. "/sum.tl", "local n: integer = \"one\"\n"))
  local refused = quiet(root, tmp, {})
  assert(refused.code == 4 and refused.stdout == "", tostring(refused.code) .. (refused.stderr or ""))
  assert((refused.stderr or ""):find("sum.tl", 1, true) ~= nil, refused.stderr)
end

--- A signal ends the process before the hold would end: what failed until then is said all the same.
local function test_a_cancelled_run_tells_what_failed(tmp: string)
  local root, marker = tmp .. "/project", tmp .. "/waiting"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/sum_test.tl", "local Fs = require(\"cosmic.fs\")\n\n" ..
      "local function test_a_broken()\n  assert(false, \"it broke\")\nend\n\n" ..
      "local function test_b_unfinished()\n  assert(Fs.write(\"" .. marker .. "\", \"waiting\"))\n  while true do end\nend\n"))
  local env = Test.environment()
  env["COSMIC_TEST_SANDBOX"] = "0"
  env["TMPDIR"] = tmp
  local output = tmp .. "/said"
  local fd = assert(Fs.open_write(output)):release()
  local start = Test.cosmic({ "test", "--quiet", "--jobs", "1" },
    { timeout_ns = Child.FOREVER, cwd = root, env = env, stdout = "null", stderr = fd })
  local handle <close> = assert(Child.start(start.argv, start.options))
  assert(Fs.close(fd))
  local deadline = Clock.monotonic_ns() + Clock.seconds(60)
  while not assert(Fs.status(marker)).exists do
    assert(Clock.monotonic_ns() < deadline, assert(Fs.read(output)))
    local done, _ = Child.wait_any({ handle }, Clock.ms(10))
    assert(done == nil, assert(Fs.read(output)))
  end
  assert(handle:stop(sys.SIGTERM))
  local result = assert(handle:wait(Clock.seconds(5)))
  local told = assert(Fs.read(output))
  assert(result.signal == sys.SIGTERM, told)
  assert(told:find("test: FAIL  sum_test test_a_broken", 1, true) ~= nil and told:find("it broke", 1, true) ~= nil, told)
  assert(told:find("test: cancelled", 1, true) ~= nil, told)
end

local function test_a_run_of_no_test_says_so(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  assert(Fs.write(root .. "/sum.tl", "local record sum\nend\n\nreturn sum\n"))
  local ran = quiet(root, tmp, {})
  assert(ran.code == 0 and ran.stdout == "", ran.stdout)
  assert((ran.stderr or ""):find("test: nothing to run", 1, true) ~= nil, ran.stderr)
end

local function test_options_that_ask_for_output_are_refused(tmp: string)
  local root = tmp .. "/project"
  assert(Fs.mkdirs(root))
  for _, flag in ipairs({ "--bench", "--census", "--check-types", "--list", "--mutate", "--show-output" }) do
    local refused = quiet(root, tmp, if flag == "--mutate" then { flag, "sum.tl" } else { flag } end)
    assert(refused.code == 2, flag)
    assert((refused.stderr or ""):find("test: " .. flag .. " asks for output that --quiet leaves out", 1, true) ~= nil,
      refused.stderr)
  end
end
