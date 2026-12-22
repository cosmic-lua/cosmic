--- A redirect from https to http, refused by default, over a TLS server
--- of the test's own run: the scripted transport cannot finish a TLS
--- handshake, so cosmic/http_test.tl cannot start over https.

local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local Test = require("cosmic.test")
local type Server = require("cosmic.http.server")
local HttpsFixture = require("internal.build.https_fixture")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- Runs `body` with the https URL of a server that answers each request
--- with a 302 to `location`.
local function redirecting(location: string, body: function(base: string))
  HttpsFixture.serving(function(_: Server.Request): Server.Reply
    return { status = 302, close = true, headers = { Location = location } }
  end, body)
end

--- Whether `why` says that the redirect's scheme is not allowed, in
--- curl's words or the Teal client's.
local function refused(why: any): boolean
  return tostring(why):find("disabled (in redirect)", 1, true) ~= nil or
    tostring(why):find("a scheme opts.redirect_protocols does not allow", 1, true) ~= nil
end

local function test_an_https_request_refuses_a_redirect_to_http_by_default()
  redirecting("http://127.0.0.1:1/plain", function(base: string)
    local opts: Http.GetOptions = { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem") }
    local got, why = Http.get(base, opts)
    assert(got == nil and refused(why), why)
    -- Asked for, the hop is attempted: port 1 of loopback refuses it.
    got, why = Http.get(base, { ...opts, redirect_protocols = { "http", "https" } })
    assert(got == nil and not refused(why), why)
  end)
end
