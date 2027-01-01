--- A volume that one program serves to others ([`./internal/cosmic/volume_server.tl`]). cosmic/volume_fuzz_test.tl holds
--- each call of a program that has it to those of a real directory.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local type FileTree = require("internal.cosmic.file_tree")
local Fs = require("cosmic.fs")
local type MountedFiles = require("internal.cosmic.mounted_files")
local ninep = require("internal.cosmic.ninep")
local ninep_server = require("internal.cosmic.ninep_server")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local served_files = require("internal.cosmic.served_files")
local Socket = require("internal.cosmic.socket")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local volume_calls = require("internal.cosmic.volume_calls")
local volume_server = require("internal.cosmic.volume_server")
local volume_tree = require("internal.cosmic.volume_tree")

Test.policy{ loopback = { "127.0.0.1" } }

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
    local files = served_files.at(served_files.of_disk(address, 0))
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
    assert(files:make(deep .. "/missing/new", "file", 0x180) == nil and files:make(deep .. "/missing/new", "dir", 0x1c0) == nil)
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
    local conn <close> = assert(Net.connect(server.socket.listener.address))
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

--- A lock that holds for one program alone is none, so it is refused.
local function test_a_lock_is_refused(tmp: string)
  served(tmp, function(volume: Volume.Open, _: volume_server.Served)
    away(volume, tmp .. "/w")
    local fd = assert(sys.open(tmp .. "/w/lock", sys.O_RDWR | sys.O_CREAT, 0x180))
    local locked, _, errno = sys.flock(fd, "exclusive", 0)
    assert(not locked and errno == sys.EOPNOTSUPP)
    assert(sys.close(fd))
    -- The program that serves it has locks.
    local own = assert(sys.open(tmp .. "/v/lock", sys.O_RDWR))
    assert(sys.flock(own, "exclusive", 0))
    assert(sys.close(own))
  end)
end

--- Another client than cosmic's, such as Linux's, sends the same messages, and gets the errnos of Linux.
local function test_the_messages_of_9p2000_l(tmp: string)
  served(tmp, function(_: Volume.Open, server: volume_server.Served)
    assert(Fs.symlink("d", tmp .. "/v/link"))
    local conn <close> = assert(Net.connect(server.socket.listener.address))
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
    -- The fid of the directory then stands for the file.
    assert(#ask(ninep.walk(1, 0, 3, {})).qids == 0)
    local _ = does(ninep.Tlcreate, { 3, "new", ninep.O_WRONLY, 0x180, 0 })
    assert(does(ninep.Twrite, { 3, 0, "text" }):int(1) == 4)
    refused(9, ninep.Tread, { 3, 0, 4 })
    refused(1, ninep.Tsetattr, { 3, ninep.SET_UID, 0, sys.geteuid() + 1, 0, 0, 0, 0, 0, 0 })
    local _ = does(ninep.Tsetattr, { 3, ninep.SET_MODE | ninep.SET_SIZE | ninep.SET_MTIME | ninep.SET_MTIME_GIVEN, 0x1a4, 0, 0, 2, 0, 0, 5, 6 })
    local _ = does(ninep.Tfsync, { 3 })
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
  end)
end
