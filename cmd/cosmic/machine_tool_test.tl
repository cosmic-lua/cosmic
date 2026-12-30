--- `cosmic machine` as a client has it: a process that takes requests and tells what happens. They declare `tool`, as the
--- programs that a machine runs are cosmic.

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local type Failure = require("cosmic.failure")
local Env = require("cosmic.env")
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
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

--- Each `--disk` is at `/n/NAME` and keeps its files. Two disks with one name are refused.
local function test_more_disks_are_in_n(tmp: string)
  do
    local client <close> = machine(tmp, "home.db", "--disk", "notes.db", "--disk", "other.db")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "echo hi > /n/notes/x && ls /n" } } })
    assert(client:status("sh") == 0, client.said["sh:2"])
    assert(client.said["sh:1"] == "notes\nother\n", client.said["sh:1"])
  end
  do
    local client <close> = machine(tmp, "--disk", "notes.db")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "cat /n/notes/x" } } })
    assert(client:status("sh") == 0, client.said["sh:2"])
    assert(client.said["sh:1"] == "hi\n", client.said["sh:1"])
  end
  assert(Fs.mkdirs(tmp .. "/a"))
  local started = Test.cosmic({ "machine", "--disk", "notes.db", "--disk", "a/notes.db" }, { cwd = tmp, input = "", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.code ~= 0 and result.stderr!:find("two disks", 1, true) ~= nil, result.stderr)
end

--- A `--disk` socket is a disk that another program serves, and a `--disk` folder has a disk for each `NAME.db` and
--- `NAME.sock` in it, also one that comes while the machine runs.
local function test_a_disk_is_a_socket_or_each_in_a_folder(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local started = Test.cosmic({ "disk", tmp .. "/shared.db" }, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) })
  local disk <close> = assert(Child.start(started.argv, started.options))
  local at = Stream.lines(assert(disk.stdout_stream)):next()
  assert(at ~= nil and at ~= false and at:sub(1, 1) == "/", tostring(at))
  local name = Fs.basename(at):gsub("%.sock$", "")
  do
    local client <close> = machine(tmp, "--disk", at)
    client:ask({ id = "sh", start = { words = { "sh", "-c", "echo hi > /n/" .. name .. "/x && ls /n" } } })
    assert(client:status("sh") == 0, client.said["sh:2"])
    assert(client.said["sh:1"] == name .. "\n", client.said["sh:1"])
  end
  assert(Fs.mkdirs(tmp .. "/f"))
  do
    local client <close> = machine(tmp, "--disk", "f/other.db")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "echo there > /n/other/y" } } })
    assert(client:status("sh") == 0, client.said["sh:2"])
  end
  assert(sys.symlink(at, tmp .. "/f/shared.sock"))
  assert(Fs.write(tmp .. "/f/ignored.txt", ""))
  -- One that does not mount is told, and the machine has the others.
  assert(Fs.write(tmp .. "/f/bad name.db", ""))
  do
    local client <close> = machine(tmp, "--disk", "f")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "ls /n && cat /n/shared/x /n/other/y" } } })
    assert(client:status("sh") == 0, client.said["sh:2"])
    assert(client.said["sh:1"] == "other\nshared\nhi\nthere\n", client.said["sh:1"])
    -- A disk that comes into the folder later is there in a second or so, and one that goes is taken.
    local function ls_n_until(want: string): string?
      local said: string? = nil
      for turn = 1, 50 do
        local id = "ls" .. tostring(turn) .. tostring(want:len())
        client:ask({ id = id, start = { words = { "sh", "-c", "ls /n" } } })
        assert(client:status(id) == 0, client.said[id .. ":2"])
        said = client.said[id .. ":1"]
        if said == want then return said end
        assert(Clock.sleep(Clock.ms(200)))
      end
      return said
    end
    -- A program that runs already has it too, and sees it go.
    local turns: mut {string} = {}
    for turn = 1, 100 do
      turns[turn] = tostring(turn)
    end
    local each = "for i in " .. table.concat(turns, " ") .. "; do "
    client:ask({ id = "early", start = { words = { "sh", "-c", "echo ready; " .. each ..
        "if cat /n/late/x 2> /dev/null; then break; fi; sleep 0.1; done; " .. each ..
        "if [ ! -d /n/late ]; then echo went; break; fi; sleep 0.1; done" } } })
    client:until_said("early", 1, "ready\n")
    assert(sys.symlink(at, tmp .. "/f/late.sock"))
    client:until_said("early", 1, "ready\nhi\n")
    local came = ls_n_until("late\nother\nshared\n")
    assert(came == "late\nother\nshared\n", came)
    client:ask({ id = "cat", start = { words = { "sh", "-c", "cat /n/late/x" } } })
    assert(client:status("cat") == 0 and client.said["cat:1"] == "hi\n", client.said["cat:2"])
    assert(sys.unlink(tmp .. "/f/late.sock"))
    local went = ls_n_until("other\nshared\n")
    assert(went == "other\nshared\n", went)
    client:until_said("early", 1, "ready\nhi\nwent\n")
  end
  assert(assert(disk.stdin_stream):close())
  assert(assert(disk:wait()).code == 0)
end

--- An encrypted disk is opened by the key ahead of the first request, and its programs have the files. Another key, a part of
--- one and none are refused, and so is one for a disk that is not encrypted.
local function test_a_key_ahead_of_the_requests_opens_an_encrypted_disk(tmp: string)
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
  do
    local client <close> = machine(tmp, "plain.db")
    client:ask({ id = "sh", start = { words = { "sh", "-c", "true" } } })
    assert(client:status("sh") == 0)
  end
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

--- What cannot be done is told, and the machine goes on.
local function test_a_bad_request_is_told(tmp: string)
  local client <close> = machine(tmp)
  assert(assert(client.child.stdin_stream):write("what\n"))
  assert(client:hear().id == "")
  client:ask({ id = "a" })
  assert(client:hear().error == "a request has one of start, connect, input, signal, eof, key, service and sign")
  client:ask({ id = "a", eof = true, input = "" })
  assert(client:hear().error == "a request has one of start, connect, input, signal, eof, key, service and sign")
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

--- A program that [`Machine.call`] runs reads and writes as one started here, and is sent the caller's signals.
local function test_a_call_runs_one_program(tmp: string)
  local client <close> = machine(tmp)
  local said: mut {string} = { "", "" }
  Poll.run(function()
    local signals: Channel.Queue<integer> = Channel.new({ capacity = 1 })
    local status = assert(Machine.call(assert(client.child.stdout_stream), assert(client.child.stdin_stream), {
      start = { words = { "sh", "-c", "cat; echo err >&2; sleep 1000" } },
      input = Stream.from_string("typed\n"), signals = signals,
      output = function(fd: integer, bytes: string): (true) | (nil, Failure)
        said[fd] = said[fd]! .. bytes
        if fd == 2 then assert(signals:send(sys.SIGINT)) end
        return true
      end,
    }))
    assert(status == 130, tostring(status))
  end)
  assert(said[1] == "typed\n" and said[2] == "err\n", said[1]! .. said[2]!)
end

--- One that cannot start is told as its own words would be, and a machine that ends first is a failure.
local function test_a_call_that_fails(tmp: string)
  local client <close> = machine(tmp)
  local said = ""
  local function output(fd: integer, bytes: string): (true) | (nil, Failure)
    assert(fd == 2)
    said = said .. bytes
    return true
  end
  local events, requests = assert(client.child.stdout_stream), assert(client.child.stdin_stream)
  Poll.run(function()
    assert(Machine.call(events, requests, { start = { words = {} }, output = output }) == 126)
    assert(said == "cosmic: machine: start names no program\n", said)
    local lost, why = Machine.call(events, requests, {
      start = { words = { "sh", "-c", "echo on >&2; sleep 1000" } },
      output = function(_: integer, _: string): (true) | (nil, Failure)
        assert(client.child:stop(sys.SIGKILL))
        return true
      end,
    })
    assert(lost == nil and why.message == "the machine ended before the program did", tostring(why))
    local none, unread = Machine.call(Stream.from_string("SSH-2.0-x\n"), Stream.collect(), { start = { words = { "sh" } }, output = output })
    assert(none == nil and unread.message:find("no machine answers there", 1, true) ~= nil, tostring(unread))
  end)
end

--- A program of one machine starts programs on another by its socket, two at the same time on one connection each. The
--- machine that listens goes on after its clients. A signal ends it and removes the socket, also while a client is there
--- that gave a key and does not read what its program writes.
local function test_a_program_reaches_another_machine_by_a_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.mkdirs(tmp .. "/far"))
  assert(Fs.mkdirs(tmp .. "/near"))
  local started = Test.cosmic({ "machine", "--listen", "computer.sock" }, { cwd = tmp .. "/far", stderr = "stream", timeout_ns = Clock.seconds(60) })
  local far <close> = assert(Child.start(started.argv, started.options))
  local told, untold = Stream.lines(assert(far.stderr_stream), 1 << 16):next()
  if told == nil then error(untold) end
  assert(told ~= false, "the machine ended before it listened")
  assert(told:sub(-18) == "/far/computer.sock", told)
  assert(Fs.write(tmp .. "/near/ask.tl", [[
local Failure = require("cosmic.failure")
local Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Program = require("cosmic.agent.program")
local Stream = require("cosmic.stream")
local names: mut {string} = {}
for name in pairs(Machine.sockets()) do names[#names + 1] = name end
table.sort(names)
print(table.concat(names, " "))
Poll.run(function()
  for _ = 1, 2 do
    Poll.spawn(function()
      local conn <close> = assert(Net.connect(Net.unix(assert(Machine.sockets()["computer"]))))
      local status = assert(Machine.call(conn, conn, { start = { words = { "sh", "-c", "basename $PWD; exit 7" } },
        output = function(_: integer, bytes: string): (true) | (nil, Failure) return Stream.to_fd(1):write(bytes) end }))
      print(tostring(status))
    end)
  end
  local program = assert(Program.at(assert(Machine.sockets()["computer"]))({ "sh", "-c", "cat; echo last >&2" }))
  assert(program:write("back\n"))
  assert(program:read() == "back\n")
  assert(program:close())
end)
]]))
  do
    local near <close> = machine(tmp .. "/near", "--socket", "../far/computer.sock", "--socket", tmp .. "/other")
    near:ask({ id = "ask", start = { words = { "ask.tl" } } })
    assert(near:status("ask") == 0, near.said["ask:2"])
    local said = near.said["ask:1"]!
    assert(said:sub(1, 15) == "computer other\n", said)
    local lines: mut {string} = {}
    for line in said:sub(16):gmatch("[^\n]+") do
      lines[#lines + 1] = line
    end
    table.sort(lines)
    assert(table.concat(lines, " ") == "7 7 far far", said)
  end
  local late <close> = assert(Net.connect(Net.unix(tmp .. "/far/computer.sock")))
  assert(late:write('{"id":"k","key":{"host":"h.example","value":"0123456789abcdef0123456789abcdef"}}\n' ..
      '{"id":"p","start":{"words":["sh","-c","echo up; yes"]}}\n'))
  local up, down = Stream.lines(late, 1 << 16):next()
  assert(up ~= nil and up ~= false, tostring(down))
  assert(far:stop(sys.SIGTERM))
  local ended = assert(far:wait())
  assert(ended.code == 0, tostring(ended.code))
  assert(Fs.stat(tmp .. "/far/computer.sock") == nil)
end

--- A machine connects to a socket where it is, and the connection is like a program. A folder gives the sockets in it.
local function test_connects_to_a_socket(tmp: string)
  unix_socket.skip_if_refused(tmp)
  assert(Fs.mkdirs(tmp .. "/run"))
  local listener = assert(Net.listen(Net.unix(tmp .. "/run/cert.sock")))
  assert(Fs.write(tmp .. "/run/notes.txt", ""))
  assert(Fs.write(tmp .. "/names.tl", 'for name, path in pairs(require("cosmic.machine").sockets()) do print(name, path) end\n'))
  local client <close> = machine(tmp, "--socket", "run/")
  client:ask({ id = "names", start = { words = { "names.tl" } } })
  assert(client:status("names") == 0, client.said["names:2"])
  assert(client.said["names:1"] == "cert\t" .. assert(Fs.absolute(tmp)) .. "/run/cert.sock\n", client.said["names:1"])
  client:ask({ id = "c", connect = "run/cert.sock" })
  client:types("c", "sign ")
  client:types("c", "this")
  local conn = assert(listener:accept())
  assert(conn:write("signed"))
  assert(conn:shutdown("write"))
  -- The other end has said all, and still reads.
  local event = client:hear()
  while event.eof ~= true do
    assert(event.id == "c" and event.exit == nil)
    event = client:hear()
  end
  client:types("c", " and that")
  client:ask({ id = "c", eof = true })
  assert(assert(Stream.read_all(conn)) == "sign this and that")
  assert(conn:close())
  assert(client:status("c") == 0 and client.said["c:1"] == "signed", client.said["c:1"])
  -- A signal closes it, and so does the end of the client.
  client:ask({ id = "d", connect = "run/cert.sock" })
  local second = assert(listener:accept())
  assert(second:shutdown("write"))
  assert(client:hear().eof == true)
  client:ask({ id = "d", signal = 15 })
  assert(client:status("d") == 0 and second:read() == false)
  -- Input that the other end did not take is a failure, also after its last word.
  client:ask({ id = "f", connect = "run/cert.sock" })
  local gone = assert(listener:accept())
  assert(gone:close())
  while client:hear().eof ~= true do end
  client:types("f", "lost")
  assert(client:hear().error ~= nil)
  assert(client:status("f") == 1)
  client:ask({ id = "e", connect = "run/cert.sock" })
  local third = assert(listener:accept())
  assert(assert(client.child.stdin_stream):close())
  assert(third:read() == false)
  assert(listener:close())
end

--- A connection to a path where nothing listens is refused as a program that does not start is.
local function test_refuses_a_connection_to_nothing(tmp: string)
  local client <close> = machine(tmp)
  client:ask({ id = "c", connect = "none.sock" })
  local refused = client:hear()
  assert(refused.id == "c" and refused.error ~= nil and refused.error:find("none.sock", 1, true) ~= nil, refused.error)
  assert(client:status("c") == 126)
end

--- Two sockets with one name are refused before the machine starts, because a program could reach only one of them.
local function test_sockets_have_names_of_their_own(tmp: string)
  local started = Test.cosmic({ "machine", "--socket", "a/x.sock", "--socket", "b/x.sock" }, { cwd = tmp, stderr = "capture", timeout_ns = Clock.seconds(60) })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 5, tostring(ran.code))
  assert(ran.stderr!:find("two sockets with the name", 1, true) ~= nil, ran.stderr)
end
