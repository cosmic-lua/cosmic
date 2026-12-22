--- A client certificate (`opts.identity`) presented over https to a
--- server of the test's own run that asks for one: seen by the server,
--- refused without, never carried over to a request that presents none
--- by a reused connection or session, and an identity the TLS stack
--- cannot present refused before anything is sent. The fixtures are
--- testdata/tls's; its README says how they were made.

local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local HttpsFixture = require("internal.build.https_fixture")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

local CLIENT <const>: Tls.Pair = TlsFixture.pair("client")

--- Runs `body` with the https URL of a server that asks each client for
--- a certificate that leads to client-ca.pem (`required` says whether
--- one without is refused). Each reply is the client's first URI
--- ("none" without one) and the port of the connection it came on.
local function serving(required: boolean, body: function(base: string))
  HttpsFixture.serving(function(req: Server.Request): Server.Reply
    local info = req.tls
    local peer = info and info.peer
    local who = if peer ~= nil and peer.verified then peer.uris[1] or "?" else "none" end
    local from = req.peer
    return { status = 200, body = who .. " " .. tostring(from and from.port) }
  end, body, { clients = { ca = TlsFixture.read("client-ca.pem"), required = required } })
end

--- What a request to `base` presenting `identity` sees: options that
--- trust testdata/tls's CA alone.
local function options(identity?: Tls.Pair): Http.GetOptions
  return { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem"), identity = identity }
end

local function test_a_server_that_requires_a_certificate_sees_the_identity()
  serving(true, function(base: string)
    local got = assert(Http.get(base, options(CLIENT)))
    assert(got.status == 200 and got.body:find("^spiffe://cosmic%.test/client ") ~= nil, got.body)
    -- With none, the server ends the handshake; its alert says nothing
    -- of the key exchange, so no hint of `classical` follows.
    local refused, why = Http.get(base, options())
    assert(refused == nil and tostring(why):find("classical", 1, true) == nil, tostring(why))
  end)
end

--- Requests presenting no identity, CLIENT, and A (a.pem, which leads
--- to no client root, so the server serves it unverified) each take a
--- connection of their own, never another's, nor a session resumed
--- from another's; a request presenting the same as an earlier one
--- takes that one's connection back.
local function test_a_connection_with_an_identity_is_kept_for_it_alone()
  serving(false, function(base: string)
    local A: Tls.Pair = TlsFixture.pair("a")
    local sequence: {Tls.Pair | boolean} = { false, CLIENT, A, CLIENT, false, A }
    local said: mut {string} = {}
    for _, step in ipairs(sequence) do
      local identity = if step is Tls.Pair then step else nil end
      local body = assert(Http.get(base, options(identity))).body
      said[#said + 1] = body
    end
    local seen = table.concat(said, ", ")
    local function port(n: integer): string return (said[n] or ""):match(" (%d+)$") or "?" end
    local function who(n: integer): string return (said[n] or ""):match("^(%S+) ") or "?" end
    assert(who(1) == "none" and who(2) == "spiffe://cosmic.test/client" and who(3) == "none", seen)
    assert(port(1) ~= port(2) and port(2) ~= port(3) and port(1) ~= port(3), seen)
    assert(said[4] == said[2] and said[5] == said[1] and said[6] == said[3], seen)
  end)
end

local function test_an_identity_that_cannot_be_presented_is_refused()
  local record Case
    identity: Tls.Pair
    want: string
  end
  local junk = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
  local cases: {Case} = {
    { identity = { cert = TlsFixture.read("client.pem"), key = TlsFixture.read("a.key") },
      want = "invalid identity: tls: the identity's key, which is not the certificate's" },
    { identity = { cert = "not a certificate", key = CLIENT.key }, want = "invalid identity: tls: the identity's certificate" },
    -- A chain whose second certificate cannot be read, as Tls.client refuses it.
    { identity = { cert = CLIENT.cert .. junk, key = CLIENT.key }, want = "invalid identity: tls: the identity's certificate" },
    { identity = { cert = CLIENT.cert, key = "not a key" }, want = "invalid identity: tls: the identity's key" },
    -- A key sealed with a passphrase: none is asked for, so it is not read.
    { identity = { cert = TlsFixture.read("a.pem"), key = TlsFixture.read("a-encrypted.key") }, want = "invalid identity: tls: the identity's key" },
    { identity = { cert = string.rep("x", (1 << 20) + 1), key = CLIENT.key }, want = "invalid identity: too large" },
  }
  for _, case in ipairs(cases) do
    -- Refused before any connection: nothing listens at port 9. HTTP/2
    -- refuses in the same words, an http URL too.
    for _, url in ipairs({ "https://127.0.0.1:9/", "http://127.0.0.1:9/" }) do
      local versions: {Http.Version} = { "1.1", "2" }
      for _, version in ipairs(versions) do
        local got, why = Http.get(url, {
          timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem"), identity = case.identity,
          version = version,
        })
        assert(got == nil and tostring(why):find(case.want, 1, true) ~= nil, version .. " " .. url .. ": " .. tostring(why))
      end
    end
  end
end
