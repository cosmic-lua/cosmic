--- [`cosmic.sandbox.held_run`]: a program held to a policy that nests, run by a process whose standard output and
--- error are files open for writing alone, which [`Child.start`] would refuse to hand it, writes them through pumps.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local HeldRun = require("cosmic.sandbox.held_run")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Proc = require("cosmic.proc")
local type Sandbox = require("cosmic.sandbox")
local type Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")

--- The temporary directory, this program, which runs the script, the held program and the pumps, the system's programs (this program's file is a script /bin/sh runs), and `nest`,
--- which the held program promises. A host with no sandbox to give cannot start it: the module is skipped there.
Test.policy{
  profiles = { "cosmic", "system" },
  loopback = { "127.0.0.1", "127.0.0.2" },
  grants = { { path = "o/bin", letters = "rx" }, { path = "o/cosmic.db", letters = "r" }, { calls = "nest" } },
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
  if code == 9 and ChildPolicy.unsandboxable(err) then Test.skip(err, ChildPolicy.need(err)) end
  assert(code == 4 and out == "out\n" and err == "err\n", tostring(code) .. ": " .. out .. err)
end

--- Without the relay the start is refused, and the refusal names HeldRun.run.
local function test_without_it_the_start_is_refused_naming_it(tmp: string)
  local code, out, err = ran(tmp, false)
  if code == 9 and err:find("not open for reading and writing", 1, true) == nil and ChildPolicy.unsandboxable(err) then
    Test.skip(err, ChildPolicy.need(err))
  end
  assert(code == 9 and out == "" and err:find("a file not open for reading and writing", 1, true) ~= nil and
      err:find("HeldRun.run (cosmic.sandbox.held_run)", 1, true) ~= nil, tostring(code) .. ": " .. err)
end

--- The held program of the routed runs: it asks its relay for `svc:8080`, says "ping" there, and, given a word,
--- stays until it is ended.
local ROUTED <const> = [[
local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Proc = require("cosmic.proc")
local conn = assert(Net.connect(Net.tcp("127.0.0.1", 3128), { timeout_ns = Clock.seconds(20) }))
assert(conn:write("CONNECT svc:8080 HTTP/1.1\r\nHost: svc:8080\r\n\r\n"))
local reply = ""
while reply:find("\r\n\r\n", 1, true) == nil do
  local data, why = conn:read(4096)
  assert(data is string, tostring(why))
  reply = reply .. data
end
assert(reply:find("^HTTP/1.1 200") ~= nil, reply)
assert(conn:write("ping"))
assert(conn:read(4) == "pong")
if (...) ~= nil then assert(Clock.sleep(Clock.seconds(120))) end
Proc.exit(4)
]]

--- What a routed run came to: its Result, or why there is none; how many connections its route made; and how often a
--- task beside it ran.
local record Routed
  mut result?: Child.Result
  mut why?: Failure
  mut dialled: integer
  mut ticks: integer
end

--- Runs [`ROUTED`] through HeldRun.run in a task, its `svc:8080` routed to a server of this test's own; with `cancel`,
--- the program stays, and the task is cancelled once it has had its answer.
local function routed(tmp: string, cancel: boolean): Routed
  searchable.open(tmp)
  local work = tmp .. "/work"
  assert(Fs.mkdirs(work))
  searchable.share(work)
  assert(Fs.write(work .. "/routed.tl", ROUTED))
  searchable.share(work .. "/routed.tl")
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { path = work, letters = "r" }, { connect = "svc:8080" } } }
  local seen: Routed = { dialled = 0, ticks = 0 }
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.2", 0)))
    local answered = Poll.notifier()
    local served = false
    local server = Poll.spawn(function()
      local conn, _ = listener:accept()
      if conn == nil then return end
      assert(conn:read(4) == "ping", "the server was not asked")
      assert(conn:write("pong"))
      served = true
      answered:notify_all()
      local _, _ = conn:read(1)
      local _, _ = conn:close()
    end)
    local over = false
    local ticker = Poll.spawn(function()
      while not over do
        assert(Clock.sleep(Clock.ms(5)))
        seen.ticks = seen.ticks + 1
      end
    end)
    local argv: mut {string} = { assert(Proc.executable()), work .. "/routed.tl" }
    if cancel then argv[#argv + 1] = "stay" end
    local runner = Poll.spawn(function()
      local result, why = HeldRun.run(argv, { policy = policy, cwd = "/", timeout_ns = Clock.seconds(60),
        routes = { ["svc:8080"] = function(_: string, _: integer, timeout_ns: integer): (Stream.Duplex) | (nil, Failure)
          seen.dialled = seen.dialled + 1
          local conn, failure = Net.connect(listener.address, { timeout_ns = timeout_ns })
          if conn == nil then return nil, failure end
          local duplex: Stream.Duplex = conn
          return duplex
        end } })
      seen.result = result
      if result == nil then seen.why = why end
      over = true
      answered:notify_all()
    end)
    if cancel then
      while not served and not over do assert(answered:wait()) end
      runner:cancel()
    end
    assert(runner:join(Clock.seconds(90)))
    assert(ticker:join())
    server:cancel()
    assert(listener:close())
  end)
  local why = seen.why
  if why ~= nil and why.kind ~= "cancelled" and ChildPolicy.unsandboxable(why.message) then
    Test.skip(why.message, ChildPolicy.need(why.message))
  end
  return seen
end

--- In a task of Poll.run, a held program's routed target is served by this process while the run waits on it.
local function test_a_held_program_reaches_a_route_of_this_process(tmp: string)
  local seen = routed(tmp, false)
  local result = assert(seen.result, tostring(seen.why))
  assert(result.code == 4 and seen.dialled == 1, tostring(result.code) .. ", dialled " .. tostring(seen.dialled))
  assert(seen.ticks >= 2, "the task beside the run ran " .. tostring(seen.ticks) .. " times")
end

--- A run whose task is cancelled ends its program, long before the program would, and fails as cancelled.
local function test_a_cancelled_run_ends_its_held_program(tmp: string)
  local started = Clock.monotonic_ns()
  local seen = routed(tmp, true)
  local why = tostring(seen.why)
  assert(seen.result == nil and seen.why!.kind == "cancelled", why)
  assert(Clock.monotonic_ns() - started < Clock.seconds(50), "the program was not ended")
end

--- A cancel that comes while the program starts, its relay not up yet, is the same failure, whenever it comes.
local function test_a_run_cancelled_as_it_starts_is_cancelled(tmp: string)
  searchable.open(tmp)
  local policy: Sandbox.Policy = { isolate = { "file" }, grants = { { connect = "svc:8080" } } }
  for _, after in ipairs({ 0, 5, 20, 40 }) do
    local seen: Failure? = nil
    Poll.run(function()
      local runner = Poll.spawn(function()
        local result, why = HeldRun.run({ assert(Proc.executable()), "-e", "return 0" }, { policy = policy, cwd = "/",
          timeout_ns = Clock.seconds(60),
          routes = { ["svc:8080"] = function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
            return nil, Failure.new("not dialled")
          end } })
        if result == nil then seen = why end
      end)
      assert(Clock.sleep(Clock.ms(after)))
      runner:cancel()
      assert(runner:join(Clock.seconds(60)))
    end)
    -- Nil where the program had ended first.
    local why = seen
    if why ~= nil and why.kind ~= "cancelled" then
      if ChildPolicy.unsandboxable(why.message) then
        Test.skip(why.message, ChildPolicy.need(why.message))
      end
      error("cancelled after " .. tostring(after) .. " ms: " .. tostring(why))
    end
  end
end

--- Outside a task nothing here could serve a route while the run waits: such a start is refused, naming what it needs.
local function test_a_routed_run_outside_a_task_is_refused()
  local policy: Sandbox.Policy = { grants = { { path = "/bin/true", letters = "rx" }, { connect = "svc:8080" } } }
  local none, why = HeldRun.run({ "/bin/true" }, { timeout_ns = Child.FOREVER, policy = policy,
    routes = { ["svc:8080"] = function(_: string, _: integer, _: integer): (Stream.Duplex) | (nil, Failure)
      return nil, Failure.new("not dialled")
    end } })
  local said = tostring(why)
  assert(none == nil, "a routed run held the thread that would serve it")
  if said:find("Poll.run", 1, true) == nil and ChildPolicy.unsandboxable(said) then
    Test.skip(said, ChildPolicy.need(said))
  end
  assert(said:find("held run: start: ", 1, true) ~= nil and said:find("in a task of Poll.run", 1, true) ~= nil, said)
end
