--- [`cosmic.sandbox.held_run`]: a program held to a policy that nests, run by a process whose standard output and
--- error are files open for writing alone, which [`Child.start`] would refuse to hand it, writes them through pumps.

local Child = require("cosmic.child")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local HeldRun = require("cosmic.sandbox.held_run")
local Proc = require("cosmic.proc")
local type Sandbox = require("cosmic.sandbox")
local type Stream = require("cosmic.stream")
local type TsStatus = require("cosmic.tailscale.node")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")

--- The temporary directory, this program, which runs the script, the held program and the pumps, the system's programs (this program's file is a script /bin/sh runs), and `nest`,
--- which the held program promises. A host with no sandbox to give cannot start it: the module is skipped there.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
  env = { "TMPDIR" },
  requires = { "sandbox" },
}

--- The script: it runs this program held to a policy that nests, through HeldRun.run where `relayed`, else through
--- Child.run, and exits with its code, or 9 and why on standard error where the run failed.
local function script(relayed: boolean): string
  local runs = if relayed then 'HeldRun.run(argv, { policy = policy, cwd = "/", timeout_ns = Child.FOREVER })' else
    'Child.run(argv, { policy = policy, cwd = "/", timeout_ns = Child.FOREVER })' end
  return 'local Child = require("cosmic.child")\n' ..
    'local HeldRun = require("cosmic.sandbox.held_run")\n' ..
    'local Fs = require("cosmic.fs")\n' ..
    'local Proc = require("cosmic.proc")\n' ..
    'local Sandbox = require("cosmic.sandbox")\n' ..
    'local _ = Child\nlocal _ = HeldRun\n' ..
    'local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { calls = "nest" } } }\n' ..
    'local argv = { (assert(Proc.executable())), "-e", ' ..
    '"print(\\"out\\") local _, _ = Fs.put(Fs.stderr, \\"err\\\\n\\") Proc.exit(4)" }\n' ..
    'local result, why = ' .. runs .. '\n' ..
    'if result == nil then local _, _ = Fs.put(Fs.stderr, tostring(why) .. "\\n") Proc.exit(9) end\n' ..
    'Proc.exit(result.code or 1)\n'
end

--- Runs the script in `tmp` with its standard output and error files open for writing alone: its code, and what
--- each file holds.
local function ran(tmp: string, relayed: boolean): integer, string, string
  searchable.open(tmp)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  searchable.share(work)
  assert(Fs.write(work .. "/run.tl", script(relayed)))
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

--- A node that is asked nothing: a run that names one is refused.
local class StandInNode is TsStatus.Dialer
  function status(self): (TsStatus.Status) | (nil, Failure)
    return nil, Failure.new("not asked")
  end

  function dial_duplex(self, _host: string, _port: integer, _timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("not dialled")
  end
end

--- A start whose connections a task of this process would serve is refused by name, before anything runs: the wait
--- holds the thread, and a `tailnet` dropped without a word would send the target to the host's network.
local function test_a_start_that_routes_connections_is_refused()
  local node: StandInNode = {}
  local policy: Sandbox.Policy = { grants = { { connect = "100.64.0.3:5432" } } }
  local function dial(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
    return nil, Failure.new("not dialled")
  end
  local by_node, node_why = HeldRun.run({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = policy, tailnet = node })
  assert(by_node == nil and tostring(node_why):find("held run: start: tailnet is not taken here", 1, true) ~= nil,
    tostring(node_why))
  local by_route, route_why = HeldRun.run({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = policy,
    routes = { ["100.64.0.3:5432"] = dial } })
  assert(by_route == nil and tostring(route_why):find("held run: start: routes is not taken here", 1, true) ~= nil,
    tostring(route_why))
end
