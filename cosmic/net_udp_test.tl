--- [`Net.datagram`]: a UDP socket keeps each datagram whole and says
--- where it came from, and its waits end as every wait of
--- [`cosmic.net`] does.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")
local sys = require("cosmic.sys")

Test.policy{ loopback = { "127.0.0.1" } }

local function bound(): Net.Datagram
  return (assert(Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) })))
end

local function test_a_socket_at_port_zero_names_the_port_it_has()
  local socket <close> = bound()
  local address = socket.address
  assert(address.kind == "udp" and address.host == "127.0.0.1", address.host)
  assert(assert(address.port) > 0)
end

local function test_each_datagram_arrives_whole_with_its_sender()
  local receiver <close> = bound()
  local sender <close> = bound()
  for _, data in ipairs({ "one", "", string.rep("x", 9000), "four\0five" }) do
    assert(sender:send(data, receiver.address))
  end
  -- Whole, each once, in whatever order: UDP promises none.
  local waiting: mut {string: boolean} = { one = true, [""] = true, [string.rep("x", 9000)] = true,
    ["four\0five"] = true }
  for _ = 1, 4 do
    local packet = assert(receiver:receive())
    assert(waiting[packet.data] == true, "a datagram of " .. tostring(#packet.data) .. " bytes")
    waiting[packet.data] = nil
    assert(packet.address.kind == "udp" and packet.address.host == "127.0.0.1")
    assert(packet.address.port == sender.address.port)
  end
  local none, why = receiver:receive(0)
  assert(none == nil and why.kind == "timeout", why)
end

local function test_a_packet_given_to_receive_is_filled_and_returned()
  local receiver <close> = bound()
  local sender <close> = bound()
  assert(sender:send("one", receiver.address))
  local into = assert(receiver:receive())
  local address = into.address
  assert(sender:send("two", receiver.address))
  local packet = assert(receiver:receive(nil, into))
  assert(rawequal(packet, into) and rawequal(packet.address, address))
  assert(packet.data == "two" and address.port == sender.address.port)
  local none, why = receiver:receive(0, into)
  assert(none == nil and why.kind == "timeout" and into.data == "two", why)
end

local function test_receive_waits_no_longer_than_its_timeout()
  local socket <close> = bound()
  local started = Clock.monotonic_ns()
  local packet, why = socket:receive(Clock.ms(20))
  assert(packet == nil and why.kind == "timeout", why)
  assert(Clock.monotonic_ns() - started < Clock.seconds(4))
  socket:set_timeout(Clock.ms(20))
  local again, again_why = socket:receive()
  assert(again == nil and again_why.kind == "timeout", again_why)
  local now, now_why = socket:receive(0)
  assert(now == nil and now_why.kind == "timeout", now_why)
end

local function test_a_closed_socket_refuses_and_closes_again()
  local socket = bound()
  local to = socket.address
  assert(socket:close())
  assert(socket:close())
  local sent, send_why = socket:send("x", to)
  assert(not sent and send_why.kind == "closed" and send_why.message == "net: the socket is closed", send_why)
  local packet, receive_why = socket:receive()
  assert(packet == nil and receive_why.message == "net: the socket is closed", receive_why)
end

local function test_a_socket_of_a_close_local_is_closed_with_its_scope()
  local function port_of(): integer
    local held <close> = bound()
    return assert(held.address.port)
  end
  -- The port is free again, which it is not while the socket is open.
  local again <close> = assert(Net.datagram(Net.udp("127.0.0.1", port_of())))
  assert(again.address.port ~= 0)
end

local function test_closing_ends_a_task_waiting_to_receive()
  Poll.run(function()
    local socket = bound()
    socket:set_timeout(nil)
    local why = ""
    local waiter = Poll.spawn(function()
      local _, trouble = socket:receive()
      why = if trouble ~= nil then trouble.message else "" end
    end)
    assert(Clock.sleep(Clock.ms(10)))
    assert(socket:close())
    assert(waiter:join(Clock.seconds(5)))
    assert(why == "net: the socket is closed", why)
  end)
end

local function test_tasks_exchange_datagrams_through_a_run()
  Poll.run(function()
    local server <close> = bound()
    local client <close> = bound()
    local echo = Poll.spawn(function()
      local packet = assert(server:receive())
      assert(server:send(packet.data:upper(), packet.address))
    end)
    assert(client:send("ping", server.address))
    local packet = assert(client:receive())
    assert(packet.data == "PING" and packet.address.port == server.address.port)
    assert(echo:join())
  end)
end

local function test_send_waits_no_longer_than_the_socket_does_once_it_is_set()
  local socket <close> = bound()
  socket:set_timeout(Clock.ms(20))
  assert(socket:send("x", socket.address))
  local packet = assert(socket:receive())
  assert(packet.data == "x" and packet.address.port == socket.address.port)
end

local function test_a_name_is_refused_not_looked_up()
  for _, host in ipairs({ "localhost", "2130706433", "0x7f.0.0.1", "127.1", "127.0.0.1\0evil" }) do
    local socket, why = Net.datagram(Net.udp(host, 0))
    assert(socket == nil and tostring(why):find("not a numeric IPv4 or IPv6 address", 1, true) ~= nil, host .. ": " .. tostring(why))
  end
  local sender <close> = bound()
  local sent, send_why = sender:send("x", Net.udp("localhost", 9))
  assert(not sent and send_why.message:find("not a numeric IPv4 or IPv6 address", 1, true) ~= nil, send_why)
end

local function test_a_port_in_use_is_refused()
  local first <close> = bound()
  local second, why = Net.datagram(Net.udp("127.0.0.1", assert(first.address.port)))
  assert(second == nil and tostring(why):find("^127%.0%.0%.1:%d+: Address in use") ~= nil, why)
end

--- A port that a socket of each family has: with `ipv6_only`, "::" leaves IPv4 to the other.
local function test_an_ipv6_only_socket_leaves_the_port_to_an_ipv4_one()
  local four <close> = assert(Net.datagram(Net.udp("0.0.0.0", 0), { timeout_ns = Clock.seconds(5) }))
  local port = four.address.port!
  local six, why = Net.datagram(Net.udp("::", port), { ipv6_only = true, timeout_ns = 0 })
  if six == nil then
    -- A host with no IPv6 refuses any port of it.
    local any = Net.datagram(Net.udp("::", 0))
    if any == nil then Test.skip("this host binds no IPv6 socket: " .. tostring(why)) end
    error(tostring(why))
  end
  local out <close> = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  assert(out:send("hi", Net.udp("127.0.0.1", port)))
  assert(assert(four:receive()).data == "hi")
  assert(six:receive() == nil)
  assert(six:close())
end

local function test_what_is_no_datagram_raises()
  local socket <close> = bound()
  Test.raises(function() local _, _ = Net.datagram(Net.tcp("127.0.0.1", 0)) end, "net: address must be a udp address")
  Test.raises(function() local _, _ = Net.datagram(Net.udp("127.0.0.1", 65536)) end, "net: address must be a udp address")
  Test.raises(function() local _, _ = socket:send("x", Net.tcp("127.0.0.1", 9)) end, "net: a datagram is sent to a udp address")
  Test.raises(function() local _, _ = socket:send("x", Net.udp("127.0.0.1", -1)) end, "net: a datagram is sent to a udp address")
  -- A stream's calls refuse a datagram's address.
  Test.raises(function() local _, _ = Net.listen(Net.udp("127.0.0.1", 0)) end, "from Net.unix or Net.tcp")
  Test.raises(function() local _, _ = Net.connect(Net.udp("127.0.0.1", 9)) end, "from Net.unix or Net.tcp")
  Test.raises(function() local _, _ = socket:send(string.rep("x", 65536), socket.address) end, "at most 65535 bytes")
  Test.raises(function() local _, _ = Net.datagram(Net.udp("127.0.0.1", 0), { timeout_ns = -1 }) end, "timeout_ns")
  Test.raises(function() local _, _ = socket:receive(-1) end, "timeout_ns")
end

--- A failure of the system keeps its errno: a port in use, and a descriptor that is no listening socket.
local function test_a_refused_socket_keeps_the_errno()
  local socket <close> = bound()
  local taken, why = Net.datagram(socket.address)
  assert(taken == nil and why.kind == "system" and sys.errno_name(why.errno) == "EADDRINUSE", tostring(why))
  assert(tostring(why):find("^127%.0%.0%.1:%d+: Address in use$") ~= nil, tostring(why))
  local listener, refused = Net.listener_from(socket.fd)
  assert(listener == nil and refused.kind == "system" and refused.errno ~= 0, tostring(refused))
end

--- A datagram past 65535 bytes raises, and one the system refuses (to
--- the broadcast address, which a socket must be let send to) fails at
--- once: a send that waited and tried again would spin until the
--- runner's timeout ends the test.
local function test_a_datagram_too_large_raises_and_one_refused_fails_at_once()
  local sender <close> = bound()
  Test.raises(function() local _, _ = sender:send(string.rep("x", 65536), sender.address) end, "at most 65535 bytes")
  local none, why = sender:send("x", Net.udp("255.255.255.255", 9))
  assert(none == nil and why.kind == "system" and why.errno == sys.EACCES, tostring(why))
end

--- Lookups one after another in a run, each against a server that answers at once: each lookup closes its own
--- socket, and the next opens one under the same number, which the run's wait finds ready (each lookup takes well
--- under its 4 s limit, where a wait on the closed socket's file would sit out a retry).
local function test_lookups_one_after_another_in_a_run_each_answer_at_once()
  local took: mut {integer} = {}
  Poll.run(function()
    local server = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local port = assert(server.address.port)
    local answers = Poll.spawn(function()
      while true do
        local asked = server:receive()
        if asked == nil then return end
        local d = asked.data
        local _, _ = server:send(d:sub(1, 2) .. "\x81\x83" .. d:sub(5, 6) .. "\0\0\0\0\0\0" .. d:sub(13), asked.address)
      end
    end)
    for i = 1, 5 do
      local started = Clock.monotonic_ns()
      local _, _ = Net.resolve("nothing" .. tostring(i) .. ".test",
        { servers = { { host = "127.0.0.1", port = port } }, timeout_ns = Clock.seconds(4) })
      local ended = Clock.monotonic_ns()
      took[#took + 1] = ended - started
    end
    answers:cancel()
    local _, _ = server:close()
  end)
  for i, ns in ipairs(took) do
    assert(ns < Clock.ms(1500), "lookup " .. tostring(i) .. " took " .. tostring(ns // 1000000) .. " ms")
  end
end

--- A cancelled task's receive fails though a datagram is queued, which it
--- leaves for the next call.
local function test_a_cancelled_tasks_receive_leaves_a_queued_datagram()
  local receiver <close> = bound()
  local sender <close> = bound()
  assert(sender:send("queued", receiver.address))
  assert(Poll.readable(receiver.fd, Clock.seconds(5)))
  local kind = ""
  Poll.run(function()
    local task = Poll.spawn(function()
      local slept, _ = Clock.sleep(Clock.seconds(5))
      assert(not slept)
      local packet, why = receiver:receive()
      assert(packet == nil, "a cancelled task took a datagram")
      kind = why.kind
    end)
    assert(Clock.sleep(0))
    task:cancel()
    assert(task:join())
  end)
  assert(kind == "cancelled", kind)
  assert(assert(receiver:receive(0)).data == "queued")
end

--- So does one whose wait has ended, but that is cancelled before it goes on.
local function test_a_receive_cancelled_as_its_datagram_comes_leaves_it()
  local receiver <close> = bound()
  local sender <close> = bound()
  local kind = ""
  Poll.run(function()
    -- Waits first, so the datagram wakes it first, in the same turn.
    local reading: Poll.Task?
    local cancelling = Poll.spawn(function()
      assert(Poll.readable(receiver.fd, Clock.seconds(5)))
      assert(reading):cancel()
    end)
    assert(Clock.sleep(0))
    local waiting = Poll.spawn(function()
      local packet, why = receiver:receive()
      assert(packet == nil, "a cancelled task took a datagram")
      kind = why.kind
    end)
    reading = waiting
    assert(Clock.sleep(0))
    assert(sender:send("queued", receiver.address))
    assert(cancelling:join())
    assert(waiting:join())
  end)
  assert(kind == "cancelled", kind)
  assert(assert(receiver:receive(0)).data == "queued")
end

--- A task that always has a datagram queued gives the others a turn, so
--- one of them can cancel it.
local function test_a_receive_that_never_waits_can_be_cancelled()
  local socket <close> = bound()
  assert(socket:send("again", socket.address))
  local kind = ""
  Poll.run(function()
    local busy = Poll.spawn(function()
      local began = Clock.monotonic_ns()
      while Clock.monotonic_ns() - began < Clock.seconds(5) do
        local packet, why = socket:receive()
        if packet == nil then
          kind = why.kind
          return
        end
        assert(socket:send(packet.data, socket.address))
      end
    end)
    assert(Clock.sleep(Clock.ms(1)))
    busy:cancel()
    assert(busy:join())
  end)
  assert(kind == "cancelled", kind)
end
