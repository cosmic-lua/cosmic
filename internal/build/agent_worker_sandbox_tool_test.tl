--- `cosmic agent worker` under the sandbox of cosmic agent's tools ([`cosmic.agent.policy`]): a snippet writes in the
--- working directory and reaches nothing outside it.
local Fs = require("cosmic.fs")
local Json = require("cosmic.json")
local Policy = require("cosmic.agent.policy")
local Proc = require("cosmic.proc")
local Sandbox = require("cosmic.sandbox")
local Test = require("cosmic.test")
local Worker = require("cosmic.agent.worker")

--- This program, which the worker runs, and a root of its own for it, which needs the nest promise.
Test.policy{ profiles = { "cosmic", "system" }, grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } }, env = { "PATH", "TMPDIR" },
  requires = { "nest" } }

--- `answer` as JSON text, for an assertion's message.
local function shown(answer: Worker.Answer): string
  local text, _ = Json.encode(answer)
  return text or "?"
end

--- Under the agent's sandbox a snippet writes in the working directory and reaches nothing outside it.
local function test_a_snippet_is_held_to_the_sandbox_of_the_tools()
  local dir, outside = assert(Fs.mkdtemp("agent-worker-")), assert(Fs.mkdtemp("agent-worker-outside-"))
  assert(Fs.write(outside .. "/secret", "no"))
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local w = Worker.new()
  local wrote = assert(Worker.run(w, "local Fs = require(\"cosmic.fs\")\nlocal wrote, _ = Fs.write(\"made.txt\", \"yes\")\nreturn wrote\n",
    { cwd = dir, policy = p, seconds = 60 }))
  local made, _ = Fs.read(dir .. "/made.txt")
  assert(wrote["value"] == true and made == "yes", shown(wrote))
  local read = assert(Worker.run(w, "local Fs = require(\"cosmic.fs\")\nlocal body, _ = Fs.read(\"" .. outside ..
      "/secret\")\nreturn body == nil\n", { cwd = dir, policy = p, seconds = 60 }))
  assert(read["value"] == true, shown(read))
  -- Under another policy the next run starts a new worker; under the same one it runs on.
  assert(w.started == 1, tostring(w.started))
  local narrower = assert(Policy.of(dir, { mode = "read", network = false, grants = {} }))
  local refused = assert(Worker.run(w, "local Fs = require(\"cosmic.fs\")\nlocal wrote, _ = Fs.write(\"again.txt\", \"no\")\n" ..
      "return wrote == nil\n", { cwd = dir, policy = narrower, seconds = 60 }))
  assert(refused["value"] == true and w.started == 2, shown(refused))
  assert(Worker.run(w, "return 1\n", { cwd = dir, policy = narrower, seconds = 60 }))
  assert(w.started == 2, tostring(w.started))
  Worker.close(w)
end

--- With no commands, a snippet starts no process and runs no file: Host.bash and Child.run fail, and the snippet
--- itself still runs.
local function test_a_snippet_of_no_commands_runs_no_program()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  -- A grant of `x` alone, which holds nothing with no commands, does not keep the worker from starting.
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = { { path = "/usr/bin", letters = "x" } } }))
  local w = Worker.new()
  local code = "local Host = require(\"cosmic.agent.host\")\nlocal Child = require(\"cosmic.child\")\n" ..
    "local bashed, _ = pcall(Host.bash, \"echo ran > ran.txt\")\n" ..
    "local res, _ = Child.run({ \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, { timeout_ns = 10000000000 })\n" ..
    "return { bashed = bashed, ran = res ~= nil and res.ok }\n"
  -- With commands, the same snippet runs both, so it is the policy that holds the one without.
  local free = Worker.new()
  local with = assert(Worker.run(free, code, { cwd = dir, policy = p, seconds = 60, commands = true }))
  local both, _ = Json.to_object(with["value"])
  assert(both ~= nil and both["bashed"] == true and both["ran"] == true, shown(with))
  Worker.close(free)
  assert(Fs.remove(dir .. "/ran.txt"))
  local answer = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60, commands = false }))
  local value, _ = Json.to_object(answer["value"])
  assert(value ~= nil, shown(answer))
  local ran, _ = Fs.read(dir .. "/ran.txt")
  assert(answer["ok"] == true and value["bashed"] == false and value["ran"] == false and ran == nil, shown(answer))
  -- Nor may the worker become another program: execve itself is refused, and the worker goes on responding.
  local exec = "local sys = require(\"cosmic.sys\")\n" ..
    "local done, _, errno = sys.execve(\"/bin/sh\", { \"/bin/sh\", \"-c\", \"echo ran > ran.txt\" }, {})\n" ..
    "return not done and (errno == sys.EPERM or errno == sys.EACCES)\n"
  local refused = assert(Worker.run(w, exec, { cwd = dir, policy = p, seconds = 60, commands = false }))
  local after, _ = Fs.read(dir .. "/ran.txt")
  assert(refused["ok"] == true and refused["value"] == true and after == nil, shown(refused))
  assert(w.started == 1, tostring(w.started))
  -- A run with commands starts a new worker, which runs them.
  local later = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60, commands = true }))
  local now, _ = Json.to_object(later["value"])
  assert(now ~= nil and now["bashed"] == true and w.started == 2, shown(later))
  Worker.close(w)
end

--- A policy stacked of layers that each grant this program's own file, and name no profile, still starts the worker
--- of no commands, and the grant loses its `x`: the worker cannot run that file.
local function test_layers_that_grant_this_program_start_a_worker_of_no_commands_that_cannot_run_it()
  local dir = assert(Fs.mkdtemp("agent-worker-"))
  local own = assert(Proc.executable())
  local base = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local layer = assert(Sandbox.union(base, { grants = { { path = own, letters = "rx" } } }))
  local p = assert(Sandbox.intersect(layer, layer))
  local granted = false
  for _, grant in ipairs(Sandbox.paths(p)) do
    if grant.path == own and grant.letters:find("x", 1, true) ~= nil then granted = true end
  end
  assert(granted and #Sandbox.profiles(p) == 0, "the layers grant this program")
  local w = Worker.new()
  local code = "local Proc = require(\"cosmic.proc\")\nlocal sys = require(\"cosmic.sys\")\n" ..
    "local done, _, errno = sys.execve(assert(Proc.executable()), { \"cosmic\", \"--version\" }, {})\n" ..
    "return not done and (errno == sys.EPERM or errno == sys.EACCES)\n"
  local answer = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60, commands = false }))
  assert(answer["ok"] == true and answer["value"] == true, shown(answer))
  Worker.close(w)
end

--- A write the worker's sandbox refuses names what holds it and the --grant that reopens it, read from what each
--- request tells the worker of its policy.
local function test_a_refused_write_names_the_cap_the_worker_was_started_under()
  local dir = assert(Fs.absolute(assert(Fs.mkdtemp("agent-worker-"))))
  assert(Fs.mkdirs(dir .. "/bin"))
  assert(Fs.mkdirs(dir .. "/cosmic"))
  assert(Fs.mkdirs(dir .. "/sub/.git"))
  assert(Fs.write(dir .. "/bin/cosmic-bootstrap", "x"))
  local code = "local Host = require(\"cosmic.agent.host\")\nHost.write(\"cosmic/x.tl\", \"x\")\n"
  local w = Worker.new()
  local p = assert(Policy.of(dir, { mode = "write", network = false, grants = {} }))
  local answer = assert(Worker.run(w, code, { cwd = dir, policy = p, seconds = 60 }))
  local why = tostring(answer["error"])
  assert(answer["ok"] == false and why:find("host: write: ", 1, true) ~= nil and
      why:find("cosmic is read-only", 1, true) ~= nil and why:find("--grant cosmic:rwc", 1, true) ~= nil, shown(answer))
  -- So does a write by Fs whose failure ends the snippet; one held for no reason told here says only its own words.
  local by_fs = assert(Worker.run(w, "Fs.append(\"cosmic/x.tl\", \"x\")!\n", { cwd = dir, policy = p, seconds = 60 }))
  local fs_why = tostring(by_fs["error"])
  assert(by_fs["ok"] == false and fs_why:find("cosmic/x.tl: ", 1, true) == 1 and
      fs_why:find("--grant cosmic:rwc", 1, true) ~= nil, shown(by_fs))
  local told = assert(Worker.run(w, "local ok, why = Fs.append(\"cosmic/x.tl\", \"x\")\nif not ok then error(\"write: \" .. tostring(why)) end\n",
    { cwd = dir, policy = p, seconds = 60 }))
  assert(tostring(told["error"]):find("^run.tl:2: write: cosmic/x.tl: .*%-%-grant cosmic:rwc") ~= nil, shown(told))
  local outside = assert(Worker.run(w, "Fs.append(\"/usr/x.tl\", \"x\")!\n", { cwd = dir, policy = p, seconds = 60 }))
  assert(outside["ok"] == false and tostring(outside["error"]):find("--grant", 1, true) == nil, shown(outside))
  -- So does a rename into what is held, or out of it, which fails as one between two file systems; one between two that
  -- are not held names no grant.
  assert(Fs.write(dir .. "/free.tl", "x"))
  assert(Fs.write(dir .. "/cosmic/held.tl", "x"))
  for _, code_of in ipairs({ "Fs.rename(\"free.tl\", \"cosmic/b.tl\")!\n", "Fs.rename(\"cosmic/held.tl\", \"b.tl\")!\n" }) do
    local moved = assert(Worker.run(w, code_of, { cwd = dir, policy = p, seconds = 60 }))
    assert(moved["ok"] == false and tostring(moved["error"]):find("--grant cosmic:rwc", 1, true) ~= nil and
        tostring(moved["error"]):find("write the file at its new path", 1, true) ~= nil, shown(moved))
  end
  -- The launcher, which no grant reopens, gets no such advice, even where the other name has a grant.
  for _, from in ipairs({ "free.tl", "cosmic/held.tl" }) do
    local launcher = assert(Worker.run(w, "Fs.rename(\"" .. from .. "\", \"bin/cosmic\")!\n",
      { cwd = dir, policy = p, seconds = 60 }))
    local kept = tostring(launcher["error"])
    assert(launcher["ok"] == false and kept:find("no --grant", 1, true) ~= nil and
        kept:find("write the file", 1, true) == nil, shown(launcher))
  end
  -- Nor does a repository below: the --uncap that reopens it lifts its hold, so the rename itself works then.
  local below = assert(Worker.run(w, "Fs.rename(\"free.tl\", \"sub/.git/x\")!\n", { cwd = dir, policy = p, seconds = 60 }))
  local uncap = tostring(below["error"])
  assert(below["ok"] == false and uncap:find("--uncap", 1, true) ~= nil and
      uncap:find("write the file", 1, true) == nil, shown(below))
  -- A name that holds the words of a rename is not taken for another path.
  local odd = assert(Worker.run(w, "Fs.rename(\"free.tl\", \"/usr/a: rename to cosmic/b\")!\n",
    { cwd = dir, policy = p, seconds = 60 }))
  assert(odd["ok"] == false and tostring(odd["error"]):find("--grant", 1, true) == nil, shown(odd))
  local away = assert(Worker.run(w, "Fs.rename(\"free.tl\", \"/usr/b.tl\")!\n", { cwd = dir, policy = p, seconds = 60 }))
  assert(away["ok"] == false and tostring(away["error"]):find("--grant", 1, true) == nil and
      tostring(away["error"]):find("where the sandbox lets you write both paths", 1, true) ~= nil, shown(away))
  -- What stands before the path names no other: here the place of an error of a held module.
  local placed = assert(Worker.run(w, "error(\"cosmic/x.tl:7: /usr/x.tl: Read-only file system\", 0)\n",
    { cwd = dir, policy = p, seconds = 60 }))
  assert(tostring(placed["error"]):find("--grant", 1, true) == nil, shown(placed))
  -- A read that the file's own mode refuses is not told as a held write.
  assert(Fs.write(dir .. "/cosmic/secret", "x"))
  assert(Fs.chmod(dir .. "/cosmic/secret", 0))
  local read = assert(Worker.run(w, "print(Fs.read(\"cosmic/secret\")!)\n", { cwd = dir, policy = p, seconds = 60 }))
  assert(tostring(read["error"]):find("--grant", 1, true) == nil, shown(read))
  -- Reopened by that grant, the same snippet writes.
  local open = assert(Policy.of(dir, { mode = "write", network = false,
    grants = { { path = dir .. "/cosmic", letters = "rwc" } } }))
  local wrote = assert(Worker.run(w, code, { cwd = dir, policy = open, seconds = 60 }))
  local made, _ = Fs.read(dir .. "/cosmic/x.tl")
  assert(wrote["ok"] == true and made == "x", shown(wrote))
  -- What a refused rename says to do works under that grant, and the rename itself does not.
  local still = assert(Worker.run(w, "Fs.rename(\"free.tl\", \"cosmic/c.tl\")!\n",
    { cwd = dir, policy = open, seconds = 60 }))
  assert(still["ok"] == false and Fs.read(dir .. "/free.tl") == "x" and
      tostring(still["error"]):find("write the file at its new path and remove the old one", 1, true) ~= nil and
      tostring(still["error"]):find("--grant", 1, true) == nil, shown(still))
  local copied = assert(Worker.run(w, "Fs.write(\"cosmic/b.tl\", Fs.read(\"free.tl\")!)!\nFs.remove(\"free.tl\")!\n",
    { cwd = dir, policy = open, seconds = 60 }))
  assert(copied["ok"] == true and Fs.read(dir .. "/cosmic/b.tl") == "x", shown(copied))
  -- Such an error of a path the grant reopened is not told as held.
  local other = assert(Worker.run(w, "error(\"cosmic/x.tl: Read-only file system\")\n", { cwd = dir, policy = open, seconds = 60 }))
  assert(other["ok"] == false and tostring(other["error"]):find("--grant", 1, true) == nil, shown(other))
  Worker.close(w)
end

--- With commands, a program a snippet or a command writes to its TMPDIR runs: the directory is the worker's own, in the
--- commands' home, and goes with it. One a dead agent left goes when a worker starts, and a live one's stays.
local function test_a_program_written_to_tmpdir_runs_and_its_directory_goes_with_the_worker()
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
  local code = "local Fs = require(\"cosmic.fs\")\n" ..
    "local made = assert(Fs.mkdtemp(\"t-\"))\n" ..
    "assert(Fs.write(made .. \"/p\", \"#!/bin/sh\\necho ran\\n\"))\n" ..
    "assert(Fs.chmod(made .. \"/p\", 0x1ed))\n" ..
    "local ran = Host.bash(made .. \"/p && printf %s \\\"$TMPDIR\\\"\")\n" ..
    "return ran.output\n"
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
    local answer = assert(Worker.run(w, "return require(\"cosmic.fs\").temp_dir()\n",
      { cwd = work, policy = policy, seconds = 60, commands = commands }))
    local at = answer["value"]
    assert(at is string and not Fs.within(at, home), shown(answer))
    Worker.close(w)
  end
  elsewhere(p, false)
  elsewhere(reading, true)
end
