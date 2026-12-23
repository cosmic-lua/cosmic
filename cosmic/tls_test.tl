--- [`cosmic.tls`] without a socket: what a leaf says of itself, what a
--- load takes and refuses, and how [`Tls.Certs.keep`] renews and
--- retries. The fixtures are testdata/tls's; its README says how they
--- were made.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Failure = require("cosmic.failure")
local Poll = require("cosmic.poll")
local Tls = require("cosmic.tls")
local Test = require("cosmic.test")
local TlsFixture = require("internal.build.tls_fixture")

Test.policy{ grants = { { path = "testdata/tls", letters = "r" } } }

local function test_a_leaf_names_its_hosts_and_its_dates()
  local leaf = assert(Tls.leaf(TlsFixture.read("a.pem")))
  assert(#leaf.names == 2 and leaf.names[1] == "localhost" and leaf.names[2] == "*.a.test",
    table.concat(leaf.names, ","))
  assert(leaf.not_before_ns == 1767225600 * 1000000000, tostring(leaf.not_before_ns))
  assert(leaf.not_after_ns == 4922899200 * 1000000000, tostring(leaf.not_after_ns))
  -- An IP address among the names is no DNS name.
  local b = assert(Tls.leaf(TlsFixture.read("b.pem")))
  assert(#b.names == 1 and b.names[1] == "b.test")
  local none, why = Tls.leaf("not a certificate")
  assert(none == nil and tostring(why):find("^tls: the certificate: ") ~= nil, why)
end

--- A certificate that ends in 2300, past the last nanosecond an integer holds.
local ENDS_IN_2300 <const> = [[
-----BEGIN CERTIFICATE-----
MIIBhDCCASugAwIBAgIUTBimOxGnDOM8DRl/Bv564LeGNzcwCgYIKoZIzj0EAwIw
DDEKMAgGA1UEAwwBeDAgFw0yNjEyMjMyMDIzMzdaGA8yMzAwMTAwODIwMjMzN1ow
DDEKMAgGA1UEAwwBeDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABMSMhJKGxnZu
f6pQDWFg7QASaJ1tnWB0b0BGqFhM3bqhRGiNumia3MCabB2hCK+j3D7ygBr9idOQ
4V2swPXtPQejaTBnMB0GA1UdDgQWBBSchCC3x5NDzx/sbOunUDkLz04pezAfBgNV
HSMEGDAWgBSchCC3x5NDzx/sbOunUDkLz04pezAPBgNVHRMBAf8EBTADAQH/MBQG
A1UdEQQNMAuCCWxvY2FsaG9zdDAKBggqhkjOPQQDAgNHADBEAiATLxlVAG1hPI1m
+04xI/hVeRhUD7F6bpE6CWjdwKso6gIgANoH3WJMfwNTnrmwjpwsYkrHDCwGx8jE
gvyECkDBPe0=
-----END CERTIFICATE-----
]]

local function test_a_date_past_what_nanoseconds_hold_is_the_last_they_do()
  local leaf = assert(Tls.leaf(ENDS_IN_2300))
  assert(leaf.not_after_ns == 9223372036 * 1000000000, tostring(leaf.not_after_ns))
end

--- A certificate is read as the trust store reads one: one whose DER has bytes after it is refused, where
--- AWS-LC's own PEM reading took it.
local function test_a_certificate_with_bytes_after_it_is_refused()
  local pem = TlsFixture.read("a.pem")
  local body = assert(pem:match("%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-\n(.-)%-%-%-%-%-END CERTIFICATE%-%-%-%-%-"))
  local der = assert(Codec.unbase64_lines(body))
  local function as_pem(bytes: string): string
    local lines: mut {string} = { "-----BEGIN CERTIFICATE-----" }
    local text = Codec.base64(bytes)
    for at = 1, #text, 64 do
      lines[#lines + 1] = text:sub(at, at + 63)
    end
    lines[#lines + 1] = "-----END CERTIFICATE-----"
    return table.concat(lines, "\n") .. "\n"
  end
  assert(Tls.leaf(as_pem(der)), "the certificate itself reads")
  local none, why = Tls.leaf(as_pem(der .. "\0"))
  assert(none == nil and tostring(why):find("^tls: the certificate: ") ~= nil, tostring(why))
  -- A DNS name that holds a NUL is read whole, not cut short at the NUL. The read checks no signature,
  -- so the name is changed in place, at the same length.
  local at = assert(der:find("\x82\x09localhost", 1, true), "a.pem's dNSName localhost")
  local nul = der:sub(1, at + 1) .. "good\0evil" .. der:sub(at + 11)
  local name = assert(Tls.leaf(as_pem(nul))).names[1]
  assert(name == "good\0evil", (tostring(name):gsub("%z", "\\0")))
end

local function test_a_load_serves_the_pairs_and_says_when_they_renew()
  local certs = Tls.certs(Tls.static({
    TlsFixture.pair("a"),
    TlsFixture.pair("b"),
  }), { alpn = { "http/1.1" } })
  assert(certs:config() == nil and certs:renews_at() == nil and #certs:leaves() == 0)
  assert(certs:load())
  assert(certs:config() ~= nil and #certs:leaves() == 2)
  -- A third of the hundred years before the end.
  local life = (4922899200 - 1767225600) * 1000000000
  assert(certs:renews_at() == 4922899200 * 1000000000 - life // 3, tostring(certs:renews_at()))
end

local function test_a_load_refuses_what_cannot_be_served_and_keeps_what_it_had()
  local a: Tls.Pair = TlsFixture.pair("a")
  local given: {Tls.Pair} = { a }
  local certs = Tls.certs(function(_?: integer): ({Tls.Pair}) | (nil, Failure) return given end)
  assert(certs:load())
  local served = certs:config()
  local cases: {{string: {Tls.Pair}}} = {
    { ["no pair"] = {} },
    { ["is not the certificate's"] = { { cert = TlsFixture.read("a.pem"), key = TlsFixture.read("b.key") } } },
    { ["pair 1's key"] = { { cert = TlsFixture.read("a.pem"), key = "not a key" } } },
    -- Refused, not asked a password for.
    { ["pair 1's key"] = { { cert = TlsFixture.read("a.pem"), key = TlsFixture.read("a-encrypted.key") } } },
    { ["tls: pair 2: tls: the certificate"] = { a, { cert = "not a certificate", key = TlsFixture.read("a.key") } } },
    { ["has expired"] = { { cert = TlsFixture.read("c.pem"), key = TlsFixture.read("a.key") } } },
    { ["is not valid yet"] = { { cert = TlsFixture.read("e.pem"), key = TlsFixture.read("a.key") } } },
  }
  for _, case in ipairs(cases) do
    for want, pairs_given in pairs(case) do
      given = pairs_given
      local ok, why = certs:load()
      assert(not ok and tostring(why):find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
      assert(certs:config() == served, want .. ": the pairs before are served still")
    end
  end
  local raising = Tls.certs(function(_?: integer): ({Tls.Pair}) | (nil, Failure)
    error("no daemon")
  end)
  local ok, why = raising:load()
  assert(not ok and tostring(why):find("^tls: the source raised: .*no daemon") ~= nil, why)
end

--- A leaf that starts within 5 minutes of the clock loads, for a server
--- whose clock runs behind the CA's; one that starts later is refused.
local function test_a_load_takes_a_leaf_that_starts_within_five_minutes()
  local certs = Tls.certs(Tls.static({ TlsFixture.pair("a") }))
  local starts = 1767225600 * 1000000000
  certs.now_ns = function(): integer return starts - Clock.minutes(5) - 1 end
  local ok, why = certs:load()
  assert(not ok and tostring(why):find("is not valid yet", 1, true) ~= nil, why)
  certs.now_ns = function(): integer return starts - Clock.minutes(5) end
  assert(certs:load())
end

local function test_certs_refuses_options_out_of_range()
  local source = Tls.static({})
  Test.raises(function() Tls.certs(source, { alpn = { "" } }) end, "1 to 255 bytes")
  Test.raises(function()
    Tls.certs(source, { alpn = { "a", "b", "c", "d", "e", "f", "g", "h", "i" } })
  end, "at most 8")
  Test.raises(function() Tls.certs(source, { retry_ns = 0 }) end, "retry_ns")
  local ok, why = Tls.certs(source):load()
  assert(not ok and tostring(why) == "tls: static holds no pair", why)
end

--- `keep` loads at once where nothing is loaded, retries a failure
--- after `retry_ns`, doubling it, reports each, and ends once
--- `stopping` says so.
local function test_keep_loads_retries_and_stops()
  local a: Tls.Pair = TlsFixture.pair("a")
  local calls = 0
  local asked: mut {integer} = {}
  local certs = Tls.certs(function(min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
    calls = calls + 1
    asked[#asked + 1] = min_validity_ns or -1
    if calls <= 2 then return nil, Failure.new("not yet " .. tostring(calls)) end
    return { a }
  end, { retry_ns = Clock.ms(1) })
  local reports: mut {string} = {}
  local started = Clock.monotonic_ns()
  Poll.run(function()
    local keeper = Poll.spawn(function()
      certs:keep(function(trouble: string) reports[#reports + 1] = trouble end,
        function(): boolean return certs:config() ~= nil end)
    end)
    local joined, _ = keeper:join(Clock.seconds(10))
    assert(joined, "keep ends once stopping says so")
  end)
  assert(calls == 3 and certs:config() ~= nil, tostring(calls))
  assert(#reports == 2 and reports[1] == "not yet 1" and reports[2] == "not yet 2", table.concat(reports, "; "))
  -- Nothing was loaded before, so nothing bounds the first asks.
  assert(asked[1] == -1 and asked[3] == -1)
  -- One millisecond, then two.
  assert(Clock.monotonic_ns() - started >= Clock.ms(3))
end

--- The pairs of a source that lacks others are served at once; `keep`
--- reports why it does and asks again, waiting longer each time, long
--- before they are due and also after a load that fails, until the
--- source lacks none.
local function test_keep_asks_again_for_pairs_a_source_lacks()
  local a: Tls.Pair = TlsFixture.pair("a")
  local calls = 0
  local certs = Tls.certs(function(min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
    calls = calls + 1
    assert(min_validity_ns == nil, "no leaf is due, so none is asked to last longer")
    if calls == 2 then return nil, Failure.new("no answer") end
    return { a }
  end, {
    retry_ns = Clock.ms(1),
    lacking = function(): string?
      return if calls <= 3 then "no b " .. tostring(calls) else nil end
    end,
  })
  local loaded, why = certs:load()
  assert(loaded and certs:config() ~= nil, why)
  local reports: mut {string} = {}
  local started = Clock.monotonic_ns()
  Poll.run(function()
    local keeper = Poll.spawn(function()
      certs:keep(function(trouble: string) reports[#reports + 1] = trouble end,
        function(): boolean return calls == 4 end)
    end)
    local joined, _ = keeper:join(Clock.seconds(10))
    assert(joined, "keep ends once stopping says so")
  end)
  assert(calls == 4, tostring(calls))
  assert(table.concat(reports, "; ") == "no b 1; no answer; no b 1; no b 3", table.concat(reports, "; "))
  -- One millisecond, then two, then four.
  assert(Clock.monotonic_ns() - started >= Clock.ms(7))
end

--- A renewal asks for leaves valid for half the life of those held, and
--- `keep` ends where its wait is cancelled.
local function test_a_renewal_asks_for_half_the_life_and_a_cancel_ends_keep()
  local a: Tls.Pair = TlsFixture.pair("a")
  local asked: mut {integer} = {}
  local certs = Tls.certs(function(min_validity_ns?: integer): ({Tls.Pair}) | (nil, Failure)
    asked[#asked + 1] = min_validity_ns or -1
    return { a }
  end)
  assert(certs:load())
  -- Due now: as though a third of the life were left.
  certs.due_ns = 0
  local reports: mut {string} = {}
  Poll.run(function()
    local keeper = Poll.spawn(function()
      certs:keep(function(trouble: string) reports[#reports + 1] = trouble end, function(): boolean
        return false
      end)
    end)
    -- The renewal happens before the first wait; the next is years away.
    local _, _ = Clock.sleep(Clock.ms(10))
    keeper:cancel()
    local joined, _ = keeper:join(Clock.seconds(10))
    assert(joined, "a cancelled wait ends keep")
  end)
  local life = (4922899200 - 1767225600) * 1000000000
  assert(#asked == 2 and asked[2] == life // 2, tostring(asked[2]))
  assert(#reports == 0, table.concat(reports, "; "))
end

--- A configuration no session holds is freed by the collector, and the
--- pairs loaded after it are served.
local function test_a_replaced_configuration_is_collected()
  local certs = Tls.certs(Tls.static({ TlsFixture.pair("a") }))
  assert(certs:load())
  local before = collectgarbage("count")
  for _ = 1, 20 do
    assert(certs:load())
  end
  collectgarbage("collect")
  collectgarbage("collect")
  -- Twenty configurations held would be more than this.
  assert(collectgarbage("count") - before < 64, "the replaced configurations were collected")
  assert(certs:config() ~= nil)
end

--- A client's session to an IP address, that trusts the self-issued `d.pem`
--- (for `localhost` alone) as a root, is refused the server's `d.pem`: it
--- names no address, whether a read, a write or the handshake drives
--- the handshake. The two ends talk over a socket pair in this one
--- thread, each a step at a time.
local function test_a_self_issued_root_that_names_no_address_is_refused_by_a_read_too()
  local raw = require("internal.cosmic.tls")
  local process = require("internal.cosmic.process")
  local sys = require("cosmic.sys")
  local pair: Tls.Pair = { cert = TlsFixture.read("d.pem"), key = TlsFixture.read("a.key") }
  local served = assert(raw.config({ pair }))
  local trusting = assert(raw.client(TlsFixture.read("d.pem")))
  for _, first in ipairs({ "read", "write", "handshake" }) do
    local ends = assert(process.stream_pair())
    local near, far = assert(ends[1]), assert(ends[2])
    assert(sys.set_nonblocking(near, true))
    assert(sys.set_nonblocking(far, true))
    local server <close> = assert(raw.session(served, near))
    local client <close> = assert(raw.session(trusting, far, "127.0.0.1"))
    local why, stop = "", raw.READ
    for _ = 1, 100 do
      local _, _, _ = server:handshake()
      if first == "read" then
        local got, said, stopped = client:read(1)
        if not got then why, stop = said, stopped end
      elseif first == "write" then
        local got, said, stopped = client:write("x", 1)
        if not got then why, stop = said, stopped end
      else
        local got, said, stopped = client:handshake()
        if not got then why, stop = said, stopped end
      end
      if stop == raw.FAILED then break end
    end
    assert(stop == raw.FAILED and why:find("does not match the address asked for", 1, true) ~= nil, first .. ": " .. why)
    assert(sys.close(near))
    assert(sys.close(far))
  end
end
