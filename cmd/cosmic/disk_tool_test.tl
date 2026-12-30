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
local unix_socket = require("internal.build.unix_socket")

Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(60)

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
