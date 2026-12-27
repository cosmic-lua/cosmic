local Array = require("cosmic.array")
local Failure = require("cosmic.failure")
--- Bounded output transfer preserves Reader errors and caller supervision.
local Child = require("cosmic.child")
local Signal = require("cosmic.signal")
local _Fs = require("cosmic.fs")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")

--- Each child only runs a chunk through this program's core.
Test.policy{ profiles = { "cosmic" } }

local function start(script: string, options?: Child.Options): Child.Handle
  local started = Test.cosmic({ "-e", script }, options or { timeout_ns = Child.FOREVER, stdout = "stream" })
  return (assert(Child.start(started.argv, started.options)))
end

local function options(out: Stream.Writer, limit?: integer, ns?: integer): Child.DrainOptions
  return { stdout = out, max_bytes = limit or 65536, timeout_ns = ns or Clock.seconds(5) }
end

--- A Collector double: each write goes to `on_write` when one is set,
--- which may pass it on to `inner` itself, and to `inner` otherwise.
local class Sink is Stream.Collector
  inner: Stream.Collector
  mut on_write?: function(Sink, string): (true) | (nil, Failure)

  function write(self, bytes: string): (true) | (nil, Failure)
    local hook = self.on_write
    if hook ~= nil then return hook(self, bytes) end
    return self.inner:write(bytes)
  end

  function close(self): (true) | (nil, Failure) return self.inner:close() end

  function abort(self): (true) | (nil, Failure) return self.inner:abort() end

  function result(self): string return self.inner:result() end
end

--- A [`Sink`] over a fresh collector, each write going to `on_write`
--- when one is given.
local function sink_of(on_write?: function(Sink, string): (true) | (nil, Failure)): Sink
  local sink: Sink = { inner = Stream.collect(), on_write = on_write }
  return sink
end

local function finish(h: Child.Handle, opts: Child.DrainOptions): integer
  local bytes = 0
  while true do
    local got = h:drain(opts)
    bytes = bytes + got.bytes
    if got.kind == "eof" then break end
    assert(got.kind == "limit", got.kind .. ": " .. got.reason)
  end
  return bytes
end

local function test_prefix_reader_and_repeated_drain_do_not_replay()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdefghij"))')
  assert(Test.chunk(assert(h.stdout_stream), 3) == "abc")
  local out = Stream.collect()
  assert(finish(h, options(out, 2)) == 7)
  assert(out:result() == "defghij")
  assert(h:drain(options(out)).kind == "eof")
  assert(assert(h:wait()).ok)
end

--- Both a task that waits for the child and one that reads what it writes are woken by a write of more than is read ahead.
local function test_a_reader_beside_a_wait_loses_nothing()
  local h <close> = start([[
for _ = 1, 50 do
  assert(require("cosmic.fs").stdout:write(string.rep("x", 8000)))
  assert(require("cosmic.clock").sleep(1000000))
end]],
    { timeout_ns = Clock.seconds(20), stdout = "stream", capture_limit = 4096 })
  local got = 0
  Poll.run(function()
    Poll.spawn(function() assert(assert(h:wait()).ok) end)
    local out = assert(h.stdout_stream)
    while true do
      local bytes, why = out:read()
      if bytes == nil then error(why) end
      if bytes == false then break end
      got = got + #bytes
    end
  end)
  assert(got == 400000, tostring(got))
end

local function test_both_streams_are_fair_under_small_repeated_budgets()
  local h <close> = start([[
local Fs = require("cosmic.fs")
for _ = 1, 256 do assert(Fs.stdout:write("abcd")) assert(Fs.stderr:write("WXYZ")) end]],
    { timeout_ns = Child.FOREVER, stdout = "stream", stderr = "stream", capture_limit = 17 })
  local out, err = Stream.collect(), Stream.collect()
  local opts = { ...options(out, 3), stderr = err }
  assert(finish(h, opts) == 2048)
  assert(out:result() == string.rep("abcd", 256))
  assert(err:result() == string.rep("WXYZ", 256))
  assert(assert(h:wait()).ok)
end

local function test_wait_then_drain_prefers_known_eof_to_exact_limit()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcd"))')
  assert(assert(h:wait()).ok)
  local out = Stream.collect()
  local got = h:drain(options(out, 4))
  assert(got ~= nil and got.kind == "eof" and got.bytes == 4 and got.reason == "") -- checked: compare_disjoint
  assert(out:result() == "abcd")
end

local function test_zero_timeout_copies_one_round_without_waiting()
  local h <close> = start('assert(require("cosmic.fs").stdout:write(string.rep("x", 131072)))',
    { timeout_ns = Child.FOREVER, stdout = "stream", capture_limit = 262144 })
  assert(assert(h:wait()).ok)
  local out = Stream.collect()
  local got = h:drain(options(out, 262144, 0))
  assert(got ~= nil and got.kind == "timeout" and got.bytes > 0 and got.bytes <= 65536) -- checked: compare_disjoint
  assert(finish(h, options(out)) + got.bytes == 131072)
  assert(out:result() == string.rep("x", 131072))
end

local function test_deadline_keeps_the_child_running()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  local got = h:drain(options(Stream.collect(), nil, Clock.ms(10)))
  assert(got ~= nil and got.kind == "timeout" and got.bytes == 0) -- checked: compare_disjoint
  assert(not assert(h:try_wait()).finished)
  assert(assert(h.stdin_stream):close())
  assert(h:drain(options(Stream.collect())).kind == "eof")
  local result = assert(h:wait())
  assert(result.ok and not result.timed_out)
end

local function test_fresh_guard_event_is_not_consumed_and_old_reader_stays_failed()
  local h <close> = start([[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Signal = require("cosmic.signal")
local guard = assert(Signal.guard())
assert(Fs.stdout:write("ready"))
while guard:cancelled() == 0 do local _, _ = Clock.sleep(Clock.ms(1)) end
assert(Fs.stdout:write("last"))
local released, _ = guard:release()
assert(released ~= 0)]])
  assert(Test.chunk(assert(h.stdout_stream)) == "ready")
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  local reader = assert(h.stdout_stream)
  local data, old = reader:read()
  assert(data == nil)
  local out = Stream.collect()
  local got = h:drain(options(out))
  assert(got ~= nil and got.kind == "interrupted" and got.bytes == 0) -- checked: compare_disjoint
  assert(guard:take() == sys.SIGTERM)
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  got = h:drain(options(out))
  assert(got ~= nil and got.kind == "interrupted" and got.bytes == 0) -- checked: compare_disjoint
  assert(guard:take() == sys.SIGTERM)
  assert(h:stop(sys.SIGTERM))
  assert(finish(h, options(out)) == 4 and out:result() == "last")
  local again, why = reader:read()
  assert(again == nil and tostring(why) == tostring(old))
  do
    local released, _ = guard:release()
    assert(released == sys.SIGTERM)
  end
  assert(assert(h:wait()).ok)
end

--- A child that reads nothing of its stdin, a stream.
local function idle(): Child.Handle
  return start('assert(require("cosmic.clock").sleep(require("cosmic.clock").seconds(20)))',
    { timeout_ns = Clock.seconds(20), stdin = "stream" })
end

--- A write to the child's stdin that a signal ended with a part of it written ends the stream; one of which nothing went does
--- not, so the next is tried.
local function test_a_write_a_signal_ended_part_way_ends_the_stdin_stream()
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGTERM))
  do
    local h <close> = idle()
    local stdin = assert(h.stdin_stream)
    local ok, why = stdin:write(("x"):rep(1 << 20))
    assert(not ok and why.kind == "cancelled", tostring(why))
    local again, same = stdin:write("y")
    assert(not again and same == why, tostring(same))
  end
  local h <close> = idle()
  local stdin = assert(h.stdin_stream)
  -- so small a write goes whole or not at all
  local piece = ("x"):rep(512)
  local full: Failure? = nil
  while full == nil do
    local ok, why = stdin:write(piece)
    if not ok then full = why end
  end
  local again, other = stdin:write(piece)
  assert(not again and other.kind == "cancelled" and other ~= full, tostring(other))
  local released, _ = guard:release()
  assert(released == sys.SIGTERM)
end

--- A write of one task holds the stream: another's raises while it goes, and once its task is killed with a part of
--- it written every later write fails.
local function test_a_write_whose_task_is_killed_part_way_ends_the_stdin_stream()
  local h <close> = idle()
  local stdin = assert(h.stdin_stream)
  Poll.run(function()
    local task = Poll.spawn(function() local _, _ = stdin:write(("x"):rep(1 << 20)) end)
    assert(Clock.sleep(0))
    Test.raises(function() local _, _ = stdin:write("y") end, "already being written")
    task:kill()
    local ok, why = stdin:write("y")
    assert(not ok and why.message:find("part way", 1, true) ~= nil, tostring(why))
    local again, same = stdin:write("z")
    assert(not again and same == why, tostring(same))
  end)
end

--- A write killed before any of it went leaves the stream whole.
local function test_a_write_killed_with_nothing_written_leaves_the_stdin_stream()
  local h <close> = start('assert(require("cosmic.clock").sleep(require("cosmic.clock").ms(300))) ' ..
      'local Fs, all = require("cosmic.fs"), "" ' ..
      'while true do local got = Fs.stdin:read(65536)! if got == false then break end all = all .. got end ' ..
      'assert(all:find("^x+y$"))',
    { timeout_ns = Clock.seconds(20), stdin = "stream" })
  local stdin = assert(h.stdin_stream)
  -- So small a write goes whole or not at all.
  local piece = ("x"):rep(512)
  Poll.run(function()
    local wrote = 0
    local task = Poll.spawn(function()
      while stdin:write(piece) do
        wrote = wrote + 1
      end
    end)
    assert(Clock.sleep(0))
    assert(wrote > 0)
    task:kill()
    assert(stdin:write("y"))
    assert(stdin:close())
  end)
  local ended = assert(h:wait())
  assert(ended.ok, tostring(ended.signal))
end

local function test_invalid_bounds_and_sink_mapping_consume_nothing()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("safe"))')
  local out = Stream.collect()
  for _, bad in ipairs({
      { stdout = out, max_bytes = 0, timeout_ns = 0 },
      { stdout = out, max_bytes = 4, timeout_ns = -1 },
      { stderr = out, max_bytes = 4, timeout_ns = 0 },
      { stdout = out, stderr = out, max_bytes = 4, timeout_ns = 0 },
  }) do
    Test.raises(function() h:drain(bad) end)
  end
  assert(finish(h, options(out)) == 4 and out:result() == "safe")
end

local function test_explicit_reader_and_handle_close_refuse_drain()
  for _, reader_close in ipairs({ true, false }) do
    local h <close> = start('return 0')
    if reader_close then assert(assert(h.stdout_stream):close()) else assert(h:close()) end
    local got = h:drain(options(Stream.collect()))
    assert(got ~= nil and got.kind == "failed" and got.reason:find("closed", 1, true) ~= nil) -- checked: compare_disjoint
  end
end

local function test_sink_failure_is_not_replayed_and_borrowed_sink_stays_open()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdef"))')
  local writes: integer = 0
  local sink = sink_of(function(self: Sink, bytes: string): (true) | (nil, Failure)
    writes = writes + 1
    assert(self.inner:write(bytes:sub(1, 1)))
    return nil, Failure.new("sink: full")
  end)
  local got = h:drain(options(sink))
  assert(got ~= nil and got.kind == "failed" and got.reason == "sink: full" and got.bytes == 6) -- checked: compare_disjoint
  assert(h:drain(options(sink)).reason == "sink: full" and writes == 1)
  sink.on_write = nil
  assert(sink:write("still open"))
  assert(sink:result() == "astill open")
end

local function test_a_parked_reader_refuses_drain_until_its_task_is_killed()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  Poll.run(function()
    local reader = Poll.spawn(function() local _, _ = assert(h.stdout_stream):read() end)
    assert(Clock.sleep(0))
    Test.raises(function() h:drain(options(Stream.collect(), nil, 0)) end, "already being consumed")
    reader:kill()
    assert(h:drain(options(Stream.collect(), nil, 0)).kind == "timeout")
  end)
end

local function test_cooperative_cancel_releases_drain_ownership()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  Poll.run(function()
    local got: Child.DrainResult? = nil
    local task = Poll.spawn(function() got = h:drain(options(Stream.collect())) end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(task:join())
    local got_value = got
    assert(got_value ~= nil and got_value.kind == "failed" and got_value.reason == Poll.CANCELLED)
    assert(h:drain(options(Stream.collect(), nil, 0)).kind == "timeout")
  end)
end

local function test_a_new_signal_wakes_a_parked_drain_without_taking_it()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  local guard = assert(Signal.guard())
  Poll.run(function()
    local got: Child.DrainResult? = nil
    local task = Poll.spawn(function() got = h:drain(options(Stream.collect())) end)
    assert(Clock.sleep(0))
    assert(sys.kill(sys.getpid(), sys.SIGTERM))
    assert(task:join())
    local got_value = got
    assert(got_value ~= nil and got_value.kind == "interrupted" and got_value.bytes == 0)
    assert(guard:take() == sys.SIGTERM)
  end)
  do
    local released, _ = guard:release()
    assert(released == sys.SIGTERM)
  end
end

local function test_closing_the_captured_guard_under_another_ends_the_wait()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  local outer = assert(Signal.guard())
  Poll.run(function()
    local got: Child.DrainResult? = nil
    local task = Poll.spawn(function() got = h:drain(options(Stream.collect())) end)
    assert(Clock.sleep(0))
    local inner = assert(Signal.guard())
    do
      local released, _ = outer:release()
      assert(released == 0)
    end
    assert(task:join())
    local got_value = got
    assert(got_value ~= nil and got_value.kind == "failed" and got_value.reason == "child: the guard is closed")
    do
      local released, _ = inner:release()
      assert(released == 0)
    end
  end)
  assert(h:drain(options(Stream.collect(), nil, 0)).kind == "timeout")
end

local function test_an_explicit_handle_close_wakes_drain_before_cleanup_finishes()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  Poll.run(function()
    local got: Child.DrainResult? = nil
    local task = Poll.spawn(function() got = h:drain(options(Stream.collect())) end)
    assert(Clock.sleep(0))
    assert(h:close())
    assert(task:join())
    local got_value = got
    assert(got_value ~= nil and got_value.kind == "failed" and got_value.reason == "child: the handle is closed")
  end)
end

local function test_a_parked_drain_refuses_another_read_and_drain()
  local h <close> = start('local _ = require("cosmic.fs").stdin:read(1)!',
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  Poll.run(function()
    local task = Poll.spawn(function() h:drain(options(Stream.collect())) end)
    assert(Clock.sleep(0))
    Test.raises(function() local _, _ = assert(h.stdout_stream):read() end)
    Test.raises(function() h:drain(options(Stream.collect(), nil, 0)) end)
    task:kill()
    assert(assert(h.stdin_stream):close())
    local data, _ = assert(h.stdout_stream):read()
    assert(data == false)
  end)
end

local function test_a_raising_sink_closes_inputs_and_releases_ownership()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdef"))')
  local sink = sink_of(function(_self: Sink, _data: string): (true) | (nil, Failure)
    error("writer raised")
  end)
  Test.raises(function() h:drain(options(sink)) end, "writer raised")
  assert(h:drain(options(sink)).kind == "failed")
  sink.on_write = nil
  assert(sink:write("open"))
end

local function test_killing_a_task_in_a_yielding_sink_releases_ownership()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdef"))')
  local writing: boolean = false
  local sink = sink_of(function(_self: Sink, _data: string): (true) | (nil, Failure)
    writing = true
    local paused, why = Clock.sleep(Clock.seconds(10))
    if not paused then return nil, why end
    return true
  end)
  Poll.run(function()
    local task = Poll.spawn(function() h:drain(options(sink)) end)
    while not writing do assert(Clock.sleep(0)) end
    task:kill()
    assert(h:drain(options(Stream.collect())).kind == "failed")
    local data, _ = assert(h.stdout_stream):read()
    assert(data == nil)
  end)
end

local function test_saved_source_failure_follows_prefix_and_wins_at_exact_limit()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdef"))')
  local fd = Array.at(assert(h._streams), 1).fd
  local read = sys.read
  local seen: boolean = false
  sys.read = function(which: integer, count: integer): (string) | (nil, string, integer) -- checked: field_fixed
    if which == fd and seen then
      return nil, "read: cancelled-looking real error", sys.EBADF
    end
    local data, why, errno = read(which, count)
    if data == nil then return nil, why, errno end
    if which == fd and #data ~= 0 then seen = true end
    return data
  end
  local ok, why: boolean, any = pcall(function() assert(assert(h:wait()).ok) end)
  sys.read = read -- checked: field_fixed
  assert(ok, tostring(why))
  local out = Stream.collect()
  local first = h:drain(options(out, 2))
  assert(first.kind == "limit" and first.bytes == 2)
  local second = h:drain(options(out, 4))
  assert(second.kind == "failed" and second.bytes == 4)
  assert(second.reason == "read: cancelled-looking real error" and out:result() == "abcdef")
  local data, failure = assert(h.stdout_stream):read()
  assert(data == nil and tostring(failure) == second.reason)
end

local function test_merged_stderr_uses_only_stdout_sink()
  local h <close> = start([[
local Fs = require("cosmic.fs")
assert(Fs.stdout:write("first")) assert(Fs.stderr:write("second"))]],
    { timeout_ns = Child.FOREVER, stdout = "stream", stderr = "stdout" })
  local out = Stream.collect()
  assert(finish(h, options(out, 2)) == 11 and out:result() == "firstsecond")
end

local function test_eof_does_not_claim_a_still_running_child_finished()
  local h <close> = start([[
local Fs = require("cosmic.fs")
assert(Fs.stdout:close()) local _ = Fs.stdin:read(1)!]],
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  local got = h:drain(options(Stream.collect()))
  assert(got ~= nil and got.kind == "eof") -- checked: compare_disjoint
  assert(not assert(h:try_wait()).finished)
end

--- A child whose own child, the writer, runs `script` with the child's stdout, in no group of a handle's own, and is
--- left running when the child exits. The child writes the writer's pid to `tmp`/writer.pid first.
local function escaped(tmp: string, script: string): Child.Handle
  local chunk = [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local program = require("cosmic.test").cosmic({ "-e", SCRIPT }, { timeout_ns = -1, process_group = false })
local writer = assert(Child.start(program.argv, program.options))
assert(Fs.write(PIDS, tostring(writer.pid)))
sys.exit(0)
]]
  chunk = chunk:gsub("SCRIPT", function(): string return string.format("%q", script) end)
  chunk = chunk:gsub("PIDS", function(): string return string.format("%q", tmp .. "/writer.pid") end)
  return start(chunk, { timeout_ns = Child.FOREVER, stdout = "stream", process_group = false })
end

--- Ends the writer [`escaped`] started in `tmp`, once its child has exited, and waits until it is gone. No group a
--- handle owns holds it, and this process adopts it only if it started a group first, so neither its group's end
--- nor [`Child.end_strays`] reaches it.
local function end_writer(tmp: string)
  local pid = assert(math.tointeger(tonumber(assert(_Fs.read(tmp .. "/writer.pid")))))
  local _, _ = sys.kill(pid, sys.SIGKILL)
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  while true do
    local alive, _, errno = sys.kill(pid, 0)
    if not alive and errno == sys.ESRCH then return end
    assert(alive, "the writer " .. tostring(pid) .. " cannot be signaled: errno " .. tostring(errno))
    assert(Clock.monotonic_ns() < deadline, "the writer " .. tostring(pid) .. " did not end")
    assert(Clock.sleep(Clock.ms(1)))
  end
end

local function test_escaped_writer_is_drained_after_the_leader_exits(tmp: string)
  local h <close> = escaped(tmp, [[
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local _, _ = Clock.sleep(Clock.ms(50)) assert(Fs.stdout:write("late"))]])
  local out = Stream.collect()
  assert(finish(h, options(out)) == 4 and out:result() == "late")
  assert(assert(h:wait()).ok)
  end_writer(tmp)
end

local function test_silent_escaped_writer_obeys_deadline_without_ending_child(tmp: string)
  local h <close> = escaped(tmp, 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").seconds(10))')
  local got = h:drain(options(Stream.collect(), nil, Clock.ms(20)))
  assert(got ~= nil and got.kind == "timeout" and got.bytes == 0) -- checked: compare_disjoint
  assert(assert(h:wait()).ok)
  end_writer(tmp)
end

local function test_a_single_write_never_exceeds_the_chunk_bound()
  local h <close> = start('assert(require("cosmic.fs").stdout:write(string.rep("x", 262144)))')
  local biggest: integer = 0
  local sink = sink_of(function(self: Sink, bytes: string): (true) | (nil, Failure)
    biggest = math.max(biggest, #bytes)
    return self.inner:write(bytes)
  end)
  assert(finish(h, options(sink, 200000)) == 262144)
  assert(biggest <= 65536 and sink:result() == string.rep("x", 262144))
end

local function test_shielded_drain_continues_after_task_cancel()
  local h <close> = start([[
local Fs = require("cosmic.fs")

local _ = Fs.stdin:read(1)! assert(Fs.stdout:write("finished"))]],
    { timeout_ns = Child.FOREVER, stdin = "stream", stdout = "stream" })
  Poll.run(function()
    local got: Child.DrainResult? = nil
    local sink = Stream.collect()
    local task = Poll.spawn(function()
      Poll.shielded(function() got = h:drain(options(sink)) end)
    end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(assert(h.stdin_stream):close())
    assert(task:join())
    local got_value = got
    assert(got_value ~= nil and got_value.kind == "eof" and sink:result() == "finished")
  end)
end

local function test_tiny_budgets_alternate_when_both_queues_are_ready()
  local h <close> = start([[local Fs = require("cosmic.fs")
assert(Fs.stdout:write("abcd")) assert(Fs.stderr:write("WXYZ"))]],
    { timeout_ns = Child.FOREVER, stdout = "stream", stderr = "stream" })
  assert(assert(h:wait()).ok)
  local out, err = Stream.collect(), Stream.collect()
  local opts = { ...options(out, 1), stderr = err }
  for i = 1, 4 do
    local first = h:drain(opts)
    assert(first.bytes == 1 and #out:result() == i and #err:result() == i - 1)
    local second = h:drain(opts)
    assert(second.bytes == 1 and #out:result() == i and #err:result() == i)
  end
  assert(out:result() == "abcd" and err:result() == "WXYZ")
end

local function test_missing_stdout_sink_cannot_fall_back_to_stderr_sink()
  local h <close> = start([[local Fs = require("cosmic.fs")
assert(Fs.stdout:write("output")) assert(Fs.stderr:write("error"))]],
    { timeout_ns = Child.FOREVER, stdout = "stream", stderr = "stream" })
  assert(assert(h:wait()).ok)
  local out, err = Stream.collect(), Stream.collect()
  local incomplete: Child.DrainOptions = { stderr = err, max_bytes = 100, timeout_ns = 0 }
  Test.raises(function() h:drain(incomplete) end, "sink for each streamed output")
  assert(err:result() == "")
  local complete = { ...options(out), stderr = err }
  assert(finish(h, complete) == 11)
  assert(out:result() == "output" and err:result() == "error")
end

local function test_reader_abandonment_of_escaped_writer_is_not_drain_eof(tmp: string)
  local h <close> = escaped(tmp, 'local _, _ = require("cosmic.clock").sleep(require("cosmic.clock").seconds(10))')
  assert(assert(h:wait()).ok)
  local reader = assert(h.stdout_stream)
  local data, _ = reader:read()
  assert(data == false)
  local got = h:drain(options(Stream.collect()))
  assert(got ~= nil and got.kind == "failed" and got.reason == "child: the reader is closed") -- checked: compare_disjoint
  data, _ = reader:read()
  assert(data == false, "ordinary Reader retains its legacy EOF")
  end_writer(tmp)
end

local function test_sink_cannot_change_the_calls_validated_bounds()
  local h <close> = start('assert(require("cosmic.fs").stdout:write("abcdefghi"))')
  local sink = sink_of()
  local opts = options(sink, 3)
  sink.on_write = function(self: Sink, bytes: string): (true) | (nil, Failure)
    opts.max_bytes, opts.timeout_ns = 0, 0 -- checked: field_fixed*2
    return self.inner:write(bytes)
  end
  local got = h:drain(opts)
  assert(got ~= nil and got.kind == "limit" and got.bytes == 3 and sink:result() == "abc") -- checked: compare_disjoint
  sink.on_write = nil
  assert(finish(h, options(sink)) == 6 and sink:result() == "abcdefghi")
end
