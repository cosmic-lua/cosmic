local Fs = require("cosmic.fs")
local StepEnv = require("internal.ci.step_env")

local function test_required_raises_on_missing_or_empty()
  assert(StepEnv.required({ A = "x" }, "A") == "x")
  local ok, trouble = pcall(StepEnv.required, { A = "" }, "A")
  assert(not ok)
  assert(tostring(trouble):find("missing required environment variable: A", 1, true) ~= nil)
  ok, trouble = pcall(StepEnv.required, {}, "B")
  assert(not ok)
  assert(tostring(trouble):find("variable: B", 1, true) ~= nil)
end

local function test_whole_defaults_and_refuses()
  local value, why = StepEnv.whole({}, "N", 7)
  assert(value == 7 and why == "")
  value, why = StepEnv.whole({ N = "" }, "N", 7)
  assert(value == 7 and why == "")
  value, why = StepEnv.whole({ N = "12" }, "N", 7)
  assert(value == 12 and why == "")
  value, why = StepEnv.whole({ N = "-1" }, "N", 7)
  assert(value == nil and why == "N is not a whole number: -1")
  value, why = StepEnv.whole({ N = "1.5" }, "N", 7)
  assert(value == nil and why == "N is not a whole number: 1.5")
  value, why = StepEnv.whole({ N = "x" }, "N", 7)
  assert(value == nil and why == "N is not a whole number: x")
end

--- Each writer appends to the file its own variable names, as given and after what is there.
local function test_writers_append_to_their_own_file(tmp: string)
  local env = { GITHUB_OUTPUT = tmp .. "/output", GITHUB_STEP_SUMMARY = tmp .. "/summary", GITHUB_ENV = tmp .. "/env" }
  assert(Fs.write(env.GITHUB_OUTPUT, "a=1\n"))
  assert(StepEnv.output(env, "b=2\n"))
  assert(StepEnv.summary(env, "page"))
  assert(StepEnv.variables(env, "X=y\n"))
  assert(assert(Fs.read(env.GITHUB_OUTPUT)) == "a=1\nb=2\n")
  assert(assert(Fs.read(env.GITHUB_STEP_SUMMARY)) == "page")
  assert(assert(Fs.read(env.GITHUB_ENV)) == "X=y\n")
end

--- With its variable unset or empty a writer hands the text to the fallback, or drops it where there is none.
local function test_writers_without_a_file_take_the_fallback()
  local said: mut {string} = {}
  local function say(text: string) said[#said + 1] = text end
  assert(StepEnv.output({}, "b=2\n", say))
  assert(StepEnv.summary({ GITHUB_STEP_SUMMARY = "" }, "page", say))
  local ok, why = StepEnv.variables({}, "X=y\n")
  assert(ok and why == "")
  assert(#said == 2 and said[1] == "b=2\n" and said[2] == "page")
end

--- The live step's output and summary are lines of their files.
local function test_the_live_step_writes_lines(tmp: string)
  local step = StepEnv.live({ GITHUB_OUTPUT = tmp .. "/output", GITHUB_STEP_SUMMARY = tmp .. "/summary" })
  step.output("a=1")
  step.output("b=2")
  step.summary("page")
  assert(assert(Fs.read(tmp .. "/output")) == "a=1\nb=2\n")
  assert(assert(Fs.read(tmp .. "/summary")) == "page\n")
end

--- A write that fails says why, naming the file.
local function test_writer_reports_a_failed_append(tmp: string)
  local ok, why = StepEnv.output({ GITHUB_OUTPUT = tmp .. "/missing/output" }, "b=2\n")
  assert(not ok and why:find(tmp .. "/missing/output", 1, true) ~= nil, why)
end
