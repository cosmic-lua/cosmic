--- Holds that the program a shell ends with takes the shell's place, so that what ends the one ends the other.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local volume_server = require("internal.cosmic.volume_server")
local sys = require("cosmic.sys")

Test.policy({ profiles = { "system", "cosmic" }, grants = { { path = "o/bin", letters = "rx" } }, loopback = { "127.0.0.1" } })

--- Runs `text` in `cosmic sh`.
local function sh(text: string): Child.Result
  local program = Test.cosmic({ "sh", "-c", text }, { timeout_ns = Clock.seconds(20), cwd = Fs.temp_dir(), stdout = "capture", stderr = "capture" })
  return assert(Child.run(program.argv, program.options))
end

--- Whether the program of `text`, which writes the shell's process id and then its own, is the process that the shell was.
local function same(text: string): boolean
  local said = sh(text).stdout!
  local shell, own, rest = said:match("^(%d+)\n(%d+)\n(.*)$")
  assert(shell ~= nil and rest == "", text .. ": " .. said)
  return shell == own
end

local function test_the_last_program_takes_the_place_of_the_shell()
  assert(same("echo $$; exec /bin/sh -c 'echo $$'"))
  assert(same("echo $$; /bin/sh -c 'echo $$'"))
  assert(same("echo $$; exec cosmic sh -c 'echo $$'"))
  -- An `exec` ends the shell wherever it is.
  assert(same("f() { if true; then exec /bin/sh -c 'echo $$ >&3' 3>&1 > /dev/null; fi; }; echo $$; f; echo no"))
end

local function test_a_shell_with_more_to_do_stays()
  assert(not same("echo $$; (exec /bin/sh -c 'echo $$'); true"))
  assert(not same("trap : EXIT; echo $$; /bin/sh -c 'echo $$'"))
  assert(not same("sleep 1 & echo $$; exec /bin/sh -c 'echo $$'"))
end

local function test_the_program_has_the_descriptors_of_the_shell()
  local result = sh("exec /bin/sh -c 'cat <&7; echo out; echo err >&2' 7< /dev/null 3>&1 >&2 2>&3")
  assert(result.stdout == "err\n" and result.stderr == "out\n", result.stdout! .. result.stderr!)
  local refused = sh("printf 'SQLite format 3\\0' > d; chmod 755 d; exec ./d")
  assert(refused.code == 126 and refused.stderr!:find("sh: ./d: ", 1, true) == 1, refused.stderr)
end

--- What the shell was started with and does not know of is closed, as in a program that it waits for.
local function test_the_program_has_no_other_descriptor()
  local other = assert(sys.open("/dev/null", sys.O_RDWR))
  local program = Test.cosmic({ "sh", "-c", "exec /bin/sh -c 'echo on >&7' 2> /dev/null" },
    { timeout_ns = Clock.seconds(20), cwd = Fs.temp_dir(), stdout = "capture", stderr = "capture", fds = { [7] = other } })
  assert(not assert(Child.run(program.argv, program.options)).ok)
  assert(sys.close(other))
end

--- Only the shell has a file of a mounted volume open, so it stays to carry what is read and written.
local function test_a_program_reads_and_writes_files_of_a_volume()
  local dir = Fs.temp_dir()
  local volume <close> = assert(Volume.open(dir .. "/v.db"))
  assert(volume:mount(dir .. "/v"))
  assert(Fs.write(dir .. "/v/in", "text\n"))
  Poll.run(function()
    -- The sandbox of a test that runs programs of the system has no socket with a path.
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local _ <close> = assert(volume_server.serve(volume.files, listener))
    for _, start in ipairs({ "", "exec " }) do
      local function run(text: string): Child.Result
        local program = Test.cosmic({ "sh", "-c", start .. text }, { timeout_ns = Clock.seconds(20), cwd = dir, stdout = "capture", stderr = "capture" })
        return assert(Child.run(program.argv, program.options))
      end
      local read = run("/bin/cat < v/in")
      assert(read.stdout == "text\n", read.stderr)
      local wrote = run("/bin/sh -c 'echo out; echo err >&2' > v/out 2> v/err")
      assert(wrote.ok, wrote.stderr)
      assert(Fs.read(dir .. "/v/out") == "out\n" and Fs.read(dir .. "/v/err") == "err\n")
      assert(Fs.remove(dir .. "/v/out"))
      assert(Fs.remove(dir .. "/v/err"))
    end
  end)
end

--- A shell that has to stay, here for its job, takes the program with it.
local function test_a_program_ends_with_a_shell_that_stays()
  local ends = assert(sys.pipe())
  local program = Test.cosmic({ "sh", "-c", "sleep 30 & exec /bin/sh -c 'echo on; exec sleep 30'" },
    { timeout_ns = Child.FOREVER, cwd = Fs.temp_dir(), stdout = ends.writer, stderr = "inherit", process_group = false })
  local child <close> = assert(Child.start(program.argv, program.options))
  assert(sys.close(ends.writer))
  assert(Poll.readable(ends.reader, Clock.seconds(20)), "the program did not start")
  assert(sys.read(ends.reader, 3) == "on\n")
  assert(sys.kill(child.pid, sys.SIGKILL))
  -- The end of the pipe is the end of each process that could write to it.
  assert(Poll.readable(ends.reader, Clock.seconds(10)), "the program runs on")
  assert(sys.read(ends.reader, 1) == "")
  assert(sys.close(ends.reader))
end
