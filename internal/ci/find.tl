--- Finds which change in a failed train is at fault in one pass: a find.yml run tests main and each commit of the
--- train in parallel, running only the tests that failed. The first commit where a test fails holds the change that
--- broke it. If the compiler refuses the train, each commit is built with no tests: the first commit that does not
--- build holds that change.
---
--- internal/ci/train.tl requests a find run with a branch named `find/<the train's name without train/run->`, or with
--- `-again` appended for new failures on a second attempt. The branch holds the train plus one empty commit whose
--- message ([`Find.message`]) lists the leg, the tests, and the commits. The first job in find.yml reads that message
--- (`cosmic-ci find-jobs`), and `cosmic-ci platform named-suite` runs the tests in each remaining job. The run lands
--- nothing and reports no `ci`: its job names and annotations are the whole answer ([`Find.read`]).
local ChangedPaths = require("internal.ci.changed_paths")
local StepEnv = require("internal.ci.step_env")
local Env = require("cosmic.env")
local Failures = require("internal.ci.failures")
local Jobs = require("internal.ci.jobs")
local FailedJobs = require("internal.ci.failed_jobs")

local record Find
  --- One commit that is tested.
  record Point
    --- `main`, or the pull request this commit holds, such as `#12`.
    name: string
    sha: string
  end
  record Asked
    --- The leg the tests run on, one they failed on.
    leg: string
    --- Each entry is `module name`; empty if the run checks which commit does not build.
    tests: {string}
    --- Main first, then the train's commits, oldest first.
    points: {Point}
  end
  record Found
    --- The names of the points at fault, in their order.
    culprits: {string}
    --- The tests the culprits break, formatted as in [`Find.Asked`]; empty if they break the build.
    tests: {string}
    --- True if main itself fails one of the tests or fails to build.
    main: boolean
  end
end

--- The legs whose test failures are considered, in preference order: native suites first, then checked suites. Most
--- failures in a checked suite also happen in a native suite, and the checked core takes about 90 seconds longer to
--- build.
local LEGS <const>: {string} = { "linux-x86_64", "linux-aarch64", "alpine-x86_64", "linux-x86_64-checked-narrowing",
  "linux-x86_64-checked" }
--- Maximum number of tests one run looks for; GitHub keeps 10 annotations per step.
local MOST <const> = 10
--- Maximum number of points: what a train holds, with room.
local MOST_POINTS <const> = 40

--- Returns up to `most` failing tests reported in `said`, each formatted as `module name`.
local function named_in(said: {string}, most: integer): {string}
  local found: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, line in ipairs(Failures.pick(table.concat(said, "\n"))) do
    local module, test = line:match("^test: FAIL  ([%w_%.]+_test) (test_[%w_]+)")
    if module ~= nil and test ~= nil then
      local both = module .. " " .. test
      if seen[both] == nil and #found < most then
        seen[both] = true
        found[#found + 1] = both
      end
    end
  end
  return found
end

--- Returns the tests reported by two or more jobs in `failed`, as a set. Excludes the gate job, which combines the
--- other jobs.
local function shared(failed: FailedJobs.Run): {string:boolean}
  local seen, twice: mut {string:boolean}, mut {string:boolean} = {}, {}
  for _, job in ipairs(failed.jobs) do
    if job.name ~= "ci" then
      for _, test in ipairs(named_in(job.said, MOST)) do
        if seen[test] == true then twice[test] = true end
        seen[test] = true
      end
    end
  end
  return twice
end

--- Returns the leg for job `name`, which may be a shard such as `linux-x86_64-checked-2of4`.
local function leg_of(name: string): string
  return (name:gsub("%-%d$", ""):gsub("%-%dof%d$", ""))
end

--- Returns what to ask for `failed` at `points`, or nil if the compiler refused nothing and no leg has a failing test
--- left to ask about under the rules below. A leg that reports a test that another job also failed is chosen before
--- other legs. If `agreed` is true, only tests failed by multiple jobs are included. One job refused by the compiler
--- is enough to ask which commit does not build: the other jobs refuse the same tree. Tests already in `before`, an
--- earlier question for the same train, are not asked again.
function Find.asked(failed: FailedJobs.Run, points: {Find.Point}, agreed: boolean, before?: Find.Asked): Find.Asked?
  if failed.unbuilt then return { leg = "linux-x86_64", tests = {}, points = points } end
  local answered: mut {string:boolean} = {}
  if before ~= nil then
    for _, test in ipairs(before.tests) do
      answered[test] = true
    end
  end
  local twice = shared(failed)
  local other: Find.Asked? = nil
  for _, leg in ipairs(LEGS) do
    local all, both: mut {string}, mut {string} = {}, {}
    for _, job in ipairs(failed.jobs) do
      if leg_of(job.name) == leg then
        for _, test in ipairs(named_in(job.said, MOST)) do
          if answered[test] ~= true and #all < MOST then
            all[#all + 1] = test
            if twice[test] == true then both[#both + 1] = test end
          end
        end
      end
    end
    if #both > 0 then
      return { leg = leg, tests = if agreed then both else all end, points = points }
    end
    if other == nil and #all > 0 then other = { leg = leg, tests = all, points = points } end
  end
  return if agreed then nil else other end
end

--- Returns the commit message requesting `asked` for train `name`.
function Find.message(name: string, asked: Find.Asked): string
  local lines: mut {string} = { "Find what broke " .. name, "", "Leg: " .. asked.leg }
  if #asked.tests == 0 then lines[#lines + 1] = "Test: none, only the build" end
  for _, test in ipairs(asked.tests) do
    lines[#lines + 1] = "Test: " .. test
  end
  for _, point in ipairs(asked.points) do
    lines[#lines + 1] = "At: " .. point.name .. " " .. point.sha
  end
  return table.concat(lines, "\n") .. "\n"
end

--- Returns what `message` requests, or nil if `message` is not a [`Find.message`].
function Find.named(message: string): Find.Asked?
  local leg = message:match("\nLeg: ([%w_%-]+)\n")
  local tests: mut {string} = {}
  local points: mut {Find.Point} = {}
  for test in message:gmatch("\nTest: ([%w_%.]+_test test_[%w_]+)%f[\n]") do
    tests[#tests + 1] = test
  end
  for name, sha in message:gmatch("\nAt: (#?%w+) (%x+)%f[\n]") do
    points[#points + 1] = { name = name, sha = sha }
  end
  local builds = message:find("\nTest: none, only the build\n", 1, true) ~= nil
  if leg == nil or (#tests == 0) ~= builds or #points == 0 or #points > MOST_POINTS then
    return nil
  end
  return { leg = leg, tests = tests, points = points }
end

--- Returns the name of the job that tests the point at 0-based `index` in `points`.
local function job_name(index: integer, point: Find.Point): string
  return tostring(index) .. " " .. point.name
end

--- Returns the findings from the run of `asked` whose results are in `failed`. A test is blamed on a commit if it
--- passes at the previous commit, fails at that commit, and does not pass at any later commit (which would show a
--- flake; the last commit has no later commit to show one). A job that ended without reporting any test, such as one
--- that lost its runner, counts as neither a pass nor a failure.
function Find.read(asked: Find.Asked, failed: FailedJobs.Run): Find.Found
  local said: mut {string:FailedJobs.Job} = {}
  for _, job in ipairs(failed.jobs) do
    said[job.name] = job
  end
  --- Returns the verdict of point `index` for `test` (or nil to check the build): "passes", "fails", or "" if there
  --- is no verdict.
  local function at(index: integer, test?: string): string
    local point = asked.points[index + 1]
    if point == nil then return "" end
    local name = job_name(index, point)
    if failed.passed[name] == true then return "passes" end
    local job = said[name]
    if job == nil then return "" end
    if test == nil then return if job.unbuilt then "fails" else "" end end
    local tests = named_in(job.said, MOST)
    for _, each in ipairs(tests) do
      if each == test then return "fails" end
    end
    -- Other lines in `job.said` may explain why `test` did not run (such as a module failing to load), and a
    -- truncated list may leave `test` out.
    return if #tests > 0 and #tests == #job.said and #tests < MOST then "passes" else "" end
  end
  local main = false
  local guilty: mut {integer:boolean} = {}
  local broken: mut {string} = {}
  --- Evaluates the points' verdicts for `test` (or nil for the build) and returns true if a change broke it.
  local function judged(test?: string): boolean
    local first: integer? = nil
    local flakes = false
    for index = 0, #asked.points - 1 do
      local here = at(index, test)
      if first == nil and here == "fails" then first = index end
      flakes = flakes or (first ~= nil and here == "passes")
    end
    if first == nil or flakes then return false end
    if first == 0 then
      main = true
      return false
    end
    if at(first - 1, test) ~= "passes" then return false end
    guilty[first] = true
    return true
  end
  if #asked.tests == 0 then judged() end
  for _, test in ipairs(asked.tests) do
    if judged(test) then broken[#broken + 1] = test end
  end
  local culprits: mut {string} = {}
  for index, point in ipairs(asked.points) do
    if guilty[index - 1] == true then culprits[#culprits + 1] = point.name end
  end
  return { culprits = culprits, tests = broken, main = main }
end

--- Returns the matrix for find.yml's `at` job as JSON.
function Find.matrix(asked: Find.Asked): string
  local jobs: mut {string} = {}
  for i, point in ipairs(asked.points) do
    jobs[i] = Jobs.at(asked.leg, job_name(i - 1, point), point.sha)
  end
  return "[" .. table.concat(jobs, ", ") .. "]"
end

--- Reads HEAD's message with `git` and writes `at=` (the matrix) and `tests=` (the test modules separated by spaces)
--- to `step`'s outputs. Returns 0, or 1 if HEAD asks for nothing.
function Find.choose(step: StepEnv.Step, git: ChangedPaths.Git): integer
  local message = git({ "log", "-1", "--format=%B", "HEAD" }, 60)
  local asked = if message.ok then Find.named(message.output) else nil end
  if asked == nil then
    step.print("find-jobs: HEAD's commit message does not name a leg, a test and a commit to check (internal/ci/find.tl)")
    return 1
  end
  local modules: mut {string} = {}
  local seen: mut {string:boolean} = {}
  for _, test in ipairs(asked.tests) do
    local module = test:match("^%S+") or ""
    if seen[module] == nil then
      seen[module] = true
      modules[#modules + 1] = module
    end
  end
  step.output("at=" .. Find.matrix(asked))
  step.output("tests=" .. table.concat(modules, " "))
  return 0
end

--- Runs `cosmic-ci find-jobs` in the process's environment.
function Find.command(_argv: {string}): integer
  local env = Env.all()
  return Find.choose(StepEnv.live(env), ChangedPaths.live_git(env))
end

return Find
