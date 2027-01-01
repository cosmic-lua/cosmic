--- Holds that a program under a policy starts after [`Directory.bind`], in the system's directory of the name that `cwd` gives.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.directory_bind_fake")

Test.policy{ profiles = { "system" } }

local function test_a_program_under_a_policy_starts_in_a_bound_directory(tmp: string)
  local at = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(at .. "/a/in"))
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_bind_fake"))
  local ran = assert(Child.run({
    program, "bind", at .. "/a", at .. "/b", "held", at .. "/b/in", at .. "/a",
  }, { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  assert(ran.stdout == at .. "/a/in\n", ran.stdout! .. ran.stderr!)
end
