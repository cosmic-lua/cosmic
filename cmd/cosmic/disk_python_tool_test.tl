--- The disk in Python, doc/guides/disk.py: a folder of this computer served in 9P2000.L, without the extensions of
--- cosmic. Children of this program use it as a disk at /n, and two of them write one database on it at once.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local remote_files = require("internal.cosmic.remote_files")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local volume_calls = require("internal.cosmic.volume_calls")
local _ = require("internal.build.disk_child_fake")

Test.policy{
  profiles = { "system" },
  env = { "PATH" },
  grants = { { path = "doc/guides/disk.py", letters = "r" }, { path = "doc/guides/tree.py", letters = "r" } },
  requires = { "program:python3" },
}

local LONG <const> = Clock.seconds(60)

--- Serves the folder `tmp`/real with disk.py, mounts it at `tmp`/n for children, and runs `body` with the folder of
--- the disk and the real folder.
local function serving(tmp: string, body: function(disk: string, real: string))
  unix_socket.skip_if_refused(tmp)
  local folder = assert(Fs.mkdtemp("cosmic-disk-py-"))
  assert(Fs.mkdirs(tmp .. "/real"))
  assert(Fs.mkdirs(tmp .. "/n"))
  local python = assert(Proc.find("python3"))
  -- The server binds the socket in its own folder, by its name alone, which a path too long for a socket's needs.
  local server <close> = assert(Child.start({ python, "-I", assert(Fs.absolute("doc/guides/disk.py")),
    assert(Fs.absolute(tmp .. "/real")), "disk.sock" }, {
      cwd = folder, stdout = "stream", stderr = "capture", ends_with_parent = true, timeout_ns = LONG,
    }))
  local said, unsaid = Stream.lines(assert(server.stdout_stream)):next()
  assert(said == "disk.sock", tostring(said) .. " " .. tostring(unsaid))
  local remote = remote_files.at(remote_files.served(Net.unix(folder .. "/disk.sock")))
  assert(volume_calls.mount(remote, tmp .. "/n"))
  body(tmp .. "/n", tmp .. "/real")
  local _ = volume_calls.unmount(remote)
  assert(server:stop(sys.SIGTERM))
  local _, _ = server:wait()
  assert(Fs.remove_tree(folder))
end

local function test_a_child_makes_moves_and_writes_at_an_offset(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string, real: string)
    local ran = assert(Child.run({ program, "files", disk }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "b: hello WORLD\n", tostring(ran.stdout))
    assert(Fs.read(real .. "/d/b") == "hello WORLD")
    assert(Fs.stat(real .. "/d/c") == nil)
    assert((assert(Fs.stat(real .. "/d/b")).mode & 0xfff) == 0x180)
  end)
end

--- Two children write one database on the disk at the same time, and each waits for the other's transactions.
local function test_two_children_write_a_database_at_once(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string, real: string)
    local options: Child.Options = { stdout = "capture", stderr = "capture", timeout_ns = LONG }
    local one <close> = assert(Child.start({ program, "sql", disk .. "/t.db", "30" }, options))
    local other <close> = assert(Child.start({ program, "sql", disk .. "/t.db", "30" }, options))
    for _, child in ipairs({ one, other }) do
      local ended = assert(child:wait())
      assert(ended.code == 0, tostring(ended.code) .. " " .. tostring(ended.stderr))
    end
    local db <close> = assert(Sqlite.open(real .. "/t.db"))
    assert(assert(db:one("SELECT count(*) FROM t")):integer(1) == 60)
    assert(assert(db:one("PRAGMA integrity_check")):text(1) == "ok")
  end)
end

--- A flock that a child holds over the disk keeps another child out, until the holder is killed.
local function test_a_flock_goes_with_its_holder(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string, _real: string)
    local holder <close> = assert(Child.start({ program, "hold", disk .. "/f" }, { stdout = "stream", timeout_ns = LONG }))
    assert(Stream.lines(assert(holder.stdout_stream)):next() == "held")
    local tried = assert(Child.run({ program, "try", disk .. "/f" }, { stdout = "capture", timeout_ns = LONG }))
    assert(tried.stdout ~= "held\n", "two children held the flock")
    assert(holder:stop(sys.SIGKILL))
    local _, _ = holder:wait()
    local again = assert(Child.run({ program, "try", disk .. "/f" }, { stdout = "capture", timeout_ns = LONG }))
    assert(again.stdout == "held\n", tostring(again.stdout))
  end)
end
