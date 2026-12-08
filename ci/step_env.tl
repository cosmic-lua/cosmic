--- Reads of a workflow step's environment that the steps share, and
--- the shape of a driver command that runs one.
local Fs = require("cosmic.fs")
local Seams = require("ci.seams")

local record StepEnv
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
  if value == nil or value < 0 then return nil, name .. " is no whole number: " .. text end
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

--- Runs `action` as `driver.tl NAME`, which takes no arguments (`argv`
--- must be empty): what it returns, unless empty, goes to stdout and the
--- status is 0; what it raises is named on stderr and the status is 1.
function StepEnv.run_command(name: string, argv: {string}, action: function(): string): integer
  local called, answer = pcall(function(): string
    assert(argv[1] == nil, "usage: driver.tl " .. name)
    return action()
  end)
  if not called then
    local _, _ = Fs.put(Fs.stderr, name .. ": " .. tostring(answer) .. "\n")
    return 1
  end
  if answer is string and answer ~= "" then assert(Fs.put(Fs.stdout, answer .. "\n")) end
  return 0
end

return StepEnv
