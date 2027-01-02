--- The resolver against name servers of the test's own: how it goes from one to the next, and what it takes for a
--- response. cosmic/net_resolve_tool_test.tl and cosmic/net_lookup_test.tl have what it returns.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Dns = require("cosmic.dns")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Resolver = require("internal.cosmic.resolver")
local ResolverConfig = require("internal.cosmic.resolver_config")
local ResolverQuestion = require("internal.cosmic.resolver_question")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

--- What a server sends for `query`, over TCP or UDP, in order; none is silence.
local type Answers = function(query: Dns.Message, tcp: boolean): {string}

--- Runs `body` with a server that answers as `answers` says, over UDP and TCP at one port.
local function with_server(answers: Answers, body: function(server: Net.Endpoint))
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local port = assert(listener.address.port)
    local datagrams = assert(Net.datagram(Net.udp("127.0.0.1", port)))
    local over_udp = Poll.spawn(function()
      while true do
        local asked = datagrams:receive()
        if asked == nil then return end
        for _, answer in ipairs(answers(assert(Dns.decode(asked.data)), false)) do
          local _, _ = datagrams:send(answer, asked.address)
        end
      end
    end)
    local over_tcp = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        -- A query is one write, and short, so one read has it whole.
        local data = conn:read()
        if type(data) == "string" then
          for _, answer in ipairs(answers(assert(Dns.decode(data:sub(3))), true)) do
            -- In two pieces, the length cut in half.
            local whole = string.pack(">s2", answer)
            assert(conn:write(whole:sub(1, 1)))
            assert(Clock.sleep(Clock.ms(5)))
            assert(conn:write(whole:sub(2)))
          end
        end
        assert(conn:close())
      end
    end)
    body({ host = "127.0.0.1", port = port })
    over_udp:cancel()
    over_tcp:cancel()
    assert(datagrams:close())
    assert(listener:close())
  end)
end

--- The response to `query` that gives its name the IPv4 address `address`, or none, with `rcode`.
local function reply(query: Dns.Message, address?: string, rcode?: integer): string
  local question = assert(query.questions[1])
  local answers: mut {Dns.Record} = {}
  if address ~= nil and question.type == Dns.A then
    answers[1] = { name = question.name:upper(), type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 1,
      address = address }
  end
  return (assert(Dns.encode({ ...Dns.reply(query), rcode = rcode or 0, answers = answers })))
end

--- What a lookup of `box.test` finds with `servers`, or why nothing.
local function looked_up(servers: {Net.Endpoint}, timeout_ns: integer): string
  local found, why = Resolver.addresses("box.test", { servers = servers, timeout_ns = timeout_ns, hosts = "/dev/null" })
  if found == nil then return why.message end
  local out: mut {string} = {}
  for i, resolved in ipairs(found) do
    out[i] = resolved.address
  end
  return table.concat(out, " ")
end

local function test_a_response_cut_short_is_asked_for_over_tcp()
  local function answers(query: Dns.Message, tcp: boolean): {string}
    if tcp then return { reply(query, "192.0.2.1") } end
    -- The truncation bit, over a body cut inside a record: it is not read.
    local cut = reply(query, "192.0.2.9")
    return { cut:sub(1, 2) .. string.char(cut:byte(3)! | 2) .. cut:sub(4, 20) }
  end
  with_server(answers, function(server: Net.Endpoint)
    assert(looked_up({ server }, Clock.seconds(20)) == "192.0.2.1")
  end)
end

--- Another identifier, another question or a query is no response: what is passed over does not end the lookup.
local function test_what_does_not_answer_the_question_is_passed_over()
  local function answers(query: Dns.Message, _: boolean): {string}
    local question = assert(query.questions[1])
    local real = reply(query, "192.0.2.1")
    return {
      "", "x",
      reply({ ...query, id = query.id ~ 1 }, "192.0.2.2"),
      reply({ ...query, questions = { { ...question, name = "bax.test" } } }, "192.0.2.3"),
      reply({ ...query, questions = { { ...question, type = Dns.MX } } }, "192.0.2.4"),
      assert(Dns.encode(query)),
      real,
    }
  end
  with_server(answers, function(server: Net.Endpoint)
    assert(looked_up({ server }, Clock.seconds(20)) == "192.0.2.1")
  end)
end

--- One who guesses at the identifier has 16 tries, and then the server is asked over TCP.
local function test_a_flood_of_guesses_sends_the_question_over_tcp()
  local function answers(query: Dns.Message, tcp: boolean): {string}
    if tcp then return { reply(query, "192.0.2.1") } end
    local out: mut {string} = {}
    for i = 1, 40 do
      out[i] = reply({ ...query, id = (query.id + i) & 0xffff }, "192.0.2.6")
    end
    local late = reply(query, "192.0.2.7")
    out[#out + 1] = late
    return out
  end
  with_server(answers, function(server: Net.Endpoint)
    assert(looked_up({ server }, Clock.seconds(20)) == "192.0.2.1")
  end)
end

--- Datagrams that never stop end the lookup at its limit, and other tasks go on meanwhile.
local function test_a_flood_of_datagrams_holds_nobody()
  Poll.run(function()
    local socket = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
    local turns = 0
    local flood = Poll.spawn(function()
      local asked = socket:receive()
      if asked == nil then return end
      local junk = ("\0"):rep(60000)
      while true do
        turns = turns + 1
        local _, _ = socket:send(junk, asked.address)
        if not Clock.sleep(0) then return end
      end
    end)
    local began = Clock.monotonic_ns()
    local said = looked_up({ { host = "127.0.0.1", port = assert(socket.address.port) } }, Clock.ms(300))
    assert(said == Poll.TIMEOUT or said == "Connection refused", said)
    assert(Clock.monotonic_ns() - began < Clock.seconds(3))
    assert(turns > 1, tostring(turns))
    flood:cancel()
    assert(socket:close())
  end)
end

--- A server that is not there, one that failed and one that sends nonsense cost no wait: the next is asked at once.
local function test_a_server_that_fails_gives_way_to_the_next()
  -- Below the ports the kernel chooses: a query's own socket that was given the port it asks would hear itself, and wait.
  local nobody: Net.Endpoint = { host = "127.0.0.1", port = 9 }
  for _, bad in ipairs({ "failed", "nonsense" }) do
    with_server(function(query: Dns.Message, _: boolean): {string}
      if bad == "failed" then return { reply(query, nil, 2) } end
      return { reply(query, "192.0.2.5"):sub(1, -2) }
    end, function(failing: Net.Endpoint)
      local datagrams = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
      local serving = Poll.spawn(function()
        while true do
          local asked = datagrams:receive()
          if asked == nil then return end
          assert(datagrams:send(reply(assert(Dns.decode(asked.data)), "192.0.2.1"), asked.address))
        end
      end)
      local began = Clock.monotonic_ns()
      local good: Net.Endpoint = { host = "127.0.0.1", port = assert(datagrams.address.port) }
      assert(looked_up({ nobody, failing, good }, Clock.seconds(30)) == "192.0.2.1", bad)
      assert(Clock.monotonic_ns() - began < Clock.seconds(2), bad)
      serving:cancel()
      assert(datagrams:close())
    end)
  end
end

--- Runs `body` with a server that never answers, over UDP alone.
local function with_silence(body: function(silent: Net.Endpoint))
  local socket = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  body({ host = "127.0.0.1", port = assert(socket.address.port) })
  assert(socket:close())
end

--- A server that cuts its response short and is then silent over TCP has no more than its share of the time.
local function test_a_server_silent_over_tcp_gives_way_to_the_next()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  -- Its backlog takes the connection, and nobody reads the query.
  local mute = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(mute.address.port)
  local cutting = assert(Net.datagram(Net.udp("127.0.0.1", port)))
  with_server(function(query: Dns.Message, _: boolean): {string}
    return { reply(query, "192.0.2.1") }
  end, function(good: Net.Endpoint)
    local serving = Poll.spawn(function()
      while true do
        local asked = cutting:receive()
        if asked == nil then return end
        local cut = { ...Dns.reply(assert(Dns.decode(asked.data))), truncated = true }
        assert(cutting:send(assert(Dns.encode(cut)), asked.address))
      end
    end)
    assert(looked_up({ { host = "127.0.0.1", port = port }, good }, Clock.ms(1500)) == "192.0.2.1")
    serving:cancel()
  end)
  assert(mute:close())
  assert(cutting:close())
end

--- A server that answers with a header alone, whose code says it could not read the query or will not answer it.
local function test_an_error_without_the_question_ends_the_try()
  with_server(function(query: Dns.Message, _: boolean): {string}
    return { string.pack(">I2I2I2I2I2I2", query.id, 0x8001, 0, 0, 0, 0) }
  end, function(server: Net.Endpoint)
    local began = Clock.monotonic_ns()
    assert(looked_up({ server }, Clock.seconds(30)) == "name server failed")
    assert(Clock.monotonic_ns() - began < Clock.seconds(5))
  end)
end

--- A server that cannot be asked at all costs the next no wait, though one asked before it is still silent.
local function test_a_server_that_cannot_be_reached_gives_way_at_once()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  with_silence(function(silent: Net.Endpoint)
    with_server(function(query: Dns.Message, _: boolean): {string}
      return { reply(query, "192.0.2.1") }
    end, function(good: Net.Endpoint)
      local unreachable: Net.Endpoint = { host = "fe80::1", port = 53, interface = "nosuch0" }
      local began = Clock.monotonic_ns()
      assert(looked_up({ silent, unreachable, good }, Clock.seconds(30)) == "192.0.2.1")
      assert(Clock.monotonic_ns() - began < Clock.ms(3500))
    end)
  end)
end

--- A config that says so (`use-vc`) has every query sent over TCP.
local function test_a_config_of_tcp_asks_over_tcp_alone()
  local datagrams = 0
  with_server(function(query: Dns.Message, tcp: boolean): {string}
    if not tcp then datagrams = datagrams + 1 end
    return { reply(query, "192.0.2.1") }
  end, function(server: Net.Endpoint)
    local config = { ...ResolverConfig.plain({ server }), tcp = true }
    local question <close> = ResolverQuestion.new("box.test", Dns.A, config, Clock.deadline(Clock.seconds(20)))
    question:step({})
    while not question.done do
      local fds, events: mut {integer}, mut {integer} = {}, {}
      question:watch(fds, events)
      local ready = assert(Poll.wait_any(fds, events, Clock.seconds(20)))
      question:step({ [fds[1]!] = ready[1]! })
    end
    assert(assert(question.message).answers[1]!.address == "192.0.2.1")
  end)
  assert(datagrams == 0, tostring(datagrams))
end

--- A silent server has a while before the next is asked, and what it says late still counts.
local function test_a_late_answer_of_a_silent_server_counts()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local silent = assert(Net.datagram(Net.udp("127.0.0.1", 0)))
  local queries: mut {integer: integer} = {}
  Poll.run(function()
    local serving = Poll.spawn(function()
      local first: string? = nil
      while true do
        local asked = silent:receive()
        if asked == nil then return end
        local query = assert(Dns.decode(asked.data))
        local kind = assert(query.questions[1]).type
        queries[kind] = (queries[kind] or 0) + 1
        if kind == Dns.AAAA then
          assert(silent:send(reply(query), asked.address))
        elseif first == nil then
          first = asked.data
          local address = asked.address
          Poll.spawn(function()
            assert(Clock.sleep(Clock.ms(900)))
            assert(silent:send(reply(query, "192.0.2.1"), address))
          end)
        end
      end
    end)
    assert(looked_up({ { host = "127.0.0.1", port = assert(silent.address.port) } }, Clock.ms(1500)) == "192.0.2.1")
    serving:cancel()
  end)
  assert(silent:close())
  assert(queries[Dns.A] == 2 and queries[Dns.AAAA] == 1, tostring(queries[Dns.A]))
end

--- An alias leads to the addresses of the name it names, round a ring of aliases to none, and an address of another
--- name is not the name's.
local function test_addresses_are_the_names_or_its_aliases()
  local function answered(records: {Dns.Record}): string
    local said = ""
    with_server(function(query: Dns.Message, _: boolean): {string}
      return { (assert(Dns.encode({ ...Dns.reply(query), answers = records }))) }
    end, function(server: Net.Endpoint) said = looked_up({ server }, Clock.seconds(20)) end)
    return said
  end
  local function alias(name: string, target: string): Dns.Record
    return { name = name, type = Dns.CNAME, class = Dns.IN, cache_flush = false, ttl_seconds = 1, target = target }
  end
  local function address(name: string): Dns.Record
    return { name = name, type = Dns.A, class = Dns.IN, cache_flush = false, ttl_seconds = 1, address = "192.0.2.1" }
  end
  assert(answered({ address("c.test"), alias("b.test", "C.test"), alias("box.test", "b.test") }) == "192.0.2.1")
  assert(answered({ alias("box.test", "b.test"), alias("b.test", "box.test") }) == "name has no address")
  assert(answered({ address("other.test") }) == "name has no address")
end

--- A name of this host or of Tor's is asked of no server.
local function test_localhost_and_onion_ask_no_server()
  local servers: {Net.Endpoint} = { { host = "127.0.0.1", port = 9 } }
  for _, name in ipairs({ "localhost", "LocalHost.", "a.localhost" }) do
    local found = assert(Resolver.addresses(name, { servers = servers, hosts = "/dev/null" }))
    assert(#found == 2 and found[1]!.address == "127.0.0.1" and found[2]!.address == "::1", name)
  end
  local found, why = Resolver.addresses("a.onion", { servers = servers })
  assert(found == nil and why.message == "name not found")
end
