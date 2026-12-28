--- Programs of the system that are started from a directory of a [`cosmic.volume`].

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local Volume = require("cosmic.volume")
local _ = require("internal.build.volume_child_fake")
local _ = require("internal.build.volume_locked_fake")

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

--- A system program that starts several cosmic ones: the first reads the keys, and to the next the volume is locked.
local function test_a_program_that_was_not_given_the_key_finds_the_volume_locked(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_child_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/first.db", { key = ("k"):rep(32) }))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(Fs.write(tmp .. "/longer", ("not a key "):rep(20)))
  local function run(script: string, cwd: string): Child.Result
    return assert(Child.run({ "/bin/sh", "-c", script, program, tmp }, { input = "text", cwd = cwd, stdout = "capture", stderr = "capture", timeout_ns = Clock.seconds(30) }))
  end
  local ran = run('"$0" "$1/v/one" && "$0" && ! "$0" "$1/v/two"', tmp)
  assert(ran.ok and ran.stderr!:find("v/two: Permission denied", 1, true) ~= nil, ran.stderr)
  assert(Fs.read(tmp .. "/v/one") == "text" and Fs.read(tmp .. "/v/two") == nil)
  -- With the descriptor closed, or another file, and in a directory of the volume.
  for _, before in ipairs({ "exec 3<&-", 'exec 3<"$1/longer"' }) do
    local other = run(before .. '; "$0" && ! "$0" "$1/v/two"', tmp .. "/v/d")
    assert(other.ok and other.stderr!:find("v/two: Permission denied", 1, true) ~= nil, other.stderr)
  end
end

--- It starts, starts none in the directory that the locked one hides, and mounts the volume there once it has the key.
local function test_a_volume_beneath_a_locked_one_stops_no_program(tmp: string)
  local program = assert(Fake.build(tmp .. "/bin", "internal.build.volume_locked_fake"))
  local volume <close> = assert(Volume.open(tmp .. "/first.db", { key = ("k"):rep(32) }))
  local beneath <close> = assert(Volume.open(tmp .. "/second.db"))
  assert(Fs.mkdirs(tmp .. "/v"))
  assert(volume:mount(tmp .. "/v"))
  assert(Fs.mkdirs(tmp .. "/v/d"))
  assert(beneath:mount(tmp .. "/v/d/in"))
  assert(Fs.write(tmp .. "/v/word", "kept"))
  local ran = assert(Child.run({ "/bin/sh", "-c", 'exec 3<&-; "$0" "$1"', program, tmp }, { stdin = "null", cwd = tmp, stdout = "capture", stderr = "capture", timeout_ns = LONG }))
  assert(ran.stdout == "locked\nno start in it\nkept\nin a child kept\n", tostring(ran.stdout) .. tostring(ran.stderr))
end
