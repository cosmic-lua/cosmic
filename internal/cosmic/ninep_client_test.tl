--- Tests of [`./internal/cosmic/ninep_client.tl`]. cosmic/directory_test.tl and cosmic/fs/srv_test.tl have the files of a mount.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local ninep = require("internal.cosmic.ninep")
local ninep_client = require("internal.cosmic.ninep_client")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local function test_a_file_closed_during_a_send_waits_for_no_lost_connection()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local session = assert(ninep_client.over(assert(Net.connect(listener.address))))
    local far = assert(listener:accept())
    -- Nobody reads this, so the send is not done until the connection ends.
    local sending = Poll.spawn(function()
      local _ = session:send(function(tag: integer): string
        return ninep.encode(ninep.Twrite, tag, { 1, 0, ("x"):rep(64 << 20) })
      end)
    end)
    while session.sending == 0 do assert(Clock.sleep(Clock.ms(1))) end
    -- A coroutine cannot wait for the send, so the close is left to the task that sends.
    coroutine.wrap(function() session:clunk(1, true) end)()
    assert(session.overdue)
    assert(far:abort())
    assert(sending:join())
    assert(session.gone)
  end)
end
