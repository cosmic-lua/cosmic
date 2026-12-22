--- A connection over https kept for the next request that trusts what
--- it was verified against, and only for it, over a TLS server of the
--- test's own run: the CA blob a request names is the request's to keep
--- alive, and the pooled connection holds a copy of its own.

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

Test.policy{ loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Serves b.pem (for 127.0.0.1) over TLS, each reply carrying the
--- port of the connection it came on, and runs `body` with the server's
--- https URL in a task of its run.
local function serving(body: function(base: string))
  assert(Server.serving({
    tls = Tls.certs(Tls.static({ { cert = fixture("b.pem"), key = fixture("b.key") } })),
    handle = function(req: Server.Request): Server.Reply
      local from = req.peer
      return { status = 200, body = tostring(from and from.port) }
    end,
  }, function(address: Net.Address)
    body("https://127.0.0.1:" .. tostring(assert(address.port)) .. "/")
  end))
end

--- A second request with the same `ca` takes the first one's connection,
--- after a collection between them; one trusting other roots is
--- verified on a connection of its own and refused.
local function test_a_connection_is_reused_for_the_same_roots_alone()
  serving(function(base: string)
    local first = assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = fixture("ca.pem") }))
    collectgarbage("collect")
    collectgarbage("collect")
    local second = assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = fixture("ca.pem") }))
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
  serving(function(base: string)
    local function posted(): string
      return assert(Http.request("POST", base, { timeout_ns = Clock.seconds(20), roots = "none",
        ca = fixture("ca.pem"), body = "x" })).body
    end
    local first = posted()
    assert(posted() == first, "a POST at once came on another connection")
    assert(Clock.sleep(Clock.ms(2100)))
    assert(posted() ~= first, "a POST took a connection idle for over two seconds")
  end)
end
