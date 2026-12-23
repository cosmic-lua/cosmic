--- A connection over https kept for the next request that trusts what
--- it was verified against, and only for it, over a TLS server of the
--- test's own run: the CA blob a request names is the request's to keep
--- alive, and the pooled connection holds a copy of its own.

local Clock = require("cosmic.clock")
local Http = require("cosmic.http")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local HttpsFixture = require("internal.build.https_fixture")
local Testing = require("cosmic.clock.testing")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- Runs `body` with the https URL of a server whose every reply
--- carries the port of the connection it came on.
local function serving(body: function(base: string))
  HttpsFixture.serving(function(req: Server.Request): Server.Reply
    local from = req.peer
    return { status = 200, body = tostring(from and from.port) }
  end, body)
end

--- A second request with the same `ca` takes the first one's connection,
--- after a collection between them; one trusting other roots is
--- verified on a connection of its own and refused.
local function test_a_connection_is_reused_for_the_same_roots_alone()
  serving(function(base: string)
    local first = assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem") }))
    collectgarbage("collect")
    collectgarbage("collect")
    local second = assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = TlsFixture.read("ca.pem") }))
    assert(first.status == 200 and second.body == first.body,
      ("the second request came on port %s, the first on %s"):format(second.body, first.body))
    local got, why = Http.get(base, { timeout_ns = Clock.seconds(20) })
    assert(got == nil and (tostring(why):find("unable to get local issuer certificate", 1, true) ~= nil or
      tostring(why):find("not correctly signed by the trusted CA", 1, true) ~= nil), why)
  end)
end

--- A POST could not be sent again over a kept connection the server
--- drops as it goes, so it takes one only within seconds of the last
--- response, and a new one after.
local function test_a_post_takes_no_connection_long_idle()
  local _time <close> = Testing.hold()
  serving(function(base: string)
    local function posted(): string
      return assert(Http.request("POST", base, { timeout_ns = Clock.seconds(20), roots = "none",
        ca = TlsFixture.read("ca.pem"), body = "x" })).body
    end
    local first = posted()
    assert(posted() == first, "a POST at once came on another connection")
    assert(Clock.sleep(Clock.ms(2100)))
    assert(posted() ~= first, "a POST took a connection idle for over two seconds")
  end)
end
