--- [`Net.dial`] of a name whose IPv4 and IPv6 addresses a stand-in name
--- server answers at different times, as RFC 8305's Resolution Delay has
--- it.

local Clock = require("cosmic.clock")
local Dns = require("cosmic.dns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Test = require("cosmic.test")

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
              answers[1] = { name = question.name, type = question.type, class = Dns.IN, cache_flush = false, ttl = 60,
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
    assert(conn == nil and why.kind == "other" and
        why.message == "dial.example.test:" .. tostring(port) .. ": 127.0.0.1: Connection refused", tostring(why))
  end)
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
