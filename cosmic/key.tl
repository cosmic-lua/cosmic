--- Keys: keys that sign and keys that check signatures, keys that
--- agree on a shared secret, and keys that carry one, one model for
--- every module that takes one.
--- [`cosmic.acme`] signs its requests with a [`Key.Secret`], and
--- [`cosmic.jose`] signs tokens with one. These algorithms are here,
--- each named as an argument:
---
--- - "ed25519": Ed25519 (RFC 8032), which JOSE calls EdDSA. It is pure
---   Ed25519, over the message itself; the prehashed and context
---   variants (Ed25519ph, Ed25519ctx) are not here.
--- - "p256": ECDSA over the NIST curve P-256 with SHA-256, which JOSE
---   calls ES256 and X.509 ecdsa-with-SHA256, for a certificate
---   authority or an ACME server that takes no Ed25519.
--- - "rsa": RSA PKCS #1 v1.5 with SHA-256 (RFC 8017), which JOSE calls
---   RS256 and X.509 sha256WithRSAEncryption, for a peer that takes RSA
---   alone. It is much slower than the others: prefer P-256 where the
---   peer takes it. The same key signs and checks RSASSA-PSS, which JOSE
---   calls PS256, through [`Secret.sign_pss`] and [`Public.verify_pss`].
--- - "x25519": X25519 (RFC 7748), which signs nothing: two parties
---   [`Secret.agree`] on a secret from each one's key and the other's
---   public key.
--- - "ml-dsa-44", "ml-dsa-65" and "ml-dsa-87": ML-DSA (FIPS 204), a
---   signature a quantum computer does not break, at three strengths;
---   prefer "ml-dsa-65". It signs the message itself (pure ML-DSA) under
---   an empty context string. Its keys and signatures are large (a
---   public key of 1952 bytes and a signature of 3309 for ML-DSA-65),
---   and few peers take it yet: no public CA issues for it, and its
---   JOSE names are still a draft, so [`cosmic.jose`] does not sign with
---   it.
--- - "ml-kem-768": ML-KEM-768 (FIPS 203), a key encapsulation a quantum
---   computer does not break, which signs nothing: anyone with the
---   public key [`Public.encapsulate`]s a fresh 32-byte secret into a
---   ciphertext that only the secret key [`Secret.decapsulate`]s. Pair
---   it with X25519 (both secrets through one [`Hash.hkdf`]) to keep a
---   recorded exchange private if either holds, as TLS's
---   X25519MLKEM768 does. Its keys are large: a public key of 1184 bytes
---   and a ciphertext of 1088.
---
---     local key = Key.generate("ed25519")
---     local signature = key:sign("message")
---     assert(key.public:verify("message", signature))
---
--- - [`Key.generate`] draws a new secret key.
--- - [`Key.decode`] reads one from PEM, as [`Secret.pem`] writes it or
---   as OpenSSL does.
--- - [`Key.secret`] makes one of its secret's bytes.
--- - [`Key.public`] makes a public key of bytes from anyone.
---
--- A secret key is the whole secret: draw it here, never from a
--- password or a seeded generator; keep its PEM in a file only its owner
--- reads, and never log or print it whole. `tostring` of a key shows its
--- algorithm alone.
---
--- Ed25519 and RSA signing is deterministic: a key and a message always
--- give the same signature. P-256 and ML-DSA signing is not: each
--- signature draws fresh random bytes, mixed with the secret and the
--- message, so two signatures of one message differ and both verify.

local Codec = require("cosmic.codec")
local Der = require("internal.cosmic.der")
local Failure = require("cosmic.failure")
local Hash = require("cosmic.hash")
local Json = require("cosmic.json")
local Rand = require("cosmic.rand")
-- The raw modules behind every function here live under the reserved
-- `internal.cosmic.` namespace -- see cosmic/store.tl for why they are
-- off the public surface.
local raw_cipher = require("internal.cosmic.cipher")
local raw_sign = require("internal.cosmic.sign")

--- The algorithm of a key.
local enum Alg
  "ed25519"
  "p256"
  "rsa"
  "x25519"
  "ml-dsa-44"
  "ml-dsa-65"
  "ml-dsa-87"
  "ml-kem-768"
end

local OID_ED25519 <const> = "1.3.101.112"
local OID_X25519 <const> = "1.3.101.110"
local OID_EC_PUBLIC_KEY <const> = "1.2.840.10045.2.1"
local OID_P256 <const> = "1.2.840.10045.3.1.7"
local OID_RSA_ENCRYPTION <const> = "1.2.840.113549.1.1.1"
--- id-alg-ml-kem-768 (RFC 9935).
local OID_ML_KEM_768 <const> = "2.16.840.1.101.3.4.4.2"
--- The sizes of an ML-KEM-768 key (FIPS 203): the seed d || z it expands
--- from, and its public (encapsulation) key.
local MLKEM_SEED <const> = 64
local MLKEM_PUBLIC <const> = 1184

--- An ML-DSA parameter set: its level as the raw module takes it, the
--- size of its public key, and its object identifier (RFC 9881).
local record MlDsa
  level: integer
  public_size: integer
  oid: string
end

--- The parameter set of each ML-DSA algorithm.
local MLDSA <const>: {Alg: MlDsa} = {
  ["ml-dsa-44"] = { level = 44, public_size = 1312, oid = "2.16.840.1.101.3.4.3.17" },
  ["ml-dsa-65"] = { level = 65, public_size = 1952, oid = "2.16.840.1.101.3.4.3.18" },
  ["ml-dsa-87"] = { level = 87, public_size = 2592, oid = "2.16.840.1.101.3.4.3.19" },
}

--- The numbers of an RSA public key, each unsigned big-endian with no
--- leading zero.
local record RsaNumbers
  n: string
  e: string
end

--- The modulus n and the exponent e of the DER RSAPublicKey `public`, or
--- nil.
local function rsa_numbers(public: string): RsaNumbers?
  local numbers = Der.sequence_of(public)
  local n = if numbers == nil then nil else numbers[1] end
  local e = if numbers == nil then nil else numbers[2] end
  if numbers == nil or #numbers ~= 2 or n == nil or e == nil or n.tag ~= 0x02 or e.tag ~= 0x02 then
    return nil
  end
  return { n = (n.content:gsub("^\0+", "")), e = (e.content:gsub("^\0+", "")) }
end

--- A public key: one that checks signatures, or for X25519 the half a
--- party sends the other. Every argument of [`verify`] may come from
--- anyone.
local class Public
  --- Its algorithm.
  alg: Alg
  --- The key's bytes: the 32 bytes of an Ed25519 or X25519 key, the
  --- 65-byte uncompressed point of a P-256 key as SEC 1 spells it (the
  --- byte 0x04, then X and Y as 32 big-endian bytes each), the DER
  --- RSAPublicKey of an RSA key (RFC 8017 appendix A.1.1: the SEQUENCE of
  --- the modulus n and the exponent e), the raw public key of an ML-DSA
  --- key (FIPS 204's pkEncode: 1312, 1952 or 2592 bytes), the
  --- encapsulation key of an ML-KEM-768 key (FIPS 203's ek: 1184 bytes).
  bytes: string

  --- Whether `signature` is one of `message` under this key, as
  --- [`Secret.sign`] makes it. False for bytes that do not verify, and
  --- nothing raises, a signature of the wrong size included; an X25519
  --- or ML-KEM key verifies nothing.
  ---
  --- - Ed25519 takes the stricter equation of RFC 8032 section 5.1.7:
  ---   R is the encoding of S·B - h·A, byte for byte. So an R that
  ---   differs from it by a point of small order, which the equation
  ---   times 8 takes, is refused: a signer that follows RFC 8032 makes
  ---   none. An S of the group order L or more is refused, so adding L
  ---   to a valid S makes no second signature; a key that is no point of
  ---   the curve, or whose encoding RFC 8032 refuses to decode (a y of
  ---   2^255 - 19 or more, or an x of 0 with the sign bit set), is
  ---   refused; and so is a key of small order, since under the neutral
  ---   point the signature of R neutral and S 0 would verify every
  ---   message.
  --- - P-256 refuses a point off the curve and an R or S of 0 or n or
  ---   more. Both S and n - S verify, as ECDSA has it: a signature is not
  ---   unique to its message, so do not take one as an identifier of what
  ---   was signed.
  --- - RSA refuses a key of fewer than 2048 bits or more than 4096, and a
  ---   signature not as long as the modulus.
  --- - ML-DSA checks a signature under the empty context string, as
  ---   [`Secret.sign`] makes it, and refuses one of the wrong size.
  ---
  ---     local ok = key.public:verify("message", signature)
  function verify(self, message: string, signature: string): boolean
    if self.alg == "ed25519" then return raw_sign.ed25519_verify(self.bytes, message, signature) end
    if self.alg == "p256" then return raw_sign.p256_verify(self.bytes, message, signature) end
    if self.alg == "rsa" then return raw_sign.rsa_verify(self.bytes, message, signature) end
    local mldsa = MLDSA[self.alg]
    if mldsa ~= nil then
      return raw_sign.mldsa_verify(mldsa.level, self.bytes, message, signature)
    end
    return false
  end

  --- Whether `signature` is the RSASSA-PSS signature of `message` that
  --- [`Secret.sign_pss`] makes: SHA-256, MGF1 over SHA-256 and a salt of
  --- 32 bytes (RFC 8017 section 8.1), the form JWS PS256 takes (RFC 7518
  --- section 3.5). A salt of any other length is refused. False for any
  --- key but RSA, and as [`Public.verify`] answers for RSA; nothing
  --- raises.
  ---
  ---     local ok = key.public:verify_pss("message", key:sign_pss("message"))
  function verify_pss(self, message: string, signature: string): boolean
    if self.alg ~= "rsa" then return false end
    return raw_sign.rsa_pss_verify(self.bytes, message, signature)
  end

  --- A fresh 32-byte secret and the 1088-byte ciphertext that carries it
  --- to the holder of this ML-KEM-768 key (FIPS 203 ML-KEM.Encaps): send
  --- the ciphertext; [`Secret.decapsulate`] gives the holder the same
  --- secret, and nobody who saw only the public key and the ciphertext
  --- can compute it, a quantum computer included. Returns the ciphertext,
  --- then the secret. A Failure where the key fails FIPS 203's check of
  --- its coefficients, which a key from anyone may ([`Key.public`] has
  --- checked it already). Raises for any other key; AWS-LC ends the
  --- process when the system's entropy source fails.
  ---
  --- As with [`Secret.agree`], the secret is not a key yet: pass it
  --- through [`Hash.hkdf`], with the public key and the ciphertext, and
  --- nothing here says who holds the secret key.
  ---
  ---     local key = Key.generate("ml-kem-768")
  ---     local ciphertext, shared = assert(key.public:encapsulate())
  ---     assert(key:decapsulate(ciphertext) == shared)
  function encapsulate(self): (string, string) | (nil, Failure)
    if self.alg ~= "ml-kem-768" then
      error(("key: only an ML-KEM-768 key encapsulates, not %s"):format(self.alg), 2)
    end
    local ciphertext, shared = raw_cipher.mlkem_encapsulate(self.bytes)
    if ciphertext == nil then
      return nil, Failure.new("key: " .. (shared.message:gsub("^cipher: ", "")))
    end
    return ciphertext, shared
  end

  --- The members of its JSON Web Key (RFC 7517) that RFC 7638 takes a
  --- thumbprint over, base64url: `crv`, `kty` and `x` for Ed25519 and
  --- X25519 (RFC 8037); `crv`, `kty`, `x` and `y` for P-256; `e`, `kty`
  --- and `n` for RSA; `alg` ("ML-DSA-65" and the like), `kty` of "AKP"
  --- and `pub` for ML-DSA, as the draft for ML-DSA in JOSE and COSE
  --- (draft-ietf-cose-dilithium) has them. Raises for ML-KEM, which
  --- has no JSON Web Key yet.
  ---
  ---     local jwk = key.public:jwk()
  ---     assert(jwk["kty"] == "EC" and jwk["crv"] == "P-256")
  function jwk(self): {string: string}
    if self.alg == "ed25519" then
      return { crv = "Ed25519", kty = "OKP", x = Codec.base64url(self.bytes) }
    end
    if self.alg == "x25519" then
      return { crv = "X25519", kty = "OKP", x = Codec.base64url(self.bytes) }
    end
    if self.alg == "p256" then
      return {
        crv = "P-256",
        kty = "EC",
        x = Codec.base64url(self.bytes:sub(2, 33)),
        y = Codec.base64url(self.bytes:sub(34, 65)),
      }
    end
    local mldsa = MLDSA[self.alg]
    if mldsa ~= nil then
      return { alg = "ML-DSA-" .. tostring(mldsa.level), kty = "AKP", pub = Codec.base64url(self.bytes) }
    end
    if self.alg == "ml-kem-768" then error("key: an ML-KEM key has no JSON Web Key yet", 2) end
    local numbers = assert(rsa_numbers(self.bytes))
    return { e = Codec.base64url(numbers.e), kty = "RSA", n = Codec.base64url(numbers.n) }
  end

  --- The RFC 7638 thumbprint of its JWK: the base64url SHA-256 of
  --- [`jwk`]'s members in the order of their names, as JSON with no
  --- space. 43 characters. Raises for ML-KEM, as [`jwk`] does.
  ---
  ---     assert(#key.public:thumbprint() == 43)
  function thumbprint(self): string
    local members: mut {string} = {}
    for name, value in pairs(self:jwk()) do
      members[#members + 1] = Json.quote(name) .. ":" .. Json.quote(value)
    end
    table.sort(members)
    return Codec.base64url(Hash.sha256("{" .. table.concat(members, ",") .. "}"))
  end

  --- Its DER SubjectPublicKeyInfo (RFC 5280, RFC 8410 for Ed25519 and
  --- X25519, RFC 9881 for ML-DSA, RFC 9935 for ML-KEM): the form a certificate and a
  --- certificate signing request name it in.
  function spki(self): string
    local mldsa = MLDSA[self.alg]
    local algorithm =
      if mldsa ~= nil then Der.sequence(Der.oid(mldsa.oid))
        elseif self.alg == "ed25519" then Der.sequence(Der.oid(OID_ED25519))
        elseif self.alg == "x25519" then Der.sequence(Der.oid(OID_X25519))
        elseif self.alg == "ml-kem-768" then Der.sequence(Der.oid(OID_ML_KEM_768))
        elseif self.alg == "p256" then Der.sequence(Der.oid(OID_EC_PUBLIC_KEY), Der.oid(OID_P256))
        else Der.sequence(Der.oid(OID_RSA_ENCRYPTION), Der.NULL) end
    return Der.sequence(algorithm, Der.bits(self.bytes))
  end

  --- Its algorithm and not its bytes: `Key.Public (p256)`.
  function __tostring(self): string
    return "Key.Public (" .. self.alg .. ")"
  end
end

--- `signer`, the parsed secret of a key of `alg`. Raises, at the caller of
--- the method that asks, for a table a program wrote as a key without one.
local function signer_of(alg: Alg, signer: raw_sign.SigningKey?): raw_sign.SigningKey
  if signer == nil then
    error(("key: this %s key holds no parsed secret: make it with Key.secret, Key.decode or Key.generate"):format(alg), 3)
  end
  return signer
end

--- A secret key: what [`Key.generate`], [`Key.decode`] and [`Key.secret`]
--- return.
local class Secret
  --- Its algorithm.
  alg: Alg
  --- Its public key.
  public: Public
  --- Internal: the secret's bytes, as [`Key.secret`] takes them (for
  --- ML-DSA, the 32-byte seed the key pair expands from; for ML-KEM, the
  --- 64-byte seed d || z). Read them
  --- through [`pem`].
  secret: string
  --- Internal: `secret` as the core signs with it, read once, for an
  --- Ed25519 or RSA key; nil for the others.
  signer: raw_sign.SigningKey?

  --- The signature of `message`, of any length: 64 bytes for Ed25519;
  --- for P-256, the ECDSA signature of the SHA-256 of `message` as R
  --- then S, 32 big-endian bytes each, the form JWS ES256 takes (RFC 7518
  --- section 3.4; a DER signature, as X.509 takes one, is the same two
  --- integers in an ASN.1 SEQUENCE); for RSA, the RSASSA-PKCS1-v1_5
  --- signature of its SHA-256 (RFC 8017 section 8.2), as many bytes as
  --- the modulus; for ML-DSA, the signature of `message` itself under the
  --- empty context string (FIPS 204 ML-DSA.Sign, hedged), 2420, 3309 or
  --- 4627 bytes. Raises for an X25519 or ML-KEM key, which signs nothing. AWS-LC
  --- draws each P-256 nonce and ML-DSA's random bytes, blinds its work on
  --- an RSA secret with random values, and ends the process when the
  --- system's entropy source fails.
  ---
  ---     local signature = key:sign("message")
  function sign(self, message: string): string
    if self.alg == "ed25519" then
      return raw_sign.ed25519(signer_of(self.alg, self.signer), message)
    end
    if self.alg == "rsa" then return raw_sign.rsa(signer_of(self.alg, self.signer), message) end
    if self.alg == "p256" then return raw_sign.p256(self.secret, message) end
    local mldsa = MLDSA[self.alg]
    if mldsa ~= nil then return raw_sign.mldsa(mldsa.level, self.secret, message) end
    if self.alg == "ml-kem-768" then
      error("key: an ML-KEM key signs nothing: it decapsulates the secret a ciphertext carries", 2)
    end
    error("key: an X25519 key signs nothing: it agrees on a secret with another", 2)
  end

  --- The 32-byte secret `ciphertext` carries to this ML-KEM-768 key, as
  --- [`Public.encapsulate`] made it (FIPS 203 ML-KEM.Decaps). A
  --- ciphertext of 1088 bytes that was not made for this key gives
  --- another secret, never a failure (FIPS 203's implicit rejection): the
  --- parties learn of a mismatch when what they seal under it does not
  --- open. A Failure for a ciphertext of another size. Raises for any
  --- other key.
  ---
  ---     local shared = assert(key:decapsulate(ciphertext))
  function decapsulate(self, ciphertext: string): (string) | (nil, Failure)
    if self.alg ~= "ml-kem-768" then
      error(("key: only an ML-KEM-768 key decapsulates, not %s"):format(self.alg), 2)
    end
    local shared, why = raw_cipher.mlkem_decapsulate(self.secret, ciphertext)
    if shared == nil then
      return nil, Failure.new("key: " .. (why.message:gsub("^cipher: ", "")))
    end
    return shared
  end

  --- The RSASSA-PSS signature of `message` (RFC 8017 section 8.1):
  --- SHA-256, MGF1 over SHA-256 and a 32-byte salt drawn anew each time,
  --- as many bytes as the modulus; [`Public.verify_pss`] checks it. JWS
  --- calls it PS256. Raises for any key but RSA.
  ---
  ---     local signature = key:sign_pss("message")
  function sign_pss(self, message: string): string
    if self.alg ~= "rsa" then
      error(("key: only an RSA key signs RSASSA-PSS, not %s"):format(self.alg), 2)
    end
    return raw_sign.rsa_pss(signer_of(self.alg, self.signer), message)
  end

  --- The 32-byte secret this X25519 key and `peer`, the other party's
  --- public key, share: the peer computes the same bytes from its own key
  --- and this key's public key, and nobody who saw only the public keys
  --- can. X25519 is not quantum-safe: a quantum computer can compute the
  --- secret from a recording of the public keys, so a secret that must
  --- stay private for years needs a post-quantum exchange as well.
  --- A Failure when `peer` is a point of low order, which makes the
  --- secret all zero bytes whatever this key is: a peer that sends one
  --- is choosing the secret, not agreeing on it. Raises unless both keys
  --- are X25519, and when the system's entropy source fails.
  ---
  --- The secret is not a key yet. Pass it through a key derivation
  --- ([`Hash.hkdf`]), together with both public keys, and use what that
  --- returns as [`Cipher.seal`]'s key. Public keys are not authenticated
  --- here: a party that must know who the peer is checks the peer's
  --- public key against one it already trusts.
  ---
  ---     local mine, theirs = Key.generate("x25519"), Key.generate("x25519")
  ---     assert(assert(mine:agree(theirs.public)) == assert(theirs:agree(mine.public)))
  function agree(self, peer: Public): (string) | (nil, Failure)
    if self.alg ~= "x25519" or peer.alg ~= "x25519" then
      error(("key: agree takes two X25519 keys, not %s and %s"):format(self.alg, peer.alg), 2)
    end
    local shared, why = raw_cipher.x25519(self.secret, peer.bytes)
    if shared == nil then
      return nil, Failure.new("key: " .. (why.message:gsub("^cipher: ", "")))
    end
    return shared
  end

  --- The key as PEM, the form [`Key.decode`] reads back and a web server
  --- reads a certificate's key in: "EC PRIVATE KEY" (SEC 1) for P-256,
  --- "RSA PRIVATE KEY" (PKCS #1) for RSA, "PRIVATE KEY" (PKCS #8, RFC
  --- 8410) for Ed25519 and X25519, "PRIVATE KEY" (PKCS #8, RFC 9881) for
  --- ML-DSA, "PRIVATE KEY" (PKCS #8, RFC 9935) for ML-KEM, each holding
  --- the seed alone. It holds the secret.
  ---
  ---     assert(Fs.write("key.pem", key:pem(), tonumber("600", 8)))
  function pem(self): string
    if self.alg == "ed25519" or self.alg == "x25519" then
      local oid = if self.alg == "ed25519" then OID_ED25519 else OID_X25519 end
      return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), Der.sequence(Der.oid(oid)),
        Der.element(0x04, Der.element(0x04, self.secret))))
    end
    local mldsa = MLDSA[self.alg]
    if mldsa ~= nil then
      -- RFC 9881's ML-DSA-PrivateKey in its seed form: [0] IMPLICIT
      -- OCTET STRING of the 32-byte seed.
      return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), Der.sequence(Der.oid(mldsa.oid)),
        Der.element(0x04, Der.element(0x80, self.secret))))
    end
    if self.alg == "ml-kem-768" then
      -- RFC 9935's ML-KEM-PrivateKey in its seed form, as ML-DSA's.
      return Der.pem("PRIVATE KEY", Der.sequence(Der.unsigned("\0"), Der.sequence(Der.oid(OID_ML_KEM_768)),
        Der.element(0x04, Der.element(0x80, self.secret))))
    end
    if self.alg == "p256" then
      return Der.pem("EC PRIVATE KEY", Der.sequence(Der.unsigned("\1"), Der.element(0x04, self.secret),
        Der.element(0xa0, Der.oid(OID_P256)), Der.element(0xa1, Der.bits(self.public.bytes))))
    end
    return Der.pem("RSA PRIVATE KEY", self.secret)
  end

  --- Its algorithm and not its secret, so a key printed or logged by
  --- mistake shows nothing: `Key.Secret (p256)`.
  function __tostring(self): string
    return "Key.Secret (" .. self.alg .. ")"
  end
end

local record Key
  type Alg = Alg
  type Public = Public
  type Secret = Secret

  --- What [`Key.generate`] takes.
  record GenerateOptions
    --- The size of an RSA key: 2048 (the default), 3072 or 4096.
    bits?: integer
  end
end

--- A failure the raw modules raise, as `sign: why` or `cipher: why`, as
--- this module's.
local function refusal(raised: any): string
  local message = tostring(raised)
  return "key: " .. (message:match("sign: (.*)$") or message:match("cipher: (.*)$") or message)
end

--- The key of `alg` whose secret is `secret`, or nil and why it is
--- refused.
local function make(alg: Alg, secret: string): Secret?, string
  local function made(public: string, signer?: raw_sign.SigningKey): Secret
    return { alg = alg, secret = secret, signer = signer, public = { alg = alg, bytes = public } }
  end
  local ok, value = pcall(function(): Secret
    if alg == "ed25519" then
      local signer = raw_sign.ed25519_key(secret)
      return made(raw_sign.ed25519_public(signer), signer)
    end
    if alg == "rsa" then
      local signer = raw_sign.rsa_key(secret)
      return made(raw_sign.rsa_public(signer), signer)
    end
    if alg == "x25519" then return made(raw_cipher.x25519_public(secret)) end
    if alg == "p256" then return made(raw_sign.p256_public(secret)) end
    local mldsa = MLDSA[alg]
    if mldsa ~= nil then return made(raw_sign.mldsa_public(mldsa.level, secret)) end
    return made(raw_cipher.mlkem_public(secret))
  end)
  if not ok then return nil, refusal(value) end
  return value, ""
end

--- Raises unless `alg` is an algorithm of [`Key.Alg`].
local function check_alg(alg: Alg)
  if alg ~= "ed25519" and alg ~= "p256" and alg ~= "rsa" and alg ~= "x25519" and MLDSA[alg] == nil and
      alg ~= "ml-kem-768" then
    error(("key: the algorithm is \"ed25519\", \"p256\", \"rsa\", \"x25519\", \"ml-dsa-44\", \"ml-dsa-65\", \"ml-dsa-87\" or \"ml-kem-768\", not %q"):format(tostring(alg)), 3)
  end
end

--- A new key of `alg`, drawn from the system's entropy. An RSA key is
--- of `opts.bits`, and drawing one takes a while, up to seconds for 4096
--- bits. Raises on an algorithm or bits not listed, and when the entropy
--- source fails for an Ed25519 or X25519 key; for a P-256 or RSA key,
--- AWS-LC ends the process instead.
---
---     local key = Key.generate("ed25519")
---     local big = Key.generate("rsa", { bits = 4096 })
function Key.generate(alg: Key.Alg, opts?: Key.GenerateOptions): Key.Secret
  check_alg(alg)
  local bits = if opts == nil then nil else opts.bits end
  if bits ~= nil and alg ~= "rsa" then
    error(("key: bits is the size of an RSA key, not of a %s key"):format(alg), 2)
  end
  local secret: string
  if alg == "ed25519" or alg == "x25519" or MLDSA[alg] ~= nil then
    -- Any 32 bytes are a key of these: X25519 clamps its scalar (RFC
    -- 7748 section 5), and an Ed25519 or ML-DSA seed is hashed.
    secret = assert(Rand.entropy(32))
  elseif alg == "ml-kem-768" then
    -- FIPS 203's d and z, each 32 random bytes.
    secret = assert(Rand.entropy(MLKEM_SEED))
  elseif alg == "p256" then
    -- A scalar from 1 to n - 1: 32 bytes of entropy fall outside that
    -- range about once in 2^32.
    secret = raw_sign.p256_secret()
  else
    local ok, drawn = pcall(raw_sign.rsa_secret, bits)
    if not ok then error(refusal(drawn), 2) end
    secret = drawn
  end
  return (assert(make(alg, secret)))
end

--- The key of `alg` over `bytes`, its secret: a 32-byte Ed25519 seed
--- (RFC 8032's private key), 32 bytes of X25519 (RFC 7748), a 32-byte
--- big-endian P-256 scalar from 1 to n - 1, or a DER RSAPrivateKey (PKCS
--- #1, the form `openssl genrsa -traditional` writes) of 2048 to 4096
--- bits, or the 32-byte seed of an ML-DSA key (FIPS 204's ξ, which
--- ML-DSA.KeyGen_internal expands), or the 64-byte seed d || z of an
--- ML-KEM-768 key (FIPS 203's ML-KEM.KeyGen_internal). Any 32 bytes are an X25519 key:
--- RFC 7748 clamps the bits it does not use. A Failure where the bytes are none of these. Raises on
--- an algorithm not listed.
---
---     local key = assert(Key.secret("ed25519", (assert(Rand.entropy(32)))))
function Key.secret(alg: Key.Alg, bytes: string): (Key.Secret) | (nil, Failure)
  check_alg(alg)
  local key, why = make(alg, bytes)
  if key == nil then return nil, Failure.new(why) end
  return key
end

--- The public key of `alg` over `bytes`, which may come from anyone, as
--- [`Public.bytes`] says: 32 bytes for Ed25519 and X25519, a 65-byte
--- point that starts with 0x04 for P-256, a DER RSAPublicKey for RSA,
--- 1312, 1952 or 2592 bytes for ML-DSA-44, -65 or -87, 1184 bytes for
--- ML-KEM-768. A Failure on bytes of another size or shape, and on an
--- ML-KEM key that fails FIPS 203's check of its coefficients. A P-256 point off the curve, or an
--- RSA modulus of the wrong size, is read here and refused by
--- [`Public.verify`]. Raises on an algorithm not listed.
---
---     local public = assert(Key.public("ed25519", bytes))
function Key.public(alg: Key.Alg, bytes: string): (Key.Public) | (nil, Failure)
  check_alg(alg)
  if (alg == "ed25519" or alg == "x25519") and #bytes ~= 32 then
    local name = if alg == "ed25519" then "Ed25519" else "X25519" end
    return nil, Failure.new(("key: an %s public key is 32 bytes, not %d"):format(name, #bytes))
  end
  if alg == "p256" and (#bytes ~= 65 or bytes:byte(1) ~= 0x04) then
    return nil, Failure.new("key: a P-256 public key is 65 bytes that start with 0x04")
  end
  local mldsa = MLDSA[alg]
  if mldsa ~= nil and #bytes ~= mldsa.public_size then
    return nil, Failure.new(("key: an ML-DSA-%d public key's length in bytes is %d, not %d"):format(
      mldsa.level, mldsa.public_size, #bytes))
  end
  if alg == "ml-kem-768" then
    if #bytes ~= MLKEM_PUBLIC then
      return nil, Failure.new(("key: an ML-KEM-768 public key's length in bytes is %d, not %d"):format(
        MLKEM_PUBLIC, #bytes))
    end
    -- FIPS 203's input check (section 7.2), which AWS-LC makes as it
    -- encapsulates (mlk_kem_check_pk): a trial of fixed randomness,
    -- which draws nothing, whose secret is dropped.
    local checked, why = raw_cipher.mlkem_encapsulate(bytes, string.rep("\0", 32))
    if checked == nil then
      return nil, Failure.new("key: " .. (why.message:gsub("^cipher: ", "")))
    end
  end
  if alg == "rsa" and rsa_numbers(bytes) == nil then
    return nil, Failure.new("key: an RSA public key is a DER RSAPublicKey: a SEQUENCE of n and e")
  end
  local key: Public = { alg = alg, bytes = bytes }
  return key
end

--- Whether `point` is the P-256 point `own` (uncompressed), itself or
--- compressed (SEC 1 section 2.3.3).
local function p256_point_is(point: string, own: string): boolean
  if point == own then return true end
  local odd = (own:byte(65) or 0) % 2
  return #point == 33 and point:sub(2) == own:sub(2, 33) and point:byte(1) == 2 + odd
end

--- The P-256 key of the DER ECPrivateKey `der_bytes` (SEC 1 section
--- C.4) whose curve, where it or `curve` names one, is P-256, or nil and
--- why. Where both name one, they name the same. A publicKey it holds,
--- uncompressed or compressed, must be the point its secret derives.
local function sec1_key(der_bytes: string, curve?: string): Key.Secret?, string
  local parts = Der.sequence_of(der_bytes)
  local version = if parts == nil then nil else parts[1] end
  local secret = if parts == nil then nil else parts[2] end
  if parts == nil or version == nil or version.tag ~= 0x02 or version.content ~= "\1" or
      secret == nil or secret.tag ~= 0x04 or #secret.content == 0 then
    return nil, "key: not an EC private key: no SEC 1 ECPrivateKey"
  end
  local named = curve
  local point = ""
  local at = 3
  local parameters = parts[at]
  if parameters ~= nil and parameters.tag == 0xa0 then
    if curve ~= nil and parameters.content ~= curve then
      return nil, "key: an EC private key's parameters [0] name another curve than its algorithm"
    end
    named = parameters.content
    at = at + 1
  end
  local field = parts[at]
  if field ~= nil and field.tag == 0xa1 then
    local bits = Der.read(field.content, 1)
    if bits == nil or bits.tag ~= 0x03 or bits.after ~= #field.content + 1 or
        bits.content:byte(1) ~= 0 or #bits.content < 2 then
      return nil, "key: an EC private key's publicKey [1] is a BIT STRING of whole bytes"
    end
    point = bits.content:sub(2)
    at = at + 1
  end
  if parts[at] ~= nil then
    return nil, "key: an EC private key holds only parameters [0] and a publicKey [1] after its secret"
  end
  if named ~= nil and named ~= Der.oid(OID_P256) then
    return nil, "key: an EC key is on P-256, not another curve"
  end
  if #secret.content > 32 then return nil, "key: a P-256 secret is 32 bytes at most" end
  local key, why = make("p256", string.rep("\0", 32 - #secret.content) .. secret.content)
  if key == nil then return nil, why end
  if point ~= "" and not p256_point_is(point, key.public.bytes) then
    return nil, "key: an EC private key's publicKey is not the one its secret derives"
  end
  return key, ""
end

--- The ML-DSA algorithm whose object identifier, as DER, is `oid_der`,
--- or nil.
local function mldsa_of(oid_der: string): Alg?
  for alg, mldsa in pairs(MLDSA) do
    if Der.oid(mldsa.oid) == oid_der then return alg end
  end
  return nil
end

--- The seed of RFC 9881's ML-DSA-PrivateKey `bytes`: the seed form ([0]
--- IMPLICIT OCTET STRING), or the seed of the form that holds both the
--- seed and the expanded key, when the expanded key is the one the seed
--- of `alg` expands to, or nil and why. The expanded form alone holds no
--- seed, and a key here is its seed.
local function seed_of_private_key(alg: Alg, bytes: string): string?, string
  local name = if alg == "ml-kem-768" then "ML-KEM" else "ML-DSA" end
  local rfc = if alg == "ml-kem-768" then "RFC 9935's ML-KEM-PrivateKey" else "RFC 9881's ML-DSA-PrivateKey" end
  local whole = Der.read(bytes, 1)
  if whole == nil or whole.after ~= #bytes + 1 then
    return nil, "key: an " .. name .. " private key is " .. rfc
  end
  if whole.tag == 0x80 then return whole.content, "" end
  if whole.tag == 0x30 then
    local parts = Der.elements(whole.content)
    local seed = if parts == nil then nil else parts[1] end
    local expanded = if parts == nil then nil else parts[2] end
    if parts ~= nil and #parts == 2 and seed ~= nil and seed.tag == 0x04 and expanded ~= nil and
        expanded.tag == 0x04 then
      local ok, value = pcall(function(): string
        if alg == "ml-kem-768" then return raw_cipher.mlkem_expanded(seed.content) end
        return raw_sign.mldsa_expanded(assert(MLDSA[alg]).level, seed.content)
      end)
      if not ok then return nil, refusal(value) end
      if value ~= expanded.content then
        return nil, "key: an " .. name .. " private key's expanded key is not the one its seed expands to"
      end
      return seed.content, ""
    end
  end
  if whole.tag == 0x04 then
    return nil, "key: an " .. name .. " private key holds its seed: the expanded key alone is not read"
  end
  return nil, "key: an " .. name .. " private key is " .. rfc
end

--- The publicKey of the PrivateKeyInfo `parts` (RFC 5958's
--- OneAsymmetricKey: after its private key, optional attributes [0], then
--- an optional [1] IMPLICIT BIT STRING publicKey, which only version 2
--- holds), "" when it holds none, or nil and why it is refused.
local function pkcs8_public(parts: {Der.Element}): string?, string
  local public = ""
  local at = 4
  local attributes = parts[at]
  if attributes ~= nil and attributes.tag == 0xa0 then at = at + 1 end
  local field = parts[at]
  if field ~= nil and field.tag == 0x81 then
    if assert(parts[1]).content ~= "\1" then
      return nil, "key: a PKCS #8 private key holding its publicKey is version 2 (1), not version 1 (0)"
    end
    if field.content:sub(1, 1) ~= "\0" then
      return nil, "key: a PKCS #8 publicKey is a BIT STRING of whole bytes"
    end
    if #field.content < 2 then return nil, "key: a PKCS #8 private key holds an empty publicKey" end
    public = field.content:sub(2)
    at = at + 1
  end
  if parts[at] ~= nil then
    return nil, "key: a PKCS #8 private key holds only attributes [0] and a publicKey [1] after its key"
  end
  return public, ""
end

--- The key of the PrivateKeyInfo `parts`, whose version, algorithm and
--- private key [`pkcs8_key`] has checked the shape of, or nil and why.
local function pkcs8_secret(parts: {Der.Element}): Key.Secret?, string
  local algorithm = assert(parts[2])
  local inner = assert(parts[3])
  local identifiers = Der.elements(algorithm.content)
  local oid = if identifiers == nil then nil else identifiers[1] end
  local parameters = if identifiers == nil then nil else identifiers[2] end
  local oid_der = if oid == nil then "" else Der.element(oid.tag, oid.content) end
  if oid_der == Der.oid(OID_RSA_ENCRYPTION) then return make("rsa", inner.content) end
  if oid_der == Der.oid(OID_EC_PUBLIC_KEY) then
    local curve = if parameters == nil then nil else Der.element(parameters.tag, parameters.content) end
    return sec1_key(inner.content, curve)
  end
  if oid_der == Der.oid(OID_ED25519) or oid_der == Der.oid(OID_X25519) then
    local alg: Alg = if oid_der == Der.oid(OID_ED25519) then "ed25519" else "x25519" end
    -- RFC 8410's CurvePrivateKey: the secret, an OCTET STRING inside the
    -- PrivateKeyInfo's own.
    local seed = Der.read(inner.content, 1)
    if seed == nil or seed.tag ~= 0x04 or seed.after ~= #inner.content + 1 then
      return nil, ("key: an %s private key is an OCTET STRING of its secret"):format(alg)
    end
    return make(alg, seed.content)
  end
  local mldsa: Alg? = if oid_der == Der.oid(OID_ML_KEM_768) then "ml-kem-768" else mldsa_of(oid_der) end
  if mldsa ~= nil then
    if parameters ~= nil then
      return nil, "key: an ML-DSA or ML-KEM key's algorithm has no parameters"
    end
    local seed, why = seed_of_private_key(mldsa, inner.content)
    if seed == nil then return nil, why end
    return make(mldsa, seed)
  end
  return nil, "key: a private key is Ed25519, X25519, P-256, RSA, ML-DSA or ML-KEM-768, not another algorithm"
end

--- The key of the DER PrivateKeyInfo `der_bytes` (RFC 5208, RFC 5958),
--- Ed25519, X25519, P-256, RSA, ML-DSA or ML-KEM-768, or nil and why.
--- A publicKey it holds must be the one its private key derives (RFC
--- 9935 section 6, RFC 9881 section 6): a mismatched pair is refused.
local function pkcs8_key(der_bytes: string): Key.Secret?, string
  local parts = Der.sequence_of(der_bytes)
  local version = if parts == nil then nil else parts[1] end
  local algorithm = if parts == nil then nil else parts[2] end
  local inner = if parts == nil then nil else parts[3] end
  if parts == nil or version == nil or version.tag ~= 0x02 or
      (version.content ~= "\0" and version.content ~= "\1") or
      algorithm == nil or algorithm.tag ~= 0x30 or
      inner == nil or inner.tag ~= 0x04 then
    return nil, "key: not a private key: no PKCS #8 PrivateKeyInfo"
  end
  local public, public_why = pkcs8_public(parts)
  if public == nil then return nil, public_why end
  local key, why = pkcs8_secret(parts)
  if key == nil then return nil, why end
  local derived = if key.public.alg == "p256" then p256_point_is(public, key.public.bytes)
    else public == key.public.bytes end
  if public ~= "" and not derived then
    return nil, "key: a PKCS #8 private key's publicKey is not the one its private key derives"
  end
  return key, ""
end

--- The labels of the PEM blocks [`Key.decode`] reads.
local KEY_LABELS <const>: {string: boolean} = {
  ["EC PRIVATE KEY"] = true, ["RSA PRIVATE KEY"] = true, ["PRIVATE KEY"] = true,
}

--- The key of the PEM `text`, or nil and why.
local function read_text(text: string): Key.Secret?, string
  for label, body in text:gmatch("%-%-%-%-%-BEGIN ([%u ]+)%-%-%-%-%-(.-)%-%-%-%-%-END %1%-%-%-%-%-") do
    if label == "ENCRYPTED PRIVATE KEY" then
      return nil, "key: the key is encrypted: decrypt it first"
    end
    if KEY_LABELS[label] == true then
      if body:find("Proc-Type:", 1, true) ~= nil then
        return nil, "key: the key is encrypted: decrypt it first"
      end
      local der_bytes, undecoded = Codec.unbase64((body:gsub("%s", "")))
      if der_bytes == nil then
        return nil, "key: the " .. label .. " block is not base64: " .. tostring(undecoded)
      end
      if label == "PRIVATE KEY" then return pkcs8_key(der_bytes) end
      if label == "RSA PRIVATE KEY" then return make("rsa", der_bytes) end
      return sec1_key(der_bytes)
    end
  end
  return nil, "key: no private key in the text: no EC, RSA or PKCS #8 PRIVATE KEY block"
end

--- The key in the PEM `text`, as [`Secret.pem`] writes it or as
--- OpenSSL does: "EC PRIVATE KEY" (SEC 1) on P-256, "RSA PRIVATE KEY"
--- (PKCS #1), or "PRIVATE KEY" (PKCS #8) holding a key of any of them. Text
--- around the block is skipped, an "EC PARAMETERS" block in front
--- included; the first key block decides. A Failure for text with no
--- such block, a block whose base64 or DER is broken, a key on another
--- curve or of another algorithm, a P-256 secret out of range, or an
--- RSA key of fewer than 2048 bits or more than 4096; for a SEC 1 key
--- (alone or inside PKCS #8) whose publicKey [1] is not the one its
--- secret derives, or that holds any field but parameters [0] and then
--- a publicKey [1] after its secret; and for a PKCS #8 key whose
--- publicKey (RFC 5958) is not the one its private key derives, that
--- holds one in version 1, or that holds any field but attributes and a
--- publicKey after its private key. A P-256 publicKey may be compressed. An encrypted key
--- ("ENCRYPTED PRIVATE KEY", or a block with a `Proc-Type` header) is
--- not read: decrypt it first (`openssl pkey -in key.pem -out
--- plain.pem`).
---
---     local key = assert(Key.decode(assert(Fs.read("account.pem"))))
function Key.decode(text: string): (Key.Secret) | (nil, Failure)
  local key, why = read_text(text)
  if key == nil then return nil, Failure.new(why) end
  return key
end

return Key
