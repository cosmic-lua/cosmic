--- [`Fs.dir`]'s writes against I/O failures the checked core's fault
--- points make. Another core has no fault points, so this module requires
--- `checked`.

local Fs = require("cosmic.fs")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" } }

--- A write or a rename that fails leaves the file as it was, and no
--- temporary file beside it.
local function test_a_failed_write_leaves_no_temporary_file(tmp: string)
  local d <close> = assert(Fs.dir((assert(sys.realpath(tmp)))))
  assert(d:write("a", "before"))
  for _, point in ipairs({ "write", "renameat" }) do
    testing.fail_at(point)
    local wrote, why = d:write("a", "after")
    assert(not testing.fail_at(), point .. " was never reached")
    assert(wrote == nil and why.errno == sys.ENOSPC, tostring(why))
    assert(table.concat(assert(Fs.list(tmp)), " ") == "a", point .. " left a file")
    assert(d:read("a") == "before", point)
  end
end
