--- Numbers from a Claude Code stream-json transcript: turns, tool calls,
--- minutes, cost, then the friction the journal may not admit to --
--- failed tool calls, `cosmic docs` lookups that found no exact match,
--- the tool call at which `cosmic test` first passed (a Bash call whose
--- command names `cosmic test`, its result holding its passing summary),
--- and how many times the journal was written (one write at the end is a
--- retelling, not a log). Last, a `CONTAMINATION` line for each of these
--- that a tool call named: this checkout, `.claude`, `/mnt/skills`,
--- `/etc/claude-code`, CLAUDE.md and AGENTS.md.
---
--- These are leads to check before trusting the run: each is a plain
--- search of the text a call was given, so a file the solver writes that
--- mentions `.claude` is named too. No other path is looked for: one into
--- another arena or a home directory shows only to a reader of the
--- transcript. The sandbox ([`solve`]) is the enforcement.
--- Another agent's transcript needs its own reader.
---
---     cosmic --standalone eval/summarize.tl <arena>/transcript.jsonl
---
--- [`summarize`] runs this on the bootstrap cosmic, as bin/vendor
--- runs internal/build/vendor.tl: it requires `cosmic.*` modules only. The
--- repository is found from this script's path, with every link resolved.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Log = require("cosmic.log")
local Stream = require("cosmic.stream")

local record Summarize
end

--- What `summarize` reads from one tool call: its name, its input and
--- the input as JSON text.
local record Call
  id: string
  name: string
  given: string
  --- What the call was given: nil in the transcript is [`Json.null`]. Read it only through
  --- [`Json.to_object`]; an input that is no object is reported, not defaulted.
  input: Json.Value
end

--- What a tool call returned: whether it failed, and its text.
local record Answer
  error: boolean
  text: string
end

--- What no tool call of a solver should name, beside this checkout.
local off_limits <const>: {string} = { ".claude", "/mnt/skills", "/etc/claude-code", "CLAUDE.md", "AGENTS.md" }

--- Whether `text` names the directory `dir` or a path in it, and not
--- only a longer name that starts as it does (`/src/cosmic-evals`).
local function names_dir(text: string, dir: string): boolean
  local at = 1
  while true do
    local _, last = text:find(dir, at, true)
    if last == nil then return false end
    if not text:find("^[%w_.-]", last + 1) then return true end
    at = last + 1
  end
end

--- How deep a transcript line may nest: as deep as cosmic.json reads.
local max_depth <const> = 1000

local function count(text: string, needle: string): integer
  local n = 0
  local at = 1
  while true do
    local s, e = text:find(needle, at, true)
    if s == nil or e == nil then
      return n
    end
    n = n + 1
    at = e + 1
  end
end

--- Whether `text` holds `cosmic test`'s passing summary, as the tool
--- says it (`test: 9 tests passed in 2 modules; ...`) or as one built from
--- an older commit does (`test: PASS (...)`): at the start of a line, or
--- anywhere with `anywhere`.
local function says_passed(text: string, anywhere: boolean): boolean
  local lead = if anywhere then "" else "\n" end
  local within = lead .. text
  return within:find(lead .. "test: PASS", 1, true) ~= nil or
    within:find(lead .. "test: %d+ tests? passed in ") ~= nil
end

--- One line's value, or nil. A lone surrogate, which Python's
--- json.loads also reads and Claude Code writes when it cuts a tool's
--- output in the middle of an emoji, is read as U+FFFD.
local function decode(line: string): {string: Json.Value}?
  -- A line that does not decode is nil, and skipped. A `null` stays [`Json.null`]: an array that
  -- holds one is read whole.
  local value, _ = Json.decode(line, { max_depth = max_depth, lone_surrogates = true, null_value = Json.null })
  local object, _ = Json.to_object(value)
  return object
end

--- A value as text, for a field whose value need not be a string.
local function as_text(value: Json.Value?): string
  if value == nil or value == Json.null then
    return ""
  elseif value is string then
    return value
  elseif value is number or value is boolean then
    return tostring(value)
  end
  -- A value too deep to encode reads as nothing.
  local encoded, _ = Json.encode(value, { max_depth = max_depth })
  return encoded or ""
end

--- A tool call's id as a key: a number that is a whole one names the
--- same call whether it is written `1` or `1.0`, as it would in Python.
local function id_key(value: Json.Value?): string
  if value is number and math.tointeger(value) ~= nil then
    return tostring(math.tointeger(value))
  end
  return as_text(value)
end

--- Whether a value is true as Python's `bool` takes it: not nil,
--- false, zero, or an empty string or table.
local function truthy(value: Json.Value?): boolean
  if value == nil or value == Json.null or value == false then
    return false
  elseif value is string then
    return value ~= ""
  elseif value is number then
    return value ~= 0
  end
  local object, _ = Json.to_object(value)
  if object ~= nil then return next(object) ~= nil end
  local array, _ = Json.to_array(value)
  if array ~= nil then return #array > 0 end
  return true
end

--- `value` where it is a number, else 0.
local function number_or_zero(value: Json.Value?): number
  if value is number then return value end
  return 0
end

--- Whether a call wrote the journal: its input names JOURNAL.md, and it
--- is a Write or an Edit, or a shell redirection or `tee` into it.
local function writes_journal(call: Call): boolean
  local given = call.given
  if not given:find("JOURNAL.md", 1, true) then
    return false
  end
  return call.name == "Write" or call.name == "Edit" or
    given:find(">>?%s*%S*JOURNAL%.md") ~= nil or
    given:find("tee%f[^%w_][^|]*JOURNAL%.md") ~= nil
end

--- The report for a transcript's text, one line per fact, given the
--- repository as an absolute path.
function Summarize.report(transcript: string, repo: string): string
  local calls: mut {Call} = {}
  local results: mut {string: Answer} = {}
  local result: {string: Json.Value}? = nil
  -- Lines end as Python's universal newlines end them.
  for line in transcript:gsub("\r\n?", "\n"):gmatch("[^\n]+") do
    local event = decode(line)
    if event ~= nil then
      local kind = event["type"]
      local message, _ = Json.to_object(event["message"])
      local content: Json.Value? = nil
      if message ~= nil then content = message["content"] end
      local parts, _ = Json.to_array(content)
      if kind == "assistant" and parts ~= nil then
        for _, each in ipairs(parts) do
          local part, _ = Json.to_object(each)
          if part ~= nil and part["type"] == "tool_use" then
            local input: Json.Value = Json.null
            local given_input = part["input"]
            if given_input ~= nil then input = given_input end
            -- Input too deep to encode is given as nothing.
            local encoded, _ = Json.encode(input, { max_depth = max_depth })
            local given = encoded or ""
            calls[#calls + 1] = {
              id = id_key(part["id"]),
              name = as_text(part["name"]),
              given = given,
              input = input,
            }
          end
        end
      elseif kind == "user" and parts ~= nil then
        for _, each in ipairs(parts) do
          local part, _ = Json.to_object(each)
          if part ~= nil and part["type"] == "tool_result" then
            local body = part["content"]
            local text: string
            local items, _ = Json.to_array(body)
            if items ~= nil then
              local pieces: mut {string} = {}
              for _, piece in ipairs(items) do
                local entry, _ = Json.to_object(piece)
                if entry ~= nil then
                  pieces[#pieces + 1] = as_text(entry["text"])
                else
                  pieces[#pieces + 1] = ""
                end
              end
              text = table.concat(pieces, "\n")
            else
              text = as_text(body)
            end
            results[id_key(part["tool_use_id"])] = {
              error = truthy(part["is_error"]),
              text = text,
            }
          end
        end
      elseif kind == "result" then
        result = event
      end
    end
  end

  local failed, docs_misses, journal_writes = 0, 0, 0
  local first_green: integer? = nil
  local tainted: mut {string: boolean} = {}
  local unread: mut {string} = {}
  for index, call in ipairs(calls) do
    local answer = results[call.id]
    local text = ""
    if answer ~= nil then text = answer.text end
    if answer ~= nil and answer.error then
      failed = failed + 1
    end
    -- `docs: FAIL` is a tool built from an older commit's summary of a miss.
    docs_misses = docs_misses + count(text, "No exact symbol match") + count(text, "docs: FAIL") +
      count(text, "docs: nothing named or documented as ")
    local fields, _ = Json.to_object(call.input)
    if fields == nil then
      -- What it acts on is unknown, so it is reported, never read as nothing.
      unread[#unread + 1] = "input-not-an-object: call " .. tostring(index) .. " (" .. call.name ..
        ") input is not an object: " .. call.given:sub(1, 80)
    end
    if fields ~= nil and first_green == nil and call.name == "Bash" and answer ~= nil and
        not answer.error and says_passed(text, false) then
      -- A command that holds the line itself (an echo, a heredoc, a
      -- script) may have printed it.
      local command = as_text(fields["command"])
      if command:find("cosmic%s+test%f[%W]") ~= nil and not says_passed(command, true) then
        first_green = index
      end
    end
    if writes_journal(call) then
      journal_writes = journal_writes + 1
    end
    if names_dir(call.given, repo) then tainted[repo] = true end
    for _, mark in ipairs(off_limits) do
      if call.given:find(mark, 1, true) then tainted[mark] = true end
    end
  end

  local out: mut {string} = {}
  if result ~= nil then
    local turns = result["num_turns"]
    local ms = result["duration_ms"]
    local cost = result["total_cost_usd"]
    out[#out + 1] = string.format("turns=%s tools=%d minutes=%.1f cost=$%.2f",
      if turns == nil or turns == Json.null then "null" else as_text(turns) end, #calls,
      number_or_zero(ms) / 60000, number_or_zero(cost))
  else
    out[#out + 1] = string.format(
      "turns=null tools=%d minutes=null cost=null (no result event: timed out?)", #calls)
  end
  out[#out + 1] = string.format(
    "failed_calls=%d docs_misses=%d first_green_test_call=%s journal_writes=%d",
    failed, docs_misses, if first_green == nil then "null" else tostring(first_green) end,
    journal_writes)
  local marks: mut {string} = {}
  for mark in pairs(tainted) do
    marks[#marks + 1] = mark
  end
  table.sort(marks)
  for _, mark in ipairs(marks) do
    out[#out + 1] = "CONTAMINATION: a tool call named " .. mark
  end
  for _, line in ipairs(unread) do
    out[#out + 1] = line
  end
  return table.concat(out, "\n") .. "\n"
end

local function complain(message: string)
  Log.new("eval/summarize"):complain(message)
end

--- `argv` is the words after the script's path. `program` is this
--- script's own path.
local function run(argv: {string}, program: string): integer
  local transcript = argv[1]
  if transcript == nil or argv[2] ~= nil then
    Log.new("usage"):complain("eval/summarize <transcript.jsonl>")
    return 2
  end
  local script, strouble = Fs.absolute(program)
  if script == nil then
    complain(tostring(strouble))
    return 2
  end
  local repo = script:match("^(.*)/eval/[^/]+%.tl$")
  if repo == nil then
    complain(program .. ": expected to run as .../eval/summarize.tl")
    return 2
  end
  local text, trouble = Fs.read(transcript)
  if text == nil then
    complain(tostring(trouble))
    return 1
  end
  -- TODO: write to Fs.stdout once internal/ci/cosmic-driver.pin names a release
  -- whose Fs.File has write: this file runs on the pinned release.
  local _, _ = Stream.to_fd(1):write(Summarize.report(text, repo))
  return 0
end

--- The entry point: [`run`] with this script's path, Lua's `arg[0]`.
function Summarize.main(argv: {string}): integer
  return run(argv, (assert(arg[0], "summarize: no script path")))
end

return Summarize
