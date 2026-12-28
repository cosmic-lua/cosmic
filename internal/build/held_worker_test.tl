--- What a worker a Landlock ruleset holds -- one whose module does not grant `nest` -- does with a start in a root of
--- its own, whose mounts the kernel refuses under the ruleset: the start is refused outright, naming the grant, and
--- fails the test however it took the refusal. Every process of the worker's learns of the hold from its environment
--- ([`confine.held_variable`]), which a child is given here to stand for it, the same on every host. This module grants no
--- `nest` itself, so its own worker, where it is sandboxed, is held in fact.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")
local confine = require("internal.build.confine")
local nested = require("internal.build.nested_test_fixture")
local root_fixture = require("internal.build.root_fixture")
local test_child = require("internal.build.test_child")

--- What these tests start is this very program; a ruleset holds a worker on Linux alone.
Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
  requires = { "os:linux" },
}

--- The line of what `ran` ended with, named `name`.
local function said(name: string, ran: confine.Ran): string
  if ran.ok then return name .. "=ok" end
  return name .. "=" .. tostring(ran.produced)
end

--- A start in a root, or with a /proc, of its own of the fake that is its first word: through a policy (and with
--- a policy's sandbox for the /proc), as a test's program makes one, in a
--- call that passes over the refusal; and raw, which no stand-in wraps, as a program the worker runs makes one.
test_child.register("held", function(args: {string}): integer
  local probe, tmp = args[1], args[2]
  if probe == nil or tmp == nil then return 2 end
  local process = require("internal.cosmic.process")
  print(said("policy", confine.call(function(...: any): any...
    local ran, _ = Child.run({ probe, "exit", "0" }, { timeout_ns = Child.FOREVER, cwd = tmp,
      policy = { isolate = { "file" }, grants = { { path = tmp, letters = "r" } } } })
    assert(ran == nil, "a process started in a root of its own")
  end, nil, { tmp })))
  -- The field a policy that isolates "proc" alone starts with that the core refuses, given by itself: a root caller's
  -- policy fails first here, as its user may not search the test's directory.
  print(said("proc", confine.call(function(...: any): any...
    local started, _ = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/", sandbox = { proc = true } })
    assert(started == nil, "a process started with a /proc of its own")
  end, nil, { tmp })))
  local pid, trouble, _ = process.spawn({ path = probe, argv = { probe, "exit", "0" }, cwd = "/",
    sandbox = { unveil = root_fixture.of{ reads = { probe } }, offline = true } })
  if pid ~= nil then local _, _ = process.waitpid(pid, false) end
  print("raw=" .. (if pid == nil then tostring(trouble) else "ran" end))
  return 0
end)

--- Runs the child "held" with the hold's variable set to `module`, and checks that each start is refused for it.
local function refused_in(tmp: string, module: string)
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake"))
  local env = Test.environment()
  env[confine.held_variable] = module
  local started = Test.cosmic(test_child.words(tmp, "internal.build.held_worker_test", "held", { probe, tmp }),
    { env = env, cwd = tmp, stdout = "capture", stderr = "stdout", timeout_ns = Clock.seconds(60) })
  local result = assert(Child.run(started.argv, started.options))
  local text = result.stdout or ""
  assert(result.code == 0, text)
  local refused = probe .. " cannot start in a root of its own: " .. module .. "'s worker is held by a Landlock " ..
    "ruleset, under which the kernel refuses every mount; declare the grant { calls = \"nest\" } in its Test.policy"
  for _, name in ipairs({ "policy", "proc", "raw" }) do
    local line = ("\n" .. text):match("\n" .. name .. "=([^\n]*)")
    assert(line == refused, name .. ": " .. text)
  end
end

local function test_a_worker_held_by_landlock_is_refused_a_root_of_its_own(tmp: string)
  refused_in(tmp, "suite.outer_test")
end

--- The runner marks a sandboxed worker with its module's name, so a child of one is refused in its name.
local function test_a_sandboxed_worker_is_marked_as_held(tmp: string)
  local held = Env.get(confine.held_variable)
  if held == nil then
    Test.skip("this worker is not sandboxed, so no ruleset holds it")
    return
  end
  refused_in(tmp, held)
end

--- A `cosmic test` started in a worker held by a ruleset, asked to sandbox its workers, refuses to.
local function test_a_run_started_in_a_held_worker_refuses_to_sandbox_its_workers(tmp: string)
  local root = tmp .. "/root"
  assert(Fs.mkdirs(root .. "/suite"))
  assert(Fs.write(root .. "/suite/plain_test.tl", "local function test_plain()\n  assert(true)\nend\n"))
  local ran = nested.run({}, { cwd = root, set = { COSMIC_VERDICT_CACHE = "0",
    [confine.held_variable] = "suite.outer_test" }, unset = { "COSMIC_TEST_SANDBOX" },
    timeout_ns = Clock.seconds(60) })
  local text = ran.text
  assert(not ran.result.ok and text:find("test: this run started inside suite.outer_test's worker, " ..
      "which is confined by a Landlock ruleset", 1, true) ~= nil and
      text:find("Declare the grant { calls = \"nest\" } in its Test.policy", 1, true) ~= nil, text)
end
