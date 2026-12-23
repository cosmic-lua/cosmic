--- What [`cosmic.fs`] does on a file system that takes no hard link: the checked core's fault point stands for one, so
--- this module requires `checked`.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local testing = require("internal.cosmic.testing")
local Test = require("cosmic.test")

Test.policy{ requires = { "checked" } }

local function test_write_new_makes_the_file_in_place_where_no_link_is_taken(tmp: string)
  local path = tmp .. "/key"
  testing.fail_at("link")
  assert(Fs.write_new(path, "secret", 0x180))
  assert(not testing.fail_at(), "the write never reached link")
  assert(Fs.read(path) == "secret")
  assert(assert(sys.stat(path)).mode & 0x1ff == 0x180)
  local entries = assert(sys.readdir(tmp))
  for name in pairs(entries) do
    assert(name == "key" or name == "." or name == "..", "left behind: " .. name)
  end
  -- The name is still never replaced.
  testing.fail_at("link")
  local again, why = Fs.write_new(path, "other")
  assert(not testing.fail_at(), "the write never reached link")
  assert(again == nil and why.errno == sys.EEXIST, tostring(why))
  assert(Fs.read(path) == "secret")
end
