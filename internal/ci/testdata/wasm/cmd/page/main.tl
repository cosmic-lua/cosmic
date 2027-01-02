--- Run by core/wasm/host_check.mjs in a page's host and by core/native/host_check.tl in the native one, which hold it
--- to what it prints (core/wasm/host_cases.json).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Control = require("cosmic.tailnet.control")
local Directory = require("cosmic.directory")
local Env = require("cosmic.env")
local Factotum = require("cosmic.factotum.srv")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Json = require("cosmic.json")
local KeysPage = require("cosmic.factotum.page")
local Net = require("cosmic.net")
local NetProxy = require("cosmic.net.proxy")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Programs = require("cosmic.proc.srv")
local Sandbox = require("cosmic.sandbox")
local Server = require("cosmic.http.server")
local Signal = require("cosmic.signal")
local Sqlite = require("cosmic.sqlite")
local Service = require("cosmic.service")
local Stream = require("cosmic.stream")
local TailKey = require("cosmic.tailnet.key")
local Tls = require("cosmic.tls")
local Volume = require("cosmic.volume")
local Watch = require("cosmic.watch")
local sys = require("cosmic.sys")

--- The input of a machine, whose reads wait as one of its tasks.
local class Requests is Stream.Reader
  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    local ready, why = Poll.readable(0)
    if ready == nil then return nil, why end
    return Stream.from_fd(0):read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- Runs this program again as a child, with the word `word`.
local function child(word: string, options: Child.Options): Child.Result
  local argv, env, fds, cwd = Proc.relaunch_command({ word })
  if argv == nil then error(tostring(env)) end
  return assert(Child.run(argv, { ...options, env = env, fds = fds, cwd = cwd }))
end

--- What a child does: `count` reads its input, `guard` waits for a signal, `sleep` waits longer than it is let, `lock` asks for a held lock, and
--- `long` prints more than a pipe is said to have room for.
local function in_child(word: string): integer
  if word == "sleep" then
    assert(Clock.sleep(Clock.seconds(100)))
  elseif word == "get" then
    local reply = assert(Http.get("http://localhost:49152/child", { timeout_ns = Clock.seconds(5) }))
    print("child got " .. reply.body)
  elseif word == "requests" then
    for _, url in ipairs({ "https://api.example.com/v1", "https://other.example/v1", "http://mack/", "http://other.example/v1" }) do
      local got, why = Http.get(url, { headers = { authorization = "Bearer key:api.example.com" }, timeout_ns = Clock.seconds(10) })
      print(if got ~= nil then tostring(got.status) .. " " .. got.body else tostring(why) end)
    end
  elseif word:sub(1, 1) == "/" then
    assert(Fs.write(word, "by a child"))
  elseif word == "becomes safe" then
    local argv, env, _, _ = Proc.relaunch_command({ "safe" })
    if argv == nil then error(tostring(env)) end
    error(tostring(Proc.exec(argv, { env = env! })))
  elseif word == "becomes given" or word == "becomes given twice" then
    error(tostring(Proc.exec({ assert(Proc.executable()), if word == "becomes given" then "given" else "becomes given" end })))
  elseif word == "becomes given lowest" then
    -- The number that `dup2` is told is the one that the next descriptor gets.
    local lowest = assert(sys.dup(9))
    assert(sys.close(lowest))
    assert(sys.dup2(9, lowest))
    error(tostring(Proc.exec({ assert(Proc.executable()), "given " .. tostring(lowest) })))
  elseif word:match("^given %d+$") ~= nil then
    print("child given at the lowest " .. assert(sys.read(math.tointeger(tonumber(word:sub(7))!)!, 100)))
  elseif word == "given" then
    print("child given " .. assert(sys.read(9, 100)))
  elseif word == "safe" then
    print("child read " .. assert(Fs.read("/safe/word")))
  elseif word == "long" then
    for _ = 1, 6 do
      print(string.rep("y", 49999))
    end
  elseif word == "guard" then
    local guard <close> = assert(Signal.guard())
    local pipe = assert(sys.pipe())
    print("guarded")
    -- The wait ends as a signal comes, and the program goes on.
    local waited, _ = Poll.readable(pipe.reader)
    print("woken " .. tostring(waited == nil) .. " by " .. tostring(guard:release()!))
  elseif word == "lock" then
    local file = assert(sys.open("/tmp/held", sys.O_RDWR, 0))
    local held, _ = sys.flock(file, "exclusive", 0)
    print("child's lock " .. tostring(held == true))
  else
    local count = 0
    while true do
      local got, trouble, errno = sys.read(0, 65536)
      if got == "" then break end
      if got ~= nil then
        count = count + #got
      elseif errno == sys.EAGAIN then
        assert(Poll.readable(0))
      else
        error(trouble)
      end
    end
    print("child read " .. tostring(count) .. " in " .. assert(sys.getcwd()))
    assert(Fs.write("/tmp/made", "by a child"))
    return 3
  end
  return 0
end

--- A signal ends a child that waits, and wakes one that guards against it.
local function signals()
  for _, word in ipairs({ "guard", "sleep" }) do
    local argv, env, fds, cwd = Proc.relaunch_command({ word })
    if argv == nil then error(tostring(env)) end
    local started <close> = assert(Child.start(argv,
      { stdout = "stream", env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }))
    local said = Stream.lines(assert(started.stdout_stream))
    if word == "guard" then
      assert(said:next() == "guarded")
    else
      assert(Clock.sleep(Clock.ms(50)))
    end
    assert(started:stop(sys.SIGINT))
    local told = said:next()
    print(word .. ", " .. tostring(told) .. ", " .. tostring(Child.shell_status(assert(started:wait()))))
  end
end

--- Children, links, modes and locks, on files that no other run has.
local function family(): integer
  local counted = child("count", { input = string.rep("x", 300000), stdout = "capture", timeout_ns = Clock.seconds(20) })
  print("exit " .. tostring(counted.code) .. ", " .. tostring(counted.stdout) .. assert(Fs.read("/tmp/made")))
  -- The page's own input, which comes while the child waits for it.
  local handed = child("count", { stdin = "inherit", timeout_ns = Clock.seconds(20) })
  local long = child("long", { stdout = "capture", timeout_ns = Clock.seconds(20) })
  print("exit " .. tostring(handed.code) .. ", a long output " .. tostring(#(long.stdout or "")) .. " " .. tostring(long.code))
  local slept = child("sleep", { timeout_ns = Clock.ms(100) })
  print("stopped " .. tostring(slept.timed_out))
  signals()
  local file = assert(sys.open("/tmp/held", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(file, "exclusive", 0))
  assert(sys.chmod("/tmp/held", 0x1e8))
  -- The lock of the file and those of SQLite in it are of two kinds, and one program may have both (internal/build/rebuild_lock.tl).
  do
    local both <close> = assert(Sqlite.open("/tmp/held", { busy_timeout_ns = 0 }))
    local begun, why = both:exec("BEGIN IMMEDIATE; ROLLBACK")
    print("with a database's lock " .. tostring(begun ~= nil) .. " " .. tostring(why))
  end
  local _ = child("lock", { timeout_ns = Clock.seconds(20) })
  assert(sys.close(file))
  local _ = child("lock", { timeout_ns = Clock.seconds(20) })
  assert(sys.symlink("held", "/tmp/link"))
  assert(sys.chmod("/tmp/link", 0x1e8))
  local gone, _ = sys.unlink("/tmp/link/")
  local null = assert(sys.open("/dev/null", sys.O_RDWR, 0))
  print("unlinked " .. tostring(gone == true) .. ", a terminal " .. tostring(sys.isatty(null)))
  assert(sys.close(null))
  print("mode " .. string.format("%o", assert(sys.stat("/tmp/held")).mode) .. " through " .. assert(sys.readlink("/tmp/link")))
  -- A child has the volumes of its parent, and is given the key of one that is encrypted. So is a program that it becomes.
  local safe <close> = assert(Volume.open("/tmp/safe.db", { key = string.rep("k", 32) }))
  assert(safe:mount("/safe"))
  assert(Fs.write("/safe/word", "of its parent"))
  local _ = child("safe", { timeout_ns = Clock.seconds(20) })
  local _ = child("becomes safe", { timeout_ns = Clock.seconds(20) })
  -- What a child is given stays open in each program that it becomes.
  assert(Fs.write("/tmp/word", "of its parent"))
  local word = assert(sys.open("/tmp/word", sys.O_RDONLY, 0))
  local _ = Child.run({ assert(Proc.executable()), "becomes given twice" }, { fds = { [9] = word }, timeout_ns = Clock.seconds(20) })!
  assert(sys.lseek(word, 0, sys.SEEK_SET))
  local _ = Child.run({ assert(Proc.executable()), "becomes given lowest" }, { fds = { [9] = word }, timeout_ns = Clock.seconds(20) })!
  assert(sys.close(word))
  return 0
end

--- Asks for the write lock of the database that two programs share: SQLite sleeps in C until it has it.
local function takes(db: Sqlite.Handle): boolean
  db:busy_timeout(Clock.seconds(3))
  local took, _ = db:exec("BEGIN IMMEDIATE")
  return took == true
end

--- A child waits in C for a lock that this program holds, and lets go of only once it has run again.
local function two_writers(): integer
  local db <close> = assert(Sqlite.open("/tmp/turns.db", { writable = true }))
  assert(takes(db))
  local argv, env, fds, cwd = Proc.relaunch_command({ "turn" })
  if argv == nil then error(tostring(env)) end
  local options: Child.Options = { stdout = "stream", env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }
  local started <close> = assert(Child.start(argv, options))
  local said = Stream.lines(assert(started.stdout_stream))
  assert(said:next() == "asks")
  assert(Clock.sleep(Clock.ms(50)))
  assert(db:exec("COMMIT"))
  print("the child's turn " .. tostring(said:next()!) .. " " .. tostring(assert(started:wait()).code))
  -- One that sleeps in C ends by a signal too.
  assert(takes(db))
  local slept <close> = assert(Child.start(argv, options))
  assert(Stream.lines(assert(slept.stdout_stream)):next() == "asks")
  assert(Clock.sleep(Clock.ms(50)))
  assert(slept:stop(sys.SIGINT))
  print("stopped " .. tostring(Child.shell_status(assert(slept:wait()))))
  return 0
end

--- Waits in a coroutine, which gives the thread back no more than a call of C does: for a while, and for what a child prints.
local function waits_held(): integer
  local argv, env, fds, cwd = Proc.relaunch_command({ "echoes" })
  assert(argv ~= nil, tostring(env))
  local silent, pipe = assert(sys.pipe()), assert(sys.pipe())
  local started <close> = assert(Child.start(argv,
    { stdin = "stream", stdout = pipe.writer, env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }))
  local held = coroutine.wrap(function()
    local began = Clock.monotonic_ns()
    local got = assert(sys.poll({ silent.reader, pipe.reader }, { sys.POLLIN, sys.POLLIN }, 30))
    print("nothing " .. tostring(got[1]) .. " " .. tostring(got[2]) .. " " .. tostring(Clock.monotonic_ns() - began >= Clock.ms(30)))
    for _ = 1, 3 do
      assert(started.stdin_stream!:write("a line\n"))
      got = assert(sys.poll({ silent.reader, pipe.reader }, { sys.POLLIN, sys.POLLIN }, -1))
      print(tostring(got[1]) .. " " .. tostring((got[2]! & sys.POLLIN) ~= 0) .. " " .. assert(sys.read(pipe.reader, 100)):gsub("\n", ""))
    end
  end)
  held()
  -- A signal that a guard holds ends such a wait.
  local again, its_env, its_fds, its_cwd = Proc.relaunch_command({ "waits for a signal" })
  assert(again ~= nil, tostring(its_env))
  local waits <close> = assert(Child.start(again,
    { stdout = "stream", env = its_env, fds = its_fds, cwd = its_cwd, timeout_ns = Clock.seconds(20) }))
  for line in Stream.lines(assert(waits.stdout_stream)):each() do
    print(line)
    if line == "waits" then
      assert(Clock.sleep(Clock.ms(20)))
      assert(waits:stop(sys.SIGTERM))
    end
  end
  assert(waits:wait())
  return 0
end

--- Holds a signal, in a wait as those of [`waits_held`] that nothing else would end.
local function waits_for_a_signal(): integer
  local guard <close> = assert(Signal.guard())
  local silent = assert(sys.pipe())
  print("waits")
  coroutine.wrap(function()
    print("woken " .. tostring(assert(sys.poll({ silent.reader }, { sys.POLLIN }, -1))[1]))
  end)()
  print("by " .. tostring(guard:release()!))
  return 0
end

--- How many children count in one database at a time, and how far each counts.
local COUNTERS <const> = 3
local COUNTS <const> = 40

--- The number in the database that several programs count in.
local function counted(db: Sqlite.Handle): integer
  return assert(db:one("SELECT n FROM counted")):integer(1)
end

--- Adds one to that number, `COUNTS` times, and reads it between two changes.
local function counts(): integer
  local db <close> = assert(Sqlite.open("/tmp/counted.db", { writable = true }))
  local before = counted(db)
  for _ = 1, COUNTS do
    assert(db:run("UPDATE counted SET n = n + 1"))
    local now = counted(db)
    assert(now > before, "a program read what was there before its own change")
    before = now
  end
  return 0
end

--- A program keeps its lock of a database that it only reads, and still sees each change: those of others, and those
--- of another handle of its own.
local function reads_and_counts(): integer
  local db <close> = assert(Sqlite.open("/tmp/counted.db", { writable = true }))
  assert(db:exec("CREATE TABLE counted (n INTEGER NOT NULL); INSERT INTO counted VALUES (0)"))
  for _ = 1, 200 do
    assert(counted(db) == 0)
  end
  print("read")
  local running = COUNTERS
  Poll.run(function()
    for _ = 1, COUNTERS do
      Poll.spawn(function()
        assert(child("counts", { timeout_ns = Clock.seconds(60) }).code == 0)
        running = running - 1
      end)
    end
    local before = 0
    while running > 0 do
      local now = counted(db)
      assert(now >= before, "a number that only grows was less")
      before = now
      assert(Clock.sleep(Clock.ms(1)))
    end
  end)
  print("counted " .. tostring(counted(db)))
  do
    local other <close> = assert(Sqlite.open("/tmp/counted.db", { writable = true }))
    assert(other:run("UPDATE counted SET n = 7"))
    print("by another handle " .. tostring(counted(db)))
    assert(db:run("UPDATE counted SET n = 8"))
    print("and back " .. tostring(counted(other)))
  end
  assert(db:run("UPDATE counted SET n = 9"))
  print("alone again " .. tostring(counted(db)))
  -- A change that is taken back leaves a journal to be read first.
  assert(db:exec("BEGIN; UPDATE counted SET n = 10; ROLLBACK"))
  print("taken back " .. tostring(counted(db)))
  return 0
end

--- How many rows a change that stops halfway touches. SQLite holds few pages of them, so it writes some before its end.
local HALF_ROWS <const> = 1000

--- Changes all rows of a database, and waits before the end to be killed.
local function stops_halfway(): integer
  local db <close> = assert(Sqlite.open("/tmp/half.db", { writable = true }))
  assert(db:exec("PRAGMA cache_size = 10; BEGIN; UPDATE half SET n = 1"))
  assert(Fs.write("/tmp/half.ready", ""))
  assert(Clock.sleep(Clock.seconds(60)))
  return 1
end

--- The sum of the rows' numbers, `times` times: 0 where each change that stopped halfway was undone.
local function sums(db: Sqlite.Handle, times: integer): string
  local all: mut {string} = {}
  for i = 1, times do
    local row = db:one("SELECT sum(n) FROM half")
    all[i] = "refused"
    if row ~= nil then all[i] = tostring(row:integer(1)) end
  end
  return table.concat(all, " ")
end

--- A program that keeps its locks between two reads undoes what another left half done, says so where it may not
--- write, keeps no descriptor open by them, and has more databases than there are places for such locks.
local function reads_after_halves(): integer
  local db <close> = assert(Sqlite.open("/tmp/half.db", { writable = true }))
  assert(db:exec("CREATE TABLE half (n INTEGER NOT NULL, x TEXT NOT NULL)"))
  assert(db:run("WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < ?)" ..
      " INSERT INTO half SELECT 0, hex(randomblob(400)) FROM c", { HALF_ROWS }))
  assert(db:exec("PRAGMA cache_size = 10"))
  print("whole " .. sums(db, 3))
  Poll.run(function()
    local writer <close> = assert(Child.start({ Proc.executable()!, "halfway" }, { timeout_ns = Clock.seconds(60) }))
    while not Fs.status("/tmp/half.ready")!.exists do
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(writer:stop())
  end)
  local base, journal = assert(Fs.read("/tmp/half.db")), assert(Fs.read("/tmp/half.db-journal"))
  print("undone " .. sums(db, 3))
  -- The same half, for a program that may not undo it.
  assert(Fs.write("/tmp/half2.db", base))
  assert(Fs.write("/tmp/half2.db-journal", journal))
  do
    local reader <close> = assert(Sqlite.open("/tmp/half2.db"))
    print("only read " .. sums(reader, 3))
  end
  -- Another database gets the name of one that is being read, and has a journal.
  assert(db:exec("BEGIN"))
  print("read " .. sums(db, 1))
  assert(sys.rename("/tmp/half.db", "/tmp/half3.db"))
  assert(Fs.write("/tmp/half.db", base))
  assert(Fs.write("/tmp/half.db-journal", journal))
  do
    local other <close> = assert(Sqlite.open("/tmp/half.db", { writable = true }))
    print("by the same name " .. sums(other, 3))
  end
  assert(db:exec("COMMIT"))
  local first, last = 0, 0
  for i = 1, 50 do
    -- Half of them are closed during a read.
    if i % 2 == 0 then assert(db:exec("BEGIN")) end
    sums(db, 1)
    local fd = assert(sys.open("/tmp/half3.db", sys.O_RDWR))
    assert(sys.close(fd))
    if i % 2 == 0 then assert(db:exec("COMMIT")) end
    if i == 1 then first = fd end
    last = fd
  end
  print("the same descriptor " .. tostring(first == last))
  sums(db, 1)
  local onto, other_file = assert(sys.open("/tmp/half3.db", sys.O_RDWR)), assert(sys.open("/tmp/half.ready", sys.O_RDWR))
  assert(sys.dup2(other_file, onto))
  assert(sys.close(onto))
  assert(sys.close(other_file))
  local many: mut {Sqlite.Handle} = {}
  for i = 1, 20 do
    local one = assert(Sqlite.open("/tmp/many" .. tostring(i), { writable = true }))
    assert(one:exec("CREATE TABLE half (n INTEGER NOT NULL); INSERT INTO half VALUES (" .. tostring(i) .. ")"))
    many[i] = one
  end
  for _ = 1, 3 do
    for i, one in ipairs(many) do
      assert(sums(one, 2) == tostring(i) .. " " .. tostring(i))
    end
  end
  for i, one in ipairs(many) do
    assert(one:run("UPDATE half SET n = n + 1"))
    assert(sums(one, 1) == tostring(i + 1))
    assert(one:close())
  end
  print("many")
  return 0
end

--- Writes to a log and waits to be killed, which leaves the log.
local function logs(): integer
  local db <close> = assert(Sqlite.open("/data/log.db", { writable = true, exclusive = true, wal = true }))
  assert(db:exec("CREATE TABLE half (n INTEGER NOT NULL); INSERT INTO half VALUES (1), (2)"))
  assert(Fs.write("/tmp/log.ready", ""))
  assert(Clock.sleep(Clock.seconds(60)))
  return 1
end

--- A program that has a database alone can keep a write-ahead log. Another one reads nothing of it, at no try, and never
--- without the log.
local function has_a_log(): integer
  Poll.run(function()
    local writer <close> = assert(Child.start({ Proc.executable()!, "logs" }, { timeout_ns = Clock.seconds(60) }))
    while not Fs.status("/tmp/log.ready")!.exists do
      assert(Clock.sleep(Clock.ms(5)))
    end
    local other <close> = assert(Sqlite.open("/data/log.db", { writable = true, busy_timeout_ns = 0 }))
    print("beside it " .. sums(other, 2))
    assert(writer:stop())
  end)
  print("left " .. tostring(#assert(Fs.read("/data/log.db-wal")) > 0))
  do
    local shares <close> = assert(Sqlite.open("/data/log.db", { writable = true }))
    print("shared " .. sums(shares, 3))
  end
  for i = 1, 2 do
    local db <close> = assert(Sqlite.open("/data/log.db", { writable = true, exclusive = true }))
    print("alone " .. sums(db, 2))
    assert(db:run("INSERT INTO half VALUES (?)", { i }))
  end
  print("closed " .. tostring(Fs.status("/data/log.db-wal")!.exists))
  local plain <close> = assert(Sqlite.open("/data/plain.db", { writable = true }))
  local _, why = plain:wal()
  print(tostring(why))
  return 0
end

--- Three children that make pipes at the same time, where each has a worker.
local function pipes(): integer
  local made = 0
  Poll.run(function()
    for _ = 1, 3 do
      Poll.spawn(function()
        if child("pipe", { timeout_ns = Clock.seconds(20) }).ok then made = made + 1 end
      end)
    end
  end)
  print("pipes of " .. tostring(made))
  return 0
end

--- Reads through a proxy of its own until the server ends. A page has no half-close to tell that by.
local function tunnel(): integer
  Poll.run(function()
    local server = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local proxy = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local serves = Poll.spawn(function()
      local conn <close> = assert(server:accept())
      assert(conn:write(("x"):rep(300000)))
    end)
    local leads = Poll.spawn(function()
      local conn <close> = assert(proxy:accept())
      NetProxy.serve(conn, { dial = function(_: string, _: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(server.address, { timeout_ns = timeout_ns })
      end })
    end)
    local dial = NetProxy.through(proxy.address)
    local conn <close> = assert(dial("mack", 80, Clock.seconds(10)))
    conn:set_timeout(Clock.seconds(5))
    local size = 0
    while true do
      local got, why = conn:read(65536)
      if got == nil then
        print("the end did not come: " .. tostring(why))
        break
      elseif got == false then
        break
      end
      size = size + #got
    end
    print("through a proxy " .. tostring(size))
    assert(serves:join() and leads:join())
  end)
  return 0
end

--- The name of the errno a call failed with; "allowed" where it did not.
local function named(errno?: integer): string
  if errno == nil then return "allowed" end
  return sys.errno_name(errno) or tostring(errno)
end

--- What a file system on Linux does with files, held against the host's, on
--- files that no other run has.
local function files(): integer
  local path = "/tmp/one"
  assert(Fs.write(path, "text"))
  local reader = assert(sys.open(path, sys.O_RDONLY, 0))
  local _, _, written = sys.write(reader, "x")
  local _, _, cut = sys.ftruncate(reader, 0)
  assert(sys.close(reader))
  local _, _, synced = sys.fsync(reader)
  print("written " .. named(written) .. ", cut " .. named(cut) .. ", synced " .. named(synced))
  local _, _, long = sys.stat("/tmp/" .. string.rep("n", 256))
  print("a long name " .. named(long))
  assert(sys.utimensat(path, 1000, 7))
  assert(sys.utimensat(path, nil, nil, 2000, 123456789))
  local at = assert(sys.stat(path))
  print("read " .. tostring(at.atime) .. "." .. tostring(at.atime_ns) .. ", written " ..
      tostring(at.mtime) .. "." .. tostring(at.mtime_ns))
  assert(Fs.write("/tmp/two", "other"))
  local _, _, taken = sys.rename_new(path, "/tmp/two")
  local _, _, anew = sys.rename_new(path, "/tmp/three")
  print("moved onto a file " .. named(taken) .. ", anew " .. named(anew))
  local _, _, given = sys.lchown("/tmp/three", 1000, 1000)
  local _, _, kept = sys.lchown("/tmp/three", 0, 0)
  print("given to its owner " .. named(kept) .. ", to another " .. named(given))
  local file = assert(sys.open("/tmp/copied", sys.O_RDWR | sys.O_CREAT, 0x180))
  local other = assert(sys.open("/dev/null", sys.O_RDWR, 0))
  assert(sys.dup2(file, other))
  assert(sys.write(other, "through a copy"))
  assert(sys.close(file))
  assert(sys.close(other))
  print(assert(Fs.read("/tmp/copied")))
  local zero = assert(sys.open("/dev/zero", sys.O_RDONLY, 0))
  print("zeros " .. tostring(assert(sys.read(zero, 4)) == "\0\0\0\0"))
  assert(sys.close(zero))
  -- A directory held open is the same one after it moved, and not what took its name.
  assert(Fs.mkdirs("/tmp/held-dir"))
  local dir = assert(sys.open_dir("/tmp/held-dir"))
  assert(Fs.rename("/tmp/held-dir", "/tmp/moved"))
  assert(Fs.mkdirs("/tmp/held-dir"))
  assert(sys.close(assert(sys.openat(dir, "inside", sys.O_WRONLY | sys.O_CREAT, 0x180))))
  print("made in the directory that moved " .. tostring(assert(Fs.status("/tmp/moved/inside")).exists))
  assert(Fs.remove("/tmp/moved/inside"))
  assert(sys.rmdir("/tmp/moved"))
  assert(Fs.rename("/tmp/held-dir", "/tmp/moved"))
  local _, _, removed = sys.openat(dir, "inside", sys.O_WRONLY | sys.O_CREAT, 0x180)
  assert(sys.close(dir))
  print("in one that is gone " .. named(removed))
  local ran, refused = Child.run({ "/tmp/three" }, { timeout_ns = Clock.seconds(20) })
  print("run without its mode " .. (if ran == nil then named(refused.errno) else "allowed" end))
  return 0
end

--- Says what `/prog` has of this program and of a child that waits, and ends that one.
local function lists_programs(): integer
  Poll.run(function()
    assert(Env.set("XDG_STATE_HOME", "/tmp/state"))
    local _ <close> = assert(Directory.serve("/prog", Programs.open()))
    local argv, env, fds, cwd = Proc.relaunch_command({ "waits", "idle" })
    assert(argv ~= nil, tostring(env))
    local named_env: mut {string: string} = { [Programs.LABEL] = "one" }
    for name, value in pairs(env!) do
      named_env[name] = value
    end
    local idler <close> = assert(Child.start(argv, { env = named_env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }))
    local at = "/prog/" .. tostring(idler.pid)
    print("listed " .. tostring(#assert(Fs.list("/prog"))))
    local own = assert(Json.decode_object(assert(Fs.read("/prog/" .. tostring(sys.getpid()) .. "/status"))))
    local its = assert(Json.decode_object(assert(Fs.read(at .. "/status"))))
    local words = assert(Json.array_of(its["words"]))
    print("child " .. tostring(its["parent"] == own["pid"]) .. " " .. tostring(its["state"]) .. " " .. tostring(its["dir"]) .. " " .. tostring(words[#words]))
    print("ns " .. assert(Fs.read(at .. "/ns")):gsub("%d%d%d%d+", "PORT"):gsub("\n", ""))
    assert(Fs.write(at .. "/resume", '{"dir":"/data","argv":["cosmic","idle"]}'))
    print("begins again by " .. assert(Fs.read("/prog/resume/one")):gsub("\n", ""))
    assert(Fs.write(at .. "/ctl", "signal 15"))
    print("ended by " .. tostring(assert(idler:wait()).signal))
    local _, gone = Fs.read(at .. "/status")
    print("then " .. named(gone!.errno))
  end)
  return 0
end

--- A listener at a path, which its file leads to until it closes, and which a file that was left behind does not hold up.
local function socket_file()
  local at = Net.unix("/tmp/s.sock")
  local first = assert(Net.listen(at, { backlog = 1 }))
  local bytes = assert(Fs.read("/tmp/s.sock"))
  local near = assert(Net.connect(at))
  assert(near:write("by its name"))
  -- It lives, with no room for another connection.
  local _, taken = Net.listen(at, { stale = "replace" })
  local far = assert(first:accept())
  print("socket file " .. tostring(far:read(100)!) .. ", taken " .. named(taken!.errno))
  assert(near:close())
  assert(far:close())
  assert(first:close())
  local _, gone = Net.connect(at)
  assert(Fs.write("/tmp/s.sock", bytes))
  local _, left = Net.connect(at)
  local _, stale = Net.listen(at)
  local second = assert(Net.listen(at, { stale = "replace" }))
  local replaced = Net.connect(at) ~= nil
  assert(second:close())
  assert(Fs.write("/tmp/s.sock", "a file"))
  local _, other = Net.listen(at, { stale = "replace" })
  print("closed " .. named(gone!.errno) .. ", left " .. named(left!.errno) .. " " .. named(stale!.errno) .. ", replaced " ..
      tostring(replaced) .. ", a file " .. named(other!.errno))
  assert(Fs.remove("/tmp/s.sock"))
end

--- A web server, asked by a child, by this program and by the page itself.
local function serve(): integer
  local big = string.rep("z", 3000000)
  local trouble: string? = nil
  local answered = false
  local held = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local _, taken = Net.listen(held.address)
  local _, far = Net.listen(Net.tcp("192.0.2.1", 80))
  print("taken " .. named(taken!.errno) .. ", elsewhere " .. named(far!.errno))
  socket_file()
  local _, late = held:accept(Clock.ms(10))
  print("nobody came " .. late!.kind)
  assert(held:close())
  local _, gone = Net.connect(held.address, { timeout_ns = Clock.ms(200) })
  print("closed " .. tostring(gone ~= nil))
  assert(Server.serve({
    listeners = { Net.tcp("127.0.0.1", 49152) },
    -- So each connection comes while the one before it is kept, idle.
    limits = { connections = 1 },
    handle = function(req: Server.Request): Server.Reply
      if req.path == "/page" then answered = true end
      if req.path == "/big" then return { status = 200, body = big } end
      return { status = 200, body = req.method .. " " .. req.path .. " from " .. tostring(req.peer!.host) }
    end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local ran = child("get", { timeout_ns = Clock.seconds(20) })
        if ran.code ~= 0 then trouble = "with a child that failed" end
        print("big " .. tostring(#assert(Http.get("http://127.0.0.1:49152/big", { timeout_ns = Clock.seconds(20) })).body))
        print("the page is next")
        -- The page asks when it has read that line, which takes long where the machine is busy.
        for _ = 1, 2000 do
          if answered then break end
          assert(Clock.sleep(Clock.ms(10)))
        end
        server:stop()
      end)
    end,
  }))
  print("stopped " .. tostring(trouble))
  return 0
end

--- Goes on in a second page from where the first one saved it, with all that it holds: a child at two pipes, one that computes, a connection
--- within the page and one that leads out of it, a file with no name, a lock and a change of a database that is not committed. One child sleeps, one
--- holds the signals, and one writes more than its pipe takes.
local function saved(): integer
  local function start(word: string): Child.Handle
    local argv, env, fds, cwd = Proc.relaunch_command({ word })
    if argv == nil then error(tostring(env)) end
    return assert(Child.start(argv, { stdin = "stream", stdout = "stream", env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }))
  end
  local echoes <close> = start("echoes")
  local busy <close> = start("computes")
  local said = Stream.lines(assert(echoes.stdout_stream))
  local far = assert(Net.dial("echo.example", 7))
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local near = assert(Net.connect(listener.address))
  local other = assert(listener:accept())
  local by_name <close> = assert(Net.listen(Net.unix("/tmp/kept.sock")))
  assert(near:write("sent before"))
  local file = assert(sys.open("/tmp/nameless", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.unlink("/tmp/nameless"))
  assert(sys.write(file, "no name"))
  assert(Fs.write("/tmp/named", "a name"))
  assert(sys.symlink("named", "/tmp/leads"))
  local watch <close> = assert(Watch.open({ "/tmp/named", "/data" }))
  local lock = assert(sys.open("/data/lock", sys.O_RDWR | sys.O_CREAT, 0x180))
  assert(sys.flock(lock, "exclusive", 0))
  local db <close> = assert(Sqlite.open("/data/saved.db", { writable = true }))
  assert(db:exec("CREATE TABLE t (n INTEGER); INSERT INTO t VALUES (1); BEGIN; INSERT INTO t VALUES (2)"))
  -- A lock that this program only keeps between two reads holds up no writer of the second page.
  local kept_db <close> = assert(Sqlite.open("/data/kept.db", { writable = true }))
  assert(kept_db:exec("CREATE TABLE counted (n INTEGER NOT NULL); INSERT INTO counted VALUES (1)"))
  assert(counted(kept_db) == 1 and counted(kept_db) == 1)
  local fills <close> = start("fills")
  local filled = Stream.lines(assert(fills.stdout_stream))
  assert(filled:next()! == "fills")
  local guards <close> = start("guards")
  local guarded = Stream.lines(assert(guards.stdout_stream))
  assert(guarded:next()! == "holds")
  local naps <close> = start("naps")
  local napped = Stream.lines(assert(naps.stdout_stream))
  assert(napped:next()! == "naps")
  local kept, began = assert(Fs.stat("/data/lock")).ino, Clock.monotonic_ns()
  assert(Stream.lines(assert(busy.stdout_stream)):next()! == "computes")
  print("saves")
  -- The second page types this.
  local typed, _ = Fs.stdin:read(100)
  print("typed " .. tostring(typed) .. ", the clock went on " .. tostring(Clock.monotonic_ns() >= began))
  print(tostring(napped:next()!))
  local size = 0
  for line in filled:each() do
    size = size + #line
  end
  print("filled " .. tostring(size) .. " " .. tostring(Child.shell_status(assert(fills:wait()))))
  assert(assert(guards.stdin_stream):write("a line\n"))
  assert(guarded:next()! == "lets go")
  assert(sys.kill(guards.pid, sys.SIGTERM))
  print("guards " .. tostring(Child.shell_status(assert(guards:wait()))))
  assert(assert(echoes.stdin_stream):write("a line\n"))
  print(tostring(said:next()!))
  print("computed " .. tostring(Child.shell_status(assert(busy:wait()))))
  print("within " .. tostring(other:read(100)!) .. " " .. tostring(near:close()!))
  print("by name " .. tostring(Net.connect(by_name.address) ~= nil and by_name:accept() ~= nil))
  local got, lost = far:read(100)
  print("out " .. tostring(got) .. " " .. named(lost!.errno))
  assert(sys.lseek(file, 0, sys.SEEK_SET))
  print(assert(sys.read(file, 100)) .. ", " .. assert(Fs.read("/tmp/leads")) .. ", the same file " .. tostring(assert(Fs.stat("/data/lock")).ino == kept))
  local _, _ = watch:wait(0)
  assert(Fs.write("/tmp/named", "another"))
  print("changed " .. table.concat(assert(watch:wait()), " "))
  local _ = child("lock of data", { timeout_ns = Clock.seconds(20) })
  local _ = child("write of data", { timeout_ns = Clock.seconds(20) })
  print("then " .. tostring(counted(kept_db)))
  assert(db:exec("COMMIT"))
  print("rows " .. tostring(assert(db:one("SELECT count(*) FROM t")):integer(1)))
  assert(echoes.stdin_stream):close()!
  print("ended " .. tostring(Child.shell_status(assert(echoes:wait()))))
  return 0
end

--- What a child held to a policy tries: each line says how one call ended.
local function tries(): integer
  local function said(what: string, errno?: integer) print("  " .. what .. " " .. named(errno)) end
  local function opens(path: string, flags: integer): integer?
    local fd, _, errno = sys.open(path, flags, 0x1a4)
    if fd ~= nil then assert(sys.close(fd)) end
    return errno
  end
  said("read", opens("in/file", sys.O_RDONLY))
  said("write", opens("in/file", sys.O_WRONLY))
  said("make", opens("in/new", sys.O_WRONLY | sys.O_CREAT))
  said("read what is not granted", opens("/tmp/held-out/secret", sys.O_RDONLY))
  said("read it by a link", opens("out/link", sys.O_RDONLY))
  said("its own file", opens(assert(Proc.executable()), sys.O_RDONLY))
  said("make in out", opens("out/new", sys.O_RDWR | sys.O_CREAT))
  said("write under the cap", opens("out/kept/file", sys.O_WRONLY))
  local _, _, moved = sys.rename("out/kept", "out/away")
  said("move the cap", moved)
  local _, _, gained = sys.rename("out/new", "in/new")
  said("move out of out", gained)
  local _, _, gone = sys.unlink("in/file")
  said("remove", gone)
  local _, listed = Fs.list("/tmp/held-out")
  said("list what is not granted", listed!.errno)
  local _, _, mode = sys.chmod("out/new", 0x180)
  said("change a mode", mode)
  local _, _, signal = sys.kill(sys.getppid(), 0)
  said("signal its parent", signal)
  assert(Fs.write(assert(sys.getenv("TMPDIR")) .. "/mine", "x"))
  print("  variables " .. tostring(sys.getenv("GIVEN")) .. " " .. tostring(sys.getenv("HIDDEN")))
  for _, to in ipairs({ "echo.example:7", "echo.example:8", "ECHO.example:7", "127.0.0.1:49152" }) do
    local host, port = to:match("^(.*):(%d+)$")
    local conn, why = Net.dial(host!, math.tointeger(tonumber(port))!, { timeout_ns = Clock.seconds(5) })
    said("connect " .. to, if conn == nil then why.errno else nil end)
    if conn ~= nil then assert(conn:close()) end
  end
  local _, listening = Net.listen(Net.tcp("127.0.0.1", 0))
  said("listen", listening!.errno)
  local ran, unrun = Child.run({ assert(Proc.executable()), "idle" }, { timeout_ns = Clock.seconds(5) })
  said("start a child", if ran == nil then unrun.errno else nil end)
  return 0
end

--- Starts children under policies, and asks for what a page cannot hold.
local function policies(): integer
  assert(Fs.mkdirs("/tmp/held-in/in"))
  assert(Fs.mkdirs("/tmp/held-in/out/kept"))
  assert(Fs.mkdirs("/tmp/held-out"))
  assert(Fs.write("/tmp/held-in/in/file", "x"))
  assert(Fs.write("/tmp/held-in/out/kept/file", "x"))
  assert(Fs.write("/tmp/held-out/secret", "x"))
  assert(sys.symlink("/tmp/held-out/secret", "/tmp/held-in/out/link"))
  assert(sys.setenv("GIVEN", "given"))
  assert(sys.setenv("HIDDEN", "hidden"))
  local program = assert(Proc.executable())
  local grants: {Sandbox.Grant} = {
    { path = "in", letters = "r" }, { path = "out", letters = "rwc" }, { at_most = "out/kept", letters = "r" },
    { connect = "echo.example:7" }, { env = "GIVEN" },
  }
  local function start(policy: Sandbox.Policy, word: string): string
    local ran, why = Child.run({ program, word }, { policy = policy, cwd = "/tmp/held-in", timeout_ns = Clock.seconds(20) })
    return if ran == nil then why.message else "exit " .. tostring(ran.code) end
  end
  print("held " .. start({ grants = grants, setup = { tmp = true } }, "tries"))
  local more: mut {Sandbox.Grant} = { { calls = "fork" }, { calls = "fattr" }, { path = program, letters = "rx" } }
  for _, grant in ipairs(grants) do
    more[#more + 1] = grant
  end
  print("held with more " .. start({ grants = more, setup = { tmp = true } }, "nested"))
  local refused: {Sandbox.Policy} = {
    { isolate = { "file" } }, { limits = { open_files = 10 } }, { grants = { { calls = "jit" } } },
    { grants = { { credential = "GIVEN", host = "echo.example" } } }, { grants = { { path = "nothing", letters = "r" } } },
    { grants = { { path = "/tmp/held-in/out/link", letters = "r" }, { path = "out", letters = "rwc" } } },
    { grants = { { path = program, letters = "rw" } } },
    { grants = { { path = "/bin", letters = "rx" }, { at_most = program, letters = "r" } } },
  }
  for _, policy in ipairs(refused) do
    print(start(policy, "tries"))
  end
  local _, itself = Sandbox.restrict({ grants = grants })
  print(tostring(itself))
  return 0
end

--- What a child that may start others does: one of its own policy, which has what both give.
local function nested(): integer
  local _, _, mode = sys.chmod("out", 0x1ed)
  print("  change a mode " .. named(mode))
  local ran = assert(Child.run({ assert(Proc.executable()), "tries" }, { cwd = "/tmp/held-in", timeout_ns = Clock.seconds(20),
    policy = { grants = { { path = "/", letters = "rwc" }, { path = assert(Proc.executable()), letters = "rx" }, { connect = "echo.example:*" }, { calls = "fork" }, { calls = "fattr" }, { env = "GIVEN" } }, setup = { tmp = true } } }))
  return ran.code or 1
end

--- Reads and writes the sockets that the page answers as files, in a coroutine and beneath a call of C, where a wait for a descriptor
--- raises.
local function offered(): integer
  local walk = coroutine.wrap(function()
    print("offered " .. assert(Fs.read("/offered/word")))
    local file <close> = assert(Fs.open_write("/offered/word"))
    file:write("twice")!
    print("written " .. assert(Fs.read("/offered/word")))
    local _, refused = file:write("no")
    print("refused " .. tostring(refused!.errno == sys.EINVAL))
    local _, gone = Fs.read("/offered/gone")
    print("gone " .. tostring(gone!.errno == sys.EACCES))
  end)
  walk()
  print((string.gsub("beneath C: @", "@", function(): string
    return assert(Fs.read("/offered/word"))
  end)))
  -- A task waits for bytes that are long in coming while another runs.
  Poll.run(function()
    local come = false
    Poll.spawn(function()
      local fd = assert(sys.open("/offered/news", sys.O_RDONLY | sys.O_NONBLOCK, 0))
      local none, _, errno = sys.read(fd, 100)
      print("nothing yet " .. tostring(none == nil and errno == sys.EAGAIN))
      assert(Poll.readable(fd, Clock.seconds(5)))
      come = true
      print("news " .. assert(sys.read(fd, 100)))
      local _, _ = sys.close(fd)
    end)
    Poll.spawn(function()
      local turns = 0
      while not come do
        turns = turns + 1
        assert(Clock.sleep(Clock.ms(1)))
      end
      print("others ran " .. tostring(turns > 3))
    end)
  end)
  -- A signal that a guard holds ends a read that the page does not answer.
  local guard <close> = assert(Signal.guard())
  local never, _ = Fs.read("/offered/never")
  print("cut short " .. tostring(never == nil) .. " by " .. tostring(guard:release()!) .. ", then " .. assert(Fs.read("/offered/word")))
  return 0
end

--- What the Unix socket at `path` says once it has got a word, or why there is none.
local function asks(path: string): string
  local conn, why = Net.connect(Net.unix(path))
  if conn == nil then return named(why.errno) end
  local _, _ = conn:write("word")
  local all = ""
  while true do
    local got, broken = conn:read()
    if got == nil then
      all = all .. (if all == "" then "" else ", then " end) .. named(broken.errno)
      break
    end
    if got == false then break end
    all = all .. got
  end
  assert(conn:close())
  return all
end

--- A link leads to a Unix socket that only the host knows.
local function linked(): integer
  assert(Fs.mkdirs("/run"))
  assert(Fs.symlink("/run/far/my build.sock", "/run/build.sock"))
  local _ <close> = assert(Net.connect(Net.unix("/run/build.sock")))
  print("a link leads there, none " .. asks("/run/none.sock") .. ", in no folder " .. asks("/run/no/none.sock"))
  return 0
end

--- The Unix sockets that the page offers, a link to one, and a service.
local function sockets(): integer
  assert(Fs.symlink("/run/echo.sock", "/run/build.sock"))
  print("a file of the kind " .. assert(Fs.stat("/run/echo.sock")).kind .. ", " .. assert(Fs.stat("/run/build.sock")).kind)
  print("echo " .. asks("/run/echo.sock"))
  print("a link " .. asks("/run/build.sock") .. ", " .. asks("/run/../run/build.sock"))
  print("read as a file " .. assert(Fs.read("/run/build.sock")))
  print("none there " .. asks("/run/none.sock"))
  assert(sys.chdir("/run"))
  print("beneath " .. asks("echo.sock"))
  local file <close> = assert(Fs.open_write("/run/echo.sock"))
  print("written as a file " .. tostring(file:write("more")!))
  print("broken off " .. asks("/run/broken.sock"))
  -- Nothing answers there, so only that the bytes are gone ends the write.
  local silent <close> = assert(Fs.open_write("/dev/machine/host/silent"))
  print("sent " .. tostring(silent:write("word")!))
  return 0
end

--- What a watch tells of files, in the page's own directory and in a volume: of the changes of this program and of a child.
local function watches(): integer
  local volume <close> = assert(Volume.open("/tmp/watched.db"))
  assert(volume:mount("/tmp/volume"))
  Poll.run(function()
    for _, at in ipairs({ "/tmp/watched", "/tmp/volume" }) do
      assert(Fs.mkdirs(at .. "/dir"))
      assert(Fs.write(at .. "/file", "one"))
      local watch <close> = assert(Watch.open({ at .. "/file", at .. "/dir", at .. "/none" }))
      local function told(after: string)
        local names: mut {string} = {}
        local changed = watch:wait(Clock.seconds(20))
        while changed ~= nil do
          for _, name in ipairs(changed) do
            if not table.concat(names, " "):find(name, 1, true) then
              names[#names + 1] = name:sub(#at + 2)
            end
          end
          changed = watch:wait(Clock.ms(50))
        end
        table.sort(names)
        print(after .. ": " .. table.concat(names, " "))
      end
      assert(Fs.append(at .. "/file", "two"))
      told("an append")
      assert(Fs.write(at .. "/file", "three"))
      told("another file in its place")
      local _ = child(at .. "/file", { timeout_ns = Clock.seconds(20) })
      told("a child's")
      local _ = child(at .. "/dir/new", { timeout_ns = Clock.seconds(20) })
      told("a child's in the directory")
      assert(Fs.append(at .. "/dir/new", "more"))
      told("an append there")
      assert(Fs.write(at .. "/none", "some"))
      told("a new file")
      assert(sys.chmod(at .. "/file", 0x180))
      told("a mode")
      assert(Fs.rename(at .. "/dir", at .. "/moved"))
      told("a move")
      assert(Fs.write(at .. "/beside", "x"))
      local _, quiet = watch:wait(Clock.ms(50))
      print("beside them " .. tostring(quiet))
    end
  end)
  return 0
end

--- What a watch tells of a change that no program of this host makes.
local function watches_others(): integer
  Poll.run(function()
    local watch <close> = assert(Watch.open({ "/shared/shared.db" }))
    print("another writes")
    print("told of " .. assert(watch:wait(Clock.seconds(20)))[1]!)
  end)
  return 0
end

--- Files of a program that a WebSocket of the browser leads to. The page's test joins it to the port that the files are
--- served at.
local function mounts_a_websocket(): integer
  Poll.run(function()
    local body = "hello"
    local served <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 564), function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "body" } end } end
      if path ~= "body" then return nil end
      return {
        read = function(): string return body end,
        write = function(data: string): true
          body = data
          return true
        end,
      }
    end))
    local mount <close> = assert(Directory.mount("/far", "wss://far.example/files"))
    assert(Fs.write("/far/body", ("x"):rep(300000)))
    print("mounted " .. table.concat(assert(Fs.list("/far")), " ") .. " " .. tostring(#assert(Fs.read("/far/body"))))
    mount:close()
    served:close()
  end)
  return 0
end

--- The services that the page gives by core/wasm/services.mjs. Each connection to one leads to the port that the files are
--- served at.
local function uses_services(): integer
  Poll.run(function()
    local served <close> = assert(Directory.listen(Net.tcp("127.0.0.1", 564), function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "body" } end } end
      return if path == "body" then { read = function(): string return ("x"):rep(300000) end } else nil end
    end))
    local mount <close> = assert(Directory.mount_services("/n", Service.MACHINE .. "/host"))
    print("services " .. table.concat(assert(Fs.list("/n")), ", "))
    print("read " .. table.concat(assert(Fs.list("/n/my notes")), " ") .. " " .. tostring(#assert(Fs.read("/n/my notes/body"))))
    mount:close()
    served:close()
  end)
  return 0
end

--- What a child does with the files that its parent serves.
local function uses_directory(): integer
  local body = assert(Fs.read("/windows/body"))
  print("has " .. table.concat(assert(Fs.list("/windows")), " ") .. ", " .. body)
  -- The second one starts there.
  if body ~= "first" then
    assert(sys.getcwd()! == "/windows")
    assert(assert(Fs.read("body")) == body)
  end
  assert(Fs.write("/windows/body", "by a child"))
  assert(Fs.append("/windows/body", ", twice"))
  local _, why = Fs.write("/windows/ctl", "bad")
  print(tostring(why))
  local file <close> = assert(Fs.open_read("/windows/event"))
  local said = Stream.lines(Stream.from_fd(file.fd))
  print("follows")
  print("told " .. tostring(said:next()!))
  return 0
end

--- Serves a directory to a child, and to one that a signal ends as it waits for an event.
local function serves_directory(): integer
  Poll.run(function()
    local body, readers, waits = "first", 0, 0
    local asked = Poll.notifier()
    local _ <close> = assert(Directory.serve("/windows", function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "body", "ctl", "event" } end }
      elseif path == "body" then
        return {
          read = function(): string return body end,
          write = function(data: string): true
            body = data
            return true
          end,
          append = function(data: string): true
            body = body .. data
            return true
          end,
        }
      elseif path == "ctl" then
        return { write = function(_: string): nil, Failure
          return nil, Failure.new("no such command")
        end }
      elseif path == "event" then
        return {
          open = function(_: Directory.How): Directory.Open
            readers = readers + 1
            return {
              read = function(_: integer, _: integer): (string) | (nil, Failure)
                waits = waits + 1
                local came, why = asked:wait()
                waits = waits - 1
                if came == nil then return nil, why end
                return "an event\n"
              end,
              close = function(_: boolean): true
                readers = readers - 1
                return true
              end,
            }
          end,
        }
      end
      return nil
    end))
    local argv, env, fds, cwd = Proc.relaunch_command({ "directory" })
    if argv == nil then error(tostring(env)) end
    local options: Child.Options = { stdout = "stream", env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }
    for _, ends in ipairs({ "event", "signal" }) do
      -- The second one starts in the served directory.
      local within: Child.Options = { ...options, cwd = if ends == "signal" then "/windows" else cwd end }
      local started <close> = assert(Child.start(argv, within))
      local said = Stream.lines(assert(started.stdout_stream))
      while true do
        local line = said:next()!
        print(tostring(line))
        if line == "follows" then break end
      end
      while waits == 0 do assert(Clock.sleep(Clock.ms(1))) end
      if ends == "event" then
        asked:notify_all()
        print(tostring(said:next()!))
      else
        assert(started:stop(sys.SIGINT))
      end
      print(ends .. " " .. tostring(Child.shell_status(assert(started:wait()))))
      while readers > 0 do assert(Clock.sleep(Clock.ms(1))) end
    end
    print("holds " .. body .. ", and itself reads " .. assert(Fs.read("/windows/body")))
  end)
  return 0
end

--- What begins a path that no bind of this program changes, as its own functions find the files of the system.
local SYSTEM <const> = "/.cosmic-names/0"

--- Says what a program under a new root has: its mounts, and nothing that it knows the system's path or port of. `port` is that of a
--- service that is in no mount, and `deeper` how many programs are started from here, one by the other.
local function roams(port: string, deeper: integer): integer
  local function said(what: string, errno?: integer) print("  " .. what .. " " .. named(errno)) end
  local function reads(what: string, path: string)
    local text, why = Fs.read(path)
    print("  " .. what .. " " .. (if text == nil then named(why.errno) else text end))
  end
  print("  has " .. table.concat(assert(Fs.list("/")), " "))
  reads("a part", "/notes/inside")
  reads("a service", "/other/body")
  reads("a file by its system's path", SYSTEM .. "/tmp/secret")
  reads("a socket's file", SYSTEM .. "/srv/third.sock")
  reads("a file beneath a mount", SYSTEM .. "/tmp/box/covered/key")
  local _, _, made = sys.open(SYSTEM .. "/tmp/planted", sys.O_WRONLY | sys.O_CREAT, 0x180)
  said("a new file there", made)
  if deeper > 0 then
    assert(Fs.append("/disk/word", "!"))
    assert(Fs.write("/box/made", "in the box"))
  end
  print("  a disk " .. assert(Fs.read("/disk/word")) .. ", " .. assert(Fs.read("/box/made")))
  for _, to in ipairs({ "echo.example:7", "127.0.0.1:564" }) do
    local host, number = to:match("^(.*):(%d+)$")
    local conn, why = Net.dial(host!, math.tointeger(tonumber(number))!, { timeout_ns = Clock.seconds(5) })
    said("connect " .. to, if conn == nil then why.errno else nil end)
  end
  local _, third = Net.connect(Net.unix(SYSTEM .. "/srv/third.sock"))
  said("connect to a service", third!.errno)
  assert(Fs.write("/box/s.sock", "listens at port " .. port .. "\n"))
  local _, planted = Net.connect(Net.unix("/box/s.sock"))
  said("by a file of its own", planted!.errno)
  -- It knows the socket of a service, of which it has a part.
  local whole = assert(Directory.mount("/whole", Net.unix(SYSTEM .. "/srv/notes.sock")))
  local all, none = Fs.list("/whole")
  print("  all of a service " .. (if all == nil then named(none.errno) else table.concat(all, " ") end))
  reads("beside the part", "/whole/body")
  whole:close()
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local near <close> = assert(Net.connect(listener.address))
  assert(near:write("its own listener"))
  print("  " .. tostring(assert(listener:accept()):read(100)!))
  if deeper > 0 then
    local argv, env, fds, cwd = Proc.relaunch_command({ "roams", port, tostring(deeper - 1) })
    assert(argv ~= nil, tostring(env))
    print("  a child of it")
    assert(assert(Child.run(argv, { env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) })).code == 0)
  end
  return 0
end

--- Puts links to what it was not given in the place of what it was, for the next program.
local function plants(): integer
  local function said(what: string, done: boolean, errno?: integer)
    print("  " .. what .. " " .. (if done then "done" else named(errno) end))
  end
  local _, _, covered = sys.rename(SYSTEM .. "/tmp/box/covered", SYSTEM .. "/tmp/box/open")
  said("move what is covered", covered == nil, covered)
  local moved, _, errno = sys.rename(SYSTEM .. "/tmp/box/sub", SYSTEM .. "/tmp/box/was")
  said("move a directory with a mount", moved == true, errno)
  local _, _ = sys.remove_tree(SYSTEM .. "/tmp/box/sub")
  local led, _, led_errno = sys.symlink("/tmp/private", SYSTEM .. "/tmp/box/sub")
  said("a link there", led == true, led_errno)
  return 0
end

--- Puts a link to another volume in the place of the one that it has.
local function plants_a_disk(): integer
  assert(sys.unlink(SYSTEM .. "/data/spare.db"))
  assert(sys.symlink("/data/rooted.db", SYSTEM .. "/data/spare.db"))
  return 0
end

--- What the next program has of that.
local function finds(): integer
  for _, path in ipairs({ "/sub/key", "/tmp/private/key", SYSTEM .. "/tmp/private/key", SYSTEM .. "/data/rooted.db", SYSTEM .. "/tmp/bound/covered/key" }) do
    local _, why = Fs.read(path)
    print("  " .. path .. " " .. named(if why ~= nil then why.errno else nil end))
  end
  return 0
end

--- What a program held to the mounts of a new root still has, and has not, once a second page goes on with it.
local function goes_on_held(): integer
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  print("naps")
  assert(Clock.sleep(Clock.ms(300)))
  local near <close> = assert(Net.connect(listener.address))
  assert(near:write("its own listener"))
  print(tostring(assert(listener:accept()):read(100)!))
  local _, why = Net.dial("echo.example", 7, { timeout_ns = Clock.seconds(5) })
  print("connect " .. named(why!.errno))
  return 0
end

--- Starts programs under a new root, and becomes one.
local function roots(becomes: boolean): integer
  Poll.run(function()
    local function serves(name: string): Directory.Served
      return assert(Directory.listen(Net.unix("/srv/" .. name .. ".sock"), function(path: string): Directory.File?
        if path == "" then
          return { names = function(): {string} return { "body", "drawer" } end }
        end
        if path == "drawer" then return { names = function(): {string} return { "inside" } end } end
        if path == "body" or path == "drawer/inside" then
          return { read = function(): string return path .. " of " .. name end }
        end
        return nil
      end))
    end
    local volume: Volume.Open? = nil
    local servers: mut {Directory.Served} = {}
    if not becomes then
      assert(Fs.mkdirs("/srv"))
      assert(sys.symlink("/srv", "/linked"))
      assert(Fs.mkdirs("/tmp/box/covered"))
      assert(Fs.write("/tmp/box/covered/key", "a key"))
      assert(Fs.mkdirs("/tmp/empty"))
      assert(Fs.write("/tmp/secret", "a secret"))
      for i, name in ipairs({ "notes", "other", "third" }) do
        servers[i] = serves(name)
      end
      servers[#servers + 1] = assert(Directory.listen(Net.tcp("127.0.0.1", 564), function(_: string): Directory.File?
        return nil
      end))
      local opened = assert(Volume.open("/data/rooted.db"))
      assert(opened:mount("/disk"))
      assert(Fs.write("/disk/word", "a word"))
      volume = opened
    end
    local port = assert(Fs.read("/srv/third.sock")):match("%d+")!
    local argv, env, fds, cwd = Proc.relaunch_command({ "roams", port, "1" })
    assert(argv ~= nil, tostring(env))
    if not becomes then
      local own, its, more, here = Proc.relaunch_command({ "roots" })
      assert(own ~= nil, tostring(its))
      print("becomes")
      assert(assert(Child.run(own, { env = its, fds = more, cwd = here, timeout_ns = Clock.seconds(20) })).code == 0)
    end
    local _ = assert(Directory.mount("/all", Net.unix("/linked/notes.sock")))
    local _ = assert(Directory.mount_services("/n", "/none/..//linked/"))
    assert(Directory.bind("/all/drawer", "/ns/notes"))
    assert(Directory.bind("/n/other", "/ns/other"))
    assert(Directory.bind("/disk", "/ns/disk"))
    assert(Directory.bind("/tmp/box", "/ns/box"))
    assert(Directory.bind("/tmp/empty", "/ns/box/covered"))
    assert(Directory.bind("/ns", "/"))
    if becomes then
      -- One that fails holds nobody.
      assert(Proc.exec({ "/box/none" }).errno == sys.ENOENT)
      error(tostring(Proc.exec(argv, { env = env! })))
    end
    local options: Child.Options = { env = env, fds = fds, cwd = cwd, timeout_ns = Clock.seconds(20) }
    print("starts")
    assert(assert(Child.run(argv, options)).code == 0)
    assert(Directory.unmount("/notes"))
    print("without notes")
    assert(assert(Child.run(argv, options)).code == 0)
    for _, server in ipairs(servers) do
      server:close()
    end
    if volume ~= nil then assert(volume:close()) end
  end)
  return 0
end

--- Starts one program after another under a new root. The first tries to widen what the second has.
local function roots_twice(): integer
  assert(Fs.mkdirs("/tmp/box/sub"))
  assert(Fs.mkdirs("/tmp/box/covered"))
  assert(Fs.mkdirs("/tmp/empty"))
  assert(Fs.mkdirs("/tmp/private"))
  assert(Fs.write("/tmp/private/key", "a key"))
  local _ <close> = assert(Volume.open("/data/rooted.db"))
  local spare <close> = assert(Volume.open("/data/spare.db"))
  assert(spare:mount("/disk"))
  assert(Fs.mkdirs("/tmp/bound/covered"))
  assert(Fs.write("/tmp/bound/covered/key", "a key"))
  assert(Directory.bind("/tmp/bound", "/ns/bound"))
  assert(Directory.bind("/tmp/box", "/ns/box"))
  assert(Directory.bind("/tmp/box/sub", "/ns/sub"))
  assert(Directory.bind("/tmp/empty", "/ns/box/covered"))
  assert(Directory.bind("/disk", "/ns/disk"))
  assert(Directory.bind("/ns", "/"))
  -- A cover by the plain name of what was bound by a link.
  assert(Fs.mkdirs("/box/real"))
  assert(sys.symlink("real", "/box/link"))
  assert(Directory.bind("/bound", "/box/link/sub"))
  assert(Directory.bind("/disk", "/box/real/sub/covered"))
  assert(Directory.unmount("/bound"))
  for _, word in ipairs({ "plants", "finds", "finds in the old names", "plants a disk", "finds" }) do
    local argv, env, fds, cwd = Proc.relaunch_command({ word })
    assert(argv ~= nil, tostring(env))
    print(word)
    -- The names from before the new root are no way out of it.
    local at = if word == "finds in the old names" then SYSTEM .. "/tmp/empty" else cwd end
    print("  exit " .. tostring(assert(Child.run(argv, { env = env, fds = fds, cwd = at, timeout_ns = Clock.seconds(20) })).code))
  end
  return 0
end

--- Says how a socket is found by a path from the current directory, and by another name of its directory, without a new root.
local function names_sockets(): integer
  assert(Fs.mkdirs("/tmp/box"))
  assert(Directory.bind("/tmp/box", "/bound"))
  assert(sys.chdir("/tmp/box"))
  local listener <close> = assert(Net.listen(Net.unix("s.sock")))
  for _, path in ipairs({ "s.sock", "/tmp/box/s.sock", "/bound/s.sock" }) do
    local conn, why = Net.connect(Net.unix(path))
    print(path .. " " .. named(if conn == nil then why.errno else nil end))
  end
  listener:close()!
  return 0
end

--- Work that needs no host but the clock and the program's own input.
local function works()
  -- More turns of each loop than the interpreter takes before it renews its own on wasm.
  local turns = 0
  for i = 1, 3000000 do
    turns = turns + (if i % 3 == 0 then 1 else 0 end)
  end
  local n = 0
  while n < 200000 do n = n + 1 end
  repeat n = n + 1 until n == 400000
  for _ in string.gmatch(string.rep("a", 200000), "a") do
    n = n + 1
  end
  print("turns " .. tostring(turns) .. " " .. tostring(n))
  Poll.run(function()
    for i = 1, 2 do
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(60 - 25 * i)))
        print("task " .. tostring(i))
      end)
    end
  end)
  local typed, _ = Fs.stdin:read(100)
  print("typed " .. tostring(typed))
end

--- What only a page reaches, by the ways that its host is given.
local function reaches()
  local stream = assert(sys.open("/dev/url/echo:", sys.O_RDWR | sys.O_NONBLOCK, 0))
  assert(sys.write(stream, "hello"))
  assert(Poll.readable(stream, Clock.seconds(5)))
  print("echo " .. assert(sys.read(stream, 100)))
  local conn <close> = assert(Net.connect(Net.tcp("192.0.2.1", 7)))
  assert(conn:write("by address"))
  local back, _ = conn:read(100)
  print("tcp " .. tostring(back))
  print("https " .. assert(Http.request("POST", "https://far.example/x", { body = ("x"):rep(300000) .. "sent", classical = true, timeout_ns = Clock.seconds(5) })).body)
  local _, refused = Net.dial("nowhere.example", 7)
  print("refused " .. tostring(refused) .. " " .. tostring(refused!.errno == sys.ECONNREFUSED))
  local _, late = Net.dial("silent.example", 7, { timeout_ns = Clock.ms(20) })
  print("silent " .. late!.kind)
  Poll.run(function()
    local _, unopened = Control.connect({ url = "https://silent.example", machine = TailKey.generate(),
      control_key = TailKey.generate().public, timeout_ns = Clock.ms(20) })
    print(tostring(unopened))
  end)
  local _, private = Net.dial("far.example", 7, { public_only = true })
  print("public_only " .. tostring(private))
  -- What the browser does not do of TLS is this program's, never left out.
  local client = assert(Tls.client())
  local _, bare = Net.connect(Net.tcp("192.0.2.2", 443), { tls = client, server_name = "far.example", timeout_ns = Clock.seconds(5) })
  print("tls " .. tostring(bare))
  local _, unpinned = Http.get("https://far.example/", { pin = "sha256//" .. ("A"):rep(43) .. "=", timeout_ns = Clock.seconds(5) })
  print("pin " .. tostring(unpinned))
  print("plain " .. assert(Http.get("http://plain.example/x", { timeout_ns = Clock.seconds(5) })).body)
  print("ended " .. assert(sys.read(assert(sys.open("/dev/url/ended:", sys.O_RDWR | sys.O_NONBLOCK, 0)), 100)))
end

--- Files, a database and volumes that the next run finds again.
local function keeps()
  -- The second takes the place of the first by its name.
  assert(Fs.write("/data/note", "one"))
  assert(Fs.write("/data/note", "two"))
  assert(Fs.read("/data/note") == "two")
  local db <close> = assert(Sqlite.open("/data/visits.db", { writable = true }))
  assert(db:exec("CREATE TABLE IF NOT EXISTS visits (id INTEGER PRIMARY KEY); INSERT INTO visits DEFAULT VALUES"))
  print("visits " .. tostring(assert(db:one("SELECT count(*) FROM visits")):as_text(1)))
  local volume <close> = assert(Volume.open("/data/home.db"))
  assert(volume:mount("/home"))
  assert(Fs.mkdirs("/home/notes"))
  assert(Fs.append("/home/notes/visits", "x"))
  assert(sys.chdir("/home/notes"))
  print("in a volume " .. assert(Fs.read("visits")) .. " in " .. assert(sys.getcwd()))
  -- An encrypted one, which only its key opens.
  local key = string.rep("k", 32)
  local safe <close> = assert(Volume.open("/data/safe.db", { key = key }))
  assert(safe:mount("/safe"))
  assert(Fs.append("/safe/visits", "y"))
  print("encrypted " .. assert(Fs.read("/safe/visits")))
  local _, locked = Volume.open("/data/safe.db")
  print(locked!.message)
end

--- How many files hold numbers, and how often each has its number.
local FILES <const> = 5
local TIMES <const> = 4000

--- Writes files in a volume that has the disk of core/wasm/disk.mjs for itself, until it is stopped or has written `times`. At its start it
--- holds what an earlier run left to what that one can have written.
local function has_a_disk(times: integer): integer
  local volume <close> = assert(Volume.open("/disk/disk.db", { key = string.rep("k", 32), exclusive = true }))
  for _, row in ipairs(assert(volume.files.db:rows("PRAGMA integrity_check"))) do
    assert(row:text(1) == "ok", row:text(1))
  end
  assert(volume:mount("/files"))
  local had = if assert(Fs.status("/files/n")).exists then assert(math.tointeger(tonumber(assert(Fs.read("/files/n"))))) else 0 end
  -- The file of a number is written before the number is, so the one of the next may be there.
  for n = math.max(1, had - FILES + 1), had do
    local held = assert(Fs.read("/files/" .. tostring(n % FILES)))
    local may = if n == had - FILES + 1 then had + 1 else n end
    assert(held == tostring(n):rep(TIMES) or held == tostring(may):rep(TIMES), "the file of " .. tostring(n) .. " holds something else")
  end
  print("had " .. tostring(had))
  for n = had + 1, had + times do
    assert(Fs.write("/files/" .. tostring(n % FILES), tostring(n):rep(TIMES)))
    assert(Fs.write("/files/n", tostring(n)))
    -- As the program waits, the disk keeps what it wrote.
    assert(Clock.sleep(1))
    print("did " .. tostring(n))
  end
  return 0
end

--- Copies the disk of `disk` to another empty one. That takes no second copy.
local function copies_a_disk(): integer
  local key, other = string.rep("k", 32), string.rep("o", 32)
  do
    local volume <close> = assert(Volume.open("/disk/disk.db", { key = key, exclusive = true }))
    assert(volume:copy("/to/disk.db", { key = other }))
    local _, twice = volume:copy("/to/disk.db", { key = other })
    local _, beside = volume:copy("/to/more.db", { key = other })
    assert(twice!.errno == sys.EACCES and beside!.errno == sys.EACCES)
  end
  local copy <close> = assert(Volume.open("/to/disk.db", { key = other, exclusive = true }))
  assert(copy:mount("/files"))
  print("copied " .. assert(Fs.read("/files/n")))
  return 0
end

--- Serves the keys of a page, as `cosmic keys serve --encrypted FILE` does for core/wasm/keys.mjs.
local function serves_keys(words: {string}): integer
  local requests: Requests = { skip = nil }
  local encrypted = words[2] == "--encrypted"
  local key = if encrypted then assert(Stream.read_exact(requests, 32)) else nil end
  Poll.run(function()
    local keys = assert(Factotum.open(words[if encrypted then 3 else 2 end]!, { key = key }))
    assert(KeysPage.serve(requests, Stream.to_fd(1), keys, Net.tcp("127.0.0.1", KeysPage.PORT)))
    assert(keys:close())
  end)
  return 0
end

--- Uses the files of the keys as a program of the page: adds a key for `host`, and signs in to GitHub.
local function uses_keys(host: string): integer
  local at = "/mnt/factotum"
  Poll.run(function()
    local mounted <close> = assert(Directory.mount(at, Net.unix("/srv/factotum")))
    local _ = mounted
    assert(Fs.write(at .. "/ctl", ('key {"proto":"header","host":"%s","!key":"sk-typed"}\n'):format(host)))
    local signin <close> = assert(Fs.open_read(at .. "/signin"))
    assert(Fs.write(at .. "/signin", "github.com"))
    while true do
      local part = signin:read(1000)
      assert(part ~= nil, "signin failed")
      if part == false then break end
      print((part:gsub("\n$", "")))
    end
    print((assert(Fs.read(at .. "/ctl")):gsub("\n$", "")))
  end)
  return 0
end

--- Makes requests as the programs of a machine with keys do: to a host with a key, to one of the machine's own network, and to others.
local function asks_the_machine(): integer
  Poll.run(function()
    local server = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local keys = assert(Factotum.open("/tmp/keys.db"))
    assert(keys:add("api.example.com", "sk-typed-0123456789"))
    local env = assert(keys:proxy(function(host: string, _: integer, timeout_ns: integer): (Net.Conn) | (nil, Failure)
      if host ~= "mack" then return nil, NetProxy.outside(host) end
      return Net.connect(server.address, { timeout_ns = timeout_ns })
    end))
    for name, value in pairs(env) do
      assert(sys.setenv(name, value))
    end
    local serves = Poll.spawn(function()
      local conn <close> = assert(server:accept())
      local head = conn:read(4096)
      assert(head ~= nil and head ~= false)
      assert(conn:write("HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 13\r\n\r\nmack, by http"))
    end)
    assert(child("requests", { timeout_ns = Clock.seconds(20) }).ok)
    assert(serves:join())
    assert(keys:close())
  end)
  return 0
end

local function main(words: {string}): integer
  local word = words[1]
  if word == "works" or word == "keeps" then
    if word == "works" then works() else keeps() end
    return 0
  end
  if word == "gets" then
    print("got " .. assert(Http.get(words[2]!, { timeout_ns = Clock.seconds(20) })).body)
    return 0
  end
  if word == "files" then return files() end
  if word == "serve" then return serve() end
  if word == "programs" then return lists_programs() end
  if word == "family" then return family() end
  if word == "held" then return policies() end
  if word == "idle" then return 0 end
  if word == "waits" then
    -- It lives until a signal ends it.
    local _, _ = Clock.sleep(Clock.seconds(20))
    return 0
  end
  if word == "tries" then return tries() end
  if word == "nested" then return nested() end
  if word == "offered" then return offered() end
  if word == "sockets" then return sockets() end
  if word == "linked" then return linked() end
  if word == "pipes" then return pipes() end
  if word == "asks the machine" then return asks_the_machine() end
  if word == "tunnel" then return tunnel() end
  if word == "watches" then return watches() end
  if word == "watches others" then return watches_others() end
  if word == "directories" then return serves_directory() end
  if word == "services" then return uses_services() end
  if word == "websocket" then return mounts_a_websocket() end
  if word == "directory" then return uses_directory() end
  if word == "rooted" or word == "roots" then return roots(word == "roots") end
  if word == "goes on held" then return goes_on_held() end
  if word == "rooted twice" then return roots_twice() end
  if word == "plants a disk" then return plants_a_disk() end
  if word == "plants" then return plants() end
  if word == "finds" or word == "finds in the old names" then return finds() end
  if word == "names of sockets" then return names_sockets() end
  if word == "roams" then return roams(words[2]!, math.tointeger(tonumber(words[3]))!) end
  if word == "readers" then return reads_and_counts() end
  if word == "log" then return has_a_log() end
  if word == "logs" then return logs() end
  if word == "disk" then return has_a_disk(assert(math.tointeger(tonumber(words[2])))) end
  if word == "copies" then return copies_a_disk() end
  if word == "halves" then return reads_after_halves() end
  if word == "halfway" then return stops_halfway() end
  if word == "counts" then return counts() end
  if word == "waits held" then return waits_held() end
  if word == "waits for a signal" then return waits_for_a_signal() end
  if word == "turns" then return two_writers() end
  if word == "turn" then
    local db <close> = assert(Sqlite.open("/tmp/turns.db", { writable = true }))
    print("asks")
    print(tostring(takes(db)))
    return 0
  end
  if word == "pipe" then
    for i = 1, 300 do
      local pipe = assert(sys.pipe())
      assert(sys.write(pipe.writer, tostring(i)))
      assert(assert(sys.read(pipe.reader, 16)) == tostring(i))
      assert(sys.close(pipe.reader))
      assert(sys.close(pipe.writer))
    end
    return 0
  end
  if word == "saved" then return saved() end
  if word == "serves-keys" then return serves_keys(words) end
  if word == "keys" then return uses_keys(words[2]!) end
  if word == "echoes" then
    local count = 0
    for line in Stream.lines(Stream.from_fd(0)):each() do
      count = count + 1
      print("echoes " .. line .. " " .. tostring(count))
    end
    return 0
  end
  if word == "fills" then
    print("fills")
    for _ = 1, 5 do
      print(string.rep("x", 100000))
    end
    return 0
  end
  if word == "naps" then
    print("naps")
    local began = Clock.monotonic_ns()
    assert(Clock.sleep(Clock.ms(300)))
    print("slept it all " .. tostring(Clock.monotonic_ns() - began >= Clock.ms(300)))
    return 0
  end
  if word == "guards" then
    local guard <close> = assert(Signal.guard())
    print("holds")
    local _, _ = Fs.stdin:read(100)
    guard:close()!
    print("lets go")
    assert(Clock.sleep(Clock.seconds(20)))
    return 0
  end
  if word == "lock of data" then
    local file = assert(sys.open("/data/lock", sys.O_RDWR, 0))
    local held, _ = sys.flock(file, "exclusive", 0)
    print("a child's lock " .. tostring(held))
    return 0
  end
  if word == "write of data" then
    local db <close> = assert(Sqlite.open("/data/kept.db", { writable = true, busy_timeout_ns = 0 }))
    print("a child writes " .. tostring((db:run("UPDATE counted SET n = 2")) ~= nil))
    return 0
  end
  if word == "computes" then
    print("computes")
    while true do end
  end
  if word ~= nil then return in_child(word) end
  works()
  reaches()
  keeps()
  return 7
end

return main
