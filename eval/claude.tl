--- Claude Code as the agent of a run in a checkout of cosmic: `claude -p` in it, with the instructions and
--- settings that the checkout gives it (AGENTS.md, .claude/) and its usual tools, subagents among them.
---
--- What a user adds to that is left out: connectors, plugins, memory, a CLAUDE.md of their own, and the instructions of a
--- project. It starts from an empty home. It has no web tools either, and its sandbox reaches the API's host alone, as
--- the fix it is asked for is public.
local Agent = require("cosmic.agent")
local Json = require("cosmic.json")
local Printed = require("eval.printed")
local Runs = require("eval.runs")
local Sandbox = require("cosmic.sandbox")
local Solve = require("eval.solve")

local record Claude
end

--- Where OpenRouter serves Anthropic's own API.
local OPENROUTER <const> = "https://openrouter.ai/api"

--- The model that `cosmic agent` takes for "opus", "sonnet" or "haiku", so that both agents run one; else `model`.
local function same_model(model: string): string
  if model == "opus" then return Agent.MODELS.opus end
  if model == "sonnet" then return Agent.MODELS.sonnet end
  if model == "haiku" then return Agent.MODELS.haiku end
  return model
end

--- The command that asks it for `prompt`, spending at most `usd`.
function Claude.command(program: string, model: string, effort: string?, usd: number, prompt: string): {string}
  local argv: mut {string} = { program, "-p", prompt, "--model", same_model(model), "--output-format", "stream-json", "--verbose",
    -- The sandbox holds it, and nobody is there to ask.
    "--dangerously-skip-permissions", "--disallowedTools", "WebSearch,WebFetch", "--strict-mcp-config",
    "--max-budget-usd", string.format("%.4f", usd) }
  if effort ~= nil then
    argv[#argv + 1] = "--effort"
    argv[#argv + 1] = effort
  end
  return argv
end

--- `env`, what a signed run gets, as Claude Code reads it. Its commands can read the credential, which they can send to
--- the API's host alone: CLAUDE_CODE_SUBPROCESS_ENV_SCRUB would hide it, but also asks for each permission again. Where `openrouter`, every model it may choose by itself is
--- `model`, whose name OpenRouter knows.
function Claude.environment(env: {string: string}, model: string, openrouter: boolean): mut {string: string}
  local own: mut {string: string} = {}
  for name, value in pairs(env) do
    -- The sandbox's relay is its proxy, and goes through the host's.
    if name:lower():match("_proxy$") == nil then own[name] = value end
  end
  own["OPENROUTER_API_KEY"] = nil
  own["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
  -- It refuses to skip permissions as root anywhere else.
  own["IS_SANDBOX"] = "1"
  if openrouter then
    own["ANTHROPIC_BASE_URL"] = OPENROUTER
    own["ANTHROPIC_AUTH_TOKEN"] = env["OPENROUTER_API_KEY"] or ""
    own["ANTHROPIC_API_KEY"] = ""
    for _, tier in ipairs({ "OPUS", "SONNET", "HAIKU" }) do
      own["ANTHROPIC_DEFAULT_" .. tier .. "_MODEL"] = model
    end
  end
  return own
end

--- What it is held to in the run's directory `dir`: its checkout `work` and its `home` to change, `program` and the system to read,
--- and the API's host to reach. Nil and why where `env` names no such host.
function Claude.policy(dir: string, program: Solve.Program, env: {string: string},
                       exists: function(string): boolean): (Sandbox.Policy) | (nil, string)
  local api, why = Solve.api(env)
  if api == nil then return nil, why end
  local grants: mut {Sandbox.Grant} = { { path = "/tmp", letters = "rwxc" }, { calls = "fork" }, { calls = "jit" },
    -- `cosmic test` sandboxes its workers.
    { calls = "fattr" }, { calls = "nest" }, { connect = api } }
  local seen: mut {string: boolean} = {}
  local function add(path: string, letters: string)
    if seen[path] == true or not exists(path) then return end
    seen[path] = true
    grants[#grants + 1] = { path = path, letters = letters }
  end
  for _, path in ipairs(program.reads) do
    add(path, "rx")
  end
  for _, given in ipairs(Solve.host_reads(env, false)) do
    add(given.path, given.letters)
  end
  add(dir .. "/work", "rwxc")
  add(dir .. "/home", "rwxc")
  return { grants = grants, isolate = { "file" }, setup = { set_env = env, tmp = true } }
end

--- The source that the text of a tool's answer counts as; nil for Bash, whose command says.
local SOURCES <const>: {string: string} = { Read = "files", Grep = "files", Glob = "files", Edit = "edits", Write = "edits" }

local function whole(value?: Json.Value): integer
  return if value is integer then value else 0 end
end

local function real_number(value?: Json.Value): number
  return if value is number then value else 0.0 end
end

local function word(value?: Json.Value): string?
  return if value is string then value else nil end
end

local function object(value?: Json.Value): {string: Json.Value}
  local found, _ = Json.to_object(value)
  return found or {}
end

--- The text of a tool's answer: a string, or the texts of its blocks.
local function shown(content?: Json.Value): string
  if content is string then return content end
  local parts: mut {string} = {}
  local blocks, _ = Json.to_array(content)
  for _, block in ipairs(blocks or {}) do
    parts[#parts + 1] = word(object(block)["text"]) or ""
  end
  return table.concat(parts, "\n")
end

--- What the `usage` of the main conversation cost, of what `total` says of its model: the rest is its subagents'.
local function share(model: string, usage: {string: Json.Value}, total: {string: Json.Value}): number
  local named = word(total["canonicalModel"]) or model
  -- A model with no price in cosmic has this one's ratios, near enough for a share.
  local function price(of: {string: Json.Value}): number
    return Agent.cost(named, of) or Agent.cost("claude-sonnet-5-6", of) or 0
  end
  local every = price({ input_tokens = whole(total["inputTokens"]), output_tokens = whole(total["outputTokens"]),
    cache_read_input_tokens = whole(total["cacheReadInputTokens"]),
    cache_creation_input_tokens = whole(total["cacheCreationInputTokens"]) })
  if every == 0 then return 0 end
  local main = price({ input_tokens = whole(usage["input_tokens"]), output_tokens = whole(usage["output_tokens"]),
    cache_read_input_tokens = whole(usage["cache_read_input_tokens"]),
    cache_creation_input_tokens = whole(usage["cache_creation_input_tokens"]) })
  return real_number(total["costUSD"]) * math.min(main / every, 1)
end

--- What the run whose stream-json `transcript` this is spent; nil where it asked nothing. A run that ended with no result
--- (its deadline passed) says no cost, and is taken to have spent `most`, its budget.
function Claude.spent(transcript: string, most: number): Runs.Spent?
  local requests: mut {string: boolean} = {}
  local asked: mut {string: {string}} = {}
  local printed: mut {string: integer} = {}
  local n, tools, commands, refused, start, first_read = 0, 0, 0, 0, 0, 0
  local compactions = 0
  local model = ""
  local input, output, read, write = 0, 0, 0, 0
  local result: {string: Json.Value}? = nil
  for line in transcript:gmatch("[^\n]+") do
    local decoded, _ = Json.decode(line, { max_depth = 1000, lone_surrogates = true, null_value = Json.null })
    local event = object(decoded)
    local message = object(event["message"])
    local blocks, _ = Json.to_array(message["content"])
    if event["type"] == "result" then
      result = event
    elseif event["type"] == "system" and event["subtype"] == "init" then
      model = word(event["model"]) or ""
    elseif event["type"] == "system" and event["subtype"] == "compact_boundary" then
      compactions = compactions + 1
    elseif event["type"] == "assistant" and message["model"] ~= "<synthetic>" then
      local id = word(message["id"]) or ""
      if requests[id] == nil then
        requests[id] = true
        n = n + 1
        local usage = object(message["usage"])
        -- What the requests say, for a run that ends with no result; its output is what each had said at its start.
        input = input + whole(usage["input_tokens"])
        output = output + whole(usage["output_tokens"])
        read = read + whole(usage["cache_read_input_tokens"])
        write = write + whole(usage["cache_creation_input_tokens"])
        if n == 1 then
          first_read = whole(usage["cache_read_input_tokens"])
          start = whole(usage["input_tokens"]) + first_read + whole(usage["cache_creation_input_tokens"])
        end
      end
      for _, block in ipairs(blocks or {}) do
        local call = object(block)
        if call["type"] ~= "tool_use" then continue end
        local name = word(call["name"]) or ""
        tools = tools + 1
        if name == "Bash" then commands = commands + 1 end
        asked[word(call["id"]) or ""] = { name, word(object(call["input"])["command"]) or "" }
      end
    elseif event["type"] == "user" then
      for _, block in ipairs(blocks or {}) do
        local answer = object(block)
        local call = asked[word(answer["tool_use_id"]) or ""]
        if answer["type"] ~= "tool_result" or call == nil then continue end
        if answer["is_error"] == true then refused = refused + 1 end
        local name, command = call[1]!, call[2]!
        if name == "Bash" then
          Printed.share(printed, Printed.of_command(command), shown(answer["content"]))
        else
          Printed.share(printed, { SOURCES[name] or name }, shown(answer["content"]))
        end
      end
    end
  end
  if n == 0 then return nil end
  local cost, own, seconds = most, most, 0.0
  if result ~= nil then
    cost = real_number(result["total_cost_usd"])
    -- No subagent is named where the main conversation's model is not.
    own = cost
    input, output, read, write = 0, 0, 0, 0
    seconds = real_number(result["duration_api_ms"]) / 1000
    for name, value in pairs(object(result["modelUsage"])) do
      local total = object(value)
      input = input + whole(total["inputTokens"])
      output = output + whole(total["outputTokens"])
      read = read + whole(total["cacheReadInputTokens"])
      write = write + whole(total["cacheCreationInputTokens"])
      if name == model then own = share(name, object(result["usage"]), total) end
    end
  end
  return { requests = n, input = input, output = output, cache_read = read, cache_write = write, cost = cost,
    seconds = seconds, tools = tools, runs = commands, refused = refused, codes = {}, causes = {}, layers = {}, guesses = {},
    resends = 0, sorts = 0, helpers = {}, printed = printed, first_read = first_read, start = start,
    subagents = cost - own, compactions = compactions }
end

return Claude
