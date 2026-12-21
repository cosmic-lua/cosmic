--- [`Server.serve`] speaking HTTP/2: in the clear to a client that
--- sends the preface first, and over TLS to one that chose `h2` by
--- ALPN; [`H2.client`] is the client, or a peer writing frames by hand
--- where what is checked is what the server does with frames no client
--- of ours sends.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local TIMEOUT <const> = Clock.seconds(10)

--- Serves `spec` (its listeners, on_ready and on_error this call's) on
--- the loopback while `fn` runs with an HTTP/2 client over a new
--- connection in the clear; what went to on_error, in order.
local function with_client(spec: Server.ServeSpec, fn: function(client: H2.Client, port: integer)): {string}
  return assert(Server.serving(spec, function(address: Net.Address)
    local conn = assert(Net.connect(address, { timeout_ns = TIMEOUT }))
    local client <close> = H2.client(conn, conn)
    fn(client, address.port!)
  end))
end

--- The whole body of `response`.
local function body_of(response: H2.Response): string
  return (assert(Stream.read_all(response)))
end

local function get(client: H2.Client, path: string): H2.Response
  return (assert(client:request({ method = "GET", path = path, authority = "example.test" })))
end

local function test_a_client_with_prior_knowledge_is_served_http2_in_the_clear()
  local seen: mut {string} = {}
  local said = with_client({ handle = function(req: Server.Request): Server.Reply
    local line = req.version .. " " .. req.method .. " " .. req.path .. "?" .. req.query .. " " ..
      tostring(req.headers["host"]) .. " " .. tostring(req.length)
    seen[#seen + 1] = line
    return { status = 201, headers = { ["X-Kind"] = "one", ["Set-Cookie"] = { "a=1", "b=2" } }, body = "made\n" }
  end }, function(client: H2.Client)
    local response <close> = get(client, "/things?x=1")
    assert(response.status == 201, tostring(response.status))
    assert(response.headers["x-kind"] == "one")
    assert(response.headers["content-length"] == "5")
    assert(response.headers["date"] ~= nil)
    assert(response.headers["set-cookie"] == "a=1, b=2", response.headers["set-cookie"])
    assert(body_of(response) == "made\n")
  end)
  assert(#said == 0, table.concat(said, "\n"))
  assert(seen[1] == "HTTP/2 GET /things?x=1 example.test 0", seen[1])
end

local function test_many_requests_share_one_connection_at_once()
  local said = with_client({ handle = function(req: Server.Request): Server.Reply
    -- Each waits, so all are in flight together.
    assert(Clock.sleep(Clock.ms(20)))
    return { status = 200, body = req.path }
  end }, function(client: H2.Client)
    local tasks: mut {Poll.Task} = {}
    local got: mut {integer: string} = {}
    for i = 1, 20 do
      tasks[#tasks + 1] = Poll.spawn(function()
        local response <close> = get(client, "/" .. tostring(i))
        got[i] = body_of(response)
      end)
    end
    for _, task in ipairs(tasks) do
      assert(task:join(TIMEOUT))
    end
    for i = 1, 20 do
      assert(got[i] == "/" .. tostring(i), tostring(got[i]))
    end
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_body_larger_than_every_window_is_read_and_echoed()
  local big = ("0123456789abcdef"):rep(128 * 1024 // 16 * 5) -- 640 KiB: past a stream's window and half the connection's
  local said = with_client({ limits = { body_bytes = 4 * 1024 * 1024 }, handle = function(req: Server.Request): Server.Reply
    local got = assert(Stream.read_all(req.body))
    return { status = 200, headers = { ["Content-Type"] = "application/octet-stream" }, body = got }
  end }, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "POST", path = "/echo", authority = "a", body = big }))
    assert(response.status == 200)
    local echoed = body_of(response)
    assert(echoed == big, "echoed " .. tostring(#echoed) .. " bytes")
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_body_past_the_limit_gets_413()
  local said = with_client({ limits = { body_bytes = 10 }, handle = function(req: Server.Request): Server.Reply
    local _, _ = Stream.read_all(req.body)
    return { status = 200 }
  end }, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "POST", path = "/", authority = "a",
      body = ("x"):rep(100) }))
    assert(response.status == 413, tostring(response.status))
    -- The connection serves on.
    local again <close> = get(client, "/")
    assert(again.status == 200)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_handler_that_raises_gets_500_and_is_reported()
  local said = with_client({ handle = function(_: Server.Request): Server.Reply
    error("broken")
  end }, function(client: H2.Client)
    local response <close> = get(client, "/")
    assert(response.status == 500)
  end)
  assert(#said == 1 and said[1]:find("broken", 1, true) ~= nil, table.concat(said, "\n"))
end

local function test_an_upgrade_over_http2_gets_500_and_is_reported()
  local ran = { upgrade = false }
  local said = with_client({ handle = function(_: Server.Request): Server.Reply
    return { status = 101, headers = { ["Upgrade"] = "websocket", ["Connection"] = "Upgrade" },
      upgrade = function(_: Server.Upgraded) ran.upgrade = true end }
  end }, function(client: H2.Client)
    local response <close> = get(client, "/")
    assert(response.status == 500, tostring(response.status))
  end)
  assert(not ran.upgrade)
  assert(#said == 1 and said[1]:find("cannot be upgraded", 1, true) ~= nil, table.concat(said, "\n"))
end

local function test_head_gets_the_size_and_no_body()
  local said = with_client({ handle = function(_: Server.Request): Server.Reply
    return { status = 200, body = "twelve bytes" }
  end }, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "HEAD", path = "/", authority = "a" }))
    assert(response.status == 200)
    assert(response.headers["content-length"] == "12")
    assert(body_of(response) == "")
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

--- A Reader body that yields `n` chunks of "tick\n", then ends; closed
--- once `closed[1]` is true.
local class Ticks is Stream.Reader
  mut left: integer
  closed: mut {boolean}
  skip?: function(Ticks, integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.closed[1] == true then return false end
    if self.left == 0 then
      -- Waits as a stream of events does, until closed.
      while not (self.closed[1] == true) do
        local ok, _ = Clock.sleep(Clock.ms(5))
        if not ok then return false end
      end
      return false
    end
    self.left = self.left - 1
    return "tick\n"
  end

  function close(self): (true) | (nil, Failure)
    self.closed[1] = true
    return true
  end
end

local function test_a_stream_that_lasts_as_long_as_its_client_ends_when_it_resets()
  local closed: mut {boolean} = { false }
  local said = with_client({ handle = function(_: Server.Request): Server.Reply
    local ticks: Ticks = { left = 3, closed = closed, skip = nil }
    return { status = 200, headers = { ["Content-Type"] = "text/event-stream" }, body = ticks, until_gone = true }
  end }, function(client: H2.Client)
    local response = get(client, "/events")
    assert(response.status == 200)
    local got = ""
    while #got < 15 do
      local piece, why = response:read()
      assert(piece is string, tostring(why))
      got = got .. piece
    end
    assert(got == ("tick\n"):rep(3))
    assert(response:close())
    local deadline = Clock.monotonic_ns() + TIMEOUT
    while not (closed[1] == true) and Clock.monotonic_ns() < deadline do
      assert(Clock.sleep(Clock.ms(5)))
    end
    assert(closed[1] == true, "the server closed the stream's Reader once the client reset it")
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

local function test_a_client_that_chooses_h2_by_alpn_is_served_http2_over_tls()
  local pair: Tls.Pair = { cert = fixture("a.pem"), key = fixture("a.key") }
  local versions: mut {string} = {}
  local said = assert(Server.serving({
    tls = Tls.certs(Tls.static({ pair }), { alpn = { "h2", "http/1.1" } }),
    handle = function(req: Server.Request): Server.Reply
      local line = req.version .. " " .. tostring(assert(req.tls).alpn)
      versions[#versions + 1] = line
      return { status = 200, body = "secure" }
    end,
  }, function(address: Net.Address)
    local tls = assert(Tls.client({ roots = "none", ca = fixture("ca.pem"), alpn = { "h2" } }))
    local conn = assert(Net.connect(address, { tls = tls, server_name = "localhost", timeout_ns = TIMEOUT }))
    local client <close> = H2.client(conn, conn)
    local response <close> = get(client, "/")
    assert(response.status == 200)
    assert(body_of(response) == "secure")
    -- A client that offers HTTP/1.1 alone is served it.
    local old = assert(Tls.client({ roots = "none", ca = fixture("ca.pem"), alpn = { "http/1.1" } }))
    local plain <close> = assert(Net.connect(address, { tls = old, server_name = "localhost", timeout_ns = TIMEOUT }))
    assert(plain:write("GET / HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"))
    local text = assert(Stream.read_all(plain))
    assert(text:find("^HTTP/1%.1 200"), text)
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(versions[1] == "HTTP/2 h2" and versions[2] == "HTTP/1.1 http/1.1", table.concat(versions, ", "))
end

--- A peer that writes frames by hand: its connection and frames read.
local record Raw
  conn: Net.Conn
  frames: H2.Frames
  encoder: Hpack.Encoder
end

local function raw(address: Net.Address): Raw
  local conn = assert(Net.connect(address, { timeout_ns = TIMEOUT }))
  assert(conn:write(H2.PREFACE .. H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" })))
  return { conn = conn, frames = H2.frames(conn), encoder = Hpack.encoder() }
end

local function send(r: Raw, kind: integer, flags: integer, stream: integer, payload: string)
  assert(r.conn:write(H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })))
end

local function request_block(r: Raw, path: string): string
  return r.encoder:encode({
    { name = ":method", value = "GET" }, { name = ":scheme", value = "http" },
    { name = ":authority", value = "a" }, { name = ":path", value = path },
  })
end

--- Reads frames until one of `kind` (on `stream`, where given): it, or
--- nil where the connection ended first.
local function until_frame(r: Raw, kind: integer, stream?: integer): H2.Frame?
  while true do
    local f, _ = r.frames:next()
    if f == nil or f == false then return nil end
    if f.type == kind and (stream == nil or f.stream == stream) then return f end
  end
end

local function test_streams_past_the_most_at_once_are_refused()
  local release = { go = false }
  local said = assert(Server.serving({ limits = { streams = 2 }, handle = function(_: Server.Request): Server.Reply
    while not release.go do assert(Clock.sleep(Clock.ms(5))) end
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    for id = 1, 5, 2 do
      send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, id, request_block(r, "/"))
    end
    local refused = assert(until_frame(r, H2.RST_STREAM, 5), "stream 5 is refused")
    assert(string.unpack(">I4", refused.payload) == H2.REFUSED_STREAM)
    release.go = true
    assert(until_frame(r, H2.HEADERS, 1))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_resetting_streams_as_they_open_runs_no_more_handlers_than_the_most()
  local running, most = 0, 0
  local release = { go = false }
  local said = assert(Server.serving({ limits = { streams = 4 }, handle = function(_: Server.Request): Server.Reply
    running = running + 1
    if running > most then most = running end
    while not release.go do assert(Clock.sleep(Clock.ms(5))) end
    running = running - 1
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    for id = 1, 79, 2 do
      send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, id, request_block(r, "/"))
      send(r, H2.RST_STREAM, 0, id, string.pack(">I4", H2.CANCEL))
    end
    send(r, H2.PING, 0, 0, "12345678")
    assert(until_frame(r, H2.PING))
    release.go = true
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(most == 4, "handlers at once: " .. tostring(most))
end

local function test_a_flood_of_pings_ends_the_connection_with_enhance_your_calm()
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    local frame = H2.frame({ type = H2.PING, flags = 0, stream = 0, payload = "12345678" })
    -- Written while the server answers, so neither side's buffer fills.
    local writer = Poll.spawn(function() local _, _ = r.conn:write(frame:rep(2000)) end)
    local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
    local _, code = string.unpack(">I4I4", away.payload)
    assert(code == H2.ENHANCE_YOUR_CALM, tostring(code))
    writer:cancel()
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_header_block_of_endless_continuations_ends_the_connection()
  local said = assert(Server.serving({ limits = { head_bytes = 1024 }, handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    send(r, H2.HEADERS, 0, 1, request_block(r, "/"))
    local piece = H2.frame({ type = H2.CONTINUATION, flags = 0, stream = 1, payload = ("x"):rep(1000) })
    local writer = Poll.spawn(function() local _, _ = r.conn:write(piece:rep(100)) end)
    local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
    local _, code = string.unpack(">I4I4", away.payload)
    assert(code == H2.ENHANCE_YOUR_CALM, tostring(code))
    writer:cancel()
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_malformed_request_is_reset_and_the_connection_serves_on()
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    -- Uppercase in a field's name is malformed (RFC 9113 8.2.1).
    local bad = r.encoder:encode({
      { name = ":method", value = "GET" }, { name = ":scheme", value = "http" },
      { name = ":path", value = "/" }, { name = "X-Up", value = "1" },
    })
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, bad)
    local rst = assert(until_frame(r, H2.RST_STREAM, 1))
    assert(string.unpack(">I4", rst.payload) == H2.PROTOCOL_ERROR)
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 3, request_block(r, "/"))
    assert(until_frame(r, H2.HEADERS, 3))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_stopping_sends_goaway_and_lets_a_request_in_flight_finish()
  local started = { yes = false }
  local release = { go = false }
  local got: mut {integer} = {}
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    on_error = function(_: string) end,
    handle = function(_: Server.Request): Server.Reply
      started.yes = true
      while not release.go do assert(Clock.sleep(Clock.ms(5))) end
      return { status = 200, body = "late" }
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local conn = assert(Net.connect(Array.at(addresses, 1), { timeout_ns = TIMEOUT }))
      local client <close> = H2.client(conn, conn)
      local task = Poll.spawn(function()
        local response <close> = get(client, "/")
        got[1] = response.status
      end)
      while not started.yes do assert(Clock.sleep(Clock.ms(5))) end
      server:stop()
      release.go = true
      assert(task:join(TIMEOUT))
    end,
  })
  assert(got[1] == 200, tostring(got[1]))
end
