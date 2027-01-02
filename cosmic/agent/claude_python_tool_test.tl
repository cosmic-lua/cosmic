--- The service of Claude Code in Python, doc/guides/claude.py, beside the one of cosmic ([`cosmic.agent.claude_code.srv`]).
--- Each case runs against both, as programs, with a stand-in for Claude Code. Only the service of cosmic has `index`, and lists
--- a conversation before its first change.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Entries = require("cosmic.service.entries")
local Fs = require("cosmic.fs")
local Image = require("cosmic.image")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local ninep_conformance = require("internal.cosmic.ninep_conformance")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Readmes = require("cosmic.agent.readmes")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")

Test.policy{
  profiles = { "cosmic", "system" },
  env = { "PATH" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "doc/guides/claude.py", letters = "r" } },
  loopback = { "127.0.0.1" },
  requires = { "program:python3" },
}

--- Answers by a word in the text. It writes its arguments and what it reads in its home folder.
local CLAUDE <const> = [[
#!/bin/sh
echo $$ >> "$HOME/pids"
{ pwd; printf '%s\n' "$@"; echo; } >> "$HOME/words"
say() { printf '%s\n' "$1"; }
piece() { say '{"type":"stream_event","event":{"type":"content_block_start","content_block":{"type":"text","text":""}},"parent_tool_use_id":null}'
  say '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"'"$1"'"}},"parent_tool_use_id":null}'; }
call() { say '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"'"$1"'","input":{"command":"ls"}}]},"parent_tool_use_id":null,"session_id":"s1"}'; }
after() { say '{"type":"user","message":{"content":[{"tool_use_id":"t1","type":"tool_result","content":[{"type":"text","text":"a b"}'"$1"'],"is_error":false}]},"parent_tool_use_id":null,"session_id":"s1"}'
  piece 'Two files.'
  say '{"type":"assistant","message":{"model":"claude-x","content":[],"usage":{"input_tokens":2,"cache_read_input_tokens":21000,"cache_creation_input_tokens":300,"output_tokens":1}},"parent_tool_use_id":null,"session_id":"s1"}'
  say '{"type":"stream_event","event":{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":98}},"parent_tool_use_id":null}'
  say '{"type":"result","is_error":false,"result":"Two files.","session_id":"s1","modelUsage":{"claude-x":{"inputTokens":4,"outputTokens":121,"cacheReadInputTokens":35085,"cacheCreationInputTokens":8069,"costUSD":0.002,"contextWindow":1000000}}}'; }
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$HOME/said"
  case $line in
    *'"initialize"'*) ;;
    *'"behavior"'*|*mcp_response*'"content"'*) after ;;
    *mcp_response*) ;;
    *garbled*) after ',{"type":"image","source":{"type":"base64","media_type":"image/png","data":"?"}}' ;;
    *picture*) after ',{"type":"image","source":{"type":"base64","media_type":"image/png","data":"UE5H"}}' ;;
    *broken*) say '{"type":"result","is_error":true,"errors":["No conversation found"]}' ;;
    *gone*) echo 'out of words' >&2; exit 1 ;;
    *wait*) piece 'so far' ;;
    *machine*) call mcp__machine__run
      say '{"type":"control_request","request_id":"r2","request":{"subtype":"mcp_message","message":{"jsonrpc":"2.0","method":"notifications/initialized"}}}'
      say '{"type":"control_request","request_id":"r3","request":{"subtype":"mcp_message","message":{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"run"}}}}' ;;
    */context*) say '{"type":"result","is_error":false,"result":"3 tokens","session_id":"s1","modelUsage":{"claude-x":{"inputTokens":6,"outputTokens":125,"cacheReadInputTokens":35085,"cacheCreationInputTokens":8069,"costUSD":0.0025,"contextWindow":1000000}}}' ;;
    *) piece 'I look.'
      say '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"not mine"}},"parent_tool_use_id":"t0"}'
      call Bash
      say '{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"},"tool_use_id":"t1"}}' ;;
  esac
done
# Only a signal ends it.
exec sleep 1000
]]

--- The two services, by name, as the words that start each.
local function words_of(name: string): {string}
  if name == "python" then
    return { assert(Proc.find("python3")), assert(Fs.absolute("doc/guides/claude.py")) }
  end
  return { assert(Proc.executable()), "serve", "claude" }
end

--- Runs `body` with the files of the service `name`, whose home folder is `home`. `killed` ends it by SIGKILL.
local function with(name: string, home: string, body: function(at: string, process: Child.Handle), killed?: boolean)
  assert(Fs.mkdirs(home .. "/bin"))
  assert(Fs.write(home .. "/bin/claude", CLAUDE, 0x1ed))
  local env = Test.environment()
  env["HOME"], env["XDG_STATE_HOME"], env["PATH"] = home, home .. "/state", home .. "/bin:/usr/bin:/bin"
  -- Python takes no long path of a socket, and that of a test is long.
  if name == "python" then env["XDG_STATE_HOME"] = "state" end
  local socket = home .. "/state/cosmic/srv/claude.sock"
  Poll.run(function()
    local process <close> = assert(Child.start(words_of(name), { env = env, cwd = home, stdout = "null", stderr = "capture", ends_with_parent = true, timeout_ns = Clock.seconds(60) }))
    while true do
      local conn = Net.connect(Net.unix(socket))
      if conn ~= nil then
        assert(conn:close())
        break
      end
      assert(Clock.sleep(Clock.ms(10)))
    end
    local at = home .. "/n"
    local files <close> = assert(Directory.mount(at, Net.unix(socket)))
    body(at, process)
    files:close()
    assert(process:stop(if killed == true then sys.SIGKILL else sys.SIGTERM end))
    local ended = assert(process:wait())
    if killed ~= true then
      -- Python writes there what nobody caught.
      assert(ended.ok and (name ~= "python" or ended.stderr == ""), ended.stderr)
      assert(Fs.stat(socket) == nil, "the socket is still there")
    end
  end)
end

--- Runs `body` against each service, in a home folder of its own.
local function both(tmp: string, body: function(at: string, home: string, name: string))
  unix_socket.skip_if_refused(tmp)
  for _, name in ipairs({ "python", "cosmic" }) do
    local home = tmp .. "/" .. name
    with(name, home, function(at: string) body(at, home, name) end)
  end
end

--- The listing of the service `name` with no conversation.
local function empty_of(name: string): string
  return "README archive clone confirm event" .. (if name == "cosmic" then " index" else "" end)
end

--- Returns `readme` from the files of a conversation on. What is before differs.
local function from_ctl(readme: string): string
  return readme:sub(readme:find("    ID/ctl", 1, true)!)
end

local function begun(at: string): string
  return at .. "/" .. assert(Fs.read(at .. "/clone")):match("^(%l[%l%d]+)\nmodel\neffort\ntools own\ndir\n$")!
end

local function name_of(talk: string): string
  return talk:match("[^/]+$")!
end

--- Returns the log without what differs each time.
local function log_of(talk: string): string
  local text = assert(Fs.read(talk .. "/log"))
  return (text:gsub('"at":"%d+%-%d%d%-%d%dT%d%d:%d%d:%d%d%.%d%d%dZ"', '"at":T'))
end

--- Waits until `reads` returns a text that has `words`.
local function has(words: string, reads: function(): string)
  while reads():find(words, 1, true) == nil do
    assert(Clock.sleep(Clock.ms(5)))
  end
end

--- Checks that `done`, with the reason `why`, was refused with `words`.
local function refused(words: string, done: any, why?: any)
  assert(done == nil and tostring(why):find(words, 1, true) ~= nil, tostring(why))
end

local function test_a_text_a_call_and_a_question(tmp: string)
  both(tmp, function(at: string, home: string, name: string)
    local readme = assert(Fs.read(at .. "/README"))
    assert(from_ctl(readme) == from_ctl(Readmes.SERVICE))
    assert(table.concat(assert(Fs.list(at)), " ") == empty_of(name))
    local talk = begun(at)
    local event <close> = assert(Fs.open_read(talk .. "/event"))
    local confirm <close> = assert(Fs.open_read(at .. "/confirm"))
    assert(Fs.append(talk .. "/as/ann", "look \u{1f600}"))
    local question = '{"talk":"' .. name_of(talk) .. '","id":"t1","name":"Bash","input":{"command":"ls"}}\n'
    assert(confirm:read(1000) == question)
    assert(assert(Fs.read(talk .. "/status")) == '{"state":"waits","turn":1,"waiting":0}\n')
    refused("no call waits", Fs.append(at .. "/confirm", "allow " .. name_of(talk) .. " t2\n"))
    assert(Fs.append(at .. "/confirm", "allow " .. name_of(talk) .. " t1\n"))
    assert(Fs.read(talk .. "/as/ann") == "I look.\n\nTwo files.")
    assert(Fs.read(talk .. "/cons") == "", "nobody wrote there")
    local grown = event:read(1000)
    assert(grown is string and grown:find('^{"file":"log","size":%d+}\n') ~= nil)
    local log = log_of(talk)
    assert(log == [[
{"line":1,"turn":1,"at":T,"kind":"ask","text":"look ]] .. "\u{1f600}" .. [[","by":"ann"}
{"line":2,"turn":1,"at":T,"kind":"reply","text":"I look."}
{"line":3,"turn":1,"at":T,"kind":"call","id":"t1","name":"Bash","input":{"command":"ls"}}
{"line":4,"turn":1,"at":T,"kind":"question","id":"t1","name":"Bash","input":{"command":"ls"}}
{"line":5,"turn":1,"at":T,"kind":"decision","id":"t1","allowed":true}
{"line":6,"turn":1,"at":T,"kind":"result","id":"t1","text":"a b","is_error":false}
{"line":7,"turn":1,"at":T,"kind":"reply","text":"\n\n"}
{"line":8,"turn":1,"at":T,"kind":"reply","text":"Two files."}
{"line":9,"turn":1,"at":T,"kind":"usage","model":"claude-x","input":4,"output":121,"cache_read":35085,"cache_write":8069,"cost_usd":0.002,"context":1000000,"held":21400}
{"line":10,"turn":1,"at":T,"kind":"end"}
]], log)
    assert(assert(Fs.stat(talk .. "/log")).size == #assert(Fs.read(talk .. "/log")))
    -- The next text continues the conversation, with the settings of now.
    assert(Fs.append(talk .. "/ctl", "tools none\nmodel opus\neffort low\ndir /\n"))
    assert(Fs.append(talk .. "/cons", "/context"))
    assert(Fs.read(talk .. "/cons") == "3 tokens")
    assert(log_of(talk):find('"kind":"usage","model":"claude-x","input":2,"output":4,"cache_read":0,"cache_write":0,"cost_usd":0.0005,', 1, true) ~= nil)
    local words = assert(Fs.read(home .. "/words"))
    assert(words:find("\n/\n-p\n", 1, true) ~= nil and words:find("\n--tools=\n", 1, true) ~= nil, words)
    assert(words:find("\n--model=opus\n--effort=low\n--resume=s1\n", 1, true) ~= nil, words)
    assert(assert(Fs.read(home .. "/said")):find('"updatedInput":', 1, true) ~= nil)
    assert(Fs.append(talk .. "/cons", "look"))
    assert(confirm:read(1000) == question)
    assert(Fs.append(at .. "/confirm", "deny " .. name_of(talk) .. " t1 not now\n"))
    assert(Fs.read(talk .. "/cons"))
    assert(assert(Fs.read(home .. "/said")):find('"not now"', 1, true) ~= nil)
  end)
end

local function test_an_answer_that_fails_and_one_that_is_stopped(tmp: string)
  both(tmp, function(at: string)
    local talk = begun(at)
    for text, why in pairs({ broken = "No conversation found", gone = "out of words" }) do
      assert(Fs.append(talk .. "/cons", text))
      refused(why, Fs.read(talk .. "/cons"))
    end
    assert(Fs.append(talk .. "/cons", "wait"))
    has("so far", function(): string return log_of(talk) end)
    assert(Fs.append(talk .. "/cons", "second"))
    assert(Fs.read(talk .. "/status") == '{"state":"works","turn":3,"waiting":1}\n')
    -- Another conversation goes on meanwhile.
    local other = begun(at)
    assert(Fs.append(other .. "/cons", "/context"))
    assert(Fs.read(other .. "/cons") == "3 tokens")
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    refused("stopped", Fs.read(talk .. "/cons"))
    assert(log_of(talk):find('"kind":"end","why":"stopped"}\n[^\n]*"turn":4[^\n]*"text":"second"}\n[^\n]*"why":"stopped"}\n$') ~= nil, log_of(talk))
    assert(Fs.append(talk .. "/ctl", "dir /none\n"))
    assert(Fs.append(talk .. "/cons", "look"))
    -- cosmic's service can say only "Broken pipe" here, if the program is gone before it has the text.
    local answer = Fs.read(talk .. "/cons")
    assert(answer == nil)
  end)
end

--- Waits until no stand-in of `home` runs.
local function none_runs(home: string)
  for pid in assert(Fs.read(home .. "/pids")):gmatch("%d+") do
    while true do
      -- One that ended can stay as a zombie for as long as its parent likes.
      local state = assert(Child.run({ "/bin/ps", "-o", "stat=", "-p", pid }, { stdout = "capture", timeout_ns = Clock.seconds(5) })).stdout
      if state == "" or state!:find("^Z") ~= nil then break end
      assert(Clock.sleep(Clock.ms(5)))
    end
  end
end

local function test_a_stop_at_any_time_leaves_no_process(tmp: string)
  both(tmp, function(at: string, home: string)
    local talk = begun(at)
    for n = 0, 9 do
      assert(Fs.append(talk .. "/cons", "wait"))
      assert(Clock.sleep(n * 1000000))
      assert(Fs.append(talk .. "/ctl", "stop\n"))
      has('"idle"', function(): string return assert(Fs.read(talk .. "/status")) end)
    end
    assert(Fs.append(talk .. "/cons", "/context"))
    assert(Fs.read(talk .. "/cons") == "3 tokens")
    none_runs(home)
  end)
end

local function test_a_read_that_waits_does_not_take_a_part_of_the_next_text(tmp: string)
  both(tmp, function(at: string)
    local talk = begun(at)
    local fd = assert(sys.open(talk .. "/cons", sys.O_RDWR))
    assert(sys.write(fd, "wait"))
    assert(sys.read(fd, 100) == "so far")
    local refused_it: boolean = false
    local reads = Poll.spawn(function()
      local text, _ = sys.read(fd, 100)
      refused_it = text == nil
    end)
    assert(Clock.sleep(Clock.ms(50)))
    assert(sys.write(fd, "/con"))
    assert(Fs.append(talk .. "/ctl", "stop\n"))
    assert(reads:join())
    assert(refused_it, "the answer was stopped")
    assert(sys.write(fd, "text"))
    assert(sys.read(fd, 100) == "3 tokens")
    assert(sys.close(fd))
  end)
end

local function test_ctl(tmp: string)
  both(tmp, function(at: string, _: string, name: string)
    local talk = begun(at)
    for line, words in pairs({ ["sing"] = "no such command. Use archive, clear, ", ["tools all"] = "no tools 'all'", ["dir here"] = "not an absolute path",
        ["stop now"] = "stop takes nothing after it" }) do
      refused(words, Fs.append(talk .. "/ctl", line .. "\n"))
    end
    assert(Fs.append(talk .. "/ctl", "tools\tmachine own machine\n"))
    assert(assert(Fs.read(talk .. "/ctl")):find("\ntools machine own\n", 1, true) ~= nil)
    assert(Fs.append(talk .. "/ctl", "archive\n"))
    assert(table.concat(assert(Fs.list(at)), " ") == empty_of(name))
    assert(Fs.read(at .. "/archive/" .. name_of(talk) .. "/log") == "")
    assert(Fs.append(talk .. "/ctl", "tools own\n"))
    assert(Fs.append(talk .. "/cons", "wait"))
    has("so far", function(): string return log_of(talk) end)
    assert(table.concat(assert(Fs.list(at)), " "):find(name_of(talk), 1, true) ~= nil and #assert(Fs.list(at .. "/archive")) == 0, "a text brings it back")
    local cons <close> = assert(Fs.open_read(talk .. "/cons"))
    local event <close> = assert(Fs.open_read(talk .. "/event"))
    assert(cons:read(100) == "so far")
    assert(Fs.remove_tree(talk))
    refused("was deleted", cons:read(100))
    assert(event:read(100) == false)
    assert(Fs.stat(talk) == nil and table.concat(assert(Fs.list(at)), " "):find(name_of(talk), 1, true) == nil)
  end)
end

local function test_the_tools_of_a_machine(tmp: string)
  both(tmp, function(at: string, home: string)
    local talk = begun(at)
    assert(Fs.append(talk .. "/ctl", "tools machine\n"))
    assert(Fs.append(talk .. "/cons", "machine"))
    refused("no machine has the tools", Fs.read(talk .. "/cons"))
    refused("MCP server", Fs.read(talk .. "/mcp"))
    local fd = assert(sys.open(talk .. "/mcp", sys.O_RDWR))
    assert(Fs.append(talk .. "/cons", "machine"))
    local asked = ""
    while true do
      asked = asked .. assert(sys.read(fd, 1000))
      local ping, call = asked:match('"id":(%d+)[^\n]*}\n$'), asked:match('[^\n]*"tools/call"[^\n]*\n')
      if call ~= nil then
        assert(sys.write(fd, '{"jsonrpc":"2.0","id":' .. call:match('"id":(%d+)')! .. ',"result":{"content":'))
        assert(sys.write(fd, '[]}}\n'))
        break
      elseif ping ~= nil and asked:find("initialized", 1, true) == nil then
        assert(sys.write(fd, '{"jsonrpc":"2.0","id":' .. ping .. ',"result":{}}\n'))
      end
    end
    assert(Fs.read(talk .. "/cons") == "Two files.")
    assert(log_of(talk):find('"kind":"call","id":"t1","name":"run"', 1, true) ~= nil)
    local answers: mut {string} = {}
    for line in assert(Fs.read(home .. "/said")):gmatch("[^\n]*mcp_response[^\n]*") do
      local response = Json.object_of(assert(Json.decode_object(line))["response"])!
      answers[#answers + 1] = assert(Json.encode(Json.object_of(response["response"])!["mcp_response"]!))
    end
    assert(table.concat(answers, " ") == '{"id":0,"jsonrpc":"2.0","result":{}} {"id":7,"jsonrpc":"2.0","result":{"content":[]}}', table.concat(answers, " "))
    -- A second program takes the place of the first, which reads the end.
    local second = assert(sys.open(talk .. "/mcp", sys.O_RDWR))
    assert(sys.read(fd, 1000) == "")
    assert(sys.close(fd))
    assert(sys.close(second))
  end)
end

local function test_images_go_both_ways(tmp: string)
  both(tmp, function(at: string, home: string)
    local talk = begun(at)
    assert(Fs.write(talk .. "/files/my shot.png", assert(Image.encode({ width = 1, height = 1, rgba = "\1\2\3\255" }))))
    assert(Fs.append(talk .. "/cons", "a picture ![x](files/my%20shot.png) here, and ![none](files/none.png)"))
    assert(Fs.read(talk .. "/cons") == "Two files.")
    local message = Json.object_of(assert(Json.decode_object(assert(Fs.read(home .. "/said"))))["message"])!
    local content = Json.array_of(message["content"])!
    assert(#content == 3 and Json.object_of(content[1])!["text"] == "a picture ![x](files/my%20shot.png)")
    assert(Json.object_of(Json.object_of(content[2])!["source"])!["media_type"] == "image/png")
    local name = log_of(talk):match('"text":"a b\\n!%[%]%(files/(%w+%.png)%)"')!
    assert(Fs.read(talk .. "/files/" .. name) == "PNG")
    assert(Fs.append(talk .. "/cons", "garbled"))
    assert(Fs.read(talk .. "/cons") == "Two files.")
    assert(log_of(talk):find('"text":"a b\\n[image: ', 1, true) ~= nil)
    assert(Fs.write(talk .. "/files/my text.png", "text"))
    assert(table.concat(assert(Fs.list(talk .. "/files")), " "):find("my shot.png my text.png", 1, true) ~= nil)
    assert(Fs.append(talk .. "/cons", "![](files/my%20text.png)"))
    refused("files/my text.png", Fs.read(talk .. "/cons"))
    refused("files/other.png", Fs.read(talk .. "/files/other.png"))
  end)
end

local function test_each_goes_on_with_the_conversations_of_the_other(tmp: string)
  unix_socket.skip_if_refused(tmp)
  for first, second in pairs({ python = "cosmic", cosmic = "python" }) do
    local home = tmp .. "/" .. first
    local id, before = "", ""
    with(first, home, function(at: string)
      local talk = begun(at)
      id = name_of(talk)
      assert(Fs.append(talk .. "/ctl", "model m\ntools\n"))
      assert(Fs.append(talk .. "/cons", "look"))
      has('"waits"', function(): string return assert(Fs.read(talk .. "/status")) end)
      assert(Fs.append(at .. "/confirm", "allow " .. id .. " t1\n"))
      assert(Fs.read(talk .. "/cons"))
      assert(Fs.append(talk .. "/cons", "wait"))
      has("so far", function(): string return log_of(talk) end)
      assert(Fs.append(talk .. "/as/bob", "third"))
      before = log_of(talk)
    end, true)
    none_runs(home)
    with(second, home, function(at: string)
      local talk = at .. "/" .. id
      assert(assert(Fs.read(talk .. "/ctl")):find("\nmodel m\neffort\ntools\n", 1, true) ~= nil)
      local log = log_of(talk)
      assert(log == before .. [[
{"line":13,"turn":2,"at":T,"kind":"end","why":"the service ended"}
{"line":14,"turn":3,"at":T,"kind":"ask","text":"third","by":"bob"}
{"line":15,"turn":3,"at":T,"kind":"end","why":"the service ended"}
]], log)
      assert(Fs.append(talk .. "/cons", "/context"))
      assert(Fs.read(talk .. "/cons") == "3 tokens")
      assert(assert(Fs.read(home .. "/words")):find("--resume=s1\n\n$") ~= nil)
    end)
  end
end

--- The files of [`ninep_conformance`], by the 9P server of claude.py.
local FILES <const> = [[
import asyncio, importlib.util, pathlib, sys
spec = importlib.util.spec_from_file_location("claude", sys.argv[1])
claude = importlib.util.module_from_spec(spec)
spec.loader.exec_module(claude)
waiting = []

class Waits(claude.Open):
    def __init__(self):
        self.news, self.texts = claude.Bell(), []
        waiting.append(self)
    def read(self, at, count):
        return self.texts.pop(0) if self.texts else None
    def close(self, whole):
        waiting.remove(self)

class Wakes(claude.Open):
    def write(self, at, data):
        for one in waiting:
            one.texts.append(data)
            one.news.ring()

text = claude.text_file(lambda: "hello, 9P\n")
root = claude.folder({"text": text, "big": claude.text_file(lambda: "x" * 100000), "dir": claude.folder({"inner": text}),
    "wait": claude.File(lambda *how: Waits()), "wake": claude.File(lambda *how: Wakes())})
asyncio.run(claude.serve(root, pathlib.Path(sys.argv[2])))
]]

local function test_its_server_passes_every_case_of_9p(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.write(tmp .. "/files.py", FILES))
  local socket = tmp .. "/files.sock"
  Poll.run(function()
    local process <close> = assert(Child.start({ assert(Proc.find("python3")), "-B", tmp .. "/files.py", assert(Fs.absolute("doc/guides/claude.py")), "files.sock" }, {
      cwd = tmp, stderr = "capture",
      ends_with_parent = true, timeout_ns = Clock.seconds(60),
    }))
    while Fs.stat(socket) == nil do
      assert(Clock.sleep(Clock.ms(10)))
    end
    local wrong: mut {string} = {}
    local failed = ninep_conformance.run(Net.unix(socket), function(name: string, why: string?)
      if why ~= nil then wrong[#wrong + 1] = name .. ": " .. why end
    end)
    assert(process:stop(sys.SIGTERM))
    local ended = assert(process:wait())
    assert(failed == 0 and ended.ok and ended.stderr == "", "\n" .. table.concat(wrong, "\n") .. ended.stderr!)
  end)
end

local function test_its_entries_are_as_in_each_service(tmp: string)
  both(tmp, function(at: string, _: string)
    Entries.check(at, { text = "model m\n", closes = "archive" })
  end)
end
