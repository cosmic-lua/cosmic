--- [`cosmic.http.h2`]'s client against a peer written here: a server
--- side of a few frames, over a loopback TCP connection, that says
--- exactly what it sends and checks what it reads.
local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
local H2 = require("cosmic.http.h2")
local Hpack = require("cosmic.http.hpack")
local Testing = require("cosmic.clock.testing")
local h2_rules = require("cosmic.http.h2_rules")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")

Test.policy{ loopback = { "127.0.0.1" } }

local LIMIT <const> = Clock.seconds(10)

--- The server's side of one connection.
local record Peer
  conn: Net.Conn
  frames: H2.Frames
  encoder: Hpack.Encoder
  mut decoder: Hpack.Decoder
  --- The client's SETTINGS, by identifier.
  mut settings: {integer: integer}
end

local function send(p: Peer, kind: integer, flags: integer, stream: integer, payload: string)
  assert(p.conn:write(H2.frame({ type = kind, flags = flags, stream = stream, payload = payload })))
end

--- The next frame; raises where the connection ended or failed.
local function next_frame(p: Peer): H2.Frame
  local f, why = p.frames:next()
  if f == nil then error(tostring(why)) end
  assert(f ~= false, "the client closed the connection")
  return f
end

--- The next frame of type `kind`, passing over SETTINGS ACK and
--- WINDOW_UPDATE frames, which the client sends as it goes, and echoing
--- a PING: a client's `ping` is how a test knows the server's SETTINGS
--- were read.
local function next_of(p: Peer, kind: integer): H2.Frame
  while true do
    local f = next_frame(p)
    if f.type == kind then return f end
    local ping = f.type == H2.PING and (f.flags & H2.ACK) == 0
    if ping then send(p, H2.PING, H2.ACK, 0, f.payload) end
    local passed = ping or f.type == H2.WINDOW_UPDATE or (f.type == H2.SETTINGS and (f.flags & H2.ACK) ~= 0)
    assert(passed, ("frame of type %d where %d was wanted"):format(f.type, kind))
  end
end

local function settings_payload(settings: {{integer}}): string
  local out: mut {string} = {}
  for _, s in ipairs(settings) do
    out[#out + 1] = string.pack(">I2I4", s[1]!, s[2]!)
  end
  return table.concat(out)
end

--- Reads the preface and the client's SETTINGS, and sends nothing.
local function greet(conn: Net.Conn): Peer
  local preface = ""
  while #preface < #H2.PREFACE do
    local chunk, why = conn:read(#H2.PREFACE - #preface)
    if chunk == nil then error(tostring(why)) end
    assert(chunk ~= false)
    preface = preface .. chunk
  end
  assert(preface == H2.PREFACE)
  local p: Peer = {
    conn = conn, frames = H2.frames(conn), encoder = Hpack.encoder(), decoder = Hpack.decoder(), settings = {},
  }
  local f = next_frame(p)
  assert(f.type == H2.SETTINGS and f.flags == 0 and f.stream == 0)
  local got: mut {integer: integer} = {}
  for at = 1, #f.payload, 6 do
    local id, value = string.unpack(">I2I4", f.payload, at)
    got[id] = value
  end
  p.settings = got
  return p
end

--- Reads the preface and the client's SETTINGS, and sends `settings`.
local function handshake(conn: Net.Conn, settings?: {{integer}}): Peer
  local p = greet(conn)
  send(p, H2.SETTINGS, 0, 0, settings_payload(settings or {}))
  return p
end

--- The code of the client's next GOAWAY.
local function goaway_code(p: Peer): integer
  local goaway = next_of(p, H2.GOAWAY)
  return (string.unpack(">I4", goaway.payload, 5))
end

--- The client's next RST_STREAM: its stream and code.
local function reset_of(p: Peer): (integer, integer)
  local reset = next_of(p, H2.RST_STREAM)
  return reset.stream, (string.unpack(">I4", reset.payload))
end

--- The fields of the next HEADERS (and CONTINUATION) frames, as a map by
--- name, and the HEADERS frame.
local function read_request(p: Peer): {string: string}, H2.Frame
  local f = next_of(p, H2.HEADERS)
  local block = f.payload
  local last = f
  while (last.flags & H2.END_HEADERS) == 0 do
    last = next_frame(p)
    assert(last.type == H2.CONTINUATION and last.stream == f.stream)
    block = block .. last.payload
  end
  local out: mut {string: string} = {}
  for _, field in ipairs(assert(p.decoder:decode(block))) do
    out[field.name] = field.value
  end
  return out, f
end

local function respond(p: Peer, stream: integer, fields: {{string}}, end_stream: boolean)
  local list: mut {Hpack.Field} = {}
  for _, f in ipairs(fields) do
    list[#list + 1] = { name = f[1]!, value = f[2]! }
  end
  local flags = H2.END_HEADERS | (if end_stream then H2.END_STREAM else 0 end)
  send(p, H2.HEADERS, flags, stream, p.encoder:encode(list))
end

--- The whole body of the request on `stream`, read to its END_STREAM;
--- each DATA frame's size is passed to `seen`.
local function read_body(p: Peer, stream: integer, seen?: function(n: integer)): string
  local parts: mut {string} = {}
  while true do
    local f = next_of(p, H2.DATA)
    assert(f.stream == stream)
    parts[#parts + 1] = f.payload
    if seen ~= nil then seen(#f.payload) end
    if (f.flags & H2.END_STREAM) ~= 0 then return table.concat(parts) end
  end
end

--- Sends `body` on `stream` in frames of at most `most` bytes, no
--- faster than the client's window, which starts at `window`, allows;
--- then ends the stream. Each WINDOW_UPDATE of the stream is passed to
--- `grew`.
local function send_body(p: Peer, stream: integer, body: string, window_in: integer, most: integer,
                         grew?: function(window: integer))
  local window, at = window_in, 1
  while at <= #body do
    while window == 0 do
      local w = next_frame(p)
      if w.type == H2.WINDOW_UPDATE and w.stream == stream then
        window = window + string.unpack(">I4", w.payload)
        if grew ~= nil then grew(window) end
      end
    end
    local n = math.min(window, most, #body - at + 1)
    send(p, H2.DATA, 0, stream, body:sub(at, at + n - 1))
    at = at + n
    window = window - n
  end
  send(p, H2.DATA, H2.END_STREAM, stream, "")
end

--- Runs `serve` on the server's side of a loopback connection and `body`
--- with a client on the other, in one run; raises what either raises.
--- The client reads the end of the connection where `serve` returns.
--- `read_ns` is the client connection's timeout, and `writer` makes what
--- the client writes to, where it is not the connection.
local function exchange(serve: function(conn: Net.Conn), body: function(client: H2.Client), opts?: H2.ClientOptions,
                        read_ns?: integer, writer?: function(conn: Net.Conn): Stream.Writer)
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0), { timeout_ns = LIMIT }))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      serve(conn)
      -- A close with bytes of the client's unread resets the connection, and the client may lose what it was sent.
      if conn:shutdown("write") then
        local rest = conn:read(65536)
        while type(rest) == "string" do rest = conn:read(65536) end
      end
    end)
    local conn = assert(Net.connect(listener.address, { timeout_ns = LIMIT }))
    conn:set_timeout(read_ns or LIMIT)
    local client <close> = H2.client(conn, if writer ~= nil then writer(conn) else conn end, opts)
    body(client)
    client:close()
    assert(server:join(LIMIT))
  end)
end

--- Reads the body of `response` whole.
local function body_of(response: H2.Response): string
  return assert(Stream.read_all(response))
end

--- The client sends the preface and SETTINGS with push off, ACKs the
--- server's SETTINGS, and a GET's response comes back whole.
local function test_a_get_and_its_response()
  local acked = false
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x3, 100 } })
    assert(p.settings[0x2] == 0, "push is not turned off")
    assert(p.settings[0x4] == 1024 * 1024)
    local fields, f = read_request(p)
    assert(f.stream == 1 and (f.flags & H2.END_STREAM) ~= 0)
    assert(fields[":method"] == "GET" and fields[":path"] == "/hello" and fields[":scheme"] == "https")
    assert(fields[":authority"] == "example.com" and fields["x-id"] == "7", fields["x-id"])
    respond(p, 1, { { ":status", "200" }, { "content-type", "text/plain" }, { "set-cookie", "a" },
      { "set-cookie", "b" } }, false)
    send(p, H2.DATA, 0, 1, "hel")
    send(p, H2.DATA, H2.END_STREAM, 1, "lo")
    local ack = next_frame(p)
    while ack.type ~= H2.SETTINGS do ack = next_frame(p) end
    acked = (ack.flags & H2.ACK) ~= 0
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/hello", authority = "example.com",
      headers = { ["X-Id"] = "7" } }))
    assert(response.status == 200 and response.stream == 1)
    assert(response.headers["content-type"] == "text/plain")
    assert(response.headers["set-cookie"] == "a\nb", response.headers["set-cookie"])
    assert(body_of(response) == "hello")
    assert(next(response:trailers()) == nil)
  end)
  assert(acked, "the client did not ACK the server's SETTINGS")
end

--- A PING from the server is echoed with ACK, and the client's own PING
--- returns once the server echoes it.
local function test_ping_both_ways()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    send(p, H2.PING, 0, 0, "12345678")
    local echoed = false
    while true do
      local f = next_frame(p)
      if f.type == H2.PING and (f.flags & H2.ACK) ~= 0 then
        assert(f.payload == "12345678")
        echoed = true
      elseif f.type == H2.PING then
        assert(echoed, "the client's PING came before the echo of the server's")
        send(p, H2.PING, H2.ACK, 0, f.payload)
        break
      end
    end
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    Clock.sleep(Clock.ms(50))!
    assert(client:ping(LIMIT))
  end)
end

--- A response that streams for as long as it likes holds up no other
--- request: the second is answered whole while the first is open, and
--- the first's body is read a chunk at a time as the server sends it.
local function test_a_long_response_holds_up_no_other_request()
  local read_first = false
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local a, fa = read_request(p)
    assert(a[":path"] == "/poll" and fa.stream == 1)
    assert(read_body(p, 1) == "{}")
    respond(p, 1, { { ":status", "200" } }, false)
    send(p, H2.DATA, 0, 1, "first")
    local b, fb = read_request(p)
    assert(b[":path"] == "/other" and fb.stream == 3)
    local body = read_body(p, 3)
    assert(body == "ping", body)
    respond(p, 3, { { ":status", "201" } }, false)
    send(p, H2.DATA, H2.END_STREAM, 3, "pong")
    while not read_first do Clock.sleep(Clock.ms(1))! end
    send(p, H2.DATA, 0, 1, "second")
    send(p, H2.DATA, H2.END_STREAM, 1, "")
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local poll <close> = assert(client:request({ method = "POST", path = "/poll", authority = "a", body = "{}" }))
    local other = Poll.spawn(function()
      local response <close> = assert(client:request({ method = "POST", path = "/other", authority = "a", body = "ping" }))
      assert(response.status == 201 and body_of(response) == "pong")
    end)
    assert(other:join(LIMIT))
    assert(poll:read() == "first")
    read_first = true
    assert(poll:read() == "second")
    assert(poll:read() == false)
  end)
end

--- With a stream window of 16 bytes, the server may send 16 bytes and
--- then waits: the client gives the window back as the body is read.
local function test_a_tiny_window_is_given_back_as_the_body_is_read()
  local body = ("0123456789abcdef"):rep(20)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    assert(p.settings[0x4] == 16)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    send_body(p, f.stream, body, 16, 7, function(window: integer)
      assert(window <= 16, "the client gave back more than it read")
    end)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(body_of(response) == body)
  end, { window = 16 })
end

--- Data past a stream's window resets that stream with
--- FLOW_CONTROL_ERROR; the connection goes on.
local function test_data_past_the_window_resets_the_stream()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    send(p, H2.DATA, 0, f.stream, ("x"):rep(17))
    local reset = next_of(p, H2.RST_STREAM)
    assert(reset.stream == f.stream and string.unpack(">I4", reset.payload) == H2.FLOW_CONTROL_ERROR)
    local _, again = read_request(p)
    respond(p, again.stream, { { ":status", "204" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    local got, why = response:read()
    assert(got == nil and why.code == H2.FLOW_CONTROL_ERROR, tostring(why))
    local next_one <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(next_one.status == 204 and next_one:read() == false)
  end, { window = 16 })
end

--- A body is sent no faster than the windows the server gives: with an
--- initial window of 10 no DATA frame passes it, and the body arrives
--- whole as the server grows the stream's and the connection's windows.
local function test_a_body_waits_for_the_servers_window()
  local body = ("abcdefghij"):rep(50)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x4, 10 } })
    local _, f = read_request(p)
    assert((f.flags & H2.END_STREAM) == 0)
    local got = read_body(p, f.stream, function(n: integer)
      assert(n <= 10, "a DATA frame of " .. tostring(n) .. " bytes passes the window")
      if n > 0 then
        send(p, H2.WINDOW_UPDATE, 0, f.stream, string.pack(">I4", n))
        send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", n))
      end
    end)
    assert(got == body)
    respond(p, f.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a",
      body = Stream.from_string(body, 33) }))
    assert(response.status == 200)
  end)
end

--- A Reader that waits until `opened`, then gives "late" and ends, or fails with `fails`.
local class Gated is Stream.Reader
  opened: function(): boolean
  fails?: string
  mut given: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if self.given then return false end
    while not self.opened() do
      local slept, why = Clock.sleep(Clock.ms(5))
      if not slept then return nil, why end
    end
    self.given = true
    local fails = self.fails
    if fails ~= nil then return nil, Failure.new(fails) end
    return "late"
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A response's end waits for the request's body where it is a 2xx, which says the server took the body; where the body
--- fails after it, or the connection ends, so does the read. A server that asks for no more ends the wait, and any other
--- status needs no more of it.
local function test_the_end_of_a_2xx_waits_for_the_requests_body()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  local record Case
    status: string
    --- What the server does once it has sent the whole response.
    after: string
    fails?: string
    said: string
  end
  local cases: {Case} = {
    { status = "200", after = "reads", said = "false" },
    { status = "200", after = "resets", said = "false" },
    { status = "200", after = "closes", said = "h2: " },
    { status = "200", after = "nothing", fails = "the disk went away", said = "the disk went away" },
    { status = "200", after = "drains", said = "false" },
    { status = "200", after = "reads and closes", said = "h2: the server closed the connection" },
    { status = "200", after = "reads and resets", said = "false" },
    { status = "200", after = "reads and breaks", said = "INTERNAL_ERROR" },
    { status = "200", after = "reads and stalls", said = "low_speed" },
    { status = "413", after = "reads and stalls", said = "false" },
    { status = "200", after = "breaks", said = "INTERNAL_ERROR" },
    { status = "200", after = "leaves", said = "the stream was not processed" },
    { status = "413", after = "breaks", said = "false" },
    { status = "404", after = "nothing", said = "false" },
    { status = "413", after = "resets", said = "false" },
  }
  for i, case in ipairs(cases) do
    local open = false
    exchange(function(conn: Net.Conn)
      local p = handshake(conn)
      local _, f = read_request(p)
      respond(p, f.stream, { { ":status", case.status } }, true)
      if case.after == "reads" then
        open = true
        assert(read_body(p, f.stream, function(_: integer) end) == "late")
      elseif case.after == "drains" or case.after:sub(1, 5) == "reads" then
        if case.after == "drains" then
          send(p, H2.GOAWAY, 0, 0, string.pack(">I4I4", f.stream, H2.NO_ERROR))
        end
        open = true
        assert(read_body(p, f.stream) == "late")
        if case.after == "reads and stalls" then
          while next_frame(p).type ~= H2.GOAWAY do end
          return
        end
        local ping = next_of(p, H2.PING)
        if case.after == "drains" then
          send(p, H2.PING, H2.ACK, 0, ping.payload)
        elseif case.after ~= "reads and closes" then
          send(p, H2.RST_STREAM, 0, f.stream,
            string.pack(">I4", if case.after == "reads and resets" then H2.NO_ERROR else H2.INTERNAL_ERROR end))
        end
        return
      elseif case.after == "resets" then
        send(p, H2.RST_STREAM, 0, f.stream, string.pack(">I4", H2.NO_ERROR))
      elseif case.after == "breaks" then
        send(p, H2.RST_STREAM, 0, f.stream, string.pack(">I4", H2.INTERNAL_ERROR))
      elseif case.after == "leaves" then
        send(p, H2.GOAWAY, 0, 0, string.pack(">I4I4", 0, H2.NO_ERROR))
        return
      elseif case.after == "closes" then
        return
      end
      open = open or case.fails ~= nil
      -- The client takes back what it will not send.
      if case.after == "nothing" then next_of(p, H2.RST_STREAM) end
      next_of(p, H2.GOAWAY)
    end, function(client: H2.Client)
      local body: Gated = { opened = function(): boolean return open end, fails = case.fails, given = false, skip = nil }
      local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = body,
        low_speed_bytes = if case.after == "reads and stalls" then 1000 else nil end, low_speed_ns = Clock.ms(300) }))
      -- What the server did last has come, and has cancelled the body.
      if case.after == "resets" or case.after == "breaks" or case.status == "413" then
        assert(Clock.sleep(Clock.ms(50)))
      end
      local got, why = response:read()
      local said = if got == nil then tostring(why) else tostring(got) end
      assert(said:find(case.said, 1, true) ~= nil, tostring(i) .. ": " .. said)
      assert(body.given == (case.after == "drains" or case.after:sub(1, 5) == "reads" or case.fails ~= nil), tostring(i))
    end)
  end
end

--- A Writer to `conn` that takes a byte every `byte_ns`, and at least
--- `least_ns` for each write.
local class Slow is Stream.Writer
  conn: Net.Conn
  least_ns: integer
  byte_ns: integer

  function write(self, data: string): (true) | (nil, Failure)
    local slept, why = Clock.sleep(math.max(#data * self.byte_ns, self.least_ns))
    if not slept then return nil, why end
    return self.conn:write(data)
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.conn:abort()
  end
end

--- A Writer to `conn` whose writes return some time after their bytes went.
local class LateReturn is Stream.Writer
  conn: Net.Conn

  function write(self, data: string): (true) | (nil, Failure)
    local ok, why = self.conn:write(data)
    if not ok then return nil, why end
    return Clock.sleep(Clock.ms(50))
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.conn:abort()
  end
end

--- It waits until the body is written, not only queued: closing the client then would cut it.
local function test_the_end_of_a_2xx_waits_for_a_slow_write()
  local body = ("u"):rep(40000)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, true)
    assert(#read_body(p, f.stream) == #body)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local began = Clock.monotonic_ns()
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = body }))
    assert(response:read() == false)
    local took = Clock.monotonic_ns() - began
    assert(took >= Clock.ms(200), "the read ended after " .. tostring(took // Clock.ms(1)) .. " ms")
  end, nil, nil, function(conn: Net.Conn): Stream.Writer
    local slow: Slow = { conn = conn, least_ns = 0, byte_ns = Clock.ms(200) // 40000 }
    return slow
  end)
end

--- A client that closed its connection as the read ended would cut what the server has not read: the answers to its
--- frames would meet a closed socket.
local function test_a_request_ends_once_the_server_has_read_its_body()
  local size = 1 << 20
  local got = 0
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local server = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      local p = handshake(conn, { { h2_rules.INITIAL_WINDOW_SIZE, 1 << 24 } })
      send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", 1 << 24))
      local _, f = read_request(p)
      respond(p, f.stream, { { ":status", "200" } }, true)
      assert(Clock.sleep(Clock.ms(100)))
      got = #read_body(p, f.stream, function(n: integer)
        send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", n))
      end)
      next_of(p, H2.GOAWAY)
    end)
    local conn = assert(Net.connect(listener.address))
    local client <close> = H2.client(conn, conn)
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", scheme = "http", body = ("u"):rep(size) }))
    assert(response.status == 200 and body_of(response) == "")
    client:close()
    assert(server:join())
  end)
  assert(got == size, tostring(got))
end

--- A megabyte each way, in frames of the largest size the server allows.
local function test_large_bodies_each_way()
  local up = ("u"):rep(1024 * 1024 + 7)
  local down = ("d"):rep(1024 * 1024 + 11)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x5, 65536 } })
    p.frames:set_max(65536)
    local fields, f = read_request(p)
    assert(fields["content-length"] == tostring(#up))
    local largest = 0
    local got = read_body(p, f.stream, function(n: integer)
      largest = math.max(largest, n)
      if n > 0 then
        send(p, H2.WINDOW_UPDATE, 0, f.stream, string.pack(">I4", n))
        send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", n))
      end
    end)
    assert(got == up and largest > 16384 and largest <= 65536, tostring(largest))
    respond(p, f.stream, { { ":status", "200" }, { "content-length", tostring(#down) } }, false)
    send_body(p, f.stream, down, 1024 * 1024, 16384)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response <close> = assert(client:request({ method = "POST", path = "/", authority = "a", body = up }))
    assert(body_of(response) == down)
  end)
end

--- RST_STREAM before the headers fails the request with its code; after
--- them, the body's read. A response closed early resets with CANCEL.
local function test_rst_stream_fails_the_stream_alone()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, one = read_request(p)
    send(p, H2.RST_STREAM, 0, one.stream, string.pack(">I4", H2.REFUSED_STREAM))
    local _, two = read_request(p)
    respond(p, two.stream, { { ":status", "200" } }, false)
    send(p, H2.DATA, 0, two.stream, "part")
    send(p, H2.RST_STREAM, 0, two.stream, string.pack(">I4", H2.INTERNAL_ERROR))
    local _, three = read_request(p)
    respond(p, three.stream, { { ":status", "200" } }, false)
    local cancel = next_of(p, H2.RST_STREAM)
    assert(cancel.stream == three.stream and string.unpack(">I4", cancel.payload) == H2.CANCEL)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local refused, why = client:request({ method = "GET", path = "/1", authority = "a" })
    assert(refused == nil and why.code == H2.REFUSED_STREAM, tostring(why))
    local two <close> = assert(client:request({ method = "GET", path = "/2", authority = "a" }))
    local got, broke = Stream.read_all(two)
    assert(got == nil and broke.code == H2.INTERNAL_ERROR, tostring(broke))
    local three = assert(client:request({ method = "GET", path = "/3", authority = "a" }))
    assert(three:close())
    assert(client:usable())
  end)
end

--- GOAWAY fails the streams past its last one as refused, lets the others
--- finish, refuses new requests, and ends the connection after the last.
local function test_goaway_lets_the_streams_before_it_finish()
  local ended = false
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, one = read_request(p)
    local _, three = read_request(p)
    assert(one.stream == 1 and three.stream == 3)
    send(p, H2.GOAWAY, 0, 0, string.pack(">I4I4", 1, H2.NO_ERROR) .. "bye")
    respond(p, 1, { { ":status", "200" } }, false)
    send(p, H2.DATA, H2.END_STREAM, 1, "done")
    local last, why = p.frames:next()
    if last == nil then error(tostring(why)) end
    ended = last == false
  end, function(client: H2.Client)
    local first = Poll.spawn(function()
      local response <close> = assert(client:request({ method = "GET", path = "/1", authority = "a" }))
      assert(body_of(response) == "done")
    end)
    Clock.sleep(Clock.ms(20))!
    local refused, why = client:request({ method = "GET", path = "/3", authority = "a" })
    assert(refused == nil and why.code == H2.REFUSED_STREAM and tostring(why):find("bye", 1, true) ~= nil, tostring(why))
    assert(first:join(LIMIT))
    assert(not client:usable())
    local after, later = client:request({ method = "GET", path = "/4", authority = "a" })
    assert(after == nil and later.code == H2.REFUSED_STREAM, tostring(later))
    assert(client:failure() ~= nil)
  end)
  assert(ended, "the client did not close the connection after its last stream")
end

--- A server's own bytes in a failure (a bad `:status`, GOAWAY's debug
--- data) carry no control byte, so none reaches a terminal or a log as is.
local function test_a_servers_bytes_in_a_failure_hold_no_control_bytes()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "\27[31m\r\nX-Forged: 1" } }, true)
    next_of(p, H2.RST_STREAM)
    local _, again = read_request(p)
    assert(again.stream == 3)
    send(p, H2.GOAWAY, 0, 0, string.pack(">I4I4", 1, H2.NO_ERROR) .. "\27[2J\r\nforged line\\x41\u{202e}" .. ("d"):rep(300))
    -- The client, with no stream left, ends the connection.
    local last, why = p.frames:next()
    assert(last == false, tostring(why))
  end, function(client: H2.Client)
    local bad, why = client:request({ method = "GET", path = "/1", authority = "a" })
    assert(bad == nil and why.message:find("%c") == nil and why.message:find("\\x1b", 1, true) ~= nil,
      ("%q"):format(why!.message))
    local refused, goaway = client:request({ method = "GET", path = "/3", authority = "a" })
    assert(refused == nil and goaway.message:find("%c") == nil and goaway.message:find("forged line\\x5cx41\\xe2\\x80\\xaeddd", 1, true) ~= nil and
        goaway.message:find(("d"):rep(150) .. "...;", 1, true) ~= nil and not goaway.message:find(("d"):rep(201), 1, true),
      ("%q"):format(goaway!.message))
  end)
end

--- A header block split over HEADERS and CONTINUATION frames reads as
--- one, both ways; trailers come after the body.
local function test_continuation_and_trailers()
  local long = ("v"):rep(40000)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local fields, f = read_request(p)
    assert(fields["x-long"] == long)
    local block = p.encoder:encode({ { name = ":status", value = "200" }, { name = "x-a", value = "1" },
      { name = "x-b", value = "2" } })
    local third = #block // 3
    send(p, H2.HEADERS, 0, f.stream, block:sub(1, third))
    send(p, H2.CONTINUATION, 0, f.stream, block:sub(third + 1, 2 * third))
    send(p, H2.CONTINUATION, H2.END_HEADERS, f.stream, block:sub(2 * third + 1))
    send(p, H2.DATA, 0, f.stream, "body")
    respond(p, f.stream, { { "grpc-status", "0" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a",
      headers = { ["x-long"] = long } }))
    assert(response.headers["x-a"] == "1" and response.headers["x-b"] == "2")
    assert(body_of(response) == "body")
    assert(response:trailers()["grpc-status"] == "0")
  end)
end

--- A frame that breaks the protocol is a connection error: the client
--- sends GOAWAY with its code and fails every stream with it.
local function test_a_connection_error_fails_every_stream()
  local code = -1
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    read_request(p)
    read_request(p)
    send(p, H2.DATA, 0, 0, "on stream 0")
    local goaway = next_of(p, H2.GOAWAY)
    code = string.unpack(">I4", goaway.payload, 5)
  end, function(client: H2.Client)
    local failed = 0
    local tasks: mut {Poll.Task} = {}
    for i = 1, 2 do
      tasks[i] = Poll.spawn(function()
        local response, why = client:request({ method = "GET", path = "/", authority = "a" })
        assert(response == nil and why.code == H2.PROTOCOL_ERROR, tostring(why))
        failed = failed + 1
      end)
    end
    for _, t in ipairs(tasks) do
      assert(t:join(LIMIT))
    end
    assert(failed == 2 and client:failure() ~= nil)
  end)
  assert(code == H2.PROTOCOL_ERROR)
end

--- A server that closes the connection fails the request waiting on it.
local function test_the_server_closing_fails_the_open_request()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    read_request(p)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a" })
    assert(response == nil and tostring(why):find("closed", 1, true) ~= nil, tostring(why))
  end)
end

--- A request past its timeout fails "timeout" and its stream is reset.
local function test_a_request_past_its_timeout_is_reset()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    local reset = next_of(p, H2.RST_STREAM)
    assert(reset.stream == f.stream and string.unpack(">I4", reset.payload) == H2.CANCEL)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a", timeout_ns = Clock.ms(50) })
    assert(response == nil and why.kind == "timeout", tostring(why))
  end)
end

--- With SETTINGS_MAX_CONCURRENT_STREAMS of 1 a second request waits for
--- the first to end before it opens its stream.
local function test_a_request_waits_for_room_to_open_a_stream()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x3, 1 } })
    next_of(p, H2.SETTINGS)
    local _, one = read_request(p)
    Clock.sleep(Clock.ms(30))!
    respond(p, one.stream, { { ":status", "200" } }, true)
    local _, two = read_request(p)
    assert(two.stream == 3)
    respond(p, two.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local order: mut {string} = {}
    local tasks: mut {Poll.Task} = {}
    for i = 1, 2 do
      tasks[i] = Poll.spawn(function()
        local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
        assert(response:read() == false)
        local stream = tostring(response.stream)
        order[#order + 1] = stream
      end)
    end
    for _, t in ipairs(tasks) do
      assert(t:join(LIMIT))
    end
    assert(table.concat(order, " ") == "1 3")
  end)
end

--- A server table of 0 bytes: the client's next block says so first, and
--- enters nothing in the table.
local function test_the_servers_table_size_is_kept()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x1, 0 } })
    p.decoder = Hpack.decoder({ max_size = 0 })
    local ack = next_of(p, H2.SETTINGS)
    assert((ack.flags & H2.ACK) ~= 0)
    local fields, f = read_request(p)
    assert(fields[":path"] == "/t" and fields["x-a"] == "b")
    assert(p.decoder:size() == 0)
    respond(p, f.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response <close> = assert(client:request({ method = "GET", path = "/t", authority = "a",
      headers = { ["x-a"] = "b" } }))
    assert(response.status == 200)
  end)
end

--- A request with a field only HTTP/1.1 has is refused before it is sent.
local function test_hop_by_hop_fields_are_refused()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    for _, name in ipairs({ "Connection", "transfer-encoding", "Host", "upgrade" }) do
      local response, why = client:request({ method = "GET", path = "/", authority = "a", headers = { [name] = "x" } })
      assert(response == nil and tostring(why):find(name:lower(), 1, true) ~= nil, tostring(why))
    end
    local te, why = client:request({ method = "GET", path = "/", authority = "a", headers = { te = "gzip" } })
    assert(te == nil and tostring(why):find("te", 1, true) ~= nil)
    local spaced, spaced_why = client:request({ method = "GET", path = "/", authority = "a", scheme = "ht tp" })
    assert(spaced == nil and tostring(spaced_why):find("scheme", 1, true) ~= nil, tostring(spaced_why))
  end)
end

--- Frames read back as they were written, however the bytes are cut, and
--- one past the most fails FRAME_SIZE_ERROR.
local function test_frames_read_back_as_written()
  local frames: {H2.Frame} = {
    { type = H2.DATA, flags = H2.END_STREAM, stream = 1, payload = "abc" },
    { type = H2.SETTINGS, flags = H2.ACK, stream = 0, payload = "" },
    { type = 0xfa, flags = 0xff, stream = 0x7fffffff, payload = ("z"):rep(16384) },
  }
  local bytes: mut {string} = {}
  for _, f in ipairs(frames) do
    bytes[#bytes + 1] = H2.frame(f)
  end
  for _, cut in ipairs({ 1, 5, 9, 1000, 100000 }) do
    local reader = H2.frames(Stream.from_string(table.concat(bytes), cut))
    for _, want in ipairs(frames) do
      local got, why = reader:next()
      if got == nil then error(tostring(why)) end
      assert(got ~= false)
      assert(got.type == want.type and got.flags == want.flags and got.stream == want.stream and
          got.payload == want.payload)
    end
    assert(reader:next() == false)
  end
  local big = H2.frames(Stream.from_string(H2.frame({ type = 0, flags = 0, stream = 1, payload = ("x"):rep(16385) })))
  local got, why = big:next()
  assert(got == nil and why.code == H2.FRAME_SIZE_ERROR)
  -- Within the payload, and between it and the head.
  for _, kept in ipairs({ 10, 9 }) do
    local cut_short = H2.frames(Stream.from_string(H2.frame(frames[1]!):sub(1, kept)))
    local none, short = cut_short:next()
    assert(none == nil and tostring(short):find("inside a frame", 1, true) ~= nil)
  end
end

--- A task killed as it holds a client: the kill does not fail, and the
--- server sees the connection end.
local function test_a_killed_task_closes_its_client()
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  Poll.run(function()
    local held = false
    local task = Poll.spawn(function()
      local conn = assert(Net.connect(listener.address))
      local client <close> = H2.client(conn, conn)
      held = client:usable()
      local _, _ = Clock.sleep(Clock.seconds(60))
    end)
    local conn <close> = assert(listener:accept())
    conn:set_timeout(Clock.seconds(10))
    while not held do assert(Clock.sleep(Clock.ms(1))) end
    task:kill()
    while true do
      local chunk, why = conn:read(4096)
      assert(chunk ~= nil, tostring(why))
      if chunk == false then break end
    end
  end)
end

--- Draining what came long ago is no word from the server.
local function test_heard_is_when_a_frame_came_not_when_its_data_is_read()
  local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
  Poll.run(function()
    local serving = Poll.spawn(function()
      local conn <close> = assert(listener:accept())
      assert(conn:write(H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" })))
      assert(conn:write(H2.frame({ type = H2.HEADERS, flags = H2.END_HEADERS, stream = 1, payload = "\x88" })))
      assert(conn:write(H2.frame({ type = H2.DATA, flags = 0, stream = 1, payload = "old" })))
      while true do
        local chunk, _ = conn:read(4096)
        if chunk == nil or chunk == false then return end
      end
    end)
    local conn = assert(Net.connect(listener.address))
    local client <close> = H2.client(conn, conn)
    local made = client:heard_ns()
    local response = assert(client:request({ method = "GET", path = "/", authority = "a.test" }))
    assert(Clock.sleep(Clock.ms(50)))
    local before = client:heard_ns()
    assert(before > made)
    local old, why = response:read()
    assert(old == "old", tostring(why))
    assert(client:heard_ns() == before)
    client:close()
    assert(serving:join())
  end)
end

--- A connection that times out a read sends PING, and goes on while the
--- server echoes it; a server that echoes nothing ends the connection.
local function test_a_quiet_connection_is_kept_by_ping()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    local pings = 0
    while pings < 2 do
      local ping = next_frame(p)
      if ping.type == H2.PING and (ping.flags & H2.ACK) == 0 then
        send(p, H2.PING, H2.ACK, 0, ping.payload)
        pings = pings + 1
      end
    end
    send(p, H2.DATA, H2.END_STREAM, f.stream, "late")
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(body_of(response) == "late")
    assert(client:usable())
  end, nil, Clock.ms(100))
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    Clock.sleep(Clock.ms(500))!
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    local got, why = response:read()
    assert(got == nil and why.kind == "timeout", tostring(why))
    assert(not client:usable())
  end, nil, Clock.ms(100))
end

--- The failure the connection ends with, once it ends.
local function connection_failure(client: H2.Client): Failure
  for _ = 1, 1000 do
    local why = client:failure()
    if why ~= nil then return why end
    Clock.sleep(Clock.ms(5))!
  end
  error("the connection did not end")
end

--- A request's body that waits on a read forever, and notes its close.
local class Stalled is Stream.Reader
  wake: Poll.Notifier
  mut closed: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local ok, why = self.wake:wait()
    if not ok then return nil, why end
    return false
  end

  function close(self): (true) | (nil, Failure)
    self.closed = true
    return true
  end
end

--- Waits a while for `body` to be closed.
local function closed_soon(body: Stalled): boolean
  for _ = 1, 200 do
    if body.closed then return true end
    Clock.sleep(Clock.ms(5))!
  end
  return body.closed
end

--- A body whose Reader waits forever is cancelled and closed once the
--- response is closed, or the client: no task is left waiting on it.
local function test_a_bodys_read_ends_with_its_stream()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, true)
    local stream, code = reset_of(p)
    assert(stream == f.stream and code == H2.CANCEL)
    read_request(p)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local one: Stalled = { wake = Poll.notifier(), closed = false, skip = nil }
    local two: Stalled = { wake = Poll.notifier(), closed = false, skip = nil }
    local response = assert(client:request({ method = "POST", path = "/", authority = "a", body = one }))
    assert(response.status == 200)
    assert(response:close())
    assert(closed_soon(one), "closing the response left the body's Reader waiting")
    local waiting = Poll.spawn(function()
      local none, why = client:request({ method = "POST", path = "/", authority = "a", body = two })
      assert(none == nil, tostring(why))
    end)
    Clock.sleep(Clock.ms(20))!
    client:close()
    assert(closed_soon(two), "closing the client left the body's Reader waiting")
    assert(waiting:join(LIMIT))
  end)
end

--- A Reader of fixed bytes that then waits forever, and notes how far
--- it was read.
local class Fed is Stream.Reader
  data: string
  mut at: integer
  wake: Poll.Notifier

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if self.at > #self.data then
      local ok, why = self.wake:wait()
      if not ok then return nil, why end
      return false
    end
    local chunk = self.data:sub(self.at, self.at + 16383)
    self.at = self.at + #chunk
    return chunk
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A Writer whose writes never end: a server that reads nothing.
local class Stuck is Stream.Writer
  wake: Poll.Notifier

  function write(self, _data: string): (true) | (nil, Failure)
    local ok, why = self.wake:wait()
    if not ok then return nil, why end
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- Sends a body of `size` bytes to a server that takes one every
--- `byte_ns`, held to `low_bytes` a second over `low_ns`.
local function slow_upload(size: integer, byte_ns: integer, low_bytes: integer, low_ns: integer)
  local body = ("u"):rep(size)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x4, #body } })
    send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", #body))
    local _, f = read_request(p)
    assert(#read_body(p, f.stream) == #body)
    respond(p, f.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = body,
      low_speed_bytes = low_bytes, low_speed_ns = low_ns }))
    assert(response.status == 200)
  end, nil, nil, function(conn: Net.Conn): Stream.Writer
    local slow: Slow = { conn = conn, least_ns = 0, byte_ns = byte_ns }
    return slow
  end)
end

--- An upload that moves is not cut by `low_speed_bytes`, though all that
--- the client had queued of it takes longer than `low_speed_ns` to go.
local function test_a_slow_upload_that_moves_is_no_stall()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  slow_upload(512 * 1024, 2500, 1000, Clock.ms(300))
  -- The first piece of a body is a small one: 64 KiB would take 1.6 s.
  slow_upload(64 * 1024, 25000, 10000, Clock.seconds(1))
end

--- A Writer to `conn` that keeps the size of its largest write.
local class Sized is Stream.Writer
  conn: Net.Conn
  mut largest: integer

  function write(self, data: string): (true) | (nil, Failure)
    self.largest = math.max(self.largest, #data)
    return self.conn:write(data)
  end

  function close(self): (true) | (nil, Failure)
    return self.conn:close()
  end

  function abort(self): (true) | (nil, Failure)
    return self.conn:abort()
  end
end

--- A fast upload goes in large writes, whatever the chunks its Reader gives.
local function test_a_fast_upload_goes_in_large_writes()
  local body = ("u"):rep(1 << 20)
  for _, chunk in ipairs({ 1000, 4096, 10000, 16000, 16384, 65536 }) do
    local sized: Sized? = nil
    exchange(function(conn: Net.Conn)
      local p = handshake(conn, { { 0x4, #body } })
      send(p, H2.WINDOW_UPDATE, 0, 0, string.pack(">I4", #body))
      local _, f = read_request(p)
      assert(read_body(p, f.stream) == body)
      respond(p, f.stream, { { ":status", "200" } }, true)
      next_of(p, H2.GOAWAY)
    end, function(client: H2.Client)
      assert(client:ping(LIMIT))
      local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = Stream.from_string(body, chunk) }))
      assert(response.status == 200)
    end, nil, nil, function(conn: Net.Conn): Stream.Writer
      local made: Sized = { conn = conn, largest = 0 }
      sized = made
      return made
    end)
    local largest = assert(sized).largest
    assert(largest > 32 * 1024 and largest < 66 * 1024, ("chunks of %d: the largest write is %d"):format(chunk, largest))
  end
end

--- A Reader that gives a byte every 50 ms, without end.
local class Drip is Stream.Reader
  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local slept, why = Clock.sleep(Clock.ms(50))
    if not slept then return nil, why end
    return "u"
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A server that stops taking bytes is found while the caller's Reader is
--- still giving some: those queued wait for the server.
local function test_a_stuck_write_is_a_stall_though_the_body_still_comes()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  Poll.run(function()
    local source: Fed = { data = H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" }), at = 1, wake = Poll.notifier(), skip = nil }
    local sink: Stuck = { wake = Poll.notifier() }
    local client <close> = H2.client(source, sink)
    local drip: Drip = { skip = nil }
    local response, why = client:request({ method = "PUT", path = "/", authority = "a", body = drip,
      low_speed_bytes = 1000, low_speed_ns = Clock.ms(300), timeout_ns = Clock.seconds(5) })
    assert(response == nil and why.message:find("low_speed_bytes", 1, true) ~= nil, tostring(why))
  end)
end

--- A Reader that waits `wait_ns` before its one chunk.
local class Late is Stream.Reader
  wait_ns: integer
  mut given: boolean

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    if self.given then return false end
    assert(Clock.sleep(self.wait_ns))
    self.given = true
    return "late"
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- Sends `body` to a server that takes it a byte at a time and sends
--- PINGs without end, which is slow all the same: what answers them is none
--- of the body.
local function starved(body: string | Stream.Reader)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x4, 0 } })
    local _, f = read_request(p)
    local pings = H2.frame({ type = H2.PING, flags = 0, stream = 0, payload = ("p"):rep(8) }):rep(4)
    local grown = H2.frame({ type = H2.WINDOW_UPDATE, flags = 0, stream = f.stream, payload = string.pack(">I4", 1) })
    local drain = Poll.spawn(function()
      while true do
        local chunk = conn:read()
        if chunk == nil or chunk == false then return end
      end
    end)
    while conn:write(grown .. pings) do
      assert(Clock.sleep(Clock.ms(20)))
    end
    drain:cancel()
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response, why = client:request({ method = "PUT", path = "/", authority = "a", body = body,
      low_speed_bytes = 1000, low_speed_ns = Clock.ms(300), timeout_ns = Clock.seconds(5) })
    assert(response == nil and why.message:find("low_speed_bytes", 1, true) ~= nil, tostring(why))
  end)
end

--- A body queued past the first write's piece goes once: the writes grow
--- as the server takes them, over what is left alone.
local function test_a_body_of_a_few_writes_goes_once()
  for _, size in ipairs({ 16 * 1024, 20 * 1024, 40 * 1024, 60 * 1024 }) do
    local body = ("0123456789abcdef"):rep(size // 16)
    exchange(function(conn: Net.Conn)
      local p = handshake(conn)
      local _, f = read_request(p)
      assert(read_body(p, f.stream) == body)
      respond(p, f.stream, { { ":status", "200" } }, true)
      next_of(p, H2.GOAWAY)
    end, function(client: H2.Client)
      local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = body }))
      assert(response.status == 200)
    end)
  end
end

--- A response that is all here is closed with no reset, also where the
--- server answered before the client's write of the body's end returned, and
--- the client asks no PING about a body whose response is closed.
local function test_a_close_after_a_whole_answer_sends_nothing()
  -- No write returns while there is a frame to read.
  local _time <close> = Testing.hold()
  for _, status in ipairs({ "200", "404" }) do
    -- A string ends with its last DATA frame, and a Reader with an empty one.
    local bodies: {string | Stream.Reader} = { "upload", Stream.from_string("upload", 3) }
    for _, body in ipairs(bodies) do
      exchange(function(conn: Net.Conn)
        local p = handshake(conn)
        local _, f = read_request(p)
        assert(read_body(p, f.stream) == "upload")
        respond(p, f.stream, { { ":status", status } }, true)
        local last = next_frame(p)
        while last.type == H2.WINDOW_UPDATE or last.type == H2.SETTINGS do last = next_frame(p) end
        assert(last.type == H2.GOAWAY, "a frame of type " .. tostring(last.type) .. " came after the close")
      end, function(client: H2.Client)
        local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = body }))
        assert(response.status == math.tointeger(tonumber(status)))
        assert(response:close())
        -- Until the write has returned, so that what follows it is seen.
        assert(Clock.sleep(Clock.ms(100)))
      end, nil, nil, function(conn: Net.Conn): Stream.Writer
        local late: LateReturn = { conn = conn }
        return late
      end)
    end
  end
end

--- A Reader that gives a byte each time, which the server takes one of
--- at a time, does not begin the count again.
local function test_a_starved_upload_is_a_stall_whatever_else_is_written()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  starved(("u"):rep(1000))
  starved(Stream.from_string(("u"):rep(1000), 1))
end

--- The time the caller's Reader takes is no stall of the server's, also
--- where it gives a chunk just before the stream is measured: here the
--- chunk's write is under way then.
local function test_a_body_slow_to_come_from_the_caller_is_no_stall()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    assert(read_body(p, f.stream) == "late")
    respond(p, f.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local late: Late = { wait_ns = Clock.ms(1400), given = false, skip = nil }
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = late,
      low_speed_bytes = 1, low_speed_ns = Clock.ms(500) }))
    assert(response.status == 200)
  end, nil, nil, function(conn: Net.Conn): Stream.Writer
    local slow: Slow = { conn = conn, least_ns = Clock.ms(200), byte_ns = 2500 }
    return slow
  end)
end

--- The response's headers are bytes that moved: a body has the whole of
--- `low_speed_ns` to begin after them.
local function test_the_headers_that_came_count_as_moved()
  local _time <close> = Testing.hold({ most_ns = Clock.seconds(10) })
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    assert(Clock.sleep(Clock.ms(200)))
    respond(p, f.stream, { { ":status", "200" } }, false)
    assert(Clock.sleep(Clock.ms(600)))
    send(p, H2.DATA, H2.END_STREAM, f.stream, "body")
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a",
      low_speed_bytes = 1, low_speed_ns = Clock.ms(600) }))
    assert(body_of(response) == "body")
  end)
end

--- A server that sends frames that do no work, without end, is dropped,
--- also where it reads none of the answers, which would pile up: the
--- clock is held, so the budget does not grow.
local function test_a_flood_of_frames_that_do_no_work_ends_the_connection()
  local _time <close> = Testing.hold()
  local floods: {string: H2.Frame} = {
    SETTINGS = { type = H2.SETTINGS, flags = 0, stream = 0, payload = "" },
    ["SETTINGS ACK"] = { type = H2.SETTINGS, flags = H2.ACK, stream = 0, payload = "" },
    PING = { type = H2.PING, flags = 0, stream = 0, payload = ("p"):rep(8) },
    ["PING ACK"] = { type = H2.PING, flags = H2.ACK, stream = 0, payload = ("p"):rep(8) },
    PRIORITY = { type = H2.PRIORITY, flags = 0, stream = 1, payload = ("\0"):rep(5) },
    unknown = { type = 0xbe, flags = 0, stream = 0, payload = "" },
  }
  for name, frame in pairs(floods) do
    Poll.run(function()
      local settings = H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" })
      local source: Fed = { data = settings .. H2.frame(frame):rep(2000), at = 1, wake = Poll.notifier(), skip = nil }
      local sink: Stuck = { wake = Poll.notifier() }
      local client <close> = H2.client(source, sink)
      while client:usable() and source.at <= #source.data do
        Clock.sleep(Clock.ms(50))!
      end
      local why = client:failure()
      assert(why ~= nil and why.code == H2.ENHANCE_YOUR_CALM, name .. ": " .. tostring(why))
    end)
  end
end

--- A server that answers each frame of a body with a PING, as gRPC's do,
--- is no flood: the clock is held, so the budget does not grow. Each body
--- is a byte and then an empty frame, as its Reader's end comes late.
local function test_a_ping_for_each_frame_of_an_upload_is_no_flood()
  local uploads <const> = 1100
  local _time <close> = Testing.hold()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    for _ = 1, uploads do
      local _, f = read_request(p)
      local ended, echoes = false, 0
      while echoes < 2 do
        local g = next_frame(p)
        if g.type == H2.DATA then
          ended = (g.flags & H2.END_STREAM) ~= 0
          send(p, H2.PING, 0, 0, ("p"):rep(8))
        elseif g.type == H2.PING then
          echoes = echoes + 1
        end
      end
      assert(ended)
      respond(p, f.stream, { { ":status", "200" } }, true)
    end
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    for _ = 1, uploads do
      local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a",
        body = Stream.from_string("u", 1) }))
      assert(response.status == 200)
    end
  end)
end

--- A Writer that takes what is written until `stuck`.
local class Sticks is Stream.Writer
  mut stuck: boolean
  mut size: integer
  wake: Poll.Notifier

  function write(self, data: string): (true) | (nil, Failure)
    if self.stuck then
      local ok, why = self.wake:wait()
      if not ok then return nil, why end
    end
    self.size = self.size + #data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- A Reader that gives `first`, and `data` once woken.
local class Later is Stream.Reader
  mut first: string
  fed: Fed
  wake: Poll.Notifier

  function read(self, max_bytes?: integer): (string | false) | (nil, Failure)
    if self.first ~= "" then
      local first = self.first
      self.first = ""
      return first
    end
    if self.fed.at == 1 then
      local ok, why = self.wake:wait()
      if not ok then return nil, why end
    end
    return self.fed:read(max_bytes)
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A server that may send many PINGs, for the many frames of an upload,
--- and reads none of the answers: the client reads no more of them once
--- its answers pile up.
local function test_pings_into_a_stalled_write_are_read_no_further()
  local _time <close> = Testing.hold()
  local frames <const> = 45000
  local ping = H2.frame({ type = H2.PING, flags = 0, stream = 0, payload = ("p"):rep(8) })
  Poll.run(function()
    local source: Later = {
      first = H2.frame({ type = H2.SETTINGS, flags = 0, stream = 0, payload = "" }), wake = Poll.notifier(),
      fed = { data = ping:rep(frames), at = 1, wake = Poll.notifier(), skip = nil }, skip = nil,
    }
    local sink: Sticks = { stuck = false, size = 0, wake = Poll.notifier() }
    local client <close> = H2.client(source, sink)
    local sending = Poll.spawn(function()
      local _, _ = client:request({ method = "PUT", path = "/", authority = "a",
        body = Stream.from_string(("u"):rep(frames), 1) })
    end)
    while sink.size < 10 * frames do Clock.sleep(Clock.ms(50))! end
    sink.stuck = true
    source.wake:notify_all()
    local was = -1
    while source.fed.at ~= was do
      was = source.fed.at
      Clock.sleep(Clock.ms(50))!
    end
    assert(client:usable(), tostring(client:failure()))
    assert(was > 1 and was < #source.fed.data, ("the client read %d of %d bytes"):format(was, #source.fed.data))
    sending:kill()
  end)
end

--- Response fields RFC 9113 8.2 calls malformed reset the stream with
--- PROTOCOL_ERROR: CR, LF or NUL in a value, a name that is no token, a
--- field only HTTP/1.1 has.
local function test_malformed_response_fields_reset_the_stream()
  local cases: {{string}} = {
    { "x-a", "a\r\nx-b: c" }, { "x-a", "a\0b" }, { "x a", "1" }, { "connection", "close" },
    { "transfer-encoding", "chunked" },
  }
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    for _, field in ipairs(cases) do
      local _, f = read_request(p)
      respond(p, f.stream, { { ":status", "200" }, field }, true)
      local stream, code = reset_of(p)
      assert(stream == f.stream and code == H2.PROTOCOL_ERROR, field[1])
    end
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    for _, field in ipairs(cases) do
      local response, why = client:request({ method = "GET", path = "/", authority = "a" })
      assert(response == nil and why.code == H2.PROTOCOL_ERROR, field[1])
    end
  end)
end

--- With a stream window of 1 no WINDOW_UPDATE of 0 goes out: the window
--- is given back a byte at a time as the body is read.
local function test_a_window_of_one_gives_back_no_zero()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    assert(p.settings[0x4] == 1)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    send(p, H2.DATA, 0, f.stream, "x")
    while true do
      local w = next_frame(p)
      if w.type == H2.WINDOW_UPDATE and w.stream == f.stream then
        assert(string.unpack(">I4", w.payload) == 1, "a WINDOW_UPDATE of 0")
        break
      end
    end
    send(p, H2.DATA, H2.END_STREAM, f.stream, "y")
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(body_of(response) == "xy")
  end, { window = 1 })
end

--- A SETTINGS_INITIAL_WINDOW_SIZE that changes moves the window of a
--- stream already open by the difference: a body held at a window of 0
--- goes once the server raises it.
local function test_a_new_initial_window_moves_open_streams()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn, { { 0x4, 0 } })
    conn:set_timeout(Clock.seconds(2))
    local _, f = read_request(p)
    send(p, H2.SETTINGS, 0, 0, settings_payload({ { 0x4, 5 } }))
    assert(read_body(p, f.stream) == "hello")
    respond(p, f.stream, { { ":status", "200" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    assert(client:ping(LIMIT))
    local response <close> = assert(client:request({ method = "PUT", path = "/", authority = "a", body = "hello" }))
    assert(response.status == 200)
  end)
end

--- A body shorter than its content-length at its end, or longer before
--- it, resets the stream with PROTOCOL_ERROR.
local function test_a_body_that_breaks_its_content_length_is_reset()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, short = read_request(p)
    respond(p, short.stream, { { ":status", "200" }, { "content-length", "5" } }, false)
    send(p, H2.DATA, H2.END_STREAM, short.stream, "abc")
    local s1, c1 = reset_of(p)
    assert(s1 == short.stream and c1 == H2.PROTOCOL_ERROR)
    local _, long = read_request(p)
    respond(p, long.stream, { { ":status", "200" }, { "content-length", "2" } }, false)
    send(p, H2.DATA, 0, long.stream, "abc")
    local s2, c2 = reset_of(p)
    assert(s2 == long.stream and c2 == H2.PROTOCOL_ERROR)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    for _ = 1, 2 do
      local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
      local got, why = Stream.read_all(response)
      assert(got == nil and why.code == H2.PROTOCOL_ERROR, tostring(why))
    end
  end)
end

--- A HEADERS frame's padding and priority are not part of its block.
local function test_padded_headers_with_priority_read_as_their_block()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    local block = p.encoder:encode({ { name = ":status", value = "200" }, { name = "x-a", value = "1" } })
    local flags = H2.END_HEADERS | H2.PADDED | H2.PRIORITY_FLAG | H2.END_STREAM
    send(p, H2.HEADERS, flags, f.stream, "\3" .. string.pack(">I4B", 0, 15) .. block .. "\0\0\0")
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(response.status == 200 and response.headers["x-a"] == "1")
    assert(response:read() == false)
  end)
end

--- One with no byte to say how long its padding is is a frame too short.
local function test_padded_headers_with_no_payload_are_a_frame_size_error()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    send(p, H2.HEADERS, H2.END_HEADERS | H2.PADDED, f.stream, "")
    local code = string.unpack(">I4", next_of(p, H2.GOAWAY).payload, 5)
    assert(code == H2.FRAME_SIZE_ERROR)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a" })
    assert(response == nil and why.code == H2.FRAME_SIZE_ERROR)
  end)
end

--- The client opens the connection's window to 16 MiB at once.
local function test_the_connection_window_opens_to_16_mib()
  exchange(function(conn: Net.Conn)
    local p = greet(conn)
    local f = next_frame(p)
    assert(f.type == H2.WINDOW_UPDATE and f.stream == 0)
    assert(string.unpack(">I4", f.payload) == 16 * 1024 * 1024 - 65535)
    send(p, H2.SETTINGS, 0, 0, "")
    next_of(p, H2.GOAWAY)
  end, function(_: H2.Client) end)
end

--- A name repeated in a response joins as HTTP/1's reader joins it:
--- a list with ", ", cookie pairs with "; ".
local function test_repeated_fields_join_as_http_1s_do()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" }, { "x-a", "1" }, { "cookie", "a=1" }, { "x-a", "2" }, { "cookie", "b=2" },
      { "x-a", "3" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(response.headers["x-a"] == "1, 2, 3" and response.headers["cookie"] == "a=1; b=2")
  end)
end

--- Informational responses are passed over for the final one.
local function test_informational_responses_are_skipped()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "100" } }, false)
    respond(p, f.stream, { { ":status", "103" }, { "link", "</a>" } }, false)
    respond(p, f.stream, { { ":status", "200" }, { "x-a", "1" } }, true)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(response.status == 200 and response.headers["x-a"] == "1" and response.headers["link"] == nil)
  end)
end

--- Frames that end the connection with the code RFC 9113 gives: a
--- PUSH_PROMISE with push off, an integer of HPACK that would wrap.
local function test_frames_that_end_the_connection()
  local cases: {string: integer} = { push = H2.PROTOCOL_ERROR, wrap = H2.COMPRESSION_ERROR }
  for what, want in pairs(cases) do
    exchange(function(conn: Net.Conn)
      local p = handshake(conn)
      local _, f = read_request(p)
      if what == "push" then
        send(p, H2.PUSH_PROMISE, H2.END_HEADERS, f.stream,
          string.pack(">I4", 2) .. p.encoder:encode({ { name = ":method", value = "GET" } }))
      else
        send(p, H2.HEADERS, H2.END_HEADERS, f.stream, "\0\127" .. ("\128"):rep(9) .. "\1abc")
      end
      assert(goaway_code(p) == want, what)
    end, function(client: H2.Client)
      local response, why = client:request({ method = "GET", path = "/", authority = "a" })
      assert(response == nil and why.code == want, what .. ": " .. tostring(why))
    end)
  end
end

--- A server's first frame must be its SETTINGS, not an ACK; a
--- WINDOW_UPDATE on a stream not yet opened is a PROTOCOL_ERROR.
local function test_a_settings_ack_first_or_an_idle_window_update_ends_the_connection()
  for _, what in ipairs({ "ack", "idle" }) do
    exchange(function(conn: Net.Conn)
      local p: Peer
      if what == "ack" then
        p = greet(conn)
        send(p, H2.SETTINGS, H2.ACK, 0, "")
      else
        p = handshake(conn)
        send(p, H2.WINDOW_UPDATE, 0, 5, string.pack(">I4", 1))
      end
      assert(goaway_code(p) == H2.PROTOCOL_ERROR, what)
    end, function(client: H2.Client)
      local why = connection_failure(client)
      assert(why.code == H2.PROTOCOL_ERROR, what .. ": " .. tostring(why))
    end)
  end
end

--- A stream's WINDOW_UPDATE past 2^31-1 resets that stream alone.
local function test_a_streams_window_past_the_most_resets_it()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    send(p, H2.WINDOW_UPDATE, 0, f.stream, string.pack(">I4", 0x7fffffff))
    local stream, code = reset_of(p)
    assert(stream == f.stream and code == H2.FLOW_CONTROL_ERROR)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a" })
    assert(response == nil and why.code == H2.FLOW_CONTROL_ERROR, tostring(why))
    assert(client:usable())
  end)
end

--- Empty CONTINUATION frames past what a header block may be end the
--- connection with ENHANCE_YOUR_CALM, though they add no bytes to the
--- block (CVE-2023-45288).
local function test_a_flood_of_empty_continuations_ends_the_connection()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    local block = p.encoder:encode({ { name = ":status", value = "200" } })
    local parts: mut {string} = { H2.frame({ type = H2.HEADERS, flags = H2.END_STREAM, stream = f.stream, payload = block }) }
    for _ = 1, 3000 do
      parts[#parts + 1] = H2.frame({ type = H2.CONTINUATION, flags = 0, stream = f.stream, payload = "" })
    end
    parts[#parts + 1] = H2.frame({ type = H2.CONTINUATION, flags = H2.END_HEADERS, stream = f.stream, payload = "" })
    -- The client may end the connection before it has all of them.
    local _, _ = conn:write(table.concat(parts))
    assert(goaway_code(p) == H2.ENHANCE_YOUR_CALM)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a" })
    assert(response == nil and why.code == H2.ENHANCE_YOUR_CALM, tostring(why))
  end, { max_header_list_bytes = 1000 })
end

--- A frame that comes a byte at a time is joined once, not once per
--- byte: with the collector stopped, reading a 16 KiB frame so allocates
--- about what the bytes and their reads take, where joining per byte
--- would allocate some 250 MiB.
local function test_a_frame_read_a_byte_at_a_time_is_joined_once()
  local payload = ("p"):rep(16384)
  local reader = H2.frames(Stream.from_string(H2.frame({ type = H2.DATA, flags = 0, stream = 1, payload = payload }), 1))
  collectgarbage("collect")
  collectgarbage("stop")
  local before = collectgarbage("count")
  local got, why = reader:next()
  local grew_kib = collectgarbage("count") - before
  collectgarbage("restart")
  if got == nil then error(tostring(why)) end
  assert(got ~= false and got.payload == payload)
  assert(grew_kib < 16 * 1024, ("reading the frame allocated %d KiB"):format(math.floor(grew_kib)))
end

--- Tiny DATA frames are held together and joined once 4 KiB of them
--- came, or once they are read, so a window's worth of them is neither
--- as many pieces nor a join per frame. The client's PING, echoed after
--- the frames, means the reader has taken them all before the body is
--- read.
local function test_tiny_data_frames_join()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    local parts: mut {string} = {}
    for i = 1, 6000 do
      parts[i] = H2.frame({ type = H2.DATA, flags = 0, stream = f.stream, payload = "b" })
    end
    parts[#parts + 1] = H2.frame({ type = H2.DATA, flags = H2.END_STREAM, stream = f.stream, payload = "" })
    assert(conn:write(table.concat(parts)))
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/", authority = "a" }))
    assert(client:ping(LIMIT))
    local sizes: mut {integer} = {}
    while true do
      local chunk, why = response:read()
      if chunk == nil then error(tostring(why)) end
      if chunk == false then break end
      sizes[#sizes + 1] = #chunk
    end
    assert(#sizes == 2 and sizes[1] == 4096 and sizes[2] == 1904, ("%d reads, the first of %d bytes"):format(#sizes, sizes[1] or 0))
  end)
end

--- Informational responses whose header lists add up past
--- max_header_list_bytes reset the stream with PROTOCOL_ERROR, though
--- each is under it.
local function test_informational_responses_past_the_list_bound_reset_the_stream()
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, f = read_request(p)
    for _ = 1, 3 do
      respond(p, f.stream, { { ":status", "103" }, { "link", ("l"):rep(400) } }, false)
    end
    -- A client that let them pass would take this one as the response.
    respond(p, f.stream, { { ":status", "200" } }, true)
    local stream, code = reset_of(p)
    assert(stream == f.stream and code == H2.PROTOCOL_ERROR)
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local response, why = client:request({ method = "GET", path = "/", authority = "a" })
    assert(response == nil and why.code == H2.PROTOCOL_ERROR and why.message:find("informational", 1, true) ~= nil,
      tostring(why))
  end, { max_header_list_bytes = 1000 })
end

--- A body on a response to HEAD, or of status 204 or 304, resets the
--- stream with PROTOCOL_ERROR; the content-length of a HEAD's response
--- with no body is no fault.
local function test_a_body_on_a_bodiless_response_resets_the_stream()
  local cases: {{string}} = { { "HEAD", "200" }, { "GET", "204" }, { "GET", "304" } }
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    local _, empty = read_request(p)
    respond(p, empty.stream, { { ":status", "200" }, { "content-length", "5" } }, false)
    send(p, H2.DATA, H2.END_STREAM, empty.stream, "")
    for _ = 1, #cases do
      local _, f = read_request(p)
      respond(p, f.stream, { { ":status", cases[(f.stream - 1) // 2]![2]! } }, false)
      send(p, H2.DATA, H2.END_STREAM, f.stream, "abc")
      local stream, code = reset_of(p)
      assert(stream == f.stream and code == H2.PROTOCOL_ERROR)
    end
    next_of(p, H2.GOAWAY)
  end, function(client: H2.Client)
    local head <close> = assert(client:request({ method = "HEAD", path = "/", authority = "a" }))
    assert(head.status == 200 and head:read() == false)
    for _, case in ipairs(cases) do
      local response <close> = assert(client:request({ method = case[1]!, path = "/", authority = "a" }))
      local got, why = Stream.read_all(response)
      assert(got == nil and why.code == H2.PROTOCOL_ERROR and why.message:find("has none", 1, true) ~= nil, tostring(why))
    end
  end)
end

--- The client takes frames up to the 256 KiB it advertises, and holds
--- one HEADERS frame, with no CONTINUATION, to a small header list's
--- bound as it holds a block of many.
local function test_frames_up_to_256_kib_are_read_and_a_large_header_frame_is_refused()
  local big = ("0123456789abcdef"):rep((200 * 1024) // 16)
  exchange(function(conn: Net.Conn)
    local p = handshake(conn)
    assert(p.settings[0x5] == 256 * 1024, tostring(p.settings[0x5]))
    local _, f = read_request(p)
    respond(p, f.stream, { { ":status", "200" } }, false)
    send(p, H2.DATA, H2.END_STREAM, f.stream, big)
    local _, g = read_request(p)
    -- Past 2 * 1024 + 16384, the bound of a 1 KiB header list.
    send(p, H2.HEADERS, H2.END_HEADERS, g.stream, ("\0"):rep(20000))
    assert(goaway_code(p) == H2.ENHANCE_YOUR_CALM)
  end, function(client: H2.Client)
    local response <close> = assert(client:request({ method = "GET", path = "/big", authority = "a" }))
    assert(body_of(response) == big)
    local second, why = client:request({ method = "GET", path = "/head", authority = "a" })
    assert(second == nil and why.message:find("past", 1, true) ~= nil, tostring(why))
  end, { max_header_list_bytes = 1024 })
end

--- [`h2_rules.error_name`] names each code of RFC 9113 section 7 as the
--- constant of [`H2`] that holds it.
local function test_each_error_code_is_named_as_its_constant()
  local codes: {string: integer} = {
    NO_ERROR = H2.NO_ERROR, PROTOCOL_ERROR = H2.PROTOCOL_ERROR, INTERNAL_ERROR = H2.INTERNAL_ERROR,
    FLOW_CONTROL_ERROR = H2.FLOW_CONTROL_ERROR, SETTINGS_TIMEOUT = H2.SETTINGS_TIMEOUT,
    STREAM_CLOSED = H2.STREAM_CLOSED, FRAME_SIZE_ERROR = H2.FRAME_SIZE_ERROR,
    REFUSED_STREAM = H2.REFUSED_STREAM, CANCEL = H2.CANCEL, COMPRESSION_ERROR = H2.COMPRESSION_ERROR,
    CONNECT_ERROR = H2.CONNECT_ERROR, ENHANCE_YOUR_CALM = H2.ENHANCE_YOUR_CALM,
    INADEQUATE_SECURITY = H2.INADEQUATE_SECURITY, HTTP_1_1_REQUIRED = H2.HTTP_1_1_REQUIRED,
  }
  for code = 0, 0xd do
    local name = h2_rules.error_name(code)
    assert(codes[name] == code, ("0x%x is named %s"):format(code, name))
  end
  assert(h2_rules.error_name(0xe) == "error 0xe")
end
