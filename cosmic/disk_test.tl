--- Disks at sockets: a volume or functions that one program serves, which another mounts.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Directory = require("cosmic.directory")
local Disk = require("cosmic.disk")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Sqlite = require("cosmic.sqlite")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local _ = require("internal.build.disk_child_fake")

Test.policy{ loopback = { "127.0.0.1" } }

local LONG <const> = Clock.seconds(30)

--- Returns the fake child, and a socket in a folder of its own, as `tmp` is too long a path for one.
local function prepared(tmp: string): string, string, string
  unix_socket.skip_if_refused(tmp)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  local folder = assert(Fs.mkdtemp("cosmic-disk-test-"))
  return program, folder, folder .. "/d.sock"
end

--- A volume that another program serves: this one and two children write it, and the volume keeps what they wrote.
local function test_a_volume_that_another_program_serves_mounts_here(tmp: string)
  local program, folder, socket = prepared(tmp)
  local server <close> = assert(Child.start({ program, "serve", tmp .. "/v.db", socket }, {
    stdout = "stream", stderr = "capture", ends_with_parent = true, timeout_ns = LONG,
  }))
  assert(Stream.lines(assert(server.stdout_stream)):next() == "serving")
  local mounted = assert(Disk.mount(socket, tmp .. "/n"))
  assert(Fs.write(tmp .. "/n/note", "hello"))
  assert(Fs.read(tmp .. "/n/note") == "hello")
  local options: Child.Options = { stdout = "capture", stderr = "capture", timeout_ns = LONG }
  local one <close> = assert(Child.start({ program, "sql", tmp .. "/n/t.db", "20" }, options))
  local other <close> = assert(Child.start({ program, "sql", tmp .. "/n/t.db", "20" }, options))
  for _, child in ipairs({ one, other }) do
    local ended = assert(child:wait())
    assert(ended.code == 0, tostring(ended.code) .. " " .. tostring(ended.stderr))
  end
  mounted:close()
  mounted:close()
  assert(Fs.stat(tmp .. "/n/note") == nil)
  assert(server:stop(sys.SIGTERM))
  local _, _ = server:wait()
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/m"))
  assert(Fs.read(tmp .. "/m/note") == "hello")
  local db <close> = assert(Sqlite.open(tmp .. "/m/t.db"))
  assert(assert(db:one("SELECT count(*) FROM t")):integer(1) == 40)
  assert(Fs.remove_tree(folder))
end

--- A volume that this program serves mounts here without its socket, and a child mounts it at the socket.
local function test_a_volume_served_here_mounts_here_too(tmp: string)
  local program, folder, socket = prepared(tmp)
  Poll.run(function()
    local volume <close> = assert(Volume.open(tmp .. "/v.db"))
    local served = assert(Disk.serve(socket, volume))
    local mounted = assert(Disk.mount(socket, tmp .. "/n"))
    assert(Fs.write(tmp .. "/n/a", "hi"))
    assert(Fs.read(tmp .. "/n/a") == "hi")
    local ran = assert(Child.run({ program, "cat", socket, tmp .. "/c", "a" }, {
      stdout = "capture", stderr = "capture", timeout_ns = LONG,
    }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "hi", tostring(ran.stdout))
    mounted:close()
    assert(Fs.stat(tmp .. "/n/a") == nil)
    served:close()
    served:close()
    assert(Fs.stat(socket) == nil)
  end)
  assert(Fs.remove_tree(folder))
end

--- Files that functions say, at a socket, which a child mounts.
local function test_a_child_mounts_files_that_functions_say(tmp: string)
  local program, folder, socket = prepared(tmp)
  Poll.run(function()
    local served = assert(Directory.listen(socket, function(path: string): Directory.File?
      if path == "" then
        return { names = function(): {string} return { "today" } end }
      elseif path == "today" then
        return { read = function(): string return "hello\n" end }
      end
      return nil
    end))
    local ran = assert(Child.run({ program, "cat", socket, tmp .. "/c", "today" }, {
      stdout = "capture", stderr = "capture", timeout_ns = LONG,
    }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "hello\n", tostring(ran.stdout))
    served:close()
    assert(Fs.stat(socket) == nil)
  end)
  assert(Fs.remove_tree(folder))
end

--- A server outside a task is a mistake of the program.
local function test_a_server_needs_a_task(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  local ran, raised = pcall(Disk.serve, tmp .. "/d.sock", volume)
  assert(not ran and tostring(raised):find("outside a task", 1, true) ~= nil, tostring(raised))
end
