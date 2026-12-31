--- The tree in Python, doc/guides/tree.py: files that are no folder of this computer, here a tree in memory, served
--- in 9P2000.L and written whole. Children of this program use it as a disk at /n.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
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
  grants = { { path = "doc/guides/tree.py", letters = "r" } },
  requires = { "program:python3" },
}

local LONG <const> = Clock.seconds(60)

--- Serves a tree in memory with tree.py, mounts it at `tmp`/n for children, and runs `body` with the folder of the disk.
--- With `offered`, tree.py offers it as `t.disk` in the sockets folder of its home folder, and the socket file goes when
--- it ends.
local function serving(tmp: string, body: function(disk: string), offered?: boolean)
  unix_socket.skip_if_refused(tmp)
  local folder = assert(Fs.mkdtemp("cosmic-tree-py-"))
  assert(Fs.mkdirs(tmp .. "/n"))
  local python = assert(Proc.find("python3"))
  local tree = assert(Fs.absolute("doc/guides/tree.py"))
  local sockets = folder .. "/.local/state/cosmic-host/sockets"
  local at = if offered == true then sockets .. "/t.disk.sock" else folder .. "/tree.sock" end
  -- The server binds the socket in its own folder, by its name alone, which a path too long for a socket's needs.
  local words = if offered == true then { python, "-I", tree, "--offer", "t" } else { python, "-I", tree, "tree.sock" } end
  local server <close> = assert(Child.start(words, {
    cwd = folder, env = { HOME = folder, PATH = Env.get("PATH") or "/usr/bin" }, stdout = "stream", stderr = "capture",
    ends_with_parent = true, timeout_ns = LONG,
  }))
  if offered == true then
    for _ = 1, 400 do
      if Fs.stat(at) ~= nil then break end
      assert(Clock.sleep(Clock.ms(50)))
    end
    local st = assert(Fs.stat(sockets))
    assert((st.mode & 0x3f) == 0, "the sockets folder is private")
  else
    local said, unsaid = Stream.lines(assert(server.stdout_stream)):next()
    assert(said == "tree.sock", tostring(said) .. " " .. tostring(unsaid))
  end
  local remote = remote_files.at(remote_files.served(Net.unix(at)))
  assert(volume_calls.mount(remote, tmp .. "/n"))
  body(tmp .. "/n")
  local _ = volume_calls.unmount(remote)
  assert(server:stop(sys.SIGTERM))
  local _, _ = server:wait()
  assert(Fs.stat(at) == nil or not (offered == true), "the socket file of an offer outlives its server")
  assert(Fs.remove_tree(folder))
end

--- A tree that tree.py offers is in the sockets folder, where a host finds it.
local function test_an_offered_tree_is_in_the_sockets_folder(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string)
    local ran = assert(Child.run({ program, "files", disk }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "b: hello WORLD\n", tostring(ran.stdout))
  end, true)
end

local function test_a_child_makes_moves_and_writes_at_an_offset(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string)
    local ran = assert(Child.run({ program, "files", disk }, { stdout = "capture", stderr = "capture", timeout_ns = LONG }))
    assert(ran.ok, tostring(ran.stderr))
    assert(ran.stdout == "b: hello WORLD\n", tostring(ran.stdout))
  end)
end

--- The tree keeps only JSON in a file named .json: a write of other bytes fails with the tree's words, and the file keeps
--- what it had. The write goes through a temporary file, which the tree never sees: it gets the whole of a.json.
local function test_a_save_that_the_tree_refuses_fails(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string)
    local options: Child.Options = { stdout = "capture", stderr = "capture", timeout_ns = LONG }
    local good = assert(Child.run({ program, "write", disk .. "/a.json", "[1]" }, options))
    assert(good.ok, tostring(good.stderr))
    local bad = assert(Child.run({ program, "write", disk .. "/a.json", "not json" }, options))
    assert(not bad.ok, "a save of words that are not JSON did not fail")
    assert(tostring(bad.stderr):find("a.json is not JSON", 1, true) ~= nil, tostring(bad.stderr))
    local kept = Fs.read(disk .. "/a.json")!
    assert(kept == "[1]", kept)
  end)
end

--- A new file whose name begins with `.` stays in this process, as an editor writes one, until a rename names it: then the
--- tree gets it whole, and can refuse it.
local function test_a_dot_file_stays_here_until_a_rename_names_it(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.disk_child_fake"))
  serving(tmp, function(disk: string)
    local options: Child.Options = { stdout = "capture", stderr = "capture", timeout_ns = LONG }
    assert(Fs.write_new(disk .. "/.d", "not json"))
    assert(Fs.read(disk .. "/.d")! == "not json")
    local names = assert(Fs.list(disk))
    assert(#names == 1 and names[1] == ".d", table.concat(names, " "))
    -- Another process has a session of its own, and the server has no .d.
    local other = assert(Child.run({ program, "write", disk .. "/.d", "mine" }, options))
    assert(other.ok, tostring(other.stderr))
    assert(Fs.read(disk .. "/.d")! == "not json")
    local refused, why = Fs.rename(disk .. "/.d", disk .. "/d.json")
    assert(refused == nil and tostring(why):find("d.json is not JSON", 1, true) ~= nil, tostring(why))
    assert(Fs.rename(disk .. "/.d", disk .. "/d.txt"))
    -- The draft is gone: the tree has the file.
    assert(Fs.read(disk .. "/d.txt")! == "not json")
    local after = assert(Fs.list(disk))
    assert(table.concat(after, " ") == "d.txt", table.concat(after, " "))
  end)
end
