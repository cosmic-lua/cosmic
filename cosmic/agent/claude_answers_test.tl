--- [`cosmic.agent.claude_answers`] with a stand-in for the process.

local ClaudeAnswers = require("cosmic.agent.claude_answers")
local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Files = require("cosmic.agent.srv")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Sessions = require("cosmic.agent.sessions")
local Test = require("cosmic.test")
local type Tools = require("cosmic.agent.tools")
local Volume = require("cosmic.volume")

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
--- What Claude Code asks an MCP server of its Agent SDK, with a call.
local MCP <const> = [[
{"type":"control_request","request_id":"r2","request":{"subtype":"mcp_message","server_name":"machine","message":{"jsonrpc":"2.0","method":"notifications/initialized"}}}
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"mcp__machine__run","input":{"code":"x"}}]},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"control_request","request_id":"r3","request":{"subtype":"mcp_message","server_name":"machine","message":{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"run","arguments":{"xs":[1,null,2]}}}}}
]]
local AFTER <const> = [[
{"type":"user","message":{"role":"user","content":[{"tool_use_id":"t1","type":"tool_result","content":[{"type":"text","text":"a b"}],"is_error":false}]},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"stream_event","event":{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}},"parent_tool_use_id":null}
{"type":"stream_event","event":{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Two files."}},"parent_tool_use_id":null}
{"type":"assistant","message":{"model":"claude-x","content":[],"usage":{"input_tokens":2,"cache_read_input_tokens":21000,"cache_creation_input_tokens":300,"output_tokens":1}},"parent_tool_use_id":null,"session_id":"s1"}
{"type":"assistant","message":{"model":"claude-y","content":[],"usage":{"input_tokens":9000,"output_tokens":9}},"parent_tool_use_id":"t9","session_id":"s1"}
{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":98}},"parent_tool_use_id":null}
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
    elseif self.wrote[1]!:find('"initialize"', 1, true) ~= nil then
      if bytes:find('"type":"user"', 1, true) ~= nil then self.out = MCP end
      if bytes:find('"r3"', 1, true) ~= nil then self.out = AFTER end
    elseif bytes:find("a picture", 1, true) ~= nil then
      self.out = AFTER:gsub('{"type":"text","text":"a b"}', '%0,{"type":"image","source":{"type":"base64","media_type":"image/png","data":"UE5H"}}')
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

--- The input of each call that the tool of this machine got, as JSON.
local type Calls = mut {string}

--- Runs `body` with a conversation at the path that it is given, and the processes that it starts.
local function served(tmp: string, body: function(string, {Fake}), calls?: Calls, cwd?: string)
  local fakes: mut {Fake} = {}
  local claude = ClaudeAnswers.runner(function(words: {string}): (Program.Running) | (nil, Failure)
    local fake: Fake = { words = words, wrote = {}, out = "", closed = false, writing = false, skip = nil }
    fakes[#fakes + 1] = fake
    return fake
  end)
  local run: Tools.Tool = { name = "run", snippet = "", guidelines = {}, description = "", schema = { type = "object" },
    run = function(input: Tools.Object, _: Tools.Context): Tools.Result
      local got = assert(Json.encode(input))
      if calls ~= nil then calls[#calls + 1] = got end
      return { text = "ran", is_error = false }
    end }
  Poll.run(function()
    local agents <close> = assert(Files.open({ db = assert(Sessions.open(tmp .. "/agents.db")), cwd = cwd or "/", tools = { run }, runners = { claude = claude } }))
    local files <close> = assert(Directory.serve(tmp .. "/n", agents.at))
    local id = assert(Fs.read(tmp .. "/n/clone")):match("^(%w+)")!
    assert(Fs.append(tmp .. "/n/" .. id .. "/ctl", "model claude\n"))
    body(tmp .. "/n/" .. id, fakes)
    assert(not files.closed)
  end)
end

--- Allows the call `call` of `talk`, once it waits.
local function allow(tmp: string, talk: string, call: string)
  while Fs.append(tmp .. "/n/confirm", "allow " .. talk:match("[^/]+$")! .. " " .. call .. "\n") == nil do
    assert(Clock.sleep(Clock.ms(1)))
  end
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
    assert(log:find('"kind":"usage","model":"claude-x","input":4,"output":121,"cache_read":35085,"cache_write":8069,"cost_usd":0.002,"context":1000000,"held":21400}', 1, true) ~= nil, log)
    assert(first.wrote[1]!:find('"text":"look"', 1, true) ~= nil)
    assert(first.wrote[2]!:find('"behavior":"allow"', 1, true) ~= nil and first.wrote[2]!:find('"command":"ls"', 1, true) ~= nil)
    assert(Array.contains(first.words, "--permission-prompt-tool=stdio") and not Array.contains(first.words, "--tools="))
    -- The next text continues the conversation, with the settings of now.
    assert(Fs.append(talk .. "/ctl", "tools none\nmodel claude/opus\neffort low\ndir /tmp\n"))
    assert(Fs.append(talk .. "/cons", "/context"))
    assert(Fs.read(talk .. "/cons") == "3 tokens")
    -- Claude Code counts from the start of the conversation. The log has what this answer used.
    local again <close> = assert(Fs.open_read(talk .. "/log"))
    local both = again:read(10000)
    if not (both is string) then error("no log") end
    assert(both:find('"model":"claude-x","input":2,"output":4,"cache_read":0,"cache_write":0,"cost_usd":0.0005,', 1, true) ~= nil, both)
    for _, word in ipairs({ "--resume=s1", "--tools=", "--model=opus", "--effort=low", "/tmp" }) do
      assert(Array.contains(fakes[2]!.words, word), word)
    end
  end)
end

--- Without a setting `dir`, Claude Code starts in the `cwd` of the conversations. It cannot start on the disk of a machine.
local function test_the_folder(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount("/disk"))
  for cwd, folder in pairs({ [tmp] = tmp, ["/disk"] = "" }) do
    local at = tmp .. "/" .. (if folder == "" then "disk" else "own" end)
    assert(Fs.mkdirs(at))
    served(at, function(talk: string, fakes: {Fake})
      assert(Fs.append(talk .. "/cons", "/context"))
      assert(Fs.read(talk .. "/cons") == "3 tokens")
      assert(fakes[1]!.words[5] == folder, fakes[1]!.words[5])
      assert(Fs.append(talk .. "/ctl", "dir /tmp\n"))
      assert(Fs.append(talk .. "/cons", "/context"))
      assert(Fs.read(talk .. "/cons") == "3 tokens")
      assert(fakes[2]!.words[5] == "/tmp", fakes[2]!.words[5])
    end, nil, cwd)
  end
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

local function test_the_tools_of_a_machine(tmp: string)
  local calls: Calls = {}
  served(tmp, function(talk: string, fakes: {Fake})
    assert(Fs.append(talk .. "/ctl", "tools machine\n"))
    assert(Fs.append(talk .. "/cons", "look"))
    local answer = assert(Fs.read(talk .. "/cons"))
    assert(answer == "Two files.", answer)
    assert(table.concat(calls) == '{"xs":[1,null,2]}', table.concat(calls))
    local wrote = table.concat(fakes[1]!.wrote)
    assert(wrote:find('"mcp_response":{"id":7,"jsonrpc":"2.0","result":{"content":[{"text":"ran","type":"text"}]', 1, true) ~= nil, wrote)
    assert(Array.contains(fakes[1]!.words, "--tools=") and Array.contains(fakes[1]!.words, "--allowedTools=mcp__machine__*"))
    assert(assert(Fs.read(talk .. "/log")):find('"kind":"call","id":"t1","name":"run"', 1, true) ~= nil)
  end, calls)
end

local function test_images_go_both_ways(tmp: string)
  served(tmp, function(talk: string, fakes: {Fake})
    local shot = assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))
    assert(Fs.write(talk .. "/files/my shot.png", shot))
    assert(Fs.append(talk .. "/cons", "a picture ![x](files/my%20shot.png) here, and ![none](files/none.png)"))
    assert(Fs.read(talk .. "/cons") == "Two files.")
    local line = assert(Json.decode_object(fakes[1]!.wrote[1]!))
    local content = assert(Json.encode(assert(Json.object_of(line["message"]))["content"]!))
    assert(content == '[{"text":"a picture ![x](files/my%20shot.png)","type":"text"},{"source":{"data":"' .. Codec.base64(shot) ..
        '","media_type":"image/png","type":"base64"},"type":"image"},{"text":" here, and ![none](files/none.png)","type":"text"}]', content)
    -- The image of the tool is a file, and the log links it.
    local name = assert(Fs.read(talk .. "/log")):match('"text":"a b\\n!%[%]%(files/(%w+%.png)%)"')!
    assert(Fs.read(talk .. "/files/" .. name) == "PNG")
    assert(Fs.write(talk .. "/files/no.png", "text"))
    assert(Fs.append(talk .. "/cons", "![](files/no.png)"))
    local none, why = Fs.read(talk .. "/cons")
    assert(none == nil and tostring(why):find("files/no.png", 1, true) ~= nil and #fakes == 1, tostring(why))
  end)
end
