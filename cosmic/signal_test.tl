--- The cases of cosmic.signal's guard that start nothing: each sends
--- its signals to this process and releases every guard it opens, so
--- none is delivered again. Those whose guard closes on a signal, which
--- ends the process holding it, are in cosmic/signal_tool_test.tl.

local Signal = require("cosmic.signal")
local Clock = require("cosmic.clock")
local Innermost = require("internal.cosmic.innermost_guard")
local process = require("internal.cosmic.process")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local type Failure = require("cosmic.failure")

--- A wait's Failure as its kind and words, or "" for none.
local function seen(why?: Failure): string
  if why == nil then return "" end
  return why.kind .. " " .. why.message
end

--- Guards nest, and each closes once: a guard opened inside another
--- is taken, and every guard closed, the next one taken afresh.
local function test_guards_nest_and_each_closes_once()
  local outer = assert(Signal.guard())
  local inner = assert(Signal.guard())
  assert(inner:cancelled() == 0)
  assert(inner:close())
  assert(inner:close())
  assert(outer:cancelled() == 0)
  assert(outer:close())
  assert(outer:close())
  assert(outer:cancelled() == 0)
  local again = assert(Signal.guard())
  assert(again:close())
end

--- The form the module's documentation gives for holding a guard, a `<close>` local of `assert(Signal.guard())`,
--- is one the checker accepts, and leaving its block closes the guard: the next guard opened is the outermost again.
local function test_a_guard_held_in_a_close_local_closes_at_the_end_of_its_block()
  local held: mut {Signal.Guard} = {}
  do
    local g <close> = assert(Signal.guard())
    assert(g:cancelled() == 0)
    held[#held + 1] = g
  end
  assert(assert(held[1]).state.closed, "the guard was left open at the end of its block")
  assert(assert(held[1]):close())
end

--- What an inner guard sees and takes, the outer still sees and takes;
--- the inner's close, with the outer open, delivers nothing; and a
--- guard opened after the signal sees none of it. The signals are this
--- process's own, and every guard is released, so none is delivered
--- again.
local function test_an_outer_guard_sees_what_an_inner_one_took()
  local outer = assert(Signal.guard())
  local inner = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  assert(inner:take() == sys.SIGTERM)
  assert(inner:take() == 0)
  assert(inner:close())
  assert(inner:cancelled() == sys.SIGTERM)
  local late = assert(Signal.guard())
  assert(late:cancelled() == 0, "a guard opened after the signal saw it")
  do
    local released, _ = late:release()
    assert(released == 0)
  end
  assert(outer:take() == sys.SIGTERM)
  do
    local released, _ = outer:release()
    assert(released == sys.SIGTERM)
  end
end

--- A guard's wait takes the next signal while the run's other tasks go
--- on, however many tasks wait on it and another guard at once: each
--- wakes, and neither takes the other's. With none to take, a wait
--- ends at its timeout; outside a task it raises.
local function test_guard_wait_takes_a_signal_in_a_task()
  local outer = assert(Signal.guard())
  local inner = assert(Signal.guard())
  local got: mut {string} = {}
  Poll.run(function()
    local function waiter(g: Signal.Guard, name: string): Poll.Task
      return Poll.spawn(function()
        local signal, why = g:wait(Clock.seconds(5))
        table.insert(got, name .. "=" .. tostring(signal) .. seen(why))
      end)
    end
    local a = waiter(outer, "outer")
    local b = waiter(inner, "inner")
    assert(Clock.sleep(Clock.ms(10)))
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    assert(a:join())
    assert(b:join())
    local signal, why = inner:wait(Clock.ms(10))
    table.insert(got, tostring(signal) .. " " .. seen(why))
  end)
  table.sort(got)
  local term = tostring(sys.SIGTERM)
  assert(table.concat(got, ",") == "inner=" .. term .. ",nil timeout " .. Poll.TIMEOUT .. ",outer=" .. term,
    table.concat(got, ","))
  Test.raises(function() local _, _ = outer:wait() end, "in a task of Poll.run")
  do
    local released, _ = inner:release()
    assert(released == sys.SIGTERM)
  end
  do
    local released, _ = outer:release()
    assert(released == sys.SIGTERM)
  end
end

--- A guard's wait ends once that guard closes, though another stays
--- open; a wait on the one still open waits on.
local function test_a_guard_s_wait_ends_when_it_closes_under_another()
  local outer = assert(Signal.guard())
  local inner = assert(Signal.guard())
  local got: mut {string} = {}
  Poll.run(function()
    local on_inner = Poll.spawn(function()
      local signal, why = inner:wait(Clock.seconds(5))
      table.insert(got, "inner=" .. tostring(signal) .. " " .. seen(why))
    end)
    local on_outer = Poll.spawn(function()
      local signal, why = outer:wait(Clock.ms(100))
      table.insert(got, "outer=" .. tostring(signal) .. " " .. seen(why))
    end)
    assert(Clock.sleep(Clock.ms(10)))
    assert(inner:close())
    assert(on_inner:join())
    assert(on_outer:join())
  end)
  assert(table.concat(got, ",") == "inner=nil other signal: the guard is closed,outer=nil timeout " .. Poll.TIMEOUT,
    table.concat(got, ","))
  do
    local released, _ = outer:release()
    assert(released == 0)
  end
end

local function test_guard_release_with_nothing_caught_answers_zero()
  local guard = assert(Signal.guard())
  local caught, trouble = guard:release()
  assert(caught == 0 and trouble == nil, tostring(caught) .. " " .. tostring(trouble))
  do
    local released, _ = guard:release()
    assert(released == 0)
  end
  assert(guard:close())
  local again = assert(Signal.guard())
  assert(again:close())
end

--- A guard holds SIGHUP as it holds SIGINT and SIGTERM, so a closed
--- terminal ends a supervisor's work rather than the supervisor alone;
--- while one is open, SIGHUP's disposition is the guard's to restore.
local function test_a_guard_catches_sighup()
  local before = assert(sys.disposition(sys.SIGHUP))
  if before == "ignore" then
    Test.skip("this process ignores SIGHUP (nohup), so no guard catches it")
  end
  local guard = assert(Signal.guard())
  assert(sys.disposition(sys.SIGHUP) == "caught")
  local replaced, _ = sys.disposition(sys.SIGHUP, "ignore")
  assert(replaced == nil, "a guard's SIGHUP handler was replaced")
  assert(sys.kill(sys.getpid(), sys.SIGHUP))
  assert(guard:take() == sys.SIGHUP)
  -- A terminal's hangup can come twice, from the kernel and its shell:
  -- the repeat is the same hangup, and counts once.
  assert(sys.kill(sys.getpid(), sys.SIGHUP))
  assert(guard:take() == 0 and guard:count() == 1, "a repeated SIGHUP counted again")
  do
    local released, _ = guard:release()
    assert(released == sys.SIGHUP)
  end
  assert(sys.disposition(sys.SIGHUP) == before, "the guard's release restored SIGHUP")
end

--- A guard with `ends_waits = false` catches each signal, also each SIGHUP, and a wait for a child goes on. An ordinary guard inside it
--- ends its own waits, and leaves the outer one as it was.
local function test_a_guard_that_ends_no_wait()
  local guard = assert(Signal.guard({ ends_waits = false }))
  for _, signal in ipairs({ sys.SIGHUP, sys.SIGHUP, sys.SIGTERM }) do
    assert(sys.kill(sys.getpid(), signal))
    -- Before the guard has read it, and after.
    assert(not process.child_signal_caught())
    assert(Innermost.active() == nil)
    assert(guard:take() == signal)
  end
  assert(guard:count() == 3)
  -- None is lost where several come before a take.
  for _, signal in ipairs({ sys.SIGTERM, sys.SIGHUP, sys.SIGHUP }) do
    assert(sys.kill(sys.getpid(), signal))
  end
  assert(guard:take() == sys.SIGHUP and guard:take() == sys.SIGHUP and guard:take() == sys.SIGTERM and guard:take() == 0)
  do
    local inner <close> = assert(Signal.guard())
    assert(Innermost.active() == inner)
    assert(sys.kill(sys.getpid(), sys.SIGINT))
    assert(process.child_signal_caught() and inner:take() == sys.SIGINT)
  end
  assert(Innermost.active() == nil and not process.child_signal_caught())
  assert(guard:cancelled() == sys.SIGINT)
  assert(guard:release() == sys.SIGINT)
end

--- A guard counts every signal it caught, where a take keeps only the
--- last of several: a holder that ends work harder at a second signal
--- sees two however close they came.
local function test_a_guard_counts_signals_that_one_take_would_merge()
  local guard = assert(Signal.guard())
  assert(guard:count() == 0)
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  assert(guard:count() == 2)
  assert(guard:take() == sys.SIGINT)
  assert(guard:count() == 2, "a take changed the count")
  do
    local released, _ = guard:release()
    assert(released == sys.SIGINT)
  end
  assert(guard:count() == 2, "the count is kept after the guard closes")
  local later = assert(Signal.guard())
  assert(later:count() == 0, "a guard opened after the signals counted them")
  assert(later:close())
end

--- A watch counts its signal and ends nothing: each signal sent moves
--- the count, a take takes them all, a watch opened later counts from
--- then, and the last close restores the disposition found.
local function test_a_watch_counts_a_signal_that_ends_nothing()
  local before = assert(sys.disposition(sys.SIGUSR1))
  local outer <close> = assert(Signal.watch(sys.SIGUSR1))
  assert(sys.disposition(sys.SIGUSR1) == "caught")
  assert(outer:take() == 0)
  assert(sys.kill(sys.getpid(), sys.SIGUSR1))
  assert(sys.kill(sys.getpid(), sys.SIGUSR1))
  local inner <close> = assert(Signal.watch(sys.SIGUSR1))
  assert(sys.kill(sys.getpid(), sys.SIGUSR1))
  assert(outer:take() == 3)
  assert(outer:take() == 0)
  assert(inner:take() == 1, "a watch opened later counted signals before it")
  assert(inner:close())
  assert(sys.disposition(sys.SIGUSR1) == "caught", "an inner close restored the disposition")
  assert(sys.kill(sys.getpid(), sys.SIGUSR1))
  assert(outer:take() == 1)
  assert(outer:close())
  assert(outer:close())
  assert(outer:take() == 0 and outer:fd() == -1)
  assert(sys.disposition(sys.SIGUSR1) == before, "the last close restored SIGUSR1")
end

--- A watch's descriptor wakes a raw poll when its signal comes, and a
--- take empties it.
local function test_a_watch_s_descriptor_wakes_a_poll()
  local w <close> = assert(Signal.watch(sys.SIGWINCH))
  local idle = assert(sys.poll({ w:fd() }, { sys.POLLIN }, 0))
  assert(idle[1] == 0, "the descriptor was readable before a signal")
  assert(sys.kill(sys.getpid(), sys.SIGWINCH))
  local ready = assert(sys.poll({ w:fd() }, { sys.POLLIN }, 1000))
  assert((ready[1]! & sys.POLLIN) ~= 0, "the signal did not wake the poll")
  assert(w:take() == 1)
  local drained = assert(sys.poll({ w:fd() }, { sys.POLLIN }, 0))
  assert(drained[1] == 0, "a take left the descriptor readable")
end

--- A watch's wait takes the signal in a task while the run goes on, and
--- times out with none.
local function test_a_watch_waits_in_a_task()
  local w <close> = assert(Signal.watch(sys.SIGUSR2))
  local timed: string = ""
  local came: integer = 0
  Poll.run(function()
    local none, why = w:wait(Clock.ms(20))
    timed = if none == nil then seen(why) else "took " .. tostring(none) end
    Poll.spawn(function()
      assert(sys.kill(sys.getpid(), sys.SIGUSR2))
    end)
    came = assert(w:wait(Clock.seconds(5)))
  end)
  assert(timed:find("^timeout") ~= nil, timed)
  assert(came == 1)
end

local function test_a_watch_refuses_a_signal_that_ends_work()
  assert(Test.raises(function() local _, _ = Signal.watch(sys.SIGTERM) end):find("Signal.guard", 1, true))
end
