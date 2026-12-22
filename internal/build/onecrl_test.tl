--- Mozilla's OneCRL changeset as the rows of `ca_revoked`
--- ([`internal.build.onecrl`]), and the tree's own snapshot of it.

local Codec = require("cosmic.codec")
local Fs = require("cosmic.fs")
local Hash = require("cosmic.hash")
local Sqlite = require("cosmic.sqlite")
local Test = require("cosmic.test")
local Time = require("cosmic.time")
local onecrl = require("internal.build.onecrl")
local schema = require("internal.build.schema")

--- The tree's snapshot, its signer's chain and its PIN.
Test.policy{ grants = { { path = "vendor/onecrl/onecrl.json", letters = "r" },
  { path = "vendor/onecrl/onecrl.chain", letters = "r" }, { path = "vendor/onecrl/PIN", letters = "r" } } }

--- An empty database of the shipped shape.
local function database(): Sqlite.Handle
  local db = assert(schema.hold(assert(Sqlite.memory())))
  return db
end

--- A changeset holding `changes`, each a JSON object's text, as the feed
--- writes one.
local function changeset(changes: {string}): string
  return '{"metadata":{"sort":"-last_modified","bucket":"security-state"},"timestamp":1792622041776,' ..
    '"changes":[' .. table.concat(changes, ",") .. ']}'
end

--- Base64 of `text`.
local function b64(text: string): string
  return Codec.base64(text)
end

--- A change by issuer and serial number, by subject and key, and one
--- disabled: the first two revoke, as their decoded bytes, and the last
--- nothing; the timestamp is the state's.
local function test_a_changeset_gives_what_it_revokes()
  local hash = string.rep("\7", 32)
  local text = changeset({
    '{"id":"a","enabled":true,"issuerName":"' .. b64("an issuer") .. '","serialNumber":"' .. b64("\0\1") .. '"}',
    '{"id":"b","subject":"' .. b64("a subject") .. '","pubKeyHash":"' .. b64(hash) .. '","enabled":true}',
    '{"id":"c","enabled":false,"issuerName":"' .. b64("gone") .. '","serialNumber":"' .. b64("\2") .. '"}',
  })
  local found = assert(onecrl.parse(text))
  assert(#found == 2, tostring(#found))
  local serial, key = assert(found[1]), assert(found[2])
  assert(serial.kind == "serial" and serial.name == "an issuer" and serial.value == "\0\1")
  assert(key.kind == "key" and key.name == "a subject" and key.value == hash)
  assert(onecrl.timestamp(text) == "1792622041776")
end

--- The state's timestamp is its top-level member in any order: the feed
--- moved it from after `metadata` to the front. A nested one, or one that
--- is no integer, is none.
local function test_a_changeset_timestamp_is_read_from_any_member_order()
  assert(onecrl.timestamp('{"timestamp":1794348206673,"metadata":{},"changes":[{"timestamp":2}]}') ==
      "1794348206673")
  assert(onecrl.timestamp('{"metadata":{"timestamp":1},"changes":[]}') == nil)
  assert(onecrl.timestamp('{"timestamp":"7","changes":[]}') == nil)
  assert(onecrl.timestamp("not json") == nil)
end

--- A change that names neither pair whole, or a key hash that is not a
--- SHA-256, or text that is no changeset, is refused, saying why.
local function test_a_changeset_it_cannot_mean_is_refused()
  local cases: {string:string} = {
    [changeset({ '{"issuerName":"' .. b64("x") .. '"}' })] = "change 1 names neither",
    [changeset({ '{"subject":"' .. b64("x") .. '","pubKeyHash":"' .. b64("short") .. '"}' })] = "change 1 names neither",
    ["[]"] = "not a OneCRL changeset",
    -- a field of another kind is refused, not read as missing: the feed would otherwise revoke less without a word
    [changeset({ '{"issuerName":5,"serialNumber":"AA=="}' })] = "$.changes[0].issuerName: want string, got integer",
    [changeset({ '{"enabled":"false","issuerName":"AA==","serialNumber":"AA=="}' })] =
      "$.changes[0].enabled: want boolean, got string",
    [changeset({ '5' })] = "$.changes[0]: json: expected a JSON object, got number",
  }
  for text, want in pairs(cases) do
    local found, why = onecrl.parse(text)
    assert(found == nil and why:find(want, 1, true) ~= nil, want .. ": " .. tostring(why))
  end
end

--- A change marked deleted is no part of what a changeset's signature
--- signs ([`onecrl.signed_message`]), so it revokes nothing, whatever it
--- names: a changeset that checks revokes what Mozilla signed and no more.
local function test_a_deleted_change_revokes_nothing()
  local kept = '{"id":"a","issuerName":"' .. b64("an issuer") .. '","serialNumber":"' .. b64("\1") .. '"}'
  local deleted = '{"id":"b","deleted":true,"issuerName":"' .. b64("unsigned") .. '","serialNumber":"' ..
    b64("\9") .. '"}'
  local plain, with_deleted = changeset({ kept }), changeset({ kept, deleted })
  assert(onecrl.signed_message(with_deleted) == onecrl.signed_message(plain))
  local found = assert(onecrl.parse(with_deleted))
  assert(#found == 1, tostring(#found))
  assert(assert(found[1]).name == "an issuer")
  -- `false` is a change like any other, in both.
  local undeleted = changeset({ kept, (deleted:gsub("true", "false")) })
  assert(onecrl.signed_message(undeleted) ~= onecrl.signed_message(plain))
  assert(#assert(onecrl.parse(undeleted)) == 2)
  -- A tombstone names neither pair, and is no change to refuse.
  local tombstone = assert(onecrl.parse(changeset({ kept, '{"id":"c","deleted":true,"last_modified":25}' })))
  assert(#tombstone == 1, tostring(#tombstone))
end

--- Each distinct entry is one row, in the order of its bytes, so the same
--- entries make the same table.
local function test_entries_become_rows_once_each_in_order()
  local db = database()
  assert(onecrl.put(db, "", {
    { kind = "serial", name = "b", value = "\1" },
    { kind = "key", name = "a", value = string.rep("\7", 32) },
    { kind = "serial", name = "b", value = "\1" },
  }))
  local rows = assert(db:rows("SELECT kind, hex(name), hex(value) FROM ca_revoked ORDER BY rowid"))
  assert(db:close())
  assert(#rows == 2, tostring(#rows))
  assert(assert(rows[1]):text(1) == "key" and assert(rows[2]):text(1) == "serial")
end

--- The tree's snapshot revokes EM DV TLS CA - G3B, the eMudhra
--- intermediate whose misissuance had Mozilla remove the emSign roots in
--- 2026, by its subject and key: every copy, the one Comodo's AAA
--- Certificate Services cross-signed too.
local function test_the_snapshot_revokes_the_emsign_intermediate()
  local text = assert(Fs.read("vendor/onecrl/onecrl.json"))
  local found = assert(onecrl.parse(text))
  assert(#found > 1000, tostring(#found))
  local subject = assert(Codec.unbase64(
    "MD8xCzAJBgNVBAYTAk5MMRMwEQYDVQQKDAplTXVkaHJhIEJWMRswGQYDVQQDDBJFTSBEViBUTFMgQ0EgLSBHM0I="))
  local hash = assert(Codec.unbase64("6+1kdcLC2A/LGZ8/6N1uazzmC3frFdTkLD3sDG9bUQU="))
  local met = false
  for _, one in ipairs(found) do
    if one.kind == "key" and one.name == subject and one.value == hash then
      met = true
    end
  end
  assert(met, "G3B is not among what the snapshot revokes")
end

-- A P-384 content-signing chain made with Python's cryptography for these
-- tests, valid 2025 to 2045: a root, an intermediate, and a leaf for
-- onecrl.content-signature.mozilla.org and code signing alone.
local test_root <const> = [[
-----BEGIN CERTIFICATE-----
MIIBrzCCATWgAwIBAgIBATAKBggqhkjOPQQDAzAkMSIwIAYDVQQDDBl0ZXN0IGNv
bnRlbnQgc2lnbmluZyByb290MB4XDTI1MDEwMTAwMDAwMFoXDTQ1MDEwMTAwMDAw
MFowJDEiMCAGA1UEAwwZdGVzdCBjb250ZW50IHNpZ25pbmcgcm9vdDB2MBAGByqG
SM49AgEGBSuBBAAiA2IABO+4X+HjQWp8oncXLX82Uw/UqKNcf0bUKQMS5rcMgMGh
swzga/FnIxKz5lrEOB0WCloJ9fuUzCamyG0F4+I50qpPoTPB6jZvvq5EM0IVaHk7
WRwoPRoK3+mSooBsPdBrS6M7MDkwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8E
BAMCAQYwFgYDVR0lAQH/BAwwCgYIKwYBBQUHAwMwCgYIKoZIzj0EAwMDaAAwZQIx
APiVB8YlPymE6Bw7pgAJOhbqScTI+zNf3w5hg1w3LOaObeaaD5x+bdz6z3dZqhve
pwIwGE61E0VZxcLglWv4E7EUtzzXEe3gxPDBpMHK890UWpLbkvrGYbljDHSvnaTC
laiF
-----END CERTIFICATE-----
]]
local test_intermediate <const> = [[
-----BEGIN CERTIFICATE-----
MIIBtzCCAT2gAwIBAgIBAjAKBggqhkjOPQQDAzAkMSIwIAYDVQQDDBl0ZXN0IGNv
bnRlbnQgc2lnbmluZyByb290MB4XDTI1MDEwMTAwMDAwMFoXDTQ1MDEwMTAwMDAw
MFowLDEqMCgGA1UEAwwhdGVzdCBjb250ZW50IHNpZ25pbmcgaW50ZXJtZWRpYXRl
MHYwEAYHKoZIzj0CAQYFK4EEACIDYgAEOUyzurUfTOmQ8TVyyUEbpdp0PUVMvHax
JGbXBeZHxX1Itp9F2PzKyCl6R1oLMGOC9Nc9jezI0a/LdsJq68y+ddVx+FBqptDm
K0X23n7PjAVOMI+CEgI4qvqCEyZZEAxeozswOTAPBgNVHRMBAf8EBTADAQH/MA4G
A1UdDwEB/wQEAwIBBjAWBgNVHSUBAf8EDDAKBggrBgEFBQcDAzAKBggqhkjOPQQD
AwNoADBlAjATx/Ztm8DN09TNb4WD/jyTrGGY7tdyhaUIwMYmN56dTUnNqpr/dzPH
i3g0Oj2YH+kCMQDHQ++pO3j2Vbohb0xLmGq5WYUVzjd7eXxU6o01/5owNq/E0xqS
vWYym6RUV59LHSA=
-----END CERTIFICATE-----
]]
local test_leaf <const> = [[
-----BEGIN CERTIFICATE-----
MIIB3zCCAWWgAwIBAgIBAzAKBggqhkjOPQQDAzAsMSowKAYDVQQDDCF0ZXN0IGNv
bnRlbnQgc2lnbmluZyBpbnRlcm1lZGlhdGUwHhcNMjUwMTAxMDAwMDAwWhcNNDUw
MTAxMDAwMDAwWjAvMS0wKwYDVQQDDCRvbmVjcmwuY29udGVudC1zaWduYXR1cmUu
bW96aWxsYS5vcmcwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAAQb7CtAveMk0ZbvRNv7
WiWwu4+lLWK2GxTYRPBJrC5HjboJz8PWqloXeTmKImFwcFw4yzkZK/5OW/OT/4n2
B5+A8FoT84i1GD6ZBhsPaQFjm3Tgr6Un7mrxcrFB/jAFKWijWDBWMC8GA1UdEQQo
MCaCJG9uZWNybC5jb250ZW50LXNpZ25hdHVyZS5tb3ppbGxhLm9yZzATBgNVHSUE
DDAKBggrBgEFBQcDAzAOBgNVHQ8BAf8EBAMCB4AwCgYIKoZIzj0EAwMDaAAwZQIw
bwzPTqXLhbKycKuYuDlKdLC2nDTxNX1mqWXo9jyn9JZBQtRNrK2CRQj8mNgH1Q/U
AjEApmyzUeq5sl5BldijRkWrXHsNLShNZL3aPS3w4CdmTNzZVpyYeItvWSL5vZ4m
T0lp
-----END CERTIFICATE-----
]]

--- The leaf's signature (base64url R and S) of the message
--- [`test_a_changeset_signs_its_canonical_records`] names.
local test_signature <const> = "yyvyuvtLVVETcpp_5AeNfNpZCdOkrvSg4NrMw-cgsCRbsEs1Hli1k4zGVdBi5ToVa2_226LpMMxv5Dt_36X2BjZw610YmGfuSHlhl5JtZhidEbBrwArJJjSJyGG_UJPd"

--- The chain an x5u serves: the leaf first, then the intermediate.
local test_chain <const> = test_leaf .. test_intermediate

--- 2026-06-01, inside the test chain's validity.
local function june_2026(): integer
  return assert(Time.parse_rfc3339("2026-06-01T00:00:00Z"))
end

--- A changeset of a deleted change and two others, out of id order and
--- with their members out of order, signed as `mode` with `signature`.
local function signed(signature: string, mode?: string): string
  return '{"timestamp":30,"metadata":{"signature":{"mode":"' .. (mode or "p384ecdsa") .. '",' ..
    '"x5u":"https://content-signature-2.cdn.mozilla.net/g/chains/test.pem","signature":"' .. signature ..
    '"}},"changes":[' ..
    '{"serialNumber":"AQ==","last_modified":20,"issuerName":"MA==","id":"b","enabled":true},' ..
    '{"id":"c","deleted":true,"last_modified":25},' ..
    '{"subject":"MA==","pubKeyHash":"q83vEjRWeJA=","id":"a","last_modified":10,"details":{"why":"\u{e9}"}}]}'
end

--- What a changeset's signature signs: its changes that are not deleted,
--- sorted by id, members sorted, every character past U+007E escaped in
--- lowercase hex, with the state's timestamp as a string.
local function test_a_changeset_signs_its_canonical_records()
  local message = assert(onecrl.signed_message(signed(test_signature)))
  assert(message == "Content-Signature:\0" .. [=[{"data":[{"details":{"why":"\u00e9"},"id":"a","last_modified":10,"pubKeyHash":"q83vEjRWeJA=","subject":"MA=="},{"enabled":true,"id":"b","issuerName":"MA==","last_modified":20,"serialNumber":"AQ=="}],"last_modified":"30"}]=], message)
end

--- U+007F and a character past U+FFFF are escaped too, the latter as a
--- surrogate pair, as Firefox writes them; a null stays.
local function test_a_signed_message_escapes_as_firefox_does()
  local text = '{"timestamp":1,"changes":[{"id":"x","why":"\u{7f}~\u{1f600}","gone":null,"e":{},"f":[],"n":1.0}]}'
  local message = assert(onecrl.signed_message(text))
  local want = 'Content-Signature:\0{"data":[{"e":{},"f":[],"gone":null,"id":"x","n":1,"why":"\\u007f~\\ud83d\\ude00"}],' ..
    '"last_modified":"1"}'
  assert(message == want, message)
end

--- A changeset whose change names no id, or one id twice, has no signed
--- form.
local function test_a_changeset_without_unique_ids_signs_nothing()
  local _, no_id = onecrl.signed_message('{"timestamp":1,"changes":[{"enabled":true}]}')
  assert(no_id:find("%$.changes%[0%].id"), no_id)
  local _, twice = onecrl.signed_message('{"timestamp":1,"changes":[{"id":"a"},{"id":"a","deleted":true}]}')
  assert(twice:find('"a" is named twice', 1, true), twice)
  local _, wide = onecrl.signed_message('{"timestamp":1,"changes":[{"id":"\u{e9}"}]}')
  assert(wide:find("not ASCII", 1, true), wide)
  local _, no_time = onecrl.signed_message('{"changes":[]}')
  assert(no_time:find("timestamp", 1, true), no_time)
end

--- A changeset signed by a leaf that chains to the root checks; under
--- Mozilla's own root, which signed no part of the test chain, it does not.
local function test_a_signed_changeset_checks_under_its_chain()
  local text = signed(test_signature)
  assert(onecrl.check(text, test_chain, { root = test_root, at_ns = june_2026() }))
  local _, why = onecrl.check(text, test_chain, { at_ns = june_2026() })
  assert(tostring(why):find("signer's chain", 1, true), tostring(why))
end

--- An edited change, a signature of another mode or with a flipped bit,
--- a chain without its intermediate, and a time past the chain's
--- validity are each refused.
local function test_a_changeset_that_does_not_match_is_refused()
  local opts: onecrl.CheckOptions = { root = test_root, at_ns = june_2026() }
  local edited = signed(test_signature):gsub('"AQ=="', '"Ag=="')
  local _, edited_why = onecrl.check(edited, test_chain, opts)
  assert(tostring(edited_why):find("does not verify", 1, true), tostring(edited_why))
  local _, mode_why = onecrl.check(signed(test_signature, "rs256"), test_chain, opts)
  assert(tostring(mode_why):find("p384ecdsa", 1, true), tostring(mode_why))
  local raw = assert(Codec.unbase64url(test_signature))
  local flipped = Codec.base64url(string.char(raw:byte(1)! ~ 1) .. raw:sub(2))
  local _, flipped_why = onecrl.check(signed(flipped), test_chain, opts)
  assert(tostring(flipped_why):find("does not verify", 1, true), tostring(flipped_why))
  local s_flipped = Codec.base64url(raw:sub(1, 95) .. string.char(raw:byte(96)! ~ 1))
  local _, s_why = onecrl.check(signed(s_flipped), test_chain, opts)
  assert(tostring(s_why):find("does not verify", 1, true), tostring(s_why))
  local _, long_why = onecrl.check(signed(test_signature), string.rep(test_intermediate, 17), opts)
  assert(tostring(long_why):find("longer than 16", 1, true), tostring(long_why))
  local _, short_why = onecrl.check(signed(test_signature:sub(1, 64)), test_chain, opts)
  assert(tostring(short_why):find("96 bytes", 1, true), tostring(short_why))
  local _, alone_why = onecrl.check(signed(test_signature), test_leaf, opts)
  assert(tostring(alone_why):find("signer's chain", 1, true), tostring(alone_why))
  local late = assert(Time.parse_rfc3339("2046-01-01T00:00:00Z"))
  local _, late_why = onecrl.check(signed(test_signature), test_chain, { root = test_root, at_ns = late })
  assert(tostring(late_why):find("signer's chain", 1, true), tostring(late_why))
  local _, unsigned_why = onecrl.check('{"timestamp":1,"changes":[]}', test_chain, opts)
  assert(tostring(unsigned_why):find("no metadata.signature", 1, true), tostring(unsigned_why))
end

--- The chain is fetched only from Mozilla's content-signature CDN, never
--- from a host or path a changeset makes up.
local function test_a_chain_url_is_on_mozillas_cdn()
  assert(onecrl.chain_url(signed(test_signature)) == "https://content-signature-2.cdn.mozilla.net/g/chains/test.pem")
  for _, x5u in ipairs({
      "https://content-signature-2.cdn.mozilla.net.example/x.pem",
      "http://content-signature-2.cdn.mozilla.net/x.pem",
      "https://content-signature-2.cdn.mozilla.net/../x.pem",
      "https://content-signature-2.cdn.mozilla.net/x.pem?u=1",
      "https://example.com/https://content-signature-2.cdn.mozilla.net/",
      "https://content-signature-2.cdn.mozilla.net/%2e%2e/x.pem",
      "https://content-signature-2.cdn.mozilla.net/./x.pem",
      "https://content-signature-2.cdn.mozilla.net/x\\u0001.pem",
      "https://content-signature-2.cdn.mozilla.net/",
  }) do
    local text = signed(test_signature):gsub("https://content%-signature%-2%.cdn%.mozilla%.net/g/chains/test%.pem",
      function(_: string): string return x5u end)
    local got, why = onecrl.chain_url(text)
    assert(got == nil and why:find("not under", 1, true) ~= nil, x5u)
  end
end

--- The pinned root is root-ca-production-amo, the content-signing root
--- Firefox pins by this hash.
local function test_the_pinned_root_is_mozillas_content_signing_root()
  assert(onecrl.root_sha256() == "c8a80e9afaef4e219b6fb5d7a71d0f101223bac5001ac28f9b0d43dc59a106db",
    onecrl.root_sha256())
end

--- The tree's snapshot is signed as Firefox requires, under the chain
--- vendored beside it (`bin/vendor onecrl` fetches both, and checks
--- nothing): Mozilla's content-signing root vouches for the signer at
--- the time the PIN says the chain was fetched (`fetched`; a state may be
--- signed again long after its timestamp), and the signature covers its
--- signed form. The x5u lies under the PIN's chains prefix, which is
--- where `cosmic pack --refresh` fetches chains from. The chain's bytes are the
--- ones the PIN's chain-sha256 names, so a chain swapped for another the
--- same root vouches for does not pass.
local function test_the_snapshot_is_signed_under_its_vendored_chain()
  local text = assert(Fs.read("vendor/onecrl/onecrl.json"))
  local chain = assert(Fs.read("vendor/onecrl/onecrl.chain"))
  local pin = assert(Fs.read("vendor/onecrl/PIN"))
  local at_ns = assert(math.tointeger(tonumber(pin:match("\nfetched (%d+)")))) * 1000000000
  assert(onecrl.check(text, chain, { at_ns = at_ns }))
  local edited = text:gsub('"enabled":true', '"enabled":false', 1)
  local _, why = onecrl.check(edited, chain, { at_ns = at_ns })
  assert(why ~= nil, "an edited snapshot verifies")
  local url = assert(onecrl.chain_url(text))
  assert(pin:find("\nchain onecrl%.chain\n") ~= nil, pin)
  local chains = assert(pin:match("\nchains (%S+)"))
  assert(chains == onecrl.chains and url:sub(1, #chains) == chains, url)
  local chain_sha256 = assert(pin:match("\nchain%-sha256 (%x+)\n"), pin)
  assert(Hash.hex_sha256(chain) == chain_sha256:lower(), "vendor/onecrl/onecrl.chain does not match its PIN's chain-sha256")
end
