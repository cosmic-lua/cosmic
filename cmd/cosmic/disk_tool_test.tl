--- `cosmic disk`: a volume served as a disk at a socket, until its input ends.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local ninep = require("internal.cosmic.ninep")
local ninep_fixture = require("internal.build.ninep_fixture")
local remote_files = require("internal.cosmic.remote_files")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local volume_calls = require("internal.cosmic.volume_calls")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(60)

--- The errno EIO, on Linux and macOS.
local EIO <const> = 5

--- The byte PENDING of SQLite's unix VFS.
local PENDING <const> = 0x40000000

--- A disk of its own prints where it listens, serves the volume there, and ends with its input, taking its socket.
local function test_a_disk_serves_its_volume_until_its_input_ends(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local started = Test.cosmic({ "disk", tmp .. "/notes.db" }, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = LONG })
  local disk <close> = assert(Child.start(started.argv, started.options))
  local at = Stream.lines(assert(disk.stdout_stream)):next()
  assert(at ~= nil and at ~= false and at:sub(1, 1) == "/", tostring(at))
  Poll.run(function()
    local conn <close> = assert(Net.connect(Net.unix(at)))
    assert(ninep_fixture.ask(conn, ninep.Tversion, { ninep.MSIZE, ninep.VERSION }):str(2) == ninep.VERSION)
    assert(ninep_fixture.ask(conn, ninep.Tattach, { 0, ninep.NOFID, "", "", 0 }).type == ninep.Rattach)
    assert(ninep_fixture.walk(conn, {}).type == ninep.Rwalk)
    local made = ninep_fixture.ask(conn, ninep.Tlcreate, { 1, "note", ninep.O_WRONLY, 420, 0 })
    assert(made.type == ninep.Rlcreate, tostring(made.type))
    assert(ninep_fixture.ask(conn, ninep.Twrite, { 1, 0, "kept" }):int(1) == 4)
    -- SQLite's lock, which the disk holds beside the volume, also with no volume mounted.
    local pending = ninep_fixture.ask(conn, ninep.Tlock, { 1, ninep.RDLCK, 0, PENDING, 1, 7, "t" })
    assert(pending.type == ninep.Rlock and pending:int(1) == ninep.LOCK_SUCCESS, tostring(pending:int(1)))
    -- From EXCLUSIVE, SQLite steps down to SHARED in two messages. Between them, the owner still has RESERVED.
    local function lock(kind: integer, start: integer, length: integer, owner: integer): integer
      return ninep_fixture.ask(conn, ninep.Tlock, { 1, kind, 0, start, length, owner, "t" }):int(1)
    end
    local shared = PENDING + 2
    assert(lock(ninep.RDLCK, shared, 510, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.UNLCK, PENDING, 1, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, PENDING + 1, 1, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, PENDING, 1, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, shared, 510, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.RDLCK, shared, 510, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.RDLCK, PENDING, 1, 8) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.RDLCK, shared, 510, 8) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.UNLCK, PENDING, 1, 8) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, PENDING + 1, 1, 8) == ninep.LOCK_BLOCKED, "two owners hold RESERVED")
    assert(lock(ninep.UNLCK, PENDING, 2, 7) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, PENDING + 1, 1, 8) == ninep.LOCK_SUCCESS)
    -- SQLite's unix VFS lets go of all with an unlock of the whole file.
    assert(lock(ninep.WRLCK, PENDING + 1, 1, 7) == ninep.LOCK_BLOCKED)
    assert(lock(ninep.UNLCK, 0, 0, 8) == ninep.LOCK_SUCCESS)
    assert(lock(ninep.WRLCK, PENDING + 1, 1, 7) == ninep.LOCK_SUCCESS, "an unlock of the whole file kept RESERVED")
  end)
  assert(assert(disk.stdin_stream):close())
  local ended = assert(disk:wait())
  assert(ended.code == 0, tostring(ended.code) .. " " .. tostring(ended.stderr))
  assert(Fs.stat(at) == nil, "the socket stays")
  local volume <close> = assert(Volume.open(tmp .. "/notes.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.read(tmp .. "/v/note") == "kept")
end

local function test_a_disk_needs_a_volume(tmp: string)
  local started = Test.cosmic({ "disk" }, { stdout = "capture", stderr = "capture", timeout_ns = LONG, cwd = tmp })
  local ran = assert(Child.run(started.argv, started.options))
  assert(ran.code == 2, tostring(ran.code) .. " " .. tostring(ran.stderr))
  assert(tostring(ran.stderr):find("needs the file of a volume", 1, true) ~= nil, tostring(ran.stderr))
end

--- The locks of a session go with it, so a file that held one fails when its session ends, until it is opened again:
--- another program may hold the lock now.
local function test_a_file_whose_lock_went_with_its_session_fails(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local folder = assert(Fs.mkdtemp("cosmic-disk-"))
  local socket = folder .. "/d.sock"
  local function serve(): Child.Handle
    local started = Test.cosmic({ "disk", tmp .. "/notes.db", socket }, { stdin = "stream", stdout = "stream", stderr = "capture", timeout_ns = LONG })
    local disk = assert(Child.start(started.argv, started.options))
    local at = Stream.lines(assert(disk.stdout_stream)):next()
    assert(at == socket, tostring(at))
    return disk
  end
  local first = serve()
  local remote = remote_files.at(remote_files.served(Net.unix(socket)))
  assert(Fs.mkdirs(tmp .. "/n"))
  assert(volume_calls.mount(remote, tmp .. "/n"))
  -- A fid that is clunked, or that a walk did not make, is given again, so the numbers stay small.
  for _ = 1, 200 do
    assert(sys.stat(tmp .. "/n/missing") == nil)
    assert(sys.stat(tmp .. "/n") ~= nil)
  end
  assert(remote.last_fid < 20, tostring(remote.last_fid))
  local fd = assert(sys.open(tmp .. "/n/f", sys.O_RDWR | sys.O_CREAT, 0x1a4))
  assert(sys.flock(fd, "exclusive"))
  assert(sys.write(fd, "a"))
  -- A lock that the server refuses is refused at once, not waited for.
  local folder_fd = assert(sys.open(tmp .. "/n", sys.O_RDONLY))
  local held, _, _ = sys.flock(folder_fd, "exclusive", -1)
  assert(not held, "a directory of the disk took a flock")
  assert(sys.close(folder_fd))
  assert(assert(first.stdin_stream):close())
  assert(assert(first:wait()).code == 0)
  local again = serve()
  local relocked, _, relock_errno = sys.flock(fd, "shared", -1)
  assert(not relocked and relock_errno == EIO, tostring(relock_errno))
  local wrote, _, errno = sys.write(fd, "b")
  assert(wrote == nil and errno == EIO, tostring(wrote) .. " " .. tostring(errno))
  assert(sys.close(fd))
  local other = assert(sys.open(tmp .. "/n/f", sys.O_RDWR))
  assert(sys.lseek(other, 1, sys.SEEK_SET))
  assert(sys.write(other, "c"))
  assert(sys.close(other))
  assert(Fs.read(tmp .. "/n/f") == "ac")
  local _ = volume_calls.unmount(remote)
  assert(assert(again.stdin_stream):close())
  assert(assert(again:wait()).code == 0)
  assert(Fs.remove_tree(folder))
end
