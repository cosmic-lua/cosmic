--- Holds what of [`Directory.bind`] needs more of a test's policy: that a program under a policy starts after it, in the
--- system's directory of the name that `cwd` gives, and that [`cosmic.watch`] tells of a union.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local _ = require("internal.build.directory_bind_fake")

Test.policy{ profiles = { "system" }, grants = { { calls = "nest" } } }

local function test_a_program_under_a_policy_starts_in_a_bound_directory(tmp: string)
  local at = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(at .. "/a/in"))
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_bind_fake"))
  local ran = assert(Child.run({
    program, "bind", at .. "/a", at .. "/b", "held", at .. "/b/in", at .. "/a",
  }, { stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  assert(ran.stdout == at .. "/a/in\n", ran.stdout! .. ran.stderr!)
end

--- A change in each directory of a union ends a wait, and so does a name that comes and hides another.
local function test_a_union_is_watched(tmp: string)
  local at = assert(sys.realpath(tmp))
  assert(Fs.mkdirs(at .. "/a/in"))
  assert(Fs.write(at .. "/a/in/g", "in a"))
  assert(Fs.mkdirs(at .. "/own"))
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.directory_bind_fake"))
  local words: mut {string} = { program, "join", "b", at .. "/own", at .. "/a" }
  for _, one in ipairs({ { "/a", "echo x > own/n" }, { "/a", "echo x > a/n" }, { "/a", "rm own/n" }, { "/a/in/g", "mkdir own/in" }, { "/a/none", "echo > own/none" } }) do
    for _, word in ipairs({ "watch", at .. one[1]!, "cd " .. at .. "; " .. one[2]! }) do
      words[#words + 1] = word
    end
  end
  for _, word in ipairs({ "start", "/bin/pwd", "cat", at .. "/a/in/g" }) do
    words[#words + 1] = word
  end
  local ran = assert(Child.run(words, { cwd = at, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(60) }))
  local wanted = ("changed\n"):rep(5) .. at .. "\n\n" .. at .. "/a/in/g: No such file or directory\n"
  assert(ran.stdout == wanted, ran.stdout! .. ran.stderr!)
end
