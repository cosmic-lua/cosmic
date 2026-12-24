--- Worked examples for [`cosmic.child`], shown by `cosmic docs` under the
--- symbol each one demonstrates and run by `cosmic test` like any other
--- test -- see doc/design.md's `examples` table.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- What the examples start, as a program would: this program
--- itself, past its launcher ([`Proc.relaunch_command`]), so no start
--- takes a shell. The `false` each gives leaves out a file run's own script,
--- which would else be what the child runs.
Test.policy{ profiles = { "cosmic" }, grants = { { path = "o/bin", letters = "rx" } } }

local Example = {} -- checked: literal_needs_type

--- Several children at once, and Ctrl-C ends them before it ends this
--- process: the guard holds SIGHUP, SIGINT and SIGTERM while they run, each
--- round asks whether one came, and leaving the guard's scope delivers
--- it again once every child is gone.
function Example.guard()
  local guard <close> = assert(Signal.guard())
  local running: mut {Child.Handle} = {}
  for i = 1, 3 do
    -- cosmic again, past its launcher and not a file run's own script
    -- (`false`), exiting with its i.
    local argv, env, fds = Proc.relaunch_command({ "-e", "return " .. tostring(i) }, nil, nil, false)
    if argv == nil then error(tostring(env)) end
    table.insert(running, (assert(Child.start(argv, { timeout_ns = Child.FOREVER, env = env, fds = fds }))))
  end
  while #running > 0 and guard:cancelled() == 0 do
    local done, trouble = Child.wait_any(running, Clock.ms(100))
    if done == nil and trouble.kind ~= "timeout" then error(tostring(trouble)) end
    local still: mut {Child.Handle} = {}
    for _, h in ipairs(running) do
      if rawequal(h, done) then
        local result = assert(h:wait())
        print(tostring(result.code))
      else
        still[#still + 1] = h
      end
    end
    running = still
  end
  for _, h in ipairs(running) do
    assert(h:close())
  end
end

--- A supervisor that reports what it was running when a signal
--- interrupts it: it asks the guard after each round, closes the
--- handles still running, which ends their children, and releases the
--- guard rather than closing it, so the signal does not end this
--- process before its report is out. The SIGTERM it sends itself
--- stands in for a Ctrl-C or a `kill`.
function Example.supervisor()
  local guard <close> = assert(Signal.guard())
  local running: mut {Child.Handle} = {}
  local names: mut {Child.Handle:string} = {}
  for _, name in ipairs({ "build", "upload" }) do
    -- cosmic again, past its launcher, sleeping a minute.
    local argv, env, fds = Proc.relaunch_command({ "-e",
      "local _, _ = require('cosmic.clock').sleep(60 * 1000000000)" }, nil, nil, false)
    if argv == nil then error(tostring(env)) end
    local h = assert(Child.start(argv, { timeout_ns = Child.FOREVER, env = env, fds = fds }))
    running[#running + 1] = h
    names[h] = name
  end
  local report: mut {string} = {}
  while #running > 0 and guard:cancelled() == 0 do
    local done, trouble = Child.wait_any(running, Clock.ms(100))
    if done == nil and trouble.kind ~= "timeout" then error(tostring(trouble)) end
    local still: mut {Child.Handle} = {}
    for _, h in ipairs(running) do
      if rawequal(h, done) then
        local result = assert(h:wait())
        report[#report + 1] = assert(names[h]) .. (if result.ok then " ok" else " failed" end)
      else
        still[#still + 1] = h
      end
    end
    running = still
    -- Stands in for a Ctrl-C that comes while the children run.
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
  end
  for _, h in ipairs(running) do
    assert(h:close())
    report[#report + 1] = assert(names[h]) .. " interrupted"
  end
  local caught = assert(guard:release())
  for _, line in ipairs(report) do
    print(line)
  end
  -- A program would exit with this status, as a shell's does for a
  -- command a signal ended.
  local status = if caught ~= 0 then 128 + caught else 0 end
  assert(status == 128 + sys.SIGTERM, tostring(status))
end

--- One child supervised as a shell supervises a command: each signal
--- sent to this process alone is passed on to the child, and releasing
--- the guard, rather than closing it, re-raises the last one only if
--- the child died of it or never got it -- a child that handled Ctrl-C
--- and exited 0 leaves this process running. The last take follows the
--- release, which keeps a signal that lands between them.
function Example.release()
  local guard <close> = assert(Signal.guard())
  -- cosmic again, past its launcher, running an empty chunk.
  local argv, env, fds = Proc.relaunch_command({ "-e", "" }, nil, nil, false)
  if argv == nil then error(tostring(env)) end
  local h = assert(Child.start(argv, { timeout_ns = Child.FOREVER, env = env, fds = fds }))
  local result: Child.Result?
  while result == nil do
    local state = assert(h:try_wait())
    if state.finished then
      result = state.result
    else
      local taken = guard:take()
      if taken ~= 0 then assert(h:stop(taken)) end
      local _, _ = Clock.sleep(Clock.ms(10))
    end
  end
  local finished = assert(result)
  local caught = assert(guard:release())
  local untaken = guard:take()
  if caught ~= 0 and (untaken ~= 0 or finished.signal == caught) then
    assert(sys.kill(sys.getpid(), caught))
  end
  print(tostring(finished.code))
end

--- A child's output read as it comes rather than once it has exited:
--- a filter fed through its stdin stream while its stdout stream is
--- read, neither side stalling on the other however much goes through.
function Example.start()
  -- cosmic again, past its launcher, as a filter: stdin to
  -- stdout, upper-cased, until stdin ends.
  local argv, env, fds = Proc.relaunch_command({ "-e", [[
local Fs = require("cosmic.fs")
while true do
  local s = Fs.stdin:read(65536)!
  if s == false then break end
  assert(Fs.stdout:write(s:upper()))
end]] }, nil, nil, false)
  if argv == nil then error(tostring(env)) end
  local h <close> = assert(Child.start(argv,
    { timeout_ns = Child.FOREVER, env = env, fds = fds, stdin = "stream", stdout = "stream" }))
  local stdin = assert(h.stdin_stream)
  assert(stdin:write("streamed\n"))
  assert(stdin:close())
  assert(Stream.copy(assert(h.stdout_stream), Stream.to_fd(Fs.stdout.fd)))
  assert(assert(h:wait()).ok)
end

--- A child's output shown as it comes and kept as well, as `tee` does:
--- stdout is a "stream", read a line at a time, and each line is printed
--- the moment the child writes it and collected for after the wait.
function Example.tee()
  -- cosmic again, past its launcher, writing two lines.
  local argv, env, fds = Proc.relaunch_command({ "-e", [[
local Fs = require("cosmic.fs")
assert(Fs.stdout:write("compiling\n"))
assert(Fs.stdout:write("linking\n"))]] }, nil, nil, false)
  if argv == nil then error(tostring(env)) end
  local h <close> = assert(Child.start(argv, { timeout_ns = Child.FOREVER, env = env, fds = fds, stdout = "stream" }))
  local lines = Stream.lines(assert(h.stdout_stream))
  local kept: mut {string} = {}
  for line in lines:each() do
    print(line)
    kept[#kept + 1] = line
  end
  assert(lines:failure() == nil, lines:failure())
  assert(assert(h:wait()).ok)
  assert(#kept == 2 and kept[1] == "compiling" and kept[2] == "linking")
end

--- Both outputs forwarded in bounded rounds to separate borrowed Writers;
--- a byte limit resumes the transfer without changing the child's status.
function Example.drain()
  local argv, env, fds = Proc.relaunch_command({ "-e", [[
local Fs = require("cosmic.fs")
assert(Fs.stdout:write("output\n"))
assert(Fs.stderr:write("diagnostic\n"))]] }, nil, nil, false)
  if argv == nil then error(tostring(env)) end
  local h <close> = assert(Child.start(argv,
    { timeout_ns = Child.FOREVER, env = env, fds = fds, stdout = "stream", stderr = "stream" }))
  local options: Child.DrainOptions = {
    stdout = Stream.to_fd(Fs.stdout.fd), stderr = Stream.to_fd(Fs.stderr.fd),
    timeout_ns = Clock.seconds(5), max_bytes = 8,
  }
  while true do
    local drained = h:drain(options)
    if drained.kind == "eof" then break end
    assert(drained.kind == "limit", drained.kind .. ": " .. drained.reason)
  end
  assert(assert(h:wait()).ok)
end

return Example -- checked: export_not_declared
