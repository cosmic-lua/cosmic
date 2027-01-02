--- `cosmic sandbox --promise nest`, run as this program with its standard input a file open for reading alone and its
--- output and error files open for writing alone, which [`Child.start`] refuses to hand a program that may give up
--- Landlock: the verb runs it through [`HeldRun.run`], which copies each through a pipe. Off Linux, which gives no
--- sandbox, it is not applicable (`requires`), and a host that refuses one skips it.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Defer = require("cosmic.defer")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")
local fixture = require("cmd.cosmic.sandbox_tool_fixture")

--- The program itself, which runs the verb and is the held program, and `nest`, which the held program promises.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" }, { calls = "nest" } },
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
    'local _, _ = Fs.stderr:write("err\\n") Proc.exit(3)'
  local started = Test.cosmic({ "sandbox", "--isolate", "file", "--cwd", "/", "--promise", "nest", "--grant", program .. ":rx",
    "--", program, "-e", chunk }, { cwd = tmp, stdin = in_fd, stdout = out_fd, stderr = err_fd,
      timeout_ns = Clock.seconds(60) })
  local result, why = Child.run(started.argv, started.options)
  for _, fd in ipairs({ in_fd, out_fd, err_fd }) do
    local _, _ = sys.close(fd)
  end
  local finished = assert(result, tostring(why))
  local out, err = assert(Fs.read(tmp .. "/out")), assert(Fs.read(tmp .. "/err"))
  if finished.code == 125 and ChildPolicy.unsandboxable(err) then
    Test.skip(err, ChildPolicy.need(err))
  end
  assert(finished.code == 3 and out == "out\nin\n" and err == "err\n", tostring(finished.code) .. ": " .. out .. err)
end

--- A program `--closure` seals runs in a root of its own, and by its path where it may nest, under a umask that shuts
--- every other user out: a root caller's child is another user. So it does where a grant holds the directory above.
local function test_a_sealed_program_runs_in_a_root_of_its_own_whatever_the_umask(tmp: string)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  assert(Fs.write(work .. "/run.tl", 'print("ran")\n'))
  searchable.open(tmp)
  local program = assert(Proc.executable())
  for _, more in ipairs({ { "--grant", work .. ":r" }, { "--grant", work .. ":r", "--promise=nest" },
      { "--grant", tmp .. ":r", "--promise=nest" } }) do
    local words: mut {string} = { "sandbox", "--isolate", "file", "--cwd", work }
    for _, list in ipairs({ more, { "--closure", "--", program, "run.tl" } }) do
      for _, word in ipairs(list) do
        words[#words + 1] = word
      end
    end
    local before = sys.umask(63)
    local _ <close> = Defer.new(function()
      local _ = sys.umask(before)
    end)
    local ran = fixture.sealing(work, words)
    if ran.code == 125 and ChildPolicy.unsandboxable(ran.err) then
      Test.skip(ran.err, ChildPolicy.need(ran.err))
    end
    assert(ran.code == 0 and ran.out == "ran\n",
      table.concat(more, " ") .. ": " .. tostring(ran.code) .. ": " .. ran.out .. ran.err)
  end
end

--- The empty directory a start builds its root on is removed where another process moved it meanwhile, whether the
--- start then fails or not.
local function test_a_moved_root_directory_is_removed(tmp: string)
  if sys.geteuid() == 0 then Test.skip("only root may move a root caller's") end
  local top = assert(sys.realpath(fixture.starts(tmp).path))
  local program = assert(Proc.executable())
  local words = { "sandbox", "--isolate=file", "--grant", tmp .. ":r", "--grant", program .. ":rx", "--", program, "--version" }
  -- Whether the host gives a sandbox is asked before anything is moved: a start whose directory is moved fails by
  -- whichever errno its next step meets, some of them (EACCES) a host's refusal too.
  local unmoved = fixture.sealing(tmp, words, tmp)
  if unmoved.code == 125 and ChildPolicy.unsandboxable(unmoved.err) then
    Test.skip(unmoved.err, ChildPolicy.need(unmoved.err))
  end
  assert(unmoved.code == 0, tostring(unmoved.code) .. unmoved.err)
  local mover = Test.cosmic({ "-e", [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local top = arg[1]!
local moved = 0
assert(Fs.stdout:write("ready\n"))
while not assert(Fs.status(arg[2]! .. "/stop")).exists do
  for _, name in ipairs(assert(Fs.list(top))) do
    if name:find("^cosmic%-root%-") ~= nil then
      -- The start opens it right after it makes it, and does not find one moved before that.
      assert(Clock.sleep(200000))
      local ok, _ = sys.rename(top .. "/" .. name, top .. "/moved-" .. tostring(moved + 1))
      if ok then
        moved = moved + 1
        assert(Fs.write(arg[2]! .. "/moved", tostring(moved)))
      end
    end
  end
end
]], top, tmp }, { stdout = "stream", timeout_ns = Clock.seconds(60) })
  local child <close> = assert(Child.start(mover.argv, mover.options))
  assert(assert(child.stdout_stream):read(6) == "ready\n")
  local runs = 0
  while Fs.read(tmp .. "/moved") == nil do
    runs = runs + 1
    assert(runs < 100, "no start's directory was moved")
    local ran = fixture.sealing(tmp, words, tmp)
    if ran.code ~= 0 then
      -- The mover writes `moved` just after it moves the directory, so a start can fail before it is there.
      local waited = 0
      while Fs.read(tmp .. "/moved") == nil do
        waited = waited + 1
        assert(waited < 5000, tostring(ran.code) .. ran.err)
        assert(Clock.sleep(1000000))
      end
      if ran.err:find("child: start: No such file or directory", 1, true) ~= nil then
        -- Moved before the start opened it, so no descriptor names it and it stays (core/spawn_root.c's TODO): try another.
        local stays = assert(Fs.list(top))
        assert(#stays == 1, table.concat(stays, " "))
        assert(Fs.remove_tree(top .. "/" .. stays[1]!))
        assert(Fs.remove(tmp .. "/moved"))
      end
    end
  end
  assert(Fs.write(tmp .. "/stop", ""))
  assert(child:wait())
  local left = assert(Fs.list(top))
  assert(#left == 0, table.concat(left, " "))
end
