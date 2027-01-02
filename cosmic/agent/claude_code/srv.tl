--- @public
--- Serves Claude Code as files, with its own sign-in ([`cosmic.agent.service`]). Run it on the computer that has Claude
--- Code:
---
---     cosmic serve claude
---
--- With `--port 5640`, the other machines of the tailnet have it too.
---
--- Each text starts a process of Claude Code, which continues the conversation that Claude Code stores. So each setting
--- counts from the next text, and a conversation goes on after the service starts again.
---
--- - `model` and `effort` take the words of the options `--model` and `--effort`. Without one, Claude Code chooses.
--- - `tools own` gives Claude Code its tools, by its own settings. If these make it ask before a call, the log has a
---   `question`, and the call waits for `allow` or `deny`. `tools none` leaves it with words alone.
--- - `tools machine` gives it the tools of the machine that has the conversation, by `ID/mcp` ([`cosmic.agent.service`]).
---   It asks nobody before such a call. `tools own machine` gives it both. If no machine has `ID/mcp` open when the
---   answer begins, the answer fails.
--- - `dir` is the folder that it works in. Without one, it is the folder where the service was started.
---   Claude Code finds no files on the disk of a `cosmic machine`. There, `dir` is a folder of the computer, and the home folder of
---   the computer if there is none. `tools machine` gives it the disk.
---
--- https://code.claude.com/docs/en/headless describes most lines of the streams. The lines `mcp_message` are of its Agent
--- SDK.

local AgentService = require("cosmic.agent.service")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Retold = require("cosmic.agent.retold")
local type Runner = require("cosmic.agent.runner")
local Stream = require("cosmic.stream")

local type Object = {string: Json.Value}
local object = Retold.object
local NOTHING <const>: Object = {}

local record ClaudeService
end

--- Starts the words after the first one in the folder that the first one names, or here if it is "". Claude Code would use a key of the
--- API in place of its own sign-in, and this program can have one for other models. The address belongs to that key.
local IN_FOLDER <const>: {string} = { "sh", "-c", 'unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN ANTHROPIC_BASE_URL; if [ -n "$1" ]; then cd -- "$1" || exit; fi; shift; exec "$@"', "sh" }
local WORDS <const>: {string} = { "claude", "-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose",
  "--include-partial-messages" }
--- Its own tools. A question about a call comes on the standard output. Nobody can answer the questions of the tool
--- AskUserQuestion there, so Claude Code asks in its answer.
local OWN <const>: {string} = { "--permission-prompt-tool=stdio", "--disallowedTools=AskUserQuestion" }
--- None of its own tools.
local NONE <const>: {string} = { "--tools=", "--strict-mcp-config", "--disable-slash-commands" }
--- The tools of the machine: an MCP server at the other end of its standard streams.
local MACHINE <const>: {string} = { "--allowedTools=mcp__machine__*", '--mcp-config={"mcpServers":{"machine":{"type":"sdk","name":"machine"}}}' }
--- The prefix that Claude Code gives the name of a tool of the machine.
local TOOL <const> = "mcp__machine__"

--- Returns the text of a tool's result. An image in it is put in the files of the conversation, and the text links it.
local function text_of(turn: AgentService.Turn, content?: Json.Value): string
  if content is string then return content end
  local out: mut {string} = {}
  for _, item in ipairs(Json.array_of(content) or {}) do
    local part = object(item)
    local words = Json.string_of(part["text"]) or ("[" .. (Json.string_of(part["type"]) or "something") .. "]")
    if part["type"] == "image" then
      local link, why = turn:keep_image(part)
      words = if link ~= nil then link else "[image: " .. tostring(why) .. "]" end
    end
    out[#out + 1] = words
  end
  return table.concat(out, "\n")
end

--- Writes `line` to `program`. `turns` lets one task write at a time: a long line waits until Claude Code reads it, and a
--- second write meanwhile is an error.
local function send(program: Program.Running, turns: Poll.Lock, line: Object): (true) | (nil, Failure)
  local text, why = Json.encode(line)
  if text == nil then return nil, why end
  local held, unheld = turns:acquire()
  if held == nil then return nil, unheld end
  local _released <close> = Defer.new(function() turns:release() end)
  return program:write(text .. "\n")
end

--- What the service keeps of a conversation, as the turn's `memory`.
local record Kept
  --- The id of Claude Code's own conversation, "" before there is one.
  mut session: string
  --- The `modelUsage` of its last answer.
  mut used: Object
end

local function kept_of(memory: string): Kept
  if memory == "" then return { session = "", used = {} } end
  local kept = assert(Json.decode_object(memory))
  return { session = Json.string_of(kept["session"]) or "", used = object(kept["used"]) }
end

local function keep(turn: AgentService.Turn, kept: Kept): (true) | (nil, Failure)
  local text, why = Json.encode({ session = kept.session, used = kept.used })
  if text == nil then return nil, why end
  return turn:remember(text)
end

--- Returns true if the setting `tools` of `turn` has the word `kind`.
local function has_tools(turn: AgentService.Turn, kind: string): boolean
  return (" " .. (turn.settings["tools"] or "") .. " "):find(" " .. kind .. " ", 1, true) ~= nil
end

--- Returns the words that start Claude Code for `turn`.
local function words_for(turn: AgentService.Turn): {string}
  local words: mut {string} = table.move(IN_FOLDER, 1, #IN_FOLDER, 1, {})
  words[#words + 1] = turn.settings["dir"] or ""
  table.move(WORDS, 1, #WORDS, #words + 1, words)
  local own, machine = has_tools(turn, "own"), has_tools(turn, "machine")
  local kind = if own then OWN else NONE end
  table.move(kind, 1, #kind, #words + 1, words)
  if machine then table.move(MACHINE, 1, #MACHINE, #words + 1, words) end
  local settings: mut {string: Json.Value} = {}
  -- Without its own tools, it would still put a file in the place of `@/path` in a text.
  if not own then settings["permissions"] = { deny = Json.array({ "Read" }) } end
  -- The machine says how long its tools can take.
  if machine then settings["env"] = { MCP_TOOL_TIMEOUT = "100000000" } end
  if next(settings) ~= nil then
    local text = assert(Json.encode(settings))
    words[#words + 1] = "--settings=" .. text
  end
  local model, effort = turn.settings["model"] or "", turn.settings["effort"] or ""
  if model ~= "" then words[#words + 1] = "--model=" .. model end
  if effort ~= "" then words[#words + 1] = "--effort=" .. effort end
  local session = kept_of(turn.memory).session
  if session ~= "" then words[#words + 1] = "--resume=" .. session end
  return words
end

--- Puts what a line of Claude Code or of the tools says in the log.
local function tell(turn: AgentService.Turn, content?: Json.Value): (true) | (nil, Failure)
  for _, item in ipairs(Json.array_of(content) or {}) do
    local block = object(item)
    local told, why: true?, Failure? = true, nil
    if block["type"] == "tool_use" then
      local name = Json.string_of(block["name"]) or ""
      told, why = turn:call(Json.string_of(block["id"]) or "", if name:sub(1, #TOOL) == TOOL then name:sub(#TOOL + 1) else name end, object(block["input"]))
    elseif block["type"] == "tool_result" then
      told, why = turn:result(Json.string_of(block["tool_use_id"]) or "", text_of(turn, block["content"]), block["is_error"] == true)
    end
    if told == nil then return nil, why! end
  end
  return true
end

--- Asks about the call in `line`, and gives Claude Code the answer.
local function ask(turn: AgentService.Turn, program: Program.Running, turns: Poll.Lock, line: Object)
  local request = object(line["request"])
  local id = Json.string_of(request["tool_use_id"]) or Json.string_of(line["request_id"]) or ""
  local input = object(request["input"])
  local verdict = turn:question(id, Json.string_of(request["tool_name"]) or "", input)
  -- The turn ended first.
  if verdict == nil then return end
  local answer: Object = if verdict.allowed then { behavior = "allow", updatedInput = input }
    else { behavior = "deny", message = if verdict.words ~= "" then verdict.words else "The user does not allow this call." end } end
  -- If Claude Code is gone, the next read says so.
  local _, _ = send(program, turns, { type = "control_response", response = { subtype = "success", request_id = Json.string_of(line["request_id"]) or "", response = answer } })
end

--- Passes the message of MCP in `line` to the machine, and gives Claude Code the answer.
local function pass(turn: AgentService.Turn, program: Program.Running, turns: Poll.Lock, line: Object)
  local message = object(object(line["request"])["message"])
  local answer: mut {string: Json.Value} = {}
  local got, why = turn:mcp(message)
  if got ~= nil then
    answer = Retold.copy(got)
  elseif why.kind == "cancelled" then
    return
  elseif message["method"] == "tools/call" then
    -- The model reads this one.
    answer["result"] = { content = Json.array({ { type = "text", text = tostring(why) } }), isError = true }
  else
    answer["error"] = { code = -32000, message = tostring(why) }
  end
  local id = message["id"]
  -- Claude Code waits for an answer to a notification too.
  if id == nil then answer = { result = NOTHING } end
  answer["jsonrpc"], answer["id"] = "2.0", if id == nil then 0 else id end
  local _, _ = send(program, turns, { type = "control_response", response = { subtype = "success", request_id = Json.string_of(line["request_id"]) or "", response = { mcp_response = answer } } })
end

local COUNTS <const>: {string} = { "inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens", "costUSD" }

--- Returns the number `name` of `used`, 0 if it has none.
local function count_of(used: Object, name: string): number
  local count = used[name]
  return if count is number then count else 0 end
end

--- What the last request of an answer used, as the messages of Claude Code say it.
local record Last
  mut model: string
  counts: mut {string: number}
end

local READS <const>: {string} = { "input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens", "output_tokens" }

--- Takes the counts of `usage`. A later piece of a message can have only some of them.
local function takes(last: Last, usage: Json.Value?)
  local its = object(usage)
  for _, name in ipairs(READS) do
    local number = its[name]
    if number is number then last.counts[name] = number end
  end
end

--- Returns the number of tokens that the conversation has after the last request, or nil if no message said it.
local function held_by(last: Last): integer?
  local all = 0.0
  for _, number in pairs(last.counts) do
    all = all + number
  end
  return if all > 0 then math.tointeger(all) else nil end
end

--- Puts what the answer used in the log, a line for each model. `models` is the `modelUsage` of Claude Code. It counts from
--- the start of the conversation, so the answer used what is more than in `before`. A Claude Code that was killed did not
--- store its counts, and the next one starts lower: these are then the counts of the answer.
local function tell_usage(turn: AgentService.Turn, models: Object, before: Object, last: Last): (true) | (nil, Failure)
  local names: mut {string} = {}
  for name in pairs(models) do
    names[#names + 1] = name
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local now, old = object(models[name]), object(before[name])
    local since = true
    for _, count in ipairs(COUNTS) do
      since = since and count_of(now, count) >= count_of(old, count)
    end
    local more: mut {string: number} = {}
    local any = false
    for _, count in ipairs(COUNTS) do
      local used = count_of(now, count) - (if since then count_of(old, count) else 0 end)
      more[count] = used
      any = any or used > 0
    end
    -- An earlier answer used this model, and this one did not.
    if not any then continue end
    local function tokens(count: string): integer? return math.tointeger(more[count]) end
    local told, why = turn:usage({ model = name, input = tokens("inputTokens"), output = tokens("outputTokens"),
      cache_read = tokens("cacheReadInputTokens"), cache_write = tokens("cacheCreationInputTokens"),
      -- A difference of floats has digits that mean nothing.
      cost_usd = math.floor((more["costUSD"] or 0) * 1e8 + 0.5) / 1e8, context = Json.integer_of(now["contextWindow"]),
      -- The name can say how large the context is, as in `claude-x[1m]`. A message has only the name.
      held = if name:gsub("%[.*$", "") == last.model:gsub("%[.*$", "") then held_by(last) else nil end })
    if told == nil then return nil, why end
  end
  return true
end

--- Reads the lines of `program` until the answer is over.
local function follow(turn: AgentService.Turn, program: Program.Running, turns: Poll.Lock): (true) | (nil, Failure)
  local lines = Stream.lines(program, math.maxinteger)
  local asking: mut {string: Poll.Task} = {}
  local _ended <close> = Defer.new(function()
    for _, task in pairs(asking) do
      task:cancel()
    end
  end)
  local replied = false
  local last: Last = { model = "", counts = {} }
  local kept = kept_of(turn.memory)
  while true do
    local text, why = lines:next()
    if text == nil then return nil, why end
    if text == false then
      return nil, Failure.new("Claude Code ended: " .. program:last_words())
    end
    local line, garbled = Json.decode_object(text, { null_value = Json.null })
    -- It can be the line that ends the answer, or a question. Other words are not for this program.
    if line == nil and text:sub(1, 1) == "{" then
      return nil, Failure.within(garbled, "a line of Claude Code")
    end
    -- The words of an agent that this one started are its own.
    if line == nil or line["parent_tool_use_id"] is string then continue end
    local kind = line["type"]
    local told, untold: true?, Failure? = true, nil
    if kind == "stream_event" then
      local event = object(line["event"])
      local piece = Json.string_of(object(event["delta"])["text"])
      if event["type"] == "content_block_start" and object(event["content_block"])["type"] == "text" and replied then
        told, untold = turn:reply("\n\n")
      elseif event["type"] == "content_block_delta" and piece ~= nil then
        replied = true
        told, untold = turn:reply(piece)
      elseif event["type"] == "message_delta" then
        -- The line of the message comes before its last words, so only this has all of its output.
        takes(last, event["usage"])
      end
    elseif kind == "assistant" then
      local message = object(line["message"])
      last.model = Json.string_of(message["model"]) or last.model
      takes(last, message["usage"])
      -- Claude Code stores the conversation from here on.
      local session = Json.string_of(line["session_id"])
      if session ~= nil and session ~= kept.session then
        kept.session = session
        told, untold = keep(turn, kept)
      end
      if told ~= nil then told, untold = tell(turn, message["content"]) end
    elseif kind == "user" then
      told, untold = tell(turn, object(line["message"])["content"])
    elseif kind == "control_request" and object(line["request"])["subtype"] == "can_use_tool" then
      -- Other calls go on meanwhile.
      asking[Json.string_of(line["request_id"]) or ""] = Poll.spawn(function()
        ask(turn, program, turns, line)
      end)
    elseif kind == "control_request" and object(line["request"])["subtype"] == "mcp_message" then
      asking[Json.string_of(line["request_id"]) or ""] = Poll.spawn(function()
        pass(turn, program, turns, line)
      end)
    elseif kind == "control_cancel_request" then
      local task = asking[Json.string_of(line["request_id"]) or ""]
      if task ~= nil then task:cancel() end
    elseif kind == "result" then
      local said = Json.string_of(line["result"]) or ""
      local models = object(line["modelUsage"])
      local counted, uncounted = tell_usage(turn, models, kept.used, last)
      if counted ~= nil then
        kept.used = models
        counted, uncounted = keep(turn, kept)
      end
      if counted == nil then return nil, uncounted end
      if line["is_error"] == true then
        local first = Json.string_of((Json.array_of(line["errors"]) or {})[1])
        return nil, Failure.new(if said ~= "" then said else first or "Claude Code reported an error" end)
      end
      -- A command of Claude Code, such as /context, gives its text only here.
      if replied then return true end
      return turn:reply(said)
    end
    if told == nil then return nil, untold! end
  end
end

--- Returns the agent that answers with Claude Code, which `start` starts ([`Program.here`]).
function ClaudeService.agent(start: Program.Start): AgentService.Agent
  return {
    settings = { tools = "own" },
    tools = { "own", "machine" },
    answers = function(turn: AgentService.Turn): (true) | (nil, Failure)
      local content, unread = turn:content()
      if content == nil then return nil, unread end
      local machine = has_tools(turn, "machine")
      if machine then
        -- Without its tools, the model would answer as if it had none.
        local there, absent = turn:mcp({ jsonrpc = "2.0", id = 1, method = "ping" })
        if there == nil then return nil, absent end
      end
      local program, why = start(words_for(turn))
      if program == nil then return nil, Failure.within(why, "Claude Code did not start") end
      local _closed <close> = Defer.new(function() local _, _ = program:close() end)
      local turns = Poll.lock("claude_code.srv: a write outside a task")
      if machine then
        local begun, unbegun = send(program, turns, { type = "control_request", request_id = "start",
          request = { subtype = "initialize", sdkMcpServers = Json.array({ "machine" }) } })
        if begun == nil then return nil, unbegun end
      end
      local sent, unsent = send(program, turns, { type = "user", message = { role = "user", content = Json.array(content) } })
      if sent == nil then return nil, unsent end
      return follow(turn, program, turns)
    end,
  }
end

--- Returns the module with which [`cosmic.agent.srv`] runs Claude Code itself ([`Files.Options.runners`]). `start` starts it.
function ClaudeService.runner(start: Program.Start): Runner
  local agent = ClaudeService.agent(start)
  return { answers = function(turn: Runner.Turn): (true) | (nil, Failure)
    return agent.answers(turn)
  end, settings = agent.settings, tools = agent.tools }
end

--- Serves Claude Code of this computer at the socket of the service `claude`, until a signal comes.
function ClaudeService.run(): (true) | (nil, Failure)
  return AgentService.run("claude", ClaudeService.agent(Program.here))
end

return ClaudeService
