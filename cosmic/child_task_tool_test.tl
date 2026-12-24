--- The cases of cosmic.child waiting in a task of [`Poll.run`]: each wait
--- goes through the run, so the other tasks run while a child does.
--- Each child is this program again, past its launcher, running a Lua
--- chunk, as in cosmic/child_tool_test.tl.

local Array = require("cosmic.array")
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Untyped = require("internal.build.untyped_fixture")

--- What the tests read: the program itself, which every child is,
--- started only to run a chunk (`lua`), and /proc, for the signal
--- dispositions a run restores.
Test.policy{
  profiles = { "cosmic", "proc" },
}

--- The functions of cosmic.child these tests call, of one copy of the module. A copy loaded again is no value of the
--- module's record, so a test reads the two functions it calls and not the module.
local record Entry
  run: function(argv: {string}, opts: Child.Options): (Child.Result) | (nil, Failure)
  start: function(argv: {string}, opts: Child.Options): (Child.Handle) | (nil, Failure)
end

--- cosmic.child over a raw table whose members `alter` replaces on a copy of
--- it. The module takes the one raw table the core has, so the members the
--- copy changed stand in the real table for the length of a call to `run` or
--- `start` and are put back after it: `start` asks for the exit watch once,
--- and the handle it returns waits on what it was given.
local function reloaded(alter: function(mut {string: any})): Entry
  local real = require("internal.cosmic.process") as mut {string: any} -- cast: to replace members by name -- checked: cast_refused
  local copy: mut {string: any} = {}
  for name, value in pairs(real) do
    copy[name] = value
  end
  alter(copy)
  local changed: mut {string: any} = {}
  for name, value in pairs(copy) do
    if real[name] ~= value then changed[name] = value end
  end
  --- Calls `call` with the changed members in the real table.
  local function standing(call: function())
    local before: mut {string: any} = {}
    for name, value in pairs(changed) do
      before[name] = real[name]
      real[name] = value
    end
    local ok, err = pcall(call)
    for name, value in pairs(before) do
      real[name] = value
    end
    if not ok then error(err, 0) end
  end
  return {
    run = function(argv: {string}, opts: Child.Options): (Child.Result) | (nil, Failure)
      local result: Child.Result? = nil
      local why: Failure? = nil
      standing(function()
        local r, w = Child.run(argv, opts)
        result, why = r, w
      end)
      local got = result
      if got ~= nil then return got end
      return nil, assert(why)
    end,
    start = function(argv: {string}, opts: Child.Options): (Child.Handle) | (nil, Failure)
      local handle: Child.Handle? = nil
      local why: Failure? = nil
      standing(function()
        local h, w = Child.start(argv, opts)
        handle, why = h, w
      end)
      local got = handle
      if got ~= nil then return got end
      return nil, assert(why)
    end,
  }
end

--- cosmic.child loaded again, over a raw table whose `exit_watch` gives
--- no descriptor, as a platform without one does: its waits look for
--- each exit every few milliseconds instead.
local function without_exit_watch(): Entry
  return reloaded(function(copy: mut {string: any})
    Untyped.put(copy, "exit_watch", function(_pid: integer): (integer) | (nil, string, integer)
      return nil, "no exit watch here", sys.ENOSYS
    end)
  end)
end

--- The module with an exit watch, and one without. Each is used after
--- the other, never at once: each copy's `collect` reaps every child
--- this process adopts, and would take a status the other's handle
--- waits for from under it.
local function both(): {Entry}
  return { { run = Child.run, start = Child.start }, without_exit_watch() }
end

--- This program again, past its launcher, running the Teal chunk `chunk`.
local function lua(chunk: string, opts?: Child.Options): {string}, Child.Options
  local started = Test.cosmic({ "-e", chunk }, opts)
  return started.argv, started.options
end

--- A chunk's statement that sleeps `ms` milliseconds.
local function sleep(ms: integer): string
  return 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").ms(' .. tostring(ms) .. ')) '
end

--- Runs `main` as a task beside one that ticks every 5 ms until `main`
--- returns; the result is how many times it ticked. A wait that held the
--- thread lets it tick once at most, so two ticks show the wait yielded,
--- however a loaded host stretches the 5 ms.
local function ticking(main: function()): integer
  local ticks: integer = 0
  Poll.run(function()
    local done = false
    local ticker = Poll.spawn(function()
      while not done do
        assert(Clock.sleep(Clock.ms(5)))
        ticks = ticks + 1
      end
    end)
    main()
    done = true
    assert(ticker:join())
  end)
  return ticks
end

--- A run of a child in a task lets the others run until it ends: a task
--- beside it ticks all the while, where a run that held the thread
--- would let it tick only once the child had exited. So does a run
--- whose child's exit has no descriptor, which looks for it in turn.
local function test_a_run_in_a_task_lets_the_others_run()
  for _, module in ipairs(both()) do
    local r: Child.Result? = nil
    local ticks = ticking(function()
      r = assert(module.run(lua(sleep(300) .. 'print("done")', { timeout_ns = Child.FOREVER, stdout = "capture" })))
    end)
    local finished = assert(r)
    assert(finished.ok and finished.stdout == "done\n", tostring(finished.stdout))
    assert(ticks >= 2, "the other task ticked " .. tostring(ticks) .. " times while the child ran")
  end
end

--- A wait in a task whose child has an exit watch waits on the watch
--- alone, with no slice to look for the exit by, and ends once the watch
--- is readable. The watch here is a pipe this test writes to, standing
--- in for the core's, which core/syscalls_tool_test.tl holds readable at
--- the exit: the child exits -- the core's own watch, opened beside it,
--- says so -- and the wait goes on through several slices of a wait
--- that looked, until the pipe is written. How soon after a child's last
--- act the core's watch is readable is the kernel's to say -- the
--- child's teardown and, on a busy host, its scheduling come first -- and
--- is not measured here: a whole suite run on a macOS runner has taken
--- some 6 ms over it.
local function test_a_wait_in_a_task_is_woken_by_its_exit_watch()
  local ends: sys.Pipe? = nil
  local type Watch = function(integer): (integer) | (nil, string, integer)
  local watch: Watch? = nil
  local module = reloaded(function(copy: mut {string: any})
    watch = copy.exit_watch as Watch -- cast: the raw table's `exit_watch` -- checked: cast_refused, map_field
    local made = assert(sys.pipe())
    ends = made
    Untyped.put(copy, "exit_watch", function(_pid: integer): (integer) | (nil, string, integer)
      return made.reader
    end)
  end)
  local pipe_ends = assert(ends, "the module was reloaded")
  local exit_watch = assert(watch, "the module was reloaded")
  local waited: Child.Result? = nil
  local early: boolean = false
  Poll.run(function()
    -- Not grouped: a grouped start makes an adopting process, whose waits
    -- wake every second to reap orphans, and so look.
    local h <close> = assert(module.start(lua(
      'local Fs = require("cosmic.fs") while Fs.stdin:read(4096)! ~= false do end',
      { timeout_ns = Child.FOREVER, stdin = "stream", process_group = false })))
    local exited = assert(exit_watch(h.pid))
    local waiter = Poll.spawn(function()
      waited = assert(h:wait())
    end)
    -- The waiter runs first: it finds the child running, and waits.
    assert(Clock.sleep(Clock.ms(1)))
    assert(assert(h.stdin_stream):close())
    assert(Poll.readable(exited, Clock.seconds(30)))
    assert(Clock.sleep(Clock.ms(50)))
    -- A wait that ended has closed the pipe's other end.
    early = waited ~= nil
    if not early then assert(sys.write(pipe_ends.writer, "x")) end
    assert(waiter:join(Clock.seconds(30)))
    assert(sys.close(exited))
    assert(sys.close(pipe_ends.writer))
  end)
  assert(not early, "a wait with an exit watch found its child's exit without it")
  local settled = assert(waited, "the waiter never finished")
  assert(settled.ok, tostring(settled.code))
end

--- Every child cosmic.child starts here has the core's exit watch: a
--- platform that has one gives it, rather than leaving the waits to
--- look for each exit in turn. Each child runs until its stdin closes,
--- so it is alive when the watch is asked for: a watch asked for after
--- a child has exited may be refused (ESRCH, on Darwin, where a kqueue
--- cannot watch an exited child), which the next test holds apart.
local function test_every_child_started_here_has_an_exit_watch()
  local given: integer = 0
  local refused: string = ""
  local module = reloaded(function(copy: mut {string: any})
    local watch = copy.exit_watch as function(integer): (integer) | (nil, string, integer) -- cast: the raw table's `exit_watch` -- checked: cast_refused, map_field
    Untyped.put(copy, "exit_watch", function(pid: integer): (integer) | (nil, string, integer)
      local fd, why, errno = watch(pid)
      if fd == nil then
        refused = why
        return nil, why, errno
      end
      given = given + 1
      return fd
    end)
  end)
  Poll.run(function()
    for _ = 1, 3 do
      local h <close> = assert(module.start(lua(
        'local Fs = require("cosmic.fs") while Fs.stdin:read(4096)! ~= false do end',
        { timeout_ns = Child.FOREVER, stdin = "stream", process_group = false })))
      assert(assert(h.stdin_stream):close())
      assert(assert(h:wait()).ok)
    end
  end)
  assert(given == 3, "an exit watch was given for " .. tostring(given) .. " of 3 children: " .. refused)
end

--- A child that has exited by the time its watch is asked for is waited
--- for as any other: a `run` or a `wait` returns its status, whether the
--- watch was refused, as a Darwin kqueue refuses one (ESRCH, "No such
--- process"), or not given at all. Here the watch is asked for after the
--- core's own, opened beside it, says the child has exited, and then
--- refused, which is what a child that exits at once meets on Darwin
--- when it wins the race against the start; `lua("")` is such a child.
local function test_a_child_that_exited_before_its_watch_was_asked_for_is_waited_for()
  local asked: integer = 0
  local module = reloaded(function(copy: mut {string: any})
    local watch = copy.exit_watch as function(integer): (integer) | (nil, string, integer) -- cast: the raw table's `exit_watch` -- checked: cast_refused, map_field
    Untyped.put(copy, "exit_watch", function(pid: integer): (integer) | (nil, string, integer)
      asked = asked + 1
      local fd, _, _ = watch(pid)
      if fd ~= nil then
        -- [`sys.poll`] returns the events of each descriptor it was given: one.
        assert((Array.at(assert(sys.poll({ fd }, { sys.POLLIN }, 30000)), 1) & sys.POLLIN) ~= 0,
          "the child did not exit")
        assert(sys.close(fd))
      end
      return nil, "No such process", sys.ESRCH
    end)
  end)
  Poll.run(function()
    for _ = 1, 3 do
      local r = assert(module.run(lua('require("cosmic.proc").exit(3)')))
      assert(not r.ok and r.code == 3, tostring(r.code))
    end
    local h <close> = assert(module.start(lua("")))
    assert(assert(h:wait(Clock.seconds(30))).ok)
  end)
  assert(asked == 4, "an exit watch was asked for " .. tostring(asked) .. " times, not 4")
end

--- A wait with a timeout ends the child at it, the other task ticking
--- meanwhile.
local function test_a_wait_in_a_task_ends_its_child_at_the_timeout()
  local timed: Child.Result? = nil
  local ticks = ticking(function()
    local h <close> = assert(Child.start(lua(sleep(100000))))
    timed = assert(h:wait(Clock.ms(200)))
  end)
  local ended = assert(timed, "the wait never answered")
  assert(ended.timed_out and ended.signal == sys.SIGTERM, tostring(ended.signal))
  assert(ticks >= 2, "the other task ticked " .. tostring(ticks) .. " times")
end

--- A cancelled task's wait returns nil and CANCELLED at once, and leaves
--- the child running for its handle; a run's, having ended its child.
local function test_a_cancelled_task_s_wait_answers_cancelled(tmp: string)
  for _, module in ipairs(both()) do
    local waited: string? = nil
    local running: boolean? = nil
    local ran: string? = nil
    local took: integer? = nil
    Poll.run(function()
      local h <close> = assert(module.start(lua(sleep(100000))))
      local waiter = Poll.spawn(function()
        local r, why = h:wait()
        assert(r == nil)
        waited = tostring(why)
      end)
      local report = tmp .. "/pid"
      local runner = Poll.spawn(function()
        local r, why = module.run(lua(
          'local Fs = require("cosmic.fs") local sys = require("cosmic.sys") ' ..
            'assert(Fs.write(' .. string.format("%q", report) .. ', tostring(sys.getpid()))) ' ..
            sleep(100000)))
        assert(r == nil)
        ran = tostring(why)
      end)
      local by = Clock.monotonic_ns() + Clock.seconds(30)
      while not assert(Fs.status(report)).exists and Clock.monotonic_ns() < by do
        assert(Clock.sleep(Clock.ms(5)))
      end
      local started = Clock.monotonic_ns()
      waiter:cancel()
      runner:cancel()
      assert(waiter:join(Clock.seconds(5)))
      assert(runner:join(Clock.seconds(5)))
      took = Clock.monotonic_ns() - started
      running = assert(h:try_wait()).finished == false
      local pid = assert(math.tointeger(tonumber((assert(Fs.read(report))))))
      local still, _ = sys.kill(pid, 0)
      assert(not still, "the run left its child running")
      assert(Fs.remove(report))
    end)
    assert(waited == Poll.CANCELLED, waited)
    assert(ran == Poll.CANCELLED, ran)
    assert(running == true, "the cancelled wait ended its child")
    local waited_for = assert(took, "the waits never ended")
    assert(waited_for < Clock.seconds(5), "the cancelled waits took " .. tostring(waited_for // Clock.ms(1)) .. " ms")
  end
end

--- A child that holds SIGTERM, and so outlasts it, once it has said
--- its pid in `report`.
local function holding_term(report: string): string
  return 'local Fs = require("cosmic.fs") local sys = require("cosmic.sys") ' ..
    'local _guard = assert(require("cosmic.signal").guard()) ' ..
    'assert(Fs.write(' .. string.format("%q", report) .. ', tostring(sys.getpid()))) ' ..
    'while true do ' .. sleep(1000) .. 'end'
end

--- The pid a child wrote to `report`, once it has, which is taken away.
local function reported_pid(report: string): integer
  local by = Clock.monotonic_ns() + Clock.seconds(30)
  while not assert(Fs.status(report)).exists and Clock.monotonic_ns() < by do
    assert(Clock.sleep(Clock.ms(5)))
  end
  local pid = assert(math.tointeger(tonumber((assert(Fs.read(report))))))
  assert(Fs.remove(report))
  return pid
end

--- A cancelled task's run ends a child that outlasts SIGTERM through
--- the run: the other tasks run through the grace it gives the child
--- and the wait for its SIGKILL. A kill still ends a task whose cleanup
--- so waits, its handle's close ending the child.
local function test_a_cancelled_run_ends_its_child_through_the_run(tmp: string)
  local report = tmp .. "/pid"
  for _, module in ipairs(both()) do
    local ran: string? = nil
    local waited: string? = nil
    local during: integer = 0
    local run_pid: integer? = nil
    local killed_pid: integer? = nil
    local killed_answer: string? = nil
    Poll.run(function()
      local done = false
      local ticks: integer = 0
      local ticker = Poll.spawn(function()
        while not done do
          assert(Clock.sleep(Clock.ms(5)))
          ticks = ticks + 1
        end
      end)
      local runner = Poll.spawn(function()
        local r, why = module.run(lua(holding_term(report)))
        assert(r == nil)
        ran = tostring(why)
      end)
      run_pid = reported_pid(report)
      local before = ticks
      runner:cancel()
      assert(runner:join(Clock.seconds(5)))
      during = ticks - before
      local victim = Poll.spawn(function()
        local h <close> = assert(module.start(lua(holding_term(report))))
        local r, why = h:wait()
        assert(r == nil)
        waited = tostring(why)
        local _, _ = h:close()
      end)
      killed_pid = reported_pid(report)
      victim:cancel()
      assert(Clock.sleep(Clock.ms(50)))
      victim:kill()
      local _, why = victim:join()
      killed_answer = if why ~= nil then why.message else nil end
      done = true
      assert(ticker:join())
    end)
    assert(ran == Poll.CANCELLED, ran)
    assert(during >= 10, "the other task ticked " .. tostring(during) .. " times while the run ended its child")
    local still, _ = sys.kill(assert(run_pid), 0)
    assert(not still, "the run left its child running")
    assert(waited == Poll.CANCELLED, waited)
    assert(killed_answer == Poll.CANCELLED, killed_answer)
    local killed_still, _ = sys.kill(assert(killed_pid), 0)
    assert(not killed_still, "the killed task left its child running")
  end
end

--- A child that holds SIGTERM is ended by the SIGKILL that follows the
--- grace period, whether a timed wait or a close ends it: the Result
--- says it timed out and the child is gone. The upper bounds are loose:
--- they catch an end far past the grace and the reap, not a slow host.
local function test_a_child_that_holds_sigterm_is_ended_within_the_deadline(tmp: string)
  local report = tmp .. "/held"
  for _, module in ipairs(both()) do
    local h = assert(module.start(lua(holding_term(report))))
    local by = Clock.monotonic_ns() + Clock.seconds(30)
    while not assert(Fs.status(report)).exists and Clock.monotonic_ns() < by do
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    local pid = assert(math.tointeger(tonumber((assert(Fs.read(report))))))
    assert(Fs.remove(report))
    local started = Clock.monotonic_ns()
    local r = assert(h:wait(Clock.ms(100)))
    local took = Clock.monotonic_ns() - started
    assert(r.timed_out and not r.ok and r.signal == sys.SIGKILL, tostring(r.signal))
    assert(took >= Clock.ms(300) and took < Clock.seconds(8), "ended after " .. tostring(took // Clock.ms(1)) .. " ms")
    local still, _ = sys.kill(pid, 0)
    assert(not still, "the child outlived its wait")
    local closing = assert(module.start(lua(holding_term(report))))
    by = Clock.monotonic_ns() + Clock.seconds(30)
    while not assert(Fs.status(report)).exists and Clock.monotonic_ns() < by do
      local _, _ = Clock.sleep(Clock.ms(5))
    end
    local closing_pid = assert(math.tointeger(tonumber((assert(Fs.read(report))))))
    assert(Fs.remove(report))
    started = Clock.monotonic_ns()
    assert(closing:close())
    took = Clock.monotonic_ns() - started
    assert(took < Clock.seconds(8), "closed after " .. tostring(took // Clock.ms(1)) .. " ms")
    local closing_still, _ = sys.kill(closing_pid, 0)
    assert(not closing_still, "the child outlived its close")
  end
end

--- A raise in the ending of a run -- here the run's own poll, which
--- fails once the child has said its pid, first in the run's wait and
--- then in the ending its handle's close makes -- leaves no process
--- behind: the child holds SIGTERM, so only the SIGKILL the ending falls
--- back on ends it, before any collection of the handle.
local function test_a_raise_while_ending_a_run_still_kills_the_child(tmp: string)
  local report = tmp .. "/raised"
  local poll = sys.poll
  local raised: boolean = false
  sys.poll = function(fds: {integer}, events: {integer}, ms: integer): ({integer}) | (nil, string, integer) -- checked: field_fixed
    if assert(Fs.status(report)).exists then
      raised = true
      error("poll refused", 0)
    end
    -- Short slices, so a poll begun before the report looks again soon.
    if ms < 0 or ms > 10 then ms = 10 end
    return poll(fds, events, ms)
  end
  -- The timeout only bounds a run that never raises: one that fired
  -- first would end the child before it holds SIGTERM, which fails the
  -- assertions below.
  local argv, options = lua(holding_term(report), { timeout_ns = Clock.seconds(8) })
  local ok, trouble: boolean, any = pcall(function() local _, _ = Child.run(argv, options) end)
  sys.poll = poll -- checked: field_fixed
  assert(raised and not ok and tostring(trouble):find("poll refused", 1, true) ~= nil,
    tostring(trouble))
  local pid = assert(math.tointeger(tonumber((assert(Fs.read(report))))))
  local still, _ = sys.kill(pid, 0)
  assert(not still, "the child outlived the raise")
end

--- The signals this process catches, as Linux's /proc says; nil
--- elsewhere.
local function caught_signals(): string?
  local status, _ = Fs.read("/proc/self/status")
  if status == nil then return nil end
  return status:match("SigCgt:%s*(%x+)")
end

--- A task killed in its run's cleanup -- cancelled, then killed while
--- the run ends a child that outlasts SIGTERM -- still ends the child,
--- and gives back the signals the run's guard held.
local function test_a_run_killed_in_its_cleanup_ends_its_child_and_guard(tmp: string)
  local report = tmp .. "/pid"
  local before = caught_signals()
  local pid: integer? = nil
  local answer: string? = nil
  Poll.run(function()
    local victim = Poll.spawn(function()
      local _, _ = Child.run(lua(holding_term(report)))
    end)
    pid = reported_pid(report)
    victim:cancel()
    assert(Clock.sleep(Clock.ms(50)))
    victim:kill()
    local _, why = victim:join()
    answer = if why ~= nil then why.message else nil end
  end)
  assert(answer == Poll.CANCELLED, answer)
  local still, _ = sys.kill(assert(pid), 0)
  assert(not still, "the killed run left its child running")
  local after = caught_signals()
  assert(after == before, "caught " .. tostring(before) .. " before the run, " ..
      tostring(after) .. " after")
end

--- A child's streams read and written in a task let the others run:
--- a streamed stdout read to its end while the child pauses between its
--- writes, and an `input` fed through to a captured stdout.
local function test_streams_in_a_task_let_the_others_run()
  for _, module in ipairs(both()) do
    local got: mut {string} = {}
    local fed: Child.Result? = nil
    local input = string.rep("0123456789", 20000)
    local ticks = ticking(function()
      local h <close> = assert(module.start(lua(
        'local Fs = require("cosmic.fs") assert(Fs.stdout:write("a")) ' .. sleep(200) ..
          'assert(Fs.stdout:write("b"))', { timeout_ns = Child.FOREVER, stdout = "stream" })))
      local reader = assert(h.stdout_stream)
      while true do
        local chunk, why = reader:read()
        assert(chunk ~= nil, tostring(why))
        if chunk == false then
          break
        end
        got[#got + 1] = chunk
      end
      assert(assert(h:wait()).ok)
      fed = assert(module.run(lua(
        'local Fs = require("cosmic.fs") ' .. sleep(100) ..
          'while true do local s = Fs.stdin:read(65536)! if s == false then break end ' ..
          'assert(Fs.stdout:write(s)) end', { timeout_ns = Child.FOREVER, input = input, stdout = "capture" })))
    end)
    assert(table.concat(got) == "ab", table.concat(got, "|"))
    local echoed = assert(fed, "the child never answered")
    assert(echoed.ok and echoed.stdout == input, "fed " .. tostring(#tostring(echoed.stdout)) .. " bytes back")
    assert(ticks >= 2, "the other task ticked " .. tostring(ticks) .. " times")
  end
end

--- Waits for any of several handles in a task end at the first exit,
--- the other task ticking meanwhile; cancelled, they return CANCELLED.
local function test_wait_any_in_a_task_ends_at_the_first_exit()
  local first: integer? = nil
  local cancelled: string? = nil
  local ticks = ticking(function()
    local slow <close> = assert(Child.start(lua(sleep(100000))))
    local quick <close> = assert(Child.start(lua(sleep(200))))
    local done = assert(Child.wait_any({ slow, quick }))
    first = if done.pid == quick.pid then 1 else 2 end
    local waiter = Poll.spawn(function()
      local none, why = Child.wait_any({ slow })
      assert(none == nil)
      cancelled = tostring(why)
    end)
    assert(Clock.sleep(Clock.ms(20)))
    waiter:cancel()
    assert(waiter:join(Clock.seconds(5)))
  end)
  assert(first == 1, "the slow child ended first")
  assert(cancelled == Poll.CANCELLED, cancelled)
  assert(ticks >= 2, "the other task ticked " .. tostring(ticks) .. " times")
end

--- A signal a guard catches ends a run waiting in a task at once, as it
--- does out of one: the run fails with "cancelled by signal N" and leaves
--- the signal to the guard open around it. The guards live in a nested
--- cosmic, where the signal is sent; a task there ticks meanwhile.
local function test_a_signal_ends_a_run_in_a_task(tmp: string)
  local report = tmp .. "/report"
  local started = Test.cosmic({ "-e", [[
local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local record Held
  mut answer: string
  mut ticks: integer
  mut took: integer
end
local report = ...
if report == nil then return 2 end
local outer = assert(Signal.guard())
local held: Held = { answer = "", ticks = 0, took = 0 }
Poll.run(function()
  local runner = Poll.spawn(function()
    local started = Test.cosmic({ "-e", 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").seconds(100000))' },
      { timeout_ns = Child.FOREVER })
    local r, why = Child.run(started.argv, started.options)
    held.answer = tostring(r) .. " " .. tostring(why)
  end)
  local ticker = Poll.spawn(function()
    while held.answer == "" do
      assert(Clock.sleep(Clock.ms(5)))
      held.ticks = held.ticks + 1
    end
  end)
  assert(Clock.sleep(Clock.ms(200)))
  local sent = Clock.monotonic_ns()
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  assert(runner:join(Clock.seconds(30)))
  held.took = Clock.monotonic_ns() - sent
  assert(ticker:join())
end)
local kept = assert(outer:release())
assert(Fs.write(report, held.answer .. "|" .. tostring(kept) .. "|" ..
  tostring(held.ticks >= 2) .. "|" .. tostring(held.took < Clock.seconds(5))))
]], report }, { stderr = "capture", timeout_ns = Clock.seconds(60) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) ..
      " " .. tostring(r.stderr))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == "nil child: cancelled by signal " .. term .. "|" .. term .. "|true|true", tostring(got))
end

--- A stdin stream's write waiting in a task for room fails once another
--- task closes the stream, and writes nothing to the descriptor that
--- takes its number next.
local function test_a_write_whose_stream_closes_meanwhile_writes_nothing_else(tmp: string)
  local victim = tmp .. "/victim"
  local wrote: boolean? = nil
  local why: Failure? = nil
  Poll.run(function()
    -- The child outlives the write, and its handle's close ends it: one
    -- that exited first would fail the write with EPIPE instead.
    local h <close> = assert(Child.start(lua(sleep(100000), { timeout_ns = Child.FOREVER, stdin = "stream" })))
    local stream = assert(h.stdin_stream)
    local writer = Poll.spawn(function()
      wrote, why = stream:write(string.rep("x", 1 << 20))
    end)
    assert(Clock.sleep(Clock.ms(50)))
    assert(stream:close())
    local out = assert(Fs.open_write(victim))
    assert(writer:join(Clock.seconds(5)))
    assert(out:close())
  end)
  assert(wrote ~= true and tostring(why) == "child: the writer is closed", tostring(why))
  assert(assert(Fs.read(victim)) == "", "the write went on into another file")
end

--- Waits in a task until `h`'s child has exited, without claiming its
--- status: on its exit watch, or, for a child with none (a Linux without
--- pidfd_open, or Darwin's kqueue refusing a child that has already
--- exited, ESRCH), until /proc shows it a zombie, where there is a /proc.
local function exited_unreaped(h: Child.Handle)
  if h._exit_fd >= 0 then
    -- On Darwin the watch can be readable a moment before waitpid can
    -- reap the child; a `try_wait` that finds it so waits out the exit
    -- (cosmic/child/init.tl's `exited`), so this wait is exact there too.
    assert(Poll.readable(h._exit_fd, Clock.seconds(8)))
    return
  end
  local stat_path = "/proc/" .. tostring(h.pid) .. "/stat"
  local by = Clock.monotonic_ns() + Clock.seconds(8)
  while true do
    local stat, _ = Fs.read(stat_path)
    if stat == nil or stat:match("^%d+ %b() Z") ~= nil then return end
    assert(Clock.monotonic_ns() < by, "the child did not exit")
    assert(Clock.sleep(Clock.ms(10)))
  end
end

--- Two tasks settling one child at once get the same Result: whether
--- both ask `try_wait`, or one waits while the other closes.
local function test_two_tasks_settle_one_child_once()
  local answers: mut {integer: Child.Result} = {}
  local closed: boolean? = nil
  Poll.run(function()
    local h <close> = assert(Child.start(lua("return 3")))
    assert(assert(h:wait(Clock.seconds(30))).code == 3)
    local again <close> = assert(Child.start(lua("return 4")))
    -- Exited, its status unclaimed: so both `try_wait`s find it finished.
    exited_unreaped(again)
    local tasks: mut {Poll.Task} = {}
    for i = 1, 2 do
      tasks[i] = Poll.spawn(function()
        local t = assert(again:try_wait())
        local result = t.result
        assert(t.finished and result ~= nil, "try_wait found the child finished without its result")
        answers[i] = result
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    local third <close> = assert(Child.start(lua(sleep(100))))
    local waiter = Poll.spawn(function() answers[3] = assert(third:wait()) end)
    local closer = Poll.spawn(function()
      local ok, _ = third:close()
      closed = ok
    end)
    assert(waiter:join())
    assert(closer:join())
    answers[4] = assert(third:wait())
  end)
  local first, second = answers[1], answers[2]
  assert(first ~= nil and second ~= nil and rawequal(first, second) and first.code == 4, "try_wait settled twice")
  assert(closed == true, "the close failed")
  assert(rawequal(answers[3], answers[4]), "a wait and a close settled twice")
end

--- Calls `body` with `before` asked ahead of each [`sys.kill`], which checked
--- code may not replace: where it answers true, so does the call, and
--- nothing is sent.
local function with_kill(before: function(integer, integer): boolean, body: function())
  local swap = assert(load("local sys, before = ... local real = sys.kill " ..
      "sys.kill = function(pid, signal) if before(pid, signal) then return true end return real(pid, signal) end " ..
      "return real", "=swap"))
  local real = swap(sys, before)
  local ok, trouble = pcall(body)
  local back = assert(load("local sys, real = ... sys.kill = real", "=back"))
  local _ = back(sys, real)
  if not ok then error(trouble, 0) end
end

--- A child that a system call holds in the kernel ends some time after its SIGKILL: the wait still returns its Result.
--- Here neither signal is sent, and another process kills the child 1.5 s after the SIGKILL was due.
local function test_a_child_that_is_slow_to_die_of_its_kill_is_reaped()
  local slow <close> = assert(Child.start(lua(sleep(60000), { timeout_ns = Clock.seconds(60), grace_ns = Clock.ms(1) })))
  local killer <close> = assert(Child.start(lua('assert(require("cosmic.fs").stdin:read(1)! == false) ' .. sleep(1500) ..
      ' assert(require("cosmic.sys").kill(' .. tostring(slow.pid) .. ', 9))',
    { timeout_ns = Clock.seconds(60), stdin = "stream" })))
  with_kill(function(_: integer, signal: integer): boolean
    if signal == sys.SIGKILL then assert(assert(killer.stdin_stream):close()) end
    return signal ~= 0
  end, function()
    local result = assert(slow:wait(0))
    assert(result.signal == sys.SIGKILL and result.timed_out, "signal " .. tostring(result.signal))
  end)
end

--- A run whose child gives no exit watch, in a wait only a guard's wake
--- pipe could end, still looks for the exit: it ends when the child does,
--- not at its timeout.
local function test_a_run_with_no_exit_watch_ends_with_its_child()
  local module = without_exit_watch()
  local started = Clock.monotonic_ns()
  -- Not grouped: a grouped start makes an adopting process, whose waits
  -- wake every second and look all the same.
  local r = assert(module.run(lua(sleep(50), { timeout_ns = Clock.seconds(25), process_group = false })))
  local took = Clock.monotonic_ns() - started
  assert(r.ok and not r.timed_out and took < Clock.seconds(15), "the run took " .. tostring(took // Clock.ms(1)) .. " ms")
end

--- A cancelled run whose cleanup fails is still "cancelled", with the
--- cleanup's own words, and its child is ended all the same.
local function test_a_cancelled_run_whose_cleanup_fails_is_cancelled(tmp: string)
  local report = tmp .. "/pid"
  local refused = false
  with_kill(function(_: integer, signal: integer): boolean
    if signal == sys.SIGTERM and not refused then
      refused = true
      error("kill refused", 0)
    end
    return false
  end, function()
    Poll.run(function()
      local kind, words = "", ""
      local runner = Poll.spawn(function()
        local r, why = Child.run(lua(holding_term(report)))
        assert(r == nil)
        kind, words = why.kind, why.message
      end)
      local pid = reported_pid(report)
      runner:cancel()
      assert(runner:join(Clock.seconds(30)))
      assert(kind == "cancelled" and words == "kill refused", kind .. ": " .. words)
      local still, _ = sys.kill(pid, 0)
      assert(not still, "the run left its child running")
    end)
  end)
  assert(refused, "the cleanup sent no SIGTERM")
end

--- A child whose group never empties -- a member stays a zombie its own
--- parent does not reap, or cannot be ended -- is settled once the grace
--- is past, its Result saying what remains. Here the look at the group
--- always finds one.
local function test_a_group_that_never_empties_does_not_hold_the_end()
  local looks: integer = 0
  with_kill(function(pid: integer, signal: integer): boolean
    if signal ~= 0 or pid >= 0 then return false end
    looks = looks + 1
    return true
  end, function()
    local r = assert(Child.run(lua(sleep(100000), { timeout_ns = Clock.ms(200) })))
    assert(r.timed_out and tostring(r.remains) ~= "" and r.remains ~= nil, "remains: " .. tostring(r.remains))
  end)
  assert(looks > 1, "the end looked at the group " .. tostring(looks) .. " times")
end

--- A signal caught once the child was waited for cleanly, before the run
--- gives its guard back, still cancels the run: the signal is the
--- caller's to act on, and is left to the guard open around it.
local function test_a_signal_after_a_clean_wait_cancels_the_run(tmp: string)
  local report = tmp .. "/report"
  local started = Test.cosmic({ "-e", [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local report = ...
if report == nil then return 2 end
local outer = assert(Signal.guard())
local again = Test.cosmic({ "-e", "" }, { timeout_ns = Child.FOREVER })
local probe = assert(Child.start(again.argv, again.options))
assert(assert(probe:wait()).ok)
local late = assert(load("local handle, sys, seen = ... local class = getmetatable(handle).__index local real = class.wait " ..
  "class.wait = function(...) local r, why = real(...) seen.ok = r and r.ok sys.kill(sys.getpid(), sys.SIGTERM) return r, why end", "=late"))
local seen: mut {string: boolean} = {}
local _ = late(probe, sys, seen)
local r, why = Child.run(again.argv, again.options)
local kept = assert(outer:release())
assert(Fs.write(report, tostring(r) .. "|" .. (if why ~= nil then why.kind .. "|" .. why.message else "" end) .. "|" ..
  tostring(kept) .. "|" .. tostring(seen["ok"])))
]], report }, { stderr = "capture", timeout_ns = Clock.seconds(60) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, "code=" .. tostring(r.code) .. " signal=" .. tostring(r.signal) .. " " .. tostring(r.stderr))
  local term = tostring(sys.SIGTERM)
  local got, _ = Fs.read(report)
  assert(got == "nil|cancelled|child: cancelled by signal " .. term .. "|" .. term .. "|true", tostring(got))
end

--- A start whose child's output cannot be given its pipe fails, saying
--- why; it never starts the child with the output going to this process's
--- own. No real shortage of descriptors shows it: that fails what the start
--- opens later too.
local function test_a_start_that_cannot_capture_does_not_inherit()
  local swap = assert(load("local sys, pipe = ... local real = sys.pipe sys.pipe = pipe return real", "=swap"))
  for _, stream in ipairs({ "stdout", "stderr" }) do
    local opts: Child.Options = if stream == "stdout" then { timeout_ns = Child.FOREVER, stdout = "capture" } else
      { timeout_ns = Child.FOREVER, stderr = "capture" } end
    local argv, options = lua("", opts)
    local real = swap(sys, function(): (sys.Pipe) | (nil, string, integer)
      return nil, "no pipe to give", sys.EMFILE
    end)
    local r, why = Child.run(argv, options)
    local _ = swap(sys, real)
    assert(r == nil and why.message:find("no pipe to give", 1, true) ~= nil, stream .. ": " .. tostring(why))
  end
end
