--- [`cosmic.agent.claude_service`] with a stand-in for the process.

local AgentService = require("cosmic.agent.service")
local ClaudeService = require("cosmic.agent.claude_service")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- The lines that Claude Code 2.1.358 writes for a text with a call that it asks about, cut to what counts.
local BEFORE <const> = [[
{"type":"system","subtype":"init","session_id":"s1"}
{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"I look."}},"parent_tool_use_id":null}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"not mine"}},"parent_tool_use_id":"t0"}
{"type":"assistant","message":{"content":[{"type":"text","text":"I look."}]},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}}]},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"t1"}}
]]
--- The question alone.
local QUESTION <const> = BEFORE:match("([^\n]*control_request[^\n]*\n)")!
local AFTER <const> = [[
{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t1","type":"tool_result","content":[{"type":"text","text":"a b"}],"is_error":false}]},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Two files."}},"parent_tool_use_id":null}
{"type":"result","is_error":false,"result":"Two files.","session_id":"s1","modelUsage":{"claude-x":{"inputTokens":4,"outputTokens":121,"cacheReadInputTokens":35085,"cacheCreationInputTokens":8069,"costUSD":0.002,"contextWindow":1000000}}}
]]

--- Gives its lines in turn. After the question it waits for the answer.
local class Fake is Program.Running
  words: {string}
  wrote: mut {string}
  mut out: string
  mut closed: boolean
  mut writing: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    while self.out == "" do
      if #self.wrote == 0 then return false end
      local slept, why = Clock.sleep(Clock.ms(1))
      if slept == nil then return nil, why end
    end
    local out = self.out
    self.out = ""
    return out
  end

  function write(self, bytes: string): (true) | (nil, Failure)
    -- As the pipe of a process that reads late.
    assert(not self.writing, "stdin is already being written")
    self.writing = true
    assert(Clock.sleep(Clock.ms(20)))
    self.writing = false
    self.wrote[#self.wrote + 1] = bytes
    local line = assert(Json.decode_object(bytes))
    if self.wrote[1]!:find("two calls", 1, true) ~= nil then
      if #self.wrote == 1 then self.out = QUESTION .. QUESTION:gsub("r1", "r2"):gsub("t1", "t2") end
      if #self.wrote == 3 then self.out = AFTER end
    elseif bytes:find("garbled", 1, true) ~= nil then
      self.out = '{"type":"result","result":"cut \\ud83d"}\n'
    elseif line["type"] == "control_response" then
      self.out = self.out .. AFTER
    elseif bytes:find("broken", 1, true) ~= nil then
      self.out = '{"type":"result","is_error":true,"errors":["No conversation found"]}\n'
    elseif bytes:find("/context", 1, true) ~= nil then
      self.out = '{"type":"result","is_error":false,"result":"3 tokens","session_id":"s1","modelUsage":{"claude-x":{"inputTokens":6,"outputTokens":125,"cacheReadInputTokens":35085,"cacheCreationInputTokens":8069,"costUSD":0.0025,"contextWindow":1000000}}}\n'
    else
      self.out = BEFORE
    end
    return true
  end

  function last_words(self): string return "" end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- Runs `body` with a conversation at the path that it is given, and the processes that it starts.
local function served(tmp: string, body: function(string, {Fake}))
  Poll.run(function()
    local fakes: mut {Fake} = {}
    local made = assert(AgentService.new(ClaudeService.agent(function(words: {string}): (Program.Running) | (nil, Failure)
      local fake: Fake = { words = words, wrote = {}, out = "", closed = false, writing = false, skip = nil }
      fakes[#fakes + 1] = fake
      return fake
    end), tmp .. "/kept.db"))
    local files <close> = assert(Directory.serve(tmp .. "/n", made.at))
    local approvals <close> = assert(Directory.serve(tmp .. "/allow", made.approvals))
    local id = assert(Fs.read(tmp .. "/n/new/ctl")):match("^id (%w+)")!
    body(tmp .. "/n/" .. id, fakes)
    made.close()
    files:close()
    approvals:close()
  end)
end

--- Allows the call `call` of `talk`, once it waits.
local function allow(tmp: string, talk: string, call: string)
  while Fs.append(tmp .. "/allow/" .. talk:match("[^/]+$")!, "allow " .. call .. "\n") == nil do
    assert(Clock.sleep(Clock.ms(1)))
  end
end

local function has(fake: Fake, word: string): boolean
  for _, one in ipairs(fake.words) do
    if one == word then return true end
  end
  return false
end

local function test_a_text_a_call_and_a_question(tmp: string)
  served(tmp, function(talk: string, fakes: {Fake})
    assert(Fs.append(talk .. "/cons", "look"))
    allow(tmp, talk, "t1")
    local answer = assert(Fs.read(talk .. "/cons"))
    assert(answer == "I look.\n\nTwo files.", answer)
    local first = fakes[1]!
    assert(first.closed)
    local file <close> = assert(Fs.open_read(talk .. "/log"))
    local log = file:read(10000)
    if not (log is string) then error("no log") end
    assert(log:find('"kind":"usage","model":"claude-x","input":4,"output":121,"cache_read":35085,"cache_write":8069,"cost_usd":0.002,"context":1000000}', 1, true) ~= nil, log)
    assert(first.wrote[1]!:find('"text":"look"', 1, true) ~= nil)
    assert(first.wrote[2]!:find('"behavior":"allow"', 1, true) ~= nil and first.wrote[2]!:find('"command":"ls"', 1, true) ~= nil)
    assert(has(first, "--permission-prompt-tool=stdio") and not has(first, "--tools="))
    -- The next text continues the conversation, with the settings of now.
    assert(Fs.append(talk .. "/ctl", "tools none\nmodel opus\neffort low\ndir /tmp\n"))
    assert(Fs.append(talk .. "/cons", "/context"))
    assert(Fs.read(talk .. "/cons") == "3 tokens")
    -- Claude Code counts from the start of the conversation. The log has what this answer used.
    local again <close> = assert(Fs.open_read(talk .. "/log"))
    local both = again:read(10000)
    if not (both is string) then error("no log") end
    assert(both:find('"model":"claude-x","input":2,"output":4,"cache_read":0,"cache_write":0,"cost_usd":0.0005,', 1, true) ~= nil, both)
    for _, word in ipairs({ "--resume=s1", "--tools=", "--model=opus", "--effort=low", "/tmp" }) do
      assert(has(fakes[2]!, word), word)
    end
  end)
end

local function test_an_error_and_a_stop(tmp: string)
  served(tmp, function(talk: string, fakes: {Fake})
    assert(Fs.append(talk .. "/cons", "broken"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("No conversation found", 1, true) ~= nil, tostring(why))
    assert(Fs.append(talk .. "/cons", "look"))
    while #fakes < 2 or fakes[2]!.out ~= "" or #fakes[2]!.wrote == 0 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    local cut, stopped = Fs.read(talk .. "/cons")
    assert(cut == nil and tostring(stopped):find("stopped", 1, true) ~= nil)
    assert(fakes[2]!.closed)
  end)
end

local function test_two_answers_at_once_are_written_in_turn(tmp: string)
  served(tmp, function(talk: string, fakes: {Fake})
    assert(Fs.append(talk .. "/cons", "two calls"))
    allow(tmp, talk, "t2")
    allow(tmp, talk, "t1")
    assert(Fs.read(talk .. "/cons") == "Two files.")
    assert(#fakes[1]!.wrote == 3)
  end)
end

local function test_a_line_that_cannot_be_read_fails_the_answer(tmp: string)
  served(tmp, function(talk: string, _: {Fake})
    assert(Fs.append(talk .. "/cons", "garbled"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("a line of Claude Code", 1, true) ~= nil, tostring(why))
  end)
end
