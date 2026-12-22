--- Proves [`cosmic.x509`]: a chain is taken only when every signature,
--- validity period, CA constraint, name and usage asked for holds and it
--- ends at an anchor the caller names; and a signature is checked under
--- a leaf's key, a P-384 one from Python's cryptography included.

local Clock = require("cosmic.clock")
local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Key = require("cosmic.key")
local X509 = require("cosmic.x509")
local raw_http = require("internal.cosmic.http")
local x509_fixture = require("internal.build.x509_fixture")

--- 2030-01-01T00:00:00Z, within every fixture's validity period, in
--- nanoseconds.
local AT <const> = 1893456000 * 1000000000

--- A P-384 root and a leaf under it for signer.example, with
--- id-kp-codeSigning, valid 2025 to 2045, as Python's cryptography wrote
--- them; and the leaf's raw P-384 signature (R then S) of [`MESSAGE`]
--- over SHA-384.
local P384_ROOT <const> = [[
-----BEGIN CERTIFICATE-----
MIIBdzCB/aADAgECAgEBMAoGCCqGSM49BAMDMBQxEjAQBgNVBAMMCXAzODQgcm9v
dDAeFw0yNTAxMDEwMDAwMDBaFw00NTAxMDEwMDAwMDBaMBQxEjAQBgNVBAMMCXAz
ODQgcm9vdDB2MBAGByqGSM49AgEGBSuBBAAiA2IABJIzaeZsBvpCoImSMlEcuqtu
W6DC5pBAJYjDrWxmF50Nzdsi/UPpce6Vw99i7StJAfKj1xXHK8rLuueiMM2KUVsI
Gny48EzgtarMC7p/mkO1RbN+q2lhGISM4wed6gW0v6MjMCEwDwYDVR0TAQH/BAUw
AwEB/zAOBgNVHQ8BAf8EBAMCAQYwCgYIKoZIzj0EAwMDaQAwZgIxAJiwybGFoyqM
q8VSV3SQ8mJTnP2d4sWwkh4m0B7KXrUoubpmgq4alHDwVIJSrCqXhgIxALuGpt+A
kVFUR8f5LPIGOEUpGeG3hlKzmZyXKTxWl+KIPrd7i/VXIK56CGcQjxYYlA==
-----END CERTIFICATE-----
]]
local P384_LEAF <const> = [[
-----BEGIN CERTIFICATE-----
MIIBkzCCARmgAwIBAgIBAjAKBggqhkjOPQQDAzAUMRIwEAYDVQQDDAlwMzg0IHJv
b3QwHhcNMjUwMTAxMDAwMDAwWhcNNDUwMTAxMDAwMDAwWjARMQ8wDQYDVQQDDAZz
aWduZXIwdjAQBgcqhkjOPQIBBgUrgQQAIgNiAARrBZYgVZKSXzKXo6UgTpSkFQ05
l3m9S9mJb123d9SXwsjDKBrS+av1tGU1XAlDJxeBCRE+Q/4/TrwauV4Bl1bKVLAr
AjSw05HnejNtG4NslY2q6ORuWOjIDEfU6tmMN5CjQjBAMBkGA1UdEQQSMBCCDnNp
Z25lci5leGFtcGxlMBMGA1UdJQQMMAoGCCsGAQUFBwMDMA4GA1UdDwEB/wQEAwIH
gDAKBggqhkjOPQQDAwNoADBlAjEAsUZDX7AkQTJ4+xnahk9RbQpztesxeJm6Bnk3
cZ6pfUizDzl7yO+2cz7XuqEd7zMCAjBERfS+rzN80ZEEsKnhTeToKoVLF29pa3F9
PoIh6pr/ZdtES9FTj2i+ImARPY8hBco=
-----END CERTIFICATE-----
]]
local MESSAGE <const> = "Content-Signature:\0{\"data\":[]}"
local P384_SIGNATURE <const> = "bf558346fc666d22f4f9274d7bf19039ab4a7ebedeadad2779cdfc65eac74901" ..
  "b30af62cd4bb571416f586a2fa28eb8560e7e4720539223ec4aef278a6ad411a" ..
  "052e13652f5ea9fb24639cb41d3a4387081a84c4c1d8738f91543279335c6376"

--- The one certificate of `pem`, as DER.
local function der_of(pem: string): string
  return assert(assert(X509.pem_chain(pem))[1])
end

--- Whether a verification answered nil and a failure that names `words`.
local function refused(ok: boolean?, why: any, words: string): boolean
  return ok == nil and tostring(why):find(words, 1, true) ~= nil
end

local function test_a_chain_to_its_anchor_is_taken_with_its_intermediates_in_any_order()
  local made1 = x509_fixture.chain()
  local root = made1.root
  local middle = made1.middle
  local leaf = made1.leaf
  assert(X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = AT }))
  -- An anchor among many, and an extra certificate the path needs not.
  local other = x509_fixture.issue({ name = "other", serial = 9, ca = true })
  assert(X509.verify({ leaf.der, other.der, middle.der }, { anchors = { other.der, root.der }, at_ns = AT }))
end

local function test_a_chain_to_another_root_or_with_no_intermediate_is_refused()
  local made2 = x509_fixture.chain()
  local middle = made2.middle
  local leaf = made2.leaf
  local other = x509_fixture.issue({ name = "root", serial = 1, ca = true })
  local ok, why = X509.verify({ leaf.der, middle.der }, { anchors = { other.der }, at_ns = AT })
  assert(refused(ok, why, "x509: certificate 2:"), tostring(why))
  local made3 = x509_fixture.chain()
  local root = made3.root
  local alone, trouble = X509.verify({ leaf.der }, { anchors = { root.der }, at_ns = AT })
  assert(refused(alone, trouble, "x509: certificate 1:"), tostring(trouble))
end

local function test_a_chain_outside_its_validity_period_is_refused()
  local made4 = x509_fixture.chain()
  local root = made4.root
  local middle = made4.middle
  local leaf = made4.leaf
  local before = 1700000000 * 1000000000
  local ok, why = X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = before })
  assert(refused(ok, why, "not yet valid"), tostring(why))
  local after = 2100000000 * 1000000000
  local late, trouble = X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = after })
  assert(refused(late, trouble, "expired"), tostring(trouble))
end

local function test_now_is_the_default_time()
  local made5 = x509_fixture.chain()
  local root = made5.root
  local middle = made5.middle
  local leaf = made5.leaf
  assert(Clock.now_ns() < AT + 5 * 365 * 86400 * 1000000000, "the fixtures outlive this run")
  assert(X509.verify({ leaf.der, middle.der }, { anchors = { root.der } }))
end

local function test_an_intermediate_that_is_no_ca_cannot_issue()
  local root = x509_fixture.issue({ name = "root", serial = 1, ca = true })
  local middle = x509_fixture.issue({ name = "middle", serial = 2, issuer = root })
  local leaf = x509_fixture.issue({ name = "leaf", serial = 3, issuer = middle })
  local ok, why = X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = AT })
  assert(refused(ok, why, "x509: certificate 2:"), tostring(why))
end

local function test_a_signature_of_another_key_breaks_the_chain()
  local made6 = x509_fixture.chain()
  local root = made6.root
  local middle = made6.middle
  -- A leaf naming the intermediate as issuer, signed by a stranger.
  local stranger = x509_fixture.issue({ name = "middle", serial = 2, ca = true, issuer = root })
  local forged = x509_fixture.issue({ name = "leaf", serial = 3, issuer = stranger })
  local ok, why = X509.verify({ forged.der, middle.der }, { anchors = { root.der }, at_ns = AT })
  assert(refused(ok, why, "x509: certificate 1:"), tostring(why))
  -- A bit flipped in the leaf's signature.
  local leaf = made6.leaf
  assert(X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = AT }))
  local bent = leaf.der:sub(1, -2) .. string.char((leaf.der:byte(-1) or 0) ~ 1)
  local bad, trouble = X509.verify({ bent, middle.der }, { anchors = { root.der }, at_ns = AT })
  assert(refused(bad, trouble, "x509: certificate 1: certificate signature failure"), tostring(trouble))
end

local function test_a_host_must_be_one_the_leaf_names()
  local made8 = x509_fixture.chain({ "signer.example", "*.feeds.example" })
  local root = made8.root
  local middle = made8.middle
  local leaf = made8.leaf
  local chain = { leaf.der, middle.der }
  assert(X509.verify(chain, { anchors = { root.der }, at_ns = AT, host = "signer.example" }))
  assert(X509.verify(chain, { anchors = { root.der }, at_ns = AT, host = "one.feeds.example" }))
  for _, host in ipairs({ "other.example", "a.b.feeds.example", "example" }) do
    local ok, why = X509.verify(chain, { anchors = { root.der }, at_ns = AT, host = host })
    assert(refused(ok, why, "x509: certificate 1:"), host .. ": " .. tostring(why))
  end
  for _, host in ipairs({ ".example", ".feeds.example", "one..feeds.example" }) do
    local ok, why = X509.verify(chain, { anchors = { root.der }, at_ns = AT, host = host })
    assert(refused(ok, why, "x509: opts.host has an empty label"), host .. ": " .. tostring(why))
  end
end

local function test_code_signing_must_be_in_the_leafs_extended_key_usage()
  local made9 = x509_fixture.chain(nil, true)
  local root = made9.root
  local middle = made9.middle
  local leaf = made9.leaf
  assert(X509.verify({ leaf.der, middle.der }, { anchors = { root.der }, at_ns = AT, code_signing = true }))
  local made10 = x509_fixture.chain()
  local plain_root = made10.root
  local plain_middle = made10.middle
  local plain = made10.leaf
  local chain = { plain.der, plain_middle.der }
  assert(X509.verify(chain, { anchors = { plain_root.der }, at_ns = AT }))
  local ok, why = X509.verify(chain, { anchors = { plain_root.der }, at_ns = AT, code_signing = true })
  assert(refused(ok, why, "not for code signing"), tostring(why))
end

local function test_a_certificate_that_cannot_be_read_is_named()
  local made11 = x509_fixture.chain()
  local root = made11.root
  local middle = made11.middle
  local leaf = made11.leaf
  local ok, why = X509.verify({ leaf.der, "not a certificate" }, { anchors = { root.der }, at_ns = AT })
  assert(refused(ok, why, "certificate 2 is not an X.509 certificate"), tostring(why))
  local bad, trouble = X509.verify({ leaf.der, middle.der }, { anchors = { root.der, "" }, at_ns = AT })
  assert(refused(bad, trouble, "anchor 2 is not an X.509 certificate"), tostring(trouble))
  local trailing, extra = X509.verify({ leaf.der .. "\0", middle.der }, { anchors = { root.der }, at_ns = AT })
  assert(refused(trailing, extra, "certificate 1 is not an X.509 certificate"), tostring(extra))
end

local function test_no_anchor_an_empty_chain_or_too_long_a_chain_raises()
  local made12 = x509_fixture.chain()
  local root = made12.root
  local leaf = made12.leaf
  local ok, why = pcall(function() local _, _ = X509.verify({ leaf.der }, { anchors = {} }) end)
  assert(not ok and tostring(why):find("opts.anchors names at least one", 1, true) ~= nil, tostring(why))
  local empty, trouble = pcall(function()
    local _, _ = X509.verify({}, { anchors = { root.der } })
  end)
  assert(not empty and tostring(trouble):find("the chain holds its leaf", 1, true) ~= nil, tostring(trouble))
  local long: mut {string} = {}
  for _ = 1, 17 do
    long[#long + 1] = leaf.der
  end
  local over, past = pcall(function() local _, _ = X509.verify(long, { anchors = { root.der } }) end)
  assert(not over and tostring(past):find("at most 16 certificates", 1, true) ~= nil, tostring(past))
end

local function test_a_p384_chain_and_signature_from_cryptography_verify()
  local root, leaf = der_of(P384_ROOT), der_of(P384_LEAF)
  assert(X509.verify({ leaf }, { anchors = { root }, at_ns = AT, host = "signer.example", code_signing = true }))
  local signature = assert(X509.ecdsa_der(assert(Codec.unhex(P384_SIGNATURE))))
  assert(X509.check_signature(leaf, "sha384", MESSAGE, signature))
  assert(not X509.check_signature(leaf, "sha256", MESSAGE, signature))
  assert(not X509.check_signature(leaf, "sha384", MESSAGE .. "x", signature))
  assert(not X509.check_signature(root, "sha384", MESSAGE, signature))
  assert(not X509.check_signature(leaf, "none", MESSAGE, signature))
  assert(not X509.check_signature("not a certificate", "sha384", MESSAGE, signature))
end

local function test_a_p256_signature_checks_under_its_leaf()
  local made13 = x509_fixture.chain()
  local leaf = made13.leaf
  local signature = x509_fixture.signature(leaf.key, "message")
  assert(X509.check_signature(leaf.der, "sha256", "message", signature))
  assert(not X509.check_signature(leaf.der, "sha256", "massage", signature))
  local raw = leaf.key:sign("message")
  assert(X509.check_signature(leaf.der, "sha256", "message", assert(X509.ecdsa_der(raw))))
  assert(not X509.check_signature(leaf.der, "sha256", "message", raw))
end

local function test_ecdsa_der_spells_r_and_s_as_unsigned_integers()
  assert(X509.ecdsa_der("\0\1\x80\2") == Der.sequence(Der.unsigned("\0\1"), Der.unsigned("\x80\2")))
  assert(X509.ecdsa_der("\x80\x01") == "\x30\x07\x02\x02\0\x80\x02\x01\x01")
  for _, raw in ipairs({ "", "\1", "\1\2\3" }) do
    local der, why = X509.ecdsa_der(raw)
    assert(der == nil and tostring(why):find("R and S of one size each", 1, true) ~= nil, tostring(why))
  end
end

local function test_pem_chain_reads_every_certificate_block_in_order()
  local chain = assert(X509.pem_chain("junk\n" .. P384_LEAF .. "-----BEGIN PRIVATE KEY-----\nAAAA\n" ..
      "-----END PRIVATE KEY-----\n" .. P384_ROOT))
  assert(#chain == 2 and chain[1] == der_of(P384_LEAF) and chain[2] == der_of(P384_ROOT))
  local none, why = X509.pem_chain("no blocks here")
  assert(none == nil and tostring(why):find("no CERTIFICATE block", 1, true) ~= nil, tostring(why))
  local bad, trouble = X509.pem_chain("-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n")
  assert(bad == nil and tostring(trouble):find("certificate 1 is not base64", 1, true) ~= nil, tostring(trouble))
end

local function test_a_leaf_naming_its_host_in_its_common_name_alone_is_refused()
  local made = x509_fixture.chain()
  local leaf = x509_fixture.issue({ name = "leaf.example", serial = 4, issuer = made.middle })
  local ok, why = X509.verify({ leaf.der, made.middle.der },
    { anchors = { made.root.der }, at_ns = AT, host = "leaf.example" })
  assert(refused(ok, why, "x509: certificate 1:"), tostring(why))
end

local function test_an_empty_host_or_one_holding_a_nul_raises()
  local made = x509_fixture.chain()
  local chain = { made.leaf.der, made.middle.der }
  for _, host in ipairs({ "", "leaf.example\0.evil" }) do
    local ok, why = pcall(function()
      local _, _ = X509.verify(chain, { anchors = { made.root.der }, at_ns = AT, host = host })
    end)
    assert(not ok and tostring(why):find("neither empty nor holding a NUL", 1, true) ~= nil, tostring(why))
  end
end

local function test_an_intermediate_among_the_anchors_ends_no_path()
  local made = x509_fixture.chain()
  local ok, why = X509.verify({ made.leaf.der }, { anchors = { made.middle.der }, at_ns = AT })
  assert(refused(ok, why, "x509: certificate"), tostring(why))
end

local function test_an_ed25519_leaf_checks_a_signature_of_the_message_itself()
  local made = x509_fixture.chain()
  local key = Key.generate("ed25519")
  local leaf = x509_fixture.issue({ name = "ed", serial = 5, issuer = made.middle, key = key })
  assert(X509.verify({ leaf.der, made.middle.der }, { anchors = { made.root.der }, at_ns = AT }))
  local signature = key:sign("message")
  assert(X509.check_signature(leaf.der, "none", "message", signature))
  assert(not X509.check_signature(leaf.der, "sha256", "message", signature))
  assert(not X509.check_signature(leaf.der, "none", "massage", signature))
end

local function test_check_signature_raises_on_a_digest_not_listed()
  local made = x509_fixture.chain()
  local ok, why = pcall(raw_http.verify_signature, made.leaf.der, "md5", "message", "")
  assert(not ok and tostring(why):find("invalid option", 1, true) ~= nil, tostring(why))
end

local function test_decode_names_the_version_subject_extensions_and_ca()
  local made = x509_fixture.chain({ "leaf.example" }, true)
  local root = assert(X509.decode(made.root.der))
  assert(root.version == 3 and root.ca and #root.subject == 1)
  local cn = assert(root.subject[1])
  assert(cn.oid == "2.5.4.3" and cn.value == "root")
  local leaf = assert(X509.decode(made.leaf.der))
  assert(not leaf.ca and assert(leaf.subject[1]).value == "leaf")
  local oids: mut {string} = {}
  for _, extension in ipairs(leaf.extensions) do
    oids[#oids + 1] = extension.oid .. (if extension.critical then "!" else "" end)
  end
  assert(table.concat(oids, " ") == "2.5.29.17 2.5.29.37", table.concat(oids, " "))
  local named = x509_fixture.issue({ name = "x", serial = 7, subject = x509_fixture.name({
    { "2.5.4.6", "US" }, { "1.3.6.1.4.1.45724.1.1.4", "deep arc" } }) })
  local cert = assert(X509.decode(named.der))
  local deep = assert(cert.subject[2])
  assert(deep.oid == "1.3.6.1.4.1.45724.1.1.4" and deep.value == "deep arc")
end

local function test_decode_refuses_what_is_no_certificate()
  for _, der in ipairs({ "", "not a certificate", der_of(P384_LEAF) .. "\0" }) do
    local cert, why = X509.decode(der)
    assert(cert == nil and tostring(why):find("x509: not an X.509 certificate", 1, true) ~= nil, tostring(why))
  end
end

local function test_decode_names_the_key_kind_and_reads_past_a_huge_arc()
  local made = x509_fixture.chain()
  assert(assert(X509.decode(made.leaf.der)).key == "p256")
  assert(assert(X509.decode(der_of(P384_LEAF))).key == "p384")
  local ed = x509_fixture.issue({ name = "ed", serial = 8, issuer = made.middle, key = Key.generate("ed25519") })
  assert(assert(X509.decode(ed.der)).key == "ed25519")
  -- A 2.25 UUID arc, past 2^56, in an extension.
  local uuid = Der.element(0x06, "\x69\x83\xf0\x9d\xa7\xeb\xcf\xde\xe0\xc7\xa1\xa7\xb2\xc0\x94\x8c\xc8\xf9\xd7\x76")
  local huge = Der.sequence(uuid, Der.element(0x01, "\xff"), Der.element(0x04, "\5\0"))
  local odd = x509_fixture.issue({ name = "odd", serial = 9, extensions = { huge } })
  local cert = assert(X509.decode(odd.der))
  local last = assert(cert.extensions[#cert.extensions])
  assert(last.oid:sub(1, 1) == "x" and last.critical, last.oid)
end

local function test_decode_refuses_an_extension_given_twice()
  local twice = x509_fixture.issue({ name = "twice", serial = 10, extensions = {
    x509_fixture.extension("2.5.29.15", true, "\3\2\7\128"), x509_fixture.extension("2.5.29.15", true, "\3\2\7\128"),
  } })
  local cert, why = X509.decode(twice.der)
  -- AWS-LC refuses it first, or the reading does.
  assert(cert == nil and (tostring(why):find("given twice", 1, true) ~= nil or
    tostring(why):find("not an X.509 certificate", 1, true) ~= nil), tostring(why))
  -- AWS-LC lets an extension it does not cache come twice: the reading alone refuses it.
  local unknown = x509_fixture.issue({ name = "unknown", serial = 11, extensions = {
    x509_fixture.extension("1.2.3.4", false, "\5\0"), x509_fixture.extension("1.2.3.4", false, "\5\0"),
  } })
  local again, again_why = X509.decode(unknown.der)
  assert(again == nil and tostring(again_why):find("the extension 1.2.3.4 is given twice", 1, true) ~= nil, tostring(again_why))
end
