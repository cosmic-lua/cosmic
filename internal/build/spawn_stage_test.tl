--- Which step of a sandbox's setup a failed `spawn` names (its fourth
--- result), and that a failure of anything else names none. The start is
--- made from a worker a Landlock ruleset and a promises filter hold
--- without `nest`, whose kernel refuses the namespace a sandbox of its own
--- needs: on a host with no such hold the tests skip.

local Fake = require("cosmic.fake")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
}

--- A fake program built under `tmp`: a static executable the start can name.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake")))
end

--- A start with a sandbox that a held worker may not make fails in the
--- namespaces' step, which the fourth result names, with the errno the
--- kernel gave it.
local function test_a_refused_namespace_names_its_step(tmp: string)
  if assert(sys.uname()).sysname ~= "Linux" then
    Test.skip("only Linux builds a sandbox's namespaces in steps")
  end
  local process = require("cosmic.internal.process")
  local probe = probe_in(tmp)
  local pid, trouble, errno, stage = process.spawn({ path = probe, argv = { probe, "exit", "0" },
    environment = {}, cwd = "/", sandbox = { offline = true } })
  if pid ~= nil then
    assert(process.waitpid(pid, false))
    Test.skip("this worker is held by nothing that refuses a namespace", "sandbox")
  end
  assert(stage == "namespace" or stage == "root", tostring(stage) .. ": " .. tostring(trouble))
  assert(errno == sys.EPERM or errno == sys.EACCES or errno == sys.ENOSYS or errno == sys.EINVAL, trouble)
end

--- A failure that is not the sandbox's names no step: a program that is
--- not there fails at the start's own opens, a start with no sandbox
--- has none to build.
local function test_a_failure_of_the_program_names_no_step(tmp: string)
  local process = require("cosmic.internal.process")
  local pid, _, errno, stage = process.spawn({ path = tmp .. "/no-such-program", argv = { "x" },
    environment = {}, cwd = "/" })
  assert(pid == nil and errno == sys.ENOENT, tostring(errno))
  assert(stage == nil, tostring(stage))
end
