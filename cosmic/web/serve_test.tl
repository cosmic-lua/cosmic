--- [`Web.serve`] and the loopback client: what only a socket shows, on the
--- worker's own loopback.

local Clock = require("cosmic.clock")
local HeldClock = require("cosmic.clock.testing")
local Compress = require("cosmic.compress")
local Csrf = require("cosmic.web.csrf")
local Fs = require("cosmic.fs")
local H2 = require("cosmic.http.h2")
local Input = require("cosmic.web.input")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Response = require("cosmic.web.response")
local Secret = require("cosmic.web.secret")
local Server = require("cosmic.http.server")
local Session = require("cosmic.web.session")
local SessionCookie = require("cosmic.web.session.cookie")
local Shape = require("cosmic.shape")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Web = require("cosmic.web")
local sys = require("cosmic.sys")
local unix_socket = require("internal.build.unix_socket")
local type Failure = require("cosmic.failure")
local WebSinkFixture = require("internal.build.web_sink_fixture")

Test.policy{ loopback = { "127.0.0.1" } }

--- A reader of `pieces`, one a read.
local function pieces_of(pieces: {string}): Stream.Reader
  local at: integer = 0
  return { -- checked: literal_shape
    read = function(_self: Stream.Reader, _max?: integer): (string | false) | (nil, Failure)
      at = at + 1
      local piece = pieces[at]
      if piece == nil then return false end
      return piece
    end,
    close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
  }
end

local function test_a_connection_is_kept_across_requests_including_after_a_404()
  local app = Web.app{ routes = {
    Web.get("/port", function(req: Web.Request): Web.Response
      return Web.text(tostring(assert(req.client).port))
    end),
    Web.post("/echo", function(req: Web.Request): Web.Response return Web.text(req:text() or "") end),
  } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local first = assert(client:get("/port"))
    local missing = assert(client:get("/nothing"))
    local second = assert(client:get("/port"))
    local echoed = assert(client:post("/echo", { body = "ping", content_type = "text/plain" }))
    local third = assert(client:get("/port"))
    assert(first.status == 200 and missing.status == 404 and second.status == 200)
    assert(first.body == second.body and second.body == third.body, "one connection served them all")
    assert(echoed.body == "ping" and missing.headers["content-type"] == "text/html; charset=utf-8")
  end)
end

local function test_head_has_the_gets_head_and_no_body_on_the_wire()
  local app = Web.app{ routes = { Web.get("/x", function(_req: Web.Request): Web.Response
    return Web.text("twelve bytes")
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local head = assert(client:head("/x"))
    assert(head.status == 200 and head.body == "" and head.headers["content-length"] == "12")
    local after = assert(client:get("/x"))
    assert(after.body == "twelve bytes", "the connection is in step after a HEAD")
  end)
end

local function test_compress_has_the_server_gzip_a_text_reply_that_opts_in_and_out()
  local page = ("<p>a line of the page</p>"):rep(100)
  local app = Web.app{ routes = {
    Web.get("/page", function(_req: Web.Request): Web.Response
      return Web.text(page, { headers = { ["Content-Type"] = "text/html; charset=utf-8" } })
    end),
    Web.get("/secret", function(_req: Web.Request): Web.Response
      return Web.text(page, { headers = { ["Cache-Control"] = "no-transform" } })
    end),
  } }
  local gzip: Web.TestOptions = { headers = { ["Accept-Encoding"] = "gzip" } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local res = assert(client:get("/page", gzip))
    assert(res.headers["content-encoding"] == "gzip", tostring(res.headers["content-encoding"]))
    assert(tostring(res.headers["vary"]):find("Accept-Encoding", 1, true) ~= nil)
    assert(#res.body < #page and assert(Compress.decode("gzip", res.body)) == page)
    local kept = assert(client:get("/secret", gzip))
    assert(kept.headers["content-encoding"] == nil and kept.body == page, "no-transform is left as it is")
  end, { compress = true })
  Web.with_server(app, function(client: Web.LoopbackClient)
    local res = assert(client:get("/page", gzip))
    assert(res.headers["content-encoding"] == nil and res.body == page, "without compress, a reply is as made")
  end)
end

local function test_two_set_cookie_lines_arrive_as_two_lines()
  local app = Web.app{ routes = { Web.get("/", function(_req: Web.Request): Web.Response
    local res = Web.text("x")
    Web.add_header(res, "Set-Cookie", "a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT")
    Web.add_header(res, "Set-Cookie", "b=2")
    Web.add_header(res, "Vary", "Cookie")
    return res
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local res = assert(client:get("/"))
    local lines = res:header_list("set-cookie")
    assert(#lines == 2 and lines[1]:find("^a=1; Expires=") ~= nil and lines[2] == "b=2")
    assert(res.headers["vary"] == "Cookie")
  end)
end

local function test_a_reader_body_goes_out_chunked()
  local app = Web.app{ routes = { Web.get("/s", function(_req: Web.Request): Web.Response
    return Web.stream(pieces_of({ "one ", "two ", "three" }), "text/plain")
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local res = assert(client:get("/s"))
    assert(res.status == 200 and res.body == "one two three")
    assert(res.headers["transfer-encoding"] == "chunked" and res.headers["content-length"] == nil)
  end)
end

local function test_a_path_the_router_refuses_is_the_apps_400_and_the_connection_survives()
  local app = Web.app{ routes = { Web.get("/a", function(_req: Web.Request): Web.Response
    return Web.text("a")
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local bad = assert(client:raw("GET /a/../a HTTP/1.1\r\nHost: x\r\n\r\n"))
    assert(bad.status == 400 and bad.body:find("climbs out of the path", 1, true) ~= nil, bad.body)
    local slash = assert(client:raw("GET //a HTTP/1.1\r\nHost: x\r\n\r\n"))
    assert(slash.status == 308 and slash.headers["location"] == "/a")
    assert(assert(client:get("/a")).body == "a")
    local closing = assert(client:raw("GET /a HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"))
    assert(closing.status == 200 and closing.headers["connection"] == "close")
  end)
end

local function test_a_failure_inside_the_client_function_is_raised_after_the_server_stops()
  local app = Web.app{ routes = {} }
  local message = Test.raises(function()
    Web.with_server(app, function(_client: Web.LoopbackClient) error("the test failed") end)
  end)
  assert(message:find("the test failed", 1, true), message)
end

local function test_stopping_ends_a_stream_and_runs_the_stop_functions_in_order()
  local events: mut {string} = {}
  local app = Web.app{
    routes = { Web.get("/events", function(req: Web.Request): Web.Response
      local sent: boolean = false
      return Web.stream({ -- checked: literal_shape
        read = function(_self: Stream.Reader, _max?: integer): (string | false) | (nil, Failure)
          if not sent then
            sent = true
            return "data: hello\n\n"
          end
          while not req.app:stopping() do assert(Clock.sleep(Clock.ms(5))) end
          events[#events + 1] = "stream saw stopping"
          return false
        end,
        close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
      }, "text/event-stream")
    end) },
    lifespan = function(_app: Web.App): (Web.Shutdown) | (nil, Failure)
      -- In the server's run: it may wait on Poll.
      assert(Clock.sleep(Clock.ms(1)))
      events[#events + 1] = "lifespan start"
      return function() events[#events + 1] = "lifespan stop" end
    end,
  }
  app:on_stop(function() events[#events + 1] = "app stop 1" end)
  app:on_stop(function()
    events[#events + 1] = "app stop 2"
    error("a failing stop function")
  end)
  app:on_stop(function() events[#events + 1] = "app stop 3" end)
  local started = Clock.monotonic_ns()
  local recorded = WebSinkFixture.recording()
  app.spec.sink = recorded.sink -- checked: field_fixed
  local ok, why = Web.serve(app, { server = {
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local addresses_1 = assert(addresses[1], "expected addresses[1]")
      local conn <close> = assert(Net.connect(addresses_1, { timeout_ns = Clock.seconds(5) }))
      assert(conn:write("GET /events HTTP/1.1\r\nHost: x\r\n\r\n"))
      local got = ""
      while not got:find("data: hello", 1, true) do got = got .. Test.chunk(conn) end
      assert(not app:stopping())
      server:stop()
    end,
    on_stop = function(_server: Net.Server) events[#events + 1] = "caller stop" end,
  } })
  assert(ok, why)
  assert(Clock.monotonic_ns() - started < Clock.seconds(5), "the stream ended at once, not at the grace")
  assert(table.concat(events, ", ") == "lifespan start, app stop 1, app stop 2, app stop 3, caller stop, " ..
      "stream saw stopping, lifespan stop", table.concat(events, ", "))
  assert(app:stopping() and #recorded.lines == 1 and recorded.lines[1]:find("a failing stop function", 1, true) ~= nil, table.concat(recorded.lines, "|"))
end

local function test_a_lifespan_that_fails_stops_serve_before_it_listens()
  local listened: boolean = false
  local app = Web.app{ routes = {}, lifespan = function(_app: Web.App): (Web.Shutdown) | (nil, Failure)
    return nil, Failure.new("no database")
  end }
  local ok, why = Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", 0) }, on_ready = function(_addresses: {Net.Address}, _server: Net.Server)
    listened = true
  end } })
  assert(not ok and tostring(why) == "no database" and not listened)
end

local function test_serve_warns_when_debug_meets_a_listener_beyond_the_loopback()
  local recorded = WebSinkFixture.recording()
  local app = Web.app{ routes = {}, debug = true, sink = recorded.sink }
  -- Not an address of this host: the bind fails, after the warning.
  local ok, _ = Web.serve(app, { server = { listeners = { Net.tcp("10.255.255.1", 0) } } })
  assert(not ok)
  assert(#recorded.lines >= 1 and recorded.lines[1]:find("debug is on", 1, true) ~= nil, table.concat(recorded.lines, "|"))
  -- A socket file is how a proxy reaches an app: beyond the loopback too.
  local socket_recorded = WebSinkFixture.recording()
  local socket_app = Web.app{ routes = {}, debug = true, sink = socket_recorded.sink }
  local _, _ = Web.serve(socket_app, { server = { listeners = { Net.unix("/nonexistent-dir/app.sock") } } })
  assert(#socket_recorded.lines >= 1 and socket_recorded.lines[1]:find("debug is on", 1, true) ~= nil, table.concat(socket_recorded.lines, "|"))
  local quiet_recorded = WebSinkFixture.recording()
  local local_app = Web.app{ routes = {}, debug = true, sink = quiet_recorded.sink }
  assert(Web.serve(local_app, { server = { listeners = { Net.tcp("127.0.0.1", 0) }, on_ready = function(_addresses: {Net.Address}, server: Net.Server)
    server:stop()
  end } }))
  assert(#quiet_recorded.lines == 0)
end

--- Puts `serve` in the place of [`Server.serve`].
local function serving_with(serve: function(spec: Server.ServeSpec): (true) | (nil, Failure))
  Server.serve = serve -- checked: field_fixed
end

--- Puts `spawn` in the place of [`Poll.spawn`].
local function spawning_with(spawn: function(fn: function()): Poll.Task)
  Poll.spawn = spawn -- checked: field_fixed
end

local function test_serve_gives_the_server_a_grace_of_ten_seconds_unless_told_otherwise()
  local graces: mut {integer} = {}
  local real = Server.serve
  serving_with(function(spec: Server.ServeSpec): (true) | (nil, Failure)
    local spec_grace_ns = assert(spec.grace_ns, "expected spec.grace_ns")
    graces[#graces + 1] = spec_grace_ns
    return true
  end)
  local ran, err = pcall(function()
    local app = Web.app{ routes = {} }
    assert(Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", 0) } } }))
    assert(Web.serve(app, { server = { listeners = { Net.tcp("127.0.0.1", 0) }, grace_ns = Clock.ms(250) } }))
  end)
  serving_with(real)
  assert(ran, tostring(err))
  assert(graces[1] == Clock.seconds(10), "the default grace: " .. tostring(graces[1]))
  assert(graces[2] == Clock.ms(250), "an explicit grace is forwarded")
end

local function test_serve_gives_the_server_what_its_server_option_holds()
  local specs: mut {Server.ServeSpec} = {}
  local real = Server.serve
  serving_with(function(spec: Server.ServeSpec): (true) | (nil, Failure)
    specs[#specs + 1] = spec
    return true
  end)
  local function on_listen(_addresses: {Net.Address}, _server: Net.Server) end
  local ran, err = pcall(function()
    assert(Web.serve(Web.app{ routes = {} }, { server = {
      listeners = { Net.tcp("127.0.0.1", 0) }, listen = { backlog = 7 }, limits = { connections = 3 },
      timeout_ns = 1, idle_ns = 2, head_ns = 3, body_ns = 4, grace_ns = 5, compress = true, on_listen = on_listen,
    } }))
  end)
  serving_with(real)
  assert(ran, tostring(err))
  local spec = assert(specs[1], "Server.serve was not called")
  assert(assert(spec.listen).backlog == 7 and assert(spec.limits).connections == 3)
  assert(spec.timeout_ns == 1 and spec.idle_ns == 2 and spec.head_ns == 3 and spec.body_ns == 4 and spec.grace_ns == 5)
  assert(spec.compress == true and spec.on_listen == on_listen)
end

local function test_a_handler_that_ignores_stopping_is_cut_off_at_the_grace()
  local app = Web.app{ routes = { Web.get("/forever", function(_req: Web.Request): Web.Response
    return Web.stream({ -- checked: literal_shape
      read = function(_self: Stream.Reader, _max?: integer): (string | false) | (nil, Failure)
        assert(Clock.sleep(Clock.ms(5)))
        return "x"
      end,
      close = function(_self: Stream.Reader): (true) | (nil, Failure) return true end,
    }, "text/plain")
  end) } }
  local started = Clock.monotonic_ns()
  local ok, why = Web.serve(app, { server = {
    listeners = { Net.tcp("127.0.0.1", 0) },
    grace_ns = Clock.ms(200),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local addresses_1 = assert(addresses[1], "expected addresses[1]")
      local conn <close> = assert(Net.connect(addresses_1, { timeout_ns = Clock.seconds(5) }))
      assert(conn:write("GET /forever HTTP/1.1\r\nHost: x\r\n\r\n"))
      Test.chunk(conn)
      server:stop()
    end,
  } })
  assert(ok, why)
  assert(Clock.monotonic_ns() - started < Clock.seconds(5), "the grace ended the stream, not its own end")
end

--- A client of `fn`'s server whose connection leads to a server of its own
--- making: `script` is what that server sends once the client has written.
local function scripted(client: Web.LoopbackClient, script: string)
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local conn = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(5) }))
  local peer <close> = assert(listener:accept())
  client.conn = conn
  client.buf = ""
  if script ~= "" then assert(peer:write(script)) end
end

local function test_the_loopback_client_refuses_a_chunk_size_that_is_garbage()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    scripted(client, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\nabc\r\n0\r\n\r\n")
    local res, why = client:get("/")
    assert(res == nil and tostring(why):find("a chunk's size is not hex", 1, true) ~= nil, tostring(why))
    scripted(client, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3x\r\nabc\r\n0\r\n\r\n")
    local second, second_why = client:get("/")
    assert(second == nil and tostring(second_why):find("a chunk's extension is malformed", 1, true) ~= nil, tostring(second_why))
    scripted(client, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3;ext=1\r\nabc\r\n0\r\n\r\n")
    local fine = assert(client:get("/"))
    assert(fine:text() == "abc")
  end)
end

--- A header that would end its line and begin another is refused, not sent as two.
local function test_the_loopback_client_refuses_a_request_no_client_may_write()
  Web.with_server(Web.app{ routes = {} }, function(client: Web.LoopbackClient)
    local ok, why = pcall(function()
      local _, _ = client:get("/", { headers = { ["x-a"] = "1\r\nx-b: 2" } })
    end)
    assert(not ok and tostring(why):find("use `raw` to send a request no client may send", 1, true) ~= nil, tostring(why))
    assert(assert(client:get("/")).status == 404)
  end)
end

--- All that `client` sent `peer`, once it can send no more: its connection is closed, so none is still on its way.
local function all_sent(client: Web.LoopbackClient, peer: Net.Conn): string
  assert(client.conn:close())
  peer:set_timeout(Clock.seconds(5))
  return (assert(Stream.read_all(peer)))
end

--- A reply the head earns is read before any of the body goes out: a
--- server that refuses on the head and closes with the body unread resets
--- the connection, which on BSD drops the reply from the client's buffer.
--- Here the reply waits before the request is sent, and the server's end
--- finds the head alone, also where the client is held up between its write
--- and its read for as long as makes a read give other tasks a turn.
local function test_the_loopback_client_writes_no_body_past_a_reply_to_its_head()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local conn = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(5) }))
    local peer <close> = assert(listener:accept())
    client.conn = conn
    client.buf = ""
    local refusal = "HTTP/1.1 413 Content Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
    assert(peer:write(refusal))
    -- A loopback may deliver after the write returns.
    assert(Poll.readable(conn.fd, Clock.seconds(5)))
    local real = Poll.spawn
    spawning_with(function(fn: function()): Poll.Task
      local held = Clock.monotonic_ns() + Clock.ms(3)
      while Clock.monotonic_ns() < held do
      end
      return real(fn)
    end)
    local ran, answered = pcall(function(): integer
      return assert(client:post("/up", { body = ("x"):rep(256 * 1024), content_type = "text/plain" })).status
    end)
    spawning_with(real)
    assert(ran and answered == 413, tostring(answered))
    local got = all_sent(client, peer)
    local _, head_end = got:find("\r\n\r\n", 1, true)
    assert(head_end ~= nil and head_end == #got, "the client wrote " .. tostring(#got - (head_end or 0)) ..
        " bytes of body past a reply to its head")
  end)
end

--- A final reply that keeps the connection open waits for the rest of
--- the body, so the client sends it all: stopped short, its next request
--- would be read as that body.
local function test_the_loopback_client_sends_the_whole_body_past_a_reply_that_keeps_the_connection()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local conn = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(5) }))
    local peer <close> = assert(listener:accept())
    client.conn = conn
    client.buf = ""
    assert(peer:write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
    local size = 256 * 1024
    local reply = assert(client:post("/up", { body = ("x"):rep(size), content_type = "text/plain" }))
    assert(reply.status == 200, tostring(reply.status))
    local got = all_sent(client, peer)
    local _, head_end = got:find("\r\n\r\n", 1, true)
    assert(head_end ~= nil and #got - head_end == size, "the client wrote " .. tostring(#got - (head_end or 0)) ..
        " bytes of a body of " .. tostring(size))
  end)
end

--- Gives `client` a connection to a peer of the test's own, and returns the peer.
local function lone_peer(client: Web.LoopbackClient): Net.Conn
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local conn = assert(Net.connect(listener.address, { timeout_ns = Clock.seconds(5) }))
  local peer = assert(listener:accept())
  client.conn = conn
  client.buf = ""
  client:set_timeout(Clock.seconds(5))
  return peer
end

--- More than the sockets between a client and a peer that stops reading hold.
local STUCK_BODY <const> = 32 << 20

--- Takes the head and some of the body of what `client` sends, and then no more, until the client is stuck. Returns
--- how many bytes it took.
local function take_until_stuck(client: Web.LoopbackClient, peer: Net.Conn): integer
  local taken = 0
  while taken < 1024 do taken = taken + #Test.chunk(peer) end
  -- A socket still growing its buffer takes no byte for a moment too, so many looks in a row must agree.
  local full = 0
  local deadline = Clock.monotonic_ns() + Clock.seconds(5)
  while full < 50 do
    assert(Clock.monotonic_ns() < deadline, "the client was never stuck")
    full = if Poll.writable(client.conn.fd, 0) then 0 else full + 1 end
    assert(Clock.sleep(Clock.ms(1)))
  end
  return taken
end

--- A refusal that comes once the server has stopped taking the body is read while the body still waits to go out:
--- the client that first sent it all would wait for room, and on BSD lose the reply to the close's reset. A
--- `100 Continue` before it ends neither the reply nor the sending.
local function test_the_loopback_client_reads_a_refusal_while_the_body_is_stuck()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    for _, interim in ipairs({ "", "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\n\r\n" }) do
      local peer <close> = lone_peer(client)
      if interim ~= "" then assert(peer:write(interim)) end
      local refusing = Poll.spawn(function()
        take_until_stuck(client, peer)
        assert(peer:write("HTTP/1.1 413 Content Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
      end)
      local reply = assert(client:post("/up", { body = ("x"):rep(STUCK_BODY), content_type = "text/plain" }))
      assert(reply.status == 413, tostring(reply.status))
      assert(refusing:join())
    end
  end)
end

--- A server that takes a body late and then says nothing fails the request one limit after the body, not two.
local function test_the_loopback_client_waits_once_for_a_server_silent_after_a_body()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local peer <close> = lone_peer(client)
    client:set_timeout(Clock.seconds(1))
    local took_last = 0
    local taking = Poll.spawn(function()
      assert(Clock.sleep(Clock.ms(300)))
      local taken = 0
      while taken < STUCK_BODY do taken = taken + #Test.chunk(peer) end
      took_last = Clock.monotonic_ns()
    end)
    local reply, why = client:post("/up", { body = ("x"):rep(STUCK_BODY), content_type = "text/plain" })
    local waited = Clock.monotonic_ns() - took_last
    assert(reply == nil and why.kind == "timeout", tostring(why))
    assert(taking:join())
    assert(waited < Clock.ms(1900), tostring(waited // Clock.ms(1)) .. " ms")
  end)
end

--- A reply that keeps the connection is no answer where the server then takes none of the body.
local function test_the_loopback_client_fails_when_the_body_is_never_taken()
  local _time <close> = HeldClock.hold({ most_ns = Clock.seconds(10) })
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local peer <close> = lone_peer(client)
    client:set_timeout(Clock.ms(200))
    assert(peer:write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
    local reply, why = client:post("/up", { body = ("x"):rep(STUCK_BODY), content_type = "text/plain" })
    assert(reply == nil and why.kind == "timeout", tostring(why))
  end)
end

--- A cancelled request sends no more of its body, and leaves no connection on which a next request would be read as
--- the rest of it.
local function test_the_loopback_client_stops_sending_when_its_caller_is_cancelled()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local peer <close> = lone_peer(client)
    -- A reply that keeps the connection, so the request goes on for the body alone.
    assert(peer:write("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"))
    local why = ""
    local asking = Poll.spawn(function()
      local _, failure = client:post("/up", { body = ("x"):rep(STUCK_BODY), content_type = "text/plain" })
      why = if failure ~= nil then failure.kind else "a reply" end
    end)
    local taken = take_until_stuck(client, peer)
    asking:cancel()
    assert(asking:join())
    assert(why == "cancelled", why)
    local _, closed = client:get("/next")
    assert(tostring(closed):find("the connection is closed", 1, true) ~= nil,
      "the connection was left in the middle of a body: " .. tostring(closed))
    peer:set_timeout(Clock.seconds(5))
    while true do
      local piece = peer:read()!
      if piece == false then break end
      taken = taken + #piece
    end
    assert(taken < STUCK_BODY, "the whole body went out after the cancel")
  end)
end

local function test_the_loopback_client_fails_when_the_server_goes_silent()
  local app = Web.app{ routes = {} }
  Web.with_server(app, function(client: Web.LoopbackClient)
    scripted(client, "")
    client:set_timeout(Clock.ms(100))
    local started = Clock.monotonic_ns()
    local res, _ = client:get("/")
    assert(res == nil, "a silent server is a failure, not a wait")
    assert(Clock.monotonic_ns() - started < Clock.seconds(3))
  end)
end

local function test_an_upload_above_the_servers_body_limit_is_the_servers_413()
  local reached: boolean = false
  local app = Web.app{ routes = { Web.post("/up", function(req: Web.Request): Web.Response
    reached = true
    return Web.text(tostring(Input.multipart(req, { max_bytes = 16 * 1024 * 1024 }).invalid))
  end) } }
  -- Only the head goes out: the server sends 413 on the Content-Length
  -- and closes, so a client still writing the body would meet EPIPE.
  local head = "POST /up HTTP/1.1\r\nHost: x\r\n" ..
    "Content-Type: multipart/form-data; boundary=xx\r\n" ..
    "Content-Length: " .. tostring(1100 * 1024) .. "\r\n\r\n"
  Web.with_server(app, function(client: Web.LoopbackClient)
    local reply = assert(client:raw(head))
    assert(reply.status == 413, reply.status)
    assert(not reached, "max_bytes above limits.body_bytes changes nothing")
  end)
end

local function test_a_route_sets_the_servers_body_limit_for_itself()
  local echo = function(req: Web.Request): Web.Response
    return Web.text(tostring(#assert(req:bytes())))
  end
  local app = Web.app{ routes = {
    Web.post("/up", echo, { body_limit = 2 * 1024 * 1024 }),
    Web.post("/small", echo, { body_limit = 10 }),
    Web.post("/plain", echo),
    Web.mount("/api", { Web.put("/item", echo, { body_limit = 0 }) }),
    Web.get("/page", echo, { body_limit = 0 }),
  } }
  local function head(path: string, method: string, length: integer): string
    return method .. " " .. path .. " HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n" ..
      "Content-Length: " .. tostring(length) .. "\r\nConnection: close\r\n\r\n"
  end
  local big = 1536 * 1024
  Web.with_server(app, function(client: Web.LoopbackClient)
    local taken = assert(client:post("/up", { body = ("x"):rep(big), content_type = "text/plain" }))
    assert(taken.status == 200 and taken:text() == tostring(big), taken.status)
    local fits = assert(client:post("/small", { body = "0123456789", content_type = "text/plain" }))
    assert(fits.status == 200 and fits:text() == "10", fits.status)
  end)
  -- A refusal closes the connection: one server for each.
  local function refused(path: string, method: string, length: integer, why: string)
    Web.with_server(app, function(client: Web.LoopbackClient)
      local reply = assert(client:raw(head(path, method, length), method))
      assert(reply.status == 413, why .. ": " .. tostring(reply.status))
    end)
  end
  refused("/up", "POST", 2 * 1024 * 1024 + 1, "over the route's own")
  refused("/small", "POST", 11, "over a limit below the server's")
  refused("/plain", "POST", big, "a route without one keeps limits.body_bytes")
  refused("/api/item", "PUT", 1, "a mounted route keeps its own")
  refused("/page", "HEAD", 1, "HEAD keeps the GET route's")
  -- What no route takes is answered as it is with no body, and closes too.
  for path, status in pairs({ ["/nowhere"] = 404, ["/up/"] = 308 }) do
    Web.with_server(app, function(client: Web.LoopbackClient)
      local reply = assert(client:raw(head(path, "POST", big)))
      assert(reply.status == status, path .. ": " .. tostring(reply.status))
      assert(reply.headers["connection"] == "close")
    end)
  end
end

--- A 413 by the Content-Length is the app's: its error view words it, inside its middleware, and the handler does not run.
local function test_a_body_over_the_limit_gets_the_apps_own_413()
  local ran = false
  local seen: mut {string} = {}
  local app = Web.app{
    middleware = { function(inner: Web.Handler): Web.Handler
      return function(req: Web.Request): Web.Response
        local _, why = req:bytes()
        local reply = inner(req)
        seen[#seen + 1] = ("%s %d %d"):format(req.path, reply.status, if why ~= nil then why.code or 0 else 0 end)
        return reply
      end
    end },
    error_view = function(_: Web.Request, status: integer, detail: string): Web.Response
      return Web.text(("%d because %s"):format(status, detail), { status = status })
    end,
    routes = { Web.post("/small/:id", function(_: Web.Request): Web.Response
      ran = true
      return Web.text("")
    end, { body_limit = 10 }) },
  }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local reply = assert(client:raw("POST /small/1 HTTP/1.1\r\nHost: x\r\nContent-Length: 11\r\n\r\n"))
    assert(reply.status == 413 and reply:text() == "413 because the body is longer than 10 bytes", reply:text())
    assert(reply.headers["connection"] == "close")
  end)
  assert(not ran and #seen == 1 and seen[1] == "/small/1 413 413", seen[1])
end

--- The app's 413 goes through the middleware of the mount that holds the route, as its 404 and 405 do, and a form past the
--- limit is a 413 too behind the CSRF check, which cannot read its token.
local function test_a_413_passes_a_mounts_middleware_and_the_csrf_check()
  local function marks(inner: Web.Handler): Web.Handler
    return function(req: Web.Request): Web.Response
      local reply = inner(req)
      return Web.text("", { status = reply.status, headers = { ["X-Mount"] = req.mount_path } })
    end
  end
  local up = Web.post("/up", function(_: Web.Request): Web.Response return Web.text("") end, { body_limit = 10 })
  local mounted = Web.app{ routes = { Web.mount("/api", { up }, { middleware = { marks } }) } }
  local checked = Web.app{ routes = { up }, middleware = {
    Session.middleware{ store = SessionCookie.store{ keys = { Secret.generate() } } }, Csrf.middleware{ origin_check = false } } }
  local function reply_to(app: Web.App, path: string, length: integer, more: string): Web.TestResponse
    local got: Web.TestResponse? = nil
    Web.with_server(app, function(client: Web.LoopbackClient)
      got = assert(client:raw("POST " .. path .. " HTTP/1.1\r\nHost: x\r\n" .. more .. "Content-Length: " .. tostring(length) ..
          "\r\n\r\n" .. ("a"):rep(if length > 10 then 0 else length end)))
    end)
    return assert(got)
  end
  local held = Web.app{ routes = { Web.mount_handler("/api", function(_: Web.Request): Web.Response
    return Web.text("")
  end,
    { middleware = { marks } }) } }
  local big = reply_to(held, "/api/up", 1 << 40, "")
  assert(big.status == 413 and big.headers["x-mount"] == "/api", "a handler's mount: " .. tostring(big.status))
  local over = reply_to(mounted, "/api/up", 11, "")
  assert(over.status == 413 and over.headers["x-mount"] == "/api", tostring(over.status))
  assert(reply_to(checked, "/up", 10, "").status == 403)
  local form = "Content-Type: application/x-www-form-urlencoded\r\n"
  assert(reply_to(checked, "/up", 11, form).status == 413)
  assert(reply_to(checked, "/up", 11, "Content-Type: application/json\r\n").status == 403, "JSON has its token in the header alone")
  assert(reply_to(checked, "/up", 11, form .. "X-CSRF-Token: x\r\n").status == 403, "a token that is wrong, whatever the body")
end

--- What the typed route of the test below takes.
local record Note
  text: string
end
local NOTE <const> = Shape.record_of("Note")

--- A typed route refuses a body over its `max_bytes` on the
--- Content-Length, before any of it comes, and as the app's own reply:
--- its problem body and its middleware's headers, which a refusal by
--- the server would not have.
local function test_a_typed_route_refuses_a_body_over_max_bytes_unread()
  local app = Web.app{
    middleware = { function(inner: Web.Handler): Web.Handler
      return function(req: Web.Request): Web.Response
        local reply = inner(req)
        Response.set_header(reply, "X-Seen", "yes")
        return reply
      end
    end },
    routes = { Web.post("/notes", Web.typed(Web.input(Web.NONE, Web.NONE, Web.json_body(NOTE)),
      function(_req: Web.Request, _: Web.None, _: Web.None, note: Note): Web.Response
        return Web.text(note.text)
      end), { input_options = { max_bytes = 40 } }) },
  }
  Web.with_server(app, function(client: Web.LoopbackClient)
    -- Only the head goes out.
    local reply = assert(client:raw("POST /notes HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\n" ..
        "Content-Length: 41\r\n\r\n"))
    assert(reply.status == 413, reply.status)
    assert(reply.headers["content-type"] == "application/problem+json", reply.headers["content-type"])
    assert(reply.headers["x-seen"] == "yes")
  end)
end

--- A route's raised body_limit is not given a request the app refuses
--- before any route runs: one for a host outside `trusted_hosts` keeps
--- the server's limit, and gets the app's 400 with its body unread.
local function test_a_host_the_app_refuses_keeps_the_servers_body_limit()
  local reached = 0
  local app = Web.app{ trusted_hosts = { "127.0.0.1" }, routes = {
    Web.post("/up", function(req: Web.Request): Web.Response
      reached = reached + 1
      return Web.text(tostring(#assert(req:bytes())))
    end, { body_limit = 2 * 1024 * 1024 }),
  } }
  local big = 1536 * 1024
  Web.with_server(app, function(client: Web.LoopbackClient)
    local taken = assert(client:post("/up", { body = ("x"):rep(big), content_type = "text/plain" }))
    assert(taken.status == 200 and taken:text() == tostring(big), taken.status)
  end)
  Web.with_server(app, function(client: Web.LoopbackClient)
    -- Only the head: the server refuses on the Content-Length.
    local reply = assert(client:raw("POST /up HTTP/1.1\r\nHost: elsewhere\r\nContent-Type: text/plain\r\n" ..
        "Content-Length: " .. tostring(big) .. "\r\n\r\n"))
    assert(reply.status == 400, reply.status)
  end)
  Web.with_server(app, function(client: Web.LoopbackClient)
    -- X-Forwarded-Host counts only from one of the app's proxies: this app has none.
    local reply = assert(client:raw("POST /up HTTP/1.1\r\nHost: elsewhere\r\nX-Forwarded-Host: 127.0.0.1\r\n" ..
        "Content-Type: text/plain\r\nContent-Length: " .. tostring(big) .. "\r\n\r\n"))
    assert(reply.status == 400, reply.status)
  end)
  assert(reached == 1, tostring(reached))
end

local function test_a_body_limit_that_is_not_a_count_is_refused_at_the_route()
  local handler = function(_req: Web.Request): Web.Response return Web.text("") end
  -- Routes are plain data, built by a constructor or by hand: the app checks them.
  local route = Web.post("/a", handler, { body_limit = -1 })
  Test.raises(function() Web.app{ routes = { route } } end, "not an integer from 0")
  local made: Web.Route = { methods = { "POST" }, pattern = "/a", handler = handler, name = "", middleware = {},
    body_limit = -1 }
  Test.raises(function() Web.app{ routes = { made } } end, "not an integer from 0")
  local mount: Web.Route = { methods = {}, pattern = "/m", name = "", middleware = {}, routes = {}, body_limit = 5 }
  Test.raises(function() Web.app{ routes = { mount } } end, "a mount takes no body_limit")
end

-- The server refuses on the Content-Length and stops reading after its
-- linger, so a client still writing a body far past the socket buffers
-- meets a reset. The client must still return the 413 the server sent.
local function test_a_client_refused_mid_body_still_gets_the_413()
  local app = Web.app{ routes = { Web.post("/up", function(_req: Web.Request): Web.Response
    return Web.text("never")
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local refused, why = client:post("/up", { body = ("x"):rep(32 * 1024 * 1024), content_type = "text/plain" })
    assert(refused ~= nil, why)
    assert(refused.status == 413, tostring(refused.status))
  end)
end

local function test_header_blanks_in_a_reply_cost_time_linear_in_their_run()
  local app = Web.app{ routes = { Web.get("/pad", function(_req: Web.Request): Web.Response
    local res = Web.text("ok")
    for i = 1, 40 do
      Web.add_header(res, "X-Pad-" .. tostring(i), "a" .. (" "):rep(6000) .. "y")
    end
    Web.add_header(res, "X-Plain", "v")
    return res
  end) } }
  Web.with_server(app, function(client: Web.LoopbackClient)
    local start = Clock.monotonic_ns()
    local res = assert(client:get("/pad"))
    local took = Clock.monotonic_ns() - start
    assert(res.status == 200 and res.headers["x-pad-40"] == "a" .. (" "):rep(6000) .. "y" and res.headers["x-plain"] == "v")
    assert(took < Clock.seconds(1), "took " .. tostring(took // 1000000) .. " ms")
  end)
end

--- `listen` reaches each listener: a socket file only its owner may
--- reach, made over a stale one a server of its own left.
local function test_serve_listens_as_listen_says(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/app.sock"
  local aside = tmp .. "/aside.sock"
  do
    local _server <close> = assert(Net.listen(Net.unix(path)))
    assert(sys.rename(path, aside))
  end
  assert(sys.rename(aside, path))
  local bits = -1
  local app = Web.app{ routes = {} }
  assert(Web.serve(app, { server = {
    listeners = { Net.unix(path) },
    listen = { mode = 0x180, stale = "replace" },
    on_ready = function(_addresses: {Net.Address}, server: Net.Server)
      bits = assert(sys.lstat(path)).mode & 0x1ff
      server:stop()
    end,
  } }))
  assert(bits == 0x180, ("%o"):format(bits))
end

--- A listener that cannot listen fails the server with the Failure
--- [`Net.listen`] gives, its errno kept, for a program to tell a name
--- that is taken from one it may not make.
local function test_serve_keeps_the_errno_of_a_listener_that_cannot_listen(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local path = tmp .. "/plain"
  assert(Fs.write(path, "not a socket"))
  local served, why = Web.serve(Web.app{ routes = {} }, { server = { listeners = { Net.unix(path) }, listen = { stale = "replace" } } })
  assert(not served)
  assert(sys.errno_name(why.errno) == "ENOTSOCK", tostring(why) .. ": errno " .. tostring(why.errno))
end

--- A request over a unix socket names the user who connected, by
--- HTTP/1.1 and HTTP/2 alike; one over TCP names none.
local function test_a_request_over_a_unix_socket_names_its_user(tmp: string)
  unix_socket.skip_if_refused(tmp)
  local app = Web.app{ routes = { Web.get("/", function(req: Web.Request): Web.Response
    return Web.text(req.raw.version .. " " .. tostring(req.raw.peer_user))
  end) } }
  local said: mut {string} = {}
  assert(Web.serve(app, { server = {
    listeners = { Net.unix(tmp .. "/u.sock"), Net.tcp("127.0.0.1", 0) },
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      for _, address in ipairs(addresses) do
        do
          local conn <close> = assert(Net.connect(address, { timeout_ns = Clock.seconds(10) }))
          assert(conn:write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"))
          local text = assert(Stream.read_all(conn))
          local last = text:match("[^\r\n]*$")
          said[#said + 1] = last or ""
        end
        local conn = assert(Net.connect(address, { timeout_ns = Clock.seconds(10) }))
        local client <close> = H2.client(conn, conn)
        local reply <close> = assert(client:request({ method = "GET", path = "/", authority = "localhost" }))
        local text = assert(Stream.read_all(reply))
        said[#said + 1] = text
      end
      server:stop()
    end,
  } }))
  local me = tostring(sys.geteuid())
  assert(table.concat(said, "|") == "HTTP/1.1 " .. me .. "|HTTP/2 " .. me .. "|HTTP/1.1 nil|HTTP/2 nil",
    table.concat(said, "|"))
end
