--- [`cosmic.agent.antigravity`] with a stand-in for its programs.

local Agent = require("cosmic.agent")
local Antigravity = require("cosmic.agent.antigravity")
local Channel = require("cosmic.channel")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Retold = require("cosmic.agent.retold")
local Tools = require("cosmic.agent.tools")

local type Object = {string: Json.Value}
local object = Retold.object
local NONE <const>: Object = {}
--- The name of the agent whose system prompt is "S".
local AGENT <const> = "cosmic-" .. Hash.hex_sha256("S"):sub(1, 16)

--- What all processes of a test saw.
local record Seen
  --- The number of processes.
  mut starts: integer
  --- What the agent's file says, the models, and the methods that asked for a conversation.
  mut told: string
  models: mut {string}
  opened: mut {string}
  --- The prompts and the results of calls.
  said: mut {string}
  results: mut {string}
  mut closed: integer
  --- How often a folder with pipes was removed.
  mut cleaned: integer
  --- The prompts and the calls in the conversation "s1".
  mut prompts: integer
  mut calls: integer
  mut texts: integer
  --- How its last call ended.
  mut status: string
end

--- The state of one process.
local record Its
  seen: Seen
  --- What it says as itself, and as the client of the server of the tools.
  acp: Channel.Queue<string>
  mcp: Channel.Queue<string>
  --- The id of the prompt that it answers, and the numbers that calls to come add.
  mut prompt: Json.Value
  mut left: {integer}
  --- The text that it says now.
  mut said: string
end

local function put(to: Channel.Queue<string>, line: Object)
  local out = Retold.copy(line)
  out["jsonrpc"] = "2.0"
  assert(to:send(assert(Json.encode(out)) .. "\n"))
end

local function update(its: Its, what: Object)
  put(its.acp, { method = "session/update", params = { sessionId = "s1", update = what } })
end

local function speak(its: Its, id: string, text: string)
  local seen = its.seen
  if id ~= its.said then seen.texts = seen.texts + 1 end
  its.said = id
  update(its, { sessionUpdate = "agent_message_chunk", messageId = id .. "-" .. tostring(its.seen.prompts), content = { type = "text", text = text } })
end

--- Asks whether the next call can run.
local function ask(its: Its)
  update(its, { sessionUpdate = "usage_update", _meta = { antigravity = { turnUsage = { inputTokens = 3 * (3 - #its.left), outputTokens = 1, cachedReadTokens = 0 } } } })
  local call: Object = { toolCallId = "c" .. tostring(its.left[1]!), name = "mcp_machine_add", status = "pending" }
  its.seen.calls = its.seen.calls + 1
  local shown = Retold.copy(call)
  shown["sessionUpdate"] = "tool_call"
  update(its, shown)
  put(its.acp, { id = "p", method = "session/request_permission", params = { toolCall = call, options = Json.array({ { optionId = "no", kind = "reject_once" }, { optionId = "yes", kind = "allow_once" } }) } })
end

--- Ends the turn. The last piece of the text comes after that.
local function finish(its: Its, text: string)
  speak(its, "m2", text:sub(1, -2))
  put(its.acp, { id = its.prompt, result = { stopReason = "end_turn", usage = { inputTokens = 7, outputTokens = 2, cachedReadTokens = 5 } } })
  speak(its, "m2", text:sub(-1))
end

--- Answers a line of the agent.
local function heard(its: Its, line: Object)
  local seen, method, params = its.seen, line["method"], object(line["params"])
  local id: Json.Value = if line["id"] == nil then 0 else line["id"]! end
  if method == "initialize" then
    put(its.acp, { id = id, result = { protocolVersion = 1 } })
  elseif method == "session/new" or method == "session/load" then
    seen.opened[#seen.opened + 1] = if method == "session/new" then "new" else "load" end
    put(its.mcp, { id = 0, method = "server/discover" })
    put(its.mcp, { id = 1, method = "tools/list" })
    if method == "session/new" then
      seen.prompts, seen.calls, seen.texts = 0, 0, 0
      put(its.acp, { id = id, result = { sessionId = "s1" } })
    elseif params["sessionId"] ~= "s1" then
      put(its.acp, { id = id, error = { code = -32603, message = "Failed to read session" } })
    else
      for _ = 1, seen.prompts do
        update(its, { sessionUpdate = "user_message_chunk", content = { type = "text", text = "x" } })
      end
      for _ = 1, seen.calls do
        update(its, { sessionUpdate = "tool_call", status = seen.status })
      end
      for at = 1, seen.texts do
        update(its, { sessionUpdate = "agent_message_chunk", messageId = "old" .. tostring(at), content = { type = "text", text = "y" } })
      end
      put(its.acp, { id = id, result = NONE })
    end
  elseif method == "session/set_model" then
    local model = Json.string_of(params["modelId"]) or ""
    seen.models[#seen.models + 1] = model
    put(its.acp, { id = id, result = NONE })
  elseif method == "session/prompt" then
    local said = assert(Json.encode(params["prompt"]!))
    seen.said[#seen.said + 1] = said
    seen.prompts = seen.prompts + 1
    its.prompt, its.said = id, ""
    if said:find("please add", 1, true) ~= nil then
      its.left = { 1, 2 }
      speak(its, "m1", "I ")
      speak(its, "m1", "add.")
      ask(its)
    elseif said:find("fail\"", 1, true) ~= nil then
      put(its.acp, { id = id, error = { code = 1, message = "Internal error", data = { details = "Overloaded" } } })
    elseif said:find("die", 1, true) ~= nil then
      its.acp:close()
    else
      -- The end of an earlier answer that is very late.
      if #seen.said > 1 and seen.opened[#seen.opened] == "new" and seen.prompts > 1 then
        update(its, { sessionUpdate = "agent_message_chunk", messageId = "m2-" .. tostring(seen.prompts - 1), content = { type = "text", text = "late" } })
      end
      speak(its, "m1", "One.")
      finish(its, "done")
    end
  elseif method == nil then
    -- The call can run.
    assert(object(object(line["result"])["outcome"])["optionId"] == "yes")
    put(its.mcp, { id = "t" .. tostring(its.left[1]!), method = "tools/call", params = { name = "add", arguments = { n = its.left[1]! } } })
  end
end

--- One of the two programs of a process.
local class Fake is Program.Running
  its: Its
  --- Whether it is the one at the other end of the pipes.
  relay: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    return (if self.relay then self.its.mcp else self.its.acp end):receive()
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    local line = assert(Json.decode_object(bytes))
    if not self.relay then
      heard(self.its, line)
    elseif line["id"] == 0 then
      assert(line["error"] ~= nil)
    elseif line["id"] == 1 then
      local tool = object(Json.array_of(object(line["result"])["tools"])![1])
      assert(tool["name"] == "add" and object(tool["_meta"])["antigravity/alwaysLoad"] == true)
    else
      local its = self.its
      local result = assert(Json.encode(object(line["result"])["content"]!))
      its.seen.results[#its.seen.results + 1] = result
      its.left = table.move(its.left, 2, #its.left, 1, {})
      if #its.left > 0 then ask(its) else finish(its, "3") end
    end
    return true
  end

  function last_words(self): string
    return "gone"
  end

  function close(self): (true) | (nil, Failure)
    if not self.relay then self.its.seen.closed = self.its.seen.closed + 1 end
    return true
  end
end

local function seen(): Seen
  return { starts = 0, told = "", models = {}, opened = {}, said = {}, results = {}, closed = 0, cleaned = 0, prompts = 0, calls = 0, texts = 0, status = "completed" }
end

local function agent(of: Seen, messages?: {Json.Value}, system?: string): Agent.Session
  local its: Its? = nil
  local function start(words: {string}): (Program.Running) | (nil, Failure)
    assert(words[1] == "sh" and words[2] == "-c")
    if words[3]!:find("^rm ") ~= nil then
      of.cleaned = of.cleaned + 1
      return nil, Failure.new("nothing is here")
    end
    if words[5] == "/pipes" then
      local relay: Fake = { its = assert(its), relay = true, skip = nil }
      return relay
    end
    of.starts = of.starts + 1
    for i = 6, #words do
      assert(#words[i]! <= 100000 and utf8.len(words[i]!) ~= nil)
    end
    of.told = table.concat(words, "", 6)
    local now: Its = { seen = of, acp = Channel.new({ capacity = 100 }), mcp = Channel.new({ capacity = 100 }), prompt = 0, left = {}, said = "" }
    its = now
    assert(now.acp:send("/folder\n/pipes\n"))
    local fake: Fake = { its = now, relay = false, skip = nil }
    return fake
  end
  local add: Tools.Tool = { name = "add", description = "adds", schema = { type = "object" }, snippet = "", guidelines = {},
    run = function(input: Tools.Object): Tools.Result
      return { text = "got " .. tostring(input["n"]), is_error = false }
    end }
  return Agent.new({ provider = Antigravity.provider(start), sign = Antigravity.sign, model = "antigravity/neon", effort = "max", system = system or "S", where = "", cwd = "/", tools = { add },
    messages = messages })
end

local function text_of(s: Agent.Session, at: integer): string
  return assert(Json.encode(object(s.messages[at])["content"]!))
end

--- One process answers two turns, and the calls of the first. A new agent with the same conversation continues it, with
--- only the words that are new.
local function test_a_conversation_and_its_continuation()
  Poll.run(function()
    local first = seen()
    local s = agent(first)
    assert(s:prompt("please add"))
    -- The last message has what the earlier ones do not: 1 token of input, 5 of the cache and 1 of output.
    assert(s.read == 7, tostring(s.read))
    assert(s:prompt("/thanks"))
    assert(first.starts == 1 and first.opened[1] == "new" and first.models[1] == "gemini-4-neon-xhigh", first.models[1])
    assert(first.told:find("\nexcludeDefaultComponents: true\n---\nS", 1, true) ~= nil, first.told)
    assert(first.said[2] == '[{"text":" /thanks","type":"text"}]', first.said[2])
    assert(table.concat(first.results, " ") == '[{"text":"got 1","type":"text"}] [{"text":"got 2","type":"text"}]', table.concat(first.results, " "))
    assert(#s.messages == 8, tostring(#s.messages))
    local called = Json.array_of(object(s.messages[2])["content"])!
    assert(object(called[1])["text"] == "I add." and object(called[2])["name"] == "add")
    assert(text_of(s, 6) == '[{"text":"3","type":"text"}]', text_of(s, 6))
    assert(text_of(s, 8) == '[{"text":"One.\\n\\ndone","type":"text"}]', text_of(s, 8))
    s:close()
    assert(first.closed == 1)

    local again = agent(first, s.messages)
    assert(again:prompt("and now"))
    assert(first.starts == 2 and first.opened[2] == "load")
    assert(first.said[3] == '[{"text":"and now","type":"text"}]', first.said[3])
  end)
end

--- Antigravity gets all of the conversation as text where its own one went on, or is lost.
local function test_a_conversation_that_went_on_elsewhere_goes_as_text()
  Poll.run(function()
    local it = seen()
    local s = agent(it)
    assert(s:prompt("hello"))
    it.prompts = 2
    local again = agent(it, s.messages)
    assert(again:prompt("next"))
    assert(it.starts == 3 and it.closed == 1 and it.opened[3] == "new", tostring(it.starts))
    assert(it.said[2] == '[{"text":"hello\\n\\n<conversation_until_now>\\nassistant: One.\\n\\ndone\\n</conversation_until_now>' ..
        '\\n\\nnext","type":"text"}]', it.said[2])

    local lost: {Json.Value} = { { role = "user", content = "hello" },
      { role = "assistant", content = Json.array({ { type = "text", text = "mine" } }), reasoning_details = { antigravity = { session = "gone", agent = AGENT, prompts = 1, calls = 0, texts = 1, open = false } } } }
    local other = seen()
    assert(agent(other, lost):prompt("next"))
    assert(other.starts == 2 and other.said[1]!:find("mine", 1, true) ~= nil, other.said[1])
  end)
end

--- A failure is told, and ends the process: the next words come after the last message that is there.
local function test_a_failure()
  Poll.run(function()
    local it = seen()
    local s = agent(it)
    assert(s:prompt("hello"))
    local ok, why = s:prompt("fail")
    assert(ok == nil and tostring(why):find("Overloaded", 1, true) ~= nil, tostring(why))
    assert(it.closed == 1, tostring(it.closed))
    local dead, lost = s:prompt("die")
    assert(dead == nil and tostring(lost):find("Antigravity ended: gone", 1, true) ~= nil, tostring(lost))
  end)
end

--- A long system prompt goes in several arguments, each of them whole UTF-8.
local function test_a_long_system_prompt()
  Poll.run(function()
    for _, start in ipairs({ "", "x" }) do
      local it, long = seen(), start .. ("é"):rep(120000)
      assert(agent(it, nil, long):prompt("hello"))
      assert(it.told:sub(-#long) == long)
    end
  end)
end

--- Returns a conversation that stopped while a call ran, and then the result of the call, which has an image.
local function cut_off(): {Json.Value}
  local image: Json.Value = { type = "image", source = { type = "base64", media_type = "image/png", data = "AAAA" } }
  return { { role = "user", content = "please add" },
    { role = "assistant", content = Json.array({ { type = "text", text = "I add." }, { type = "tool_use", id = "t", name = "add", input = { n = 1 } } }),
      reasoning_details = { antigravity = { session = "s1", agent = AGENT, prompts = 1, calls = 1, texts = 1, open = true } } },
    { role = "user", content = Json.array({ { type = "tool_result", tool_use_id = "t", content = Json.array({ { type = "text", text = "got 1" }, image }) } }) } }
end

--- A call whose process is gone gets its result in the next words. If Antigravity has the result already, its conversation
--- is another one now.
local function test_a_call_whose_process_is_gone()
  Poll.run(function()
    local it = seen()
    it.prompts, it.calls, it.texts, it.status = 1, 1, 1, "failed"
    assert(agent(it, cut_off()):prompt("next"))
    assert(it.said[1] == '[{"data":"AAAA","mimeType":"image/png","type":"image"},' ..
        '{"text":"This is what the last call gave:\\n\\ngot 1\\n\\nnext","type":"text"}]', it.said[1])
    assert(it.starts == 1 and it.cleaned == 0)

    local answered = seen()
    answered.prompts, answered.calls, answered.texts = 1, 1, 1
    assert(agent(answered, cut_off()):prompt("next"))
    assert(answered.starts == 2 and answered.cleaned == 1 and answered.opened[2] == "new")
  end)
end
