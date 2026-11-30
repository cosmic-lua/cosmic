--- Which step of a sandbox's setup a failed `spawn` names (its fourth
--- result), and that a failure of anything else names none. The start is
--- made from a worker a Landlock ruleset and a promises filter hold
--- without `nest`, whose kernel refuses the namespace a sandbox of its own
--- needs: on a host with no such hold the tests skip.

local Fake = require("cosmic.fake")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
-- Required, so the fake's main is of this test's closure.
local _fake = require("build.confine_fake")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" } },
}

--- A fake program built under `tmp`: a static executable the start can name.
local function probe_in(tmp: string): string
  return (assert(Fake.build(tmp .. "/fake", "build.confine_fake")))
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
  local pid, trouble, errno, stage = process.spawn(probe, { probe, "exit", "0" }, {}, "/", nil, nil,
    nil, false, nil, { offline = true })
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
  local pid, _, errno, stage = process.spawn(tmp .. "/no-such-program", { "x" }, {}, "/", nil, nil,
    nil, false)
  assert(pid == nil and errno == sys.ENOENT, tostring(errno))
  assert(stage == nil, tostring(stage))
end

--- A program a sandboxed start names relative is the one beneath the
--- directory the child starts in, as an exec after the change of
--- directory finds it, not one beneath this process's directory.
local function test_a_relative_program_is_found_from_the_childs_directory(tmp: string)
  local process = require("cosmic.internal.process")
  local probe = probe_in(tmp)
  local directory, name = probe:match("^(.*)/([^/]+)$")
  assert(directory ~= nil and name ~= nil, probe)
  local pid, trouble, errno = process.spawn("./" .. name, { name, "exit", "0" }, {}, directory, nil, nil,
    nil, false, nil, { offline = true })
  if pid == nil then
    if errno == sys.EPERM or errno == sys.EACCES or errno == sys.ENOSYS or errno == sys.EINVAL then
      Test.skip("this worker is held by nothing that refuses a namespace", "sandbox")
    end
    error(tostring(trouble))
  end
  local status = assert(process.waitpid(pid, false))
  assert(status.code == 0, "the program did not run")
end
