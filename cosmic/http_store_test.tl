--- cosmic.http's tests of the CA roots the binary's own database
--- carries, apart from cosmic/http_test.tl's so those stand while the
--- tree moves.

local Array = require("cosmic.array")
local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Http = require("cosmic.http")
local Net = require("cosmic.net")
local Store = require("cosmic.store")
local String = require("cosmic.string")
local Test = require("cosmic.test")
local Tls = require("cosmic.tls")

--- `store`: the carried roots are read through [`Store.databases()`].
Test.policy{ loopback = { "127.0.0.1" },
  grants = { { path = "o/cosmic.db", letters = "r" }, { path = "testdata/tls", letters = "r" } } }

--- A TLS 1.2 server's first flight, which a client takes only where it
--- is `classical`, as a script can send it: a
--- ServerHello choosing ECDHE-RSA with AES-256-GCM, then its
--- Certificate message holding `der` alone; `suite`, two bytes, chooses
--- another suite. The client verifies the
--- certificate the moment it reads the message, so nothing more of the
--- handshake is needed to see what it made of it.
local function first_flight(der: string, suite?: string): string
  local function message(kind: integer, body: string): string
    return string.char(kind) .. string.pack(">I3", #body) .. body
  end
  local hello = message(2, "\3\3" .. string.rep("B", 32) .. "\0" .. (suite or "\192\48") .. "\0")
  local certificate = message(11, string.pack(">I3", #der + 3) .. string.pack(">I3", #der) .. der)
  local records = hello .. certificate
  return "\22\3\3" .. string.pack(">I2", #records) .. records
end

--- How AWS-LC refuses a trusted root a server presents as its own
--- certificate: its key usage is a CA's, not a server's. The chain is
--- checked for trust first, so this failure means the root was trusted.
local NO_SERVER <const>: {string} = { "unsupported certificate purpose", "extendedKeyUsage does not allow this use" }

--- How AWS-LC refuses a root the request does not trust, presented
--- alone.
local UNTRUSTED <const>: {string} = { "self signed certificate", "not correctly signed by the trusted CA" }

--- Whether `why` says any of `words`, curl's and [`cosmic.tls`]'s.
local function says(why: any, words: {string}): boolean
  for _, one in ipairs(words) do
    if tostring(why):find(one, 1, true) ~= nil then return true end
  end
  return false
end

--- A root the binary's own database carries (`ca_roots`), as DER.
local function carried_root(label: string): string
  local databases = Store.databases()
  -- The binary carries at least one database; the newest is last.
  local rows = assert(Array.at(databases, #databases):rows(
    "SELECT hex(der) FROM ca_roots WHERE label = ?1", { { text = label } }))
  assert(#rows == 1, label .. " is not among the binary's CA roots")
  return (assert(Codec.unhex(rows[1]:text(1))))
end

--- An https connection is verified against the CA roots the binary's
--- own database carries (core/http.c's `use_roots`): a server
--- presenting one of them is trusted -- and refused only because a root
--- is no server's certificate -- while the same certificate with its
--- signature broken is not.
local function test_an_https_peer_is_verified_against_the_carried_roots()
  local root = carried_root("ISRG Root X1")
  local _, trusted = Http.open("https://cosmic.test/", { timeout_ns = Clock.seconds(60), classical = true, script = { first_flight(root) } })
  assert(says(trusted, NO_SERVER), trusted)
  local broken = root:sub(1, -2) .. string.char(String.byte_at(root, #root) ~ 1)
  local _, refused = Http.open("https://cosmic.test/", { timeout_ns = Clock.seconds(60), classical = true, script = { first_flight(broken) }, roots = "mozilla" })
  assert(says(refused, UNTRUSTED), refused)
  -- Trusting every root the binary carries, the carried roots may be what
  -- is stale: the failure says how to get newer ones.
  assert(tostring(refused):find("`cosmic pack <this program> -o <copy> --refresh cacert`", 1, true), refused)
  assert(not tostring(trusted):find("cosmic pack", 1, true), trusted)
  -- Trusting the minimal roots, as a request does by default, it says
  -- how to trust them all.
  local _, fewer = Http.open("https://cosmic.test/", { timeout_ns = Clock.seconds(60), classical = true, script = { first_flight(broken) } })
  assert(tostring(fewer):find("COSMIC_CA_ROOTS=mozilla", 1, true), fewer)
end

--- Every root this binary carries reads as a certificate; a DER
--- sequence that is none, and bytes that are no DER at all, do not,
--- and say why.
local function test_check_certificate_reads_what_the_binary_trusts()
  local databases = Store.databases()
  local roots = assert(Array.at(databases, #databases):rows("SELECT der, label FROM ca_roots"))
  assert(#roots > 0)
  for _, row in ipairs(roots) do
    local ok, why = Http.check_certificate(row:blob(1))
    assert(ok and why == nil, row:text(2) .. ": " .. tostring(why))
  end
  for _, der in ipairs({ "", "\x30\x03abc", "not der" }) do
    local ok, why = Http.check_certificate(der)
    assert(not ok and tostring(why) ~= "", Codec.hex(der))
  end
end

--- What a request whose server presents `der` makes of it, trusting
--- what `opts` chooses: "trusted" when the chain was trusted and only
--- refused as no server's certificate, else the failure.
local function verdict(der: string, opts: Http.OpenOptions, suite?: string): string
  local response, why = Http.open("https://cosmic.test/",
    { timeout_ns = Clock.seconds(60), classical = true, script = { first_flight(der, suite) }, roots = opts.roots, ca = opts.ca, pin = opts.pin })
  assert(response == nil, "a canned first flight completes no handshake")
  if says(why, NO_SERVER) then
    return "trusted"
  end
  return tostring(why)
end

--- `der` as PEM.
local function pem(der: string): string
  local encoded = Codec.base64(der)
  local lines: mut {string} = { "-----BEGIN CERTIFICATE-----" }
  for at = 1, #encoded, 64 do
    lines[#lines + 1] = encoded:sub(at, at + 63)
  end
  lines[#lines + 1] = "-----END CERTIFICATE-----"
  return table.concat(lines, "\n") .. "\n"
end

--- A root the binary carries that `minimal` leaves out.
local OUTSIDE <const> = "Telia RSA TLS Root CA v3"

--- `roots = "minimal"`, as the default is, trusts the roots of
--- [`Http.minimal_roots`] and not the rest the binary carries, which
--- "mozilla" trusts; a refusal says how to trust them all, not that the
--- binary's roots may be stale.
local function test_minimal_roots_trust_only_their_own()
  local listed = carried_root("ISRG Root X1")
  local outside = carried_root(OUTSIDE)
  assert(verdict(listed, { timeout_ns = Clock.seconds(60), roots = "minimal" }) == "trusted")
  local refused = verdict(outside, { timeout_ns = Clock.seconds(60), roots = "minimal" })
  assert(says(refused, UNTRUSTED), refused)
  assert(refused:find('opts.roots = "mozilla"', 1, true), refused)
  assert(not refused:find("cosmic pack", 1, true), refused)
  assert(verdict(listed, { timeout_ns = Clock.seconds(60) }) == "trusted")
  local default = verdict(outside, { timeout_ns = Clock.seconds(60) })
  assert(says(default, UNTRUSTED), default)
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = "mozilla" }) == "trusted")
end

--- A list of digests trusts exactly the carried roots it names, in
--- either case and with or without the colons Mozilla's bundle prints.
local function test_roots_by_digest_trust_only_those()
  local outside = carried_root(OUTSIDE)
  local hex = Hash.hex_sha256(outside)
  local colons = hex:upper():gsub("(%x%x)", "%1:"):sub(1, -2)
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = { hex } }) == "trusted")
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = { colons } }) == "trusted")
  local refused = verdict(carried_root("ISRG Root X1"), { timeout_ns = Clock.seconds(60), roots = { hex } })
  assert(says(refused, UNTRUSTED), refused)
end

--- `ca` is trusted besides the roots, and alone with `roots = "none"`,
--- as PEM or as DER; "none" with nothing besides trusts nothing, and
--- says so before connecting.
local function test_ca_pins_a_certificate_in_code()
  local outside = carried_root(OUTSIDE)
  local listed = carried_root("ISRG Root X1")
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = "none", ca = pem(outside) }) == "trusted")
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = "none", ca = outside }) == "trusted")
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = "minimal", ca = pem(outside) }) == "trusted")
  local refused = verdict(listed, { timeout_ns = Clock.seconds(60), roots = "none", ca = pem(outside) })
  assert(says(refused, UNTRUSTED), refused)
  local _, nothing = Http.open("https://cosmic.test/", { timeout_ns = Clock.seconds(60), roots = "none" })
  assert(tostring(nothing):find("no CA roots to trust", 1, true), nothing)
  -- An empty list trusts none of the carried roots ($SSL_CERT_FILE's
  -- may still be trusted, or nothing at all).
  local none_listed: {string} = {}
  assert(verdict(outside, { timeout_ns = Clock.seconds(60), roots = none_listed }) ~= "trusted")
end

--- A `ca` the TLS stack cannot read fails the request, naming which.
local function test_an_unreadable_ca_fails_the_request()
  local outside = carried_root(OUTSIDE)
  local cases: {string:string} = {
    ["not a certificate"] = "opts.ca: not an X.509 certificate",
    ["-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n"] = "certificate 1 is not base64",
    [pem(outside) .. "-----BEGIN CERTIFICATE-----\nAAAA\n"] = "certificate 2 is not closed",
    ["-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"] = "holds no certificate",
  }
  for ca, want in pairs(cases) do
    local response, why = Http.open("https://cosmic.test/", { timeout_ns = Clock.seconds(60), ca = ca, script = { "" } })
    assert(response == nil and tostring(why):find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
  end
end

--- Options of the wrong shape raise, naming the option.
local function test_trust_options_of_the_wrong_shape_raise()
  local function raised(opts: Http.OpenOptions): string
    local ok, err = pcall(function() local _, _ = Http.open("https://cosmic.test/", opts) end)
    assert(not ok, "no raise")
    return tostring(err)
  end
  assert(raised({ timeout_ns = Clock.seconds(60), roots = "everything" }):find("opts.roots must be", 1, true))
  assert(raised({ timeout_ns = Clock.seconds(60), roots = { "abc" } }):find("opts.roots[1]", 1, true))
  assert(raised({ timeout_ns = Clock.seconds(60), roots = { string.rep("g", 64) } }):find("opts.roots[1]", 1, true))
  assert(raised({ timeout_ns = Clock.seconds(60), pin = "sha256//short=" }):find("opts.pin[1]", 1, true))
  local no_pins: {string} = {}
  assert(raised({ timeout_ns = Clock.seconds(60), pin = no_pins }):find("opts.pin must hold a pin", 1, true))
end

--- A public key pin is the base64 SHA-256 of the certificate's
--- SubjectPublicKeyInfo: ISRG Root X1's is the one Let's Encrypt
--- publishes, from its DER or its PEM, and a well-formed pin is taken.
local function test_public_key_pin_is_the_spki_hash()
  local root = carried_root("ISRG Root X1")
  local want = "sha256//C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M="
  assert(assert(Http.public_key_pin(root)) == want)
  assert(assert(Http.public_key_pin(pem(root))) == want)
  local none, why = Http.public_key_pin("not a certificate")
  assert(none == nil and tostring(why):find("not an X.509 certificate", 1, true) ~= nil, tostring(why))
  local two, both = Http.public_key_pin(pem(root) .. pem(carried_root(OUTSIDE)))
  assert(two == nil and tostring(both) == "more than one certificate", tostring(both))
  local bad = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
  local torn, after = Http.public_key_pin(pem(root) .. bad)
  assert(torn == nil and tostring(after) == "more than one certificate", tostring(after))
  -- Taken: what fails here is the canned handshake, not the pin's shape;
  -- test_a_pin_the_servers_key_does_not_hash_to_fails_the_request checks
  -- a pin against a real handshake.
  assert(verdict(root, { timeout_ns = Clock.seconds(60), pin = { want, want } }) == "trusted")
end

--- Each of [`Http.minimal_roots`] is a root this binary carries, named
--- once: a bundle that drops one fails here, for whoever moves the
--- bundle to decide what replaces it.
local function test_minimal_roots_are_carried()
  local databases = Store.databases()
  local seen: mut {string:boolean} = {}
  local own = assert(databases[#databases])
  for _, hex in ipairs(Http.minimal_roots()) do
    assert(hex:match("^%x+$") ~= nil and #hex == 64 and hex == hex:lower(), hex)
    assert(seen[hex] == nil, hex .. " is listed twice")
    seen[hex] = true
    local rows = assert(own:rows(
      "SELECT label FROM ca_roots WHERE sha256 = unhex(?1)", { { text = hex } }))
    assert(#rows == 1, hex .. " is not among the binary's CA roots")
  end
  local mine = Http.minimal_roots()
  mine[1] = "changed" -- checked: view_written
  assert(Http.minimal_roots()[1] ~= "changed", "the list is a copy")
end

--- With no COSMIC_CA_ROOTS (a test sees none) and no `cosmic build
--- --roots` behind it, a request that names no roots trusts the minimal
--- ones.
local function test_the_default_roots_are_the_minimal_ones()
  local roots, why = Http.default_roots()
  assert(roots == "minimal" and why == nil, tostring(roots) .. " " .. tostring(why))
end

--- The fixture `name` of testdata/tls.
local function fixture(name: string): string
  return (assert(Fs.read("testdata/tls/" .. name)))
end

--- The DER of the one certificate in the PEM `text`.
local function der_of(text: string): string
  local body = assert(text:match("%-%-%-%-%-BEGIN CERTIFICATE%-%-%-%-%-(.-)%-%-%-%-%-END CERTIFICATE%-%-%-%-%-"))
  return (assert(Codec.unbase64((body:gsub("%s", "")))))
end

--- What a request to a TLS server of this run that presents b.pem, a
--- real leaf for 127.0.0.1 signed by ca.pem, makes of it, trusting
--- `ca` alone (`roots = "none"`), and its key pinned to `pin` when one
--- is given: the response's status, or nil and why.
local function served(ca: string, pin?: {string}): (integer?, string)
  local status: integer? = nil
  local why = "the server never got ready"
  assert(Net.serve{
    listeners = { Net.tcp("127.0.0.1", 0) },
    tls = Tls.certs(Tls.static({ { cert = fixture("b.pem"), key = fixture("b.key") } })),
    on_error = function(_: string) end,
    serve = function(conn: Net.Conn)
      if not conn:handshake() then return end
      local seen = ""
      while not seen:find("\r\n\r\n", 1, true) do
        local chunk, _ = conn:read()
        if chunk == nil or chunk == false then return end
        seen = seen .. chunk
      end
      local _, _ = conn:write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
    end,
    on_ready = function(addresses: {Net.Address}, server: Net.Server)
      local ok, raised: boolean, any = pcall(function()
        local port = assert(Array.at(addresses, 1).port)
        local got, trouble = Http.get("https://127.0.0.1:" .. tostring(port) .. "/",
          { timeout_ns = Clock.seconds(20), roots = "none", ca = ca, pin = pin })
        if got ~= nil then status, why = got.status, "" else why = tostring(trouble) end
      end)
      server:stop()
      assert(ok, tostring(raised))
    end,
  })
  return status, why
end

--- A pin is checked against the key the server presents in a full
--- handshake: b.pem's own pin completes the request, and a pin of
--- another key (ca.pem's, which signed b.pem) fails it, though the chain
--- is trusted; a list holding b.pem's pin among others completes it.
local function test_a_pin_the_servers_key_does_not_hash_to_fails_the_request()
  local ca = fixture("ca.pem")
  local own = assert(Http.public_key_pin(fixture("b.pem")))
  local other = assert(Http.public_key_pin(ca))
  local status, why = served(ca, { own })
  assert(status == 204, why)
  local refused_status, refused = served(ca, { other })
  assert(refused_status == nil and says(refused, { "does not match pinned public key", "none of the pinned ones" }), refused)
  local either, either_why = served(ca, { other, own })
  assert(either == 204, either_why)
end

--- A positive control for the canned first flights above, which infer
--- trust from what AWS-LC refuses after its trust check: a real chain,
--- a leaf for the host signed by a root the request trusts, completes
--- its verification and the request; trusting another root, it is
--- refused, its issuer unknown. The inference agrees on the same
--- roots: the trusted root, presented as a leaf in a canned flight, reads
--- as trusted, and under the other root reads as untrusted. Were AWS-LC
--- to reorder its checks, the canned verdicts would diverge from the
--- real server's results, and this test fails.
local function test_a_real_leaf_completes_its_verification()
  local ca, other = fixture("ca.pem"), fixture("client-ca.pem")
  local status, why = served(ca)
  assert(status == 204, why)
  local refused_status, refused = served(other)
  assert(refused_status == nil and says(refused, { "unable to get local issuer certificate", "not correctly signed by the trusted CA" }), refused)
  -- A flight's suite must fit the key of the certificate it presents:
  -- ca.pem's is P-256, so ECDHE-ECDSA.
  local ecdsa = "\192\44"
  local trusted = verdict(der_of(ca), { timeout_ns = Clock.seconds(60), roots = "none", ca = ca }, ecdsa)
  assert(trusted == "trusted", trusted)
  local untrusted = verdict(der_of(ca), { timeout_ns = Clock.seconds(60), roots = "none", ca = other }, ecdsa)
  assert(says(untrusted, UNTRUSTED), untrusted)
end
