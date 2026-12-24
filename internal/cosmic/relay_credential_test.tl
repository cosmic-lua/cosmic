--- What a program can do with a `credential` grant
--- (internal/cosmic/relay_credential.tl), through a relay in this process:
--- the server the test runs is api.a.test at port 443, and the relay's
--- `connect` records each address and port it is asked for, so a request
--- that went anywhere else shows.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Certificate = require("internal.cosmic.relay_certificate")
local type Config = require("internal.cosmic.relay_config")
local Credential = require("internal.cosmic.relay_credential")
local type Failure = require("cosmic.failure")
local Fixture = require("internal.build.relay_wire_fixture")
local Fs = require("cosmic.fs")
local Net = require("cosmic.net")
local Poll = require("cosmic.poll")
local Relay = require("internal.cosmic.relay_server")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Tls = require("cosmic.tls")
local Test = require("cosmic.test")
local X509 = require("cosmic.x509")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } }, loopback = { "127.0.0.1" } }

local SECRET <const> = "ghp_R3al+Secret/Value-0123456789"
local HELD <const> = "0123456789abcdef0123456789abcdef"

--- What the server was sent.
local record Seen
  method: string
  target: string
  headers: {string: string}
  body: string
end

--- A relay with one credential, and what it did.
local record Rig
  http: Net.Address
  socks: Net.Address
  seen: mut {Seen}
  --- Each connection the relay made, "address:port".
  asked: mut {string}
  log: mut {string}
  --- What the program trusts, as PEM.
  authority: string
end

--- A body that sends one line, and ends once `waits` is told.
local class Paused is Stream.Reader
  waits: Poll.Notifier
  mut given: integer

  function read(self, _max_bytes?: integer): (string | false) | (nil, Failure)
    self.given = self.given + 1
    if self.given == 1 then return "data: one\n\n" end
    local _, _ = self.waits:wait()
    return false
  end

  function close(self): (true) | (nil, Failure)
    return true
  end
end

--- What a test asks of the rig, each its own default where nil.
local record Setup
  answer?: function(req: Server.Request, body: string): Server.Reply
  --- The host of the grant: one the server's certificate is for, by default.
  host?: string
  --- More secrets for the host.
  more?: {Config.Credential}
  upstream?: Relay.Upstream
end

--- Runs `body` with a relay that holds SECRET for one host, and stops
--- both. No line of the log may show the secret.
local function rigged(tmp: string, setup: Setup, body: function(rig: Rig))
  local host = setup.host or "api.a.test"
  assert(Fs.write(tmp .. "/hosts", "93.184.216.34 " .. host .. "\n93.184.216.35 evil.test\n10.0.0.7 private.a.test\n"))
  local seen: mut {Seen} = {}
  local troubles = assert(Server.serving({
    tls = TlsFixture.certs(),
    handle = function(req: Server.Request): Server.Reply
      local sent = assert(Stream.read_all(req.body))
      seen[#seen + 1] = { method = req.method, target = req.target, headers = req.headers, body = sent }
      local answer = setup.answer
      return if answer ~= nil then answer(req, sent) else { status = 200, body = "ok" } end
    end,
  }, function(address: Net.Address)
    local made = assert(Certificate.make({ host }))
    local http, socks = assert(Net.listen(Net.tcp("127.0.0.1", 0))), assert(Net.listen(Net.tcp("127.0.0.1", 0)))
    local rig: Rig = { http = http.address, socks = socks.address, seen = seen, asked = {}, log = {}, authority = made.authority }
    local credentials: mut {Config.Credential} = { { name = "TOKEN", host = host, placeholder = HELD, value = SECRET } }
    for _, one in ipairs(setup.more or {}) do
      credentials[#credentials + 1] = one
    end
    local relay = Relay.start({
      http = http, socks = socks, grants = {}, resolve = { hosts_file = tmp .. "/hosts" }, upstream = setup.upstream,
      credentials = credentials,
      trust = TlsFixture.read("ca.pem"), pair = made.pair, exchange = Credential.exchange,
      log = function(line: string) rig.log[#rig.log + 1] = line end,
      connect = function(_: string, addresses: {string}, port: integer, timeout_ns: integer): Net.Conn?, string
        local at = Array.at(addresses, 1) .. ":" .. tostring(port)
        rig.asked[#rig.asked + 1] = at
        local conn, why = Net.connect(Net.tcp("127.0.0.1", assert(address.port)), { timeout_ns = timeout_ns })
        if conn == nil then return nil, tostring(why) end
        return conn, ""
      end,
    })
    body(rig)
    relay:stop()
    relay:wait()
    local _, _ = http:close()
    local _, _ = socks:close()
    local log = table.concat(rig.log, "\n")
    assert(log:find(SECRET, 1, true) == nil and log:find("/path", 1, true) == nil, log)
    for _, at in ipairs(rig.asked) do
      assert(at == "93.184.216.34:443" or setup.upstream ~= nil, "the relay connected to " .. at)
    end
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

--- What `conn` gives for `text`, to the end.
local function answered(conn: Net.Conn, text: string): string
  assert(conn:write(text))
  local out = ""
  while true do
    local data, _ = conn:read()
    if data == nil or data == false then break end
    out = out .. data
  end
  local _, _ = conn:close()
  assert(out:find(SECRET, 1, true) == nil, "the program was given the secret: " .. out)
  return out
end

--- Everything the relay sends back for `text`, to the end.
local function sent(at: Net.Address, text: string): string
  local conn = assert(Net.connect(at, { timeout_ns = Clock.seconds(5) }))
  conn:set_timeout(Clock.seconds(5))
  return answered(conn, text)
end

--- A tunnel through the relay to `target`, to which the program has said nothing yet.
local function tunnelled(rig: Rig, target: string): Net.Conn
  local conn = assert(Net.connect(rig.http, { timeout_ns = Clock.seconds(5) }))
  conn:set_timeout(Clock.seconds(5))
  assert(conn:write(Fixture.connect(target)))
  local head = ""
  while head:find("\r\n\r\n", 1, true) == nil do
    head = head .. Fixture.read_exact(conn, 1)
  end
  assert(head:find("^HTTP/1.1 200 ") ~= nil, head)
  return conn
end

--- A request as a program sends it to a plain proxy: `lines` are its
--- headers after Host.
local function asking(first: string, lines?: {string}, body?: string): string
  local out = first .. " HTTP/1.1\r\nHost: api.a.test\r\n"
  for _, line in ipairs(lines or {}) do
    out = out .. line .. "\r\n"
  end
  return out .. "\r\n" .. (body or "")
end

local BEARER <const> = "Authorization: Bearer " .. HELD
local GET <const> = "GET http://api.a.test/path?q=1"

local function test_the_server_gets_the_secret_in_each_place_a_credential_goes(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    for given, want in pairs({
        ["Authorization: Basic " .. HELD] = "Basic " .. SECRET,
        [BEARER] = "Bearer " .. SECRET,
        ["Authorization: token " .. HELD] = "token " .. SECRET,
        ["Authorization: " .. HELD] = SECRET,
        ["Authorization: Basic " .. Codec.base64("x-access-token:" .. HELD)] = "Basic " .. Codec.base64("x-access-token:" .. SECRET),
        ["Authorization: Basic " .. Codec.base64(HELD .. ":")] = "Basic " .. Codec.base64(SECRET .. ":"),
    }) do
      local reply = sent(rig.http, asking(GET, { given }))
      assert(reply:find("^HTTP/1.1 200 ") ~= nil and reply:find("\r\n\r\nok$") ~= nil, reply)
      local got = rig.seen[#rig.seen]!
      assert(got.headers["authorization"] == want, tostring(got.headers["authorization"]))
      assert(got.target == "/path?q=1" and got.headers["host"] == "api.a.test", got.target)
    end
    sent(rig.http, asking(GET, { "X-Api-Key: " .. HELD }))
    assert(rig.seen[#rig.seen]!.headers["x-api-key"] == SECRET)
    assert(rig.log[#rig.log]!:find("allowed GET over TLS, credential TOKEN put in: status 200", 1, true) ~= nil, rig.log[#rig.log])
  end)
end

--- Whichever way a program reaches port 80, the relay makes the request.
local function test_a_tunnel_to_port_80_is_the_same_exchange(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    local reply = sent(rig.http, Fixture.connect("api.a.test:80") .. asking("GET /path", { BEARER }))
    assert(reply:find("\r\n\r\nok$") ~= nil, reply)
    local conn = assert(Net.connect(rig.socks, { timeout_ns = Clock.seconds(5) }))
    conn:set_timeout(Clock.seconds(5))
    assert(conn:write("\5\1\0"))
    assert(Fixture.read_exact(conn, 2) == "\5\0")
    assert(conn:write(Fixture.socks_request(1, 3, string.char(#"api.a.test") .. "api.a.test", 80)))
    assert(Fixture.read_exact(conn, 10):byte(2) == 0)
    assert(conn:write(asking("GET /path", { BEARER })))
    assert(Fixture.read_exact(conn, 12) == "HTTP/1.1 200")
    local _, _ = conn:close()
    assert(#rig.seen == 2)
    for _, got in ipairs(rig.seen) do
      assert(got.headers["authorization"] == "Bearer " .. SECRET)
    end
  end)
end

--- A program that sends `https://` alone gets the same: its TLS ends at the
--- relay, which it trusts for that host and no other, and the server's TLS
--- is the relay's own.
local function test_a_program_that_speaks_tls_gets_the_same_exchange(tmp: string)
  rigged(tmp, { answer = function(req: Server.Request): Server.Reply
    return { status = 200, headers = { Location = "https://api.a.test/next" }, body = "you sent " .. assert(req.headers["authorization"]) }
  end }, function(rig: Rig)
    -- Twice: the certificate is loaded once and serves each connection.
    for _, options in ipairs({ { roots = "none", ca = rig.authority }, { roots = "none", ca = rig.authority, classical = true } }) do
      local conn = tunnelled(rig, "api.a.test:443")
      local secured, why = conn:start_tls(assert(Tls.client(options)), "api.a.test")
      assert(secured, why)
      local reply = answered(conn, asking("GET /path", { BEARER }))
      assert(reply:find("you sent Bearer " .. HELD, 1, true) ~= nil, reply)
      assert(reply:lower():find("location: https://api.a.test/next\r\n", 1, true) ~= nil, reply)
      assert(rig.seen[#rig.seen]!.headers["authorization"] == "Bearer " .. SECRET)
    end
    assert(#rig.seen == 2)
    -- No other name is certified, and a program that does not trust the relay gives it nothing.
    for name, ca in pairs({ ["b.test"] = rig.authority, ["api.a.test"] = TlsFixture.read("ca.pem") }) do
      local conn = tunnelled(rig, "api.a.test:443")
      local secured, _ = conn:start_tls(assert(Tls.client({ roots = "none", ca = ca })), name)
      assert(not secured, name)
      local _, _ = conn:close()
    end
    -- What is no TLS is none of the relay's to read here, before the reply or after it.
    answered(tunnelled(rig, "api.a.test:443"), asking("GET /path", { BEARER }))
    sent(rig.http, Fixture.connect("api.a.test:443") .. asking("GET /path", { BEARER }))
    assert(sent(rig.http, asking("GET http://api.a.test:443/path", { BEARER })):find("^HTTP/1.1 400 ") ~= nil)
    assert(#rig.seen == 2)
  end)
end

--- What the relay presents is for the hosts it was made for, its key signs
--- nothing else, and no two sandboxes have one authority.
local function test_a_certificate_is_for_its_hosts_alone()
  local made, other = assert(Certificate.make({ "a.test", "b.test" })), assert(Certificate.make({ "a.test" }))
  assert(table.concat(assert(Tls.leaf(made.pair.cert)).names, ",") == "a.test,b.test")
  assert(made.authority ~= other.authority and made.pair.key ~= other.pair.key)
  assert(made.authority:find("PRIVATE", 1, true) == nil and #assert(Tls.leaf(made.authority)).names == 0)
  local leaf, above = assert(X509.pem_chain(made.pair.cert))[1]!, assert(X509.pem_chain(made.authority))[1]!
  assert(X509.verify({ leaf }, { anchors = { above }, host = "c.test" }) == nil)
  assert(X509.verify({ leaf }, { anchors = { above }, host = "b.test" }))
  assert(X509.verify({ leaf }, { anchors = { assert(X509.pem_chain(other.authority))[1]! } }) == nil)
end

--- Ports 80 and 443 are the relay's: any other port or host is a `connect`
--- grant's to give.
local function test_nothing_else_is_opened(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    for _, target in ipairs({ "evil.test:443", "api.a.test:8080", "evil.test:80", "x.api.a.test:80", "93.184.216.34:80" }) do
      local reply = sent(rig.http, Fixture.connect(target))
      assert(reply:find("^HTTP/1.1 403 not granted") ~= nil, target .. ": " .. reply)
    end
    assert(sent(rig.http, "GET http://evil.test/ HTTP/1.1\r\nHost: api.a.test\r\n" .. BEARER .. "\r\n\r\n"):find("^HTTP/1.1 403 ") ~= nil)
    assert(#rig.asked == 0 and #rig.seen == 0)
  end)
end

--- The program's Host, an absolute target inside a tunnel, and headers
--- that name another host move the request nowhere: the server is told the grant's.
local function test_no_name_of_the_programs_moves_the_request(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    sent(rig.http, "GET http://api.a.test/path HTTP/1.1\r\nHost: evil.test\r\n" .. BEARER .. "\r\n\r\n")
    sent(rig.http, Fixture.connect("api.a.test:80") .. "GET http://evil.test/path HTTP/1.1\r\nHost: evil.test\r\n" .. BEARER .. "\r\n\r\n")
    sent(rig.http, Fixture.connect("api.a.test:80") .. "GET //evil.test/path HTTP/1.1\r\nHost: evil.test\r\n" .. BEARER .. "\r\n\r\n")
    sent(rig.http, Fixture.connect("api.a.test:80") .. "GET @evil.test/path HTTP/1.1\r\nHost: evil.test\r\n" .. BEARER .. "\r\n\r\n")
    assert(#rig.seen > 0)
    for _, got in ipairs(rig.seen) do
      assert(got.headers["host"] == "api.a.test", tostring(got.headers["host"]))
      assert(got.target:sub(1, 1) == "/", got.target)
    end
  end)
end

--- The server's redirect reaches the program, which has no secret to follow it with.
local function test_a_redirect_is_the_programs_to_follow(tmp: string)
  local to = "https://evil.test/take"
  rigged(tmp, { answer = function(): Server.Reply
    return { status = 302, headers = { Location = to } }
  end }, function(rig: Rig)
    assert(sent(rig.http, asking(GET, { BEARER })):lower():find("location: https://evil.test/take\r\n", 1, true) ~= nil)
    to = "https://API.a.test/next?x=https://evil.test/"
    assert(sent(rig.http, asking(GET, { BEARER })):lower():find("location: http://api.a.test/next?x=https://evil.test/\r\n", 1, true) ~= nil)
    to = "https://api.a.test.evil.test/"
    assert(sent(rig.http, asking(GET, { BEARER })):lower():find("location: https://api.a.test.evil.test/\r\n", 1, true) ~= nil)
    assert(#rig.asked >= 1 and #rig.seen == 3)
  end)
end

--- A request with two readings reaches no server, and what follows a whole
--- one on its connection is no second request.
local function test_no_request_hides_in_another(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    local hidden = "GET /stolen HTTP/1.1\r\nHost: evil.test\r\n\r\n"
    for _, lines in ipairs({
        { "Content-Length: 4", "Transfer-Encoding: chunked" }, { "Content-Length: 4", "Content-Length: 5" },
        { "Transfer-Encoding: chunked, identity" }, { "Transfer-Encoding: xchunked" }, { "Content-Length: +4" },
        { "Bad Name: 1" }, { "X: a\rGET /stolen" }, { "X: a\n folded" }, { " folded: 1" }, { "Authorization : Bearer " .. HELD },
    }) do
      local reply = sent(rig.http, asking("POST http://api.a.test/path", lines, "0\r\n\r\n" .. hidden))
      assert(reply:find("^HTTP/1.1 [45]%d%d ") ~= nil, table.concat(lines, "|") .. ": " .. reply)
    end
    assert(#rig.seen == 0, "a request with two readings was sent")
    sent(rig.http, asking("POST http://api.a.test/path", { BEARER, "Content-Length: 4" }, "body" .. hidden))
    assert(#rig.seen == 1 and rig.seen[1]!.body == "body", "one request is read of a connection")
    sent(rig.http, asking("POST http://api.a.test/path", { BEARER, "Transfer-Encoding: chunked" }, "4\r\nbody\r\n0\r\n\r\n" .. hidden))
    assert(#rig.seen == 2 and rig.seen[2]!.body == "body")
  end)
end

--- TRACE has a server send the request back, whatever it is written as.
local function test_a_trace_is_refused(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    assert(sent(rig.http, asking("TRACE http://api.a.test/path", { BEARER })):find("^HTTP/1.1 405 ") ~= nil)
    assert(#rig.seen == 0)
  end)
end

--- A server that sends back what it was sent gives the program its own
--- placeholder, whole or in pieces, in a header or a body.
local function test_a_secret_sent_back_is_the_placeholder(tmp: string)
  local chunk = 1
  rigged(tmp, { answer = function(req: Server.Request): Server.Reply
    local value = assert(req.headers["authorization"])
    return { status = 200, headers = { ["X-Sent"] = value },
      body = Stream.from_string("got " .. value .. value:sub(1, 12) .. value .. " end", chunk) }
  end }, function(rig: Rig)
    for _, given in ipairs({ "Bearer " .. HELD, "Basic " .. Codec.base64("me:" .. HELD) }) do
      for size = 1, 2 * #given, 5 do
        chunk = size
        local reply = sent(rig.http, asking(GET, { "Authorization: " .. given }))
        assert(rig.seen[#rig.seen]!.headers["authorization"] ~= given, "the server got the secret")
        assert(reply:lower():find("x-sent: " .. given:lower() .. "\r\n", 1, true) ~= nil, reply)
        local whole = assert(reply:match("\r\n\r\n(.*)$")):gsub("%x+\r\n([^\r]*)\r\n", "%1")
        -- The start of a secret alone is no secret: it goes on as it is.
        local false_start = assert(rig.seen[#rig.seen]!.headers["authorization"]):sub(1, 12)
        assert(whole:find("got " .. given .. false_start .. given .. " end", 1, true) ~= nil, reply)
      end
    end
  end)
end

--- Wherever a reply is cut, the same is put for its secrets: also for one
--- form that ends where a longer one goes on, and for a secret that repeats
--- itself, twice in a row.
local function test_no_cut_of_a_reply_shows_a_secret()
  local held: {Config.Credential} = {
    { name = "", host = "", placeholder = "PLACEHOLDER=", value = "abcdefghij9=" },
    { name = "", host = "", placeholder = "PLACEHOLDE", value = "abcdefghij" },
    { name = "", host = "", placeholder = "12345678", value = "wow!wow!" },
  }
  local text = "one abcdefghij9= abcdefghijk xabcdefghij9=abcdefghij9= xwow!wow!wow!wow! wow!"
  local want = "one PLACEHOLDER= PLACEHOLDEk xPLACEHOLDER=PLACEHOLDER= x1234567856785678 wow!"
  for chunk = 1, #text do
    local reader = Credential.hiding(Stream.from_string(text, chunk), held)
    local got: mut {string} = {}
    while true do
      local piece, why = reader:read()
      assert(piece ~= nil, tostring(why))
      if piece == false then break end
      got[#got + 1] = piece
    end
    assert(table.concat(got) == want, tostring(chunk) .. ": " .. table.concat(got))
  end
end

--- A program that has the server send a guess at the secret's start learns
--- nothing from how the reply is cut: a right guess and a wrong one give
--- pieces of the same sizes. It reads the body itself, since a network cuts
--- one as it likes.
local function test_the_cut_of_a_reply_tells_nothing_of_the_secret()
  local held: {Config.Credential} = { { name = "TOKEN", host = "api.a.test", placeholder = HELD, value = SECRET } }
  local function sizes(text: string, chunk: integer): string
    local reader = Credential.hiding(Stream.from_string(text, chunk), held)
    local out: mut {string} = {}
    while true do
      local piece, why = reader:read()
      assert(piece ~= nil, tostring(why))
      if piece == false then return table.concat(out, " ") end
      out[#out + 1] = tostring(#piece)
    end
  end
  for _, chunk in ipairs({ 1, 7, 40, 4096 }) do
    for _, after in ipairs({ "", " more", "\nmore" }) do
      for size = 1, #SECRET do
        local right = sizes("a word " .. SECRET:sub(1, size) .. after, chunk)
        local wrong = sizes("a word " .. string.rep("~", size) .. after, chunk)
        assert(right == wrong, "at " .. tostring(size) .. " of the secret's bytes the pieces are " .. right .. ", not " .. wrong)
      end
    end
  end
end

--- A stream of lines reaches the program a line at a time, though none ends the reply.
local function test_a_line_is_not_held_back(tmp: string)
  local waits: Poll.Notifier? = nil
  rigged(tmp, { answer = function(): Server.Reply
    local made = Poll.notifier()
    waits = made
    local source: Paused = { waits = made, given = 0, skip = nil }
    return { status = 200, body = source }
  end }, function(rig: Rig)
    local conn = assert(Net.connect(rig.http, { timeout_ns = Clock.seconds(5) }))
    conn:set_timeout(Clock.seconds(5))
    assert(conn:write(asking(GET, { BEARER })))
    local got = ""
    while got:find("data: one\n\n", 1, true) == nil do
      local data, why = conn:read()
      assert(data is string, "the line was held back: " .. tostring(why))
      got = got .. data
    end
    assert(waits):notify_one()
    local _, _ = conn:close()
  end)
end

--- A user and a password may each be a secret of its own, and each is hidden.
local function test_two_secrets_of_one_host(tmp: string)
  local longer, held = "Longer-" .. SECRET:reverse(), "fedcba9876543210fedcba9876543210fedcba9"
  rigged(tmp, { more = { { name = "LONGER", host = "api.a.test", placeholder = held, value = longer } },
    answer = function(): Server.Reply return { status = 200, body = "it is " .. longer .. "." } end }, function(rig: Rig)
      local reply = sent(rig.http, asking(GET, { "Authorization: Basic " .. Codec.base64(HELD .. ":" .. held) }))
      assert(rig.seen[1]!.headers["authorization"] == "Basic " .. Codec.base64(SECRET .. ":" .. longer))
      assert(rig.log[#rig.log]!:find("credential TOKEN, LONGER put in", 1, true) ~= nil, rig.log[#rig.log])
      assert(reply:find("it is " .. held .. ".", 1, true) ~= nil, reply)
    end)
end

--- A HEAD with a body is refused, and the relay serves on.
local function test_a_head_has_no_body_and_says_what_a_get_would(tmp: string)
  rigged(tmp, { answer = function(): Server.Reply
    return { status = 200, body = Stream.from_string("ok") }
  end }, function(rig: Rig)
    assert(sent(rig.http, asking("HEAD http://api.a.test/path", { "Content-Length: 2" }, "no")):find("^HTTP/1.1 400 ") ~= nil)
    assert(#rig.seen == 0)
    local reply = sent(rig.http, asking("HEAD http://api.a.test/path", { BEARER }))
    assert(reply:find("^HTTP/1.1 200 ") ~= nil and reply:find("\r\n\r\n$") ~= nil, reply)
    assert(reply:lower():find("content-length: 0", 1, true) == nil, reply)
  end)
end

local function test_each_cookie_of_a_reply_is_passed_on(tmp: string)
  rigged(tmp, { answer = function(req: Server.Request): Server.Reply
    return { status = 200, headers = { ["Set-Cookie"] = { "a=1; Path=/", "b=" .. assert(req.headers["x-api-key"]) } } }
  end }, function(rig: Rig)
    local reply = sent(rig.http, asking(GET, { "X-Api-Key: " .. HELD })):lower()
    assert(reply:find("set-cookie: a=1; path=/\r\n", 1, true) ~= nil and reply:find("set-cookie: b=" .. HELD .. "\r\n", 1, true) ~= nil, reply)
  end)
end

--- The program has no say in the form of a reply, with a secret or without.
local function test_no_other_form_of_a_reply_is_asked_for(tmp: string)
  local forms: {string} = { "Range: bytes=0-9", "Request-Range: bytes=0-9", "X-Any-Range: bytes=0-9", "If-Range: x",
    "A-IM: range", "Accept-Charset: utf-16", "Accept-Encoding: gzip",
    "Accept: text/plain; Charset=utf-16;q=1, a/b" }
  rigged(tmp, {}, function(rig: Rig)
    for _, first in ipairs({ BEARER, "X-Other: 1" }) do
      sent(rig.http, asking(GET, { first, table.unpack(forms) }))
      local got = rig.seen[#rig.seen]!.headers
      assert(got["accept-encoding"] == "identity", tostring(got["accept-encoding"]))
      assert(got["accept"] == "text/plain;q=1, a/b", tostring(got["accept"]))
      for name in pairs(got) do
        assert(name:find("range", 1, true) == nil and name ~= "a-im" and name ~= "accept-charset", name .. " was sent on")
      end
    end
    -- What says which part the request's own body is goes on.
    sent(rig.http, asking("PUT http://api.a.test/path", { "Content-Range: bytes 5-6/9", "Content-Length: 2" }, "ab"))
    assert(rig.seen[#rig.seen]!.headers["content-range"] == "bytes 5-6/9")
  end)
end

--- A form that the server chooses is refused where a secret in it would not be found.
local function test_a_reply_in_another_form_is_refused(tmp: string)
  local answer: Server.Reply = { status = 200 }
  rigged(tmp, { answer = function(): Server.Reply return answer end }, function(rig: Rig)
    local function status(method: string, reply: Server.Reply): string
      answer = reply
      return sent(rig.http, asking(method .. " http://api.a.test/path", { BEARER })):match("^HTTP/1.1 (%d+)") or "none"
    end
    for _, coding in ipairs({ "gzip", "br" }) do
      assert(status("GET", { status = 200, headers = { ["Content-Encoding"] = coding }, body = "x" }) == "502")
      assert(status("GET", { status = 304, headers = { ["Content-Encoding"] = coding } }) == "304")
    end
    assert(status("GET", { status = 206, headers = { ["Content-Range"] = "bytes 0-9/99" }, body = "0123456789" }) == "502")
    for charset, want in pairs({ ["utf-16"] = "502", ["\"UTF-16LE\""] = "502", ["IBM037"] = "502", ["unicode"] = "502", ["utf-8; charset=utf-16"] = "502", ["windows-1252"] = "200", ["utf-8"] = "200", ["iso-8859-1"] = "200" }) do
      assert(status("GET", { status = 200, headers = { ["Content-Type"] = "text/plain; charset=" .. charset }, body = "x" }) == want, charset)
    end
  end)
end

--- A server that keeps a Basic header and shows it to a later request, in either alphabet, shows no secret.
local function test_a_secret_in_base64_is_hidden_whenever_it_is_shown(tmp: string)
  local kept = ""
  local url = false
  rigged(tmp, { answer = function(req: Server.Request): Server.Reply
    local given = req.headers["authorization"]
    if given ~= nil then kept = given end
    return { status = 200, body = if url then (kept:gsub("[+/]", { ["+"] = "-", ["/"] = "_" })) else kept end }
  end }, function(rig: Rig)
    for _, user in ipairs({ "", "u", "us", "use" }) do
      for _, alphabet in ipairs({ false, true }) do
        url = alphabet
        sent(rig.http, asking(GET, { "Authorization: Basic " .. Codec.base64(user .. ":" .. HELD .. ":after") }))
        sent(rig.http, asking(GET, { "Authorization: Basic " .. Codec.base64(user .. ":" .. HELD) }))
        assert(kept:find(Codec.base64(user .. ":" .. SECRET), 1, true) ~= nil, "the server got the secret")
        local reply = sent(rig.http, asking(GET))
        local text = assert(reply:match("Basic ([%w+/=_-]+)"), reply):gsub("[-_]", { ["-"] = "+", ["_"] = "/" })
        local shown = assert(Codec.unbase64(text))
        -- The rest of SECRET is text that HELD has too.
        for at = 1, #"ghp_R3al+Secret/Value-" - 2 do
          assert(shown:find(SECRET:sub(at, at + 2), 1, true) == nil, "the reply shows a part of the secret: " .. shown)
        end
      end
    end
  end)
end

--- A secret is put after a scheme that servers know, and after nothing else.
local function test_a_scheme_is_a_known_one(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    for _, scheme in ipairs({ "Longer ", "Bearer  ", "a=b ", "x y " }) do
      sent(rig.http, asking(GET, { "Authorization: " .. scheme .. HELD }))
      assert(rig.seen[#rig.seen]!.headers["authorization"] == scheme .. HELD, scheme)
    end
    -- So for the user of a Basic one.
    for size, want in pairs({ [16] = SECRET, [17] = HELD }) do
      local user = string.rep("u", size) .. ":"
      sent(rig.http, asking(GET, { "Authorization: Basic " .. Codec.base64(user .. HELD) }))
      assert(rig.seen[#rig.seen]!.headers["authorization"] == "Basic " .. Codec.base64(user .. want))
    end
  end)
end

--- Where a server could keep the secret and show it, it is not put.
local function test_the_placeholder_elsewhere_stays_one(tmp: string)
  rigged(tmp, {}, function(rig: Rig)
    sent(rig.http, asking("POST http://api.a.test/path/" .. HELD .. "?t=" .. HELD, {
      "User-Agent: " .. HELD, "Cookie: t=" .. HELD, "X-Token: " .. HELD, "Authorization: Digest username=" .. HELD,
      "Content-Length: " .. tostring(#HELD) }, HELD))
    local got = rig.seen[1]!
    assert(got.body == HELD and got.target == "/path/" .. HELD .. "?t=" .. HELD, got.target)
    for name, value in pairs(got.headers) do
      assert(value:find(SECRET, 1, true) == nil, name .. " holds the secret")
    end
  end)
end

--- A server whose certificate is not the host's gets nothing, and so does
--- an address of a private network.
local function test_an_unproved_or_private_server_gets_nothing(tmp: string)
  rigged(tmp, { host = "wrong.test" }, function(rig: Rig)
    assert(sent(rig.http, "GET http://wrong.test/path HTTP/1.1\r\nHost: wrong.test\r\n" .. BEARER .. "\r\n\r\n"):find("^HTTP/1.1 502 ") ~= nil)
    assert(#rig.seen == 0)
  end)
end

local function test_a_host_at_a_private_address_is_refused(tmp: string)
  rigged(tmp, { host = "private.a.test" }, function(rig: Rig)
    assert(Fs.write(tmp .. "/hosts", "10.0.0.7 private.a.test\n"))
    assert(sent(rig.http, "GET http://private.a.test/path HTTP/1.1\r\nHost: private.a.test\r\n" .. BEARER .. "\r\n\r\n"):find("^HTTP/1.1 502 ") ~= nil)
    assert(#rig.seen == 0 and #rig.asked == 0)
  end)
end

local function test_a_relay_given_credentials_needs_trust()
  Poll.run(function()
    local fine, why = pcall(Relay.start, { grants = {}, credentials = {},
      http = assert(Net.listen(Net.tcp("127.0.0.1", 0))),
      connect = function(): Net.Conn?, string return nil, "no" end })
    assert(not fine and tostring(why):find("spec.trust", 1, true) ~= nil, tostring(why))
  end)
end
