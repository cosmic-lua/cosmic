--- What a test that needs a unix socket does where its module declares no loopback address, as this one does not: it
--- fails. A skip would leave it unrun on every host.

local unix_socket = require("internal.build.unix_socket")

local function test_a_module_that_declares_no_loopback_fails_and_is_not_skipped(tmp: string)
  local refused = unix_socket.refusal(tmp)
  local ok, why = pcall(unix_socket.skip_if_refused, tmp)
  if refused == nil then
    -- A run whose workers are not sandboxed makes the socket.
    assert(ok, tostring(why))
  else
    assert(not ok and tostring(why):find("cannot make a unix socket: Operation not permitted", 1, true) ~= nil, tostring(why))
  end
end
