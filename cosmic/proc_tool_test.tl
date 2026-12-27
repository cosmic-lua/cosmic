--- The cases of cosmic/proc_test.tl about this very program: its path,
--- and the program it starts again or becomes. They declare `lua`
--- because they start this program, only to run a chunk.

local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Store = require("cosmic.store")
local sys = require("cosmic.sys")
local Fake = require("cosmic.fake")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.proc_tool_fake")
-- In the closure, so the program the startup benches run finds them.
local _json = require("cosmic.json")
local _http = require("cosmic.http")
local Test = require("cosmic.test")
local Clock = require("cosmic.clock")
local Bench = require("cosmic.bench")

--- The program itself, which its tests start to run a chunk (`lua`).
Test.policy{ profiles = { "cosmic" } }

--- The public wrapper and annotated syscall name the same directly executable
--- logical program. Native mode preserves the physical executable result;
--- portable coverage supplies the artifact result in internal/ci/fixtures/identity_test.tl.
local function test_executable_wraps_the_public_syscall()
  local direct = assert(sys.executable())
  local wrapped = assert(Proc.executable())
  assert(wrapped == direct)
  assert(wrapped:sub(1, 1) == "/")
end

--- A relaunched child is this exact program: the same core image and
--- runtime identity, the same logical artifact, reached without the
--- launcher, and its startup accepts the contract it is handed.
local function test_relaunch_starts_this_same_program(tmp: string)
  local relaunch = Test.relaunch()
  local again, _ = Proc.relaunch()
  assert(again == relaunch, "the relaunch description is kept")
  local chunk = 'local Proc = require("cosmic.proc") local Store = require("cosmic.store") ' ..
    'print(Store.meta("host_image"), Store.meta("runtime"), (assert(Proc.executable())))'
  local started = Test.cosmic({ "-e", chunk }, { env = Test.environment(), cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stderr))
  local expected = table.concat({ assert(Store.meta("host_image")),
    assert(Store.meta("runtime")), (assert(Proc.executable())) }, "\t") .. "\n"
  assert(r.stdout == expected, tostring(r.stdout) .. " ~= " .. expected)
end

--- A program this one becomes starts with SIGPIPE at its default, as a
--- child it spawns does, even when this one ignored it: exec hands on
--- an ignored signal, and a pipeline downstream of it would never end.
local function test_exec_hands_on_sigpipe_at_its_default(tmp: string)
  local _ = Test.relaunch()
  if not assert(Fs.status("/proc/self/status")).exists then
    Test.skip("this host has no /proc/self/status to ask")
    return
  end
  -- The case is a process that ignored SIGPIPE itself. One started with
  -- it already ignored hands that on, as its parent chose, and so does
  -- everything it starts: a runner that ignores SIGPIPE has no case here.
  local own = assert(assert(Fs.read("/proc/self/status")):match("SigIgn:%s*(%x+)"))
  local own_mask = math.tointeger(tonumber(own, 16)) or 0
  if (own_mask & (1 << (sys.SIGPIPE - 1))) ~= 0 then
    Test.skip("this runner ignores SIGPIPE, which everything it starts inherits")
  end
  -- The program it becomes, and the child it feeds: a fake, which
  -- starts with no descriptors and no environment handed it, and says
  -- which signals it arrived ignoring.
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.proc_tool_fake"))
  local chunk = [[
local Child = require("cosmic.child")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local probe = ...
if probe == nil then return 2 end
-- Feeding a child its input is what makes this process ignore
-- SIGPIPE, so a write to a child that has gone cannot end it.
local fed = assert(Child.start({ probe, "exit", "0" }, { timeout_ns = Child.FOREVER, input = "" }))
assert(fed:wait())
local own = assert(assert(Fs.read("/proc/self/status")):match("SigIgn:%s*(%x+)"))
assert((math.tointeger(tonumber(own, 16)) or 0) & ]] .. "(1 << " .. tostring(sys.SIGPIPE - 1) .. ")" .. [[ ~= 0, "SIGPIPE is not ignored")
local trouble = Proc.exec({ probe, "status-field", "SigIgn" }, { env = {} })
print(tostring(trouble))
require("cosmic.sys").exit(1)
]]
  local started = Test.cosmic({ "-e", chunk, probe }, { env = Test.environment(), cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stdout) .. tostring(r.stderr))
  local ignored = assert(assert(r.stdout):match("SigIgn:%s*(%x+)"), r.stdout)
  local mask = math.tointeger(tonumber(ignored, 16)) or 0
  assert((mask & (1 << (sys.SIGPIPE - 1))) == 0, "SIGPIPE arrived ignored: " .. ignored)
end

--- What the program a chunk becomes prints for its case `env-of FOO`: `exec` is
--- the [`Proc.exec`] call it makes, `outer` the variable the chunk's own
--- process has.
local function becomes(tmp: string, probe: string, exec: string): string
  local chunk = 'local Proc = require("cosmic.proc")\nlocal probe = ...\nif probe == nil then return 2 end\n' ..
    "local trouble = " .. exec .. "\nprint(tostring(trouble))\nrequire(\"cosmic.sys\").exit(1)\n"
  local env = Test.environment()
  env.FOO = "outer" -- checked: map_field
  local started = Test.cosmic({ "-e", chunk, probe }, { env = env, cwd = tmp,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.ok, tostring(r.stdout) .. tostring(r.stderr))
  return r.stdout or ""
end

--- `Proc.exec(argv, { env })` is `Child.start(argv, { timeout_ns = limit, env })`'s, with the
--- process replaced: argv[1] the program, `env` its whole environment
--- and, left out, this process's own.
local function test_exec_takes_argv_and_the_whole_environment(tmp: string)
  local _ = Test.relaunch()
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.proc_tool_fake"))
  local given = becomes(tmp, probe, 'Proc.exec({ probe, "env-of", "FOO" }, { env = { FOO = "given" } })')
  assert(given == "FOO=given\n", given)
  local replaced = becomes(tmp, probe, 'Proc.exec({ probe, "env-of", "FOO" }, { env = { OTHER = "x" } })')
  assert(replaced == "FOO unset\n", replaced)
  local inherited = becomes(tmp, probe, 'Proc.exec({ probe, "env-of", "FOO" })')
  assert(inherited == "FOO=outer\n", inherited)
  Test.raises(function() Proc.exec({}) end)
  local missing = tmp .. "/missing"
  local trouble = Proc.exec({ missing, "x" })
  assert(trouble.path == missing and tostring(trouble):find(missing .. ": ", 1, true) == 1, tostring(trouble))
end

--- A relaunched child's relaunch names the directory it was started in,
--- though it moved since.
local function test_the_relaunch_cwd_is_where_the_program_started(tmp: string)
  local _ = Test.relaunch()
  local chunk = "local Proc = require('cosmic.proc') assert(require('cosmic.sys').chdir('/')) " ..
    "print(assert(Proc.relaunch()).cwd)"
  local started = Test.cosmic({ "-e", chunk },
    { cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) })
  local r = assert(Child.run(started.argv, started.options))
  assert(r.code == 0, tostring(r.stderr))
  local real = assert(sys.realpath(tmp))
  assert(r.stdout == real .. "\n", r.stdout)
end

--- Benches. How long this program takes from its start to its exit, for an empty program and for ones that load a
--- module. `--against` compares two binaries on these, as each runs its own.
local function starting(b: Bench.B, snippet: string)
  local started = Test.cosmic({ "-e", snippet }, { env = Test.environment(), cwd = b.dir,
    stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) })
  b.reset()
  for _ = 1, b.n do
    local result = assert(Child.run(started.argv, started.options))
    assert(result.ok, tostring(result.stderr))
  end
end

local function bench_startup_empty_program(b: Bench.B) starting(b, "local _ = 1") end
local function bench_startup_requires_json(b: Bench.B)
  starting(b, 'local _ = require("cosmic.json")')
end
local function bench_startup_requires_http(b: Bench.B)
  starting(b, 'local _ = require("cosmic.http")')
end

--- [`Proc.color`] is of a terminal, and not where the environment asks for none.
local function test_color_is_for_a_terminal_that_wants_it()
  local probe, _ = sys.openpty()
  if probe == nil then
    Test.skip("this worker has no pty devices to open")
    return
  end
  assert(sys.close(probe.slave))
  assert(sys.close(probe.master))
  local chunk = 'print(require("cosmic.proc").color(1))'
  local function on_a_terminal(env: {string: string}): string
    local program = Test.cosmic({ "-e", chunk }, { env = env, timeout_ns = Child.FOREVER })
    local started = assert(Child.start_on_pty(program.argv, program.options, { streams = { 1 } }))
    local said = ""
    while true do
      -- Linux ends a terminal whose program is gone with EIO.
      local part, _ = sys.read(started.master, 4096)
      if part == nil or part == "" then break end
      said = said .. part
    end
    assert(sys.close(started.master))
    assert(started.child:wait())
    return said
  end
  assert(on_a_terminal({ TERM = "xterm" }) == "true\r\n")
  assert(on_a_terminal({ TERM = "xterm", NO_COLOR = "" }) == "true\r\n")
  assert(on_a_terminal({ TERM = "xterm", NO_COLOR = "1" }) == "false\r\n")
  assert(on_a_terminal({ TERM = "dumb" }) == "false\r\n")
  local piped = Test.cosmic({ "-e", chunk }, { env = { TERM = "xterm" }, stdout = "capture", timeout_ns = Child.FOREVER })
  local ran = assert(Child.run(piped.argv, piped.options))
  assert(ran.stdout == "false\n", ran.stdout)
end
