--- `jobs`: runs the jobs a JSON file names.
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local jobs = require("jobs")

local function run(got: Flags.Parsed): integer
  local function complain(why: string): integer
    Flags.std_io().err("jobs: " .. why)
    return Flags.FAILED
  end
  local text, unread = Fs.read(got.words[1] or "")
  if text == nil then return complain(tostring(unread)) end
  local plan, problem = jobs.plan(text)
  if plan == nil then return complain(problem) end
  local logs = got.values["--logs"]
  local outcomes, why = jobs.run(plan, { parallel = got.integers["--parallel"] or 2, logs = logs })
  if outcomes == nil then return complain(why) end
  print(jobs.report(outcomes))
  for _, outcome in pairs(outcomes) do
    if outcome.status ~= "ok" then return Flags.FAILED end
  end
  return 0
end

local COMMAND <const>: Flags.Command = {
  about = "run a jobfile's jobs and report on them as JSON",
  usage = "[options] <jobfile>",
  run = run,
  spec = {
    ["--parallel"] = { value = "n", integer = { min = 1 }, about = "run at most n jobs at once (2)" },
    ["--logs"] = { value = "dir", about = "keep each job's output in <dir>/<name>.log" },
  },
}

return function(argv: {string}): integer
  if argv[1] == "help" and argv[2] == nil then argv = { "help", "run" } end
  return Flags.main(argv, { run = COMMAND }, "jobs")
end
