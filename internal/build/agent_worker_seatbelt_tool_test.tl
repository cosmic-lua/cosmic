--- `cosmic agent worker` of no commands on macOS ([`cosmic.agent.worker`]): its policy loses every `x`, as on Linux,
--- so the Seatbelt profile lets it run no file, while `r` still lets dyld map what it reads (an `x` alone, which reads nothing, maps nothing either). macOS alone has Seatbelt,
--- so every case calls [`Test.skip`] elsewhere (internal/build/agent_worker_sandbox_tool_test.tl holds Linux).
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Policy = require("cosmic.agent.policy")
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

--- With commands the worker runs /bin/sh; with none it is refused the exec, though the policy grants /bin and
--- /usr/bin `x`, and goes on responding.
local function test_a_worker_of_no_commands_runs_no_file()
  SeatbeltFixture.macos_only("a worker")
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local p = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = "/bin", letters = "rx" }, { path = "/usr/bin", letters = "rx" } } }))
  local code = "local sys = require(\"cosmic.sys\")\n" ..
    "local done, _, errno = sys.execve(\"/bin/sh\", { \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, {})\n" ..
    "return not done and (errno == sys.EPERM or errno == sys.EACCES)\n"
  local free = Worker.new()
  local spawned = "local Child = require(\"cosmic.child\")\n" ..
    "local res, _ = Child.run({ \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, { timeout_ns = 10000000000 })\n" ..
    "return res ~= nil and res.ok\n"
  local with = assert(Worker.run(free, spawned, { cwd = dir, policy = p, seconds = 60, commands = true }))
  assert(with["ok"] == true and with["value"] == true, shown(with))
  Worker.close(free)
  assert(Fs.remove(dir .. "/ran.txt"))
  local w = Worker.new()
  local refused = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60, commands = false }))
  local ran, _ = Fs.read(dir .. "/ran.txt")
  assert(refused["ok"] == true and refused["value"] == true and ran == nil, shown(refused))
  local after = assert(Worker.run(w, "return 1 + 1\n", { cwd = dir, policy = p, seconds = 60, commands = false }))
  assert(after["value"] == 2 and w.started == 1, shown(after))
  Worker.close(w)
end
