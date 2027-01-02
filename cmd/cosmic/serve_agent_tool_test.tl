--- The command `cosmic serve agent`: conversations with `cosmic agent` as files, with a stand-in for the API.

local agent_fixture = require("internal.build.agent_fixture")
local Child = require("cosmic.child")
local ChildPolicy = require("internal.build.child_policy_fixture")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Flags = require("cosmic.flags")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Net = require("cosmic.net")
local searchable = require("internal.build.searchable")
local Server = require("cosmic.http.server")
local Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")
--- What the command loads, which the store of this module's run must hold.
local type _ = require("cmd.cosmic.agent")
local type _ = require("cmd.cosmic.serve")
local type _ = require("cmd.cosmic.verb_list")

Test.policy{
  profiles = { "system", "cosmic" },
  env = { "PATH", "TMPDIR" },
  loopback = { "127.0.0.1" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "nest" },
}

--- Waits until something listens at `socket`.
local function wait_for(socket: string, child: Child.Handle)
  local deadline = Clock.monotonic_ns() + Clock.seconds(20)
  while true do
    local near, _ = Net.connect(Net.unix(socket))
    if near ~= nil then
      assert(near:close())
      return
    end
    if Clock.monotonic_ns() >= deadline then
      child:stop()!
      error("nothing listens at " .. socket .. ": " .. tostring(assert(child:wait()).stderr))
    end
    assert(Clock.sleep(Clock.ms(5)))
  end
end

--- Writes a stand-in for Claude Code to `folder`. Its answer says which key it has.
local function stand_in(folder: string)
  assert(Fs.write(folder .. "/claude", '#!/bin/sh\nread -r line\necho \'{"type":"result","is_error":false,"result":"Claude Code with the key \'"${ANTHROPIC_API_KEY-none}"\'."}\'\n'))
  assert(Fs.chmod(folder .. "/claude", 0x1ed))
end

--- A conversation is a session of the computer. Its tools are held to the folder that it names, and it waits for no other
--- run that has the session.
local function test_a_conversation(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local home, work, state = base .. "/home", base .. "/work", base .. "/s"
  for _, folder in ipairs({ home, work, state }) do
    assert(Fs.mkdirs(folder))
    searchable.share(folder)
  end
  local env = Test.environment()
  env["HOME"], env["XDG_STATE_HOME"], env["ANTHROPIC_API_KEY"] = home, state, "k"
  env["XDG_CACHE_HOME"], env["XDG_DATA_HOME"] = nil, nil
  stand_in(base)
  env["PATH"] = base .. ":" .. (env["PATH"] or "/usr/bin:/bin")
  assert(Fs.mkdirs(base .. "/given"))
  assert(Fs.write(base .. "/given/note", "granted"))
  local code = 'local Fs = require("cosmic.fs") print(Fs.write("here", "x")) print((Fs.write("' .. base .. '/there", "x"))) print(Fs.read("' ..
    base .. '/given/note"))'
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("Done.") }
  local asked = 0
  local unheld = ""
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    assert(Stream.read_all(req.body))
    asked = asked + 1
    local reply = replies[asked]
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(if reply ~= nil then reply else agent_fixture.text_reply("More.") end))) }
  end }, function(address: Net.Address)
    env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
    local program = Test.cosmic({ "serve", "agent", "--grant", "given:r" },
      { timeout_ns = Clock.seconds(100), cwd = base, env = env, stdout = "capture", stderr = "capture" })
    local child <close> = assert(Child.start(program.argv, program.options))
    local socket = state .. "/cosmic/srv/agent.sock"
    wait_for(socket, child)
    do
      local mounted <close> = assert(Directory.mount(base .. "/agent", Net.unix(socket)))
      assert(not mounted.closed)
      local id = assert(Fs.read(base .. "/agent/clone")):match("^(%w+)")!
      local talk = base .. "/agent/" .. id
      assert(Fs.write(talk .. "/ctl", "model opus\ntools machine\ndir " .. work .. "\n"))
      assert(Fs.write(talk .. "/cons", "Write a file"))
      local said, why = Fs.read(talk .. "/cons")
      local log = assert(Fs.read(talk .. "/log"))
      if ChildPolicy.unsandboxable(log) then
        unheld = log
      else
        assert(said == "Done.", tostring(why) .. "\n" .. log)
        assert(assert(Fs.read(work .. "/here")) == "x", log)
        assert(Fs.stat(base .. "/there") == nil, "the tools left the folder of the conversation: " .. log)
        -- A grant is one of the folder where the command runs, not of the conversation's.
        assert(log:find("granted", 1, true) ~= nil, log)
        -- A second service ends, and changes nothing of what the first one has.
        local second = assert(Child.run(program.argv, program.options))
        assert(second.code == Flags.UNDONE and second.stderr!:find("Address in use", 1, true) ~= nil, second.stderr)
        -- The command line has the session too, and the two do not use it at once.
        local data = home .. "/.local/share/cosmic/agent/"
        do
          local db <close> = assert(Sessions.open(data .. "sessions.db"))
          assert(#assert(Sessions.load(db, id)).messages == 4)
        end
        local lock = assert(sys.open(data .. "held-" .. id .. ".lock", sys.O_RDWR))
        -- The service gives the session back soon after the answer.
        assert(sys.flock(lock, "exclusive", 20000))
        assert(Fs.write(talk .. "/cons", "And now?"))
        said, why = Fs.read(talk .. "/cons")
        assert(said == nil and assert(Fs.read(talk .. "/log")):find("is in use by another run", 1, true) ~= nil, tostring(said))
        local cleared, _ = Fs.write(talk .. "/ctl", "clear\n")
        local deleted, _ = Fs.remove_tree(talk)
        assert(cleared == nil and deleted == nil, "it changed a session that another run has")
        assert(sys.close(lock))
        assert(Fs.write(talk .. "/cons", "And now?"))
        assert(assert(Fs.read(talk .. "/cons")) == "More.")
        assert(Fs.write(talk .. "/ctl", "clear\n"))
        assert(Fs.remove_tree(talk))
        assert(Fs.stat(talk) == nil)
      end
      local other = base .. "/agent/" .. assert(Fs.read(base .. "/agent/clone")):match("^(%w+)")!
      assert(Fs.write(other .. "/ctl", "model echo\n"))
      local sent, _ = Fs.write(other .. "/cons", "hi")
      assert(sent == nil and assert(Fs.read(other .. "/status")):find("no agent here answers for the model echo", 1, true) ~= nil)
      assert(Fs.write(other .. "/ctl", "model claude/opus\n"))
      assert(Fs.write(other .. "/cons", "hi"))
      local answer, unanswered = Fs.read(other .. "/cons")
      assert(answer == "Claude Code with the key k.", tostring(unanswered))
    end
    assert(sys.kill(child.pid, sys.SIGTERM))
    local ended = assert(child:wait())
    assert(ended.code == 0, ended.stderr)
  end))
  assert(#troubles == 0, tostring(troubles[1]))
  if unheld ~= "" then Test.skip(unheld, ChildPolicy.need(unheld)) end
end

local KEPT <const> = "sk-ant-" .. ("k"):rep(40)

--- A key that `cosmic keys` keeps is for the models that cosmic calls. Claude Code then uses its own sign-in.
local function test_claude_code_has_no_kept_key(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.mkdirs(tmp .. "/work"))
  local env = Test.environment()
  env["HOME"], env["XDG_STATE_HOME"], env["PATH"] = tmp, nil, tmp .. ":" .. (env["PATH"] or "/usr/bin:/bin")
  env["XDG_CACHE_HOME"], env["XDG_DATA_HOME"], env["XDG_CONFIG_HOME"] = nil, nil, nil
  env["ANTHROPIC_API_KEY"], env["ANTHROPIC_AUTH_TOKEN"] = nil, nil
  stand_in(tmp)
  local keep = Test.cosmic({ "keys", "add", "anthropic" }, { timeout_ns = Clock.seconds(20), env = env, input = KEPT .. "\n", stderr = "capture" })
  local kept = assert(Child.run(keep.argv, keep.options))
  assert(kept.code == 0, kept.stderr)
  local key = ""
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    assert(Stream.read_all(req.body))
    key = req.headers["x-api-key"] or ""
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(agent_fixture.text_reply("Done.")))) }
  end }, function(address: Net.Address)
    env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
    local program = Test.cosmic({ "serve", "agent" }, { timeout_ns = Clock.seconds(60), cwd = tmp .. "/work", env = env, stdout = "capture", stderr = "capture" })
    local child <close> = assert(Child.start(program.argv, program.options))
    local socket = tmp .. "/.local/state/cosmic/srv/agent.sock"
    wait_for(socket, child)
    do
      local mounted <close> = assert(Directory.mount(tmp .. "/agent", Net.unix(socket)))
      assert(not mounted.closed)
      for model, expected in pairs({ ["opus"] = "Done.", ["claude/opus"] = "Claude Code with the key none." }) do
        local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/clone")):match("^(%w+)")!
        assert(Fs.write(talk .. "/ctl", "model " .. model .. "\n"))
        assert(Fs.write(talk .. "/cons", "hi"))
        local answer, unanswered = Fs.read(talk .. "/cons")
        assert(answer == expected, tostring(answer) .. tostring(unanswered))
      end
    end
    assert(sys.kill(child.pid, sys.SIGTERM))
    assert(assert(child:wait()).code == 0)
  end))
  assert(#troubles == 0, tostring(troubles[1]))
  assert(key == KEPT, key)
end

--- The token of `cosmic keys add claude` counts from the next text, also where the service runs already. Claude Code gets a name in
--- place of it, and the proxy that puts it in.
local function test_claude_code_uses_the_kept_subscription(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local token <const> = "sk-ant-oat01-0123456789"
  local env: mut {string: string} = { HOME = tmp, PATH = tmp .. ":/usr/bin:/bin" }
  assert(Fs.write(tmp .. "/claude", '#!/bin/sh\nread -r line\necho \'{"type":"result","is_error":false,"result":"\'"${CLAUDE_CODE_OAUTH_TOKEN-none} ${https_proxy%@*}"\'"}\'\n', 0x1ed))
  local program = Test.cosmic({ "serve", "agent" }, { timeout_ns = Clock.seconds(60), cwd = tmp, env = env, stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(program.argv, program.options))
  local socket = tmp .. "/.local/state/cosmic/srv/agent.sock"
  wait_for(socket, child)
  do
    local mounted <close> = assert(Directory.mount(tmp .. "/agent", Net.unix(socket)))
    assert(not mounted.closed)
    local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/clone")):match("^(%w+)")!
    assert(Fs.write(talk .. "/ctl", "model claude/opus\n"))
    assert(Fs.write(talk .. "/cons", "hi"))
    assert(assert(Fs.read(talk .. "/cons")) == "none ")
    local keep = Test.cosmic({ "keys", "add", "claude" }, { timeout_ns = Clock.seconds(20), env = env, input = token .. "\n", stderr = "capture" })
    local kept = assert(Child.run(keep.argv, keep.options))
    assert(kept.code == 0, kept.stderr)
    assert(Fs.write(talk .. "/cons", "hi"))
    local answer = assert(Fs.read(talk .. "/cons"))
    assert(answer:find("^key:claude%.ai http://machine:%x+$") ~= nil, answer)
  end
  assert(sys.kill(child.pid, sys.SIGTERM))
  assert(assert(child:wait()).code == 0)
end

--- `cosmic agent ask` ends after the answer, though the proxy for Claude Code runs for the whole session. A key of the API that is kept
--- beside the token is not for Claude Code.
local function test_ask_uses_the_kept_subscription(tmp: string)
  assert(Fs.mkdirs(tmp .. "/work"))
  local env: mut {string: string} = { HOME = tmp, PATH = tmp .. ":/usr/bin:/bin" }
  assert(Fs.write(tmp .. "/claude", [[
#!/bin/sh
say() { printf '{"type":"stream_event","event":%s}\n' "$1"; }
while read -r line; do
  case $line in *'"type":"user"'*) break ;; esac
done
say '{"type":"message_start","message":{"role":"assistant","content":[]}}'
say '{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}'
say '{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"'"$CLAUDE_CODE_OAUTH_TOKEN"'"}}'
say '{"type":"content_block_stop","index":0}'
say '{"type":"message_delta","delta":{"stop_reason":"end_turn"}}'
say '{"type":"message_stop"}'
echo '{"type":"result","is_error":false}'
read -r line
]], 0x1ed))
  for name, key in pairs({ claude = "sk-ant-oat01-0123456789", anthropic = KEPT }) do
    local keep = Test.cosmic({ "keys", "add", name }, { timeout_ns = Clock.seconds(20), env = env, input = key .. "\n", stderr = "capture" })
    local kept = assert(Child.run(keep.argv, keep.options))
    assert(kept.code == 0, kept.stderr)
  end
  local program = Test.cosmic({ "agent", "ask", "--model", "claude/opus", "hi" }, { timeout_ns = Clock.seconds(30), cwd = tmp .. "/work", env = env, stdin = "null", stdout = "capture", stderr = "capture" })
  local ran = assert(Child.run(program.argv, program.options))
  assert(ran.code == 0 and ran.stdout == "key:claude.ai\n", tostring(ran.stdout) .. ran.stderr!)
end

--- A `cosmic machine` with a disk runs the service. A conversation is on the disk, and its tools work there.
local function test_in_a_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Test.environment()
  env["HOME"], env["XDG_STATE_HOME"], env["ANTHROPIC_API_KEY"] = tmp, nil, "k"
  env["XDG_CACHE_HOME"], env["XDG_DATA_HOME"] = nil, nil
  local code = 'local Fs = require("cosmic.fs") assert(Fs.write("here", "made by a tool")) print(Fs.read("/machine/here"))'
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("Done.") }
  local asked = 0
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    assert(Stream.read_all(req.body))
    asked = asked + 1
    local reply = replies[asked]
    assert(reply ~= nil)
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = agent_fixture.streamed(assert(Json.encode(reply))) }
  end }, function(address: Net.Address)
    env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
    -- A program under a policy has no disk of a machine.
    local program = Test.cosmic({ "machine", "--name", "lab", "serve", "agent", "--sandbox", "off" },
      { timeout_ns = Clock.seconds(60), grace_ns = Clock.seconds(5), cwd = tmp, env = env, stdin = "stream", stdout = "capture", stderr = "capture" })
    local child <close> = assert(Child.start(program.argv, program.options))
    local socket = tmp .. "/.local/state/cosmic/machines/lab/srv/agent"
    wait_for(socket, child)
    local mounted <close> = assert(Directory.mount(tmp .. "/agent", Net.unix(socket)))
    assert(not mounted.closed)
    local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/clone")):match("^(%w+)")!
    assert(Fs.write(talk .. "/ctl", "model opus\ntools machine\n"))
    assert(Fs.write(talk .. "/cons", "Write a file"))
    local said, why = Fs.read(talk .. "/cons")
    local log = assert(Fs.read(talk .. "/log"))
    assert(said == "Done.", tostring(why) .. "\n" .. log)
    assert(log:find('"text":"made by a tool', 1, true) ~= nil, log)
    assert(child:stop())
  end))
  assert(#troubles == 0, tostring(troubles[1]))
  assert(Fs.stat(tmp .. "/here") == nil and Fs.stat(tmp .. "/.local/share/cosmic/agent") == nil, "the conversation left the disk")
end

--- The Claude Code that a `cosmic machine` with a disk runs is a program of the computer. It starts in the home folder there, with that
--- HOME, as its sign-in is there. The service keeps its conversations on the disk, and its socket is where the services of the machine are.
local function test_claude_in_a_machine(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Test.environment()
  env["HOME"], env["XDG_STATE_HOME"], env["XDG_CACHE_HOME"] = tmp, nil, nil
  env["PATH"] = tmp .. "/bin:/usr/bin:/bin"
  assert(Fs.mkdirs(tmp .. "/bin"))
  assert(Fs.write(tmp .. "/bin/claude", '#!/bin/sh\nread -r _\n{ echo "$HOME"; pwd -P; } >&2\n', 0x1ed))
  local program = Test.cosmic({ "machine", "--name", "lab", "serve", "agent" },
    { timeout_ns = Clock.seconds(60), grace_ns = Clock.seconds(5), cwd = tmp, env = env, stdin = "stream", stdout = "capture", stderr = "capture" })
  local child <close> = assert(Child.start(program.argv, program.options))
  local state = tmp .. "/.local/state/cosmic/"
  local socket = state .. "machines/lab/srv/agent"
  wait_for(socket, child)
  local mounted <close> = assert(Directory.mount(tmp .. "/agent", Net.unix(socket)))
  assert(not mounted.closed)
  local talk = tmp .. "/agent/" .. assert(Fs.read(tmp .. "/agent/clone")):match("^(%w+)")!
  assert(Fs.write(talk .. "/ctl", "model claude\n"))
  assert(Fs.write(talk .. "/cons", "hi"))
  local _, _ = Fs.read(talk .. "/cons")
  local log = assert(Fs.read(talk .. "/log"))
  assert(log:find(tmp .. "\\n" .. assert(Fs.absolute(tmp)), 1, true) ~= nil, log)
  assert(child:stop())
  assert(Fs.stat(tmp .. "/.local/share/cosmic/agent") == nil, "the conversations left the disk")
end

--- A line that the command cannot serve is refused before it listens.
local function test_what_it_refuses(tmp: string)
  local env: {string: string} = { HOME = tmp, XDG_STATE_HOME = tmp .. "/s" }
  for line, words in pairs({ ["codex"] = "no such command: codex", ["claude"] = "model claude/opus", ["agent work"] = "serve: agent: takes no words",
      ["agent --grant .:q"] = "serve: agent: ", ["agent --grant="] = "usage: cosmic serve agent",
      ["agent --hostname a.b"] = "--hostname takes one DNS label", ["cmd --hostname a"] = "--hostname" }) do
    local argv: mut {string} = { "serve" }
    for word in line:gmatch("%S+") do
      argv[#argv + 1] = word
    end
    local program = Test.cosmic(argv, { timeout_ns = Clock.seconds(50), cwd = tmp, env = env, stdout = "capture", stderr = "capture" })
    local ran = assert(Child.run(program.argv, program.options))
    assert(ran.code == Flags.REFUSED and ran.stderr!:find(words, 1, true) ~= nil, ran.stderr)
  end
end
