local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fixture = require("ci.fixture")
local Fs = require("cosmic.fs")
local Descriptor = require("ci.descriptor")
local Runner = require("ci.runner")
local Seams = require("ci.seams")
local Sqlite = require("cosmic.sqlite")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")

--- The tests start /bin/sh and the programs it runs.
Test.policy{ profiles = { "system" } }

--- The bound for a child that should finish at once (`exit 0`, a `cat`):
--- only a hang reaches it, so it leaves a slow or loaded runner room. It
--- stays under the 30 s a test of ci gets (ci.yml's "check the
--- pinned CI driver" sets no COSMIC_TEST_TIMEOUT), so a hang in a test's
--- first wait fails here, recorded, rather than by the runner ending the
--- test.
local hang_guard = Clock.seconds(20)

--- A number a stand-in or a callback sets.
local record Count
  mut value: integer
end

local function test_runner_records_without_aliasing_subject(tmp: string)
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  local c: Runner.Context = { database = state .. "/operations.db",
    worker = "worker", run = "run", attempt = "1", candidate = candidate }
  local function execute(phase: string, argv: {string}, timeout?: integer): Runner.Outcome
    return Runner.operation(c, phase, { argv = argv, cwd = candidate,
      timeout_ns = timeout or hang_guard })
  end
  assert(execute("success", { "/bin/sh", "-c", "exit 0" }).code == 0)
  assert(execute("exit", { "/bin/sh", "-c", "exit 23" }).code == 23)
  assert(execute("start", { "/missing/command" }).status == "start-error")
  assert(execute("success", { "/bin/sh", "-c", "exit 0" }).code == 0)
  local timed = execute("timeout", { "/bin/sh", "-c", "sleep 30" }, Clock.ms(20))
  assert(timed.code == 124 and timed.elapsed_ns >= Clock.ms(10) and
      timed.elapsed_ns < Clock.seconds(5), "timeout did not preserve its nanosecond duration")
  assert(Fs.write(candidate .. "/o.db", "candidate state"))
  local database_exists = assert(Fs.status(c.database)).exists
  assert(database_exists and assert(Fs.read(candidate .. "/o.db")) == "candidate state")
  local bad_candidate: Runner.Context = { database = candidate .. "/bad.db",
    worker = c.worker, run = c.run, attempt = c.attempt, candidate = candidate }
  local bad_request: Runner.Request = { argv = { "/bin/sh", "-c", "exit 0" }, cwd = candidate }
  local accepted, _ = pcall(Runner.operation, bad_candidate, "bad", bad_request)
  assert(not accepted,
    "candidate database was accepted")
end

local function test_runner_owns_input_and_retained_output(tmp: string)
  assert(Fs.write(tmp .. "/input", "input bytes"))
  local outcome = Runner.execute({
    argv = { "/bin/sh", "-c", "cat; printf error-bytes >&2" }, cwd = tmp,
    input = tmp .. "/input", output = tmp .. "/out", error = tmp .. "/err",
    timeout_ns = hang_guard,
  })
  assert(outcome.code == 0 and assert(Fs.read(tmp .. "/out")) == "input bytes")
  assert(assert(Fs.read(tmp .. "/err")) == "error-bytes")
  local reopened = assert(Descriptor.open_write(tmp .. "/out"))
  local closed, _ = Fs.close(reopened)
  assert(closed, "retained output descriptor remained open")
  local unopenable: Runner.Request = {
    argv = { "/bin/sh", "-c", "exit 0" }, cwd = tmp, output = tmp .. "/missing/out",
  }
  local opened, _ = pcall(Runner.execute, unopenable)
  assert(not opened, "retained output open failure was hidden")
end

local function test_operation_records_retained_open_failure_as_error(tmp: string)
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  local database = state .. "/operations.db"
  local context: Runner.Context = { database = database, worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  local outcome = Runner.operation(context, "retained-open", {
    argv = { "/bin/sh", "-c", "exit 0" }, cwd = candidate,
    output = tmp .. "/missing/out",
  })
  assert(outcome.status == "error" and outcome.code == 1 and outcome.trouble ~= nil,
    "retained open failure did not return an error outcome")
  local db = assert(Sqlite.open(database))
  local rows = assert(db:rows([[
    SELECT c.status, c.detail
      FROM operation_events s JOIN operation_events c ON c.start_id = s.id
     WHERE s.phase = 'retained-open' AND c.event = 'complete'
  ]]))
  assert(db:close())
  assert(#rows == 1 and assert(rows[1]):text(1) == "error" and assert(rows[1]):text(2) ~= "",
    "retained open failure was left incomplete")
end

local function test_step_records_work_done_in_process(tmp: string)
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  local database = state .. "/operations.db"
  local context: Runner.Context = { database = database, worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  local done = Runner.step(context, "done", function(): boolean, string
    return true, ""
  end)
  assert(done.status == "success" and done.code == 0)
  local refused = Runner.step(context, "refused", function(): boolean, string
    return false, "no such thing"
  end)
  assert(refused.status == "error" and refused.code == 1 and
      refused.trouble == "no such thing")
  local long_error = string.rep("step error; ", 100)
  local raised = Runner.step(context, "raised", function(): boolean, string
    error(long_error, 0)
  end)
  assert(raised.status == "error" and raised.code == 1 and
      raised.trouble == long_error:sub(1, 1000))
  local db = assert(Sqlite.open(database))
  local rows = assert(db:rows([[
    SELECT s.phase, c.status, coalesce(c.detail, ''), c.exit_code IS NULL
      FROM operation_events s JOIN operation_events c ON c.start_id = s.id
     WHERE c.event = 'complete' ORDER BY s.id
  ]]))
  assert(db:close())
  assert(#rows == 3 and assert(rows[1]):text(1) == "done" and assert(rows[1]):text(2) == "success" and
      assert(rows[2]):text(2) == "error" and assert(rows[2]):text(3) == "no such thing" and
      assert(rows[3]):text(1) == "raised" and assert(rows[3]):text(3) == long_error:sub(1, 1000),
    "a step was not recorded with its outcome")
  for _, row in ipairs(rows) do
    assert(row:integer(4) == 1, "a boolean step acquired an exit code")
  end
end

--- What Runner.execute returns while the child's run returns `result`.
local function executed_as(tmp: string, result: Child.Result): Runner.Outcome
  local seams = Seams.calls()
  local original = seams.child_run
  seams.child_run = function(_argv: {string}, _options?: Child.Options): Child.Result?, string
    return result, ""
  end
  local judged: Runner.Outcome? = nil
  local ok, raised = pcall(function()
    judged = Runner.execute({ argv = { "true" }, cwd = tmp, output = tmp .. "/out", timeout_ns = hang_guard })
  end)
  seams.child_run = original
  assert(ok, tostring(raised))
  return assert(judged)
end

--- A command whose settle left remains is an error, though it exited 0;
--- one that timed out stays a timeout. Both carry the remains.
local function test_a_command_that_left_remains_is_an_error(tmp: string)
  local remains = "child: process group 7 still has members after SIGKILL"
  local passed = executed_as(tmp, { ok = true, code = 0, signal = nil, stdout = "", stderr = "", truncated = false,
    timed_out = false, captured = {}, remains = remains })
  assert(passed.status == "error" and passed.code == 1 and passed.trouble == remains, passed.status)
  local late = executed_as(tmp, { ok = false, code = nil, signal = 9, stdout = "", stderr = "", truncated = false,
    timed_out = true, captured = {}, remains = remains })
  assert(late.status == "timeout" and late.code == 124 and late.trouble == remains, late.status)
end

local function test_execute_passes_more_descriptors(tmp: string)
  assert(Fs.write(tmp .. "/eight", "on eight"))
  local fd = assert(Descriptor.open_read(tmp .. "/eight"))
  local outcome = Runner.execute({
    argv = { "/bin/sh", "-c", "cat <&8" }, cwd = tmp,
    output = tmp .. "/out", fds = { [8] = fd }, timeout_ns = hang_guard,
  })
  assert(Fs.close(fd))
  assert(outcome.code == 0 and assert(Fs.read(tmp .. "/out")) == "on eight",
    "the child did not read the descriptor it was given")
end

local function test_phase_keeps_exit_codes_full_errors_and_callback_times(tmp: string)
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  local context: Runner.Context = { database = state .. "/operations.db", worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  local detail = string.rep("full phase failure; ", 100)
  local messages: mut {string} = {}
  local seams = Seams.calls()
  local put = seams.fs_put
  seams.fs_put = function(fd: integer, bytes: string): boolean, string
    if fd ~= Fs.stderr then return put(fd, bytes) end
    messages[#messages + 1] = bytes
    return true, ""
  end
  local entered: Count = { value = 0 }
  local leaving: Count = { value = 0 }
  local returned: Count = { value = 0 }
  local called, failure = pcall(function(): boolean
    assert(Runner.phase(context, "done", function(): integer
      entered.value = Clock.monotonic_ns()
      assert(Clock.sleep(Clock.ms(1)))
      leaving.value = Clock.monotonic_ns()
      return 0
    end) == 0)
    returned.value = Clock.monotonic_ns()
    assert(Runner.phase(context, "refused", function(): integer return 23 end) == 23)
    assert(#messages == 0, "a returned status logged another diagnostic")
    assert(Runner.phase(context, "raised", function(): integer error(detail, 0) end) == 1)
    return true
  end)
  seams.fs_put = put
  assert(called, tostring(failure))
  assert(#messages == 1 and messages[1] == detail .. "\n", "phase error logging changed")
  local db = assert(Sqlite.open(context.database))
  local rows = assert(db:rows([[
    SELECT s.phase, c.status, c.exit_code, coalesce(c.detail, ''),
           s.monotonic_ns, c.monotonic_ns, c.elapsed_ns, c.signal IS NULL, c.timed_out
      FROM operation_events s JOIN operation_events c ON c.start_id = s.id
     WHERE c.event = 'complete' ORDER BY s.id
  ]]))
  assert(db:close())
  assert(#rows == 3 and assert(rows[1]):text(1) == "done" and assert(rows[1]):text(2) == "success" and assert(rows[1]):integer(3) == 0)
  assert(assert(rows[2]):text(1) == "refused" and assert(rows[2]):text(2) == "exit" and assert(rows[2]):integer(3) == 23)
  assert(assert(rows[3]):text(1) == "raised" and assert(rows[3]):text(2) == "error" and assert(rows[3]):integer(3) == 1 and
      assert(rows[3]):text(4) == detail, "the phase's full error or durable exit code was lost")
  local started = assert(rows[1]):integer(5)
  local finished = assert(rows[1]):integer(6)
  assert(started <= entered.value and finished >= leaving.value and finished <= returned.value and
      assert(rows[1]):integer(7) == finished - started, "phase timestamps do not enclose its callback")
  for _, row in ipairs(rows) do
    assert(row:integer(8) == 1 and row:integer(9) == 0, "a phase acquired a child's signal or timeout")
  end
end

local function test_phase_keeps_a_nested_child_timeout_separate(tmp: string)
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  local context: Runner.Context = { database = state .. "/operations.db", worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  assert(Runner.phase(context, "outer", function(): integer
    return Runner.operation(context, "child", { argv = { "/bin/sh", "-c", "sleep 30" },
      cwd = candidate, timeout_ns = Clock.ms(20) }).code
  end) == 124)
  local db = assert(Sqlite.open(context.database))
  local rows = assert(db:rows([[
    SELECT s.phase, c.status, coalesce(c.exit_code, -1), c.timed_out, s.id, c.id
      FROM operation_events s JOIN operation_events c ON c.start_id = s.id
     WHERE c.event = 'complete' ORDER BY s.id
  ]]))
  assert(db:close())
  assert(#rows == 2 and assert(rows[1]):text(1) == "outer" and assert(rows[1]):text(2) == "exit" and
      assert(rows[1]):integer(3) == 124 and assert(rows[1]):integer(4) == 0, "parent phase lost its returned exit status")
  assert(assert(rows[2]):text(1) == "child" and assert(rows[2]):text(2) == "timeout" and assert(rows[2]):integer(4) == 1,
    "the child timeout lost its own operation row")
  assert(assert(rows[1]):integer(5) < assert(rows[2]):integer(5) and
      assert(rows[2]):integer(6) < assert(rows[1]):integer(6), "nested operation events are out of order")
end

--- A flag a callback sets.
local record Flag
  mut value: boolean
end

local function test_phase_rejects_a_candidate_database_before_its_action(tmp: string)
  local candidate = tmp .. "/candidate"
  assert(Fs.mkdirs(candidate))
  local context: Runner.Context = { database = candidate .. "/operations.db", worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
  local ran: Flag = { value = false }
  local called, failure = pcall(Runner.phase, context, "refused", function(): integer
    ran.value = true
    return 0
  end)
  assert(not called and tostring(failure):find("outside candidate checkout", 1, true) ~= nil)
  assert(not ran.value and not assert(Fs.status(context.database)).exists, "a refused phase did work")
end

local function spawn_context(tmp: string): Runner.Context
  local candidate, state = tmp .. "/candidate", tmp .. "/state"
  assert(Fs.mkdirs(candidate))
  assert(Fs.mkdirs(state))
  return { database = state .. "/operations.db", worker = "worker",
    run = "run", attempt = "1", candidate = candidate }
end

local function completes(database: string): Sqlite.Rows
  local db = assert(Sqlite.open(database))
  local rows = assert(db:rows([[
    SELECT s.phase, c.status, coalesce(c.exit_code, -1), c.timed_out
      FROM operation_events s JOIN operation_events c ON c.start_id = s.id
     WHERE c.event = 'complete' ORDER BY c.id
  ]]))
  assert(db:close())
  return rows
end

--- A shell command that ends only once the test releases it: it opens the named pipe `path` to read and write,
--- reads one line from it, then runs `after`. An order of ends then needs no sleep. The command holds the pipe open
--- itself, so the line [`release`] writes waits in it: a reader whose open blocked until a writer came can miss a
--- writer that opened and closed at once (macOS), and then wait for good.
local function held(path: string, after: string): {string}
  assert(sys.mkfifo(path, 384))
  return { "/bin/sh", "-c", "exec 3<>\"$0\"; read -r _ <&3; exec 3<&-; " .. after, path }
end

--- Lets the command `held` made for `path` go on, by a line written to its pipe: the open fails until the command
--- has opened the pipe, so it is tried again up to the guard.
local function release(path: string)
  local deadline = Clock.monotonic_ns() + hang_guard
  local writer, _ = sys.open(path, sys.O_WRONLY | sys.O_NONBLOCK, 0)
  while writer == nil and Clock.monotonic_ns() < deadline do
    assert(Clock.sleep(Clock.ms(2)))
    writer, _ = sys.open(path, sys.O_WRONLY | sys.O_NONBLOCK, 0)
  end
  assert(writer ~= nil, "the held command never opened " .. path)
  assert(sys.write(writer, "go\n") == 3, "the line that releases the held command was not written whole")
  local _, _ = sys.close(writer)
end

local function test_spawned_commands_run_at_once_and_are_reaped_in_the_order_they_end(tmp: string)
  local c = spawn_context(tmp)
  local slow = Runner.spawn(c, "slow", { argv = held(tmp .. "/slow.go", "exit 5"),
    cwd = c.candidate, output = tmp .. "/slow.out", timeout_ns = hang_guard })
  local quick = Runner.spawn(c, "quick", { argv = { "/bin/sh", "-c", "printf quick" },
    cwd = c.candidate, output = tmp .. "/quick.out", timeout_ns = hang_guard })
  local pending = { slow, quick }
  local first = Runner.wait_any(pending)
  assert(first == quick, "the command that ended first was not returned first")
  local outcome = Runner.reap(first)
  assert(outcome.code == 0 and outcome.status == "success")
  assert(assert(Fs.read(tmp .. "/quick.out")) == "quick")
  -- A command is reaped once: a second reap returns the same outcome.
  assert(Runner.reap(first) == outcome)
  release(tmp .. "/slow.go")
  local second = Runner.wait_any({ slow })
  assert(second == slow)
  local late = Runner.reap(slow)
  assert(late.code == 5 and late.status == "exit")
  local rows = completes(c.database)
  assert(#rows == 2 and assert(rows[1]):text(1) == "quick" and assert(rows[1]):text(2) == "success" and
      assert(rows[2]):text(1) == "slow" and assert(rows[2]):text(2) == "exit" and assert(rows[2]):integer(3) == 5,
    "spawned commands were not recorded once each, as they ended")
  local reopened = assert(Descriptor.open_write(tmp .. "/quick.out"))
  local closed, _ = Fs.close(reopened)
  assert(closed, "a spawned command's descriptor stayed open")
end

local function test_a_spawned_command_keeps_its_own_timeout(tmp: string)
  local c = spawn_context(tmp)
  local hung = Runner.spawn(c, "hung", { argv = { "/bin/sh", "-c", "sleep 30" },
    cwd = c.candidate, timeout_ns = Clock.ms(50) })
  local fine = Runner.spawn(c, "fine", { argv = held(tmp .. "/fine.go", "exit 0"),
    cwd = c.candidate, timeout_ns = hang_guard })
  local started = Clock.monotonic_ns()
  local done = Runner.wait_any({ hung, fine })
  assert(done == hung, "the command past its timeout was not the first to end")
  local outcome = Runner.reap(hung)
  assert(outcome.status == "timeout" and outcome.code == 124 and
      Clock.monotonic_ns() - started < Clock.seconds(5), "a hang did not meet its own timeout")
  -- The other keeps running, to its own end rather than the hang's.
  assert(fine.handle ~= nil and not fine.reaped)
  release(tmp .. "/fine.go")
  assert(Runner.reap(fine).code == 0)
end

local function test_stopping_a_command_ends_its_process_group_and_records_it(tmp: string)
  local c = spawn_context(tmp)
  local running = Runner.spawn(c, "stuck", { argv = { "/bin/sh", "-c",
    "echo $$ > " .. tmp .. "/pid; (sleep 30; echo late > " .. tmp .. "/late) & wait" },
    cwd = c.candidate, timeout_ns = hang_guard })
  assert(Fixture.appears(tmp .. "/pid", hang_guard), "the command never started")
  local started = Clock.monotonic_ns()
  local outcome = Runner.stop(running)
  assert(outcome.status == "cancelled" and outcome.code == 130 and
      Clock.monotonic_ns() - started < Clock.seconds(5), "a stop did not end the command")
  assert(running.handle == nil and running.reaped, "a stopped command was left unreaped")
  assert(Runner.stop(running) == outcome, "a command was stopped twice")
  local rows = completes(c.database)
  assert(#rows == 1 and assert(rows[1]):text(1) == "stuck" and assert(rows[1]):text(2) == "cancelled",
    "a stopped command was not recorded")
  -- The group's end has no descriptor to wait on here (a pipe poll hung on macOS), so this waits out the time
  -- the late write would take; it only has to outlast the kill.
  assert(Clock.sleep(Clock.ms(200)))
  assert(not assert(Fs.status(tmp .. "/late")).exists, "a stop left the command's group running")
end

local function test_stopping_a_command_that_has_ended_keeps_its_outcome(tmp: string)
  local c = spawn_context(tmp)
  local running = Runner.spawn(c, "done", { argv = { "/bin/sh", "-c", "exit 9" },
    cwd = c.candidate, timeout_ns = hang_guard })
  assert(Runner.wait_any({ running }) == running)
  local outcome = Runner.stop(running)
  assert(outcome.status == "exit" and outcome.code == 9,
    "a stop made a command that had ended look cancelled")
end

local function test_a_command_that_cannot_start_is_returned_ended_and_recorded(tmp: string)
  local c = spawn_context(tmp)
  local missing = Runner.spawn(c, "missing", { argv = { "/missing/command" }, cwd = c.candidate })
  local unwritable = Runner.spawn(c, "unwritable", { argv = { "/bin/sh", "-c", "exit 0" },
    cwd = c.candidate, output = tmp .. "/absent/out" })
  assert(missing.outcome and unwritable.outcome)
  assert(Runner.wait_any({ missing, unwritable }) == missing)
  assert(Runner.reap(missing).status == "start-error")
  assert(Runner.reap(unwritable).status == "error")
  local rows = completes(c.database)
  assert(#rows == 2 and assert(rows[1]):text(2) == "start-error" and assert(rows[2]):text(2) == "error",
    "commands that could not start were not recorded")
end

local function test_a_start_failure_keeps_the_reason_it_was_given(tmp: string)
  local c = spawn_context(tmp)
  local missing = Runner.spawn(c, "missing", { argv = { "/missing/command" }, cwd = c.candidate })
  local outcome = Runner.reap(missing)
  assert(outcome.status == "start-error" and outcome.trouble ~= nil and outcome.trouble ~= "child operation failed" and
      outcome.trouble ~= "child start failed", tostring(outcome.trouble))
end

--- A child that runs past its bound, given a sample path, is sampled there before it is ended, and the run says it
--- timed out as an unsampled run does; one that finishes in time leaves no sample.
local function test_a_child_past_its_bound_is_sampled_before_it_is_ended(tmp: string)
  local sample = tmp .. "/slow.sample"
  local outcome = Runner.execute({ argv = { "/bin/sh", "-c", "sleep 30" }, cwd = tmp, timeout_ns = Clock.ms(200),
    sample = sample })
  local result = assert(outcome.result, outcome.trouble)
  assert(result.timed_out and not result.ok, outcome.status)
  local text = assert(Fs.read(sample))
  assert(text:find("timed out; the processes under pid", 1, true) ~= nil, text)
  assert(text:find("\n== pid ", 1, true) ~= nil, text)
  local quick = tmp .. "/quick.sample"
  local fine = Runner.execute({ argv = { "/bin/sh", "-c", "exit 0" }, cwd = tmp, timeout_ns = hang_guard,
    sample = quick })
  assert(fine.result ~= nil and fine.result.ok, fine.status)
  local status = assert(Fs.status(quick))
  assert(not status.exists, "a run in time took a sample")
end
