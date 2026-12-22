--- On macOS, the end of a `cosmic agent` run under --sandbox read or off
--- ends the process a sandboxed MCP server left behind
--- (cmd/cosmic/agent.tl's `mark_run`): one that left its group and session
--- (`setsid` after a fork) is ended by nothing else there. Linux ends a
--- server's processes with its pid namespace.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local agent_fixture = require("internal.build.agent_fixture")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")
local sys = require("cosmic.sys")

Test.policy{
  profiles = { "system", "cosmic" },
  env = { "PATH", "TMPDIR" },
  loopback = { "127.0.0.1" },
  grants = { { path = "o/bin", letters = "rx" } },
}

--- A server that leaves a process of its own group and session, whose pid
--- it writes to the file named, and answers nothing.
local LEAVES <const> = "use POSIX; if (fork) { select(undef, undef, undef, 0.02) until -s $ARGV[0]; exit }" ..
  " POSIX::setsid(); close STDIN; close STDOUT; close STDERR;" ..
  " open F, '>', \"$ARGV[0].new\"; print F $$; close F; rename \"$ARGV[0].new\", $ARGV[0]; sleep 120"

--- Runs an ask under `--sandbox` `mode` whose server leaves a process,
--- and holds that the run's end ended it.
local function left_is_ended(tmp: string, mode: string)
  local base = assert(Fs.absolute(tmp))
  local work, home, state = base .. "/work", base .. "/home", base .. "/state"
  for _, dir in ipairs({ work, home, state }) do
    assert(Fs.mkdirs(dir))
  end
  local pidfile = state .. "/left.pid"
  local config = assert(Json.encode({ servers = { left = {
    command = { "/usr/bin/perl", "-e", LEAVES, pidfile },
    policy = { grants = { { profile = "programs" }, { calls = "fork" }, { path = state, letters = "rwc" } } },
  } } }))
  assert(Fs.write(base .. "/mcp.json", config))
  local code = "local Host = require(\"cosmic.agent.host\")\nlocal _, why = pcall(Host.tools, \"left\")\nprint(tostring(why))\n"
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("done") }
  local asked = 0
  local env: mut {string: string} = { HOME = home, ANTHROPIC_API_KEY = "k" }
  for name, value in pairs(Test.environment()) do
    if name ~= "HOME" and name ~= "XDG_CACHE_HOME" then env[name] = value end
  end
  local ran: Child.Result? = nil
  local _served = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    asked = asked + 1
    local reply = replies[asked]
    if reply == nil then return { status = 500, body = "no more replies" } end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(reply))) }
  end }, function(address: Net.Address)
    env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
    local started = Test.cosmic({ "agent", "ask", "--new", "--sandbox", mode, "--mcp", base .. "/mcp.json", "hi" },
      { env = env, cwd = work, timeout_ns = Child.FOREVER, stdin = "null", stdout = "capture", stderr = "capture" })
    ran = assert(Child.run(started.argv, started.options))
  end))
  local result = assert(ran)
  local text, _ = Fs.read(pidfile)
  local err = result.stderr or ""
  local left = assert(math.tointeger(tonumber(text or "")), "the server left no process: " .. err)
  local gone, _ = SeatbeltFixture.goes(left)
  if not gone then local _, _ = sys.kill(left, sys.SIGKILL) end
  assert(gone, "the process outlived the run: " .. err)
  assert(result.code == 0 and err:find("the run left running", 1, true) ~= nil, err)
end

local function test_an_end_under_sandbox_off_ends_what_a_server_left(tmp: string)
  SeatbeltFixture.macos_only("an MCP server")
  left_is_ended(tmp, "off")
end

local function test_an_end_under_sandbox_read_ends_what_a_server_left(tmp: string)
  SeatbeltFixture.macos_only("an MCP server")
  left_is_ended(tmp, "read")
end
