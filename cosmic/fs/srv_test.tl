--- All files of a program over 9P ([`cosmic.fs.srv`]), as another program has them by [`Directory.mount`].

local Channel = require("cosmic.channel")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local FsSrv = require("cosmic.fs.srv")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.fs_srv_fake")
local ninep_parts = require("internal.cosmic.ninep_parts")
local served_files = require("internal.cosmic.served_files")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")

-- A worker's filter refuses to watch files unless it can hold a root of its own.
Test.policy{ grants = { { calls = "nest" } }, loopback = { "127.0.0.1" } }

--- Serves the files of this program to itself, and calls `does` with the directory that has them, and the address: first for a plain
--- mount, then for one with a cache. Each has a folder of its own.
local function served(tmp: string, does: function(far: string, address: Net.Address))
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    for _, cache in ipairs({ false, true }) do
      local mounted <close> = assert(Directory.mount(tmp .. "/far", server.address, { disk = true, cache = cache }))
      does(tmp .. "/far" .. tmp, server.address)
      mounted:close()
    end
    server:close()
  end)
end

--- With a folder, a client has what is in it, by paths that begin there, and no name leads above it. A limit begins there too.
local function test_a_folder_alone(tmp: string)
  assert(Fs.mkdirs(tmp .. "/its/in"))
  assert(Fs.write(tmp .. "/its/in/a", "one\n"))
  assert(Fs.write(tmp .. "/beside", "no\n"))
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0), nil, tmp .. "//its/"))
    local address = server.address
    for _, cache in ipairs({ false, true }) do
      local _ <close> = assert(Directory.mount(tmp .. "/far", address, { disk = true, cache = cache }))
      assert(assert(sys.readdir(tmp .. "/far"))["in"] == "dir")
      assert(Fs.read(tmp .. "/far/in/a") == "one\n")
      assert(Fs.stat(tmp .. "/far" .. tmp) == nil)
      assert(Fs.write(tmp .. "/far/b", "two\n"))
      assert(Fs.read(tmp .. "/its/b") == "two\n")
    end
    -- The client asks for a part, and the words are its own.
    local above = ninep_client.disk(address, 0, "../../its/..")
    assert(above:look("/beside") == nil and above:look("/in") ~= nil)
    ninep_client.hang_up(above)
    local conn = assert(Net.connect(address))
    assert(conn:write(ninep_parts.limit({ "/in" })))
    local part <close> = assert(Directory.mount_connection(tmp .. "/part", conn))
    assert(Fs.read(tmp .. "/part/in/a") == "one\n")
    assert(Fs.stat(tmp .. "/part/b") == nil)
    part:close()
    for _, folder in ipairs({ "", "its", "/its/../its" }) do
      local ran, why = pcall(function()
        local _, _ = FsSrv.listen(Net.tcp("127.0.0.1", 0), nil, folder)
      end)
      assert(not ran and tostring(why):find("absolute path", 1, true) ~= nil)
    end
    server:close()
  end)
end

--- A write that would end past the last place that a file has is refused, a file can be as long as that, and the server goes on.
local function test_a_write_past_the_last_place(tmp: string)
  assert(Fs.write(tmp .. "/a", "one\n"))
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0), nil, tmp))
    local conn <close> = assert(Net.connect(server.address))
    local session = assert(ninep_client.over(conn))
    local function asks(kind: integer, values: {ninep.Value}): ninep.Message
      local slot = session:send(function(tag: integer): string
        return ninep.encode(kind, tag, values)
      end)[1]!
      assert(session:wait(slot))
      return (assert(slot.reply, "the server ended"))
    end
    assert(asks(ninep.Tversion, { ninep.MSIZE, ninep.VERSION }).type == ninep.Rversion)
    assert(asks(ninep.Tattach, { 1, ninep.NOFID, "", "", 0 }).type == ninep.Rattach)
    local walk = session:send(function(tag: integer): string
      return ninep.walk(tag, 1, 2, { "a" })
    end)[1]!
    assert(session:wait(walk) and walk.reply!.type == ninep.Rwalk)
    assert(asks(ninep.Tlopen, { 2, ninep.O_RDWR }).type == ninep.Rlopen)
    for _, at in ipairs({ math.maxinteger, math.maxinteger - 1 }) do
      local refused = asks(ninep.Twrite, { 2, at, "two" })
      assert(refused.type == ninep.Rlerror and refused:int(1) == 27, tostring(refused.type))
    end
    assert(asks(ninep.Tread, { 2, 0, 100 }):str(1) == "one\n")
    -- A disk can take the longest size there is, and the server tells it.
    local sized = asks(ninep.Tsetattr, { 2, ninep.SET_SIZE, 0, 0, 0, math.maxinteger, 0, 0, 0, 0 })
    local look = asks(ninep.Tgetattr, { 2, 0x7ff })
    assert(look:int(10) == (if sized.type == ninep.Rsetattr then math.maxinteger else 4 end))
    server:close()
  end)
end

--- While the server of the current directory is away, no program starts, as it would begin in another directory. Once the server is
--- back, this program is still in it.
local function test_no_program_begins_elsewhere(tmp: string)
  assert(Fs.mkdirs(tmp .. "/its"))
  local before = assert(sys.getcwd())
  Poll.run(function()
    local server = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    local address = server.address
    for _, cache in ipairs({ false, true }) do
      local mounted <close> = assert(Directory.mount(tmp .. "/far", address, { disk = true, cache = cache }))
      assert(sys.chdir(tmp .. "/far" .. tmp .. "/its"))
      server:close()
      -- A cache finds out a little later.
      while sys.getcwd() ~= nil do assert(Clock.sleep(Clock.ms(1))) end
      local started, why = Child.start({ "/nonexistent/program" }, { timeout_ns = Clock.seconds(5) })
      assert(started == nil and why.message:find("cwd: ", 1, true) ~= nil, tostring(why))
      assert(Proc.exec({ "/nonexistent/program" }).message:find("cwd: ", 1, true) ~= nil)
      server = assert(FsSrv.listen(address))
      assert(assert(sys.getcwd()):find("/far/.*/its$") ~= nil)
      assert(Fs.write("new", "here\n"))
      assert(Fs.read(tmp .. "/its/new") == "here\n")
      assert(sys.chdir(before))
      mounted:close()
    end
    server:close()
  end)
end

local function test_a_disk_of_another_program(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    assert(Fs.mkdirs(far .. "/dir"))
    assert(Fs.write(far .. "/dir/a", "one\n", 0x180))
    assert(Fs.append(far .. "/dir/a", "two\n"))
    assert(Fs.read(tmp .. "/dir/a") == "one\ntwo\n")
    assert((assert(sys.stat(tmp .. "/dir/a")).mode & 0x1ff) == 0x180)
    assert(sys.chmod(far .. "/dir/a", 0x1a0))
    assert(sys.utimensat(far .. "/dir/a", nil, nil, 1000000000, 5))
    local here, there = assert(sys.stat(tmp .. "/dir/a")), assert(sys.stat(far .. "/dir/a"))
    assert((here.mode & 0x1ff) == 0x1a0 and here.mtime == 1000000000 and here.mtime_ns == 5)
    assert(there.mode == here.mode and there.mtime == here.mtime and there.mtime_ns == 5 and there.size == 8)
    -- Who makes a file that nobody may write can write it until the close.
    assert(Fs.write(far .. "/dir/b", "only\n", 0x124))
    local new = assert(sys.open(far .. "/dir/c", sys.O_RDWR | sys.O_CREAT | sys.O_EXCL, 0x124))
    assert(sys.write(new, "c") == 1)
    assert(sys.close(new))
    assert(Fs.read(tmp .. "/dir/c") == "c")
    assert(sys.unlink(far .. "/dir/c"))
    assert(Fs.rename(far .. "/dir/a", far .. "/dir/b"))
    local names: mut {string} = {}
    for name in pairs(assert(sys.readdir(far .. "/dir"))) do
      names[#names + 1] = name
    end
    assert(table.concat(names, " ") == "b", table.concat(names, " "))
    local long = ("0123456789abcdef"):rep(200000)
    assert(Fs.write(tmp .. "/long", long))
    assert(Fs.read(far .. "/long") == long)
    assert(Fs.remove_tree(far .. "/dir"))
    local gone, _ = sys.lstat(tmp .. "/dir")
    assert(gone == nil)
  end)
end

local function test_links_lead_among_the_names_of_who_reads(given: string)
  -- The server walks through no link, so a path that is sent to it has none.
  local tmp = assert(Fs.absolute(given))
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.write(tmp .. "/real/x", "x"))
  served(tmp, function(far: string, address: Net.Address)
    assert(sys.symlink("real", far .. "/link"))
    assert(sys.readlink(tmp .. "/link") == "real")
    assert(Fs.read(far .. "/link/x") == "x")
    assert(assert(sys.lstat(far .. "/link")).kind == "link")
    -- The server itself walks through no link, also where the walk is in two parts.
    local tree = ninep_client.disk(address, 0)
    local look, _, errno = tree:look(tmp .. "/link/x")
    assert(look == nil and errno == sys.ELOOP, tostring(errno))
    assert(tree:look(tmp .. "/real/x"))
    local opened, _, open_errno = tree:open(tmp .. "/link", { reads = true, writes = false, appends = false, empties = false })
    assert(opened == nil and open_errno == sys.ELOOP, tostring(open_errno))
    assert(sys.unlink(far .. "/link"))
  end)
end

local function test_locks_hold_for_both_programs(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    assert(Fs.write(tmp .. "/f", "f"))
    local here, there = assert(sys.open(tmp .. "/f", sys.O_RDWR)), assert(sys.open(far .. "/f", sys.O_RDWR))
    assert(sys.flock(there, "exclusive"))
    local got, _, errno = sys.flock(here, "shared")
    assert(not got and errno == sys.ETIMEDOUT)
    assert(sys.close(there))
    assert(sys.flock(here, "exclusive", 10000))
    assert(sys.close(here))
  end)
end

--- Runs `sql` at once, and returns whether the database was not busy.
local function runs(db: Sqlite.Handle, sql: string): boolean
  local done, _ = db:exec(sql)
  return done ~= nil
end

--- As `served`, for what SQLite does, which waits in no task: another program serves. `words` are those of fs_srv_fake.tl.
local function served_by_another(tmp: string, words: {string}, does: function(address: Net.Address))
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.fs_srv_fake"))
  Poll.run(function()
    local server <close> = assert(Child.start({ program, table.unpack(words) },
      { stdin = "stream", stdout = "stream", stderr = "inherit", timeout_ns = Clock.seconds(30) }))
    local port, _ = server.stdout_stream!:read()
    assert(port is string)
    does(Net.tcp("127.0.0.1", assert(math.tointeger(tonumber(port)))))
    assert(server.stdin_stream!:close())
    assert(assert(server:wait()).ok)
  end)
end

local function test_sqlite_locks_hold_for_both_programs(tmp: string)
  served_by_another(tmp, {}, function(address: Net.Address)
    local _ <close> = assert(Directory.mount(tmp .. "/all", address, { disk = true }))
    local far = tmp .. "/all" .. tmp
    local here <close> = assert(Sqlite.open(tmp .. "/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    assert(here:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x)"))
    local there <close> = assert(Sqlite.open(far .. "/t.db", { writable = true, busy_timeout_ns = 0 }))
    assert(there:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (1)"))
    assert(not runs(here, "BEGIN IMMEDIATE"), "a lock of the other program kept nobody out")
    assert(there:exec("COMMIT"))
    assert(here:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (2)"))
    assert(not runs(there, "BEGIN IMMEDIATE"), "a lock of this program kept nobody out")
    assert(here:exec("COMMIT"))
    assert(assert(there:one("SELECT count(*) FROM t")):integer(1) == 2)
    assert(assert(here:one("SELECT count(*) FROM t")):integer(1) == 2)
  end)
end

--- SQLite itself has the database open in the program that serves.
local function test_locks_of_who_serves_and_of_a_lost_client(given: string)
  local tmp = assert(Fs.absolute(given))
  Poll.run(function()
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    local here <close> = assert(Sqlite.open(tmp .. "/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    assert(here:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
    local tree = ninep_client.disk(server.address, 0)
    local file = assert(tree:open(tmp .. "/t.db", { reads = true, writes = true, appends = false, empties = false }))
    local locks = file.locks!
    assert(locks:reserved() == false)
    assert(here:exec("BEGIN IMMEDIATE"))
    assert(locks:reserved() == true and locks:lock_database(1) == true and locks:lock_database(2) == false)
    assert(locks:lock_database(0) == true)
    assert(here:exec("COMMIT; BEGIN; SELECT * FROM t"))
    assert(locks:lock_database(1) == true and locks:lock_database(2) == true)
    assert(not runs(here, "INSERT INTO t VALUES (2)"))
    server:close()
    assert(Clock.sleep(Clock.ms(50)))
    assert(here:exec("INSERT INTO t VALUES (2); COMMIT"))
  end)
end

--- A program that reads a database of a served volume tells that to no server: who serves that program's files has to look for
--- the same locks.
local function test_locks_of_who_reads_a_served_volume(given: string)
  local tmp = assert(Fs.absolute(given))
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    local disk <close> = assert(volume_server.serve(volume.files))
    local here <close> = assert(Sqlite.open(tmp .. "/v/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    assert(here:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
    -- The same disk, as the programs that this one starts have it.
    local away = served_files.at(volume.files.served!)
    assert(volume_calls.mount(away, tmp .. "/w"))
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0)))
    local tree = ninep_client.disk(server.address, 0)
    local file = assert(tree:open(tmp .. "/w/t.db", { reads = true, writes = true, appends = false, empties = false }))
    local locks = file.locks!
    assert(here:exec("BEGIN; SELECT * FROM t"))
    assert(locks:lock_database(1) == true and locks:lock_database(2) == true)
    assert(locks:lock_database(4) == false, "it can write while another program reads")
    assert(here:exec("COMMIT"))
    -- A reader that asks for all and is refused keeps no other reader out.
    assert(locks:lock_database(0) == true and here:exec("BEGIN; SELECT * FROM t") ~= nil)
    assert(locks:lock_database(1) == true and locks:lock_database(4) == false)
    local other <close> = assert(Sqlite.open(tmp .. "/v/t.db", { busy_timeout_ns = 0 }))
    assert(runs(other, "SELECT * FROM t"))
    assert(here:exec("COMMIT") and locks:lock_database(2) == true)
    assert(locks:lock_database(4) == true)
    assert(not runs(here, "SELECT * FROM t"))
    assert(locks:lock_database(1) == true and runs(here, "SELECT * FROM t"))
    assert(locks:lock_database(2) == true and not runs(here, "BEGIN IMMEDIATE"))
    assert(file:close(true))
    -- The close is told to the server with no wait for an answer.
    while not runs(here, "BEGIN IMMEDIATE") do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(here:exec("COMMIT"))
    volume_calls.close(away)
    assert(volume_calls.unmount(away))
    server:close()
    disk:close()
  end)
end

--- The program that has a volume alone serves its files itself. A client has a lock before SQLite opens the database here, which finds it.
local function test_locks_of_a_volume_that_one_program_has(given: string)
  local tmp = assert(Fs.absolute(given))
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true }))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.write(tmp .. "/v/t.db", ""))
    local server <close> = assert(FsSrv.listen(Net.tcp("127.0.0.1", 0), nil, tmp .. "/v"))
    local tree = ninep_client.disk(server.address, 0)
    local file = assert(tree:open("/t.db", { reads = true, writes = true, appends = false, empties = false }))
    local locks = file.locks!
    assert(locks:lock_database(1) == true and locks:lock_database(2) == true and locks:lock_database(4) == true)
    local here <close> = assert(Sqlite.open(tmp .. "/v/t.db", { writable = true, busy_timeout_ns = 0 }))
    assert(not runs(here, "CREATE TABLE t (x)"))
    assert(locks:lock_database(0) == true and runs(here, "CREATE TABLE t (x)"))
    assert(here:exec("BEGIN; SELECT * FROM t"))
    assert(locks:lock_database(1) == true and locks:lock_database(2) == true and locks:lock_database(4) == false)
    assert(here:exec("COMMIT"))
    assert(locks:lock_database(4) == true and locks:reserved() == true)
    assert(file:close(true))
    while not runs(here, "BEGIN IMMEDIATE") do
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(here:exec("COMMIT"))
    server:close()
  end)
end

local function test_files_of_a_service_come_through(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    local events: Channel.Queue<string> = Channel.new({ capacity = 8 })
    local text = "old\n"
    local wholes: mut {boolean} = {}
    local _ <close> = assert(Directory.serve(tmp .. "/svc", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "text", "event" } end } end
      if path == "text" then
        return { read = function(): string return text end, write = function(data: string): true
          text = data
          return true
        end }
      elseif path == "event" then
        return { open = function(_: Directory.How): Directory.Open
          return {
            read = function(_: integer, _: integer): (string) | (nil, Failure)
              local event, why = events:receive()
              if event == nil then return nil, why end
              return if event == false then "" else event end
            end,
            write = function(_: string): true return true end,
            close = function(whole: boolean): true
              wholes[#wholes + 1] = whole
              return true
            end,
          }
        end }
      end
      return nil
    end))
    assert(Fs.read(far .. "/svc/text") == "old\n")
    -- This writes a file beside it, and renames that.
    assert(Fs.write(far .. "/svc/text", "new\n"))
    assert(text == "new\n", text)
    assert(Fs.append(far .. "/svc/text", "more\n"))
    assert(text == "new\nmore\n", text)
    local missing, why = Fs.write(far .. "/svc/none", "x")
    assert(missing == nil and why.errno == sys.ENOENT)
    -- A read of more than one message holds takes one event, and holds nobody up.
    local event = assert(Fs.open_read(far .. "/svc/event"))
    local got: string? = nil
    local reader = Poll.spawn(function()
      local data, _ = event:read(4 << 20)
      if data is string then got = data end
    end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(Fs.read(far .. "/svc/text") == "new\nmore\n")
    assert(got == nil)
    assert(events:send("one\n"))
    assert(events:send("two\n"))
    assert(reader:join())
    assert(got == "one\n", tostring(got))
    local second, _ = event:read(100)
    assert(second == "two\n")
    assert(event:close())
    local writer = assert(sys.open(far .. "/svc/event", sys.O_WRONLY))
    assert(sys.write(writer, "x") == 1)
    assert(sys.close(writer))
    assert(#wholes == 2 and wholes[2] == true)
  end)
end

local function test_what_a_lost_client_wrote_is_a_part(tmp: string)
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local answering = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      FsSrv.answer(conn)
    end)
    local text = "old"
    local _ <close> = assert(Directory.serve(tmp .. "/svc", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "text" } end } end
      return { read = function(): string return text end, write = function(data: string): true
        text = data
        return true
      end }
    end))
    local conn = assert(Net.connect(listener.address))
    local session = assert(ninep_client.over(conn))
    local names: mut {string} = {}
    for name in (assert(Fs.absolute(tmp)) .. "/svc/text"):gmatch("[^/]+") do
      names[#names + 1] = name
    end
    assert(session:all(session:send(
      function(tag: integer): string
        return ninep.encode(ninep.Tversion, tag, { ninep.MSIZE, ninep.WORDED })
      end,
      function(tag: integer): string
        return ninep.encode(ninep.Tattach, tag, { 0, ninep.NOFID, "", "", sys.geteuid() })
      end,
      function(tag: integer): string return ninep.walk(tag, 0, 1, names) end,
      function(tag: integer): string
        return ninep.encode(ninep.Tlopen, tag, { 1, ninep.O_WRONLY | ninep.O_TRUNC })
      end,
      function(tag: integer): string
        return ninep.encode(ninep.Twrite, tag, { 1, 0, ("x"):rep(1000) })
      end)))
    session:drop()
    assert(answering:join())
    assert(text == "old", "a part was taken for the whole")
  end)
end

local function test_a_mount_with_no_directory_above_it(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    local _ <close> = assert(Directory.serve(tmp .. "/none/svc", function(path: string): Directory.File?
      if path == "" then return { names = function(): {string} return { "text" } end } end
      return { read = function(): string return path end }
    end))
    assert(Fs.read(far .. "/none/svc/text") == "text")
    assert(assert(sys.lstat(far .. "/none")).ino == assert(sys.lstat(far .. "/none")).ino)
    assert(assert(sys.readdir(far))["none"] == "dir" and assert(sys.readdir(far .. "/none"))["svc"] == "dir")
    local _, written = Fs.write(far .. "/none", "text")
    assert(written ~= nil and written.errno == sys.EISDIR and sys.lstat(tmp .. "/none") == nil, tostring(written))
    assert(Fs.mkdirs(far .. "/none/other"))
    assert(assert(sys.lstat(tmp .. "/none/other")).kind == "dir")
    -- The next mount finds no directory there either.
    assert(Fs.remove_tree(tmp .. "/none"))
  end)
end

local function test_a_pipe_that_nobody_reads_any_more_ends_no_server(tmp: string)
  served_by_another(tmp, {}, function(address: Net.Address)
    local _ <close> = assert(Directory.mount(tmp .. "/all", address, { disk = true }))
    assert(sys.mkfifo(tmp .. "/pipe", 0x180))
    local reader = assert(sys.open(tmp .. "/pipe", sys.O_RDONLY | sys.O_NONBLOCK))
    local writer = assert(sys.open(tmp .. "/all" .. tmp .. "/pipe", sys.O_WRONLY))
    assert(sys.close(reader))
    local wrote, _, errno = sys.write(writer, "x")
    assert(wrote == nil and errno == sys.EPIPE)
    assert(sys.close(writer))
    assert(sys.lstat(tmp .. "/all" .. tmp .. "/pipe"))
  end)
end

local function test_a_pipe_holds_nobody_up(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    assert(sys.mkfifo(tmp .. "/pipe", 0x180))
    assert(Fs.write(tmp .. "/f", "f"))
    local got: string? = nil
    local reader = Poll.spawn(function()
      local file <close> = assert(Fs.open_read(far .. "/pipe"))
      local data, _ = file:read(1 << 21)
      if data is string then got = data end
    end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(got == nil and Fs.read(far .. "/f") == "f")
    local file = assert(sys.open(far .. "/pipe", sys.O_WRONLY))
    assert(sys.write(file, "through") == 7)
    assert(reader:join())
    assert(got == "through", tostring(got))
    assert(sys.close(file))
    assert(sys.unlink(far .. "/pipe"))
  end)
end

local function test_computed_files_are_read_whole(tmp: string)
  local own, _ = Fs.read("/proc/self/mountinfo")
  if own == nil then Test.skip("no /proc") end
  served(tmp, function(_: string, _: Net.Address)
    local text = assert(Fs.read(tmp .. "/far/proc/self/mountinfo"))
    assert(#text == #own!, ("%d bytes, not %d"):format(#text, #own!))
  end)
end

local function test_a_volume_and_a_bind_are_among_the_names(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    assert(volume:mount(tmp .. "/vol"))
    assert(Fs.write(far .. "/vol/a", "in a volume"))
    assert(Fs.read(tmp .. "/vol/a") == "in a volume")
    assert(Directory.bind(tmp .. "/vol", tmp .. "/deep/er/bound"))
    assert(Fs.read(far .. "/deep/er/bound/a") == "in a volume")
    local look = assert(sys.lstat(far .. "/deep"))
    assert(look.kind == "dir")
  end)
end

local function test_a_database_in_a_volume_of_another_program(tmp: string)
  served_by_another(tmp, { tmp .. "/v.db", tmp .. "/vol" }, function(address: Net.Address)
    local _ <close> = assert(Directory.mount(tmp .. "/one", address, { disk = true }))
    local _ <close> = assert(Directory.mount(tmp .. "/two", address, { disk = true }))
    local one <close> = assert(Sqlite.open(tmp .. "/one" .. tmp .. "/vol/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    assert(one:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x)"))
    local two <close> = assert(Sqlite.open(tmp .. "/two" .. tmp .. "/vol/t.db", { writable = true, busy_timeout_ns = 0 }))
    assert(two:exec("BEGIN IMMEDIATE; INSERT INTO t VALUES (1)"))
    assert(not runs(one, "BEGIN IMMEDIATE"))
    assert(two:exec("COMMIT"))
    assert(assert(one:one("SELECT count(*) FROM t")):integer(1) == 1)
  end)
end

local function test_two_devices_have_no_number_in_common(tmp: string)
  served(tmp, function(far: string, _: Net.Address)
    local function one(_: string): Directory.File?
      return { names = function(): {string} return {} end }
    end
    local _ <close> = assert(Directory.serve(tmp .. "/a", one))
    local _ <close> = assert(Directory.serve(tmp .. "/b", one))
    assert(assert(sys.lstat(tmp .. "/a")).ino == assert(sys.lstat(tmp .. "/b")).ino)
    assert(assert(sys.lstat(far .. "/a")).ino ~= assert(sys.lstat(far .. "/b")).ino)
  end)
end
