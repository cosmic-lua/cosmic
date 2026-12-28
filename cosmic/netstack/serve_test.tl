--- cosmic's HTTP server over a stack's listener, and an HTTP client
--- ([`cosmic.http.message`]) over a stack's dialed connection: two stacks
--- joined back to back, each packet one hands out given straight to the
--- other's `input`, in a run of [`Poll.run`] whose tasks wait on them.

local Clock = require("cosmic.clock")
local Dev = require("cosmic.web.dev")
local Failure = require("cosmic.failure")
local Message = require("cosmic.http.message")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Tailscale = require("cosmic.tailscale")
local sys = require("cosmic.sys")
local Test = require("cosmic.test")
local Web = require("cosmic.web")
local NetstackFixture = require("internal.build.netstack_fixture")
local WebSinkFixture = require("internal.build.web_sink_fixture")

Test.policy{ loopback = { "127.0.0.1" } }

--- The response to `request` sent over `conn`, read whole.
local function exchange(conn: Net.Conn, request: Message.RequestParts): Message.Response
  assert(conn:write(assert(Message.format_request(request))))
  local reader = Message.response_reader()
  while true do
    local chunk, why = conn:read()
    assert(chunk ~= nil, tostring(why))
    local read = if chunk == false then reader:finish() else reader:feed(chunk) end
    if read.status == "done" then return assert(read.response) end
    assert(read.status == "more", read.reason)
  end
end

local function test_the_http_server_serves_over_a_stack_listener()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(80))
  local seen: mut {string} = {}
  local said: mut {string} = {}
  local big = string.rep("0123456789abcdef", 64 * 1024)
  assert(Server.serve({
    listening = { listener },
    handle = function(req: Server.Request): Server.Reply
      local peer = assert(req.peer)
      local line = peer.host! .. " " .. req.path
      seen[#seen + 1] = line
      if req.path == "/big" then return { status = 200, body = big } end
      return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = "hello " .. req.path }
    end,
    on_error = function(trouble: string) said[#said + 1] = trouble end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local address = assert(addresses[1])
      assert(address.host == "100.64.0.2" and address.port == 80, address.host)
      Poll.spawn(function() a:run() end)
      Poll.spawn(function() b:run() end)
      Poll.spawn(function()
        local conn <close> = assert(a:dial("100.64.0.2", 80, { timeout_ns = Clock.seconds(10) }))
        local first = exchange(conn, { method = "GET", target = "/one", headers = { Host = "b" } })
        assert(first.status == 200 and first.body == "hello /one", first.body)
        -- The same connection, kept alive, serves the next.
        local second = exchange(conn, { method = "GET", target = "/big", headers = { Host = "b" } })
        assert(second.status == 200 and second.body == big, tostring(#second.body))
        local v6 <close> = assert(a:dial("fd7a:115c:a1e0::2", 80, { timeout_ns = Clock.seconds(10) }))
        local third = exchange(v6, {
          method = "GET", target = "/six", headers = { Host = "b", Connection = "close" } })
        assert(third.body == "hello /six", third.body)
        server:stop()
        a:close()
        b:close()
      end)
    end,
  }))
  assert(#said == 0, table.concat(said, "\n"))
  assert(table.concat(seen, ",") == "100.64.0.1 /one,100.64.0.1 /big,fd7a:115c:a1e0::1 /six", table.concat(seen, ","))
end

local function test_a_read_waits_in_its_task_while_others_run()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local order: mut {string} = {}
  Poll.run(function()
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local listener <close> = assert(b:listen(7))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept(Clock.seconds(5)))
      conn:set_timeout(Clock.seconds(5))
      order[#order + 1] = "accepted"
      local got, _ = conn:read()
      local line = "read " .. tostring(got)
      order[#order + 1] = line
      assert(conn:write("echo " .. tostring(got)))
    end)
    local conn <close> = assert(a:dial("100.64.0.2", 7, { timeout_ns = Clock.seconds(5) }))
    local _, _ = Clock.sleep(Clock.ms(20))
    order[#order + 1] = "writing"
    assert(conn:write("x"))
    assert(conn:read() == "echo x")
    assert(server:join(Clock.seconds(5)))
    a:close()
    b:close()
  end)
  assert(table.concat(order, ",") == "accepted,writing,read x", table.concat(order, ","))
end

local function test_a_dial_with_no_listener_is_refused()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  Poll.run(function()
    local conn, why = a:dial("100.64.0.2", 9, { timeout_ns = Clock.seconds(5) })
    assert(conn == nil and why.message == "connection refused" and why.errno == sys.ECONNREFUSED, tostring(why))
    a:close()
    b:close()
  end)
end

local function test_outside_a_task_a_wait_fails_at_once()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(7))
  local _, timed = listener:accept(0)
  assert(timed ~= nil and timed.kind == "timeout")
  local _, outside = listener:accept()
  assert(outside ~= nil and outside.message:find("requires a Poll.run task", 1, true) ~= nil, tostring(outside))
  a:close()
  b:close()
end

local function test_datagrams_go_both_ways()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local sa = assert(a:datagram(0))
  local sb = assert(b:datagram(5353))
  assert(sa:send("question", Net.udp("100.64.0.2", 5353)))
  local got = assert(sb:receive(0))
  assert(got.data == "question" and got.address.host == "100.64.0.1" and got.address.port == sa.address.port)
  assert(sb:send("answer", got.address))
  assert(assert(sa:receive(0)).data == "answer")
  local s6 = assert(b:datagram(53))
  assert(sa:send("", Net.udp("fd7a:115c:a1e0::2", 53)))
  local empty = assert(s6:receive(0))
  assert(empty.data == "" and empty.address.host == "fd7a:115c:a1e0::1")
  local _, big = sa:send(string.rep("x", 1281), Net.udp("100.64.0.2", 5353))
  assert(big ~= nil and big.message:find("MTU", 1, true) ~= nil)
  -- No socket at the port: dropped and counted.
  local before = b.counts.dropped
  assert(sa:send("lost", Net.udp("100.64.0.2", 1)))
  assert(b.counts.dropped == before + 1 and b.counts.why == "no socket at UDP port 1", b.counts.why)
  a:close()
  b:close()
end

local function test_a_web_app_serves_over_a_stack_listener()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(8080))
  local app = Web.app({ routes = {
    Web.get("/who", function(req: Web.Request): Web.Response
      local client = assert(req.client)
      return Web.text("you are " .. tostring(client.host))
    end),
  } })
  local body = ""
  assert(Web.serve(app, { server = {
    listening = { listener },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function() a:run() end)
      Poll.spawn(function() b:run() end)
      Poll.spawn(function()
        local conn <close> = assert(a:dial("100.64.0.2", 8080, { timeout_ns = Clock.seconds(10) }))
        local got = exchange(conn, { method = "GET", target = "/who", headers = { Host = "b" } })
        body = got.body
        server:stop()
        a:close()
        b:close()
      end)
    end,
  } }))
  assert(body == "you are 100.64.0.1", body)
end

local function test_net_serve_takes_a_stack_listener_alone()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(9))
  local heard = ""
  assert(Net.serve({
    listeners = {},
    listening = { listener },
    serve = function(conn: Net.Conn)
      local got, _ = conn:read()
      if got is string then heard = got end
      assert(conn:write("bye"))
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      assert(#addresses == 1 and addresses[1]!.port == 9)
      Poll.spawn(function() a:run() end)
      Poll.spawn(function() b:run() end)
      Poll.spawn(function()
        local conn <close> = assert(a:dial("100.64.0.2", 9, { timeout_ns = Clock.seconds(10) }))
        conn:set_timeout(Clock.seconds(10))
        assert(conn:write("hi"))
        assert(conn:read() == "bye")
        server:stop()
        a:close()
        b:close()
      end)
    end,
  }))
  assert(heard == "hi")
  -- The listener is the server's to close: it was closed on stopping.
  local _, closed = listener:accept(0)
  assert(closed ~= nil and closed.message == "netstack: the listener is closed", tostring(closed))
end

local function test_a_development_app_refuses_a_stack_listener()
  local b = NetstackFixture.pair().b
  local listener = assert(b:listen(8080))
  local quiet_recorded = WebSinkFixture.recording()
  local app = Dev.app({ routes = {}, sink = quiet_recorded.sink }, { enabled = true })
  -- Its connections come over a tunnel, whatever its address says.
  local ok, why = Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", 0) }, listening = { listener } } })
  assert(ok == nil and tostring(why):find("stack's listener", 1, true) ~= nil, tostring(why))
end

local function test_a_debug_app_on_a_stack_listener_is_warned_of()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(8080))
  local recorded = WebSinkFixture.recording()
  local app = Web.app{ routes = {}, debug = true, sink = recorded.sink }
  assert(Web.serve(app, { server = {
    listening = { listener },
    on_ready = function(_: {Net.Address}, server: Net.Server)
      server:stop()
      a:close()
      b:close()
    end,
  } }))
  assert(#recorded.lines >= 1 and recorded.lines[1]!:find("debug is on", 1, true) ~= nil, table.concat(recorded.lines, "|"))
end

local function test_server_serving_keeps_listening()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(80))
  local heard = ""
  local said = assert(Server.serving({
    listening = { listener },
    handle = function(req: Server.Request): Server.Reply
      return { status = 200, body = "over " .. req.path }
    end,
  }, function(_: Net.Address)
    Poll.spawn(function() a:run() end)
    Poll.spawn(function() b:run() end)
    local conn <close> = assert(a:dial("100.64.0.2", 80, { timeout_ns = Clock.seconds(10) }))
    heard = exchange(conn, { method = "GET", target = "/tunnel", headers = { Host = "b" } }).body
    a:close()
    b:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(heard == "over /tunnel", heard)
end

local function test_a_listening_entry_that_is_no_listener_raises()
  -- A chunk loaded from text, since the checker refuses a table of the
  -- wrong shape where a spec is written.
  local chunk = assert(load("local Server = ...\n" ..
      "return pcall(Server.serve, { listening = { {} }, handle = function() end })"))
  local ok, err = chunk(Server)
  assert(ok == false and tostring(err):find("spec.listening", 1, true) ~= nil, tostring(err))
end

local function test_net_serve_takes_an_idle_accept_timeout_quietly()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(9, { timeout_ns = Clock.ms(5) }))
  local said: mut {string} = {}
  assert(Net.serve({
    listeners = {},
    listening = { listener },
    serve = function(conn: Net.Conn) assert(conn:write("hi")) end,
    on_error = function(trouble: string) said[#said + 1] = trouble end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        -- Many idle accepts time out meanwhile.
        local _, _ = Clock.sleep(Clock.ms(60))
        Poll.spawn(function() a:run() end)
        Poll.spawn(function() b:run() end)
        local conn <close> = assert(a:dial("100.64.0.2", 9, { timeout_ns = Clock.seconds(10) }))
        conn:set_timeout(Clock.seconds(10))
        assert(conn:read() == "hi")
        server:stop()
        a:close()
        b:close()
      end)
    end,
  }))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_stack_conn_checks_its_arguments_at_the_caller()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  assert(b:listen(80))
  local conn = assert(a:open("100.64.0.2", 80))
  -- Each raise names this file: the caller's mistake, not the carrier's.
  local raised = Test.raises(function() local _, _ = conn:read(0) end, "max_bytes")
  assert(raised:find("serve_test", 1, true) ~= nil, raised)
  raised = Test.raises(function() conn:set_timeout(-1) end, "timeout_ns")
  assert(raised:find("serve_test", 1, true) ~= nil, raised)
  raised = Test.raises(function() local _, _ = conn:wait_gone(-1) end, "timeout_ns")
  assert(raised:find("serve_test", 1, true) ~= nil, raised)
  a:close()
  b:close()
end

--- An acceptor that hands on another's connections, as a node's
--- listener hands on its stack's: each names the inner listener.
local class Wrapper is Net.Acceptor
  address: Net.Address
  inner: Net.Acceptor

  function accept(self, wait_ns?: integer): (Net.Conn) | (nil, Failure)
    return self.inner:accept(wait_ns)
  end

  function close(self): (true) | (nil, Failure)
    return self.inner:close()
  end
end

--- Web.tailnet with no `node`, on an app served at a stack's listener:
--- the machine's daemon knows nothing of a stack's addresses, and would
--- name whoever holds the same address on its own tailnet. A whois that
--- names someone for every address names nobody here.
local function test_a_stack_listener_without_node_has_no_identity()
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listener = assert(b:listen(8081))
  local asked = 0
  local anyone: Tailscale.WhoIs = {
    node = { id = 7, stable_id = "nA", name = "laptop.tail1234.ts.net", host_name = "laptop", os = "macOS",
      user_id = 42, addresses = { "100.64.0.1" }, tags = {} },
    user = { id = 42, login_name = "will@example.com", display_name = "Will" },
    tagged = false, caps = {}, own = false,
  }
  local function serve_once(required: boolean, wrapped: boolean): Message.Response
    local app = Web.app({
      middleware = { Web.tailnet({ required = required, whois = function(_: string): (Tailscale.WhoIs | false) | (nil, Failure)
        asked = asked + 1
        return anyone
      end }) },
      routes = {
        Web.get("/who", function(req: Web.Request): Web.Response
          local who = Web.who(req).tailnet
          return Web.text(if who == nil then "nobody" else who.login_name end)
        end),
      },
    })
    local got: Message.Response? = nil
    -- A node's listener wraps its stack's, under an address of its own.
    local acceptor: Net.Acceptor = listener
    if wrapped then
      local inner = listener
      local wrapper: Wrapper = { address = Net.tcp("0.0.0.0", 8081), inner = inner }
      acceptor = wrapper
    end
    assert(Web.serve(app, { server = {
      listening = { acceptor },
      on_ready = function(_: {Net.Address}, server: Net.Server)
        Poll.spawn(function() a:run() end)
        Poll.spawn(function() b:run() end)
        Poll.spawn(function()
          local conn <close> = assert(a:dial("100.64.0.2", 8081, { timeout_ns = Clock.seconds(10) }))
          got = exchange(conn, { method = "GET", target = "/who", headers = { Host = "b", Connection = "close" } })
          server:stop()
          a:close()
          b:close()
        end)
      end,
    } }))
    return assert(got)
  end
  local refused = serve_once(true, false)
  assert(refused.status == 403, tostring(refused.status))
  for _, wrapped in ipairs({ false, true }) do
    local next_stacks = NetstackFixture.pair()
    a, b = next_stacks.a, next_stacks.b
    listener = assert(b:listen(8081))
    local open = serve_once(false, wrapped)
    assert(open.status == 200 and open.body == "nobody", open.body)
  end
  assert(asked == 0, tostring(asked))
end
