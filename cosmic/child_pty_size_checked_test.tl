--- A pty whose size cannot be set, which no kernel cosmic runs on refuses a
--- fresh one: the checked core's fault point "TIOCSWINSZ" stands for it, so
--- this module requires `checked`.

local Child = require("cosmic.child")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local testing = require("internal.cosmic.testing")

Test.policy{ profiles = { "cosmic" }, requires = { "checked" } }

--- The start fails saying which step did, and leaves no end of the pty
--- open.
local function test_a_pty_that_takes_no_size_fails_the_start()
  local probe = sys.openpty()
  if probe == nil then
    Test.skip("this host gives no pty")
    return
  end
  assert(sys.close(probe.master))
  assert(sys.close(probe.slave))
  local before = testing.open_descriptors()
  testing.fail_at("TIOCSWINSZ")
  local child, why = Child.start_on_pty({ "/bin/true" }, { timeout_ns = Child.FOREVER },
    { streams = { 1 }, rows = 24, columns = 80 })
  assert(not testing.fail_at(), "the start set no size")
  assert(child == nil and tostring(why):find("^child: pty size: ") ~= nil, tostring(why))
  assert(testing.open_descriptors() == before, "the refused start left a descriptor open")
end
