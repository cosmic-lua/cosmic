--- Runs a jobfile's jobs, each after those it needs, a bounded number at once.
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

local enum Status
  "ok"
  "failed"
  "timeout"
  "skipped"
  "interrupted"
end

--- One job, checked, with what it left out filled in.
local record Job
  name: string
  cmd: {string}
  needs: {string}
  --- Seconds one attempt may run; nil for no limit.
  timeout?: number
  retries: integer
  env: {string: string}
  cwd?: string
end

local record Plan
  jobs: {string: Job}
  --- Every name, each after those it needs, else in byte order.
  order: {string}
end

--- How a job went.
local record Outcome
  mut status?: Status
  mut code?: integer
  mut attempts: integer
  mut start_ms?: integer
  mut end_ms?: integer
end

local record jobs
  type Status = Status
  type Job = Job
  type Plan = Plan
  type Outcome = Outcome

  --- How a plan is run.
  record Options
    parallel: integer
    --- Where each job's log goes; nil to discard what jobs write.
    logs?: string
  end
end

--- The strings of the array `value`, or nil where it is anything else.
local function strings_of(value: Json.Value?): {string}?
  local items = Json.array_of(value)
  if items == nil then return nil end
  local found: mut {string} = {}
  for _, item in ipairs(items) do
    local text = Json.string_of(item)
    if text == nil then return nil end
    found[#found + 1] = text
  end
  return found
end

--- The strings of the object `value`, by name, or nil where it is anything else.
local function named_strings(value: Json.Value?): {string: string}?
  local members = Json.object_of(value)
  if members == nil then return nil end
  local found: mut {string: string} = {}
  for name, item in pairs(members) do
    local text = Json.string_of(item)
    if text == nil then return nil end
    found[name] = text
  end
  return found
end

local function sorted_names(members: {string: Json.Value}): {string}
  local names: mut {string} = {}
  for name in pairs(members) do
    names[#names + 1] = name
  end
  table.sort(names)
  return names
end

local FIELDS <const>: {string: boolean} = {
  cmd = true, needs = true, timeout = true, retries = true, env = true, cwd = true,
}

--- The job `value` describes, or nil and its first problem.
local function job_of(name: string, value: Json.Value?): Job?, string
  local fields = Json.object_of(value)
  if fields == nil then return nil, "must be an object" end
  local cmd = strings_of(fields["cmd"])
  if cmd == nil or #cmd == 0 then return nil, "cmd must be a non-empty array of strings" end
  local needs: {string}? = if fields["needs"] == nil then {} else strings_of(fields["needs"]) end
  if needs == nil then return nil, "needs must be an array of strings" end
  local timeout = Json.number_of(fields["timeout"])
  if fields["timeout"] ~= nil and (timeout == nil or timeout <= 0) then
    return nil, "timeout must be a positive number"
  end
  local retries = if fields["retries"] == nil then 0 else Json.integer_of(fields["retries"]) end
  if retries == nil or retries < 0 then return nil, "retries must be a non-negative integer" end
  local env: {string: string}? = if fields["env"] == nil then {} else named_strings(fields["env"]) end
  if env == nil then return nil, "env must be an object of strings" end
  local cwd = Json.string_of(fields["cwd"])
  if fields["cwd"] ~= nil and cwd == nil then return nil, "cwd must be a string" end
  for _, field in ipairs(sorted_names(fields)) do
    if not (FIELDS[field] == true) then return nil, "unknown field " .. field end
  end
  return { name = name, cmd = cmd, needs = needs, timeout = timeout, retries = retries, env = env, cwd = cwd }, ""
end

--- The name of `names` not in `placed` whose needs all are, or nil.
local function next_ready(names: {string}, found: {string: Job}, placed: {string: boolean}): string?
  for _, name in ipairs(names) do
    local ready = not (placed[name] == true)
    for _, need in ipairs(assert(found[name]).needs) do
      ready = ready and placed[need] == true
    end
    if ready then return name end
  end
  return nil
end

--- A job in a cycle, reached from `name` through needs that are not `placed`.
local function in_cycle(name: string, found: {string: Job}, placed: {string: boolean}): string
  local seen: mut {string: boolean} = {}
  local at = name
  while not (seen[at] == true) do
    seen[at] = true
    for _, need in ipairs(assert(found[at]).needs) do
      if not (placed[need] == true) then
        at = need
        break
      end
    end
  end
  return at
end

--- The plan of the jobfile `text`, or nil and its first problem.
function jobs.plan(text: string): jobs.Plan?, string
  local value, why = Json.decode(text, { null_value = Json.null })
  if value == nil then return nil, "jobfile: " .. tostring(why) end
  local members = Json.object_of(value)
  if members == nil then return nil, "jobfile: must be an object of jobs" end
  local names = sorted_names(members)
  local found: mut {string: Job} = {}
  for _, name in ipairs(names) do
    local job, problem = job_of(name, members[name])
    if job == nil then return nil, "job " .. name .. ": " .. problem end
    found[name] = job
  end
  for _, name in ipairs(names) do
    for _, need in ipairs(assert(found[name]).needs) do
      if found[need] == nil then return nil, "job " .. name .. ": needs unknown job " .. need end
    end
  end
  local order: mut {string} = {}
  local placed: mut {string: boolean} = {}
  while #order < #names do
    local ready = next_ready(names, found, placed)
    if ready == nil then
      for _, name in ipairs(names) do
        if not (placed[name] == true) then
          return nil, "job " .. in_cycle(name, found, placed) .. ": needs form a cycle"
        end
      end
    else
      placed[ready] = true
      order[#order + 1] = ready
    end
  end
  return { jobs = found, order = order }, ""
end

local function log_path(logs: string, name: string): string
  return logs .. "/" .. name .. ".log"
end

local function close_log(log: Fs.File?)
  if log == nil then return end
  local _, _ = log:close()
end

--- A job with an attempt under way.
local record Running
  job: Job
  outcome: Outcome
  handle: Child.Handle
  log?: Fs.File
end

--- Makes an empty log in `logs` for each job of `plan`, or says why it cannot.
local function make_logs(plan: jobs.Plan, logs: string): boolean, string
  for _, name in ipairs(plan.order) do
    local path = log_path(logs, name)
    local made, why = Fs.mkdirs(Fs.dirname(path))
    if made == nil then return false, tostring(why) end
    local wrote, refused = Fs.write(path, "")
    if wrote == nil then return false, tostring(refused) end
  end
  return true, ""
end

--- Ends what `running` holds, all at once: SIGTERM, then SIGKILL to what is left. `now_ms` tells the time
--- each is found ended.
local function end_all(running: {Running}, now_ms: function(): integer)
  for _, entry in ipairs(running) do
    entry.outcome.status, entry.outcome.code, entry.outcome.end_ms = "interrupted", nil, nil
    local _, _ = entry.handle:stop()
  end
  local deadline = Clock.monotonic_ns() + Clock.ms(300)
  local left = #running
  while left > 0 and Clock.monotonic_ns() < deadline do
    left = 0
    for _, entry in ipairs(running) do
      -- Asking of a child that left others in its group ends them first, which takes a while.
      if Clock.monotonic_ns() >= deadline then break end
      if entry.outcome.end_ms == nil then
        local state, _ = entry.handle:try_wait()
        if state == nil or state.finished then
          entry.outcome.end_ms = now_ms()
        else
          left = left + 1
        end
      end
    end
    if left > 0 then
      local _, _ = Clock.sleep(Clock.ms(5))
    end
  end
  for _, entry in ipairs(running) do
    if entry.outcome.end_ms == nil then
      local _, _ = entry.handle:stop(sys.SIGKILL)
    end
  end
  for _, entry in ipairs(running) do
    local _, _ = entry.handle:close()
    entry.outcome.end_ms = entry.outcome.end_ms or now_ms()
    close_log(entry.log)
  end
end

--- Runs `plan` to its end, or until SIGTERM or SIGINT; each job's outcome by its name, or nil and why no
--- job was run.
function jobs.run(plan: jobs.Plan, options: jobs.Options): {string: jobs.Outcome}?, string
  local logs = options.logs
  if logs ~= nil then
    local made, why = make_logs(plan, logs)
    if not made then return nil, why end
  end
  local began = Clock.monotonic_ns()
  local guard <close> = assert(Signal.guard())
  local outcomes: mut {string: Outcome} = {}
  for _, name in ipairs(plan.order) do
    outcomes[name] = { attempts = 0 }
  end
  local running: mut {Running} = {}

  local function now_ms(): integer
    return (Clock.monotonic_ns() - began) // Clock.ms(1)
  end

  --- Starts attempts of `job` until one runs or none is left.
  local function start(job: Job, outcome: Outcome, log?: Fs.File)
    while outcome.attempts <= job.retries and guard:cancelled() == 0 do
      outcome.attempts = outcome.attempts + 1
      outcome.start_ms = outcome.start_ms or now_ms()
      local timeout_ns = Child.FOREVER
      if job.timeout ~= nil then
        timeout_ns = math.ceil(math.min(job.timeout, Poll.MOST_SECONDS) * Clock.seconds(1))
      end
      local handle = Child.start(job.cmd, { env = job.env, cwd = job.cwd, stdin = "null",
        stdout = if log ~= nil then log.fd else "null" end, stderr = "stdout", timeout_ns = timeout_ns })
      if handle ~= nil then
        -- Until this attempt ends the job has no status, so what needs it waits.
        outcome.status, outcome.code = nil, nil
        running[#running + 1] = { job = job, outcome = outcome, handle = handle, log = log }
        return
      end
      outcome.status, outcome.code, outcome.end_ms = "failed", nil, now_ms()
    end
    close_log(log)
  end

  --- Starts what may start, and marks what never will.
  local function advance()
    for _, name in ipairs(plan.order) do
      local job, outcome = assert(plan.jobs[name]), assert(outcomes[name])
      local ready = outcome.status == nil and outcome.attempts == 0
      for _, need in ipairs(job.needs) do
        local status = assert(outcomes[need]).status
        if ready and status ~= nil and status ~= "ok" then outcome.status = "skipped" end
        ready = ready and status == "ok"
      end
      if ready and #running < options.parallel then
        local log: Fs.File? = nil
        if logs ~= nil then log = assert(Fs.open_write(log_path(logs, name))) end
        start(job, outcome, log)
      end
    end
  end

  --- Records how the attempt at `index` ended, and starts the next where one is due.
  local function settle(index: integer)
    local entry = assert(table.remove(running, index))
    local result, _ = entry.handle:wait()
    local outcome = entry.outcome
    outcome.end_ms = now_ms()
    if result == nil then
      outcome.status = "interrupted"
    else
      outcome.status = if result.timed_out then "timeout" elseif result.ok then "ok" else "failed" end
      outcome.code = if result.timed_out then nil else result.code end
    end
    if outcome.status == "ok" or outcome.status == "interrupted" then
      close_log(entry.log)
    else
      start(entry.job, outcome, entry.log)
    end
  end

  while guard:cancelled() == 0 do
    -- A job that ends as it starts frees its place at once.
    local before = -1
    while before ~= #running do
      before = #running
      advance()
    end
    if #running == 0 then break end
    local handles: mut {Child.Handle} = {}
    for _, entry in ipairs(running) do
      handles[#handles + 1] = entry.handle
    end
    local done = Child.wait_any(handles, Clock.ms(50))
    for i, entry in ipairs(running) do
      if done ~= nil and rawequal(entry.handle, done) then
        settle(i)
        break
      end
    end
  end
  end_all(running, now_ms)
  for _, name in ipairs(plan.order) do
    local outcome = assert(outcomes[name])
    if outcome.status == nil then outcome.status = "skipped" end
  end
  local _, _ = guard:release()
  return outcomes, ""
end

local function or_null(n: integer?): Json.Value
  if n == nil then return Json.null end
  return n
end

--- The report of `outcomes` as JSON.
function jobs.report(outcomes: {string: jobs.Outcome}): string
  local shown: mut {string: Json.Value} = {}
  for name, outcome in pairs(outcomes) do
    shown[name] = {
      status = outcome.status or "skipped",
      code = or_null(outcome.code),
      attempts = outcome.attempts,
      start_ms = or_null(outcome.start_ms),
      end_ms = or_null(outcome.end_ms),
    }
  end
  return (assert(Json.encode({ jobs = shown })))
end

return jobs
