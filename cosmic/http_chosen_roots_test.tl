--- The roots a request names (`opts.roots`, `opts.ca`) are read into a store once for each set of exact bytes, and
--- each new connection is verified against that store: the same roots again read nothing, and changed roots are a
--- store of their own, never an older one. Over a TLS server of the test's own run that closes every connection.
---
--- Only the checked core counts the stores it reads ([`testing.chosen_reads`]).

local Clock = require("cosmic.clock")
local Fs = require("cosmic.fs")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Server = require("cosmic.http.server")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")
local testing = require("internal.cosmic.testing")

Test.policy{ requires = { "checked" }, loopback = { "127.0.0.1" }, grants = { { path = "testdata/tls", letters = "r" } } }

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- Serves b.pem (for 127.0.0.1, issued by ca.pem) over TLS, each reply carrying the port of the connection it came on
--- and closing it, and runs `body` with the server's https URL in a task of its run.
local function serving(body: function(base: string))
  assert(Server.serving({
    tls = Tls.certs(Tls.static({ { cert = fixture("b.pem"), key = fixture("b.key") } })),
    handle = function(req: Server.Request): Server.Reply
      local from = req.peer
      return { status = 200, headers = { Connection = "close" }, body = tostring(from and from.port) }
    end,
  }, function(address: Net.Address)
    body("https://127.0.0.1:" .. tostring(assert(address.port)) .. "/")
  end))
end

--- A GET of `base` trusting `ca` alone: the port it came on, or nil and why it failed.
local function get(base: string, ca: string): string?, string
  local got, why = Http.get(base, { timeout_ns = Clock.seconds(20), roots = "none", ca = ca })
  if got == nil then return nil, tostring(why) end
  assert(got.status == 200, tostring(got.status))
  return got.body, ""
end

--- Three new connections that trust the same roots read them once.
local function test_the_same_roots_are_read_once()
  serving(function(base: string)
    local ca = fixture("ca.pem")
    local before = testing.chosen_reads()
    local ports: mut {string:boolean} = {}
    for _ = 1, 3 do
      ports[assert(get(base, ca))] = true
    end
    local count = 0
    for _ in pairs(ports) do
      count = count + 1
    end
    assert(count == 3, "each request came on a connection of its own")
    local read = testing.chosen_reads() - before
    assert(read <= 1, ("the roots were read %d times"):format(read))
  end)
end

--- A roots file that changes between requests is trusted as it now reads: a CA that did not issue the server's
--- certificate refuses it, and the issuer's file, back again, trusts it.
local function test_a_changed_roots_file_is_trusted_as_it_now_reads(tmp: string)
  serving(function(base: string)
    local file = tmp .. "/roots.pem"
    assert(Fs.write(file, fixture("ca.pem")))
    assert(get(base, assert(Fs.read(file))))
    assert(Fs.write(file, fixture("client-ca.pem")))
    local got, why = get(base, assert(Fs.read(file)))
    assert(got == nil and why:find("unable to get local issuer certificate", 1, true) ~= nil, why)
    assert(Fs.write(file, fixture("client-ca.pem") .. fixture("ca.pem")))
    assert(get(base, assert(Fs.read(file))))
    assert(Fs.write(file, fixture("client-ca.pem")))
    got, why = get(base, assert(Fs.read(file)))
    assert(got == nil and why:find("unable to get local issuer certificate", 1, true) ~= nil, why)
  end)
end

--- More sets of roots than the stores kept: each is still verified against its own, those dropped are read again,
--- and one that does not hold the issuer refuses the server whichever stores are kept.
local function test_more_roots_than_kept_are_each_verified_against_their_own()
  serving(function(base: string)
    local ca = fixture("ca.pem")
    local minimal = Http.minimal_roots()
    for _ = 1, 2 do
      for i, root in ipairs(minimal) do
        if i > 10 then break end
        local got, why = Http.get(base, { timeout_ns = Clock.seconds(20), roots = { root }, ca = ca })
        assert(got ~= nil and got.status == 200, why)
        local refused, rwhy = Http.get(base, { timeout_ns = Clock.seconds(20), roots = { root } })
        assert(refused == nil and tostring(rwhy):find("unable to get local issuer certificate", 1, true) ~= nil,
          tostring(rwhy))
      end
    end
  end)
end
