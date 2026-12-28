--- CI policy around the running driver's build-free cache maintenance.
--- The driver owns formats; incomplete reports withhold save outputs.
---
--- `digest=<hex>` in $GITHUB_OUTPUT is a SHA-256 of the retained rows,
--- every column but `used_ns`, which each run stamps again. A save's key is
--- the cache's prefix and that digest, so a run that kept only rows already
--- saved names that entry's key again and saves nothing new. Unknown tables
--- and unreadable caches are retained and reported.
local BuildPaths = require("internal.ci.build_paths")
local Child = require("cosmic.child")
local Seams = require("internal.ci.seams")
local StepEnv = require("internal.ci.step_env")
local String = require("cosmic.string")
local Shape = require("cosmic.shape")

local record CacheTrim
  enum Family
    "compiles"
    "verdicts"
  end
  record Request
    mut family: Family
    paths: {string}
    since_ns?: integer
    whole: boolean
  end
  --- What a trim said: standard output and the diagnostics.
  record Said
    out: string
    err: string
  end
  --- The result of a driver command: its exit status and output.
  record Command
    mut code: integer
    mut out: string
    mut err: string
  end
end
local enum State
  "trimmed"
  "kept"
  "missing"
  "failed"
end
local record File
  path: string
  state: State
  reason: string
  kept?: integer
  removed?: integer
  before_bytes?: integer
  after_bytes?: integer
  reached?: boolean
  unknown_tables: {string}
  unstamped_tables: {string}
  removed_set_aside: {string}
end
local record Report
  version: integer
  files: {File}
  digest?: string
  warnings: {string}
end
local REPORT <const> = Shape.record_of("Report")
--- A report is bounded metadata, not cache contents. Truncation fails closed.
local report_limit <const> = 4 * 1024 * 1024

local function report(text: string, request: CacheTrim.Request): Report?, string
  local paths = request.paths
  local value, why = REPORT:decode_into(text)
  if value == nil then return nil, tostring(why) end
  if value.version ~= 1 then return nil, "unsupported cache report version" end
  if #value.files ~= #paths then return nil, "cache report lists a different set of files" end
  if #value.warnings > 0 then
    return nil, "cache report says maintenance was incomplete: " .. table.concat(value.warnings, "; ")
  end
  local present = false
  for i, file in ipairs(value.files) do
    if file.path ~= paths[i] then return nil, "cache report lists a different set of files" end
    if file.state == "failed" then return nil, file.path .. ": " .. file.reason end
    present = present or file.state ~= "missing"
    for _, n in ipairs({ file.kept or 0, file.removed or 0, file.before_bytes or 0, file.after_bytes or 0 }) do
      if n < 0 then return nil, "cache report has a negative count" end
    end
    -- Compiles in a format the driver does not know are never cut, so saving them would grow the cache with each run.
    for _, name in ipairs(file.unknown_tables) do
      if name:match("^compiled_v%d+$") ~= nil then
        return nil, "cache holds an unknown compile format, " .. name
      end
    end
  end
  if value.digest ~= nil and not present then
    return nil, "cache report digests no existing file"
  end
  local digest = value.digest
  if digest ~= nil and (#digest ~= 64 or not digest:match("^[0-9a-f]+$")) then
    return nil, "cache report has an invalid digest"
  end
  return value, ""
end

local function output(env: {string:string}, values: string): string
  if values == "" then return "" end
  local ok, why = StepEnv.output(env, values)
  return if ok then "" else why end
end

--- What [`invoke`] returned, kept where the function that runs it under `pcall` can read it.
local record Invoked
  mut report?: Report
  mut trouble: string
end

--- Runs the driver's trim of `request`'s files and reads its report.
local function invoke(request: CacheTrim.Request): Invoked
  local words: mut {string} = { "cache", "trim", request.family }
  for _, path in ipairs(request.paths) do
    words[#words + 1] = path
  end
  if request.whole then
    words[#words + 1] = "--whole"
  else
    words[#words + 1] = "--since-ns"
    words[#words + 1] = tostring(request.since_ns)
  end
  words[#words + 1] = "--json"
  local driver = BuildPaths.driver(words, Seams.calls().env_all())
  local result, trouble = Seams.calls().child_run(driver.argv, { timeout_ns = Child.FOREVER, env = driver.env, fds = driver.fds,
    stdout = "capture", stderr = "capture", capture_limit = report_limit })
  if result == nil then return { trouble = trouble } end
  if result.truncated then return { trouble = "cache maintenance report was truncated" } end
  if not result.ok then
    return { trouble = "cache maintenance ended " .. tostring(result.code or result.signal) .. ": " ..
        (result.stderr or "") }
  end
  local decoded, decode_trouble = report(result.stdout or "", request)
  if decoded == nil then return { trouble = decode_trouble } end
  return { report = decoded, trouble = result.stderr or "" }
end

--- Trims `request`'s files, and publishes save outputs only from a complete
--- validated report. A signal ends the driver before it publishes any.
function CacheTrim.run(request: CacheTrim.Request, env: {string:string}): CacheTrim.Said
  local verb = request.family .. "-trim"
  local value: Report? = nil
  local trouble = ""
  if #request.paths > 0 then
    local invoked: Invoked = { trouble = "" }
    local ok, raised = pcall(function()
      local answered = invoke(request)
      invoked.report, invoked.trouble = answered.report, answered.trouble
    end)
    if ok then value, trouble = invoked.report, invoked.trouble else trouble = tostring(raised) end
  end
  if value == nil then
    return { out = "", err = if trouble == "" then "" else verb .. ": " .. trouble .. "\n" end }
  end
  local lines: mut {string} = {}
  for _, file in ipairs(value.files) do
    local line = verb .. ": " .. file.path .. ": " .. file.state
    local kept = file.kept
    if kept ~= nil then line = line .. "; kept " .. tostring(kept) end
    local removed = file.removed
    if removed ~= nil then line = line .. ", removed " .. tostring(removed) end
    local after_bytes = file.after_bytes
    local before_bytes = file.before_bytes
    if before_bytes ~= nil and after_bytes ~= nil then
      line = line .. "; " .. tostring(before_bytes) .. " -> " .. String.counted(after_bytes, "byte")
    end
    lines[#lines + 1] = line .. "\n"
    if #file.removed_set_aside > 0 then
      lines[#lines + 1] = verb .. ": removed set aside files: " .. table.concat(file.removed_set_aside, ", ") .. "\n"
    end
    for _, names in ipairs({ file.unknown_tables, file.unstamped_tables }) do
      if #names > 0 then
        trouble = trouble .. verb .. ": " .. file.path .. ": kept tables: " .. table.concat(names, ", ") .. "\n"
      end
    end
  end
  for _, warning in ipairs(value.warnings) do
    trouble = trouble .. verb .. ": " .. warning .. "\n"
  end
  local values = ""
  local digest = value.digest
  if digest ~= nil then
    values = "digest=" .. digest .. "\n"
    lines[#lines + 1] = verb .. ": digest " .. digest .. "\n"
  end
  local unsaid = output(env, values)
  if unsaid ~= "" then trouble = trouble .. verb .. ": " .. unsaid .. "\n" end
  return { out = table.concat(lines), err = trouble }
end

--- Returns the SINCE argument in nanoseconds, or nil if it is invalid, negative, or would overflow on multiplication.
function CacheTrim.since(argv: {string}): integer?
  local since = math.tointeger(tonumber(argv[1] or ""))
  if since == nil or since < 0 or since > math.maxinteger // 1000000000 then return nil end
  return since * 1000000000
end

return CacheTrim
