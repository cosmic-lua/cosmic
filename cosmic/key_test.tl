--- Proves that [`Key.decode`] reads back what a key's `pem` writes, and
--- the keys OpenSSL writes (made here by Python's cryptography): their
--- thumbprints were computed there too. Proves too that each algorithm
--- signs and checks, and what [`Key.secret`] and [`Key.public`] refuse.

local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Hash = require("cosmic.hash")
local Key = require("cosmic.key")
local Test = require("cosmic.test")
local raw_cipher = require("internal.cosmic.cipher")
local raw_sign = require("internal.cosmic.sign")
local Rand = require("cosmic.rand")
local rsa_fixture = require("internal.build.rsa_fixture")
local Bench = require("cosmic.bench")

--- A P-256 key as `openssl ecparam -genkey` writes it: the curve's own
--- block, then SEC 1.
local EC_SEC1 <const> = [[
-----BEGIN EC PARAMETERS-----
BggqhkjOPQMBBw==
-----END EC PARAMETERS-----
-----BEGIN EC PRIVATE KEY-----
MHcCAQEEIMTl9rJTmoXSYVpXrMOjtUegeHfUtKfaCvuYVlUQ89AjoAoGCCqGSM49
AwEHoUQDQgAE1GPP+ZLt+uT4h5lqLuPWI94Cidzq1+D4KoHLEBtDi4lBfKP5ZRl8
gMNXxGZC7fcICRv8entym2BDgtf6nnoxRA==
-----END EC PRIVATE KEY-----
]]

--- The same P-256 key as PKCS #8, as `openssl genpkey` writes it.
local EC_PKCS8 <const> = [[
-----BEGIN PRIVATE KEY-----
MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgxOX2slOahdJhWles
w6O1R6B4d9S0p9oK+5hWVRDz0COhRANCAATUY8/5ku365PiHmWou49Yj3gKJ3OrX
4PgqgcsQG0OLiUF8o/llGXyAw1fEZkLt9wgJG/x6e3KbYEOC1/qeejFE
-----END PRIVATE KEY-----
]]

local EC_THUMBPRINT <const> = "T_0H08vI5oGhm3VasxryndtsIvruFS31Vys8Eviid20"

--- A 2048-bit RSA key as PKCS #8.
local RSA_PKCS8 <const> = [[
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCX0Tm5JkN0k8pv
hPzkP4Vk9QnP5B4jzZaCKHEMPYE4UcFY2ygL+yihRI+L7Uiw3uxlHGedogjI2N6O
ACCpBU9DybbDkd5O4E3/QpUfpvbTFtwSJ8aefZd7hEZatrXbnp1PQ+bMNg5vGIXj
NIlyht1mLVeVCVXKTkhAQc/2Kzob3AjSCHdLp9eH66EEaqmViuZAAaGWVFTOK9Ug
JMRWVH8VKYpXCDhCJVwML7amXLGDNg81c2yPOwvzryCqTsO7XpzYiBRix9JSpPgQ
LeLdho5DwDVlQu4XKJjI2IFlfY0TFBwYoh5uQOJDaZOi+E6hUtCJxaUrX2m5jlB7
a8Y8RWEbAgMBAAECggEAM1gm6gfXU3NySPIUp0sWXbUDuwP+74PlzaJIzWd1rurz
dY41BoxMSvJJi/zVkz/pei63mlfFGcxCxIqlgRRTIO10+sJ4CXwR1O0bSweoPW7j
Qd6i7VIza6oqMx7M9Xg44qhnw5PaoNcN3PAVNh8HfLmD/9sW4SNFiznWz/4Bmo70
MOQlNASMGbLdovX0b992//MeQeyOmq7t8tNM23jySSZ+INNuknNSJ8L25CgO+7ew
hZgrkC4yKj2sXjLv9oXl1LV+NZV5NfYCEvaVrhiswbMT5QefuPJJJ67XeE/deVTB
J5cnxu4E5CWIaXlGvvp0S++1k4DZksIlGzFPbffuPQKBgQDGSso4rqaG7HSL+nEQ
Ox8bklh5xPnQ+RB0cX+ljQiGSGLrpFO8BT34PW3UYcSVwO5Uw2oH3X81E64442Ug
AyEhyhJnak0qB/kmop57HW+dYmaw8YhpVfP/GKXbTzNtqgrp9krhP3Qep6o/Pd8x
k/kosEAvdRbh+Wk6hZtQ9O2XpQKBgQDD//Q/l9nXZJjnCY1n1Cu2ugp/HjQiTSyy
A63TrGsSsx1DykQuF4p1FGiDkujXYTTKEET9UVWeK8d4xAEZ+wkRh1aW+/uBfAQZ
oJqDxMBwW+0M3LNX1gBLhKp6cBZBDZ1yL7w17DL6V4ixE+wqA5sAnNrZTKpJ4blW
XuQyFs+5vwKBgDbyInbyblKU0va2vv2wZD5PnxSe8FpnqZeam7RUEDildkO1lT5U
dYeD/hsLvF2CyIfUXl0vk0Ax4+T/ndXxCA1E4TSm0BsFepSqGyAiV/tUeQAu7Y3C
s4nMWqkamTWaGMwb40PnQVX9P7+mdWJXjoMn06FS4LRdWDtPKmqUdAHBAoGBAKn4
D9cKF3aLnXFVvlPZEeOPKEUeazWH2YeyWw7iSaRYwbsk78VM0tw/S3c2ckc82+uS
+lD3NJlK+9uFljLymOWjiPq8IFoksuWKehRlDkEh5sstpTU5tt3GeZReGV5msS/x
p3TXlUm1mSt+zGGO6N86JyskKdSSNAhrl9a8I32/AoGAfGporzCSmNckBLe5aSDE
RHJMCr1pYWnuDScah26w6MwQrYwHwxoB+BG4K8LN9VYW3Nk+PtEHC6/YXmPqu1un
TXZ0SrdyTl5YyNvDwkN0lPwnCqilQa7SPpvEVHFojKPrjJOJWsiOmsK8Kfcw/taG
SsMKmsInazqzphrfY16bfys=
-----END PRIVATE KEY-----
]]

local RSA_THUMBPRINT <const> = "2XVnaP0k_4hDUhexPgtKdBF8nTbtTp5EfRecqF9DmPQ"

--- Keys that are refused: on P-384, Ed25519, encrypted, and RSA of 1024 bits.
local P384 <const> = [[
-----BEGIN EC PRIVATE KEY-----
MIGkAgEBBDBRprzVZqKZkMxJivIQRtISjqspP3I7CO2+xuXsAUv3327/NsF7AkdF
DHAgUut1YDWgBwYFK4EEACKhZANiAAQd3F6+u0uQpIzyxyOWzw6LJjBwmX4umQmS
t/OPThMW5S45CKMVYBmRbE6fglQfYKkOYH6IDw3nH3SNsY/eqF6DBI13PLMlaSj6
EdbTTZJvzUOYq9UwwqT/u3pq7JdNGtk=
-----END EC PRIVATE KEY-----
]]

local ED25519 <const> = [[
-----BEGIN PRIVATE KEY-----
MC4CAQAwBQYDK2VwBCIEIAecSSm1SRTnCaLAtrjR1pfzrYnUgpWZMvi96uz6HrR+
-----END PRIVATE KEY-----
]]

local ENCRYPTED <const> = [[
-----BEGIN EC PRIVATE KEY-----
Proc-Type: 4,ENCRYPTED
DEK-Info: AES-256-CBC,67A48D461F773D443247E8C375EFCE91

ch4OV4paxICFXHTiTwrgDMqknVjiOFKA/KGv9OFM0wIBwjXmau6UMqskh0J1N8+c
dgDYQuxv7JY8+LAaUFG2j5u9dW44UxEvnADMp49pO8f9inWtDgwvifzk+2t5jcao
LB1Ky+AmTEU03T9F5u8Nqr5IHInLTY/8nkldkbKEfVk=
-----END EC PRIVATE KEY-----
]]

local RSA_1024 <const> = [[
-----BEGIN RSA PRIVATE KEY-----
MIICWwIBAAKBgQDt7nFnrsAv+8723QJj9Q2PkpmWwGo3Cbi9sHpFuCjcnzZWWYnj
TUbkEMk3UmuYp02Mjz/BKDmmWTE3ZLrlgsyfkI1qzoh2tG5rKIJVwo1uxUZD/Hsh
RUQIWGISizPfw6MMnrEEqQe5AsdVsrfK7nrYb+XETFj0d8aKcdTwl0pcWQIDAQAB
AoGAbZnR+Y3hD/lxu/vQtxTR+1nvkCbwhove4tphaK5NfFuG3z39q4wUZMhquCYq
VDZ1HZN7LdIGxF7/seGfykt3UAITKjxBqaThEV0qerg7xNEonG33m8k1ZuG6Spmx
oBRykgXQe8VFJq3pdZSxbRq+m2fRFD0lmLhn2yJydQwpS9ECQQD6YCgjpaintWjw
rWBkSyzpCcz86s3hwRFQRaHWBYziGTab8w1hQQZQmZJy6rtbwrTez+kta4vY5RhS
yKEmRCFlAkEA80a5E9E1vMj3PjxLrd0zpgmWwCrqpXvS+ViaObp/oynFhcLHDqXO
DTnz3yn1wBbZisFYPW5WniWAPwmrOzU55QJAGgFYyfMP5HN0NeNcKq6gOIg7EV32
Cme6O6Mv3wHukyFZSbNiBWLym/aHfoYg9bPwg2AG8R/Fg76v2xFZo5bZ/QJAT8DW
ue1zLYHAtFF2CfijjwJDvpoTNM8kOgRXAyfl4iq2i4RwV5f5thJSpc2OuDuFc9yw
vernUI9AvOnBjfaEFQJAAd5+rPpMHRxHPHa2vtne1DZZKHItucBFTfazNkppIQVf
P05l4cbAifQRObUT/Mszap2CHuUZ1Fm91VUWnXWhww==
-----END RSA PRIVATE KEY-----
]]

--- The RFC 7638 thumbprint of [`ED25519`], as OpenSSL's public key
--- spells its JWK.
local ED25519_THUMBPRINT <const> = "O5sbJHJyWbc2hSNSFbSol4xuL-idru6gnl1uQAdUWIQ"

--- An ML-DSA-65 key as Python's cryptography writes it from the seed of
--- bytes 0 to 31: PKCS #8 holding RFC 9881's seed form.
local MLDSA65 <const> = [[
-----BEGIN PRIVATE KEY-----
MDQCAQAwCwYJYIZIAWUDBAMSBCKAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZ
GhscHR4f
-----END PRIVATE KEY-----
]]

--- The SHA-256 of [`MLDSA65`]'s SubjectPublicKeyInfo, as cryptography
--- writes it.
local MLDSA65_SPKI_SHA256 <const> = "b8b62131bfbe84433efb2273d7f5b87f7a22854a2cfd366fc2aead86d837c52d"

local function test_each_algorithm_signs_and_checks()
  for _, key in ipairs({ Key.generate("ed25519"), Key.generate("p256"), assert(Key.secret("rsa", rsa_fixture.FIRST)),
      Key.generate("ml-dsa-44"), Key.generate("ml-dsa-65"), Key.generate("ml-dsa-87") }) do
    local signature = key:sign("message")
    assert(key.public:verify("message", signature), key.alg)
    assert(not key.public:verify("other", signature), key.alg)
    assert(not key.public:verify("message", "short"), key.alg)
    local read = assert(Key.decode(key:pem()))
    assert(read.alg == key.alg and read.public.bytes == key.public.bytes and read:pem() == key:pem(), key.alg)
    assert(#key.public:thumbprint() == 43, key.alg)
  end
end

--- An RSA key signs and checks RSASSA-PSS too; any other key checks no
--- PSS signature and signs none.
local function test_an_rsa_key_signs_and_checks_pss()
  local rsa = Key.generate("rsa")
  local signature = rsa:sign_pss("message")
  assert(rsa.public:verify_pss("message", signature))
  assert(not rsa.public:verify("message", signature), "PSS is no PKCS #1 v1.5 signature")
  assert(not rsa.public:verify_pss("message", rsa:sign("message")), "nor the other way")
  local others: {Key.Alg} = { "ed25519", "p256", "x25519", "ml-dsa-44", "ml-kem-768" }
  for _, alg in ipairs(others) do
    local other = Key.generate(alg)
    assert(not other.public:verify_pss("message", signature), alg)
    local signed, why = pcall(function(): string return other:sign_pss("message") end)
    assert(not signed and tostring(why):find("only an RSA key signs RSASSA-PSS", 1, true) ~= nil, tostring(why))
  end
end

local function test_a_key_prints_its_algorithm_alone()
  local key = Key.generate("p256")
  assert(tostring(key) == "Key.Secret (p256)", tostring(key))
  assert(tostring(key.public) == "Key.Public (p256)", tostring(key.public))
end

local function test_a_p256_key_reads_back_from_its_own_pem()
  local key = Key.generate("p256")
  local pem = key:pem()
  assert(pem:find("^%-%-%-%-%-BEGIN EC PRIVATE KEY%-%-%-%-%-\n") ~= nil, pem)
  local read = assert(Key.decode(pem))
  assert(read.public:thumbprint() == key.public:thumbprint() and read.public:spki() == key.public:spki())
  assert(read:pem() == pem)
end

local function test_an_rsa_key_reads_back_from_its_own_pem()
  local key = assert(Key.secret("rsa", rsa_fixture.FIRST))
  local pem = key:pem()
  assert(pem:find("^%-%-%-%-%-BEGIN RSA PRIVATE KEY%-%-%-%-%-\n") ~= nil, pem)
  for line in pem:gmatch("[^\n]+") do
    assert(#line <= 64, line)
  end
  local read = assert(Key.decode(pem))
  assert(read.public:thumbprint() == key.public:thumbprint() and read:pem() == pem)
end

local function test_openssls_p256_keys_read_as_sec_1_and_as_pkcs_8()
  local sec1 = assert(Key.decode(EC_SEC1))
  assert(sec1.public:thumbprint() == EC_THUMBPRINT, sec1.public:thumbprint())
  local pkcs8 = assert(Key.decode(EC_PKCS8))
  assert(pkcs8.public:thumbprint() == EC_THUMBPRINT)
  -- What it writes back is the SEC 1 block OpenSSL wrote.
  assert(sec1:pem() == EC_SEC1:match("%-%-%-%-%-BEGIN EC PRIVATE KEY.*$"))
end

local function test_openssls_rsa_key_reads_as_pkcs_8()
  local key = assert(Key.decode("some words first\n" .. RSA_PKCS8))
  assert(key.alg == "rsa" and key.public:thumbprint() == RSA_THUMBPRINT, key.public:thumbprint())
end

local function test_openssls_ed25519_key_reads_as_pkcs_8_and_writes_back_the_same()
  local key = assert(Key.decode(ED25519))
  assert(key.alg == "ed25519" and key.public:thumbprint() == ED25519_THUMBPRINT, key.public:thumbprint())
  assert(key:pem() == ED25519)
end

local function test_a_key_that_is_none_or_one_not_taken_is_refused()
  local cases: {{string}} = {
    { "", "key: no private key in the text" },
    { "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n", "key: no private key in the text" },
    { "-----BEGIN EC PRIVATE KEY-----\nnot base64\n-----END EC PRIVATE KEY-----\n", "is not base64" },
    { "-----BEGIN EC PRIVATE KEY-----\nAAAA\n-----END EC PRIVATE KEY-----\n", "no SEC 1 ECPrivateKey" },
    { "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n", "no PKCS #8 PrivateKeyInfo" },
    { "-----BEGIN RSA PRIVATE KEY-----\nAAAA\n-----END RSA PRIVATE KEY-----\n", "key: not an RSA secret" },
    { P384, "key: an EC key is on P-256, not another curve" },
    { ENCRYPTED, "key: the key is encrypted" },
    { "-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n", "key: the key is encrypted" },
    { RSA_1024, "key: an RSA key is from 2048 to 4096 bits" },
  }
  for i, case in ipairs(cases) do
    local text, expected = assert(case[1]), assert(case[2])
    local key, why = Key.decode(text)
    assert(key == nil, "refused")
    assert(why.message:find(expected, 1, true) ~= nil, tostring(i) .. ": " .. why.message)
  end
end

local function test_a_p256_secret_out_of_range_is_refused()
  -- SEC 1 around a secret of 32 zero bytes, which no key has.
  local zero = "-----BEGIN EC PRIVATE KEY-----\n" ..
    "MDECAQEEIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAoAoGCCqGSM49AwEH\n" ..
    "-----END EC PRIVATE KEY-----\n"
  local key, why = Key.decode(zero)
  assert(key == nil, "refused")
  assert(why.message:find("key: not a P-256 secret", 1, true) ~= nil, why.message)
end

local function test_a_p256_secret_shorter_than_32_bytes_is_read_as_its_value()
  -- SEC 1 asks for 32 bytes, but some writers drop the leading zeros.
  local short = "\1" .. assert(Rand.entropy(30))
  local der = "\x30\x24\x02\x01\x01\x04\x1f" .. short
  local key = assert(Key.decode("-----BEGIN EC PRIVATE KEY-----\n" .. Codec.base64(der) ..
      "\n-----END EC PRIVATE KEY-----\n"))
  assert(key.public:thumbprint() == assert(Key.secret("p256", "\0" .. short)).public:thumbprint())
end

local function test_a_key_with_crlf_line_endings_is_read()
  local key = assert(Key.decode((EC_SEC1:gsub("\n", "\r\n"))))
  assert(key.public:thumbprint() == EC_THUMBPRINT)
end

local function test_secret_refuses_bytes_sign_refuses()
  local function refused(alg: Key.Alg, bytes: string, expected: string)
    local key, why = Key.secret(alg, bytes)
    assert(key == nil, "refused")
    assert(why.message:find(expected, 1, true) ~= nil, why.message)
  end
  refused("ed25519", "short", "key: ")
  refused("p256", string.rep("\0", 32), "key: not a P-256 secret")
  refused("rsa", "not der", "key: not an RSA secret")
end

local function test_public_reads_bytes_from_anyone_and_refuses_a_wrong_shape()
  local key = Key.generate("ed25519")
  local public = assert(Key.public("ed25519", key.public.bytes))
  assert(public:verify("message", key:sign("message")))
  local function refused(alg: Key.Alg, bytes: string, expected: string)
    local read, why = Key.public(alg, bytes)
    assert(read == nil, "refused")
    assert(why.message:find(expected, 1, true) ~= nil, why.message)
  end
  refused("ed25519", "short", "32 bytes, not 5")
  refused("p256", string.rep("\5", 65), "start with 0x04")
  refused("rsa", "not der", "a SEQUENCE of n and e")
end

local function test_the_jwk_of_each_algorithm_matches_sign()
  local p256 = Key.generate("p256")
  local jwk = p256.public:jwk()
  assert(jwk["kty"] == "EC" and jwk["crv"] == "P-256")
  assert(assert(Codec.unbase64url(assert(jwk["x"]))) == p256.public.bytes:sub(2, 33))
  local ed = Key.generate("ed25519")
  assert(#ed.public.bytes == 32 and ed.public.bytes ~= ed.secret)
  local rsa = assert(Key.secret("rsa", rsa_fixture.FIRST))
  assert(rsa.public:jwk()["e"] == "AQAB")
end

--- An algorithm not listed raises, naming those that are, in each
--- function that takes one, whatever a caller the checker does not read passes.
--- A checked run (`cosmic test --check-types`) refuses the call at the
--- declared parameter first, and fails the test that makes it, so the
--- test skips there.
local function test_an_algorithm_not_listed_raises()
  if Test.mode().types_checked then
    Test.skip("a checked run refuses an algorithm not listed at the declared parameter first")
  end
  -- Called from Lua the checker does not read.
  local unread = assert(load("local f = ...; return f(select(2, ...))"))
  local raised: {string} = {
    Test.raises(function() unread(Key.generate, "dsa") end),
    Test.raises(function() unread(Key.secret, "dsa", ("k"):rep(32)) end),
    Test.raises(function() unread(Key.public, "dsa", ("k"):rep(32)) end),
  }
  for i, why in ipairs(raised) do
    assert(why:find('key: the algorithm is "ed25519"', 1, true) ~= nil, tostring(i) .. ": " .. why)
  end
end

--- A SEC 1 EC private key whose secret is past 32 bytes is refused by
--- its size, not cut to fit.
local function test_a_p256_secret_past_32_bytes_is_refused()
  local p256 = "\6\8\42\134\72\206\61\3\1\7"
  for _, secret in ipairs({ "\1" .. ("\2"):rep(32), "\0" .. ("\2"):rep(32) }) do
    local inner = "\2\1\1" .. "\4" .. string.char(#secret) .. secret .. "\160" .. string.char(#p256) .. p256
    local der = "\48" .. string.char(#inner) .. inner
    local pem = "-----BEGIN EC PRIVATE KEY-----\n" .. Codec.base64(der) .. "\n-----END EC PRIVATE KEY-----\n"
    local key, why = Key.decode(pem)
    assert(key == nil and tostring(why):find("key: a P-256 secret is 32 bytes at most", 1, true) ~= nil, tostring(why))
  end
end

--- A SEC 1 EC private key's own publicKey [1], uncompressed or
--- compressed, must be the point its secret derives, as a PKCS #8 one's
--- must; an element after it, or in place of it, is refused.
local function test_a_sec1_public_key_must_be_its_secrets_own()
  local own = assert(Key.secret("p256", ("\1"):rep(32)))
  local other = assert(Key.secret("p256", ("\2"):rep(32)))
  local point = own.public.bytes
  local x, odd = point:sub(2, 33), point:byte(65)! % 2
  local parameters = Der.element(0xa0, Der.oid("1.2.840.10045.3.1.7"))
  local function sec1(...: string): string
    return Der.sequence(Der.element(0x02, "\1"), Der.element(0x04, ("\1"):rep(32)), ...)
  end
  local function public(bytes: string): string
    return Der.element(0xa1, Der.bits(bytes))
  end
  local function read(der: string, label: string): Key.Secret?, string
    local key, why = Key.decode(Der.pem(label, der))
    return key, if why == nil then "" else why.message end
  end
  local function pkcs8(inner: string, outer?: string, curve?: string): string
    local algorithm = Der.sequence(Der.oid("1.2.840.10045.2.1"), Der.oid(curve or "1.2.840.10045.3.1.7"))
    if outer == nil then
      return Der.sequence(Der.element(0x02, "\0"), algorithm, Der.element(0x04, inner))
    end
    return Der.sequence(Der.element(0x02, "\1"), algorithm, Der.element(0x04, inner),
      Der.element(0x81, "\0" .. outer))
  end
  local kept = {
    sec1(parameters, public(point)),
    sec1(public(point)),
    sec1(parameters, public(string.char(2 + odd) .. x)),
  }
  for i, der in ipairs(kept) do
    for _, wrapped in ipairs({ { der, "EC PRIVATE KEY" }, { pkcs8(der), "PRIVATE KEY" } }) do
      local key, why = read(assert(wrapped[1]), assert(wrapped[2]))
      assert(key ~= nil and key.public.bytes == point, tostring(i) .. ": " .. why)
    end
  end
  -- PKCS #8 version 2 holds a publicKey of its own beside the SEC 1 one; each must be the key's.
  local compressed = string.char(2 + odd) .. x
  local own_inner = sec1(public(point))
  local both, reason = read(pkcs8(own_inner, compressed), "PRIVATE KEY")
  assert(both ~= nil and both.public.bytes == point, reason)
  both, reason = read(pkcs8(own_inner, other.public.bytes), "PRIVATE KEY")
  assert(both == nil and reason:find("not the one its private key derives", 1, true) ~= nil, reason)
  both, reason = read(pkcs8(sec1(public(other.public.bytes)), point), "PRIVATE KEY")
  assert(both == nil and reason:find("not the one its secret derives", 1, true) ~= nil, reason)
  -- The algorithm's curve and the SEC 1 parameters [0] must agree.
  both, reason = read(pkcs8(sec1(parameters), nil, "1.3.132.0.34"), "PRIVATE KEY")
  assert(both == nil and reason:find("name another curve than its algorithm", 1, true) ~= nil, reason)
  local refused = {
    { sec1(parameters, public(other.public.bytes)), "is not the one its secret derives" },
    { sec1(parameters, public(string.char(3 - odd) .. x)), "is not the one its secret derives" },
    { sec1(parameters, public(point:sub(1, 64))), "is not the one its secret derives" },
    { sec1(parameters, public(point), Der.element(0xa2, "")), "only parameters [0] and a publicKey [1]" },
    { sec1(public(point), parameters), "only parameters [0] and a publicKey [1]" },
    { sec1(parameters, Der.element(0xa1, Der.element(0x04, point))), "is a BIT STRING of whole bytes" },
  }
  for i, case in ipairs(refused) do
    local der, expected = assert(case[1]), assert(case[2])
    for _, wrapped in ipairs({ { der, "EC PRIVATE KEY" }, { pkcs8(der), "PRIVATE KEY" } }) do
      local key, why = read(assert(wrapped[1]), assert(wrapped[2]))
      assert(key == nil and why:find(expected, 1, true) ~= nil, tostring(i) .. ": " .. why)
    end
  end
end

local function test_generate_refuses_bits_but_for_rsa()
  local ok, why = pcall(Key.generate, "p256", { bits = 2048 })
  assert(not ok and tostring(why):find("bits is the size of an RSA key", 1, true) ~= nil, tostring(why))
  local refused, raised = pcall(Key.generate, "rsa", { bits = 1024 })
  assert(not refused and tostring(raised):find("key: ", 1, true) ~= nil, tostring(raised))
end

local function test_an_rsa_jwk_is_its_modulus_and_exponent_with_no_zero_in_front()
  local key = assert(Key.secret("rsa", rsa_fixture.FIRST))
  local n = assert(Codec.unbase64url(assert(key.public:jwk()["n"])))
  assert(#n == 256 and (n:byte(1) or 0) >= 0x80, "n is the 2048-bit modulus, with no zero in front")
  assert(Der.sequence(Der.unsigned(n), Der.unsigned("\1\0\1")) == key.public.bytes)
end

--- RFC 7638 section 3.1: the thumbprint of its RSA key, from the members
--- `e`, `kty` and `n` in that order.
local function test_an_rsa_thumbprint_matches_rfc_7638()
  local n = assert(Codec.unbase64url(
    "0vx7agoebGcQSuuPiLJXZptN9nndrQmbXEps2aiAFbWhM78LhWx4cbbfAAtVT86zwu1RK7aPFFxuhDR1L6tSoc_BJECPebWKRXjBZCiFV4" ..
      "n3oknjhMstn64tZ_2W-5JsGY4Hc5n9yBXArwl93lqt7_RN5w6Cf0h4QyQ5v-65YGjQR0_FDW2QvzqY368QQMicAtaSqzs8KJZgnYb9c7d0z" ..
      "gdAZHzu6qMQvRL5hajrn1n91CbOpbISD08qNLyrdkt-bFTWhAI4vMQFh6WeZu0fM4lFd2NcRwr3XPksINHaQ-G_xBniIqbw0Ls1jF44-csF" ..
      "Cur-kEgU8awapJzKnqDKgw"))
  local key = assert(Key.public("rsa", Der.sequence(Der.unsigned(n), Der.unsigned("\1\0\1"))))
  assert(key:thumbprint() == "NzbLsXh8uDCcd-6MNwXF4W_7noWXFZAfHkxZsRGC9Xs", key:thumbprint())
end

local function test_a_p256_point_of_another_length_is_refused()
  local key = Key.generate("p256")
  local read, why = Key.public("p256", key.public.bytes:sub(1, 64))
  assert(read == nil, "refused")
  assert(why.message:find("65 bytes", 1, true) ~= nil, why.message)
end

--- RFC 8410 section 4: an Ed25519 SubjectPublicKeyInfo is the OID
--- 1.3.101.112 alone, then the 32 bytes.
local function test_an_ed25519_spki_is_rfc_8410s()
  local key = Key.generate("ed25519")
  assert(key.public:spki() == "\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00" .. key.public.bytes)
end

local function test_an_ed25519_pkcs_8_key_whose_seed_is_no_octet_string_is_refused()
  -- PrivateKeyInfo { 0, { 1.3.101.112 }, OCTET STRING { INTEGER 5 } }.
  local der = "\x30\x0f\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x70\x04\x03\x02\x01\x05"
  local key, why = Key.decode("-----BEGIN PRIVATE KEY-----\n" .. Codec.base64(der) .. "\n-----END PRIVATE KEY-----\n")
  assert(key == nil, "refused")
  assert(why.message:find("an ed25519 private key is an OCTET STRING of its secret", 1, true) ~= nil, why.message)
end

--- Benches. A key pair made, of each curve.
local function bench_generate_p256(b: Bench.B)
  for _ = 1, b.n do
    local _ = Key.generate("p256")
  end
end

local function bench_generate_ed25519(b: Bench.B)
  for _ = 1, b.n do
    local _ = Key.generate("ed25519")
  end
end

local function test_cryptographys_ml_dsa_key_reads_as_pkcs_8_and_writes_back_the_same()
  local key = assert(Key.decode(MLDSA65))
  assert(key.alg == "ml-dsa-65" and key.secret == Codec.unhex("000102030405060708090a0b0c0d0e0f" ..
      "101112131415161718191a1b1c1d1e1f"))
  assert(Codec.hex(Hash.sha256(key.public:spki())) == MLDSA65_SPKI_SHA256)
  assert(key:pem() == MLDSA65)
  assert(#key.public.bytes == 1952 and #key:sign("message") == 3309)
end

--- The PKCS #8 PEM of an ML-DSA-65 key whose PrivateKeyInfo holds
--- `private` and whose algorithm identifier is followed by `extra`.
local function mldsa_pkcs8(private: string, extra?: string): string
  local oid = Der.oid("2.16.840.1.101.3.4.3.18")
  local algorithm = Der.sequence(oid, extra or "")
  return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), algorithm, Der.element(0x04, private)))
end

local function test_an_ml_dsa_key_of_both_seed_and_expanded_form_reads_its_seed()
  local seed = string.rep("s", 32)
  local expanded = raw_sign.mldsa_expanded(raw_sign.mldsa_key(65, seed))
  assert(#expanded == 4032)
  local both = Der.sequence(Der.element(0x04, seed), Der.element(0x04, expanded))
  local key = assert(Key.decode(mldsa_pkcs8(both)))
  assert(key.alg == "ml-dsa-65" and key.secret == seed)
  assert(key.public.bytes == assert(Key.secret("ml-dsa-65", seed)).public.bytes)
  assert(key:pem() == mldsa_pkcs8(Der.element(0x80, seed)))
end

local function test_an_ml_dsa_key_with_no_seed_or_a_bad_shape_is_refused()
  local seed = string.rep("s", 32)
  local cases: {{string}} = {
    { mldsa_pkcs8(Der.element(0x04, string.rep("x", 4032))), "the expanded key alone is not read" },
    { mldsa_pkcs8(Der.element(0x80, string.rep("s", 31))), "key: an ML-DSA seed is 32 bytes" },
    { mldsa_pkcs8(Der.element(0x80, seed) .. "\0"), "RFC 9881's ML-DSA-PrivateKey" },
    { mldsa_pkcs8(Der.element(0x02, seed)), "RFC 9881's ML-DSA-PrivateKey" },
    { mldsa_pkcs8(Der.element(0x80, seed), Der.NULL), "has no parameters" },
    -- Both forms, where the expanded key is not the seed's.
    { mldsa_pkcs8(Der.sequence(Der.element(0x04, seed), Der.element(0x04, string.rep("x", 4032)))),
      "is not the one its seed expands to" },
    { mldsa_pkcs8(Der.sequence(Der.element(0x04, seed), Der.element(0x04, raw_sign.mldsa_expanded(raw_sign.mldsa_key(44, seed))))),
      "is not the one its seed expands to" },
    { mldsa_pkcs8(Der.sequence(Der.element(0x04, seed), Der.element(0x02, raw_sign.mldsa_expanded(raw_sign.mldsa_key(65, seed))))),
      "RFC 9881's ML-DSA-PrivateKey" },
    { mldsa_pkcs8(Der.sequence(Der.element(0x04, string.rep("s", 31)), Der.element(0x04, "x"))),
      "key: an ML-DSA seed is 32 bytes" },
  }
  for i, case in ipairs(cases) do
    local text, expected = assert(case[1]), assert(case[2])
    local key, why = Key.decode(text)
    assert(key == nil, "refused")
    assert(why.message:find(expected, 1, true) ~= nil, tostring(i) .. ": " .. why.message)
  end
end

local function test_an_ml_dsa_jwk_is_akp_and_its_spki_is_rfc_9881s()
  local key = Key.generate("ml-dsa-44")
  local jwk = key.public:jwk()
  assert(jwk["kty"] == "AKP" and jwk["alg"] == "ML-DSA-44")
  assert(assert(Codec.unbase64url(assert(jwk["pub"]))) == key.public.bytes)
  assert(#key.public:thumbprint() == 43)
  -- SEQUENCE { SEQUENCE { OID }, BIT STRING }, with no parameters.
  local spki = key.public:spki()
  assert(spki:sub(1, 22) == "\x30\x82\x05\x32\x30\x0b\x06\x09\x60\x86\x48\x01\x65\x03\x04\x03\x11" ..
      "\x03\x82\x05\x21\x00", Codec.hex(spki:sub(1, 22)))
  assert(spki:sub(23) == key.public.bytes)
  local big = Key.generate("ml-dsa-87").public:spki()
  assert(big:sub(1, 22) == "\x30\x82\x0a\x32\x30\x0b\x06\x09\x60\x86\x48\x01\x65\x03\x04\x03\x13" ..
      "\x03\x82\x0a\x21\x00", Codec.hex(big:sub(1, 22)))
end

local function test_each_ml_dsa_level_reads_back_as_itself_with_its_sizes()
  local sizes: {Key.Alg: {integer}} = {
    ["ml-dsa-44"] = { 1312, 2420, 2560 },
    ["ml-dsa-65"] = { 1952, 3309, 4032 },
    ["ml-dsa-87"] = { 2592, 4627, 4896 },
  }
  for alg, size in pairs(sizes) do
    local key = Key.generate(alg)
    local read = assert(Key.decode(key:pem()))
    assert(read.alg == alg and read.secret == key.secret, alg)
    assert(#key.public.bytes == size[1] and #key:sign("m") == size[2], alg)
    local level = assert(math.tointeger(tonumber(alg:sub(8))))
    assert(#raw_sign.mldsa_expanded(raw_sign.mldsa_key(level, key.secret)) == size[3], alg)
  end
end

--- An ML-KEM-768 key carries a fresh secret in a ciphertext to its
--- holder: the holder decapsulates the same 32 bytes, another key gets
--- others, and each encapsulation draws anew.
local function test_an_ml_kem_key_carries_a_secret_its_holder_alone_decapsulates()
  local key, other = Key.generate("ml-kem-768"), Key.generate("ml-kem-768")
  assert(#key.secret == 64 and #key.public.bytes == 1184)
  local ciphertext, shared = assert(key.public:encapsulate())
  assert(#ciphertext == 1088 and #shared == 32)
  assert(assert(key:decapsulate(ciphertext)) == shared)
  assert(assert(other:decapsulate(ciphertext)) ~= shared, "another key's secret differs")
  local again, again_shared = assert(key.public:encapsulate())
  assert(again ~= ciphertext and again_shared ~= shared, "each encapsulation draws anew")
  local short, why = key:decapsulate(ciphertext:sub(2))
  assert(short == nil and why.message:find("1088 bytes", 1, true) ~= nil, why!.message)
  local public = assert(Key.public("ml-kem-768", key.public.bytes))
  local by_copy, by_copy_shared = assert(public:encapsulate())
  assert(assert(key:decapsulate(by_copy)) == by_copy_shared)
end

--- An ML-KEM key signs, verifies and agrees on nothing, and has no JWK;
--- another key neither encapsulates nor decapsulates. Each raises, naming
--- what does.
local function test_an_ml_kem_key_does_only_what_a_kem_does()
  local key = Key.generate("ml-kem-768")
  local function raises(expected: string, f: function())
    local ok, why = pcall(f)
    assert(not ok and tostring(why):find(expected, 1, true) ~= nil, tostring(why))
  end
  raises("an ML-KEM key signs nothing", function() key:sign("m") end)
  raises("no JSON Web Key", function() key.public:jwk() end)
  raises("agree takes two X25519 keys", function() local _, _ = key:agree(key.public) end)
  assert(not key.public:verify("m", string.rep("\0", 64)))
  local ed = Key.generate("ed25519")
  raises("only an ML-KEM-768 key encapsulates, not ed25519", function()
    local _, _ = ed.public:encapsulate()
  end)
  raises("only an ML-KEM-768 key decapsulates, not ed25519", function()
    local _, _ = ed:decapsulate("")
  end)
end

--- Its key reads back from PEM (PKCS #8, RFC 9935's seed form), and from
--- the form that holds both seed and expanded key when they agree; its
--- SPKI names id-alg-ml-kem-768.
local function test_an_ml_kem_key_reads_back_from_pem_and_names_its_oid()
  local key = Key.generate("ml-kem-768")
  local read = assert(Key.decode(key:pem()))
  assert(read.alg == "ml-kem-768" and read.secret == key.secret and read.public.bytes == key.public.bytes)
  local oid = Der.oid("2.16.840.1.101.3.4.4.2")
  local function pkcs8(private: string): string
    return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), Der.sequence(oid), Der.element(0x04, private)))
  end
  assert(key:pem() == pkcs8(Der.element(0x80, key.secret)))
  local expanded = raw_cipher.mlkem_expanded(key.secret)
  assert(#expanded == 2400)
  local both = assert(Key.decode(pkcs8(Der.sequence(Der.element(0x04, key.secret), Der.element(0x04, expanded)))))
  assert(both.secret == key.secret)
  local _, mismatch = Key.decode(pkcs8(Der.sequence(Der.element(0x04, key.secret),
    Der.element(0x04, string.rep("x", 2400)))))
  assert(mismatch!.message:find("ML-KEM private key's expanded key is not the one its seed expands to", 1, true),
    mismatch!.message)
  local _, alone = Key.decode(pkcs8(Der.element(0x04, expanded)))
  assert(alone!.message:find("ML-KEM private key holds its seed", 1, true), alone!.message)
  local _, short = Key.decode(pkcs8(Der.element(0x80, key.secret:sub(2))))
  assert(short!.message:find("64 bytes", 1, true), short!.message)
  local spki = key.public:spki()
  assert(spki:find(oid, 1, true) ~= nil and spki:sub(-1184) == key.public.bytes)
end

--- RFC 5958's OneAsymmetricKey (PKCS #8 version 2) may carry the public
--- key beside the private one; it must be the one the private key
--- derives (RFC 9935 section 6), else the key is refused. Only version 2
--- holds one, and nothing but attributes and it follows the private key.
local function test_a_pkcs8_public_key_must_be_the_private_keys_own()
  local key = Key.generate("ml-kem-768")
  local other = Key.generate("ml-kem-768")
  local oid = Der.oid("2.16.840.1.101.3.4.4.2")
  local function v2(version: string, ...: string): string
    return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned(version), Der.sequence(oid),
      Der.element(0x04, Der.element(0x80, key.secret)), ...))
  end
  local own = Der.element(0x81, "\0" .. key.public.bytes)
  local read = assert(Key.decode(v2("\1", own)))
  assert(read.secret == key.secret and read.public.bytes == key.public.bytes)
  local attributes = Der.element(0xa0, Der.sequence(Der.oid("1.2.840.113549.1.9.9.20"), Der.element(0x31, "")))
  assert(assert(Key.decode(v2("\1", attributes, own))).secret == key.secret)
  assert(assert(Key.decode(v2("\0", attributes))).secret == key.secret)
  assert(assert(Key.decode(v2("\1", attributes))).secret == key.secret)
  local cases: {{string}} = {
    { v2("\1", Der.element(0x81, "\0" .. other.public.bytes)), "publicKey is not the one its private key derives" },
    { v2("\1", Der.element(0x81, "\0" .. key.public.bytes:sub(2))), "publicKey is not the one its private key derives" },
    { v2("\0", own), "is version 2 (1), not version 1 (0)" },
    { v2("\1", Der.element(0x81, "\1" .. key.public.bytes)), "a BIT STRING of whole bytes" },
    { v2("\1", Der.element(0x81, "\0")), "an empty publicKey" },
    { v2("\1", own, attributes), "holds only attributes [0] and a publicKey [1]" },
    { v2("\1", own, own), "holds only attributes [0] and a publicKey [1]" },
    { v2("\0", Der.NULL), "holds only attributes [0] and a publicKey [1]" },
  }
  for i, case in ipairs(cases) do
    local refused, why = Key.decode(assert(case[1]))
    assert(refused == nil and why!.message:find(assert(case[2]), 1, true) ~= nil, tostring(i) .. ": " .. tostring(why))
  end
end

--- The DER PrivateKeyInfo body (algorithm identifier and private key) of
--- `key`, as RFC 5208 and its algorithm's RFC spell it.
local function pkcs8_parts(key: Key.Secret): (string, string)
  if key.alg == "p256" then
    return Der.sequence(Der.oid("1.2.840.10045.2.1"), Der.oid("1.2.840.10045.3.1.7")),
      Der.element(0x04, Der.sequence(Der.unsigned("\1"), Der.element(0x04, key.secret)))
  end
  if key.alg == "rsa" then
    return Der.sequence(Der.oid("1.2.840.113549.1.1.1"), Der.NULL), Der.element(0x04, key.secret)
  end
  if key.alg == "ed25519" or key.alg == "x25519" then
    local oid = if key.alg == "ed25519" then "1.3.101.112" else "1.3.101.110" end
    return Der.sequence(Der.oid(oid)), Der.element(0x04, Der.element(0x04, key.secret))
  end
  local oid = if key.alg == "ml-kem-768" then "2.16.840.1.101.3.4.4.2" else "2.16.840.1.101.3.4.3.17" end
  return Der.sequence(Der.oid(oid)), Der.element(0x04, Der.element(0x80, key.secret))
end

--- Each algorithm's publicKey is compared in the form Key.Public.bytes
--- holds it: a key's own reads, another key's of the same algorithm is
--- refused.
local function test_each_algorithms_pkcs8_public_key_is_compared_in_its_own_form()
  local algs: {Key.Alg} = { "ed25519", "x25519", "p256", "rsa", "ml-dsa-44", "ml-kem-768" }
  for _, alg in ipairs(algs) do
    local key, other = Key.generate(alg), Key.generate(alg)
    local algorithm, private = pkcs8_parts(key)
    local function v2(public: string): string
      return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\1"), algorithm, private,
        Der.element(0x81, "\0" .. public)))
    end
    local read = assert(Key.decode(v2(key.public.bytes)))
    assert(read.alg == alg and read.public.bytes == key.public.bytes, alg)
    local refused, why = Key.decode(v2(other.public.bytes))
    assert(refused == nil and why!.message:find("publicKey is not the one its private key derives", 1, true) ~= nil,
      alg .. ": " .. tostring(why))
  end
end

--- RFC 8410 section 10.3's Ed25519 key: version 2, with attributes and the
--- public key, which is the one its seed derives.
local RFC_8410_ED25519 <const> = [[
-----BEGIN PRIVATE KEY-----
MHICAQEwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
oB8wHQYKKoZIhvcNAQkJFDEPDA1DdXJkbGUgQ2hhaXJzgSEAGb9ECWmEzf6FQbrB
Z9w7lshQhqowtrbLDFw4rXAxZuE=
-----END PRIVATE KEY-----
]]

local function test_rfc_8410s_ed25519_key_with_its_public_key_reads()
  local key = assert(Key.decode(RFC_8410_ED25519))
  assert(key.alg == "ed25519")
  assert(Codec.hex(key.public.bytes) == "19bf44096984cdfe8541bac167dc3b96c85086aa30b6b6cb0c5c38ad703166e1",
    Codec.hex(key.public.bytes))
end

--- One signature of a short message by a key of `alg`.
local function signs(b: Bench.B, alg: Key.Alg)
  local key = Key.generate(alg)
  b.reset()
  for _ = 1, b.n do
    local _ = key:sign("message")
  end
end

local function bench_sign_p256(b: Bench.B) signs(b, "p256") end
local function bench_sign_ml_dsa_44(b: Bench.B) signs(b, "ml-dsa-44") end
local function bench_sign_ml_dsa_65(b: Bench.B) signs(b, "ml-dsa-65") end
local function bench_generate_ml_dsa_65(b: Bench.B)
  for _ = 1, b.n do
    local _ = Key.generate("ml-dsa-65")
  end
end
