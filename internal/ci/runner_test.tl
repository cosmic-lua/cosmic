local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Descriptor = require("internal.ci.descriptor")
local Runner = require("internal.ci.runner")
local Seams = require("internal.ci.seams")
local Test = require("cosmic.test")

--- The tests start /bin/sh and the programs it runs.
Test.policy{ profiles = { "system" } }

--- What `work` puts on stderr through the driver's seam, one entry a call.
local function said_by(work: function()): {string}
  local messages: mut {string} = {}
  local seams = Seams.calls()
  local put = seams.fs_put
  seams.fs_put = function(fd: integer, bytes: string): boolean, string
    if fd ~= Descriptor.stderr then return put(fd, bytes) end
    messages[#messages + 1] = bytes
    return true, ""
  end
  local ok, raised = pcall(work)
  seams.fs_put = put
  assert(ok, tostring(raised))
  return messages
end

--- An operation's outcome, which a failure also names on stderr.
local function test_an_operation_names_its_failure(tmp: string)
  local function execute(phase: string, argv: {string}, timeout?: integer): Runner.Outcome
    return Runner.operation(phase, { argv = argv, cwd = tmp, timeout_ns = timeout })
  end
  local said = said_by(function()
    assert(execute("success", { "/bin/sh", "-c", "exit 0" }).code == 0)
    assert(execute("exit", { "/bin/sh", "-c", "exit 23" }).code == 23)
    assert(execute("start", { "/missing/command" }).status == "start-error")
    local timed = execute("timeout", { "/bin/sh", "-c", "sleep 30" }, Clock.ms(20))
    assert(timed.code == 124 and timed.elapsed_ns >= Clock.ms(10) and
        timed.elapsed_ns < Clock.seconds(5), "timeout did not preserve its nanosecond duration")
  end)
  assert(#said == 3 and said[1] == "exit: exit (status 23)\n", said[1])
  assert(assert(said[2]):find("^start: start%-error %(status 1%): .") ~= nil, said[2])
  assert(said[3] == "timeout: timeout (status 124)\n", said[3])
end

local function test_runner_owns_input_and_retained_output(tmp: string)
  assert(Fs.write(tmp .. "/input", "input bytes"))
  local outcome = Runner.execute({
    argv = { "/bin/sh", "-c", "cat; printf error-bytes >&2" }, cwd = tmp,
    input = tmp .. "/input", output = tmp .. "/out", error = tmp .. "/err",
  })
  assert(outcome.code == 0 and assert(Fs.read(tmp .. "/out")) == "input bytes")
  assert(assert(Fs.read(tmp .. "/err")) == "error-bytes")
  local reopened = assert(Descriptor.open_write(tmp .. "/out"))
  local closed, _ = Descriptor.close(reopened)
  assert(closed, "retained output descriptor remained open")
  local unopenable: Runner.Request = {
    argv = { "/bin/sh", "-c", "exit 0" }, cwd = tmp, output = tmp .. "/missing/out",
  }
  local opened, _ = pcall(Runner.execute, unopenable)
  assert(not opened, "retained output open failure was hidden")
end

local function test_an_operation_whose_output_cannot_be_opened_is_an_error(tmp: string)
  local outcome: Runner.Outcome? = nil
  local said = said_by(function()
    outcome = Runner.operation("retained-open", { argv = { "/bin/sh", "-c", "exit 0" }, cwd = tmp,
      output = tmp .. "/missing/out" })
  end)
  local got = assert(outcome)
  assert(got.status == "error" and got.code == 1 and got.trouble ~= nil,
    "retained open failure did not return an error outcome")
  assert(#said == 1 and assert(said[1]):find("retained-open: error (status 1): ", 1, true) == 1, said[1])
end

local function test_a_step_is_work_done_in_process()
  local long_error = string.rep("step error; ", 100)
  local said = said_by(function()
    local done = Runner.step("done", function(): boolean, string return true, "" end)
    assert(done.status == "success" and done.code == 0)
    local refused = Runner.step("refused", function(): boolean, string
      return false, "no such thing"
    end)
    assert(refused.status == "error" and refused.code == 1 and refused.trouble == "no such thing")
    local raised = Runner.step("raised", function(): boolean, string error(long_error, 0) end)
    assert(raised.status == "error" and raised.code == 1 and raised.trouble == long_error:sub(1, 1000))
  end)
  assert(#said == 2 and said[1] == "refused: error (status 1): no such thing\n" and
      said[2] == "raised: error (status 1): " .. long_error:sub(1, 1000) .. "\n", table.concat(said))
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
    judged = Runner.execute({ argv = { "true" }, cwd = tmp, output = tmp .. "/out" })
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
    output = tmp .. "/out", fds = { [8] = fd },
  })
  assert(Descriptor.close(fd))
  assert(outcome.code == 0 and assert(Fs.read(tmp .. "/out")) == "on eight",
    "the child did not read the descriptor it was given")
end

local function test_a_phase_keeps_its_status_and_says_a_whole_error()
  local detail = string.rep("full phase failure; ", 100)
  local said = said_by(function()
    assert(Runner.phase(function(): integer return 0 end) == 0)
    assert(Runner.phase(function(): integer return 23 end) == 23)
    assert(Runner.phase(function(): integer error(detail, 0) end) == 1)
  end)
  assert(#said == 1 and said[1] == detail .. "\n", "a returned status logged a diagnostic, or an error was cut")
end

local function test_a_start_failure_keeps_the_reason_it_was_given(tmp: string)
  local outcome = Runner.execute({ argv = { "/missing/command" }, cwd = tmp })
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
  local fine = Runner.execute({ argv = { "/bin/sh", "-c", "exit 0" }, cwd = tmp, timeout_ns = Clock.seconds(20),
    sample = quick })
  assert(fine.result ~= nil and fine.result.ok, fine.status)
  local status = assert(Fs.status(quick))
  assert(not status.exists, "a run in time took a sample")
end
