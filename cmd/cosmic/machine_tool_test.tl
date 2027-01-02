--- `cosmic machine` as a process, with its first program. They declare `tool`, as the programs that a machine runs are cosmic.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local Volume = require("cosmic.volume")
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

--- A machine whose first program is a shell that reads commands from the test.
local class Client
  child: Child.Handle
  lines: Stream.Lines

  --- Starts `words` of cosmic in a process of their own, which has no input.
  function starts(self, words: {string}, after: string)
    local line = "cosmic"
    for _, word in ipairs(words) do
      line = line .. " '" .. word:gsub("'", "'\\''") .. "'"
    end
    assert(assert(self.child.stdin_stream):write(line .. " </dev/null" .. after .. "\n"))
  end

  --- Runs `words` of cosmic to their end. Returns what they wrote to standard output, and their status after that.
  function runs(self, words: {string}): string
    self:starts(words, '; echo "= $?"')
    local said = ""
    while true do
      local line, why = self.lines:next()
      if line == nil then error(why) end
      assert(line ~= false, "the machine ended")
      -- The output before may not end its line.
      local before, status = line:match("^(.*)= (%d+)$")
      if status ~= nil then return said .. before! .. "= " .. status end
      said = said .. line .. "\n"
    end
  end

  --- Runs `script` in a shell of its own, which must write `wanted` and end with 0.
  function says(self, script: string, wanted: string)
    local said = self:runs({ "sh", "-c", script })
    assert(said == wanted .. "= 0", said)
  end

  function __close(self)
    local _, _ = self.child:close()
  end
end

--- Starts `cosmic machine` with `words`, and a shell as the first program.
local function machine(tmp: string, words: {string}, env?: {string: string}): Client
  local argv: mut {string} = { "machine", table.unpack(words) }
  argv[#argv + 1] = "sh"
  local started = Test.cosmic(argv, { cwd = tmp, env = env, stdin = "stream", stdout = "stream", timeout_ns = Clock.seconds(60) })
  local child = assert(Child.start(started.argv, started.options))
  return { child = child, lines = Stream.lines(assert(child.stdout_stream), 1 << 24) }
end

--- Runs `cosmic` with `words` to its end, with `input`.
local function ran(tmp: string, words: {string}, input?: string): Child.Result
  local started = Test.cosmic(words, { cwd = tmp, input = input or "", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  return assert(Child.run(started.argv, started.options))
end

--- The files of a machine with a disk are in one file, which another machine goes on with. A program that is built there
--- runs, and has them too.
local function test_a_machine_keeps_its_files_on_its_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  -- A git of the system, which does not see the disk.
  assert(Fs.mkdirs(tmp .. "/sys"))
  assert(Fs.write(tmp .. "/sys/git", "#!/none\n", 0x1ed))
  local built = ran(tmp, { "machine", "disk.db", "sh", "-c", "pwd; mkdir -p bin p/cmd/made; cat > p/cmd/made/main.tl; cd p && cosmic build --host cmd/made -o ~/bin; cd; " ..
      "PATH=/machine/bin:" .. tmp .. "/sys:$PATH; git init r && ls -A r" },
    'local Fs = require("cosmic.fs")\nreturn function(): integer assert(Fs.write("wrote", "by it")) return 0 end\n')
  assert(built.code == 0, built.stderr)
  assert(built.stdout!:sub(1, 9) == "/machine\n")
  -- That is `cosmic git`.
  assert(built.stdout!:sub(-6) == "\n.git\n", built.stdout)
  assert(Fs.stat(tmp .. "/p") == nil)
  local next_one = ran(tmp, { "machine", "disk.db", "sh", "-c", "made && cat wrote" })
  assert(next_one.code == 0 and next_one.stdout == "by it", next_one.stderr)
end

--- Only the machine opens its disk. A program sees what another one changes, uses a database there, and finds the files as they
--- were. A second machine is refused.
local function test_a_machine_alone_opens_its_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.write(tmp .. "/db.tl", [[
local Sqlite = require("cosmic.sqlite")
local db <close> = assert(Sqlite.open("own.db", { writable = true }))
assert(db:exec("CREATE TABLE IF NOT EXISTS t (n INTEGER); INSERT INTO t VALUES (1)"))
print(tostring(assert(db:one("SELECT count(*) FROM t")):integer(1)))
]]))
  for _, key in ipairs({ "", ("k"):rep(32) }) do
    local words = if key == "" then { "disk.db" } else { "--encrypted", "locked.db" } end
    local client <close> = machine(tmp, words)
    assert(assert(client.child.stdin_stream):write(key))
    client:says("mount /dev/machine/dump /n/dump; mkdir .cache; echo made > .cache/again; echo one > note; kept=$({ echo /machine/note >&0; cat; } <> /n/dump/new); echo two > note; " ..
        "cat /n/dump/$kept note; cat /n/dump/${kept%/note}/.cache/again 2>/dev/null || echo not kept; " ..
        "cosmic " .. tmp .. "/db.tl; cosmic " .. tmp .. "/db.tl; ls",
      "one\ntwo\nnot kept\n1\n2\nnote\nown.db\n")
    local refused = ran(tmp, { "machine", words[1]!, words[2] or "sh", "sh" }, key)
    assert(refused.code ~= 0 and refused.stderr!:find("another program has the volume open", 1, true) ~= nil, refused.stderr)
  end
end

--- An encrypted disk is opened by the key ahead of what the first program reads, and its programs have the files.
local function test_a_key_ahead_of_the_input_opens_an_encrypted_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local key = string.rep("\n\0k{", 8)
  do
    local client <close> = machine(tmp, { "--encrypted", "disk.db" })
    -- In two pieces, the second with a command, and a pause in which the machine reads the first.
    assert(assert(client.child.stdin_stream):write(key:sub(1, 7)))
    assert(Clock.sleep(Clock.ms(500)))
    assert(assert(client.child.stdin_stream):write(key:sub(8) .. "echo secret > note\n"))
    client:says("cat note", "secret\n")
  end
  assert(ran(tmp, { "machine", "--encrypted", "disk.db", "sh", "-c", "cat note" }, key).stdout == "secret\n")
  assert(assert(Fs.read(tmp .. "/disk.db")):sub(1, 6) ~= "SQLite")
end

--- Another key than that of the disk, a part of one and none are refused, and so is one for a disk that is not encrypted.
local function test_a_wrong_key_is_refused(tmp: string)
  local key = string.rep("\n\0k{", 8)
  assert(assert(Volume.open(tmp .. "/disk.db", { key = key })):close())
  assert(assert(Volume.open(tmp .. "/plain.db")):close())
  local function refused(words: {string}, input: string, why: string)
    local result = ran(tmp, words, input)
    assert(result.code ~= 0 and result.stderr!:find(why, 1, true) ~= nil, result.stderr)
    assert(result.stdout == "")
  end
  refused({ "machine", "--encrypted", "disk.db", "sh" }, string.rep("x", 32), "encrypted with another key")
  refused({ "machine", "--encrypted", "disk.db", "sh" }, "short", "no key of the disk")
  refused({ "machine", "disk.db", "sh" }, "", "no key was given")
  refused({ "machine", "--encrypted", "plain.db", "sh" }, key, "not an encrypted database")
  refused({ "machine", "--encrypted" }, key, "--encrypted needs the file")
end

--- A signal ends the programs of a machine with a screen, and then the machine, also where nobody reads what they draw.
local function test_a_signal_ends_a_machine_that_nobody_reads(tmp: string)
  unix_socket.skip_if_refused(tmp)
  -- A pipe of the test's own: a wait for a child reads what it streams.
  local pipe = assert(sys.pipe())
  -- The program that draws is one that the first program waits for, so it is not the first program itself.
  assert(Fs.write(tmp .. "/draws.sh", "echo $$ > " .. tmp .. "/pid\n" ..
      [[mount /dev/machine/draw /dev/draw; { read id; while echo '{"k":1}'; do :; done > /dev/draw/$id/data; } < /dev/draw/clone]]))
  local started = Test.cosmic({ "machine", "--screen", "disk.db", "sh", "-c", "cosmic sh " .. tmp .. "/draws.sh; echo on" },
    { cwd = tmp, stdin = "stream", stdout = pipe.writer, timeout_ns = Clock.seconds(20) })
  local child <close> = assert(Child.start(started.argv, started.options))
  assert(sys.close(pipe.writer))
  assert(Poll.readable(pipe.reader, Clock.seconds(10)))
  assert(Clock.sleep(Clock.ms(300)))
  assert(child:stop(sys.SIGTERM))
  assert(assert(child:wait()).signal == sys.SIGTERM)
  local alive, _ = sys.kill(assert(math.tointeger(tonumber((assert(Fs.read(tmp .. "/pid")):gsub("%s", ""))))), 0)
  assert(not alive, "the program outlived its machine")
  assert(sys.close(pipe.reader))
end

--- The programs of a machine have its tailnet as files, also where the computer has none.
local function test_the_tailnet_as_files(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local told = ran(tmp, { "machine", "disk.db", "sh", "-c", "ls /dev/draw /net/tailnet 2>/dev/null; mount /dev/machine/tailnet /t; ls /t; echo reboot > /t/ctl" })
  assert(told.code ~= 0)
  assert(told.stdout == "README\nctl\nevent\nlogin\npeers\nservices\nstatus\n", told.stdout)
  assert(told.stderr!:find("no such command. Use down, exit, logout, serve or up", 1, true) ~= nil, told.stderr)
end

--- Two machines with the same keys are one node of a tailnet, so the second one tells that the first has it. The next machine goes on with the choices.
local function test_one_machine_at_a_time_is_the_node(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"], env["XDG_CONFIG_HOME"], env["XDG_STATE_HOME"] = tmp .. "/home", nil, nil
  assert(Fs.mkdirs(tmp .. "/home"))
  local function told(client: Client, script: string): string
    return client:runs({ "sh", "-c", "exec 2>&1; mount /dev/machine/tailnet /t; " .. script })
  end
  -- Nothing answers there, so the node tries again and again.
  local up = "echo 'up name=desk server=http://127.0.0.1:9 serverkey=mkey:" .. ("9"):rep(64) .. "' > /t/ctl; "
  do
    local first <close> = machine(tmp, { "first.db" }, env)
    local failed = told(first, up)
    assert(failed:find("the last try to join failed", 1, true) ~= nil, failed)
    local second <close> = machine(tmp, { "second.db" }, env)
    local refused = told(second, up)
    assert(refused:find("another program with the same keys is on the tailnet now", 1, true) ~= nil, refused)
  end
  local next_one <close> = machine(tmp, { "second.db" }, env)
  local now = told(next_one, "cat /t/status; echo logout > /t/ctl; cat /t/status")
  assert(now:find('"desk".*"Starting".*"cosmic".*"Stopped"') ~= nil, now)
end

--- The programs of a machine see each other, start commands, serve files for the others, and mount the services of this computer.
--- Nothing else is mounted, and nothing stays in the folder for temporary files.
local function test_programs_commands_and_services_as_files(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"] = tmp .. "/home"
  env["XDG_STATE_HOME"] = nil
  env["TMPDIR"] = tmp .. "/t"
  env["COSMIC_RESUME"] = "7"
  assert(Fs.mkdirs(tmp .. "/t"))
  assert(Fs.mkdirs(tmp .. "/home/.local/state/cosmic/srv"))
  assert(Fs.write(tmp .. "/serve.tl", [[
local Service = require("cosmic.service")
-- A program can take a name that the machine itself has in its own place.
assert(Service.run("factotum", function(): Service.At
  return Service.folder({ it = Service.file({ read = function(): string return "its own\n" end }) })
end))
]]))
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(tmp .. "/home/.local/state/cosmic/srv/notes.sock"),
      Service.folder({ today = Service.file({ read = function(): string return "a note\n" end }) })))
    for _, by_signal in ipairs({ false, true }) do
      local client <close> = machine(tmp, { "disk.db" }, env)
      client:says("ls -d /prog /cmd /net/unix 2>/dev/null; mount /dev/machine/prog /prog; mount /dev/machine/cmd /cmd; mount /dev/machine/unix /net/unix; " ..
          "ls /prog/$$; { read id; echo exec cosmic sh -c pwd >&0; grep -c / /cmd/$id/data; } <> /cmd/clone; " ..
          "grep -q /dev/machine /prog/$$/ns && echo 1; mount " .. tmp .. "/home/.local/state/cosmic/srv/notes.sock /n/notes; cat /n/notes/today; cat /net/unix/clone | wc -c; cat /prog/self/ctl | grep -c \"^$$\\$\"; " ..
          "echo '{\"dir\":\"/\",\"argv\":[\"notes\"]}' > /prog/self/resume; cat /prog/resume/7; cd /prog; cat [0-9]*/status | grep -c \"\\\"pid\\\":$$,\"",
        "ctl\nns\nresume\nstatus\n1\n1\na note\n9\n1\n{\"argv\":[\"notes\"],\"dir\":\"/\"}\n1\n")
      client:starts({ tmp .. "/serve.tl" }, " >/dev/null &")
      client:says("until [ -e /srv/factotum ]; do sleep 0.05; done; ls /srv | grep -x factotum; ls /n /mnt/factotum 2>/dev/null; mount /srv/factotum /o; cat /o/it", "factotum\nits own\n")
      -- The files of this computer have one name, where its disk is not.
      client:says("echo new > /dev/machine/host" .. tmp .. "/made; cat " .. tmp .. "/made; cat /dev/machine/host/machine/disk.db /dev/machine/host/dev/machine/cmd 2>/dev/null || echo none", "new\nnone\n")
      if by_signal then
        assert(client.child:stop())
      else
        -- The shell waits for what it has in the background.
        assert(assert(client.child.stdin_stream):write("kill $!; exit\n"))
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
      local client <close> = machine(tmp, { "--serve", serve, "disk.db" }, env)
      -- A program starts after all files are in place.
      client:says("echo mine > a", "")
      local far = tmp .. "/far"
      local _ <close> = assert(Directory.mount(far, Net.unix(socket), { disk = true }))
      assert(Fs.read(far .. "/machine/a") == "mine\n")
      assert(Fs.write(far .. "/machine/b", "yours\n"))
      client:says("cat b; ls /n /mnt/factotum 2>/dev/null; ls /dev/machine", "yours\ncmd\ndisk\ndump\nfactotum\nhost\nnet\nprog\nsrv\ntailnet\nunix\n")
      for _, name in ipairs({ "cmd/clone", "prog/self/status", "unix/clone", "dump/new", "host/etc" }) do
        assert(Fs.stat(far .. "/dev/machine/" .. name) ~= nil, name)
      end
      -- The services of its programs are there too.
      client:starts({ tmp .. "/serve.tl" }, " >/dev/null &")
      client:says("until [ -e /srv/notes ]; do sleep 0.05; done", "")
      assert(Fs.read(far .. "/srv/notes/it") == "a note\n")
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
    local client <close> = machine(tmp, { ("tcp://127.0.0.1:%d"):format(port) })
    client:says("pwd; echo $HOME; cosmic bin/hello.tl; echo mine > a; cat /dev/machine/host/etc/passwd >/dev/null && mount /dev/machine/prog /prog; cat /prog/self/status >/dev/null && ls; ls /dev/machine",
      "/machine\n/machine\nhello\na\nbin\ncmd\nfactotum\nhost\nnet\nprog\nsrv\ntailnet\nunix\n")
    assert(Fs.read(tmp .. "/there/a") == "mine\n")
    assert(Fs.write(tmp .. "/there/a", "theirs\n"))
    client:says("until grep -q theirs a; do sleep 0.01; done", "")
    server:close()
    -- It does not begin in the directory of this computer. The shell hears of the end a moment later, and a program that starts before is in "/".
    while true do
      local away = client:runs({ "sh", "-c", "pwd" })
      assert(away ~= "= 0" and (away == "/\n= 0" or away:sub(1, 2) == "= "), away)
      if away:sub(1, 2) == "= " then break end
    end
    local _ <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", port), nil, tmp .. "/there"))
    client:says("cat a; echo again > a; cat a", "theirs\nagain\n")
  end)
  for words, wanted in pairs({ ["tcp://mack"] = "a port", ["http://mack:1"] = "tcp://", ["--encrypted tcp://mack:1"] = "its key" }) do
    local refused = ran(tmp, { "machine", table.unpack(String.split(words .. " sh", " ")) })
    assert(refused.code == 2 and refused.stderr!:find(wanted, 1, true) ~= nil, refused.stderr)
  end
  local nobody = ran(tmp, { "machine", "unix:none.sock", "sh" })
  assert(nobody.code == 5 and nobody.stderr!:find("the disk", 1, true) ~= nil, nobody.stderr)
end

--- Two machines have one disk at the same time: the one with its file, and another one by the service `disk` of that, or by all its files. They
--- share a database there.
local function test_two_machines_on_one_disk(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local env = Env.all()
  env["HOME"], env["XDG_STATE_HOME"], env["XDG_CONFIG_HOME"] = tmp .. "/home", tmp .. "/home/.local/state", tmp .. "/home/.config"
  assert(Fs.write(tmp .. "/add.tl", [[
local Sqlite = require("cosmic.sqlite")
local db <close> = assert(Sqlite.open("/machine/both.db", { writable = true, create = true }))
assert(db:run("CREATE TABLE IF NOT EXISTS t (n INTEGER)"))
for _ = 1, 20 do assert(db:run("INSERT INTO t SELECT count(*) FROM t")) end
]]))
  local owner <close> = machine(tmp, { "--serve", "./all.sock", "--name", "lab" }, env)
  owner:says("echo plan > plan; ls /dev/machine", "cmd\ndisk\ndump\nfactotum\nhost\nnet\nprog\nsrv\ntailnet\nunix\n")
  for _, address in ipairs({ "unix:home/.local/state/cosmic/machines/lab/dev/disk", "unix:all.sock" }) do
    local guest <close> = machine(tmp, { address }, env)
    guest:says("pwd; cat plan; ls /dev/machine", "/machine\nplan\ncmd\nfactotum\nhost\nnet\nprog\nsrv\ntailnet\nunix\n")
    -- Both at the same time.
    owner:starts({ tmp .. "/add.tl" }, " && echo added > own &")
    guest:says("cosmic " .. tmp .. "/add.tl", "")
    owner:says("until [ -e own ]; do sleep 0.05; done; rm own", "")
  end
  assert(Fs.write(tmp .. "/count.tl", [[
local Sqlite = require("cosmic.sqlite")
local db <close> = assert(Sqlite.open("/machine/both.db"))
print(assert(db:one("SELECT count(DISTINCT n) FROM t")):integer(1))
]]))
  owner:says("cosmic " .. tmp .. "/count.tl", "80\n")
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
  Poll.run(function()
    local _ <close> = assert(Directory.listen(Net.unix(state .. "/srv/host.sock"),
      Service.folder({ who = Service.file({ read = function(): string return "the computer\n" end }) })))
    local a <close> = machine(tmp, { "--name", "a" }, env)
    local b <close> = machine(tmp, { "--name=b" }, env)
    for name, client in pairs({ a = a, b = b }) do
      client:starts({ tmp .. "/serve.tl", name }, " >/dev/null &")
      client:says("until [ -e /srv/notes ]; do sleep 0.05; done; pwd; ls /dev/machine; ls /srv | grep -x notes; ls /n /mnt/factotum 2>/dev/null; " ..
          "mount /srv/notes /n/notes; cat /n/notes/who; echo " .. name .. " > file",
        "/machine\ncmd\ndisk\ndump\nfactotum\nhost\nnet\nprog\nsrv\ntailnet\nunix\nnotes\n" .. name .. "\n")
      assert(Fs.symlink(state .. "/srv/host.sock", state .. "/machines/" .. name .. "/srv/linked"))
      client:says("mount /srv/linked /h; cat /h/who file; mount /dev/machine/dump /n/dump; cat $({ echo /machine/file >&0; cat; } <> /n/dump/new | sed s,^,/n/dump/,)",
        "the computer\n" .. name .. "\n" .. name .. "\n")
      client:says("mount /dev/machine/factotum /keys; echo 'key {\"proto\":\"header\",\"host\":\"" .. name .. ".test\",\"!key\":\"0123456789abcdef\"}' > /keys/ctl; cat /keys/ctl; cosmic keys | tail -n 1",
        ('key {"proto":"header","host":"%s.test","!key":null}\n%s.test: kept in /dev/machine/factotum\n'):format(name, name))
      local _ <close> = assert(Directory.mount(tmp .. "/" .. name, Net.unix(state .. "/machines/" .. name .. "/srv/notes")))
      assert(Fs.read(tmp .. "/" .. name .. "/who") == name .. "\n")
    end
    assert(Fs.stat(tmp .. "/home/.config/cosmic/keys.db") == nil, "the keys of the person were opened")
  end)
  -- The next start has the files. The words are all of the program.
  for _, words in ipairs({ { "--name", "a", "sh", "-c", "cat file" }, { "--name=a", "--", "sh", "-c", "cat file" } }) do
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, env = env, stdin = "stream", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
    local child <close> = assert(Child.start(started.argv, started.options))
    local result = assert(child:wait())
    assert(result.code == 0 and result.stdout == "a\n", result.stderr)
  end
  for _, words in ipairs({ { "--name", "a/b" }, { "--name=" }, { "--name", ".." }, { "--name", "a", "--keys", "k.db" }, { "--encrypted", "--name", "a" }, { "home.db", "--name", "a" }, { "--name", "a" } }) do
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
  assert(Fs.mkdirs(tmp .. "/cmd/made"))
  assert(Fs.write(tmp .. "/cmd/made/main.tl", 'local Fs = require("cosmic.fs")\nreturn function(argv: {string}): integer print(assert(Fs.absolute(".")) .. " " .. argv[1]!) return 4 end\n'))
  local build = Test.cosmic({ "build", "--host", "cmd/made", "-o", "out" }, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(60) })
  local built = assert(Child.run(build.argv, build.options))
  assert(built.code == 0, built.stderr)
  local outside = ran(tmp, { "machine", "disk.db", tmp .. "/out/made", "word" })
  assert(outside.code == 4 and outside.stdout == "/machine word\n", outside.stderr)
  local copied = ran(tmp, { "machine", "disk.db", "sh", "-c", "mkdir bin && cp " .. tmp .. "/out/made bin/made" })
  assert(copied.code == 0, copied.stderr)
  local inside = ran(tmp, { "machine", "disk.db", "bin/made", "word" })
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
  local cases: {{string}} = { { "disk.db", "--", "-e", "error('ran')" }, { "--", "disk.db", "-e", "error('ran')" }, { "--site=x", "disk.db", "sh", "-c", "echo ran >&2" },
    { "disk.db", "--site", "x", "sh" }, { "--page", "8100", "disk.db", "sh" }, { "--screen", "disk.db", "sh", "-c", "echo ran >&2" },
    { "--page", "8100", "--screen", "disk.db" }, { "--screen", "disk.db" }, { "disk.db" }, {} }
  for _, words in ipairs(cases) do
    local started = Test.cosmic({ "machine", table.unpack(words) }, { cwd = tmp, stdin = "stream", stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
    local child <close> = assert(Child.start(started.argv, started.options))
    local result = assert(child:wait())
    local line = table.concat(words, " ")
    if words[2] == "--site" or words[1] == "--page" or #words < 2 or line == "--screen disk.db" then
      assert(result.code == 2, line .. ": " .. result.stderr!)
    else
      assert(result.code ~= 2 and result.stderr!:find("ran", 1, true) ~= nil, line .. ": " .. result.stderr!)
    end
  end
end
