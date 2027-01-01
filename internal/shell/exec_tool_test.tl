--- Holds that the program a shell ends with takes the shell's place, so that what ends the one ends the other.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy({ profiles = { "system", "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } })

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
  assert(not same("sleep .1 & echo $$; exec /bin/sh -c 'echo $$'"))
end

local function test_the_program_has_the_descriptors_of_the_shell()
  local result = sh("exec /bin/sh -c 'cat <&7; echo out; echo err >&2' 7< /dev/null 3>&1 >&2 2>&3")
  assert(result.stdout == "err\n" and result.stderr == "out\n", result.stdout! .. result.stderr!)
  local refused = sh("printf 'SQLite format 3\\0' > d; chmod 755 d; exec ./d")
  assert(refused.code == 126 and refused.stderr!:find("sh: ./d: ", 1, true) == 1, refused.stderr)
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
