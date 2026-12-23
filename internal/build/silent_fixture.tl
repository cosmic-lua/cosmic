--- A TCP address that does not answer a connect, for the tests of what
--- waits for one.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

local record silent_fixture
end

--- Closes what `held` holds.
function silent_fixture.close_all(held: {function()})
  for _, close in ipairs(held) do
    close()
  end
end

--- A listener at 127.0.0.1 whose backlog is full, no one accepting, so
--- that a connection to it gets no reply, as Linux leaves one; `held`
--- gets the closers of what it opened. Skips where the kernel resets
--- such a connection instead (macOS).
function silent_fixture.silent_or_skip(held: mut {function()}): Net.Address
  if assert(sys.uname()).sysname ~= "Linux" then
    Test.skip("only Linux leaves a connection past a full backlog unanswered")
  end
  local server = assert(Net.listen(Net.tcp("127.0.0.1", 0), { backlog = 1 }))
  held[#held + 1] = function() assert(server:close()) end
  for _ = 1, 16 do
    local conn, why = Net.connect(server.address, { timeout_ns = Clock.ms(50) })
    if conn == nil then
      if why.message:find(Poll.TIMEOUT, 1, true) ~= nil then return server.address end
      break
    end
    held[#held + 1] = function() local _, _ = conn:close() end
  end
  silent_fixture.close_all(held)
  Test.skip("this kernel answers a connection past a full backlog (tcp_abort_on_overflow, say)")
  return server.address
end

return silent_fixture
