--- [`Http.Options.dial`]: requests whose connections are a
--- [`cosmic.netstack`] stack's, to cosmic's HTTP server on another stack
--- joined back to back with it, in plain HTTP and over TLS. The TLS
--- fixtures are testdata/tls's; its README says how they were made.

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Netstack = require("cosmic.netstack")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local raw_http = require("internal.cosmic.http")
local sys = require("cosmic.sys")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } }, loopback = { "127.0.0.1" } }

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Two stacks, each sending to the other, at addresses of their own.
local function pair(): Netstack.Stack, Netstack.Stack
  local a, b: Netstack.Stack?, Netstack.Stack? = nil, nil
  local made_a = assert(Netstack.new({
    addresses = { "100.64.1.1" },
    output = function(packet: string) assert(b):input(packet) end,
  }))
  local made_b = assert(Netstack.new({
    addresses = { "100.64.1.2" },
    output = function(packet: string) assert(a):input(packet) end,
  }))
  a, b = made_a, made_b
  return made_a, made_b
end

--- What a test asks of the server and the client.
local record Setup
  --- The ports of b to serve at.
  ports: {integer}
  --- Serves HTTPS with A's pair (localhost, *.a.test) when set.
  tls?: boolean
  handle: function(req: Server.Request): Server.Reply
  --- The server's `idle_ns`, its own default when nil.
  idle_ns?: integer
  --- Runs in a task once the server is up, with a's stack.
  client: function(a: Netstack.Stack)
end

--- Serves `setup.handle` at each of `setup.ports` of b, and runs
--- `setup.client` in a task of the same run; stops all once it returns.
local function served(setup: Setup)
  local a, b = pair()
  local listening: mut {Netstack.Listener} = {}
  for _, port in ipairs(setup.ports) do
    listening[#listening + 1] = assert(b:listen(port))
  end
  local certs: Tls.Certs? = nil
  if setup.tls == true then
    local made = Tls.certs(Tls.static({ { cert = fixture("a.pem"), key = fixture("a.key") } }))
    assert(made:load())
    certs = made
  end
  local said: mut {string} = {}
  assert(Server.serve({
    listening = listening,
    tls = certs,
    idle_ns = setup.idle_ns,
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
    return a:dial("100.64.1.2", port, { timeout_ns = Clock.seconds(10) })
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
  assert(table.concat(seen, ",") == "POST /echo peer.test 100.64.1.1,GET /big peer.test 100.64.1.1",
    table.concat(seen, ","))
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
  local ca = fixture("ca.pem")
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
      assert(why ~= nil and why.message:find("Hostname mismatch", 1, true) ~= nil, tostring(why))
    end,
  })
  assert(table.concat(asked, ",") == "node.a.test:443,other.test:443", table.concat(asked, ","))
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
  -- curl waits for the server's close_notify after a TLS transfer, so
  -- its end stays open until a later pump: closing the response ends
  -- the connection's tasks, and the run, all the same.
  local ca = fixture("ca.pem")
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
  local ca = fixture("ca.pem")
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
  -- The server closes the idle connection while no task carries it, so
  -- curl learns of it only as it sends the next request, and connects
  -- again.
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
  -- The URL's host is the address curl is pointed at for the first
  -- dial of a run, which curl would take for no redirection at all, so
  -- that a request without `dial` could take the dial's connection.
  local tcp = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(tcp.address.port)
  local dialed = 0
  local dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
    dialed = dialed + 1
    return Net.connect(Net.tcp("127.0.0.1", port))
  end
  local ports: mut {integer} = {}
  assert(Server.serve({
    listening = { tcp },
    handle = noting_ports(ports, "loop"),
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local url = "http://127.0.0.1:" .. tostring(port) .. "/"
        for _, over in ipairs({ "dial", "plain", "dial" }) do
          local got, why = Http.get(url, { timeout_ns = Clock.seconds(5), dial = if over == "dial" then dial else nil end })
          assert(got ~= nil and got.body == "loop", over .. ": " .. tostring(why))
        end
        server:stop()
      end)
    end,
  }))
  assert(dialed == 1, tostring(dialed))
  assert(#ports == 3 and ports[1] == ports[3] and ports[2] ~= ports[1],
    ("%s %s %s"):format(tostring(ports[1]), tostring(ports[2]), tostring(ports[3])))
end

local function test_a_connection_kept_from_an_earlier_run_gives_way_to_a_new_one()
  -- The first run's stacks are gone by the second, and with them what
  -- its kept connection went over: curl finds that connection broken
  -- and connects again, through the same dial, now to the new stacks.
  local current: Netstack.Stack? = nil
  local asked = 0
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    asked = asked + 1
    return assert(current):dial("100.64.1.2", port, { timeout_ns = Clock.seconds(10) })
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
  -- download goes over the connection it used; closing them meanwhile
  -- must not end the download's carrying.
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
  local tcp = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(tcp.address.port)
  local dial = function(_: string, _: integer): (Net.Conn) | (nil, Failure)
    return Net.connect(Net.tcp("127.0.0.1", port))
  end
  local began = Clock.monotonic_ns()
  local left: Http.Response? = nil
  assert(Server.serve({
    listening = { tcp },
    handle = function(_: Server.Request): Server.Reply return { status = 200, body = "x" } end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local response = assert(Http.open("http://h.test:" .. tostring(port) .. "/", { timeout_ns = Clock.seconds(5), dial = dial }))
        assert(Stream.read_all(response))
        left = response -- read to its end, never closed
        server:stop()
      end)
    end,
  }))
  assert(left ~= nil)
  local took = Clock.monotonic_ns() - began
  assert(took < Clock.seconds(3), tostring(took))
end

local function test_a_timeout_is_not_hidden_by_a_connection_curl_gave_up_on()
  local current: Netstack.Stack? = nil
  local dial = function(_: string, port: integer): (Net.Conn) | (nil, Failure)
    return assert(current):dial("100.64.1.2", port, { timeout_ns = Clock.seconds(10) })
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
  local tcp = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  local port = assert(tcp.address.port)
  local certs: Tls.Certs? = nil
  if tls then
    local made = Tls.certs(Tls.static({ { cert = fixture("a.pem"), key = fixture("a.key") } }))
    assert(made:load())
    certs = made
  end
  local said: mut {string} = {}
  assert(Server.serve({
    listening = { tcp },
    tls = certs,
    handle = handle,
    on_error = function(trouble: string) said[#said + 1] = trouble end,
    on_ready = function(_: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local ok, failed = pcall(client, port)
        server:stop()
        assert(ok, tostring(failed))
      end)
    end,
  }))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A dial whose connection is a socket's, in the clear, hands the
--- socket to curl: the dialed connection is closed while its request is
--- still served, curl carries the bytes, over TLS too, a body larger
--- than a socket pair's buffer included, and a later request goes over
--- the same socket, dialed once.
local function test_a_dialed_socket_is_handed_to_curl()
  local big = string.rep("0123456789abcdef", 256 * 1024)
  -- Past a socket pair's buffer, under the server's 1 MiB limit.
  local sent = string.rep("0123456789abcdef", 48 * 1024)
  local T = Clock.seconds(20)
  local dialed: mut {Net.Conn} = {}
  local held: mut {string} = {}
  local function dial(_: string, to: integer): (Net.Conn) | (nil, Failure)
    local conn, why = Net.connect(Net.tcp("127.0.0.1", to), { timeout_ns = Clock.seconds(10) })
    if conn == nil then return nil, why end
    dialed[#dialed + 1] = conn
    return conn
  end
  local function handle(req: Server.Request): Server.Reply
    -- The dialed connection, closed once its socket was curl's.
    local _, why = dialed[#dialed]!:peer()
    held[#held + 1] = why
    if req.path == "/big" then return { status = 200, body = big } end
    local body = assert(Stream.read_all(req.body))
    return { status = 200, body = "got " .. tostring(#body) }
  end
  served_at_loopback(true, handle, function(port: integer)
    local got = assert(Http.get("https://node.a.test:" .. tostring(port) .. "/big",
      { timeout_ns = T, roots = "none", ca = fixture("ca.pem"), dial = dial, max_bytes = #big }))
    assert(got.status == 200 and got.body == big, tostring(#got.body))
  end)
  served_at_loopback(false, handle, function(port: integer)
    local posted = assert(Http.request("POST", "http://peer.test:" .. tostring(port) .. "/echo",
      { timeout_ns = T, body = sent, dial = dial }))
    assert(posted.status == 200 and posted.body == "got " .. tostring(#sent), posted.body)
    local got = assert(Http.get("http://peer.test:" .. tostring(port) .. "/big",
      { timeout_ns = T, dial = dial, max_bytes = #big }))
    assert(got.status == 200 and got.body == big, tostring(#got.body))
  end)
  assert(#dialed == 2, tostring(#dialed))
  -- An id curl never gave names no connection to put a socket in.
  local spare = assert(sys.pipe())
  local ok, _, failed = raw_http.adopt(-1, spare.writer)
  local _, _, _ = sys.close(spare.reader)
  local _, _, _ = sys.close(spare.writer)
  assert(not ok and failed == sys.EBADF, tostring(failed))
  local closed = "net: the connection is closed"
  assert(table.concat(held, ",") == closed .. "," .. closed .. "," .. closed, table.concat(held, ","))
end
