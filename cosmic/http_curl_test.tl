--- [`Http`] through curl, which no request takes unless
--- internal/cosmic/http_client.tl's `teal` is false: what of it the
--- tests that make each call through both clients do not reach.
-- TODO: remove this file with curl.

local Clock = require("cosmic.clock")
local Client = require("internal.cosmic.http_client")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Stream = require("cosmic.stream")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- Runs `call` through curl, with the URL of a server that answers with
--- the body it is sent, over TLS where `tls`, and the URI of the
--- client's certificate, if any.
local function through_curl(tls: boolean, call: function(base: string))
  local certs: Tls.Certs? = nil
  if tls then
    certs = Tls.certs(Tls.static({ TlsFixture.pair("b") }),
      { clients = { ca = TlsFixture.read("client-ca.pem"), required = false } })
  end
  local troubles = assert(Server.serving({
    tls = certs,
    handle = function(req: Server.Request): Server.Reply
      local info = req.tls
      local peer = info and info.peer
      local body = assert(Stream.read_all(req.body))
      return { status = 200, body = body .. (if peer ~= nil then peer.uris[1] or "" else "" end) }
    end,
  }, function(address: Net.Address)
    local before = Client.teal
    Client.teal = false
    local ok, why = pcall(call, (if tls then "https" else "http" end) .. "://127.0.0.1:" .. tostring(assert(address.port)) .. "/")
    Client.teal = before
    assert(ok, tostring(why))
  end))
  assert(#troubles == 0, table.concat(troubles, "\n"))
end

local function test_a_body_goes_as_it_is_read_and_one_that_cannot_be_fails()
  through_curl(false, function(base: string)
    local got = assert(Http.request("POST", base, { timeout_ns = Clock.seconds(20), body = Stream.from_string("hello, world", 5) }))
    assert(got.body == "hello, world", got.body)
    local short, why = Http.request("POST", base, { timeout_ns = Clock.seconds(20), body = Stream.from_string("hello", 5), body_length = 9 })
    assert(short == nil and tostring(why):find("body", 1, true) ~= nil, tostring(why))
  end)
end

local function test_an_identity_is_shown_and_no_carried_root_trusts_the_server()
  through_curl(true, function(base: string)
    local got = assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem"),
      identity = TlsFixture.pair("client") }))
    assert(got.body == "spiffe://cosmic.test/client", got.body)
    local refused, why = Http.get(base, { timeout_ns = Clock.seconds(20), roots = "mozilla" })
    assert(refused == nil and tostring(why):find("CA roots this binary carries", 1, true) ~= nil, tostring(why))
  end)
end
