--- `cosmic sandbox` run as this program, holding real host programs to
--- what the command line grants: a granted file is read and an ungranted
--- one is not, and the exit status, the start that fails and the program
--- that is not there are what `cosmic help sandbox` says. These start
--- this program and, under it, host programs, so they declare `tool` and
--- `system`; the command line's own reading is in `sandbox_test.tl` and
--- the refusals that come before a sandbox in `sandbox_refusal_tool_test.tl`.
--- Each starts a sandbox, so off Linux, which gives none, they are not
--- applicable (`requires`), and a host that refuses one skips them
--- (Test.skip).

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")
local ChildPolicy = require("internal.build.child_policy_fixture")
local searchable = require("internal.build.searchable")
local fixture = require("cmd.cosmic.sandbox_tool_fixture")

--- The program itself, and the host programs it starts under a policy.
Test.policy{
  profiles = { "system", "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  requires = { "sandbox" },
}

--- Runs `cosmic <words>` in `dir`, and skips the test, where the host
--- refused the sandbox a start asked for.
local function cosmic(dir: string, words: {string}, fds?: {integer:integer}): fixture.Ran
  -- A root caller's program runs as a user of its own, who must be able to
  -- search the directory it starts in.
  searchable.open(dir)
  local ran = fixture.cosmic(dir, words, fds)
  if ran.code == 125 and (ran.err:find("Landlock", 1, true) or ran.err:find("seccomp", 1, true) or
      ran.err:find("not implemented", 1, true)) ~= nil then
    Test.skip(ran.err)
  end
  return ran
end

local function test_a_granted_file_is_read_and_an_ungranted_one_is_not(tmp: string)
  searchable.open(tmp)
  assert(Fs.mkdirs(tmp .. "/ro"))
  assert(Fs.mkdirs(tmp .. "/other"))
  assert(Fs.write(tmp .. "/ro/a", "alpha\n"))
  assert(Fs.write(tmp .. "/other/b", "beta\n"))
  local ran = cosmic(tmp, { "sandbox", "--system", "--grant", tmp .. "/ro", "--", "cat", tmp .. "/ro/a" })
  assert(ran.code == 0 and ran.out == "alpha\n" and ran.err == "", tostring(ran.code) .. ran.out .. ran.err)
  local denied = cosmic(tmp, { "sandbox", "--system", "--grant=" .. tmp .. "/ro", "cat", tmp .. "/other/b" })
  assert(denied.code ~= 0 and denied.code < 125, tostring(denied.code))
  assert(denied.out == "" and denied.err:find("Permission denied", 1, true) ~= nil, denied.err)
  -- Nothing but what is granted: not the working directory either.
  local here = cosmic(tmp, { "sandbox", "--system", "cat", tmp .. "/ro/a" })
  assert(here.code ~= 0 and here.out == "", here.out)
end

local function test_the_programs_status_is_the_exit_status(tmp: string)
  assert(cosmic(tmp, { "sandbox", "--system", "--", "true" }).code == 0)
  assert(cosmic(tmp, { "sandbox", "--system", "--", "false" }).code == 1)
  local seven = cosmic(tmp, { "sandbox", "--system", "--", "sh", "-c", "exit 7" })
  assert(seven.code == 7 and seven.out == "" and seven.err == "", tostring(seven.code) .. seven.err)
  local killed = cosmic(tmp, { "sandbox", "--system", "--", "sh", "-c", "kill -9 $$" })
  assert(killed.code == 137, tostring(killed.code) .. killed.err)
end

local function test_everything_after_the_program_is_its_own(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "--system", "sh", "-c", "printf '%s ' \"$@\"", "sh",
    "--read", "--help", "-h", "--" })
  assert(ran.code == 0 and ran.out == "--read --help -h -- ", tostring(ran.code) .. ran.out .. ran.err)
end

local function test_a_program_that_runs_past_the_timeout_exits_124(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "--system", "--timeout", "0.2", "--", "sleep", "30" })
  assert(ran.code == 124 and ran.err:find("timed out after 0.2 s", 1, true) ~= nil, tostring(ran.code) .. ran.err)
end

local function test_a_start_that_fails_exits_125_with_the_reason(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "--system", "--processes", "4", "--", "true" })
  assert(ran.code == 125 and ran.out == "", tostring(ran.code) .. ran.err)
  assert(ran.err:find("^cosmic: sandbox: ") and ran.err:find("limits.processes", 1, true), ran.err)
  -- A grant that names nothing is a start that cannot be met.
  local missing = cosmic(tmp, { "sandbox", "--system", "--grant", tmp .. "/absent", "--", "true" })
  assert(missing.code == 125 and missing.err:find("absent", 1, true) ~= nil, tostring(missing.code) .. missing.err)
end

local function test_help_is_the_verbs_before_the_program_and_the_programs_after(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "--help" })
  assert(ran.code == 0 and ran.out:find("cosmic sandbox", 1, true) ~= nil and ran.out:find("--grant", 1, true) ~= nil,
    ran.out)
  assert(cosmic(tmp, { "sandbox", "--system", "--help" }).out:find("--isolate", 1, true))
  local index = cosmic(tmp, { "help" })
  assert(index.out:find("sandbox", 1, true), index.out)
  -- After the program, --help is the program's: sh is handed it as an
  -- argument and prints it back.
  local program = cosmic(tmp, { "sandbox", "--system", "--", "sh", "-c", 'echo "$1"', "x", "--help" })
  assert(program.code == 0 and program.out == "--help\n", tostring(program.code) .. program.out .. program.err)
  -- With no `--` either: the words from the program on are the program's, an option no verb has among them.
  local bare = cosmic(tmp, { "sandbox", "--system", "sh", "-c", 'echo "$1"', "x", "--zzqq" })
  assert(bare.code == 0 and bare.out == "--zzqq\n", tostring(bare.code) .. bare.out .. bare.err)
end

--- A shell runs each command of a pipeline in a process of its own.
local function test_programs_runs_a_pipeline(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "--system", "--programs", "--", "sh", "-c", "echo carried | cat" })
  assert(ran.code == 0 and ran.out == "carried\n", tostring(ran.code) .. ran.out .. ran.err)
end

local function test_fd_hands_the_callers_descriptor_to_the_program(tmp: string)
  assert(Fs.write(tmp .. "/data", "carried\n"))
  local fd = assert(sys.open(tmp .. "/data", sys.O_RDONLY))
  local ran = cosmic(tmp, { "sandbox", "--system", "--programs", "--fd", "5", "--", "sh", "-c", "cat <&5" }, { [5] = fd })
  local _, _ = sys.close(fd)
  assert(ran.code == 0 and ran.out == "carried\n", tostring(ran.code) .. ran.out .. ran.err)
  -- Not named, it is not the program's, though the caller holds it.
  local other = assert(sys.open(tmp .. "/data", sys.O_RDONLY))
  local shut = cosmic(tmp, { "sandbox", "--system", "--programs", "--", "sh", "-c", "cat <&5" }, { [5] = other })
  local _, _ = sys.close(other)
  assert(shut.code ~= 0 and shut.out == "", tostring(shut.code) .. shut.out)
  -- A descriptor the caller does not hold fails the start.
  local none = cosmic(tmp, { "sandbox", "--system", "--fd", "9", "--", "true" })
  assert(none.code == 125 and none.err:find("^cosmic: sandbox: ") ~= nil, tostring(none.code) .. none.err)
end

--- A log handed as `>> log 2>&1` is the program's to add to alone: it cannot empty it, though it holds a stream that
--- writes to it, and what it writes to either stream is there in the order it wrote it.
local function test_a_log_is_added_to_and_never_emptied(tmp: string)
  searchable.open(tmp)
  assert(Fs.write(tmp .. "/log", "history\n"))
  local log = assert(sys.open(tmp .. "/log", sys.O_WRONLY | sys.O_APPEND))
  local program = assert(Proc.executable())
  local started = Test.cosmic({ "sandbox", "--cwd", "/", "--", program, "-e", [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
for number = 1, 20 do
  local out = if number % 2 == 0 then Fs.stderr else Fs.stdout end
  assert(out:write(tostring(number) .. "\n"))
end
for fd = 1, 2 do
  local emptied, _ = sys.ftruncate(fd, 0)
  assert(not emptied)
end
]] }, { cwd = tmp, stdin = "null", stdout = log, stderr = log, timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local _, _ = sys.close(log)
  local want: mut {string} = { "history" }
  for number = 1, 20 do
    want[#want + 1] = tostring(number)
  end
  local text = assert(Fs.read(tmp .. "/log"))
  if result.code == 125 and ChildPolicy.unsandboxable(text) then Test.skip(text) end
  assert(result.code == 0 and text == table.concat(want, "\n") .. "\n", tostring(result.code) .. ": " .. text)
end

--- A signal ends a run whose output is copied to a log, by that signal, though its program would not end by it.
local function test_a_signal_ends_a_run_that_copies_to_a_log(tmp: string)
  searchable.open(tmp)
  local log = assert(sys.open(tmp .. "/log", sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND, 0x1a4))
  local started = Test.cosmic({ "sandbox", "--system", "--programs", "--", "sh", "-c", "trap '' TERM; echo up; sleep 60" },
    { cwd = tmp, stdin = "null", stdout = log, stderr = log, timeout_ns = Clock.seconds(60) })
  local run <close> = assert(Child.start(started.argv, started.options))
  local _, _ = sys.close(log)
  while assert(Fs.read(tmp .. "/log")) ~= "up\n" do
    if assert(run:try_wait()).finished then
      local said = assert(Fs.read(tmp .. "/log"))
      if ChildPolicy.unsandboxable(said) then Test.skip(said) end
      error(said)
    end
    assert(Clock.sleep(Clock.ms(5)))
  end
  assert(sys.kill(run.pid, sys.SIGTERM))
  local ended = assert(run:wait())
  assert(ended.signal == sys.SIGTERM, tostring(ended.code))
end

--- What `cosmic sandbox` with `options` gives for `script`, run by sh, its output the log `tmp`/log.
local function logged(tmp: string, options: {string}, script: string): Child.Result, string
  searchable.open(tmp)
  local log = assert(sys.open(tmp .. "/log", sys.O_WRONLY | sys.O_CREAT | sys.O_APPEND, 0x1a4))
  local argv: mut {string} = { "sandbox", "--system", "--programs" }
  table.move(options, 1, #options, #argv + 1, argv)
  for _, word in ipairs({ "--", "sh", "-c", script }) do
    argv[#argv + 1] = word
  end
  local started = Test.cosmic(argv, { cwd = tmp, stdin = "null", stdout = log, stderr = "capture",
    timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local _, _ = sys.close(log)
  local err = result.stderr or ""
  if result.code == 125 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  return result, assert(Fs.read(tmp .. "/log"))
end

--- A process that the program leaves behind, writing to the log for good, holds the run no longer than its limit.
local function test_what_a_program_leaves_behind_ends_with_the_limit(tmp: string)
  -- It ends by itself too: it is no child of the test's to stop.
  local left = "setsid sh -c 'for i in $(seq 200); do echo x || exit; sleep 0.1; done' & "
  local ended, text = logged(tmp, { "--timeout", "2" }, left .. "sleep 0.3; exit 3")
  assert(ended.code == 3 and text:find("x\n", 1, true) ~= nil and #text < 300, tostring(ended.code) .. ": " .. text)
  local late, more = logged(tmp, { "--timeout", "0.5" }, left .. "sleep 60")
  assert(late.code == 124 and #more < 460, tostring(late.code) .. ": " .. more)
end

--- A limit on a file's size holds a log, though the program writes it through a pipe.
local function test_file_bytes_holds_a_log(tmp: string)
  assert(Fs.write(tmp .. "/log", "history\n"))
  local ran, text = logged(tmp, { "--file-bytes", "1000" }, "head -c 500000 /dev/zero | tr '\\0' x")
  assert(#text == 1000 and text:sub(1, 9) == "history\nx", tostring(#text))
  -- The shell's own status, that of its last program, which the closed pipe ended.
  assert(ran.code == 128 + sys.SIGPIPE and (ran.stderr or ""):find("standard output: the file is at the policy's limits.file_bytes, 1000", 1, true) ~= nil,
    tostring(ran.code) .. tostring(ran.stderr))
end

--- `--fd` hands no log: nothing here copies to it.
local function test_fd_refuses_a_file_open_for_appending(tmp: string)
  assert(Fs.write(tmp .. "/log", "history\n"))
  local log = assert(sys.open(tmp .. "/log", sys.O_WRONLY | sys.O_APPEND))
  local ran = cosmic(tmp, { "sandbox", "--system", "--fd", "5", "--", "true" }, { [5] = log })
  local _, _ = sys.close(log)
  assert(ran.code == 125 and ran.err:find("descriptor 5 is a file open for appending", 1, true) ~= nil,
    tostring(ran.code) .. ran.err)
end

--- What `cosmic sandbox` of this program running `chunk` gives, its standard streams `fds` ([0] and [1]).
local function piped(tmp: string, chunk: string, stdin: integer | Child.Stdin, stdout: integer): Child.Result
  searchable.open(tmp)
  local started = Test.cosmic({ "sandbox", "--cwd", "/", "--", assert(Proc.executable()), "-e", chunk },
    { cwd = tmp, stdin = stdin, stdout = stdout, stderr = "capture", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local err = result.stderr or ""
  if result.code == 125 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  return result
end

--- What `fd` holds, read to its end, which is closed.
local function rest(fd: integer): string
  local parts: mut {string} = {}
  while true do
    local data = assert(sys.read(fd, 65536))
    if data == "" then break end
    parts[#parts + 1] = data
  end
  local _, _ = sys.close(fd)
  return table.concat(parts)
end

--- A pipe that others share is not the program's: it can neither take what they wrote to its output nor write to the
--- readers of its input, by its descriptors' names in /proc.
local function test_a_shared_pipe_is_closed_at_its_other_end(tmp: string)
  local input = assert(sys.pipe())
  local output = assert(sys.pipe())
  assert(sys.write(output.writer, "SECRET\n"))
  local ran = piped(tmp, [[
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local out, _ = sys.open("/proc/self/fd/1", sys.O_RDONLY | sys.O_NONBLOCK)
if out ~= nil then
  local taken, _ = sys.read(out, 100)
  assert(taken == nil or taken == "", "took " .. tostring(taken))
end
local into, _ = sys.open("/proc/self/fd/0", sys.O_WRONLY | sys.O_NONBLOCK)
if into ~= nil then local _, _ = sys.write(into, "INJECTED\n") end
assert(Fs.stdout:write("mine\n"))
]], input.reader, output.writer)
  local _, _ = sys.close(output.writer)
  local _, _ = sys.close(input.writer)
  local said = rest(output.reader)
  assert(ran.code == 0 and said == "SECRET\nmine\n", tostring(ran.code) .. ": " .. said .. tostring(ran.stderr))
  local injected = rest(input.reader)
  assert(injected == "", injected)
end

--- More than a pipe holds passes through both relayed pipes whole, whoever is slow.
local function test_a_stream_passes_whole_through_relayed_pipes(tmp: string)
  searchable.open(tmp)
  local line = string.rep("0123456789abcdef", 64) .. "\n"
  local text = string.rep(line, 1024)
  local started = Test.cosmic({ "sandbox", "--system", "--", "cat" },
    { cwd = tmp, input = text, stdout = "capture", stderr = "capture", capture_limit = 2 * #text,
      timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local err = result.stderr or ""
  if result.code == 125 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  assert(result.code == 0 and result.stdout == text, tostring(result.code) .. ": " .. tostring(#(result.stdout or "")) .. err)
end

--- A run whose program has ended, its output in a pipe that nobody reads, still ends at its limit and by a signal.
local function test_a_stalled_reader_does_not_hold_a_run_past_its_limit(tmp: string)
  searchable.open(tmp)
  -- More than the reader's pipe holds, and less than that and the program's own together.
  local script = "head -c 100000 /dev/zero"
  local output = assert(sys.pipe())
  local started = Test.cosmic({ "sandbox", "--system", "--programs", "--timeout", "0.5", "--", "sh", "-c", script },
    { cwd = tmp, stdin = "null", stdout = output.writer, stderr = "capture", timeout_ns = Clock.seconds(60) })
  local late = assert(Child.run(started.argv, started.options))
  local err = late.stderr or ""
  if late.code == 125 and ChildPolicy.unsandboxable(err) then Test.skip(err) end
  assert(late.code == 124, tostring(late.code) .. err)
  local unlimited = Test.cosmic({ "sandbox", "--system", "--programs", "--", "sh", "-c", script },
    { cwd = tmp, stdin = "null", stdout = output.writer, stderr = "null", timeout_ns = Clock.seconds(60) })
  local run <close> = assert(Child.start(unlimited.argv, unlimited.options))
  assert(Clock.sleep(Clock.ms(500)))
  assert(not assert(run:try_wait()).finished)
  assert(sys.kill(run.pid, sys.SIGTERM))
  local ended = assert(run:wait())
  assert(ended.signal == sys.SIGTERM, tostring(ended.code))
  local _, _ = sys.close(output.writer)
  local _, _ = sys.close(output.reader)
end

--- Programs that share a pipe keep their lines whole, each relayed by a run of its own.
local function test_lines_of_runs_that_share_a_pipe_stay_whole(tmp: string)
  searchable.open(tmp)
  local each <const> = 20000
  local output = assert(sys.pipe())
  local runs: mut {Child.Handle} = {}
  for _, letter in ipairs({ "a", "b" }) do
    -- The shell writes each line with a call of its own.
    local script = "i=0; while [ $i -lt " .. tostring(each) .. " ]; do echo " .. letter:rep(98) .. "; i=$((i+1)); done"
    local started = Test.cosmic({ "sandbox", "--system", "--programs", "--", "sh", "-c", script },
      { cwd = tmp, stdin = "null", stdout = output.writer, stderr = "null", timeout_ns = Clock.seconds(60) })
    runs[#runs + 1] = assert(Child.start(started.argv, started.options))
  end
  local _, _ = sys.close(output.writer)
  -- A slow start, which fills the pipe: only a full one splits what is written.
  assert(Clock.sleep(Clock.ms(300)))
  local text = rest(output.reader)
  local count = 0
  for line in text:gmatch("[^\n]*\n") do
    count = count + 1
    assert(line == ("a"):rep(98) .. "\n" or line == ("b"):rep(98) .. "\n", line)
  end
  for _, run in ipairs(runs) do
    if assert(run:wait()).code == 125 then Test.skip("no sandbox here") end
  end
  assert(count == 2 * each, tostring(count))
end

--- A program whose reader has gone ends as it would on the reader's own pipe, and nothing is said of it.
local function test_a_reader_that_has_gone_ends_the_program(tmp: string)
  local output = assert(sys.pipe())
  local _, _ = sys.close(output.reader)
  local ran = piped(tmp, [[
local Fs = require("cosmic.fs")
while true do
  local wrote, _ = Fs.stdout:write(string.rep("y", 4096))
  if not wrote then require("cosmic.proc").exit(7) end
end
]], "null", output.writer)
  local _, _ = sys.close(output.writer)
  assert((ran.code == 7 or ran.code == 128 + sys.SIGPIPE) and ran.stderr == "", tostring(ran.code) .. tostring(ran.stderr))
end

local function test_cwd_starts_the_program_there_and_relative_paths_are_its(tmp: string)
  searchable.open(tmp)
  assert(Fs.mkdirs(tmp .. "/work"))
  assert(Fs.write(tmp .. "/work/a", "alpha\n"))
  searchable.open(tmp .. "/work/.")
  local ran = cosmic(tmp, { "sandbox", "--system", "--cwd", "work", "--grant", ".", "--", "cat", "a" })
  assert(ran.code == 0 and ran.out == "alpha\n" and ran.err == "", tostring(ran.code) .. ran.out .. ran.err)
  -- The grant is the directory --cwd names, not the caller's.
  local caller = cosmic(tmp, { "sandbox", "--system", "--cwd", "work", "--grant", ".", "--", "ls", ".." })
  assert(caller.code ~= 0 and caller.out == "", tostring(caller.code) .. caller.out)
end

local function test_cosmic_alone_runs_this_program_under_the_sandbox(tmp: string)
  searchable.open(tmp)
  assert(Fs.mkdirs(tmp .. "/work"))
  assert(Fs.write(tmp .. "/work/run.tl", 'print("ran")\n'))
  searchable.share(tmp .. "/work")
  searchable.share(tmp .. "/work/run.tl")
  local ran = cosmic(tmp .. "/work", { "sandbox", "--grant", ".:rwc", "--",
    (assert(Proc.executable())), "run.tl" })
  assert(ran.code == 0 and ran.out == "ran\n", tostring(ran.code) .. ": " .. ran.out .. ran.err)
end

--- `connect` right after the verb is the relay's client, which outside a
--- sandbox with `--connect` has no relay to ask and says what it is for.
local function test_the_relays_client_outside_a_sandbox_refuses_saying_what_it_is_for(tmp: string)
  local ran = cosmic(tmp, { "sandbox", "connect", "github.com", "22" })
  assert(ran.code == 2 and ran.out == "", tostring(ran.code) .. ran.out .. ran.err)
  assert(ran.err:find("^cosmic: sandbox connect: ALL_PROXY is not set"), ran.err)
  assert(ran.err:find("ssh's ProxyCommand inside `cosmic sandbox --connect HOST:PORT`", 1, true), ran.err)
end

--- A program named `connect` is run, not the client, wherever the word is not
--- the one right after the verb: after an option, or after `--`.
local function test_a_program_named_connect_is_run_after_an_option_or_a_dash_dash(tmp: string)
  for _, words in ipairs({ { "sandbox", "--system", "--", "connect", "a", "22" },
      { "sandbox", "--system", "connect", "a", "22" }, { "sandbox", "--", "connect" } }) do
    local ran = cosmic(tmp, words)
    -- No such program on the PATH: the status of a program that is not there.
    assert(ran.code == 127 and ran.err:find("connect", 1, true) ~= nil and not ran.err:find("ALL_PROXY", 1, true),
      tostring(ran.code) .. ran.out .. ran.err)
  end
end
