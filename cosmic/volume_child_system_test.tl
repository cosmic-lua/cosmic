--- Programs of the system that are started from a directory of a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")

Test.policy{
  profiles = { "system" },
  grants = { { path = "/bin/sh", letters = "r" } },
  requires = { "path:/bin/sh" },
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

--- A parent that is killed leaves the copy. It stays while the program runs, and the next start from a volume then
--- removes it.
local function test_the_copy_of_a_killed_parent_goes_after_the_program(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/v.db"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.write(tmp .. "/v/reads", "#!/bin/sh\nread line\nif [ -e \"$0\" ]; then echo there; else echo gone; fi\n", 0x1ed))
  assert(Fs.write(tmp .. "/v/ends", "#!/bin/sh\n", 0x1ed))
  local before = sys.getenv("TMPDIR")
  assert(Fs.mkdirs(tmp .. "/t"))
  assert(sys.setenv("TMPDIR", tmp .. "/t"))
  local input, output = assert(sys.pipe()), assert(sys.pipe())
  local parent <close> = assert(Child.start({ program, "starts", tmp .. "/v/reads", tmp .. "/v" },
    { stdin = input.reader, stdout = output.writer, timeout_ns = LONG }))
  assert(sys.close(input.reader))
  assert(sys.close(output.writer))
  local said = Stream.from_fd(output.reader)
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
