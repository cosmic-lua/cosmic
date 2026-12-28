--- Skips a test when its run did not sandbox any worker. Test support.

local sys = require("cosmic.sys")
local confine = require("internal.build.confine")
local Test = require("cosmic.test")

local record sandboxed_fixture
end

--- Skips the running test ([`Test.skip`]) if the run output `text` shows that no worker was sandboxed. A host that
--- refuses nested sandboxes (such as running tests as root, or running inside an existing sandbox) cannot check this,
--- whereas CI's unprivileged runner nests them. A platform that does not sandbox workers has nothing to check.
function sandboxed_fixture.skip_if_unsandboxed(text: string)
  if text:find("; sandboxed", 1, true) then return end
  if assert(sys.uname()).sysname == "Linux" then
    Test.skip(confine.unsandboxed_reason(text), "nest")
  end
  Test.skip("this platform does not sandbox workers")
end

return sandboxed_fixture
