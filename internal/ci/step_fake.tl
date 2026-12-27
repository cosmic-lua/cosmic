--- A [`StepEnv.Step`] for tests, with no files or clock: every output,
--- line and wait is kept to read back. Test support.
local StepEnv = require("internal.ci.step_env")

local record StepFake
  record Fake
    step: StepEnv.Step
    --- Each line of the step's outputs, summary and standard output.
    outputs: {string}
    summaries: {string}
    printed: {string}
    --- Each wait, in seconds.
    sleeps: {integer}
  end
end

function StepFake.new(): StepFake.Fake
  local outputs: mut {string} = {}
  local summaries: mut {string} = {}
  local printed: mut {string} = {}
  local sleeps: mut {integer} = {}
  return { outputs = outputs, summaries = summaries, printed = printed, sleeps = sleeps, step = {
    output = function(line: string) outputs[#outputs + 1] = line end,
    summary = function(line: string) summaries[#summaries + 1] = line end,
    print = function(line: string) printed[#printed + 1] = line end,
    sleep = function(seconds: integer) sleeps[#sleeps + 1] = seconds end,
  } }
end

--- What `lines` hold, each ending in a newline, as the files the live
--- step appends to would.
function StepFake.text(lines: {string}): string
  if #lines == 0 then return "" end
  return table.concat(lines, "\n") .. "\n"
end

return StepFake
