--- Programs of the system that are started from a directory of a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")

Test.policy{
  profiles = { "system" },
  grants = { { path = "/bin/sh", letters = "r" } },
  requires = { "path:/bin/sh" },
}

local LONG <const> = Clock.seconds(30)

--- A program that has no volumes does not take another directory for the one it was to start in.
local function test_a_program_without_volumes_is_in_no_other_directory(tmp: string)
  local volume <close> = assert(Volume.memory())
  assert(volume:mount(tmp .. "/v"))
  local ran = assert(Child.run({ "/bin/sh", "-c", "echo x > made; echo said" },
    { cwd = tmp .. "/v", stdin = "null", stdout = "capture", stderr = "null", timeout_ns = LONG }))
  assert(ran.stdout == "said\n" and not assert(Fs.status(tmp .. "/v/made")).exists)
  local held, why = Child.run({ "/bin/sh", "-c", "echo x" }, { cwd = tmp .. "/v", policy = {}, stdin = "null", stdout = "null", timeout_ns = LONG })
  assert(held == nil and tostring(why):find("cwd is in a mounted volume", 1, true) ~= nil, tostring(why))
end
