--- The skip of a test whose own run sandboxed no worker. Test support.

local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local Test = require("cosmic.test")

local record sandboxed_fixture
end

--- Ends the running test as skipped ([`Test.skip`]) where a run that said `text` sandboxed no worker. A host that
--- refuses a worker's workers a sandbox of their own -- one running the tests as root, this test's run confined in a
--- sandbox already -- checks nothing here (CI's unprivileged runner nests them), and a platform that sandboxes no
--- worker has none to check.
function sandboxed_fixture.skip_if_unsandboxed(text: string)
  if text:find("; sandboxed", 1, true) then return end
  if assert(sys.uname()).sysname == "Linux" then
    Test.skip(confine.unsandboxed_reason(text), "nest")
  end
  Test.skip("this platform does not sandbox workers")
end

return sandboxed_fixture
