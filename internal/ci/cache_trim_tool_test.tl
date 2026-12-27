local Child = require("cosmic.child")
local Env = require("cosmic.env")
local Fixture = require("internal.ci.fixture")
local Fs = require("cosmic.fs")
local Proc = require("cosmic.proc")
local Test = require("cosmic.test")

-- These tests start this program, which a worker on a sealed database does
-- not have whole.
Test.policy{
  profiles = { "cosmic", "system" },
  grants = {
    { path = "cmd/ci/", letters = "r" },
    { path = "internal/ci/", letters = "r" },
    { path = "o/bin", letters = "rx" },
  },
  timeout = 300,
}

local function test_wrapper_maintenance_does_not_build_a_broken_candidate(tmp: string)
  local project, candidate = tmp .. "/driver", tmp .. "/broken-candidate"
  assert(Fs.mkdirs(project))
  assert(Fs.mkdirs(candidate .. "/internal/build"))
  Fixture.driver_project(project)
  assert(Fs.write(candidate .. "/cosmic.tl", "invalid candidate source"))
  assert(Fs.write(candidate .. "/internal/build/boot.tl", "invalid bootstrap source"))
  local script = ([=[
local Compiles = require("internal.ci.compiles")
local Maps = require("internal.ci.maps")
local Seams = require("internal.ci.seams")
local sys = require("cosmic.sys")
assert(sys.chdir(%q))
local seams = Seams.calls()
local original = seams.env_all
seams.env_all = function(): {string:string}
  return Maps.with(original(), { COSMIC_TREE = %q })
end
for _ = 1, 2 do
  local command = Compiles.command({ "1" }, { COSMIC_BUILD_CACHE = %q })
  assert(command.code == 0 and command.err == "", command.err)
end
]=]):format(candidate, candidate .. "/does-not-exist", candidate .. "/missing/cache.db")
  assert(Fs.write(project .. "/check.tl", script))
  local result = assert(Child.run({ assert(Proc.executable()), project .. "/check.tl" },
    { timeout_ns = Child.FOREVER, cwd = project, env = Env.all(), stdout = "capture", stderr = "capture" }))
  assert(result.ok, (result.stdout or "") .. (result.stderr or ""))
  assert(assert(Fs.status(candidate .. "/o")).exists ~= true and assert(Fs.status(candidate .. "/missing")).exists ~= true)
end
