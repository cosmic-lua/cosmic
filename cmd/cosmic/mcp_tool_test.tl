--- `cosmic mcp` asking a server it starts: a script of [`cosmic.mcp.server`] run by this program, named by its
--- `.tl` file.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local tool_fixture = require("internal.build.tool_fixture")

--- The program itself, which its tests start, and a script's /bin/sh.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } } }

local SERVER <const> = [[
local Failure = require("cosmic.failure")
local Json = require("cosmic.json")
local Mcp = require("cosmic.mcp")
local Server = require("cosmic.mcp.server")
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
return function(argv: {string}): integer
  return server:main(argv)
end
]]

local function test_it_asks_a_server_it_starts(tmp: string)
  assert(Fs.write(tmp .. "/server.tl", SERVER))
  local ran = tool_fixture.cosmic(tmp, { "mcp", "call", "twice", '{"n":21}', "--", "server.tl" })
  assert(ran.code == 0 and ran.out == '{"content":[{"text":"42","type":"text"}]}\n', ran.out .. ran.err)
  local listed = tool_fixture.cosmic(tmp, { "mcp", "tools", "--", "server.tl" })
  assert(listed.code == 0 and listed.out:find('"name":"twice"', 1, true) ~= nil, listed.out .. listed.err)
  local failed = tool_fixture.cosmic(tmp, { "mcp", "call", "twice", '{"n":"x"}', "--", "server.tl" })
  assert(failed.code == 1 and failed.out:find('"isError":true', 1, true) ~= nil, "a tool that fails exits 1")
  assert(Fs.mkdirs(tmp .. "/cmd/twice"))
  assert(Fs.write(tmp .. "/cmd/twice/main.tl", SERVER))
  local folder = tool_fixture.cosmic(tmp, { "mcp", "call", "twice", '{"n":4}', "--", "cmd/twice" })
  assert(folder.code == 0 and folder.out:find('"text":"8"', 1, true) ~= nil, folder.out .. folder.err)
end

--- A server named with no slash is the PATH's, not the working directory's.
local function test_a_server_is_found_on_the_path(tmp: string)
  assert(Fs.mkdirs(tmp .. "/bin"))
  assert(Fs.write(tmp .. "/bin/asked", "#!/bin/sh\necho \"$1\" > ran\n", 0x1ed))
  assert(Fs.write(tmp .. "/asked", "#!/bin/sh\necho wrong > ran\n", 0x1ed))
  local env = Test.environment()
  env["PATH"] = tmp .. "/bin:/usr/bin:/bin"
  local started = Test.cosmic({ "mcp", "tools", "--", "asked", "word" }, {
    env = env, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30),
  })
  local ran = assert(Child.run(started.argv, started.options))
  -- It answers nothing, so the verb fails, but it ran, with its words.
  assert(ran.code == 5 and Fs.read(tmp .. "/ran") == "word\n", ran.stderr)
end
