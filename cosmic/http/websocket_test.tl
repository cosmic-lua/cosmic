--- [`WebSocket`] over [`Server.serve`] on the worker's loopback: the
--- client's and the server's ends against each other, and the server's
--- end against frames written by hand, as a peer that breaks RFC 6455
--- would send them.

local Bench = require("cosmic.bench")
local HeldClock = require("cosmic.clock.testing")
local Clock = require("cosmic.clock")
local Env = require("cosmic.env")
local type Failure = require("cosmic.failure")
local Net = require("cosmic.net")
local Mistyped = require("internal.build.mistyped_fixture")
local Poll = require("cosmic.poll")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local WebSocket = require("cosmic.http.websocket")
local text_raw = require("internal.cosmic.text")

Test.policy{ loopback = { "127.0.0.1" } }

--- The URL of `path` at `address`.
local function url(address: Net.Address, path: string): string
  return ("ws://127.0.0.1:%d%s"):format(assert(address.port), path)
end

--- A handler that accepts a socket at any path and echoes each message.
local function echo(opts?: WebSocket.AcceptOptions): function(Server.Request): Server.Reply
  return function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      while true do
        local message = ws:receive()
        if message == nil or message.kind == "close" then return end
        assert(ws:send(message.data, message.kind))
      end
    end, opts)
  end
end

local function test_echoes_text_and_binary_of_each_length_form()
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/echo")))
    assert(ws.protocol == "")
    -- One length in the first byte, one in two more, one in eight more.
    for _, data in ipairs({ "hi", string.rep("a", 300), string.rep("b", 70000) }) do
      assert(ws:send(data))
      local got = assert(ws:receive())
      assert(got.kind == "text" and got.data == data, "text of " .. tostring(#data))
    end
    local bytes = "\0\255\1\128"
    assert(ws:send(bytes, "binary"))
    local got = assert(ws:receive())
    assert(got.kind == "binary" and got.data == bytes)
    assert(ws:close())
    local after, _ = ws:send("late")
    assert(after == nil)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_agrees_on_the_first_offered_protocol_the_server_speaks()
  local troubles = assert(Server.serving({ handle = echo({ protocols = { "v2", "v1" } }) }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/"), { protocols = { "v1", "v2" } }))
    assert(ws.protocol == "v2", ws.protocol)
    assert(ws:close())
    local none = assert(WebSocket.connect(url(address, "/"), { protocols = { "v9" } }))
    assert(none.protocol == "")
    assert(none:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_close_from_the_client_reaches_the_server_with_its_code()
  local seen: mut {integer} = {}
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local message = assert(ws:receive())
      assert(message.kind == "close")
      seen[#seen + 1] = message.code or -1
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    assert(ws:close(4000, "done"))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(seen[1] == 4000, tostring(seen[1]))
end

local function test_a_server_that_returns_closes_and_the_client_reads_its_last_message()
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      assert(ws:send("bye"))
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    local last = assert(ws:receive())
    assert(last.kind == "text" and last.data == "bye")
    local closing = assert(ws:receive())
    assert(closing.kind == "close" and closing.code == 1000, tostring(closing.code))
    local after, _ = ws:receive()
    assert(after == nil)
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_a_ping_is_answered_and_its_pong_dropped()
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    assert(ws:ping("are you there"))
    assert(ws:send("after the ping"))
    local got = assert(ws:receive())
    assert(got.kind == "text" and got.data == "after the ping")
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_a_raise_in_serve_closes_with_1011()
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(_: WebSocket.Socket)
      error("the handler broke")
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    local closing = assert(ws:receive())
    assert(closing.kind == "close" and closing.code == 1011, tostring(closing.code))
  end))
  assert(#troubles == 1 and troubles[1]:find("the handler broke", 1, true) ~= nil, table.concat(troubles, "\n"))
end

local function test_the_server_stopping_sends_going_away()
  local code: integer? = nil
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    handle = echo(),
    grace_ns = Clock.seconds(10),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local ws = assert(WebSocket.connect(url(assert(addresses[1]), "/")))
        assert(ws:send("one"))
        assert(assert(ws:receive()).data == "one")
        server:stop()
        local closing = assert(ws:receive())
        assert(closing.kind == "close")
        code = closing.code
      end)
    end,
  })
  assert(code == 1001, tostring(code))
end

--- A request's bytes for a handshake to `path`, with `extra` header lines.
local function handshake(path: string, extra?: string): string
  return "GET " .. path .. " HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ..
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n" .. (extra or "") .. "\r\n"
end

--- More than the buffers between a socket and a peer that does not read hold.
local LARGE <const> = 12 * 1024 * 1024

--- A peer that writes bytes as given, and what it has read.
local class Raw
  conn: Net.Conn
  mut buf: string

  function __close(self)
    local _, _ = self.conn:close()
  end

  --- Reads until `buf` holds `n` bytes, or the connection ends: false then.
  function fill(self, n: integer): boolean
    while #self.buf < n do
      local piece, why = self.conn:read()
      if piece == nil then error("reading: " .. tostring(why)) end
      if piece == false then return false end
      self.buf = self.buf .. piece
    end
    return true
  end

  --- The response head, its status.
  function head(self): integer
    while self.buf:find("\r\n\r\n", 1, true) == nil do
      assert(self:fill(#self.buf + 1), "the connection ended within the head")
    end
    local at = assert(self.buf:find("\r\n\r\n", 1, true))
    local status = assert(math.tointeger(tonumber(self.buf:match("^HTTP/1%.1 (%d+)"))))
    self.buf = self.buf:sub(at + 4)
    return status
  end

  --- The next frame from the server, which never masks: its opcode and payload.
  function frame(self): (integer, string)
    assert(self:fill(2), "the connection ended before a frame")
    local b1, b2 = string.unpack("BB", self.buf)
    local size = b2 & 0x7F
    local at = 3
    if size == 126 then
      assert(self:fill(4))
      size = string.unpack(">I2", self.buf, 3)
      at = 5
    end
    assert(self:fill(at - 1 + size))
    local payload = self.buf:sub(at, at - 1 + size)
    self.buf = self.buf:sub(at + size)
    return b1 & 0x0F, payload
  end
end

local function raw_peer(address: Net.Address, request: string): Raw
  local conn = assert(Net.connect(address, { timeout_ns = Clock.seconds(5) }))
  assert(conn:write(request))
  local made: Raw = { conn = conn, buf = "" }
  return made
end

--- A frame as a client writes it: masked with a fixed key unless `bare`.
local function frame(opcode: integer, payload: string, fin?: boolean, bare?: boolean): string
  local b1 = (if fin == false then 0 else 0x80 end) | opcode
  local key = "\1\2\3\4"
  local masked: mut {string} = {}
  for i = 1, #payload do
    masked[i] = string.char(payload:byte(i)! ~ key:byte((i - 1) % 4 + 1)!)
  end
  local size = #payload
  local head = if size < 126 then string.pack("BB", b1, size | (if bare == true then 0 else 0x80 end))
    else string.pack(">BBI2", b1, 126 | (if bare == true then 0 else 0x80 end), size) end
  if bare == true then return head .. payload end
  return head .. key .. table.concat(masked)
end

--- The close code the server answers `frames` with, after the handshake with the header lines `extra`.
local function closed_with(frames: string, opts?: WebSocket.AcceptOptions, extra?: string): integer
  local code = -1
  local troubles = assert(Server.serving({ handle = echo(opts) }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/", extra) .. frames)
    assert(p:head() == 101)
    local opcode, payload = p:frame()
    assert(opcode == 0x8, "the server sent opcode " .. tostring(opcode) .. ", not a close")
    code = string.unpack(">I2", payload)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  return code
end

local function test_frames_rfc_6455_refuses_close_the_connection_with_their_code()
  assert(closed_with(frame(0x1, "hi", true, true)) == 1002, "an unmasked client frame")
  assert(closed_with(string.char(0xC1, 0x80) .. "\1\2\3\4") == 1002, "a reserved bit")
  assert(closed_with(frame(0x3, "")) == 1002, "an unknown opcode")
  assert(closed_with("\x81\xFE\0\125") == 1002, "a length of two bytes that fits in one")
  assert(closed_with("\x81\xFF\0\0\0\0\0\0\255\255") == 1002, "a length of eight bytes that fits in two")
  assert(closed_with(frame(0x0, "x")) == 1002, "a continuation with no message")
  assert(closed_with(frame(0x9, "x", false)) == 1002, "a fragmented ping")
  assert(closed_with(frame(0x1, "\255")) == 1007, "text that is not UTF-8")
  assert(closed_with(frame(0x1, "a", false) .. frame(0x1, "b")) == 1002, "a message inside another")
  assert(closed_with(frame(0x8, "\3\237")) == 1002, "a close code no peer sends (1005)")
  assert(closed_with(frame(0x2, string.rep("x", 11)), { max_message_bytes = 10 }) == 1009, "past the limit")
  assert(closed_with(frame(0x2, "x", false) .. frame(0x0, string.rep("x", 10)), { max_message_bytes = 10 }) == 1009,
    "fragments past the limit")
end

local function test_fragments_are_joined_and_a_ping_between_them_answered()
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/") ..
        frame(0x1, "hel", false) .. frame(0x9, "beat") .. frame(0x0, "lo ", false) .. frame(0x0, "there"))
    assert(p:head() == 101)
    local opcode, payload = p:frame()
    assert(opcode == 0xA and payload == "beat", "the pong comes first")
    opcode, payload = p:frame()
    assert(opcode == 0x1 and payload == "hello there", payload)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_bytes_sent_with_the_handshake_are_the_first_frame()
  -- A client that writes its first frame before the 101 arrives: the
  -- server read it with the request, and hands it to the socket.
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/") .. frame(0x1, "early"))
    assert(p:head() == 101)
    local opcode, payload = p:frame()
    assert(opcode == 0x1 and payload == "early")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_handshakes_that_are_no_websocket_are_refused()
  local troubles = assert(Server.serving({ handle = echo({ origins = { "https://app.example" } }) }, function(address: Net.Address)
    local plain <close> = raw_peer(address, "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
    assert(plain:head() == 400)
    local version <close> = raw_peer(address, (handshake("/"):gsub("Version: 13", "Version: 8")))
    assert(version:head() == 426)
    local foreign <close> = raw_peer(address, handshake("/", "Origin: https://evil.example\r\n"))
    assert(foreign:head() == 403)
    local listed <close> = raw_peer(address, handshake("/", "Origin: https://app.example\r\n"))
    assert(listed:head() == 101)
    local own <close> = raw_peer(address, handshake("/", "Origin: http://127.0.0.1\r\n"))
    assert(own:head() == 101)
    local other_port <close> = raw_peer(address, handshake("/", "Origin: http://127.0.0.1:9\r\n"))
    assert(other_port:head() == 403)
    local refused, why = WebSocket.connect(url(address, "/"), { origin = "https://evil.example" })
    assert(refused == nil and why.code == 403, tostring(why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_the_client_refuses_a_101_with_the_wrong_accept()
  local handle = function(_: Server.Request): Server.Reply
    return { status = 101, headers = { Upgrade = "websocket", ["Sec-WebSocket-Accept"] = "wrong" },
      upgrade = function(_: Server.Upgraded) end }
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws, why = WebSocket.connect(url(address, "/"))
    assert(ws == nil and tostring(why):find("Sec-WebSocket-Accept", 1, true) ~= nil, tostring(why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_the_server_checks_an_upgrade_reply()
  local hand = function(_: Server.Upgraded) end
  assert(Server.check({ status = 101, headers = { Upgrade = "x" }, upgrade = hand }))
  local _, no_header = Server.check({ status = 101, upgrade = hand })
  assert(tostring(no_header):find("Upgrade header", 1, true) ~= nil, tostring(no_header))
  local _, no_upgrade = Server.check({ status = 101, headers = { Upgrade = "x" } })
  assert(no_upgrade ~= nil)
  local _, not_101 = Server.check({ status = 200, headers = { Upgrade = "x" }, upgrade = hand })
  assert(tostring(not_101):find("101", 1, true) ~= nil)
  local _, bodied = Server.check({ status = 101, headers = { Upgrade = "x" }, body = "x", upgrade = hand })
  assert(bodied ~= nil)
end

local function test_a_request_with_a_body_is_not_upgraded()
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local p <close> = raw_peer(address, (handshake("/", "Content-Length: 2\r\n") .. "hi"))
    assert(p:head() == 500)
  end))
  assert(#troubles == 1 and troubles[1]:find("a request with a body cannot be upgraded", 1, true) ~= nil,
    table.concat(troubles, "\n"))
end

local function test_send_refuses_text_that_is_not_utf8()
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    local ok, why = pcall(function() local _, _ = ws:send("\255") end)
    assert(not ok and tostring(why):find("UTF-8", 1, true) ~= nil)
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_connect_escapes_the_path_and_query()
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      assert(ws:send(req.target))
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/caf\xc3\xa9/%41?q=\xff{100%}")))
    assert(assert(ws:receive()).data == "/caf%C3%A9/%41?q=%FF%7B100%25%7D")
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_options_no_handshake_sends_raise_before_the_dial()
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local where = url(listener.address, "/")
    local wrong: {WebSocket.DialOptions} = { { protocols = { "a b" } }, { origin = "a\nb" }, { headers = { Host = "x" } } }
    for _, opts in ipairs(wrong) do
      local ran, raised = pcall(function() local _, _ = WebSocket.connect(where, opts) end)
      assert(not ran and tostring(raised):find("websocket_test:%d+: websocket: ") ~= nil, tostring(raised))
    end
    listener:set_timeout(0)
    local conn, why = listener:accept()
    assert(conn == nil and why.kind == "timeout")
  end)
end

local function test_connect_refuses_other_schemes()
  local ws, why = WebSocket.connect("http://127.0.0.1/")
  assert(ws == nil and tostring(why):find("ws://", 1, true) ~= nil)
end

local function test_a_flood_of_empty_fragments_is_refused()
  local flood: mut {string} = { frame(0x1, "", false) }
  for _ = 2, 5000 do
    flood[#flood + 1] = frame(0x0, "", false)
  end
  assert(closed_with(table.concat(flood)) == 1009)
end

local function test_a_peer_that_never_answers_going_away_holds_the_stop_no_longer()
  local _time <close> = HeldClock.hold()
  local waited = 0
  local status = 0
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    handle = echo({ timeout_ns = Clock.ms(300) }),
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local p <close> = raw_peer(assert(addresses[1]), handshake("/"))
        status = p:head()
        server:stop()
        local opcode, payload = p:frame()
        assert(opcode == 0x8 and string.unpack(">I2", payload) == 1001)
        -- Never answers; the server closes it once timeout_ns passes.
        local told = Clock.monotonic_ns()
        assert(not p:fill(#p.buf + 1))
        waited = Clock.monotonic_ns() - told
      end)
    end,
  })
  assert(status == 101)
  assert(waited > 0 and waited < Clock.seconds(1), tostring(waited))
end

local function test_any_origin_is_taken_where_listed_as_a_star()
  local troubles = assert(Server.serving({ handle = echo({ origins = { "*" } }) }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/", "Origin: https://elsewhere.example\r\n"))
    assert(p:head() == 101)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_mask_xors_each_byte_with_the_key_at_its_place()
  local key = "\1\2\4\8"
  for size = 0, 9 do
    local data = string.rep("\170", size)
    local want: mut {string} = {}
    for i = 1, size do
      want[i] = string.char(0xAA ~ key:byte((i - 1) % 4 + 1)!)
    end
    assert(text_raw.mask(data, key) == table.concat(want), tostring(size))
  end
  Test.raises(function() local _ = text_raw.mask("x", "abc") end, "4")
end

local function test_options_of_the_wrong_shape_raise()
  local req: Server.Request = {
    method = "GET", target = "/", path = "/", query = "", version = "HTTP/1.1", headers = {},
    body = Stream.from_string(""), gone = function(): boolean return false end,
    wait_gone = function(_?: integer): boolean return false end,
  }
  Test.raises(function()
    local _ = WebSocket.accept(req, function(_: WebSocket.Socket) end, { max_message_bytes = 0 })
  end, "max_message_bytes")
  Test.raises(function()
    local _ = WebSocket.accept(req, function(_: WebSocket.Socket) end, { headers = { ["Sec-WebSocket-Accept"] = "x" } })
  end, "itself")
end

--- With `public_only` nothing reaches this machine, by address or by
--- name, and a port that cannot be is a failure and no raise.
local function test_connect_with_public_only_reaches_no_internal_address()
  local reached = 0
  local troubles = assert(Server.serving({ handle = function(req: Server.Request): Server.Reply
    reached = reached + 1
    return WebSocket.accept(req, function(ws: WebSocket.Socket) local _, _ = ws:close() end)
  end }, function(address: Net.Address)
    local port = tostring(address.port)
    for _, host in ipairs({ "127.0.0.1", "localhost", "app.localhost" }) do
      local ws, why = WebSocket.connect("ws://" .. host .. ":" .. port .. "/", { public_only = true })
      assert(ws == nil and why.message:find("refused by public_only", 1, true) ~= nil, tostring(why))
      local open = assert(WebSocket.connect("ws://" .. host .. ":" .. port .. "/"))
      local _, _ = open:close()
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(reached == 3, tostring(reached))
  local none, why = WebSocket.connect("ws://127.0.0.1:0/")
  assert(none == nil and why.message:find("port 0", 1, true) ~= nil, tostring(why))
end

local function test_a_public_only_of_another_type_raises()
  local err = Mistyped.raised(assert(load(Mistyped.call_with('"true"'), "=mistyped")), function(public: boolean)
    local _, _ = WebSocket.connect("ws://127.0.0.1/", { public_only = public })
  end)
  assert(err:find("websocket_test:", 1, true) ~= nil and err:find("websocket: opts.public_only must be a boolean", 1, true) ~= nil, err)
end

--- [`WebSocket.connect`] goes through no proxy, so where one is set it
--- goes to this machine alone, and says why.
local function test_connect_refuses_to_go_around_a_proxy()
  for scheme, variable in pairs({ ws = "http_proxy", wss = "https_proxy" }) do
    assert(Env.with(variable, "http://127.0.0.1:1", function()
      local ws, why = WebSocket.connect(scheme .. "://example.invalid/", { timeout_ns = Clock.seconds(5) })
      assert(ws == nil and tostring(why):find(variable .. " is set", 1, true) ~= nil, tostring(why))
      local _, reached = WebSocket.connect(scheme .. "://127.0.0.1:1/", { timeout_ns = Clock.seconds(5) })
      assert(tostring(reached):find("proxy", 1, true) == nil, tostring(reached))
    end))
  end
end

--- A peer that sends nothing is asked whether it is there, and closed
--- once it does not answer: it would hold its connection for ever.
local function test_a_silent_peer_is_pinged_and_then_closed()
  local _time <close> = HeldClock.hold()
  local why: Failure? = nil
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local message, failure = ws:receive()
      assert(message == nil)
      why = failure
    end, { timeout_ns = Clock.ms(200) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    local opcode, payload = p:frame()
    assert(opcode == 0x9 and payload == "", "a ping: " .. tostring(opcode))
    assert(not p:fill(#p.buf + 1), "the server closes the connection")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(assert(why).kind == "timeout", tostring(why))
end

--- A quiet peer that answers pings is kept past any number of them.
local function test_a_quiet_peer_that_answers_pings_is_kept()
  local _time <close> = HeldClock.hold()
  local troubles = assert(Server.serving({ handle = echo({ timeout_ns = Clock.ms(200) }) }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    for _ = 1, 3 do
      local opcode, _ = p:frame()
      assert(opcode == 0x9, tostring(opcode))
      assert(p.conn:write(frame(0xA, "")))
    end
    assert(p.conn:write(frame(0x1, "still here")))
    local opcode, payload = p:frame()
    assert(opcode == 0x1 and payload == "still here")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A message that comes slower than `timeout_ns` a piece is no silence.
local function test_a_message_in_slow_pieces_is_received()
  local _time <close> = HeldClock.hold()
  local troubles = assert(Server.serving({ handle = echo({ timeout_ns = Clock.ms(400) }) }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    local whole = frame(0x1, ("x"):rep(40))
    for at = 1, #whole, 16 do
      assert(Clock.sleep(Clock.ms(600)))
      assert(p.conn:write(whole:sub(at, at + 15)))
    end
    local opcode, payload = p:frame()
    while opcode == 0x9 do opcode, payload = p:frame() end
    assert(opcode == 0x1 and payload == ("x"):rep(40), tostring(opcode))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A close sent while the ping of a quiet receive waits behind a long
--- send leaves that ping unsent, and the receive to read the client's own.
local function test_a_close_as_a_ping_waits_its_turn_still_hears_the_client()
  local _time <close> = HeldClock.hold()
  local kind: string? = nil
  local large = ("x"):rep(LARGE)
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local receiving = Poll.spawn(function()
        local message, why = ws:receive()
        kind = if message ~= nil then message.kind else tostring(why) end
      end)
      assert(Clock.sleep(Clock.ms(700)))
      assert(ws:send(large, "binary"))
      assert(ws:close())
      assert(receiving:join())
    end, { timeout_ns = Clock.seconds(1) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    -- Past the receive's second, within the send's.
    assert(Clock.sleep(Clock.ms(1200)))
    local tail = ""
    while tail ~= "\x88\2\3\232" do
      local data, why = p.conn:read()
      assert(data is string, tostring(why))
      tail = (tail .. data):sub(-4)
    end
    assert(p.conn:write(frame(0x8, "\3\232")))
    while p:fill(#p.buf + 1) do end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(kind == "close", tostring(kind))
end

--- Reads the binary message of [`LARGE`] bytes that comes next, and drops it.
local function drop_large(p: Raw)
  assert(p:fill(10))
  local left = 10 + LARGE - #p.buf
  while left > 0 do
    local piece, why = p.conn:read()
    assert(piece is string, "the connection ended within the message: " .. tostring(why))
    p.buf = piece
    left = left - #piece
  end
  p.buf = if left < 0 then p.buf:sub(left) else "" end
end

--- A server that stops as sends to a slow peer wait their turn says so after the one under way, however late that
--- one ends, and still hears the peer's answer. A pong that waits then, or a ping to a peer gone quiet, ends nothing.
local function a_stop_during_a_slow_write(quiet: boolean)
  local _time <close> = HeldClock.hold()
  local large = ("x"):rep(LARGE)
  local waited: Failure? = nil
  local code = 0
  local troubles: mut {string} = {}
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local first = Poll.spawn(function()
        if quiet then assert(Clock.sleep(Clock.ms(700))) end
        assert(ws:send(large, "binary"))
      end)
      local second = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(if quiet then 710 else 10 end)))
        local _, why = ws:send(large, "binary")
        waited = why
      end)
      local message = assert(ws:receive())
      assert(message.kind == "close")
      assert(first:join())
      assert(second:join())
    end, { timeout_ns = Clock.seconds(1) })
  end
  assert(Server.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    handle = handle,
    grace_ns = Clock.seconds(10),
    on_error = function(why: string) troubles[#troubles + 1] = why end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      Poll.spawn(function()
        local p <close> = raw_peer(assert(addresses[1]), handshake("/"))
        assert(p:head() == 101)
        -- Past the socket's second of quiet, where the peer sends nothing.
        assert(Clock.sleep(Clock.ms(if quiet then 1100 else 50 end)))
        if not quiet then
          assert(p.conn:write(frame(0x9, "")))
          assert(Clock.sleep(Clock.ms(50)))
        end
        server:stop()
        assert(Clock.sleep(Clock.ms(500)))
        drop_large(p)
        -- Past the socket's second since the stop.
        assert(Clock.sleep(Clock.ms(600)))
        local opcode, payload = p:frame()
        assert(opcode == 0x8, tostring(opcode))
        code = string.unpack(">I2", payload)
        assert(p.conn:write(frame(0x8, payload)))
        assert(not p:fill(#p.buf + 1))
      end)
    end,
  })
  assert(code == 1001 and #troubles == 0, tostring(code) .. " " .. table.concat(troubles, "\n"))
  assert(assert(waited).code == 1000, tostring(waited))
end

local function test_a_stop_during_a_slow_write_still_says_going_away()
  a_stop_during_a_slow_write(false)
  a_stop_during_a_slow_write(true)
end

--- As `serve` returns while another task's close waits for a slow write, what the peer sends is still read: one that
--- reads only once it has written reads that close, though it was quiet for the socket's `timeout_ns` before.
local function a_second_close_reads_on(quiet: boolean)
  local _time <close> = HeldClock.hold()
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      if quiet then assert(Clock.sleep(Clock.ms(700))) end
      Poll.spawn(function() assert(ws:send(("x"):rep(LARGE), "binary")) end)
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(10)))
        assert(ws:close(3001))
      end)
      assert(Clock.sleep(Clock.ms(20)))
    end, { timeout_ns = Clock.seconds(1) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    assert(Clock.sleep(Clock.ms(if quiet then 1100 else 50 end)))
    assert(p.conn:write(frame(0x2, ("y"):rep(60000)):rep(250)))
    drop_large(p)
    local opcode, payload = p:frame()
    assert(opcode == 0x8 and string.unpack(">I2", payload) == 3001, tostring(opcode))
    assert(p.conn:write(frame(0x8, payload)))
    assert(not p:fill(#p.buf + 1))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_a_second_close_reads_while_the_first_waits_its_turn()
  a_second_close_reads_on(false)
  a_second_close_reads_on(true)
end

--- A task killed as its close waits its turn cuts nothing off, and leaves the socket to another close, one that waits
--- for it already or one that comes later.
local function test_a_close_killed_as_it_waits_leaves_another_to_go()
  for _, waiting in ipairs({ true, false }) do
    local _time <close> = HeldClock.hold()
    local handle = function(req: Server.Request): Server.Reply
      return WebSocket.accept(req, function(ws: WebSocket.Socket)
        for _ = 1, 2 do
          Poll.spawn(function() assert(ws:send(("x"):rep(LARGE), "binary")) end)
        end
        assert(Clock.sleep(Clock.ms(10)))
        local killed = Poll.spawn(function() local _, _ = ws:close(3001) end)
        assert(Clock.sleep(Clock.ms(10)))
        if waiting then
          Poll.spawn(function()
            assert(Clock.sleep(Clock.ms(10)))
            killed:kill()
          end)
        else
          killed:kill()
        end
        assert(ws:close(3002))
      end, { timeout_ns = Clock.seconds(1) })
    end
    local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
      local p <close> = raw_peer(address, handshake("/"))
      assert(p:head() == 101)
      -- The second message ends past a second from the kill.
      assert(Clock.sleep(Clock.ms(700)))
      drop_large(p)
      assert(Clock.sleep(Clock.ms(700)))
      drop_large(p)
      local opcode, payload = p:frame()
      assert(opcode == 0x8 and string.unpack(">I2", payload) == 3002, tostring(opcode))
      assert(p.conn:write(frame(0x8, payload)))
      assert(not p:fill(#p.buf + 1))
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
  end
end

--- One that is killed as another close waits for it holds that one up no longer: the free turn is taken at once, and
--- not past the socket's `timeout_ns`.
local function test_a_close_goes_soon_after_the_one_before_it_is_killed()
  local _time <close> = HeldClock.hold()
  local took = 0
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      Poll.spawn(function() assert(ws:send(("x"):rep(LARGE), "binary")) end)
      assert(Clock.sleep(Clock.ms(10)))
      local killed = Poll.spawn(function() local _, _ = ws:close(3001) end)
      assert(Clock.sleep(Clock.ms(10)))
      Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(10)))
        killed:kill()
      end)
      local started = Clock.monotonic_ns()
      assert(ws:close(3002))
      took = Clock.monotonic_ns() - started
    end, { timeout_ns = Clock.seconds(30) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    assert(Clock.sleep(Clock.ms(50)))
    drop_large(p)
    local opcode, payload = p:frame()
    assert(opcode == 0x8 and string.unpack(">I2", payload) == 3002, tostring(opcode))
    assert(p.conn:write(frame(0x8, payload)))
    assert(not p:fill(#p.buf + 1))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(took < Clock.seconds(1), tostring(took))
end

--- A task killed within the frame it writes ends the connection: what another sent next would be read as the rest of
--- that frame. The task receiving and the one that waits its turn learn it at once.
local function test_a_send_killed_within_its_frame_ends_the_connection()
  local _time <close> = HeldClock.hold()
  local heard: Failure? = nil
  local waited: Failure? = nil
  local took = 0
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local killed = Poll.spawn(function() local _, _ = ws:send(("x"):rep(LARGE), "binary") end)
      local receiving = Poll.spawn(function()
        local _, why = ws:receive()
        heard = why
      end)
      local second = Poll.spawn(function()
        assert(Clock.sleep(Clock.ms(5)))
        local _, why = ws:send("next")
        waited = why
      end)
      assert(Clock.sleep(Clock.ms(20)))
      local started = Clock.monotonic_ns()
      killed:kill()
      assert(receiving:join() and second:join())
      took = Clock.monotonic_ns() - started
      local none, why = ws:send("later")
      assert(none == nil and why.code == 1006, tostring(why))
    end)
  end
  local got = 0
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    assert(Clock.sleep(Clock.ms(50)))
    local last = ""
    while true do
      local piece = p.conn:read()
      if not piece is string then break end
      got, last = got + #piece, piece
    end
    assert(last:find("[^x]", -1) == nil, "a frame followed the one cut off")
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(got < LARGE and took < Clock.seconds(1), tostring(got))
  assert(assert(heard).code == 1006 and assert(waited).code == 1006, tostring(heard) .. "; " .. tostring(waited))
end

--- A ping that comes as another task writes a long message does not stop the reading: a peer that reads only once it
--- has written gets through, and has its last ping answered.
local function test_a_ping_within_a_slow_write_leaves_the_reading_going()
  local _time <close> = HeldClock.hold()
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local sending = Poll.spawn(function() assert(ws:send(("x"):rep(LARGE), "binary")) end)
      assert(Clock.sleep(Clock.ms(10)))
      for _ = 1, 250 do
        assert(#assert(ws:receive()).data == 60000)
      end
      assert(sending:join())
      assert(assert(ws:receive()).kind == "close")
    end, { timeout_ns = Clock.seconds(2) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    assert(Clock.sleep(Clock.ms(50)))
    assert(p.conn:write(frame(0x9, "one") .. frame(0x9, "two")))
    assert(p.conn:write(frame(0x2, ("y"):rep(60000)):rep(250)))
    drop_large(p)
    local opcode, payload = p:frame()
    assert(opcode == 0xA and payload == "two", tostring(opcode) .. " " .. payload)
    assert(p.conn:write(frame(0x8, "\3\232")))
    assert(p:frame() == 0x8)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A peer that closes, or breaks the protocol, as this end's close waits for a slow write still reads that close.
local function test_a_peer_that_closes_reads_the_close_that_waits_its_turn()
  for _, sent in ipairs({ frame(0x8, "\15\160"), frame(0x1, "bare", true, true) }) do
    local _time <close> = HeldClock.hold()
    local handle = function(req: Server.Request): Server.Reply
      return WebSocket.accept(req, function(ws: WebSocket.Socket)
        local sending = Poll.spawn(function() assert(ws:send(("x"):rep(LARGE), "binary")) end)
        local receiving = Poll.spawn(function() local _, _ = ws:receive() end)
        assert(Clock.sleep(Clock.ms(10)))
        assert(ws:close(3001))
        assert(sending:join())
        assert(receiving:join())
      end, { timeout_ns = Clock.seconds(1) })
    end
    local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
      local p <close> = raw_peer(address, handshake("/"))
      assert(p:head() == 101)
      assert(Clock.sleep(Clock.ms(100)))
      assert(p.conn:write(sent))
      assert(Clock.sleep(Clock.ms(100)))
      drop_large(p)
      local opcode, payload = p:frame()
      assert(opcode == 0x8 and string.unpack(">I2", payload) == 3001, tostring(opcode))
      assert(not p:fill(#p.buf + 1))
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
  end
end

--- A receive that runs out of its own time, or is cancelled, within a message leaves the next to get it whole.
local function test_a_receive_out_of_time_keeps_the_socket_and_what_came()
  local _time <close> = HeldClock.hold()
  local got: mut {string} = {}
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local started = Clock.monotonic_ns()
      local message, why = ws:receive(Clock.ms(100))
      assert(message == nil and why.kind == "timeout" and ws.ended == nil, tostring(why))
      assert(Clock.monotonic_ns() - started == Clock.ms(100))
      local waiting = Poll.spawn(function()
        local cut, cut_why = ws:receive()
        assert(cut == nil and cut_why.kind == "cancelled" and ws.ended == nil, tostring(cut_why))
      end)
      assert(Clock.sleep(Clock.ms(100)))
      waiting:cancel()
      assert(waiting:join())
      assert(ws:send("go on"))
      got[1] = assert(ws:receive(Clock.seconds(5))).data
      -- With no time to wait, only what has come.
      local none, none_why = ws:receive(0)
      assert(none == nil and none_why.kind == "timeout" and ws.ended == nil, tostring(none_why))
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/") .. frame(0x1, "in ", false) .. frame(0x0, "two"):sub(1, 7))
    assert(p:head() == 101)
    local opcode, payload = p:frame()
    assert(opcode == 0x1 and payload == "go on")
    assert(p.conn:write(frame(0x0, "two"):sub(8)))
    opcode = p:frame()
    assert(opcode == 0x8)
    assert(p.conn:write(frame(0x8, "\3\232")))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(got[1] == "in two", tostring(got[1]))
end

--- A server that asks often, for less than `timeout_ns` at a time, still finds a silent client gone.
local function test_short_receives_still_ping_and_close_a_silent_peer()
  local _time <close> = HeldClock.hold()
  local why: Failure? = nil
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      while ws.ended == nil do
        local message, failure = ws:receive(Clock.ms(30))
        assert(message == nil and failure.kind == "timeout", tostring(failure))
      end
      why = ws.ended
    end, { timeout_ns = Clock.ms(200) })
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    local started = Clock.monotonic_ns()
    local opcode, _ = p:frame()
    assert(opcode == 0x9, tostring(opcode))
    assert(not p:fill(#p.buf + 1), "the server closes the connection")
    assert(Clock.monotonic_ns() - started <= Clock.ms(500))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(assert(why).kind == "timeout", tostring(why))
end

--- A task that receives now and then finds a close under way in another, waits for it, and is told it ended.
local function test_a_receive_during_a_close_waits_for_it()
  local _time <close> = HeldClock.hold()
  local kinds: mut {string} = {}
  local handle = function(req: Server.Request): Server.Reply
    return WebSocket.accept(req, function(ws: WebSocket.Socket)
      local closing = Poll.spawn(function()
        assert(ws:close())
      end)
      assert(Clock.sleep(Clock.ms(50)))
      local _, early = ws:receive(Clock.ms(10))
      kinds[1] = tostring(assert(early).kind)
      local message, why = ws:receive()
      assert(message == nil and ws.ended ~= nil and why.kind ~= "timeout", tostring(why))
      assert(closing:join())
    end)
  end
  local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
    local p <close> = raw_peer(address, handshake("/"))
    assert(p:head() == 101)
    local opcode = p:frame()
    assert(opcode == 0x8)
    assert(Clock.sleep(Clock.ms(500)))
    assert(p.conn:write(frame(0x8, "\3\232")))
    assert(not p:fill(#p.buf + 1))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
  assert(kinds[1] == "timeout", tostring(kinds[1]))
end

--- A cancelled close ends the socket at once and says so, whether it reads the peer's answer or another task does.
local function test_a_cancelled_close_ends_the_socket_at_once()
  local _time <close> = HeldClock.hold()
  for _, heard_by_another in ipairs({ false, true }) do
    local seen = ""
    local handle = function(req: Server.Request): Server.Reply
      return WebSocket.accept(req, function(ws: WebSocket.Socket)
        local started = Clock.monotonic_ns()
        local receiving = if heard_by_another then Poll.spawn(function()
          local message = ws:receive()
          assert(message == nil)
        end) else nil end
        assert(Clock.sleep(Clock.ms(5)))
        local closing = Poll.spawn(function()
          local ok, why = ws:close()
          assert(ok == nil and why.kind == "cancelled", tostring(why))
          seen = "cancelled"
        end)
        assert(Clock.sleep(Clock.ms(10)))
        closing:cancel()
        assert(closing:join())
        if receiving ~= nil then assert(receiving:join()) end
        assert(ws.ended ~= nil and Clock.monotonic_ns() - started < Clock.seconds(1))
      end)
    end
    local troubles = assert(Server.serving({ handle = handle }, function(address: Net.Address)
      local p <close> = raw_peer(address, handshake("/"))
      assert(p:head() == 101)
      local opcode = p:frame()
      assert(opcode == 0x8)
      assert(not p:fill(#p.buf + 1))
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
    assert(seen == "cancelled")
  end
end

--- Messages are compressed where both ends ask for it, as each asks, and go as they are where one does not.
local function test_compression_is_agreed_on_in_the_handshake()
  local text = ("a line that is much like the next\n"):rep(200)
  local both: {WebSocket.Compression} = { "alone", "shared" }
  for _, served in ipairs(both) do
    local troubles = assert(Server.serving({ handle = echo({ compress = served }) }, function(address: Net.Address)
      for _, asked in ipairs(both) do
        local ws = assert(WebSocket.connect(url(address, "/"), { compress = asked }))
        assert(ws.codec ~= nil)
        for _ = 1, 3 do
          assert(ws:send(text) and ws:send("\255\0", "binary") and ws:send(""))
          assert(assert(ws:receive()).data == text and assert(ws:receive()).data == "\255\0" and assert(ws:receive()).data == "")
        end
        assert(ws:close())
      end
      local plain = assert(WebSocket.connect(url(address, "/")))
      assert(plain.codec == nil)
      assert(plain:send(text))
      assert(assert(plain:receive()).data == text)
      assert(plain:close())
      local p <close> = raw_peer(address, handshake("/", "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits\r\n") ..
          frame(0x41, "\xf2\x48\xcd\xc9\xc9\7\0") .. frame(0x41, "\xf2\x48\xcd\xc9\xc9\7\0"))
      assert(p:head() == 101)
      local _, first = p:frame()
      local _, second = p:frame()
      -- "Hello" alone is no shorter compressed, and goes as it is; after another it is.
      if served == "alone" then
        assert(first == "Hello" and second == "Hello")
      else
        assert(#second <= 5 and #second < #first and second ~= "Hello", second)
      end
    end))
    assert(#troubles == 0, table.concat(troubles, "\n"))
  end
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/"), { compress = "shared" }))
    assert(ws.codec == nil)
    assert(ws:send(text))
    assert(assert(ws:receive()).data == text)
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- A small message that inflates past the limit is refused, and a frame marked compressed where it may not be.
local function test_a_compressed_message_is_held_to_the_limit_and_the_agreement()
  local packed = "\xf2\x48\xcd\xc9\xc9\7\0"
  local offer = "Sec-WebSocket-Extensions: permessage-deflate\r\n"
  local agreed: WebSocket.AcceptOptions = { compress = "shared", max_message_bytes = 8 }
  assert(closed_with(frame(0x42, "\x4a\x4c\x84\2\0"), agreed, offer) == 1009, "nine bytes")
  assert(closed_with(frame(0x40, packed), agreed, offer) == 1002, "a continuation")
  assert(closed_with(frame(0x49, ""), agreed, offer) == 1002, "a ping")
  assert(closed_with(frame(0x61, packed), agreed, offer) == 1002, "another reserved bit")
  assert(closed_with(frame(0x41, "\7"), agreed, offer) == 1007, "no deflate data")
  assert(closed_with(frame(0x41, packed), agreed) == 1002, "a client that offered none")
  assert(closed_with(frame(0x41, packed), nil, offer) == 1002, "a server that took none")
end

--- Sockets leave the rest of the server's connections to requests.
local function test_sockets_past_the_most_upgrades_get_503()
  local troubles = assert(Server.serving({ handle = echo(), limits = { connections = 4 } }, function(address: Net.Address)
    local one <close> = raw_peer(address, handshake("/"))
    local two <close> = raw_peer(address, handshake("/"))
    assert(one:head() == 101 and two:head() == 101)
    local three <close> = raw_peer(address, handshake("/"))
    assert(three:head() == 503)
    -- One that ends makes room.
    assert(one.conn:write(frame(0x8, "\3\232")))
    while one:fill(#one.buf + 1) do end
    local four <close> = raw_peer(address, handshake("/"))
    assert(four:head() == 101)
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- Messages of `size` bytes sent and echoed one after another, both ends in this process.
local function echoes(b: Bench.B, size: integer)
  local data = ("x"):rep(size)
  local troubles = assert(Server.serving({ handle = echo() }, function(address: Net.Address)
    local ws = assert(WebSocket.connect(url(address, "/")))
    b.reset()
    for _ = 1, b.n do
      assert(ws:send(data, "binary"))
      assert(#assert(ws:receive()).data == size)
    end
    assert(ws:close())
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function bench_echo_100_bytes(b: Bench.B) echoes(b, 100) end
local function bench_echo_8_kib(b: Bench.B) echoes(b, 8 * 1024) end
local function bench_echo_64_kib(b: Bench.B) echoes(b, 64 * 1024) end
