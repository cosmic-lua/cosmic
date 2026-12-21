--- [`cosmic.tailnet.derp`] against Tailscale's Go DERP client
--- (derp/derp_client.go): the bytes of its login, its frames and its
--- ServerInfo, which a Go program outside the tree wrote with
--- golang.org/x/crypto/nacl/box and the derp package; every frame a
--- server sends, decoded; and two clients relaying through a server
--- written here, over loopback, in the clear.

local Cipher = require("cosmic.cipher")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Derp = require("cosmic.tailnet.derp")
local Failure = require("cosmic.failure")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Key = require("cosmic.key")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

Test.policy{ cpu_features = true, loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local function unhex(hex: string): string
  return (assert(Codec.unhex(hex)))
end

--- `n` bytes counting up from `start`: the keys and nonce the Go
--- generator used.
local function seq(n: integer, start: integer): string
  local bytes: mut {string} = {}
  for i = 0, n - 1 do
    bytes[#bytes + 1] = string.char((start + i) % 256)
  end
  return table.concat(bytes)
end

local CLIENT <const> = assert(Key.secret("x25519", seq(32, 0x10)))
local SERVER <const> = assert(Key.secret("x25519", seq(32, 0x40)))
local NONCE <const> = seq(24, 0xa0)
local CLIENT_PUBLIC <const> = unhex("d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66")
local SERVER_PUBLIC <const> = unhex("79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a")

-- derp.WriteFrame(FrameClientInfo, the client's key and box.Seal(NONCE,
-- json.Marshal(ClientInfo{Version: 2, CanAckPings: true}), ...)), then
-- the same with AppName "cosmic".
local GO_CLIENT_INFO <const> = unhex("0200000068d89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66" ..
    "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b73eb018bfc9ed10b0a3ea48ed5ef38bcc9d2320b66066db6872a60289dbb1bd8a" ..
    "b514539bdc4992a44ca3cda969ba76a4")
local GO_CLIENT_INFO_APP <const> = unhex("020000007bd89e3bad79437dbed9f843418304f460ff05c7fe81fe4a9577a804cb9367ff66" ..
    "a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7bca72f3e7a5eb5f503d9bf72ec7ebbc19d2320b66066db6872a60289dbb1bd8a" ..
    "b514539bdc4992a44ca3cda969ba76f556af575240668a4393fb9891284d48f846a4d9")
-- ServerInfo{Version: 2} and {Version: 2, TokenBucketBytesPerSecond:
-- 1000, TokenBucketBytesBurst: 2000}, sealed by the server to the client.
local GO_SERVER_INFO <const> = unhex("0300000035a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b73d788f24ce2bab26b6" ..
    "2206e2089dba2d9d2320b66066db6872a602898a")
local GO_SERVER_INFO_RATE <const> = unhex("0300000073a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7411672be7582607834" ..
    "5df3286d622fec9d2320b66066db6872a60289dbb1aa84b0305eb2f94397a64bc38ea97ebc43bc06bd4241616983048bf08ac2771207c54a" ..
    "edc14be56455f5d2e3a0de02806bfb0cd15aa7f8b8b94156abb4")
-- Client.Send(server's key, "hello derp"), SendPing and SendPong of
-- 01..08, NotePreferred(true) and (false), as Go's client writes them.
local GO_SEND <const> = unhex("040000002a79a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51a68656c6c6f" ..
    "2064657270")
local GO_PING <const> = unhex("12000000080102030405060708")
local GO_PONG <const> = unhex("13000000080102030405060708")
local GO_PREFERRED <const> = unhex("070000000101")
local GO_NOT_PREFERRED <const> = unhex("070000000100")

local UPGRADED <const> = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: DERP\r\nConnection: Upgrade\r\n\r\n"

local function server_key_frame(): string
  return Derp.frame(Derp.SERVER_KEY, Derp.MAGIC .. SERVER_PUBLIC)
end

--- A Writer that keeps what is written.
local class Capture is Stream.Writer
  mut parts: mut {string}

  function write(self, data: string): (true) | (nil, Failure)
    self.parts[#self.parts + 1] = data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

local function capture(): Capture
  return { parts = {} }
end

--- What `c` has kept, and forgets it.
local function taken(c: Capture): string
  local all = table.concat(c.parts)
  c.parts = {}
  return all
end

--- The keys are Go's: the public keys agree with what key.NodePrivate
--- derives, and the login frame is Go's byte for byte at the same nonce.
local function test_client_info_is_gos()
  assert(CLIENT.public.bytes == CLIENT_PUBLIC)
  assert(SERVER.public.bytes == SERVER_PUBLIC)
  local info = assert(Derp.client_info(CLIENT, SERVER_PUBLIC, nil, NONCE))
  assert(Derp.frame(Derp.CLIENT_INFO, info) == GO_CLIENT_INFO)
  local named = assert(Derp.client_info(CLIENT, SERVER_PUBLIC, "cosmic", NONCE))
  assert(Derp.frame(Derp.CLIENT_INFO, named) == GO_CLIENT_INFO_APP)
end

local function test_client_info_refuses_a_bad_app_name_and_low_order_key()
  Test.raises(function() local _, _ = Derp.client_info(CLIENT, SERVER_PUBLIC, "tab\there") end, "app_name")
  Test.raises(function()
    local _, _ = Derp.client_info(CLIENT, SERVER_PUBLIC, string.rep("a", 33))
  end, "app_name")
  local info, _ = Derp.client_info(CLIENT, string.rep("\0", 32))
  assert(info == nil)
end

--- A client over bytes in memory: the server's side is `from_server`,
--- after the upgrade and its key.
local function client_over(from_server: string, opts?: Derp.Options): Derp.Client, Capture
  local sent = capture()
  local reader = Stream.from_string(UPGRADED .. server_key_frame() .. from_server, 7)
  local client = assert(Derp.client(reader, sent, CLIENT, opts))
  return client, sent
end

--- The login and every frame the client sends are what Go's client sends.
local function test_frames_sent_are_gos()
  local client, sent = client_over("", { host = "derp.example.com" })
  local request = "GET /derp HTTP/1.1\r\nHost: derp.example.com\r\n"
  local wrote = taken(sent)
  assert(wrote:sub(1, #request) == request, wrote)
  assert(wrote:find("\r\nUpgrade: DERP\r\n", 1, true) ~= nil)
  local login = wrote:sub(wrote:find("\r\n\r\n", 1, true)! + 4)
  assert(#login == #GO_CLIENT_INFO and login:sub(1, 5 + 32) == GO_CLIENT_INFO:sub(1, 5 + 32))
  assert(client.server_key == SERVER_PUBLIC and client.public == CLIENT_PUBLIC)
  assert(client:send(SERVER_PUBLIC, "hello derp"))
  assert(taken(sent) == GO_SEND)
  assert(client:ping(seq(8, 1)))
  assert(taken(sent) == GO_PING)
  assert(client:note_preferred(true))
  assert(taken(sent) == GO_PREFERRED)
  assert(client:note_preferred(false))
  assert(taken(sent) == GO_NOT_PREFERRED)
  local too_big, why = client:send(SERVER_PUBLIC, string.rep("x", Derp.MAX_PACKET + 1))
  assert(too_big == nil and why.message:find("past the most", 1, true) ~= nil)
  Test.raises(function() local _, _ = client:send("short", "x") end, "32-byte")
  assert(client:close())
end

--- Every frame a server sends is read as Go's client reads it; a ping is
--- answered with Go's pong; a frame of a type not known is passed over.
local function test_frames_received()
  local peer = seq(32, 0x80)
  local v4 = string.rep("\0", 10) .. "\xff\xff" .. "\192\0\2\7"
  local v6 = "\x20\x01\x0d\xb8" .. string.rep("\0", 11) .. "\1"
  local stream = GO_SERVER_INFO ..
    Derp.frame(0x7f, "ignored") ..
    Derp.frame(Derp.RECV_PACKET, peer .. "packet") ..
    Derp.frame(Derp.RECV_PACKET, "short") ..
    Derp.frame(Derp.KEEP_ALIVE, "") ..
    Derp.frame(Derp.PING, seq(8, 1)) ..
    Derp.frame(Derp.PONG, seq(8, 9)) ..
    Derp.frame(Derp.PEER_GONE, peer) ..
    Derp.frame(Derp.PEER_GONE, peer .. "\1") ..
    Derp.frame(Derp.PEER_PRESENT, peer) ..
    Derp.frame(Derp.PEER_PRESENT, peer .. v4 .. "\0\80" .. "\1" .. "\6cosmic") ..
    Derp.frame(Derp.PEER_PRESENT, peer .. v6 .. "\1\187") ..
    Derp.frame(Derp.HEALTH, "duplicate") ..
    Derp.frame(Derp.RESTARTING, string.pack(">I4I4", 1500, 3000)) ..
    GO_SERVER_INFO_RATE
  local client <close>, sent = client_over(stream)
  taken(sent)
  local m = assert(client:receive())
  assert(m.kind == "server_info" and m.version == 2 and m.rate == 0 and m.burst == 0)
  m = assert(client:receive())
  assert(m.kind == "packet" and m.source == peer and m.data == "packet")
  m = assert(client:receive())
  assert(m.kind == "keep_alive")
  m = assert(client:receive())
  assert(m.kind == "ping" and m.data == seq(8, 1))
  assert(taken(sent) == GO_PONG)
  m = assert(client:receive())
  assert(m.kind == "pong" and m.data == seq(8, 9))
  m = assert(client:receive())
  assert(m.kind == "peer_gone" and m.peer == peer and m.reason == Derp.DISCONNECTED)
  m = assert(client:receive())
  assert(m.kind == "peer_gone" and m.reason == Derp.NOT_HERE)
  m = assert(client:receive())
  assert(m.kind == "peer_present" and m.peer == peer and m.address == nil)
  m = assert(client:receive())
  assert(m.address == "192.0.2.7" and m.port == 80 and m.flags == Derp.PRESENT_REGULAR and m.app_name == "cosmic")
  m = assert(client:receive())
  assert(m.address == "2001:db8::1" and m.port == 443 and m.flags == nil)
  m = assert(client:receive())
  assert(m.kind == "health" and m.problem == "duplicate")
  m = assert(client:receive())
  assert(m.kind == "restarting" and m.reconnect_in_ns == 1500000000 and m.try_for_ns == 3000000000)
  m = assert(client:receive())
  assert(m.kind == "server_info" and m.rate == 1000 and m.burst == 2000)
  local gone, why = client:receive()
  assert(gone == nil and why.message ~= "")
  local again, still = client:receive()
  assert(again == nil and still.message == why.message)
end

--- Once the server sets a rate, a send past its burst is dropped, as Go's
--- client drops it.
local function test_rate_drops_past_the_burst()
  local client <close>, sent = client_over(GO_SERVER_INFO_RATE)
  taken(sent)
  assert(client:receive()!.rate == 1000)
  assert(client:send(SERVER_PUBLIC, string.rep("x", 1900)))
  assert(#taken(sent) == 5 + 32 + 1900)
  assert(client:drops() == 0)
  assert(client:send(SERVER_PUBLIC, string.rep("x", 1000)))
  assert(taken(sent) == "")
  assert(client:drops() == 1)
end

--- `send_all` writes every packet's frame in one write, in order, and
--- drops those past the server's rate as `send` does.
local function test_send_all_is_one_write()
  local client <close>, sent = client_over(GO_SERVER_INFO_RATE)
  taken(sent)
  assert(client:receive()!.rate == 1000)
  local one, two = string.rep("a", 600), string.rep("b", 600)
  assert(client:send_all({ { SERVER_PUBLIC, one }, { SERVER_PUBLIC, two }, { SERVER_PUBLIC, string.rep("c", 900) } }))
  assert(#sent.parts == 1, tostring(#sent.parts))
  assert(taken(sent) == Derp.frame(Derp.SEND_PACKET, SERVER_PUBLIC .. one) ..
      Derp.frame(Derp.SEND_PACKET, SERVER_PUBLIC .. two))
  assert(client:drops() == 1)
end

--- An app name cut short, past 32 bytes, or of a byte no client may
--- give is left out of a peer_present, the rest of it read.
local function test_peer_present_leaves_out_a_bad_app_name()
  local peer = seq(32, 0x80)
  local v4 = string.rep("\0", 10) .. "\xff\xff" .. "\192\0\2\7"
  local before = peer .. v4 .. "\0\80" .. "\1"
  local stream = Derp.frame(Derp.PEER_PRESENT, before .. "\6cos") ..
    Derp.frame(Derp.PEER_PRESENT, before .. "\33" .. string.rep("a", 33)) ..
    Derp.frame(Derp.PEER_PRESENT, before .. "\3a\tb") ..
    Derp.frame(Derp.PEER_PRESENT, before .. "\32" .. string.rep("a", 32))
  local client <close> = client_over(stream)
  for _ = 1, 3 do
    local m = assert(client:receive())
    assert(m.kind == "peer_present" and m.address == "192.0.2.7" and m.flags == 1 and m.app_name == nil)
  end
  assert(client:receive()!.app_name == string.rep("a", 32))
end

--- What a [`Scripted`] read returns: a chunk, or a failure.
local record Step
  chunk?: string
  failure?: Failure
end

--- A Reader of `steps` in turn.
local class Scripted is Stream.Reader
  steps: {Step}
  mut at: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    local step = self.steps[self.at]
    if step == nil then return false end
    self.at = self.at + 1
    local failure = step.failure
    if failure ~= nil then return nil, failure end
    return step.chunk!
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- A receive cancelled consumes nothing; one that times out (the server
--- silent for Derp.DEAD_NS) ends the client, as Go's client keeps every
--- read's error.
local function test_a_receive_that_times_out_ends_the_client()
  local keep_alive = Derp.frame(Derp.KEEP_ALIVE, "")
  local reader: Scripted = { at = 1, skip = nil, steps = {
    { chunk = UPGRADED .. server_key_frame() .. keep_alive:sub(1, 3) }, { failure = Failure.cancelled() },
    { chunk = keep_alive:sub(4) }, { failure = Failure.timeout() }, { chunk = keep_alive },
  } }
  local client <close> = assert(Derp.client(reader, capture(), CLIENT))
  local none, why = client:receive()
  assert(none == nil and why.kind == "cancelled")
  assert(client:receive()!.kind == "keep_alive")
  none, why = client:receive()
  assert(none == nil and why!.kind == "timeout")
  local again, still = client:receive()
  assert(again == nil and still == why)
  local unsent, failed = client:send(SERVER_PUBLIC, "x")
  assert(unsent == nil and failed == why)
end

--- A Writer that keeps what is written, and fails or waits as told.
local class Gated is Stream.Writer
  mut parts: mut {string}
  --- What the next write returns, once, written in part.
  mut fail?: Failure
  --- Where a write waits, while set.
  mut gate?: Poll.Notifier

  function write(self, data: string): (true) | (nil, Failure)
    local gate = self.gate
    local head, rest = data:sub(1, 3), data:sub(4)
    if gate ~= nil then
      self.parts[#self.parts + 1] = head
      local ok, why = gate:wait()
      if not ok then return nil, why end
      self.parts[#self.parts + 1] = rest
      return true
    end
    local fail = self.fail
    if fail ~= nil then
      self.fail = nil
      self.parts[#self.parts + 1] = head
      return nil, fail
    end
    self.parts[#self.parts + 1] = data
    return true
  end

  function close(self): (true) | (nil, Failure)
    return true
  end

  function abort(self): (true) | (nil, Failure)
    return true
  end
end

--- A client over `from_server` that writes to a Gated.
local function gated_over(from_server: string): Derp.Client, Gated
  local sent: Gated = { parts = {}, fail = nil, gate = nil }
  local reader = Stream.from_string(UPGRADED .. server_key_frame() .. from_server, 7)
  local client = assert(Derp.client(reader, sent, CLIENT))
  sent.parts = {}
  return client, sent
end

--- A write that fails part way, even by a timeout, ends the client: a
--- frame after it would begin inside the one cut short.
local function test_a_write_that_fails_ends_the_client()
  local client <close>, sent = gated_over("")
  sent.fail = Failure.timeout()
  local unsent, why = client:send(SERVER_PUBLIC, "first")
  assert(unsent == nil and why.message:find("ends the connection", 1, true) ~= nil, tostring(why))
  local again, still = client:send(SERVER_PUBLIC, "second")
  assert(again == nil and still == why)
  assert(client:ping("12345678") == nil and client:receive() == nil)
  assert(table.concat(sent.parts) == GO_SEND:sub(1, 3), "nothing more is written")
end

--- A task killed while it writes a frame does not hold back the others:
--- their sends fail, as the frame may be cut short.
local function test_a_task_killed_while_writing_ends_the_client()
  Poll.run(function()
    local client <close>, sent = gated_over("")
    sent.gate = Poll.notifier()
    local writer = Poll.spawn(function() local _, _ = client:send(SERVER_PUBLIC, "first") end)
    local waiter_got: Failure? = nil
    local waiter = Poll.spawn(function()
      local ok, why = client:send(SERVER_PUBLIC, "second")
      assert(ok == nil)
      waiter_got = why
    end)
    assert(Clock.sleep(Clock.ms(20)))
    writer:kill()
    assert(waiter:join(Clock.seconds(5)))
    assert(waiter_got ~= nil and waiter_got!.message:find("killed", 1, true) ~= nil, tostring(waiter_got))
    local again, why = client:send(SERVER_PUBLIC, "third")
    assert(again == nil and why == waiter_got)
  end)
end

--- A ping whose pong cannot be written yet, the receive cancelled while
--- it waits for another task's write, is not lost: the next receive
--- writes the pong and returns the ping.
local function test_a_ping_waiting_to_be_answered_is_kept()
  Poll.run(function()
    local client <close>, sent = gated_over(Derp.frame(Derp.PING, seq(8, 1)))
    local gate = Poll.notifier()
    sent.gate = gate
    local writer = Poll.spawn(function() assert(client:send(SERVER_PUBLIC, "hello derp")) end)
    local got: Failure? = nil
    local receiver = Poll.spawn(function()
      local m, why = client:receive()
      assert(m == nil)
      got = why
    end)
    assert(Clock.sleep(Clock.ms(20)))
    receiver:cancel()
    assert(receiver:join(Clock.seconds(5)))
    assert(got ~= nil and got!.kind == "cancelled", tostring(got))
    sent.gate = nil
    gate:notify_all()
    assert(writer:join(Clock.seconds(5)))
    local m = assert(client:receive())
    assert(m.kind == "ping" and m.data == seq(8, 1))
    assert(table.concat(sent.parts) == GO_SEND .. GO_PONG)
  end)
end

local function test_a_server_info_that_does_not_open_fails()
  local bad = GO_SERVER_INFO:sub(1, -2) .. "\0"
  local client <close> = client_over(bad)
  local m, why = client:receive()
  assert(m == nil and why.message:find("does not open", 1, true) ~= nil, tostring(why))
end

local function test_a_refused_upgrade_fails()
  local reader = Stream.from_string("HTTP/1.1 426 Upgrade Required\r\nContent-Length: 0\r\n\r\n")
  local client, why = Derp.client(reader, capture(), CLIENT)
  assert(client == nil and why.message:find("426", 1, true) ~= nil, tostring(why))
  reader = Stream.from_string(UPGRADED .. Derp.frame(Derp.SERVER_KEY, "NOTMAGIC" .. SERVER_PUBLIC))
  client, why = Derp.client(reader, capture(), CLIENT)
  assert(client == nil and why!.message ~= "")
end

--- With the server's key known, the login goes with the request and the
--- request asks for a fast start; a server of another key fails it.
local function test_fast_start()
  local sent = capture()
  local client = assert(Derp.client(Stream.from_string(server_key_frame()), sent, CLIENT,
    { server_key = SERVER_PUBLIC }))
  local wrote = taken(sent)
  assert(wrote:find("\r\nDerp-Fast-Start: 1\r\n", 1, true) ~= nil)
  assert(wrote:sub(wrote:find("\r\n\r\n", 1, true)! + 4, wrote:find("\r\n\r\n", 1, true)! + 3 + 5 + 32) ==
      GO_CLIENT_INFO:sub(1, 5 + 32))
  assert(client:close())
  local other, why = Derp.client(Stream.from_string(server_key_frame()), capture(), CLIENT,
    { server_key = CLIENT_PUBLIC })
  assert(other == nil and why.message ~= "")
end

--- Whether `bytes` went to `conn`: a client of the server may leave at
--- any time.
local function sent(conn: Net.Conn, bytes: string): boolean
  local ok, _ = conn:write(bytes)
  return ok == true
end

--- A DERP server for the tests: in the clear, one region, no mesh. It
--- relays SendPacket frames, pings each client once logged in, and tells
--- the others when a client leaves.
local class FakeServer
  secret: Key.Secret
  --- Each client's connection by its key.
  clients: mut {string: Net.Conn}
  --- What each client sent besides packets, by key: "pong", "preferred".
  heard: mut {string: {string}}
  --- Whether a request asked for a fast start.
  mut fast: boolean
  --- The request line of the last request.
  mut request_line: string

  function serve(self, conn: Net.Conn)
    local buffer = ""
    while not buffer:find("\r\n\r\n", 1, true) do
      local chunk, _ = conn:read()
      if chunk == nil or chunk == false then return end
      buffer = buffer .. chunk
    end
    local head_end = buffer:find("\r\n\r\n", 1, true)!
    local head = buffer:sub(1, head_end)
    self.request_line = head:match("^[^\r]*")!
    assert(head:find("Upgrade: DERP", 1, true) ~= nil, head)
    local fast = head:find("Derp-Fast-Start: 1", 1, true) ~= nil
    if fast then self.fast = true end
    if not fast then assert(conn:write(UPGRADED)) end
    if not sent(conn, Derp.frame(Derp.SERVER_KEY, Derp.MAGIC .. self.secret.public.bytes)) then
      return
    end
    local frames = Derp.frames(conn, nil, buffer:sub(head_end + 4))
    local login, _ = frames:next()
    if not (login is Derp.Frame) then return end
    assert(login.type == Derp.CLIENT_INFO)
    local key = login.payload:sub(1, 32)
    local box = assert(Cipher.box_key(self.secret, assert(Key.public("x25519", key))))
    local json = assert(Cipher.open("xsalsa20-poly1305", box, login.payload:sub(33, 56), login.payload:sub(57)))
    local info = Json.decode_object(json)!
    assert(info["version"] == 2 and info["CanAckPings"] == true, json)
    self.clients[key] = conn
    local heard: mut {string} = {}
    self.heard[key] = heard
    local nonce = string.rep("\7", 24)
    if not sent(conn, Derp.frame(Derp.SERVER_INFO, nonce .. Cipher.seal("xsalsa20-poly1305", box, nonce, '{"version":2}'))) then
      return
    end
    if not sent(conn, Derp.frame(Derp.PING, "pingpong")) then return end
    while true do
      local frame = frames:next()
      if frame == nil or frame == false then break end
      if frame.type == Derp.SEND_PACKET then
        local dst = frame.payload:sub(1, 32)
        local to = self.clients[dst]
        if to ~= nil then
          local _, _ = to:write(Derp.frame(Derp.RECV_PACKET, key .. frame.payload:sub(33)))
        else
          if not sent(conn, Derp.frame(Derp.PEER_GONE, dst .. "\1")) then return end
        end
      elseif frame.type == Derp.PONG then
        heard[#heard + 1] = "pong " .. frame.payload
      elseif frame.type == Derp.NOTE_PREFERRED then
        local note = "preferred " .. tostring(frame.payload:byte()!)
        heard[#heard + 1] = note
      elseif frame.type == Derp.PING then
        if not sent(conn, Derp.frame(Derp.PONG, frame.payload)) then return end
      end
    end
    self.clients[key] = nil
    for _, other in pairs(self.clients) do
      local _, _ = other:write(Derp.frame(Derp.PEER_GONE, key .. "\0"))
    end
  end
end

--- Runs `body` with the port of a fake server listening on loopback.
local function with_server(body: function(port: integer, server: FakeServer))
  Poll.run(function()
    local listener <close> = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local server: FakeServer = { secret = Key.generate("x25519"), clients = {}, heard = {}, fast = false,
      request_line = "" }
    local tasks: mut {Poll.Task} = {}
    local acceptor = Poll.spawn(function()
      while true do
        local conn = listener:accept()
        if conn == nil then return end
        local task = Poll.spawn(function()
          local c <close> = conn
          server:serve(c)
        end)
        tasks[#tasks + 1] = task
      end
    end)
    body(listener.address.port!, server)
    acceptor:cancel()
    for _, task in ipairs(tasks) do
      task:cancel()
    end
  end)
end

--- The next message of `client` that is not of a kind in `skip`.
local function next_of(client: Derp.Client, skip: {string: boolean}): Derp.Received
  while true do
    local m = assert(client:receive())
    if not (skip[m.kind] == true) then return m end
  end
end

local CONTROL <const>: {string: boolean} = { server_info = true, ping = true, keep_alive = true }

--- Two clients log in to a server over loopback, relay packets both
--- ways, answer its ping, and one hears when the other leaves.
local function test_two_clients_relay_through_a_server()
  with_server(function(port: integer, server: FakeServer)
    local url = "http://127.0.0.1:" .. tostring(port)
    local alice_key, bob_key = Key.generate("x25519"), Key.generate("x25519")
    local alice = assert(Derp.connect(url, alice_key, { preferred = true }))
    local bob <close> = assert(Derp.connect(url, bob_key))
    assert(alice.server_key == server.secret.public.bytes)
    local first = assert(alice:receive())
    assert(first.kind == "server_info" and first.version == 2)
    assert((assert(alice:receive())).kind == "ping")
    -- Bob's login has reached the server once Bob has read its info.
    assert((assert(bob:receive())).kind == "server_info")
    assert(alice:send(bob_key.public.bytes, "to bob"))
    local m = next_of(bob, CONTROL)
    assert(m.kind == "packet" and m.source == alice_key.public.bytes and m.data == "to bob")
    assert(bob:send(alice_key.public.bytes, "to alice"))
    m = next_of(alice, CONTROL)
    assert(m.kind == "packet" and m.source == bob_key.public.bytes and m.data == "to alice")
    assert(alice:ping("12345678"))
    m = next_of(alice, CONTROL)
    assert(m.kind == "pong" and m.data == "12345678")
    local stranger = string.rep("\9", 32)
    assert(alice:send(stranger, "lost"))
    m = next_of(alice, CONTROL)
    assert(m.kind == "peer_gone" and m.peer == stranger and m.reason == Derp.NOT_HERE)
    local heard = server.heard[alice_key.public.bytes]
    assert(heard![1] == "preferred 1" and heard![2] == "pong pingpong", table.concat(heard, ","))
    assert(alice:close())
    m = next_of(bob, CONTROL)
    assert(m.kind == "peer_gone" and m.peer == alice_key.public.bytes and m.reason == Derp.DISCONNECTED)
    local gone, why = alice:receive()
    assert(gone == nil and why.message ~= "")
  end)
end

--- Sends from several tasks at once reach the peer whole.
local function test_concurrent_sends_are_written_whole()
  with_server(function(port: integer, _server: FakeServer)
    local url = "http://127.0.0.1:" .. tostring(port)
    local alice_key, bob_key = Key.generate("x25519"), Key.generate("x25519")
    local alice <close> = assert(Derp.connect(url, alice_key))
    local bob <close> = assert(Derp.connect(url, bob_key))
    assert((assert(bob:receive())).kind == "server_info")
    local senders: mut {Poll.Task} = {}
    for i = 1, 4 do
      senders[#senders + 1] = Poll.spawn(function()
        for j = 1, 8 do
          assert(alice:send(bob_key.public.bytes, string.rep(string.char(64 + i), 20000 + j)))
        end
      end)
    end
    local got = 0
    while got < 32 do
      local m = next_of(bob, CONTROL)
      local data = assert(m.data)
      assert(data == string.rep(data:sub(1, 1), #data))
      got = got + 1
    end
    for _, task in ipairs(senders) do
      assert(task:join())
    end
  end)
end

local function test_fast_start_over_loopback()
  with_server(function(port: integer, server: FakeServer)
    local url = "http://127.0.0.1:" .. tostring(port)
    local first = assert(Derp.connect(url, Key.generate("x25519")))
    local key = first.server_key
    assert(first:close())
    local fast <close> = assert(Derp.connect(url, Key.generate("x25519"), { server_key = key }))
    assert((assert(fast:receive())).kind == "server_info")
    assert(server.fast)
  end)
end

--- A URL's path and query are asked for as they are written.
local function test_connect_asks_for_the_urls_path_and_query()
  with_server(function(port: integer, server: FakeServer)
    local _client <close> = assert(Derp.connect("http://127.0.0.1:" .. tostring(port) .. "/derp?probe=1",
      Key.generate("x25519")))
    assert(server.request_line == "GET /derp?probe=1 HTTP/1.1", server.request_line)
  end)
end

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- The SHA-256 of the DER of the first certificate of `pem`, hex.
local function pem_sha256(pem: string): string
  local body = pem:match("%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-(.-)%-%-%-%-%-END")!
  return Hash.hex_sha256((assert(Codec.unbase64((body:gsub("%s", ""))))))
end

--- Runs `body` with the port of a fake server serving testdata/tls's
--- a.pem, for `localhost` and `*.a.test` but no IP address, over TLS.
local function with_tls_server(body: function(port: integer))
  local server: FakeServer = { secret = Key.generate("x25519"), clients = {}, heard = {}, fast = false,
    request_line = "" }
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ { cert = fixture("a.pem"), key = fixture("a.key") } })),
    on_error = function(_: string) end,
    serve = function(conn: Net.Conn)
      if not conn:handshake() then return end
      server:serve(conn)
    end,
    on_ready = function(addresses: {Net.Address}, running: Net.Server)
      local ok, trouble: boolean, any = pcall(body, assert(addresses[1]!.port))
      running:stop()
      assert(ok, tostring(trouble))
    end,
  })
end

--- A node at an IP address whose certificate names another name is
--- verified against its cert name; one of a `sha256-raw:` cert name is
--- held to that certificate alone; one with IPv4 and IPv6 both "none"
--- dials nothing.
local function test_connect_to_a_node_verifies_its_cert_name()
  with_tls_server(function(port: integer)
    local trusting = assert(Tls.client({ roots = "none", ca = fixture("ca.pem"), classical = true }))
    local function node(cert_name: string, ipv4?: string): Derp.Node
      return {
        name = "900a", region_id = 900, host_name = "127.0.0.1", cert_name = cert_name, ipv4 = ipv4, ipv6 = "none",
        stun_port = -1, stun_only = false, derp_port = port, insecure_for_tests = false, can_port80 = false,
      }
    end
    local client = assert(Derp.connect(node("derp.a.test"), Key.generate("x25519"), { tls = trusting }))
    assert(client:close())
    local none, why = Derp.connect(node("derp.b.test"), Key.generate("x25519"), { tls = trusting })
    assert(none == nil and why.message ~= "")
    local pinned = "sha256-raw:" .. pem_sha256(fixture("a.pem")):upper()
    client = assert(Derp.connect(node(pinned), Key.generate("x25519")))
    assert(client:close())
    none, why = Derp.connect(node("sha256-raw:" .. pem_sha256(fixture("b.pem"))), Key.generate("x25519"))
    assert(none == nil and why!.message:find("is not the one its cert name gives", 1, true) ~= nil, tostring(why))
    none, why = Derp.connect(node(pinned, "none"), Key.generate("x25519"))
    assert(none == nil and why!.message:find("both IPv4 and IPv6", 1, true) ~= nil, tostring(why))
  end)
end

local function test_connect_fails_where_nothing_listens()
  Poll.run(function()
    local listener = assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local port = listener.address.port
    assert(listener:close())
    local client, why = Derp.connect("http://127.0.0.1:" .. tostring(port), CLIENT)
    assert(client == nil and why.message ~= "")
    client, why = Derp.connect("ftp://example.com", CLIENT)
    assert(client == nil and why!.message:find("https or http", 1, true) ~= nil)
  end)
end

-- Tailscale's DERP map in the shape the control server sends, cut to two
-- regions, with the fields a node of a tailnet's own server uses.
local MAP_JSON <const> = [[{
  "HomeParams": {"RegionScore": {"1": 0.5, "900": 2}},
  "Regions": {
    "1": {"RegionID": 1, "RegionCode": "nyc", "RegionName": "New York City",
      "Latitude": 40.7, "Longitude": -74.0, "Nodes": [
        {"Name": "1f", "RegionID": 1, "HostName": "derp1f.tailscale.com", "IPv4": "199.38.181.104",
         "IPv6": "2607:f740:f::bc", "CanPort80": true},
        {"Name": "1g", "RegionID": 1, "HostName": "derp1g.tailscale.com", "STUNOnly": true}]},
    "900": {"RegionID": 900, "RegionCode": "home", "RegionName": "Home", "Avoid": true,
      "NoMeasureNoHome": true, "Nodes": [
        {"Name": "900a", "RegionID": 900, "HostName": "10.0.0.5", "CertName": "sha256-raw:ABCD",
         "DERPPort": 8443, "STUNPort": -1, "InsecureForTests": true, "STUNTestIP": "10.0.0.6",
         "SomeFieldOfTomorrow": 1}]}
  },
  "omitDefaultRegions": true
}]]

local function test_map_reads_tailcfg()
  local m = assert(Derp.map(MAP_JSON))
  assert(m.omit_default_regions)
  local scores = assert(assert(m.home_params).region_score)
  assert(scores[1] == 0.5 and scores[900] == 2)
  local regions = assert(m.regions)
  local nyc = assert(regions[1])
  assert(nyc.region_code == "nyc" and nyc.region_name == "New York City" and nyc.latitude == 40.7)
  assert(not nyc.avoid and #nyc.nodes == 2)
  local f = nyc.nodes[1]
  assert(f.name == "1f" and f.host_name == "derp1f.tailscale.com" and f.ipv4 == "199.38.181.104")
  assert(f.ipv6 == "2607:f740:f::bc" and f.can_port80 and f.derp_port == 0 and f.stun_port == 0)
  assert(nyc.nodes[2].stun_only and not f.stun_only)
  local home = assert(regions[900])
  assert(home.avoid and home.no_measure_no_home and home.longitude == 0)
  local a = home.nodes[1]
  assert(a!.cert_name == "sha256-raw:ABCD" and a.derp_port == 8443 and a.stun_port == -1)
  assert(a.insecure_for_tests and a.stun_test_ip == "10.0.0.6")
end

local function test_map_reads_a_decoded_value_and_an_update()
  local value = Json.decode_object('{"DERPMap": {"Regions": {"2": {"RegionID": 2, "RegionCode": "sfo", ' ..
      '"RegionName": "San Francisco", "Nodes": null}}}}')!
  local m = assert(Derp.map(value["DERPMap"]!))
  assert(m.home_params == nil and not m.omit_default_regions)
  assert(#assert(m.regions)[2]!.nodes == 0)
  local update = assert(Derp.map('{"HomeParams": {"RegionScore": {}}}'))
  assert(update.regions == nil and next(assert(assert(update.home_params).region_score)) == nil)
end

local function test_map_refuses_what_does_not_fit()
  local m, why = Derp.map('{"Regions": {"1": {"RegionID": 2, "RegionCode": "x", "RegionName": "x"}}}')
  assert(m == nil and why.message ~= "")
  m, why = Derp.map('{"Regions": {"1": {"RegionID": "one"}}}')
  assert(m == nil and why!.message ~= "")
  m, why = Derp.map('{"HomeParams": {"RegionScore": {"x": 1}}}')
  assert(m == nil and why!.message ~= "")
  m, why = Derp.map("[")
  assert(m == nil and why!.message ~= "")
end
