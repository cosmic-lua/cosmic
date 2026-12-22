--- The roots a request names (`opts.roots`, `opts.ca`) are read into a store once for each set of exact bytes, and
--- each new connection is verified against that store: the same roots again read nothing, and changed roots are a
--- store of their own, never an older one. Over a TLS server of the test's own run that closes every connection.
---
--- Only the checked core counts the stores it reads ([`testing.chosen_reads`]).

local Clock = require("cosmic.clock")
local Failure = require("cosmic.failure")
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
      return { status = 200, close = true, body = tostring(from and from.port) }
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
    assert(got == nil and why:find("not correctly signed by the trusted CA", 1, true) ~= nil, why)
    assert(Fs.write(file, fixture("client-ca.pem") .. fixture("ca.pem")))
    assert(get(base, assert(Fs.read(file))))
    assert(Fs.write(file, fixture("client-ca.pem")))
    got, why = get(base, assert(Fs.read(file)))
    assert(got == nil and why:find("not correctly signed by the trusted CA", 1, true) ~= nil, why)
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
        assert(refused == nil and tostring(rwhy):find("not correctly signed by the trusted CA", 1, true) ~= nil,
          tostring(rwhy))
      end
    end
  end)
end

--- A blob of roots is read whole or not at all: a block that is not a certificate, or one not closed or not base64,
--- after good ones refuses the lot, as does no certificate at all; a certificate given twice is one.
local function test_roots_are_read_whole_or_refused()
  local ca = fixture("ca.pem")
  assert(testing.chosen_store(ca) == 1)
  assert(testing.chosen_store(ca .. ca) == 1)
  assert(testing.chosen_store(ca .. fixture("client-ca.pem")) == 2)
  local tails: {string} = {
    "-----BEGIN CERTIFICATE-----\nnot base64!\n-----END CERTIFICATE-----\n",
    "-----BEGIN CERTIFICATE-----\nMIIB\n",
    (ca:gsub("CERTIFICATE", "TRUSTED CERTIFICATE")),
    (ca:gsub("CERTIFICATE", "X509 CRL")),
  }
  for i, tail in ipairs(tails) do
    assert(testing.chosen_store(ca .. tail) == nil, ("tail %d is refused"):format(i))
  end
  assert(testing.chosen_store("no PEM here\n") == nil)
end

--- An allocation refused while roots are read leaves no store, or the whole one, and none kept that holds less: the
--- same roots asked again, every allocation granted, are all there.
local function test_a_refused_allocation_keeps_no_part_of_the_roots()
  local roots = fixture("ca.pem") .. fixture("client-ca.pem") .. fixture("a.pem")
  local after = 0
  while true do
    local pem = ("walk %d\n"):format(after) .. roots
    testing.fail_allocations(after)
    local ok, count = pcall(testing.chosen_store, pem)
    local refused = testing.allow_allocations()
    assert(not ok or count == nil or count == 3, ("refusing allocation %d gave %s"):format(after, tostring(count)))
    assert(testing.chosen_store(pem) == 3, ("after refusing allocation %d"):format(after))
    if refused == 0 then break end
    after = after + 1
  end
  assert(after > 0, "reading roots allocates")
end

--- A new connection that trusts every root this binary carries gains no more memory at its peak than one that trusts
--- a single CA: the store of all the roots was made once, by the request before.
local function test_a_new_connection_reads_no_roots_again()
  serving(function(base: string)
    local ca = fixture("ca.pem")
    local function peak(roots: string): integer
      assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = roots, ca = ca }))
      -- The server's side of that connection ends after its reply is read: freed past the mark, it would hide as many
      -- bytes of the peak. Each sleep is a turn of the run.
      for _ = 1, 10 do
        assert(Clock.sleep(Clock.ms(5)))
      end
      collectgarbage("collect")
      local _, _ = testing.heap_peak(true)
      assert(Http.get(base, { timeout_ns = Clock.seconds(20), roots = roots, ca = ca }))
      local most, _ = testing.heap_peak()
      return most
    end
    local one, every = peak("none"), peak("mozilla")
    -- About 150 roots read again would add hundreds of KiB; the peak of a connection's two sides is about 115 KiB.
    assert(every < one + 16384, ("a connection trusting every root peaked at %d bytes, one trusting one at %d"):format(every,
      one))
  end)
end

--- A client of [`Tls.client`] reads its roots once too, into a store
--- apart from curl's of the same bytes, and holds a chain to a root
--- that signed itself: a leaf among the roots ends none.
local function test_a_tls_client_reads_the_same_roots_once()
  local ca = fixture("client-ca.pem") .. fixture("ca.pem")
  assert(Tls.client({ roots = "none", ca = ca }))
  local before = testing.chosen_reads()
  for _ = 1, 3 do
    assert(Tls.client({ roots = "none", ca = ca }))
  end
  assert(testing.chosen_reads() == before)
  assert(testing.chosen_store(ca) == 2)
  assert(testing.chosen_reads() == before + 1, "curl's store of the same bytes is its own")
  assert(testing.chosen_store(fixture("b.pem")) == 1)
  serving(function(base: string)
    local port = assert(math.tointeger(tonumber((base:match(":(%d+)")))))
    local function dialed(roots: string): (Net.Conn) | (nil, Failure)
      return Net.connect(Net.tcp("127.0.0.1", port), { timeout_ns = Clock.seconds(20), server_name = "127.0.0.1",
        tls = assert(Tls.client({ roots = "none", ca = roots })) })
    end
    local conn <close> = assert(dialed(ca))
    assert(conn:tls() ~= nil)
    local leaf, why = dialed(fixture("b.pem"))
    assert(leaf == nil and tostring(why):find("certificate", 1, true) ~= nil, tostring(why))
  end)
end
