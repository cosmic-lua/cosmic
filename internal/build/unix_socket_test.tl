--- What a test that needs a unix socket does where its module declares no loopback address, as this one does not: it
--- fails. A skip would leave it unrun on every host.

local Test = require("cosmic.test")
local unix_socket = require("internal.build.unix_socket")

--- The filter of the worker is what refuses the socket.
Test.policy{ requires = { "sandbox" } }

local function test_a_module_that_declares_no_loopback_fails_and_is_not_skipped(tmp: string)
  local ok, why = pcall(unix_socket.skip_if_refused, tmp)
  assert(not ok and tostring(why):find("its module declares no `loopback`", 1, true) ~= nil, tostring(why))
end
