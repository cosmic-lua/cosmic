--- @public
--- Claude Code as a [`cosmic.agent.provider`]. A process of Claude Code answers in place of an API, with its own sign-in.
--- The agent stays the same: it runs the tools and keeps the session.
---
--- Claude Code has none of its own tools here. It gets those of the agent as an MCP server at the other end of its
--- standard streams. Its message ends with calls of these tools; the agent runs them and asks for the next message, and
--- then this module answers the calls. So one process answers each request of a conversation.
---
--- Each message keeps where it stands in the conversation that Claude Code stores. If the process is gone, or the
--- agent's conversation went on elsewhere, a new process continues at that message (`--resume-session-at`), and the API
--- can still read its cache. Messages of another model, or of a conversation that Claude Code no longer has, go to it as
--- text.
---
---     local claude = ClaudeCode.provider(Program.here)
---     local agent = Agent.new({ provider = claude, sign = ClaudeCode.sign, cwd = ".", model = "claude/opus" })
---     assert(agent:prompt("What is here?"))
---     agent:close()
---
--- https://code.claude.com/docs/en/headless describes most lines of the streams. The lines `mcp_message` and the option
--- `--resume-session-at` are of its Agent SDK.

local Compaction = require("cosmic.agent.compaction")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Proc = require("cosmic.proc")
local Program = require("cosmic.agent.program")
local Provider = require("cosmic.agent.provider")
local Stream = require("cosmic.stream")
local Streamed = require("cosmic.agent.stream")
local String = require("cosmic.string")

local type Object = {string: Json.Value}
local NONE <const>: Object = {}

local record ClaudeCode
  --- What a model's name starts with here, as in `claude/opus`. The rest is a name that Claude Code takes.
  PREFIX: string
end

ClaudeCode.PREFIX = "claude/"

--- Claude Code without its own tools and commands. It would still put a file of its computer in the place of `@/path` in
--- a message, so `Read` is denied too. A tool can take as long as the agent lets it. The server `machine` of MCP is this module.
local WORDS <const>: {string} = { "claude", "-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose",
  "--include-partial-messages", "--setting-sources=user", "--tools=", "--disable-slash-commands", "--strict-mcp-config",
  '--settings={"permissions":{"deny":["Read"]},"env":{"MCP_TOOL_TIMEOUT":"100000000"}}', "--allowedTools=mcp__machine__*",
  '--mcp-config={"mcpServers":{"machine":{"type":"sdk","name":"machine"}}}' }
--- What Claude Code puts before the name of a tool.
local TOOL <const> = "mcp__machine__"
--- Claude Code tells the model about the computer that it runs on, and has no option to leave that out.
local HERE <const> = "Other messages can name the folder, the shell and the operating system of another computer. Your tools do not reach it."
--- The most characters of a tool's result that Claude Code gives the model, and not a file with it.
local MOST_RESULT <const> = 500000

--- Where a message of the model is in the conversations of Claude Code.
local record Mark
  --- The id of the conversation.
  session: string
  --- The id of the message's last line.
  at: string
end

--- A request, as the provider's `body` made it.
local record Asked
  model: string
  effort: string
  system: string
  tools: Json.Value
  --- The last message of Claude Code, and the content that follows it.
  mark?: Mark
  after: {Json.Value}
  --- The content that says all of the conversation, for a new one.
  whole: function(): {Json.Value}
end

--- A process of Claude Code.
local record Live
  program: Program.Running
  lines: Stream.Lines
  --- What it was started for. Another model, effort, prompt or set of tools needs another process.
  terms: string
  tools: Json.Value
  --- Where the last message is that it gave. Nil before its first one.
  mut mark?: Mark
  --- Whether it waits for words, and not for the results of calls.
  mut idle: boolean
  --- The results of the tool calls, by the id of the call.
  mut results: {string: Object}
  --- The calls that wait for a result: the line of each, by the id of the call.
  calls: mut {string: Object}
end

local function object(v?: Json.Value): Object
  return Json.object_of(v) or {}
end

local function copy(from: Object): mut {string: Json.Value}
  local out: mut {string: Json.Value} = {}
  for k, v in pairs(from) do
    out[k] = v
  end
  return out
end

--- Returns the content of `message` as a list of blocks.
local function blocks_of(message: Object): {Json.Value}
  local content = message["content"]
  if content is string then return { { type = "text", text = content } } end
  return Json.array_of(content) or {}
end

--- Returns `block` as words, for a model that did not see it.
local function words_of(block: Object): string
  local kind = block["type"]
  local function text(v?: Json.Value): string
    if v is string then return v end
    local out: mut {string} = {}
    for _, one in ipairs(Json.array_of(v) or {}) do
      out[#out + 1] = words_of(object(one))
    end
    return table.concat(out, "\n")
  end
  if kind == "text" then return Json.string_of(block["text"]) or "" end
  if kind == "compaction" then
    return Compaction.SUMMED_UP .. (Json.string_of(block["content"]) or "")
  end
  if kind == "tool_use" then
    return "[called " .. (Json.string_of(block["name"]) or "") .. ": " .. assert(Json.encode(object(block["input"]))) .. "]"
  end
  if kind == "tool_result" then return "[result: " .. text(block["content"]) .. "]" end
  if kind == "thinking" or kind == "redacted_thinking" then return "" end
  return "[" .. tostring(kind) .. "]"
end

--- Returns the content of one message that says `messages`. From the first message of a model on, they are words,
--- except for the last one of the user.
local function content_of(messages: {Json.Value}): {Json.Value}
  local out: mut {Json.Value} = {}
  local told: mut {string} = {}
  for i, item in ipairs(messages) do
    local message = object(item)
    local blocks = blocks_of(message)
    local answers = false
    for _, block in ipairs(blocks) do
      if object(block)["type"] == "tool_result" then answers = true end
    end
    if #told > 0 or message["role"] == "assistant" then
      if i == #messages and not answers then
        out[#out + 1] = { type = "text", text = "<conversation_until_now>\n" .. table.concat(told, "\n\n") .. "\n</conversation_until_now>" }
        told = {}
      else
        for _, block in ipairs(blocks) do
          local words = words_of(object(block))
          local line = (Json.string_of(message["role"]) or "") .. ": " .. words
          if words ~= "" then told[#told + 1] = line end
        end
        continue
      end
    end
    table.move(blocks, 1, #blocks, #out + 1, out)
  end
  if #told > 0 then
    out[#out + 1] = { type = "text", text = "<conversation_until_now>\n" .. table.concat(told, "\n\n") ..
        "\n</conversation_until_now>\n\nGo on from there." }
  end
  return out
end

--- Returns where `message` of the model is in the conversations of Claude Code, or nil if it is not of Claude Code.
local function mark_of(message: Object): Mark?
  if message["role"] ~= "assistant" then return nil end
  local kept = object(object(message["reasoning_details"])["claude_code"])
  local session, at = kept["session"], kept["at"]
  return if session is string and at is string then { session = session, at = at } else nil end
end

--- Returns the request for `input`.
local function asked_of(input: Provider.Input): Asked
  local from = 0
  local mark: Mark? = nil
  for i = #input.messages, 1, -1 do
    mark = mark_of(object(input.messages[i]))
    if mark ~= nil then
      from = i
      break
    end
  end
  local messages = input.messages
  local after: mut {Json.Value} = {}
  for i = from + 1, #messages do
    after[#after + 1] = messages[i]!
  end
  return { model = if input.model:sub(1, #ClaudeCode.PREFIX) == ClaudeCode.PREFIX then input.model:sub(#ClaudeCode.PREFIX + 1) else input.model end,
    effort = input.effort, system = String.trim(input.system .. "\n\n" .. input.where) .. "\n\n" .. HERE, tools = input.tools,
    mark = mark, after = content_of(after),
    whole = function(): {Json.Value} return content_of(messages) end }
end

local function same(a?: Mark, b?: Mark): boolean
  return a ~= nil and b ~= nil and a.session == b.session and a.at == b.at
end

local function send(live: Live, line: Object): (true) | (nil, Failure)
  return live.program:write(assert(Json.encode(line)) .. "\n")
end

--- Says `content` as the user.
local function say(live: Live, content: {Json.Value}): (true) | (nil, Failure)
  local out: mut {Json.Value} = {}
  for _, item in ipairs(content) do
    local text = object(item)["text"]
    -- Claude Code takes such words for a command of its own, but not after a space.
    out[#out + 1] = if text is string and text:sub(1, 1) == "/" then { type = "text", text = " " .. text } else item end
  end
  live.idle = false
  return send(live, { type = "user", message = { role = "user", content = Json.array(out) } })
end

--- Answers the MCP message in `line`.
local function answer(live: Live, line: Object, result: Object): (true) | (nil, Failure)
  local id = object(object(line["request"])["message"])["id"]
  return send(live, { type = "control_response", response = { subtype = "success", request_id = Json.string_of(line["request_id"]) or "",
    -- A notification has no id.
    response = { mcp_response = { jsonrpc = "2.0", id = if id == nil then 0 else id end, result = result } } } })
end

--- Returns the result of a tool in the form of MCP.
local function result_of(block: Object): Object
  local out: mut {Json.Value} = {}
  for _, item in ipairs(blocks_of(block)) do
    local one = object(item)
    local source = object(one["source"])
    out[#out + 1] = if one["type"] == "image" then { type = "image", data = Json.string_of(source["data"]) or "", mimeType = Json.string_of(source["media_type"]) or "" }
      else one end
  end
  return { content = Json.array(out), isError = block["is_error"] == true }
end

--- Answers the calls whose results are there.
local function answer_calls(live: Live): (true) | (nil, Failure)
  for id, result in pairs(live.results) do
    local line = live.calls[id]
    if line ~= nil then
      live.calls[id] = nil
      local sent, why = answer(live, line, result_of(result))
      if sent == nil then return nil, why end
    end
  end
  return true
end

--- Answers a message of MCP. A call waits until the agent has its result: returns the id of a call that waits, or true.
local function take_mcp(live: Live, line: Object): (string | true) | (nil, Failure)
  local message = object(object(line["request"])["message"])
  local params = object(message["params"])
  local method = message["method"]
  if method == "initialize" then
    return answer(live, line, { protocolVersion = Json.string_of(params["protocolVersion"]) or "", capabilities = { tools = NONE },
      serverInfo = { name = "machine", version = "1" } })
  elseif method == "tools/list" then
    local list: mut {Json.Value} = {}
    for _, item in ipairs(Json.array_of(live.tools) or {}) do
      local tool = object(item)
      list[#list + 1] = { name = Json.string_of(tool["name"]) or "", description = Json.string_of(tool["description"]) or "", inputSchema = object(tool["input_schema"]),
        _meta = { ["anthropic/maxResultSizeChars"] = MOST_RESULT } }
    end
    return answer(live, line, { tools = Json.array(list) })
  elseif method == "tools/call" then
    local id = object(params["_meta"])["claudecode/toolUseId"]
    if not (id is string) then
      return nil, Failure.new("Claude Code did not say which call it asks about")
    end
    live.calls[id] = line
    if live.results[id] == nil then return id end
    return answer_calls(live)
  end
  return answer(live, line, NONE)
end

--- What a line says of the message that is asked for.
local record News
  --- An event of the API's stream.
  event?: Object
  --- The conversation and the id of a line of the message.
  mark?: Mark
  --- The id of a call that waits for its result.
  call?: string
  --- Claude Code has nothing more to say: true, or why it failed.
  ended?: boolean | string
end

--- Returns the next news, or false when the process ended. It answers the messages of MCP that come before.
local function next_news(live: Live): (News | false) | (nil, Failure)
  while true do
    local text, why = live.lines:next()
    if text == nil then return nil, why end
    if text == false then return false end
    local line = Json.decode_object(text)
    if line == nil then
      -- Words that are not JSON say why it ends.
      if text:match("%S") ~= nil then return { ended = text } end
      continue
    end
    local kind = line["type"]
    if line["parent_tool_use_id"] is string then
      continue
    elseif kind == "control_request" then
      if object(line["request"])["subtype"] == "mcp_message" then
        local taken, untaken = take_mcp(live, line)
        if taken == nil then return nil, untaken end
        if taken is string then return { call = taken } end
      end
    elseif kind == "stream_event" then
      return { event = object(line["event"]) }
    elseif kind == "assistant" then
      local session, at = line["session_id"], line["uuid"]
      if session is string and at is string then
        return { mark = { session = session, at = at } }
      end
    elseif kind == "result" then
      live.idle = true
      if line["is_error"] ~= true then return { ended = true } end
      local errors = Json.array_of(line["errors"]) or {}
      return { ended = Json.string_of(line["result"]) or Json.string_of(errors[1]) or "Claude Code reported an error" }
    end
  end
end

--- A call in a message.
local record Call
  id: string
  --- Its events, and its input as far as it came.
  mut events: string
  mut input: string
  --- Whether Claude Code asked for its result.
  mut asked: boolean
end

--- Reads one message of the model from the lines of Claude Code, as the event stream of the Messages API.
---
--- Claude Code can go on by itself with another message, such as after one that was cut off. All of them are then one
--- message here. Claude Code has answered any call before that itself, so only the calls of the last message count.
local class Message is Stream.Reader
  live: Live
  --- The events that `read` gives next.
  mut ready: string
  --- Whether a message began, and the number of blocks in those before it.
  mut begun: boolean
  mut before: integer
  mut blocks: integer
  --- The calls in this message, by the indexes of their blocks.
  mut calls: mut {integer: Call}
  --- Whether this message ended, and whether one of its calls waits for its result.
  mut stopped: boolean
  mut waits: boolean
  --- What the end of the message says: its stop reason and usage.
  mut last?: Object
  mut mark?: Mark
  mut done: boolean
  --- Whether the process ended before the message did.
  mut died: boolean
  --- Ends the process.
  drop: function()

  function take(self, event: Object)
    local kind = event["type"]
    if kind == "message_start" then
      if self.begun then
        self.before, self.calls, self.last, self.stopped, self.waits = self.blocks, {}, nil, false, false
        return
      end
      self.begun = true
    elseif kind == "message_delta" then
      self.last = event
      return
    elseif kind == "message_stop" then
      self.stopped = true
      return
    end
    local out = copy(event)
    local given = Json.integer_of(event["index"])
    local index = self.before + (given or 0)
    if given ~= nil then
      out["index"] = index
      self.blocks = math.max(self.blocks, index + 1)
    end
    local block = Json.object_of(event["content_block"])
    if block ~= nil and block["type"] == "tool_use" then
      local name = Json.string_of(block["name"]) or ""
      local named = copy(block)
      named["name"] = if name:sub(1, #TOOL) == TOOL then name:sub(#TOOL + 1) else name end
      out["content_block"] = named
      self.calls[index] = { id = Json.string_of(block["id"]) or "", events = "", input = "", asked = false }
    end
    local text = "data: " .. assert(Json.encode(out)) .. "\n\n"
    local call = if given ~= nil then self.calls[index] else nil end
    if call ~= nil then
      call.events = call.events .. text
      call.input = call.input .. (Json.string_of(object(event["delta"])["partial_json"]) or "")
    else
      self.ready = self.ready .. text
    end
  end

  --- Gives the end of the message.
  function finish(self)
    self.done = true
    self.live.mark = self.mark
    local last = copy(object(self.last))
    local delta = copy(object(last["delta"]))
    last["type"] = "message_delta"
    local events = ""
    for index = self.before, self.blocks - 1 do
      local call = self.calls[index]
      -- Claude Code itself answers a call that was cut off.
      if call ~= nil and (call.asked or call.input == "" or Json.decode_object(call.input) ~= nil) then
        events = events .. call.events
      end
    end
    -- A message that was cut off after its calls goes on like any other with calls.
    if events ~= "" then delta["stop_reason"] = "tool_use" end
    local mark = self.mark
    if mark ~= nil then
      delta["reasoning_details"] = { claude_code = { session = mark.session, at = mark.at } }
    end
    last["delta"] = delta
    self.ready = self.ready .. events .. "data: " .. assert(Json.encode(last)) .. '\n\ndata: {"type":"message_stop"}\n\n'
  end

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    -- A message counts as begun with its first block: a failure before that is one of the whole request.
    while self.ready == "" or (self.blocks == 0 and not self.done) do
      if self.done then return false end
      local news, why = next_news(self.live)
      if news == nil then
        self.died = why.kind ~= "cancelled"
        return nil, why
      end
      if news == false then
        self.died = true
        return nil, Failure.new("Claude Code ended: " .. self.live.program:last_words())
      end
      local ended = news.ended
      if ended is string then return nil, Failure.new(ended) end
      self.mark = news.mark or self.mark
      if news.event ~= nil then self:take(news.event) end
      if ended == true and not self.begun then
        return nil, Failure.new("Claude Code gave no message")
      end
      for _, call in pairs(self.calls) do
        if call.id == news.call then call.asked, self.waits = true, true end
      end
      -- Claude Code asks for a result as soon as a call is complete, so more calls can follow. After a message with no
      -- call that waits, it says when it has ended.
      if ended == true or (self.stopped and self.waits) then self:finish() end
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

--- Starts a process of Claude Code for `asked`, and gives it `content`. With a `mark`, it continues after that message.
local function begin(start: Program.Start, asked: Asked, terms: string, content: {Json.Value}, mark?: Mark): (Live) | (nil, Failure)
  local words: mut {string} = table.move(WORDS, 1, #WORDS, 1, {})
  words[#words + 1] = "--model=" .. asked.model
  words[#words + 1] = "--effort=" .. asked.effort
  if mark ~= nil then
    words[#words + 1] = "--resume=" .. mark.session
    words[#words + 1] = "--resume-session-at=" .. mark.at
  end
  local program, why = start(words)
  if program == nil then return nil, Failure.within(why, "Claude Code did not start") end
  local live: Live = { program = program, lines = Stream.lines(program, math.maxinteger), terms = terms, tools = asked.tools,
    mark = nil, idle = false, results = {}, calls = {} }
  local sent, unsent = send(live, { type = "control_request", request_id = "start",
    request = { subtype = "initialize", sdkMcpServers = Json.array({ "machine" }), systemPrompt = asked.system } })
  if sent ~= nil then sent, unsent = say(live, content) end
  if sent == nil then
    local _, _ = program:close()
    return nil, unsent
  end
  return live
end

--- Gives `content` to a process that waits for it.
local function go_on(live: Live, content: {Json.Value}): (true) | (nil, Failure)
  -- Until its next message ends, nobody knows where it is.
  live.mark = nil
  if live.idle then return say(live, content) end
  local results: mut {string: Object} = {}
  local rest: mut {Json.Value} = {}
  for _, item in ipairs(content) do
    local block = object(item)
    local id = block["tool_use_id"]
    if block["type"] == "tool_result" and id is string then
      results[id] = block
    else
      rest[#rest + 1] = item
    end
  end
  live.results = results
  -- Words that come before the results reach the model together with them.
  if #rest > 0 then
    local said, why = say(live, rest)
    if said == nil then return nil, why end
  end
  return answer_calls(live)
end

--- Returns a provider whose requests go to a process of Claude Code that `start` starts ([`Program.here`],
--- [`Program.at`]). It is for one conversation at a time. Close it to end the process.
function ClaudeCode.provider(start: Program.Start): Provider
  local live: Live? = nil
  local asked: Asked? = nil
  local function drop()
    local was = live
    live = nil
    if was ~= nil then local _, _ = was.program:close() end
  end

  --- Reads until the message begins, or returns why it did not.
  local function first(message: Message): (string | true) | (nil, Failure)
    local text, why = message:read()
    if text == nil then return nil, why end
    if text == false then
      return nil, Failure.new("Claude Code gave no message")
    end
    message.ready = text
    return true
  end
  local function message_of(on: Live): Message
    return { live = on, ready = "", begun = false, before = 0, blocks = 0, calls = {}, stopped = false, waits = false, last = nil, mark = nil, done = false, died = false, drop = drop, skip = nil }
  end

  local function send_to_it(_: string, _: Http.OpenOptions): (Provider.Reply) | (nil, Failure)
    local now = assert(asked)
    local terms = assert(Json.encode({ now.model, now.effort, now.system, now.tools }))
    local why = Failure.new("Claude Code gave no message")
    for attempt = 1, 3 do
      local on = live
      local trouble: Failure? = nil
      -- Only a process that is gone is worth another try: Claude Code tries again by itself where the API failed.
      local died = true
      if attempt == 1 then
        if on == nil or on.terms ~= terms or not same(on.mark, now.mark) then continue end
        local gone, ungone = go_on(on, now.after)
        if gone == nil then trouble = ungone end
      else
        drop()
        local mark = now.mark
        if attempt == 2 and mark == nil then continue end
        on, trouble = begin(start, now, terms, if attempt == 2 then now.after else now.whole() end, if attempt == 2 then mark else nil end)
        if on == nil then return nil, trouble end
        live = on
      end
      if trouble == nil then
        local message = message_of(assert(on))
        local begun, unbegun = first(message)
        if begun ~= nil then return { status = 200, headers = {}, body = message } end
        trouble, died = unbegun, message.died
      end
      why = trouble
      drop()
      local said = tostring(why)
      local lost = said:find("No conversation found", 1, true) ~= nil or said:find("No message found", 1, true) ~= nil
      if why.kind == "cancelled" or not (if attempt == 2 then lost else died end) then
        break
      end
    end
    return nil, why
  end

  return {
    name = "claude",
    base_url = "",
    path = function(_: string): string return "" end,
    betas = "",
    warms = false,
    diagnoses = false,
    refuses_thinking = nil,
    reports_cost = false,
    takes_audio = false,
    context = function(_: string): Provider.Context? return {} end,
    -- Claude Code sums up a long conversation itself.
    compact_at = math.maxinteger,
    summary = function(input: Provider.Input): Object return { model = input.model } end,
    headers = function(_: {string: string}, _: boolean): {string: string} return {} end,
    body = function(input: Provider.Input): Object
      local now = asked_of(input)
      asked = now
      return { model = now.model, output_config = { effort = now.effort }, system = now.system, tools = now.tools,
        messages = Json.array(now.after), max_tokens = input.max_tokens }
    end,
    message = Streamed.message,
    explain = function(_: integer, said: string): string return said end,
    send = send_to_it,
    close = drop,
  }
end

--- Returns what starts Claude Code: on the machine at the socket `computer` ([`cosmic.machine`]), or else on this
--- computer. Returns nil and why if it cannot start here. `env` reads an environment variable.
function ClaudeCode.find(env: function(string): string?): (Program.Start) | (nil, Failure)
  local computer = Machine.sockets()["computer"]
  if computer ~= nil then return Program.at(computer) end
  if env("COSMIC_AGENT_HELD") == "1" then
    return nil, Failure.new("Claude Code cannot run in the sandbox of this session: name its model, as in --model claude/opus, and the session starts without that sandbox")
  end
  if Proc.find("claude") == nil then
    return nil, Failure.new("Claude Code is not here: there is no claude in the PATH")
  end
  return Program.here
end

--- Signs a request: Claude Code signs in by itself.
function ClaudeCode.sign(): {string: string}
  return {}
end

return ClaudeCode
