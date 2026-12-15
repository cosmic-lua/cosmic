--- A sandboxed start that names its program relative finds it from the
--- directory the child starts in, as an exec after the change of
--- directory does, not from this process's directory. The worker may nest,
--- so its start can make the sandbox's namespaces: on a host that refuses
--- them the test skips.

local Fake = require("cosmic.fake")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
-- Required, so the fake's main is of this test's closure.
local _fake = require("internal.build.confine_fake")

Test.policy{
  profiles = { "cosmic" },
  grants = { { path = "o/bin", letters = "rx" }, { calls = "nest" } },
}

--- A program a sandboxed start names relative is the one beneath the
--- directory the child starts in, as an exec after the change of
--- directory finds it, not one beneath this process's directory.
local function test_a_relative_program_is_found_from_the_childs_directory(tmp: string)
  local process = require("internal.cosmic.process")
  local probe = assert(Fake.build(tmp .. "/fake", "internal.build.confine_fake"))
  local directory, name = probe:match("^(.*)/([^/]+)$")
  assert(directory ~= nil and name ~= nil, probe)
  local pid, trouble, errno = process.spawn({ path = "./" .. name, argv = { name, "exit", "0" },
    environment = {}, cwd = directory, sandbox = { offline = true } })
  if pid == nil then
    if errno == sys.EPERM or errno == sys.EACCES or errno == sys.ENOSYS or errno == sys.EINVAL then
      Test.skip("this worker is held by nothing that refuses a namespace", "sandbox")
    end
    error(tostring(trouble))
  end
  local status = assert(process.waitpid(pid, false))
  assert(status.code == 0, "the program did not run")
end
