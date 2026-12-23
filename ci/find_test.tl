--- What a search for the change that failed a train asks, and what its
--- jobs' answers mean.
local ChangedPaths = require("ci.changed_paths")
local Find = require("ci.find")
local StepFake = require("ci.step_fake")
local PrereleaseSweep = require("ci.prerelease_sweep")

local C <const> = "test: FAIL  a.b_test test_c: a.b_test:3: no"
local D <const> = "test: FAIL  a.d_test test_e: no"

--- What a job says that the compiler refused.
local REFUSED <const> = "error: the compiler refuses the tree, so this job ends before its tests"

--- A run whose failed jobs say `said`, by name, and whose jobs `passed` passed.
local function run_of(said: {string:{string}}, passed: {string}): PrereleaseSweep.Failed
  local jobs: mut {PrereleaseSweep.FailedJob} = {}
  local unbuilt = false
  for name, lines in pairs(said) do
    jobs[#jobs + 1] = { name = name, said = lines, unbuilt = lines[1] == REFUSED }
    unbuilt = unbuilt or lines[1] == REFUSED
  end
  local ok: mut {string:boolean} = {}
  for _, name in ipairs(passed) do
    ok[name] = true
  end
  return { messages = {}, bare = false, unbuilt = unbuilt, jobs = jobs, passed = ok }
end

--- Main and the changes #1 to #3.
local function points(): {Find.Point}
  return { { name = "main", sha = "a0" }, { name = "#1", sha = "a1" }, { name = "#2", sha = "a2" }, { name = "#3", sha = "a3" } }
end

--- The first native leg that names a test is asked, for ten tests at most;
--- the gate and what is no test ask for nothing.
local function test_what_failed_is_asked_of_one_leg()
  assert(#"trial" == 4, "broken for a trial")
  local asked = assert(Find.asked(run_of({ ["linux-aarch64"] = { C, D, C, "error: no" }, ["alpine-x86_64"] = { D },
    ["linux-x86_64"] = { "error: no" }, ["linux-x86_64-checked-1of4"] = { D } }, {}), points(), false))
  assert(asked.leg == "linux-aarch64" and table.concat(asked.tests, "|") == "a.b_test test_c|a.d_test test_e", asked.leg)
  local many: mut {string} = {}
  for i = 1, 12 do
    many[i] = "test: FAIL  a.b_test test_n" .. tostring(i) .. ": no"
  end
  assert(#assert(Find.asked(run_of({ ["linux-x86_64"] = many }, {}), points(), false)).tests == 10)
  for _, said in ipairs({ { ["linux-x86_64-checked-9"] = { "error: no" } }, { ci = { C } }, { ["linux-x86_64"] = { "test: FAIL  a.b_test: no such module" } } }) do
    assert(Find.asked(run_of(said, {}), points(), false) == nil)
  end
  -- A leg that names a test another job failed too goes first; before the run ended, only such a one is asked.
  local flaky = run_of({ ["linux-x86_64"] = { D }, ["linux-aarch64"] = { "test: FAIL  a.b_test test_f: no", C }, ["linux-x86_64-checked-1of4"] = { C } }, {})
  local early, late = assert(Find.asked(flaky, points(), true)), assert(Find.asked(flaky, points(), false))
  assert(early.leg == "linux-aarch64" and table.concat(early.tests, "|") == "a.b_test test_c", table.concat(early.tests, "|"))
  assert(late.leg == "linux-aarch64" and #late.tests == 2)
  assert(Find.asked(run_of({ ["linux-x86_64"] = { C }, ["linux-aarch64"] = { D }, ci = { C } }, {}), points(), true) == nil)
end

--- What only a checked suite fails is asked of it, whatever share said so, and a native leg goes before it.
local function test_what_only_a_checked_suite_fails_is_asked_of_it()
  local shares = run_of({ ["linux-x86_64-checked-1"] = { C }, ["linux-x86_64-checked-3"] = { D } }, {})
  local asked = assert(Find.asked(shares, points(), false))
  assert(asked.leg == "linux-x86_64-checked" and #asked.tests == 2, asked.leg)
  assert(Find.asked(shares, points(), true) == nil)
  assert(assert(Find.asked(run_of({ ["linux-x86_64-checked-narrowing-2of4"] = { C } }, {}), points(), false)).leg ==
      "linux-x86_64-checked-narrowing")
  assert(assert(Find.asked(run_of({ ["linux-x86_64-checked"] = { C }, ["alpine-x86_64"] = { D } }, {}), points(), false)).leg ==
      "alpine-x86_64")
  -- Its jobs are linux-x86_64's, under the suite's worker.
  assert(Find.matrix(asked):find('[{"name": "0 main", "sha": "a0", "leg": "linux-x86_64", "worker": "linux-x86_64-checked", ', 1, true) == 1,
    Find.matrix(asked))
  assert(#assert(Find.named(Find.message("train/run-5-1", asked))).tests == 2)
end

--- A second question leaves out what the first held, and goes to a leg that failed something else.
local function test_what_was_asked_is_not_asked_again()
  local before = assert(Find.asked(run_of({ ["linux-x86_64"] = { C } }, {}), points(), false))
  local asked = assert(Find.asked(run_of({ ["linux-x86_64"] = { C }, ["linux-aarch64"] = { C, D } }, {}), points(), false, before))
  assert(asked.leg == "linux-aarch64" and #asked.tests == 1 and asked.tests[1] ~= before.tests[1], table.concat(asked.tests, " "))
  assert(Find.asked(run_of({ ["linux-x86_64"] = { C } }, {}), points(), false, before) == nil)
end

--- The commit's message carries the question whole, and the first job makes the matrix of it.
local function test_the_question_goes_by_the_commits_message()
  local asked = assert(Find.asked(run_of({ ["linux-aarch64"] = { C, D, "test: FAIL  a.b_test test_f: no" } }, {}), points(), false))
  local message = Find.message("train/run-5-1", asked)
  assert(Find.message("train/run-5-1", assert(Find.named(message))) == message, message)
  local fake = StepFake.new()
  local function choose(text: string): integer
    return Find.choose(fake.step, function(_argv: {string}, _seconds: integer): ChangedPaths.Ran
      return { ok = true, output = text }
    end)
  end
  assert(choose(message) == 0)
  assert(fake.outputs[2] == "tests=a.b_test a.d_test", fake.outputs[2])
  local matrix = assert(fake.outputs[1])
  assert(matrix:find('at=[{"name": "0 main", "sha": "a0", "leg": "linux-aarch64", "worker": "linux-aarch64", "runner": "ubuntu-24.04-arm", ', 1, true) == 1 and
      matrix:find('{"name": "3 #3", "sha": "a3", ', 1, true) ~= nil, matrix)
  -- A test's name is a word of a command, so nothing else passes for one.
  for _, bad in ipairs({ "Fix\n", (message:gsub("a%.b_test", "$(x)"):gsub("a%.d_test", "a;d_test")), (message:gsub("At: [^\n]*\n", "")) }) do
    assert(choose(bad) == 1, bad)
  end
end

--- A train the compiler refused in one job, whose others go on, asks at once which commit does not build, and runs no test.
local function test_a_tree_that_does_not_build_is_asked_about()
  local asked = assert(Find.asked(run_of({ ["linux-x86_64-checked-1of4"] = { REFUSED }, ["linux-x86_64"] = { C } }, {}), points(), true))
  assert(asked.leg == "linux-x86_64" and #asked.tests == 0)
  local message = Find.message("train/run-5-1", asked)
  assert(#assert(Find.named(message)).points == 4, message)
  assert(Find.named((message:gsub("Test: [^\n]*\n", ""))) == nil and Find.named((message:gsub("Test: ", "Test: a.b_test test_c\nTest: "))) == nil)
  local fake = StepFake.new()
  assert(Find.choose(fake.step, function(_argv: {string}, _seconds: integer): ChangedPaths.Ran
    return { ok = true, output = message }
  end) == 0 and fake.outputs[2] == "tests=")
  local no: {string} = { REFUSED }
  local cases: {{said: {string:{string}}, passed: {string}, culprits: string, main?: boolean}} = {
    { said = { ["2 #2"] = no, ["3 #3"] = no }, passed = { "0 main", "1 #1" }, culprits = "#2" },
    -- A later change repaired it, or a job lost its runner, or failed otherwise: nobody can tell.
    { said = { ["2 #2"] = no }, passed = { "0 main", "1 #1", "3 #3" }, culprits = "" },
    { said = { ["1 #1"] = {}, ["2 #2"] = no, ["3 #3"] = no }, passed = { "0 main" }, culprits = "" },
    { said = { ["2 #2"] = { C }, ["3 #3"] = { C } }, passed = { "0 main", "1 #1" }, culprits = "" },
    { said = { ["0 main"] = no, ["1 #1"] = no, ["2 #2"] = no, ["3 #3"] = no }, passed = {}, culprits = "", main = true },
  }
  for i, case in ipairs(cases) do
    local found = Find.read(asked, run_of(case.said, case.passed))
    assert(table.concat(found.culprits, " ") == case.culprits and #found.tests == 0 and found.main == (case.main == true), "case " .. tostring(i))
  end
end

--- A change is at fault where a test fails with it and passed before it.
local function test_the_first_commit_that_fails_names_the_change()
  local record Case
    said: {string:{string}}
    passed: {string}
    culprits: string
    main?: boolean
  end
  local lost <const>: {string} = {}
  local many: mut {string} = { C }
  for i = 1, 9 do
    many[#many + 1] = "test: FAIL  a.x_test test_" .. tostring(i) .. ": no"
  end
  local cases: {Case} = {
    { said = { ["2 #2"] = { C }, ["3 #3"] = { C } }, passed = { "0 main", "1 #1" }, culprits = "#2" },
    { said = { ["1 #1"] = { D }, ["2 #2"] = { C, D }, ["3 #3"] = { C, D } }, passed = { "0 main" }, culprits = "#1 #2" },
    -- Main fails one of them itself; a change breaks the other.
    { said = { ["0 main"] = { C }, ["1 #1"] = { C }, ["2 #2"] = { C, D }, ["3 #3"] = { C, D } }, passed = {}, culprits = "#2", main = true },
    { said = { ["0 main"] = { C }, ["1 #1"] = { C }, ["2 #2"] = { C }, ["3 #3"] = { C } }, passed = {}, culprits = "", main = true },
    -- A job that gave no answer may have been the first.
    { said = { ["1 #1"] = lost, ["2 #2"] = { C }, ["3 #3"] = { C } }, passed = { "0 main" }, culprits = "" },
    { said = { ["1 #1"] = lost, ["3 #3"] = { C } }, passed = { "0 main", "2 #2" }, culprits = "#3" },
    { said = { ["2 #2"] = { C }, ["3 #3"] = { C } }, passed = { "0 main" }, culprits = "" },
    -- One that fails and then passes is a flake's, main's too.
    { said = { ["2 #2"] = { C } }, passed = { "0 main", "1 #1", "3 #3" }, culprits = "" },
    { said = { ["0 main"] = { C }, ["3 #3"] = { C } }, passed = { "1 #1", "2 #2" }, culprits = "" },
    { said = { ["2 #2"] = { C }, ["3 #3"] = { D } }, passed = { "0 main", "1 #1" }, culprits = "#3" },
    -- A module that did not load ran none of its tests.
    { said = { ["1 #1"] = { D, "test: FAIL  a.b_test: no such module" }, ["2 #2"] = { C, D }, ["3 #3"] = { C, D } }, passed = { "0 main" }, culprits = "#1" },
    -- So may one whose list was cut.
    { said = { ["1 #1"] = many, ["2 #2"] = { C, D }, ["3 #3"] = { C, D } }, passed = { "0 main" }, culprits = "#1" },
    -- It fails nowhere.
    { said = {}, passed = { "0 main", "1 #1", "2 #2", "3 #3" }, culprits = "" },
  }
  for i, case in ipairs(cases) do
    local asked: Find.Asked = { leg = "linux-x86_64", tests = { "a.b_test test_c", "a.d_test test_e" }, points = points() }
    local found = Find.read(asked, run_of(case.said, case.passed))
    local where = "case " .. tostring(i) .. ": " .. table.concat(found.culprits, " ")
    assert((#found.tests > 0) == (case.culprits ~= ""), where)
    assert(table.concat(found.culprits, " ") == case.culprits and found.main == (case.main == true), where)
  end
end
