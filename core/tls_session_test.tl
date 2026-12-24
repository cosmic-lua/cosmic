--- core/tls.c's sessions over a pair of connected sockets, or over
--- memory, driven by hand: what a read answers when the peer's socket ends, or after
--- empty records, and the key exchange a handshake agrees on.

local Test = require("cosmic.test")
local type raw_socket = require("internal.cosmic.socket")
local raw = require("internal.cosmic.socket")
local socket_fixture = require("internal.build.socket_fixture")
local tls = require("internal.cosmic.tls")
local sys = require("cosmic.sys")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- A connection over the loopback and the one its listener accepted.
local function connected(): raw_socket.Socket, raw_socket.Socket
  local listener <close> = assert(raw.listen({ kind = "tcp", host = "127.0.0.1", port = 0 }, 1))
  local bound = assert(raw.bound(listener:fd()))
  local client = assert(socket_fixture.connect({ kind = "tcp", host = "127.0.0.1", port = bound.port }, 5000))
  assert(socket_fixture.wait(listener:fd(), false, 5000))
  return client, (assert(raw.accept(listener:fd())))
end

--- Handshakes `client` and `server`, over `client_fd` and `server_fd`,
--- in turn until both are done.
local function handshaken(client: tls.Session, client_fd: integer, server: tls.Session, server_fd: integer)
  local client_done, server_done = false, false
  for _ = 1, 1000 do
    if not client_done then
      local done, why, stop = client:handshake()
      assert(done or stop == tls.READ or stop == tls.WRITE, "client: " .. tostring(why))
      client_done = done
    end
    if not server_done then
      local done, why, stop = server:handshake()
      assert(done or stop == tls.READ or stop == tls.WRITE, "server: " .. tostring(why))
      server_done = done
    end
    if client_done and server_done then return end
    -- Either may be the one waiting on the other: a short wait on each,
    -- its timeout no failure.
    if not server_done then local _, _ = socket_fixture.wait(server_fd, false, 10) end
    if not client_done then local _, _ = socket_fixture.wait(client_fd, false, 10) end
  end
  error("the handshake did not finish")
end

--- A peer whose socket ends with no close_notify has not ended the
--- session: what it sent may be cut short there, by anyone who can cut
--- the socket. A read fails, and says why, and is not taken for an end.
local function test_a_read_after_the_peer_socket_ends_fails_and_says_why()
  local server_config = assert(tls.config({ TlsFixture.pair("a") }))
  local client_config = assert(tls.client(false))
  local client_socket <close>, server_socket = connected()
  local client = assert(tls.session(client_config, client_socket:fd()))
  local server = assert(tls.session(server_config, server_socket:fd()))
  handshaken(client, client_socket:fd(), server, server_socket:fd())
  -- The server's socket ends: no alert, only the TCP end.
  server:free()
  assert(server_socket:close())
  for _ = 1, 100 do
    local data, why, stop = client:read(100)
    assert(data == nil, "no data was sent")
    if stop ~= tls.READ then
      assert(stop == tls.FAILED and why == "tls: the peer's socket ended with no close_notify",
        "stop " .. tostring(stop) .. ": " .. why)
      client:free()
      return
    end
    assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  end
  error("the read never ended")
end

--- Writes all of `data` to `session` over `fd`, waiting where it must.
local function written(session: tls.Session, fd: integer, data: string)
  for _ = 1, 1000 do
    local took, why, stop = session:write(data, 1)
    if took ~= nil then
      assert(took == #data, "took " .. tostring(took) .. " of " .. tostring(#data))
      return
    end
    assert(stop == tls.WRITE or stop == tls.READ, why)
    assert(socket_fixture.wait(fd, stop == tls.WRITE, 5000))
  end
  error("the write never finished")
end

--- Two empty application records in a row are no end: the session reads
--- on to the data after them (#4459 fixed a session that took them for
--- an end, live).
local function test_two_empty_records_and_then_data_read_as_the_data()
  local server_config = assert(tls.config({ TlsFixture.pair("a") }))
  local client_config = assert(tls.client(false))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local client = assert(tls.session(client_config, client_socket:fd()))
  local server = assert(tls.session(server_config, server_socket:fd()))
  handshaken(client, client_socket:fd(), server, server_socket:fd())
  written(server, server_socket:fd(), "")
  written(server, server_socket:fd(), "")
  written(server, server_socket:fd(), "after")
  for _ = 1, 100 do
    local data, why, stop = client:read(100)
    if data ~= nil then
      assert(data == "after", data)
      client:free()
      server:free()
      return
    end
    assert(stop == tls.READ, "stop " .. tostring(stop) .. ": " .. why)
    assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  end
  error("the read never ended")
end

--- A handshake of two default configurations is TLS 1.3 and agrees on
--- X25519MLKEM768, ML-KEM joined with X25519, so that a recording of
--- it gives a quantum computer no session key. Each end says so.
local function test_a_handshake_agrees_on_post_quantum_key_exchange()
  local server_config = assert(tls.config({ TlsFixture.pair("a") }))
  local client_config = assert(tls.client(false))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local client = assert(tls.session(client_config, client_socket:fd()))
  local server = assert(tls.session(server_config, server_socket:fd()))
  handshaken(client, client_socket:fd(), server, server_socket:fd())
  for side, session in pairs({ client = client, server = server }) do
    local info = session:info()
    assert(info.version == "TLSv1.3", side .. ": " .. info.version)
    assert(info.group == "X25519MLKEM768", side .. ": " .. tostring(info.group))
    assert(info.cipher == "TLS_AES_256_GCM_SHA384" or info.cipher == "TLS_CHACHA20_POLY1305_SHA256",
      side .. ": " .. tostring(info.cipher))
  end
  client:free()
  server:free()
end

--- A session over memory takes the peer's bytes from `feed` and gives
--- its own to `drain`: two of them handshake and carry data by hand,
--- READ says it waits for more, and `feed_end` without a close_notify
--- fails a read as a socket's end does.
local function test_a_session_over_memory_carries_its_bytes_by_feed_and_drain()
  local server = assert(tls.session(assert(tls.config({ TlsFixture.pair("a") })), false))
  local client = assert(tls.session(assert(tls.client(TlsFixture.read("ca.pem"))), false, "localhost"))
  local client_done, server_done = false, false
  for _ = 1, 10 do
    local c, _, _ = client:handshake()
    server:feed(client:drain())
    local s, _, _ = server:handshake()
    client:feed(server:drain())
    client_done, server_done = c, s
    if client_done and server_done then break end
  end
  local finished, _, _ = client:handshake()
  assert(client_done and server_done and finished)
  assert(assert(client:info().peer).verified)
  assert(client:write("hello", 1) == 5)
  server:feed(client:drain())
  assert(server:read(100) == "hello")
  local none, why, stop = server:read(100)
  assert(none == nil and why == "" and stop == tls.READ, why)
  server:feed_end()
  local cut, said, failed = server:read(100)
  assert(cut == nil and failed == tls.FAILED and said:find("no close_notify", 1, true) ~= nil, said)
  Test.raises(function() server:feed("x") end, "have ended")
  client:free()
  server:free()
end

--- The library reads ahead: records fed at once are read together, as
--- far as `max` goes, and a bad record behind them, fed before
--- `feed_end`, fails at the next read for what is wrong with it, not as
--- an end with no close_notify.
local function test_records_read_ahead_are_read_together_and_a_bad_one_says_why()
  local server = assert(tls.session(assert(tls.config({ TlsFixture.pair("a") })), false))
  local client = assert(tls.session(assert(tls.client(TlsFixture.read("ca.pem"))), false, "localhost"))
  local client_done, server_done = false, false
  for _ = 1, 10 do
    local c, _, _ = client:handshake()
    server:feed(client:drain())
    local s, _, _ = server:handshake()
    client:feed(server:drain())
    client_done, server_done = c, s
    if client_done and server_done then break end
  end
  assert(client_done and server_done)
  assert(client:write("one", 1) == 3)
  assert(client:write("two", 1) == 3)
  assert(client:write("three", 1) == 5)
  local records = client:drain()
  -- The last byte is the third record's tag.
  local last = records:byte(#records)!
  server:feed(records:sub(1, -2) .. string.char(last ~ 1))
  server:feed_end()
  assert(server:read(4) == "onet")
  assert(server:read(100) == "wo")
  -- The bad record was met behind "wo" and its alert sent, so a write
  -- fails before the read that says why.
  local unsent, shut, stopped = server:write("answer", 1)
  assert(unsent == nil and stopped == tls.FAILED, shut)
  local cut, said, failed = server:read(100)
  assert(cut == nil and failed == tls.FAILED, said)
  assert(said:find("no close_notify", 1, true) == nil, said)
  client:free()
  server:free()
end

--- Records that end on neither side of the 16 KiB a read takes first are
--- joined with no byte lost or told twice, whatever `max` cuts them.
local function test_records_across_the_first_16_kib_of_a_read_are_joined_whole()
  local parts: {string} = { "<", ("0123456789abcde"):rep(1100):sub(1, 16384), "tail" }
  local sent = table.concat(parts)
  for _, max in ipairs({ 1 << 16, 16385, 16384, 16383 }) do
    local server <close> = assert(tls.session(assert(tls.config({ TlsFixture.pair("a") })), false))
    local client <close> = assert(tls.session(assert(tls.client(TlsFixture.read("ca.pem"))), false, "localhost"))
    for _ = 1, 10 do
      local done, _, _ = client:handshake()
      server:feed(client:drain())
      local over, _, _ = server:handshake()
      client:feed(server:drain())
      if done and over then break end
    end
    for _, part in ipairs(parts) do
      assert(server:write(part, 1) == #part)
    end
    assert(server:close_notify())
    client:feed(server:drain())
    local got = assert(client:read(max))
    assert(#got == math.min(max, #sent), ("a read of %d gave %d bytes"):format(max, #got))
    if #got < #sent then got = got .. assert(client:read(max)) end
    assert(got == sent, ("reads of %d gave other bytes"):format(max))
    local over, why, stop = client:read(max)
    assert(over == nil and stop == tls.ENDED, why)
  end
end

--- Reads `client` to its failure, waiting on `socket`: what it gave,
--- in how many reads, and why it failed.
local function read_out(client: tls.Session, socket: raw_socket.Socket): string, integer, string
  local got: mut {string} = {}
  while true do
    local data, why, stop = client:read(1 << 20)
    if data ~= nil then
      got[#got + 1] = data
    elseif stop == tls.READ then
      assert(socket_fixture.wait(socket:fd(), false, 5000))
    else
      assert(stop == tls.FAILED, why)
      return table.concat(got), #got, why
    end
  end
end

--- A read that joins a whole record to the start of a cut one leaves the
--- socket's end behind them to the next read, which fails for it: met in
--- the join, it would be lost behind the whole record's bytes.
local function test_a_socket_end_behind_a_cut_record_is_the_next_read_failure()
  local client_socket <close>, server_socket = connected()
  local client = assert(tls.session(assert(tls.client(false)), client_socket:fd()))
  local server = assert(tls.session(assert(tls.config({ TlsFixture.pair("a") })), false))
  local client_done, server_done = false, false
  for _ = 1, 1000 do
    local c, _, _ = client:handshake()
    if socket_fixture.wait(server_socket:fd(), false, 10) then
      server:feed((assert(sys.read(server_socket:fd(), 65536))))
    end
    local d, _, _ = server:handshake()
    client_done, server_done = c, d
    local reply = server:drain()
    if reply ~= "" then assert(raw.send(server_socket:fd(), reply, 1) == #reply) end
    if client_done and server_done then break end
  end
  assert(client_done and server_done)
  assert(server:write("whole", 1) == 5)
  assert(server:write("cut", 1) == 3)
  local records = server:drain():sub(1, -5)
  assert(raw.send(server_socket:fd(), records, 1) == #records)
  server:free()
  assert(server_socket:close())
  local got, _, why = read_out(client, client_socket)
  assert(got == "whole", got)
  assert(why == "tls: the peer's socket ended with no close_notify", why)
  client:free()
end

--- A client takes several records with one receive and gives them with
--- one read.
local function test_a_client_reads_records_together()
  local client_socket <close>, server_socket = connected()
  local client = assert(tls.session(assert(tls.client(false)), client_socket:fd()))
  local server = assert(tls.session(assert(tls.config({ TlsFixture.pair("a") })), server_socket:fd()))
  handshaken(client, client_socket:fd(), server, server_socket:fd())
  local sent = ("0123456789abcdef"):rep(3 * 1024)
  local from = 1
  while from <= #sent do from = from + assert(server:write(sent, from)) end
  server:free()
  assert(server_socket:close())
  assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  local got, reads, why = read_out(client, client_socket)
  assert(why == "tls: the peer's socket ended with no close_notify", why)
  assert(got == sent)
  assert(reads < 3, "the three records took " .. tostring(reads) .. " reads")
  client:free()
end

--- A session over a socket has no bytes to feed or drain.
local function test_a_session_over_a_socket_refuses_feed_and_drain()
  local client_socket <close>, accepted = connected()
  local _server_socket <close> = accepted
  local client = assert(tls.session(assert(tls.client(false)), client_socket:fd()))
  Test.raises(function() local _ = client:drain() end, "over a socket, not memory")
  Test.raises(function() client:feed("x") end, "over a socket, not memory")
  client:free()
end

--- A TLS 1.2 ClientHello that offers only `suites`, the cipher suite
--- numbers, with the groups, point formats and signature algorithms
--- an ECDHE suite needs.
local function client_hello(suites: {integer}): string
  local offered = string.pack(">I2", #suites * 2)
  for _, suite in ipairs(suites) do
    offered = offered .. string.pack(">I2", suite)
  end
  local extensions = string.pack(">I2I2I2I2I2", 0x000a, 6, 4, 0x001d, 0x0017) ..
    string.pack(">I2I2I1I1", 0x000b, 2, 1, 0) ..
    string.pack(">I2I2I2I2I2I2", 0x000d, 8, 6, 0x0403, 0x0804, 0x0401)
  local body = string.pack(">I2", 0x0303) .. string.rep("\x2a", 32) .. "\0" ..
    offered .. "\1\0" .. string.pack(">s2", extensions)
  local handshake = "\1" .. string.pack(">I3", #body) .. body
  return "\x16\x03\x01" .. string.pack(">s2", handshake)
end

--- What the server answers `hello` with: true when it goes on with the
--- handshake, or false and why when it refuses. A classical server
--- takes TLS 1.2 and the classical groups too.
local function server_answers(hello: string, classical?: boolean): boolean, string
  local server_config = assert(tls.config({ TlsFixture.pair("a") }, nil, nil, nil, classical))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local server = assert(tls.session(server_config, server_socket:fd()))
  assert(assert(raw.send(client_socket:fd(), hello)) == #hello)
  assert(socket_fixture.wait(server_socket:fd(), false, 5000))
  local done, why, stop = server:handshake()
  server:free()
  assert(not done, "a ClientHello alone ends no handshake")
  if stop == tls.FAILED then return false, why end
  assert(stop == tls.READ, "stop " .. tostring(stop) .. ": " .. tostring(why))
  return true, ""
end

--- What a client's handshake says when the server reads its ClientHello
--- and closes the connection with no alert, as some servers answer one
--- they cannot take: false, why, the stop and the errno. With `reset` the server
--- resets the connection (SO_LINGER 0) rather than ending it.
local function client_dropped(classical?: boolean, reset?: boolean): (true) | (false, string, integer, integer)
  local client_config = assert(tls.client(false, nil, nil, classical))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local client = assert(tls.session(client_config, client_socket:fd(), "cosmic.test"))
  local done, why, stop = client:handshake()
  assert(not done and stop == tls.READ, "stop " .. tostring(stop) .. ": " .. tostring(why))
  assert(socket_fixture.wait(server_socket:fd(), false, 5000))
  assert(sys.read(server_socket:fd(), 65536))
  if reset == true then assert(raw.reset_on_close(server_socket:fd())) end
  local _, _ = server_socket:close()
  assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  local finished, finish_why, finish_stop, finish_errno = client:handshake()
  client:free()
  if finished then return true end
  return false, finish_why, finish_stop, finish_errno
end

--- A strict client's handshake that the server ends with no alert fails,
--- and why names the opt-in, since a missing hybrid group or TLS 1.3
--- may be the cause; a classical client's is the peer's end, as before.
local function test_a_strict_client_names_the_opt_in_when_the_server_drops_it()
  local done, why, stop = client_dropped()
  assert(not done and stop == tls.FAILED, "stop " .. tostring(stop) .. ": " .. tostring(why))
  assert(why:find("classical = true", 1, true) ~= nil, why)
  done, why, stop = client_dropped(true)
  assert(not done and stop == tls.ENDED, "stop " .. tostring(stop) .. ": " .. tostring(why))
end

--- A strict client's handshake that the server resets after the
--- ClientHello fails with the reset, and why names the opt-in too; a
--- classical client's names the reset alone.
local function test_a_strict_client_names_the_opt_in_when_the_server_resets()
  local done, why, stop, errno = client_dropped(false, true)
  assert(not done and stop == tls.FAILED, "stop " .. tostring(stop) .. ": " .. tostring(why))
  local said = tostring(why)
  assert(said:find("Connection reset by peer", 1, true) ~= nil, said)
  assert(said:find("classical = true", 1, true) ~= nil, said)
  assert(sys.errno_name(errno) == "ECONNRESET", "errno " .. tostring(errno))
  local classical_done, classical_why, classical_stop, classical_errno = client_dropped(true, true)
  assert(not classical_done and classical_stop == tls.FAILED, "stop " .. tostring(classical_stop) .. ": " ..
    tostring(classical_why))
  local classical_said = tostring(classical_why)
  assert(classical_said:find("Connection reset by peer", 1, true) ~= nil and
    classical_said:find("classical", 1, true) == nil, classical_said)
  assert(sys.errno_name(classical_errno) == "ECONNRESET", "errno " .. tostring(classical_errno))
end

--- A client that refuses the server's certificate says so though its
--- alert cannot be sent: the failure is not taken for the connection's,
--- which another address may do better.
local function test_a_certificate_refused_where_the_alert_cannot_be_sent()
  local server_config = assert(tls.config({ TlsFixture.pair("a") }))
  local client_config = assert(tls.client(TlsFixture.read("ca.pem")))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local client = assert(tls.session(client_config, client_socket:fd(), "other.test"))
  local server = assert(tls.session(server_config, server_socket:fd()))
  local _, _, stop = client:handshake()
  assert(stop == tls.READ)
  assert(socket_fixture.wait(server_socket:fd(), false, 5000))
  local _, _, answered = server:handshake()
  assert(answered == tls.READ)
  -- Every write of the client fails from here on.
  assert(raw.shutdown(client_socket:fd(), "write"))
  assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  local done, why, stopped, errno, lost = client:handshake()
  client:free()
  server:free()
  assert(not done and stopped == tls.FAILED and errno == 0 and lost == false, tostring(why) .. ", lost " .. tostring(lost))
  assert(tostring(why):find("certificate", 1, true) ~= nil, why)
end

--- TLS 1.2, which a server takes only where it is classical, agrees
--- only on an ECDHE key exchange, for forward secrecy, and an AEAD
--- cipher with a 256-bit key, AES-256-GCM or ChaCha20-Poly1305. A
--- client that offers only static RSA, CBC or AES-128 suites is refused.
local function test_tls_1_2_takes_only_ecdhe_with_an_aead_cipher()
  local refused = {
    0xc009, 0xc00a, 0xc023, 0xc024, -- ECDHE-ECDSA with AES-CBC
    0xc013, 0xc014, 0xc027, -- ECDHE-RSA with AES-CBC
    0x002f, 0x0035, 0x009c, 0x009d, -- static RSA
    0xc02b, 0xc02f, -- ECDHE with AES-128-GCM
  }
  local ok, why = server_answers(client_hello(refused), true)
  assert(not ok, "a CBC or static RSA suite was taken")
  assert(why:find("tls:", 1, true) == 1, why)
  for _, suite in ipairs({ 0xc02c, 0xcca9 }) do
    assert(server_answers(client_hello({ suite }), true), string.format("suite %04x was refused", suite))
  end
end

--- The server's first flight in answer to `hello`: its first record.
local function server_reply(hello: string, classical?: boolean): string
  local server_config = assert(tls.config({ TlsFixture.pair("a") }, nil, nil, nil, classical))
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local server = assert(tls.session(server_config, server_socket:fd()))
  assert(assert(raw.send(client_socket:fd(), hello)) == #hello)
  assert(socket_fixture.wait(server_socket:fd(), false, 5000))
  local _, why, stop = server:handshake()
  assert(stop == tls.READ, "stop " .. tostring(stop) .. ": " .. tostring(why))
  server:free()
  assert(socket_fixture.wait(client_socket:fd(), false, 5000))
  return (assert(sys.read(client_socket:fd(), 65536)))
end

--- The ServerHello in `reply`: its random and the cipher suite it chose.
local function server_hello(reply: string): string, integer
  assert(reply:byte(1) == 0x16 and reply:byte(6) == 2, "no ServerHello")
  local random = reply:sub(12, 43)
  local session_id_size = assert(reply:byte(44), "the ServerHello is cut short")
  assert(#reply >= 46 + session_id_size, "the ServerHello is cut short")
  return random, (string.unpack(">I2", reply, 45 + session_id_size))
end

--- A classical server takes its own order of TLS 1.2 suites over the
--- client's: a client that lists ChaCha20-Poly1305 first gets AES-256-GCM.
local function test_a_server_prefers_its_own_tls_1_2_order()
  local _, suite = server_hello(server_reply(client_hello({ 0xcca9, 0xc02c }), true))
  assert(suite == 0xc02c, string.format("suite %04x", suite))
end

--- A TLS 1.3 ClientHello that lists `groups`, in order, and sends a key
--- share for X25519 alone; it offers `suites`, or AES-256-GCM and
--- AES-128-GCM.
local function client_hello_13(groups: {integer}, suites?: {integer}): string
  local offered = ""
  for _, suite in ipairs(suites or { 0x1302, 0x1301 }) do
    offered = offered .. string.pack(">I2", suite)
  end
  local listed = ""
  for _, group in ipairs(groups) do
    listed = listed .. string.pack(">I2", group)
  end
  local share = string.pack(">I2s2", 0x001d, string.rep("\x09", 32))
  local extensions = string.pack(">I2s2", 0x002b, string.pack(">s1", string.pack(">I2", 0x0304))) ..
    string.pack(">I2s2", 0x000a, string.pack(">s2", listed)) ..
    string.pack(">I2s2", 0x000d, string.pack(">s2", string.pack(">I2I2", 0x0403, 0x0804))) ..
    string.pack(">I2s2", 0x0033, string.pack(">s2", share))
  local body = string.pack(">I2", 0x0303) .. string.rep("\x2a", 32) .. "\0" ..
    string.pack(">s2", offered) .. "\1\0" .. string.pack(">s2", extensions)
  local handshake = "\1" .. string.pack(">I3", #body) .. body
  return "\x16\x03\x01" .. string.pack(">s2", handshake)
end

--- The random of a HelloRetryRequest (RFC 8446, 4.1.3).
local HELLO_RETRY = "\xcf\x21\xad\x74\xe5\x9a\x61\x11\xbe\x1d\x8c\x02\x1e\x65\xb8\x91" ..
  "\xc2\xa2\x11\x16\x7a\xbb\x8c\x5e\x07\x9e\x09\xe2\xc8\xa8\x33\x9c"

--- A server takes its own order of groups over the client's: a client
--- that lists X25519 before X25519MLKEM768, and sends a share for
--- X25519 alone, is asked again for X25519MLKEM768, not given a key
--- exchange a quantum computer could open.
local function test_a_server_asks_for_a_hybrid_group_a_client_lists_second()
  local reply = server_reply(client_hello_13({ 0x001d, 0x11ec }))
  local random = server_hello(reply)
  assert(random == HELLO_RETRY, "the server took X25519")
  assert(reply:find("\x00\x33\x00\x02\x11\xec", 1, true) ~= nil, "no retry for X25519MLKEM768")
end

--- A server takes TLS 1.3 and the hybrid ML-KEM groups only, unless it
--- is classical: a client that offers TLS 1.2, or only X25519, is
--- refused, and why names the opt-in.
local function test_a_server_refuses_a_classical_client()
  for _, hello in ipairs({ client_hello({ 0xc02c }), client_hello_13({ 0x001d }) }) do
    local ok, why = server_answers(hello)
    assert(not ok, "a classical client was taken")
    assert(why:find("classical = true", 1, true) ~= nil, why)
  end
  assert(server_answers(client_hello_13({ 0x001d }), true), "a classical server refused X25519")
end

--- A server takes only 256-bit TLS 1.3 ciphers, as Grover's search
--- halves a key's strength: a client that offers only AES-128-GCM is
--- refused, though RFC 8446 has every peer implement it.
local function test_a_server_refuses_an_aes_128_only_client()
  local ok, why = server_answers(client_hello_13({ 0x11ec, 0x001d }, { 0x1301 }), true)
  assert(not ok, "an AES-128-only client was taken")
  assert(why:find("tls:", 1, true) == 1, why)
  assert(server_answers(client_hello_13({ 0x11ec, 0x001d }, { 0x1301, 0x1302 }), true), "AES-256-GCM was refused")
end

--- The ClientHello a client of `client_config` sends: its cipher suites
--- and its signature algorithms, each a list of code points.
local function client_offer(client_config: tls.Config): {integer}, {integer}
  local client_socket <close>, accepted = connected()
  local server_socket <close> = accepted
  local client = assert(tls.session(client_config, client_socket:fd(), "cosmic.test"))
  local _, why, stop = client:handshake()
  assert(stop == tls.READ, "stop " .. tostring(stop) .. ": " .. tostring(why))
  client:free()
  assert(socket_fixture.wait(server_socket:fd(), false, 5000))
  local hello = assert(sys.read(server_socket:fd(), 65536))
  assert(hello:byte(1) == 0x16 and hello:byte(6) == 1, "not a ClientHello")
  -- The record header (5), the handshake header (4), the version (2)
  -- and the random (32), then the session id.
  local at = 44
  local session_id = assert(hello:byte(at))
  at = at + 1 + session_id
  local suites_size = string.unpack(">I2", hello, at)
  local suites: mut {integer} = {}
  for i = 0, suites_size // 2 - 1 do
    table.insert(suites, (string.unpack(">I2", hello, at + 2 + 2 * i)))
  end
  at = at + 2 + suites_size
  at = at + 1 + assert(hello:byte(at))
  local extensions_end = at + 2 + string.unpack(">I2", hello, at)
  at = at + 2
  local sigalgs: mut {integer} = {}
  while at < extensions_end do
    local kind, size = string.unpack(">I2I2", hello, at)
    if kind == 0x000d then
      local listed = string.unpack(">I2", hello, at + 4)
      for i = 0, listed // 2 - 1 do
        table.insert(sigalgs, (string.unpack(">I2", hello, at + 6 + 2 * i)))
      end
    end
    at = at + 4 + size
  end
  return suites, sigalgs
end

--- `list` as "%04x" words, in order.
local function words(list: {integer}): string
  local each: mut {string} = {}
  for _, one in ipairs(list) do
    table.insert(each, ("%04x"):format(one))
  end
  return table.concat(each, " ")
end

--- A client offers exactly the suites core/tls.c names: AWS-LC drops a
--- name it does not know rather than fail, so a typo there would drop a
--- suite unseen. Only 256-bit ciphers, and TLS 1.2's only where it is
--- classical.
local function test_a_client_offers_exactly_the_configured_suites()
  local strict = client_offer((assert(tls.client(false))))
  assert(words(strict) == "1302 1303", words(strict))
  local classical = client_offer((assert(tls.client(false, nil, nil, true))))
  assert(words(classical) == "1302 1303 c02c c030 cca9 cca8", words(classical))
end

--- A client offers no SHA-1 signature algorithm (rsa_pkcs1_sha1 0x0201,
--- ecdsa_sha1 0x0203), whose collisions are practical, even where it
--- is classical and takes TLS 1.2.
local function test_a_client_offers_no_sha1_signature()
  for _, classical in ipairs({ false, true }) do
    local _, sigalgs = client_offer((assert(tls.client(false, nil, nil, classical))))
    assert(#sigalgs > 0, "no signature_algorithms extension")
    for _, sigalg in ipairs(sigalgs) do
      assert(sigalg ~= 0x0201 and sigalg ~= 0x0203, words(sigalgs))
    end
  end
end
