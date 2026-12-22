--- The cases of cosmic.child whose child runs a file: this program again,
--- past its launcher, where a shell would need the system's. They declare
--- `tool`: a file run builds the tree the file sits in, which loads far
--- more of the program than a `lua` declaration holds. The cases whose
--- child is sandboxed are in cosmic/child_sandbox_tool_test.tl, which needs
--- a sandbox the host gives, and what a platform with none does is here.
--- The cases whose child only runs a chunk are in cosmic/child_lua_test.tl;
--- the cases that start nothing are in cosmic/child_test.tl.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Clock = require("cosmic.clock")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local child_lua_fixture = require("internal.build.child_lua_fixture")
local child_tool_fixture = require("internal.build.child_tool_fixture")
local tool_fixture = require("internal.build.tool_fixture")

--- What the tests read: /proc, where a test finds a child's processes;
--- the program itself (`tool`), which every child is, started past its
--- launcher so that no host program is read; and `nests`, for a child
--- sandboxed in a root of its own.
Test.policy{
  profiles = { "cosmic", "proc" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

--- Whether a process `pid` runs: `kill(pid, 0)` succeeds.
local function running(pid: integer): boolean
  local alive, _ = sys.kill(pid, 0)
  return alive
end
local function path_exists(path: string): boolean
  local answer = assert(Fs.status(path)).exists
  return answer
end

local function output(dir: string, name: string): integer, string
  local path = dir .. "/" .. name
  return assert(Fs.open_write(path)):release(), path
end

--- This program again, past its launcher ([`Test.cosmic`]),
--- running the Teal chunk `chunk` with `args` as its `...`: the child
--- each test starts, where a shell would need the system's. The argv
--- and options, for [`Child.run`] or [`Child.start`].
local function lua(chunk: string, args?: {string}, opts?: Child.Options): {string}, Child.Options
  local started = child_lua_fixture.lua(chunk, args, opts)
  return started.argv, started.options
end

local sleeping, AGAIN = child_tool_fixture.sleeping, child_lua_fixture.AGAIN

--- A child that catches nothing is ended by a timeout's SIGTERM, not
--- left for the SIGKILL after the grace period. The same of a child in a
--- sandbox of its own is in cosmic/child_sandbox_tool_test.tl.
local function test_a_timeout_ends_a_child_that_catches_nothing()
  local r = assert(Child.run(lua(sleeping(100000), nil,
    { timeout_ns = Clock.ms(200), process_group = false })))
  assert(r.timed_out and r.signal == sys.SIGTERM, "ended by " .. tostring(r.signal))
end

local function test_spawn_validates_fds_and_preserves_cloexec_stdio(tmp: string)
  local fixture = tmp .. "/driver.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local function this(chunk: string, opts: Child.Options, word?: string): Test.Start
  local words: mut {string} = { "-e", chunk }
  if word ~= nil then words[#words + 1] = word end
  return Test.cosmic(words, opts)
end
return function(argv: {string}): integer
  local _, _ = Fs.close(11)
  local invalid_start = this("", { timeout_ns = Child.FOREVER, stdout = 11, env = {} })
  local invalid, _ = Child.start(invalid_start.argv, invalid_start.options)
  if invalid ~= nil then
    local _, _ = invalid:close()
    return 20
  end
  -- A file of its own, not /dev/null: a child whose fd 0 exec closed
  -- starts with /dev/null there, and would read nothing.
  assert(Fs.close(0))
  local fd = assert(Fs.open_read((argv[1] or ""))):release()
  assert(fd == 0)
  local started = this("local Fs = require('cosmic.fs') " ..
    "local expected = ... local got, _ = Fs.take(0, 64) if got == expected then return 0 end return 1",
    { timeout_ns = Child.FOREVER, stdin = fd, process_group = false, env = {} }, "stdin's own")
  local result = assert(Child.run(started.argv, started.options))
  return if result.ok then 0 else 21 end
end
]]))
  local stdin = tmp .. "/stdin"
  assert(Fs.write(stdin, "stdin's own"))
  local started = Test.cosmic({ fixture, stdin })
  local result = assert(Child.run(started.argv, started.options))
  assert(result.ok, "descriptor fixture exited " .. tostring(result.code))
end

local function test_run_forwards_parent_cancellation_after_group_cleanup(tmp: string)
  local ready = tmp .. "/ready"
  local descendant_path = tmp .. "/descendant"
  local fixture = tmp .. "/driver.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local Test = require("cosmic.test")
local AGAIN <const> = ]] .. string.format("%q", AGAIN) .. [[

return function(argv: {string}): integer
  local words: mut {string} = { "-e" }
  words[#words + 1] = AGAIN .. "local h = again('" .. ]] .. string.format("%q", sleeping(30000)) .. [[ ..
    "', { timeout_ns = -1, process_group = false }) local Fs = require('cosmic.fs') local pid, ready = ... " ..
    "if pid == nil or ready == nil then return 2 end " ..
    "assert(Fs.write(pid, tostring(h.pid))) assert(Fs.write(ready, 'ready')) local _, _ = h:wait()"
  words[#words + 1] = (argv[1] or "")
  words[#words + 1] = (argv[2] or "")
  local started = Test.cosmic(words, { timeout_ns = Child.FOREVER, env = {} })
  local result, trouble = Child.run(started.argv, started.options)
  if not result then error(trouble) end
  local finished = assert(result)
  return finished.code or 1
end
]]))
  local fd, diagnostic = output(tmp, "driver.log")
  local started = Test.cosmic({ fixture, descendant_path, ready },
    { timeout_ns = Child.FOREVER, stdout = fd, stderr = fd, process_group = false })
  local driver = assert(Child.start(started.argv, started.options))
  -- The driver is a nested cosmic that compiles its fixture before it
  -- spawns anything; on the checked core, on a loaded runner, that has
  -- taken more than 3 s. The wait ends as soon as it is ready.
  local deadline = Clock.monotonic_ns() + Clock.seconds(30)
  local said, _ = Fs.read(ready)
  while said ~= "ready" and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(10))
    said, _ = Fs.read(ready)
  end
  local log, _ = Fs.read(diagnostic)
  assert(path_exists(ready) and assert(Fs.read(ready)) == "ready",
    "driver did not report readiness; log=" .. (log or "<none>"))
  local descendant = assert(child_lua_fixture.host_pid(driver.pid, assert(math.tointeger((assert(tonumber(
    assert(Fs.read(descendant_path)):match("%d+"))))))))
  assert(driver:stop(sys.SIGTERM))
  -- Generous, as the start was: a driver that ignored the signal is
  -- told apart by the signal its Result names, not by the time.
  local stopped = assert(driver:wait(Clock.seconds(8)))
  assert(Fs.close(fd))
  local stopped_log, _ = Fs.read(diagnostic)
  assert(stopped.signal == sys.SIGTERM,
    "driver cancellation result code=" .. tostring(stopped.code) ..
      " signal=" .. tostring(stopped.signal) .. " log=" ..
      (stopped_log or "<none>"))
  local gone_by = Clock.monotonic_ns() + Clock.seconds(1)
  while running(descendant) and Clock.monotonic_ns() < gone_by do
    local _, _ = Clock.sleep(Clock.ms(10))
  end
  assert(not running(descendant))
end

--- A driver that starts a sleeping child, with `ends_with_parent` as
--- `ends`, writes its pid and then readiness, and waits on it; the
--- host pid of that child once the driver is ready.
local function start_a_driver(tmp: string, ends: boolean): Child.Handle, integer
  local ready = tmp .. "/ready"
  local descendant_path = tmp .. "/descendant"
  local fixture = tmp .. "/driver.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local Test = require("cosmic.test")
local AGAIN <const> = ]] .. string.format("%q", AGAIN) .. [[

return function(argv: {string}): integer
  local words: mut {string} = { "-e" }
  words[#words + 1] = "local Fs = require('cosmic.fs') local pid, ready = ... " ..
    "assert(Fs.write(pid!, tostring(require('cosmic.sys').getpid()))) assert(Fs.write(ready!, 'ready')) " ..
    "local _, _ = require('cosmic.clock').sleep(30000000000)"
  words[#words + 1] = (argv[1] or "")
  words[#words + 1] = (argv[2] or "")
  local started = Test.cosmic(words, { timeout_ns = Child.FOREVER, env = {},
    process_group = false, ends_with_parent = ]] .. tostring(ends) .. [[ })
  local h = assert(Child.start(started.argv, started.options))
  local _, _ = h:wait()
  return 0
end
]]))
  local fd, diagnostic = output(tmp, "driver.log")
  local started = Test.cosmic({ fixture, descendant_path, ready },
    { timeout_ns = Child.FOREVER, stdout = fd, stderr = fd, process_group = false })
  local driver = assert(Child.start(started.argv, started.options))
  local deadline = Clock.monotonic_ns() + Clock.seconds(30)
  local said, _ = Fs.read(ready)
  while said ~= "ready" and Clock.monotonic_ns() < deadline do
    local _, _ = Clock.sleep(Clock.ms(10))
    said, _ = Fs.read(ready)
  end
  assert(Fs.close(fd))
  local log, _ = Fs.read(diagnostic)
  assert(said == "ready", "driver did not report readiness; log=" .. (log or "<none>"))
  local descendant = assert(child_lua_fixture.host_pid(driver.pid, assert(math.tointeger((assert(tonumber(
    assert(Fs.read(descendant_path)):match("%d+"))))))))
  return driver, descendant
end

--- Whether `pid` runs: a zombie, which a subreaper of this process's
--- may hold unreaped once its parent is gone, has ended. Off Linux, where
--- launchd reaps an orphan, whether it is there at all.
local function runs(pid: integer): boolean
  if assert(sys.uname()).sysname ~= "Linux" then
    local there, _ = sys.kill(pid, 0)
    return there == true
  end
  local stat, _ = Fs.read("/proc/" .. tostring(pid) .. "/stat")
  return stat ~= nil and stat:match("%) (%a)") ~= "Z"
end

--- Whether `pid` is gone within `ns`.
local function gone_within(pid: integer, ns: integer): boolean
  local by = Clock.monotonic_ns() + ns
  while runs(pid) and Clock.monotonic_ns() < by do
    local _, _ = Clock.sleep(Clock.ms(10))
  end
  return not runs(pid)
end

--- A child started with `ends_with_parent` is ended when its parent is
--- killed (SIGKILL, which no handler sees); without it, it lives on.
--- On macOS a watcher the start leaves behind ends it.
local function test_a_child_ends_with_a_killed_parent_when_asked(tmp: string)
  local kept_dir, ended_dir = tmp .. "/kept", tmp .. "/ended"
  assert(Fs.mkdirs(kept_dir))
  assert(Fs.mkdirs(ended_dir))
  local driver, descendant = start_a_driver(kept_dir, false)
  assert(driver:stop(sys.SIGKILL))
  local _ = assert(driver:wait(Clock.seconds(8)))
  local outlived = not gone_within(descendant, Clock.ms(500))
  local _, _ = sys.kill(descendant, sys.SIGKILL)
  assert(outlived, "a child started without ends_with_parent ended with its parent")
  driver, descendant = start_a_driver(ended_dir, true)
  assert(driver:stop(sys.SIGKILL))
  local _ = assert(driver:wait(Clock.seconds(8)))
  local ended = gone_within(descendant, Clock.seconds(5))
  if not ended then local _, _ = sys.kill(descendant, sys.SIGKILL) end
  assert(ended, "a child started with ends_with_parent outlived its killed parent")
end

--- A caller writing to a `stdin = "stream"` child that has gone gets
--- EPIPE, not SIGPIPE: the write fails and this process lives on. Run
--- in a relaunched process, since one that already ignores SIGPIPE (a
--- test runner that fed some child `input`) has no case to show.
local function test_writing_to_a_gone_stdin_stream_fails_instead_of_ending(tmp: string)
  local _ = Test.relaunch()
  local script = tmp .. "/writes.tl"
  assert(Fs.write(script, [[
local Child = require("cosmic.child")
local Test = require("cosmic.test")
return function(): integer
  -- The child closes its end of the pipe and lingers; writing a chunk
  -- past what the pipe holds meets the closed end whenever it closes.
  local started = Test.cosmic({ "-e", "require('cosmic.sys').close(0) local _, _ = require('cosmic.clock').sleep(5000000000)" },
    { timeout_ns = Child.FOREVER, stdin = "stream", env = {} })
  local h = assert(Child.start(started.argv, started.options))
  local stdin = assert(h.stdin_stream)
  local chunk = string.rep("x", 1 << 20)
  local ok, trouble = true, ""
  for _ = 1, 8 do
    local wrote, why = stdin:write(chunk)
    if not wrote then
      ok, trouble = false, tostring(why)
      break
    end
  end
  print(tostring(ok) .. " " .. trouble)
  local _, _ = h:stop()
  return 0
end
]]))
  local started = Test.cosmic({ script }, { cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.signal == nil and r.ok, "ended by signal " .. tostring(r.signal) .. ": " ..
      tostring(r.stderr))
  assert(assert(r.stdout):find("^false "), r.stdout)
end

--- A handle that has settled has no process left to signal, and the
--- refusal, which is no system call's, names the module.
local function test_stopping_a_reaped_child_names_the_module()
  local started = Test.cosmic({ "-e", "local _ = 1" }, { timeout_ns = Child.FOREVER })
  local h = assert(Child.start(started.argv, started.options))
  assert(h:wait())
  local stopped, why = h:stop()
  assert(stopped == nil and why.message == "child: process already reaped", tostring(why))
end

--- Where the platform has no sandbox for a child (anything but Linux), a
--- start with a `sandbox` fails and says why, as a kernel that cannot
--- sandbox refuses. A platform that has one runs the child, in
--- cosmic/child_sandbox_tool_test.tl.
local function test_a_sandboxed_child_is_refused_where_the_platform_has_no_sandbox(tmp: string)
  if assert(sys.uname()).sysname == "Linux" then
    Test.skip("a platform with a sandbox answers this where a test requires one")
  end
  local reads = confine.itself()
  reads[#reads + 1] = tmp
  local r, trouble = Child.run(lua("local _ = 1", nil,
    { timeout_ns = Child.FOREVER, cwd = tmp, sandbox = { unveil = { reads = reads }, offline = true } }))
  assert(r == nil, "a child started in a sandbox where the platform has none")
  -- Only as a kernel that cannot sandbox refuses.
  local refused = false
  for _, errno in ipairs({ sys.ENOSYS, sys.EPERM, sys.EACCES, sys.EINVAL, sys.ENOSPC }) do
    if trouble.message == "child: start: " .. sys.errno_message(errno) then refused = true end
  end
  assert(refused, trouble)
end

--- A caught signal ends a wait, timed or not, and the child with it:
--- `wait(0)` is how a caller ends a child whose time is up, and a
--- signal caught first must not leave that child running. The signal
--- stays with the guard however many waits see it, and ends the
--- process when the guard closes. The guard lives in a nested cosmic:
--- closing it delivers SIGTERM to whatever process holds it.
local function test_guard_keeps_a_signal_and_delivers_it_on_close(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/guarded.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local type Failure = require("cosmic.failure")
local Signal = require("cosmic.signal")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Clock = require("cosmic.clock")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local function this(chunk: string): Child.Handle
  local started = Test.cosmic({ "-e", chunk }, { timeout_ns = Child.FOREVER, env = {} })
  return (assert(Child.start(started.argv, started.options)))
end
return function(argv: {string}): integer
  do
    local guard = assert(Signal.guard())
    local timed = this("local _, _ = require('cosmic.clock').sleep(30000000000)")
    local untimed = this("local _, _ = require('cosmic.clock').sleep(30000000000)")
    local done = this("return 3")
    -- Until `done` has exited, its status unclaimed: on its exit watch,
    -- or, for a child with none (a Linux without pidfd_open, or Darwin's
    -- kqueue refusing a child that has already exited, ESRCH), until
    -- /proc shows it a zombie, where there is a /proc. On Darwin the
    -- watch can be readable a moment before waitpid can reap the child;
    -- a wait that finds it so waits out the exit (cosmic/child/init.tl's
    -- `exited`), so this wait is exact there too.
    if done._exit_fd >= 0 then
      assert(Poll.readable(done._exit_fd, Clock.seconds(8)))
    else
      local stat_path = "/proc/" .. tostring(done.pid) .. "/stat"
      local by = Clock.monotonic_ns() + Clock.seconds(8)
      while true do
        local stat, _ = Fs.read(stat_path)
        if stat == nil or stat:match("^%d+ %b() Z") ~= nil then break end
        assert(Clock.monotonic_ns() < by, "the child did not exit")
        local _, _ = Clock.sleep(Clock.ms(10))
      end
    end
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    local answers: mut {string} = {}
    for _, wait in ipairs({ function(): (Child.Result) | (nil, Failure) return timed:wait(0) end,
        function(): (Child.Result) | (nil, Failure) return untimed:wait() end }) do
      local r, trouble = wait()
      answers[#answers + 1] = tostring(r == nil) .. " " .. tostring(trouble)
    end
    local timed_alive, _ = sys.kill(timed.pid, 0)
    answers[#answers + 1] = tostring(not timed_alive)
    local untimed_alive, _ = sys.kill(untimed.pid, 0)
    answers[#answers + 1] = tostring(not untimed_alive)
    local later, _ = timed:wait()
    answers[#answers + 1] = tostring(later ~= nil)
    local finished = assert(done:wait())
    answers[#answers + 1] = tostring(finished.code) .. " " .. tostring(finished.timed_out)
    answers[#answers + 1] = tostring(guard:cancelled())
    assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
    assert(guard:close())
  end
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  local cancelled = "true child: cancelled by signal " .. tostring(sys.SIGTERM)
  local expected = table.concat({ cancelled, cancelled, "true", "true", "true",
    "3 false", tostring(sys.SIGTERM) }, "|")
  local got, _ = Fs.read(report)
  assert(got == expected, tostring(got) .. " " .. tostring(r.stderr))
  assert(r.signal == sys.SIGTERM, "code=" .. tostring(r.code) .. " " .. tostring(r.stderr))
end

--- A run inside a guard holds a guard of its own: its child runs, and
--- a signal ends it as it would anywhere, which the caller's guard
--- then sees rather than the process dying of it; a run begun after
--- that signal runs to its end. The nested cosmic releases its guard,
--- and outlives the signal its child sent it.
local function test_a_run_inside_a_guard_is_cancelled_and_leaves_the_signal_to_it(tmp: string)
  local report = tmp .. "/report"
  local fixture = tmp .. "/run_inside.tl"
  assert(Fs.write(fixture, [[
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local type Failure = require("cosmic.failure")
local Test = require("cosmic.test")
local function run(chunk: string): (Child.Result) | (nil, Failure)
  local started = Test.cosmic({ "-e", chunk }, { env = {}, timeout_ns = Clock.seconds(30) })
  return Child.run(started.argv, started.options)
end
return function(argv: {string}): integer
  local answers: mut {string} = {}
  local guard = assert(Signal.guard())
  local r, why = run("local sys = require('cosmic.sys') " ..
    "assert(sys.kill(" .. tostring(sys.getpid()) .. ", sys.SIGTERM)) " ..
    "local _, _ = require('cosmic.clock').sleep(30000000000)")
  answers[#answers + 1] = tostring(r == nil) .. " " .. tostring(why)
  answers[#answers + 1] = if why ~= nil then why.kind else "" end
  answers[#answers + 1] = tostring(guard:cancelled())
  local after = assert(run("return 4"))
  answers[#answers + 1] = tostring(after.code)
  local released, _ = guard:release()
  answers[#answers + 1] = tostring(released)
  assert(Fs.write((argv[1] or ""), table.concat(answers, "|")))
  return 0
end
]]))
  local started = Test.cosmic({ fixture, report },
    { stderr = "capture", timeout_ns = Clock.seconds(60) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == table.concat({ "true child: cancelled by signal " .. term, "cancelled", term, "4", term }, "|"),
    tostring(got))
end

--- A program that starts a child under no policy loads none of the sandbox and relay modules: cosmic.child requires
--- them where a start holds its child to a policy or serves it a relay, not at its top.
local function test_a_start_under_no_policy_loads_no_sandbox_module(tmp: string)
  local env = Test.environment()
  env["COSMIC_PROFILE"] = tmp .. "/prof"
  -- No program is in sight of the worker but this one, which needs its start's environment: the child is a path that
  -- is not there, so the start goes the whole way to the spawn, which refuses it.
  local started = Test.cosmic({ "-e", 'local Child = require("cosmic.child") ' ..
      'local r, _ = Child.run({ "/nonexistent/program" }, { timeout_ns = 30000000000 }) print(r == nil)' },
    { env = env, cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok and r.stdout == "true\n", tostring(r.stdout) .. tostring(r.stderr))
  local loaded = tool_fixture.loaded(tmp .. "/prof")
  assert(loaded["cosmic.child"] == true, "the profile names no load of cosmic.child")
  for _, name in ipairs({ "cosmic.sandbox", "cosmic.sandbox.policy", "cosmic.sandbox.seatbelt", "cosmic.sandbox.tailnet",
      "internal.cosmic.relay_config", "internal.cosmic.relay_start" }) do
    assert(loaded[name] ~= true, "a start under no policy loaded " .. name)
  end
end
