--- [`internal.cosmic.holders`]: what a `/proc` says live processes hold.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local holders = require("internal.cosmic.holders")
local proc_fixture = require("internal.build.proc_fixture")

--- A process that runs a file, or has it or a file under a directory open or for its program, holds it, and one beside
--- it by name does not; a `/proc` that shows no process tells nothing.
local function test_holders_are_what_processes_run_and_have_open(tmp: string)
  local real = assert(sys.realpath(tmp))
  local dir = real .. "/tree"
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.write(dir .. "/bin/tool", "x"))
  assert(Fs.write(real .. "/tree-2", "x"))
  local function held(path: string, procs: string): boolean
    local pid = holders.holder_of(path, assert(holders.of_proc(procs)))
    assert(pid == nil or pid == proc_fixture.NO_PID)
    return pid ~= nil
  end
  assert(held(dir, proc_fixture.processes(tmp, nil, dir .. "/bin/tool")), "an open file under it")
  assert(held(dir .. "/bin/tool", proc_fixture.processes(tmp, dir .. "/bin/tool")), "a program run")
  assert(held(dir, proc_fixture.processes(tmp, dir .. "/bin/tool")), "a program run from under it")
  assert(sys.symlink(dir .. "/bin/tool", real .. "/other-name"))
  assert(held(dir .. "/bin/tool", proc_fixture.processes(tmp, real .. "/other-name")), "a program run by another name")
  assert(not held(dir, proc_fixture.processes(tmp, real .. "/tree-2", real .. "/tree-2")), "a sibling named alike")
  assert(Fs.mkdirs(real .. "/empty"))
  assert(holders.of_proc(real .. "/empty") == nil, "no process shown")
end

--- This process is the one a `/proc` links as its own, whatever its id: in one mounted for another pid namespace the id
--- getpid(2) gives is another process's, which holds what it holds. Of the programs run, its own counts.
local function test_the_own_process_is_the_one_proc_names(tmp: string)
  local program = assert(sys.realpath(tmp)) .. "/tool"
  assert(Fs.write(program, "x"))
  local procs = tmp .. "/procs"
  local own = tostring(sys.getpid())
  assert(Fs.mkdirs(procs .. "/" .. own))
  assert(sys.symlink(program, procs .. "/" .. own .. "/exe"))
  assert(holders.holder_of(program, assert(holders.of_proc(procs))) == sys.getpid(), "skipped by its number alone")
  assert(sys.symlink(own, procs .. "/self"))
  assert(holders.holder_of(program, assert(holders.of_proc(procs))) == nil, "its own")
  assert(holders.holder_of(program, assert(holders.programs(procs))) == sys.getpid(), "its own program")
end

--- Of the programs run, a file only open is none, one run under another name is one, and a `/proc` that shows no process
--- tells nothing.
local function test_programs_are_what_processes_run(tmp: string)
  local tool = assert(sys.realpath(tmp)) .. "/tool"
  assert(Fs.write(tool, "x"))
  assert(sys.symlink(tool, tmp .. "/other-name"))
  local function runs(procs: string): boolean
    return holders.holder_of(tool, assert(holders.programs(procs))) == proc_fixture.NO_PID
  end
  assert(runs(proc_fixture.processes(tmp, tmp .. "/other-name")))
  assert(not runs(proc_fixture.processes(tmp, nil, tool)))
  assert(Fs.mkdirs(tmp .. "/empty"))
  assert(holders.programs(tmp .. "/empty") == nil)
end
