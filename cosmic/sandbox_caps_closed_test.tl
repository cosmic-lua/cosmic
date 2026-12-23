--- A cap holds a directory that this process cannot enter, being another
--- user's: a file of it may have another name in a directory granted
--- ([`Sandbox.caps_unreached`]), so a grant that writes a file there with a
--- name that is not found is refused. Only root can make another user's
--- directory, so CI runs this in .github/scripts/root-tests.sh alone.

local Child = require("cosmic.child")
local Clock = require("cosmic.clock")
local Fake = require("cosmic.fake")
local Fs = require("cosmic.fs")
local Test = require("cosmic.test")
local searchable = require("internal.build.searchable")
local sys = require("cosmic.sys")
-- Required, so the fake's main is of the test's closure.
local _ = require("internal.build.caps_closed_fake")

Test.policy{
  profiles = { "system" },
  grants = { { path = "/usr/bin/setpriv", letters = "r" } },
  env = { "TMPDIR" },
  requires = { "root", "path:/usr/bin/setpriv" },
}

--- The user that asks, who is not the closed directory's owner.
local OTHER <const> = "4242"

local function test_a_grant_that_may_hold_a_name_of_a_file_in_a_closed_capped_directory_is_refused(tmp: string)
  searchable.open(tmp)
  local base = assert(sys.realpath(tmp))
  local fake = assert(Fake.build(base .. "/fake", "internal.build.caps_closed_fake"))
  for _, dir in ipairs({ "held/shut", "linked", "paired", "apart" }) do
    assert(Fs.mkdirs(base .. "/" .. dir))
    searchable.open(base .. "/" .. dir)
  end
  -- One name in the closed directory and one in a directory granted.
  assert(Fs.write(base .. "/held/shut/file", "kept"))
  assert(sys.link(base .. "/held/shut/file", base .. "/linked/file"))
  -- Both names in one directory granted, or one in each of two.
  assert(Fs.write(base .. "/paired/one", "pair"))
  assert(sys.link(base .. "/paired/one", base .. "/paired/two"))
  assert(Fs.write(base .. "/paired/three", "split"))
  assert(sys.link(base .. "/paired/three", base .. "/apart/three"))
  assert(sys.chmod(base .. "/held/shut", 448)) -- 0700
  local function asked(...: string): string
    local result = assert(Child.run({ "/usr/bin/setpriv", "--reuid", OTHER, "--regid", OTHER, "--clear-groups", "--",
      fake, base, ... }, { timeout_ns = Clock.seconds(20), stdout = "capture", stderr = "stdout" }))
    local out = result.stdout or ""
    assert(result.code == 0, tostring(result.code) .. ": " .. out)
    return out
  end
  local shut = "a cap holds " .. base .. "/held/shut, which cannot be read"
  local directory = asked(base .. "/linked")
  assert(directory:find("reaches " .. base .. "/linked/file, a file with 2 names, and " .. shut, 1, true) ~= nil, directory)
  local file = asked(base .. "/linked/file")
  assert(file:find(shut, 1, true) ~= nil, file)
  local half = asked(base .. "/apart")
  assert(half:find(shut, 1, true) ~= nil, half)
  -- Every name of each file is found, so none is left to lie in the closed directory.
  local whole = asked(base .. "/paired", base .. "/apart")
  assert(whole == "held\n", whole)
end
