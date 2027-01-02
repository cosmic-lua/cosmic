--- A volume that one program serves to others ([`./internal/cosmic/volume_server.tl`]). cosmic/volume_fuzz_test.tl holds
--- each call of a program that has it to those of a real directory.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Fake = require("cosmic.fake")
local type FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local Git = require("cosmic.git")
local type MountedFiles = require("internal.cosmic.mounted_files")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local ninep_limiter = require("internal.build.ninep_limiter")
local ninep_server = require("internal.cosmic.ninep_server")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local served_files = require("internal.cosmic.served_files")
local Socket = require("internal.cosmic.socket")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local _ = require("internal.build.volume_database_fake")
local volume_database_play = require("internal.build.volume_database_play")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")
local volume_tree = require("internal.cosmic.volume_tree")
local Watch = require("cosmic.watch")

-- A worker's filter refuses to watch files unless it can hold a root of its own.
Test.policy{ grants = { { calls = "nest" } }, loopback = { "127.0.0.1" } }

--- Its number on each system.
local EFBIG <const> = 27

local LONG <const> = Clock.seconds(30)

--- Runs `does` with a volume of its own at `tmp/v`, which is served. Nobody else can open its database.
local function served(tmp: string, does: function(volume: Volume.Open, server: volume_server.Served))
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db", { exclusive = true, key = ("k"):rep(32) }))
    assert(volume:mount(tmp .. "/v"))
    assert(Fs.mkdirs(tmp .. "/v/d"))
    local server <close> = assert(volume_server.serve(volume.files))
    does(volume, server)
  end)
end

--- Runs the program `argv` in `cwd` with `input`, and returns what it printed.
local function run(argv: {string}, cwd: string, input: string): string
  local ran = assert(Child.run(argv, { cwd = cwd, input = input, stdout = "capture", stderr = "capture", timeout_ns = LONG }))
  assert(ran.ok, tostring(ran.stdout) .. tostring(ran.stderr))
  return ran.stdout!
end

--- Mounts the volume at `directory` as a program that this one starts has it.
local function away(volume: Volume.Open, directory: string): MountedFiles.Files
  local files = served_files.at(volume.files.served!)
  assert(volume_calls.mount(files, directory))
  return files
end

--- Asks `files` to store a file by one message.
local function store(files: MountedFiles.Files, path: string, mode: integer, data: string, kept: boolean): integer?
  if files.store == nil then error("these files cannot store one at once") end
  local _, _, errno = files:store(path, mode, data, kept)
  return errno
end

--- Another computer has the disk by [`volume_server.Served.listen`], with no lock file here. A program here that reads a database tells no server,
--- but the two keep each other out.
local function test_locks_of_who_is_elsewhere(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    local far = ninep_client.disk(assert(server:listen(Net.tcp("127.0.0.1", 0))), 0)
    local here <close> = assert(Sqlite.open(tmp .. "/v/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    local function runs(sql: string): boolean
      local done, _ = here:exec(sql)
      return done == true
    end
    assert(runs("PRAGMA journal_mode = DELETE; CREATE TABLE t (x); INSERT INTO t VALUES (1)"))
    local file = assert(far:open("/t.db", { reads = true, writes = true, appends = false, empties = false }))
    local locks = file.locks!
    assert(runs("BEGIN; SELECT * FROM t"))
    assert(locks:reserved() == false and locks:lock_database(1) == true and locks:lock_database(2) == true)
    assert(locks:lock_database(4) == false, "it can write while a program here reads")
    assert(runs("COMMIT") and locks:lock_database(4) == true)
    assert(not runs("SELECT * FROM t"), "a program here reads while it writes")
    assert(locks:lock_database(0) == true and runs("BEGIN IMMEDIATE"))
    assert(locks:reserved() == true and locks:lock_database(1) == true and locks:lock_database(2) == false)
    -- A commit takes all, also if nothing was written.
    assert(not runs("COMMIT") and locks:lock_database(0) == true and runs("COMMIT"))
    assert(locks:lock_database(1) == true and locks:lock_database(2) == true and not runs("BEGIN IMMEDIATE"))
    -- It has no log in common with the programs here.
    local logged, _, errno = locks:lock_log(0, true)
    assert(logged == nil and errno == sys.EOPNOTSUPP)
    assert(file:close(true))
    -- The close is told to the server with no wait for an answer.
    for _ = 1, 1000 do
      if runs("BEGIN IMMEDIATE") then break end
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(runs("COMMIT"), "a closed file kept its locks")
  end)
end

--- Two computers keep each other out, and one that is gone keeps nobody out, neither the other nor a program here.
local function test_locks_of_two_elsewhere(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    local here <close> = assert(Sqlite.open(tmp .. "/v/t.db", { writable = true, create = true, busy_timeout_ns = 0 }))
    assert(here:exec("PRAGMA journal_mode = DELETE; CREATE TABLE t (x)"))
    local address = assert(server:listen(Net.tcp("127.0.0.1", 0)))
    local function another(): (FileTree.Tree, FileTree.Lockable)
      local disk = ninep_client.disk(address, 0)
      local file = assert(disk:open("/t.db", { reads = true, writes = true, appends = false, empties = false }))
      return disk, assert(file.locks)
    end
    local one, its = another()
    local _, other = another()
    assert(its:lock_database(1) == true and other:lock_database(1) == true)
    assert(its:lock_database(2) == true and other:lock_database(2) == false and other:reserved() == true)
    assert(its:lock_database(4) == false and other:lock_database(0) == true and its:lock_database(4) == true)
    assert(other:lock_database(1) == false and here:exec("SELECT * FROM t") == nil)
    ninep_client.hang_up(one)
    for _ = 1, 1000 do
      if other:lock_database(1) == true then break end
      assert(Clock.sleep(Clock.ms(1)))
    end
    assert(other:lock_database(2) == true and other:lock_database(4) == true and other:lock_database(0) == true)
    assert(here:exec("INSERT INTO t VALUES (1)"))
  end)
end

--- Another computer that keeps what it reads hears of each change that a program here makes, and one here of each that it makes.
local function test_changes_are_told_elsewhere(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    assert(Fs.write(tmp .. "/v/d/f", "one"))
    local address = assert(server:listen(Net.tcp("127.0.0.1", 0)))
    local far <close> = assert(Directory.mount(tmp .. "/far", address, { disk = true, cache = true }))
    local function soon(path: string, wants: string)
      for _ = 1, 1000 do
        if Fs.read(path) == wants then return end
        assert(Clock.sleep(Clock.ms(3)))
      end
      error("it did not come", 2)
    end
    for _, text in ipairs({ "one", "two", "three" }) do
      assert(Fs.write(tmp .. "/v/d/f", text))
      soon(tmp .. "/far/d/f", text)
    end
    assert(Fs.write(tmp .. "/far/d/g", "new"))
    assert(Fs.read(tmp .. "/v/d/g") == "new")
    far:close()
  end)
end

--- The pieces of a large file go a few at a time, and other tasks run between them. What they remove goes too, and they do not
--- wait for the large file.
local function test_other_tasks_run_while_a_large_file_goes(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    assert(Fs.write(tmp .. "/v/large", ("x"):rep(24000000)))
    assert(Fs.write(tmp .. "/v/small", "x"))
    local gone: boolean = false
    local turns = 0
    local task = Poll.spawn(function()
      assert(Fs.remove(tmp .. "/v/large"))
      gone = true
    end)
    while not gone do
      assert(Clock.sleep(0))
      turns = turns + 1
      if turns == 2 then
        assert(Fs.remove(tmp .. "/v/small"))
        assert(not gone)
      end
    end
    assert(task:join())
    local left = assert(volume.files.db:one("SELECT count(*), (SELECT count(*) FROM piece) FROM file WHERE path IS NULL"))
    assert(left:integer(1) == 0 and left:integer(2) == 0)
    assert(turns > 5, tostring(turns))
  end)
end

local function test_a_program_works_in_a_volume_that_only_its_parent_opens(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    local said = run({ program, "made" }, tmp .. "/v/d", "text")
    assert(said == "in " .. assert(Fs.absolute(tmp)) .. "/v/d\ntext\n", said)
    assert(Fs.read(tmp .. "/v/d/made") == "text")
    -- What this program writes is there for the next one, also through a link, and for one that it becomes.
    assert(Fs.symlink("d", tmp .. "/v/link"))
    local _ = run({ program, "become", program, "link/again" }, tmp .. "/v", "b")
    assert(Fs.read(tmp .. "/v/d/again") == "b")
  end)
end

local function test_a_program_in_a_served_volume_runs(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    local built = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
    assert(Fs.write(tmp .. "/v/run", assert(Fs.read(built)), 0x1ed))
    assert(Fs.remove(built))
    away(volume, tmp .. "/w")
    local _ = run({ tmp .. "/w/run", "made" }, tmp .. "/w/d", "in it")
    assert(Fs.read(tmp .. "/v/d/made") == "in it")
  end)
end

local function test_what_another_program_changes_is_seen_at_once(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    local long = ("0123456789abcdef"):rep(3 << 16)
    assert(Fs.write(tmp .. "/v/d/log", long))
    local fd = assert(sys.open(tmp .. "/w/d/log", sys.O_RDONLY))
    assert(sys.pread(fd, #long + 10, 0) == long)
    assert(Fs.append(tmp .. "/v/d/log", "more"))
    assert(assert(sys.fstat(fd)).size == #long + 4)
    assert(sys.pread(fd, 100, #long - 2) == "efmore")
    -- The file keeps its bytes while it is open here.
    assert(Fs.remove(tmp .. "/v/d/log"))
    assert(sys.pread(fd, 4, #long) == "more" and assert(sys.fstat(fd)).nlink == 0)
    assert(sys.close(fd))
    -- A name that another program took meanwhile stays its.
    local files = away(volume, tmp .. "/w2")
    assert(Fs.write(tmp .. "/v/d/from", "a"))
    assert(Fs.write(tmp .. "/v/d/taken", "b"))
    local moved, _, move_errno = files:rename("/d/from", "/d/taken", true)
    assert(not moved and move_errno == sys.EEXIST and Fs.read(tmp .. "/v/d/taken") == "b")
    assert(files:rename("/d/from", "/d/free", true))
    assert(files:rename("/d/free", "/d/taken", false))
    assert(Fs.read(tmp .. "/v/d/taken") == "a")
    -- The marks of files whose paths do not fit in one reply.
    local deep = "/d"
    for _ = 1, 12 do
      deep = deep .. "/" .. ("n"):rep(250)
    end
    assert(Fs.mkdirs(tmp .. "/v" .. deep))
    local ids: mut {integer: boolean} = {}
    for i = 1, 400 do
      assert(Fs.write(tmp .. "/v" .. deep .. "/" .. tostring(i), ""))
      ids[assert(files:find(deep .. "/" .. tostring(i))).id] = false
    end
    local marks = assert(files:marks(ids))
    for id in pairs(ids) do
      assert(marks[id]!.name:sub(1, #deep) == deep)
    end
    -- Only one makes a file that must be new.
    local made = assert(sys.open(tmp .. "/w/d/new", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180))
    local again, _, errno = sys.open(tmp .. "/v/d/new", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL, 0x180)
    assert(again == nil and errno == sys.EEXIST)
    assert(sys.write(made, "kept"))
    assert(sys.fsync(made))
    assert(sys.close(made))
    local st, same = assert(sys.stat(tmp .. "/v/d/new")), assert(sys.stat(tmp .. "/w/d/new"))
    assert(st.ino == same.ino and st.mode == same.mode and st.mtime_ns == same.mtime_ns and st.ctime_ns == same.ctime_ns)
  end)
end

--- An open directory is the same one after another program gave it a new name.
local function test_a_moved_directory_stays_open(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    assert(Fs.write(tmp .. "/v/d/x", "its own"))
    local dir = assert(sys.open_dir(tmp .. "/w/d"))
    assert(Fs.rename(tmp .. "/v/d", tmp .. "/v/e"))
    assert(Fs.mkdirs(tmp .. "/v/d"))
    assert(Fs.write(tmp .. "/v/d/x", "another"))
    assert(sys.unlinkat(dir, "x"))
    assert(Fs.read(tmp .. "/v/d/x") == "another" and not assert(Fs.status(tmp .. "/v/e/x")).exists)
    assert(Fs.remove_tree(tmp .. "/v/e"))
    local gone, _, errno = sys.openat(dir, "new", sys.O_WRONLY | sys.O_CREAT, 0x180)
    assert(gone == nil and errno == sys.ENOENT)
    assert(sys.close(dir))
  end)
end

--- So is the current directory, before anything asks for it.
local function test_the_current_directory_follows_its_renames(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    local before = assert(sys.getcwd())
    assert(sys.chdir(tmp .. "/w/d"))
    assert(Fs.rename(tmp .. "/v/d", tmp .. "/v/e"))
    assert(assert(sys.getcwd()):match("/w/e$") ~= nil)
    assert(sys.chdir(before))
  end)
end

--- The directory that a program starts in is open from its first use on.
local function test_a_start_directory_follows_its_renames(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    local tree = volume_tree.new(volume.files)
    local function serve_at(listener: Net.Listener): ninep_server.Served
      return ninep_server.serve(function(_: Net.Conn): ninep_server.TreeOf
        return function(_: string): FileTree.Tree return tree end
      end, listener, { on_error = error })
    end
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local address = listener.address
    local first = serve_at(listener)
    local files = served_files.at(served_files.of_disk(address, 0, volume.files.beside!))
    assert(files.begin_in ~= nil and files.where ~= nil)
    local id = files:begin_in("/d")
    assert(files:count(id, 1))
    -- Two tasks use it first at once.
    local function asks() assert(assert(files:where(id)) == "/d") end
    local one, two = Poll.spawn(asks), Poll.spawn(asks)
    assert(one:join())
    assert(two:join())
    assert(Fs.rename(tmp .. "/v/d", tmp .. "/v/e"))
    assert(Fs.mkdirs(tmp .. "/v/d"))
    assert(files:where(id) == "/e")
    first:close()
    assert(listener:close())
    local later <close> = assert(Net.listen(address))
    local _ <close> = serve_at(later)
    assert(assert(files:held(id)).path == "/e" and files:where(id) == "/e")
    assert(Fs.remove_tree(tmp .. "/v/e"))
    local gone, _, errno = files:where(id)
    assert(gone == nil and errno == sys.ENOENT)
    assert(files:count(id, -1))
  end)
end

--- One Twalk has at most 16 names, so a deeper path is walked in parts.
local function test_a_deep_path_that_is_not_there_changes_nothing_above(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    local files = away(volume, tmp .. "/w")
    local deep = ("/d"):rep(16)
    assert(Fs.mkdirs(tmp .. "/v" .. deep .. "/real/sub"))
    assert(Fs.symlink("real", tmp .. "/v" .. deep .. "/link"))
    assert(Fs.write(tmp .. "/v" .. deep .. "/x", "stays"))
    assert(Fs.write(tmp .. "/w" .. deep .. "/link/sub/x", "through"))
    assert(Fs.read(tmp .. "/v" .. deep .. "/real/sub/x") == "through")
    for _, path in ipairs({ "/missing/x", "/x/x", "/missing/a/b/x" }) do
      assert(Fs.write(tmp .. "/w" .. deep .. path, "no") == nil)
    end
    -- As where the directory goes after the program found it.
    assert(files:open_new(deep .. "/missing/new", { reads = false, writes = true, appends = false, empties = false }, 0x180, false) == nil and files:make(deep .. "/missing/new", "dir", 0x1c0) == nil)
    local unlinked, _ = files:unlink(deep .. "/missing/x")
    local set, _ = files:set(0, 0, nil, deep .. "/missing/x")
    assert(not unlinked and not set)
    assert(Fs.read(tmp .. "/w" .. deep .. "/x") == "stays")
    assert(table.concat(assert(Fs.list(tmp .. "/w" .. deep)), " ") == "link real x")
  end)
end

--- A file is replaced by a rename, so its name is always there.
local function test_a_deep_file_is_there_while_it_is_replaced(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    local deep = ("/d"):rep(18)
    assert(Fs.mkdirs(tmp .. "/v" .. deep))
    assert(Fs.write(tmp .. "/v" .. deep .. "/x", "0"))
    local over = false
    local writer = Poll.spawn(function()
      while not over do
        assert(Fs.write(tmp .. "/v" .. deep .. "/x", "1"))
        assert(Clock.sleep(1))
      end
    end)
    for _ = 1, 50 do
      assert(Fs.stat(tmp .. "/w" .. deep .. "/x"))
      assert(Fs.read(tmp .. "/w" .. deep .. "/x"))
    end
    over = true
    local _, _ = writer:join()
  end)
end

--- A plain client's fid stays with its file too, and its clunks and removes end it.
local function test_plain_fids_of_moved_and_removed_files(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    assert(Fs.mkdirs(tmp .. "/v/part/in"))
    assert(Fs.mkdirs(tmp .. "/v/secret/sub"))
    assert(Fs.write(tmp .. "/v/d/its", "a"))
    assert(Fs.write(tmp .. "/v/d/two", "b"))
    local conn <close> = assert(Net.connect(server.socket!.listener.address))
    local frames = ninep.frames()
    local function ask(message: string): ninep.Message
      assert(conn:write(message))
      while true do
        local reply = frames:next(ninep.MSIZE, true)
        assert(reply ~= nil, "the server sent what is no message")
        if reply ~= false then return reply end
        local data, _ = conn:read()
        assert(data ~= nil and data ~= false, "the server ended the connection")
        frames:feed(data)
      end
    end
    local function does(kind: integer, values: {ninep.Value}): ninep.Message
      local reply = ask(ninep.encode(kind, 1, values, true))
      assert(reply.type == kind + 1, ("the type %d, %s"):format(reply.type, reply:str(1)))
      return reply
    end
    local _ = does(ninep.Tversion, { 65536, ninep.PLAIN })
    local _ = does(ninep.Tattach, { 0, ninep.NOFID, "", "" })
    assert(#ask(ninep.walk(1, 0, 1, { "d" })).qids == 1)
    local _ = does(ninep.Topen, { 1, 0 })
    assert(#ask(ninep.walk(1, 0, 2, { "d", "its" })).qids == 2)
    local _ = does(ninep.Topen, { 2, 0 })
    assert(#ask(ninep.walk(1, 0, 3, { "d", "two" })).qids == 2)
    assert(Fs.rename(tmp .. "/v/d", tmp .. "/v/e"))
    assert(Fs.mkdirs(tmp .. "/v/d"))
    local stats = assert(ninep.stats(does(ninep.Tread, { 1, 0, 4096 }):str(1)))
    assert(#stats == 2 and stats[1]!.name == "its")
    assert(Fs.remove(tmp .. "/v/e/its"))
    assert(Fs.remove(tmp .. "/v/e/two"))
    assert(assert(ninep.stats(does(ninep.Tstat, { 2 }):str(1)))[1]!.length == 1)
    assert(ask(ninep.encode(ninep.Tremove, 1, { 3 }, true)).type == ninep.Rerror)
    assert(#ask(ninep.walk(1, 0, 3, { "e" })).qids == 1)
    -- A directory that leaves the part that a client has leads to nothing beside it.
    local _ = does(ninep.Tattach, { 5, ninep.NOFID, "", "part" })
    assert(#ask(ninep.walk(1, 5, 6, { "in" })).qids == 1)
    assert(Fs.rename(tmp .. "/v/part/in", tmp .. "/v/secret/in"))
    assert(#ask(ninep.walk(1, 6, 7, { "..", "sub" })).qids == 1)
  end)
end

--- The path of a directory can be longer than a message of 9P can say.
local function test_a_path_that_no_message_holds(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    local files = away(volume, tmp .. "/w")
    local path = ("/" .. ("n"):rep(250)):rep(262)
    for i = 1, 262 do
      assert(volume.files:make(path:sub(1, i * 251), "dir", 0x1c0))
    end
    local id = assert(files:open(assert(files:find(path)), { reads = true, writes = false, appends = false, empties = false }))
    assert(files.where ~= nil)
    local where, _, errno = files:where(id)
    assert(where == nil and errno == Socket.ENAMETOOLONG)
    assert(assert(Fs.stat(tmp .. "/w")).kind == "dir")
  end)
end

local function test_times_offsets_and_links_at_their_limits(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    assert(Fs.write(tmp .. "/v/a", "text"))
    for _, seconds in ipairs({ -9300000000, 9300000000, -1 }) do
      assert(sys.utimensat(tmp .. "/w/a", 0, 0, seconds, 1))
      local there, here = assert(sys.stat(tmp .. "/w/a")), assert(sys.stat(tmp .. "/v/a"))
      assert(there.mtime == here.mtime and there.mtime_ns == here.mtime_ns)
    end
    local fd = assert(sys.open(tmp .. "/w/a", sys.O_RDWR))
    assert(sys.pread(fd, 100, math.maxinteger - 10) == "")
    assert(sys.lseek(fd, math.maxinteger - 1, sys.SEEK_SET))
    local wrote, _, errno = sys.write(fd, "far")
    assert(wrote == nil and errno == EFBIG)
    assert(sys.close(fd))
    for _, side in ipairs({ "/v", "/w" }) do
      assert(sys.symlink(("x"):rep(4095), tmp .. side .. side))
      local made, _, long_errno = sys.symlink(("x"):rep(4096), tmp .. side .. "/long")
      assert(not made and long_errno == Socket.ENAMETOOLONG)
    end
    assert(#assert(sys.readlink(tmp .. "/w/v")) == 4095)
  end)
end

--- Git reads a file of a served disk with one question, and follows no link there.
local function test_git_adds_files_and_no_link(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    assert(Fs.write(tmp .. "/secret", "outside"))
    local repo = assert(Git.init(tmp .. "/w/d"))
    assert(Fs.mkdirs(tmp .. "/v/d/in"))
    assert(Fs.write(tmp .. "/v/d/in/file", "text\n"))
    assert(Fs.write(tmp .. "/v/d/empty", ""))
    assert(Fs.symlink("in/file", tmp .. "/v/d/link"))
    assert(Fs.symlink("in", tmp .. "/v/d/by"))
    -- It would refuse each file, if it were read.
    assert(Fs.write(tmp .. "/v/rules", "* filter=lfs\n"))
    assert(Fs.symlink("../rules", tmp .. "/v/d/.gitattributes"))
    assert(repo:add({ "in/file", "empty", "link" }))
    local status = assert(repo:status())
    assert(#status.staged == 3 and #status.unstaged == 0)
    local done, why = repo:add({ "by/file" })
    assert(done == nil and why.message:find("symbolic link", 1, true) ~= nil)
  end)
end

--- A lock that one program takes is there for each other one, and goes as its program ends.
local function test_programs_lock_files(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    local path = tmp .. "/v/d/lock"
    assert(Fs.write(path, ""))
    local own, other = assert(sys.open(path, sys.O_RDWR)), assert(sys.open(tmp .. "/w/d/lock", sys.O_RDWR))
    local function tries(fd: integer, how: string): boolean
      local got, _, errno = sys.flock(fd, how, 0)
      assert(got or errno == sys.ETIMEDOUT)
      return got
    end
    for _, pair in ipairs({ { own, other }, { other, own } }) do
      local one, two = pair[1]!, pair[2]!
      assert(tries(one, "shared") and tries(two, "shared") and not tries(two, "exclusive"))
      assert(tries(one, "unlock") and tries(two, "exclusive") and not tries(one, "shared"))
      assert(tries(two, "shared") and tries(one, "shared"))
      assert(tries(one, "unlock") and tries(two, "unlock"))
    end
    -- Descriptors that share an open file share its lock.
    local same = assert(sys.dup(other))
    assert(tries(same, "exclusive") and tries(other, "exclusive"))
    assert(sys.close(same))
    assert(not tries(own, "shared"))
    assert(sys.close(other))
    assert(tries(own, "exclusive"))

    local function waits(ms: integer): string
      return run({ program, "waits", path, tostring(ms) }, tmp .. "/v/d", "")
    end
    assert(waits(0) == "ETIMEDOUT" and waits(40) == "ETIMEDOUT")
    local freeing = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(50)))
      assert(sys.flock(own, "unlock"))
    end)
    assert(waits(-1) == "got")
    assert(freeing:join())
    for _, how in ipairs({ "ends", "is killed" }) do
      local holder <close> = assert(Child.start({ program, "hold", "lock" },
        { cwd = tmp .. "/v/d", stdin = "stream", stdout = "stream", timeout_ns = LONG }))
      assert(holder.stdout_stream!:read() == "held\n")
      assert(not tries(own, "shared") and waits(0) == "ETIMEDOUT")
      if how == "ends" then
        assert(holder.stdin_stream!:close())
      else
        assert(sys.kill(holder.pid, sys.SIGKILL))
      end
      assert(holder:wait())
      -- The one who serves is this program, which waits here as another would: its tasks run meanwhile.
      assert(sys.flock(own, "exclusive", 10000))
      assert(sys.flock(own, "unlock"))
    end
    assert(sys.close(own))
  end)
end

--- A program that waited for the end of another one has its lock at once.
local function test_a_lock_of_a_program_that_ended_is_free(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    assert(Fs.write(tmp .. "/v/d/lock", ""))
    local _ = run({ program, "after", program, "lock" }, tmp .. "/v/d", "")
  end)
end

--- Programs that write one database at a time lose nothing, and one that is killed leaves nothing half done.
local function test_programs_share_a_database(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    local path = tmp .. "/v/d/x.db"
    local db <close> = assert(Sqlite.open(path, { writable = true }))
    assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0); CREATE TABLE line (text TEXT);" ..
        "INSERT INTO line SELECT printf('%0200d', value) FROM generate_series(1, 500)"))
    local running: mut {Child.Handle} = {}
    for _ = 1, 3 do
      running[#running + 1] = assert(Child.start({ program, "add", path, "20" },
        { stdin = "null", stdout = "inherit", stderr = "inherit", timeout_ns = LONG }))
    end
    for _ = 1, 20 do
      assert(db:run("UPDATE counted SET n = n + 1"))
    end
    for _, process in ipairs(running) do
      assert(assert(process:wait()).ok)
    end
    local stopped = assert(Child.run({ program, "stop", path }, { stdout = "null", stderr = "inherit", timeout_ns = LONG }))
    assert(not stopped.ok and assert(Fs.status(path .. "-journal")).exists)
    -- Another program finds what it left.
    assert(assert(Child.run({ program, "add", path, "1" }, { stdout = "null", stderr = "inherit", timeout_ns = LONG })).ok)
    assert(not assert(Fs.status(path .. "-journal")).exists)
    local answer = volume_database_play.answer
    assert(answer(db, "SELECT n AS t FROM counted") == "81", answer(db, "SELECT n AS t FROM counted"))
    assert(answer(db, "SELECT count(*) AS t FROM line WHERE text = 'lost'") == "0")
  end)
end

--- The same for a database with a write-ahead log, which each of them also writes back to the database.
local function test_programs_share_a_log(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    local _ = run({ program, "log", "alone.db" }, tmp .. "/v/d", "")
    local path = tmp .. "/v/d/x.db"
    local answer = volume_database_play.answer
    do
      local db <close> = assert(Sqlite.open(path, { writable = true, wal = true }))
      assert(answer(db, "SELECT journal_mode AS t FROM pragma_journal_mode") == "wal")
      assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0); CREATE TABLE line (text TEXT);" ..
          "INSERT INTO line SELECT printf('%0500d', value) FROM generate_series(1, 2000)"))
      local running: mut {Child.Handle} = {}
      for _ = 1, 3 do
        running[#running + 1] = assert(Child.start({ program, "add", path, "20", "5" },
          { stdin = "null", stdout = "inherit", stderr = "inherit", timeout_ns = LONG }))
      end
      for _ = 1, 20 do
        assert(db:run("UPDATE counted SET n = n + 1"))
      end
      for _, process in ipairs(running) do
        assert(assert(process:wait()).ok)
      end
      assert(answer(db, "SELECT n AS t FROM counted") == "80", answer(db, "SELECT n AS t FROM counted"))
    end
    local stopped = assert(Child.run({ program, "stop", path }, { stdout = "null", stderr = "inherit", timeout_ns = LONG }))
    -- Some frames of what it did not commit are in the log.
    assert(not stopped.ok and assert(sys.stat(path .. "-wal")).size > 100000)
    assert(assert(Child.run({ program, "add", path, "1" }, { stdout = "null", stderr = "inherit", timeout_ns = LONG })).ok)
    assert(not assert(Fs.status(path .. "-wal")).exists)
    local db <close> = assert(Sqlite.open(path))
    assert(answer(db, "SELECT n AS t FROM counted") == "81")
    assert(answer(db, "SELECT count(*) AS t FROM line WHERE text = 'lost'") == "0")
    assert(answer(db, "SELECT integrity_check AS t FROM pragma_integrity_check") == "ok")
  end)
end

--- The system frees the locks of a program that ends, and the server can have a last change of it still to do. Nobody writes
--- before that is done.
local function test_a_writer_waits_for_what_an_ended_program_asked(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    for _, wal in ipairs({ false, true }) do
      local name = "/d/" .. tostring(wal)
      local db <close> = assert(Sqlite.open(tmp .. "/v" .. name, { writable = true, busy_timeout_ns = 0, wal = wal }))
      assert(db:exec("CREATE TABLE a (t TEXT); INSERT INTO a VALUES ('one')"))
      local id = assert(sys.stat(tmp .. "/v" .. name)).ino
      --- Takes or leaves locks as a program that ended.
      local function ended(part: integer, takes: boolean)
        local got, _, _ = volume.files:lock_log(id, -1000000, part, takes)
        assert(got == true)
      end
      local function ended_at(level: integer)
        local got, _, _ = volume.files:lock_database(id, -1000000, level)
        assert(got == true)
      end
      local function refused(does: string): boolean
        local done, why = db:exec(does)
        assert(done ~= nil or why.code == Sqlite.BUSY, tostring(why))
        return done == nil
      end
      if wal then
        ended(0, true)
      else
        ended_at(2)
      end
      for _ = 1, 2 do
        assert(refused("INSERT INTO a VALUES ('two')"))
        -- Who reads asks nobody.
        assert(volume_database_play.answer(db, "SELECT t FROM a") == "one")
      end
      ended(0, false)
      ended_at(0)
      assert(not refused("INSERT INTO a VALUES ('two')"))
      -- It is the same for a program that asks the server.
      assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0)"))
      if wal then ended(0, true) else ended_at(2) end
      local adding <close> = assert(Child.start({ program, "add", tmp .. "/v" .. name, "1" }, { stdin = "null", stdout = "inherit", stderr = "inherit", timeout_ns = LONG }))
      assert(Clock.sleep(Clock.ms(150)))
      assert(volume_database_play.answer(db, "SELECT n AS t FROM counted") == "0")
      ended(0, false)
      ended_at(0)
      assert(assert(adding:wait()).ok)
      assert(volume_database_play.answer(db, "SELECT n AS t FROM counted") == "1")
      if wal then
        ended(1, true)
        local row = assert(db:one("PRAGMA wal_checkpoint(TRUNCATE)"))
        assert(row:integer(1) == 1)
        ended(1, false)
        assert(assert(db:one("PRAGMA wal_checkpoint(TRUNCATE)")):integer(1) == 0)
        -- Who closed the database last may have died as it removed the log.
        assert(db:close())
        ended_at(4)
        local late <close> = assert(Sqlite.open(tmp .. "/v" .. name, { writable = true, busy_timeout_ns = 0 }))
        local rows, why = late:rows("SELECT t FROM a")
        assert(rows == nil and why.code == Sqlite.BUSY, tostring(why))
        ended_at(0)
      end
      assert(next(volume.files.database_locks) == nil or not wal)
    end
    assert(next(volume.files.database_locks) == nil and next(volume.files.log_locks) == nil)
  end)
end

--- A program that opens a database asks the server for a lock while it has the system's. A task of the server that wants
--- the same lock lets others run meanwhile, and does not hold the only thread that can answer.
local function test_the_server_opens_a_log_as_others_do(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    local path = tmp .. "/v/d/x.db"
    do
      local db <close> = assert(Sqlite.open(path, { writable = true, wal = true }))
      assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0)"))
    end
    local adding <close> = assert(Child.start({ program, "again", path, "30" }, { stdin = "null", stdout = "inherit", stderr = "inherit", timeout_ns = LONG }))
    local done: boolean = false
    local waiting = Poll.spawn(function()
      assert(assert(adding:wait()).ok)
      done = true
    end)
    while not done do
      local db <close> = assert(Sqlite.open(path, { writable = true }))
      local _ = assert(db:one("SELECT n FROM counted"))
      assert(Clock.sleep(0))
    end
    assert(waiting:join())
  end)
end

--- A writer that is refused leaves nothing at the server that keeps others out.
local function test_a_refused_lock_leaves_nothing(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    assert(Fs.write(tmp .. "/v/d/x", ""))
    local files = away(volume, tmp .. "/w")
    local fd = assert(files:open(assert(files:find("/d/x")), { reads = true, writes = true, appends = false, empties = false }))
    assert(files:count(fd, 1))
    local id = files:number_of(fd)
    local function goes(level: integer): boolean?
      local got, _, _ = files:lock_database(fd, 0, level)
      return got
    end
    local ended, _, _ = volume.files:lock_database(id, -1000000, 1)
    assert(ended == true and goes(4) == false and goes(0) == true)
    local left, _, _ = volume.files:lock_database(id, -1000000, 0)
    assert(left == true and next(volume.files.database_locks) == nil)
    assert(files:count(fd, -1))
  end)
end

--- The folder of the locks is gone with the volume, and one that a killed program left is no trouble.
local function test_the_locks_leave_nothing(tmp: string)
  local folder = tmp .. "/v.db-locks"
  assert(Fs.mkdirs(folder))
  assert(Fs.write(folder .. "/3-db-shm", "old"))
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    assert(volume.files.beside == assert(sys.realpath(folder)) .. "/" and #assert(Fs.list(folder)) == 0)
    local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true, wal = true }))
    assert(db:exec("CREATE TABLE a (t TEXT)"))
    assert(#assert(Fs.list(folder)) > 0)
  end)
  assert(not assert(Fs.status(folder)).exists)
  -- What is not a folder of this program stays, and the locks are elsewhere.
  assert(Fs.write(folder, "mine"))
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    folder = volume.files.beside!
    local db <close> = assert(Sqlite.open(tmp .. "/v/x.db", { writable = true }))
    assert(db:run("INSERT INTO a VALUES ('one')"))
    assert(#assert(Fs.list(folder)) > 0)
  end)
  assert(not assert(Fs.status(folder)).exists and Fs.read(tmp .. "/v.db-locks") == "mine")
end

--- A program that is given one directory of the volume has all that a disk does there, and nothing of what is beside it.
local function test_a_part_of_a_volume(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(volume: Volume.Open, server: volume_server.Served)
    assert(Fs.mkdirs(tmp .. "/v/d/part/in"))
    assert(Fs.write(tmp .. "/v/d/beside", "secret"))
    assert(Fs.write(tmp .. "/v/d/part/file", "text"))
    local between <close> = ninep_limiter.start(server.socket!.listener.address, { { "/d" }, { "/d/part", "/e" } })
    -- One has the whole by its names, as a program could that looks for more than it was given.
    local all = served_files.at(served_files.of_disk(between.address, sys.getpid(), volume.files.beside!))
    assert(volume_calls.mount(all, tmp .. "/all"))
    assert(volume_calls.bind(tmp .. "/all/d/part", tmp .. "/part"))

    -- Another program uses a database there, and a watch tells of its change.
    do
      local db <close> = assert(Sqlite.open(tmp .. "/v/d/part/in/x.db", { writable = true }))
      assert(db:exec("CREATE TABLE counted (n INTEGER); INSERT INTO counted VALUES (0); CREATE TABLE line (text TEXT)"))
      assert(assert(Child.run({ program, "add", tmp .. "/part/in/x.db", "3" }, { stdout = "null", stderr = "inherit", timeout_ns = LONG })).ok)
      assert(volume_database_play.answer(db, "SELECT n AS t FROM counted") == "3")
    end
    do
      local watch <close> = assert(Watch.open({ tmp .. "/part/file" }))
      assert(Fs.write(tmp .. "/v/d/part/file", "more"))
      assert(#assert(watch:wait(LONG)) > 0)
    end

    -- Nothing else is there, by any call, and the way to the part stays.
    local at = tmp .. "/all"
    local function refuses(what: string, wanted: integer, does: function(): (integer?))
      local errno = does()
      assert(errno == wanted, what .. " " .. tostring(errno))
    end
    assert(assert(Fs.read(at .. "/d/part/file")) == "more")
    local names = assert(sys.readdir(at .. "/d"))
    assert(names["part"] == "dir" and names["beside"] == nil)
    refuses("stat", sys.ENOENT, function(): integer?
      local _, _, errno = sys.stat(at .. "/d/beside")
      return errno
    end)
    refuses("open", sys.ENOENT, function(): integer?
      local _, _, errno = sys.open(at .. "/d/beside", sys.O_RDONLY)
      return errno
    end)
    refuses("write", sys.ENOENT, function(): integer?
      local _, _, errno = sys.open(at .. "/d/beside", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x180)
      return errno
    end)
    refuses("create", sys.ENOENT, function(): integer?
      local _, _, errno = sys.open(at .. "/d/new", sys.O_WRONLY | sys.O_CREAT, 0x180)
      return errno
    end)
    refuses("store", sys.ENOENT, function(): integer?
      return store(all, "/d/new", 0x180, "no", false)
    end)
    refuses("store above", sys.EISDIR, function(): integer?
      return store(all, "/d", 0x180, "no", false)
    end)
    assert(Fs.write(tmp .. "/part/stored", "in the part") and Fs.read(tmp .. "/v/d/part/stored") == "in the part")
    refuses("chmod", sys.ENOENT, function(): integer?
      local _, _, errno = sys.chmod(at .. "/d/beside", 0x1ff)
      return errno
    end)
    refuses("chmod above", sys.EPERM, function(): integer?
      local _, _, errno = sys.chmod(at .. "/d", 0x1ff)
      return errno
    end)
    refuses("mkdir", sys.ENOENT, function(): integer?
      local _, _, errno = sys.mkdir(at .. "/d/new", 0x1ed)
      return errno
    end)
    refuses("mkdir above", sys.EEXIST, function(): integer?
      local _, _, errno = sys.mkdir(at .. "/d", 0x1ed)
      return errno
    end)
    refuses("symlink", sys.ENOENT, function(): integer?
      local _, _, errno = sys.symlink("x", at .. "/d/new")
      return errno
    end)
    refuses("unlink", sys.ENOENT, function(): integer?
      local _, _, errno = sys.unlink(at .. "/d/beside")
      return errno
    end)
    refuses("remove", sys.EPERM, function(): integer?
      local _, _, errno = sys.remove_tree(at .. "/d")
      return errno
    end)
    refuses("remove the part", sys.EPERM, function(): integer?
      local _, _, errno = sys.remove_tree(at .. "/d/part")
      return errno
    end)
    refuses("move in", sys.ENOENT, function(): integer?
      local _, _, errno = sys.rename(at .. "/d/beside", at .. "/d/part/taken")
      return errno
    end)
    refuses("move out", sys.ENOENT, function(): integer?
      local _, _, errno = sys.rename(at .. "/d/part/file", at .. "/d/out")
      return errno
    end)
    refuses("move over", sys.ENOENT, function(): integer?
      local _, _, errno = sys.rename(at .. "/d/part/file", at .. "/d/beside")
      return errno
    end)
    refuses("move the part", sys.EPERM, function(): integer?
      local _, _, errno = sys.rename(at .. "/d/part", at .. "/d/part2")
      return errno
    end)

    -- The numbers of other files say nothing, and one that is moved out has no path any more.
    local beside, above, inside = assert(sys.stat(tmp .. "/v/d/beside")).ino, assert(sys.stat(tmp .. "/v/d")).ino, assert(sys.stat(tmp .. "/v/d/part/file")).ino
    local marks = assert(all:marks({ [beside] = false, [above] = true, [inside] = false, [1 << 40] = false }))
    assert(marks[beside]!.name == "" and marks[beside]!.state == marks[1 << 40]!.state)
    assert(marks[above]!.name == "/d" and marks[above]!.state == "")
    assert(marks[inside]!.name == "/d/part/file" and marks[inside]!.state ~= "")
    local dir = assert(sys.open_dir(at .. "/d/part/in"))
    local fd = assert(sys.open(at .. "/d/part/file", sys.O_RDONLY))
    assert(Fs.rename(tmp .. "/v/d/part/in", tmp .. "/v/d/gone"))
    assert(Fs.rename(tmp .. "/v/d/part/file", tmp .. "/v/d/moved"))
    refuses("a name in a directory that is out", sys.ENOENT, function(): integer?
      local _, _, errno = sys.openat(dir, "x.db", sys.O_RDONLY)
      return errno
    end)
    refuses("a new name there", sys.ENOENT, function(): integer?
      local _, _, errno = sys.mkdirat(dir, "new", 0x1ed)
      return errno
    end)
    assert(sys.pread(fd, 10, 0) == "more")
    assert(sys.close(fd))
    assert(sys.close(dir))
    assert(assert(Fs.read(tmp .. "/v/d/beside")) == "secret")

    -- A part that is gone stays so.
    assert(sys.remove_tree(tmp .. "/v/d/part"))
    refuses("unlink what is gone", sys.ENOENT, function(): integer?
      local _, _, errno = all:unlink("/d/part")
      return errno
    end)
    refuses("rmdir what is gone", sys.ENOENT, function(): integer?
      local _, _, errno = all:rmdir("/d/part")
      return errno
    end)
    assert(all:remove_tree("/d/part"))
    refuses("make it again", sys.EPERM, function(): integer?
      local _, _, errno = all:make("/d/part", "dir", 0x1ed)
      return errno
    end)
    volume_calls.close(all)
    assert(volume_calls.unmount(all))
  end)
end

--- A program writes a file with one message, and all else is as with a temporary file and a rename.
local function test_a_file_is_stored_at_once(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    local files = away(volume, tmp .. "/w")
    -- No single call makes a file, so what is there came by the message alone.
    local asked = 0
    for _, size in ipairs({ 0, 1, 16384, 16385, 100000 }) do
      for _, writes in ipairs({ Fs.write, Fs.save }) do
        asked = asked + 1
        local data = tostring(asked):rep(size):sub(1, size)
        assert(store(files, "/d/one", 0x1a4, data, asked % 2 == 0) == nil)
        assert(assert(Fs.read(tmp .. "/v/d/one")) == data)
        assert(writes(tmp .. "/w/d/two", data, 0x1b6))
        assert(assert(Fs.read(tmp .. "/v/d/two")) == data)
      end
    end
    assert((assert(sys.stat(tmp .. "/v/d/two")).mode & 0xfff) == (0x1b6 & ~0x12))
    assert(table.concat(assert(Fs.list(tmp .. "/v/d")), " ") == "one two", "no temporary file stays")
    -- Who has the file open keeps the old one.
    local open = assert(sys.open(tmp .. "/w/d/two", sys.O_RDONLY))
    assert(Fs.write(tmp .. "/w/d/two", "new"))
    assert(#assert(sys.pread(open, 200000, 0)) == 100000 and Fs.read(tmp .. "/w/d/two") == "new")
    assert(sys.close(open))
    -- One message holds so many bytes and no more, and nothing ends the connection.
    local most = ninep.MSIZE - ninep.STORE_HEAD - #"two"
    for size = most - 1, most + 2 do
      assert(Fs.write(tmp .. "/w/d/two", ("z"):rep(size)))
      assert(assert(sys.stat(tmp .. "/v/d/two")).size == size)
      assert(store(files, "/d/two", 0x180, ("z"):rep(size), false) == (if size > most then sys.EOPNOTSUPP else nil end))
    end
    -- More than one message holds goes by single calls, as a link does, which is replaced and not followed.
    local long = ("y"):rep(ninep.MSIZE)
    assert(Fs.write(tmp .. "/w/d/two", long))
    assert(Fs.read(tmp .. "/v/d/two") == long)
    assert(Fs.symlink("one", tmp .. "/v/d/link"))
    assert(Fs.symlink("d", tmp .. "/v/by"))
    assert(Fs.write(tmp .. "/w/d/link", "not a link"))
    assert(assert(sys.lstat(tmp .. "/v/d/link")).kind == "file" and Fs.read(tmp .. "/v/d/one") ~= "not a link")
    assert(Fs.write(tmp .. "/w/by/three", "through"))
    assert(Fs.read(tmp .. "/v/d/three") == "through")
    for path, errno in pairs({ ["/d"] = sys.EISDIR, ["/none/x"] = sys.ENOENT, ["/d/one/x"] = sys.ENOTDIR, ["/d/"] = sys.ENOTDIR }) do
      local done, why = Fs.write(tmp .. "/w" .. path, "no")
      assert(done == nil and why.errno == errno and tostring(why):find(path, 1, true) ~= nil, path .. ": " .. tostring(why))
    end
  end)
end

--- A connection that was lost is made again for a write too.
local function test_a_file_is_stored_after_a_lost_connection(tmp: string)
  served(tmp, function(volume: Volume.Open, server: volume_server.Served)
    local listens: mut {Poll.Task: boolean} = {}
    for task in pairs(server.server.tasks) do
      listens[task] = true
    end
    local function cut(): integer
      local ended = 0
      for task in pairs(server.server.tasks) do
        if listens[task] == nil then
          task:cancel()
          ended = ended + 1
        end
      end
      return ended
    end
    away(volume, tmp .. "/w")
    for _, writes in ipairs({ Fs.write, Fs.save }) do
      assert(Fs.stat(tmp .. "/w/d"))
      assert(cut() == 1)
      assert(Clock.sleep(Clock.ms(5)))
      assert(writes(tmp .. "/w/d/x", "text"))
      assert(Fs.read(tmp .. "/v/d/x") == "text" and Fs.remove(tmp .. "/v/d/x") ~= nil)
    end
    -- One that ends after the store and before the answer: the file is not stored again, as another program can have taken it.
    local stores = 0
    volume.files.told[#volume.files.told + 1] = function()
      stores = stores + 1
      local _ = cut()
      -- The connection ends first.
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    local done, why = Fs.write(tmp .. "/w/d/x", "text")
    assert(done == nil and why.errno == sys.ECONNRESET, tostring(why))
    assert(stores == 1, tostring(stores))
  end)
end

--- A client of plain 9P2000, as 9front is, makes files on a disk and changes their bits and times.
local function test_a_plain_client_makes_files(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    assert(Fs.chmod(tmp .. "/v/d", 0x1e8))
    local conn <close> = assert(Net.connect(server.socket!.listener.address))
    local frames = ninep.frames()
    local function ask(message: string): ninep.Message
      assert(conn:write(message))
      while true do
        local reply = frames:next(ninep.MSIZE, true)
        assert(reply ~= nil, "the server sent what is no message")
        if reply ~= false then return reply end
        local data, _ = conn:read()
        assert(data ~= nil and data ~= false, "the server ended the connection")
        frames:feed(data)
      end
    end
    local function does(kind: integer, values: {ninep.Value}): ninep.Message
      local reply = ask(ninep.encode(kind, 1, values, true))
      assert(reply.type == kind + 1, ("%d got %d: %s"):format(kind, reply.type, reply:str(1)))
      return reply
    end
    local function refused(words: string, kind: integer, values: {ninep.Value})
      local reply = ask(ninep.encode(kind, 1, values, true))
      assert(reply.type == ninep.Rerror and reply:str(1):find(words, 1, true) ~= nil, ("%d: %s"):format(reply.type, reply:str(1)))
    end
    --- The data of a Twstat that changes what is given alone.
    local function changing(mode: integer?, mtime: integer?, name?: string): string
      return ninep.stat({
        type = 0xffff, dev = 0xffffffff, qid = { type = 0xff, version = 0xffffffff, path = -1 }, mode = mode or 0xffffffff,
        atime = 0xffffffff, mtime = mtime or 0xffffffff, length = -1, name = name or "", uid = "", gid = "", muid = "",
      })
    end
    local function at_d(fid: integer)
      assert(#ask(ninep.walk(1, 0, fid, { "d" })).qids == 1)
    end
    local _ = does(ninep.Tversion, { 65536, ninep.PLAIN })
    local _ = does(ninep.Tattach, { 0, ninep.NOFID, "glenda", "" })
    at_d(1)
    local _ = does(ninep.Tcreate, { 1, "new", 0x1b6, 1 })
    assert(does(ninep.Twrite, { 1, 0, "text" }):int(1) == 4)
    refused("Bad file descriptor", ninep.Tread, { 1, 0, 4 })
    -- The fid stands for the file, and its bits are no more than those of the directory.
    local stat = assert(ninep.stats(does(ninep.Tstat, { 1 }):str(1)))[1]!
    assert(stat.name == "new" and stat.mode == 0x1a0 and stat.length == 4, ("%s %o"):format(stat.name, stat.mode))
    local _ = does(ninep.Tclunk, { 1 })
    assert(Fs.read(tmp .. "/v/d/new") == "text")
    at_d(1)
    refused("File exists", ninep.Tcreate, { 1, "new", 0x1b6, 1 })
    refused("close", ninep.Tcreate, { 1, "gone", 0x1b6, 1 | ninep.ORCLOSE })
    refused("permission bits", ninep.Tcreate, { 1, "log", ninep.DMAPPEND | 0x1b6, 1 })
    refused("Invalid argument", ninep.Tcreate, { 1, "a/b", 0x1b6, 1 })
    assert(Fs.stat(tmp .. "/v/d/gone") == nil and Fs.stat(tmp .. "/v/d/log") == nil)
    local _ = does(ninep.Tcreate, { 1, "sub", ninep.DMDIR | 0x1ff, 0 })
    assert((assert(Fs.stat(tmp .. "/v/d/sub")).mode & 0x1ff) == 0x1e8)
    assert(#ask(ninep.walk(1, 0, 2, { "d", "new" })).qids == 2)
    local _ = does(ninep.Twstat, { 2, changing(0x180, 5) })
    local made = assert(Fs.stat(tmp .. "/v/d/new"))
    assert((made.mode & 0x1ff) == 0x180 and (made.mtime * 1000000000) == 5000000000, ("%o %d"):format(made.mode, (made.mtime * 1000000000)))
    -- All of a Twstat is done, or nothing.
    refused("one of these at a time", ninep.Twstat, { 2, changing(0x1ff, nil, "other") })
    refused("permission bits", ninep.Twstat, { 2, changing(ninep.DMDIR | 0x1ff, nil) })
    refused("permission bits", ninep.Twstat, { 1, changing(0x1ff, nil) })
    assert((assert(Fs.stat(tmp .. "/v/d/new")).mode & 0x1ff) == 0x180)
    local _ = does(ninep.Topen, { 2, 0 })
    local _ = does(ninep.Twstat, { 2, changing(nil, 7) })
    assert(assert(Fs.stat(tmp .. "/v/d/new")).mtime == 7)
    local _ = does(ninep.Twstat, { 2, changing(0x1a4, nil) })
    assert((assert(Fs.stat(tmp .. "/v/d/new")).mode & 0x1ff) == 0x1a4)
    local _ = does(ninep.Twstat, { 1, changing(ninep.DMDIR | 0x1c0, nil) })
    assert((assert(Fs.stat(tmp .. "/v/d/sub")).mode & 0x1ff) == 0x1c0)
    -- A file keeps the bits to run it, and is open as the client asks.
    at_d(3)
    local _ = does(ninep.Tcreate, { 3, "run", 0x1ff, 0 })
    refused("Bad file descriptor", ninep.Twrite, { 3, 0, "text" })
    assert((assert(Fs.stat(tmp .. "/v/d/run")).mode & 0x1ff) == 0x1e9)
    at_d(4)
    local _ = does(ninep.Tcreate, { 4, "both", 0x1b6, 2 })
    local _ = does(ninep.Twrite, { 4, 0, "text" })
    assert(does(ninep.Tread, { 4, 0, 10 }):str(1) == "text")
  end)
end

--- SQLite's calls wait for no task, so they do not go by the connection on which a task can be part way through a message.
local function test_a_database_is_used_while_tasks_write_long_files(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_database_fake"))
  served(tmp, function(_: Volume.Open, _: volume_server.Served)
    local _ = run({ program, "beside", "x.db" }, tmp .. "/v/d", "")
  end)
end

--- Another client than cosmic's, such as Linux's, sends the same messages, and gets the errnos of Linux.
local function test_the_messages_of_9p2000_l(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    assert(Fs.symlink("d", tmp .. "/v/link"))
    local conn <close> = assert(Net.connect(server.socket!.listener.address))
    local frames = ninep.frames()
    local function ask(message: string): ninep.Message
      assert(conn:write(message))
      while true do
        local reply = frames:next(ninep.MSIZE)
        assert(reply ~= nil, "the server sent what is no message")
        if reply ~= false then return reply end
        local data, _ = conn:read()
        assert(data ~= nil and data ~= false, "the server ended the connection")
        frames:feed(data)
      end
    end
    local function does(kind: integer, values: {ninep.Value}): ninep.Message
      local reply = ask(ninep.encode(kind, 1, values))
      assert(reply.type == kind + 1, ("the type %d, with %d"):format(reply.type, reply:int(1)))
      return reply
    end
    local function refused(errno: integer, kind: integer, values: {ninep.Value})
      local reply = ask(ninep.encode(kind, 1, values))
      assert(reply.type == ninep.Rlerror and reply:int(1) == errno, ("the type %d, with %d"):format(reply.type, reply:int(1)))
    end
    local _ = does(ninep.Tversion, { 65536, ninep.VERSION })
    local _ = does(ninep.Tattach, { 0, ninep.NOFID, "", "", 0 })
    -- The second wait for a change has no tag of its own.
    local _ = does(ninep.Tnews, { 0 })
    assert(conn:write(ninep.encode(ninep.Tnews, 7, { 0 })))
    local again = ask(ninep.encode(ninep.Tnews, 7, { 0 }))
    assert(again.type == ninep.Rlerror and again:int(1) == 22)
    assert(ask(ninep.encode(ninep.Tflush, 2, { 7 })).tag == 7 and ask("").type == ninep.Rflush)
    assert(ask(ninep.encode(ninep.Tmarks, 1, { 0, string.pack("<i8B", 1, 0) })).tag == 1)
    local walked = ask(ninep.walk(1, 0, 1, { "link" }))
    assert(walked.qids[1]!.type == ninep.QTSYMLINK)
    assert(does(ninep.Tgetattr, { 1, ninep.GETATTR_BASIC }):int(5) == (ninep.S_IFLNK | 0x1ff))
    assert(does(ninep.Treadlink, { 1 }):str(1) == "d")
    refused(40, ninep.Tlopen, { 1, 0 })
    assert(#ask(ninep.walk(1, 0, 2, { "link", "x" })).qids == 1)
    refused(22, ninep.Treadlink, { 0 })
    local _ = does(ninep.Tmkdir, { 0, "m", 0x1c0, 0 })
    refused(21, ninep.Tunlinkat, { 0, "m", 0 })
    refused(20, ninep.Tunlinkat, { 0, "link", ninep.REMOVE_DIR })
    local _ = does(ninep.Tunlinkat, { 0, "m", ninep.REMOVE_DIR })
    local _ = does(ninep.Tsymlink, { 0, "two", "d/none", 0 })
    refused(17, ninep.Tlcreate, { 0, "two", 1 | ninep.O_EXCL, 0x180, 0 })
    refused(40, ninep.Tlcreate, { 0, "two", 1, 0x180, 0 })
    refused(22, ninep.Tlcreate, { 0, "a/b", 1, 0x180, 0 })
    refused(40, ninep.Tstore, { 0, "two", 0x180, 0, "text" })
    refused(22, ninep.Tstore, { 0, "a/b", 0x180, 0, "text" })
    local _ = does(ninep.Tstore, { 0, "stored", 0x180, ninep.STORE_KEPT, "text" })
    assert(Fs.read(tmp .. "/v/stored") == "text")
    assert(Fs.remove(tmp .. "/v/stored"))
    -- The fid of the directory then stands for the file.
    assert(#ask(ninep.walk(1, 0, 3, {})).qids == 0)
    local _ = does(ninep.Tlcreate, { 3, "new", ninep.O_WRONLY, 0x180, 0 })
    assert(does(ninep.Twrite, { 3, 0, "text" }):int(1) == 4)
    refused(9, ninep.Tread, { 3, 0, 4 })
    refused(1, ninep.Tsetattr, { 3, ninep.SET_UID, 0, sys.geteuid() + 1, 0, 0, 0, 0, 0, 0 })
    local _ = does(ninep.Tsetattr, { 3, ninep.SET_MODE | ninep.SET_SIZE | ninep.SET_MTIME | ninep.SET_MTIME_GIVEN, 0x1a4, 0, 0, 2, 0, 0, 5, 6 })
    local _ = does(ninep.Tfsync, { 3 })
    -- The lock is that of the open file, whoever the message names, and only whole files and SQLite's bytes have one.
    assert(#ask(ninep.walk(1, 0, 5, { "new" })).qids == 1)
    refused(9, ninep.Tlock, { 5, ninep.LOCK_SHARED, 0, 0, 0, 1, "" })
    local _ = does(ninep.Tlopen, { 5, ninep.O_RDWR })
    assert(does(ninep.Tlock, { 3, ninep.LOCK_EXCLUSIVE, 0, 0, 0, 1, "" }):int(1) == ninep.LOCK_DONE)
    assert(does(ninep.Tlock, { 5, ninep.LOCK_SHARED, 0, 0, 0, 1, "" }):int(1) == ninep.LOCK_BLOCKED)
    refused(22, ninep.Tlock, { 5, ninep.LOCK_SHARED, 0, 1, 1, 1, "" })
    refused(22, ninep.Tlock, { 5, 9, 0, 0, 0, 1, "" })
    local function goes(fid: integer, level: integer): integer
      local range = ninep.DATABASE[level]!
      return does(ninep.Tlock, { fid, range.kind, 0, range.start, range.length, 1, "" }):int(1)
    end
    local reserved = ninep.DATABASE[2]!
    local function told(): integer
      return does(ninep.Tgetlock, { 5, reserved.kind, reserved.start, reserved.length, 1, "" }):int(1)
    end
    assert(goes(5, 1) == ninep.LOCK_DONE and goes(3, 1) == ninep.LOCK_DONE and told() == ninep.LOCK_NONE)
    assert(goes(3, 2) == ninep.LOCK_DONE and goes(5, 2) == ninep.LOCK_BLOCKED and told() == ninep.LOCK_EXCLUSIVE)
    assert(goes(3, 4) == ninep.LOCK_BLOCKED and goes(5, 0) == ninep.LOCK_DONE)
    -- No reader comes in before the one that waits.
    assert(goes(5, 1) == ninep.LOCK_BLOCKED and goes(3, 4) == ninep.LOCK_DONE and goes(3, 1) == ninep.LOCK_DONE)
    assert(goes(5, 1) == ninep.LOCK_DONE and told() == ninep.LOCK_NONE)
    local _ = does(ninep.Tclunk, { 5 })
    assert(goes(3, 4) == ninep.LOCK_DONE)
    for part = 0, 1 do
      for _, fid in ipairs({ 3, 5 }) do
        if fid == 5 then
          local _ = ask(ninep.walk(1, 0, 5, { "new" }))
          local _ = does(ninep.Tlopen, { 5, ninep.O_RDWR })
        end
        local function goes_to(kind: integer): integer
          return does(ninep.Tlock, { fid, kind, 0, ninep.LOG + part, 1, 1, "" }):int(1)
        end
        assert(goes_to(ninep.LOCK_EXCLUSIVE) == if fid == 3 then ninep.LOCK_DONE else ninep.LOCK_BLOCKED end)
        if fid == 5 then
          assert(goes_to(ninep.LOCK_NONE) == ninep.LOCK_DONE and goes_to(ninep.LOCK_EXCLUSIVE) == ninep.LOCK_BLOCKED)
          local _ = does(ninep.Tclunk, { 5 })
        end
      end
    end
    refused(22, ninep.Tlock, { 3, ninep.LOCK_SHARED, 0, ninep.LOG, 1, 1, "" })
    local st = assert(sys.stat(tmp .. "/v/new"))
    assert(Fs.read(tmp .. "/v/new") == "te" and (st.mode & 0xfff) == 0x1a4 and st.mtime == 5 and st.mtime_ns == 6)
    -- Linux truncates by a path so, and keeps the fid of a file that it moves.
    assert(#ask(ninep.walk(1, 0, 4, { "new" })).qids == 1)
    local _ = does(ninep.Tsetattr, { 4, ninep.SET_SIZE, 0, 0, 0, 1, 0, 0, 0, 0 })
    local _ = does(ninep.Trenameat, { 0, "new", 0, "newer" })
    assert(does(ninep.Tgetattr, { 4, ninep.GETATTR_BASIC }):int(10) == 1)
    local _ = does(ninep.Trenameat, { 0, "newer", 0, "new" })
    local _ = does(ninep.Tlopen, { 0, ninep.O_DIRECTORY })
    assert(does(ninep.Treaddir, { 0, math.maxinteger, 4096 }):str(1) == "")
    local kinds: mut {string} = {}
    for _, entry in ipairs(assert(ninep.entries(does(ninep.Treaddir, { 0, 0, 4096 }):str(1)))) do
      kinds[#kinds + 1] = ("%s %d"):format(entry.name, entry.type)
    end
    assert(table.concat(kinds, ",") == "d 4,link 10,new 8,two 10", table.concat(kinds, ","))
    -- This one ends with the connection.
    assert(conn:write(ninep.encode(ninep.Tnews, 7, { 0 })))
  end)
end
