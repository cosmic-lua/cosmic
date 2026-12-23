--- TLS over a stack's connections: [`Net.Conn`]'s `start_tls` and
--- `serve_tls` on two stacks joined back to back, the session's records
--- carried by the stacks' TCP. The fixtures are testdata/tls's; its
--- README says how they were made.

local Clock = require("cosmic.clock")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } } }

local certs = TlsFixture.certs

--- A client that trusts testdata/tls's CA alone.
local function trusting(): Tls.Client
  return (assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem") })))
end

--- Two stacks, each sending to the other.
local function pair(): Netstack.Stack, Netstack.Stack
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({
    addresses = { "100.64.0.1" },
    output = function(packet: string) assert(b):input(packet) end,
  }))
  local made_b = assert(Netstack.new({
    addresses = { "100.64.0.2" },
    output = function(packet: string) assert(a):input(packet) end,
  }))
  a, b = made_a, made_b
  return made_a, made_b
end

--- Runs `server` on each connection to port 443 of b, and `client` with
--- a connection a dialed to it, in one run; closes both stacks after.
local function over_stacks(server: function(conn: Net.Conn), client: function(conn: Net.Conn))
  local a, b = pair()
  Poll.run(function()
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local listener <close> = assert(b:listen(443))
    local served = Poll.spawn(function()
      local conn <close> = assert(listener:accept(Clock.seconds(10)))
      conn:set_timeout(Clock.seconds(10))
      server(conn)
    end)
    do
      local conn <close> = assert(a:dial("100.64.0.2", 443, { timeout_ns = Clock.seconds(10) }))
      client(conn)
    end
    assert(served:join(Clock.seconds(10)))
    a:close()
    b:close()
  end)
end

local function test_a_session_runs_over_a_stack_connection_both_ways()
  local big = string.rep("0123456789abcdef", 64 * 1024)
  local seen: mut {string} = {}
  over_stacks(function(conn: Net.Conn)
    assert(conn:serve_tls(certs()))
    local info = assert(conn:tls())
    local line = info.version .. " " .. tostring(info.server_name)
    seen[#seen + 1] = line
    local got = assert(Stream.read_exact(conn, #big))
    assert(got == big, tostring(#got))
    assert(conn:write("back " .. got))
    -- The client's close_notify ends what it sends.
    local ended, why = conn:read()
    assert(ended == false, tostring(why))
  end, function(conn: Net.Conn)
    assert(conn:start_tls(trusting(), "localhost"))
    local info = assert(conn:tls())
    local peer = assert(info.peer)
    assert(info.version == "TLSv1.3" and peer.verified, info.version)
    assert(conn:write(big))
    local back = assert(Stream.read_exact(conn, 5 + #big))
    assert(back == "back " .. big, tostring(#back))
    assert(conn:shutdown("write"))
  end)
  assert(table.concat(seen, ",") == "TLSv1.3 localhost", table.concat(seen, ","))
end

local function test_a_name_the_certificate_does_not_hold_is_refused()
  local said: mut {string} = {}
  over_stacks(function(conn: Net.Conn)
    local ok, why = conn:serve_tls(certs())
    -- The client's alert came over the stack, and says why.
    local line = tostring(ok) .. ": " .. why
    said[#said + 1] = line
  end, function(conn: Net.Conn)
    local ok, why = conn:start_tls(trusting(), "elsewhere.test")
    assert(not ok and why:find("is not trusted", 1, true) ~= nil, why)
    local data, again = conn:read()
    assert(data == nil and tostring(again) == why, tostring(again))
    local wrote, still = conn:write("x")
    assert(not wrote and tostring(still) == why, tostring(still))
    Test.raises(function() local _, _ = conn:start_tls(trusting(), "localhost") end, "already over TLS")
  end)
  assert(#said == 1 and said[1]:find("false", 1, true) == 1 and said[1]:find("alert", 1, true) ~= nil,
    table.concat(said, ","))
end

--- A handshake refused before it starts leaves no session for the calls
--- after it to go through: they fail, and send nothing in the clear.
local function test_a_connection_tls_could_not_start_on_sends_nothing_after()
  local read: string | false = false
  over_stacks(function(conn: Net.Conn)
    local got, why = conn:read()
    if got == nil then error(tostring(why)) end
    read = got
  end, function(conn: Net.Conn)
    -- A client that verifies, given no name to verify against.
    local ok, refused = conn:start_tls(trusting())
    assert(not ok and refused:find("needs a server name", 1, true) ~= nil, refused)
    local wrote, why = conn:write("secret")
    assert(not wrote and tostring(why) == refused, tostring(why))
    local data, again = conn:read()
    assert(data == nil and tostring(again) == refused, tostring(again))
  end)
  assert(read == false, "the peer read what went out in the clear")
end

--- The same of a server whose certificates do not load.
local function test_a_connection_whose_certificates_do_not_load_sends_nothing_after()
  local read: string | false = false
  over_stacks(function(conn: Net.Conn)
    local bad = Tls.certs(Tls.static({ { cert = "no certificate", key = "no key" } }))
    local ok, refused = conn:serve_tls(bad)
    assert(not ok)
    local wrote, why = conn:write("secret")
    assert(not wrote and tostring(why) == refused, tostring(why))
  end, function(conn: Net.Conn)
    local got, why = conn:read()
    if got == nil then error(tostring(why)) end
    read = got
  end)
  assert(read == false, "the peer read what went out in the clear")
end

local function test_a_shutdown_right_after_a_large_write_ends_cleanly()
  local big = string.rep("0123456789abcdef", 64 * 1024)
  over_stacks(function(conn: Net.Conn)
    assert(conn:serve_tls(certs()))
    local got = assert(Stream.read_exact(conn, #big))
    assert(got == big, tostring(#got))
    -- The close_notify came whole after the records, though the send
    -- buffer was full when the shutdown asked for it.
    local ended, why = conn:read()
    assert(ended == false, tostring(why))
  end, function(conn: Net.Conn)
    assert(conn:start_tls(trusting(), "localhost"))
    assert(conn:write(big))
    assert(conn:shutdown("write"))
  end)
end

--- A read cancelled in the same turn as the peer writes takes nothing,
--- and the next read gets it all.
local function test_a_read_cancelled_as_its_record_comes_leaves_it()
  local task: Poll.Task? = nil
  over_stacks(function(conn: Net.Conn)
    assert(conn:serve_tls(certs()))
    local reading = Poll.spawn(function()
      local got, why = conn:read()
      assert(got == nil and why.kind == "cancelled", "a cancelled read took " .. tostring(got))
    end)
    task = reading
    assert(reading:join(Clock.seconds(10)))
    local got, why = conn:read()
    assert(got == "hello", tostring(got) .. ": " .. tostring(why))
  end, function(conn: Net.Conn)
    assert(conn:start_tls(trusting(), "localhost"))
    while task == nil do assert(Clock.sleep(Clock.ms(1))) end
    -- The reader is waiting by now.
    assert(Clock.sleep(Clock.ms(5)))
    assert(conn:write("hello"))
    assert(task):cancel()
    assert(conn:shutdown("write"))
    local _, _ = conn:read()
  end)
end

local function test_a_dialed_connections_timeout_bounds_its_handshake()
  local a, b = pair()
  Poll.run(function()
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local listener <close> = assert(b:listen(443))
    local silent = Poll.spawn(function()
      local conn <close> = assert(listener:accept(Clock.seconds(10)))
      local _, _ = Clock.sleep(0)
      -- It never answers, and ends once the client has.
      local _, _ = conn:wait_gone(Clock.seconds(10))
    end)
    local started = Clock.monotonic_ns()
    do
      local conn <close> = assert(a:dial("100.64.0.2", 443, { timeout_ns = Clock.ms(300) }))
      local ok, why = conn:start_tls(trusting(), "localhost")
      assert(not ok and why:find("timed out", 1, true) ~= nil, why)
    end
    local took = Clock.monotonic_ns() - started
    assert(took < Clock.seconds(5), tostring(took))
    assert(silent:join(Clock.seconds(10)))
    a:close()
    b:close()
  end)
end

local function test_writes_of_two_tasks_go_out_whole()
  local lines = 200
  over_stacks(function(conn: Net.Conn)
    assert(conn:serve_tls(certs()))
    local count = { a = 0, b = 0 }
    local reader = Stream.lines(conn)
    for _ = 1, 2 * lines do
      local line, why = reader:read()
      assert(line ~= nil and line ~= false, tostring(why))
      local who = line:sub(1, 1)
      assert(line == who .. string.rep("x", 3000), tostring(#line))
      if who == "a" then count.a = count.a + 1 else count.b = count.b + 1 end
    end
    assert(count.a == lines and count.b == lines, tostring(count.a) .. " " .. tostring(count.b))
  end, function(conn: Net.Conn)
    assert(conn:start_tls(trusting(), "localhost"))
    local function writer(who: string): Poll.Task
      return Poll.spawn(function()
        for _ = 1, lines do
          assert(conn:write(who .. string.rep("x", 3000) .. "\n"))
        end
      end)
    end
    local one, two = writer("a"), writer("b")
    assert(one:join(Clock.seconds(10)))
    assert(two:join(Clock.seconds(10)))
  end)
end

-- In the clear: a stack joined back to back answers within the push,
-- and a write that waited for the wake that came then waited for ever.
local function test_a_write_past_the_send_buffer_goes_whole_when_acks_come_at_once()
  local big = string.rep("0123456789abcdef", 64 * 1024)
  over_stacks(function(conn: Net.Conn)
    local got = assert(Stream.read_exact(conn, #big))
    assert(got == big)
  end, function(conn: Net.Conn)
    assert(conn:write(big))
  end)
end

--- Net.serve serves a stack's listener of `listening` over TLS where
--- `tls` is given, the handshake at the connection's first read.
local function test_net_serve_serves_a_stack_listener_over_tls()
  local a, b = pair()
  local said: mut {string} = {}
  assert(Net.serve{
    listeners = {},
    listening = { assert(b:listen(443)) },
    tls = certs(),
    timeout_ns = Clock.seconds(10),
    on_error = function(trouble: string) said[#said + 1] = trouble end,
    serve = function(conn: Net.Conn)
      local line, _ = conn:read()
      local info = conn:tls()
      local _, _ = conn:write(tostring(line) .. " " .. (if info ~= nil then info.version else "clear" end))
    end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function() a:run() end)
      Poll.spawn(function() b:run() end)
      Poll.spawn(function()
        local conn <close> = assert(a:dial("100.64.0.2", 443, { timeout_ns = Clock.seconds(10) }))
        assert(conn:start_tls(trusting(), "localhost"))
        assert(conn:write("hi"))
        local back, why = conn:read()
        local line = if back ~= nil then tostring(back) else tostring(why) end
        said[#said + 1] = line
        server:stop()
        a:close()
        b:close()
      end)
    end,
  })
  assert(table.concat(said, ",") == "hi TLSv1.3", table.concat(said, ","))
end
