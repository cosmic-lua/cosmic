--- The result.json of one eval run, built from what [`solve`] and the
--- grader left in the arena: the transcript's `init` and final `result`
--- events, the timestamps and exit status beside PROMPT.md, and the
--- grade. The fields are eval/README.md's "reporting a run"; a value
--- the run does not supply is `null`, never 0.
---
---     cosmic --standalone eval/result.tl <arena> [--grade-exit N] [--model M]
---         [--commit C] [--max-turns N] [--timeout S]
---
--- It writes <arena>/result.json. [`result`] runs this on the
--- bootstrap cosmic, as [`solve`] runs eval/solve.tl: it requires
--- `cosmic.*` modules only.
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local Json = require("cosmic.json")
local Log = require("cosmic.log")
local Stream = require("cosmic.stream")
local Time = require("cosmic.time")

local record Result
  --- What the arena holds beside the transcript, each nil where it is
  --- not there.
  record Files
    --- The transcript's text.
    transcript?: string
    started_at?: string
    finished_at?: string
    --- The solver's exit status, as text.
    exit_code?: string
    --- eval/summarize's report.
    summary?: string
  end

  --- What the grader said: its exit status, nil when it did not run.
  record Grade
    mut exit_code?: integer
    --- The log that holds its lines, as a path under the arena.
    mut log?: string
  end

  --- What the caller knows that the arena does not.
  record Meta
    mut model?: string
    mut max_turns?: integer
    mut timeout?: integer
    --- The commit of the binary under test.
    mut commit?: string
    --- The commit of this harness.
    mut harness_commit?: string
  end
end

--- The order the fields are written in.
local ORDER <const>: {string} = {
  "runner", "model", "reasoning_effort", "claude_code_version", "commit", "harness_commit",
  "started_at", "finished_at", "elapsed_seconds", "status", "deadline_method", "max_turns",
  "timeout_seconds", "exit_code", "result_subtype", "is_error", "grade_exit_code", "grade_verdict",
  "grade_log", "contamination", "transcript", "turns", "tool_calls", "cost_usd", "input_tokens",
  "output_tokens", "thinking_tokens", "cache_creation_input_tokens", "cache_read_input_tokens",
  "tools", "skills", "mcp_servers",
}

--- `line` as a JSON object, or nil: a `null` stays [`Json.null`], so a transcript event that holds
--- one in an array is read whole.
local function decode(line: string): {string: Json.Value}?
  local value, _ = Json.decode(line, { max_depth = 1000, lone_surrogates = true, null_value = Json.null })
  local object, _ = Json.to_object(value)
  return object
end

--- `value` as a [`Json.Value`] where it is one, else [`Json.null`]: a field
--- the transcript lacks, or holds as something JSON cannot say, is unavailable.
local function available(value: Json.Value?): Json.Value
  if value == nil then return Json.null end
  return value
end

--- `event[key]`, [`Json.null`] where there is no event or no such key
--- (a `false` is a value).
local function reported_field(event: {string: Json.Value}?, key: string): Json.Value
  if event == nil then return Json.null end
  return available(event[key])
end

local function number(value: Json.Value?): Json.Value
  if value is number then return value end
  return Json.null
end

local function stamp(text: string?): integer?
  if text == nil then return nil end
  local ns, _ = Time.parse_rfc3339((text:gsub("%s+$", "")))
  return ns
end

local function integer_of(text: string?): integer?
  if text == nil then return nil end
  return math.tointeger(tonumber((text:gsub("%s+$", ""))))
end

--- The word for how the run ended: `timeout` when the solver's status
--- was 124, `no_result` when no `result` event closes the transcript
--- under any other status (a crash), `turn_cap` when the CLI stopped at
--- --max-turns, `api_error` when it reports an error of any other kind,
--- else `completed`.
local function status_of(exit_code: integer?, result: {string: Json.Value}?): string
  if exit_code == 124 then return "timeout" end
  if result == nil then return "no_result" end
  if result["subtype"] == "error_max_turns" then return "turn_cap" end
  local subtype = result["subtype"]
  if result["is_error"] == true or (subtype ~= nil and subtype ~= Json.null and subtype ~= "success") then
    return "api_error"
  end
  return "completed"
end

--- The grade's verdict word for its exit status: PASS, FAIL, TIMEOUT
--- (the grader's deadline) or ERROR for any other (a usage error).
function Result.verdict(code: integer?): Json.Value
  if code == nil then return Json.null end
  if code == 0 then return "PASS" end
  if code == 1 then return "FAIL" end
  if code == 124 then return "TIMEOUT" end
  return "ERROR"
end

--- The result.json fields, as a table with [`Json.null`] for each value
--- that is unavailable, for a transcript's text (nil when there is
--- none), the arena's `files`, the `grade` and what the caller knows.
function Result.build(transcript: string?, files: Result.Files, grade: Result.Grade,
                      meta?: Result.Meta): {string: Json.Value}
  meta = meta or {}
  local init: {string: Json.Value}? = nil
  local result: {string: Json.Value}? = nil
  local tool_calls = 0
  if transcript ~= nil then
    for line in transcript:gsub("\r\n?", "\n"):gmatch("[^\n]+") do
      local event = decode(line)
      if event ~= nil then
        local kind = event["type"]
        if kind == "system" and event["subtype"] == "init" then
          init = event
        elseif kind == "result" then
          result = event
        elseif kind == "assistant" then
          local message, _ = Json.to_object(event["message"])
          local content: Json.Value? = nil
          if message ~= nil then content = message["content"] end
          local parts, _ = Json.to_array(content)
          if parts ~= nil then
            for _, part in ipairs(parts) do
              local entry, _ = Json.to_object(part)
              if entry ~= nil and entry["type"] == "tool_use" then
                tool_calls = tool_calls + 1
              end
            end
          end
        end
      end
    end
  end
  local usage: {string: Json.Value} = {}
  if result ~= nil then
    local reported, _ = Json.to_object(result["usage"])
    if reported ~= nil then usage = reported end
  end
  local details: {string: Json.Value} = {}
  local detailed, _ = Json.to_object(usage["output_tokens_details"])
  if detailed ~= nil then details = detailed end
  local function from_init(key: string): Json.Value
    if init == nil then return Json.null end
    return available(init[key])
  end
  local exit_code = integer_of(files.exit_code)
  local started, finished = stamp(files.started_at), stamp(files.finished_at)
  local elapsed: Json.Value = Json.null
  if started ~= nil and finished ~= nil and finished >= started then
    elapsed = (finished - started) // 1000000000
  end
  local contamination: Json.Value = Json.null
  local summary = files.summary
  if summary ~= nil then
    local flagged: mut {string} = {}
    for line in summary:gmatch("[^\n]+") do
      if line:sub(1, 15) == "CONTAMINATION: " then
        flagged[#flagged + 1] = line
      end
    end
    contamination = Json.array(flagged)
  end
  local function text_or_null(value: string?): Json.Value
    if value == nil then return Json.null end
    return (value:gsub("%s+$", ""))
  end
  --- `value`, or JSON null when there is none.
  local function or_null(value: (string | integer)?): Json.Value
    if value == nil then return Json.null end
    return value
  end
  local init_model = from_init("model")
  local model: Json.Value = init_model
  if init_model == Json.null then model = or_null(meta.model) end
  local turns: Json.Value = Json.null
  local cost: Json.Value = Json.null
  if result ~= nil then
    turns = number(result["num_turns"])
    cost = number(result["total_cost_usd"])
  end
  local calls: Json.Value = Json.null
  if transcript ~= nil then calls = tool_calls end
  local out: {string: Json.Value} = {
    runner = "claude",
    model = model,
    reasoning_effort = Json.null,
    claude_code_version = from_init("claude_code_version"),
    commit = or_null(meta.commit),
    harness_commit = or_null(meta.harness_commit),
    started_at = text_or_null(files.started_at),
    finished_at = text_or_null(files.finished_at),
    elapsed_seconds = elapsed,
    status = status_of(exit_code, result),
    deadline_method = "eval/solve",
    max_turns = or_null(meta.max_turns),
    timeout_seconds = or_null(meta.timeout),
    exit_code = or_null(exit_code),
    result_subtype = reported_field(result, "subtype"),
    is_error = reported_field(result, "is_error"),
    grade_exit_code = or_null(grade.exit_code),
    grade_verdict = Result.verdict(grade.exit_code),
    grade_log = or_null(grade.log),
    contamination = contamination,
    transcript = if transcript ~= nil then "transcript.jsonl" else Json.null end,
    turns = turns,
    tool_calls = calls,
    cost_usd = cost,
    input_tokens = number(usage["input_tokens"]),
    output_tokens = number(usage["output_tokens"]),
    -- output_tokens includes thinking; the CLI breaks it out in
    -- usage.output_tokens_details.thinking_tokens.
    thinking_tokens = number(details["thinking_tokens"]),
    cache_creation_input_tokens = number(usage["cache_creation_input_tokens"]),
    cache_read_input_tokens = number(usage["cache_read_input_tokens"]),
    tools = from_init("tools"),
    skills = from_init("skills"),
    mcp_servers = from_init("mcp_servers"),
  }
  return out
end

--- `fields` as JSON text in the README's order, one field a line.
function Result.encode(fields: {string: Json.Value}): string?, string
  local lines: mut {string} = {}
  for _, key in ipairs(ORDER) do
    local value = fields[key]
    if value == nil then value = Json.null end
    local text, why = Json.encode(value, { max_depth = Json.depth_limit })
    if text == nil then return nil, key .. ": " .. tostring(why) end
    lines[#lines + 1] = "  " .. (assert(Json.encode(key))) .. ": " .. text
  end
  return "{\n" .. table.concat(lines, ",\n") .. "\n}\n", ""
end

local function complain(message: string)
  Log.new("result"):complain(message)
end

local USAGE <const> = "usage: eval/result <arena> [--grade-exit N] [--grade-log PATH] [--model M] " ..
  "[--commit C] [--max-turns N] [--timeout S]"

--- The harness commit: HEAD of the repository `repo` is in, read by
--- cosmic.git; nil where there is none or HEAD names no commit yet. The
--- wrapper script unsets `GIT_DIR` and the like first.
function Result.git_head(repo: string): string?
  -- TODO: pass { plain = true } once ci/cosmic-driver.pin names a release with Git.OpenOptions, and drop the
  -- wrapper's unset.
  local opened, _ = Git.open(repo)
  if opened == nil then return nil end
  local head, _ = opened:head()
  if head == nil or head == false then return nil end
  return head
end

--- @param argv the words after the script's path
--- @param program this script's own path
local function run(argv: {string}, program: string): integer
  local arena: string? = nil
  local grade: Result.Grade = {}
  local meta: Result.Meta = {}
  local i = 1
  while true do
    local word = argv[i]
    if word == nil then break end
    if word:sub(1, 2) == "--" then
      local value = argv[i + 1]
      if value == nil then
        complain(word .. " needs a value")
        return 2
      end
      if word == "--grade-exit" then
        grade.exit_code = integer_of(value)
        if grade.exit_code == nil then
          complain(word .. " takes an integer")
          return 2
        end
      elseif word == "--grade-log" then
        grade.log = value
      elseif word == "--model" then
        meta.model = value
      elseif word == "--commit" then
        meta.commit = value
      elseif word == "--max-turns" or word == "--timeout" then
        local n = integer_of(value)
        if n == nil or n < 1 then
          complain(word .. " takes a positive integer")
          return 2
        end
        if word == "--timeout" then meta.timeout = n else meta.max_turns = n end
      else
        complain("unknown option " .. word)
        return 2
      end
      i = i + 2
    elseif arena == nil then
      arena = word
      i = i + 1
    else
      complain(USAGE)
      return 2
    end
  end
  if arena == nil then
    complain(USAGE)
    return 2
  end
  local absolute, trouble = Fs.absolute(arena)
  if absolute == nil then
    complain(tostring(trouble))
    return 2
  end
  -- A copy the checker knows is not nil: a closure below reads it.
  local directory: string = absolute
  local script, strouble = Fs.absolute(program)
  if script == nil then
    complain(tostring(strouble))
    return 2
  end
  local repo = script:match("^(.*)/eval/[^/]+%.tl$")
  if repo ~= nil then meta.harness_commit = Result.git_head(repo) end
  local function read(name: string): string?
    local text, _ = Fs.read(directory .. "/" .. name)
    return text
  end
  local files: Result.Files = {
    transcript = read("transcript.jsonl"), started_at = read("started_at"),
    finished_at = read("finished_at"), exit_code = read("exit_code"), summary = read("summary.txt"),
  }
  local text, why = Result.encode(Result.build(files.transcript, files, grade, meta))
  if text == nil then
    complain(why)
    return 1
  end
  local wrote, wtrouble = Fs.write(directory .. "/result.json", text)
  if not wrote then
    complain(tostring(wtrouble))
    return 1
  end
  -- TODO: write to Fs.stdout once ci/cosmic-driver.pin names a release
  -- whose Fs.File has write: this file runs on the pinned release.
  local _, _ = Stream.to_fd(1):write("result: " .. directory .. "/result.json\n")
  return 0
end

--- The entry point: [`run`] with this script's path, Lua's `arg[0]`.
function Result.main(argv: {string}): integer
  return run(argv, (assert(arg[0], "result: no script path")))
end

return Result
