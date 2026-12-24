local Array = require("cosmic.array")
local Bench = require("cosmic.bench")
local Defer = require("cosmic.defer")
local support = require("internal.build.test_support_fixture")
local Poll = require("cosmic.poll")
local sys = require("cosmic.sys")
local Clock = require("cosmic.clock")
local ClockTesting = require("cosmic.clock.testing")
local Failure = require("cosmic.failure")
local Test = require("cosmic.test")
local Waits = require("internal.cosmic.waits")
local process = require("internal.cosmic.process")
local testing = require("internal.cosmic.testing")

local owned = assert(Waits.owned, "cosmic.poll sets owned as it loads")

--- A wait's failure in the words it once returned: "" for none.
local function words(why?: Failure): string
  if why == nil then return "" end
  return why.message
end

--- The two ends of a named pipe in `dir`, neither waiting: the reading
--- end open first, as a pipe with no reader refuses a nonblocking writer.
local function fifo(dir: string, name: string): integer, integer
  local ends = support.fifo(dir, name)
  return ends.reader, ends.writer
end

--- The words of a wait are the ones [`Failure.of_words`] knows.
local function test_the_wait_words_are_the_failure_kinds()
  assert(Failure.of_words(Poll.TIMEOUT).kind == "timeout")
  assert(Failure.of_words(Poll.CANCELLED).kind == "cancelled")
end

local function test_milliseconds_round_a_timeout_up_and_no_limit_is_minus_one()
  assert(Poll.milliseconds(nil) == -1)
  assert(Poll.milliseconds(0) == 0)
  assert(Poll.milliseconds(1) == 1)
  assert(Poll.milliseconds(Clock.ms(3)) == 3)
  assert(Poll.milliseconds(Clock.ms(3) + 1) == 4)
end

--- A timeout in seconds is 1 to MOST_SECONDS, the longest wait in whole seconds; nil is no timeout.
local function test_a_timeout_in_seconds_is_held_to_the_longest_wait()
  assert(Poll.MOST_SECONDS == 2147483, tostring(Poll.MOST_SECONDS))
  assert(Poll.timeout_why(nil) == nil and Poll.timeout_why(1) == nil and Poll.timeout_why(Poll.MOST_SECONDS) == nil)
  local zero = assert(Poll.timeout_why(0))
  assert(zero:find("timeout is 0: give 1 to 2147483 seconds", 1, true) ~= nil, zero)
  assert(Poll.timeout_why(Poll.MOST_SECONDS + 1) ~= nil)
end

local function test_tasks_take_turns_as_each_waits()
  local seen: mut {string} = {}
  Poll.run(function()
    local a = Poll.spawn(function()
      seen[#seen + 1] = "a1"
      assert(Clock.sleep(0))
      seen[#seen + 1] = "a2"
    end)
    local b = Poll.spawn(function()
      seen[#seen + 1] = "b1"
      assert(Clock.sleep(0))
      seen[#seen + 1] = "b2"
    end)
    seen[#seen + 1] = "main"
    assert(a:join())
    assert(b:join())
  end)
  assert(table.concat(seen, " ") == "main a1 b1 a2 b2", table.concat(seen, " "))
end

--- Each delay is armed from its own reading of the clock, so the times
--- lie far enough apart that a host stalling less than 50 ms in all
--- while it arms them still sees them end in order.
local function test_delays_end_in_the_order_of_their_times()
  local order: mut {integer} = {}
  Poll.run(function()
    for _, ms in ipairs({ 150, 50, 100 }) do
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(ms)))
        order[#order + 1] = ms
      end)
    end
  end)
  assert(table.concat(order, " ") == "50 100 150", table.concat(order, " "))
end

local function test_a_readable_wait_ends_when_data_arrives(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local got: string = ""
  Poll.run(function()
    local listener = Poll.spawn(function()
      assert(Poll.readable(reader, Clock.seconds(5)))
      got = assert(sys.read(reader, 16))
    end)
    -- The listener runs to its wait, then a turn polls it: nothing written, nothing read.
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    assert(got == "", "the reader went on before anything was written")
    assert(sys.write(writer, "hi") == 2)
    assert(listener:join())
  end)
  assert(got == "hi", got)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

local function test_a_wait_past_its_timeout_answers_timeout(tmp: string)
  local reader, writer = fifo(tmp, "p")
  Poll.run(function()
    local ok, why = Poll.readable(reader, Clock.ms(2))
    assert(not ok and why.kind == "timeout", why)
    local sleeper = Poll.spawn(function() local _, _ = Clock.sleep(Clock.seconds(1)) end)
    local joined, join_why = sleeper:join(Clock.ms(2))
    assert(not joined and join_why.kind == "timeout", join_why)
    sleeper:cancel()
  end)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

local function test_a_writable_wait_ends_at_once_where_there_is_room(tmp: string)
  local reader, writer = fifo(tmp, "p")
  Poll.run(function()
    assert(Poll.writable(writer, 0))
  end)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- A cancelled task's wait, and every one after it, fails with
--- CANCELLED, so the task unwinds on its own terms.
local function test_cancel_ends_a_wait_and_every_later_one(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local answers: mut {string} = {}
  Poll.run(function()
    local task = Poll.spawn(function()
      local _, why = Poll.readable(reader)
      local said = words(why)
      answers[#answers + 1] = said
      local _, again = Clock.sleep(0)
      local said_again = words(again)
      answers[#answers + 1] = said_again
    end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(task:join())
  end)
  assert(answers[1] == Poll.CANCELLED and answers[2] == Poll.CANCELLED,
    table.concat(answers, ","))
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- An error ends the run: the other tasks are closed where they wait,
--- their `<close>` variables with them, and `run` raises it; the next
--- `run` starts afresh.
local function test_an_error_ends_the_run_and_closes_the_rest()
  local closed: boolean = false
  local closer = function() closed = true end
  local ok, err: boolean, any = pcall(Poll.run, function()
    Poll.spawn(function()
      local _ <close> = Defer.new(closer)
      assert(Clock.sleep(Clock.seconds(1)))
    end)
    assert(Clock.sleep(0))
    error("broken", 0)
  end)
  assert(not ok and tostring(err):find("broken\nstack traceback:", 1, true) == 1, tostring(err))
  assert(closed, "the waiting task's <close> variable was not closed")
  local ran: boolean = false
  Poll.run(function() ran = true end)
  assert(ran, "a run after a raise did not run")
end

--- A raise names its module, however the call was wrong.
local function test_a_raise_names_the_module()
  local raising: {function()} = {
    function() Poll.spawn(function() end) end,
    function() Poll.checked_ns(-1, "poll", "span", 1) end,
    function() local _, _ = Poll.ready({ -1 }, { sys.POLLIN }) end,
  }
  for i, call in ipairs(raising) do
    local ok, err: boolean, any = pcall(call)
    assert(not ok and tostring(err):find(": poll: ", 1, true) ~= nil, tostring(i) .. ": " .. tostring(err))
  end
end

local function test_waiting_outside_a_task_raises()
  Test.raises(function() Poll.spawn(function() end) end, "outside Poll.run: call it in the function `Poll.run(main)` runs")
  Poll.run(function()
    Test.raises(function() Poll.run(function() end) end, "already running")
    local notifier = Poll.notifier()
    local inner = coroutine.wrap(function() local _, _ = notifier:wait(0) end)
    Test.raises(function() inner() end, "outside a task's own coroutine")
    Test.raises(function() local _, _ = notifier:wait(-1) end, "from 0")
  end)
end

--- Poll.ready goes on where there is no task to wait in -- outside a
--- run, in a coroutine of its own -- holding the thread for as long as
--- it would have waited, and answers as a task's does.
local function test_ready_outside_a_task_holds_the_thread(tmp: string)
  local reader, writer = fifo(tmp, "r")
  local function outside()
    local began = Clock.monotonic_ns()
    local none, why = Poll.ready({ reader }, { sys.POLLIN }, Clock.ms(8))
    assert(none == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - began >= Clock.ms(8), "the wait returned early")
    local answers = assert(Poll.ready({ reader, writer }, { sys.POLLIN, sys.POLLOUT }, Clock.seconds(5)))
    assert(answers[1] == 0 and ((answers[2] or 0) & sys.POLLOUT) ~= 0, tostring(answers[2]))
  end
  outside()
  Poll.run(function()
    coroutine.wrap(outside)()
  end)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- A wait on one descriptor goes on where there is no task to wait in --
--- outside a run, in a coroutine of its own -- holding the thread for
--- as long as it would have waited, and returns as a task's does.
local function test_a_wait_outside_a_task_holds_the_thread(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local function outside()
    local began = Clock.monotonic_ns()
    local ok, why = Poll.wait(reader, sys.POLLIN, Clock.ms(8))
    assert(not ok and why.kind == "timeout", why)
    ok, why = Poll.readable(reader, Clock.ms(8))
    assert(not ok and why.kind == "timeout", why)
    assert(Clock.monotonic_ns() - began >= Clock.ms(15), "a wait returned early")
    ok, why = Poll.writable(writer, Clock.ms(8))
    assert(ok and why == nil, why)
  end
  outside()
  Poll.run(function()
    coroutine.wrap(outside)()
  end)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

local function test_tasks_waiting_only_on_each_other_raise()
  Test.raises(function()
    Poll.run(function()
      local other: Poll.Task?
      local first = Poll.spawn(function()
        assert(Clock.sleep(0))
        assert(assert(other, "other was spawned"):join())
      end)
      other = Poll.spawn(function() assert(first:join()) end)
      assert(first:join())
    end)
  end, "every task waits on another")
end

local function test_a_yield_of_its_own_raises()
  Test.raises(function()
    Poll.run(function() coroutine.yield() end)
  end, "yielded other than through cosmic.poll")
end

--- A task that other code resumes is told so, in a wait that nothing has ended and in one that a notice has.
local function test_a_task_resumed_by_other_code_is_told_so()
  for _, notified in ipairs({ false, true }) do
    local said: string = ""
    Poll.run(function()
      local notifier = Poll.notifier()
      local waiter: Coroutine? = nil
      Poll.spawn(function()
        waiter = coroutine.running()
        local ok, why = pcall(function() local _, _ = notifier:wait() end)
        said = tostring(ok) .. " " .. tostring(why)
        -- Ended here, the run would find a dead coroutine: it is the run's to resume again.
        assert(Clock.sleep(0))
      end)
      assert(Clock.sleep(0))
      if notified then notifier:notify_all() end
      local _, _ = coroutine.resume((assert(waiter, "the waiter ran")))
    end)
    assert(said:find("false", 1, true) == 1 and said:find("resumed other than by Poll.run", 1, true) ~= nil, said)
  end
end

--- Many tasks each wait on a descriptor of their own at once, and each
--- is woken for its own.
local function test_many_tasks_wait_on_descriptors_at_once(tmp: string)
  local count = 200
  local readers: mut {integer} = {}
  local writers: mut {integer} = {}
  for i = 1, count do
    local reader, writer = fifo(tmp, "p" .. tostring(i))
    readers[#readers + 1], writers[#writers + 1] = reader, writer
  end
  local got: mut {integer: string} = {}
  Poll.run(function()
    for i = 1, count do
      Poll.spawn(function()
        assert(Poll.readable(Array.at(readers, i), Clock.seconds(5)))
        got[i] = assert(sys.read(Array.at(readers, i), 16))
      end)
    end
    assert(Clock.sleep(0))
    for i = count, 1, -1 do
      assert(assert(sys.write(Array.at(writers, i), tostring(i))) > 0)
    end
  end)
  for i = 1, count do
    assert(got[i] == tostring(i), "task " .. tostring(i) .. " read " .. tostring(got[i]))
    local _, _ = sys.close(Array.at(readers, i))
    local _, _ = sys.close(Array.at(writers, i))
  end
end

--- A wait woken one way is woken once: a readable wait with a
--- timeout, woken by data, leaves no timer to wake the task early
--- from its next wait.
local function test_a_wait_is_answered_once(tmp: string)
  local reader, writer = fifo(tmp, "p")
  assert(sys.write(writer, "x") == 1)
  local waited: integer = 0
  Poll.run(function()
    assert(Poll.readable(reader, Clock.ms(4)))
    local before = Clock.monotonic_ns()
    -- Longer than the readable wait's timeout, so a timer it left would end this delay early.
    assert(Clock.sleep(Clock.ms(12)))
    waited = Clock.monotonic_ns() - before
  end)
  assert(waited >= Clock.ms(11), "the delay ended after " .. tostring(waited // Clock.ms(1)) .. " ms")
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- The peer gone, or the descriptor closed, ends a readable wait: the
--- read then says which. The hang-up is a pipe's: macOS's poll never
--- reports a named pipe's writer gone.
local function test_a_hang_up_or_a_closed_descriptor_ends_a_wait(tmp: string)
  local ends = assert(sys.pipe())
  local reader, writer = ends.reader, ends.writer
  assert(sys.set_nonblocking(reader, true))
  local closed_reader, closed_writer = fifo(tmp, "q")
  local _, _ = sys.close(closed_reader)
  Poll.run(function()
    local task = Poll.spawn(function()
      assert(Poll.readable(reader, Clock.seconds(5)))
      assert(sys.read(reader, 16) == "", "the end of what was sent")
    end)
    assert(Clock.sleep(0))
    local _, _ = sys.close(writer)
    assert(task:join(Clock.seconds(5)))
    assert(Poll.readable(closed_reader, Clock.seconds(5)))
  end)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(closed_writer)
end

--- A descriptor closed under a wait without [`Poll.closing`] still ends the wait, as poll(2) answers a closed number,
--- whether its file is closed with it or still open as another descriptor.
local function test_a_descriptor_closed_under_a_wait_ends_it()
  for _, keep in ipairs({ false, true }) do
    local ends = assert(sys.pipe())
    local kept = if keep then assert(sys.dup(ends.reader)) else nil end
    local woke: boolean = false
    Poll.run(function()
      local waiter = Poll.spawn(function()
        local ok, _ = Poll.readable(ends.reader, Clock.seconds(30))
        woke = ok == true
      end)
      assert(Clock.sleep(0))
      assert(Clock.sleep(0))
      local _, _ = sys.close(ends.reader)
      local _, _ = waiter:join(Clock.seconds(5))
      waiter:cancel()
    end)
    local _, _ = sys.close(ends.writer)
    if kept ~= nil then local _, _ = sys.close(kept) end
    assert(woke, "a wait on a closed descriptor ended (its file kept: " .. tostring(keep) .. ")")
  end
end

--- A number closed under a wait whose file is still open elsewhere, taken by a new pipe in the same turn and waited
--- on again for the same events, is watched as the new pipe: what is written to it wakes the new wait.
local function test_a_number_closed_and_opened_again_under_a_wait_is_the_new_file()
  local first = assert(sys.pipe())
  local kept = assert(sys.dup(first.reader))
  local number = first.reader
  local second: sys.Pipe? = nil
  local woke: boolean = false
  Poll.run(function()
    local old = Poll.spawn(function() local _, _ = Poll.readable(number, Clock.seconds(30)) end)
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    local _, _ = sys.close(number)
    local ends = assert(sys.pipe())
    second = ends
    if ends.reader ~= number then
      old:cancel()
      return
    end
    local new = Poll.spawn(function()
      local ok, _ = Poll.readable(ends.reader, Clock.seconds(30))
      woke = ok == true
    end)
    assert(Clock.sleep(0))
    assert(sys.write(ends.writer, "y") == 1)
    local _, _ = new:join(Clock.seconds(5))
    new:cancel()
    old:cancel()
  end)
  local made = assert(second)
  for _, fd in ipairs({ kept, first.writer, made.reader, made.writer }) do
    local _, _ = sys.close(fd)
  end
  if made.reader ~= number then Test.skip("the new pipe did not take the closed number") end
  assert(woke, "the wait on the new pipe ended once it was written to")
end

--- A waited number made another file's by dup2 is watched as that file: what is written to it wakes the wait.
local function test_a_number_another_file_is_put_on_under_a_wait_is_that_file()
  local a, b = assert(sys.pipe()), assert(sys.pipe())
  local woke: boolean = false
  Poll.run(function()
    local waiter = Poll.spawn(function()
      local ok, _ = Poll.readable(a.reader, Clock.seconds(30))
      woke = ok == true
    end)
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    assert(sys.dup2(b.reader, a.reader))
    assert(Clock.sleep(0))
    assert(sys.write(b.writer, "y") == 1)
    local _, _ = waiter:join(Clock.seconds(5))
    waiter:cancel()
  end)
  for _, fd in ipairs({ a.reader, a.writer, b.reader, b.writer }) do
    local _, _ = sys.close(fd)
  end
  assert(woke, "the wait ended once the file put on its number was written to")
end

--- A program that puts a file on the number the run's epoll instance took (the lowest free from 256) takes it from
--- the run, which then waits as before and does not close that file at the end.
local function test_a_file_put_on_the_runs_own_number_leaves_the_run_waiting()
  local high = 256
  local _, _, unopened = sys.fd_flags(high)
  if unopened == nil then Test.skip("descriptor 256 is open already") end
  local a, b = assert(sys.pipe()), assert(sys.pipe())
  local woke: boolean = false
  Poll.run(function()
    local waiter = Poll.spawn(function()
      local ok, _ = Poll.readable(a.reader, Clock.seconds(30))
      woke = ok == true
    end)
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    assert(sys.dup2(b.reader, high))
    assert(Clock.sleep(Clock.ms(10)))
    assert(sys.write(a.writer, "y") == 1)
    local _, _ = waiter:join(Clock.seconds(5))
    waiter:cancel()
  end)
  local still, _, _ = sys.fd_flags(high)
  for _, fd in ipairs({ high, a.reader, a.writer, b.reader, b.writer }) do
    local _, _ = sys.close(fd)
  end
  assert(woke, "the wait ended once its pipe was written to")
  assert(still ~= nil, "the run left the file on its old number open")
end

--- How many of the descriptors from 256 to 1023 are open: where the run's epoll instances go.
local function high_open(): integer
  local count = 0
  for fd = 256, 1023 do
    local flags, _, _ = sys.fd_flags(fd)
    if flags ~= nil then count = count + 1 end
  end
  return count
end

--- More numbers closed between two polls than are noted make the run's epoll set again, and the old one is closed:
--- rounds of it leave no instance open past the run.
local function test_a_set_made_again_closes_the_old_one()
  local a = assert(sys.pipe())
  local before = high_open()
  Poll.run(function()
    local waiter = Poll.spawn(function() local _, _ = Poll.readable(a.reader, Clock.seconds(30)) end)
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    for _ = 1, 5 do
      for _ = 1, 300 do
        local ends = assert(sys.pipe())
        local _, _ = sys.close(ends.reader)
        local _, _ = sys.close(ends.writer)
      end
      assert(Clock.sleep(0))
      assert(Clock.sleep(0))
    end
    waiter:cancel()
  end)
  local after = high_open()
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(after == before, "open from 256: " .. tostring(before) .. " before the run, " .. tostring(after) .. " after")
end

--- A waited number closed under its wait, where the run then makes its epoll set again on the lowest free number from
--- 256, still ends the wait as closed: the set takes another number.
local function test_a_set_made_again_takes_no_number_closed_under_a_wait()
  local high = 256
  local _, _, unopened = sys.fd_flags(high)
  if unopened == nil then Test.skip("descriptor 256 is open already") end
  local a = assert(sys.pipe())
  local _, _, refused = sys.dup2(a.reader, high)
  if refused ~= nil then Test.skip("descriptor 256 is past the limit") end
  local woke: boolean = false
  Poll.run(function()
    local waiter = Poll.spawn(function()
      local ok, _ = Poll.readable(high, Clock.seconds(30))
      woke = ok == true
    end)
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    local _, _ = sys.close(high)
    for _ = 1, 300 do
      local ends = assert(sys.pipe())
      local _, _ = sys.close(ends.reader)
      local _, _ = sys.close(ends.writer)
    end
    local _, _ = waiter:join(Clock.seconds(5))
    waiter:cancel()
  end)
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(woke, "the wait on the closed number ended")
end

--- A wait for a POLL* event past POLLIN and POLLOUT (POLLRDNORM, 0x40 on Linux) is answered as poll(2) answers it.
local function test_a_wait_for_rdnorm_is_answered()
  local a = assert(sys.pipe())
  assert(sys.write(a.writer, "x") == 1)
  local ok: boolean? = nil
  Poll.run(function()
    local done, _ = Poll.wait(a.reader, 0x40, Clock.seconds(5))
    ok = done
  end)
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(ok == true, "the wait for POLLRDNORM ended with the pipe readable")
end

--- Two tasks waiting on one descriptor are both woken by it.
local function test_waits_sharing_a_descriptor_are_each_answered(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local woke: integer = 0
  Poll.run(function()
    for _ = 1, 2 do
      Poll.spawn(function()
        assert(Poll.readable(reader, Clock.seconds(5)))
        woke = woke + 1
      end)
    end
    assert(Clock.sleep(0))
    assert(sys.write(writer, "x") == 1)
  end)
  assert(woke == 2, "woke " .. tostring(woke))
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- A spawned task's error ends the run as main's does.
local function test_a_spawned_task_error_ends_the_run()
  local ok, err: boolean, any = pcall(Poll.run, function()
    local failing = Poll.spawn(function() error("spawned broke", 0) end)
    assert(failing:join())
    error("main went on")
  end)
  assert(not ok and tostring(err):find("spawned broke\nstack traceback:", 1, true) == 1,
    tostring(err))
end

--- A cancel lands wherever the task is: not yet started, cancelling
--- itself, or after the run has ended.
local function test_cancel_before_a_start_or_of_itself_or_after_the_run()
  local answers: mut {string} = {}
  local kept: Poll.Task? = nil
  Poll.run(function()
    local early = Poll.spawn(function()
      local _, why = Clock.sleep(Clock.seconds(1))
      local said = words(why)
      answers[#answers + 1] = said
    end)
    early:cancel()
    local selfish: Poll.Task?
    selfish = Poll.spawn(function()
      assert(selfish, "selfish was spawned"):cancel()
      local _, why = Clock.sleep(Clock.seconds(1))
      local said = words(why)
      answers[#answers + 1] = said
    end)
    assert(early:join())
    assert(selfish:join())
    kept = selfish
  end)
  assert(answers[1] == Poll.CANCELLED and answers[2] == Poll.CANCELLED, table.concat(answers, ","))
  assert(kept, "kept was spawned"):cancel()
end

--- A cancelled task that waits in a loop still lets the others run.
local function test_a_cancelled_task_waiting_in_a_loop_lets_others_run()
  local spins: integer = 0
  local spins_at_first: integer = -1
  Poll.run(function()
    local spinner = Poll.spawn(function()
      for _ = 1, 100 do
        local _, _ = Clock.sleep(Clock.seconds(1))
        spins = spins + 1
      end
    end)
    Poll.spawn(function()
      assert(Clock.sleep(0))
      spins_at_first = spins
    end)
    spinner:cancel()
  end)
  assert(spins == 100, "the spinner spun " .. tostring(spins) .. " times")
  assert(spins_at_first >= 0 and spins_at_first < 100,
    "the delayed task ran only after " .. tostring(spins_at_first) .. " spins")
end

--- A task that raises has its own `<close>` variables closed, as code
--- outside a task would.
local function test_a_raising_task_closes_its_own_close_variables()
  local closed: boolean = false
  local closer = function() closed = true end
  Test.raises(function()
    Poll.run(function()
      local _ <close> = Defer.new(closer)
      error("broken", 0)
    end)
  end, "broken")
  assert(closed, "the raising task's <close> variable was not closed")
end

--- A run that raised, for any reason, leaves the next free to run, and
--- a handle kept from it behaves as a task that has ended.
local function test_a_failed_run_leaves_the_next_free()
  local kept: Poll.Task? = nil
  Test.raises(function()
    Poll.run(function()
      kept = Poll.spawn(function() local _, _ = Clock.sleep(Clock.seconds(1)) end)
      assert(Clock.sleep(0))
      error("broken", 0)
    end)
  end, "broken")
  Test.raises(function()
    Poll.run(function()
      local other: Poll.Task?
      local first = Poll.spawn(function()
        assert(Clock.sleep(0))
        assert(assert(other, "other was spawned"):join())
      end)
      other = Poll.spawn(function() assert(first:join()) end)
    end)
  end, "every task waits on another")
  Poll.run(function()
    assert(kept, "kept was spawned"):cancel()
    local joined, why = assert(kept, "kept was spawned"):join(0)
    assert(not joined and why.kind == "cancelled", why)
  end)
end

--- Timeouts are bounded by what poll takes; a join bounded by one is no
--- deadlock.
local function test_timeouts_are_bounded_and_timed_joins_are_no_deadlock()
  Poll.run(function()
    Test.raises(function() local _, _ = Poll.readable(0, math.maxinteger) end, "from 0 to")
    local a: Poll.Task?
    local b = Poll.spawn(function() local _, _ = assert(a, "a was spawned"):join(Clock.ms(2)) end)
    a = Poll.spawn(function() local _, _ = b:join(Clock.ms(2)) end)
  end)
end

--- `in_task` returns whether the caller is a task of a running run.
local function test_in_task_answers_only_in_a_task()
  assert(not Poll.in_task(), "outside a run")
  local inside: boolean = false
  local nested: boolean = true
  Poll.run(function()
    inside = Poll.in_task()
    coroutine.wrap(function() nested = Poll.in_task() end)()
  end)
  assert(inside and not nested, tostring(inside) .. " " .. tostring(nested))
end

--- `closing` wakes the waits on a descriptor about to be closed.
local function test_closing_answers_the_waits_on_a_descriptor(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local answered: boolean = false
  Poll.run(function()
    local waiter = Poll.spawn(function()
      local ready, _ = Poll.readable(reader, Clock.seconds(5))
      answered = ready == true
    end)
    assert(Clock.sleep(0))
    Poll.closing(reader)
    assert(waiter:join(Clock.seconds(1)))
  end)
  assert(answered, "the wait was not answered")
  Poll.closing(reader)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- `answer` wakes each wait on a descriptor as though it had the events, every place given only what it asked: a
--- module that read into a buffer what another task waits on wakes that task to look there.
local function test_answer_wakes_the_waits_on_a_descriptor_with_its_events(tmp: string)
  local reader, writer = fifo(tmp, "a")
  local readable: boolean = false
  local answers: {integer}? = nil
  local room_answer: integer? = nil
  Poll.run(function()
    local one = Poll.spawn(function()
      local ready, _ = Poll.readable(reader, Clock.seconds(5))
      readable = ready == true
    end)
    local both = Poll.spawn(function()
      answers = assert(Poll.ready({ writer, reader }, { sys.POLLIN, sys.POLLIN }, Clock.seconds(5)))
    end)
    -- A wait for room on it asked for none of the events: it is not told them. (Whether the system answers it on its
    -- own differs: macOS answers a wait for room on a FIFO's read end.)
    local other = Poll.spawn(function()
      local got, _ = Poll.ready({ reader }, { sys.POLLOUT }, Clock.seconds(5))
      if got ~= nil then room_answer = got[1] end
    end)
    assert(Clock.sleep(0))
    Poll.answer(reader, sys.POLLIN)
    assert(one:join(Clock.seconds(1)))
    assert(both:join(Clock.seconds(1)))
    -- A few turns of the run, each a poll that would hand the other wait what the system answers it.
    for _ = 1, 3 do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local room = room_answer
    assert(room == nil or (room & sys.POLLIN) == 0, "a wait for room was answered with what it did not ask")
    other:cancel()
    local _, _ = other:join()
    Test.raises(function() Poll.answer(-1, sys.POLLIN) end, "fd must be a descriptor")
    Test.raises(function() Poll.answer(reader, -1) end, "events must be a mask")
  end)
  assert(readable, "the wait was not answered")
  local got = assert(answers, "the wait on two was not answered")
  assert(got[1] == 0 and got[2] == sys.POLLIN, tostring(got[1]) .. " " .. tostring(got[2]))
  -- Outside a run it does nothing.
  Poll.answer(reader, sys.POLLIN)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- A task has ended once it returned, was killed, or its run is over by a
--- raise, asked in the run or past it.
local function test_a_task_says_whether_it_has_ended()
  local waiting: Poll.Task? = nil
  local raised, _ = pcall(Poll.run, function()
    local returns = Poll.spawn(function() end)
    local killed = Poll.spawn(function() local _, _ = Clock.sleep(Clock.seconds(60)) end)
    waiting = Poll.spawn(function() local _, _ = Clock.sleep(Clock.seconds(60)) end)
    assert(not returns:has_ended() and not killed:has_ended())
    assert(returns:join())
    killed:kill()
    assert(returns:has_ended() and killed:has_ended() and not waiting!:has_ended())
    error("over")
  end)
  assert(not raised and waiting!:has_ended())
end

--- A killed task is ended where it waits and never resumed: its
--- `<close>` variables are closed, its joiners' joins fail with
--- CANCELLED, and neither its descriptor turning ready nor its timeout
--- passing wakes it after.
local function test_kill_ends_a_parked_task_and_its_waits(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local closed: boolean = false
  local resumed: boolean = false
  local joined_ok: boolean? = nil
  local joined_why: string? = nil
  local closer = function() closed = true end
  Poll.run(function()
    local sleeper = Poll.spawn(function()
      local _ <close> = Defer.new(closer)
      local _, _ = Poll.readable(reader, Clock.ms(4))
      resumed = true
    end)
    local joiner = Poll.spawn(function()
      local ok, why = sleeper:join()
      joined_ok, joined_why = ok, words(why)
    end)
    assert(Clock.sleep(0))
    sleeper:kill()
    assert(closed, "the killed task's <close> variable was not closed")
    assert(sys.write(writer, "x") == 1)
    -- Past the killed wait's timeout, with its descriptor ready.
    assert(Clock.sleep(Clock.ms(8)))
    assert(joiner:join())
    local ok, why = sleeper:join()
    assert(not ok and why.kind == "cancelled", why)
  end)
  assert(not resumed, "a killed task was resumed")
  assert(joined_ok ~= true and joined_why == Poll.CANCELLED, joined_why)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- A task killed while it waits to be resumed -- not yet started, or
--- woken but not yet run, whether in the ready queue or in the batch
--- the run is resuming -- never runs again.
local function test_kill_takes_a_ready_task_from_the_queue()
  local ran: mut {string} = {}
  Poll.run(function()
    local unstarted = Poll.spawn(function() ran[#ran + 1] = "unstarted" end)
    unstarted:kill()
    local answered = Poll.spawn(function()
      local _, _ = Clock.sleep(Clock.seconds(1))
      ran[#ran + 1] = "answered"
    end)
    assert(Clock.sleep(0))
    answered:cancel()
    answered:kill()
    local later: Poll.Task?
    Poll.spawn(function() assert(later, "later was spawned"):kill() end)
    later = Poll.spawn(function() ran[#ran + 1] = "later" end)
  end)
  assert(#ran == 0, table.concat(ran, ","))
end

--- Killing a task that has ended, or one kept past its run, does
--- nothing; a task killing itself raises.
local function test_kill_of_an_ended_task_or_of_itself()
  local kept: Poll.Task? = nil
  Poll.run(function()
    local done = Poll.spawn(function() end)
    assert(done:join())
    done:kill()
    assert(done:join())
    local selfish: Poll.Task?
    selfish = Poll.spawn(function()
      Test.raises(function() assert(selfish, "selfish was spawned"):kill() end, "cannot kill itself")
    end)
    assert(selfish:join())
    kept = selfish
  end)
  assert(kept, "kept was spawned"):kill()
end

--- What a `<close>` handler raises as its task is killed, `kill` raises,
--- the task ended and its other `<close>` variables closed all the same;
--- uncaught, it ends the run. A handler there cannot wait through the
--- run, though it is in a task: a wait on one descriptor raises, while
--- Clock.sleep and Poll.ready hold the thread, as a module's cleanup
--- (ending a child) must wait there.
local function test_kill_raises_what_a_close_handler_raises()
  local closed: boolean = false
  local wait_trouble: string = ""
  local sleep_trouble: string = ""
  local ready_trouble: string = ""
  local in_task: boolean = false
  local closer = function() closed = true end
  local raiser = function()
    local _, err: boolean, any = pcall(function() local _, _ = Poll.notifier():wait(0) end)
    wait_trouble = tostring(err)
    -- Clock.sleep holds the thread here, as a module's cleanup (ending a child) must wait.
    local slept, why = Clock.sleep(Clock.ms(1))
    sleep_trouble = if slept then "" else tostring(why) end
    local none, held = Poll.ready({ 0 }, { 0 }, Clock.ms(1))
    ready_trouble = if none == nil and held.kind == "timeout" then "" else tostring(held) end
    local _, trouble: boolean, any = pcall(function() local _, _ = Poll.readable(0, 0) end)
    assert(tostring(trouble):find("while its task is killed", 1, true), tostring(trouble))
    in_task = Poll.in_task()
    error("broken close", 0)
  end
  Poll.run(function()
    local task = Poll.spawn(function()
      local _ <close> = Defer.new(closer)
      local _ <close> = Defer.new(raiser)
      local _, _ = Clock.sleep(Clock.seconds(1))
    end)
    assert(Clock.sleep(0))
    local killed, err: boolean, any = pcall(task.kill, task) -- checked: interface_method_value
    assert(not killed and err == "broken close", tostring(err))
    local ok, why = task:join()
    assert(not ok and why.kind == "cancelled", why)
  end)
  assert(closed, "a <close> variable after the raising one was not closed")
  assert(wait_trouble:find("while its task is killed", 1, true), wait_trouble)
  assert(sleep_trouble == "", "a killed task's close handler could not sleep: " .. sleep_trouble)
  assert(ready_trouble == "", "a killed task's close handler could not wait in Poll.ready: " .. ready_trouble)
  assert(in_task, "in_task answered false for a task being killed")
  Test.raises(function()
    Poll.run(function()
      local task = Poll.spawn(function()
        local _ <close> = Defer.new(raiser)
        local _, _ = Clock.sleep(Clock.seconds(1))
      end)
      assert(Clock.sleep(0))
      task:kill()
    end)
  end, "broken close")
end

--- A wait on several descriptors returns what each had, by place, once
--- one is ready: here the second, while the first has nothing to read.
local function test_a_ready_wait_answers_each_descriptor_s_events(tmp: string)
  local quiet, quiet_writer = fifo(tmp, "q")
  local reader, writer = fifo(tmp, "p")
  local answers: {integer}? = nil
  Poll.run(function()
    local listener = Poll.spawn(function()
      answers = assert(Poll.ready({ quiet, reader }, { sys.POLLIN, sys.POLLIN }, Clock.seconds(5)))
    end)
    -- The listener runs to its wait, then a turn polls it.
    assert(Clock.sleep(0))
    assert(Clock.sleep(0))
    assert(answers == nil, "the wait ended before anything was written")
    assert(sys.write(writer, "hi") == 2)
    assert(listener:join())
  end)
  local ready = assert(answers, "the wait answered")
  assert(ready[1] == 0 and (assert(ready[2]) & sys.POLLIN) ~= 0,
    tostring(ready[1]) .. " " .. tostring(ready[2]))
  for _, fd in ipairs({ quiet, quiet_writer, reader, writer }) do
    local _, _ = sys.close(fd)
  end
end

--- Past its timeout a ready wait returns nil and TIMEOUT, as a readable
--- wait fails; cancelled, it returns nil and CANCELLED; and a descriptor
--- about to close has POLLNVAL.
local function test_a_ready_wait_times_out_is_cancelled_and_is_closed(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local timed: string? = nil
  local cancelled: string? = nil
  local closed: {integer}? = nil
  Poll.run(function()
    local expired, expiry = Poll.ready({ reader }, { sys.POLLIN }, Clock.ms(2))
    assert(expired == nil)
    timed = words(expiry)
    local waiter = Poll.spawn(function()
      local answers, why = Poll.ready({ reader }, { sys.POLLIN })
      assert(answers == nil)
      cancelled = words(why)
    end)
    assert(Clock.sleep(0))
    waiter:cancel()
    assert(waiter:join())
    local closer = Poll.spawn(function()
      closed = assert(Poll.ready({ writer, reader }, { sys.POLLIN, sys.POLLIN }, Clock.seconds(5)))
    end)
    assert(Clock.sleep(0))
    Poll.closing(reader)
    assert(closer:join(Clock.seconds(1)))
  end)
  assert(timed == Poll.TIMEOUT, timed)
  assert(cancelled == Poll.CANCELLED, cancelled)
  local closing = assert(closed, "the wait answered")
  assert(closing[2] == sys.POLLNVAL, tostring(closing[2]))
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

local function test_a_ready_wait_refuses_what_is_no_wait()
  Poll.run(function()
    Test.raises(function() local _, _ = Poll.ready({}, {}) end, "one or more descriptors")
    Test.raises(function() local _, _ = Poll.ready({ 0 }, {}) end, "one or more descriptors")
    Test.raises(function() local _, _ = Poll.ready({ -1 }, { sys.POLLIN }) end, "fds[1] must be a descriptor")
    Test.raises(function() local _, _ = Poll.ready({ 0 }, { -1 }) end, "events[1] must be a mask")
  end)
  -- Outside a run it holds the thread, and refuses the same calls.
  Test.raises(function() local _, _ = Poll.ready({ 0 }, { -1 }) end, "events[1] must be a mask")
end

--- The growth of live memory, in KiB, from `base`, once what is no
--- longer reachable is collected.
local function grown_since(base: number): number
  collectgarbage()
  collectgarbage()
  return collectgarbage("count") - base
end

--- Long time waits woken early are not kept until their times come:
--- a server's tasks, each waiting with a long timeout and woken
--- first, would otherwise hold every wait it ever made, and its task,
--- behind a wait due sooner that is still waiting.
local function test_time_waits_answered_early_are_not_kept()
  local early: number = 0.0
  local late: number = 0.0
  Poll.run(function()
    local sooner = Poll.spawn(function()
      local _, _ = Clock.sleep(Clock.minutes(30))
    end)
    assert(Clock.sleep(0))
    collectgarbage()
    collectgarbage()
    local base = collectgarbage("count")
    for round = 1, 10 do
      local tasks: mut {Poll.Task} = {}
      for i = 1, 1000 do
        tasks[i] = Poll.spawn(function()
          local _, _ = Clock.sleep(Clock.minutes(60))
        end)
      end
      assert(Clock.sleep(0))
      for _, task in ipairs(tasks) do
        task:cancel()
      end
      for _, task in ipairs(tasks) do
        assert(task:join())
      end
      local grown = grown_since(base)
      if round <= 2 then
        early = math.max(early, grown)
      else
        late = math.max(late, grown)
      end
    end
    sooner:cancel()
  end)
  assert(late < early + 128, ("grew %.0f KiB, then %.0f KiB"):format(early, late))
end

--- A task joined over and over with a timeout keeps none of the joins
--- its timeout ended, and still wakes the joins left waiting, in
--- the order they began.
local function test_joins_a_timeout_answers_are_not_kept()
  local early: number = 0.0
  local late: number = 0.0
  local order: mut {string} = {}
  Poll.run(function()
    local sleeper = Poll.spawn(function()
      local _, _ = Clock.sleep(Clock.minutes(60))
    end)
    local function joiner(name: string): Poll.Task
      return Poll.spawn(function()
        assert(sleeper:join())
        order[#order + 1] = name
      end)
    end
    local first = joiner("first")
    assert(Clock.sleep(0))
    collectgarbage()
    collectgarbage()
    local base = collectgarbage("count")
    for round = 1, 10 do
      for _ = 1, 1000 do
        local ok, why = sleeper:join(0)
        assert(not ok and why.kind == "timeout", why)
      end
      local grown = grown_since(base)
      if round <= 2 then
        early = math.max(early, grown)
      else
        late = math.max(late, grown)
      end
    end
    local second = joiner("second")
    assert(Clock.sleep(0))
    sleeper:cancel()
    assert(first:join())
    assert(second:join())
  end)
  assert(late < early + 64, ("grew %.0f KiB, then %.0f KiB"):format(early, late))
  assert(table.concat(order, " ") == "first second", table.concat(order, " "))
end

--- A join woken by a cancel, its task killed before it resumes,
--- is no joiner's either, as one killed while it waits is not.
local function test_joins_killed_after_their_answer_are_not_kept()
  local early: number = 0.0
  local late: number = 0.0
  Poll.run(function()
    local sleeper = Poll.spawn(function()
      local _, _ = Clock.sleep(Clock.minutes(60))
    end)
    assert(Clock.sleep(0))
    collectgarbage()
    collectgarbage()
    local base = collectgarbage("count")
    for round = 1, 10 do
      for _ = 1, 100 do
        local answered = Poll.spawn(function()
          local _, _ = sleeper:join()
        end)
        local waiting = Poll.spawn(function()
          local _, _ = sleeper:join(Clock.seconds(1))
        end)
        assert(Clock.sleep(0))
        answered:cancel()
        answered:kill()
        waiting:kill()
      end
      local grown = grown_since(base)
      if round <= 2 then
        early = math.max(early, grown)
      else
        late = math.max(late, grown)
      end
    end
    sleeper:cancel()
  end)
  assert(late < early + 128, ("grew %.0f KiB, then %.0f KiB"):format(early, late))
end

--- Waits on descriptors that end by a cancel or a kill leave nothing
--- polled: tasks left waiting only on each other still raise rather
--- than wait on a descriptor no task waits on.
local function test_ended_descriptor_waits_leave_nothing_polled(tmp: string)
  local reader, writer = fifo(tmp, "p")
  Test.raises(function()
    Poll.run(function()
      local cancelled = Poll.spawn(function()
        local _, _ = Poll.ready({ reader, reader }, { sys.POLLIN, 0 }, Clock.seconds(100))
      end)
      local killed = Poll.spawn(function()
        local _, _ = Poll.readable(reader, Clock.seconds(100))
      end)
      assert(Clock.sleep(0))
      cancelled:cancel()
      killed:kill()
      assert(Clock.sleep(0))
      local first: Poll.Task?
      local second = Poll.spawn(function()
        local _, _ = assert(first, "first was spawned"):join()
      end)
      first = Poll.spawn(function()
        local _, _ = second:join()
      end)
      local _, _ = first:join()
    end)
  end, "every task waits on another")
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- Waits begin and end on descriptors many of them share, round after
--- round: each wait on a descriptor made ready is woken in the turn
--- it is, those of one turn in the order they began; a wait asking for
--- none of what came stays waiting; and one cancelled, or on a
--- descriptor about to close, is woken so.
local function test_waits_sharing_descriptors_come_and_go(tmp: string)
  local count = 6
  local readers: mut {integer} = {}
  local writers: mut {integer} = {}
  for i = 1, count do
    local reader, writer = fifo(tmp, "p" .. tostring(i))
    readers[#readers + 1], writers[#writers + 1] = reader, writer
  end
  Poll.run(function()
    for round = 1, 20 do
      local seen: mut {string} = {}
      local answers: mut {integer:{integer}} = {}
      local waiting: mut {integer:{Poll.Task}} = {}
      for i = 1, count do
        local row: mut {Poll.Task} = {}
        waiting[i] = row
        for r = 1, 3 do
          local task = Poll.spawn(function()
            local ok, why = Poll.readable(Array.at(readers, i), Clock.seconds(5))
            table.insert(seen, tostring(i) .. "r" .. tostring(r) .. (if ok then "" else " " .. words(why) end))
          end)
          row[#row + 1] = task
        end
        Poll.spawn(function()
          -- The writer is writable, but this wait does not ask that.
          answers[i] = assert(Poll.ready({ Array.at(readers, i), Array.at(writers, i) }, { sys.POLLIN, 0 }, Clock.seconds(5)))
          table.insert(seen, tostring(i) .. "q")
        end)
        Poll.spawn(function()
          assert(Poll.writable(Array.at(writers, i), Clock.seconds(5)))
          table.insert(seen, tostring(i) .. "w")
        end)
      end
      assert(Clock.sleep(0))
      assert(Clock.sleep(0))
      local expected: mut {string} = {}
      for i = 1, count do
        table.insert(expected, tostring(i) .. "w")
      end
      assert(table.concat(seen, ",") == table.concat(expected, ","), table.concat(seen, ","))
      seen, expected = {}, {}
      -- A cancel or a closing wakes its waits at once, a write at the
      -- next poll.
      local at_once, written: mut {string}, mut {string} = {}, {}
      for i = 1, count do
        local how = (i + round) % 3
        if how == 0 then
          Array.at(assert(waiting[i], "every wait of the round has its tasks recorded"), 2):cancel()
          at_once[#at_once + 1] = tostring(i) .. "r2 " .. Poll.CANCELLED
        elseif how == 1 then
          Poll.closing(Array.at(readers, i))
          for r = 1, 3 do
            at_once[#at_once + 1] = tostring(i) .. "r" .. tostring(r)
          end
          at_once[#at_once + 1] = tostring(i) .. "q"
        else
          assert(sys.write(Array.at(writers, i), "x") == 1)
          for r = 1, 3 do
            written[#written + 1] = tostring(i) .. "r" .. tostring(r)
          end
          written[#written + 1] = tostring(i) .. "q"
        end
      end
      assert(Clock.sleep(0))
      for _, list in ipairs({ at_once, written }) do
        for _, each in ipairs(list) do
          expected[#expected + 1] = each
        end
      end
      assert(table.concat(seen, ",") == table.concat(expected, ","), table.concat(seen, ","))
      seen, expected = {}, {}
      for i = 1, count do
        local how = (i + round) % 3
        if how == 0 then
          assert(sys.write(Array.at(writers, i), "x") == 1)
          table.insert(expected, tostring(i) .. "r1")
          table.insert(expected, tostring(i) .. "r3")
          table.insert(expected, tostring(i) .. "q")
        end
      end
      assert(Clock.sleep(0))
      assert(table.concat(seen, ",") == table.concat(expected, ","), table.concat(seen, ","))
      for i = 1, count do
        local how = (i + round) % 3
        local first = if how == 1 then sys.POLLNVAL else sys.POLLIN end
        local pair = assert(answers[i], tostring(i) .. ": the ready wait recorded no answers")
        local on_reader, on_writer = Array.at(pair, 1), Array.at(pair, 2)
        assert((on_reader & first) ~= 0 and on_writer == 0,
          tostring(i) .. ": " .. tostring(on_reader) .. " " .. tostring(on_writer))
        if how ~= 1 then assert(sys.read(Array.at(readers, i), 16) == "x") end
      end
    end
  end)
  for i = 1, count do
    local _, _ = sys.close(Array.at(readers, i))
    local _, _ = sys.close(Array.at(writers, i))
  end
end

--- The error a task raises ends the run with the task's own stack
--- beneath it, down to the function that raised; an error that is no
--- string ends it as it was raised.
local function test_a_task_error_carries_the_task_s_stack()
  local function deep_in_the_task()
    error("deep trouble", 0)
  end
  local ok, err: boolean, any = pcall(Poll.run, function()
    local failing = Poll.spawn(function()
      assert(Clock.sleep(0))
      deep_in_the_task()
    end)
    assert(failing:join())
  end)
  local text = tostring(err)
  assert(not ok and text:find("deep trouble\nstack traceback:", 1, true) == 1, text)
  assert(text:find("deep_in_the_task", 1, true) ~= nil, text)
  local raised = {} -- checked: literal_needs_type
  local again, value: boolean, any = pcall(Poll.run, function() error(raised) end)
  assert(not again and rawequal(value, raised), tostring(value))
end

--- A cancel wakes none of a shielded task's waits, which each wait for
--- what they wait for while the other tasks run; the first wait after
--- the shield fails with CANCELLED. Shields nest, and one left by a
--- raise is let go.
local function test_a_shielded_wait_outlasts_a_cancel()
  local seen: mut {string} = {}
  Poll.run(function()
    local ticks: integer = 0
    local ticker = Poll.spawn(function()
      while true do
        local ticked, _ = Clock.sleep(Clock.ms(1))
        if not ticked then break end
        ticks = ticks + 1
      end
    end)
    local shielded = Poll.spawn(function()
      Poll.shielded(function()
        local ok, why = Clock.sleep(Clock.ms(8))
        table.insert(seen, "delay " .. tostring(ok) .. words(why))
        Poll.shielded(function()
          local inner_ok, inner_why = Clock.sleep(0)
          table.insert(seen, "nested " .. tostring(inner_ok) .. words(inner_why))
        end)
        ok, why = Clock.sleep(0)
        table.insert(seen, "after nested " .. tostring(ok) .. words(why))
      end)
      Test.raises(function() Poll.shielded(function() error("inside", 0) end) end, "inside")
      local ok, why = Clock.sleep(Clock.ms(8))
      table.insert(seen, "after " .. tostring(ok) .. " " .. words(why))
    end)
    assert(Clock.sleep(0))
    shielded:cancel()
    local before = ticks
    assert(shielded:join())
    assert(ticks > before, "nothing else ran while the shielded task waited")
    ticker:cancel()
  end)
  assert(table.concat(seen, ", ") ==
      "delay true, nested true, after nested true, after nil " .. Poll.CANCELLED,
    table.concat(seen, ", "))
end

--- A kill still ends a shielded task where it waits, and a failed run
--- still closes one; shielding outside a task, or no function, raises.
local function test_a_shielded_task_is_killed_and_closed()
  local closed: integer = 0
  local closer = function() closed = closed + 1 end
  Poll.run(function()
    local victim = Poll.spawn(function()
      Poll.shielded(function()
        local _ <close> = Defer.new(closer)
        local _, _ = Clock.sleep(Clock.minutes(60))
      end)
    end)
    assert(Clock.sleep(0))
    victim:cancel()
    victim:kill()
    local ok, why = victim:join()
    assert(not ok and why.kind == "cancelled", why)
  end)
  assert(closed == 1, tostring(closed) .. " closed")
  local ok, err: boolean, any = pcall(Poll.run, function()
    Poll.spawn(function()
      Poll.shielded(function()
        local _ <close> = Defer.new(closer)
        local _, _ = Clock.sleep(Clock.minutes(60))
      end)
    end)
    assert(Clock.sleep(0))
    error("torn down", 0)
  end)
  assert(not ok and tostring(err):find("torn down", 1, true) == 1, tostring(err))
  assert(closed == 2, tostring(closed) .. " closed")
  Test.raises(function() Poll.shielded(function() end) end, "Poll.shielded outside Poll.run")
end

--- What the three waits of this tree took as their longest were each
--- 2^31-1 milliseconds, the most [`sys.poll`] takes.
local function test_the_longest_wait_is_what_sys_poll_takes()
  assert(Poll.MOST_NS == 2147483647 * Clock.ms(1), tostring(Poll.MOST_NS))
  Poll.run(function()
    -- Taken, and cut to a poll's own limit rather than wrapping it.
    local sleeper = Poll.spawn(function()
      local ok, why = Clock.sleep(Poll.MOST_NS)
      assert(not ok and why.kind == "cancelled", why)
    end)
    assert(Clock.sleep(Clock.ms(5)))
    sleeper:cancel()
    assert(sleeper:join())
  end)
end

--- A span is nanoseconds: a delay waits as long as it says, neither a
--- millionth of it nor a million times it, and one nanosecond is a wait
--- that ends rather than none.
local function test_a_wait_lasts_the_nanoseconds_it_is_given(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local delayed: integer = 0
  local readable: integer = 0
  local ready: integer = 0
  local joined: integer = 0
  Poll.run(function()
    local began = Clock.monotonic_ns()
    assert(Clock.sleep(Clock.ms(8)))
    delayed = Clock.monotonic_ns() - began
    began = Clock.monotonic_ns()
    local ok, why = Poll.readable(reader, Clock.ms(8))
    assert(not ok and why.kind == "timeout", why)
    readable = Clock.monotonic_ns() - began
    began = Clock.monotonic_ns()
    local answers, answered = Poll.ready({ reader }, { sys.POLLIN }, Clock.ms(8))
    assert(answers == nil and answered.kind == "timeout", answered)
    ready = Clock.monotonic_ns() - began
    local sleeper = Poll.spawn(function() local _, _ = Clock.sleep(Clock.seconds(30)) end)
    began = Clock.monotonic_ns()
    local ended, reason = sleeper:join(Clock.ms(8))
    assert(not ended and reason.kind == "timeout", reason)
    joined = Clock.monotonic_ns() - began
    sleeper:kill()
    assert(Clock.sleep(1))
    assert(Clock.sleep(0))
  end)
  for name, took in pairs({ delay = delayed, readable = readable, ready = ready, join = joined }) do
    assert(took >= Clock.ms(7) and took < Clock.seconds(10),
      name .. " waited " .. tostring(took // Clock.ms(1)) .. " ms, not about 8")
  end
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- What a wait on one descriptor returns, in a task and out of one: true
--- and "" at once for what is ready, false and TIMEOUT at about its
--- timeout for what is not.
local function test_one_wait_answers_alike_in_a_task_and_out_of_one(tmp: string)
  local quiet, quiet_writer = fifo(tmp, "q")
  local ready, ready_writer = fifo(tmp, "r")
  assert(sys.write(ready_writer, "x"))
  local function answers()
    local began = Clock.monotonic_ns()
    local ok, why = Poll.wait(ready, sys.POLLIN, Clock.seconds(5))
    assert(ok and why == nil, why)
    assert(Clock.monotonic_ns() - began < Clock.seconds(2), "a ready descriptor was waited for")
    ok, why = Poll.wait(ready_writer, sys.POLLOUT, Clock.seconds(5))
    assert(ok and why == nil, why)
    began = Clock.monotonic_ns()
    ok, why = Poll.wait(quiet, sys.POLLIN, Clock.ms(8))
    assert(not ok and why.kind == "timeout", why)
    local took = Clock.monotonic_ns() - began
    assert(took >= Clock.ms(7) and took < Clock.seconds(5), tostring(took))
    ok, why = Poll.readable(quiet, 0)
    assert(not ok and why.kind == "timeout", why)
    ok, why = Poll.writable(quiet_writer, 0)
    assert(ok and why == nil, why)
  end
  answers()
  Poll.run(answers)
  for _, fd in ipairs({ quiet, quiet_writer, ready, ready_writer }) do
    local _, _ = sys.close(fd)
  end
end

--- A wait is cancelled in a task, as every wait is, and refuses what is
--- no wait wherever it is called.
local function test_a_wait_is_cancelled_and_refuses_what_is_no_wait(tmp: string)
  local reader, writer = fifo(tmp, "p")
  Poll.run(function()
    local cancelled: string = ""
    local waiter = Poll.spawn(function()
      local ok, why = Poll.wait(reader, sys.POLLIN)
      assert(not ok)
      cancelled = why.message
    end)
    assert(Clock.sleep(0))
    waiter:cancel()
    assert(waiter:join())
    assert(cancelled == Poll.CANCELLED, cancelled)
  end)
  for _, inside in ipairs({ false, true }) do
    local function refuses()
      Test.raises(function() local _, _ = Poll.wait(-1, sys.POLLIN) end, "fd must be a descriptor")
      Test.raises(function() local _, _ = Poll.wait(reader, -1) end, "events must be a mask")
      Test.raises(function() local _, _ = Poll.wait(reader, sys.POLLIN, -1) end, "timeout_ns must be")
      -- The caller of the wait is blamed, by its file and line.
      for _, call in ipairs({
          function() local _, _ = Poll.wait(-1, sys.POLLIN) end,
          function() local _, _ = Poll.readable(reader, -1) end,
          function() local _, _ = Poll.writable(-1) end,
      }) do
        local ok, err = pcall(call)
        assert(not ok and tostring(err):find("^cosmic%.poll_test:%d+: poll: ") ~= nil, tostring(err))
      end
    end
    if inside then Poll.run(refuses) else refuses() end
  end
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- The check every timeout is held to, at the level the caller names: a
--- float, a negative and one past what a wait takes raise, nil and
--- the ends of the range do not.
local function test_checked_ns_refuses_what_no_wait_can_last()
  Poll.checked_ns(nil, "poll", "span", 1)
  Poll.checked_ns(0, "poll", "span", 1)
  Poll.checked_ns(Poll.MOST_NS, "poll", "span", 1)
  local function refused(value: any)
    local ok, err: boolean, any = pcall(function() Poll.checked_ns(value, "poll", "span", 1) end)
    assert(not ok, "accepted " .. tostring(value))
    local text = tostring(err)
    assert(text:find("poll: span must be nil or an integer from 0 to " .. tostring(Poll.MOST_NS), 1, true), text)
    -- Level 1 is the function that calls it: this file's own, not poll.tl.
    assert(text:find("poll_test:", 1, true), text)
  end
  refused(1.5)
  refused(2.0)
  refused(-1)
  refused(Poll.MOST_NS + 1)
  refused("1")
end

--- While a failed run closes its tasks, a `<close>` handler that waits
--- is refused rather than allowed to hold the thread, as in a task being
--- killed: `wait` raises, naming the closing.
local function test_a_wait_raises_while_the_run_closes_its_tasks(tmp: string)
  local reader, writer = fifo(tmp, "p")
  local trouble: string = ""
  local waiter = function()
    local _, err: boolean, any = pcall(function() local _, _ = Poll.wait(reader, sys.POLLIN, 0) end)
    trouble = tostring(err)
  end
  local ok, err: boolean, any = pcall(Poll.run, function()
    Poll.spawn(function()
      local _ <close> = Defer.new(waiter)
      local _, _ = Clock.sleep(Clock.seconds(30))
    end)
    assert(Clock.sleep(0))
    error("the run fails", 0)
  end)
  assert(not ok and tostring(err):find("the run fails", 1, true) ~= nil, tostring(err))
  assert(trouble:find("Poll.wait while Poll.run closes its tasks", 1, true), trouble)
  local _, _ = sys.close(reader)
  local _, _ = sys.close(writer)
end

--- Starts `n` tasks that each wait on `notifier` and note `id` in `order`
--- when woken, then yields once so they all wait.
local function spawn_waiters(notifier: Poll.Notifier, n: integer, order: mut {integer}): {Poll.Task}
  local tasks: mut {Poll.Task} = {}
  for id = 1, n do
    tasks[id] = Poll.spawn(function()
      local ok, _ = notifier:wait(Clock.seconds(30))
      if ok then order[#order + 1] = id end
    end)
  end
  assert(Clock.sleep(0))
  assert(notifier:waiting() == n)
  return tasks
end

local function test_notify_one_wakes_the_longest_waiter_only()
  local order: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local tasks = spawn_waiters(notifier, 3, order)
    notifier:notify_one()
    assert(notifier:waiting() == 2)
    assert(Clock.sleep(0))
    assert(#order == 1 and order[1] == 1)
    notifier:notify_one()
    assert(Clock.sleep(0))
    assert(#order == 2 and order[2] == 2)
    notifier:notify_all()
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(table.concat(order as {string}, ",") == "1,2,3") -- checked: cast_refused
  end)
end

local function test_notify_all_wakes_every_waiter_in_order_and_not_later_ones()
  local order: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local tasks = spawn_waiters(notifier, 50, order)
    notifier:notify_all()
    assert(notifier:waiting() == 0)
    local late = Poll.spawn(function()
      local woke, _ = notifier:wait(Clock.ms(5))
      assert(woke == nil)
    end)
    for _, task in ipairs(tasks) do
      assert(task:join())
    end
    assert(late:join())
    assert(#order == 50)
    for i = 1, 50 do
      assert(order[i] == i, "woken out of order at " .. tostring(i))
    end
  end)
end

local function test_a_notifier_wait_times_out()
  Poll.run(function()
    local notifier = Poll.notifier()
    local ok, why = notifier:wait(Clock.ms(5))
    assert(not ok and why.kind == "timeout")
    assert(notifier:waiting() == 0)
  end)
end

local function test_a_cancelled_notifier_wait_answers_cancelled_and_leaves()
  local answer: string = ""
  Poll.run(function()
    local notifier = Poll.notifier()
    local task = Poll.spawn(function()
      local _, why = notifier:wait()
      answer = words(why)
      local _, again = notifier:wait()
      assert((again ~= nil and again.kind == "cancelled"))
    end)
    assert(Clock.sleep(0))
    assert(notifier:waiting() == 1)
    task:cancel()
    assert(task:join())
    assert(notifier:waiting() == 0)
  end)
  assert(answer == Poll.CANCELLED)
end

local function test_a_notice_with_no_waiter_is_not_remembered()
  Poll.run(function()
    local notifier = Poll.notifier()
    notifier:notify_one()
    notifier:notify_all()
    assert(notifier:waiting() == 0)
    local ok, why = notifier:wait(Clock.ms(5))
    assert(not ok and why.kind == "timeout")
  end)
end

local function test_a_killed_waiter_is_removed_and_the_next_one_is_woken()
  local order: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local tasks = spawn_waiters(notifier, 3, order)
    Array.at(tasks, 1):kill()
    assert(notifier:waiting() == 2)
    notifier:notify_one()
    assert(Array.at(tasks, 2):join())
    assert(#order == 1 and order[1] == 2)
    notifier:notify_all()
    assert(Array.at(tasks, 3):join())
  end)
end

local function test_a_queue_pattern_loses_no_item()
  local queue: mut {integer} = {}
  local got: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local consumer = Poll.spawn(function()
      while #got < 3 do
        while #queue == 0 do assert(notifier:wait(Clock.seconds(30))) end
        local appended = assert(table.remove(queue, 1), "the wait above returns with an item queued")
        got[#got + 1] = appended
      end
    end)
    -- Queued before the consumer first waits, and in a burst.
    queue[#queue + 1] = 1
    notifier:notify_one()
    assert(Clock.sleep(0))
    queue[#queue + 1] = 2
    notifier:notify_one()
    queue[#queue + 1] = 3
    notifier:notify_one()
    assert(consumer:join(Clock.seconds(30)))
  end)
  assert(table.concat(got as {string}, ",") == "1,2,3") -- checked: cast_refused
end

--- Waits leave a notifier from the middle, by a timeout, a cancel or a kill, and new ones come: the ones
--- left are woken longest first, though one has waited since before all the others.
local function test_a_notifier_keeps_its_order_as_waits_leave_and_come()
  Poll.run(function()
    local order: mut {integer} = {}
    local notifier = Poll.notifier()
    local function waiter(id: integer): Poll.Task
      return Poll.spawn(function()
        assert(notifier:wait(Clock.seconds(30)))
        order[#order + 1] = id
      end)
    end
    local kept: mut {Poll.Task} = { waiter(1) }
    for round = 1, 30 do
      local leaving: mut {Poll.Task} = {}
      for i = 1, 20 do
        if i == 7 and round % 10 == 0 then
          local stays = waiter(#kept + 1)
          kept[#kept + 1] = stays
        else
          local timeout = if i % 3 == 0 then Clock.ms(1) else Clock.seconds(30) end
          leaving[#leaving + 1] = Poll.spawn(function()
            local woken, _ = notifier:wait(timeout)
            assert(woken == nil, "a wait that was to leave was woken")
          end)
        end
      end
      assert(Clock.sleep(Clock.ms(2)))
      for i, task in ipairs(leaving) do
        if i % 2 == 0 then task:cancel() end
      end
      assert(Clock.sleep(0))
      for _, task in ipairs(leaving) do
        task:kill()
      end
      assert(notifier:waiting() == #kept, tostring(notifier:waiting()))
    end
    -- One the notifier has moved since it came leaves too.
    assert(table.remove(kept, 3)):kill()
    assert(notifier:waiting() == #kept, tostring(notifier:waiting()))
    notifier:notify_one()
    assert(assert(kept[1]):join())
    assert(#order == 1 and notifier:waiting() == #kept - 1)
    notifier:notify_all()
    for _, task in ipairs(kept) do
      assert(task:join())
    end
    assert(table.concat(order, ",") == "1,2,4", table.concat(order, ","))
    assert(notifier:waiting() == 0)
  end)
end

local function test_notify_is_callable_from_a_close_handler()
  local done: boolean = false
  Poll.run(function()
    local notifier = Poll.notifier()
    local waiter = Poll.spawn(function()
      assert(notifier:wait(Clock.seconds(30)))
      done = true
    end)
    assert(Clock.sleep(0))
    local closing = function() notifier:notify_all() end
    local victim = Poll.spawn(function()
      local _ <close> = Defer.new(closing)
      local _, _ = Clock.sleep(Clock.seconds(30))
    end)
    assert(Clock.sleep(0))
    victim:kill()
    assert(waiter:join(Clock.seconds(30)))
  end)
  assert(done)
end

local function test_a_notifier_is_one_runs_and_waits_only_in_a_task()
  Test.raises(function() Poll.notifier() end, "Poll.notifier outside Poll.run: call it in the function `Poll.run(main)` runs")
  local kept: Poll.Notifier? = nil
  Poll.run(function()
    kept = Poll.notifier()
    Test.raises(function() local _, _ = assert(kept, "the notifier was made"):wait(-1) end, "timeout_ns must be")
  end)
  local notifier = assert(kept, "the notifier was made")
  notifier:notify_all()
  assert(notifier:waiting() == 0)
  Test.raises(function() local _, _ = notifier:wait(0) end, "Notifier:wait outside Poll.run")
  Poll.run(function()
    Test.raises(function() local _, _ = notifier:wait(0) end, "notifier of another run")
    local co = coroutine.wrap(function() local _, _ = notifier:wait(0) end)
    Test.raises(function() co() end, "outside a task's own coroutine")
  end)
end

local function test_a_notice_for_a_waiter_killed_before_it_runs_passes_on()
  local woken: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local tasks: mut {Poll.Task} = {}
    for id = 1, 2 do
      tasks[id] = Poll.spawn(function()
        local woke, _ = notifier:wait(Clock.ms(300))
        if woke then woken[#woken + 1] = id end
      end)
    end
    assert(Clock.sleep(0))
    notifier:notify_one()
    Array.at(tasks, 1):kill()
    assert(Array.at(tasks, 2):join(Clock.seconds(30)))
    assert(#woken == 1 and woken[1] == 2)
  end)
end

local function test_a_notice_for_a_waiter_killed_in_the_same_batch_passes_on()
  local woken: mut {integer} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local tasks: mut {Poll.Task} = {}
    for id = 1, 2 do
      local task = Poll.spawn(function()
        local woke, _ = notifier:wait(Clock.ms(300))
        if woke then woken[#woken + 1] = id end
      end)
      tasks[#tasks + 1] = task
    end
    assert(Clock.sleep(0))
    assert(notifier:waiting() == 2)
    -- Ready before the notice, so it runs ahead of the woken waiter in
    -- the one batch and kills it there.
    local killer = Poll.spawn(function() Array.at(tasks, 1):kill() end)
    notifier:notify_one()
    assert(killer:join(Clock.seconds(30)))
    assert(Array.at(tasks, 2):join(Clock.seconds(30)))
    assert(#woken == 1 and woken[1] == 2)
  end)
end

local function test_a_waiter_cancelled_after_its_notice_still_answers_true()
  local ok: boolean = false
  Poll.run(function()
    local notifier = Poll.notifier()
    local task = Poll.spawn(function()
      local woke, _ = notifier:wait(Clock.seconds(30))
      ok = woke == true
    end)
    assert(Clock.sleep(0))
    notifier:notify_one()
    task:cancel()
    assert(task:join(Clock.seconds(30)))
  end)
  assert(ok)
end

local function test_a_notice_beats_a_timeout_reached_in_the_same_tick()
  local answers: mut {string} = {}
  Poll.run(function()
    local notifier = Poll.notifier()
    local task = Poll.spawn(function()
      local ok, why = notifier:wait(Clock.ms(2))
      table.insert(answers, tostring(ok) .. ":" .. words(why))
    end)
    assert(Clock.sleep(0))
    -- Past the deadline, but not yet expired by the run.
    local until_ns = Clock.monotonic_ns() + Clock.ms(4)
    while Clock.monotonic_ns() < until_ns do end
    notifier:notify_one()
    assert(task:join(Clock.seconds(30)))
    assert(notifier:waiting() == 0)
  end)
  assert(#answers == 1 and answers[1] == "true:")
end

local function test_a_timeout_beats_a_notice_sent_in_the_same_tick()
  local answers: mut {string} = {}
  local spare: boolean = false
  Poll.run(function()
    local notifier = Poll.notifier()
    local task = Poll.spawn(function()
      local ok, why = notifier:wait(Clock.ms(5))
      table.insert(answers, tostring(ok) .. ":" .. words(why))
    end)
    local sender = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(5)))
      notifier:notify_one()
      spare = true
    end)
    assert(task:join(Clock.seconds(30)))
    assert(sender:join(Clock.seconds(30)))
    assert(notifier:waiting() == 0)
  end)
  assert(spare)
  assert(#answers == 1 and answers[1] == "nil:" .. Poll.TIMEOUT)
end

local function test_a_notifier_wait_without_a_timeout_is_woken_by_a_later_task()
  local woken: boolean = false
  Poll.run(function()
    local notifier = Poll.notifier()
    local waiter = Poll.spawn(function()
      local woke, _ = notifier:wait()
      woken = woke == true
    end)
    local sender = Poll.spawn(function()
      assert(Clock.sleep(0))
      assert(notifier:waiting() == 1)
      notifier:notify_one()
    end)
    assert(waiter:join())
    assert(sender:join())
  end)
  assert(woken)
end

local function test_a_notifier_wait_nobody_can_end_is_a_deadlock()
  Test.raises(function()
    Poll.run(function()
      local notifier = Poll.notifier()
      local _, _ = notifier:wait()
    end)
  end, "every task waits on another")
end

--- Outside a run, `within` is a run of its own: `f` is a task, and the
--- call returns only once the task `f` left running has ended.
local function test_within_outside_a_run_runs_f_in_a_run_it_waits_out()
  local in_task: boolean = false
  local left_ended: boolean = false
  Poll.within(function()
    in_task = Poll.in_task()
    Poll.spawn(function()
      assert(Clock.sleep(0))
      left_ended = true
    end)
  end)
  assert(in_task, "f ran outside a task")
  assert(left_ended, "within returned before a task of its run ended")
  assert(not Poll.in_task(), "the run outlived within")
end

--- In a task, `within` is a call: `f` runs in the caller's task, which a
--- join of that task shows by refusing, and a task it leaves running
--- goes on in the caller's run past the return.
local function test_within_in_a_task_calls_f_there_and_leaves_its_tasks_to_the_run()
  local refused: string = ""
  local ended_at_return: boolean = true
  local left_ended: boolean = false
  Poll.run(function()
    local caller: Poll.Task?
    caller = Poll.spawn(function()
      Poll.within(function()
        refused = Test.raises(function()
          local _, _ = assert(caller, "the caller was spawned"):join()
        end)
        Poll.spawn(function()
          assert(Clock.sleep(0))
          left_ended = true
        end)
      end)
      ended_at_return = left_ended
    end)
  end)
  assert(refused:find("a task cannot join itself", 1, true) ~= nil, refused)
  assert(not ended_at_return, "within waited for a task f left running")
  assert(left_ended, "the run did not wait for the task f left running")
end

--- A `<close>` local that records its closing.
local class Closing
  mut closed: boolean

  function __close(self)
    self.closed = true
  end
end

--- A string `f` raises outside a run comes with `f`'s stack, the task it
--- spawned closed; a value that is no string is raised as it is.
local function test_within_outside_a_run_raises_what_f_raised_as_a_run_does()
  local closing: Closing = { closed = false }
  local resumed: boolean = false
  local why = Test.raises(function()
    Poll.within(function()
      Poll.spawn(function()
        local _held <close> = closing
        local _, _ = Clock.sleep(Poll.MOST_NS)
        resumed = true
      end)
      assert(Clock.sleep(0))
      error("f failed")
    end)
  end, "f failed")
  assert(why:find("stack traceback:", 1, true) ~= nil, why)
  assert(closing.closed and not resumed, "the task f spawned was not closed where it waited")
  assert(not Poll.in_task(), "the run outlived its error")
  local value: {string} = { "no string" }
  local ok, raised: boolean, any = pcall(Poll.within, function() error(value) end)
  assert(not ok and raised == value, tostring(raised))
end

--- In a task the caller catches what `f` raised, as raised, and both it
--- and the task `f` spawned go on.
local function test_within_in_a_task_raises_what_f_raised_to_its_caller()
  local raised: string = ""
  local left_ended: boolean = false
  Poll.run(function()
    local ok, err: boolean, any = pcall(Poll.within, function()
      Poll.spawn(function()
        assert(Clock.sleep(0))
        left_ended = true
      end)
      error("f failed", 0)
    end)
    assert(not ok)
    raised = tostring(err)
  end)
  assert(raised == "f failed", raised)
  assert(left_ended, "the task f spawned did not go on")
end

--- In a task, a cancel of the caller wakes the wait `f` is in.
local function test_within_in_a_task_is_cancelled_as_its_caller_is()
  local why: string = ""
  Poll.run(function()
    local caller = Poll.spawn(function()
      Poll.within(function()
        local _, trouble = Clock.sleep(Poll.MOST_NS)
        why = words(trouble)
      end)
    end)
    assert(Clock.sleep(0))
    caller:cancel()
    assert(caller:join())
  end)
  assert(why == Poll.CANCELLED, why)
end

--- In a coroutine a task made there is a run and no task: `f` is called
--- in place, where a spawn raises, and no second run is begun.
local function test_within_in_a_coroutine_of_a_task_calls_f_where_spawn_raises()
  local message: string = ""
  Poll.run(function()
    local inner = coroutine.wrap(function()
      message = Test.raises(function()
        Poll.within(function() Poll.spawn(function() end) end)
      end, "outside a task's own coroutine")
    end)
    inner()
  end)
  assert(message ~= "")
end

local function test_clock_sleep_in_a_task_lets_the_others_run()
  local seen: mut {string} = {}
  Poll.run(function()
    local a = Poll.spawn(function()
      seen[#seen + 1] = "a1"
      assert(Clock.sleep(0))
      seen[#seen + 1] = "a2"
    end)
    local b = Poll.spawn(function()
      seen[#seen + 1] = "b1"
      assert(Clock.sleep(0))
      seen[#seen + 1] = "b2"
    end)
    assert(a:join())
    assert(b:join())
  end)
  assert(table.concat(seen, " ") == "a1 b1 a2 b2", table.concat(seen, " "))
end

--- Under a C call a task cannot yield across, Clock.sleep sleeps the
--- thread, as it does in a killed task's `<close>` handler
--- (test_kill_raises_what_a_close_handler_raises).
local function test_clock_sleep_sleeps_the_thread_where_a_task_cannot_park()
  local under_c: boolean = false
  Poll.run(function()
    local order: mut {integer} = { 2, 1 }
    table.sort(order, function(x: integer, y: integer): boolean
      local slept, _ = Clock.sleep(0)
      under_c = slept == true
      return x < y
    end)
  end)
  assert(under_c, "a sleep under table.sort did not answer true")
end

local function test_clock_sleep_in_a_task_takes_a_span_longer_than_a_delay_does()
  local why_ended: string = ""
  Poll.run(function()
    local task = Poll.spawn(function()
      local ok, why = Clock.sleep(Poll.MOST_NS + 1)
      if not ok then why_ended = why.kind end
    end)
    assert(Clock.sleep(0))
    task:cancel()
    local _, _ = task:join()
  end)
  assert(why_ended == "cancelled", why_ended)
end

--- A descriptor whose owner says of its close stays in the run's epoll set between waits: a file that takes its number
--- after it closed, a copy of the old one still open, is watched as itself by the next wait, whoever's that is.
local function test_an_owned_descriptors_number_taken_by_another_file_is_the_new_file()
  for _, says in ipairs({ true, false }) do
    local first = assert(sys.pipe())
    local copy = assert(sys.dup(first.reader))
    local number = first.reader
    local taken: boolean = false
    local others: mut {integer} = {}
    Poll.run(function()
      assert(sys.write(first.writer, "x") == 1)
      assert(owned(number, sys.POLLIN, Clock.seconds(5)))
      assert(sys.read(number, 1) == "x")
      -- The owner either calls Poll.closing or leaves the close for the core to note.
      if says then Poll.closing(number) end
      local _, _ = sys.close(number)
      local second = assert(sys.pipe())
      others[#others + 1] = second.reader
      others[#others + 1] = second.writer
      taken = second.reader == number
      local writer = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(5)))
        assert(sys.write(second.writer, "y") == 1)
      end)
      assert(Poll.readable(second.reader, Clock.seconds(5)))
      assert(writer:join())
    end)
    for _, fd in ipairs({ copy, first.writer, others[1]!, others[2]! }) do
      local _, _ = sys.close(fd)
    end
    if not taken then Test.skip("the new pipe took another number") end
  end
end

--- An owned descriptor stays in the run's epoll set once its wait ends, and leaves it as its owner says it closes,
--- though a copy keeps its file open: seen by adding it again to the set, on the number the run's instance takes.
local function test_an_owned_descriptor_stays_in_the_set_until_its_owner_closes_it()
  local high = 256
  local _, _, unopened = sys.fd_flags(high)
  if unopened == nil then Test.skip("descriptor 256 is open already") end
  local probe, _, none = sys.epoll_create()
  if probe == nil then Test.skip("no epoll here: errno " .. tostring(none)) end
  local _, _ = sys.close(probe!)
  if probe ~= high then Test.skip("an epoll instance is not given descriptor 256") end
  local a = assert(sys.pipe())
  local kept, left: boolean?, boolean? = nil, nil
  Poll.run(function()
    assert(sys.write(a.writer, "x") == 1)
    assert(owned(a.reader, sys.POLLIN, Clock.seconds(5)))
    local added, _, _ = sys.epoll_ctl(high, "add", a.reader, sys.POLLIN, 0)
    kept = not added
    Poll.closing(a.reader)
    local again, _, _ = sys.epoll_ctl(high, "add", a.reader, sys.POLLIN, 0)
    left = again
  end)
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(kept == true, "the set holds it between waits")
  assert(left == true, "the set lets it go as it closes")
end

--- A wait no event ended leaves nothing in the set, which may hold another file under the number: the next wait adds the
--- descriptor afresh.
local function test_an_owned_descriptor_whose_wait_ran_out_leaves_the_set()
  local high = 256
  local _, _, unopened = sys.fd_flags(high)
  if unopened == nil then Test.skip("descriptor 256 is open already") end
  local probe, _, none = sys.epoll_create()
  if probe == nil then Test.skip("no epoll here: errno " .. tostring(none)) end
  local _, _ = sys.close(probe!)
  if probe ~= high then Test.skip("an epoll instance is not given descriptor 256") end
  local a = assert(sys.pipe())
  local left: boolean? = nil
  Poll.run(function()
    assert(not owned(a.reader, sys.POLLIN, Clock.ms(5)))
    local added, _, _ = sys.epoll_ctl(high, "add", a.reader, sys.POLLIN, 0)
    left = added
  end)
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(left == true, "the set lets it go as its wait runs out")
end

--- What comes on an owned descriptor while nothing waits on it neither keeps the run from sleeping nor is lost to the
--- next wait.
local function test_an_owned_descriptor_ready_between_waits_wakes_the_next_one()
  local a = assert(sys.pipe())
  local spent = 0
  Poll.run(function()
    assert(sys.write(a.writer, "x") == 1)
    assert(owned(a.reader, sys.POLLIN, Clock.seconds(5)))
    -- Unread, it stays ready through this sleep.
    local before = Clock.cpu_ns()
    assert(Clock.sleep(Clock.ms(300)))
    spent = Clock.cpu_ns() - before
    assert(owned(a.reader, sys.POLLIN, Clock.seconds(5)))
    assert(owned(a.reader, sys.POLLIN | sys.POLLOUT, Clock.seconds(5)))
    assert(sys.read(a.reader, 1) == "x")
    assert(not owned(a.reader, sys.POLLIN, Clock.ms(5)))
    assert(sys.write(a.writer, "y") == 1)
    assert(owned(a.reader, sys.POLLIN, Clock.seconds(5)))
  end)
  local _, _ = sys.close(a.reader)
  local _, _ = sys.close(a.writer)
  assert(spent < Clock.ms(150), "the run spent " .. tostring(spent) .. " ns of CPU asleep")
end

--- A lock is given in the order it was asked for, and to one task at a time.
local function test_a_lock_is_held_by_one_task_at_a_time()
  local lock = Poll.lock("someone holds it")
  local order: mut {integer} = {}
  local holding = 0
  Poll.run(function()
    assert(lock:acquire())
    for i = 1, 5 do
      Poll.spawn(function()
        assert(lock:acquire())
        holding = holding + 1
        assert(holding == 1, "two tasks hold the lock")
        assert(Clock.sleep(0))
        order[#order + 1] = i
        holding = holding - 1
        lock:release()
      end)
    end
    assert(Clock.sleep(0))
    assert(#order == 0, "a held lock was given")
    lock:release()
  end)
  assert(table.concat(order, " ") == "1 2 3 4 5", table.concat(order, " "))
end

--- The turn passes to the next task where the one it was offered is cancelled or killed: it is never lost.
local function test_a_lock_offered_to_a_task_that_ends_goes_to_the_next()
  for _, how in ipairs({ "cancelled first", "cancelled after", "killed first", "killed after" }) do
    local lock = Poll.lock("someone holds it")
    local got = false
    Poll.run(function()
      assert(lock:acquire())
      local first = Poll.spawn(function()
        if lock:acquire() then lock:release() end
      end)
      local second = Poll.spawn(function()
        got = lock:acquire() == true
      end)
      assert(Clock.sleep(0))
      if how:find("after", 1, true) ~= nil then lock:release() end
      if how:find("killed", 1, true) ~= nil then first:kill() else first:cancel() end
      if how:find("first", 1, true) ~= nil then lock:release() end
      local ok, why = second:join(Clock.seconds(5))
      assert(ok, how .. ": " .. words(why))
    end)
    assert(got, how)
  end
end

--- A task that lets a lock go and asks for it again at once waits its turn behind those that asked before.
local function test_a_lock_asked_for_again_at_once_goes_to_the_one_that_waits()
  local lock = Poll.lock("someone holds it")
  local order: mut {string} = {}
  Poll.run(function()
    assert(lock:acquire())
    Poll.spawn(function()
      assert(lock:acquire())
      order[#order + 1] = "waiter"
      assert(Clock.sleep(0))
      lock:release()
    end)
    assert(Clock.sleep(0))
    lock:release()
    assert(lock:acquire())
    order[#order + 1] = "again"
    lock:release()
  end)
  assert(table.concat(order, " ") == "waiter again", table.concat(order, " "))
end

--- A task cancelled as it waits for a lock does not have it, and says why.
local function test_a_cancelled_wait_for_a_lock_leaves_it_held()
  local lock = Poll.lock("someone holds it")
  Poll.run(function()
    assert(lock:acquire())
    local kind: string? = nil
    local waiter = Poll.spawn(function()
      local ok, why = lock:acquire()
      if not ok then kind = why.kind end
    end)
    assert(Clock.sleep(0))
    waiter:cancel()
    assert(waiter:join())
    assert(kind == "cancelled", tostring(kind))
    lock:release()
  end)
end

--- A lock and a flight belong to no run: they are used outside one, and in one run after another.
local function test_a_lock_and_a_flight_belong_to_no_run()
  local lock, flight = Poll.lock("someone holds it"), Poll.flight("someone is at it")
  local function used()
    assert(lock:acquire())
    lock:release()
    assert(flight:wait_out())
    do
      local _ <close> = flight:begin()
      assert(flight:under_way())
    end
    assert(not flight:under_way())
  end
  used()
  Poll.run(used)
  Poll.run(used)
  assert(lock:acquire())
  local ok, why = lock:acquire()
  assert(not ok and words(why) == "someone holds it", words(why))
  lock:release()
  Test.raises(function() lock:release() end, "a lock no one holds")
  local _ <close> = flight:begin()
  ok, why = flight:wait_out()
  assert(not ok and words(why) == "someone is at it", words(why))
  do
    local _ <close> = flight:begin()
  end
  assert(flight:under_way(), "the work ended with the second of two that do it")
end

--- Work that one run leaves under way is waited on in the next, and by no coroutine of a task's own.
local function test_a_flight_begun_in_one_run_is_waited_on_in_the_next()
  local flight = Poll.flight("someone is at it")
  local begun: mut {Defer} = {}
  Poll.run(function() begun[1] = flight:begin() end)
  Poll.run(function()
    coroutine.wrap(function()
      local ok, why = flight:wait_out()
      assert(not ok and words(why) == "someone is at it", words(why))
    end)()
    local waiter = Poll.spawn(function() assert(flight:wait_out()) end)
    assert(Clock.sleep(0))
    -- Closed twice, it ends once.
    Array.at(begun, 1).run()
    Array.at(begun, 1).run()
    do
      local _ <close> = flight:begin()
      assert(flight:under_way())
    end
    assert(waiter:join(Clock.seconds(5)))
  end)
end

--- Every task that waits on a flight goes on as it ends, though the task whose work it was is killed; a cancelled one goes on first.
local function test_a_flight_wakes_those_that_wait_however_it_ends()
  -- The work's 5 ms pass only once every task waits.
  local _time <close> = ClockTesting.hold()
  for _, how in ipairs({ "ends", "killed" }) do
    local flight = Poll.flight("someone is at it")
    local woken, cut = 0, 0
    Poll.run(function()
      local at_work = Poll.spawn(function()
        local _ <close> = flight:begin()
        local _, _ = Clock.sleep(if how == "ends" then Clock.ms(5) else Clock.seconds(60) end)
      end)
      assert(Clock.sleep(0))
      local tasks: mut {Poll.Task} = {}
      for i = 1, 3 do
        tasks[i] = Poll.spawn(function()
          local ok, why = flight:wait_out()
          if ok then
            woken = woken + 1
          elseif why.kind == "cancelled" then
            cut = cut + 1
          end
        end)
      end
      assert(Clock.sleep(0))
      Array.at(tasks, 2):cancel()
      assert(Array.at(tasks, 2):join())
      assert(cut == 1 and woken == 0 and flight:under_way())
      if how == "killed" then at_work:kill() end
      assert(Array.at(tasks, 1):join(Clock.seconds(5)))
      assert(Array.at(tasks, 3):join(Clock.seconds(5)))
    end)
    assert(woken == 2 and not flight:under_way(), how)
  end
end

--- A [`Poll.Waiters`] outlives the run its waits are made in, wakes every wait, and fails as it says it does.
local function test_waiters_belong_to_no_run()
  local waiters = Poll.waiters("no task to wait in")
  local ok, why = waiters:wait(Clock.ms(1))
  assert(not ok and words(why) == "no task to wait in", words(why))
  waiters:wake()
  for _ = 1, 2 do
    local woken = 0
    Poll.run(function()
      local tasks: mut {Poll.Task} = {}
      for i = 1, 3 do
        tasks[i] = Poll.spawn(function()
          if waiters:wait(Clock.seconds(5)) then woken = woken + 1 end
        end)
      end
      assert(Clock.sleep(0))
      waiters:wake()
      for _, task in ipairs(tasks) do
        assert(task:join())
      end
      local none, late = waiters:wait(0)
      assert(not none and words(late) == Poll.TIMEOUT)
      none, late = waiters:wait(Clock.ms(1))
      assert(not none and words(late) == Poll.TIMEOUT)
    end)
    assert(woken == 3, tostring(woken))
  end
end

--- Tasks whose waits follow one another with limits of every length, some ended before their time by a notice: each
--- that runs out does so at the very time it was given, and those due together in the order they began. A task's place
--- among the run's timers outlives its wait, so a later wait of a shorter, a longer or no limit must not end by it.
local function test_waits_one_after_another_each_end_at_their_own_time()
  local time <close> = ClockTesting.hold()
  local TASKS <const>, WAITS <const> = 40, 30
  local state = 7
  local function random(most: integer): integer
    state = (state * 1103515245 + 12345) % 2147483648
    return (state // 65536) % most
  end
  local began, ended, noticed = 0, 0, 0
  local last_due, last_began = 0, 0
  Poll.run(function()
    local gate = Poll.notifier()
    local running = TASKS
    for _ = 1, TASKS do
      local _ = Poll.spawn(function()
        for _ = 1, WAITS do
          -- Few lengths, so that many are due together.
          local span = Clock.ms(random(6) * 10)
          local due = Clock.monotonic_ns() + span
          began = began + 1
          local mine = began
          local ok, why = gate:wait(if random(8) > 0 then span else nil end)
          if ok == true then
            noticed = noticed + 1
          else
            assert(assert(why).kind == "timeout")
            ended = ended + 1
            assert(Clock.monotonic_ns() == due, "a wait ended " .. tostring(Clock.monotonic_ns() - due) .. " ns late")
            assert(due > last_due or (due == last_due and mine > last_began), "waits due together ended out of order")
            last_due, last_began = due, mine
          end
        end
        running = running - 1
      end)
    end
    while running > 0 do
      assert(Clock.sleep(Clock.ms(7)))
      gate:notify_one()
      gate:notify_one()
    end
  end)
  assert(ended > 0 and noticed > 0 and ended + noticed == TASKS * WAITS)
  assert(time:passed() > 0)
end

--- The same on the host's clock, by which the run may look again before a wait is up: the wait goes on.
local function test_a_wait_longer_than_the_one_before_it_lasts_its_whole_time()
  Poll.run(function()
    local gate = Poll.notifier()
    local ended = false
    local task = Poll.spawn(function()
      assert(gate:wait(Clock.ms(10)))
      local began = Clock.monotonic_ns()
      local ok, why = gate:wait(Clock.ms(40))
      assert(ok == nil and assert(why).kind == "timeout")
      assert(Clock.monotonic_ns() - began >= Clock.ms(40))
      ended = true
    end)
    assert(Clock.sleep(0))
    gate:notify_one()
    assert(task:join())
    assert(ended)
  end)
end

--- A run whose tasks wait on nothing that can come is known at once, though a wait that was over early had a limit
--- still to come.
local function test_a_limit_of_a_wait_that_is_over_hides_no_deadlock()
  local began = Clock.monotonic_ns()
  local ok, raised = pcall(Poll.run, function()
    local gate = Poll.notifier()
    local _ = Poll.spawn(function()
      assert(gate:wait(Clock.seconds(60)))
      local _, _ = gate:wait()
    end)
    assert(Clock.sleep(0))
    gate:notify_one()
  end)
  assert(not ok and tostring(raised):find("every task waits on another", 1, true) ~= nil, tostring(raised))
  assert(Clock.monotonic_ns() - began < Clock.seconds(30))
end

--- What the run's polls are asked in `f`: the milliseconds of each, and how many polled with poll(2). With `held`, the
--- clock stands still but for a poll's limit, which passes at once. `seen` is called with each poll's as it is made.
local function polls_of(f: function(), held?: boolean, seen?: function(integer)): {integer}, integer
  local waited: mut {integer} = {}
  local fallen, passed = 0, 0
  local clock <const>, epoll_wait <const>, poll <const> = sys.clock_gettime, sys.epoll_wait, sys.poll
  local began = Clock.monotonic_ns()
  local function limit(ms: integer): integer
    if seen ~= nil then seen(ms) end
    if held ~= true or ms < 0 then return ms end
    passed = passed + Clock.ms(ms)
    return 0
  end
  local _restored <close> = Defer.new(testing.release_waits)
  testing.hold_waits(if held == true then function(_: integer): (integer) | (nil, string, integer)
    return began + passed
  end else clock end, sys.nanosleep, function(fds: {integer}, events: {integer}, ms: integer): ({integer}) | (nil, string, integer)
    fallen = fallen + 1
    waited[#waited + 1] = ms
    return poll(fds, events, limit(ms))
  end, function(epoll: integer, ms: integer): ({integer}) | (nil, string, integer)
    waited[#waited + 1] = ms
    return epoll_wait(epoll, limit(ms))
  end)
  f()
  return waited, fallen
end

--- A descriptor that is always writable and never readable until written to: a named pipe open both ways.
local function both_ways(tmp: string): integer
  local path = tmp .. "/both"
  assert(sys.mkfifo(path, 384))
  return (assert(sys.open(path, sys.O_RDWR | sys.O_NONBLOCK)))
end

--- Waits on one descriptor end one by one, and the descriptor is polled for what those left ask: no more, or the run
--- would spin on what none waits for, and no less, or one would never end.
local function test_a_descriptor_is_polled_for_what_its_waits_left_ask(tmp: string)
  local fd = both_ways(tmp)
  for others = 0, 2 do
    local ended = 0
    local waited, _ = polls_of(function()
      Poll.run(function()
        local tasks: mut {Poll.Task} = {}
        for i = 1, 1 + others do
          tasks[i] = Poll.spawn(function()
            assert(Poll.readable(fd, Clock.seconds(20)))
            ended = ended + 1
          end)
        end
        assert(Clock.sleep(0))
        assert(Poll.wait(fd, sys.POLLIN | sys.POLLOUT, Clock.seconds(20)))
        assert(Clock.sleep(Clock.ms(20)))
        assert(ended == 0, "nothing came to read")
        assert(sys.write(fd, "x"))
        for _, task in ipairs(tasks) do
          assert(task:join(Clock.seconds(20)))
        end
      end)
    end)
    assert(ended == 1 + others)
    assert(#waited < 20, tostring(#waited) .. " polls")
    assert(sys.read(fd, 1))
  end
  assert(sys.close(fd))
end

--- A mask two waits ask for is still polled for once one of them leaves, beside a third that asks for another.
local function test_a_mask_shared_by_two_waits_outlives_one_of_them()
  local pair = assert(process.stream_pair())
  local fd, peer = Array.at(pair, 1), Array.at(pair, 2)
  -- Full, so the third wait's POLLOUT never comes: its peer reads nothing. POLLPRI on a pipe would not do: macOS
  -- reports it with POLLIN.
  assert(sys.set_nonblocking(fd, true))
  while sys.write(fd, ("x"):rep(4096)) do end
  Poll.run(function()
    local tasks: mut {Poll.Task} = {}
    local answers: mut {integer:string} = {}
    for i, asked in ipairs({ sys.POLLIN, sys.POLLIN, sys.POLLOUT }) do
      tasks[i] = Poll.spawn(function()
        local ok, why = Poll.wait(fd, asked, Clock.seconds(20))
        answers[i] = if ok == true then "ready" else words(why) end
      end)
    end
    assert(Clock.sleep(0))
    assert(tasks[1]):cancel()
    assert(assert(tasks[1]):join())
    assert(sys.write(peer, "x"))
    assert(assert(tasks[2]):join())
    assert(answers[2] == "ready", tostring(answers[2]))
    assert(answers[3] == nil, "nothing it asked for came")
    assert(tasks[3]):cancel()
  end)
  assert(sys.close(fd))
  assert(sys.close(peer))
end

--- A task's waits on one descriptor share a record: nothing of one is left to the next.
local function test_a_wait_on_a_descriptor_keeps_nothing_of_the_one_before()
  local first, second = assert(sys.pipe()), assert(sys.pipe())
  local writes: {{integer}} = { { first.writer, 1 }, { second.writer, 700 } }
  Poll.run(function()
    for _, each in ipairs(writes) do
      local _ = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(assert(each[2]))))
        assert(sys.write(assert(each[1]), "x"))
      end)
    end
    assert(Poll.readable(first.reader, Clock.ms(500)))
    local ok, why = Poll.readable(second.reader)
    assert(ok, "a wait with no limit ended by the limit of the last: " .. words(why))
    -- Ready no more, the first keeps a wait waiting though the last wait was hit.
    assert(sys.read(first.reader, 1))
    local again, run_out = Poll.readable(first.reader, Clock.ms(5))
    assert(not again and words(run_out) == Poll.TIMEOUT)
  end)
  for _, ends in ipairs({ first, second }) do
    assert(sys.close(ends.reader))
    assert(sys.close(ends.writer))
  end
end

--- A regular file, which no epoll set takes, is polled with poll(2); once nothing waits on it the run goes back to the
--- set.
local function test_a_file_no_set_takes_is_polled_with_poll_only_while_it_is_waited_on(tmp: string)
  local probe, _, _ = sys.epoll_create()
  if probe == nil then Test.skip("no epoll here") end
  assert(sys.close(probe!))
  local file = assert(sys.open(tmp .. "/file", sys.O_RDWR | sys.O_CREAT, 384))
  local ends = assert(sys.pipe())
  Poll.run(function()
    assert(sys.write(ends.writer, "x"))
    assert(owned(ends.reader, sys.POLLIN, Clock.seconds(5)))
    local _, with_file = polls_of(function() assert(Poll.readable(file, Clock.seconds(5))) end)
    assert(with_file > 0, "the file was polled with poll(2)")
    local in_set, after = polls_of(function()
      -- Its byte is there still: polled as though waited on, it would be an event none asked for.
      assert(Clock.sleep(Clock.ms(5)))
      assert(owned(ends.reader, sys.POLLIN, Clock.seconds(5)))
    end)
    assert(#in_set > 0 and after == 0, "the run stays on poll(2)")
  end)
  for _, fd in ipairs({ file, ends.reader, ends.writer }) do
    assert(sys.close(fd))
  end
end

--- A held clock goes to the times of waits still waiting alone, and [`Waits.next_at`] tells of those.
local function test_the_limit_of_a_wait_that_is_over_is_no_time_of_the_run()
  local next_at = assert(Waits.next_at)
  local ends = assert(sys.pipe())
  -- Asking brings the run's times up to date, so the clock goes on once with the ask and once without.
  for _, asks in ipairs({ true, false }) do
    local waited, _ = polls_of(function()
      Poll.run(function()
        local gate = Poll.notifier()
        local _ = Poll.spawn(function()
          assert(gate:wait(Clock.seconds(10)))
          if asks then assert(next_at() == nil, "no wait has a limit") end
          assert(Clock.sleep(Clock.seconds(60)))
          assert(sys.write(ends.writer, "x"))
        end)
        -- So that the run polls: with no descriptor to wait on it must look at the times exactly in any case.
        local _ = Poll.spawn(function()
          assert(Poll.readable(ends.reader))
          assert(sys.read(ends.reader, 1))
        end)
        assert(Clock.sleep(0))
        gate:notify_one()
      end)
    end, true)
    for _, ms in ipairs(waited) do
      assert(ms <= 0 or ms == 60000, "the clock went " .. tostring(ms) .. " ms on")
    end
    assert(#waited > 0)
  end
  assert(sys.close(ends.reader))
  assert(sys.close(ends.writer))
end

--- Makes the collector run at every step, so a finalizer runs as soon as one can, until the value it gives is closed.
local function collecting(): Defer
  local pause = collectgarbage("param", "pause", 0)
  local stepmul = collectgarbage("param", "stepmul", 0)
  local stepsize = collectgarbage("param", "stepsize", 1)
  local mode = collectgarbage("incremental")
  -- The pause of the cycle before, which may last past the test, ends with it.
  collectgarbage()
  return Defer.new(function()
    collectgarbage("param", "pause", pause)
    collectgarbage("param", "stepmul", stepmul)
    collectgarbage("param", "stepsize", stepsize)
    if mode == "generational" then collectgarbage("generational") end
  end)
end

--- Calls `step` as it is collected, and leaves another of itself until `step` returns true.
local class Stepped
  step: function(): boolean

  function __gc(self)
    if not self.step() then
      local _: Stepped = { step = self.step }
    end
  end
end

--- Leaves garbage that calls `step` ([`Stepped`]), held by no local of the caller's.
local function stepped(step: function(): boolean)
  local _: Stepped = { step = step }
end

--- What a finalizer does to a wait being entered, or to a run about to poll, counts as what a task does. A collector
--- made to run at every step calls a finalizer again and again; the `nth` call made since the task began to wait acts.
local function test_a_finalizer_acts_on_a_wait_wherever_it_runs(tmp: string)
  local _restored <close> = collecting()
  local first, second = assert(sys.pipe()), assert(sys.pipe())
  -- One no epoll set takes, so a run that waits on it polls with poll(2); it is always ready.
  local file = assert(sys.open(tmp .. "/file", sys.O_RDWR | sys.O_CREAT, 384))
  for _, cancels in ipairs({ true, false }) do
    for _, on in ipairs({ { first.reader, second.reader }, { first.reader }, { file } }) do
      local acted, slept = 0, 0
      local fd = assert(on[1])
      for nth = 1, 25 do
        local waiting, done, calls = false, false, 0
        local function main()
          local task: Poll.Task? = nil
          local mine = Poll.spawn(function()
            stepped(function(): boolean
              if waiting and not done then
                calls = calls + 1
                if calls == nth then
                  done = true
                  acted = acted + 1
                  if cancels then
                    assert(task):cancel()
                  else
                    Poll.answer(fd, sys.POLLIN)
                  end
                end
              end
              return done
            end)
            waiting = true
            local why: Failure?
            if #on == 2 then
              local _, failed = Poll.wait_any(on, { sys.POLLIN, sys.POLLIN }, Clock.seconds(2))
              why = failed
            else
              local _, failed = Poll.readable(fd, Clock.seconds(2))
              why = failed
            end
            waiting = false
            if done and cancels and fd ~= file then
              assert(words(why) == Poll.CANCELLED, tostring(nth) .. ": " .. words(why))
            end
          end)
          task = mine
          -- A cancel that came ends the wait. One that did not come, or an answer before the wait was entered, leaves it.
          if not mine:join(Clock.ms(5)) and not (cancels and done) then mine:cancel() end
          assert(mine:join())
          done = true
          -- Nothing of the wait is left: a run that waited on a descriptor still would wait on, not find that none can
          -- wake it.
          local _, _ = Poll.notifier():wait()
        end
        local ran, raised = pcall(polls_of, function() Poll.run(main) end, false, function(ms: integer)
          if cancels and done and waiting and ms ~= 0 then slept = slept + 1 end
        end)
        assert(not ran and tostring(raised):find("every task waits on another", 1, true) ~= nil, tostring(raised))
      end
      assert(acted > 0)
      assert(slept == 0, tostring(slept) .. " polls for a time with a task to run")
    end
  end
  assert(sys.close(file))
  for _, ends in ipairs({ first, second }) do
    assert(sys.close(ends.reader))
    assert(sys.close(ends.writer))
  end
end

--- A finalizer closes a connection nothing waits on, kept in the set, as an event of it takes it out: the two
--- descriptors waited on next are each watched, and for what each asks.
local function test_a_finalizer_closes_a_kept_descriptor_as_its_event_comes()
  local _restored <close> = collecting()
  local kept, first, second = assert(sys.pipe()), assert(sys.pipe()), assert(sys.pipe())
  for nth = 1, 25 do
    Poll.run(function()
      assert(sys.write(kept.writer, "x"))
      assert(owned(kept.reader, sys.POLLIN, Clock.seconds(5)))
      local calls = 0
      stepped(function(): boolean
        calls = calls + 1
        if calls < nth then return false end
        Poll.closing(kept.reader)
        return true
      end)
      -- The byte is there still, so this polls and is told of it.
      assert(Clock.sleep(10000))
      while calls < nth do
        local _ = {}
        assert(Clock.sleep(0))
      end
      assert(sys.read(kept.reader, 1))
      local both: mut {Poll.Task} = {}
      local wrote = 0
      for i, ends in ipairs({ first, second }) do
        both[i] = Poll.spawn(function()
          assert(owned(ends.reader, sys.POLLIN, Clock.seconds(5)))
          assert(wrote >= i, "a wait ended for another descriptor's byte")
        end)
      end
      assert(Clock.sleep(0))
      for i, ends in ipairs({ first, second }) do
        wrote = i
        assert(sys.write(ends.writer, "x"))
        assert(assert(both[i]):join())
        assert(sys.read(ends.reader, 1))
      end
    end)
  end
  for _, ends in ipairs({ kept, first, second }) do
    assert(sys.close(ends.reader))
    assert(sys.close(ends.writer))
  end
end

--- Two tasks pass a byte back and forth, each waiting for it with a deadline: the cost of a wait on one descriptor.
local function bench_a_byte_passed_between_two_tasks(b: Bench.B)
  local there, back = assert(sys.pipe()), assert(sys.pipe())
  Poll.run(function()
    local n = b.n
    local other = Poll.spawn(function()
      for _ = 1, n do
        assert(owned(there.reader, sys.POLLIN, Clock.seconds(30)))
        assert(sys.read(there.reader, 1))
        assert(sys.write(back.writer, "x"))
      end
    end)
    for _ = 1, n do
      assert(sys.write(there.writer, "x"))
      assert(owned(back.reader, sys.POLLIN, Clock.seconds(30)))
      assert(sys.read(back.reader, 1))
    end
    assert(other:join())
  end)
  for _, fd in ipairs({ there.reader, there.writer, back.reader, back.writer }) do
    local _, _ = sys.close(fd)
  end
end

--- 1,000 tasks that wait on one notifier are killed, first to last.
local function bench_kill_1000_waits_on_one_notifier(b: Bench.B)
  for _ = 1, b.n do
    Poll.run(function()
      local notifier = Poll.notifier()
      local tasks: mut {Poll.Task} = {}
      for i = 1, 1000 do
        tasks[i] = Poll.spawn(function() local _, _ = notifier:wait() end)
      end
      assert(Clock.sleep(0))
      for _, task in ipairs(tasks) do
        task:kill()
      end
    end)
  end
end

--- 2,000 tasks each wait on one notifier with its own timeout, which the run keeps in its timer heap, and are
--- woken by a notify: the heap takes every push, then drops the waits woken.
local function bench_timer_heap_2000_waits(b: Bench.B)
  local TASKS <const> = 2000
  for _ = 1, b.n do
    Poll.run(function()
      local n = Poll.notifier()
      local tasks: mut {Poll.Task} = {}
      for i = 1, TASKS do
        tasks[i] = Poll.spawn(function()
          local _, _ = n:wait(Clock.seconds(10) + (i * 7919) % TASKS)
        end)
      end
      local _, _ = Poll.notifier():wait(Clock.ms(1))
      n:notify_all()
      for _, task in ipairs(tasks) do
        assert(task:join())
      end
    end)
  end
end

local function bench_spawn_and_join(b: Bench.B)
  Poll.run(function()
    for _ = 1, b.n do
      Poll.spawn(function() end):join()!
    end
  end)
end
