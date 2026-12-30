--- A volume that a program serves as a disk at a socket: its messages, its sessions, and children that use it.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local type Failure = require("cosmic.failure")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local disk_server = require("internal.cosmic.disk_server")
local ninep = require("internal.cosmic.ninep")
local ninep_fixture = require("internal.build.ninep_fixture")
local remote_files = require("internal.cosmic.remote_files")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local volume_calls = require("internal.cosmic.volume_calls")
local _ = require("internal.build.disk_child_fake")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)

--- What a test has while a volume in memory is served.
local record Serving
  --- The socket of the disk.
  socket: string
  --- Where this program sees the volume itself. It must not use the disk, as it serves the disk.
  direct: string
  --- Where the disk is mounted, for children alone.
  disk: string
end

--- Serves a volume at a socket, in a task of [`Poll.run`], while `body` runs: one in memory, or in a file where `in_file`.
local function serving(tmp: string, body: function(Serving), in_file?: boolean)
  unix_socket.skip_if_refused(tmp)
  -- A socket's path has at most about 100 bytes, which the directory of a test may pass.
  local folder = assert(Fs.mkdtemp("cosmic-disk-"))
  Poll.run(function()
    local volume <close> = if in_file == true then assert(Volume.open(tmp .. "/volume.db")) else assert(Volume.memory()) end
    assert(volume:mount(tmp .. "/direct"))
    local listener = assert(Net.listen(Net.unix(folder .. "/disk.sock")))
    local served <close> = disk_server.serve(volume.files, listener)
    local remote = remote_files.at(remote_files.served(listener.address))
    assert(Fs.mkdirs(tmp .. "/n"))
    local mounted, why = volume_calls.mount(remote, tmp .. "/n")
    assert(mounted, why)
    body({ socket = folder .. "/disk.sock", direct = tmp .. "/direct", disk = tmp .. "/n" })
    local _ = volume_calls.unmount(remote)
    assert(not served.closed)
  end)
  assert(Fs.remove_tree(folder))
end

--- Returns the errno, of this system, of the reply `message`; 0 where it is no error.
local function errno_of(message: ninep.Message): integer
  if message.type ~= ninep.Rlerror then return 0 end
  return ninep.from_linux(message:int(1))
end

--- SQLite's lock bytes, as its unix VFS takes them.
local PENDING <const> = 0x40000000
local RESERVED <const> = PENDING + 1
local SHARED_FIRST <const> = PENDING + 2
local SHARED_SIZE <const> = 510

--- Takes the lock of `lock_type` on `length` bytes at `start` of the open fid 1 for `owner`; true if it was given.
local function locked(conn: Net.Conn, lock_type: integer, start: integer, length: integer, owner: integer): boolean
  local reply = ninep_fixture.ask(conn, ninep.Tlock, { 1, lock_type, 0, start, length, owner, "" })
  assert(reply.type == ninep.Rlock, tostring(errno_of(reply)))
  return reply:int(1) == ninep.LOCK_SUCCESS
end

--- Walks the fid 1 to `name` on `conn` and opens it to read and write.
local function opened(conn: Net.Conn, name: string)
  assert(ninep_fixture.walk(conn, { name }).type == ninep.Rwalk)
  local reply = ninep_fixture.ask(conn, ninep.Tlopen, { 1, ninep.O_RDWR })
  assert(reply.type == ninep.Rlopen, tostring(errno_of(reply)))
end

local function test_a_session_says_its_version_and_refuses_what_it_does_not_know(tmp: string)
  serving(tmp, function(at: Serving)
    local conn <close> = assert(Net.connect(Net.unix(at.socket)))
    assert(ninep_fixture.ask(conn, ninep.Tversion, { ninep.MSIZE, "9P2000" }):str(2) == "unknown")
    local small = ninep_fixture.ask(conn, ninep.Tversion, { 512, ninep.VERSION })
    assert(small:int(1) == 512 and small:str(2) == "unknown", "a message too small for a walk was agreed to")
    assert(ninep_fixture.ask(conn, ninep.Tattach, { 0, ninep.NOFID, "", "", 0 }).type == ninep.Rlerror)
    ninep_fixture.attach(conn)
    -- Tauth: this disk has no authentication.
    assert(ninep_fixture.ask(conn, ninep.Tauth, { 2, "", "", 0 }).type == ninep.Rlerror)
    assert(errno_of(ninep_fixture.walk(conn, { "nothing" })) == sys.ENOENT)
    local xattr = ninep_fixture.ask(conn, ninep.Txattrwalk, { 0, 1, "cosmic.disk" })
    assert(xattr.type == ninep.Rxattrwalk, tostring(errno_of(xattr)))
  end)
end

--- A step of a walk has no slash and no NUL, and a name that is made has none and is not "." or "..". The parent of a
--- directory at the top is the root.
local function test_a_name_is_one_step(tmp: string)
  serving(tmp, function(at: Serving)
    local conn <close> = assert(Net.connect(Net.unix(at.socket)))
    ninep_fixture.attach(conn)
    assert(errno_of(ninep_fixture.walk(conn, { "a/b" })) == sys.EINVAL)
    assert(errno_of(ninep_fixture.walk(conn, { "a\0b" })) == sys.EINVAL)
    for _, name in ipairs({ "..", ".", "", "x/y" }) do
      assert(errno_of(ninep_fixture.ask(conn, ninep.Tmkdir, { 0, name, 0x1ed, 0 })) == sys.EINVAL, name)
    end
    assert(ninep_fixture.ask(conn, ninep.Tmkdir, { 0, "d", 0x1ed, 0 }).type == ninep.Rmkdir)
    local up = ninep_fixture.walk(conn, { "d", ".." })
    assert(up.type == ninep.Rwalk and #up.qids == 2, tostring(errno_of(up)))
    local root = ninep.attr(ninep_fixture.ask(conn, ninep.Tgetattr, { 0, ninep.GETATTR_ALL }))
    local there = ninep.attr(ninep_fixture.ask(conn, ninep.Tgetattr, { 1, ninep.GETATTR_ALL }))
    assert(there.qid.path == root.qid.path, "the parent of /d is not the root")
  end)
end

--- The locks of a session go when its connection ends, also where its program did not let go of them.
local function test_a_session_lets_go_of_its_locks_when_it_ends(tmp: string)
  serving(tmp, function(at: Serving)
    assert(Fs.write(at.direct .. "/f", ""))
    local other <close> = assert(Net.connect(Net.unix(at.socket)))
    ninep_fixture.attach(other)
    opened(other, "f")
    do
      local first <close> = assert(Net.connect(Net.unix(at.socket)))
      ninep_fixture.attach(first)
      opened(first, "f")
      assert(locked(first, ninep.WRLCK, 0, 0, 1))
      assert(not locked(other, ninep.WRLCK, 0, 0, 1))
      assert(locked(first, ninep.WRLCK, SHARED_FIRST, SHARED_SIZE, 7))
      assert(not locked(other, ninep.RDLCK, SHARED_FIRST, SHARED_SIZE, 7))
    end
    -- The server learns of the end in its own task.
    local deadline = Clock.monotonic_ns() + LONG
    while not locked(other, ninep.WRLCK, 0, 0, 1) do
      assert(Clock.monotonic_ns() < deadline, "the lock was never let go")
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(locked(other, ninep.RDLCK, SHARED_FIRST, SHARED_SIZE, 7))
  end)
end

local function test_a_child_makes_moves_and_writes_at_an_offset(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local ran = assert(Child.run({ program, "files", at.disk }, { stdout = "capture", timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "b: hello WORLD\n", ran.stdout)
    assert(Fs.read(at.direct .. "/d/b") == "hello WORLD")
    assert(Fs.stat(at.direct .. "/d/a") == nil and Fs.stat(at.direct .. "/d/c") == nil)
    assert((assert(Fs.stat(at.direct .. "/d/b")).mode & 0xfff) == 0x180)
  end)
end

--- SQLite keeps a database on the disk, with its journal, and two programs take turns at it.
local function test_children_write_a_database_on_the_disk(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    for i, want in ipairs({ "20\n", "40\n" }) do
      local ran = assert(Child.run({ program, "sql", at.disk .. "/t.db", "20" }, { stdout = "capture", timeout_ns = LONG }))
      assert(ran.ok, tostring(i) .. ": " .. tostring(ran.stderr))
      assert(ran.stdout == want, ran.stdout)
    end
    local db <close> = assert(Sqlite.open(at.direct .. "/t.db"))
    assert(assert(db:one("SELECT count(*) FROM t")):integer(1) == 40)
  end)
end

--- An flock that a child holds stops another child, until the holder is killed.
local function test_a_flock_goes_with_its_holder(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local function try(): string
      local ran = assert(Child.run({ program, "try", at.disk .. "/lock" }, { stdout = "capture", timeout_ns = LONG }))
      assert(ran.ok, tostring(ran.stderr))
      return ran.stdout!
    end
    local holder <close> = assert(Child.start({ program, "hold", at.disk .. "/lock" }, { stdout = "stream", timeout_ns = LONG }))
    local said = Stream.lines(assert(holder.stdout_stream)):next()
    assert(said == "held", tostring(said))
    local refused = try()
    assert(refused == "ETIMEDOUT\n" or refused == "EWOULDBLOCK\n" or refused == "EAGAIN\n", refused)
    assert(holder:stop(sys.SIGKILL))
    local _, _ = holder:wait()
    local deadline = Clock.monotonic_ns() + LONG
    while try() ~= "held\n" do
      assert(Clock.monotonic_ns() < deadline, "the lock went not with its holder")
    end
  end)
end

--- A child that watches a file of the disk hears of a change that the server's program makes, and of one that another
--- child makes through the disk.
local function test_a_watch_hears_each_change_of_the_disk(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    assert(Fs.write(at.direct .. "/watched", "first"))
    local watcher <close> = assert(Child.start({ program, "watch", at.disk .. "/watched", "2" }, { stdout = "stream", timeout_ns = LONG }))
    local lines = Stream.lines(assert(watcher.stdout_stream))
    assert(lines:next() == "watching")
    assert(Fs.write(at.direct .. "/watched", "by the server"))
    local first = lines:next()
    assert(first == "changed " .. at.disk .. "/watched", tostring(first))
    local ran = assert(Child.run({ program, "write", at.disk .. "/watched", "by a child" }, { timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    local second = lines:next()
    assert(second == "changed " .. at.disk .. "/watched", tostring(second))
    local ended = assert(watcher:wait())
    assert(ended.code == 0, tostring(ended.code))
  end)
end

--- Two children write one database on the disk at the same time, and each waits for the other's transactions.
local function two_children_write_a_database_at_once(tmp: string, in_file: boolean)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local one <close> = assert(Child.start({ program, "sql", at.disk .. "/t.db", "50" }, { stdout = "capture", timeout_ns = LONG }))
    local other <close> = assert(Child.start({ program, "sql", at.disk .. "/t.db", "50" }, { stdout = "capture", timeout_ns = LONG }))
    for _, child in ipairs({ one, other }) do
      local ended = assert(child:wait())
      assert(ended.code == 0, tostring(ended.code))
    end
    local db <close> = assert(Sqlite.open(at.direct .. "/t.db"))
    assert(assert(db:one("SELECT count(*) FROM t")):integer(1) == 100)
    assert(assert(db:one("PRAGMA integrity_check")):text(1) == "ok")
  end, in_file)
end

local function test_two_children_write_a_database_at_once(tmp: string)
  two_children_write_a_database_at_once(tmp, false)
end

local function test_two_children_write_a_database_at_once_in_a_volume_file(tmp: string)
  two_children_write_a_database_at_once(tmp, true)
end

--- A child killed in a transaction leaves a hot journal and its locks; the next program rolls the journal back.
local function a_killed_writer_leaves_a_journal_that_is_rolled_back(tmp: string, in_file: boolean)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local first = assert(Child.run({ program, "sql", at.disk .. "/t.db", "3" }, { stdout = "capture", timeout_ns = LONG }))
    assert(first.ok, tostring(first.stderr))
    local writer <close> = assert(Child.start({ program, "midway", at.disk .. "/t.db" }, { stdout = "stream", timeout_ns = LONG }))
    local said = Stream.lines(assert(writer.stdout_stream)):next()
    assert(said == "midway", tostring(said))
    assert((assert(Fs.stat(at.direct .. "/t.db-journal"))).size > 0, "the journal is not hot")
    assert(writer:stop(sys.SIGKILL))
    local _, _ = writer:wait()
    local after = assert(Child.run({ program, "sql", at.disk .. "/t.db", "1" }, { stdout = "capture", timeout_ns = LONG }))
    assert(after.ok, tostring(after.stderr))
    assert(after.stdout == "4\n", after.stdout)
    local db <close> = assert(Sqlite.open(at.direct .. "/t.db"))
    assert(assert(db:one("PRAGMA integrity_check")):text(1) == "ok")
  end, in_file)
end

local function test_a_killed_writer_leaves_a_journal_that_is_rolled_back(tmp: string)
  a_killed_writer_leaves_a_journal_that_is_rolled_back(tmp, false)
end

local function test_a_killed_writer_leaves_a_journal_that_is_rolled_back_in_a_volume_file(tmp: string)
  a_killed_writer_leaves_a_journal_that_is_rolled_back(tmp, true)
end

--- A write-ahead log needs memory that the readers share, which no socket carries: SQLite takes one with an exclusive
--- lock, and keeps its journal without.
local function test_a_write_ahead_log_needs_an_exclusive_lock(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local alone = assert(Child.run({ program, "wal", at.disk .. "/w.db" }, { stdout = "capture", timeout_ns = LONG }))
    assert(alone.ok, tostring(alone.stderr))
    assert(alone.stdout == "wal 1\n", alone.stdout)
    local shared = assert(Child.run({ program, "shared-wal", at.disk .. "/s.db" }, { stdout = "capture", timeout_ns = LONG }))
    assert(shared.ok, tostring(shared.stderr))
    assert(shared.stdout == "delete 1\n", shared.stdout)
  end)
end

--- The program that serves the disk writes a database through its own mount while a child writes it through the disk.
--- It never waits for a lock within SQLite, which would stop the server too, but in a wait of [`Poll.run`].
local function the_server_and_a_child_write_a_database_at_once(tmp: string, in_file: boolean)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(at: Serving)
    local made = assert(Child.run({ program, "sql", at.disk .. "/t.db", "0" }, { stdout = "capture", timeout_ns = LONG }))
    assert(made.ok, tostring(made.stderr))
    local child <close> = assert(Child.start({ program, "sql", at.disk .. "/t.db", "50" }, { stdout = "capture", timeout_ns = LONG }))
    local db <close> = assert(Sqlite.open(at.direct .. "/t.db", { writable = true }))
    db:busy_timeout(0)
    local wrote = 0
    local deadline = Clock.monotonic_ns() + LONG
    while wrote < 50 do
      assert(Clock.monotonic_ns() < deadline, "the server's program never had the database")
      local done, _ = db:transact(function(): (true) | (nil, Failure)
        return db:exec("INSERT INTO t VALUES (-1)")
      end)
      if done then wrote = wrote + 1 else assert(Clock.sleep(Clock.ms(1))) end
    end
    local ended = assert(child:wait())
    assert(ended.code == 0, tostring(ended.code) .. " " .. tostring(ended.stderr))
    assert(assert(db:one("SELECT count(*) FROM t")):integer(1) == 100)
    assert(assert(db:one("PRAGMA integrity_check")):text(1) == "ok")
  end, in_file)
end

local function test_the_server_and_a_child_write_a_database_at_once(tmp: string)
  the_server_and_a_child_write_a_database_at_once(tmp, false)
end

local function test_the_server_and_a_child_write_a_database_at_once_in_a_volume_file(tmp: string)
  the_server_and_a_child_write_a_database_at_once(tmp, true)
end

--- A lock that a session takes over the disk holds against SQLite in the server's own program, and goes with the session.
local function a_session_lock_holds_against_the_server(tmp: string, in_file: boolean)
  serving(tmp, function(at: Serving)
    do
      local db <close> = assert(Sqlite.open(at.direct .. "/t.db", { writable = true }))
      assert(db:exec("CREATE TABLE t (n INTEGER)"))
    end
    local db <close> = assert(Sqlite.open(at.direct .. "/t.db", { writable = true }))
    db:busy_timeout(0)
    do
      local conn <close> = assert(Net.connect(Net.unix(at.socket)))
      ninep_fixture.attach(conn)
      opened(conn, "t.db")
      assert(locked(conn, ninep.RDLCK, SHARED_FIRST, SHARED_SIZE, 9))
      assert(locked(conn, ninep.WRLCK, RESERVED, 1, 9))
      -- Another owner asks whether RESERVED is held.
      local asked = ninep_fixture.ask(conn, ninep.Tgetlock, { 1, ninep.WRLCK, RESERVED, 1, 0x7ffffffe, "" })
      assert(asked.type == ninep.Rgetlock and asked:int(1) == ninep.WRLCK, tostring(errno_of(asked)))
      local taken, why = db:exec("BEGIN IMMEDIATE")
      assert(not taken, "the server's program wrote while a session held RESERVED")
      assert(tostring(why):find("locked", 1, true) ~= nil or tostring(why):find("busy", 1, true) ~= nil, tostring(why))
    end
    local deadline = Clock.monotonic_ns() + LONG
    while not db:exec("BEGIN IMMEDIATE") do
      assert(Clock.monotonic_ns() < deadline, "the session's lock stayed")
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(db:exec("COMMIT"))
  end, in_file)
end

local function test_a_session_lock_holds_against_the_server(tmp: string)
  a_session_lock_holds_against_the_server(tmp, false)
end

local function test_a_session_lock_holds_against_the_server_in_a_volume_file(tmp: string)
  a_session_lock_holds_against_the_server(tmp, true)
end
