--- Checks the native host by the cases that a page's host passes (core/wasm/host_cases.json), and by a few of its own:
---
---     bin/cosmic core/native/host_check.tl HOST PROGRAM TOOL [CASE...]
---
--- HOST is `cosmic-host` as `bin/zig build native-host-here` leaves it, and PROGRAM is internal/ci/testdata/wasm/cmd/page, built with
--- `--arch wasi-wasm32`. TOOL is cosmic itself as such a module, as `cosmic pack --without launcher --arch wasi-wasm32 -o TOOL`
--- writes it. All cases run if none is named. Prints a line for each, and exits 1 if one fails.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Defer = require("cosmic.defer")
local Directory = require("cosmic.directory")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local type Machine = require("cosmic.machine")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Service = require("cosmic.service")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local agent_fixture = require("internal.build.agent_fixture")
local sys = require("cosmic.sys")

--- How many cases run at a time.
local AT_ONCE <const> = 4

--- What opens the disk of a machine and the file of its keys, and what the machine puts into the requests of its programs.
local DISK_KEY <const>, KEYS_KEY <const>, KEY <const> = ("k"):rep(32), ("f"):rep(32), "sk-of-the-person-0123456789"

--- Why a host does not go on from an image that its key does not open.
local UNOPENED <const> = "the image is of another key, or not whole"

--- A program that prints what it finds under a new root.
local LOOKS <const> = [[
local Fs = require("cosmic.fs")
local Sqlite = require("cosmic.sqlite")
print((assert(Fs.read("/in/file")):gsub("\n", "")))
local db <close> = assert(Sqlite.open("/in/db", { writable = true, create = true }))
assert(db:exec("CREATE TABLE t AS SELECT 7 AS n"))
print(assert(db:one("SELECT n FROM t")):integer(1))
for _, path in ipairs({ "/out", "/machine/out", "/tmp/machine.db" }) do
  print(Fs.stat(path) ~= nil)
end
]]

--- A program that does something else while it connects.
local ASKS <const> = [[local Clock, Net, Poll = require("cosmic.clock"), require("cosmic.net"), require("cosmic.poll")
Poll.run(function()
  local dials = Poll.spawn(function() assert(assert(Net.dial("slow.example", 7)):close()) end)
  assert(Clock.sleep(Clock.ms(200)))
  print("goes on")
  assert(dials:join())
  print("connected")
end)]]

local EVENT <const> = Shape.record_of("cosmic.machine.Event")

--- One run of the program, while it lasts.
local record Running
  --- The directory that it has as `/`.
  root: string
  --- What it printed so far.
  mut said: string
end

--- What a host of a case is given: the image that it is saved to, the file of its key, and the database of the program.
local record Files
  image: string
  key: string
  database: string
end

local record Case
  name: string
  --- What follows the program's name; the name of the case if nil.
  words?: {string}
  --- Options of `cosmic-host`.
  options?: {string}
  --- Whether it is a word of cosmic itself, and not of the test's program.
  tool?: boolean
  --- What it reads on its input, a moment after it starts.
  input?: string
  --- What it has printed once its input ends; nil to end the input at once.
  closes?: string
  --- Turns what it printed into what `prints` has.
  reads?: function(string): string
  --- What it prints; what host_cases.json has for the name if nil.
  prints?: string
  --- Runs as a task beside it.
  beside?: function(Running)
  --- What runs in the same root, once this has passed.
  after?: Case
  --- The host is saved once the program has printed this, and a second host goes on, whose output counts too.
  saves?: string
  --- What happens between the two hosts to what they are given.
  between?: function(Files)
  --- Why the second host starts anew.
  refused?: string
end

--- Returns the database that `program`, a module, has in it. Raises if there is none.
local function database_of(program: string): string
  local bytes = assert(Fs.read(program))
  local at: integer = 0
  while true do
    at = assert((bytes:find("SQLite format 3\0", at + 1, true)), "no database in " .. program)
    local page, _ = string.unpack(">I2", bytes, at + 16)
    local pages, _ = string.unpack(">I4", bytes, at + 28)
    -- The core has these words too, with no header after them.
    if page == 4096 and pages > 0 and at + page * pages - 1 <= #bytes then return bytes:sub(at, at + page * pages - 1) end
  end
end

--- Returns `requests` as the machine reads them, after the key of its disk.
local function asked(requests: {Machine.Request}): string
  local text = DISK_KEY
  for _, request in ipairs(requests) do
    text = text .. assert(Json.encode_any(request)) .. "\n"
  end
  return text
end

--- Returns what the programs of a machine wrote and how they ended, from the events that it printed.
local function told(events: string): string
  local text = ""
  for line in events:gmatch("[^\n]+") do
    local event = assert(Shape.decode_into(line, EVENT.spec))
    if event.output ~= nil then text = text .. assert(Codec.unbase64(event.output)) end
    if event.error ~= nil then text = text .. "refused: " .. event.error .. "\n" end
    if event.exit ~= nil then text = text .. "exit " .. tostring(event.exit) .. "\n" end
  end
  return text
end

--- Waits until the program has printed `text`. It never returns if it does not, and ends with the case.
local function until_said(run: Running, text: string)
  while not run.said:find(text, 1, true) do
    assert(Clock.sleep(Clock.ms(5)))
  end
end

local function main(words: {string}): integer
  local host, program, tool = words[1], words[2], words[3]
  if host == nil or program == nil or tool == nil then
    print("usage: host_check.tl HOST PROGRAM TOOL [CASE...]")
    return 2
  end
  local expected = assert(Shape.decode_into(assert(Fs.read("core/wasm/host_cases.json")), Shape.map(Shape.list(Shape.string))))
  local scratch = assert(Fs.mkdtemp("host-check-"))
  local database = scratch .. "/program.db"
  assert(Fs.write(database, database_of(program)))
  assert(Fs.write(scratch .. "/tool.db", database_of(tool)))
  assert(Fs.write(scratch .. "/key", ("i"):rep(32)))
  local failed = 0

  --- Runs a host for `case` to its end and adds what it prints to `run`. Saves it once `run` has `saves`, or else has it
  --- read what the case types. Returns how it ended.
  local function runs(case: Case, run: Running, files: Files, saves?: string): Child.Result
    local argv: mut {string} = { host, "--mount", "/=" .. run.root, "--mount", "/bin/page=" .. files.database, "--env", "PWD=/data" }
    if case.saves ~= nil then
      argv[#argv + 1] = "--image"
      argv[#argv + 1] = files.image
      argv[#argv + 1] = "--image-key"
      argv[#argv + 1] = files.key
    end
    for _, option in ipairs(case.options or {}) do
      argv[#argv + 1] = option
    end
    for _, word in ipairs({ "--", "page", "--database", "/bin/page" }) do
      argv[#argv + 1] = word
    end
    for _, word in ipairs(case.words or { case.name }) do
      argv[#argv + 1] = word
    end
    local child <close> = assert(Child.start(argv, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = Clock.seconds(60) }))
    local input = assert(child.stdin_stream)
    local typing = Poll.spawn(function()
      if saves ~= nil then
        until_said(run, saves)
        assert(sys.kill(child.pid, sys.SIGUSR1))
        return
      end
      assert(Clock.sleep(Clock.ms(300)))
      if case.input ~= nil then local _, _ = input:write(case.input) end
      if case.closes ~= nil then until_said(run, case.closes) end
      local _, _ = input:close()
    end)
    -- Also if this task is killed, because its input can wait for what never comes.
    local _ <close> = Defer.new(function() typing:kill() end)
    local beside = if case.beside ~= nil then Poll.spawn(function() case.beside!(run) end) else nil end
    local output = assert(child.stdout_stream)
    while true do
      local piece = output:read()!
      if piece == false then break end
      run.said = run.said .. piece
    end
    local ended = assert(child:wait())
    if beside ~= nil then beside:kill() end
    return ended
  end

  --- Returns true if `case` passed, and prints which.
  local function passes(case: Case, root: string): boolean
    local began = Clock.monotonic_ns()
    local run: Running = { root = root, said = "" }
    local files: Files = { image = root .. ".image", key = scratch .. "/key", database = if case.tool == true then scratch .. "/tool.db" else database end }
    local saved = true
    if case.between ~= nil then
      files = { image = files.image, key = root .. ".key", database = root .. ".db" }
      assert(Fs.write(files.database, assert(Fs.read(database))))
      assert(Fs.write(files.key, assert(Fs.read(scratch .. "/key"))))
    end
    if case.saves ~= nil then
      saved = Child.shell_status(runs(case, run, files, case.saves)) == 137 and assert(Fs.stat(files.image)).size > 0
      if case.between ~= nil then case.between!(files) end
    end
    local ended = runs(case, run, files)
    local wanted = case.prints
    if wanted == nil then
      local text = ""
      for _, line in ipairs(assert(expected[case.name])) do
        text = text .. line .. "\n"
      end
      wanted = text
    end
    if case.reads ~= nil then run.said = case.reads(run.said) end
    local passed = saved and ended.code == 0 and run.said == wanted
    if case.refused ~= nil then passed = passed and (ended.stderr or ""):find(case.refused, 1, true) ~= nil end
    -- An image is used once, and one that this key does not open stays.
    if case.saves ~= nil then passed = passed and (Fs.stat(files.image) ~= nil) == (case.refused == UNOPENED) end
    print(("%s %s, %d ms"):format(if passed then "passed" else "FAILED" end, case.name, (Clock.monotonic_ns() - began) // 1000000))
    if not passed then print("it ended with " .. tostring(Child.shell_status(ended)) .. " and printed:\n" .. run.said .. (ended.stderr or "") .. "instead of:\n" .. wanted!) end
    return passed
  end

  -- `localhost` is this machine's own loopback for the program too, except at a port that a program of the host listens at.
  local pair: Tls.Pair = { cert = assert(Fs.read("testdata/tls/a.pem")), key = assert(Fs.read("testdata/tls/a.key")) }
  assert(Server.serving({
    tls = Tls.certs(Tls.static({ pair })),
    handle = function(req: Server.Request): Server.Reply
      if req.path ~= "/v1/messages" then return { status = 200, body = req.path .. " by " .. req.tls!.version } end
      if req.headers["x-api-key"] ~= KEY then return { status = 401 } end
      -- The model, which writes a file, and is done once it is told what came of that.
      local answered = assert(Stream.read_all(req.body)):find('"tool_result"', 1, true) ~= nil
      local reply: Json.Value = if answered then agent_fixture.text_reply("done") else {
        content = { { type = "tool_use", id = "t1", name = "run", input = { code = 'assert(require("cosmic.fs").write("made.txt", "by the agent\\n"))' } } },
        stop_reason = "tool_use" } end
      return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = agent_fixture.streamed(assert(Json.encode(reply))) }
    end,
  }, function(address: Net.Address)
    local echo <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local spare = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local forwarded = tostring(spare.address.port)
    assert(spare:close())
    -- A listener with no room, so that a connection to it waits until this accepts one.
    local full <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { backlog = 1 }))
    local waiting: mut {Net.Conn} = {}
    while true do
      local one = Net.dial("127.0.0.1", full.address.port!, { timeout_ns = Clock.ms(200) })
      if one == nil then break end
      waiting[#waiting + 1] = one
    end
    local notes = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _served <close> = Directory.serve_connections(notes, function(_: Net.Conn): Directory.At?
      return Service.folder({ today = Service.file({ read = function(): string return "a sunny day" end }) })
    end)
    local echoes = "=127.0.0.1:" .. tostring(echo.address.port)
    local secure = "https://localhost:" .. tostring(address.port) .. "/over"
    local cases: {Case} = {
      { name = "works", input = "late" }, { name = "keeps", after = { name = "keeps again", words = { "keeps" } } }, { name = "family", input = "late" },
      { name = "files" }, { name = "programs" }, { name = "pipes" }, { name = "tunnel" }, { name = "directories" }, { name = "rooted" }, { name = "rooted twice" }, { name = "names of sockets" }, { name = "readers" }, { name = "halves" }, { name = "log" }, { name = "turns" }, { name = "waits held" },
      { name = "held", options = { "--url", "tcp:echo.example:7" .. echoes, "--url", "tcp:ECHO.example:7" .. echoes } },
      { name = "linked", prints = "a link leads there, none ENOENT, in no folder ENOENT\n", options = { "--url", "unix:/run/far/my build.sock" .. echoes } },
      { name = "goes on while the app asks", tool = true, words = { "-e", ASKS }, prints = "goes on\nconnected\n", options = { "--url", "tcp:slow.example:7=127.0.0.1:" .. tostring(full.address.port) },
        beside = function(run: Running)
          until_said(run, "goes on")
          -- The dials that fill the listener, and then that of the program.
          for _ = 1, #waiting + 1 do
            assert(assert(full:accept()):close())
          end
        end },
      { name = "a named pipe", tool = true, prints = "fifo\n",
        words = { "-e", 'local Clock = require("cosmic.clock") while Fs.stat("/fifo") == nil do assert(Clock.sleep(Clock.ms(10))) end print(assert(Fs.stat("/fifo")).kind)' },
        beside = function(run: Running)
          assert(sys.mkfifo(run.root .. "/fifo", 384))
        end },
      { name = "watches" }, { name = "watches others", beside = function(run: Running)
        assert(Fs.mkdirs(run.root .. "/shared"))
        assert(Fs.write(run.root .. "/shared/shared.db", ""))
        until_said(run, "another writes")
        -- Until it is told of one: it prints that before it waits.
        while true do
          assert(Fs.append(run.root .. "/shared/shared.db", "x"))
          assert(Clock.sleep(Clock.ms(50)))
        end
      end },
      { name = "serve", options = { "--forward", forwarded .. "=49152" }, beside = function(run: Running)
        until_said(run, "the page is next")
        local reply = assert(Http.get("http://127.0.0.1:" .. forwarded .. "/page", { timeout_ns = Clock.seconds(20) }))
        assert(reply.body == "GET /page from 127.0.0.1", reply.body)
      end },
      { name = "saved", input = "early", saves = "saves\n", options = { "--url", "tcp:echo.example:7" .. echoes } },
      { name = "saved held", words = { "naps" }, saves = "naps\n", prints = "naps\nslept it all true\n", options = { "--policy", '{"paths":[{"path":"/","letters":"rwxc"}]}' } },
      { name = "saved under a new root", words = { "goes on held" }, saves = "naps\n", prints = "naps\nits own listener\nconnect EACCES\n", options = { "--policy", '{"paths":[{"path":"/","letters":"rwxc"}],"mounts":["tcp:notes.example:564\\n/drawer"]}' } },
      { name = "saved, then cut short", words = { "naps" }, saves = "naps\n", prints = "naps\nnaps\nslept it all true\n", between = function(files: Files)
        assert(Fs.write(files.image, assert(Fs.read(files.image)):sub(1, -5000)))
      end, refused = UNOPENED },
      { name = "saved, then one byte changed", words = { "naps" }, saves = "naps\n", prints = "naps\nnaps\nslept it all true\n", between = function(files: Files)
        local image = assert(Fs.read(files.image))
        local at = #image - 100000
        assert(Fs.write(files.image, image:sub(1, at - 1) .. string.char(image:byte(at)! ~ 1) .. image:sub(at + 1)))
      end, refused = UNOPENED },
      { name = "saved, then another key", words = { "naps" }, saves = "naps\n", prints = "naps\nnaps\nslept it all true\n", between = function(files: Files)
        -- The program's own words are in its memory, and not to be read in the file.
        assert(assert(Fs.read(files.image)):find("slept it all", 1, true) == nil)
        assert(Fs.write(files.key, ("j"):rep(32)))
      end, refused = UNOPENED },
      { name = "saved, then changed", words = { "naps" }, saves = "naps\n", prints = "naps\nnaps\nslept it all true\n", between = function(files: Files)
        assert(Fs.write(files.database, assert(Fs.read(files.database))))
      end, refused = "a file that a program had open has changed" },
      -- The agent runs in the machine, over the person's key; then another machine has what it wrote, on the encrypted disk.
      { name = "machine", tool = true, words = { "machine", "--encrypted", "/tmp/machine.db" }, closes = '"exit"', reads = told,
        prints = "done\nby the agent\nexit 0\n",
        options = { "--url", "tcp:api.a.test:443=127.0.0.1:" .. tostring(address.port), "--env", "SSL_CERT_FILE=/ca.pem", "--mount", "/ca.pem=testdata/tls/ca.pem" },
        input = asked({ { id = "", key = { host = "api.a.test", value = KEY } }, { id = "agent", start = { words = { "sh", "-c",
          "mkdir work && cd work && export ANTHROPIC_API_KEY=key:api.a.test ANTHROPIC_BASE_URL=https://api.a.test && cosmic agent ask --sandbox off hi 2>/dev/null && cat made.txt" } } } }),
        after = { name = "machine again", tool = true, words = { "machine", "--encrypted", "/tmp/machine.db" }, closes = '"exit"', reads = told,
          prints = "by the agent\nexit 0\n", input = asked({ { id = "cat", start = { words = { "sh", "-c", "cat work/made.txt" } } } }) } },
      { name = "ends a program", tool = true, prints = "ended\n",
        words = { "machine", "/tmp/ps.db", "sh", "-c", "mount /dev/machine/prog /prog; cosmic sh -c 'echo $$ > pid; sleep 60; :' & while [ ! -s pid ]; do sleep 0.05; done; " ..
          "ps | grep -q \"^ *$(cat pid) .*sleep 60\" && kill $(cat pid); wait $!; [ $? = 143 ] && echo ended" } },
      -- An app puts the sockets of what it gives beside those of the machine, and those of the computer's services in `host`, before the machine starts.
      { name = "given by the app", tool = true, prints = "cmd dump host prog tailnet\nnotes\nposted\n",
        words = { "sh", "-c", "mkdir -p /dev/machine/host /srv; echo > /dev/machine/tailnet; echo > /dev/machine/host/notes; echo > /srv/posted; " ..
          "cosmic machine /tmp/given.db sh -c 'echo $(ls /dev/machine); ls /dev/machine/host /srv | grep -x -e notes -e posted'" } },
      -- The name of a socket that the app knows is an empty file, also for a program under a new root.
      { name = "given by the app, held", tool = true, prints = "a sunny day\n", options = { "--url", "unix:/run/app/notes=127.0.0.1:" .. tostring(notes.address.port) },
        words = { "sh", "-c", "mkdir -p /run/app /part; : > /run/app/notes; cosmic -e '" ..
          'local Directory = require("cosmic.directory") assert(Directory.mount("/part/notes", require("cosmic.net").unix("/run/app/notes"))) assert(Directory.bind("/part", "/")) ' ..
          'assert(require("cosmic.child").run({ assert(require("cosmic.proc").executable()), "-e", [[print(require("cosmic.fs").read("/notes/today"))]] }, { stdout = "inherit", stderr = "inherit", timeout_ns = 20000000000 }))' .. "'" } },
      -- A part of the machine's disk is the new root of a program there: what it starts has that part, with a database in it, and no more.
      { name = "rooted disk", tool = true, closes = '"said"', input = "",
        reads = function(text: string): string return (text:gsub('"id":"%w+"', '"id":"ID"')) end,
        words = { "machine", "--screen", "/tmp/machine.db", "sh", "-c", "mkdir -p part/in part/app; echo kept > part/in/file; echo no > out; cat > part/app/looks.tl <<'END'\n" .. LOOKS .. "END\n" ..
          "mount /dev/machine/draw /dev/draw; said=$(cosmic -e '" ..
          'local Child, Proc = require("cosmic.child"), require("cosmic.proc") assert(require("cosmic.directory").bind("/machine/part", "/")) ' ..
          'local ran = assert(Child.run({ assert(Proc.executable()), "/app/looks.tl" }, { stdout = "inherit", stderr = "inherit", timeout_ns = 20000000000 })) print(ran.code)' ..
          "' | tr '\\n' ' '); { read id; echo \"{\\\"said\\\":\\\"$said\\\"}\" > /dev/draw/$id/data; } < /dev/draw/clone" },
        prints = '{"id":"ID","draw":{"said":"kept 7 false false false 0 "}}\n{"id":"ID","eof":true}\n' },
      -- A machine that is saved goes on with its disk, which one of its programs serves to the others.
      { name = "saved with a disk", tool = true, saves = '"before"', input = "",
        reads = function(text: string): string return (text:gsub('"id":"%w+"', '"id":"ID"')) end, closes = '"after"',
        words = { "machine", "--screen", "/tmp/machine.db", "sh", "-c", "mount /dev/machine/draw /dev/draw; echo one > file; { read id; echo '{\"said\":\"before\"}' > /dev/draw/$id/data; sleep 2; " ..
          "echo two >> file; cosmic -e 'print((assert(require(\"cosmic.fs\").read(\"file\")):gsub(\"\\n\", \" \")))' > said; echo \"{\\\"after\\\":\\\"$(cat said)\\\"}\" > /dev/draw/$id/data; } < /dev/draw/clone" },
        prints = '{"id":"ID","draw":{"said":"before"}}\n{"id":"ID","draw":{"after":"one two "}}\n{"id":"ID","eof":true}\n' },
      -- An app's machine, which has the services of a tailnet node, and whose first program adds a key and spends it. Then the app deletes the key by another host, and the program sees that.
      { name = "keys", tool = true, closes = '"gone"', reads = function(text: string): string return (text:gsub('"id":"%w+"', '"id":"ID"')) end,
        words = { "machine", "--screen", "--encrypted", "--keys", "/tmp/keys.db", "/tmp/machine.db", "sh", "-c",
          "mount /dev/machine/keys /mnt/factotum; echo 'key {\"proto\":\"header\",\"host\":\"api.a.test\",\"!key\":\"" .. KEY .. "\"}' > /mnt/factotum/ctl; " ..
            "export ANTHROPIC_API_KEY=key:api.a.test ANTHROPIC_BASE_URL=https://api.a.test; mount /dev/machine/tailnet /tmp/net; said=\"$(cosmic agent ask --sandbox off hi 2>/dev/null) $(cosmic json -r '$.state' /tmp/net/status) $(cd /dev/machine; echo *)\"; " ..
            "mount /dev/machine/draw /dev/draw; { read id; echo \"{\\\"said\\\":\\\"$said\\\"}\" > /dev/draw/$id/data; " ..
            "while [ -n \"$(cat /mnt/factotum/ctl)\" ]; do sleep 0.05; done; cat /mnt/factotum/ctl && echo '{\"gone\":true}' > /dev/draw/$id/data; } < /dev/draw/clone" },
        prints = '{"id":"ID","draw":{"said":"done Stopped cmd disk draw dump host keys net prog tailnet"}}\n{"id":"ID","draw":{"gone":true}}\n{"id":"ID","eof":true}\n', input = DISK_KEY .. KEYS_KEY,
        options = { "--url", "tcp:api.a.test:443=127.0.0.1:" .. tostring(address.port), "--env", "SSL_CERT_FILE=/ca.pem", "--mount", "/ca.pem=testdata/tls/ca.pem" },
        beside = function(run: Running)
          until_said(run, '"said"')
          local deletes: Case = { name = "deletes", words = { "machine", "--encrypted", "--keys", "/tmp/keys.db" }, closes = '"done"',
            input = KEYS_KEY .. '{"id":"1","delete":"api.a.test"}\n' }
          local _ = runs(deletes, { root = run.root, said = "" }, { image = "", key = "", database = scratch .. "/tool.db" })
        end },
      -- This program's own TLS, as the host has none.
      { name = "gets", words = { "gets", secure }, prints = "got /over by TLSv1.3\n", options = { "--env", "SSL_CERT_FILE=/ca.pem", "--mount", "/ca.pem=testdata/tls/ca.pem" } },
    }
    local wanted: mut {string:boolean} = {}
    for i = 4, #words do
      wanted[words[i]!] = true
    end
    local left: mut {Case} = {}
    for _, case in ipairs(cases) do
      if #words == 3 or wanted[case.name] == true then left[#left + 1] = case end
    end
    local runners: mut {Poll.Task} = {}
    for i = 1, AT_ONCE do
      runners[i] = Poll.spawn(function()
        while #left > 0 do
          local case = table.remove(left, 1)!
          local root = scratch .. "/" .. case.name
          assert(Fs.mkdirs(root .. "/data"))
          assert(Fs.mkdirs(root .. "/tmp"))
          local passed = passes(case, root)
          if passed and case.after ~= nil then passed = passes(case.after!, root) end
          if not passed then failed = failed + 1 end
        end
      end)
    end
    for _, runner in ipairs(runners) do
      assert(runner:join())
    end
  end))
  assert(Fs.remove_tree(scratch))
  return if failed > 0 then 1 else 0 end
end

return main
