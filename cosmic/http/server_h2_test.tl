--- [`Server.serve`] speaking HTTP/2: in the clear to a client that
--- sends the preface first, and over TLS to one that chose `h2` by
--- ALPN; [`H2.client`] is the client, or a peer writing frames by hand
--- where what is checked is what the server does with frames no client
--- of ours sends.

local Array = require("cosmic.array")
local HeldClock = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local H2 = require("cosmic.http.h2")
local h2_server = require("cosmic.http.h2_server")
local Hpack = require("cosmic.http.hpack")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")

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
    assert(response.headers["set-cookie"] == "a=1\nb=2", response.headers["set-cookie"])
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
  local big = ("0123456789abcdef"):rep(((128 * 1024) // 16) * 5) -- 640 KiB: past a stream's window and half the connection's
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

--- A body that is `text` in one piece, once `ready` is true.
local class Late is Stream.Reader
  mut text: string
  ready: function(): boolean
  skip?: function(Late, integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    while not self.ready() do
      assert(Clock.sleep(Clock.ms(1)))
    end
    local text = self.text
    self.text = ""
    if text == "" then return false end
    return text
  end

  function close(self): (true) | (nil, Failure) return true end
end

--- `refuse` answers a Content-Length past the limit, and a handler its own failed read, as over HTTP/1.
local function test_a_refused_body_gets_the_handlers_words()
  local running = false
  --- A body with no Content-Length, `text` coming once the handler runs: before, it would be refused as one with.
  local function late(text: string): Stream.Reader
    running = false
    local waiting: Late = { text = text, ready = function(): boolean return running end, skip = nil }
    return waiting
  end
  local said = with_client({ limits = { body_bytes = 10 }, handle = function(req: Server.Request): Server.Reply
    running = true
    local _, why = Stream.read_all(req.body)
    assert(why ~= nil)
    return { status = if req.path == "/own" then why.code or 0 else 200 end, body = "handler" }
  end, refuse = function(req: Server.Request): Server.Reply
    if req.path == "/raise" then error("no words") end
    local _, why = req.body:read()
    assert(why == req.body_refused and why ~= nil and why.code == 413)
    return { status = 413, body = "refuse" }
  end }, function(client: H2.Client)
    local function post(path: string, body: string | Stream.Reader): string
      local response <close> = assert(client:request({ method = "POST", path = path, authority = "a", body = body }))
      return ("%d %s"):format(response.status, body_of(response))
    end
    local long = ("x"):rep(100)
    assert(post("/", long) == "413 refuse")
    assert(post("/own", late(long)) == "413 handler")
    assert(post("/other", late(long)):find("^413 413 Content Too Large: ") ~= nil)
    assert(post("/raise", long):find("^500 ") ~= nil)
  end)
  assert(#said == 1 and said[1]:find("no words", 1, true) ~= nil, table.concat(said, "\n"))
end

--- A request with no body has nothing to limit, and `body_limit` is not asked for one.
local function test_body_limit_is_asked_of_a_request_with_a_body_alone()
  local said = with_client({ body_limit = function(_: Server.Request): integer?
    error("no limit here")
  end, handle = function(_: Server.Request): Server.Reply return { status = 200 } end }, function(client: H2.Client)
    local bare <close> = get(client, "/")
    assert(bare.status == 200, tostring(bare.status))
    local bodied <close> = assert(client:request({ method = "POST", path = "/", authority = "a", body = "x" }))
    assert(bodied.status == 500, tostring(bodied.status))
  end)
  assert(#said == 1 and said[1]:find("no limit here", 1, true) ~= nil, table.concat(said, "\n"))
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
    return { status = 101, headers = { ["Upgrade"] = "websocket" },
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

local function test_a_client_that_chooses_h2_by_alpn_is_served_http2_over_tls()
  local pair: Tls.Pair = TlsFixture.pair("a")
  local versions: mut {string} = {}
  local said = assert(Server.serving({
    tls = Tls.certs(Tls.static({ pair }), { alpn = { "h2", "http/1.1" } }),
    handle = function(req: Server.Request): Server.Reply
      local line = req.version .. " " .. tostring(assert(req.tls).alpn)
      versions[#versions + 1] = line
      return { status = 200, body = "secure" }
    end,
  }, function(address: Net.Address)
    local tls = assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem"), alpn = { "h2" } }))
    local conn = assert(Net.connect(address, { tls = tls, server_name = "localhost", timeout_ns = TIMEOUT }))
    local client <close> = H2.client(conn, conn)
    local response <close> = get(client, "/")
    assert(response.status == 200)
    assert(body_of(response) == "secure")
    -- A client that offers HTTP/1.1 alone is served it.
    local old = assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem"), alpn = { "http/1.1" } }))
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

local function raw(address: Net.Address, window?: integer, late_ns?: integer): Raw
  local conn = assert(Net.connect(address, { timeout_ns = TIMEOUT }))
  if late_ns ~= nil then assert(Clock.sleep(late_ns)) end
  local settings = if window ~= nil then string.pack(">I2I4", 0x4, window) else "" end
  assert(conn:write(H2.PREFACE .. H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = settings })))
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

--- Writes the frame `frame` on `r` every `span_ns`, from a task of its own,
--- until the task is cancelled or the write fails, and counts what it wrote
--- in `sent`. The server ends the connection on its own time, and a cancel
--- does not reach a sleep that has just ended, so a write may
--- meet a connection either side has closed: that is no failure.
local function every(r: Raw, span_ns: integer, frame: H2.Frame, sent?: mut {integer}): Poll.Task
  local bytes = H2.frame(frame)
  return Poll.spawn(function()
    while Clock.sleep(span_ns) do
      local wrote, _ = r.conn:write(bytes)
      if not wrote then return end
      if sent ~= nil then sent[1] = (sent[1] or 0) + 1 end
    end
  end)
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
      -- GOAWAY came: the client sends no new request on the connection.
      local deadline = Clock.monotonic_ns() + TIMEOUT
      while client:usable() and Clock.monotonic_ns() < deadline do
        assert(Clock.sleep(Clock.ms(5)))
      end
      assert(not client:usable(), "the server's GOAWAY reached the client")
      release.go = true
      assert(task:join(TIMEOUT))
    end,
  })
  assert(got[1] == 200, tostring(got[1]))
end

--- What a client in memory sends, then nothing until `over`.
local class Sent is Stream.Reader
  mut data: string
  over: Poll.Notifier
  skip?: function(Sent, n: integer): (true) | (nil, Failure)

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local data = self.data
    self.data = ""
    if data ~= "" then return data end
    local ok, why = self.over:wait()
    if not ok then return nil, why end
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- Takes each write slowly, so that the queue fills behind it, and
--- wakes `over` once it has `want` bytes.
local class Taking is Stream.Writer
  over: Poll.Notifier
  want: integer
  mut taken: integer
  mut largest: integer
  mut writes: integer

  function write(self, bytes: string): (true) | (nil, Failure)
    assert(Clock.sleep(Clock.ms(1)))
    self.taken = self.taken + #bytes
    self.largest = math.max(self.largest, #bytes)
    self.writes = self.writes + 1
    if self.taken >= self.want then self.over:notify_all() end
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- One write sends at most 64 KiB of a reply, however large the frames
--- the client takes: `timeout_ns` bounds each write, so a client need
--- only take that much in it, as over HTTP/1.1.
local function test_a_reply_goes_64_kib_a_write()
  local most, size = 0x7FFFFFFF, 1024 * 1024
  local block = Hpack.encoder():encode({ { name = ":method", value = "GET" }, { name = ":scheme", value = "http" },
    { name = ":authority", value = "a" }, { name = ":path", value = "/" } })
  local body = ("x"):rep(size)
  for _, whole in ipairs({ true, false }) do
    Poll.run(function()
      local over = Poll.notifier()
      local source: Sent = { over = over, skip = nil, data = H2.PREFACE ..
          H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = string.pack(">I2I4I2I4", 0x4, most, 0x5, size) }) ..
          H2.frame({ type = H2.WINDOW_UPDATE, flags = 0, stream = 0, payload = string.pack(">I4", most - 65535) }) ..
          H2.frame({ type = H2.HEADERS, flags = H2.END_HEADERS | H2.END_STREAM, stream = 1, payload = block }) }
      local sink: Taking = { over = over, want = size, taken = 0, largest = 0, writes = 0 }
      h2_server.serve(source, sink, "", {
        handle = function(_: h2_server.Call): h2_server.Reply?
          return { status = 200, body = if whole then body else Stream.from_string(body) end }
        end,
        report = function(trouble: string) error(trouble) end,
        date = function(): string return "Mon, 21 Dec 2026 00:00:00 GMT" end,
        idle = function(_: boolean) end,
        started = function(_: function()) end,
        max_streams = 4, head_bytes = 4096, max_headers = 20, line_bytes = 1024,
        timeout_ns = TIMEOUT, idle_ns = TIMEOUT, body_ns = TIMEOUT,
      })
      assert(sink.taken >= size, tostring(sink.taken))
      assert(sink.largest <= 64 * 1024, tostring(sink.largest))
      assert(sink.writes <= 24, tostring(sink.writes) .. " writes")
    end)
  end
end

--- A Reader of `left` bytes of "x", in pieces of 16 KiB, with no size given.
local class Unsized is Stream.Reader
  mut left: integer
  skip?: function(Unsized, integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    if self.left == 0 then return false end
    local piece = math.min(self.left, 16384)
    self.left = self.left - piece
    return ("x"):rep(piece)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

local function unsized(n: integer): Stream.Reader
  local r: Unsized = { left = n, skip = nil }
  return r
end

local function test_a_body_that_passes_the_limit_as_it_comes_gets_413_and_frees_the_window()
  local said = with_client({ limits = { body_bytes = 1000 }, handle = function(req: Server.Request): Server.Reply
    local _, _ = Stream.read_all(req.body)
    return { status = 200 }
  end }, function(client: H2.Client)
    -- No content-length: the limit is found as the DATA comes. Past the
    -- connection's whole window in all, so a window not given back for
    -- what was dropped would stall the last of them.
    for _ = 1, 6 do
      local response <close> = assert(client:request({ method = "POST", path = "/", authority = "a",
        body = unsized(256 * 1024), timeout_ns = TIMEOUT }))
      assert(response.status == 413, tostring(response.status))
    end
    local again <close> = get(client, "/")
    assert(again.status == 200)
  end)
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_request_with_no_authority_or_host_gets_400()
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    local block = r.encoder:encode({
      { name = ":method", value = "GET" }, { name = ":scheme", value = "http" }, { name = ":path", value = "/" },
    })
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, block)
    local head = assert(until_frame(r, H2.HEADERS, 1))
    local fields = assert(Hpack.decoder():decode(head.payload))
    assert(fields[1]!.value == "400", fields[1]!.value)
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_client_waiting_for_100_continue_is_told_to_send_once_the_body_is_read()
  local said = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    local body = assert(Stream.read_all(req.body))
    return { status = 200, body = body }
  end }, function(address: Net.Address)
    local r = raw(address)
    local block = r.encoder:encode({
      { name = ":method", value = "POST" }, { name = ":scheme", value = "http" }, { name = ":authority", value = "a" },
      { name = ":path", value = "/" }, { name = "expect", value = "100-continue" },
    })
    send(r, H2.HEADERS, H2.END_HEADERS, 1, block)
    local decoder = Hpack.decoder()
    local interim = assert(until_frame(r, H2.HEADERS, 1))
    assert(assert(decoder:decode(interim.payload))[1]!.value == "100")
    send(r, H2.DATA, H2.END_STREAM, 1, "late")
    local final = assert(until_frame(r, H2.HEADERS, 1))
    assert(assert(decoder:decode(final.payload))[1]!.value == "200")
    local data = assert(until_frame(r, H2.DATA, 1))
    assert(data.payload == "late", data.payload)
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A body that stops coming, past one read's timeout_ns or the whole body's body_ns, gets 408 in place of the
--- handler's reply, as over HTTP/1.1, and the handler's read fails as a timeout.
local function test_a_body_that_stalls_gets_408()
  local _time <close> = HeldClock.hold()
  for _, bound in ipairs({ "body_ns", "timeout_ns" }) do
    local why: Failure? = nil
    local said = assert(Server.serving({
      body_ns = if bound == "body_ns" then Clock.ms(200) else nil end,
      timeout_ns = if bound == "timeout_ns" then Clock.ms(200) else nil end,
      handle = function(req: Server.Request): Server.Reply
        local _, trouble = Stream.read_all(req.body)
        why = trouble
        return { status = 200 }
      end,
    }, function(address: Net.Address)
      local r = raw(address)
      send(r, H2.HEADERS, H2.END_HEADERS, 1, request_block(r, "/"))
      send(r, H2.DATA, 0, 1, "part")
      local head = assert(until_frame(r, H2.HEADERS, 1), bound)
      local status = assert(Hpack.decoder():decode(head.payload))[1]!
      assert(status.name == ":status" and status.value == "408", bound .. ": " .. status.value)
      local _, _ = r.conn:close()
    end))
    assert(#said == 0, table.concat(said, "\n"))
    assert(assert(why, bound).kind == "timeout", bound .. ": " .. tostring(why))
  end
end

local function test_an_idle_connection_gets_goaway_after_idle_ns()
  local _time <close> = HeldClock.hold()
  for _, ms in ipairs({ 100, 400 }) do
    local said = assert(Server.serving({ idle_ns = Clock.ms(ms), handle = function(_: Server.Request): Server.Reply
      return { status = 200 }
    end }, function(address: Net.Address)
      local started = Clock.monotonic_ns()
      local r = raw(address)
      local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      local took = Clock.monotonic_ns() - started
      assert(took >= Clock.ms(ms) and took < Clock.ms(ms + 50), ("%d ms took %d ns"):format(ms, took))
      local _, code = string.unpack(">I4I4", away.payload)
      assert(code == H2.NO_ERROR)
      local f, _ = r.frames:next()
      assert(f == false or f == nil, "the connection ends after it")
      local _, _ = r.conn:close()
    end))
    assert(#said == 0, table.concat(said, "\n"))
  end
end

--- A client's GOAWAY before its first stream ends the connection at once.
local function test_a_clients_goaway_before_any_stream_ends_the_connection()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    local started = Clock.monotonic_ns()
    send(r, H2.GOAWAY, 0, 0, string.pack(">I4I4", 0, H2.NO_ERROR))
    while true do
      local f, _ = r.frames:next()
      if f == false or f == nil then break end
    end
    assert(Clock.monotonic_ns() - started < Clock.ms(100), "it waited for a request")
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_preface_sent_slowly_is_closed_after_idle_ns()
  local pair: Tls.Pair = TlsFixture.pair("a")
  local said = assert(Server.serving({
    idle_ns = Clock.ms(200), timeout_ns = Clock.ms(50),
    tls = Tls.certs(Tls.static({ pair }), { alpn = { "h2", "http/1.1" } }),
    handle = function(_: Server.Request): Server.Reply return { status = 200 } end,
  }, function(address: Net.Address)
    local tls = assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem"), alpn = { "h2" } }))
    local conn <close> = assert(Net.connect(address, { tls = tls, server_name = "localhost", timeout_ns = TIMEOUT }))
    local started = Clock.monotonic_ns()
    -- A byte of the preface at a time, each within the server's timeout_ns.
    local ended = false
    for i = 1, #H2.PREFACE do
      local ok, _ = conn:write(H2.PREFACE:sub(i, i))
      if not ok then
        ended = true
        break
      end
      assert(Clock.sleep(Clock.ms(30)))
      if Clock.monotonic_ns() - started > Clock.seconds(2) then break end
    end
    if not ended then
      local text, _ = Stream.read_all(conn)
      ended = text ~= nil
    end
    assert(ended, "the server closed the connection")
    assert(Clock.monotonic_ns() - started < Clock.seconds(2), "within idle_ns, not each byte's timeout")
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_reply_the_client_gives_no_window_is_reset_after_timeout_ns_despite_traffic()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ timeout_ns = Clock.ms(300), handle = function(_: Server.Request): Server.Reply
    return { status = 200, body = ("x"):rep(1000) }
  end }, function(address: Net.Address)
    local conn = assert(Net.connect(address, { timeout_ns = TIMEOUT }))
    -- A window of 0 for every stream.
    assert(conn:write(H2.PREFACE .. H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0,
      payload = string.pack(">I2I4", 0x4, 0) })))
    local r: Raw = { conn = conn, frames = H2.frames(conn), encoder = Hpack.encoder() }
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/"))
    assert(until_frame(r, H2.HEADERS, 1))
    -- PINGs keep the connection busy, which must not keep the reply waiting.
    local pinging = every(r, Clock.ms(50), { type = H2.PING, flags = 0, stream = 0, payload = "12345678" })
    local rst = assert(until_frame(r, H2.RST_STREAM, 1), "the stalled stream is reset")
    assert(string.unpack(">I4", rst.payload) == H2.CANCEL)
    pinging:cancel()
    -- Woken already, it sends once more: not over a closed connection.
    local _, _ = pinging:join()
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- The server takes frames of the 64 KiB its SETTINGS name, and none larger.
local function test_a_frame_of_64_kib_is_taken_and_a_larger_one_ends_the_connection()
  local most = 64 * 1024
  local said = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    return { status = 200, body = tostring(#assert(Stream.read_all(req.body))) }
  end }, function(address: Net.Address)
    local r = raw(address)
    local settings = assert(until_frame(r, H2.SETTINGS, 0), "the server's SETTINGS")
    local named: integer? = nil
    for at = 1, #settings.payload, 6 do
      local id, value = string.unpack(">I2I4", settings.payload, at)
      if id == 0x5 then named = value end
    end
    assert(named == most, tostring(named))
    send(r, H2.HEADERS, H2.END_HEADERS, 1, request_block(r, "/"))
    -- The connection's window starts at a byte less than such a frame.
    assert(until_frame(r, H2.WINDOW_UPDATE, 0), "the connection's window grows")
    send(r, H2.DATA, H2.END_STREAM, 1, ("x"):rep(most))
    local data = assert(until_frame(r, H2.DATA, 1), "the reply")
    assert(data.payload == tostring(most), data.payload)
    send(r, H2.DATA, 0, 3, ("x"):rep(most + 1))
    local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
    local _, code = string.unpack(">I4I4", away.payload)
    assert(code == H2.FRAME_SIZE_ERROR, tostring(code))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_settings_frame_of_endless_entries_ends_the_connection()
  local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    send(r, H2.SETTINGS, 0, 0, string.pack(">I2I4", 0x4, 65535):rep(2000))
    local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
    local _, code = string.unpack(">I4I4", away.payload)
    assert(code == H2.ENHANCE_YOUR_CALM, tostring(code))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A client that takes a reply a byte at a time holds its connection no
--- longer than one that takes none of it: the reply is reset, and the
--- connection, which opens no more streams, ends.
local function test_a_reply_the_client_takes_a_byte_at_a_time_is_reset_and_the_connection_ends()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ timeout_ns = Clock.ms(300), idle_ns = Clock.seconds(60),
    handle = function(_: Server.Request): Server.Reply
      return { status = 200, body = ("x"):rep(1000) }
    end }, function(address: Net.Address)
      local r = raw(address, 0)
      send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/"))
      assert(until_frame(r, H2.HEADERS, 1))
      local credits: mut {integer} = { 0 }
      local crediting = every(r, Clock.ms(20),
        { type = H2.WINDOW_UPDATE, flags = 0, stream = 1, payload = string.pack(">I4", 1) }, credits)
      local rst = assert(until_frame(r, H2.RST_STREAM, 1), "the trickling stream is reset")
      crediting:cancel()
      assert(string.unpack(">I4", rst.payload) == H2.CANCEL)
      assert(credits[1]! < 1000, "the reply was reset before it was whole")
      assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      assert(until_frame(r, H2.DATA) == nil, "the connection ends")
      local _, _ = r.conn:close()
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A slow client is no stalled one: a reply that takes longer than
--- `timeout_ns` in all arrives whole where 64 KiB of it at a time do not.
local function test_a_reply_taken_slowly_but_steadily_outlasts_timeout_ns()
  local _time <close> = HeldClock.hold()
  local piece, pieces = 64 * 1024, 4
  local said = assert(Server.serving({ timeout_ns = Clock.ms(1500), handle = function(_: Server.Request): Server.Reply
    return { status = 200, body = ("x"):rep(piece * pieces) }
  end }, function(address: Net.Address)
    local r = raw(address, 0)
    send(r, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", piece * pieces))
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/"))
    local got = 0
    for _ = 1, pieces do
      assert(Clock.sleep(Clock.ms(400)))
      send(r, H2.WINDOW_UPDATE, 0, 1, string.pack(">I4", piece))
      local want = got + piece
      while got < want do
        local data = assert(until_frame(r, H2.DATA, 1), "the reply was cut")
        got = got + #data.payload
      end
    end
    assert(got == piece * pieces, tostring(got))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- An ACK of what the server never sent makes work as a PING does.
local function test_a_flood_of_acks_ends_the_connection()
  for _, ack in ipairs({ { kind = H2.PING, payload = "12345678" }, { kind = H2.SETTINGS, payload = "" } }) do
    local said = assert(Server.serving({ handle = function(_: Server.Request): Server.Reply
      return { status = 200 }
    end }, function(address: Net.Address)
      local r = raw(address)
      local frame = H2.frame({ type = ack.kind, flags = H2.ACK, stream = 0, payload = ack.payload })
      assert(r.conn:write(frame:rep(1500)))
      local away = assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      local _, code = string.unpack(">I4I4", away.payload)
      assert(code == H2.ENHANCE_YOUR_CALM, tostring(code))
      local _, _ = r.conn:close()
    end))
    assert(#said == 0, table.concat(said, "\n"))
  end
end

--- Replies that each come in small pieces, or one after another, share
--- the one bound: a byte of window for the piece at hand does not begin it
--- again.
local function test_a_reader_whose_pieces_are_taken_a_byte_at_a_time_is_reset()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ timeout_ns = Clock.ms(300), idle_ns = Clock.seconds(60),
    handle = function(_: Server.Request): Server.Reply
      return { status = 200, body = Stream.from_string(("x"):rep(1000), 1) }
    end }, function(address: Net.Address)
      local r = raw(address, 0)
      send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/"))
      local crediting = every(r, Clock.ms(20),
        { type = H2.WINDOW_UPDATE, flags = 0, stream = 1, payload = string.pack(">I4", 1) })
      assert(until_frame(r, H2.RST_STREAM, 1), "the trickling stream is reset")
      crediting:cancel()
      assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      local _, _ = r.conn:close()
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A reply that waits its turn behind another, the client taking its
--- 64 KiB in each `timeout_ns`, is not held to a pace of its own.
local function test_a_reply_waits_behind_another_longer_than_timeout_ns()
  local _time <close> = HeldClock.hold()
  local size, credit = 256 * 1024, 64 * 1024
  local said = assert(Server.serving({ timeout_ns = Clock.ms(1500), handle = function(_: Server.Request): Server.Reply
    return { status = 200, body = ("x"):rep(size) }
  end }, function(address: Net.Address)
    -- Each stream's window holds its reply: the connection's holds them back.
    local r = raw(address, size)
    for _, id in ipairs({ 1, 3 }) do
      send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, id, request_block(r, "/"))
    end
    local crediting = every(r, Clock.ms(400),
      { type = H2.WINDOW_UPDATE, flags = 0, stream = 0, payload = string.pack(">I4", credit) })
    local got = 0
    while got < 2 * size do
      local data = assert(until_frame(r, H2.DATA), "a reply was cut")
      got = got + #data.payload
    end
    crediting:cancel()
    -- Woken already, it sends once more: not over a closed connection.
    local _, _ = crediting:join()
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- What a stalled reply waited is not held against one the client takes
--- promptly: not after the stalled one was reset, nor as it is, nor once the
--- client gave it up.
local function test_a_stalled_reply_costs_a_prompt_one_nothing()
  local _time <close> = HeldClock.hold()
  local frame = 16384
  for _, case in ipairs({
      { late = Clock.ms(1300), credit = Clock.ms(0), cancelled = false },
      { late = Clock.ms(700), credit = Clock.ms(400), cancelled = false },
      { late = Clock.ms(0), credit = Clock.ms(200), cancelled = true },
  }) do
    local said = assert(Server.serving({ timeout_ns = Clock.seconds(1), idle_ns = Clock.seconds(60),
      handle = function(req: Server.Request): Server.Reply
        if req.path == "/late" then assert(Clock.sleep(case.late)) end
        return { status = 200, body = ("x"):rep(2 * frame + 1) }
      end }, function(address: Net.Address)
        local r = raw(address, frame)
        send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/stalled"))
        if case.cancelled then
          assert(Clock.sleep(Clock.ms(700)))
          send(r, H2.RST_STREAM, 0, 1, string.pack(">I4", H2.CANCEL))
          assert(Clock.sleep(Clock.ms(900)))
        end
        send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 3, request_block(r, "/late"))
        local got = 0
        while got <= 2 * frame do
          local data = assert(until_frame(r, H2.DATA), "the prompt reply was cut")
          if data.stream == 3 then
            got = got + #data.payload
            assert(Clock.sleep(case.credit))
            if got <= 2 * frame then send(r, H2.WINDOW_UPDATE, 0, 3, string.pack(">I4", frame)) end
          end
        end
        if case.cancelled then
          send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 5, request_block(r, "/more"))
          assert(until_frame(r, H2.HEADERS, 5), "the connection opens no more streams")
        end
        local _, _ = r.conn:close()
      end))
    assert(#said == 0, table.concat(said, "\n"))
  end
end

--- A body of a byte each read, the second of which takes a while.
local class Pausing is Stream.Reader
  mut reads: integer
  skip?: function(Pausing, integer): (true) | (nil, Failure)

  function read(self, _?: integer): (string | false) | (nil, Failure)
    self.reads = self.reads + 1
    if self.reads == 2 then assert(Clock.sleep(Clock.ms(500))) end
    return "x"
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A reply that waited for most of the bound, and was given a byte before
--- its end, is reset with the rest though its body is being read then.
local function test_a_byte_before_the_bound_saves_no_reply()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ timeout_ns = Clock.seconds(1), idle_ns = Clock.seconds(60),
    handle = function(_: Server.Request): Server.Reply
      local body: Pausing = { reads = 0, skip = nil }
      return { status = 200, body = body }
    end }, function(address: Net.Address)
      local r = raw(address, 0)
      for _, id in ipairs({ 1, 3 }) do
        send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, id, request_block(r, "/"))
      end
      assert(Clock.sleep(Clock.ms(900)))
      send(r, H2.WINDOW_UPDATE, 0, 1, string.pack(">I4", 1))
      assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      local begun = Clock.monotonic_ns()
      assert(until_frame(r, H2.DATA) == nil, "the connection ends")
      assert(Clock.monotonic_ns() - begun < Clock.ms(900), "a reply went on past the bound")
      local _, _ = r.conn:close()
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A reply that waits for others to go out, and then finds the window they
--- took closed, is bounded as one that waited for it from the first.
local function test_a_window_that_closes_as_a_reply_waits_its_turn_bounds_the_reply()
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ timeout_ns = Clock.ms(300), idle_ns = Clock.ms(300),
    handle = function(_: Server.Request): Server.Reply
      return { status = 200, body = ("x"):rep(8 * 1024 * 1024) }
    end }, function(address: Net.Address)
      local r = raw(address, 0x7FFFFFFF)
      send(r, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", 1024 * 1024))
      for _, id in ipairs({ 1, 3 }) do
        send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, id, request_block(r, "/"))
      end
      assert(until_frame(r, H2.GOAWAY), "a GOAWAY")
      assert(until_frame(r, H2.PING) == nil)
      local _, _ = r.conn:close()
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- Replies that fill the connection take turns: one that has no end does
--- not keep another from starting.
local function test_replies_take_turns_on_a_full_connection()
  local handle = function(req: Server.Request): Server.Reply
    if req.path == "/short" then return { status = 200, body = "short" } end
    return { status = 200, body = Stream.from_string(("x"):rep(64 * 1024 * 1024), 64 * 1024) }
  end
  local said = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local most = 0x7FFFFFFF
    local r = raw(address, most)
    send(r, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", most - 65535))
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/long"))
    assert(until_frame(r, H2.DATA, 1))
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 3, request_block(r, "/short"))
    local before = 0
    while true do
      local data = assert(until_frame(r, H2.DATA))
      if data.stream == 3 then break end
      before = before + #data.payload
    end
    assert(before < 32 * 1024 * 1024, ("the short reply waited for %d bytes of the long one"):format(before))
    local _, _ = r.conn:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A handler still running as the grace ends is ended with its
--- connection, as over HTTP/1.1, though it takes no notice of a wait
--- that fails.
local function test_a_handler_outlives_grace_ns_no_longer_than_its_wait()
  local started = false
  local waits = 0
  local begun = Clock.monotonic_ns()
  local said = assert(Server.serving({ grace_ns = Clock.ms(100), handle = function(_: Server.Request): Server.Reply
    started = true
    for _ = 1, 200 do
      local _, _ = Clock.sleep(Clock.ms(100))
      waits = waits + 1
    end
    return { status = 200 }
  end }, function(address: Net.Address)
    local r = raw(address)
    send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/"))
    while not started do assert(Clock.sleep(Clock.ms(5))) end
  end))
  assert(#said == 0, table.concat(said, "\n"))
  assert(waits < 100, "the handler ran on past the grace")
  assert(Clock.monotonic_ns() - begun < Clock.seconds(10), "the server waited for the handler")
end

--- A server full of busy connections, a client waiting, takes the place of
--- the first to go idle, though it was not the one told to go.
local function test_a_full_server_closes_the_connection_that_goes_idle()
  local release: mut {string: boolean} = {}
  local busy = 0
  local said = assert(Server.serving({ limits = { connections = 2 }, idle_ns = Clock.seconds(60),
    handle = function(req: Server.Request): Server.Reply
      busy = busy + 1
      while req.path ~= "/new" and release[req.path] ~= true do assert(Clock.sleep(Clock.ms(5))) end
      return { status = 200 }
    end }, function(address: Net.Address)
      local told: string? = nil
      local readers: mut {Poll.Task} = {}
      for _, path in ipairs({ "/a", "/b" }) do
        local r = raw(address)
        send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, path))
        readers[#readers + 1] = Poll.spawn(function()
          if until_frame(r, H2.GOAWAY) ~= nil and told == nil then told = path end
          while until_frame(r, H2.GOAWAY) ~= nil do end
          local _, _ = r.conn:close()
        end)
      end
      while busy < 2 do assert(Clock.sleep(Clock.ms(5))) end
      local new = raw(address)
      send(new, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(new, "/new"))
      while told == nil do assert(Clock.sleep(Clock.ms(5))) end
      release[if told == "/a" then "/b" else "/a" end] = true
      assert(until_frame(new, H2.HEADERS, 1), "the client that waited is served")
      local _, _ = new.conn:close()
      release["/a"], release["/b"] = true, true
      for _, task in ipairs(readers) do
        assert(task:join(TIMEOUT))
      end
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A full server serves each of many clients that send one request soon after they connect, their first bytes `late_ns`
--- after it, and one that sends nothing keeps no place from them.
local function new_clients_of_a_full_server(late_ns: integer)
  local _time <close> = HeldClock.hold()
  local said = assert(Server.serving({ limits = { connections = 2 }, idle_ns = Clock.seconds(60),
    handle = function(req: Server.Request): Server.Reply
      return { status = 200, body = req.path }
    end }, function(address: Net.Address)
      local quiet = raw(address)
      local clients: mut {Poll.Task} = {}
      for i = 1, 20 do
        clients[i] = Poll.spawn(function()
          local r = raw(address, nil, late_ns)
          assert(Clock.sleep(Clock.ms(20)))
          send(r, H2.HEADERS, H2.END_HEADERS | H2.END_STREAM, 1, request_block(r, "/" .. tostring(i)))
          assert(until_frame(r, H2.HEADERS, 1), "a client was turned away")
          local _, _ = r.conn:close()
        end)
      end
      for _, task in ipairs(clients) do
        assert(task:join(TIMEOUT))
      end
      local _, _ = quiet.conn:close()
    end))
  assert(#said == 0, table.concat(said, "\n"))
end

local function test_a_full_server_reads_a_new_connections_request_before_it_closes_it()
  new_clients_of_a_full_server(0)
end

--- As over a network, where the server takes a connection before its client's first byte is there.
local function test_a_full_server_waits_for_a_new_connections_first_byte()
  new_clients_of_a_full_server(Clock.ms(5))
end

--- A client of HTTP/1.1 over TLS, whose request comes after its handshake, is served though another waited meanwhile.
local function test_a_full_server_reads_the_request_that_follows_a_handshake()
  local _time <close> = HeldClock.hold()
  local pair: Tls.Pair = TlsFixture.pair("a")
  local said = assert(Server.serving({ limits = { connections = 1 }, idle_ns = Clock.seconds(60),
    tls = Tls.certs(Tls.static({ pair }), { alpn = { "h2", "http/1.1" } }),
    handle = function(_req: Server.Request): Server.Reply
      return { status = 200, body = "served" }
    end,
  }, function(address: Net.Address)
    local tls = assert(Tls.client({ roots = "none", ca = TlsFixture.read("ca.pem"), alpn = { "http/1.1" } }))
    local first <close> = assert(Net.connect(address, { tls = tls, server_name = "localhost", timeout_ns = TIMEOUT }))
    local shaken = Poll.spawn(function() assert(first:handshake()) end)
    local waiting <close> = assert(Net.connect(address, { timeout_ns = TIMEOUT }))
    assert(shaken:join(TIMEOUT))
    assert(Clock.sleep(Clock.ms(20)))
    assert(first:write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"))
    local got, _ = first:read()
    assert(got is string and got:find("200 OK", 1, true) ~= nil, "the connection was closed unread")
    local _, _ = waiting:close()
  end))
  assert(#said == 0, table.concat(said, "\n"))
end

--- A body whose read raises.
local class Breaking is Stream.Reader
  skip?: function(Breaking, integer): (true) | (nil, Failure)

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    error("the body broke")
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- However a compressed Reader reply ends, it makes room for another of
--- the 32 the server compresses at once.
local function test_a_compressed_reply_that_ended_holds_no_room()
  local text = ("hello, compressible world\n"):rep(100)
  local said = with_client({ compress = true, handle = function(req: Server.Request): Server.Reply
    local breaking: Breaking = { skip = nil }
    local body: Stream.Reader = if req.path == "/broken" then breaking else Stream.from_string(text) end
    return { status = 200, headers = { ["Content-Type"] = "text/plain" }, body = body }
  end }, function(client: H2.Client)
    local function coding(method: string, path: string): string?
      local response, _ = client:request({ method = method, path = path, authority = "a",
        headers = { ["Accept-Encoding"] = "gzip" } })
      if response == nil then return nil end
      local _held <close> = response
      if path ~= "/broken" then assert(body_of(response) ~= text) end
      return response.headers["content-encoding"]
    end
    for _ = 1, 33 do
      local _ = coding("GET", "/broken")
      assert(coding("HEAD", "/") == "gzip")
      assert(coding("GET", "/") == "gzip")
    end
  end)
  assert(#said == 33, tostring(#said))
end

--- `limits.line_bytes` bounds what HTTP/1.1 would write as one line.
local function test_a_path_or_a_field_past_line_bytes_gets_431()
  local said = with_client({ limits = { line_bytes = 100 }, handle = function(_: Server.Request): Server.Reply
    return { status = 200 }
  end }, function(client: H2.Client)
    local function status(path: string, value: string): integer
      local response <close> = assert(client:request({ method = "GET", path = path, authority = "a",
        headers = { ["x-a"] = value } }))
      return response.status
    end
    assert(status("/", ("v"):rep(94)) == 431)
    -- "GET " and " HTTP/1.1" with its CRLF are 15 bytes; "x-a: " and a CRLF 7.
    assert(status("/" .. ("p"):rep(84), ("v"):rep(93)) == 200)
    assert(status("/" .. ("p"):rep(85), "v") == 431)
    local long <close> = assert(client:request({ method = "GET", path = "/", authority = ("a"):rep(93) }))
    assert(long.status == 431)
    -- The values of a name a client gives twice are one line, joined.
    for _, name in ipairs({ "Cookie", "X-A" }) do
      local function twice(first: integer): integer
        local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a",
          headers = { [name] = { ("c"):rep(first), ("d"):rep(40) } } }))
        return response.status
      end
      assert(twice(100 - #name - 4 - 2 - 40) == 200, name)
      assert(twice(100 - #name - 4 - 2 - 40 + 1) == 431, name)
    end
  end)
  assert(#said == 0, table.concat(said, "\n"))
end
