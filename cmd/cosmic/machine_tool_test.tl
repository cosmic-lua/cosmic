--- `cosmic machine` as a client has it: a process that takes requests and tells what happens. They declare `tool`, as the
--- programs that a machine runs are cosmic.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local EVENT <const> = Shape.record_of("cosmic.machine.Event")

--- A machine and its client's ends.
local class Client
  child: Child.Handle
  lines: Stream.Lines
  --- What each program wrote, by its id and where it wrote it.
  said: mut {string: string}

  function ask(self, request: Machine.Request)
    assert(assert(self.child.stdin_stream):write(assert(Json.encode_any(request)) .. "\n"))
  end
  function types(self, id: string, text: string)
    self:ask({ id = id, input = Codec.base64(text) })
  end
  --- The next event, whose output it keeps.
  function hear(self): Machine.Event
    local line, why = self.lines:next()
    if line == nil then error(why) end
    assert(line ~= false, "the machine ended")
    local event = assert(Shape.decode_into(line, EVENT.spec))
    local output = event.output
    if output ~= nil then
      local at = event.id .. ":" .. tostring(event.fd)
      self.said[at] = (self.said[at] or "") .. assert(Codec.unbase64(output))
    end
    return event
  end
  --- Hears until `text` is in what `id` wrote to `fd`.
  function until_said(self, id: string, fd: integer, text: string)
    while (self.said[id .. ":" .. tostring(fd)] or ""):find(text, 1, true) == nil do
      local event = self:hear()
      assert(event.exit == nil or event.id ~= id, "it ended with " .. (self.said[id .. ":" .. tostring(fd)] or "nothing"))
    end
  end
  --- The status that the program `id` ends with.
  function status(self, id: string): integer
    while true do
      local event = self:hear()
      if event.id == id and event.exit ~= nil then return event.exit end
    end
  end
  function __close(self)
    local _, _ = self.child:close()
  end
end

local function machine(tmp: string, ...: string): Client
  local started = Test.cosmic({ "machine", ... }, { cwd = tmp, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
  local child = assert(Child.start(started.argv, started.options))
  return { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
end

--- A file that a shell writes is checked and run, in the machine's directory, and each program ends with its own status.
local function test_a_client_writes_checks_and_runs_a_program(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "sh", start = { words = { "sh", "-c", "cat > hello.tl" } } })
  client:types("sh", 'print("hello " .. 6 * 7 .. "")\n')
  client:ask({ id = "sh", eof = true })
  assert(client:status("sh") == 0)
  assert(assert(Fs.read(tmp .. "/hello.tl")) == 'print("hello " .. 6 * 7 .. "")\n')
  client:ask({ id = "bad", start = { words = { "check", "hello.tl" } } })
  assert(client:status("bad") ~= 0)
  assert(Fs.write(tmp .. "/hello.tl", 'print("hello " .. tostring(6 * 7))\n'))
  client:ask({ id = "run", start = { words = { "hello.tl" } } })
  assert(client:status("run") == 0)
  assert(client.said["run:1"] == "hello 42\n")
end

--- The files of a machine with a disk are in one file, which another machine goes on with. A program that is built there
--- runs, and has them too.
local function test_a_machine_keeps_its_files_on_its_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  do
    -- A git of the system, which does not see the disk.
    assert(Fs.mkdirs(tmp .. "/sys"))
    assert(Fs.write(tmp .. "/sys/git", "#!/none\n", 0x1ed))
    local client <close> = machine(tmp, "disk.db")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "pwd; mkdir -p bin p/cmd/made; cat > p/cmd/made/main.tl; cd p && cosmic build --host cmd/made -o ~/bin; cd; git init r && ls -A r" }, env = { PATH = "/machine/bin:" .. tmp .. "/sys:" .. (Env.read("PATH") or "") } } })
    client:types("sh", 'local Fs = require("cosmic.fs")\nreturn function(): integer assert(Fs.write("wrote", "by it")) return 0 end\n')
    client:ask({ id = "sh", eof = true })
    local built = client:status("sh")
    assert(built == 0, client.said["sh:2"])
    assert(client.said["sh:1"]!:sub(1, 9) == "/machine\n")
    -- That is `cosmic git`.
    assert(client.said["sh:1"]!:sub(-6) == "\n.git\n", client.said["sh:1"])
  end
  assert(Fs.stat(tmp .. "/p") == nil)
  local client <close> = machine(tmp, "disk.db")
  client:ask({ id = "sh", start = { words = { "sh", "-c", "made && cat wrote" } } })
  assert(client:status("sh") == 0, client.said["sh:2"])
  assert(client.said["sh:1"] == "by it")
end

--- Only the machine opens its disk. A program sees what another one changes, uses a database there, and finds the files as they
--- were. A second machine is refused.
local function test_a_machine_alone_opens_its_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  for _, key in ipairs({ "", ("k"):rep(32) }) do
    local words = if key == "" then { "machine", "disk.db" } else { "machine", "--encrypted", "locked.db" } end
    local client <close> = machine(tmp, table.unpack(words, 2))
    assert(assert(client.child.stdin_stream):write(key))
    client:ask({ id = "sh", start = { words = { "sh", "-c",
      "mount /dev/machine/dump /n/dump; mkdir .cache; echo made > .cache/again; echo one > note; kept=$({ echo /machine/note >&0; cat; } <> /n/dump/new); echo two > note; " ..
        "cat /n/dump/$kept note; cat /n/dump/${kept%/note}/.cache/again 2>/dev/null || echo not kept; " ..
        "cat > db.tl; cosmic db.tl; cosmic db.tl; ls" } } })
    client:types("sh", [[
local Sqlite = require("cosmic.sqlite")
local db <close> = assert(Sqlite.open("own.db", { writable = true }))
assert(db:exec("CREATE TABLE IF NOT EXISTS t (n INTEGER); INSERT INTO t VALUES (1)"))
print(tostring(assert(db:one("SELECT count(*) FROM t")):integer(1)))
]])
    client:ask({ id = "sh", eof = true })
    assert(client:status("sh") == 0, client.said["sh:2"])
    assert(client.said["sh:1"] == "one\ntwo\nnot kept\n1\n2\ndb.tl\nnote\nown.db\n", client.said["sh:1"])
    local second = Test.cosmic(words, { cwd = tmp, input = key, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local refused = assert(Child.run(second.argv, second.options))
    assert(refused.code ~= 0 and refused.stderr!:find("another program has the volume open", 1, true) ~= nil, refused.stderr)
  end
end

--- An encrypted disk is opened by the key ahead of the first request, and its programs have the files.
local function test_a_key_ahead_of_the_requests_opens_an_encrypted_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local key = string.rep("\n\0k{", 8)
  for _, line in ipairs({ "echo secret > note", "cat note" }) do
    local client <close> = machine(tmp, "--encrypted", "disk.db")
    -- In two pieces, the second with a request, and a pause in which the machine reads the first.
    assert(assert(client.child.stdin_stream):write(key:sub(1, 7)))
    assert(Clock.sleep(Clock.ms(500)))
    local request: Machine.Request = { id = "sh", start = { words = { "sh", "-c", line } } }
    assert(assert(client.child.stdin_stream):write(key:sub(8) .. assert(Json.encode_any(request)) .. "\n"))
    assert(client:status("sh") == 0, client.said["sh:2"])
    if line == "cat note" then assert(client.said["sh:1"] == "secret\n") end
  end
  assert(assert(Fs.read(tmp .. "/disk.db")):sub(1, 6) ~= "SQLite")
end

--- Another key than that of the disk, a part of one and none are refused, and so is one for a disk that is not encrypted.
local function test_a_wrong_key_is_refused(tmp: string)
  local key = string.rep("\n\0k{", 8)
  assert(assert(Volume.open(tmp .. "/disk.db", { key = key })):close())
  assert(assert(Volume.open(tmp .. "/plain.db")):close())
  local function refused(words: {string}, input: string, why: string)
    local started = Test.cosmic(words, { cwd = tmp, input = input, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local result = assert(Child.run(started.argv, started.options))
    assert(result.code ~= 0 and result.stderr!:find(why, 1, true) ~= nil, result.stderr)
    assert(result.stdout == "")
  end
  refused({ "machine", "--encrypted", "disk.db" }, string.rep("x", 32), "encrypted with another key")
  refused({ "machine", "--encrypted", "disk.db" }, "short", "no key of the disk")
  refused({ "machine", "disk.db" }, "", "no key was given")
  refused({ "machine", "--encrypted", "plain.db" }, key, "not an encrypted database")
  refused({ "machine", "--encrypted" }, key, "--encrypted needs the file")
end

--- Two outputs come apart, but for a terminal, which has both in their order.
local function test_a_terminal_has_one_output(tmp: string)
  local client <close> = machine(tmp)
  local words = { "sh", "-c", "echo $WHO; echo err >&2; echo c; exit 3" }
  client:ask({ id = "a", start = { words = words, env = { WHO = "one" } } })
  assert(client:status("a") == 3)
  assert(client.said["a:1"] == "one\nc\n")
  assert(client.said["a:2"] == "err\n")
  client:ask({ id = "a", start = { words = words, env = { WHO = "two" }, terminal = true } })
  assert(client:status("a") == 3)
  assert(client.said["a:1"] == "one\nc\ntwo\nerr\nc\n")
end

--- Ctrl-C ends what a shell runs, and the shell goes on; two programs run at once.
local function test_a_signal_ends_the_line_and_not_the_shell(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "sh", start = { words = { "sh", "-i" }, terminal = true } })
  client:types("sh", "echo begun; cosmic sh -c 'echo inner; sleep 1000'\n")
  client:until_said("sh", 1, "inner")
  client:ask({ id = "beside", start = { words = { "sh", "-c", "echo beside" } } })
  assert(client:status("beside") == 0)
  client:ask({ id = "sh", signal = sys.SIGINT })
  client:types("sh", "echo is $?\n")
  client:until_said("sh", 1, "is 130")
  client:types("sh", "exit 4\n")
  assert(client:status("sh") == 4)
end

--- A program draws on the screen of the client, which hears each message as it is, and the program reads what the person did.
local function test_a_program_draws_on_the_screen_of_the_client(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local client <close> = machine(tmp)
  local line = [[mount /dev/machine/draw /dev/draw; { read id; echo '{"kind":"ready","text":"a\"b"}' > /dev/draw/$id/data; cat /dev/draw/$id/data; } < /dev/draw/clone]]
  client:ask({ id = "sh", start = { words = { "sh", "-c", line } } })
  local drawn = client:hear()
  assert(Json.encode_any(drawn.draw) == [[{"kind":"ready","text":"a\"b"}]], client.said["sh:2"])
  assert(assert(client.child.stdin_stream):write(('{"id":"%s","act":{"n":1,"data":null,"list":[1,null],"path":"page/ctl"}}\n'):format(drawn.id)))
  client:ask({ id = drawn.id, eof = true })
  local gone, status = false, -1
  while not gone or status < 0 do
    local event = client:hear()
    assert(event.error == nil, event.error)
    if event.id == drawn.id and event.eof == true then gone = true end
    if event.exit ~= nil then status = event.exit end
  end
  assert(status == 0, client.said["sh:2"])
  local act = assert(Json.decode_object(client.said["sh:1"] or "", { null_value = Json.null }))
  assert(act["n"] == 1 and act["data"] == Json.null and act["path"] == "page/ctl")
  -- One that is gone hears nothing.
  assert(assert(client.child.stdin_stream):write(('{"id":"%s","act":{}}\n'):format(drawn.id)))
  client:ask({ id = drawn.id, eof = true })
end

--- What cannot be done is told, and the machine goes on.
local function test_a_bad_request_is_told(tmp: string)
  local client <close> = machine(tmp)
  assert(assert(client.child.stdin_stream):write("what\n"))
  assert(client:hear().id == "")
  client:ask({ id = "a" })
  assert(client:hear().error == "a request has one of start, input, signal, eof, act, key and service")
  client:ask({ id = "a", eof = true, input = "" })
  assert(client:hear().error == "a request has one of start, input, signal, eof, act, key and service")
  local starts: {Machine.Start} = {
    { words = {} }, { words = { "sh" }, cwd = "" }, { words = { "a\0b" } }, { words = { "sh" }, env = { ["a=b"] = "" } },
  }
  for _, start in ipairs(starts) do
    client:ask({ id = "a", start = start })
    assert(client:hear().error ~= nil)
    assert(client:hear().exit == 126)
  end
  client:types("gone", "nobody reads this")
  client:ask({ id = "sh", start = { words = { "sh" } } })
  client:ask({ id = "sh", start = { words = { "sh" } } })
  assert(client:hear().error == "a program with this id is already running")
  client:ask({ id = "sh", signal = -1 })
  assert(client:hear().error ~= nil)
  client:ask({ id = "sh", eof = true })
  assert(client:status("sh") == 0)
end

--- A client that does not read yet is still heard: what it sends is taken, and a signal ends what floods it.
local function test_a_client_that_does_not_read_is_heard(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "cat", start = { words = { "sh", "-c", "wc -c" } } })
  client:ask({ id = "flood", start = { words = { "sh", "-c", "yes" } } })
  local piece = string.rep("x", 60000)
  for _ = 1, 40 do
    client:types("cat", piece)
  end
  client:ask({ id = "cat", eof = true })
  client:ask({ id = "flood", signal = sys.SIGTERM })
  client:ask({ id = "last", start = { words = { "sh", "-c", "echo last" } } })
  local left = 3
  while left > 0 do
    if client:hear().exit ~= nil then left = left - 1 end
  end
  assert(client.said["cat:1"]!:find("2400000", 1, true) ~= nil)
end

--- A signal ends the programs of the machine, and what they started, before it.
local function test_a_signal_ends_the_machine_and_all(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "sh", start = { words = { "sh", "-c", "cosmic sh -c 'echo $$; sleep 1000'; echo on" } } })
  client:until_said("sh", 1, "\n")
  local pid = assert(math.tointeger(tonumber((client.said["sh:1"]!:gsub("%s", "")))))
  assert(client.child:stop(sys.SIGTERM))
  assert(assert(client.child:wait()).signal == sys.SIGTERM)
  local alive, _ = sys.kill(pid, 0)
  assert(not alive, "the program outlived its machine")
end

--- So does it where nobody reads what the machine says.
local function test_a_signal_ends_a_machine_that_nobody_reads(tmp: string)
  -- A pipe of the test's own: a wait for a child reads what it streams.
  local pipe = assert(sys.pipe())
  local started = Test.cosmic({ "machine" }, { cwd = tmp, stdin = "stream", stdout = pipe.writer, timeout_ns = Clock.seconds(20) })
  local child <close> = assert(Child.start(started.argv, started.options))
  assert(sys.close(pipe.writer))
  local flood: Machine.Request = { id = "flood", start = { words = { "sh", "-c", "yes" } } }
  assert(assert(child.stdin_stream):write(assert(Json.encode_any(flood)) .. "\n"))
  assert(Poll.readable(pipe.reader, Clock.seconds(10)))
  assert(Clock.sleep(Clock.ms(300)))
  assert(child:stop(sys.SIGTERM))
  assert(assert(child:wait()).signal == sys.SIGTERM)
  assert(sys.close(pipe.reader))
end

--- The machine ends with its requests, and what runs ends with it.
local function test_the_end_of_the_requests_ends_all(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "sh", start = { words = { "sh", "-c", "echo $$; sleep 1000" } } })
  client:until_said("sh", 1, "\n")
  local pid = assert(math.tointeger(tonumber((client.said["sh:1"]!:gsub("%s", "")))))
  assert(assert(client.child.stdin_stream):close())
  local result = assert(client.child:wait())
  assert(result.code == 0)
  local alive, _ = sys.kill(pid, 0)
  assert(not alive, "the program outlived its machine")
end

--- The programs of a machine have its tailnet as files, also where the computer has none.
local function test_the_tailnet_as_files(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local client <close> = machine(tmp)
  client:ask({ id = "sh", start = { words = { "sh", "-c", "ls /dev/draw /net/tailnet 2>/dev/null; mount /dev/machine/tailnet /t; ls /t; echo reboot > /t/ctl" } } })
  assert(client:status("sh") ~= 0)
  assert(client.said["sh:1"] == "README\nctl\nevent\nlogin\npeers\nservices\nstatus\n", client.said["sh:1"])
  assert(client.said["sh:2"]!:find("no such command. Use down, exit, logout, serve or up", 1, true) ~= nil, client.said["sh:2"])
end

--- Two machines with the same keys are one node of a tailnet, so the second one tells that the first has it. The next machine goes on with the choices.
local function test_one_machine_at_a_time_is_the_node(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"], env["XDG_CONFIG_HOME"], env["XDG_STATE_HOME"] = tmp .. "/home", nil, nil
  assert(Fs.mkdirs(tmp .. "/home"))
  local function start(): Client
    local started = Test.cosmic({ "machine" }, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
    local child = assert(Child.start(started.argv, started.options))
    return { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
  end
  local function says(client: Client, script: string): string
    client.said["sh:1"], client.said["sh:2"] = "", ""
    client:ask({ id = "sh", start = { words = { "sh", "-c", "mount /dev/machine/tailnet /t; " .. script } } })
    local _ = client:status("sh")
    return client.said["sh:1"]! .. client.said["sh:2"]!
  end
  -- Nothing answers there, so the node tries again and again.
  local up = "echo 'up name=desk server=http://127.0.0.1:9 serverkey=mkey:" .. ("9"):rep(64) .. "' > /t/ctl; "
  do
    local first <close> = start()
    local failed = says(first, up)
    assert(failed:find("the last try to join failed", 1, true) ~= nil, failed)
    local second <close> = start()
    local refused = says(second, up)
    assert(refused:find("another `cosmic machine` with the same keys is on the tailnet now", 1, true) ~= nil, refused)
  end
  local next_one <close> = start()
  local now = says(next_one, "cat /t/status; echo logout > /t/ctl; cat /t/status")
  assert(now:find('"desk".*"Starting".*"cosmic".*"Stopped"') ~= nil, now)
end

--- The programs of a machine see each other, start commands, serve files for the others, and mount the services of this computer, also if the
--- machine has a home of its own on a disk. Nothing else is mounted, and nothing stays in the folder for temporary files.
local function test_programs_commands_and_services_as_files(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"] = tmp .. "/home"
  env["XDG_STATE_HOME"] = nil
  env["TMPDIR"] = tmp .. "/t"
  assert(Fs.mkdirs(tmp .. "/t"))
  assert(Fs.mkdirs(tmp .. "/home/.local/state/cosmic/srv"))
  assert(Fs.write(tmp .. "/serve.tl", [[
local Service = require("cosmic.service")
-- A program can take a name that the machine itself has in its own place.
assert(Service.run("keys", function(): Service.At
  return Service.folder({ it = Service.file({ read = function(): string return "its own\n" end }) })
end))
]]))
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/home/.local/state/cosmic/srv/notes.sock"),
      Service.folder({ today = Service.file({ read = function(): string return "a note\n" end }) })))
    for _, words in ipairs({ { "machine" }, { "machine", "disk.db" } }) do
      local started = Test.cosmic(words, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
      local child = assert(Child.start(started.argv, started.options))
      local client <close>: Client = { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
      client:ask({ id = "sh", start = { words = { "sh", "-c",
        "ls -d /prog /cmd /net/unix 2>/dev/null; mount /dev/machine/prog /prog; mount /dev/machine/cmd /cmd; mount /dev/machine/unix /net/unix; " ..
          "ls /prog/$$; { read id; echo exec cosmic sh -c pwd >&0; grep -c / /cmd/$id/data; } <> /cmd/clone; " ..
          "grep -q /dev/machine /prog/$$/ns && echo 1; mount " .. tmp .. "/home/.local/state/cosmic/srv/notes.sock /n/notes; cat /n/notes/today; cat /net/unix/clone | wc -c; cat /prog/self/ctl | grep -c \"^$$\\$\"; " ..
          "echo '{\"dir\":\"/\",\"argv\":[\"notes\"]}' > /prog/self/resume; cat /prog/resume/7; cd /prog; cat [0-9]*/status | grep -c \"\\\"pid\\\":$$,\"" }, env = { COSMIC_RESUME = "7" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:1"] == "ctl\nns\nresume\nstatus\n1\n1\na note\n9\n1\n{\"argv\":[\"notes\"],\"dir\":\"/\"}\n1\n", client.said["sh:1"])
      client:ask({ id = "serve", start = { words = { tmp .. "/serve.tl" } } })
      client.said["sh:1"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c",
        "until [ -e /srv/keys ]; do sleep 0.05; done; ls /srv | grep -x keys; ls /n /mnt/factotum 2>/dev/null; mount /srv/keys /o; cat /o/it" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:1"] == "keys\nits own\n", client.said["sh:1"])
      -- The files of this computer have one name, where its disk is not.
      client.said["sh:1"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c",
        "echo new > /dev/machine/host" .. tmp .. "/made; cat " .. tmp .. "/made; cat /dev/machine/host/machine/disk.db /dev/machine/host/dev/machine/cmd 2>/dev/null || echo none" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:1"] == "new\nnone\n", client.said["sh:1"])
      -- A machine with no disk has the services of the one around it, and a screen of its own.
      client.said["sh:2"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c", "echo '{\"id\":\"1\",\"start\":{\"words\":[\"sh\",\"-c\",\"echo $(ls /srv | grep -x keys) $(ls /dev/machine | grep -cx -e draw -e cmd) $(ls -d /dev/machine/host/etc)\"]}}' > in; " ..
          "{ cat in; sleep 2; } | cosmic machine >&2" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:2"]!:find(Codec.base64("keys 2 /dev/machine/host/etc\n"), 1, true) ~= nil, client.said["sh:2"])
      if words[2] == nil then
        -- A machine with a disk in this one has commands and services of its own.
        client.said["sh:1"] = ""
        client:ask({ id = "sh", start = { words = { "machine", "in.db", "sh", "-c",
          "mount /dev/machine/cmd /cmd; { read id; echo 'exec [\"cosmic\",\"sh\",\"-c\",\"ls /dev/machine\"]' >&0; cat /cmd/$id/data; } <> /cmd/clone" } } })
        assert(client:status("sh") == 0 and client.said["sh:1"] == "cmd\ndisk\ndump\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\n", client.said["sh:2"])
      end
      -- By the end of its input, or by a signal.
      if words[2] == nil then
        assert(assert(client.child.stdin_stream):close())
      else
        assert(client.child:stop())
      end
      local _, _ = client.child:wait()
      assert(next(assert(sys.readdir(tmp .. "/t"))) == nil, "the folder of the sockets stays")
    end
  end)
end

--- Another program has all files of the machine by the paths that its programs have.
local function test_all_files_at_one_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"] = tmp .. "/home"
  env["XDG_STATE_HOME"] = nil
  assert(Fs.mkdirs(tmp .. "/home"))
  assert(Fs.write(tmp .. "/serve.tl", [[
local Service = require("cosmic.service")
assert(Service.run("notes", function(): Service.At
  return Service.folder({ it = Service.file({ read = function(): string return "a note\n" end }) })
end))
]]))
  Poll.run(function()
    for serve, socket in pairs({ ["all"] = tmp .. "/home/.local/state/cosmic/srv/all.sock", ["./own.sock"] = tmp .. "/own.sock" }) do
      local started = Test.cosmic({ "machine", "--serve", serve, "disk.db" }, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
      local child = assert(Child.start(started.argv, started.options))
      local client <close>: Client = { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
      -- A program starts after all files are in place.
      client:ask({ id = "sh", start = { words = { "sh", "-c", "echo mine > a" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      local far = tmp .. "/far"
      local _ <close> = assert(Directory.mount(far, Net.unix(socket), { disk = true }))
      assert(Fs.read(far .. "/machine/a") == "mine\n")
      assert(Fs.write(far .. "/machine/b", "yours\n"))
      client:ask({ id = "sh", start = { words = { "sh", "-c", "cat b; ls /n /mnt/factotum 2>/dev/null; ls /dev/machine" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:1"] == "yours\ncmd\ndisk\ndraw\ndump\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\n", client.said["sh:1"])
      for _, name in ipairs({ "cmd/clone", "prog/self/status", "unix/clone", "draw/clone", "dump/new", "host/etc" }) do
        assert(Fs.stat(far .. "/dev/machine/" .. name) ~= nil, name)
      end
      -- The services of its programs are there too.
      client:ask({ id = "serve", start = { words = { tmp .. "/serve.tl" } } })
      client.said["sh:1"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c", "until [ -e /srv/notes ]; do sleep 0.05; done" } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(Fs.read(far .. "/srv/notes/it") == "a note\n")
      -- One in this machine, with no disk, has services of its own then.
      client:ask({ id = "in", start = { words = { "machine", "--serve", "inner" } } })
      client.said["sh:1"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c", "until [ -e /srv/inner ]; do sleep 0.05; done; " ..
          "cosmic -e 'assert(require(\"cosmic.directory\").mount(\"/in\", require(\"cosmic.net\").unix(\"/srv/inner\"), { disk = true })) " ..
          "for _, name in ipairs({ \"cmd/clone\", \"prog/self/status\", \"host/etc\" }) do assert(require(\"cosmic.fs\").stat(\"/in/dev/machine/\" .. name)) end print(1)'" } } })
      assert(client:status("sh") == 0 and client.said["sh:1"] == "1\n", client.said["sh:2"])
    end
  end)
end

--- A machine runs here with a disk that another program serves over the network. It starts, and goes on once the server is back after it was away.
local function test_a_machine_has_a_disk_by_an_address(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.mkdirs(tmp .. "/there/bin"))
  assert(Fs.write(tmp .. "/there/bin/hello.tl", "print('hello')\n"))
  Poll.run(function()
    local server = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0), nil, tmp .. "/there"))
    local port = server.address.port!
    local client <close> = machine(tmp, ("tcp://127.0.0.1:%d"):format(port))
    local function says(script: string): string
      client.said["sh:1"], client.said["sh:2"] = "", ""
      client:ask({ id = "sh", start = { words = { "sh", "-c", script } } })
      local status = client:status("sh")
      return client.said["sh:1"]! .. tostring(status)
    end
    local first = says("pwd; echo $HOME; cosmic bin/hello.tl; echo mine > a; cat /dev/machine/host/etc/passwd >/dev/null && mount /dev/machine/prog /prog; cat /prog/self/status >/dev/null && ls; ls /dev/machine")
    assert(first == "/machine\n/machine\nhello\na\nbin\ncmd\ndraw\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\n0", first .. client.said["sh:2"]!)
    assert(Fs.read(tmp .. "/there/a") == "mine\n")
    assert(Fs.write(tmp .. "/there/a", "theirs\n"))
    assert(says("until grep -q theirs a; do sleep 0.01; done") == "0", client.said["sh:2"]!)
    server:close()
    -- It does not begin in the directory of this computer.
    client:ask({ id = "away", start = { words = { "sh", "-c", "pwd" } } })
    assert(client:status("away") ~= 0 and client.said["away:1"] == nil)
    local _ <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", port), nil, tmp .. "/there"))
    assert(says("cat a; echo again > a; cat a") == "theirs\nagain\n0", client.said["sh:2"]!)
  end)
  for words, wanted in pairs({ ["tcp://mack"] = "a port", ["http://mack:1"] = "tcp://", ["--encrypted tcp://mack:1"] = "its key" }) do
    local started = Test.cosmic({ "machine", table.unpack(String.split(words, " ")) }, { cwd = tmp, stdin = "null", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local refused = assert(Child.run(started.argv, started.options))
    assert(refused.code == 2 and refused.stderr!:find(wanted, 1, true) ~= nil, refused.stderr)
  end
  local started = Test.cosmic({ "machine", "unix:none.sock" }, { cwd = tmp, stdin = "null", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local nobody = assert(Child.run(started.argv, started.options))
  assert(nobody.code == 5 and nobody.stderr!:find("the disk", 1, true) ~= nil, nobody.stderr)
end

--- Two machines have one disk at the same time: the one with its file, and another one by the service `disk` of that, or by all its files. They
--- share a database there.
local function test_two_machines_on_one_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"], env["XDG_STATE_HOME"], env["XDG_CONFIG_HOME"] = tmp .. "/home", tmp .. "/home/.local/state", tmp .. "/home/.config"
  local function start(words: {string}): Client
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
    local child = assert(Child.start(started.argv, started.options))
    return { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
  end
  local function runs(client: Client, words: {string}): string
    client.said["p:1"], client.said["p:2"] = "", ""
    client:ask({ id = "p", start = { words = words } })
    assert(client:status("p") == 0, client.said["p:2"]!)
    return client.said["p:1"]!
  end
  assert(Fs.write(tmp .. "/add.tl", [[
local Sqlite = require("cosmic.sqlite")
local function main(args: {string}): integer
  local db <close> = assert(Sqlite.open("/machine/both.db", { writable = true, create = true }))
  assert(db:run("CREATE TABLE IF NOT EXISTS t (n INTEGER)"))
  for _ = 1, 20 do assert(db:run("INSERT INTO t SELECT count(*) FROM t")) end
  print(args[1]!)
  return 0
end
return main
]]))
  local owner <close> = start({ "--serve", "./all.sock", "--name", "lab" })
  assert(runs(owner, { "sh", "-c", "echo plan > plan; ls /dev/machine" }) == "cmd\ndisk\ndraw\ndump\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\n", owner.said["p:1"])
  for _, address in ipairs({ "unix:home/.local/state/cosmic/machines/lab/dev/disk", "unix:all.sock" }) do
    local guest <close> = start({ address })
    assert(runs(guest, { "sh", "-c", "pwd; cat plan; ls /dev/machine" }) == "/machine\nplan\ncmd\ndraw\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\n", guest.said["p:1"])
    for _, client in ipairs({ owner, guest }) do
      client:ask({ id = "add", start = { words = { tmp .. "/add.tl", "added" } } })
    end
    for _, client in ipairs({ owner, guest }) do
      assert(client:status("add") == 0, client.said["add:2"])
    end
  end
  assert(Fs.write(tmp .. "/count.tl", [[
local Sqlite = require("cosmic.sqlite")
local db <close> = assert(Sqlite.open("/machine/both.db"))
print(assert(db:one("SELECT count(DISTINCT n) FROM t")):integer(1))
]]))
  assert(runs(owner, { tmp .. "/count.tl" }) == "80\n", owner.said["p:1"])
end

--- Two machines with names run a service of one name at the same time. Each has its own at /srv, mounts it itself, and keeps its files and
--- keys. A program outside has the services of both by the paths of their sockets, and gives a machine one of its own by a link.
local function test_two_machines_with_names(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"], env["XDG_STATE_HOME"], env["XDG_CONFIG_HOME"] = tmp .. "/home", tmp .. "/home/.local/state", tmp .. "/home/.config"
  local state = tmp .. "/home/.local/state/cosmic"
  assert(Fs.mkdirs(state .. "/srv"))
  assert(Fs.write(tmp .. "/serve.tl", [[
local Service = require("cosmic.service")
local function main(args: {string}): integer
  assert(Service.run("notes", function(): Service.At
    return Service.folder({ who = Service.file({ read = function(): string return args[1]! .. "\n" end }) })
  end))
  return 0
end
return main
]]))
  local function start(words: {string}): Client
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
    local child = assert(Child.start(started.argv, started.options))
    return { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24), said = {} }
  end
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(state .. "/srv/host.sock"),
      Service.folder({ who = Service.file({ read = function(): string return "the computer\n" end }) })))
    local function says(client: Client, script: string, wanted: string)
      client.said["sh:1"] = ""
      client:ask({ id = "sh", start = { words = { "sh", "-c", script } } })
      assert(client:status("sh") == 0, client.said["sh:2"])
      assert(client.said["sh:1"] == wanted, client.said["sh:1"]! .. (client.said["sh:2"] or ""))
    end
    local a <close> = start({ "--name", "a" })
    local b <close> = start({ "--name=b" })
    for name, client in pairs({ a = a, b = b }) do
      client:ask({ id = "serve", start = { words = { tmp .. "/serve.tl", name } } })
      says(client, "until [ -e /srv/notes ]; do sleep 0.05; done; pwd; ls /dev/machine; ls /srv | grep -x notes; ls /n /mnt/factotum 2>/dev/null; " ..
          "mount /srv/notes /n/notes; cat /n/notes/who; echo " .. name .. " > file",
        "/machine\ncmd\ndisk\ndraw\ndump\nhost\nkeys\nnet\nprog\nsrv\ntailnet\nunix\nnotes\n" .. name .. "\n")
      assert(Fs.symlink(state .. "/srv/host.sock", state .. "/machines/" .. name .. "/srv/linked"))
      says(client, "mount /srv/linked /h; cat /h/who file; mount /dev/machine/dump /n/dump; cat $({ echo /machine/file >&0; cat; } <> /n/dump/new | sed s,^,/n/dump/,)",
        "the computer\n" .. name .. "\n" .. name .. "\n")
      says(client, "mount /dev/machine/keys /keys; echo 'key {\"proto\":\"header\",\"host\":\"" .. name .. ".test\",\"!key\":\"0123456789abcdef\"}' > /keys/ctl; cat /keys/ctl; cosmic keys | tail -n 1",
        ('key {"proto":"header","host":"%s.test","!key":null}\n%s.test: kept in /dev/machine/keys\n'):format(name, name))
      local _ <close> = assert(Directory.mount(tmp .. "/" .. name, Net.unix(state .. "/machines/" .. name .. "/srv/notes")))
      assert(Fs.read(tmp .. "/" .. name .. "/who") == name .. "\n")
    end
    assert(Fs.stat(tmp .. "/home/.config/cosmic/keys.db") == nil, "the keys of the person were opened")
  end)
  -- The next start has the files. The words are all of the program.
  for _, words in ipairs({ { "--name", "a", "sh", "-c", "cat file" }, { "--name=a", "--", "sh", "-c", "cat file" } }) do
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, env = env, stdin = "stream", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local child <close> = assert(Child.start(started.argv, started.options))
    local ran = assert(child:wait())
    assert(ran.code == 0 and ran.stdout == "a\n", ran.stderr)
  end
  for _, words in ipairs({ { "--name", "a/b" }, { "--name=" }, { "--name", ".." }, { "--name", "a", "--keys", "k.db" }, { "--encrypted", "--name", "a" }, { "home.db", "--name", "a" } }) do
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, env = env, stdin = "null", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local refused = assert(Child.run(started.argv, started.options))
    assert(refused.code == 2, refused.stderr)
  end
end

--- With a screen, the machine has only what is drawn on its output, and ends with the status of its first program.
local function test_a_first_program_draws_on_the_screen(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local function start(script: string): (Child.Handle, Stream.Lines)
    local started = Test.cosmic({ "machine", "--screen", "disk.db", "sh", "-c", script },
      { cwd = tmp, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local child = assert(Child.start(started.argv, started.options))
    return child, Stream.lines(assert(child.stdout_stream))
  end
  local draws = [[mount /dev/machine/draw /dev/draw; { read id; echo '{"kind":"ready"}' > /dev/draw/$id/data; cat /dev/draw/$id/data; echo stored; } < /dev/draw/clone; ]]
  local child, lines = start("pwd; " .. draws .. "exit 3")
  local _ <close> = child
  local line = lines:next()
  assert(line is string, "it drew nothing")
  local id = assert(line:match('^{"id":"(%w+)","draw":{"kind":"ready"}}$'), line)
  assert(assert(child.stdin_stream):write(('{"id":"%s","act":{"n":1,"data":null}}\n'):format(id)))
  -- The program reads the end, and goes on to its own.
  assert(assert(child.stdin_stream):close())
  assert(lines:next() == ('{"id":"%s","eof":true}'):format(id))
  assert(lines:next() == false)
  local result = assert(child:wait())
  assert(result.code == 3, result.stderr)
  assert(result.stderr!:find("^/machine\n{.*\"n\":1.*}\nstored\n$") ~= nil, result.stderr)
  -- It may end first, and has its own status.
  local first, _ = start("exit 7")
  local _ <close> = first
  local own = assert(first:wait())
  assert(own.code == 7 and own.stderr == "", own.stderr)
  -- It stores its state after a client that is gone as a whole, and that said so once nothing drew.
  local left = Test.cosmic({ "machine", "--screen", "disk.db", "sh", "-c", draws .. "sleep 0.3; echo kept > kept; exit 3" },
    { cwd = tmp, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local alone <close> = assert(Child.start(left.argv, left.options))
  assert(Stream.lines(assert(alone.stdout_stream)):next() is string)
  assert(assert(alone.stdin_stream):close())
  assert(assert(alone.stdout_stream):close())
  assert(assert(alone:wait()).code == 3)
  local reads, said = start("exec cat kept")
  local _ <close> = reads
  assert(said:next() == false)
  assert(assert(reads:wait()).stderr == "kept\n")
  -- A client that reads no more holds nothing once its input has ended.
  local pipe = assert(sys.pipe())
  local flood = Test.cosmic({ "machine", "--screen", "disk.db", "sh", "-c", [[mount /dev/machine/draw /dev/draw; { read id; while echo '{"k":1}'; do :; done > /dev/draw/$id/data; } < /dev/draw/clone]] },
    { cwd = tmp, stdin = "stream", stdout = pipe.writer, timeout_ns = Clock.seconds(20) })
  local unread <close> = assert(Child.start(flood.argv, flood.options))
  assert(sys.close(pipe.writer))
  assert(Poll.readable(pipe.reader, Clock.seconds(10)))
  assert(Clock.sleep(Clock.ms(300)))
  assert(assert(unread.stdin_stream):close())
  assert(assert(unread:wait()).code == 128 + sys.SIGKILL)
  assert(sys.close(pipe.reader))
  -- One that waits for the person before it draws has the time too.
  local waits, _ = start("mount /dev/machine/draw /dev/draw; { read id; echo on >&2; cat /dev/draw/$id/data; echo stored; exit 3; } < /dev/draw/clone")
  local _ <close> = waits
  assert(Clock.sleep(Clock.seconds(1)))
  assert(assert(waits.stdin_stream):close())
  local waited = assert(waits:wait())
  assert(waited.code == 3 and waited.stderr == "on\nstored\n", waited.stderr)
  -- One that draws nothing ends with the client, and so does one whose client says what is no act.
  local silent, _ = start("sleep 1000")
  local _ <close> = silent
  assert(assert(silent.stdin_stream):close())
  assert(assert(silent:wait()).code == 128 + sys.SIGKILL)
  local wrong, _ = start("sleep 1000")
  local _ <close> = wrong
  assert(assert(wrong.stdin_stream):write('{"id":"1","start":{"words":["sh"]}}\n'))
  local refused = assert(wrong:wait())
  assert(refused.code == 5 and refused.stderr!:find("a line of the client", 1, true) ~= nil, refused.stderr)
end

--- The first program has the standard streams of the machine. What it reads comes after the key of the disk.
local function test_the_first_program_has_the_standard_streams(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local started = Test.cosmic({ "machine", "--encrypted", "disk.db", "sh", "-c", "read one; cat; echo \"$PWD $one\" >&2; ls /dev/machine/draw 2>/dev/null; exit 3" },
    { cwd = tmp, input = ("k"):rep(32) .. "first\nsecond\n", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code == 3 and result.stdout == "second\n" and result.stderr == "/machine first\n", result.stderr)
end

--- On a terminal, the first program reads what a person types, and gets each Ctrl-C once. It can go on after one. A SIGTERM for the machine goes to it,
--- and so does the end of the terminal, which the system tells the machine alone.
local function test_the_first_program_has_the_terminal(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local probe, _ = sys.openpty()
  if probe == nil then Test.skip("this worker has no pty devices to open") end
  assert(sys.close(probe!.slave))
  assert(sys.close(probe!.master))
  local script = "trap 'echo cut' INT; trap 'echo over; exit 5' TERM; [ -t 0 ] && echo tty; read name; echo \"hello $name\"; while :; do sleep 0.1; done"
  local shown = ""
  local function start(words: {string}): Child.PtyStart
    shown = ""
    local started = Test.cosmic({ "machine", "disk.db", table.unpack(words) }, { cwd = tmp, timeout_ns = Clock.seconds(60) })
    return assert(Child.start_on_pty(started.argv, started.options, { streams = { 0, 1, 2 }, rows = 24, columns = 80 }))
  end
  local function sees(on: Child.PtyStart, text: string)
    while shown:find(text, 1, true) == nil do
      assert(Poll.readable(on.master, Clock.seconds(20)), ("%q is not in %q"):format(text, shown))
      local part, _ = sys.read(on.master, 4096)
      assert(part ~= nil and part ~= "", ("%q is not in %q"):format(text, shown))
      shown = shown .. part
    end
  end
  do
    local on = start({ "sh", "-c", script })
    local child <close> = on.child
    sees(on, "tty\r\n")
    assert(sys.write(on.master, "will\n"))
    sees(on, "hello will\r\n")
    assert(sys.write(on.master, "\3"))
    sees(on, "cut\r\n")
    assert(Clock.sleep(Clock.ms(500)))
    assert(sys.kill(child.pid, sys.SIGTERM))
    sees(on, "over\r\n")
    local _, times = shown:gsub("cut\r\n", "")
    assert(times == 1, shown)
    assert(assert(child:wait()).code == 5, shown)
    assert(sys.close(on.master))
  end
  -- It reads nothing of the terminal, so only the signal can end it.
  local on = start({ "sh", "-c", "trap 'echo gone > gone; exit 6' HUP; echo up; while :; do sleep 0.1; done" })
  local child <close> = on.child
  sees(on, "up\r\n")
  assert(sys.close(on.master))
  assert(assert(child:wait()).code == 6)
end

--- A service has no standard input. The machine passes a signal to its first program, waits until that has ended, and has its status.
local function test_a_service_runs_until_a_signal(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local function start(script: string): (Child.Handle, Stream.Lines)
    local started = Test.cosmic({ "machine", "disk.db", "sh", "-c", script },
      { cwd = tmp, stdin = "null", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local child = assert(Child.start(started.argv, started.options))
    return child, Stream.lines(assert(child.stdout_stream))
  end
  local child, lines = start("trap 'sleep 1; echo stored > state; echo stored; exit 3' TERM; echo up; while :; do sleep 0.1; done")
  local _ <close> = child
  assert(lines:next() == "up")
  assert(child:stop(sys.SIGTERM))
  assert(lines:next() == "stored")
  assert(lines:next() == false)
  local result = assert(child:wait())
  assert(result.code == 3 and result.stderr == "", result.stderr)
  -- One that does not handle the signal ends of it, and so does the machine, with all that it started.
  local plain, said = start("cat state; cosmic sh -c 'echo $$; sleep 1000'; echo on")
  local _ <close> = plain
  assert(said:next() == "stored")
  local line = said:next()
  assert(line is string, "the machine ended")
  local pid = assert(math.tointeger(tonumber(line)))
  assert(plain:stop(sys.SIGTERM))
  local ended = assert(plain:wait())
  assert(ended.signal == sys.SIGTERM, ended.stderr)
  local alive, _ = sys.kill(pid, 0)
  assert(not alive, "the program outlived its machine")
  -- One that takes SIGHUP to reload still has the commands of the machine after it, and after a SIGTERM too.
  local reloads, told = start("mount /dev/machine/cmd /cmd; command() { { read id; echo \"exec $1\" >&0; cat /cmd/$id/data; } <> /cmd/clone; }; " ..
      "trap 'command \"cosmic sh -c pwd\"' HUP; trap 'over=1' TERM; echo up; " ..
      "while [ -z \"$over\" ]; do sleep 0.1; done; command \"cosmic sh -c pwd\"; exit 4")
  local _ <close> = reloads
  assert(told:next() == "up")
  assert(reloads:stop(sys.SIGHUP))
  assert(told:next() == "/machine")
  assert(reloads:stop(sys.SIGTERM))
  assert(told:next() == "/machine")
  local reloaded = assert(reloads:wait())
  assert(reloaded.code == 4, reloaded.stderr)
  -- It may also end first.
  local short, _ = start("exit 7")
  local _ <close> = short
  assert(assert(short:wait()).code == 7)
end

--- A program that was built is the first program, from this computer and from the disk.
local function test_the_first_program_may_be_built(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local function ran(words: {string}): Child.Result
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, stdin = "null", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    return assert(Child.run(started.argv, started.options))
  end
  assert(Fs.mkdirs(tmp .. "/cmd/made"))
  assert(Fs.write(tmp .. "/cmd/made/main.tl", 'local Fs = require("cosmic.fs")\nreturn function(argv: {string}): integer print(assert(Fs.absolute(".")) .. " " .. argv[1]!) return 4 end\n'))
  local build = Test.cosmic({ "build", "--host", "cmd/made", "-o", "out" }, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(60) })
  local built = assert(Child.run(build.argv, build.options))
  assert(built.code == 0, built.stderr)
  local outside = ran({ "disk.db", tmp .. "/out/made", "word" })
  assert(outside.code == 4 and outside.stdout == "/machine word\n", outside.stderr)
  local copied = ran({ "disk.db", "sh", "-c", "mkdir bin && cp " .. tmp .. "/out/made bin/made" })
  assert(copied.code == 0, copied.stderr)
  local inside = ran({ "disk.db", "bin/made", "word" })
  assert(inside.code == 4 and inside.stdout == "/machine word\n", inside.stderr)
  -- Also with a screen.
  local started = Test.cosmic({ "machine", "--screen", "disk.db", tmp .. "/out/made", "word" }, { cwd = tmp, stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local hosted <close> = assert(Child.start(started.argv, started.options))
  local result = assert(hosted:wait())
  assert(result.code == 4 and result.stderr == "/machine word\n", result.stderr)
end

--- The words of the first program begin after the file, and no word is left out without a complaint.
local function test_where_the_first_program_begins(tmp: string)
  unix_socket.skip_if_refused(tmp)
  for _, words in ipairs({ { "disk.db", "--", "-e", "error('ran')" }, { "--", "disk.db", "-e", "error('ran')" }, { "--site=x", "disk.db", "sh", "-c", "echo ran >&2" },
      { "disk.db", "--site", "x", "sh" }, { "--page", "8100", "disk.db", "sh" }, { "--screen", "disk.db", "sh", "-c", "echo ran >&2" },
      { "--page", "8100", "--screen", "disk.db" }, { "--screen", "disk.db" } }) do
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, stdin = "stream", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local child <close> = assert(Child.start(started.argv, started.options))
    local ran = assert(child:wait())
    local line = table.concat(words, " ")
    if words[2] == "--site" or words[1] == "--page" or line == "--screen disk.db" then
      assert(ran.code == 2, line .. ": " .. ran.stderr!)
    else
      assert(ran.code ~= 2 and ran.stderr!:find("ran", 1, true) ~= nil, line .. ": " .. ran.stderr!)
    end
  end
end

--- All that was refused is told before the machine ends.
local function test_the_last_refusals_are_told(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "a", start = { words = { "sh" }, cwd = "/nonexistent" } })
  assert(assert(client.child.stdin_stream):write("xx\n"))
  assert(assert(client.child.stdin_stream):close())
  assert(client:status("a") == 126)
end
