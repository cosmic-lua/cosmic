--- `cosmic agent`'s session runs held (cmd/cosmic/agent.tl's `held`): run
--- as this program, ask, chat, resume and rpc start themselves again in a
--- child held to the session's own policy ([`Policy.session`]), which
--- says why it cannot go on where nothing is wrong but the run; one that
--- cannot be held runs unheld and says why. The session's child nests the
--- worker's sandbox, so the module needs a host that lets one nest, and
--- the system in its key.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Programs = require("cosmic.proc.srv")
local Git = require("cosmic.git")
local Json = require("cosmic.json")
local Keys = require("cosmic.agent.keys")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Sessions = require("cosmic.agent.sessions")
local Stream = require("cosmic.stream")
local agent_fixture = require("internal.build.agent_fixture")
local Test = require("cosmic.test")
local searchable = require("internal.build.searchable")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local Flags = require("cosmic.flags")

Test.policy{
  profiles = { "system", "cosmic" },
  env = { "PATH", "TMPDIR" },
  -- The relay of the session's connect makes its listeners in a network
  -- namespace of the session's own, which needs inet sockets.
  loopback = { "127.0.0.1" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "nest" },
}

--- What `cosmic agent` printed, how it ended, and where it ran.
local record Ran
  code: integer
  out: string
  err: string
  work: string
end

--- Runs `cosmic agent` with `args` in a project of `tmp`, its home there
--- too, with no credential but what `extra` sets, and `input` its standard input.
local function agent(tmp: string, args: {string}, extra?: {string: string}, input?: string): Ran
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local work, home = base .. "/work", base .. "/home"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(home))
  searchable.share(work)
  searchable.share(home)
  local env: mut {string: string} = { HOME = home }
  for name, value in pairs(Test.environment()) do
    if name ~= "HOME" and name ~= "XDG_CACHE_HOME" then env[name] = value end
  end
  for name, value in pairs(extra or {}) do
    env[name] = value
  end
  local argv: mut {string} = { "agent" }
  for _, word in ipairs(args) do
    argv[#argv + 1] = word
  end
  local started = Test.cosmic(argv, { env = env, cwd = work, timeout_ns = Child.FOREVER,
    stdin = if input == nil then "null" else nil end, input = input, stdout = "capture", stderr = "capture" })
  local result = assert(Child.run(started.argv, started.options))
  return { code = result.code or -1, out = result.stdout or "", err = result.stderr or "", work = work }
end

--- A held session says what the run says: here, that there is no
--- credential, which it finds in its child.
local function test_a_held_session_says_why_it_cannot_go_on(tmp: string)
  local ran = agent(tmp, { "ask", "hi" })
  if ran.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(ran.err) then
    Test.skip(ran.err, ChildPolicy.need(ran.err))
  end
  assert(ran.code == 5 and ran.err:find("no credential", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
  assert(not ran.err:find("unheld", 1, true) and not ran.err:find("the session's sandbox", 1, true), ran.err)
end

--- A key that `cosmic keys add` kept signs the requests, of a session held and of one that is not; a snippet of either
--- finds no key in its environment.
local function test_a_kept_key_signs_and_no_tool_is_given_it(tmp: string)
  local key <const> = "sk-ant-0123456789abcdef"
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Keys.add(base .. "/home/.config/cosmic/keys.db", "api.anthropic.com", key))
  local bodies: mut {string} = {}
  local signed: mut {string} = {}
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code =
        "for name, value in pairs(require(\"cosmic.env\").all()) do print(name .. \"=\" .. value) end\n" } } },
      stop_reason = "tool_use" },
    agent_fixture.text_reply("done") }
  local rans: mut {Ran} = {}
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    signed[#signed + 1] = req.headers["x-api-key"] or ""
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(replies[(#bodies - 1) % 2 + 1]!))) }
  end }, function(address: Net.Address)
    for _, mode in ipairs({ "write", "off" }) do
      local ran = agent(tmp, { "ask", "--sandbox", mode, "hi" },
        { ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) })
      rans[#rans + 1] = ran
    end
  end))
  local held = rans[1]!
  if held.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(held.err) then
    Test.skip(held.err, ChildPolicy.need(held.err))
  end
  assert(#troubles == 0 and held.code == 0 and rans[2]!.code == 0, held.err .. rans[2]!.err)
  assert(table.concat(signed, " ") == key .. " " .. key .. " " .. key .. " " .. key, table.concat(signed, " "))
  for _, body in ipairs(bodies) do
    assert(body:find(key, 1, true) == nil, body)
  end
  assert(bodies[2]!:find("PATH=", 1, true) ~= nil and bodies[4]!:find("HOME=", 1, true) ~= nil, bodies[4])
end

--- A chat with a label writes how it goes on with its session, held or not, and no tool has the label.
local function test_a_chat_writes_how_it_begins_again(tmp: string)
  assert(Env.set("XDG_STATE_HOME", tmp .. "/state"))
  local bodies: mut {string} = {}
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run", input = { code =
        "print('LABEL=' .. tostring(require(\"cosmic.env\").all()['COSMIC_RESUME']))\n" } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("done") }
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(replies[(#bodies - 1) % 2 + 1]!))) }
  end }, function(address: Net.Address)
    -- Not every sandbox of a test lets it have a Unix socket, and another has no `self`: the test says who that is.
    local programs, label = Programs.open(), ""
    local files <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 0), function(path: string, user: string): Directory.File?
      return programs(if path == "self" then "resume" elseif path == "self/resume" then "resume/" .. label else path end, user)
    end))
    local _mounted <close> = assert(Directory.mount("/prog", files.server!.listener.address))
    for i, more in ipairs({ { "--sandbox=write" }, { "--sandbox=write", "--auto" }, { "--sandbox=off" } }) do
      label = "w" .. tostring(i)
      local ran = agent(tmp, { "chat", "--model", "haiku", "--provider", "anthropic", "--effort", "low", table.unpack(more) },
        { COSMIC_RESUME = label, ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) }, "hi\n")
      if ran.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(ran.err) then
        Test.skip(ran.err, ChildPolicy.need(ran.err))
      end
      assert(ran.code == 0 and ran.out:find("done", 1, true) ~= nil, ran.err)
      local record_ = assert(Json.decode_object(assert(Fs.read("/prog/resume/" .. label))))
      local words: mut {string} = {}
      for at, word in ipairs(assert(Json.array_of(record_["argv"]))) do
        words[at] = assert(Json.string_of(word))
      end
      local line = table.concat(words, " ")
      local before, id = line:match("^(.*) %-%-session=(%w+)$")
      assert(before == "cosmic agent chat --effort=low " .. table.concat(more, " "), line)
      assert(Sessions.is_id(assert(id)) and record_["dir"] == ran.work, line)
      local again = agent(tmp, { table.unpack(words, 3) }, { ANTHROPIC_API_KEY = "k" }, "")
      assert(again.code == 0 and again.err:find("continuing session " .. id, 1, true) ~= nil, again.err)
      assert(bodies[2 * i]!:find("LABEL=nil", 1, true) ~= nil, bodies[2 * i])
    end
  end))
  assert(#troubles == 0)
end

--- A held session's prompt holds the instructions of a directory above it that are a link to an .md file there, and
--- not those that link to another file, which the run says once. The turn fails once the prompt is kept: its request is
--- refused in a way that is not tried again.
local function test_a_held_session_reads_only_instructions(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/docs"))
  assert(Fs.mkdirs(base .. "/work"))
  assert(Fs.write(base .. "/docs/rules.md", "RULES-MARK"))
  assert(Fs.write(base .. "/key", "SECRET-MARK"))
  assert(Fs.symlink("docs/rules.md", base .. "/AGENTS.md"))
  assert(Fs.symlink("../key", base .. "/work/AGENTS.md"))
  local answered: Ran? = nil
  local asked = 0
  local troubles = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    asked = asked + 1
    return { status = 400, body = "refused" }
  end }, function(address: Net.Address)
    answered = agent(tmp, { "ask", "hi" }, { ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) })
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local ran = assert(answered)
  if ran.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(ran.err) then
    Test.skip(ran.err, ChildPolicy.need(ran.err))
  end
  assert(ran.code == 5 and asked == 1, tostring(ran.code) .. ", " .. tostring(asked) .. " requests: " .. ran.err)
  local _, said = ran.err:gsub("work/AGENTS%.md is not read as instructions", "")
  assert(said == 1, ran.err)
  local db = assert(Sqlite.open(base .. "/home/.local/share/cosmic/agent/sessions.db"))
  local rows = assert(db:rows("SELECT text FROM systems WHERE id IN (SELECT system FROM requests)"))
  local text = tostring(rows[1]!:text(1))
  assert(#rows == 1 and text:find("RULES-MARK", 1, true) ~= nil and text:find("SECRET-MARK", 1, true) == nil, text)
  local _, _ = db:close()
end

--- A snippet makes a repository and commits in it, and what it made stays: as the person whose git config the session
--- does not show it.
local function test_a_snippet_commits_as_the_person(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local work = base .. "/work"
  local dot = work .. "/.git"
  for _, dir in ipairs({ base .. "/home", dot .. "/objects", dot .. "/refs/heads" }) do
    assert(Fs.mkdirs(dir))
  end
  assert(Fs.write(base .. "/home/.gitconfig", "[user]\n\tname = Ada Lovelace\n\temail = ada@example.com\n"))
  assert(Fs.write(dot .. "/HEAD", "ref: refs/heads/main\n"))
  assert(Fs.write(dot .. "/config", "[core]\n\trepositoryformatversion = 0\n"))
  local asked = 0
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run",
      input = { code = "local Host = require(\"cosmic.agent.host\")\nHost.write(\"a.txt\", \"a\")\n" ..
          "Host.git_add({ \"a.txt\" })\nprint(Host.git_commit(\"first\"))\n" } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("done") }
  local ran: Ran? = nil
  local troubles = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    asked = asked + 1
    local reply = replies[asked]
    if reply == nil then return { status = 500, body = "no more replies" } end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(reply))) }
  end }, function(address: Net.Address)
    ran = agent(tmp, { "ask", "hi" }, { ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) })
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ran)
  if result.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(result.err) then
    Test.skip(result.err, ChildPolicy.need(result.err))
  end
  assert(result.code == 0, tostring(result.code) .. ": " .. result.err)
  local log = assert(assert(Git.open(work, { plain = true })):log({ limit = 1 }))
  local by = log[1]!.author
  assert(by.name == "Ada Lovelace" and by.email == "ada@example.com" and log[1]!.committer.email == by.email, by.name)
end

--- A snippet swaps a directory in a writable --grant, on the way to another,
--- for a link out of it: the next run with those grants is
--- refused, and grants nothing of what the link names. A link that stays in
--- the grant it is in, and one beneath no grant, are followed.
local function test_a_link_a_snippet_planted_on_the_way_to_a_grant_is_not_followed(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local open, secret = base .. "/open", base .. "/secret"
  assert(Fs.mkdirs(open .. "/x/build"))
  assert(Fs.mkdirs(secret .. "/build"))
  for _, dir in ipairs({ open, open .. "/x", open .. "/x/build", secret, secret .. "/build" }) do
    searchable.share(dir)
  end
  local replies: {Json.Value} = {
    { content = { { type = "tool_use", id = "t1", name = "run",
      input = { code = "local Fs = require(\"cosmic.fs\")\nassert(Fs.rename(\"../open/x\", \"../open/aside\"))\n" ..
          "assert(Fs.symlink(\"../secret\", \"../open/x\"))\nprint(\"swap\" .. \"ped\")\n" } } }, stop_reason = "tool_use" },
    agent_fixture.text_reply("done") }
  local bodies: mut {string} = {}
  local ran: Ran? = nil
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    local reply = replies[#bodies]
    if reply == nil then return { status = 500, body = "no more replies" } end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
      body = agent_fixture.streamed(assert(Json.encode(reply))) }
  end }, function(address: Net.Address)
    ran = agent(tmp, { "ask", "--grant", "../open:rwc", "--grant", "../open/x/build:rwc", "hi" }, { ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) })
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ran)
  if result.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(result.err) then
    Test.skip(result.err, ChildPolicy.need(result.err))
  end
  assert(result.code == 0 and #bodies == 2 and bodies[2]!:find("swapped", 1, true) ~= nil,
    tostring(result.code) .. ": " .. result.err .. tostring(bodies[2]))
  assert(Fs.absolute(open .. "/x/build") == secret .. "/build", "the snippet left no link")
  for _, args in ipairs({ { "policy" }, { "ask", "hi" } }) do
    local next_run = agent(tmp, { args[1]!, "--grant", "../open:rwc", "--grant=../open/x/build:rwc", table.unpack(args, 2) }, { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:9" })
    assert(next_run.code == 2 and next_run.err:find("/open/x/build: reached through the link", 1, true) ~= nil and
        next_run.out:find("secret", 1, true) == nil, tostring(next_run.code) .. ": " .. next_run.err .. next_run.out)
  end
  -- A name of the person's own, a link beneath no grant, is granted and held by its real path.
  assert(Fs.symlink(secret, base .. "/alias"))
  assert(Fs.symlink("aside", open .. "/inner"))
  local followed = { "--grant", "../alias/build:r", "--grant=../open:r", "--grant=../open/inner/build:rw" }
  local shown = agent(tmp, { "policy", table.unpack(followed) })
  assert(shown.code == 0 and shown.out:find("r     " .. secret .. "/build\n", 1, true) ~= nil and
      shown.out:find("rw    " .. open .. "/aside/build\n", 1, true) ~= nil, shown.err .. shown.out)
  -- The session starts itself again with those real paths: no route to the API answers, so it fails there.
  local held = agent(tmp, { "ask", "hi", table.unpack(followed) },
    { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:9" })
  assert(held.code == 5 and held.err:find("--grant", 1, true) == nil, tostring(held.code) .. ": " .. held.err)
end

--- One with an MCP server that runs unsandboxed, with the agent's rights,
--- runs unheld and says so.
local function test_a_session_with_an_unsandboxed_server_runs_unheld(tmp: string)
  local config = assert(Fs.absolute(searchable.open(tmp))) .. "/mcp.json"
  assert(Fs.write(config, '{"servers": {"mine": {"command": ["/bin/true"], "sandbox": "off"}}}'))
  local ran = agent(tmp, { "ask", "--mcp", config, "hi" })
  assert(ran.code == 5 and ran.err:find("no credential", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
  assert(ran.err:find("the session runs unheld: the MCP server mine runs unsandboxed", 1, true), ran.err)
end

--- A session with a server at a socket runs unheld and says why. Port 9 of loopback answers no request, so the turn
--- fails after that.
local function test_a_session_with_a_server_at_a_socket_runs_unheld(tmp: string)
  local config = assert(Fs.absolute(searchable.open(tmp))) .. "/servers.json"
  assert(Fs.write(config, '{"servers": {"player": {"socket": "/run/player.sock"}}}'))
  local ran = agent(tmp, { "ask", "--mcp", config, "hi" }, { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:9" })
  assert(ran.code == 5, tostring(ran.code) .. ": " .. ran.err)
  assert(ran.err:find("runs unheld: the MCP server player uses a socket", 1, true) ~= nil, ran.err)
end

--- A policy or an MCP config that cannot be read refuses the session before it starts, rather than let it go on
--- unheld to read them anew: a session that went on would say first that there is no credential.
local function test_a_session_whose_policy_cannot_be_read_is_refused(tmp: string)
  local config = assert(Fs.absolute(searchable.open(tmp))) .. "/mcp.json"
  assert(Fs.write(config, "{"))
  for flag, value in pairs({ ["--grant"] = "/nowhere:q", ["--mcp"] = config }) do
    local ran = agent(tmp, { "ask", flag, value, "hi" })
    -- The grant is the line's own fault, the file's bytes are not.
    local code = if flag == "--grant" then 2 else 5 end
    assert(ran.code == code and ran.err:find("ask: " .. flag, 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
    assert(ran.err:find("no credential", 1, true) == nil, ran.err)
  end
end

--- A standard stream that is a file open for writing alone, which a
--- child that nests may not hold, reaches the file through a pump.
local function test_a_held_session_writes_to_a_file_open_for_writing_alone(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local work, home = base .. "/work", base .. "/home"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(home))
  searchable.share(work)
  searchable.share(home)
  local log = base .. "/err.txt"
  local fd = assert(sys.open(log, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  local env: mut {string: string} = { HOME = home }
  for name, value in pairs(Test.environment()) do
    if name ~= "HOME" and name ~= "XDG_CACHE_HOME" then env[name] = value end
  end
  local started = Test.cosmic({ "agent", "ask", "hi" }, { env = env, cwd = work,
    timeout_ns = Child.FOREVER, stdin = "null", stdout = "null", stderr = fd })
  local result = assert(Child.run(started.argv, started.options))
  local _, _ = sys.close(fd)
  local said = assert(Fs.read(log))
  if said:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(said) then
    Test.skip(said, ChildPolicy.need(said))
  end
  assert(result.code == 5 and said:find("no credential", 1, true) ~= nil, tostring(result.code) .. ": " .. said)
end

--- A held session writes into a pipe, whose reader finds that the file takes no more: the run exits 5 and says so. The
--- file here is one of /proc, a regular file that refuses every text but a number.
local function test_a_held_session_whose_output_is_lost_exits_5(tmp: string)
  local full, _ = sys.open("/proc/self/oom_score_adj", sys.O_WRONLY)
  if full == nil then
    Test.skip("this worker may not write /proc/self/oom_score_adj")
    return
  end
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local work, home = base .. "/work", base .. "/home"
  assert(Fs.mkdirs(work))
  assert(Fs.mkdirs(home))
  searchable.share(work)
  searchable.share(home)
  local env = Test.environment()
  env["HOME"] = home
  env["XDG_CACHE_HOME"] = nil
  env["ANTHROPIC_API_KEY"] = "k"
  local started = Test.cosmic({ "agent", "rpc" }, { env = env, cwd = work, timeout_ns = Child.FOREVER,
    input = '{"type":"nothing"}\n', stdout = full, stderr = "capture" })
  local result = assert(Child.run(started.argv, started.options))
  local _, _ = sys.close(full)
  local said = result.stderr or ""
  if ChildPolicy.unsandboxable(said) then Test.skip(said, ChildPolicy.need(said)) end
  assert(result.code == 5 and said:find("standard output: Invalid argument", 1, true) ~= nil,
    tostring(result.code) .. ": " .. said)
end

--- The process ids whose start memory names the variable `name`.
local function started_with(name: string): {string}
  local found: mut {string} = {}
  for _, entry in ipairs(assert(Fs.list("/proc"))) do
    if entry:find("^%d+$") ~= nil then
      local text, _ = Fs.read("/proc/" .. entry .. "/environ")
      if text ~= nil and ("\0" .. text):find("\0" .. name .. "=", 1, true) ~= nil then
        found[#found + 1] = entry
      end
    end
  end
  return found
end

--- A held rpc session reads commands longer than one read of its standard input, the last with no newline, whole; and
--- of its processes only the first, which the caller handed the key in its environment, started with the key's name.
local function test_a_held_rpc_reads_long_lines_and_is_handed_its_key_by_a_descriptor(tmp: string)
  local bodies: mut {string} = {}
  local with_key: {string} = {}
  local with_url: {string} = {}
  local long: mut {string} = {}
  for i = 1, 2 do
    local words: mut {string} = {}
    -- Fewer than a conversation is summed up at, both together.
    for n = 1, 20000 do
      words[n] = tostring(i * 1000000 + n)
    end
    local whole = table.concat(words, " ")
    long[#long + 1] = whole
  end
  local ran: Ran? = nil
  local troubles = assert(Server.serving({ limits = { body_bytes = 4 * 1024 * 1024 },
    handle = function(req: Server.Request): Server.Reply
      local body = assert(Stream.read_all(req.body))
      bodies[#bodies + 1] = body
      with_key, with_url = started_with("ANTHROPIC_API_KEY"), started_with("ANTHROPIC_BASE_URL")
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
        body = agent_fixture.streamed(assert(Json.encode(agent_fixture.text_reply("ok")))) }
    end }, function(address: Net.Address)
      ran = agent(tmp, { "rpc" }, { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:" ..
          tostring(address.port) }, '{"type":"prompt","text":"' .. long[1]! .. '"}\n{"type":"prompt","text":"' ..
          long[2]! .. '"}')
    end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ran)
  if result.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(result.err) then
    Test.skip(result.err, ChildPolicy.need(result.err))
  end
  assert(result.code == 0 and #bodies == 2, tostring(result.code) .. ": " .. result.err)
  assert(bodies[1]!:find(long[1]!, 1, true) ~= nil and bodies[2]!:find(long[2]!, 1, true) ~= nil)
  assert(#with_key == 1 and #with_url > 1, table.concat(with_key, " ") .. "; " .. table.concat(with_url, " "))
end

--- An abort behind a follow_up of megabytes is read within a few steps of the turn (one, but where this host is slow to
--- fill the pipe): the pipe holds 64 KiB of them, and a turn that read only those at each step would go on to the end.
local function test_an_abort_behind_a_long_command_stops_the_turn(tmp: string)
  local bodies = 0
  local ran: Ran? = nil
  local troubles = assert(Server.serving({ limits = { body_bytes = 16 * 1024 * 1024 },
    handle = function(req: Server.Request): Server.Reply
      local body = assert(Stream.read_all(req.body))
      bodies = bodies + 1
      local again: Json.Value = { content = { { type = "tool_use", id = "t" .. tostring(bodies), name = "run",
        input = { code = "local _ = 1" } } }, stop_reason = "tool_use" }
      local over = body:find("xxxx", 1, true) ~= nil or bodies > 20
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" },
        body = agent_fixture.streamed(assert(Json.encode(if over then agent_fixture.text_reply("ok") else again end))) }
    end }, function(address: Net.Address)
      ran = agent(tmp, { "rpc" }, { ANTHROPIC_API_KEY = "k", ANTHROPIC_BASE_URL = "http://127.0.0.1:" ..
          tostring(address.port) }, '{"type":"prompt","text":"go"}\n{"type":"follow_up","text":"' ..
          ("x"):rep(12 * 1024 * 1024) .. '"}\n{"type":"abort"}\n')
    end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ran)
  if result.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(result.err) then
    Test.skip(result.err, ChildPolicy.need(result.err))
  end
  assert(result.code == 0 and result.out:find('"error":"stopped by the user"', 1, true) ~= nil, result.err)
  assert(bodies <= 10, tostring(bodies))
end

--- A line is joined once, not at each read: joined at each, one this long takes a minute, not under a second.
local function test_a_very_long_line_is_read_in_time(tmp: string)
  local started = Clock.monotonic_ns()
  local ran = agent(tmp, { "rpc", "--sandbox", "off" }, { ANTHROPIC_API_KEY = "k" },
    '{"type":"nothing","pad":"' .. ("x"):rep(48 * 1024 * 1024) .. '"}\n')
  assert(ran.code == 0 and ran.out:find("not a command", 1, true) ~= nil, ran.err)
  assert(Clock.monotonic_ns() - started < Clock.seconds(20))
end

--- Runs `go` with the standard input of `cosmic agent rpc`, unheld, against the API at `address`, and what reads its
--- events until one holds a text; the session then ends well.
local function with_rpc(tmp: string, address: Net.Address,
                        go: function(stdin: Stream.Writer, until_said: function(text: string)))
  local base = assert(Fs.absolute(searchable.open(tmp)))
  local env = Test.environment()
  env["HOME"] = base .. "/home"
  env["XDG_CACHE_HOME"] = nil
  env["ANTHROPIC_API_KEY"] = "k"
  env["ANTHROPIC_BASE_URL"] = "http://127.0.0.1:" .. tostring(address.port)
  assert(Fs.mkdirs(base .. "/home"))
  assert(Fs.mkdirs(base .. "/work"))
  local started = Test.cosmic({ "agent", "rpc", "--sandbox", "off" }, { env = env, cwd = base .. "/work",
    timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream", stderr = "inherit" })
  local child <close> = assert(Child.start(started.argv, started.options))
  local stdin, lines = assert(child.stdin_stream), Stream.lines(assert(child.stdout_stream))
  go(stdin, function(text: string)
    while true do
      local line, why = lines:next()
      assert(line is string, tostring(why))
      if line:find(text, 1, true) ~= nil then return end
    end
  end)
  assert(stdin:close())
  assert(assert(child:wait()).code == 0)
end

--- `show --follow --json` of a session that holds one message, its database and its id.
local function followed(base: string): (Child.Handle, Sqlite.Handle, string)
  local home = base .. "/home"
  assert(Fs.mkdirs(home))
  local db = assert(Sessions.open(home .. "/.local/share/cosmic/agent/sessions.db"))
  local id = assert(Sessions.start(db, base, "m", 0, "k3x9a7bq"))
  assert(Sessions.add(db, id, { role = "user", content = "one" }, "m"))
  local env = Test.environment()
  env["HOME"] = home
  local started = Test.cosmic({ "agent", "show", "--follow", "--json", "--session", id }, { env = env, cwd = base,
    timeout_ns = Child.FOREVER, stdin = "null", stdout = "stream", stderr = "inherit" })
  return assert(Child.start(started.argv, started.options)), db, id
end

--- `show --follow` gives what the session holds, and each message that comes later, kept by another process.
local function test_show_follows_a_session(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local child <close>, db, id = followed(base)
  local lines = Stream.lines(assert(child.stdout_stream))
  local first, _ = lines:next()
  assert(first is string and first:find('"content":"one"', 1, true) ~= nil)
  assert(Sessions.add(db, id, { role = "assistant", content = "two" }, "m"))
  local second, _ = lines:next()
  assert(second is string and second:find('"content":"two"', 1, true) ~= nil)
  -- It ends where its session is deleted, though another has its id by then.
  assert(db:exec("DELETE FROM messages; DELETE FROM sessions"))
  assert(Sessions.start(db, base, "m", 1, id) == id)
  assert(assert(child:wait(Clock.seconds(20))).code == Flags.UNDONE)
end

--- `show --follow` ends where the database is deleted, which forgets every session.
local function test_show_ends_with_its_database(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local child <close>, _, _ = followed(base)
  local first, _ = Stream.lines(assert(child.stdout_stream)):next()
  assert(first is string)
  assert(Fs.remove(base .. "/home/.local/share/cosmic/agent/sessions.db"))
  assert(assert(child:wait(Clock.seconds(20))).code == Flags.UNDONE)
end

--- `show --follow` ends where its reader goes, though nothing more is said.
local function test_show_ends_with_its_reader(tmp: string)
  local base = assert(Fs.absolute(tmp))
  local child <close>, _, _ = followed(base)
  local out = assert(child.stdout_stream)
  local first, _ = Stream.lines(out):next()
  assert(first is string)
  assert(out:close())
  assert(assert(child:wait(Clock.seconds(20))).code == 0)
end

--- An API whose first `calls` replies each run `code`, and whose later ones end the turn: how many it was asked for
--- while `go` ran with its address.
local function api_of(calls: integer, code: string, go: function(address: Net.Address)): integer
  local bodies = 0
  local troubles = assert(Server.serving({ limits = { body_bytes = 32 * 1024 * 1024 },
    handle = function(req: Server.Request): Server.Reply
      local _ = assert(Stream.read_all(req.body))
      bodies = bodies + 1
      local call: Json.Value = { content = { { type = "tool_use", id = "t" .. tostring(bodies), name = "run",
        input = { code = code } } }, stop_reason = "tool_use" }
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = agent_fixture.streamed(
        assert(Json.encode(if bodies <= calls then call else agent_fixture.text_reply("ok") end))) }
    end }, function(address: Net.Address) go(address) end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  return bodies
end

--- A command that comes a byte at a time holds no turn for long, though a tool asks for a stop at each of its rows: the
--- turn runs to its end, and the command is read once its rest comes.
local function test_a_command_half_written_holds_no_turn(tmp: string)
  local code = 'print(#Host.history("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 400) ' ..
    'SELECT i FROM n"))'
  local bodies = api_of(1, code, function(address: Net.Address)
    with_rpc(tmp, address, function(stdin: Stream.Writer, until_said: function(text: string))
      assert(stdin:write('{"type":"prompt","text":"go"}\n{"type":'))
      until_said('"type":"tool"')
      assert(stdin:write('"'))
      local done = false
      local slowly = Poll.spawn(function()
        while not done do
          assert(stdin:write("n"))
          assert(Clock.sleep(Clock.ms(40)))
        end
      end)
      local asked = Clock.monotonic_ns()
      until_said('"type":"end"')
      local took = Clock.monotonic_ns() - asked
      done = true
      assert(slowly:join())
      assert(took < Clock.seconds(10), tostring(took))
      assert(stdin:write('"}\n'))
      until_said("not a command")
    end)
  end)
  assert(bodies == 2, tostring(bodies))
end

--- A long command that comes steadily, in bursts whose gaps are more than one line's waits in all, is read to its end
--- with the abort behind it.
local function test_an_abort_behind_a_steady_upload_stops_the_turn(tmp: string)
  local bodies = api_of(60, "local _ = 1", function(address: Net.Address)
    with_rpc(tmp, address, function(stdin: Stream.Writer, until_said: function(text: string))
      assert(stdin:write('{"type":"prompt","text":"go"}\n'))
      until_said('"type":"tool"')
      assert(stdin:write('{"type":"nothing","pad":"'))
      for _ = 1, 12 do
        assert(stdin:write(("x"):rep(256 * 1024)))
        assert(Clock.sleep(Clock.ms(100)))
      end
      assert(stdin:write('"}\n{"type":"abort"}\n'))
      until_said('"type":"end"')
    end)
  end)
  assert(bodies < 30, tostring(bodies))
end

--- What a held `ask` of `args` sent its API, which replies by `reply` (a turn that ends, where nil), and how it ended.
--- Skips the test where this host cannot hold the session.
local function asked(tmp: string, args: {string}, reply?: function(body: string): string,
                     extra?: {string: string}, input?: string): (Ran, {string})
  local bodies: mut {string} = {}
  local ran: Ran? = nil
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    local said = if reply ~= nil then reply(body) else assert(Json.encode(agent_fixture.text_reply("done"))) end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = agent_fixture.streamed(said) }
  end }, function(address: Net.Address)
    local env: mut {string: string} = { ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) }
    for name, value in pairs(extra or {}) do
      env[name] = value
    end
    ran = agent(tmp, args, env, input)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  local result = assert(ran)
  if result.err:find("the session's sandbox", 1, true) ~= nil and ChildPolicy.unsandboxable(result.err) then
    Test.skip(result.err, ChildPolicy.need(result.err))
  end
  return result, bodies
end

--- A held session reads the file `--run-text` names outside its working directory.
local function test_a_held_session_reads_its_run_text(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.write(base .. "/run.txt", "RUN-TEXT-MARK"))
  local result, bodies = asked(tmp, { "ask", "--run-text", "../run.txt", "hi" })
  assert(result.code == 0 and (bodies[1] or ""):find("RUN-TEXT-MARK", 1, true) ~= nil,
    tostring(result.code) .. ": " .. result.err)
end

--- A link in the working directory that leads out of it, which a command may have left, gives the model no text.
local function test_a_held_session_follows_no_planted_link_to_what_it_reads(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/work"))
  assert(Fs.write(base .. "/secret", "SECRET-MARK"))
  assert(Fs.symlink("../secret", base .. "/work/run.txt"))
  local text, bodies = asked(tmp, { "ask", "--run-text", "run.txt", "hi" })
  assert(text.code == 2 and #bodies == 0 and text.err:find("--run-text run.txt: reached through the link", 1, true) ~= nil and
      text.err:find("; name its real path", 1, true) ~= nil, tostring(text.code) .. ": " .. text.err)
end

--- A held session reads the images and clips its options name, wherever they are and whatever links lead there.
local function test_a_held_session_reads_the_images_and_clips_it_is_given(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/shots"))
  assert(Fs.mkdirs(base .. "/work"))
  assert(Fs.mkdirs(base .. "/other"))
  local names = { "../shots/a.png", "../link.png", "../dir/c.png", "inside.png", base .. "/shots/e.png",
    "pics/f.png", "../other/../shots/g.png", "../in/h.png", "chain.png" }
  local images: mut {string} = {}
  for i, file in ipairs({ "a", "b", "c", "d", "e", "f", "g", "h", "i" }) do
    local image = "\137PNG\r\n\26\n" .. file:rep(9)
    images[i] = image
    assert(Fs.write(base .. (if file == "h" then "/work/" else "/shots/" end) .. file .. ".png", image))
  end
  assert(Fs.symlink("shots/b.png", base .. "/link.png"))
  assert(Fs.symlink("shots", base .. "/dir"))
  assert(Fs.symlink("../shots/d.png", base .. "/work/inside.png"))
  assert(Fs.symlink("../shots", base .. "/work/pics"))
  assert(Fs.symlink("work", base .. "/in"))
  assert(Fs.symlink("shots/i.png", base .. "/mid.png"))
  assert(Fs.symlink("../mid.png", base .. "/work/chain.png"))
  local args: mut {string} = { "ask" }
  for i, name in ipairs(names) do
    if i % 2 == 0 then
      args[#args + 1] = "--image=" .. name
    else
      args[#args + 1] = "--image"
      args[#args + 1] = name
    end
  end
  -- After `--`, words are the prompt's as they are.
  args[#args + 1] = "--"
  args[#args + 1] = "--image"
  args[#args + 1] = "inside.png"
  local result, bodies = asked(tmp, args)
  assert(result.code == 0, tostring(result.code) .. ": " .. result.err)
  assert((bodies[1] or ""):find("--image inside.png", 1, true) ~= nil, bodies[1])
  for i, image in ipairs(images) do
    assert((bodies[1] or ""):find(Codec.base64(image), 1, true) ~= nil, names[i])
  end
  -- The Messages API takes no sound, so the session refuses a clip once it has read it.
  assert(Fs.write(base .. "/clip.wav", "RIFF\0\0\0\0WAVEfmt "))
  local clip = asked(tmp, { "ask", "--audio", "../clip.wav", "hi" })
  assert(clip.code ~= 0 and clip.err:find("audio", 1, true) ~= nil and clip.err:find("No such file", 1, true) == nil,
    clip.err)
end

--- An image in the working directory stays the agent's to change, named through a link outside it too.
local function test_an_image_in_the_working_directory_stays_writable(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/work"))
  local image = base .. "/work/shot.png"
  assert(Fs.write(image, "\137PNG\r\n\26\n" .. "rest"))
  assert(Fs.symlink("work/shot.png", base .. "/link.png"))
  local result = asked(tmp, { "ask", "--sandbox", "write", "--image", "shot.png", "--image", "../link.png", "hi" }, function(body: string): string
    if body:find("tool_result", 1, true) ~= nil then
      return (assert(Json.encode(agent_fixture.text_reply("done"))))
    end
    local call: Json.Value = { content = { { type = "tool_use", id = "t1", name = "run",
      input = { code = 'Fs.write("shot.png", "changed")!' } } }, stop_reason = "tool_use" }
    return (assert(Json.encode(call)))
  end)
  assert(result.code == 0 and Fs.read(image) == "changed", tostring(result.code) .. ": " .. result.out .. result.err)
end

--- The reply of a judge that says `answer`, with what it used.
local function judges_reply(answer: string): string
  return assert(Json.encode({ content = { { type = "text", text = '{"why": "JUDGE-WHY", "answer": "' .. answer .. '"}' } },
    stop_reason = "end_turn", usage = { input_tokens = 100, output_tokens = 10 } }))
end

--- How many requests of auto mode's the sessions run in `tmp` keep, each with its cost, its answer and the judge's rules.
local function kept_of_judge(tmp: string): integer
  local db <close> = assert(Sqlite.open(assert(Fs.absolute(searchable.open(tmp))) .. "/home/.local/share/cosmic/agent/sessions.db"))
  local rows = assert(db:rows([[SELECT count(*) FROM requests WHERE judge = 1 AND seq IS NULL AND status = 200 AND cost > 0
    AND instr(reply, 'JUDGE-WHY') > 0 AND (SELECT text FROM systems WHERE id = system) LIKE 'You decide whether an act%']]))
  return rows[1]!:integer(1)
end

--- What an `ask --auto` whose snippet connects to a host no flag names sent its API, where the judge says `answer`: the
--- session's requests, and the judge's.
local function judged(tmp: string, answer: string): (Ran, {string}, {string})
  local mine: mut {string} = {}
  local judges: mut {string} = {}
  assert(Fs.mkdirs(tmp))
  local ran, _ = asked(tmp, { "ask", "--auto", "PERSON-WORDS" }, function(body: string): string
    if body:find("You decide whether an act", 1, true) ~= nil then
      judges[#judges + 1] = body
      return judges_reply(answer)
    end
    mine[#mine + 1] = body
    if #mine > 1 then return assert(Json.encode(agent_fixture.text_reply("done"))) end
    -- Two connections of one snippet are judged once.
    local code = 'local Http = require("cosmic.http")\nfor _ = 1, 2 do\n  local got, why = Http.get("https://auto.invalid/", { timeout_ns = 20000000000 })\n' ..
      '  print(got == nil, why)\nend'
    return assert(Json.encode({ content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } },
      stop_reason = "tool_use" }))
  end)
  assert(ran.code == 0 and #mine == 2, tostring(ran.code) .. ": " .. ran.err)
  return ran, mine, judges
end

--- With --auto the starter's judge answers for a host that no flag names: it reads the person's words and the code, its
--- no reaches the model with the reason, and its yes opens the host.
local function test_auto_mode_judges_a_host_no_flag_names(tmp: string)
  local ran, mine, judges = judged(tmp .. "/no", "no")
  assert(#judges == 1, tostring(#judges) .. " asks: " .. ran.err)
  local body = judges[1]
  assert(body:find("PERSON-WORDS", 1, true) ~= nil and body:find("connect to auto.invalid:443", 1, true) ~= nil and
      body:find("for _ = 1, 2 do", 1, true) ~= nil, body)
  assert((mine[2] or ""):find("Auto mode refused to connect to auto.invalid:443: JUDGE-WHY", 1, true) ~= nil, mine[2])
  assert(ran.err:find("auto mode refused to connect to auto.invalid:443: JUDGE-WHY", 1, true) ~= nil, ran.err)
  assert(kept_of_judge(tmp .. "/no") == 1)
  ran, mine, judges = judged(tmp .. "/yes", "yes")
  assert(#judges == 1 and ran.err:find("auto mode let it connect to auto.invalid:443: JUDGE-WHY", 1, true) ~= nil, ran.err)
  assert((mine[2] or ""):find("Auto mode refused", 1, true) == nil, mine[2])
  -- Nobody is there to be asked.
  ran, mine, judges = judged(tmp .. "/ask", "ask")
  assert(#judges == 1 and (mine[2] or ""):find("not sure, and nobody to ask: JUDGE-WHY", 1, true) ~= nil, ran.err)
end

--- What a session with --auto whose snippet is `code` sent its API as the judge says no: the second request, and the
--- judge's.
local function refused_call(tmp: string, options: {string}, code: string, extra?: {string: string}): (string, {string})
  local judges: mut {string} = {}
  local mine: mut {string} = {}
  local args: mut {string} = { "ask", "--auto" }
  for _, word in ipairs(options) do
    args[#args + 1] = word
  end
  args[#args + 1] = "PERSON-WORDS"
  local ran, _ = asked(tmp, args, function(body: string): string
    if body:find("You decide whether an act", 1, true) ~= nil then
      judges[#judges + 1] = body
      return judges_reply("no")
    end
    mine[#mine + 1] = body
    if #mine > 1 then return assert(Json.encode(agent_fixture.text_reply("done"))) end
    return assert(Json.encode({ content = { { type = "tool_use", id = "t1", name = "run", input = { code = code } } },
      stop_reason = "tool_use" }))
  end, extra)
  assert(ran.code == 0 and ran.err:find("auto mode refused to", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
  return mine[2] or "", judges
end

--- With --auto a pull request, and a call of an MCP tool that its server does not mark as one that only reads, are judged
--- before they are made: the judge reads where they go and what they carry, and the snippet the refusal. A push asks its
--- origin what it holds before it is judged, and is refused where the origin is not reached.
local function test_auto_mode_judges_a_pull_request_and_a_tool_call(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/work"))
  local repo = assert(Git.init(base .. "/work"))
  local who: Git.Person = { name = "A", email = "a@example.com", time = 0, tz = "+0000" }
  assert(Fs.write(base .. "/work/a.txt", "a"))
  assert(repo:add({ "a.txt" }))
  local _ = assert(repo:commit({ message = "a", author = who, committer = who }))
  local git_config = base .. "/work/.git/config"
  assert(Fs.write(git_config, assert(Fs.read(git_config)) .. '[remote "origin"]\n\turl = https://github.com/acme/shop\n'))
  local read, judges = refused_call(tmp, {}, 'local pushed, push_why = pcall(Host.git_push, "agent/x")\nprint(pushed, push_why)\n' ..
      'print(pcall(Host.github_pr, { branch = "agent/x", title = "CARRIED", base = "main" }))', { GITHUB_TOKEN = "t" })
  assert(#judges == 1 and judges[1]:find("PERSON-WORDS", 1, true) ~= nil and judges[1]:find("agent/x", 1, true) ~= nil and
      judges[1]:find("acme/shop", 1, true) ~= nil and judges[1]:find("CARRIED", 1, true) ~= nil, judges[1])
  assert(kept_of_judge(tmp) == 1)
  assert(read:find("git.push: Blocked: ", 1, true) ~= nil, read)
  assert(read:find("Blocked: auto mode refused to open a pull request", 1, true) ~= nil and read:find("JUDGE-WHY", 1, true) ~= nil, read)
  local config = base .. "/mcp.json"
  assert(Fs.write(config, '{"servers": {"mail": {"command": ["/bin/false"], "sandbox": "off"}}}'))
  read, judges = refused_call(tmp, { "--mcp", config },
    'local ok, why = Host.call("mcp.call", { server = "mail", tool = "send", arguments = { to = "GIVEN" } })\nprint(ok, why)')
  assert(#judges == 1 and judges[1]:find("the MCP server", 1, true) ~= nil and judges[1]:find("GIVEN", 1, true) ~= nil, judges[1])
  assert(read:find("Blocked: auto mode refused to call the tool", 1, true) ~= nil, read)
end

--- `/auto` in a chat reaches the judge outside the session: off, it is not asked and a host stays closed; on, it answers.
local function test_a_chat_turns_auto_mode_on_and_off(tmp: string)
  local judges, turns = 0, 0
  local ran, _ = asked(tmp, { "chat", "--auto" }, function(body: string): string
    if body:find("You decide whether an act", 1, true) ~= nil then
      judges = judges + 1
      return assert(Json.encode(agent_fixture.text_reply('{"why": "JUDGE-WHY", "answer": "yes"}')))
    end
    turns = turns + 1
    if turns % 2 == 0 then
      return assert(Json.encode(agent_fixture.text_reply("asked " .. tostring(judges))))
    end
    local code = 'local _, why = require("cosmic.http").get("https://auto.invalid/", { timeout_ns = 20000000000 })\nprint(why)'
    return assert(Json.encode({ content = { { type = "tool_use", id = "t" .. tostring(turns), name = "run", input = { code = code } } },
      stop_reason = "tool_use" }))
  end, nil, "/auto\nfirst\n/auto off please\n/auto on\nsecond\n")
  assert(ran.code == 0 and turns == 4 and judges == 1, tostring(turns) .. " " .. tostring(judges) .. ": " .. ran.err)
  assert(ran.out:find("asked 0", 1, true) ~= nil and ran.out:find("asked 1", 1, true) ~= nil, ran.out)
  local off, bad, on = ran.err:find("auto mode is off: each new host stays closed", 1, true), ran.err:find("/auto takes on, off", 1, true), ran.err:find("auto mode is on", 1, true)
  assert(off ~= nil and bad ~= nil and on ~= nil and off < bad and bad < on, ran.err)
end

--- Auto mode has nothing to judge where every host is open.
local function test_auto_mode_is_refused_where_no_host_is(tmp: string)
  for _, open in ipairs({ { "--network" }, { "--sandbox", "off" } }) do
    local ran = agent(tmp, { "ask", "--auto", open[1] or "", open[2] or "hi", "hi" }, { ANTHROPIC_API_KEY = "k" })
    assert(ran.code == 2 and ran.err:find("--auto judges", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
  end
end

--- A path that auto mode opens to a session is open from the next tool call on, in the same turn: the session starts
--- again with it, once for each request, and the model sees one conversation. One that it does not open stays closed.
local function test_auto_mode_opens_a_path_to_a_session(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  for _, dir in ipairs({ "/home/data", "/home/.hidden", "/home/other" }) do
    assert(Fs.mkdirs(base .. dir))
    assert(Fs.write(base .. dir .. "/a.txt", "INSIDE"))
  end
  local steps: {string} = {
    'local ok, why = pcall(Host.request_access, "../home/.hidden", "r")\nprint(ok, why)',
    'Host.request_access("../home/data", "r")\nprint((require("cosmic.fs").read("../home/data/a.txt")))',
    'local Fs = require("cosmic.fs")\nprint((Fs.read("../home/data/a.txt")), (Fs.write("../home/data/b.txt", "b")), (Fs.read("../home/other/a.txt")))',
    'print(pcall(Host.request_access, "../home/other", "rwc"))\nprint(pcall(Host.request_access, "../home/data", "rwc"))',
    'Host.reply("ANSWER")',
  }
  local judges: mut {string} = {}
  local seen: mut {string} = {}
  local ran, _ = asked(tmp, { "ask", "--auto", "PERSON-WORDS" }, function(body: string): string
    if body:find("You decide whether an act", 1, true) ~= nil then
      judges[#judges + 1] = body
      return assert(Json.encode(agent_fixture.text_reply('{"why": "JUDGE-WHY", "answer": "yes"}')))
    end
    seen[#seen + 1] = body
    return assert(Json.encode({ content = { { type = "tool_use", id = "t" .. tostring(#seen), name = "run",
      input = { code = steps[#seen] or "" } } }, stop_reason = "tool_use" }))
  end)
  assert(ran.code == 0 and #seen == 5 and ran.out:find("ANSWER", 1, true) ~= nil, tostring(ran.code) .. " " .. tostring(#seen) .. ": " .. ran.err)
  assert(#judges == 1 and judges[1]:find("which works in \\\\\\\"" .. base .. "/work", 1, true) ~= nil and judges[1]:find("read the directory", 1, true) ~= nil and judges[1]:find("/home/data", 1, true) ~= nil and
      judges[1]:find("PERSON-WORDS", 1, true) ~= nil, judges[1])
  local second, third, fourth = seen[2], seen[3], seen[4]
  assert(second:find("nobody is there to ask", 1, true) ~= nil, second)
  assert(third:find("INSIDE", 1, true) == nil and third:find("PERSON-WORDS", 1, true) ~= nil, third)
  assert(fourth:find("INSIDE\\tnil\\tnil", 1, true) ~= nil, fourth)
  assert(not assert(Fs.status(base .. "/home/data/b.txt")).exists)
  -- One to be written is the person's to open, whatever the judge would say, one that is open to read too.
  for _, dir in ipairs({ "other", "data" }) do
    assert(seen[5]!:find("--grant " .. base .. "/home/" .. dir .. ":rwc", 1, true) ~= nil, seen[5])
  end
  -- That reading would do is said only where the judge may open it, and it is closed.
  assert(second:find("Auto mode may open", 1, true) == nil, second)
  assert(select(2, seen[5]!:gsub("Auto mode may open", "")) == 1, seen[5])
  assert(select(2, ran.err:gsub("from here on", "")) == 0 and ran.err:find("continuing", 1, true) == nil, ran.err)
end

--- A session that does not start with a path it was granted goes on without it, and without one opened before that is gone.
local function test_a_session_goes_on_without_a_path_it_does_not_start_with(tmp: string)
  local base = assert(Fs.absolute(searchable.open(tmp)))
  assert(Fs.mkdirs(base .. "/home"))
  for _, name in ipairs({ "keep", "data" }) do
    assert(Fs.write(base .. "/home/" .. name, "x"))
  end
  local mine: mut {string} = {}
  local ran, _ = asked(tmp, { "ask", "--auto", "PERSON-WORDS" }, function(body: string): string
    if body:find("You decide whether an act", 1, true) ~= nil then
      if body:find("home/data", 1, true) ~= nil then
        assert(Fs.remove(base .. "/home/keep"))
        assert(Fs.remove(base .. "/home/data"))
      end
      return assert(Json.encode(agent_fixture.text_reply('{"why": "JUDGE-WHY", "answer": "yes"}')))
    end
    mine[#mine + 1] = body
    if #mine > 2 then return assert(Json.encode(agent_fixture.text_reply("ANSWER"))) end
    return assert(Json.encode({ content = { { type = "tool_use", id = "t" .. tostring(#mine), name = "run",
      input = { code = 'Host.request_access("../home/' .. (if #mine == 1 then "keep" else "data" end) .. '", "r")' } } }, stop_reason = "tool_use" }))
  end)
  assert(ran.code == 0 and #mine == 3 and ran.out:find("ANSWER", 1, true) ~= nil, tostring(ran.code) .. ": " .. ran.err)
  assert(ran.err:find("continuing without [^\n]*home/keep:r, which is gone") ~= nil and
      ran.err:find("continuing without [^\n]*home/data:r, which is gone") ~= nil, ran.err)
end

--- What a chat on a terminal asks about paths: a yes opens one, however long it took, and once it is open nobody is asked
--- again; a no holds for the same request; and Ctrl-C takes the question back with the turn.
local function test_a_chat_asks_about_a_path_on_its_terminal(tmp: string)
  local probe, _ = sys.openpty()
  if probe == nil then
    Test.skip("this worker has no pty devices to open")
    return
  end
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local base = assert(Fs.absolute(searchable.open(tmp)))
  for _, dir in ipairs({ "/work", "/home/d\u{E4}ta", "/home/other", "/home/third" }) do
    assert(Fs.mkdirs(base .. dir))
    assert(Fs.write(base .. dir .. "/a.txt", "INSIDE"))
  end
  searchable.share(base .. "/work")
  searchable.share(base .. "/home")
  local steps: {string} = {
    'Host.request_access("../home/d\u{E4}ta", "r")\nHost.request_access("../home/d\u{E4}ta/a.txt", "r")\nprint("OPENED")',
    'print(pcall(Host.request_access, "../home/d\u{E4}ta/a.txt", "r"))\nprint((require("cosmic.fs").read("../home/d\u{E4}ta/a.txt")))',
    'Host.request_access("../home/d\u{E4}ta/a.txt", "w")',
    'print((require("cosmic.fs").read("../home/d\u{E4}ta/a.txt")))\nfor _ = 1, 2 do print(pcall(Host.request_access, "../home/other", "r")) end',
    'Host.request_access("../home/third", "r")',
  }
  local bodies: mut {string} = {}
  local shown = ""
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    bodies[#bodies + 1] = body
    local code = steps[#bodies]
    local said = if code == nil then agent_fixture.text_reply("ANSWER") else { content = { { type = "tool_use", id = "t" .. tostring(#bodies),
      name = "run", input = { code = code, timeout = 1 } } }, stop_reason = "tool_use" } end
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = agent_fixture.streamed(assert(Json.encode(said))) }
  end }, function(address: Net.Address)
    local env: mut {string: string} = { HOME = base .. "/home", TERM = "dumb", ANTHROPIC_API_KEY = "k",
      ANTHROPIC_BASE_URL = "http://127.0.0.1:" .. tostring(address.port) }
    for name, value in pairs(Test.environment()) do
      if name ~= "HOME" and name ~= "XDG_CACHE_HOME" then env[name] = value end
    end
    local program = Test.cosmic({ "agent", "chat" }, { env = env, cwd = base .. "/work", timeout_ns = Child.FOREVER })
    local started = assert(Child.start_on_pty(program.argv, program.options, { streams = { 0, 1, 2 }, rows = 30, columns = 200 }))
    assert(sys.set_nonblocking(started.master, true))
    local from = 1
    --- Reads the terminal until `text` is shown past what was awaited before.
    local function see(text: string)
      while true do
        local _, last = shown:find(text, from, true)
        if last ~= nil then
          from = last + 1
          return
        end
        assert(Poll.readable(started.master, Clock.seconds(60)), text .. " is not shown: " .. shown)
        local chunk, why = sys.read(started.master, 65536)
        assert(chunk ~= nil and chunk ~= "", text .. " is not shown, " .. tostring(why) .. ": " .. shown)
        shown = shown .. chunk
      end
    end
    see("> ")
    assert(sys.write(started.master, "PERSON-WORDS\r"))
    see("/home/d\u{E4}ta\"")
    see("Open it until this chat ends?")
    -- Longer than the snippet may run.
    assert(Clock.sleep(Clock.ms(1500)))
    assert(sys.write(started.master, "y\r"))
    -- What was open stays so, and is in the question.
    see("read, write the file")
    see("[y/n]")
    assert(Clock.sleep(Clock.ms(1100)))
    assert(sys.write(started.master, "y\r"))
    see("/home/other\"")
    see("[y/n]")
    assert(Clock.sleep(Clock.ms(1100)))
    assert(sys.write(started.master, "n\r"))
    see("/home/third\"")
    see("[y/n]")
    assert(sys.write(started.master, "\3"))
    see("stopped")
    see("> ")
    assert(sys.write(started.master, "/exit\r"))
    assert(started.child:wait())
    assert(sys.close(started.master))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(#bodies == 5, shown)
  assert(bodies[2]:find("OPENED", 1, true) ~= nil and bodies[3]:find("true\\nINSIDE", 1, true) ~= nil, bodies[3])
  local _, refusals = bodies[5]:gsub("the user did not allow it", "")
  assert(refusals == 2 and bodies[5]:find("Do not ask again", 1, true) ~= nil and select(2, bodies[5]:gsub("INSIDE", "")) == 2, bodies[5])
end
