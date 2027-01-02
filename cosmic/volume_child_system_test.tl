--- Programs of the system that are started from a directory of a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local volume_server = require("internal.cosmic.volume_server")

Test.policy{
  profiles = { "system" },
  grants = { { path = "/bin/sh", letters = "r" } },
  requires = { "path:/bin/sh" },
  loopback = { "127.0.0.1" },
}

local LONG <const> = Clock.seconds(30)

--- A program that has no volumes does not take another directory for the one it was to start in.
local function test_a_program_without_volumes_is_in_no_other_directory(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local ran = assert(Child.run({ "/bin/sh", "-c", "echo x > made; echo said" },
    { cwd = tmp .. "/v", stdin = "null", stdout = "capture", stderr = "null", timeout_ns = LONG }))
  assert(ran.stdout == "said\n" and not assert(Fs.status(tmp .. "/v/made")).exists)
  local held, why = Child.run({ "/bin/sh", "-c", "echo x" }, { cwd = tmp .. "/v", policy = {}, stdin = "null", stdout = "null", timeout_ns = LONG })
  assert(held == nil and tostring(why):find("cwd is in a mounted volume", 1, true) ~= nil, tostring(why))
end

--- What a program writes to a file of a volume is there while the program runs: a short output at once, in its place among
--- what others write there, and the end of a long one, which is held for larger writes, soon after.
local function test_an_output_is_in_the_volume_while_the_program_runs(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/out"
  local output, input = assert(sys.open(path, sys.O_WRONLY | sys.O_CREAT)), assert(sys.pipe())
  local running <close> = assert(Child.start({ "/bin/sh", "-c", "echo one; read line; echo \"$line$line$line$line$line$line$line$line\"; read line; echo two" },
    { stdin = input.reader, stdout = output, timeout_ns = LONG }))
  assert(sys.close(input.reader))
  local function holds(size: integer)
    while assert(Fs.stat(path)).size < size do
      assert(not assert(running:try_wait()).finished)
      assert(Clock.sleep(Clock.ms(5)))
    end
  end
  holds(4)
  assert(sys.write(output, "between\n"))
  assert(sys.close(output))
  local line = ("x"):rep(50000)
  assert(sys.write(input.writer, line .. "\n"))
  holds(400013)
  assert(sys.write(input.writer, "go\n"))
  assert(assert(running:wait()).ok)
  assert(sys.close(input.writer))
  assert(Fs.read(path) == "one\nbetween\n" .. line:rep(8) .. "\ntwo\n")
end

--- One task that waits for the child writes in time what another took of its output.
local function test_a_task_writes_what_another_task_took(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/out"
  local output, input = assert(sys.open(path, sys.O_WRONLY | sys.O_CREAT)), assert(sys.pipe())
  local running <close> = assert(Child.start({ "/bin/sh", "-c", "read line; echo \"$line$line$line\"; read line" },
    { stdin = input.reader, stdout = output, timeout_ns = LONG }))
  assert(sys.close(input.reader))
  assert(sys.close(output))
  local size = 0
  Poll.run(function()
    local waiting = Poll.spawn(function() assert(assert(running:wait()).ok) end)
    assert(Clock.sleep(Clock.ms(20)))
    assert(sys.write(input.writer, ("x"):rep(100000) .. "\n"))
    -- Takes the output itself, as the other task cannot run meanwhile.
    local until_ns = Clock.monotonic_ns() + Clock.ms(60)
    while Clock.monotonic_ns() < until_ns do
      assert(not assert(running:try_wait()).finished)
    end
    assert(Clock.sleep(Clock.ms(400)))
    size = assert(Fs.stat(path)).size
    assert(sys.write(input.writer, "\n"))
    assert(waiting:join())
  end)
  assert(sys.close(input.writer))
  assert(size == 300001, "the file had " .. tostring(size) .. " bytes")
end

--- Runs `does` while this program serves `volumes`, so that what it starts has them.
local function serving(volumes: {Volume.Open}, does: function())
  Poll.run(function()
    local listeners: mut {Net.Listener} = {}
    local servers: mut {volume_server.Served} = {}
    for i, volume in ipairs(volumes) do
      -- The sandbox of a test that runs programs of the system has no socket with a path.
      listeners[i] = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
      servers[i] = assert(volume_server.serve(volume.files, listeners[i]))
    end
    does()
    for i, server in ipairs(servers) do
      server:close()
      assert(listeners[i]!:close())
    end
  end)
end

--- A parent that is killed leaves the copy. It stays while the program runs, and the next start from a volume then
--- removes it.
local function test_the_copy_of_a_killed_parent_goes_after_the_program(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/reads", "#!/bin/sh\nread line\nif [ -e \"$0\" ]; then echo there; else echo gone; fi\n", 0x1ed))
  assert(Fs.write(tmp .. "/v/ends", "#!/bin/sh\n", 0x1ed))
  serving({ volume }, function()
    local before = sys.getenv("TMPDIR")
    assert(Fs.mkdirs(tmp .. "/t"))
    assert(sys.setenv("TMPDIR", tmp .. "/t"))
    local input, output = assert(sys.pipe()), assert(sys.pipe())
    local parent <close> = assert(Child.start({ program, "starts", tmp .. "/v/reads", tmp .. "/v" },
      { stdin = input.reader, stdout = output.writer, timeout_ns = LONG }))
    assert(sys.close(input.reader))
    assert(sys.close(output.writer))
    local said = Stream.from_fd(output.reader)
    -- The program asks this one for its files meanwhile.
    assert(Poll.readable(output.reader, LONG))
    assert(Stream.read_exact(said, 8) == "started\n")
    assert(sys.kill(parent.pid, sys.SIGKILL))
    assert(assert(parent:wait()).signal == sys.SIGKILL)
    assert(assert(Child.run({ tmp .. "/v/ends" }, { timeout_ns = LONG })).ok)
    assert(sys.write(input.writer, "go\n"))
    assert(sys.close(input.writer))
    assert(Stream.read_exact(said, 6) == "there\n")
    assert(said:close())
    -- Its output ends a moment before its lock.
    local late = Clock.monotonic_ns() + LONG
    repeat
      assert(assert(Child.run({ tmp .. "/v/ends" }, { timeout_ns = LONG })).ok)
    until #assert(Fs.list(tmp .. "/t")) == 0 or Clock.monotonic_ns() > late
    assert(sys.setenv("TMPDIR", before))
    assert(#assert(Fs.list(tmp .. "/t")) == 0)
  end)
end

--- What a program becomes ([`Proc.exec`]) keeps its copy while it runs, and the next start from a volume then removes it.
local function test_the_copy_that_a_program_became_goes_after_it(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/reads", "#!/bin/sh\necho $1\nread line\nif [ -e \"$0\" ]; then echo there; else echo gone; fi\n", 0x1ed))
  assert(Fs.write(tmp .. "/v/ends", "#!/bin/sh\n", 0x1ed))
  serving({ volume }, function()
    local before = sys.getenv("TMPDIR")
    assert(Fs.mkdirs(tmp .. "/t"))
    assert(sys.setenv("TMPDIR", tmp .. "/t"))
    local input, output = assert(sys.pipe()), assert(sys.pipe())
    local became <close> = assert(Child.start({ program, "become", tmp .. "/v/reads", "is" },
      { stdin = input.reader, stdout = output.writer, timeout_ns = LONG }))
    assert(sys.close(input.reader))
    assert(sys.close(output.writer))
    local said = Stream.from_fd(output.reader)
    assert(Poll.readable(output.reader, LONG))
    assert(Stream.read_exact(said, 3) == "is\n")
    assert(assert(Child.run({ tmp .. "/v/ends" }, { timeout_ns = LONG })).ok)
    assert(sys.write(input.writer, "go\n"))
    assert(sys.close(input.writer))
    assert(Stream.read_exact(said, 6) == "there\n")
    assert(said:close())
    assert(assert(became:wait()).ok)
    assert(assert(Child.run({ tmp .. "/v/ends" }, { timeout_ns = LONG })).ok)
    assert(sys.setenv("TMPDIR", before))
    assert(#assert(Fs.list(tmp .. "/t")) == 0)
  end)
end

--- A file with a hole and a short last piece starts as it is.
local function test_a_program_with_a_hole_is_copied_whole(tmp: string)
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  local path = tmp .. "/v/run"
  assert(Fs.write(path, "#!/bin/sh\ncat \"$0\"\nexit\n", 0x1ed))
  local fd = assert(sys.open(path, sys.O_WRONLY))
  assert(sys.lseek(fd, 100000, sys.SEEK_SET))
  assert(sys.write(fd, "end"))
  assert(sys.ftruncate(fd, 100010))
  assert(sys.close(fd))
  local ran = assert(Child.run({ path }, { stdout = "capture", timeout_ns = LONG }))
  assert(ran.ok and ran.stdout == Fs.read(path))
end
