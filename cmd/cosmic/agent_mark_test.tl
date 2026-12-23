--- On macOS, the end of a `cosmic agent` run ends the process a command or
--- a sandboxed MCP server left behind (cmd/cosmic/agent.tl's `hold_git` and
--- `mark_run`), and the next run ends what a killed one left: one that left
--- its group and session (`setsid` after a fork) is ended by nothing else
--- there. Linux ends such a process with its pid namespace.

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

--- A command that leaves a process of its own group and session, whose pid
--- it writes to the file named first, and which makes a repository at the
--- path named second, again each time it is taken aside. Each is put there
--- whole, by a rename, since an empty .git is none.
local PLANTS <const> = [[use POSIX;
my ($pid, $git) = @ARGV;
if (fork) { select(undef, undef, undef, 0.02) until -s $pid; exit }
POSIX::setsid(); close STDIN; close STDOUT; close STDERR;
my $end = time + 60;
while (time < $end) {
  mkdir "$git.new"; mkdir "$git.new/hooks";
  if (rename("$git.new", $git) && !-e $pid) { open F, '>', "$pid.new"; print F $$; close F; rename "$pid.new", $pid }
  select(undef, undef, undef, 0.0002);
}
]]

--- The API's reply that runs `code`.
local function runs(code: string): Json.Value
  return { content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } }, stop_reason = "tool_use" }
end

--- The pid `pidfile` holds, once its process is gone: one that is not is
--- killed, and fails the test with `err`.
local function gone(pidfile: string, err: string)
  local text, _ = Fs.read(pidfile)
  local left = assert(math.tointeger(tonumber(text or "")), "nothing was left running: " .. err)
  local went, _ = SeatbeltFixture.goes(left)
  if not went then local _, _ = sys.kill(left, sys.SIGKILL) end
  assert(went, "the process outlived the run: " .. err)
end

--- Runs an ask with `args` in `base`'s work directory, its home there too,
--- against `replies`; with `killed`, the request after the last of them
--- kills the run.
local function ask(base: string, args: {string}, replies: {Json.Value}, killed?: boolean): Child.Result
  local work, home = base .. "/work", base .. "/home"
  for _, dir in ipairs({ work, home }) do
    assert(Fs.mkdirs(dir))
  end
  local env: mut {string: string} = { HOME = home, ANTHROPIC_API_KEY = "k" }
  for name, value in pairs(Test.environment()) do
    if name ~= "HOME" and name ~= "XDG_CACHE_HOME" then env[name] = value end
  end
  local argv: mut {string} = { "agent", "ask" }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  argv[#argv + 1] = "hi"
  local asked = 0
  local running: Child.Handle? = nil
  local ran: Child.Result? = nil
  local troubles = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    asked = asked + 1
    local reply = replies[asked]
    if reply == nil then
      if killed == true then assert(sys.kill(assert(running).pid, sys.SIGKILL)) end
      return { status = 500, body = "no more replies" }
    end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(reply))) }
  end }, function(address: Net.Address)
    env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
    local started = Test.cosmic(argv,
      { env = env, cwd = work, timeout_ns = Child.FOREVER, stdin = "null", stdout = "capture", stderr = "capture" })
    local child = assert(Child.start(started.argv, started.options))
    running = child
    ran = assert(child:wait())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  return assert(ran)
end

--- Runs an ask under `--sandbox` `mode` whose server leaves a process,
--- and holds that the run's end ended it.
local function left_is_ended(tmp: string, mode: string)
  local base = assert(Fs.absolute(tmp))
  local state = base .. "/state"
  assert(Fs.mkdirs(state))
  local pidfile = state .. "/left.pid"
  local config = assert(Json.encode({ servers = { left = {
    command = { "/usr/bin/perl", "-e", LEAVES, pidfile },
    policy = { grants = { { profile = "programs" }, { calls = "fork" }, { path = state, letters = "rwc" } } },
  } } }))
  assert(Fs.write(base .. "/mcp.json", config))
  local result = ask(base, { "--sandbox", mode, "--mcp", base .. "/mcp.json" }, {
    runs("local Host = require(\"cosmic.agent.host\")\nlocal _, why = pcall(Host.tools, \"left\")\nprint(tostring(why))\n"),
    agent_fixture.text_reply("done") })
  local err = result.stderr or ""
  gone(pidfile, err)
  assert(result.code == 0 and err:find("the run left running", 1, true) ~= nil, err)
end

--- What a run under --sandbox write starts in `base` to leave a process
--- that makes `new/.git` over and over.
local function planting(base: string): Json.Value
  assert(Fs.mkdirs(base .. "/work/new"))
  assert(Fs.write(base .. "/work/plants.pl", PLANTS))
  return runs("local Host = require(\"cosmic.agent.host\")\n" ..
      "local ran = Host.bash(\"/usr/bin/perl plants.pl left.pid new/.git\")\nassert(ran.ok, ran.output)\n")
end

local function test_an_end_under_sandbox_off_ends_what_a_server_left(tmp: string)
  SeatbeltFixture.macos_only("an MCP server")
  left_is_ended(tmp, "off")
end

local function test_an_end_under_sandbox_read_ends_what_a_server_left(tmp: string)
  SeatbeltFixture.macos_only("an MCP server")
  left_is_ended(tmp, "read")
end

--- Under --sandbox write the process a command left is ended before the
--- repositories made below the directory are taken aside: one that lived
--- on would make another at once.
local function test_an_end_under_sandbox_write_ends_what_a_command_left_first(tmp: string)
  SeatbeltFixture.macos_only("a command")
  local base = assert(Fs.absolute(tmp))
  local result = ask(base, { "--sandbox", "write", "--commands" }, { planting(base), agent_fixture.text_reply("done") })
  local err = result.stderr or ""
  gone(base .. "/work/left.pid", err)
  assert(result.code == 0 and err:find("the run left running", 1, true) ~= nil, err)
  assert(err:find("new/.git.refused", 1, true) ~= nil, err)
  assert(not assert(Fs.status(base .. "/work/new/.git")).exists, "a repository was made once they were taken aside: " .. err)
end

--- What a killed run left is ended by the next run, before it looks at
--- what that run's commands made.
local function test_the_next_run_ends_what_a_killed_run_left(tmp: string)
  SeatbeltFixture.macos_only("a command")
  local base = assert(Fs.absolute(tmp))
  local killed = ask(base, { "--sandbox", "write", "--commands" }, { planting(base) }, true)
  assert(killed.signal == sys.SIGKILL, killed.stderr or "")
  local pidfile = base .. "/work/left.pid"
  local left = assert(math.tointeger(tonumber(assert(Fs.read(pidfile)))))
  local alive, _ = sys.kill(left, 0)
  assert(alive, "the process went with the killed run")
  local result = ask(base, { "--sandbox", "write" }, { agent_fixture.text_reply("done") })
  local err = result.stderr or ""
  gone(pidfile, err)
  assert(result.code == 0 and err:find("an earlier run left running", 1, true) ~= nil, err)
  -- One ended only at this run's end makes a repository again as this run begins: told as this run's own where that is
  -- after its snapshot, and left in place where the snapshot holds it.
  assert(err:find("a command made or changed", 1, true) == nil, "it was not ended first: " .. err)
  assert(not assert(Fs.status(base .. "/work/new/.git")).exists, "the killed run's repository is there: " .. err)
end
