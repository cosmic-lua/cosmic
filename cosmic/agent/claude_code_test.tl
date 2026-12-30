--- [`cosmic.agent.claude_code`] with a stand-in for the process.

local Agent = require("cosmic.agent")
local ClaudeCode = require("cosmic.agent.claude_code")
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Program = require("cosmic.agent.program")
local Tools = require("cosmic.agent.tools")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")

local type Object = {string: Json.Value}
local NONE <const>: Object = {}

local function object(v?: Json.Value): Object
  return Json.object_of(v) or {}
end

--- What all processes of a test saw.
local record Seen
  --- The words that started each one.
  starts: mut {{string}}
  --- The content of each line of the user.
  said: mut {string}
  --- The results of the calls, as MCP has them.
  results: mut {string}
  mut closed: integer
  --- Whether the process ends at the next words, with a line that says why.
  mut dies: boolean
end

--- A process that calls the tool `add` twice, one call after the other, for words that contain "add", and says "done"
--- for others. It ends at once if it is to continue a conversation named "lost".
local class Fake is Program.Running
  seen: Seen
  mut out: string
  mut count: integer
  --- The numbers that the calls still to come add.
  mut left: {integer}
  mut over: boolean
  --- Why it takes no words, or nil if it does.
  refuses?: string

  function put(self, line: Object)
    self.out = self.out .. assert(Json.encode(line)) .. "\n"
  end

  function event(self, event: Object)
    self:put({ type = "stream_event", event = event, parent_tool_use_id = Json.null })
  end

  --- Says a message with one block for each of `blocks`.
  function message(self, blocks: {Object}, stop: string)
    local calls = math.max(#self.left, 1)
    self:event({ type = "message_start", message = { role = "assistant", model = "claude-x", content = Json.array({}), usage = { input_tokens = 3 } } })
    for i, block in ipairs(blocks) do
      local text = block["text"]
      self:event({ type = "content_block_start", index = i - 1, content_block = if text ~= nil then { type = "text", text = "" } else { type = "tool_use", id = block["id"]!, name = block["name"]!, input = NONE } end })
      self:event({ type = "content_block_delta", index = i - 1, delta = if text ~= nil then { type = "text_delta", text = text }
        else { type = "input_json_delta", partial_json = Json.string_of(block["input"]) or assert(Json.encode(block["input"]!)) } end })
      self.count = self.count + 1
      self:put({ type = "assistant", session_id = "s1", uuid = "u" .. tostring(#self.seen.starts) .. "-" .. tostring(self.count), message = { content = Json.array({ block }) } })
      self:event({ type = "content_block_stop", index = i - 1 })
      -- It asks for the first result before the message goes on.
      if text == nil and #self.left == calls then self:call() end
    end
    self:event({ type = "message_delta", delta = { stop_reason = stop }, usage = { output_tokens = 5 } })
    self:event({ type = "message_stop" })
  end

  function call(self)
    local n = self.left[1]!
    self.left = table.move(self.left, 2, #self.left, 1, {})
    self:put({ type = "control_request", request_id = "c" .. tostring(n), request = { subtype = "mcp_message", server_name = "machine",
      message = { jsonrpc = "2.0", id = n, method = "tools/call", params = { name = "add", arguments = { n = n }, _meta = { ["claudecode/toolUseId"] = "t" .. tostring(n) } } } } })
  end

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if self.out == "" and self.over then return false end
    assert(self.out ~= "", "the process waits, and so does its reader")
    local out = self.out
    self.out = ""
    return out
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    local refuses = self.refuses
    if refuses ~= nil then return nil, Failure.new(refuses) end
    local line = assert(Json.decode_object(bytes))
    if line["type"] == "user" and self.seen.dies then
      self.seen.dies = false
      self.out, self.over = "\nkilled by the computer\n", true
    elseif line["type"] == "user" then
      local said = assert(Json.encode(object(line["message"])["content"]!))
      self.seen.said[#self.seen.said + 1] = said
      if said:find("add", 1, true) ~= nil then
        self.left = { 1, 2 }
        self:message({ { type = "text", text = "I add." }, { type = "tool_use", id = "t1", name = "mcp__machine__add", input = { n = 1 } },
          { type = "tool_use", id = "t2", name = "mcp__machine__add", input = { n = 2 } } }, "tool_use")
      elseif said:find("long", 1, true) ~= nil then
        self:message({ { type = "text", text = "One," } }, "max_tokens")
        self:message({ { type = "text", text = "two." } }, "end_turn")
        self:put({ type = "result", is_error = false })
      elseif said:find("dropped", 1, true) ~= nil then
        -- The API's connection ended in the input of a call. Claude Code goes on by itself.
        self:event({ type = "message_start", message = { role = "assistant" } })
        self:event({ type = "content_block_start", index = 0, content_block = { type = "tool_use", id = "t8", name = "mcp__machine__add", input = NONE } })
        self:event({ type = "content_block_delta", index = 0, delta = { type = "input_json_delta", partial_json = '{"n":' } })
        self:event({ type = "message_stop" })
        self:message({ { type = "text", text = "again" } }, "end_turn")
        self:put({ type = "result", is_error = false })
      elseif said:find("cut", 1, true) ~= nil then
        self.left = { 9 }
        self:message({ { type = "tool_use", id = "t9", name = "mcp__machine__add", input = { n = 9 } },
          { type = "tool_use", id = "t10", name = "mcp__machine__add", input = '{"n":' } }, "max_tokens")
      elseif said:find("empty", 1, true) ~= nil then
        self:message({}, "end_turn")
        self:put({ type = "result", is_error = false })
      elseif said:find("fail", 1, true) ~= nil then
        self:event({ type = "message_start", message = { role = "assistant" } })
        self:put({ type = "result", is_error = true, result = "Overloaded" })
      else
        self:message({ { type = "text", text = "done" } }, "end_turn")
        self:put({ type = "result", is_error = false })
      end
    elseif line["type"] == "control_response" then
      local result = object(object(object(object(line["response"])["response"])["mcp_response"])["result"])
      local text = assert(Json.encode(result["content"]!))
      self.seen.results[#self.seen.results + 1] = text
      if #self.left > 0 then
        self:call()
      else
        self:message({ { type = "text", text = "3" } }, "end_turn")
        self:put({ type = "result", is_error = false })
      end
    end
    return true
  end

  function last_words(self): string
    return "gone"
  end

  function close(self): (true) | (nil, Failure)
    if not self.over then self.seen.closed = self.seen.closed + 1 end
    self.over = true
    return true
  end
end

local function seen(): Seen
  return { starts = {}, said = {}, results = {}, closed = 0, dies = false }
end

local function agent(of: Seen, messages?: {Json.Value}): Agent.Session
  local function start(words: {string}): (Program.Running) | (nil, Failure)
    of.starts[#of.starts + 1] = words
    local command = table.concat(words, " ")
    local lost = command:find("--resume=lost", 1, true) ~= nil
    local fake: Fake = { seen = of, out = if lost then "No conversation found with session ID: lost\n" else "" end, count = 0, left = {}, over = false,
      refuses = if command:find("--resume=lost-early", 1, true) ~= nil then "No conversation found with session ID: lost-early" else nil end, skip = nil }
    return fake
  end
  local add: Tools.Tool = { name = "add", description = "adds", schema = { type = "object" }, snippet = "", guidelines = {},
    run = function(input: Tools.Object): Tools.Result
      return { text = "got " .. tostring(input["n"]), is_error = false }
    end }
  return Agent.new({ provider = ClaudeCode.provider(start), sign = ClaudeCode.sign, model = "claude/opus", system = "S", where = "", cwd = "/", tools = { add },
    messages = messages })
end

--- One process answers two turns, and the calls of the first. A new agent with the same conversation continues it after
--- the last message, with only the words that are new.
local function test_a_conversation_and_its_continuation()
  local first = seen()
  local s = agent(first)
  assert(s:prompt("please add"))
  assert(s:prompt("thanks"))
  assert(#first.starts == 1, tostring(#first.starts))
  assert(table.concat(first.starts[1]!, " "):find("--model=opus --effort=", 1, true) ~= nil)
  assert(table.concat(first.results, " ") == '[{"text":"got 1","type":"text"}] [{"text":"got 2","type":"text"}]', table.concat(first.results, " "))
  assert(#s.messages == 6, tostring(#s.messages))
  local called = object(Json.array_of(object(s.messages[2])["content"])![2])
  assert(called["name"] == "add" and called["id"] == "t1")
  s:close()
  assert(first.closed == 1)

  local second = seen()
  local again = agent(second, s.messages)
  assert(again:prompt("and now"))
  assert(table.concat(second.starts[1]!, " "):find("--resume=s1 --resume-session-at=u1-5", 1, true) ~= nil, table.concat(second.starts[1]!, " "))
  assert(second.said[1] == '[{"text":"and now","type":"text"}]', second.said[1])
end

--- Where the conversation went on with another model, its words go to Claude Code as text, after what Claude Code has.
--- Where Claude Code has none of it, all of it goes as text.
local function test_what_claude_code_did_not_see_goes_as_text()
  local mark: Json.Value = { claude_code = { session = "s1", at = "u7" } }
  local others: {Json.Value} = { { role = "user", content = "hello" },
    { role = "assistant", content = Json.array({ { type = "text", text = "mine" } }), reasoning_details = mark },
    { role = "user", content = "and" }, { role = "assistant", content = Json.array({ { type = "text", text = "not mine" } }) } }
  local it = seen()
  local s = agent(it, others)
  assert(s:prompt("next"))
  assert(it.said[1] == '[{"text":"and","type":"text"},{"text":"<conversation_until_now>\\nassistant: not mine\\n</conversation_until_now>","type":"text"},' ..
      '{"text":"next","type":"text"}]', it.said[1])

  local lost: {Json.Value} = { { role = "user", content = "hello" },
    { role = "assistant", content = Json.array({ { type = "text", text = "mine" } }), reasoning_details = { claude_code = { session = "lost", at = "u7" } } } }
  local other = seen()
  local t = agent(other, lost)
  assert(t:prompt("next"))
  assert(#other.starts == 2 and table.concat(other.starts[2]!, " "):find("--resume", 1, true) == nil)
  local said = other.said[#other.said]!
  assert(said == '[{"text":"hello","type":"text"},{"text":"<conversation_until_now>\\nassistant: mine\\n</conversation_until_now>","type":"text"},{"text":"next","type":"text"}]', said)
end

--- Claude Code goes on by itself after a message that was cut off: the agent gets one message. A failure is said once.
local function test_a_long_message_is_one_and_a_failure_is_told()
  local it = seen()
  local s = agent(it)
  assert(s:prompt("long"))
  assert(Json.encode(object(s.messages[2])["content"]!) == '[{"text":"One,","type":"text"},{"text":"two.","type":"text"}]')
  local ok, why = s:prompt("fail")
  assert(ok == nil and tostring(why):find("Overloaded", 1, true) ~= nil, tostring(why))
end

--- A call that Claude Code answered itself is not the agent's: here its input never ended. A complete call
--- in a message that was cut off is the agent's.
local function test_calls_of_messages_that_were_cut_off()
  local it = seen()
  local s = agent(it)
  assert(s:prompt("dropped"))
  assert(Json.encode(object(s.messages[2])["content"]!) == '[{"text":"again","type":"text"}]')
  assert(#s.messages == 2 and #it.results == 0)
  assert(s:prompt("cut"))
  assert(#s.messages == 6 and it.results[1] == '[{"text":"got 9","type":"text"}]', tostring(#s.messages))
end

--- After a failure or an empty reply, each message still reaches Claude Code once: a process that heard one goes, and the
--- next continues before it.
local function test_words_are_said_once()
  local it = seen()
  local s = agent(it)
  assert(s:prompt("hello"))
  assert(s:prompt("empty"))
  assert(s:prompt("next"))
  assert(#it.starts == 2 and table.concat(it.starts[2]!, " "):find("--resume-session-at=u1-1", 1, true) ~= nil, tostring(#it.starts))
  assert(#it.said == 3)

  -- Claude Code asked the API again itself, so the agent does not.
  local other = seen()
  local t = agent(other)
  assert(t:prompt("hello"))
  assert(t:prompt("fail") == nil)
  assert(#other.starts == 1 and #other.said == 2, tostring(#other.starts))
end

--- Words that begin like a command of Claude Code go to the model.
local function test_a_slash_is_no_command()
  local it = seen()
  local s = agent(it)
  assert(s:prompt("/compact"))
  assert(it.said[1] == '[{"text":" /compact","type":"text"}]', it.said[1])
end

--- Claude Code can end before it has read the words, because it has no such conversation. It then gets the whole one.
local function test_a_lost_conversation_that_takes_no_words()
  local it = seen()
  local t = agent(it, { { role = "user", content = "hello" },
    { role = "assistant", content = Json.array({ { type = "text", text = "mine" } }), reasoning_details = { claude_code = { session = "lost-early", at = "u7" } } } })
  assert(t:prompt("go"))
  assert(#it.starts == 2 and #it.said == 1 and it.said[1]!:find("conversation_until_now", 1, true) ~= nil, it.said[1])
end

--- A process that ended between two turns with words that say why is replaced by one that continues the conversation.
local function test_a_process_that_died_between_turns()
  local it = seen()
  local s = agent(it)
  assert(s:prompt("hello"))
  it.dies = true
  assert(s:prompt("again"))
  assert(#it.starts == 2 and table.concat(it.starts[2]!, " "):find("--resume=s1", 1, true) ~= nil, tostring(#it.starts))
end

--- The path of the variable comes first, then the socket `claude` of the machine, and only then its socket `computer`.
local function test_the_socket_of_its_own()
  local folder = assert(Fs.mkdtemp("sockets-"))
  assert(Fs.write(folder .. "/claude.sock", ""))
  assert(Fs.write(folder .. "/computer.sock", ""))
  local function env(value?: string): function(string): string?
    return function(name: string): string?
      return if name == "COSMIC_CLAUDE_SOCKET" then value else nil end
    end
  end
  assert(ClaudeCode.socket(env("/a/b.sock")) == "/a/b.sock")
  assert(ClaudeCode.socket(env("")) == nil and ClaudeCode.socket(env()) == nil)
  assert(Env.with("COSMIC_SOCKETS", folder, function()
    assert(ClaudeCode.socket(env("/a/b.sock")) == "/a/b.sock")
    assert(ClaudeCode.socket(env("")) == folder .. "/claude.sock")
    -- Nothing listens there, and the failure names the path.
    local none, why = assert(ClaudeCode.find(env()))({ "claude" })
    assert(none == nil and tostring(why):find("claude.sock", 1, true) ~= nil, tostring(why))
    assert(Fs.remove(folder .. "/claude.sock"))
    local neither, for_it = assert(ClaudeCode.find(env()))({ "claude" })
    assert(neither == nil and tostring(for_it):find("computer.sock", 1, true) ~= nil, tostring(for_it))
  end))
end
