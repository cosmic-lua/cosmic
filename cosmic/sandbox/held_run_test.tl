--- [`cosmic.sandbox.held_run`]: a program held to a policy that nests, run by a process whose standard output and
--- error are files open for writing alone, which [`Child.start`] would refuse to hand it, writes them through pumps.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")
--- What the script requires, as its run loads it.
local type _ = require("cosmic.sandbox.held_run")

--- The temporary directory, this program, which runs the script, the held program and the pumps, the system's programs (this program's file is a script /bin/sh runs), and `nest`,
--- which the held program promises. A host with no sandbox to give cannot start it: the module is skipped there.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "TMPDIR" },
  requires = { "sandbox" },
}

--- The script: it runs this program held to a policy that nests, through HeldRun.run where `relayed`, else through
--- Child.run, and exits with its code, or 9 and why on standard error where the run failed. Where `ticked`, the held
--- program waits a moment first, and the script writes "ticked" to standard error where its tick was called.
local function script(relayed: boolean, ticked?: boolean): string
  local runs = if ticked == true then 'HeldRun.run(argv, { policy = policy, cwd = "/", timeout_ns = Child.FOREVER }, ' ..
      '{ tick = function(): string ticks = ticks + 1 return "dropped" end })'
    elseif relayed then 'HeldRun.run(argv, { policy = policy, cwd = "/", timeout_ns = Child.FOREVER })' else
    'Child.run(argv, { policy = policy, cwd = "/", timeout_ns = Child.FOREVER })' end
  local wait = if ticked == true then 'local Clock = require(\\"cosmic.clock\\") local _, _ = Clock.sleep(Clock.ms(200)) ' else "" end
  return 'local Child = require("cosmic.child")\n' ..
    'local HeldRun = require("cosmic.sandbox.held_run")\n' ..
    'local Fs = require("cosmic.fs")\n' ..
    'local Proc = require("cosmic.proc")\n' ..
    'local Sandbox = require("cosmic.sandbox")\n' ..
    'local _ = Child\nlocal _ = HeldRun\n' ..
    'local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { calls = "nest" } } }\n' ..
    'local ticks = 0\n' ..
    'local argv = { (assert(Proc.executable())), "-e", ' ..
    '"' .. wait .. 'print(\\"out\\") local _, _ = Fs.put(Fs.stderr, \\"err\\\\n\\") Proc.exit(4)" }\n' ..
    'local result, why = ' .. runs .. '\n' ..
    'if ticks > 0 then local _, _ = Fs.put(Fs.stderr, "ticked\\n") end\n' ..
    'if result == nil then local _, _ = Fs.put(Fs.stderr, tostring(why) .. "\\n") Proc.exit(9) end\n' ..
    'Proc.exit(result.code or 1)\n'
end

--- Runs the script in `tmp` with its standard output and error files open for writing alone: its code, and what
--- each file holds.
local function ran(tmp: string, relayed: boolean, ticked?: boolean): integer, string, string
  searchable.open(tmp)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  searchable.share(work)
  assert(Fs.write(work .. "/run.tl", script(relayed, ticked)))
  searchable.share(work .. "/run.tl")
  local out_fd = assert(sys.open(work .. "/out", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  local err_fd = assert(sys.open(work .. "/err", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC, 0x1a4))
  local result, why = Child.run({ (assert(Proc.executable())), work .. "/run.tl" }, { timeout_ns = Child.FOREVER,
    cwd = work, stdin = "null", stdout = out_fd, stderr = err_fd })
  local _, _ = sys.close(out_fd)
  local _, _ = sys.close(err_fd)
  local finished = assert(result, tostring(why))
  local out, err = assert(Fs.read(work .. "/out")), assert(Fs.read(work .. "/err"))
  return finished.code or -1, out, err
end

local function test_a_held_program_writes_to_files_open_for_writing_alone(tmp: string)
  local code, out, err = ran(tmp, true)
  if code == 9 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  assert(code == 4 and out == "out\n" and err == "err\n", tostring(code) .. ": " .. out .. err)
end

--- Without the relay the start is refused, and the refusal names HeldRun.run.
local function test_without_it_the_start_is_refused_naming_it(tmp: string)
  local code, out, err = ran(tmp, false)
  if code == 9 and err:find("not open for reading and writing", 1, true) == nil and ChildPolicy.unsandboxable(err) then
    Test.skip(err)
  end
  assert(code == 9 and out == "" and err:find("a file not open for reading and writing", 1, true) ~= nil and
      err:find("HeldRun.run (cosmic.sandbox.held_run)", 1, true) ~= nil, tostring(code) .. ": " .. err)
end

--- A tick is called while the program runs, though no stream is a terminal: what it returns goes nowhere.
local function test_a_tick_is_called_while_the_program_runs(tmp: string)
  local code, out, err = ran(tmp, true, true)
  if code == 9 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  assert(code == 4 and out == "out\n" and err == "err\nticked\n", tostring(code) .. ": " .. out .. err)
end
