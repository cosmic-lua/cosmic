--- Pi (https://pi.dev) as the agent of a run in a checkout of cosmic: `pi --mode json` in it, with the checkout's AGENTS.md
--- and its four usual tools (read, bash, edit, write).
---
--- It starts from an empty home, so it has no settings, extensions, skills or instructions of a user. Two files are put
--- there: where the API is, and an extension that ends a run past its dollars, as Pi has no option for that. The
--- sandbox is [`claude.tl`]'s: Pi asks for no permission itself.
local Agent = require("cosmic.agent")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Printed = require("eval.printed")
local Runs = require("eval.runs")

local record Pi
end

--- Ends the run once its replies cost `$USD`: Pi stops before its next request.
local BUDGET <const> = [[
export default function (pi) {
  let spent = 0;
  pi.on("message_end", (event, ctx) => {
    if (event.message.role !== "assistant") return;
    spent += event.message.usage.cost.total;
    if (spent >= $USD) ctx.abort();
  });
}
]]

--- The command that asks it for `prompt`. Its model is the one `cosmic agent` takes for the same name.
function Pi.command(program: string, model: string, effort: string?, prompt: string): {string}
  local named: {string: string} = { opus = Agent.MODELS.opus, sonnet = Agent.MODELS.sonnet, haiku = Agent.MODELS.haiku }
  local argv: mut {string} = { program, "--mode", "json", "--no-session", "--provider", "anthropic", "--model", named[model] or model }
  if effort ~= nil then
    argv[#argv + 1] = "--thinking"
    argv[#argv + 1] = effort
  end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = prompt
  return argv
end

--- `env`, what a signed run gets, as Pi reads it.
function Pi.environment(env: {string: string}): mut {string: string}
  local own: mut {string: string} = {}
  for name, value in pairs(env) do
    -- The sandbox's relay is its proxy, and goes through the host's.
    if name:lower():match("_proxy$") == nil then own[name] = value end
  end
  -- No look for a newer version or a newer list of models.
  own["PI_OFFLINE"] = "1"
  return own
end

--- Puts in `home` what a run that may spend `usd` reads there. Pi takes the API's address from a file alone.
function Pi.settle(home: string, env: {string: string}, usd: number): (true) | (nil, Failure)
  local dir = home .. "/.pi/agent"
  local made, unmade = Fs.mkdirs(dir .. "/extensions")
  if not made then return nil, unmade end
  local wrote, unwritten = Fs.write(dir .. "/extensions/budget.js", (BUDGET:gsub("%$USD", string.format("%.4f", usd))))
  if not wrote then return nil, unwritten end
  local base = env["ANTHROPIC_BASE_URL"]
  if base == nil then return true end
  local models: {string: Json.Value} = { providers = { anthropic = { baseUrl = base } } }
  local told, untold = Fs.write(dir .. "/models.json", assert(Json.encode(models)))
  if not told then return nil, untold end
  return true
end

--- The source that the text of a tool's answer counts as; nil for bash, whose command says.
local SOURCES <const>: {string: string} = { read = "files", edit = "edits", write = "edits" }

local function whole(value?: Json.Value): integer
  return if value is integer then value else 0 end
end

local function real_number(value?: Json.Value): number
  return if value is number then value else 0.0 end
end

local function word(value?: Json.Value): string
  return if value is string then value else "" end
end

local function object(value?: Json.Value): {string: Json.Value}
  local found, _ = Json.to_object(value)
  return found or {}
end

--- The texts of a tool's answer.
local function shown(content?: Json.Value): string
  local parts: mut {string} = {}
  local blocks, _ = Json.to_array(content)
  for _, block in ipairs(blocks or {}) do
    parts[#parts + 1] = word(object(block)["text"])
  end
  return table.concat(parts, "\n")
end

--- The events of `transcript` that say something once: a reply also comes in pieces, and all messages again at the end.
function Pi.words(transcript: string): string
  local kept: mut {string} = {}
  for line in transcript:gmatch("[^\n]+") do
    local kind = line:match('^{"type":"([%w_]+)"')
    if kind ~= "message_update" and kind ~= "message_start" and kind ~= "tool_execution_update" and
        kind ~= "tool_execution_end" and kind ~= "turn_end" and kind ~= "agent_end" then
      kept[#kept + 1] = line
    end
  end
  return table.concat(kept, "\n")
end

--- What the run whose events `transcript` holds spent, by Pi's own prices; nil where no request was answered.
function Pi.spent(transcript: string): Runs.Spent?
  local asked: mut {string: {string}} = {}
  local printed: mut {string: integer} = {}
  local n, tools, commands, refused, start, first_read, compactions = 0, 0, 0, 0, 0, 0, 0
  local input, output, read, write = 0, 0, 0, 0
  local cost, seconds = 0.0, 0.0
  local function add(usage: {string: Json.Value})
    input = input + whole(usage["input"])
    output = output + whole(usage["output"])
    read = read + whole(usage["cacheRead"])
    write = write + whole(usage["cacheWrite"])
    cost = cost + real_number(object(usage["cost"])["total"])
  end
  for line in Pi.words(transcript):gmatch("[^\n]+") do
    local decoded, _ = Json.decode(line, { max_depth = 1000, lone_surrogates = true, null_value = Json.null })
    local event = object(decoded)
    local message = object(event["message"])
    if event["type"] == "compaction_end" then
      local usage = object(object(event["result"])["usage"])
      if next(usage) ~= nil then
        compactions = compactions + 1
        add(usage)
      end
    elseif event["type"] == "message_end" and message["role"] == "assistant" then
      local usage = object(message["usage"])
      -- A request that was refused or not sent has a message too, of no tokens.
      if whole(usage["totalTokens"]) == 0 then continue end
      n = n + 1
      add(usage)
      seconds = seconds + real_number(message["durationMs"]) / 1000
      if n == 1 then
        first_read = whole(usage["cacheRead"])
        start = whole(usage["input"]) + first_read + whole(usage["cacheWrite"])
      end
      local blocks, _ = Json.to_array(message["content"])
      for _, block in ipairs(blocks or {}) do
        local call = object(block)
        if call["type"] ~= "toolCall" then continue end
        local name = word(call["name"])
        tools = tools + 1
        if name == "bash" then commands = commands + 1 end
        asked[word(call["id"])] = { name, word(object(call["arguments"])["command"]) }
      end
    elseif event["type"] == "message_end" and message["role"] == "toolResult" then
      local call = asked[word(message["toolCallId"])]
      if call == nil then continue end
      if message["isError"] == true then refused = refused + 1 end
      local name, command = call[1]!, call[2]!
      Printed.share(printed, if name == "bash" then Printed.of_command(command) else { SOURCES[name] or name } end,
        shown(message["content"]))
    end
  end
  if n == 0 then return nil end
  return { requests = n, input = input, output = output, cache_read = read, cache_write = write, cost = cost,
    seconds = seconds, tools = tools, runs = commands, refused = refused, codes = {}, causes = {}, layers = {}, guesses = {},
    resends = 0, sorts = 0, helpers = {}, printed = printed, first_read = first_read, start = start,
    subagents = 0, compactions = compactions }
end

return Pi
