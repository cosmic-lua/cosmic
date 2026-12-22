--- [`Client.spawn`] with a server that is a process of this program,
--- run `--standalone` ([`internal.build.standalone`]) on a script that serves
--- stdio.

local Child = require("cosmic.child")
local Client = require("cosmic.mcp.client")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local _ = require("internal.build.standalone")
--- What the server script requires, as the standalone run loads it.
local type _ = require("cosmic.mcp.server")

Test.policy{ profiles = { "cosmic" }, loopback = { "127.0.0.1" } }

local function test_a_spawned_server_is_asked_and_ended(tmp: string)
  local script = tmp .. "/server.tl"
  assert(Fs.write(script, [[
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")
return function(_: {string}): integer
  local server = Server.new{
    info = { name = "spawned", version = "1" },
    tools = { {
      tool = { name = "twice", inputSchema = Mcp.object_schema({ n = { type = "integer" } }, { "n" }) },
      call = function(args: {string: Json.Value}, _: Server.Call): (Mcp.ToolResult) | (nil, Failure)
        local n = math.tointeger(args["n"])
        if n == nil then return nil, Failure.new("n must be an integer") end
        return Mcp.result({ tostring(n * 2) })
      end,
    } },
  }
  assert(server:serve_stdio())
  return 0
end
]]))
  local started = Test.cosmic({ "--standalone", script }, { stderr = "capture", timeout_ns = Clock.seconds(60) })
  local session = assert(Client.spawn(started.argv, started.options))
  local d = assert(session:discover())
  assert(d.serverInfo ~= nil and d.serverInfo.name == "spawned")
  local said = assert(session:call("twice", { n = 21 }))
  assert(assert(said.content[1]).text == "42")
  assert(session:close())
end

--- A policy, layers, credentials and routes reach the server's start ([`Client.spawn`] copies the options): each of these is refused by
--- [`Child.start`] for what it alone sees, before anything starts.
local function test_a_spawn_passes_on_what_holds_its_server()
  local forever = Child.FOREVER
  local function dial(_: string, _: integer, _: integer): (nil, Failure)
    return nil, Failure.new("not dialed")
  end
  local cases: {string:Child.Options} = {
    ["env"] = { timeout_ns = forever, env = {}, policy = { grants = {} } },
    ["layers is empty"] = { timeout_ns = forever, layers = {} },
    ["credentials"] = { timeout_ns = forever, policy = { grants = {} }, credentials = { user = 1, group = 1 } },
    ["routes need a policy"] = { timeout_ns = forever, routes = { ["example.com:443"] = dial } },
  }
  for said, options in pairs(cases) do
    local ok, why = pcall(function()
      local _, _ = Client.spawn({ "/bin/true" }, options)
    end)
    assert(not ok, said .. ": the server's start took it")
    assert(tostring(why):find("child: ", 1, true) ~= nil and tostring(why):find(said, 1, true) ~= nil, tostring(why))
  end
end

--- A stderr that would mix with the protocol, or that no one could read, is refused.
local function test_a_spawn_refuses_a_stderr_the_session_cannot_have()
  local refused: {Child.Stderr} = { "stdout", "stream" }
  for _, stderr in ipairs(refused) do
    local ok, why = pcall(function()
      local _, _ = Client.spawn({ "/bin/true" }, { timeout_ns = Child.FOREVER, stderr = stderr })
    end)
    assert(not ok and tostring(why):find("mcp: spawn: opts.stderr", 1, true) ~= nil, tostring(why))
  end
end

--- [`McpServer.Instance.main`] with `--http`: the server says its URL on stderr, and a client with the token asks it.
local function test_a_main_serves_http_with_a_token_from_the_environment(tmp: string)
  local script = tmp .. "/server.tl"
  assert(Fs.write(script, [[
local Server = require("cosmic.mcp.server")

local server = Server.new{ info = { name = "web", version = "1" } }
return function(argv: {string}): integer
  return server:main(argv)
end
]]))
  local asked = Test.cosmic({ "--standalone", script, "--help" }, { stdout = "capture", timeout_ns = Clock.seconds(60) })
  local help = assert(Child.run(asked.argv, asked.options))
  assert(help.code == 0 and (help.stdout or ""):find("usage: web [options]", 1, true) ~= nil and
      (help.stdout or ""):find("--token-env <name>", 1, true) ~= nil, help.stdout)
  local token = "0123456789abcdef-token"
  local env: mut {string: string} = {}
  for k, v in pairs(Test.environment()) do
    env[k] = v
  end
  env["MCP_TOKEN"] = token
  local started = Test.cosmic({ "--standalone", script, "--http", "127.0.0.1:0", "--token-env", "MCP_TOKEN" },
    { env = env, stderr = "stream", timeout_ns = Clock.seconds(60) })
  local handle <close> = assert(Child.start(started.argv, started.options))
  local lines = Stream.lines(assert(handle.stderr_stream))
  local said = Test.line(lines)
  local url = assert(said:match("^mcp: serving (http://127%.0%.0%.1:%d+/mcp)$"), said)
  local session = Client.http(url, { timeout_ns = Clock.seconds(20), headers = { Authorization = "Bearer " .. token } })
  local d = assert(session:discover())
  assert(d.serverInfo ~= nil and d.serverInfo.name == "web")
  local stranger = Client.http(url, { timeout_ns = Clock.seconds(20) })
  local none, why = stranger:discover()
  assert(none == nil and tostring(why):find("401", 1, true) ~= nil, tostring(why))
  assert(handle:stop())
end
