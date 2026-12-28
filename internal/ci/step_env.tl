--- What the steps of the workflows share: reads of a step's environment,
--- where its words go, and the shape of a driver command that runs one.
local Clock = require("cosmic.clock")
local Descriptor = require("internal.ci.descriptor")
local Seams = require("internal.ci.seams")

local record StepEnv
  --- Where a step's words go, and its waits, as one record a test
  --- replaces ([`internal.ci.step_fake`]). None of these raises.
  record Step
    --- A line of the step's outputs ($GITHUB_OUTPUT), `name=value`.
    output: function(line: string)
    --- A line of the job's summary ($GITHUB_STEP_SUMMARY), if it has one.
    summary: function(line: string)
    --- A line on the step's standard output.
    print: function(line: string)
    --- Waits `seconds`.
    sleep: function(seconds: integer)
  end
end

--- `env[name]`, which must be set and not empty. A missing one raises: it is
--- the workflow's mistake, not the step's.
function StepEnv.required(env: {string:string}, name: string): string
  local value = env[name]
  assert(value ~= nil and value ~= "", "missing required environment variable: " .. name)
  return value
end

--- A whole number of `name` in `env`, `default` where it names none, nil
--- and why where it is no whole number.
function StepEnv.whole(env: {string:string}, name: string, default: integer): integer?, string
  local text = env[name]
  if text == nil or text == "" then return default, "" end
  local value = math.tointeger(tonumber(text))
  if value == nil or value < 0 then return nil, name .. " is not a whole number: " .. text end
  return value, ""
end

--- Appends `text`, as given, to the file the step variable `name` names in
--- `env`, through [`Seams.calls`] so a test can stand in for the write. Where
--- `name` is unset or empty, `fallback` takes the text (a run by hand), or
--- nothing does. True, or false and why.
local function append(env: {string:string}, name: string, text: string,
                      fallback?: function(text: string)): boolean, string
  local path = env[name]
  if path == nil or path == "" then
    if fallback ~= nil then fallback(text) end
    return true, ""
  end
  return Seams.calls().fs_append(path, text)
end

--- Appends `text` to the step's outputs, $GITHUB_OUTPUT (`name=value` lines),
--- as [`append`] does.
function StepEnv.output(env: {string:string}, text: string, fallback?: function(text: string)): boolean, string
  return append(env, "GITHUB_OUTPUT", text, fallback)
end

--- Appends `text` to the job's summary page, $GITHUB_STEP_SUMMARY, as
--- [`append`] does.
function StepEnv.summary(env: {string:string}, text: string, fallback?: function(text: string)): boolean, string
  return append(env, "GITHUB_STEP_SUMMARY", text, fallback)
end

--- Appends `text` to the variables the job's later steps get, $GITHUB_ENV
--- (`NAME=value` lines), as [`append`] does.
function StepEnv.variables(env: {string:string}, text: string, fallback?: function(text: string)): boolean, string
  return append(env, "GITHUB_ENV", text, fallback)
end

--- The step the process's environment `env` names. An output goes to
--- standard output where `env` names no file for it (a run by hand).
function StepEnv.live(env: {string:string}): StepEnv.Step
  local function put(text: string)
    local _, _ = Descriptor.put(Descriptor.stdout, text)
  end
  return {
    output = function(line: string)
      local _, _ = StepEnv.output(env, line .. "\n", put)
    end,
    summary = function(line: string)
      local _, _ = StepEnv.summary(env, line .. "\n")
    end,
    print = function(line: string) put(line .. "\n") end,
    sleep = function(seconds: integer)
      local _, _ = Clock.sleep(Clock.seconds(seconds))
    end,
  }
end

--- Runs `action` as `cosmic-ci NAME`, which takes no arguments (`argv`
--- must be empty): what it returns, unless empty, goes to stdout and the
--- status is 0; what it raises is named on stderr and the status is 1.
function StepEnv.run_command(name: string, argv: {string}, action: function(): string): integer
  local called, answer = pcall(function(): string
    assert(argv[1] == nil, "usage: cosmic-ci " .. name)
    return action()
  end)
  if not called then
    local _, _ = Descriptor.put(Descriptor.stderr, name .. ": " .. tostring(answer) .. "\n")
    return 1
  end
  if answer is string and answer ~= "" then
    assert(Descriptor.put(Descriptor.stdout, answer .. "\n"))
  end
  return 0
end

return StepEnv
