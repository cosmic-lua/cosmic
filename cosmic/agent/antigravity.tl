--- @public
--- Antigravity as a [`cosmic.agent.provider`]. A process of its command `agy` answers in place of an API, with its own
--- sign-in. The agent stays the same: it runs the tools and keeps the session.
---
--- `agy acp` speaks the Agent Client Protocol (https://agentclientprotocol.com) on its standard streams. It gets the
--- tools of the agent from an MCP server that is a program, so a second program connects that server to this module by
--- two named pipes. A message ends with a call; the agent runs it and asks for the next message, and then this module
--- answers the call. So one process answers each request of a conversation.
---
--- Each message keeps where it stands in the conversation that Antigravity stores. If the process is gone, a new one
--- continues that conversation, if it still ends at this message. In all other cases Antigravity gets the conversation as text.
---
---     local antigravity = Antigravity.provider(Program.here)
---     local agent = Agent.new({ provider = antigravity, sign = Antigravity.sign, cwd = ".", model = "antigravity/helium" })
---     assert(agent:prompt("What is here?"))
---     agent:close()

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Oauth = require("cosmic.oauth")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Provider = require("cosmic.agent.provider")
local Retold = require("cosmic.agent.retold")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local String = require("cosmic.string")

local type Object = {string: Json.Value}
local object = Retold.object
local NONE <const>: Object = {}

local record Antigravity
  --- What a model's name starts with here, as in `antigravity/helium`.
  PREFIX: string
end

Antigravity.PREFIX = "antigravity/"

--- A model of Antigravity: its name there, and its highest effort.
local record Model
  name: string
  most: string
end
local MODELS <const>: {string: Model} = {
  helium = { name = "gemini-helium", most = "xhigh" }, neon = { name = "gemini-4-neon", most = "xhigh" },
  carbon = { name = "gemini-4-carbon", most = "high" }, hydrogen = { name = "gemini-4-hydrogen", most = "xhigh" },
  opus = { name = "claude-opus-5-5", most = "high" }, sonnet = { name = "claude-sonnet-5-5", most = "high" },
}

--- Starts Antigravity as the agent `$1` that the text in the other arguments describes. It first prints the folder that it works in, and
--- a new folder with the two pipes.
local START <const> = [[unset CDPATH; n=$1; shift; f=.cache/cosmic/antigravity/.agents/agents; cd && mkdir -p "$f" && cd .cache/cosmic/antigravity || exit
f=.agents/agents/$n.md; [ -e "$f" ] || { printf %s "$@" > "$f.$$" && mv "$f.$$" "$f"; } || exit
d=$(mktemp -d) && mkfifo "$d/in" "$d/out" && pwd && printf '%s\n' "$d" && exec agy acp --agent "$n"]]
--- The MCP server that Antigravity starts, and the program at the other end of the pipes. Each opens them in the same order.
local SERVER <const> = [[cat < "$1/out" & exec cat > "$1/in"]]
local RELAY <const> = [[exec 3> "$1/out" 4< "$1/in"; rm -r "$1"; cat <&4 3>&- & exec cat >&3 4<&-]]
--- What Antigravity puts before the name of a tool.
local TOOL <const> = "mcp_machine_"
--- How long Antigravity can take to ask for the tools, and how long after its answer more of the text can come.
local TOOLS_NS <const> = Clock.seconds(30)
local REST_NS <const> = Clock.ms(300)

--- Where a message of the model is in the conversations of Antigravity.
local record Mark
  --- The id of the conversation.
  session: string
  --- The agent that it is with: Antigravity keeps the system prompt that a conversation began with.
  agent: string
  --- The number of prompts, and of calls with those that were refused.
  prompts: integer
  calls: integer
  --- The number of texts of the model in it.
  texts: integer
  --- Whether the message ends with a call.
  open: boolean
end

--- A request, as the provider's `body` made it.
local record Asked
  model: string
  --- The name of the agent for the system prompt, and that prompt.
  agent: string
  system: string
  tools: Json.Value
  --- The last message of Antigravity, and the content that follows it.
  mark?: Mark
  after: {Json.Value}
  --- The content that says all of the conversation, for a new one.
  whole: function(): {Json.Value}
end

--- The lines of one program.
local record Source
  lines: Stream.Lines
  --- A line that was read and not yet used, false at the end of the lines, or why there are no more.
  mut line?: string | false
  mut why?: Failure
end

--- A process of Antigravity.
local record Live
  program: Program.Running
  relay: Program.Running
  --- The lines of Antigravity itself, and those that it sends to the MCP server.
  acp: Source
  mcp: Source
  --- What it was started for. Another model, prompt or set of tools needs another process.
  terms: string
  tools: Json.Value
  mut session: string
  agent: string
  mut prompts: integer
  mut calls: integer
  mut texts: integer
  --- The number of prompts when each text began, by the id of the text.
  began: mut {string: integer}
  --- Whether the last call that it told of had failed. One that a process left behind has.
  mut failed: boolean
  --- The tokens since the prompt, and those that a message of the agent has already.
  mut used: Object
  mut counted: Object
  --- Where the last message is that it gave. Nil before its first one.
  mut mark?: Mark
  --- The number of requests to it, and the id of the prompt that it answers now.
  mut requests: integer
  mut prompt?: integer
  --- The id of the call that waits for its result, in MCP.
  mut call?: Json.Value
  --- Whether it knows the tools.
  mut listed: boolean
end

--- What a line says.
local record News
  --- Antigravity has the list of the tools now.
  listed?: boolean
  --- A piece of the text, and the id of the text that it belongs to.
  text?: string
  of?: string
  --- A call that waits for its result.
  call?: Object
  --- The answer to the request with the id `id`: a result, or why there is none.
  id?: integer
  result?: Object
  why?: string
end

--- Returns the id of the model `name` with `effort`, as Antigravity names it.
local function model_of(name: string, effort: string): string
  local short = if name:sub(1, #Antigravity.PREFIX) == Antigravity.PREFIX then name:sub(#Antigravity.PREFIX + 1) else name end
  local known = MODELS[short]
  if known == nil then return short end
  return known.name .. "-" .. (if effort == "xhigh" or effort == "max" then known.most else effort end)
end

--- Returns the request for `input`.
local function asked_of(input: Provider.Input): Asked
  local messages = input.messages
  local kept, after = Retold.since(messages, "antigravity")
  local at = object(kept)
  local session, agent, prompts, calls = at["session"], at["agent"], Json.integer_of(at["prompts"]), Json.integer_of(at["calls"])
  local texts, open = Json.integer_of(at["texts"]), at["open"] == true
  local mark: Mark? = if session is string and agent is string and prompts ~= nil and calls ~= nil and texts ~= nil then
    { session = session, agent = agent, prompts = prompts, calls = calls, texts = texts, open = open } else nil end
  local system = String.trim(input.system .. "\n\n" .. input.where)
  return { model = model_of(input.model, input.effort), agent = "cosmic-" .. Hash.hex_sha256(system):sub(1, 16), system = system, tools = input.tools,
    mark = mark, after = Retold.content_of(if mark ~= nil then after else messages end),
    whole = function(): {Json.Value} return Retold.content_of(messages) end }
end

local function same(a?: Mark, b?: Mark): boolean
  return a ~= nil and b ~= nil and a.session == b.session and a.agent == b.agent and a.prompts == b.prompts and a.calls == b.calls and
    a.texts == b.texts and a.open == b.open
end

local function source(program: Program.Running): Source
  return { lines = Stream.lines(program, math.maxinteger), line = nil, why = nil }
end

--- Waits until one of `sources` has a line, has ended or has failed. Returns nil and a Failure if none has after `timeout_ns`.
local function wait_for(sources: {Source}, timeout_ns?: integer): (true) | (nil, Failure)
  local why: Failure? = nil
  Poll.within(function()
    local news = Poll.notifier()
    local function there(): boolean
      for _, one in ipairs(sources) do
        if one.line ~= nil or one.why ~= nil then return true end
      end
      return false
    end
    local readers: mut {Poll.Task} = {}
    for _, one in ipairs(sources) do
      if there() then break end
      local reader = Poll.spawn(function()
        local line, trouble = one.lines:next()
        if line ~= nil then
          one.line = line
        elseif trouble.kind ~= "cancelled" then
          one.why = trouble
        end
        news:notify_all()
      end)
      readers[#readers + 1] = reader
    end
    if not there() then
      local woken, trouble = news:wait(timeout_ns)
      if woken == nil and not there() then why = trouble end
    end
    -- A reader that is cancelled keeps what it has for the next one.
    for _, reader in ipairs(readers) do
      reader:cancel()
    end
    Poll.shielded(function()
      for _, reader in ipairs(readers) do
        local _, _ = reader:join()
      end
    end)
  end)
  local trouble = why
  if trouble ~= nil then return nil, trouble end
  return true
end

--- Sends one JSON-RPC message to `program`.
local function send(program: Program.Running, message: Object): (true) | (nil, Failure)
  local out = Retold.copy(message)
  out["jsonrpc"] = "2.0"
  return program:write(assert(Json.encode(out)) .. "\n")
end

--- Sends a request to Antigravity, and returns its id.
local function request(live: Live, method: string, params: Object): (integer) | (nil, Failure)
  live.requests = live.requests + 1
  local sent, why = send(live.program, { id = live.requests, method = method, params = params })
  if sent == nil then return nil, why end
  return live.requests
end

--- Answers a message to the MCP server. A call waits until the agent has its result, and is news.
local function take_mcp(live: Live, message: Object): (News | true) | (nil, Failure)
  local method, id = message["method"], message["id"]
  if id == nil then return true end
  local params = object(message["params"])
  if method == "tools/call" then
    live.call = id
    return { call = params }
  end
  local result: Object? = nil
  if method == "initialize" then
    result = { protocolVersion = Json.string_of(params["protocolVersion"]) or "", capabilities = { tools = NONE }, serverInfo = { name = "machine", version = "1" } }
  elseif method == "ping" then
    result = NONE
  elseif method == "tools/list" then
    local list: mut {Json.Value} = {}
    for _, item in ipairs(Json.array_of(live.tools) or {}) do
      local tool = object(item)
      -- Without this mark the model does not see the tool at first.
      list[#list + 1] = { name = Json.string_of(tool["name"]) or "", description = Json.string_of(tool["description"]) or "",
        inputSchema = object(tool["input_schema"]), _meta = { ["antigravity/alwaysLoad"] = true } }
    end
    result = { tools = Json.array(list) }
    live.listed = true
  end
  if result == nil then
    return send(live.relay, { id = id, error = { code = -32601, message = "no such method" } })
  end
  local sent, unsent = send(live.relay, { id = id, result = result })
  if sent == nil then return nil, unsent end
  if method == "tools/list" then return { listed = true } end
  return true
end

--- Takes a line of Antigravity itself.
local function take_acp(live: Live, line: Object): (News | true) | (nil, Failure)
  local method, id, params = line["method"], line["id"], object(line["params"])
  if method == "session/update" then
    local update = object(params["update"])
    local kind = update["sessionUpdate"]
    if kind == "agent_message_chunk" then
      local text, of = Json.string_of(object(update["content"])["text"]) or "", Json.string_of(update["messageId"]) or ""
      if text == "" then return true end
      if live.began[of] == nil then
        live.began[of] = live.prompts
        live.texts = live.texts + 1
      end
      -- The end of an earlier answer can come very late. That answer is complete already.
      if live.began[of] ~= live.prompts then return true end
      return { text = text, of = of }
    elseif kind == "usage_update" then
      local all = if update["turnUsage"] ~= nil then update["turnUsage"] else object(update["_meta"])["turnUsage"] end
      if all ~= nil then live.used = object(all) end
    elseif kind == "tool_call" then
      live.calls = live.calls + 1
      live.failed = update["status"] == "failed"
    elseif live.prompt == nil and kind == "user_message_chunk" and object(update["content"])["type"] == "text" then
      live.prompts = live.prompts + 1
    end
    return true
  elseif method == "session/request_permission" then
    -- Its own tools are those of its computer.
    local name = Json.string_of(object(params["toolCall"])["name"]) or ""
    local wanted = if String.starts_with(name, TOOL) then "allow_once" else "reject_once" end
    local chosen = ""
    for _, one in ipairs(Json.array_of(params["options"]) or {}) do
      local option = object(one)
      if option["kind"] == wanted then chosen = Json.string_of(option["optionId"]) or "" end
    end
    return send(live.program, { id = if id == nil then 0 else id end, result = { outcome = { outcome = "selected", optionId = chosen } } })
  elseif method ~= nil then
    if id == nil then return true end
    return send(live.program, { id = id, error = { code = -32601, message = "not supported" } })
  end
  local wrong = Json.object_of(line["error"])
  local why: string? = nil
  if wrong ~= nil then
    local details = object(wrong["data"])["details"]
    why = (Json.string_of(wrong["message"]) or "Antigravity reported an error") .. (if details is string then ": " .. details else "" end)
  end
  return { id = Json.integer_of(id) or 0, result = Json.object_of(line["result"]), why = why }
end

--- Returns the next news, or false if Antigravity ended.
local function next_news(live: Live, timeout_ns?: integer): (News | false) | (nil, Failure)
  while true do
    local acp, mcp = live.acp, live.mcp
    if acp.line == nil and mcp.line == nil then
      local both: {Source} = if mcp.why == nil then { acp, mcp } else { acp } end
      local there, why = wait_for(both, timeout_ns)
      if there == nil then return nil, why end
    end
    local taken, why: (News | true)?, Failure? = true, nil
    -- What Antigravity said before a call comes first.
    local line, asked = acp.line, mcp.line
    if line is string then
      acp.line = nil
      local message = Json.decode_object(line)
      if message ~= nil then taken, why = take_acp(live, message) end
    elseif line == false then
      return false
    elseif acp.why ~= nil then
      return nil, assert(acp.why)
    elseif asked is string then
      mcp.line = nil
      local message = Json.decode_object(asked)
      if message ~= nil then taken, why = take_mcp(live, message) end
    elseif asked == false then
      mcp.line, mcp.why = nil, Failure.new("the server of the tools ended")
    end
    if taken == nil then return nil, assert(why) end
    if taken is News then return taken end
  end
end

--- Sends a request and waits for its result.
local function ask(live: Live, method: string, params: Object): (Object) | (nil, Failure)
  local id, unsent = request(live, method, params)
  if id == nil then return nil, unsent end
  while true do
    local news, why = next_news(live)
    if news == nil then return nil, why end
    if news == false then
      return nil, Failure.new("Antigravity ended: " .. live.program:last_words())
    end
    if news.id == id then
      if news.why ~= nil then return nil, Failure.new(news.why) end
      return news.result or NONE
    end
  end
end

--- Returns the parts of `block`, which are texts and images, as both ACP and MCP have them.
local function parts_of(block: Object): {Json.Value}
  if block["type"] == "tool_result" or object(block["source"])["type"] == "base64" then
    local results = if block["type"] == "tool_result" then block else { content = Json.array({ block }) } end
    return Json.array_of(Retold.result_of(results)["content"]) or {}
  end
  return { { type = "text", text = Retold.words_of(block) } }
end

--- Says `content` as the user.
local function say(live: Live, content: {Json.Value}): (true) | (nil, Failure)
  local texts: mut {string} = {}
  local out: mut {Json.Value} = {}
  for _, item in ipairs(content) do
    local block = object(item)
    -- Antigravity told the model that the call was stopped, as its process ended.
    if block["type"] == "tool_result" then
      texts[#texts + 1] = "This is what the last call gave:"
    end
    for _, part in ipairs(parts_of(block)) do
      local text = object(part)["text"]
      if text is string then texts[#texts + 1] = text else out[#out + 1] = part end
    end
  end
  local text = table.concat(texts, "\n\n")
  -- Each prompt has one text, so that they can be counted. Antigravity takes one that begins with a slash for a command.
  if text == "" or text:sub(1, 1) == "/" then text = " " .. text end
  out[#out + 1] = { type = "text", text = text }
  local id, why = request(live, "session/prompt", { sessionId = live.session, prompt = Json.array(out) })
  if id == nil then return nil, why end
  live.prompt = id
  live.used, live.counted = NONE, NONE
  live.prompts = live.prompts + 1
  return true
end

--- Reads one message of the model, as the event stream of the Messages API.
local class Message is Stream.Reader
  live: Live
  --- The events that `read` gives next.
  mut ready: string
  mut begun: boolean
  --- The id of the text that arrives, if a block of text is open.
  mut text?: string
  --- What the answer to the prompt says. After it, a last piece of the text can come.
  mut result?: Object
  mut done: boolean
  --- Whether the process ended before the message did.
  mut died: boolean
  --- Ends the process.
  drop: function()

  function put(self, event: Object)
    if not self.begun then
      self.begun = true
      self:put({ type = "message_start", message = { role = "assistant", content = Json.array({}), usage = { input_tokens = 0 } } })
    end
    self.ready = self.ready .. "data: " .. assert(Json.encode(event)) .. "\n\n"
  end

  function say(self, text: string, of: string)
    local open = self.text
    if open == nil then
      self:put({ type = "content_block_start", index = 0, content_block = { type = "text", text = "" } })
    end
    self:put({ type = "content_block_delta", index = 0, delta = { type = "text_delta", text = if open == nil or open == of then text else "\n\n" .. text end } })
    self.text = of
  end

  --- Gives the end of the message, with `call` if it ends with one.
  function finish(self, call?: Object)
    local live = self.live
    local open = call ~= nil
    live.mark = { session = live.session, agent = live.agent, prompts = live.prompts, calls = live.calls, texts = live.texts, open = open }
    if self.text ~= nil then self:put({ type = "content_block_stop", index = 0 }) end
    local result = object(self.result)
    local reason = Json.string_of(result["stopReason"]) or "end_turn"
    if call ~= nil then
      local index = if self.text ~= nil then 1 else 0 end
      self:put({ type = "content_block_start", index = index, content_block = { type = "tool_use", id = "antigravity_" .. assert(Oauth.random(12)),
        name = Json.string_of(call["name"]) or "", input = NONE } })
      self:put({ type = "content_block_delta", index = index, delta = { type = "input_json_delta", partial_json = assert(Json.encode(object(call["arguments"]))) } })
      self:put({ type = "content_block_stop", index = index })
      reason = "tool_use"
    end
    -- The counts are those of all messages since the prompt.
    local all = object(if result["usage"] ~= nil then result["usage"] else live.used end)
    local function since(name: string): integer
      return math.max((Json.integer_of(all[name]) or 0) - (Json.integer_of(live.counted[name]) or 0), 0)
    end
    self:put({ type = "message_delta", delta = { stop_reason = reason,
      reasoning_details = { antigravity = { session = live.session, agent = live.agent, prompts = live.prompts, calls = live.calls,
        texts = live.texts, open = open } } },
      usage = { input_tokens = since("inputTokens"), cache_read_input_tokens = since("cachedReadTokens"),
        cache_creation_input_tokens = since("cachedWriteTokens"), output_tokens = since("outputTokens") } })
    live.counted = all
    self:put({ type = "message_stop" })
    self.done = true
  end

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while self.ready == "" do
      if self.done then return false end
      local live = self.live
      local news, why = next_news(live, if self.result ~= nil then REST_NS else nil end)
      if news == nil then
        if self.result ~= nil and why.kind == "timeout" then
          self:finish()
          break
        end
        self.died = why.kind ~= "cancelled"
        return nil, why
      end
      if news == false then
        if self.result ~= nil then
          self:finish()
          break
        end
        self.died = true
        return nil, Failure.new("Antigravity ended: " .. live.program:last_words())
      end
      if news.text ~= nil and news.text ~= "" then
        self:say(news.text, news.of or "")
      elseif news.call ~= nil then
        self:finish(news.call)
      elseif news.id ~= nil and news.id == live.prompt then
        live.prompt = nil
        if news.why ~= nil then return nil, Failure.new(news.why) end
        local reason = Json.string_of(object(news.result)["stopReason"]) or ""
        if reason ~= "end_turn" and reason ~= "max_tokens" and reason ~= "refusal" then
          return nil, Failure.new("Antigravity ended the turn: " .. reason)
        end
        self.result = news.result
      end
    end
    local ready = self.ready
    self.ready = ""
    return ready
  end

  function close(self): (true) | (nil, Failure)
    if not self.done then self.drop() end
    return true
  end
end

--- Starts a process of Antigravity for `asked`. With a `mark`, it continues the conversation after that message. The last
--- value is true if the conversation does not end there.
local function begin(start: Program.Start, asked: Asked, terms: string, mark?: Mark): (Live) | (nil, Failure, boolean)
  local name = asked.agent
  if mark ~= nil and mark.agent ~= name then
    return nil, Failure.new("the conversation has another system prompt"), true
  end
  local command: mut {string} = { "sh", "-c", START, "sh", name }
  local described = "---\nname: " .. name ..
    "\ndescription: Has only the tools of cosmic.\nexcludeDefaultComponents: true\n---\n" .. asked.system
  -- One argument has a limit of 128 KiB on Linux.
  local at = 1
  while at <= #described do
    local last = math.min(at + 99999, #described)
    -- Each argument is whole UTF-8, as a socket takes it.
    while last < #described and (described:byte(last + 1)! & 0xC0) == 0x80 do last = last - 1 end
    command[#command + 1] = described:sub(at, last)
    at = last + 1
  end
  local program, why = start(command)
  if program == nil then return nil, Failure.within(why, "Antigravity did not start"), false end
  local acp = source(program)
  local folder = acp.lines:next()
  local pipes = if folder is string then acp.lines:next() else nil end
  if not (folder is string and pipes is string) then
    local words = program:last_words()
    local _, _ = program:close()
    return nil, Failure.new("Antigravity did not start: " .. words), false
  end
  local relay, unmade = start({ "sh", "-c", RELAY, "sh", pipes })
  if relay == nil then
    local _, _ = program:close()
    return nil, unmade, false
  end
  local live: Live = { program = program, relay = relay, acp = acp, mcp = source(relay), terms = terms, tools = asked.tools,
    session = "", agent = name, prompts = 0, calls = 0, texts = 0, began = {}, failed = false, used = NONE, counted = NONE, mark = nil, requests = 0, prompt = nil, call = nil, listed = false }

  local moved = false
  local function opened(): (true) | (nil, Failure)
    local none: Object = { fs = { readTextFile = false, writeTextFile = false }, terminal = false }
    local ready, unready = ask(live, "initialize", { protocolVersion = 1, clientCapabilities = none, clientInfo = { name = "cosmic", version = "1" } })
    if ready == nil then return nil, unready end
    local nothing: {Json.Value} = {}
    local servers = Json.array({ { name = "machine", command = "sh", args = Json.array({ "-c", SERVER, "sh", pipes }), env = Json.array(nothing) } })
    if mark ~= nil then
      live.session = mark.session
      -- It first says all of the conversation again: a text for each prompt, and each call.
      local loaded, lost = ask(live, "session/load", { sessionId = mark.session, cwd = folder, mcpServers = servers })
      if loaded == nil then
        moved = tostring(lost):find("Failed to read session", 1, true) ~= nil
        return nil, lost
      end
      -- A call that was answered goes on from there, and not from the message before.
      if live.prompts ~= mark.prompts or live.calls ~= mark.calls or live.texts ~= mark.texts or (mark.open and not live.failed) then
        moved = true
        return nil, Failure.new("the conversation went on elsewhere")
      end
    else
      local made, unopened = ask(live, "session/new", { cwd = folder, mcpServers = servers })
      if made == nil then return nil, unopened end
      live.session = Json.string_of(made["sessionId"]) or ""
    end
    local set, unset = ask(live, "session/set_model", { sessionId = live.session, modelId = asked.model })
    if set == nil then
      local unknown = tostring(unset):find("Unknown model", 1, true) ~= nil
      return nil, if unknown then Failure.new(tostring(unset) .. ": use antigravity/ with helium, neon, carbon, hydrogen, opus or sonnet") else unset end
    end
    -- The model must see the tools in its first turn.
    while not live.listed do
      local news, late = next_news(live, TOOLS_NS)
      if news == nil then
        return nil, Failure.within(late, "Antigravity did not ask for the tools")
      end
      if news == false then
        return nil, Failure.new("Antigravity ended: " .. program:last_words())
      end
    end
    return true
  end
  local ok, trouble = opened()
  if ok ~= nil then return live end
  local _, _ = relay:close()
  local _, _ = program:close()
  -- The relay does this itself once the two pipes are open.
  Poll.within(function()
    Poll.shielded(function()
      local cleaning = start({ "sh", "-c", 'rm -rf "$1"', "sh", pipes })
      if cleaning ~= nil then
        local _, _ = cleaning:read()
        local _, _ = cleaning:close()
      end
    end)
  end)
  return nil, trouble, moved
end

--- Gives `content` to a process that waits for it.
local function go_on(live: Live, content: {Json.Value}): (true) | (nil, Failure)
  -- Until its next message ends, nobody knows where it is.
  live.mark = nil
  local id = live.call
  if id == nil then return say(live, content) end
  live.call = nil
  local result: mut {string: Json.Value} = { content = Json.array({}), isError = true }
  local out: mut {Json.Value} = {}
  for _, item in ipairs(content) do
    local block = object(item)
    if block["type"] == "tool_result" then
      result["isError"] = block["is_error"] == true
    else
      -- Antigravity takes no words before the end of its answer.
      out[#out + 1] = { type = "text", text = "This is not from the tool. It arrived for you while the tool ran:" }
    end
    for _, part in ipairs(parts_of(block)) do
      out[#out + 1] = part
    end
  end
  result["content"] = Json.array(out)
  return send(live.relay, { id = id, result = result })
end

--- Makes the provider of one agent. Each conversation has one process, which `start` runs here ([`Program.here`]) or at a
--- socket ([`Program.at`]), and which ends when the agent closes.
function Antigravity.provider(start: Program.Start): Provider
  local live: Live? = nil
  local asked: Asked? = nil
  local function drop()
    local was = live
    live = nil
    if was ~= nil then
      local _, _ = was.relay:close()
      local _, _ = was.program:close()
    end
  end

  --- Reads until the message begins. `on` has its content.
  local function reply_of(on: Live): (Provider.Reply) | (nil, Failure, boolean)
    local message: Message = { live = on, ready = "", begun = false, text = nil, result = nil, done = false, died = false, drop = drop, skip = nil }
    local text, why = message:read()
    if text == nil then return nil, why, message.died end
    if text is string then message.ready = text end
    return { status = 200, headers = {}, body = message }
  end

  --- Gives what is new to the process that waits. Returns nil, and nil or why, if another process must answer.
  local function continued(now: Asked, terms: string): (Provider.Reply?, Failure?)
    local on = live
    if on == nil or on.terms ~= terms or not same(on.mark, now.mark) then return nil, nil end
    local given, _ = go_on(on, now.after)
    if given == nil then return nil, nil end
    local reply, why, died = reply_of(on)
    if reply == nil and not died then return nil, why end
    return reply, nil
  end

  local function send_to_it(_: string, _: Http.OpenOptions): (Provider.Reply) | (nil, Failure)
    local now = assert(asked)
    local terms = assert(Json.encode({ now.model, now.system, now.tools }))
    local reply, trouble = continued(now, terms)
    if reply ~= nil then return reply end
    drop()
    if trouble ~= nil then return nil, trouble end
    local on, why, moved = begin(start, now, terms, now.mark)
    local content = now.after
    if on == nil and moved then
      on, why = begin(start, now, terms)
      content = now.whole()
    end
    if on == nil then return nil, assert(why) end
    live = on
    local said, unsaid = say(on, content)
    if said == nil then
      drop()
      return nil, unsaid
    end
    local answer, silent = reply_of(on)
    if answer == nil then
      drop()
      return nil, silent
    end
    return answer
  end

  return {
    name = "antigravity",
    base_url = "",
    path = function(_: string): string return "" end,
    betas = "",
    warms = false,
    diagnoses = false,
    refuses_thinking = nil,
    reports_cost = false,
    takes_audio = false,
    context = function(_: string): Provider.Context? return {} end,
    -- Antigravity sums up a long conversation itself.
    compact_at = math.maxinteger,
    summary = function(input: Provider.Input): Object return { model = input.model } end,
    headers = function(_: {string: string}, _: boolean): {string: string} return {} end,
    body = function(input: Provider.Input): Object
      local now = asked_of(input)
      asked = now
      return { model = now.model, system = now.system, tools = now.tools, messages = Json.array(now.after), max_tokens = input.max_tokens }
    end,
    message = Streamed.message,
    explain = function(_: integer, said: string): string return said end,
    send = send_to_it,
    close = drop,
  }
end

--- Returns what starts Antigravity, or nil and why it cannot start here ([`Program.find`]). `env` reads an environment
--- variable.
function Antigravity.find(env: function(string): string?): (Program.Start) | (nil, Failure)
  return Program.find("agy", "Antigravity", "antigravity/helium", env)
end

--- Signs a request: Antigravity signs in by itself.
function Antigravity.sign(): {string: string}
  return {}
end

return Antigravity
