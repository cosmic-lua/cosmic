--- What a test that needs a unix socket does where its module declares no loopback address, as this one does not: it
--- fails. A skip would leave it unrun on every host.

local Env = require("cosmic.env")
local Test = require("cosmic.test")
local confine = require("internal.build.confine")
local unix_socket = require("internal.build.unix_socket")

Test.policy{}

local function test_a_module_that_declares_no_loopback_fails_and_is_not_skipped(tmp: string)
  if Env.get(confine.held_variable) == nil then
    Test.skip("a worker that is not sandboxed has no filter to refuse a socket", "sandbox")
  end
  local ok, why = pcall(unix_socket.skip_if_refused, tmp)
  assert(not ok and tostring(why):find("its module declares no `loopback`", 1, true) ~= nil, tostring(why))
end
