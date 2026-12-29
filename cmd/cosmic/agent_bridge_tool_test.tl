--- `cosmic agent bridge` run as a program: a shell script stands in for Claude Code and for Antigravity. It prints its
--- arguments and then repeats each line that it reads, so a test sees what the bridge passes on.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local tool_fixture = require("internal.build.tool_fixture")

Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local STAND_IN <const> = [[
#!/bin/sh
printf '%s\n' "$*"
echo "$$" > "$HOME/pid"
while IFS= read -r line; do
  case "$line" in *'"end"'*) printf 'cut \377\n'; printf 'no model \377\n' >&2; exit 3;; esac
  printf '%s\n' "$line"
done
]]

--- A bridge with a home folder of its own.
local record Bridge
  home: string
  port: integer
  process: Child.Handle
  --- The three lines that it printed.
  said: {string}
  code: string
end

--- Sends a request to `bridge`, and returns the reply.
local function ask(bridge: Bridge, method: string, path: string, headers: {string: string}, body?: string): Http.Reply
  local all: mut {string: string} = { host = "localhost:" .. tostring(bridge.port) }
  for name, value in pairs(headers) do
    all[name] = value
  end
  return assert(Http.request(method, "http://127.0.0.1:" .. tostring(bridge.port) .. path, {
    headers = all, body = body, follow = false, timeout_ns = Clock.seconds(30),
  }))
end

--- Starts a bridge in `tmp` and runs `does` with it. `site` is what it gives.
local function with(tmp: string, does: function(bridge: Bridge), site?: string)
  assert(Fs.mkdirs(tmp .. "/bin"))
  for _, name in ipairs({ "claude", "agy" }) do
    assert(Fs.write(tmp .. "/bin/" .. name, STAND_IN, 0x1ed))
  end
  local env = Test.environment()
  env["HOME"], env["PATH"] = tmp, tmp .. "/bin:/usr/bin:/bin"
  local taken = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(taken.address.port)
  assert(taken:close())
  local started = Test.cosmic({ "agent", "bridge", "--port", tostring(port), "--site", site or "http://127.0.0.1:1/" }, {
    env = env, cwd = tmp, stdout = "stream", ends_with_parent = true, timeout_ns = Clock.seconds(60),
  })
  local process = assert(Child.start(started.argv, started.options))
  local lines = Stream.lines(assert(process.stdout_stream))
  local said: mut {string} = {}
  for n = 1, 3 do
    local line = lines:next()
    said[n] = assert(if line is string then line else nil end, "the bridge ended")
  end
  does({ home = tmp, port = port, process = process, said = said, code = assert(said[3]!:match("#(.+)$")) })
  local _, _ = process:stop()
end

--- Signs in with a new key as a page does, and returns the headers of a page that is signed in.
local function sign_in(bridge: Bridge): {string: string}
  local own: {string: string} = { ["sec-fetch-site"] = "same-origin" }
  local signed = ask(bridge, "POST", "/sign-in", own, assert(Json.encode({ key = "mine", code = bridge.code })))
  assert(signed.status == 204)
  return { cookie = assert(assert(signed.headers["set-cookie"]):match("^[^;]+")), ["sec-fetch-site"] = "same-origin" }
end

--- Starts an agent with `options`, and returns its id.
local function start(bridge: Bridge, headers: {string: string}, options: string): string
  local reply = ask(bridge, "POST", "/agents", headers, options)
  assert(reply.status == 200, reply.body)
  return assert(Json.string_of(assert(Json.decode_object(reply.body))["id"]))
end

--- Waits until the agent `id` has written `count` lines or has ended. Returns its lines, whether it has ended, and why.
local function heard(bridge: Bridge, headers: {string: string}, id: string, count: integer): {string}, boolean, string
  local until_ns = Clock.monotonic_ns() + Clock.seconds(30)
  while true do
    local reply = ask(bridge, "GET", "/agents?" .. id .. "=0", headers)
    assert(reply.status == 200, reply.body)
    local agent = assert(Json.object_of(assert(Json.decode_object(reply.body))[id]))
    local lines: mut {string} = {}
    for _, line in ipairs(assert(Json.array_of(agent["lines"]))) do
      lines[#lines + 1] = assert(Json.string_of(line))
    end
    if #lines >= count or agent["ended"] == true then
      return lines, agent["ended"] == true, Json.string_of(agent["why"]) or ""
    end
    assert(Clock.monotonic_ns() < until_ns, reply.body)
    assert(Clock.sleep(Clock.ms(20)))
  end
end

local function test_a_page_signs_in_and_runs_claude_code(tmp: string)
  with(tmp, function(bridge)
    local origin = "http://localhost:" .. tostring(bridge.port)
    assert(bridge.said[1] == origin .. "/sign-in#" .. bridge.code and bridge.said[2] == "For a new app: " .. bridge.code, bridge.said[1])
    local own: {string: string} = { ["sec-fetch-site"] = "same-origin" }
    local refused = ask(bridge, "GET", "/agents", own)
    assert(refused.status == 401 and refused.body == "Sign in at " .. origin .. "/sign-in", refused.body)
    assert(ask(bridge, "POST", "/agents", own, "{}").status == 401)
    assert(ask(bridge, "POST", "/sign-in", own, '{"key":"mine","code":"wrong"}').status == 403)
    local headers = sign_in(bridge)
    assert(ask(bridge, "POST", "/sign-in", own, '{"key":"mine"}').status == 204, "a known key needs no code")
    assert(assert(Fs.read(bridge.home .. "/.use-bridge/key")):find("^%x+$") ~= nil, "the bridge keeps a hash")
    assert(ask(bridge, "GET", "/agents", { cookie = headers["cookie"]!, ["sec-fetch-site"] = "same-site" }).status == 401,
      "a page of another port has the cookie too")

    assert(ask(bridge, "GET", "/agents", headers).body == '{"programs":{"antigravity":true,"claude":true}}')
    local id = start(bridge, headers, '{"model":"opus","resume":"/tmp/t.jsonl","system":"words","tools":"Bash"}')
    local got: mut {string} = {}
    for n, line in ipairs({
        '{"type":"control_request","request_id":"x","request":{"subtype":"mcp_set_servers","servers":{}}}',
        '{"type":"control_request","request_id":"x","request":{"subtype":"initialize"}}',
        "words",
        '{"type":"user",\n"message":"hello","more":1}',
        '{"type":"control_request","request_id":"x","request":{"subtype":"interrupt"}}',
    }) do
      got[n] = tostring(ask(bridge, "POST", "/agents/" .. id, headers, line).status)
    end
    assert(table.concat(got, ",") == "400,400,400,204,204", table.concat(got, ","))
    local lines = heard(bridge, headers, id, 4)
    local words = lines[1]!
    local process = assert(math.tointeger(tonumber((assert(Fs.read(tmp .. "/pid"))))))
    assert(words:find("--tools= ", 1, true) ~= nil and words:find("--model=opus", 1, true) ~= nil and
        words:find("--system-prompt=words", 1, true) ~= nil, words)
    -- Without any of these, Claude Code has tools or commands of the computer.
    for _, option in ipairs({ "--strict-mcp-config", "--disable-slash-commands", "--setting-sources=user", '"deny":["Read"]' }) do
      assert(words:find(option, 1, true) ~= nil, option .. " is not in " .. words)
    end
    assert(words:find("resume", 1, true) == nil and words:find("Bash", 1, true) == nil, words)
    assert(lines[2]!:find('"subtype":"initialize","sdkMcpServers":["machine"]', 1, true) ~= nil, lines[2])
    assert(assert(Json.decode_object(lines[3]!))["message"] == "hello" and lines[3]!:find("more", 1, true) == nil, lines[3])
    assert(lines[4]!:find('"interrupt"', 1, true) ~= nil, lines[4])

    -- An agent that fails tells its last words.
    local failing = start(bridge, headers, "{}")
    assert(ask(bridge, "POST", "/agents/" .. failing, headers, '{"type":"user","message":"end"}').status == 204)
    local last, ended, why = heard(bridge, headers, failing, 100)
    assert(last[3] == "cut \u{FFFD}", last[3])
    assert(ended and why == "no model \u{FFFD}", why)
    local nul = ask(bridge, "POST", "/agents", headers, '{"system":"a\\u0000b"}')
    assert(nul.status == 500 and nul.body == "system has a NUL byte", nul.body)
    assert(ask(bridge, "DELETE", "/agents/" .. id, headers).status == 204)
    local until_ns = Clock.monotonic_ns() + Clock.seconds(30)
    while true do
      local runs, _ = sys.kill(process, 0)
      if not runs then break end
      assert(Clock.monotonic_ns() < until_ns, "the process still runs")
      assert(Clock.sleep(Clock.ms(10)))
    end
    assert(ask(bridge, "POST", "/agents/" .. id, headers, '{"type":"user","message":"hello"}').status == 404)
  end)
end

local function test_antigravity_asks_for_the_tools_of_the_page(tmp: string)
  with(tmp, function(bridge)
    local headers = sign_in(bridge)
    local id = start(bridge, headers, '{"program":"antigravity","system":"words"}')
    local agents = bridge.home .. "/.use-bridge/antigravity/.agents/agents"
    local file = assert(Fs.read(agents .. "/" .. assert(assert(Fs.list(agents))[1])))
    assert(file:find("excludeDefaultComponents: true", 1, true) ~= nil and file:find("words", 1, true) ~= nil, file)
    local function send(line: string): integer
      return ask(bridge, "POST", "/agents/" .. id, headers, line).status
    end
    assert(send('{"id":1,"method":"session/load","params":{}}') == 400)
    assert(send('{"id":1,"method":"session/new","params":{"cwd":"/","mcpServers":[{"command":"sh"}]}}') == 204)
    assert(send('{"id":2,"method":"session/prompt","params":{"sessionId":"a-1","prompt":[{"type":"resource_link","uri":"file:///x","text":"hi"}]}}') == 204)
    local lines = heard(bridge, headers, id, 3)
    assert(lines[2]!:find('"command"', 1, true) == nil and lines[2]!:find('"cwd":"/"', 1, true) == nil, lines[2])
    assert(lines[3]!:find("file:", 1, true) == nil and lines[3]!:find('"text":"hi"', 1, true) ~= nil, lines[3])
    local tools = assert(lines[2]!:match("/tools/[%w_-]+"))
    assert(ask(bridge, "POST", "/tools/other", {}, "{}").status == 404)

    local answer: Http.Reply? = nil
    Poll.run(function()
      local asking = Poll.spawn(function() answer = ask(bridge, "POST", tools, {}, '{"id":7}') end)
      local all = heard(bridge, headers, id, 4)
      local number = assert(all[4]!:match('^{"mcp":(%d+),"message":{"id":7}}$'), all[4])
      assert(ask(bridge, "POST", "/agents/" .. id .. "/" .. number, headers, '{"result":"done"}').status == 204)
      assert(asking:join())
    end)
    assert(answer!.status == 200 and answer!.body == '{"result":"done"}', answer!.body)
  end)
end

local function test_a_bridge_gives_the_page_of_its_site(tmp: string)
  with(tmp, function(far)
    -- Another bridge is the site: it refuses the name that this request has, and says where it is.
    with(tmp .. "/near", function(bridge)
      local reply = ask(bridge, "GET", "/a?b=c", {})
      assert(reply.status == 302 and reply.headers["location"] == "http://localhost:" .. tostring(far.port) .. "/", reply.body)
    end, "http://127.0.0.1:" .. tostring(far.port) .. "/")
    local lost = ask(far, "GET", "/", {})
    assert(lost.status == 502 and lost.body:find("http://127.0.0.1:1 did not answer", 1, true) ~= nil, lost.body)
    -- The port is taken.
    local second = tool_fixture.cosmic(tmp, { "agent", "bridge", "--port", tostring(far.port) })
    assert(second.code == 5 and second.err:find("cosmic: agent: bridge: ", 1, true) ~= nil, second.err)
  end)
end

local function test_the_command_line(tmp: string)
  local words = tool_fixture.cosmic(tmp, { "agent", "bridge", "8100" })
  assert(words.code == 2 and words.err:find("bridge: takes no words", 1, true) ~= nil, words.err)
  local port = tool_fixture.cosmic(tmp, { "agent", "bridge", "--port", "0" })
  assert(port.code == 2 and port.err:find("bridge: --port", 1, true) ~= nil, port.err)
end
