--- A fake build tool (`zig`, `codesign`) for internal/build/'s tests, run as a [`cosmic.fake`] main. It executes the
--- steps from the JSON that [`Fake.given`] reads, in this order, running each step only if its field is given:
---
--- - `tests`: writes `[$COSMIC_BOOT_TESTS]` and a newline to that file.
--- - `handed`: writes `[$COSMIC_REBUILD_LOCK_HANDED]` and a newline to that file.
--- - `write_args`: writes the tool's arguments, joined by spaces, and a newline to that file, replacing its contents.
---   `append_args` appends them at the end instead.
--- - `stdout`: writes the string to stdout as is.
--- - `trap`: holds SIGHUP, SIGINT and SIGTERM, and exits with that status when a signal arrives (checked while
---   waiting or sleeping).
--- - `wait_for`: waits until that file exists.
--- - `signal` (INT, TERM or KILL): sends the signal to `pid`, to its parent (`to` is "parent"), to its own process
---   group (`to` is "group"), like `kill $PPID` and `kill -- -$$` in a shell, or else to itself. Then it waits up to
---   two seconds for the signal to end it; if it is still running, it reports that and exits with status 4.
--- - `started`: writes an empty file at that path. By then, any signals configured by `trap` are already held.
--- - `starts`: starts the program at that path in its own process group. When this tool exits, it sends SIGTERM to
---   that child if it is still running.
--- - `sleep_ms`: sleeps for that many milliseconds. If `trap` ends the sleep, it writes the caught signal number to
---   `trapped` if given, and waits up to ten seconds for the child from `starts` to exit first.
---
--- Then it exits with `code`, or 0 if not given. An unknown key is refused with status 1.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Shape = require("cosmic.shape")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")

--- What a placed copy is given.
local record Given
  handed?: string
  tests?: string
  write_args?: string
  append_args?: string
  stdout?: string
  trap?: integer
  wait_for?: string
  signal?: string
  pid?: integer
  to?: string
  started?: string
  starts?: string
  sleep_ms?: integer
  trapped?: string
  code?: integer
end

local GIVEN <const> = Shape.record_of("Given"):strict()

local signals: {string:integer} = { INT = sys.SIGINT, TERM = sys.SIGTERM, KILL = sys.SIGKILL }

local function fail(why: string): integer
  local _, _ = Fs.stderr:write("tool fake: " .. why .. "\n")
  return 1
end

--- Sleeps for `ns` nanoseconds, a few milliseconds at a time. Returns true if `guard` catches a signal first.
local function slept_into_a_signal(ns: integer, guard: Signal.Guard?): boolean
  local deadline = Clock.monotonic_ns() + ns
  while Clock.monotonic_ns() < deadline do
    if guard ~= nil and guard:cancelled() ~= 0 then return true end
    assert(Clock.sleep(Clock.ms(5)))
  end
  return guard ~= nil and guard:cancelled() ~= 0
end

local function main(argv: {string}): integer
  local given, trouble = Shape.decode_into(Fake.given() or "{}", GIVEN.spec)
  if given == nil then return fail(tostring(trouble)) end
  local args = table.concat(argv, " ") .. "\n"
  if given.tests ~= nil then
    assert(Fs.write(given.tests, "[" .. (Env.get("COSMIC_BOOT_TESTS") or "") .. "]\n"))
  end
  if given.handed ~= nil then
    assert(Fs.write(given.handed, "[" .. (Env.get("COSMIC_REBUILD_LOCK_HANDED") or "") .. "]\n"))
  end
  if given.write_args ~= nil then assert(Fs.write(given.write_args, args)) end
  if given.append_args ~= nil then
    assert(Fs.append(given.append_args, args))
  end
  if given.stdout ~= nil then assert(Fs.stdout:write(given.stdout)) end
  local guard: Signal.Guard? = nil
  if given.trap ~= nil then
    local held, why = Signal.guard()
    if held == nil then return fail(tostring(why)) end
    guard = held
  end
  if given.wait_for ~= nil then
    while true do
      local there, _ = Fs.status(given.wait_for)
      if there ~= nil and there.exists then break end
      if slept_into_a_signal(Clock.ms(5), guard) then return given.trap or 0 end
    end
  end
  if given.signal ~= nil then
    local signal = signals[given.signal]
    if signal == nil then return fail("no signal " .. given.signal) end
    local pid = given.pid
    if pid == nil and given.to == "parent" then
      pid = sys.getppid()
    elseif pid == nil and given.to == "group" then
      local group, group_why = sys.getpgid(0)
      if group == nil then return fail(tostring(group_why)) end
      pid = -group
    elseif pid == nil and given.to ~= nil then
      return fail("no target " .. given.to)
    end
    local to_self = pid == nil
    pid = pid or sys.getpid()
    if pid == 0 or pid == -1 then return fail("refusing pid " .. tostring(pid)) end
    local sent, why = sys.kill(pid, signal)
    if not sent then return fail(tostring(why)) end
    if to_self then
      if slept_into_a_signal(Clock.seconds(2), guard) then return given.trap or 0 end
      fail("SIG" .. given.signal .. " sent to itself did not end it in 2 s")
      return 4
    end
  end
  if given.started ~= nil then assert(Fs.write(given.started, "")) end
  -- Held to the end: a handle nothing holds is collected, which ends its child.
  local begun: Child.Handle? = nil
  if given.starts ~= nil then
    begun = assert(Child.start({ given.starts }, { process_group = false, timeout_ns = Child.FOREVER }))
  end
  if given.sleep_ms ~= nil and slept_into_a_signal(Clock.ms(given.sleep_ms), guard) then
    if given.trapped ~= nil and guard ~= nil then
      assert(Fs.write(given.trapped, tostring(guard:cancelled())))
    end
    -- Exiting now would send SIGTERM to the child right after a signal sent to both, making SIGTERM the last signal
    -- the child catches.
    local deadline = Clock.monotonic_ns() + Clock.seconds(10)
    while begun ~= nil and Clock.monotonic_ns() < deadline do
      local state, _ = begun:try_wait()
      if state == nil or state.finished then break end
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    return given.trap or 0
  end
  local status = given.code or 0
  if guard ~= nil and guard:cancelled() ~= 0 then status = given.trap or 0 end
  -- Read here, so that it is held until now.
  if begun ~= nil and begun.pid == 0 then return fail("no child") end
  return status
end

return main
