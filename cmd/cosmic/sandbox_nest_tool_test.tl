--- `cosmic sandbox --promise nest`, run as this program with its standard input a file open for reading alone and its
--- output and error files open for writing alone, which [`Child.start`] refuses to hand a program that may give up
--- Landlock: the verb runs it through [`HeldRun.run`], which copies each through a pipe. Off Linux, which gives no
--- sandbox, it is not applicable (`requires`), and a host that refuses one skips it.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")

--- The program itself, which runs the verb and is the held program, and `nest`, which the held program promises.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  requires = { "sandbox" },
}

local function test_a_nesting_program_reads_and_writes_files_open_for_one_way_alone(tmp: string)
  searchable.open(tmp)
  assert(Fs.write(tmp .. "/in", "in\n"))
  local in_fd = assert(sys.open(tmp .. "/in", sys.O_RDONLY, 0))
  local out_fd = assert(sys.open(tmp .. "/out", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  local err_fd = assert(sys.open(tmp .. "/err", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  -- This program is the held one, being static: a host's program, which maps its libraries, does not start under
  -- a nest here.
  local program = assert(Proc.executable())
  local chunk = 'local Fs = require("cosmic.fs") local Proc = require("cosmic.proc") ' ..
    'local Stream = require("cosmic.stream") print("out") ' ..
    'local _, _ = Stream.copy(Stream.from_fd(0), Stream.to_fd(1)) ' ..
    'local _, _ = Fs.put(Fs.stderr, "err\\n") Proc.exit(3)'
  local started = Test.cosmic({ "sandbox", "--isolate", "file", "--cwd", "/", "--promise", "nest", "--grant", program .. ":rx",
    "--", program, "-e", chunk }, { cwd = tmp, stdin = in_fd, stdout = out_fd, stderr = err_fd,
      timeout_ns = Clock.seconds(60) })
  local result, why = Child.run(started.argv, started.options)
  for _, fd in ipairs({ in_fd, out_fd, err_fd }) do
    local _, _ = sys.close(fd)
  end
  local finished = assert(result, tostring(why))
  local out, err = assert(Fs.read(tmp .. "/out")), assert(Fs.read(tmp .. "/err"))
  if finished.code == 125 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  assert(finished.code == 3 and out == "out\nin\n" and err == "err\n", tostring(finished.code) .. ": " .. out .. err)
end
