--- [`Http.Options.dial`]: requests whose connections are a
--- [`cosmic.netstack`] stack's, to cosmic's HTTP server on another stack
--- joined back to back with it, in plain HTTP and over TLS. The TLS
--- fixtures are testdata/tls's; its README says how they were made.

local Clock = require("cosmic.clock")
local Compress = require("cosmic.compress")
local Defer = require("cosmic.defer")
local Failure = require("cosmic.failure")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local type Netstack = require("cosmic.netstack")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Testing = require("cosmic.clock.testing")
local Tls = require("cosmic.tls")
local NetstackFixture = require("internal.build.netstack_fixture")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } }, loopback = { "127.0.0.1" } }

--- What a test asks of the server and the client.
local record Setup
  --- The ports of b to serve at.
  ports: {integer}
  --- Serves HTTPS with A's pair (localhost, *.a.test) when set.
  tls?: boolean
  handle: function(req: Server.Request): Server.Reply
  --- The server's `idle_ns`, its own default when nil.
  idle_ns?: integer
  --- The server's body_limit, none when nil.
  body_limit?: function(req: Server.Request): integer?
  --- Runs in a task once the server is up, with a's stack.
  client: function(a: Netstack.Stack)
end

--- Serves `setup.handle` at each of `setup.ports` of b, and runs
--- `setup.client` in a task of the same run; stops all once it returns.
local function served(setup: Setup)
  local stacks = NetstackFixture.pair()
  local a, b = stacks.a, stacks.b
  local listening: mut {Netstack.Listener} = {}
  for _, port in ipairs(setup.ports) do
    listening[#listening + 1] = assert(b:listen(port))
  end
  local certs: Tls.Certs? = nil
  if setup.tls == true then
    local made = Tls.certs(Tls.static({ TlsFixture.pair("a") }))
    assert(made:load())
    certs = made
  end
  local said: mut {string} = {}
  assert(Server.serve({
    listening = listening,
    tls = certs,
    idle_ns = setup.idle_ns,
    body_limit = setup.body_limit,
    handle = setup.handle,
    on_error = function(trouble: string) said[#said + 1] = trouble end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function() a:run() end)
      Poll.spawn(function() b:run() end)
      Poll.spawn(function()
        setup.client(a)
        server:stop()
        a:close()
        b:close()
      end)
    end,
  }))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A `dial` that reaches b through `a`, for any host, noting each
--- host and port it was asked for in `asked`.
local function to_b(a: Netstack.Stack, asked: mut {string}): function(host: string, port: integer): (Net.Conn) | (nil, Failure)
  return function(host: string, port: integer): (Net.Conn) | (nil, Failure)
    local line = host .. ":" .. tostring(port)
    asked[#asked + 1] = line
    return a:dial("100.64.0.2", port, { timeout_ns = Clock.seconds(10) })
  end
end

local function test_a_request_goes_over_a_dialed_stack_connection()
  local asked: mut {string} = {}
  local seen: mut {string} = {}
  local big = string.rep("0123456789abcdef", 64 * 1024)
  served({
    ports = { 80 },
    handle = function(req: Server.Request): Server.Reply
      local line = req.method .. " " .. req.path .. " " .. tostring(req.headers["host"]) .. " " .. assert(req.peer).host!
      seen[#seen + 1] = line
      if req.path == "/big" then return { status = 200, body = big } end
      local body = assert(Stream.read_all(req.body))
      return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = "got " .. tostring(#body) }
    end,
    client = function(a: Netstack.Stack)
      local got = assert(Http.request("POST", "http://peer.test/echo",
        { timeout_ns = Clock.seconds(20), body = big, dial = to_b(a, asked) }))
      assert(got.status == 200 and got.body == "got " .. tostring(#big), got.body)
      local whole = assert(Http.get("http://peer.test/big", { timeout_ns = Clock.seconds(20), dial = to_b(a, asked) }))
      assert(whole.status == 200 and whole.body == big, tostring(#whole.body))
    end,
  })
  assert(table.concat(asked, ",") == "peer.test:80,peer.test:80", table.concat(asked, ","))
  assert(table.concat(seen, ",") == "POST /echo peer.test 100.64.0.1,GET /big peer.test 100.64.0.1",
    table.concat(seen, ","))
end

local function test_retry_and_decompress_hold_over_a_dialed_connection()
  local asked: mut {string} = {}
  local count = 0
  local big = string.rep("0123456789abcdef", 1024)
  served({
    ports = { 80 },
    handle = function(req: Server.Request): Server.Reply
      count = count + 1
      if count == 1 then return { status = 429, headers = { ["Retry-After"] = "0" } } end
      -- A date so long past that the time since is more nanoseconds than an integer holds.
      if count == 2 then
        return { status = 429, headers = { ["Retry-After"] = "Fri, 01 Jan 1700 00:00:00 GMT" } }
      end
      assert(req.headers["accept-encoding"] ~= nil)
      return { status = 200, headers = { ["Content-Encoding"] = "gzip" },
        body = assert(Compress.encode("gzip", big)) }
    end,
    client = function(a: Netstack.Stack)
      local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(20), dial = to_b(a, asked),
        retry = { attempts = 3 }, decompress = true }))
      assert(got.status == 200 and got.body == big, tostring(got.status) .. " " .. tostring(#got.body))
    end,
  })
  -- The answer left unread took its connection with it.
  assert(count == 3 and table.concat(asked, ",") == "peer.test:80,peer.test:80,peer.test:80", table.concat(asked, ","))
end

local function test_a_followed_redirect_dials_the_host_and_port_it_names()
  local asked: mut {string} = {}
  served({
    ports = { 80, 8080 },
    handle = function(req: Server.Request): Server.Reply
      if req.path == "/old" then
        return { status = 302, headers = { Location = "http://[fd7a:115c:a1e0::9]:8080/new" } }
      end
      return { status = 200, body = "new at " .. tostring(req.headers["host"]) }
    end,
    client = function(a: Netstack.Stack)
      local got = assert(Http.get("http://first.test/old", { timeout_ns = Clock.seconds(20), dial = to_b(a, asked) }))
      assert(got.status == 200 and got.body == "new at [fd7a:115c:a1e0::9]:8080", got.body)
    end,
  })
  assert(table.concat(asked, ",") == "first.test:80,fd7a:115c:a1e0::9:8080", table.concat(asked, ","))
end

local function test_https_over_a_dialed_connection_verifies_the_url_host()
  local asked: mut {string} = {}
  local ca = TlsFixture.read("ca.pem")
  served({
    ports = { 443 },
    tls = true,
    handle = function(req: Server.Request): Server.Reply
      local info = assert(req.tls)
      return { status = 200, body = "secure " .. tostring(info.server_name) }
    end,
    client = function(a: Netstack.Stack)
      local got = assert(Http.get("https://node.a.test/",
        { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, dial = to_b(a, asked) }))
      assert(got.status == 200 and got.body == "secure node.a.test", got.body)
      -- A name the certificate does not hold fails, as over the network.
      local _, why = Http.get("https://other.test/",
        { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, dial = to_b(a, asked) })
      assert(why ~= nil and why.message:find("the certificate does not match the name asked for", 1, true) ~= nil, tostring(why))
    end,
  })
  assert(table.concat(asked, ",") == "node.a.test:443,other.test:443", table.concat(asked, ","))
end

--- A request over TLS over a stack that ends while its body is still
--- going out, by an answer that came first or a limit, fails or is
--- answered alone: its sending task ends too, and the run goes on.
local function test_an_https_upload_cut_short_leaves_the_run_going()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local asked: mut {string} = {}
  local ca = TlsFixture.read("ca.pem")
  local big = ("x"):rep(8 << 20)
  local ended = false
  served({
    ports = { 443 },
    tls = true,
    -- A body past its limit is answered unread, by a 413.
    body_limit = function(req: Server.Request): integer?
      return if req.path == "/slow" then #big else 100 end
    end,
    handle = function(_: Server.Request): Server.Reply
      local _, _ = Clock.sleep(Clock.ms(200))
      return { status = 200, body = "late" }
    end,
    client = function(a: Netstack.Stack)
      local function send(path: string, timeout_ns: integer): (Http.Reply) | (nil, Failure)
        return Http.request("POST", "https://node.a.test" .. path,
          { timeout_ns = timeout_ns, body = big, roots = "none", ca = ca, dial = to_b(a, asked) })
      end
      for _ = 1, 5 do
        local got, why = send("/", Clock.seconds(20))
        assert(got ~= nil and got.status == 413, tostring(why))
        local late, cut = send("/slow", Clock.ms(60))
        assert(late == nil and cut.kind == "timeout", tostring(cut))
      end
      ended = true
    end,
  })
  assert(ended)
end

local function test_a_failed_dial_fails_the_request_with_its_failure()
  Poll.run(function()
    local _, why = Http.get("http://nowhere.test:81/", {
      timeout_ns = Clock.seconds(10),
      dial = function(host: string, port: integer): (Net.Conn) | (nil, Failure)
        return nil, Failure.timeout("no route to " .. host .. ":" .. tostring(port))
      end,
    })
    assert(why ~= nil, "the request succeeded")
    assert(why.message == "http: cannot dial nowhere.test port 81: no route to nowhere.test:81", why.message)
    assert(why.kind == "timeout", why.kind)
  end)
end

local function test_dial_is_refused_outside_a_task_and_beside_via()
  local dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
    return nil, Failure.new("unused")
  end
  local ok, why = pcall(function()
    local _, _ = Http.get("http://x.test/", { timeout_ns = Clock.seconds(1), dial = dial })
  end)
  assert(not ok and tostring(why):find("needs a task of Poll.run", 1, true) ~= nil, tostring(why))
  Poll.run(function()
    local beside, trouble = pcall(function()
      local _, _ = Http.get("http://x.test/",
        { timeout_ns = Clock.seconds(1), dial = dial, via = Net.unix("/nonexistent") })
    end)
    assert(not beside and tostring(trouble):find("no opts.via", 1, true) ~= nil, tostring(trouble))
  end)
end

local function test_the_run_ends_once_an_https_response_is_closed()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local ca = TlsFixture.read("ca.pem")
  local asked: mut {string} = {}
  local began = Clock.monotonic_ns()
  served({
    ports = { 443 },
    tls = true,
    handle = function(_: Server.Request): Server.Reply return { status = 200, body = "once" } end,
    client = function(a: Netstack.Stack)
      local got = assert(Http.get("https://node.a.test/",
        { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, dial = to_b(a, asked) }))
      assert(got.body == "once", got.body)
      local _, _ = Clock.sleep(Clock.ms(300))
    end,
  })
  local took = Clock.monotonic_ns() - began
  assert(took < Clock.seconds(10), tostring(took))
end

local function test_a_dial_still_running_ends_with_its_request()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local began = Clock.monotonic_ns()
  local ended = "no"
  Poll.run(function()
    local _, why = Http.get("http://slow.test/", {
      timeout_ns = Clock.ms(300),
      dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
        local slept, cut = Clock.sleep(Clock.seconds(20))
        ended = if slept then "slept" else cut.kind end
        return nil, Failure.new("too late")
      end,
    })
    assert(why ~= nil and why.kind == "timeout", tostring(why))
  end)
  local took = Clock.monotonic_ns() - began
  assert(took < Clock.seconds(10), tostring(took))
  assert(ended == "cancelled", ended)
end

local function test_a_dial_that_raises_fails_its_request_alone()
  Poll.run(function()
    local other = Poll.spawn(function() local _, _ = Clock.sleep(Clock.ms(50)) end)
    local _, why = Http.get("http://raises.test/", {
      timeout_ns = Clock.seconds(10),
      dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure) error("boom") end,
    })
    assert(why ~= nil and why.message:find("http: cannot dial raises.test port 80: the dial raised: ", 1, true) ~= nil,
      tostring(why))
    assert(other:join(Clock.seconds(5)))
  end)
end

--- The server's peer port for each request, which names the connection
--- the request came over.
local function noting_ports(ports: mut {integer}, body: string): function(req: Server.Request): Server.Reply
  return function(req: Server.Request): Server.Reply
    local port = assert(assert(req.peer).port)
    ports[#ports + 1] = port
    return { status = 200, body = body }
  end
end

local function test_a_later_request_with_the_same_dial_reuses_its_connection()
  local asked: mut {string} = {}
  local other_asked: mut {string} = {}
  local ports: mut {integer} = {}
  served({
    ports = { 80 },
    handle = noting_ports(ports, "same"),
    client = function(a: Netstack.Stack)
      local dial = to_b(a, asked)
      for _ = 1, 3 do
        local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(20), dial = dial }))
        assert(got.body == "same", got.body)
      end
      -- Another dial never takes a connection of this one's, though its
      -- host and port are the same.
      local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(20), dial = to_b(a, other_asked) }))
      assert(got.body == "same", got.body)
    end,
  })
  assert(#asked == 1, table.concat(asked, ","))
  assert(#other_asked == 1, table.concat(other_asked, ","))
  assert(#ports == 4, tostring(#ports))
  assert(ports[1] == ports[2] and ports[2] == ports[3], ("%d %d %d"):format(ports[1], ports[2], ports[3]))
  assert(ports[4] ~= ports[1], tostring(ports[4]))
end

local function test_a_later_https_request_reuses_its_connection()
  local ca = TlsFixture.read("ca.pem")
  local asked: mut {string} = {}
  local ports: mut {integer} = {}
  served({
    ports = { 443 },
    tls = true,
    handle = noting_ports(ports, "secure"),
    client = function(a: Netstack.Stack)
      local dial = to_b(a, asked)
      for _ = 1, 2 do
        local got = assert(Http.get("https://node.a.test/",
          { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, dial = dial }))
        assert(got.body == "secure", got.body)
      end
    end,
  })
  assert(#asked == 1, table.concat(asked, ","))
  assert(#ports == 2 and ports[1] == ports[2], tostring(ports[1]) .. " " .. tostring(ports[2]))
end

local function test_a_kept_connection_the_server_closed_is_dialed_again()
  local _time <close> = Testing.hold()
  local asked: mut {string} = {}
  local ports: mut {integer} = {}
  served({
    ports = { 80 },
    idle_ns = Clock.ms(50),
    handle = noting_ports(ports, "again"),
    client = function(a: Netstack.Stack)
      local dial = to_b(a, asked)
      for _ = 1, 2 do
        local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(20), dial = dial }))
        assert(got.body == "again", got.body)
        local _, _ = Clock.sleep(Clock.ms(300))
      end
    end,
  })
  assert(#asked == 2, table.concat(asked, ","))
  assert(#ports == 2 and ports[1] ~= ports[2], tostring(ports[1]) .. " " .. tostring(ports[2]))
end

local function test_a_response_with_connection_close_keeps_nothing()
  local asked: mut {string} = {}
  served({
    ports = { 80 },
    handle = function(_: Server.Request): Server.Reply
      return { status = 200, close = true, body = "bye" }
    end,
    client = function(a: Netstack.Stack)
      local dial = to_b(a, asked)
      for _ = 1, 2 do
        local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(20), dial = dial }))
        assert(got.body == "bye", got.body)
      end
    end,
  })
  assert(#asked == 2, table.concat(asked, ","))
end

local function test_a_dial_to_a_loopback_url_shares_no_connection_with_other_requests()
  local dialed = 0
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    dialed = dialed + 1
    return Net.connect(Net.tcp("127.0.0.1", port))
  end
  local ports: mut {integer} = {}
  local said = assert(Server.serving({ handle = noting_ports(ports, "loop") }, function(address: Net.Address)
    local url = "http://127.0.0.1:" .. tostring(address.port) .. "/"
    for _, over in ipairs({ "dial", "plain", "dial" }) do
      local got, why = Http.get(url, { timeout_ns = Clock.seconds(5), dial = if over == "dial" then dial else nil end })
      assert(got ~= nil and got.body == "loop", over .. ": " .. tostring(why))
    end
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(dialed == 1, tostring(dialed))
  assert(#ports == 3 and ports[1] == ports[3] and ports[2] ~= ports[1],
    ("%s %s %s"):format(tostring(ports[1]), tostring(ports[2]), tostring(ports[3])))
end

local function test_a_connection_kept_from_an_earlier_run_gives_way_to_a_new_one()
  -- The first run's stacks are gone by the second, and with them what
  -- its kept connection went over: it is given up, and the same dial
  -- called again, now to the new stacks.
  local current: Netstack.Stack? = nil
  local asked = 0
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    asked = asked + 1
    return assert(current):dial("100.64.0.2", port, { timeout_ns = Clock.seconds(10) })
  end
  for round = 1, 2 do
    served({
      ports = { 80 },
      handle = function(_: Server.Request): Server.Reply return { status = 200, body = "round" } end,
      client = function(a: Netstack.Stack)
        current = a
        local got, why = Http.get("http://peer.test/", { timeout_ns = Clock.seconds(10), dial = dial })
        assert(got ~= nil and got.body == "round", tostring(round) .. ": " .. tostring(why) .. " asked " .. tostring(asked))
      end,
    })
  end
  assert(asked == 2, tostring(asked))
end

local function test_closing_a_finished_response_leaves_the_next_request_on_its_connection_be()
  -- Each held response is read to its end and still open while the
  -- download goes over the connection it used, which closing them
  -- meanwhile must leave be.
  local asked: mut {string} = {}
  local big = string.rep("0123456789abcdef", 256 * 1024) -- 4 MiB
  served({
    ports = { 80 },
    handle = function(req: Server.Request): Server.Reply
      if req.path == "/down" then return { status = 200, body = big } end
      return { status = 200, body = "h" }
    end,
    client = function(a: Netstack.Stack)
      local dial = to_b(a, asked)
      for round = 1, 4 do
        local helds: mut {Http.Response} = {}
        for _ = 1, 4 do
          local held = assert(Http.open("http://peer.test/held", { timeout_ns = Clock.seconds(20), dial = dial }))
          assert(Stream.read_all(held))
          helds[#helds + 1] = held
        end
        local closer = Poll.spawn(function()
          local _, _ = Clock.sleep(Clock.ms(round))
          for _, held in ipairs(helds) do
            local _, _ = held:close()
          end
        end)
        local got, why = Http.get("http://peer.test/down", { timeout_ns = Clock.seconds(10), dial = dial })
        assert(got ~= nil and got.body == big, tostring(round) .. ": " .. tostring(why))
        assert(closer:join())
      end
    end,
  })
  assert(#asked == 1, table.concat(asked, ","))
end

local function test_a_finished_response_left_open_lets_the_run_end()
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    return Net.connect(Net.tcp("127.0.0.1", port))
  end
  local began = Clock.monotonic_ns()
  local left: Http.Response? = nil
  local said = assert(Server.serving({
    handle = function(_: Server.Request): Server.Reply return { status = 200, body = "x" } end,
  }, function(address: Net.Address)
    local response = assert(Http.open("http://h.test:" .. tostring(address.port) .. "/",
      { timeout_ns = Clock.seconds(5), dial = dial }))
    assert(Stream.read_all(response))
    left = response -- read to its end, never closed
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(left ~= nil)
  local took = Clock.monotonic_ns() - began
  assert(took < Clock.seconds(3), tostring(took))
end

local function test_a_timeout_is_not_hidden_by_a_kept_connection_given_up()
  local _time <close> = Testing.hold()
  local current: Netstack.Stack? = nil
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    return assert(current):dial("100.64.0.2", port, { timeout_ns = Clock.seconds(10) })
  end
  for round = 1, 2 do
    served({
      ports = { 80 },
      handle = function(_: Server.Request): Server.Reply
        if round == 2 then local _, _ = Clock.sleep(Clock.seconds(2)) end
        return { status = 200, body = "round" }
      end,
      client = function(a: Netstack.Stack)
        current = a
        local got, why = Http.get("http://peer.test/", { timeout_ns = Clock.ms(500), dial = dial })
        if round == 1 then
          assert(got ~= nil, tostring(why))
        else
          assert(why ~= nil and why.kind == "timeout", tostring(why))
        end
      end,
    })
  end
end

--- Serves `handle` at a loopback TCP port, over TLS with A's pair
--- when `tls` is set, and runs `client` with the port in a task of the
--- same run; stops the server once it returns.
local function served_at_loopback(tls: boolean, handle: function(req: Server.Request): Server.Reply,
                                  client: function(port: integer))
  local certs: Tls.Certs? = nil
  if tls then
    local made = Tls.certs(Tls.static({ TlsFixture.pair("a") }))
    assert(made:load())
    certs = made
  end
  local said = assert(Server.serving({ tls = certs, handle = handle }, function(address: Net.Address)
    client(assert(address.port))
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A `dial` to this machine's `port`, counting its calls in `calls`.
local record Calls
  mut count: integer
end

local function to_loopback(calls: Calls): function(host: string, port: integer): (Net.Conn) | (nil, Failure)
  return function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    calls.count = calls.count + 1
    return Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(10) })
  end
end

local function test_a_dialed_socket_carries_large_bodies_both_ways_and_is_kept()
  local big = string.rep("0123456789abcdef", 256 * 1024)
  -- Past what is written before the response is read, under the server's
  -- 1 MiB limit.
  local sent = string.rep("0123456789abcdef", 48 * 1024)
  local function handle(req: Server.Request): Server.Reply
    if req.path == "/big" then return { status = 200, body = big } end
    local body = assert(Stream.read_all(req.body))
    return { status = 200, body = "got " .. tostring(#body) }
  end
  for _, tls in ipairs({ true, false }) do
    local calls: Calls = { count = 0 }
    local dial = to_loopback(calls)
    served_at_loopback(tls, handle, function(port: integer)
      local base = (if tls then "https://node.a.test:" else "http://peer.test:" end) .. tostring(port)
      local ca = TlsFixture.read("ca.pem")
      local got = assert(Http.get(base .. "/big",
        { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, dial = dial, max_bytes = #big }))
      assert(got.status == 200 and got.body == big, tostring(#got.body))
      local posted = assert(Http.request("POST", base .. "/echo",
        { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, body = sent, dial = dial }))
      assert(posted.status == 200 and posted.body == "got " .. tostring(#sent), posted.body)
    end)
    assert(calls.count == 1, tostring(calls.count))
  end
end

--- Accepts at a loopback port and runs `serve` with each connection and
--- its number, one after another, while `client` runs with the port,
--- in a task of a run it is in already, too.
local function scripted(serve: function(conn: Net.Conn, n: integer), client: function(port: integer))
  Poll.within(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    -- Ended with the client: a kept connection stays open past it.
    local tasks: mut {Poll.Task} = {}
    tasks[1] = Poll.spawn(function()
      local n = 0
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        n = n + 1
        local number = n
        local task = Poll.spawn(function()
          conn:set_timeout(Clock.seconds(10))
          serve(conn, number)
          local _, _ = conn:close()
        end)
        tasks[#tasks + 1] = task
      end
    end)
    client(assert(listener.address.port))
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
end

--- Reads one request with no body, or as far as its head: its bytes.
local function asked_of(conn: Net.Conn): string
  local text = ""
  while text:find("\r\n\r\n", 1, true) == nil do
    local chunk = conn:read()
    if chunk == nil or chunk == false then return text end
    text = text .. chunk
  end
  return text
end

--- A response with `body` and `extra` header lines.
local function reply(status: string, extra: string, body: string): string
  return ("HTTP/1.1 %s\r\n%sContent-Length: %d\r\n\r\n%s"):format(status, extra, #body, body)
end

--- The security review's case: a server that times an idle connection
--- out says so with a 408, which the next request must not take for its
--- own response.
local function test_bytes_that_came_on_an_idle_connection_answer_no_request()
  local calls: Calls = { count = 0 }
  local dial = to_loopback(calls)
  local seen: mut {string} = {}
  scripted(function(conn: Net.Conn, n: integer)
    local text = asked_of(conn)
    seen[#seen + 1] = text
    assert(conn:write(reply("200 OK", "", "answer " .. tostring(n))))
    if n > 1 then return end
    assert(conn:write(reply("408 Request Timeout", "", "too slow")))
    -- Left open: only the bytes say that it is spent.
    local _, _ = conn:read()
  end, function(port: integer)
    local url = "http://peer.test:" .. tostring(port) .. "/"
    local first = assert(Http.get(url, { timeout_ns = Clock.seconds(10), dial = dial }))
    assert(first.body == "answer 1", first.body)
    local _, _ = Clock.sleep(Clock.ms(50))
    local second = assert(Http.request("POST", url, { timeout_ns = Clock.seconds(10), body = "", dial = dial }))
    assert(second.status == 200 and second.body == "answer 2", second.body)
  end)
  assert(calls.count == 2, tostring(calls.count))
  assert(seen[2]!:find("POST / HTTP/1.1\r\n", 1, true) == 1, seen[2])
end

--- A server that closes a kept connection as a request goes over it may
--- have acted on the request: one safe to repeat is sent again, and any
--- other fails.
local function test_only_an_idempotent_request_is_sent_again_where_a_kept_connection_ends()
  for _, method in ipairs({ "GET", "POST" }) do
    local calls: Calls = { count = 0 }
    local dial = to_loopback(calls)
    scripted(function(conn: Net.Conn, n: integer)
      local _ = asked_of(conn)
      assert(conn:write(reply("200 OK", "", tostring(n))))
      if n == 1 then local _ = asked_of(conn) end
    end, function(port: integer)
      local url = "http://peer.test:" .. tostring(port) .. "/"
      assert(assert(Http.get(url, { timeout_ns = Clock.seconds(10), dial = dial })).body == "1")
      local got, why = Http.request(method, url, { timeout_ns = Clock.seconds(10), dial = dial })
      if method == "GET" then
        assert(got ~= nil and got.body == "2", tostring(why))
      else
        assert(got == nil and tostring(why):find(("http: the connection to peer.test port %d failed: "):format(port), 1, true) == 1,
          tostring(why))
      end
    end)
    assert(calls.count == (if method == "GET" then 2 else 1 end), method .. " " .. tostring(calls.count))
  end
end

--- One response of a scripted server to one request: what `client`'s
--- options make of `bytes`, and what the request was.
local function answered(bytes: string, opts: Http.RequestOptions, method?: string, userinfo?: string): Http.Reply?, string, string
  local got: Http.Reply? = nil
  local said, seen = "", ""
  scripted(function(conn: Net.Conn, _: integer)
    seen = asked_of(conn)
    local _, _ = conn:write(bytes)
  end, function(port: integer)
    local url = "http://" .. (userinfo or "") .. "peer.test:" .. tostring(port) .. "/a/../b?q#f"
    local copy: Http.RequestOptions = {
      timeout_ns = opts.timeout_ns, headers = opts.headers, body = opts.body, follow = opts.follow,
      dial = to_loopback({ count = 0 }),
    }
    local body, why = Http.request(method or "GET", url, copy)
    got, said = body, tostring(why)
  end)
  return got, said, seen
end

local function test_the_request_line_and_the_headers_are_as_curl_writes_them()
  local T = Clock.seconds(10)
  local got, why, seen = answered(reply("200 OK", "Set-Cookie: a=1, x\r\nSet-Cookie: b=2\r\nVary: A\r\nvary: B\r\n", "ok"),
    { timeout_ns = T, headers = { ["X-Api-Key"] = "k", ["User-Agent"] = "" } }, "GET", "us%3Aer:pa:ss@")
  assert(got ~= nil, why)
  assert(got.headers["set-cookie"] == "a=1, x\nb=2", got.headers["set-cookie"])
  assert(got.headers["vary"] == "A, B", got.headers["vary"])
  assert(seen:find("^GET /b%?q HTTP/1.1\r\nHost: peer.test:%d+\r\n") == 1, seen)
  assert(seen:find("\r\nAuthorization: Basic dXM6ZXI6cGE6c3M=\r\n", 1, true) ~= nil, seen)
  assert(seen:find("\r\nX-Api-Key: k\r\n", 1, true) ~= nil, seen)
  assert(seen:find("\r\nAccept: */*\r\n", 1, true) ~= nil, seen)
  assert(seen:lower():find("user-agent", 1, true) == nil, seen)
  local _, _, posted = answered(reply("200 OK", "", ""), { timeout_ns = T }, "POST")
  assert(posted:find("\r\nContent-Length: 0\r\n", 1, true) ~= nil, posted)
end

local function test_a_malformed_escape_in_the_user_info_is_refused_before_a_connection()
  Poll.run(function()
    for _, info in ipairs({ "bob:50%", "b%zzb:pw" }) do
      local dialed: Calls = { count = 0 }
      local got, why = Http.request("GET", "http://" .. info .. "@peer.test/", { timeout_ns = Clock.seconds(10), dial = to_loopback(dialed) })
      assert(got == nil and why.message:find("not followed by two hex digits", 1, true) ~= nil, tostring(why))
      assert(why.message:find("bob", 1, true) == nil and dialed.count == 0, why.message)
    end
  end)
end

local function test_a_malformed_escape_in_the_user_info_of_a_redirect_is_refused()
  local requests = 0
  scripted(function(conn: Net.Conn, n: integer)
    requests = n
    local _ = asked_of(conn)
    local _, _ = conn:write(reply("302 Found", "Location: http://bob:50%@other.test/x\r\n", ""))
  end, function(port: integer)
    local got, why = Http.request("GET", "http://peer.test:" .. tostring(port) .. "/",
      { timeout_ns = Clock.seconds(10), dial = to_loopback({ count = 0 }) })
    assert(got == nil and tostring(why):find("not followed by two hex digits", 1, true) ~= nil, tostring(why))
    assert(tostring(why):find("50%", 1, true) == nil, tostring(why))
  end)
  assert(requests == 1)
end

local function test_a_response_is_read_past_interim_ones_and_a_malformed_one_fails()
  local T = Clock.seconds(10)
  local got, why = answered("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: </x>\r\n\r\n" ..
      reply("200 OK", "", "final"), { timeout_ns = T })
  assert(got ~= nil and got.body == "final" and got.headers["link"] == nil, why)
  local whole = answered("HTTP/1.1 200 OK\r\n\r\nto the end", { timeout_ns = T })
  assert(whole ~= nil and whole.body == "to the end")
  local headed = answered("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n", { timeout_ns = T }, "HEAD")
  assert(headed ~= nil and headed.body == "" and headed.headers["content-length"] == "9")
  for _, bad in ipairs({
      "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!",
      "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nshort",
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\n\r\n",
      "nonsense\r\n\r\n",
      "",
  }) do
    local none, said = answered(bad, { timeout_ns = T })
    assert(none == nil and said:find("http: the connection to peer.test port", 1, true) == 1, bad .. " gave " .. said)
  end
end

local function test_a_connection_is_not_kept_past_what_its_response_allows()
  for name, bytes in pairs({
      close = reply("200 OK", "Connection: keep-alive, Close\r\n", "x"),
      extra = reply("200 OK", "", "x") .. "HTTP",
      old = "HTTP/1.0 200 OK\r\nContent-Length: 1\r\n\r\nx",
  }) do
    local calls: Calls = { count = 0 }
    local dial = to_loopback(calls)
    scripted(function(conn: Net.Conn, _: integer)
      while asked_of(conn) ~= "" do
        if conn:write(bytes) == nil then return end
      end
    end, function(port: integer)
      for _ = 1, 2 do
        local got = assert(Http.get("http://peer.test:" .. tostring(port) .. "/", { timeout_ns = Clock.seconds(10), dial = dial }))
        assert(got.body == "x", got.body)
      end
    end)
    assert(calls.count == 2, name .. ": " .. tostring(calls.count))
  end
end

--- A redirect goes over the same connection where it stays at the
--- origin, and drops a credential and refuses the body where it does not.
local function test_a_redirect_keeps_the_connection_and_leaves_credentials_at_their_origin()
  local calls: Calls = { count = 0 }
  local dial = to_loopback(calls)
  local seen: mut {string} = {}
  scripted(function(conn: Net.Conn, _: integer)
    while true do
      local text = asked_of(conn)
      if text == "" then return end
      seen[#seen + 1] = text
      local bytes = if text:find("^%u+ /away") ~= nil then
        reply("307 Temporary Redirect", "Location: \r\nLocation: http://other.test:9/\r\n", "")
        elseif text:find("^%u+ /here") ~= nil then reply("302 Found", "Location: /there\r\n", "moved")
        else reply("200 OK", "", "there") end
      if conn:write(bytes) == nil then return end
    end
  end, function(port: integer)
    local base = "http://us:er@peer.test:" .. tostring(port)
    local headers = { ["X-Api-Key"] = "k" }
    local got = assert(Http.get(base .. "/here", { timeout_ns = Clock.seconds(10), headers = headers, dial = dial }))
    assert(got.body == "there", got.body)
    assert(calls.count == 1, tostring(calls.count))
    assert(seen[2]!:find("X-Api-Key: k", 1, true) ~= nil and seen[2]!:find("Authorization: Basic", 1, true) ~= nil, seen[2])
    local none, why = Http.request("POST", base .. "/away",
      { timeout_ns = Clock.seconds(10), body = "secret", headers = headers, dial = dial })
    assert(none == nil and tostring(why):find("another origin would send the request's body there", 1, true) ~= nil, tostring(why))
    local gone: string = ""
    scripted(function(conn: Net.Conn, _: integer)
      gone = asked_of(conn)
      assert(conn:write(reply("200 OK", "", "")))
    end, function(there: integer)
      local across = function(host: string, _: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(Net.tcp("127.0.0.1", if host == "other.test" then there else port end))
      end
      assert(Http.get(base .. "/away", { timeout_ns = Clock.seconds(10), headers = headers, dial = across }))
    end)
    assert(gone:find("^GET / HTTP/1.1") ~= nil, gone)
    assert(gone:find("X-Api-Key", 1, true) == nil and gone:find("Authorization", 1, true) == nil, gone)
  end)
end

--- A kept connection serves only a request that asks the same of its
--- TLS: one made with no pin is no answer to a request with one.
local function test_a_kept_connection_serves_no_request_with_other_tls_options()
  local calls: Calls = { count = 0 }
  local dial = to_loopback(calls)
  served_at_loopback(true, function(_: Server.Request): Server.Reply
    return { status = 200, body = "x" }
  end, function(port: integer)
    local url = "https://node.a.test:" .. tostring(port) .. "/"
    local ca = TlsFixture.read("ca.pem")
    assert(Http.get(url, { timeout_ns = Clock.seconds(10), roots = "none", ca = ca, dial = dial }))
    local pinned, why = Http.get(url, { timeout_ns = Clock.seconds(10), roots = "none", ca = ca, dial = dial,
      pin = "sha256//" .. ("A"):rep(43) .. "=" })
    assert(pinned == nil, "a pin the server's key does not match was taken")
    assert(tostring(why):find("pin", 1, true) ~= nil, tostring(why))
    local trusting, unverified = Http.get(url, { timeout_ns = Clock.seconds(10), roots = "none", ca = TlsFixture.read("a.pem"), dial = dial })
    assert(trusting == nil, tostring(unverified))
  end)
  assert(calls.count == 3, tostring(calls.count))
end

--- A Reader over `chunks`, failing at its end where `fails`.
local class Chunks is Stream.Reader
  mut at: integer
  chunks: {string}
  fails: boolean
  skip?: function(Chunks, n: integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    self.at = self.at + 1
    local chunk = self.chunks[self.at]
    if chunk ~= nil then return chunk end
    if self.fails then return nil, Failure.new("the disk went away") end
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A body that starts, and gives no more for a while.
local class Stalled is Stream.Reader
  mut first: boolean
  --- Asked for more than it gave at first.
  mut asked: boolean
  skip?: function(Stalled, n: integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.first then
      self.first = false
      return "half"
    end
    self.asked = true
    local _, _ = Clock.sleep(Clock.seconds(2))
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local function test_a_reader_body_goes_over_a_dialed_connection()
  local lengths: mut {string} = {}
  served_at_loopback(false, function(req: Server.Request): Server.Reply
    local length = tostring(req.length)
    lengths[#lengths + 1] = length
    local body, _ = Stream.read_all(req.body)
    return { status = 200, body = body or "" }
  end, function(port: integer)
    local url = "http://peer.test:" .. tostring(port) .. "/"
    local dial = to_loopback({ count = 0 })
    local function put(chunks: {string}, length: integer?, fails: boolean): Http.Reply?, string
      local body: Chunks = { at = 0, chunks = chunks, fails = fails, skip = nil }
      local got, why = Http.request("PUT", url, { timeout_ns = Clock.seconds(10), body = body, body_length = length, dial = dial })
      return got, tostring(why)
    end
    local long = ("z"):rep(40000)
    local chunked, why = put({ "one", "", long }, nil, false)
    assert(chunked ~= nil and chunked.body == "one" .. long, why)
    local sized, unsized = put({ "one", long }, 40003, false)
    assert(sized ~= nil and sized.body == "one" .. long, unsized)
    local failed, trouble = put({ "one" }, nil, true)
    assert(failed == nil and trouble == "http: cannot read the request's body: the disk went away", trouble)
    local short, said = put({ "one" }, 4, false)
    assert(short == nil and said == "http: the request's body ended after 3 bytes, short of opts.body_length, 4", said)
    local over, past = put({ "one", "two" }, 3, false)
    assert(over == nil and past == "http: the request's body is longer than opts.body_length, 3 bytes", past)
  end)
  assert(lengths[1] == "nil" and lengths[2] == "40003", table.concat(lengths, ","))
end

--- A server that answers before it reads a large body, and never reads
--- it, is heard.
local function test_a_large_body_the_server_refuses_unread_gets_its_answer()
  scripted(function(conn: Net.Conn, _: integer)
    local _ = asked_of(conn)
    assert(conn:write(reply("413 Content Too Large", "Connection: close\r\n", "no")))
    local _, _ = Clock.sleep(Clock.ms(200))
  end, function(port: integer)
    local got, why = Http.request("POST", "http://peer.test:" .. tostring(port) .. "/",
      { timeout_ns = Clock.seconds(10), body = ("x"):rep(32 << 20), dial = to_loopback({ count = 0 }) })
    assert(got ~= nil and got.status == 413 and got.body == "no", tostring(why))
  end)
end

local function test_a_transfer_slower_than_low_speed_bytes_fails_and_a_slow_reader_does_not()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  scripted(function(conn: Net.Conn, n: integer)
    local _ = asked_of(conn)
    assert(conn:write("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n"))
    if n == 2 then assert(conn:write(("x"):rep(1000))) end
    for _ = 1, 100 do
      if conn:write("x") == nil then return end
      local slept = Clock.sleep(Clock.ms(20))
      if not slept then return end
    end
  end, function(port: integer)
    local url = "http://peer.test:" .. tostring(port) .. "/"
    local opts: Http.OpenOptions = { timeout_ns = Clock.seconds(10), low_speed_bytes = 1000, low_speed_ns = Clock.ms(200),
      dial = to_loopback({ count = 0 }) }
    local slow <close> = assert(Http.open(url, opts))
    local text, why = Stream.read_all(slow)
    assert(text == nil and why.kind == "timeout" and why.message:find("under opts.low_speed_bytes, 1000 a second, for 0.2 s", 1, true) ~= nil,
      tostring(why))
    local held <close> = assert(Http.open(url, opts))
    local _, _ = Clock.sleep(Clock.ms(500))
    assert(#assert(Stream.read_all(held)) == 1000)
  end)
end

--- A connection whose request was answered before all of its body went
--- is not kept: the rest of the body would be read as a request.
local function test_a_connection_answered_before_its_body_went_is_not_kept()
  local calls: Calls = { count = 0 }
  local dial = to_loopback(calls)
  scripted(function(conn: Net.Conn, _: integer)
    local _ = asked_of(conn)
    assert(conn:write(reply("413 Content Too Large", "", "no")))
    local _, _ = Clock.sleep(Clock.seconds(5))
  end, function(port: integer)
    local url = "http://peer.test:" .. tostring(port) .. "/"
    for _, body in ipairs({ ("x"):rep(32 << 20), "" }) do
      local got = assert(Http.request("POST", url, { timeout_ns = Clock.seconds(10), body = body, dial = dial }))
      assert(got.status == 413, tostring(got.status))
    end
  end)
  assert(calls.count == 2, tostring(calls.count))
end

--- A refusal cut short over TLS, which ends with a word of its own, is no
--- whole answer: the failure says what cut it.
local function test_a_refusal_cut_short_over_tls_fails()
  local _time <close> = Testing.hold()
  local stalled: Stalled = { first = true, asked = false, skip = nil }
  served_at_loopback(true, function(_: Server.Request): Server.Reply
    return { status = 403, body = stalled }
  end, function(there: integer)
    -- A relay that closes the client's socket once the answer's start is through.
    scripted(function(conn: Net.Conn, _: integer)
      local up <close>: Net.Conn = assert(Net.connect(Net.tcp("127.0.0.1", there)))
      local asking = Poll.spawn(function()
        while true do
          local chunk = conn:read()
          if chunk == nil or chunk == false then return end
          if not up:write(chunk) then return end
        end
      end)
      up:set_timeout(Clock.ms(100))
      while true do
        local chunk, why = up:read()
        if chunk == false then break end
        if chunk ~= nil then
          assert(conn:write(chunk))
        elseif why.kind ~= "timeout" or stalled.asked then
          break
        end
      end
      asking:kill()
    end, function(port: integer)
      local got, why = Http.request("POST", "https://node.a.test:" .. tostring(port) .. "/",
        { timeout_ns = Clock.seconds(10), body = "x", roots = "none", ca = TlsFixture.read("ca.pem"), dial = to_loopback({ count = 0 }) })
      assert(got == nil and why.message:find("failed, after the server answered 403: ", 1, true) ~= nil and
          why.message:find("close_notify", 1, true) ~= nil, tostring(why))
    end)
  end)
end

--- The time a write takes, and what it moved, count together.
local function test_a_body_sent_before_a_slow_answer_counts_as_moved()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  scripted(function(conn: Net.Conn, _: integer)
    local _ = asked_of(conn)
    local _, _ = Clock.sleep(Clock.ms(350))
    assert(conn:write(reply("200 OK", "", "ok")))
  end, function(port: integer)
    local dial = function(_: string, to: integer): (Net.Conn) | (nil, Failure)
      return Net.connect(Net.tcp("127.0.0.1", to))
    end
    local got, why = Http.request("POST", "http://peer.test:" .. tostring(port) .. "/",
      { timeout_ns = Clock.seconds(10), body = ("x"):rep(60000), low_speed_bytes = 1000, low_speed_ns = Clock.ms(300), dial = dial })
    assert(got ~= nil and got.body == "ok", tostring(why))
  end)
end

--- A request killed before its response, in a redirect's body and in
--- the final body: its connection ends, and so the task that writes its
--- body, though the peer never closes.
local function test_a_killed_request_ends_its_connection()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  -- The collector would close what no one holds, and hide a leak.
  collectgarbage("stop")
  local _restart <close> = Defer.new(function() collectgarbage("restart") end)
  for _, answer in ipairs({ "", "HTTP/1.1 303 See Other\r\nLocation: /b\r\nContent-Length: 10\r\n\r\n",
      "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\n", "HTTP/1.1 404 Not Found\r\nContent-Length: 10\r\n\r\n" }) do
    local heard, ended = false, false
    scripted(function(conn: Net.Conn, _: integer)
      local _ = asked_of(conn)
      if answer ~= "" then assert(conn:write(answer)) end
      heard = true
      -- Reads nothing until the client is gone.
      local _, _ = Clock.sleep(Clock.ms(200))
      while true do
        local chunk, why = conn:read()
        if chunk == false or (chunk == nil and why!.kind == "other") then ended = true end
        if chunk == nil or chunk == false then return end
      end
    end, function(port: integer)
      local asking = Poll.spawn(function()
        local _, _ = Http.request("POST", "http://peer.test:" .. tostring(port) .. "/",
          { timeout_ns = Http.FOREVER, body = ("x"):rep(32 << 20), fail_status = true, dial = to_loopback({ count = 0 }) })
      end)
      while not heard do local _, _ = Clock.sleep(Clock.ms(5)) end
      local _, _ = Clock.sleep(Clock.ms(50))
      asking:kill()
      local until_ns = Clock.monotonic_ns() + Clock.seconds(5)
      while not ended and Clock.monotonic_ns() < until_ns do
        local _, _ = Clock.sleep(Clock.ms(5))
      end
    end)
    assert(ended, "the connection outlived its request: " .. answer)
  end
end

local function test_a_kept_connection_closes_when_its_run_ends()
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local taken: Net.Conn? = nil
  Poll.run(function()
    local server = Poll.spawn(function()
      local conn = assert(listener:accept())
      taken = conn
      local _ = asked_of(conn)
      assert(conn:write(reply("200 OK", "", "ok")))
    end)
    local got = assert(Http.get("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
      return Net.connect(listener.address)
    end }))
    assert(got.body == "ok")
    assert(server:join())
    local kept = assert(taken)
    kept:set_timeout(Clock.ms(20))
    local early, why = kept:read()
    assert(early == nil and why!.kind == "timeout", "the connection was not kept")
  end)
  local conn <close> = assert(taken)
  conn:set_timeout(Clock.seconds(5))
  assert(conn:read() == false)
end

--- Stacks no task runs any more keep their connections open and quiet:
--- a later run must not take one for a good one.
local function test_a_connection_of_an_ended_run_is_not_used_though_it_looks_open()
  local asked = 0
  local current: Netstack.Stack? = nil
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    asked = asked + 1
    return assert(current):dial("100.64.0.2", port, { timeout_ns = Clock.seconds(5) })
  end
  for round = 1, 2 do
    Poll.run(function()
      local stacks = NetstackFixture.pair()
      local a, b = stacks.a, stacks.b
      current = a
      local listener = assert(b:listen(80))
      local tasks = {
        Poll.spawn(function() a:run() end),
        Poll.spawn(function() b:run() end),
        Poll.spawn(function()
          local conn = assert(listener:accept())
          local _ = asked_of(conn)
          assert(conn:write(reply("200 OK", "", "ok")))
          local _, _ = conn:read()
        end),
      }
      local got, why = Http.get("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = dial })
      assert(got ~= nil and got.body == "ok", tostring(round) .. ": " .. tostring(why))
      for _, task in ipairs(tasks) do
        task:kill()
      end
    end)
  end
  assert(asked == 2, tostring(asked))
end

local function test_a_kept_connection_serves_no_request_with_another_identity_or_classical()
  local calls: Calls = { count = 0 }
  local dial = to_loopback(calls)
  local troubles = assert(Server.serving({
    tls = Tls.certs(Tls.static({ TlsFixture.pair("a") }),
      { clients = { ca = TlsFixture.read("client-ca.pem"), required = false } }),
    handle = function(req: Server.Request): Server.Reply
      local peer = assert(req.tls).peer
      return { status = 200, body = if peer ~= nil then "known" else "unknown" end }
    end,
  }, function(address: Net.Address)
    local url = "https://node.a.test:" .. tostring(assert(address.port)) .. "/"
    local record Case
      identity?: Tls.Pair
      classical: boolean
      body: string
      count: integer
    end
    local shown: Tls.Pair = TlsFixture.pair("client")
    local cases: {Case} = {
      { identity = shown, classical = false, body = "known", count = 1 },
      { identity = shown, classical = false, body = "known", count = 1 },
      { identity = nil, classical = false, body = "unknown", count = 2 },
      { identity = nil, classical = true, body = "unknown", count = 3 },
    }
    for _, case in ipairs(cases) do
      local got = assert(Http.get(url, { timeout_ns = Clock.seconds(10), roots = "none", ca = TlsFixture.read("ca.pem"), dial = dial,
        identity = case.identity, classical = case.classical }))
      assert(got.body == case.body, got.body)
      assert(calls.count == case.count, tostring(calls.count))
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_connect_timeout_bounds_a_dial_and_its_handshake()
  Poll.run(function()
    local opts: Http.GetOptions = {
      timeout_ns = Clock.seconds(20), connect_timeout_ns = Clock.ms(100),
      dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
        local _, _ = Clock.sleep(Clock.seconds(20))
        return nil, Failure.new("too late")
      end,
    }
    local began = Clock.monotonic_ns()
    local none, why = Http.get("http://slow.test/", opts)
    assert(none == nil and why.kind == "timeout", tostring(why))
    assert(Clock.monotonic_ns() - began < Clock.seconds(5))
  end)
  scripted(function(conn: Net.Conn, _: integer)
    while true do
      local chunk = conn:read()
      if chunk == nil or chunk == false then return end
    end
  end, function(port: integer)
    local none, why = Http.get("https://silent.test:" .. tostring(port) .. "/",
      { timeout_ns = Clock.seconds(20), connect_timeout_ns = Clock.ms(100), dial = to_loopback({ count = 0 }) })
    assert(none == nil and why.kind == "timeout", tostring(why))
  end)
end

local function test_a_connection_already_over_tls_is_refused_for_an_https_url()
  local ca = TlsFixture.read("ca.pem")
  served_at_loopback(true, function(_: Server.Request): Server.Reply
    return { status = 200, body = "x" }
  end, function(port: integer)
    local none, why = Http.get("https://node.a.test:" .. tostring(port) .. "/", { timeout_ns = Clock.seconds(10), roots = "none", ca = ca,
      dial = function(_: string, to: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(Net.tcp("127.0.0.1", to),
          { tls = assert(Tls.client({ roots = "none", ca = ca })), server_name = "node.a.test" })
      end })
    assert(none == nil and tostring(why):find("already over TLS", 1, true) ~= nil, tostring(why))
  end)
end

--- A response opened in one run and read to its end in another: its
--- connection is of the first.
local function test_a_connection_is_of_the_run_that_dialed_it()
  local asked = 0
  local stack: Netstack.Stack? = nil
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    asked = asked + 1
    return assert(stack):dial("100.64.0.2", port, { timeout_ns = Clock.seconds(5) })
  end
  local opened: Http.Response? = nil
  local function round(client: function())
    Poll.run(function()
      local stacks = NetstackFixture.pair()
      local a, b = stacks.a, stacks.b
      stack = a
      local listener = assert(b:listen(80))
      local tasks = {
        Poll.spawn(function() a:run() end),
        Poll.spawn(function() b:run() end),
        Poll.spawn(function()
          local conn = assert(listener:accept())
          local _ = asked_of(conn)
          assert(conn:write(reply("200 OK", "", "ok")))
          local _, _ = conn:read()
        end),
      }
      client()
      for _, task in ipairs(tasks) do
        task:kill()
      end
    end)
  end
  round(function()
    opened = assert(Http.open("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = dial }))
  end)
  round(function()
    local response = assert(opened)
    assert(response:read() == "ok")
    assert(response:read() == false)
    local got, why = Http.get("http://peer.test/", { timeout_ns = Clock.seconds(5), dial = dial })
    assert(got ~= nil and got.body == "ok", tostring(why))
  end)
  assert(asked == 2, tostring(asked))
end

--- An empty Location
--- before the real one does not hide it, and `opts.pin`, the key of the
--- URL's origin, lets no redirect leave it.
local function test_a_redirect_that_leaves_the_origin_drops_credentials_and_fails_with_a_pin()
  local seen: mut {string} = {}
  scripted(function(conn: Net.Conn, n: integer)
    local asked = asked_of(conn)
    seen[#seen + 1] = asked
    if n % 2 == 1 then
      assert(conn:write(reply("302 Found", "Location:\r\nLocation: http://other.test:81/\r\nConnection: close\r\n", "")))
    else
      assert(conn:write(reply("200 OK", "Connection: close\r\n", "ok")))
    end
  end, function(port: integer)
    local opts: Http.GetOptions = { timeout_ns = Clock.seconds(10), headers = { ["X-Api-Key"] = "secret" },
      dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
        return Net.connect(Net.tcp("127.0.0.1", port))
      end }
    local got = assert(Http.get("http://peer.test/", opts))
    assert(got.body == "ok", got.body)
    local pinned, why = Http.get("http://peer.test/", { timeout_ns = opts.timeout_ns, dial = opts.dial,
      pin = "sha256//" .. string.rep("A", 43) .. "=" })
    assert(pinned == nil and tostring(why):find("opts.pin does not pin", 1, true) ~= nil, tostring(why))
  end)
  assert(#seen == 3, tostring(#seen))
  assert(seen[1]!:find("secret", 1, true) ~= nil and seen[2]!:find("secret", 1, true) == nil, seen[2])
end

--- A redirect whose connection closes after it may have a body with no
--- end: it is not read.
local function test_a_redirect_with_an_endless_body_is_followed_at_once()
  local calls: Calls = { count = 0 }
  local began = Clock.monotonic_ns()
  scripted(function(conn: Net.Conn, n: integer)
    local _ = asked_of(conn)
    if n == 1 then
      assert(conn:write("HTTP/1.1 302 Found\r\nLocation: /b\r\nConnection: close\r\n\r\nand on"))
      local _, _ = Clock.sleep(Clock.seconds(8))
    else
      assert(conn:write(reply("200 OK", "", "ok")))
    end
  end, function(port: integer)
    local got = assert(Http.get("http://peer.test:" .. tostring(port) .. "/", { timeout_ns = Clock.seconds(5), dial = to_loopback(calls) }))
    assert(got.body == "ok", got.body)
  end)
  assert(calls.count == 2, tostring(calls.count))
  assert(Clock.monotonic_ns() - began < Clock.seconds(5))
end

--- A body whose second read waits, then fails.
local class Late is Stream.Reader
  mut asked: boolean
  mut failed: boolean
  skip?: function(Late, n: integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if not self.asked then
      self.asked = true
      return "first"
    end
    local _, _ = Clock.sleep(Clock.ms(100))
    self.failed = true
    return nil, Failure.new("the disk went away")
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A request whose body fails has failed, though the server answered
--- before it did.
local function test_a_body_that_fails_after_an_early_answer_fails_the_read()
  scripted(function(conn: Net.Conn, _: integer)
    local _ = asked_of(conn)
    assert(conn:write(reply("200 OK", "", "ok")))
    local more: string? = ""
    while more ~= nil do
      local chunk = conn:read()
      more = if chunk is string then chunk else nil end
    end
  end, function(port: integer)
    -- Its failure comes once the answer is in.
    local body: Late = { asked = false, failed = false, skip = nil }
    local response <close> = assert(Http.open("http://peer.test:" .. tostring(port) .. "/",
      { timeout_ns = Clock.seconds(10), method = "POST", body = body, dial = to_loopback({ count = 0 }) }))
    assert(response.status == 200)
    while not body.failed do local _, _ = Clock.sleep(Clock.ms(5)) end
    local got, why = response:read()
    assert(got == nil and tostring(why) == "http: cannot read the request's body: the disk went away", tostring(why))
  end)
end
