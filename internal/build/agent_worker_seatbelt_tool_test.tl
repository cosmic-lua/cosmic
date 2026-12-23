--- `cosmic agent worker` of no commands on macOS ([`cosmic.agent.worker`]): its policy loses every `x`, as on Linux,
--- so the Seatbelt profile lets it run no file, while `r` still lets dyld map what it reads (an `x` alone, which reads nothing, maps nothing either). macOS alone has Seatbelt,
--- so every case only has its snippets checked elsewhere, then skips (internal/build/agent_worker_sandbox_tool_test.tl holds Linux).
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Policy = require("cosmic.agent.policy")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local Worker = require("cosmic.agent.worker")
local SeatbeltFixture = require("internal.build.seatbelt_fixture")

--- This program, which the worker runs.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" } }, env = { "PATH", "TMPDIR" } }

--- `answer` as JSON text, for an assertion's message.
local function shown(answer: Worker.Answer): string
  local text, _ = Json.encode(answer)
  return text or "?"
end

--- Ends the test off macOS once a worker held to no policy has checked each of `snippets`, which the test gives
--- [`Worker.run`] on macOS, as the one there checks it: a type error in one fails the test on every host. Each is ended
--- before its first statement, by an `if` the checker cannot decide: it refuses what a `do return end` leaves unreachable.
local function macos_only_snippets(snippets: {string})
  if not Sandbox.on_macos() then
    local start = Test.cosmic({ "agent", "worker" }, { env = Test.environment(), timeout_ns = -1 })
    local worker = Worker.new(start.argv, start.options)
    for _, snippet in ipairs(snippets) do
      local answer = assert(Worker.run(worker, "if tostring(1) == \"1\" then return \"checked\" end " .. snippet,
        { cwd = "/", seconds = 60 }))
      assert(answer["value"] == "checked" and answer["fixed"] == nil, shown(answer) .. " to the snippet:\n" .. snippet)
    end
    Worker.close(worker)
  end
  SeatbeltFixture.macos_only("a worker")
end

--- With commands the worker runs /bin/sh; with none it is refused the exec, though the policy grants /bin and
--- /usr/bin `x`, and goes on responding.
local function test_a_worker_of_no_commands_runs_no_file()
  local code = "local sys = require(\"cosmic.sys\")\n" ..
    "local done, _, errno = sys.execve(\"/bin/sh\", { \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, {})\n" ..
    "return not done and (errno == sys.EPERM or errno == sys.EACCES)\n"
  local spawned = "local Child = require(\"cosmic.child\")\n" ..
    "local res, _ = Child.run({ \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, { timeout_ns = 10000000000 })\n" ..
    "return res ~= nil and res.ok\n"
  local after_it = "return 1 + 1\n"
  macos_only_snippets({ code, spawned, after_it })
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local p = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = "/bin", letters = "rx" }, { path = "/usr/bin", letters = "rx" } } }))
  local free = Worker.new()
  local with = assert(Worker.run(free, spawned, { cwd = dir, policy = p, seconds = 60, commands = true }))
  assert(with["ok"] == true and with["value"] == true, shown(with))
  Worker.close(free)
  assert(Fs.remove(dir .. "/ran.txt"))
  local w = Worker.new()
  local refused = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60, commands = false }))
  local ran, _ = Fs.read(dir .. "/ran.txt")
  assert(refused["ok"] == true and refused["value"] == true and ran == nil, shown(refused))
  local after = assert(Worker.run(w, after_it, { cwd = dir, policy = p, seconds = 60, commands = false }))
  assert(after["value"] == 2 and w.started == 1, shown(after))
  Worker.close(w)
end

--- A write the worker's sandbox refuses names what holds it and the --grant that reopens it, read from what each
--- request tells the worker of its policy.
local function test_a_refused_write_names_the_cap_the_worker_was_started_under()
  local code = "local Host = require(\"cosmic.agent.host\")\nHost.write(\"cosmic/x.tl\", \"x\")\n"
  local appends = "Fs.append(\"cosmic/x.tl\", \"x\")!\n"
  macos_only_snippets({ code, appends })
  local dir = assert(Fs.absolute(assert(Fs.mkdtemp("agent-worker-"))))
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  local w = Worker.new()
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local answer = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60 }))
  local why = tostring(answer["error"])
  assert(answer["ok"] == false and why:find("host: write: ", 1, true) ~= nil and
      why:find("cosmic is read-only", 1, true) ~= nil and why:find("--grant cosmic:rwc", 1, true) ~= nil, shown(answer))
  -- So does a write by Fs whose failure ends the snippet.
  local by_fs = assert(Worker.run(w, appends, { cwd = dir, policy = p, seconds = 60 }))
  assert(by_fs["ok"] == false and tostring(by_fs["error"]):find("--grant cosmic:rwc", 1, true) ~= nil, shown(by_fs))
  -- Reopened by that grant, the same snippet writes.
  local open = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir .. "/cosmic", letters = "rwc" } } }))
  local wrote = assert(Worker.run(w, code, { cwd = dir, policy = open, seconds = 60 }))
  local made, _ = Fs.read(dir .. "/cosmic/x.tl")
  assert(wrote["ok"] == true and made == "x", shown(wrote))
  Worker.close(w)
end

--- With commands, a program a snippet or a command writes to its TMPDIR runs: the directory is the worker's own, in the
--- commands' home, and goes with it. One a dead agent left goes when a worker starts, and a live one's stays.
local function test_a_program_written_to_tmpdir_runs_and_its_directory_goes_with_the_worker()
  local code = "local Fs = require(\"cosmic.fs\")\n" ..
    "local made = assert(Fs.mkdtemp(\"t-\"))\n" ..
    "assert(Fs.write(made .. \"/p\", \"#!/bin/sh\\necho ran\\n\"))\n" ..
    "assert(Fs.chmod(made .. \"/p\", 0x1ed))\n" ..
    "local ran = Host.bash(made .. \"/p && printf %s \\\"$TMPDIR\\\"\")\n" ..
    "return ran.output\n"
  local names_temp = "return require(\"cosmic.fs\").temp_dir()\n"
  macos_only_snippets({ code, names_temp })
  local dir = assert(Fs.absolute(assert(Fs.mkdtemp("agent-worker-"))))
  local home = dir .. "/home"
  local work = dir .. "/work"
  assert(Fs.mkdirs(work))
  local p = assert(Policy.of(work, { mode = "write", network = false, grants = {}, home = home }))
  assert(Fs.mkdirs(home .. "/agent-tmp.dead00/sub"))
  assert(Fs.write(home .. "/agent-tmp.dead00/sub/left", "x"))
  -- A command left a directory in it that its user (but not root) cannot empty as it is.
  assert(Fs.chmod(home .. "/agent-tmp.dead00/sub", 0x16d))
  assert(Fs.mkdirs(home .. "/agent-tmp.shut00"))
  assert(Fs.chmod(home .. "/agent-tmp.shut00", 0))
  assert(Fs.mkdirs(home .. "/agent-tmp.mine"))
  -- A link at such a name leads nowhere the sweep goes.
  assert(Fs.mkdirs(dir .. "/kept"))
  assert(Fs.write(dir .. "/kept/file", "x"))
  assert(Fs.symlink(dir .. "/kept", home .. "/agent-tmp.link00"))
  local function temp_of(w: Worker.Set): string
    local answer = assert(Worker.run(w, code, { cwd = work, policy = p, seconds = 60, commands = true }))
    local said = answer["value"]
    assert(said is string, shown(answer))
    local at = said:match("^ran\n(.+)$")
    assert(at ~= nil and Fs.basename(at) == "tmp", shown(answer))
    local held = Fs.dirname(at)
    assert(Fs.dirname(held) == home and Fs.basename(held):match("^agent%-tmp%.%w+$") ~= nil, shown(answer))
    return held
  end
  local first, second = Worker.new(), Worker.new()
  local one = temp_of(first)
  assert((assert(Fs.stat(one)).mode & 0x1ff) == 0x1c0 and (assert(Fs.stat(one .. "/tmp")).mode & 0x1ff) == 0x1c0, "open to its user alone")
  assert(not assert(Fs.status(home .. "/agent-tmp.dead00")).exists, "one no agent holds is removed")
  assert(not assert(Fs.status(home .. "/agent-tmp.shut00")).exists, "one closed to its user is too")
  -- A command that makes its TMPDIR anew keeps it when another worker starts.
  assert(Fs.remove_tree(one .. "/tmp"))
  assert(Fs.mkdirs(one .. "/tmp"))
  local two = temp_of(second)
  assert(one ~= two and assert(Fs.status(one .. "/tmp")).exists, "a live worker's stays")
  assert(temp_of(first) == one, "it lasts as long as the worker")
  -- Closed to writing and to listing: gone with the worker all the same.
  assert(Fs.mkdirs(one .. "/shut/in"))
  assert(Fs.write(one .. "/shut/in/file", "x"))
  assert(Fs.chmod(one .. "/shut/in", 0x16d))
  assert(Fs.chmod(one .. "/shut", 0))
  Worker.close(first)
  assert(not assert(Fs.status(one)).exists and assert(Fs.status(two)).exists)
  Worker.close(second)
  assert(not assert(Fs.status(two)).exists)
  assert(assert(Fs.status(home .. "/agent-tmp.mine")).exists, "a name of another form is not the worker's to remove")
  assert(Fs.read(dir .. "/kept/file") == "x", "a link is not followed")
  -- With no commands, or a home that is read alone, it is the sandbox's own as before.
  local reading = assert(Policy.of(work, { mode = "read", network = false, grants = {}, home = home }))
  local function elsewhere(policy: Sandbox.Policy, commands: boolean)
    local w = Worker.new()
    local answer = assert(Worker.run(w, names_temp,
      { cwd = work, policy = policy, seconds = 60, commands = commands }))
    local at = answer["value"]
    assert(at is string and not Fs.within(at, home), shown(answer))
    Worker.close(w)
  end
  elsewhere(p, false)
  elsewhere(reading, true)
end
