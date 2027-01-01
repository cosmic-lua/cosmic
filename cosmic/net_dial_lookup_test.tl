--- [`Net.dial`] of a name whose IPv4 and IPv6 addresses a stand-in name
--- server answers at different times, as RFC 8305's Resolution Delay has
--- it.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Signal = require("cosmic.signal")
local Stream = require("cosmic.stream")
local Testing = require("cosmic.clock.testing")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

Test.policy{ loopback = { "127.0.0.1" } }

--- What the server says of one type of a name.
local record Answer
  --- How long it waits first; -1 to say nothing.
  after_ns: integer
  rcode: integer
  address?: string
end

local SILENT <const>: Answer = { after_ns = -1, rcode = 0 }

--- Runs `body` in a run, with the options that ask a server which answers
--- any name's A with `four` and its AAAA with `six`.
local function with_server(four: Answer, six: Answer, body: function(resolve: Net.ResolveOptions))
  Poll.run(function()
    local server = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local port = assert(server.address.port)
    local serving = Poll.spawn(function()
      while true do
        local asked = server:receive()
        if asked == nil then return end
        local query = assert(Dns.decode(asked.data))
        local question = assert(query.questions[1])
        local answer = if question.type == Dns.A then four else six end
        if answer.after_ns >= 0 then
          Poll.spawn(function()
            local slept, _ = Clock.sleep(answer.after_ns)
            if not slept then return end
            local answers: mut {Dns.Record} = {}
            if answer.address ~= nil then
              answers[1] = { name = question.name, type = question.type, class = Dns.IN, cache_flush = false, ttl_seconds = 60,
                address = answer.address }
            end
            local reply: Dns.Message = { ...Dns.reply(query), authoritative = true, recursion_available = true,
              rcode = answer.rcode, answers = answers }
            local _, _ = server:send(assert(Dns.encode(reply)), asked.address)
          end)
        end
      end
    end)
    body({ servers = { { host = "127.0.0.1", port = port } } })
    serving:cancel()
    local _, _ = server:close()
  end)
end

--- A listener on 127.0.0.1, and its port.
local function live(): Net.Listener, integer
  local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = Clock.seconds(5) }))
  return listener, (assert(listener.address.port))
end

local function test_an_ipv6_lookup_that_stalls_costs_the_resolution_delay()
  with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, SILENT, function(resolve: Net.ResolveOptions)
    local listener, port = live()
    local _listener <close> = listener
    local began = Clock.monotonic_ns()
    local _conn <close> = assert(Net.dial("dial.example.test", port, { resolve = resolve, timeout_ns = Clock.seconds(20) }))
    local took = Clock.monotonic_ns() - began
    assert(took >= Clock.ms(50) and took < Clock.seconds(5), "the dial took " .. tostring(took // Clock.ms(1)) .. " ms")
  end)
end

--- An IPv6 answer is dialed at once, and the IPv4 one that comes while it
--- is tried, or after it has failed, joins the race. Nothing listens at
--- ::1, or this host has no IPv6.
local function test_an_address_that_comes_after_the_first_failed_is_tried()
  with_server({ after_ns = Clock.ms(100), rcode = 0, address = "127.0.0.1" }, { after_ns = 0, rcode = 0, address = "::1" },
    function(resolve: Net.ResolveOptions)
      local listener, port = live()
      local _listener <close> = listener
      local conn <close> = assert(Net.dial("dial.example.test", port, { resolve = resolve, timeout_ns = Clock.seconds(20) }))
      local peer = assert(conn:peer())
      assert(peer.host == "127.0.0.1", peer.host)
    end)
end

local function test_a_name_not_found_says_so()
  local none: Answer = { after_ns = 0, rcode = 3 }
  with_server(none, none, function(resolve: Net.ResolveOptions)
    local conn, why = Net.dial("dial.example.test", 80, { resolve = resolve, timeout_ns = Clock.seconds(20) })
    assert(conn == nil and why.kind == "other" and why.message == "dial.example.test:80: name not found", tostring(why))
  end)
end

local function test_a_lookup_no_server_answers_times_out()
  with_server(SILENT, SILENT, function(resolve: Net.ResolveOptions)
    local conn, why = Net.dial("dial.example.test", 80, { resolve = resolve, timeout_ns = Clock.ms(200) })
    assert(conn == nil and why.kind == "timeout" and why.message == "dial.example.test:80: " .. Poll.TIMEOUT, tostring(why))
  end)
end

--- The addresses found are why a dial failed, not the lookup of the other
--- family, which ran out of its own time.
local function test_the_addresses_found_say_why_the_dial_failed()
  with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, SILENT, function(resolve: Net.ResolveOptions)
    local listener, port = live()
    assert(listener:close())
    local asked: Net.ResolveOptions = { ...resolve, timeout_ns = Clock.ms(200) }
    local conn, why = Net.dial("dial.example.test", port, { resolve = asked, timeout_ns = Clock.seconds(20) })
    assert(conn == nil and why.errno == sys.ECONNREFUSED and
        why.message == "dial.example.test:" .. tostring(port) .. ": 127.0.0.1: Connection refused", tostring(why))
  end)
end

--- So they are at the dial's own deadline, the other lookup still open.
local function test_a_dial_refused_everywhere_says_so_at_its_deadline()
  local time <close> = Testing.hold()
  with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, SILENT, function(resolve: Net.ResolveOptions)
    local listener, port = live()
    assert(listener:close())
    local conn, why = Net.dial("dial.example.test", port, { resolve = resolve, timeout_ns = Clock.seconds(3) })
    assert(time:passed() >= Clock.seconds(3) and time:passed() < Clock.seconds(4), tostring(time:passed()))
    assert(conn == nil and why.errno == sys.ECONNREFUSED and
        why.message == "dial.example.test:" .. tostring(port) .. ": 127.0.0.1: Connection refused", tostring(why))
  end)
end

--- A handshake dropped at the only address found is the dial's failure,
--- whether the other family has no address or never answers.
--- The hello is read first: a close with bytes unread is a reset, which
--- the dial may meet in place of the end.
local function test_a_handshake_dropped_with_no_address_left_is_the_failure()
  local time <close> = Testing.hold()
  for _, six in ipairs({ { after_ns = Clock.ms(200), rcode = 0 }, SILENT }) do
    with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, six, function(resolve: Net.ResolveOptions)
      local listener, port = live()
      local dropping = Poll.spawn(function()
        local conn = listener:accept()
        if conn ~= nil then
          -- One TLS record: its header says how long the rest is.
          local header = assert(Stream.read_exact(conn, 5))
          assert(Stream.read_exact(conn, (string.unpack(">I2", header, 4))))
          assert(conn:close())
        end
      end)
      local client = assert(Tls.client({ verify = false }))
      local conn, why = Net.dial("dial.example.test", port, { resolve = resolve, tls = client, connect_ns = Clock.seconds(3),
        timeout_ns = Clock.seconds(20) })
      dropping:cancel()
      assert(listener:close())
      assert(conn == nil and why.kind == "other", tostring(why))
      assert(why.message:find("^dial%.example%.test:" .. tostring(port) .. ": tls: ") ~= nil and
          why.message:find("; $") == nil and why.message:find(Poll.TIMEOUT, 1, true) == nil, why.message)
    end)
  end
  assert(time:passed() < Clock.seconds(5), tostring(time:passed()))
end

--- A cancel ends a dial that has only its lookup to wait for, and so does
--- a signal caught outside a run.
local function test_a_dial_in_its_lookup_is_cancelled_or_interrupted()
  with_server(SILENT, SILENT, function(resolve: Net.ResolveOptions)
    local kind = ""
    local dialing = Poll.spawn(function()
      local conn, why = Net.dial("dial.example.test", 80, { resolve = resolve })
      if why ~= nil then kind = why.kind end
      if conn ~= nil then assert(conn:close()) end
    end)
    assert(Clock.sleep(Clock.ms(20)))
    dialing:cancel()
    local _, _ = dialing:join()
    assert(kind == "cancelled", kind)
  end)
  local silent = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  local servers: {Net.Endpoint} = { { host = "127.0.0.1", port = assert(silent.address.port) } }
  local guard = assert(Signal.guard())
  assert(sys.kill(sys.getpid(), sys.SIGINT))
  local conn, why = Net.dial("dial.example.test", 80, { resolve = { servers = servers } })
  assert(assert(guard:release()) == sys.SIGINT)
  assert(conn == nil and why.kind == "cancelled" and why.message == "dial.example.test:80: interrupted", tostring(why))
  local _, _ = silent:close()
end

--- A lookup's options that cannot be taken raise at the dial's caller.
local function test_bad_lookup_options_raise_at_the_caller()
  local none: {Net.Endpoint} = {}
  local bad: {Net.ResolveOptions} = { { timeout_ns = -1 }, { servers = none }, { servers = none, complete = true } }
  for _, resolve in ipairs(bad) do
    local ok, err = pcall(function()
      local _conn, _why = Net.dial("dial.example.test", 80, { resolve = resolve })
    end)
    assert(not ok and tostring(err):find("net_dial_lookup_test", 1, true) ~= nil, tostring(err))
  end
end

--- A complete lookup that no server answers for one family in time says which, and that it timed out.
local function test_a_complete_lookup_that_times_out_is_of_kind_timeout()
  with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, SILENT, function(resolve: Net.ResolveOptions)
    local found, why = Net.resolve("dial.example.test", { ...resolve, complete = true, timeout_ns = Clock.ms(200) })
    assert(found == nil and why.kind == "timeout" and why.errno == 0, tostring(why))
  end)
end

--- A lookup of a server that refuses keeps the errno. The server is port 1, which the system gives to no socket that
--- asks for any port. The lookup's own socket could get a port that was closed here, and then it waits for itself.
local function test_a_refused_lookup_keeps_its_errno()
  local servers: {Net.Endpoint} = { { host = "127.0.0.1", port = 1 } }
  local found, why = Net.resolve("dial.example.test", { servers = servers, timeout_ns = Clock.seconds(20) })
  assert(found == nil and why.kind == "system" and why.errno == sys.ECONNREFUSED, tostring(why))
  local records, unread = Net.lookup("dial.example.test", 33, { servers = servers, timeout_ns = Clock.seconds(20) })
  assert(records == nil and unread.errno == sys.ECONNREFUSED, tostring(unread))
  -- A dial says no errno: it would read as the host's own refusal.
  for _, complete in ipairs({ false, true }) do
    local conn, lost = Net.dial("dial.example.test", 80, { resolve = { servers = servers, complete = complete },
      timeout_ns = Clock.seconds(20) })
    assert(conn == nil and lost.kind == "other" and lost.errno == 0, tostring(lost))
    assert(lost.message:find("^dial%.example%.test:80: the name server could not be queried %(.*Connection refused%)$") ~= nil, tostring(lost))
  end
end

--- A host that is no name is not the name server's fault.
local function test_a_malformed_name_is_not_the_name_servers_fault()
  for _, complete in ipairs({ false, true }) do
    local conn, why = Net.dial("a..b", 80, { resolve = { complete = complete }, timeout_ns = Clock.seconds(20) })
    assert(conn == nil and why.errno == 0 and why.message:find("Invalid argument", 1, true) ~= nil, tostring(why))
    assert(why.message:find("name server", 1, true) == nil, tostring(why))
  end
end

--- A server that is no address is named as the fault, not the host.
local function test_a_server_that_is_no_address_is_named()
  local servers: {Net.Endpoint} = { { host = "localhost", port = 53 } }
  local conn, why = Net.dial("example.test", 80, { resolve = { servers = servers } })
  assert(conn == nil and why.errno == 0, tostring(why))
  assert(why.message:find("opts.resolve.servers", 1, true) ~= nil, tostring(why))
end

--- A complete lookup is waited for whole, and one family's failure is the
--- dial's.
local function test_a_complete_lookup_is_waited_for()
  with_server({ after_ns = 0, rcode = 0, address = "127.0.0.1" }, { after_ns = 0, rcode = 2 },
    function(resolve: Net.ResolveOptions)
      local asked: Net.ResolveOptions = { ...resolve, complete = true }
      local conn, why = Net.dial("dial.example.test", 80, { resolve = asked, timeout_ns = Clock.seconds(20) })
      assert(conn == nil and why.message:find("dial.example.test:80: the IPv6 lookup: ", 1, true) == 1, tostring(why))
    end)
end
